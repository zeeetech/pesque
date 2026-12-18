defmodule Pesque.OAuth.Fetch do
  @moduledoc """
  Fetching one JSON document over HTTPS, for a URL a stranger chose.

  This is more than a GET because of SSRF. The URL comes from a client_id, so
  an attacker picks the host, and an authorization server that will fetch any
  host a stranger names is a server that will fetch the cloud metadata address
  or a database on the same network. So the name is resolved before the
  request and every address it answers is refused when it lands anywhere
  private, loopback, link-local or otherwise unroutable.

  What that does not close: the name is resolved twice, once here and once when
  the connection is made, so a name whose answer changes between the two
  answers a checked address here and a private one there. Pinning the
  connection to the checked address closes it, and is not done here because
  httpc does not expose the resolved address to the TLS layer; a client library
  with a resolver hook would. Treat a resolvable client_id as a name this
  server will look up, not one it will refuse to look up twice.

  Two more gaps matter now that the entryway relies on this guard for a second
  caller. Response headers have no size cap: `max_header_size` is not available
  before OTP 29.0.6, and this server pins 28.1. And a response that declares no
  length is delimited by the connection closing, so the byte cap is the only
  bound on how much is read rather than a length the transport stops at.

  The rest of the hardening is ordinary: TLS verified, no redirect followed
  (a redirect is a second URL the attacker chose, and would skip the address
  check entirely), a short timeout, and a byte cap on the response.

  The raw send is `Pesque.HTTP.request/5`, the one outbound transport this
  server has, so this module is the scheme and address policy plus the
  interpretation of one response rather than a second transport. `:inets` and
  `:ssl` rather than a client library: it is OTP, and the request is one GET of
  one small JSON document.
  """

  alias Pesque.HTTP

  import Bitwise

  @connect_timeout 5_000
  @timeout 5_000

  # The default cap for request/5. Callers that know their own bound pass one;
  # this is what a request with none gets.
  @default_max_bytes 10 * 1024 * 1024

  @doc """
  Fetches `uri` and decodes it as a JSON object, capped at `max_bytes`.

  Answers {:ok, map} or {:error, reason}. Every failure is a reason rather
  than an exception: the URL came from a stranger, so every branch here is
  reachable with a crafted string.
  """
  def json(%URI{} = uri, max_bytes) do
    with :ok <- check_scheme(uri),
         :ok <- check_address(uri.host) do
      fetch_document(uri, max_bytes)
    end
  end

  @doc """
  Posts `body` as a JSON document to `uri`.

  Answers :ok on a 2xx and {:error, reason} otherwise. The scheme and address
  checks of json/2 are kept: the URL here is the PLC directory base from
  configuration rather than a stranger's string, but one outbound path with
  one set of rules is worth more than a second unchecked one.
  """
  def post_json(%URI{} = uri, body) do
    with :ok <- hardened(uri) do
      post(uri, JSON.encode!(body))
    end
  end

  @doc """
  Fetches `uri` with the same hardening as json/2 and answers the raw response.

  Answers {:ok, status, headers, body} or {:error, reason}. Unlike json/2 a
  status outside 2xx is a successful answer here: this is the primitive, and
  the caller decides what a status means. The body is capped at `max_bytes`.
  """
  def get(%URI{} = uri, max_bytes) do
    with :ok <- check_scheme(uri),
         :ok <- check_address(uri.host) do
      raw_get(uri, max_bytes)
    end
  end

  @doc """
  Makes one HTTP request with the same hardening as json/2 and answers the raw
  response.

  Answers `{:ok, status, headers, body}` or `{:error, reason}`. Like get/2, a
  status outside 2xx is a successful answer: the caller decides what a status
  means. `opts` carries `:max_bytes` (also handed to `:httpc` as
  `max_body_size`), `:connect_timeout` and `:timeout`. The body is capped both
  by `:httpc` and by a post-hoc byte-size check, so an answer that slips past
  the transport cap is still refused.
  """
  @spec request(URI.t(), :get | :post, [{String.t(), String.t()}], binary() | nil, keyword()) ::
          {:ok, non_neg_integer(), [{String.t(), String.t()}], binary()} | {:error, term()}
  def request(%URI{} = uri, method, headers, body, opts \\ []) do
    with :ok <- check_scheme(uri),
         :ok <- check_address(uri.host) do
      HTTP.request(
        uri,
        method,
        headers,
        body,
        Keyword.put_new(opts, :max_bytes, @default_max_bytes)
      )
    end
  end

  defp hardened(uri) do
    with :ok <- check_scheme(uri),
         :ok <- check_address(uri.host) do
      :ok
    else
      {:error, _reason} -> {:error, :plc_unreachable}
    end
  end

  defp post(uri, body) do
    case HTTP.request(uri, :post, [{"accept", "application/json"}], body,
           connect_timeout: @connect_timeout,
           timeout: @timeout
         ) do
      {:ok, status, _headers, _body} when status in 200..299 ->
        :ok

      {:ok, status, _headers, _body} ->
        {:error, {:plc_status, status}}

      {:error, reason} ->
        {:error, {:plc_unreachable, reason}}
    end
  end

  defp raw_get(uri, max_bytes) do
    case HTTP.request(uri, :get, [{"accept", "application/json"}], nil,
           connect_timeout: @connect_timeout,
           timeout: @timeout,
           max_bytes: max_bytes
         ) do
      {:ok, status, headers, body} ->
        {:ok, status, headers, body}

      {:error, :body_too_large} ->
        {:error, :client_metadata_too_large}

      {:error, reason} ->
        {:error, {:client_metadata_unreachable, reason}}
    end
  end

  defp fetch_document(uri, max_bytes) do
    case HTTP.request(uri, :get, [{"accept", "application/json"}], nil,
           connect_timeout: @connect_timeout,
           timeout: @timeout,
           max_bytes: max_bytes
         ) do
      {:ok, 200, _headers, body} ->
        decode(body, max_bytes)

      {:ok, status, _headers, _body} ->
        {:error, {:client_metadata_status, status}}

      {:error, :body_too_large} ->
        {:error, :client_metadata_too_large}

      {:error, reason} ->
        {:error, {:client_metadata_unreachable, reason}}
    end
  end

  defp decode(body, max_bytes) do
    if byte_size(body) > max_bytes do
      {:error, :client_metadata_too_large}
    else
      case JSON.decode(body) do
        {:ok, document} when is_map(document) -> {:ok, document}
        _ -> {:error, :invalid_client_metadata}
      end
    end
  end

  defp check_scheme(%URI{scheme: "https"}), do: :ok
  defp check_scheme(_uri), do: {:error, :invalid_client_id}

  @doc false
  def check_address(host, lookup_fn \\ &dns_lookup/2) do
    stripped = strip_ipv6_brackets(host)

    case parse_ip(stripped) do
      {:ok, address} ->
        if public_address?(address), do: :ok, else: {:error, :forbidden_address}

      :error ->
        host
        |> resolve(lookup_fn)
        |> check_resolved_addresses()
    end
  end

  defp resolve(host, lookup_fn) do
    lookup_fn.(host, :a) ++ lookup_fn.(host, :aaaa)
  end

  defp check_resolved_addresses([]),
    do: {:error, {:client_metadata_unreachable, :nxdomain}}

  defp check_resolved_addresses(addresses) do
    if Enum.all?(addresses, &public_address?/1) do
      :ok
    else
      {:error, :forbidden_address}
    end
  end

  defp strip_ipv6_brackets(host) when is_binary(host) do
    if String.starts_with?(host, "[") and String.ends_with?(host, "]") do
      String.slice(host, 1, byte_size(host) - 2)
    else
      host
    end
  end

  defp strip_ipv6_brackets(host), do: host

  defp parse_ip(host) when is_binary(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} -> {:ok, address}
      {:error, _reason} -> :error
    end
  end

  defp parse_ip(_host), do: :error

  # `:inet_res.lookup/3` answers address tuples for both query types.
  defp dns_lookup(host, type) do
    :inet_res.lookup(String.to_charlist(host), :in, type)
  rescue
    _ -> []
  end

  # Anything not routable on the public internet. A client metadata document is
  # published on the public web by definition, so a private answer to the name
  # means the name was chosen to reach something else.
  @doc false
  def public_address?(tuple) when is_tuple(tuple), do: public?(tuple)
  def public_address?(_address), do: false

  defp public?({0, _, _, _}), do: false
  defp public?({10, _, _, _}), do: false
  defp public?({100, a, _, _}) when a in 64..127, do: false
  defp public?({127, _, _, _}), do: false
  defp public?({169, 254, _, _}), do: false
  defp public?({172, a, _, _}) when a in 16..31, do: false
  defp public?({192, 0, 0, _}), do: false
  defp public?({192, 0, 2, _}), do: false
  defp public?({192, 168, _, _}), do: false
  defp public?({198, 18, _, _}), do: false
  defp public?({198, 51, 100, _}), do: false
  defp public?({203, 0, 113, _}), do: false
  defp public?({a, _, _, _}) when a >= 224, do: false
  defp public?({_, _, _, _}), do: true

  defp public?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp public?({0, 0, 0, 0, 0, 0, 0, 1}), do: false

  defp public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    public?({hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF})
  end

  defp public?({0x0064, 0xFF9B, 0, 0, 0, 0, _, _}), do: false
  defp public?({0x0064, 0xFF9B, 1, _, _, _, _, _}), do: false
  defp public?({0x0100, 0, 0, 0, _, _, _, _}), do: false
  defp public?({0x2001, 0x0DB8, _, _, _, _, _, _}), do: false
  defp public?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF, do: false
  defp public?({a, _, _, _, _, _, _, _}) when a in 0xFE80..0xFEBF, do: false
  defp public?({a, _, _, _, _, _, _, _}) when a in 0xFEC0..0xFEFF, do: false
  defp public?({a, _, _, _, _, _, _, _}) when a >= 0xFF00, do: false
  defp public?({_, _, _, _, _, _, _, _}), do: true
end
