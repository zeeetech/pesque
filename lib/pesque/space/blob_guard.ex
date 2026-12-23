defmodule Pesque.Space.BlobGuard do
  alias Pesque.Blob
  alias Pesque.Repo
  alias Pesque.RepoStore

  @spec referenced_pairs() :: MapSet.t({String.t(), String.t()})
  def referenced_pairs do
    %{rows: rows} = Repo.query!("SELECT DISTINCT writer_did, cid FROM space_record_blobs", [])

    rows
    |> MapSet.new(fn [writer_did, cid] -> {writer_did, cid} end)
  end

  @spec space_only_blob?(String.t(), String.t()) :: boolean()
  def space_only_blob?(did, cid) when is_binary(did) and is_binary(cid) do
    %{rows: rows} =
      Repo.query!(
        "SELECT 1 FROM space_record_blobs WHERE writer_did = ?1 AND cid = ?2 LIMIT 1",
        [did, cid]
      )

    case rows do
      [] ->
        false

      _ ->
        not Enum.any?(RepoStore.records_with_data(did), fn record ->
          cid in Blob.refs_in_record(record.data)
        end)
    end
  end

  @spec space_only_cids(String.t()) :: [String.t()]
  def space_only_cids(did) when is_binary(did) do
    %{rows: rows} =
      Repo.query!("SELECT DISTINCT cid FROM space_record_blobs WHERE writer_did = ?1", [did])

    case rows do
      [] ->
        []

      _ ->
        public_cids =
          Enum.reduce(RepoStore.records_with_data(did), MapSet.new(), fn record, acc ->
            Enum.reduce(Blob.refs_in_record(record.data), acc, &MapSet.put(&2, &1))
          end)

        for [cid] <- rows, not MapSet.member?(public_cids, cid), do: cid
    end
  end
end
