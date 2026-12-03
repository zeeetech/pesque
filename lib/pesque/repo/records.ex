defmodule Pesque.Repo.Records do
  @moduledoc false

  import Ecto.Query
  require Logger

  alias Pesque.CID
  alias Pesque.Repo
  alias Pesque.RepoStore.Record

  @doc """
  The CID for one record key, without reading its record bytes.

  A missing key is `nil`. Stored CIDs are parsed at the storage boundary so
  corruption is reported with the same key-specific error as a full repo read.
  """
  def record_cid(did, collection, rkey) do
    case Repo.one(
           from r in Record,
             where: r.did == ^did and r.collection == ^collection and r.rkey == ^rkey,
             select: r.cid
         ) do
      nil -> {:ok, nil}
      cid -> parse_record_cid(did, collection, rkey, cid)
    end
  end

  @doc """
  The CIDs for an explicit set of at most 200 record keys.

  The result is keyed by `collection/rkey`; absent keys are omitted. The
  caller can add nil tombstones for requested keys to distinguish a known
  absence from a key it has not looked up yet.
  """
  def record_cids(did, pairs) when is_list(pairs) and length(pairs) <= 200 do
    pairs
    |> Enum.uniq()
    |> Enum.chunk_every(50)
    |> Enum.reduce_while({:ok, %{}}, fn chunk, {:ok, acc} ->
      predicate =
        Enum.reduce(chunk, dynamic([r], false), fn {collection, rkey}, expr ->
          dynamic(
            [r],
            ^expr or (r.collection == ^collection and r.rkey == ^rkey)
          )
        end)

      rows =
        Repo.all(
          from r in Record,
            where: r.did == ^did,
            where: ^predicate,
            select: {r.collection, r.rkey, r.cid}
        )

      Enum.reduce_while(rows, {:ok, acc}, fn {collection, rkey, cid}, {:ok, acc} ->
        case parse_record_cid(did, collection, rkey, cid) do
          {:ok, parsed} ->
            key = collection <> "/" <> rkey
            {:cont, {:ok, Map.put(acc, key, parsed)}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def record_cids(_did, pairs) when is_list(pairs), do: {:error, :too_many_keys}

  def records_for(did) do
    Repo.all(
      from r in Record,
        where: r.did == ^did,
        select: %{collection: r.collection, rkey: r.rkey, cid: r.cid}
    )
  end

  defp parse_record_cid(did, collection, rkey, cid_string) do
    case CID.safe_parse(cid_string) do
      {:ok, cid} ->
        {:ok, cid}

      :error ->
        key = collection <> "/" <> rkey
        Logger.error("stored cid does not parse", did: did, key: key)
        {:error, {:corrupt_record, key}}
    end
  end

  def get_record(did, collection, rkey) do
    Repo.get_by(Record, did: did, collection: collection, rkey: rkey)
  end

  def list_records(did, collection, limit, offset, reverse) do
    dir = if reverse, do: :desc, else: :asc

    Repo.all(
      from r in Record,
        where: r.did == ^did and r.collection == ^collection,
        order_by: [{^dir, r.rkey}],
        limit: ^limit,
        offset: ^offset
    )
  end

  def collections_for(did) do
    Repo.all(from r in Record, where: r.did == ^did, distinct: true, select: r.collection)
  end

  @doc """
  Distinct repo DIDs with a record in `collection`, ordered for keyset paging.

  The caller supplies one more row than the page size to determine whether a
  next cursor is needed.
  """
  def repos_by_collection(collection, cursor, limit) do
    query =
      from r in Record,
        where: r.collection == ^collection,
        distinct: true,
        order_by: [asc: r.did],
        limit: ^limit,
        select: r.did

    query =
      case cursor do
        cursor when is_binary(cursor) and cursor != "" ->
          from r in query, where: r.did > ^cursor

        _ ->
          query
      end

    Repo.all(query)
  end

  def put_record!(did, collection, rkey, cid, data) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    Repo.insert!(
      %Record{
        did: did,
        collection: collection,
        rkey: rkey,
        cid: cid,
        data: data,
        inserted_at: now
      },
      on_conflict: {:replace, [:cid, :data]},
      conflict_target: [:did, :collection, :rkey]
    )
  end

  def delete_record!(did, collection, rkey) do
    Repo.delete!(%Record{did: did, collection: collection, rkey: rkey})
  end

  @doc """
  Every record of `did` with its bytes, for a caller that has to read the
  record values rather than only their keys.
  """
  def records_with_data(did) do
    Repo.all(
      from r in Record,
        where: r.did == ^did,
        select: %{collection: r.collection, rkey: r.rkey, data: r.data}
    )
  end

  @doc "Every record's stored bytes, for maintenance that checks cross-record references."
  def all_records_with_data do
    Repo.all(
      from r in Record,
        select: %{did: r.did, collection: r.collection, rkey: r.rkey, data: r.data}
    )
  end

  @doc """
  Deletes every record of `did`. The import path replaces a repo wholesale, so
  it clears the rows first rather than leaving behind keys the import did not
  carry.
  """
  def delete_records!(did) do
    Repo.delete_all(from r in Record, where: r.did == ^did)
  end

  @doc """
  A count, not a length, for the same reason block_count/1 is one: the
  deletion summary reports how much of a repo is about to go, and a count
  answers without pulling the rows first.
  """
  def record_count(did) do
    Repo.one(from r in Record, where: r.did == ^did, select: count(r.cid)) || 0
  end
end
