defmodule Pesque.RepoImport do
  @moduledoc """
  The write half of importRepo: a decoded CAR becomes this server's repo.

  The HTTP controller decodes and validates the CAR and hands the result here,
  because replacing a repo is a domain operation rather than a request one: it
  signs a commit, stops the process that caches the repo, and replaces every
  row in one transaction.
  """

  alias Pesque.Accounts.User
  alias Pesque.CID
  alias Pesque.Commit
  alias Pesque.EventFrames
  alias Pesque.Events
  alias Pesque.Keys
  alias Pesque.Repo
  alias Pesque.RepoServer
  alias Pesque.RepoStore
  alias Pesque.Tid

  @tid_alphabet ~c"234567abcdefghijklmnopqrstuvwxyz"

  @doc """
  Signs a new commit over the imported tree and replaces the stored repo with
  it.

  The commit the CAR carried cannot keep its signature: this is a did:web
  server and the key for the DID is the one this server holds, not the one the
  exporting PDS signed with. So the import signs a new commit over the imported
  tree with this server's key for the account. The v3 signed commit carries
  `prev: null`; the imported head's rev seeds the local TID counter so the
  signed replacement sorts strictly after the commit it replaced.

  The new commit is built and signed before the store is touched, so a key this
  server cannot load or an invalid transaction leaves the existing repo exactly
  as it was. The process is stopped only after the replacement transaction
  commits, because it caches the entries and head those rows hold; it starts
  again, from the rows this wrote, on the next request.
  """
  def persist_import(did, imported) do
    case Keys.ensure(did) do
      {:ok, key} ->
        incoming_rev = imported.commit["rev"]

        state = %{
          did: did,
          clock_id: :rand.uniform(1024) - 1,
          priv: key.priv,
          rev: incoming_rev,
          tid_int: tid_int_from_rev(incoming_rev),
          commit_cid: imported.commit_cid,
          root_cid: nil
        }

        {:ok, prepared} = Commit.commit(state, [], imported.entries)
        write_import(did, imported, prepared)

      {:error, _reason} ->
        {:error, :key_unavailable}
    end
  end

  defp write_import(did, imported, prepared) do
    new_blocks =
      Map.new(prepared.all_blocks, fn {cid, bytes} -> {CID.to_string(cid), bytes} end)

    record_blocks =
      Map.new(imported.records, fn {_key, {cid, data}} -> {CID.to_string(cid), data} end)

    result =
      Repo.transaction(
        fn ->
          active? = match?(%User{active: true}, Repo.get_by(User, did: did))

          RepoStore.delete_records!(did)
          RepoStore.delete_blocks!(did)
          RepoStore.insert_blocks!(did, Map.merge(new_blocks, record_blocks))

          Enum.each(imported.records, fn {key, {cid, data}} ->
            [collection, rkey] = String.split(key, "/", parts: 2)
            RepoStore.put_record!(did, collection, rkey, CID.to_string(cid), data)
          end)

          RepoStore.put_head!(did, prepared)

          if active? do
            seq = RepoStore.claim_event_seq()
            commit_bytes = Map.fetch!(prepared.all_blocks, prepared.commit_cid)

            case EventFrames.sync(seq, did, prepared.rev, prepared.commit_cid, commit_bytes) do
              {:ok, frame} ->
                RepoStore.insert_event!(did, seq, frame)
                frame

              {:error, reason} ->
                Repo.rollback(reason)
            end
          else
            nil
          end
        end,
        mode: :immediate
      )

    case result do
      {:ok, frame} when is_binary(frame) ->
        _ = RepoServer.stop(did)
        _ = Events.broadcast(frame)
        {:ok, did}

      {:ok, nil} ->
        _ = RepoServer.stop(did)
        {:ok, did}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The rev is a 13-char base32-sortable TID. Decoding it back to the integer
  # Tid.next/2 threads through is what makes the first local rev sort after the
  # imported one; a malformed rev cannot seed the counter and falls back to 0.
  defp tid_int_from_rev(rev) when is_binary(rev) and byte_size(rev) == 13 do
    case Enum.reduce_while(String.to_charlist(rev), {:ok, 0}, fn char, {:ok, acc} ->
           case Enum.find_index(@tid_alphabet, &(&1 == char)) do
             nil -> {:halt, :error}
             index -> {:cont, {:ok, acc * 32 + index}}
           end
         end) do
      {:ok, int} ->
        if Tid.encode(int) == rev, do: int, else: 0

      :error ->
        0
    end
  end

  defp tid_int_from_rev(_rev), do: 0
end
