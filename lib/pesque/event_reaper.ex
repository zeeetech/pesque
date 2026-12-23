defmodule Pesque.EventReaper do
  @moduledoc """
  Periodic retention: drops firehose events past their window and blocks no
  current MST can reach.

  One GenServer owning one timer. A sweep prunes expired credentials and old
  terminal migration jobs, then collects stale events, unreachable blocks and
  unreferenced blobs. Each deletion is safe to retry on the next sweep.

  Event retention is an age, not a seq window. A window in seqs would mean
  picking a write rate this server does not know and does not control, and
  getting it wrong either truncates history a relayer still wants or keeps it
  forever. Seven days is what a consumer that fell behind for a week needs, and
  the firehose already answers a cursor inside the dropped window with
  OutdatedCursor, which is the honest answer to a replay nobody can serve.

  Block GC runs per hosted repo, off one timer, not on the write path: a
  write cannot tell a superseded block from a reachable one without walking
  the whole tree, and the tree is walked far less often than it is written.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Pesque.Accounts
  alias Pesque.Accounts.RefreshToken
  alias Pesque.Accounts.Token, as: AccountToken
  alias Pesque.Blob
  alias Pesque.Migrate.Job
  alias Pesque.OAuth.Request
  alias Pesque.OAuth.Token, as: OAuthToken
  alias Pesque.Repo
  alias Pesque.RepoStore
  alias Pesque.Space.BlobGuard

  @retention_days 7
  @credential_grace_hours 24
  @migration_retention_days 7
  @sweep_interval_ms :timer.hours(24)

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_opts) do
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule()
    {:noreply, state}
  end

  @doc false
  def sweep(now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)
    retention_cutoff = DateTime.add(now, -@retention_days, :day)
    grace_cutoff = DateTime.add(now, -@credential_grace_hours, :hour)
    migration_cutoff = DateTime.add(now, -@migration_retention_days, :day)

    events = RepoStore.delete_events_before(retention_cutoff)

    blocks =
      Enum.reduce(Accounts.hosted_dids(), 0, fn did, acc -> acc + RepoStore.sweep_blocks!(did) end)

    # Neither token table has a revoked_at column; inserted_at is the available
    # age bound for retaining rows whose revoked flag has been set.
    refresh_tokens =
      delete_all(
        from t in RefreshToken,
          where: t.expires_at < ^now or (t.revoked == true and t.inserted_at < ^grace_cutoff)
      )

    oauth_requests =
      delete_all(
        from r in Request,
          where:
            r.expires_at < ^now and
              (is_nil(r.code_expires_at) or r.code_expires_at < ^now)
      )

    oauth_tokens =
      delete_all(
        from t in OAuthToken,
          where: t.expires_at < ^now or (t.revoked == true and t.inserted_at < ^grace_cutoff)
      )

    account_tokens =
      delete_all(
        from t in AccountToken,
          where: t.expires_at < ^now or (not is_nil(t.used_at) and t.used_at < ^grace_cutoff)
      )

    migration_jobs =
      delete_all(
        from j in Job,
          where: j.phase in [:done, :failed] and j.updated_at < ^migration_cutoff
      )

    blobs = reap_orphaned_blobs(grace_cutoff)

    summary = %{
      events: events,
      blocks: blocks,
      refresh_tokens: refresh_tokens,
      oauth_requests: oauth_requests,
      oauth_tokens: oauth_tokens,
      account_tokens: account_tokens,
      migration_jobs: migration_jobs,
      blobs: blobs
    }

    Logger.info("reaped", Map.to_list(summary))
    {:ok, summary}
  end

  defp delete_all(query) do
    {count, _} = Repo.delete_all(query)
    count
  end

  defp reap_orphaned_blobs(cutoff) do
    case delete_orphaned_blob_rows(cutoff) do
      {:ok, deleted} ->
        Enum.reduce(deleted, 0, fn blob, count ->
          case delete_orphaned_blob_file(blob) do
            :ok ->
              count + 1

            {:error, reason} ->
              Logger.warning("could not reap orphaned blob file",
                did: blob.did,
                cid: blob.cid,
                reason: inspect(reason)
              )

              count
          end
        end)

      {:error, reason} ->
        Logger.warning("could not reap orphaned blobs", reason: inspect(reason))
        0
    end
  end

  # Reads the references and the aged blob rows, and deletes the rows no
  # record names, in one immediate transaction. A writer that commits a
  # record referencing a blob cannot land between the read and the delete,
  # and a row delete SQLite refuses rolls back every other row with it.
  defp delete_orphaned_blob_rows(cutoff) do
    Repo.transaction(
      fn ->
        referenced =
          RepoStore.all_records_with_data()
          |> Enum.reduce(MapSet.new(), fn record, acc ->
            Enum.reduce(Blob.refs_in_record(record.data), acc, fn cid, acc ->
              MapSet.put(acc, {record.did, cid})
            end)
          end)

        referenced = MapSet.union(referenced, BlobGuard.referenced_pairs())

        RepoStore.blobs_before(cutoff)
        |> Enum.reject(&MapSet.member?(referenced, {&1.did, &1.cid}))
        |> Enum.filter(fn blob ->
          case RepoStore.delete_blob(blob.did, blob.cid) do
            {1, _} -> true
            {0, _} -> false
          end
        end)
      end,
      mode: :immediate
    )
  rescue
    error in Exqlite.Error -> {:error, error}
  end

  # Only after the transaction commits: a file is never unlinked unless the
  # row that served it was actually deleted and committed.
  defp delete_orphaned_blob_file(%{did: did, cid: cid_string}) do
    with {:ok, cid} <- Blob.parse_cid(cid_string),
         :ok <- Blob.delete_file(did, cid) do
      :ok
    end
  end

  defp schedule, do: Process.send_after(self(), :sweep, @sweep_interval_ms)
end
