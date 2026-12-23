defmodule Pesque.Crypto.Star do
  @moduledoc """
  DASL STAR streaming archive encoder and decoder.

  The wire format is the archive magic, one header frame, and then zero or
  more entry frames. Every frame is an unsigned LEB128 varint length followed
  by a DAG-CBOR map. Frames are written as they are pulled, so a caller can
  archive a repo without holding the whole payload in memory.

  The generic API operates on arbitrary `"profile"`/`"version"` headers. The
  `atproto-space-repo` and `atproto-space-meta` helpers add the profile
  required for ATProto Spaces archives.
  """

  import Bitwise

  alias Pesque.CBOR
  alias Pesque.Varint

  @magic <<0x2A, 0x6C, 0x01, 0x00>>
  @max_frame_bytes 16 * 1024 * 1024
  @max_uint64 0xFFFF_FFFF_FFFF_FFFF

  @type header :: %{required(String.t()) => term()}
  @type entry :: map()

  @doc "The four MAGIC bytes at the start of every STAR archive."
  @spec magic() :: binary()
  def magic, do: @magic

  @doc "The media type of a STAR archive."
  @spec content_type() :: String.t()
  def content_type, do: "application/vnd.dasl.star"

  @doc "The profile used by an `atproto-space-repo` archive."
  @spec repo_profile() :: String.t()
  def repo_profile, do: "atproto-space-repo"

  @doc "The profile used by an `atproto-space-meta` archive."
  @spec meta_profile() :: String.t()
  def meta_profile, do: "atproto-space-meta"

  @doc """
  Encodes a header and its entries into one archive binary.

  A header without `"version"` is given version 1.
  """
  @spec encode(header(), [entry()]) :: {:ok, binary()} | {:error, term()}
  def encode(header, entries) do
    with {:ok, header} <- normalize_header(header),
         {:ok, header_frame} <- encode_frame(header),
         {:ok, entry_frames} <- encode_entries(entries) do
      {:ok, IO.iodata_to_binary([@magic, header_frame | entry_frames])}
    end
  end

  @doc "Like `encode/2`, but returns the archive or raises on invalid input."
  @spec encode!(header(), [entry()]) :: binary()
  def encode!(header, entries) do
    case encode(header, entries) do
      {:ok, archive} -> archive
      {:error, reason} -> raise ArgumentError, "invalid STAR archive: #{inspect(reason)}"
    end
  end

  @doc """
  Lazily yields the magic, the header frame, and then one frame per entry.

  Header validation happens immediately. Entries are encoded only as the
  returned enumerable is consumed.
  """
  @spec stream_encode(header(), Enumerable.t()) :: Enumerable.t()
  def stream_encode(header, entries) do
    header =
      case normalize_header(header) do
        {:ok, header} -> header
        {:error, reason} -> raise ArgumentError, "invalid STAR header: #{inspect(reason)}"
      end

    header_frame = encode_frame!(header)

    Stream.concat([
      [@magic, header_frame],
      Stream.map(entries, &encode_frame!/1)
    ])
  end

  @doc """
  Decodes an archive into its header and entries.

  Any malformed magic, varint, frame, or CBOR payload is refused whole as
  `{:error, :invalid_archive}`. `:max_frame_bytes` bounds each frame.
  """
  @spec decode(binary(), keyword()) ::
          {:ok, %{header: header(), entries: [entry()]}} | {:error, :invalid_archive}
  def decode(binary, opts \\ [])

  def decode(binary, opts) when is_binary(binary) do
    max_frame_bytes = max_frame_bytes(opts)

    with {:ok, header, rest} <- parse_header(binary, max_frame_bytes),
         {:ok, entries} <- collect_frames(rest, max_frame_bytes, []) do
      {:ok, %{header: header, entries: entries}}
    else
      _ -> {:error, :invalid_archive}
    end
  end

  def decode(_binary, _opts), do: {:error, :invalid_archive}

  @doc """
  Validates the magic and header eagerly and streams the remaining entries.

  The returned stream yields `{:ok, entry}` for each frame and
  `{:error, :invalid_archive}` at the first malformed frame, after which it
  halts.
  """
  @spec stream_decode(binary(), keyword()) ::
          {:ok, header(), Enumerable.t()} | {:error, :invalid_archive}
  def stream_decode(binary, opts \\ [])

  def stream_decode(binary, opts) when is_binary(binary) do
    max_frame_bytes = max_frame_bytes(opts)

    with {:ok, header, rest} <- parse_header(binary, max_frame_bytes) do
      {:ok, header, entry_stream(rest, max_frame_bytes)}
    else
      _ -> {:error, :invalid_archive}
    end
  end

  def stream_decode(_binary, _opts), do: {:error, :invalid_archive}

  @doc """
  Encodes an `atproto-space-repo` archive.

  `meta` carries the space URI, writer DID, revision and commit CID. `commit`
  is either nil or `%{cid: cid, cbor: bytes}`. Records and blobs are the maps
  described by the STAR space-repo profile.
  """
  @spec encode_space_repo(map(), map() | nil, [map()], [map()]) ::
          {:ok, binary()} | {:error, term()}
  def encode_space_repo(meta, commit, records, blobs \\ []) do
    with {:ok, space} <- string_field(meta, :space),
         {:ok, repo} <- string_field(meta, :repo),
         {:ok, rev} <- optional_string_field(meta, :rev),
         {:ok, commit_cid} <- optional_string_field(meta, :commit_cid),
         {:ok, space_rev} <- optional_string_field(meta, :space_rev),
         {:ok, commit_entry} <- commit_entry(commit),
         {:ok, record_entries} <- record_entries(records),
         {:ok, blob_entries} <- blob_entries(blobs) do
      header =
        %{
          "profile" => repo_profile(),
          "version" => 1,
          "space" => space,
          "repo" => repo,
          "rev" => rev,
          "commitCid" => commit_cid
        }
        |> maybe_put("spaceRev", space_rev)

      entries = maybe_prepend(commit_entry, record_entries ++ blob_entries)
      encode(header, entries)
    else
      _ -> {:error, :invalid_archive}
    end
  end

  @doc """
  Decodes an `atproto-space-repo` archive into its header fields, commit,
  records and blobs.
  """
  @spec decode_space_repo(binary(), keyword()) ::
          {:ok,
           %{
             space: String.t(),
             repo: String.t(),
             rev: String.t() | nil,
             commit_cid: String.t() | nil,
             space_rev: String.t() | nil,
             commit: %{cid: String.t(), cbor: binary()} | nil,
             records: [map()],
             blobs: [map()]
           }}
          | {:error, :invalid_archive}
  def decode_space_repo(binary, opts \\ []) do
    with {:ok, %{header: header, entries: entries}} <- decode(binary, opts),
         :ok <- check_profile(header, repo_profile(), 1),
         {:ok, space} <- header_string(header, "space"),
         {:ok, repo} <- header_string(header, "repo"),
         {:ok, rev} <- header_optional_string(header, "rev"),
         {:ok, commit_cid} <- header_optional_string(header, "commitCid"),
         {:ok, space_rev} <- header_optional_string(header, "spaceRev"),
         {:ok, {commit, records, blobs}} <- collect_repo_entries(entries) do
      {:ok,
       %{
         space: space,
         repo: repo,
         rev: rev,
         commit_cid: commit_cid,
         space_rev: space_rev,
         commit: commit,
         records: records,
         blobs: blobs
       }}
    else
      _ -> {:error, :invalid_archive}
    end
  end

  @doc """
  Encodes an `atproto-space-meta` archive.

  `space_info` needs a policy map and may carry a space revision and
  timestamps. Members accept `can_read`/`read` and `can_write`/`write`
  spellings. Writers may carry `commit_cbor`.
  """
  @spec encode_space_meta(map(), map(), [map()], [map()]) ::
          {:ok, binary()} | {:error, term()}
  def encode_space_meta(meta, space_info, members, writers \\ []) do
    with {:ok, space} <- string_field(meta, :space),
         {:ok, space_rev} <- optional_string_field(meta, :space_rev),
         {:ok, space_entry} <- space_entry(space_info),
         {:ok, member_entries} <- member_entries(members),
         {:ok, writer_entries} <- writer_entries(writers) do
      header =
        %{"profile" => meta_profile(), "version" => 1, "space" => space}
        |> maybe_put("spaceRev", space_rev)

      encode(header, [space_entry | member_entries ++ writer_entries])
    else
      _ -> {:error, :invalid_archive}
    end
  end

  @doc """
  Decodes an `atproto-space-meta` archive into its space policy, members and
  writers.
  """
  @spec decode_space_meta(binary(), keyword()) ::
          {:ok,
           %{
             space: String.t(),
             space_rev: String.t() | nil,
             space_info: map(),
             members: [map()],
             writers: [map()]
           }}
          | {:error, :invalid_archive}
  def decode_space_meta(binary, opts \\ []) do
    with {:ok, %{header: header, entries: entries}} <- decode(binary, opts),
         :ok <- check_profile(header, meta_profile(), 1),
         {:ok, space} <- header_string(header, "space"),
         {:ok, space_rev} <- header_optional_string(header, "spaceRev"),
         {:ok, {space_info, members, writers}} <- collect_meta_entries(entries),
         true <- space_info != nil do
      {:ok,
       %{
         space: space,
         space_rev: space_rev,
         space_info: space_info,
         members: members,
         writers: writers
       }}
    else
      _ -> {:error, :invalid_archive}
    end
  end

  # Framing

  defp encode_frame(term) do
    payload = CBOR.encode(term)

    if byte_size(payload) > @max_frame_bytes do
      {:error, :frame_too_large}
    else
      {:ok, IO.iodata_to_binary([Varint.encode(byte_size(payload)), payload])}
    end
  rescue
    _ -> {:error, :invalid_entry}
  end

  defp encode_frame!(term) do
    case encode_frame(term) do
      {:ok, frame} -> frame
      {:error, reason} -> raise ArgumentError, "invalid STAR entry: #{inspect(reason)}"
    end
  end

  defp encode_entries(entries) do
    entries
    |> Enum.to_list()
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case encode_frame(entry) do
        {:ok, frame} -> {:cont, {:ok, [frame | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, frames} -> {:ok, Enum.reverse(frames)}
      error -> error
    end
  rescue
    _ -> {:error, :invalid_entries}
  end

  defp parse_header(<<@magic, rest::binary>>, max_frame_bytes) do
    with {:ok, header, tail} <- decode_frame(rest, max_frame_bytes),
         {:ok, header} <- validate_header(header) do
      {:ok, header, tail}
    else
      _ -> {:error, :invalid_archive}
    end
  end

  defp parse_header(_binary, _max_frame_bytes), do: {:error, :invalid_archive}

  defp decode_frame(binary, max_frame_bytes) do
    with {:ok, length, rest} <- decode_varint(binary),
         true <- length <= max_frame_bytes,
         {:ok, payload, tail} <- take_payload(rest, length),
         {:ok, term} <- decode_map(payload) do
      {:ok, term, tail}
    else
      _ -> {:error, :invalid_archive}
    end
  end

  defp take_payload(rest, length) do
    case rest do
      <<payload::binary-size(^length), tail::binary>> -> {:ok, payload, tail}
      _ -> :error
    end
  end

  defp decode_map(payload) do
    case CBOR.decode!(payload) do
      map when is_map(map) -> {:ok, map}
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp decode_varint(binary) do
    case decode_varint_bytes(binary, 0, 0, 0) do
      {:ok, value, consumed, rest} ->
        <<prefix::binary-size(^consumed), _::binary>> = binary

        if value <= @max_uint64 and Varint.encode(value) == prefix do
          {:ok, value, rest}
        else
          :error
        end

      :error ->
        :error
    end
  end

  defp decode_varint_bytes(<<byte, rest::binary>>, acc, shift, count) when count < 10 do
    value = acc ||| (byte &&& 0x7F) <<< shift

    if byte < 0x80 do
      {:ok, value, count + 1, rest}
    else
      decode_varint_bytes(rest, value, shift + 7, count + 1)
    end
  end

  defp decode_varint_bytes(_binary, _acc, _shift, _count), do: :error

  defp collect_frames(<<>>, _max_frame_bytes, acc), do: {:ok, Enum.reverse(acc)}

  defp collect_frames(binary, max_frame_bytes, acc) do
    case decode_frame(binary, max_frame_bytes) do
      {:ok, entry, rest} -> collect_frames(rest, max_frame_bytes, [entry | acc])
      {:error, :invalid_archive} -> {:error, :invalid_archive}
    end
  end

  defp entry_stream(rest, max_frame_bytes) do
    Stream.unfold(rest, fn
      "" ->
        nil

      :halt ->
        nil

      binary ->
        case decode_frame(binary, max_frame_bytes) do
          {:ok, entry, tail} -> {{:ok, entry}, tail}
          {:error, :invalid_archive} -> {{:error, :invalid_archive}, :halt}
        end
    end)
  end

  defp max_frame_bytes(opts) when is_list(opts) do
    case Keyword.get(opts, :max_frame_bytes, @max_frame_bytes) do
      value when is_integer(value) and value >= 0 -> value
      _ -> @max_frame_bytes
    end
  end

  defp max_frame_bytes(_opts), do: @max_frame_bytes

  defp normalize_header(header) when is_map(header) do
    header = Map.put_new(header, "version", 1)

    case validate_header(header) do
      {:ok, header} -> {:ok, header}
      :error -> {:error, :invalid_header}
    end
  end

  defp normalize_header(_header), do: {:error, :invalid_header}

  defp validate_header(%{"profile" => profile, "version" => version} = header)
       when is_binary(profile) and is_integer(version) and version > 0 do
    {:ok, header}
  end

  defp validate_header(_header), do: :error

  # Space repo profile

  defp commit_entry(nil), do: {:ok, nil}

  defp commit_entry(commit) when is_map(commit) do
    with {:ok, cid} <- string_field(commit, :cid),
         {:ok, cbor} <- bytes_field(commit, :cbor) do
      {:ok, %{"type" => "commit", "cid" => cid, "cbor" => %CBOR.Bytes{data: cbor}}}
    else
      _ -> :error
    end
  end

  defp commit_entry(_commit), do: :error

  defp record_entries(records) when is_list(records) do
    to_entries(records, &record_entry/1)
  end

  defp record_entries(_records), do: :error

  defp record_entry(record) when is_map(record) do
    with {:ok, collection} <- string_field(record, :collection),
         {:ok, rkey} <- string_field(record, :rkey),
         {:ok, cid} <- string_field(record, :cid),
         {:ok, rev} <- optional_string_field(record, :rev),
         {:ok, cbor} <- bytes_field(record, :value_cbor) do
      {:ok,
       %{
         "type" => "record",
         "collection" => collection,
         "rkey" => rkey,
         "cid" => cid,
         "rev" => rev,
         "cbor" => %CBOR.Bytes{data: cbor}
       }}
    else
      _ -> :error
    end
  end

  defp record_entry(_record), do: :error

  defp blob_entries(blobs) when is_list(blobs) do
    to_entries(blobs, &blob_entry/1)
  end

  defp blob_entries(_blobs), do: :error

  defp blob_entry(blob) when is_map(blob) do
    with {:ok, cid} <- string_field(blob, :cid),
         {:ok, bytes} <- bytes_field(blob, :bytes),
         {:ok, mime_type} <- string_field(blob, :mime_type) do
      {:ok,
       %{
         "type" => "blob",
         "cid" => cid,
         "mimeType" => mime_type,
         "bytes" => %CBOR.Bytes{data: bytes}
       }}
    else
      _ -> :error
    end
  end

  defp blob_entry(_blob), do: :error

  defp collect_repo_entries(entries) do
    entries
    |> Enum.reduce_while({:ok, {nil, [], []}}, fn entry, {:ok, {commit, records, blobs}} ->
      case entry do
        %{"type" => "commit"} ->
          case decode_commit_entry(entry) do
            {:ok, commit} -> {:cont, {:ok, {commit, records, blobs}}}
            :error -> {:halt, :error}
          end

        %{"type" => "record"} ->
          case decode_record_entry(entry) do
            {:ok, record} -> {:cont, {:ok, {commit, [record | records], blobs}}}
            :error -> {:halt, :error}
          end

        %{"type" => "blob"} ->
          case decode_blob_entry(entry) do
            {:ok, blob} -> {:cont, {:ok, {commit, records, [blob | blobs]}}}
            :error -> {:halt, :error}
          end

        %{"type" => _unknown} ->
          {:cont, {:ok, {commit, records, blobs}}}

        _other ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, {commit, records, blobs}} ->
        {:ok, {commit, Enum.reverse(records), Enum.reverse(blobs)}}

      :error ->
        :error
    end
  end

  defp decode_commit_entry(entry) do
    with {:ok, cid} <- entry_string(entry, "cid"),
         {:ok, cbor} <- entry_bytes(entry, "cbor") do
      {:ok, %{cid: cid, cbor: cbor}}
    else
      _ -> :error
    end
  end

  defp decode_record_entry(entry) do
    with {:ok, collection} <- entry_string(entry, "collection"),
         {:ok, rkey} <- entry_string(entry, "rkey"),
         {:ok, cid} <- entry_string(entry, "cid"),
         {:ok, rev} <- entry_optional_string(entry, "rev"),
         {:ok, cbor} <- entry_bytes(entry, "cbor") do
      {:ok,
       %{
         collection: collection,
         rkey: rkey,
         cid: cid,
         rev: rev,
         value_cbor: cbor
       }}
    else
      _ -> :error
    end
  end

  defp decode_blob_entry(entry) do
    with {:ok, cid} <- entry_string(entry, "cid"),
         {:ok, mime_type} <- entry_string(entry, "mimeType"),
         {:ok, bytes} <- entry_bytes(entry, "bytes") do
      {:ok, %{cid: cid, mime_type: mime_type, bytes: bytes}}
    else
      _ -> :error
    end
  end

  # Space meta profile

  defp space_entry(space_info) when is_map(space_info) do
    with {:ok, policy} <- map_field(space_info, :policy),
         {:ok, space_rev} <- optional_string_field(space_info, :space_rev),
         {:ok, created_at} <- optional_string_field(space_info, :created_at),
         {:ok, updated_at} <- optional_string_field(space_info, :updated_at) do
      {:ok,
       %{
         "type" => "space",
         "policy" => policy,
         "spaceRev" => space_rev,
         "createdAt" => created_at,
         "updatedAt" => updated_at
       }}
    else
      _ -> :error
    end
  end

  defp space_entry(_space_info), do: :error

  defp member_entries(members) when is_list(members) do
    to_entries(members, &member_entry/1)
  end

  defp member_entries(_members), do: :error

  defp member_entry(member) when is_map(member) do
    with {:ok, did} <- string_field(member, :did),
         {:ok, read} <- boolean(first_field(member, [:can_read, :read], false)),
         {:ok, write} <- boolean(first_field(member, [:can_write, :write], false)),
         {:ok, admin} <- boolean(first_field(member, [:can_admin, :admin], false)) do
      {:ok,
       %{
         "type" => "member",
         "did" => did,
         "read" => read,
         "write" => write,
         "admin" => admin
       }}
    else
      _ -> :error
    end
  end

  defp member_entry(_member), do: :error

  defp writer_entries(writers) when is_list(writers) do
    to_entries(writers, &writer_entry/1)
  end

  defp writer_entries(_writers), do: :error

  defp writer_entry(writer) when is_map(writer) do
    with {:ok, repo} <- string_field_any(writer, [:writer_did, :repo]),
         {:ok, rev} <- optional_string_field(writer, :rev),
         {:ok, space_rev} <- optional_string_field(writer, :space_rev),
         {:ok, commit_cid} <- optional_string_field(writer, :commit_cid),
         {:ok, commit_cbor} <- optional_bytes_field(writer, :commit_cbor) do
      entry = %{
        "type" => "writer",
        "repo" => repo,
        "rev" => rev,
        "spaceRev" => space_rev,
        "commitCid" => commit_cid
      }

      {:ok, maybe_put(entry, "commitCbor", commit_cbor)}
    else
      _ -> :error
    end
  end

  defp writer_entry(_writer), do: :error

  defp collect_meta_entries(entries) do
    entries
    |> Enum.reduce_while({:ok, {nil, [], []}}, fn entry, {:ok, {space_info, members, writers}} ->
      case entry do
        %{"type" => "space"} ->
          case decode_space_entry(entry) do
            {:ok, space_info} -> {:cont, {:ok, {space_info, members, writers}}}
            :error -> {:halt, :error}
          end

        %{"type" => "member"} ->
          case decode_member_entry(entry) do
            {:ok, member} -> {:cont, {:ok, {space_info, [member | members], writers}}}
            :error -> {:halt, :error}
          end

        %{"type" => "writer"} ->
          case decode_writer_entry(entry) do
            {:ok, writer} -> {:cont, {:ok, {space_info, members, [writer | writers]}}}
            :error -> {:halt, :error}
          end

        %{"type" => _unknown} ->
          {:cont, {:ok, {space_info, members, writers}}}

        _other ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, {space_info, members, writers}} ->
        {:ok, {space_info, Enum.reverse(members), Enum.reverse(writers)}}

      :error ->
        :error
    end
  end

  defp decode_space_entry(entry) do
    with %{"policy" => policy} when is_map(policy) <- entry,
         {:ok, space_rev} <- entry_optional_string(entry, "spaceRev"),
         {:ok, created_at} <- entry_optional_string(entry, "createdAt"),
         {:ok, updated_at} <- entry_optional_string(entry, "updatedAt") do
      {:ok,
       %{
         policy: policy,
         space_rev: space_rev,
         created_at: created_at,
         updated_at: updated_at
       }}
    else
      _ -> :error
    end
  end

  defp decode_member_entry(entry) do
    with {:ok, did} <- entry_string(entry, "did"),
         {:ok, read} <- entry_boolean(entry, "read"),
         {:ok, write} <- entry_boolean(entry, "write"),
         {:ok, admin} <- entry_boolean(entry, "admin", false) do
      {:ok, %{did: did, can_read: read, can_write: write, can_admin: admin}}
    else
      _ -> :error
    end
  end

  defp decode_writer_entry(entry) do
    with {:ok, repo} <- entry_string(entry, "repo"),
         {:ok, rev} <- entry_optional_string(entry, "rev"),
         {:ok, space_rev} <- entry_optional_string(entry, "spaceRev"),
         {:ok, commit_cid} <- entry_optional_string(entry, "commitCid"),
         {:ok, commit_cbor} <- entry_optional_bytes(entry, "commitCbor") do
      writer = %{
        writer_did: repo,
        rev: rev,
        space_rev: space_rev,
        commit_cid: commit_cid
      }

      {:ok, maybe_put(writer, :commit_cbor, commit_cbor)}
    else
      _ -> :error
    end
  end

  # Field access, accepting atom keys on the caller side and string keys on
  # the wire side.

  defp fetch_field(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(map, Atom.to_string(key))
    end
  end

  defp fetch_field(_map, _key), do: :error

  defp field(map, key, default \\ nil) do
    case fetch_field(map, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  defp first_field(map, keys, default) do
    case Enum.find_value(keys, :error, fn key ->
           case fetch_field(map, key) do
             {:ok, value} -> {:ok, value}
             :error -> nil
           end
         end) do
      {:ok, value} -> value
      :error -> default
    end
  end

  defp string_field(map, key) do
    case field(map, key) do
      value when is_binary(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp string_field_any(map, keys) do
    case first_field(map, keys, :missing) do
      value when is_binary(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp optional_string_field(map, key) do
    case field(map, key) do
      nil -> {:ok, nil}
      value when is_binary(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp map_field(map, key) do
    case field(map, key) do
      value when is_map(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp bytes_field(map, key) do
    case field(map, key) do
      %CBOR.Bytes{data: data} when is_binary(data) -> {:ok, data}
      data when is_binary(data) -> {:ok, data}
      _ -> :error
    end
  end

  defp optional_bytes_field(map, key) do
    case field(map, key) do
      nil -> {:ok, nil}
      %CBOR.Bytes{data: data} when is_binary(data) -> {:ok, data}
      data when is_binary(data) -> {:ok, data}
      _ -> :error
    end
  end

  defp boolean(value) when is_boolean(value), do: {:ok, value}
  defp boolean(_value), do: :error

  # Header-side access is exact: the wire format uses string keys throughout.

  defp header_string(header, key) do
    case Map.fetch(header, key) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp header_optional_string(header, key) do
    case Map.fetch(header, key) do
      {:ok, nil} -> {:ok, nil}
      {:ok, value} when is_binary(value) -> {:ok, value}
      :error -> {:ok, nil}
      _ -> :error
    end
  end

  defp entry_string(entry, key) do
    case Map.fetch(entry, key) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp entry_optional_string(entry, key) do
    case Map.fetch(entry, key) do
      {:ok, nil} -> {:ok, nil}
      {:ok, value} when is_binary(value) -> {:ok, value}
      :error -> {:ok, nil}
      _ -> :error
    end
  end

  defp entry_bytes(entry, key) do
    case Map.fetch(entry, key) do
      {:ok, %CBOR.Bytes{data: data}} when is_binary(data) -> {:ok, data}
      {:ok, data} when is_binary(data) -> {:ok, data}
      _ -> :error
    end
  end

  defp entry_optional_bytes(entry, key) do
    case Map.fetch(entry, key) do
      :error -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, %CBOR.Bytes{data: data}} when is_binary(data) -> {:ok, data}
      {:ok, data} when is_binary(data) -> {:ok, data}
      _ -> :error
    end
  end

  defp entry_boolean(entry, key, default \\ false)

  defp entry_boolean(entry, key, default) do
    case Map.fetch(entry, key) do
      {:ok, value} when is_boolean(value) -> {:ok, value}
      :error -> {:ok, default}
      _ -> :error
    end
  end

  defp check_profile(header, profile, version) do
    if header["profile"] == profile and header["version"] == version do
      :ok
    else
      :error
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_prepend(nil, list), do: list
  defp maybe_prepend(entry, list), do: [entry | list]

  defp to_entries(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      :error -> :error
    end
  end
end
