defmodule Pesque.Space.Uri do
  @moduledoc """
  RFC 0016 ATProto Space URIs.

  A space URI addresses a space:
  `at:space/{spaceDid}/{spaceType}/{skey}`. A record URI also addresses a
  record inside that space:
  `at:space/{spaceDid}/{spaceType}/{skey}/{authorDid}/{collection}/{rkey}`.
  """

  import Kernel, except: [to_string: 1]

  @space_prefix "at:space"

  @did_regex ~r/^did:[a-z]+:[a-zA-Z0-9._:%-]*[a-zA-Z0-9._-]\z/
  @nsid_regex ~r/^[a-z]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+(\.[a-zA-Z][a-zA-Z0-9]{0,62})\z/
  @rkey_regex ~r/^[A-Za-z0-9._:~-]+\z/

  defstruct [:space_did, :space_type, :skey, :author_did, :collection, :rkey]

  @type t :: %__MODULE__{
          space_did: String.t(),
          space_type: String.t(),
          skey: String.t(),
          author_did: String.t() | nil,
          collection: String.t() | nil,
          rkey: String.t() | nil
        }

  @doc """
  Parses a space URI of the form `at:space/{spaceDid}/{spaceType}/{skey}`.
  """
  @spec parse_space(String.t()) :: {:ok, t()} | {:error, :invalid_space_uri}
  def parse_space(uri) when is_binary(uri) do
    case String.split(uri, "/", trim: false) do
      [@space_prefix, space_did, space_type, skey] ->
        build_space(space_did, space_type, skey)

      _ ->
        {:error, :invalid_space_uri}
    end
  end

  def parse_space(_uri), do: {:error, :invalid_space_uri}

  @doc """
  Parses a record URI of the form
  `at:space/{spaceDid}/{spaceType}/{skey}/{authorDid}/{collection}/{rkey}`.
  """
  @spec parse_record(String.t()) :: {:ok, t()} | {:error, :invalid_space_uri}
  def parse_record(uri) when is_binary(uri) do
    case String.split(uri, "/", trim: false) do
      [@space_prefix, space_did, space_type, skey, author_did, collection, rkey] ->
        build_record(space_did, space_type, skey, author_did, collection, rkey)

      _ ->
        {:error, :invalid_space_uri}
    end
  end

  def parse_record(_uri), do: {:error, :invalid_space_uri}

  @doc "Parses either a space URI or a record URI."
  @spec parse(String.t()) :: {:ok, t()} | {:error, :invalid_space_uri}
  def parse(uri) do
    case parse_space(uri) do
      {:ok, _} = result -> result
      {:error, :invalid_space_uri} -> parse_record(uri)
    end
  end

  @doc "Builds a space URI struct after validating its three components."
  @spec new(String.t(), String.t(), String.t()) :: {:ok, t()} | {:error, :invalid_space_uri}
  def new(space_did, space_type, skey) do
    build_space(space_did, space_type, skey)
  end

  @doc "Formats a space URI struct."
  @spec format_space(t()) :: String.t()
  def format_space(%__MODULE__{space_did: d, space_type: t, skey: k}) do
    "at:space/#{d}/#{t}/#{k}"
  end

  @doc "Formats a space URI from its components."
  @spec format_space(String.t(), String.t(), String.t()) :: String.t()
  def format_space(space_did, space_type, skey) do
    "at:space/#{space_did}/#{space_type}/#{skey}"
  end

  @doc "Formats a record URI struct."
  @spec format_record(t()) :: String.t()
  def format_record(%__MODULE__{
        space_did: d,
        space_type: t,
        skey: k,
        author_did: a,
        collection: c,
        rkey: r
      }) do
    "at:space/#{d}/#{t}/#{k}/#{a}/#{c}/#{r}"
  end

  @doc "Formats a record URI from its components."
  @spec format_record(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: String.t()
  def format_record(space_did, space_type, skey, author_did, collection, rkey) do
    "at:space/#{space_did}/#{space_type}/#{skey}/#{author_did}/#{collection}/#{rkey}"
  end

  @doc "Returns the canonical string form of a space or record URI struct."
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{author_did: nil} = uri), do: format_space(uri)
  def to_string(%__MODULE__{} = uri), do: format_record(uri)

  @doc "Returns true for a valid ATProto DID."
  @spec valid_did?(term()) :: boolean()
  def valid_did?(s) when is_binary(s) do
    byte_size(s) <= 2048 and Regex.match?(@did_regex, s)
  end

  def valid_did?(_s), do: false

  @doc "Returns true for a valid ATProto NSID."
  @spec valid_nsid?(term()) :: boolean()
  def valid_nsid?(s) when is_binary(s) do
    byte_size(s) <= 317 and Regex.match?(@nsid_regex, s) and valid_nsid_authority?(s)
  end

  def valid_nsid?(_s), do: false

  @doc "Returns true for a valid record key."
  @spec valid_rkey?(term()) :: boolean()
  def valid_rkey?(s) when is_binary(s) do
    byte_size(s) in 1..512 and s not in [".", ".."] and Regex.match?(@rkey_regex, s)
  end

  def valid_rkey?(_s), do: false

  @doc "Returns true for a valid space key. Space keys use record-key syntax."
  @spec valid_skey?(term()) :: boolean()
  def valid_skey?(s), do: valid_rkey?(s)

  defp valid_nsid_authority?(s) do
    case :binary.matches(s, ".") do
      [] ->
        false

      matches ->
        {last_dot, 1} = List.last(matches)
        last_dot <= 253
    end
  end

  defp build_space(space_did, space_type, skey) do
    if valid_did?(space_did) and valid_nsid?(space_type) and valid_skey?(skey) do
      {:ok, %__MODULE__{space_did: space_did, space_type: space_type, skey: skey}}
    else
      {:error, :invalid_space_uri}
    end
  end

  defp build_record(space_did, space_type, skey, author_did, collection, rkey) do
    if valid_did?(space_did) and valid_nsid?(space_type) and valid_skey?(skey) and
         valid_did?(author_did) and valid_nsid?(collection) and valid_rkey?(rkey) do
      {:ok,
       %__MODULE__{
         space_did: space_did,
         space_type: space_type,
         skey: skey,
         author_did: author_did,
         collection: collection,
         rkey: rkey
       }}
    else
      {:error, :invalid_space_uri}
    end
  end
end
