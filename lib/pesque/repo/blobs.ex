defmodule Pesque.Repo.Blobs do
  @moduledoc false

  import Ecto.Query

  alias Pesque.Repo
  alias Pesque.RepoStore.Blob

  @doc """
  Inserts the row that makes a blob fetchable; the bytes live on disk.

  on_conflict: :nothing because the CID is the content, so a second upload of
  the same bytes is not a new fact. It is first-writer-wins on the MIME type
  on purpose: re-uploading identical bytes under a different declared
  Content-Type must not change what a reader already got back.
  """
  def put_blob!(did, cid_string, mime_type, size) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    Repo.insert!(
      %Blob{did: did, cid: cid_string, mime_type: mime_type, size: size, inserted_at: now},
      on_conflict: :nothing,
      conflict_target: [:did, :cid]
    )
  end

  def get_blob(did, cid_string), do: Repo.get_by(Blob, did: did, cid: cid_string)

  @doc "Blob rows older than `datetime`, without loading any other blob metadata."
  def blobs_before(datetime) do
    Repo.all(
      from b in Blob,
        where: b.inserted_at < ^datetime,
        select: %{did: b.did, cid: b.cid, inserted_at: b.inserted_at}
    )
  end

  @doc "Deletes one blob row and returns the usual `Repo.delete_all/2` count tuple."
  def delete_blob(did, cid_string) do
    Repo.delete_all(from b in Blob, where: b.did == ^did and b.cid == ^cid_string)
  end

  @doc """
  The blob CIDs `did` holds, ordered, one page at a time. sync.listBlobs reads
  this: the CID is all the endpoint answers, so selecting the row's bytes or
  MIME type would pull data nobody asked for.
  """
  def blob_cids(did, limit, offset, exclude \\ [])

  def blob_cids(did, limit, offset, []) do
    Repo.all(
      from b in Blob,
        where: b.did == ^did,
        order_by: b.cid,
        limit: ^limit,
        offset: ^offset,
        select: b.cid
    )
  end

  def blob_cids(did, limit, offset, exclude) when is_list(exclude) do
    Repo.all(
      from b in Blob,
        where: b.did == ^did and b.cid not in ^exclude,
        order_by: b.cid,
        limit: ^limit,
        offset: ^offset,
        select: b.cid
    )
  end
end
