defmodule Pesque.Blob do
  @moduledoc """
  Blob bytes on disk, and the row that makes them reachable.

  Bytes live at data/blobs/<digest of did>/<cid>. The blobs row records which
  MIME type a CID was uploaded with, and it is the authority: fetch/2 reads
  the row first and only then the file, so an orphaned file from a crashed
  upload is never served and a row whose file is gone is a clean miss rather
  than a crash.
  """

  alias Pesque.CID
  alias Pesque.CBOR
  alias Pesque.RepoStore
  alias Pesque.Storage

  @raw_codec Pesque.CID.raw()
  @sha2_256 Pesque.CID.sha2_256()

  @doc "Largest upload accepted, in bytes."
  defdelegate max_bytes, to: Pesque, as: :blob_max_bytes

  # Claimed by Plug.Parsers before the router runs, so the body is already
  # gone by the time a controller could read it: a blob cannot arrive as one
  # of these, and both the auth plug and the upload controller refuse them.
  @parsed_media_types ["application/json", "application/x-www-form-urlencoded"]

  @doc """
  The media type an uploadBlob request body arrives as.

  The first content-type header, parameters stripped, lowercased: the one
  string the blob row records. `:not_a_blob_body` for the two types Plug
  Parsers has already claimed, which is the caller's 415 to answer.
  """
  @spec request_media_type([{String.t(), String.t()}]) ::
          {:ok, String.t()} | {:error, :not_a_blob_body}
  def request_media_type(headers) when is_list(headers) do
    media_type =
      headers
      |> media_type_header("content-type")
      |> List.first("application/octet-stream")
      |> String.split(";")
      |> hd()
      |> String.trim()
      |> String.downcase()

    if media_type in @parsed_media_types,
      do: {:error, :not_a_blob_body},
      else: {:ok, media_type}
  end

  defp media_type_header(headers, name) do
    for {header_name, value} <- headers, String.downcase(header_name) == name do
      value
    end
  end

  @doc "Path of the blob file for a DID and CID."
  def path(did, %CID{} = cid) do
    Path.join([Storage.blobs_dir(), Storage.digest_name(did), CID.to_string(cid)])
  end

  @doc """
  Writes the bytes, then renames them onto the final path.

  The rename is the point, not decoration. A crash partway through the write
  would otherwise leave a partial file at the final path, the next upload of
  those same bytes would see it present and skip the write, and the truncated
  file would then be served forever. Rename is atomic on POSIX.

  A filesystem failure is :unwritable rather than the posix reason: the causes
  differ per platform, and a caller enumerating them will miss one and crash.
  """
  def put(did, %CID{} = cid, bytes) do
    final = path(did, cid)
    tmp = final <> ".tmp." <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)

    with :ok <- File.mkdir_p(Path.dirname(final)),
         :ok <- File.write(tmp, bytes),
         :ok <- File.rename(tmp, final) do
      :ok
    else
      {:error, _reason} ->
        _ = File.rm(tmp)
        {:error, :unwritable}
    end
  end

  @doc "Reads the bytes stored at a CID, or {:error, :enoent}."
  def read(did, %CID{} = cid), do: File.read(path(did, cid))

  @doc """
  Removes one blob file, treating an already-missing file as removed.

  The row is the authority for reads, so callers remove the file before its
  row. An unexpected filesystem error is returned and leaves the row intact.
  """
  def delete_file(did, %CID{} = cid) do
    case File.rm(path(did, cid)) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Blob CIDs referenced by one stored DAG-CBOR record.

  References can be nested under maps and lists. Malformed stored bytes
  produce no references, matching the read path's treatment of undecodable
  records without letting maintenance crash on one corrupt row.
  """
  def refs_in_record(data) when is_binary(data) do
    data
    |> CBOR.decode!()
    |> blob_refs([])
  rescue
    _ -> []
  end

  def refs_in_record(_data), do: []

  defp blob_refs(%{"$type" => "blob", "ref" => %CID{} = cid}, acc),
    do: [CID.to_string(cid) | acc]

  defp blob_refs(%CBOR.Bytes{}, acc), do: acc
  defp blob_refs(%CID{}, acc), do: acc

  defp blob_refs(map, acc) when is_map(map),
    do: Enum.reduce(map, acc, fn {_key, value}, acc -> blob_refs(value, acc) end)

  defp blob_refs(list, acc) when is_list(list),
    do: Enum.reduce(list, acc, &blob_refs/2)

  defp blob_refs(_other, acc), do: acc

  @doc """
  Parses a CID and accepts it only if it can name a blob.

  Parsing is not validating: "bafkqaaa" parses without complaint and comes
  back as a struct no blob should have. So the test is a match on the decoded
  struct, not a filter on the input string, and nothing a request supplies
  reaches a path except by passing through it. Base32 output is [a-z2-7], so
  no separator, no dot and no ".." can survive the round trip; a dag-cbor
  CID, a 16-byte digest, a truncated CID and a string that is not base32 are
  all turned away by the same match.
  """
  def parse_cid(%CID{} = cid) do
    case cid do
      %CID{
        version: 1,
        codec: @raw_codec,
        hash_algo: @sha2_256,
        digest: <<_::binary-size(32)>>
      } ->
        {:ok, cid}

      _ ->
        {:error, :invalid_cid}
    end
  end

  def parse_cid(cid) do
    case CID.safe_parse(cid) do
      {:ok, parsed} -> parse_cid(parsed)
      :error -> {:error, :invalid_cid}
    end
  end

  @doc """
  Stores bytes under the CID of the bytes themselves and records the row.

  The order is load-bearing. Oversize and empty are rejected before anything
  is written, the file goes down before the row does, so a failed insert
  leaves an orphan file that fetch/2 cannot reach. The other order leaves a
  served row pointing at a file that does not exist, which is a 500 on every
  read of that CID.
  """
  def upload(did, bytes, content_type) do
    size = byte_size(bytes)

    cond do
      size == 0 -> {:error, :empty}
      size > max_bytes() -> {:error, :too_large}
      true -> store(did, bytes, content_type, size)
    end
  end

  defp store(did, bytes, content_type, size) do
    cid = CID.from_data(bytes, CID.raw())
    cid_string = CID.to_string(cid)

    with :ok <- put(did, cid, bytes) do
      RepoStore.put_blob!(did, cid_string, content_type, size)
      {:ok, %{cid: cid_string, size: size, mime_type: content_type}}
    end
  end

  @doc """
  Reads a stored blob, gated on the row.

  The row decides and the file is only the payload. A file with no row is an
  orphan from an upload that did not finish and is never served; a row with
  no file answers not_found, so an operator restoring a partial backup gets
  a clean miss instead of a crash.
  """
  def fetch(did, %CID{} = cid) do
    case RepoStore.get_blob(did, CID.to_string(cid)) do
      nil ->
        {:error, :not_found}

      row ->
        case read(did, cid) do
          {:ok, bytes} -> {:ok, bytes, row.mime_type}
          {:error, _reason} -> {:error, :not_found}
        end
    end
  end

  @doc """
  Whether the bytes for a CID are already stored.

  The row and the file both have to be there. The row alone is a row pointing
  at a missing file (a partial restore) and the file alone is an orphan, and
  either way this server would answer a miss rather than serve it, so a caller
  that imports spends the network only where it has to.
  """
  def stored?(did, cid) do
    case parse_cid(cid) do
      {:ok, parsed} ->
        RepoStore.get_blob(did, CID.to_string(parsed)) != nil and
          File.exists?(path(did, parsed))

      {:error, _reason} ->
        false
    end
  end
end
