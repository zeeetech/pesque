defmodule Pesque.Storage.SQLite do
  @moduledoc false

  import Ecto.Query

  alias Pesque.Accounts.User
  alias Pesque.CID
  alias Pesque.Repo
  alias Pesque.RepoStore.Blob
  alias Pesque.RepoStore.Block
  alias Pesque.RepoStore.Meta
  alias Pesque.RepoStore.Record

  @doc """
  Deletes every row a DID owns in the repository layer: its records, blocks,
  blob rows and meta rows.

  Event rows are untouched: the firehose log is how a mirror learns the
  account was deleted, and the seq sequence stays gap-free.
  """
  def delete_repo_data!(did) do
    Repo.delete_all(from r in Record, where: r.did == ^did)
    Repo.delete_all(from b in Block, where: b.did == ^did)
    Repo.delete_all(from b in Blob, where: b.did == ^did)
    delete_meta!(did)
    :ok
  end

  defp delete_meta!(did) do
    keys =
      Repo.all(from m in Meta, select: m.key) |> Enum.filter(&String.ends_with?(&1, did))

    Repo.delete_all(from m in Meta, where: m.key in ^keys)
    :ok
  end

  def get_meta(key) do
    case Repo.get(Meta, key) do
      nil -> nil
      %Meta{value: value} -> value
    end
  end

  def put_meta!(key, value) do
    Repo.insert!(%Meta{key: key, value: value},
      on_conflict: {:replace, [:value]},
      conflict_target: [:key]
    )
  end

  @doc """
  Writes the four head meta rows a prepared commit leaves behind: the MST root,
  the rev, the tid counter and the head commit.

  The commit path and the import path both need exactly these four, and writing
  them here keeps the two from drifting on which keys a head is made of.
  """
  def put_head!(did, prepared) do
    put_meta!("root:" <> did, CID.to_string(prepared.root_cid))
    put_meta!("rev:" <> did, prepared.rev)
    put_meta!("tid_int:" <> did, Integer.to_string(prepared.tid_int))
    put_meta!("commit:" <> did, CID.to_string(prepared.commit_cid))
  end

  @doc """
  The rev of one hosted repo, or nil when it has none: a repo that has never
  been written to has no rows here. The single-repo companion of
  all_repo_heads/0, for the one account an operator is looking at.
  """
  def repo_rev(did), do: get_meta("rev:" <> did)

  @doc """
  The rev and head commit of every hosted repo, keyed by DID.

  Meta is where a repo's rev and head live, so this reads them all in one
  pass rather than one lookup per repo. A repo with no rev yet has no rows
  here at all, so the caller decides what an absent entry means.
  """
  def all_repo_heads do
    Repo.all(
      from m in Meta,
        where: like(m.key, "rev:%") or like(m.key, "commit:%"),
        select: {m.key, m.value}
    )
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      case String.split(key, ":", parts: 2) do
        ["rev", did] -> Map.update(acc, did, %{rev: value}, &Map.put(&1, :rev, value))
        ["commit", did] -> Map.update(acc, did, %{head: value}, &Map.put(&1, :head, value))
        _other -> acc
      end
    end)
  end

  @doc """
  Every account, ordered by DID, for the operator's account list: the DID,
  the handle, the email, whether the account is active, and when it was
  deactivated, if it is. Active is selected beside the timestamp because the
  two only agree once an account has been deactivated: an imported account
  starts deactivated with no deactivation time at all.

  The one read that answers with emails, because the caller is the operator
  on their own server; every public listing goes through
  Accounts.hosted_dids, which selects the DID alone.
  """
  def list_users do
    Repo.all(
      from u in User,
        order_by: [asc: u.did],
        select: %{
          did: u.did,
          handle: u.handle,
          email: u.email,
          active: u.active,
          deactivated_at: u.deactivated_at
        }
    )
  end

  @doc """
  Writes a consistent snapshot of the database at `db_path` to `target_path`.

  Opens its own connection rather than borrowing the pool: reading the file
  while SQLite has writes in flight would not be consistent at all, and
  `VACUUM INTO` is what makes the copy the committed state at one instant.
  `:locked` means the wait on a busy database did not come back in time.
  """
  def vacuum_into(db_path, target_path) do
    case Exqlite.Sqlite3.open(db_path) do
      {:ok, conn} ->
        try do
          with {:ok, stmt} <- Exqlite.Sqlite3.prepare(conn, "VACUUM INTO ?"),
               :ok <- Exqlite.Sqlite3.bind(stmt, [target_path]),
               :done <- Exqlite.Sqlite3.step(conn, stmt) do
            :ok
          else
            :busy -> {:error, :locked}
            {:error, reason} -> {:error, {:sqlite, reason}}
          end
        after
          :ok = Exqlite.Sqlite3.close(conn)
        end

      {:error, reason} ->
        {:error, {:sqlite, reason}}
    end
  end

  @doc """
  Takes the database's write lock and gives it straight back: `:ok` means no
  other process held it, `{:error, :locked}` means one did.

  `BEGIN IMMEDIATE` is the probe, because it is the first thing a writer
  does; `busy_timeout_ms` is how long it waits for a writer in flight before
  answering :locked.
  """
  def write_lock(db_path, busy_timeout_ms \\ 5_000) when is_integer(busy_timeout_ms) do
    case Exqlite.Sqlite3.open(db_path) do
      {:ok, conn} ->
        try do
          with :ok <- Exqlite.Sqlite3.execute(conn, "PRAGMA busy_timeout = #{busy_timeout_ms}"),
               {:ok, stmt} <- Exqlite.Sqlite3.prepare(conn, "BEGIN IMMEDIATE"),
               :ok <- Exqlite.Sqlite3.bind(stmt, []),
               :done <- Exqlite.Sqlite3.step(conn, stmt) do
            _ = Exqlite.Sqlite3.execute(conn, "ROLLBACK")
            :ok
          else
            :busy -> {:error, :locked}
            {:error, reason} -> {:error, {:sqlite, reason}}
          end
        after
          :ok = Exqlite.Sqlite3.close(conn)
        end

      {:error, reason} ->
        {:error, {:sqlite, reason}}
    end
  end
end
