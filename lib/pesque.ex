defmodule Pesque do
  @moduledoc "Top-level accessors for server-wide configuration."

  @doc "The application version, or \"dev\" when it is not loaded from a release."
  def version do
    case Application.spec(:pesque, :vsn) do
      nil -> "dev"
      vsn -> to_string(vsn)
    end
  end

  @doc """
  The public base URL clients are told to reach this server at.

  This is derived from `url_scheme` and `hostname`: a public origin uses the
  scheme's default port, while a loopback or private hostname keeps the
  configured listening port. `port` itself is internal behind a proxy.
  """
  def base_url, do: Application.get_env(:pesque, :public_url, "http://localhost:4000")

  @doc "The PDS endpoint published in DID documents and PLC operations."
  def service_endpoint, do: base_url()

  @doc "Where the repo store, keys and database live. A relative path is relative to the cwd."
  def data_dir, do: Application.get_env(:pesque, :data_dir, "data")

  @doc "The DID mode: :single (one account, the server itself) or :multi (many accounts)."
  def mode, do: Application.get_env(:pesque, :mode, :single)

  @doc "The PLC directory base URL. Only read when an account is minted as did:plc."
  def plc_directory, do: Application.get_env(:pesque, :plc_directory, "https://plc.directory")

  @doc "Relay base URLs to ask for a crawl at boot. Empty means ask nobody."
  def crawlers, do: Application.get_env(:pesque, :crawlers, [])

  @doc "The host this server is reached at, from the configured hostname."
  def hostname, do: Application.get_env(:pesque, :hostname, "localhost")

  # Handles are case-insensitive and stored lowercase, so the domain they are
  # minted under is normalized once, here, for every reader. A lowercase read
  # (repo_did/1 downcases the query) cannot find a handle stored with capitals,
  # so a mixed-case domain would otherwise make its accounts unreachable.
  @doc "The domain accounts get handles under, lowercased. Defaults to the hostname."
  def handle_domain,
    do: Application.get_env(:pesque, :handle_domain, hostname()) |> String.downcase()

  @doc "All domains accounts can get handles under, lowercased and in configured order."
  def handle_domains do
    case Application.get_env(:pesque, :handle_domains) do
      domains when is_list(domains) and domains != [] -> Enum.map(domains, &String.downcase/1)
      _missing -> [handle_domain()]
    end
  end

  @doc """
  Whether the configured hostname is an IP literal rather than a DNS name.

  ATProto handles and did:web both resolve through DNS, so a server on a bare
  address is reachable but not resolvable: it can hold an account nothing else
  can look up. This is a warning, not a refusal, because localhost is also a
  name that does not federate and is the right default on a dev box.
  """
  def hostname_is_ip? do
    case :inet.parse_address(String.to_charlist(hostname())) do
      {:ok, _address} -> true
      {:error, _reason} -> false
    end
  end

  @doc "The port this process listens on. The advertised one is base_url/0's business."
  def port, do: Application.get_env(:pesque, :port, 4000)

  @doc "Whether self-service account creation is open or requires an invite."
  def registration, do: Application.get_env(:pesque, :registration, :closed)

  @doc """
  The largest blob uploadBlob accepts, in bytes.

  5 MiB by default, which is what the reference PDS advertises and what an
  operator sizing a disk budget expects to find. One number, read by both the
  upload path and describeServer, so the advertised cap cannot be a different
  cap from the enforced one.
  """
  def blob_max_bytes, do: Application.get_env(:pesque, :blob_max_bytes, 5 * 1024 * 1024)

  @doc """
  The largest repo importRepo accepts, in bytes.

  50 MiB by default, which is a whole repo rather than one record and still a
  number an operator can size against. A CAR is read into memory to be decoded,
  so this is the bound on what one authenticated import can make this server
  allocate, and it is configurable for the same reason the blob cap is.
  """
  def repo_import_max_bytes,
    do: Application.get_env(:pesque, :repo_import_max_bytes, 50 * 1024 * 1024)

  @doc "Maximum combined getBlocks payload size, 16 MiB by default."
  def sync_blocks_max_bytes,
    do: Application.get_env(:pesque, :sync_blocks_max_bytes, 16 * 1024 * 1024)

  @doc "Largest combined payload the firehose replays to one connection, 16 MiB by default."
  def firehose_replay_max_bytes,
    do: Application.get_env(:pesque, :firehose_replay_max_bytes, 16 * 1024 * 1024)

  @doc "Maximum pending live firehose frames per connection, 32 by default."
  def firehose_pending_frame_limit,
    do: Application.get_env(:pesque, :firehose_pending_frame_limit, 32)

  @doc "Maximum pending live firehose frame bytes per connection, 8 MiB by default."
  def firehose_pending_byte_limit,
    do: Application.get_env(:pesque, :firehose_pending_byte_limit, 8 * 1024 * 1024)

  @doc "Maximum new firehose connections from one IP per minute."
  def firehose_connection_rate_limit,
    do: Application.get_env(:pesque, :firehose_connection_rate_limit, 5)

  @doc "Maximum concurrent firehose connections from one IP."
  def firehose_ip_connection_limit,
    do: Application.get_env(:pesque, :firehose_ip_connection_limit, 4)

  @doc "Maximum concurrent firehose connections across the server."
  def firehose_global_connection_limit,
    do: Application.get_env(:pesque, :firehose_global_connection_limit, 8)

  @doc """
  The operator's privacy policy URL, or "" when none is configured.

  A self-hosted PDS has no policy of its own, so describeServer only advertises
  one the operator set. Empty means the links map omits the key.
  """
  def privacy_policy_url, do: Application.get_env(:pesque, :privacy_policy_url, "")

  @doc "The operator's terms of service URL, or \"\" when none is configured."
  def terms_of_service_url, do: Application.get_env(:pesque, :terms_of_service_url, "")

  @doc "Request timeout for a proxied call, in milliseconds."
  def proxy_timeout, do: Application.get_env(:pesque, :proxy_timeout, 15_000)

  @doc "Largest proxied response body accepted, in bytes."
  def proxy_response_limit,
    do: Application.get_env(:pesque, :proxy_response_limit, 8 * 1024 * 1024)

  @doc """
  The https base URL permission sets are fetched from when they are not
  vendored with the server, or nil to fetch nothing.

  A set named by an `include:` grant resolves from the vendored lexicons
  first; this is the fallback for one the server does not carry. With no
  aggregator, such a set is refused at PAR naming it, which is the default
  because the sets an atproto client asks for are vendored already and
  fetching from a host nobody chose is not a default anybody wants.
  """
  def lexicon_aggregator, do: Application.get_env(:pesque, :lexicon_aggregator)

  @doc "The configured default AppView did#serviceId for unproxied app.bsky calls, or nil."
  def default_appview, do: Application.get_env(:pesque, :default_appview)
end
