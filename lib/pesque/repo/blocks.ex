defmodule Pesque.Repo.Blocks do
  @moduledoc false

  import Ecto.Query
  require Logger

  alias Pesque.CID
  alias Pesque.Mst
  alias Pesque.Repo
  alias Pesque.RepoStore.Block
  alias Pesque.Storage.SQLite

  @blocks_per_insert 2_000

  @doc """
  A stored block by CID, whatever collection or key wrote it.

  This is what a getRecord carrying a cid answers from: a superseded version
  was replaced in `records`, but the block it was stored as is still here
  until sweep_blocks!/1 collects it, which a later commit made unreachable.
  """
  def get_block(did, cid_string) do
    Repo.get_by(Block, did: did, cid: cid_string)
  end

  @doc """
  Reads one block's bytes by CID, in the shape the MST walk fetches nodes with.

  A block this repo does not hold is `{:error, {:missing_block, cid}}` rather
  than nil, because the walk cannot tell the difference between "no such node"
  and "not stored here" and must not guess.
  """
  def fetch_block(did, %CID{} = cid) do
    case get_block(did, CID.to_string(cid)) do
      %Block{data: data} -> {:ok, data}
      nil -> {:error, {:missing_block, CID.to_string(cid)}}
    end
  end

  @doc "A `fetch_block/2` closure for one repo, the shape `Pesque.Mst.update_tree/3` takes."
  def block_fetcher(did), do: fn cid -> fetch_block(did, cid) end

  def blocks_for(did) do
    Repo.all(from b in Block, where: b.did == ^did)
  end

  @doc """
  Every block of `did`, keyed by CID string.

  What the CAR endpoints and the sweep both need from the table, so the
  keying is written once.
  """
  def blocks_map(did) do
    Map.new(blocks_for(did), &{&1.cid, &1.data})
  end

  @doc """
  Every CID of `did`, without the bytes behind them.

  A CAR stream has to know the whole block order before it writes the header,
  and a block order is the set of CIDs, not the set of payloads: selecting
  only the CID column is what lets getRepo read the bytes a batch at a time,
  which blocks_map/1 would defeat by pulling the repo in first.
  """
  def block_cids(did) do
    Repo.all(from b in Block, where: b.did == ^did, select: b.cid)
  end

  @doc """
  The stored blocks `cid_strings` names, keyed by CID string.

  A CID this repo does not hold is absent from the map rather than nil: the
  caller decides what a missing one means.
  """
  def blocks_by_cids(did, cid_strings) do
    cid_strings
    |> Enum.chunk_every(500)
    |> Enum.flat_map(fn chunk ->
      Repo.all(from b in Block, where: b.did == ^did and b.cid in ^chunk, select: {b.cid, b.data})
    end)
    |> Map.new()
  end

  @doc """
  The count and total byte size of the requested stored blocks, without loading
  their payloads.
  """
  def block_stats(did, cid_strings) do
    cid_strings
    |> Enum.chunk_every(500)
    |> Enum.reduce(%{count: 0, bytes: 0}, fn chunk, stats ->
      {count, bytes} =
        Repo.one(
          from b in Block,
            where: b.did == ^did and b.cid in ^chunk,
            select: {count(b.cid), fragment("COALESCE(SUM(length(?)), 0)", b.data)}
        )

      %{count: stats.count + count, bytes: stats.bytes + bytes}
    end)
  end

  @doc """
  The blocks a consumer needs to place `cid_string` in this repo: the MST nodes
  from the current root down to the one holding its entry, plus the block
  itself. A tree the walk cannot finish answers an error rather than a partial
  path: `{:error, :no_root}` with no commit, `:not_found` when the tree does
  not name the block, `:corrupt` for a missing or undecodable block on the way.
  """
  def blocks_for_path(did, cid_string) do
    case SQLite.get_meta("root:" <> did) do
      nil -> {:error, :no_root}
      root -> Mst.blocks_for_path(blocks_map(did), root, cid_string)
    end
  end

  @doc """
  The blocks a consumer needs to place the record at `key` in this repo: the MST
  nodes from the current root down to the one holding its entry, plus the record
  block itself. The walk is guided by the key, so nothing outside its path is
  read.

  Answers `{:error, :no_root}` with no commit, `:corrupt` when the root CID does
  not parse or a block on the way is missing or undecodable, and `:not_found`
  when the tree holds no entry for the key.
  """
  def blocks_for_key(did, key) do
    with root when is_binary(root) <- SQLite.get_meta("root:" <> did),
         {:ok, root_cid} <- CID.safe_parse(root) do
      Mst.blocks_for_key(block_fetcher(did), root_cid, key)
    else
      nil -> {:error, :no_root}
      _unparsable -> {:error, :corrupt}
    end
  end

  def block_count(did) do
    Repo.one(from b in Block, where: b.did == ^did, select: count(b.cid)) || 0
  end

  @doc """
  Deletes every block of `did` the current MST cannot reach: the head commit,
  the record CIDs the tree points at, and every MST node on the way down are
  kept. The head commit is named by the meta rows, not the tree, so it is
  marked by hand.

  A tree the walk cannot finish is not swept at all: a missing or undecodable
  block makes everything below it look unreachable, and deleting on an
  incomplete walk is how a repo loses records a reader can still ask for by
  CID. Answers the number of rows deleted.
  """
  def sweep_blocks!(did) do
    {:ok, count} =
      Repo.transaction(
        fn ->
          blocks = blocks_map(did)

          case SQLite.get_meta("root:" <> did) do
            nil ->
              0

            root ->
              walk(MapSet.new([SQLite.get_meta("commit:" <> did)]), blocks, [root], did)
          end
        end,
        mode: :immediate
      )

    count
  end

  defp walk(marked, blocks, [cid | queue], did) do
    cond do
      MapSet.member?(marked, cid) ->
        walk(marked, blocks, queue, did)

      not Map.has_key?(blocks, cid) ->
        Logger.warning("block sweep gave up: #{cid} is named by the tree but not stored")
        0

      true ->
        case Mst.children(blocks[cid]) do
          {:ok, children} ->
            walk(MapSet.put(marked, cid), blocks, children ++ queue, did)

          :error ->
            Logger.warning("block sweep gave up: #{cid} does not decode")
            0
        end
    end
  end

  defp walk(marked, blocks, [], did), do: sweep(marked, blocks, did)

  defp sweep(marked, blocks, did) do
    blocks
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(marked, &1))
    |> Enum.chunk_every(500)
    |> Enum.reduce(0, fn chunk, acc ->
      {count, _} = Repo.delete_all(from b in Block, where: b.did == ^did and b.cid in ^chunk)
      acc + count
    end)
  end

  @doc """
  Deletes every block of `did`. The import path writes the blocks a CAR carries
  plus the nodes of the commit it signs, so it clears the table first rather
  than leaving the previous repo's blocks behind.
  """
  def delete_blocks!(did) do
    Repo.delete_all(from b in Block, where: b.did == ^did)
  end

  @doc """
  Inserts blocks; content-addressed, so conflicts are no-ops by definition.

  Batched because the rows reach SQL as one insert_all: a whole imported repo
  would otherwise bind more parameters than a statement is allowed.
  """
  def insert_blocks!(did, blocks) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    blocks
    |> Stream.map(fn {cid_string, data} ->
      %{cid: cid_string, did: did, data: data, inserted_at: now}
    end)
    |> Stream.chunk_every(@blocks_per_insert)
    |> Enum.each(fn rows ->
      Repo.insert_all(Block, rows, on_conflict: :nothing, conflict_target: [:did, :cid])
    end)
  end
end
