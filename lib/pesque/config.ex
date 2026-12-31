defmodule Pesque.Config do
  @moduledoc """
  The server's configuration file, and the only place server settings are read.

  The file is `key = value`, one per line, `#` for comments. `PDS_CONFIG`
  selects the path. The grammar and every value are refused when they cannot be
  read: an unknown key fails boot instead of configuring nothing.
  """

  @behaviour Config.Provider

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{
          url_scheme: :http | :https,
          hostname: String.t(),
          port: integer,
          data_dir: Path.t(),
          mode: :single | :multi,
          handle_domain: String.t(),
          handle_domains: list(String.t()),
          registration: :open | :closed,
          crawler: list(URI.t()),
          plc_directory: URI.t(),
          lexicon_aggregator: URI.t() | nil,
          default_appview: String.t() | nil,
          blob_upload_limit: integer,
          repo_import_limit: integer,
          sync_blocks_limit: integer,
          firehose_replay_limit: integer,
          firehose_pending_frame_limit: integer,
          firehose_pending_byte_limit: integer,
          firehose_connection_rate_limit: integer,
          firehose_ip_connection_limit: integer,
          firehose_global_connection_limit: integer,
          proxy_timeout: integer,
          proxy_response_limit: integer,
          admin_dids: list(String.t()) | nil,
          privacy_policy_url: URI.t() | nil,
          terms_of_service_url: URI.t() | nil,
          trusted_proxies: list(__MODULE__.TrustedProxy.entry()),
          email_delivery: :log | :smtp,
          email_from: String.t() | nil,
          smtp_host: String.t() | nil,
          smtp_port: integer,
          smtp_username: String.t() | nil,
          smtp_password: String.t() | nil,
          smtp_password_file: String.t() | nil,
          smtp_tls: :starttls | :tls | :never
        }

  @port_expectation "must be an integer between 1 and 65535"
  @host_expectation "is invalid"
  @email_expectation "must be an email address"
  @lexicon_expectation "must be an https URL or empty"
  @default_appview_expectation "must be a did#serviceId reference or empty"
  @default_trusted_proxies [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]
  @smtp_timeout 15_000
  @tls_versions [:"tlsv1.2", :"tlsv1.3"]

  @template """
  # pesque configuration. Full reference: docs/installation.md#configuration
  #
  # Public origin, behind your TLS proxy: scheme://hostname on 443/80.
  url_scheme = https
  hostname = pds.example.com

  # Port the process binds. Internal behind the proxy; not in the public URL.
  port = 4000

  # Directory holding the database, keys, blobs and secret.
  data_dir = /data

  # Defaults: one account, registration closed.
  # Use multi for multiple accounts or migration from another PDS.
  # mode = multi

  # Optional separate domains: alice.example.com or bob.example.net.
  # handle_domains = example.com, example.net

  # Optional relay announcements.
  # crawler = https://bsky.network

  # Optional reverse proxy IPs/CIDRs trusted for X-Forwarded-For (default: 127.0.0.1, ::1).
  # Uncomment when your proxy runs in another container or host (e.g. Docker Compose Caddy profile).
  # trusted_proxies = 127.0.0.1, ::1, 172.16.0.0/12
  """

  @required ~w(url_scheme hostname port data_dir)a

  @fields ~w(mode handle_domain handle_domains registration crawler plc_directory lexicon_aggregator default_appview blob_upload_limit repo_import_limit sync_blocks_limit firehose_replay_limit firehose_pending_frame_limit firehose_pending_byte_limit firehose_connection_rate_limit firehose_ip_connection_limit firehose_global_connection_limit proxy_timeout proxy_response_limit admin_dids privacy_policy_url terms_of_service_url trusted_proxies)a ++
            ~w(email_delivery email_from smtp_host smtp_port smtp_username smtp_password smtp_password_file smtp_tls)a ++
            @required

  @keys Enum.map(@fields, &to_string/1)

  embedded_schema do
    field :url_scheme, Ecto.Enum, values: ~w(http https)a
    field :hostname, :string
    field :port, :integer
    field :data_dir, :string
    field :mode, Ecto.Enum, values: ~w(single multi)a, default: :single
    field :handle_domain, :string
    field :handle_domains, {:array, :string}
    field :registration, Ecto.Enum, values: ~w(open closed)a, default: :closed
    field :crawler, {:array, __MODULE__.URI}, default: []
    field :plc_directory, __MODULE__.URI, default: "https://plc.directory"
    field :lexicon_aggregator, __MODULE__.URI
    field :default_appview, :string
    field :blob_upload_limit, :integer, default: 5_242_880
    field :repo_import_limit, :integer, default: 52_428_800
    field :sync_blocks_limit, :integer, default: 16_777_216
    field :firehose_replay_limit, :integer, default: 16_777_216
    field :firehose_pending_frame_limit, :integer, default: 32
    field :firehose_pending_byte_limit, :integer, default: 8_388_608
    field :firehose_connection_rate_limit, :integer, default: 5
    field :firehose_ip_connection_limit, :integer, default: 4
    field :firehose_global_connection_limit, :integer, default: 8
    field :proxy_timeout, :integer, default: 15_000
    field :proxy_response_limit, :integer, default: 8_388_608
    field :admin_dids, {:array, :string}, default: []
    field :privacy_policy_url, __MODULE__.URI
    field :terms_of_service_url, __MODULE__.URI
    field :trusted_proxies, {:array, __MODULE__.TrustedProxy}, default: @default_trusted_proxies
    field :email_delivery, Ecto.Enum, values: ~w(log smtp)a, default: :log
    field :email_from, :string
    field :smtp_host, :string
    field :smtp_port, :integer, default: 587
    field :smtp_username, :string
    field :smtp_password, :string
    field :smtp_password_file, :string
    field :smtp_tls, Ecto.Enum, values: ~w(starttls tls never)a, default: :starttls
  end

  @impl true
  def init(_opts), do: {:system, "PDS_CONFIG"}

  @impl true
  def load(config, {:system, name}) do
    path =
      case System.get_env(name) do
        path when path in [nil, ""] -> "pesque.conf"
        path -> path
      end

    settings = effective!(path)

    Config.Reader.merge(config, pesque: pesque_config(settings))
  end

  @doc "The config file path: `PDS_CONFIG`, or `pesque.conf` in the working directory."
  def path do
    case System.get_env("PDS_CONFIG") do
      path when path in [nil, ""] -> "pesque.conf"
      path -> path
    end
  end

  @doc "Parses the text into `%{key => {value, line}}`, or an error naming the line."
  def parse(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, &parse_entry/2)
    |> case do
      {:ok, entries} ->
        {:ok, Map.new(entries, fn {key, value, line} -> {key, {value, line}} end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_entry({line, number}, {:ok, entries}) do
    case parse_line(line) do
      :skip -> {:cont, {:ok, entries}}
      {:ok, key, value} -> add_entry(key, value, number, entries)
      {:error, reason} -> {:halt, {:error, {reason, number}}}
    end
  end

  defp add_entry(key, value, number, entries) do
    cond do
      key not in @keys ->
        {:halt, {:error, {:unknown_key, key, number}}}

      List.keymember?(entries, key, 0) ->
        {:halt, {:error, {:duplicate_key, key, number}}}

      true ->
        {:cont, {:ok, [{key, value, number} | entries]}}
    end
  end

  @doc "Reads and resolves the effective configuration."
  def effective(path \\ path()) do
    with {:ok, file} <- read(path), do: resolve(file)
  end

  @doc "Reads and resolves the effective configuration, raising on an invalid one."
  def effective!(path \\ path()) do
    case effective(path) do
      {:ok, settings} ->
        settings

      {:error, {:invalid, _path, _reason} = reason} ->
        raise Pesque.Config.Error, reason

      {:error, reason} ->
        raise Pesque.Config.Error, {:invalid, path, reason}
    end
  end

  @doc "The :pesque application configuration from the file, for source execution."
  def source_config!(path \\ path()) do
    path |> effective!() |> pesque_config()
  end

  @doc "The example configuration file, kept short on purpose."
  def template, do: @template

  @doc "The effective settings in display order."
  def settings(%__MODULE__{} = settings) do
    [
      url_scheme: to_string(settings.url_scheme),
      hostname: host(settings.hostname),
      port: settings.port,
      data_dir: settings.data_dir,
      public_url: origin(settings),
      mode: settings.mode,
      handle_domain: host(settings.handle_domain),
      handle_domains: Enum.map(settings.handle_domains, &host/1),
      registration: settings.registration,
      crawler: Enum.map(settings.crawler, &url/1),
      plc_directory: url(settings.plc_directory),
      lexicon_aggregator: url(settings.lexicon_aggregator),
      default_appview: settings.default_appview,
      blob_upload_limit: settings.blob_upload_limit,
      repo_import_limit: settings.repo_import_limit,
      sync_blocks_limit: settings.sync_blocks_limit,
      firehose_replay_limit: settings.firehose_replay_limit,
      firehose_pending_frame_limit: settings.firehose_pending_frame_limit,
      firehose_pending_byte_limit: settings.firehose_pending_byte_limit,
      firehose_connection_rate_limit: settings.firehose_connection_rate_limit,
      firehose_ip_connection_limit: settings.firehose_ip_connection_limit,
      firehose_global_connection_limit: settings.firehose_global_connection_limit,
      proxy_timeout: settings.proxy_timeout,
      proxy_response_limit: settings.proxy_response_limit,
      admin_dids: settings.admin_dids || [],
      privacy_policy_url: url(settings.privacy_policy_url),
      terms_of_service_url: url(settings.terms_of_service_url),
      trusted_proxies: Enum.map(settings.trusted_proxies, &__MODULE__.TrustedProxy.format/1),
      email_delivery: settings.email_delivery,
      email_from: settings.email_from,
      smtp_host: settings.smtp_host,
      smtp_port: settings.smtp_port,
      smtp_username: settings.smtp_username,
      smtp_password_file: settings.smtp_password_file,
      smtp_tls: settings.smtp_tls
    ]
  end

  defp resolve(file) do
    attrs =
      file
      |> Map.new(fn {key, {value, _line}} -> {key, value} end)
      |> split_list("crawler")
      |> split_list("handle_domains")
      |> split_list("admin_dids")
      |> split_list("trusted_proxies")

    changeset = changeset(attrs)

    case apply_action(changeset, :insert) do
      {:ok, settings} ->
        case load_smtp_password(settings) do
          {:ok, settings} -> {:ok, settings}
          {:error, errors} -> {:error, with_lines(errors, file)}
        end

      {:error, changeset} ->
        errors =
          changeset
          |> traverse_changeset_errors()
          |> with_lines(file)

        {:error, errors}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> parse(text)
      {:error, :enoent} -> {:error, {:missing_file, path}}
      {:error, reason} -> {:error, {:unreadable, path, reason}}
    end
  end

  defp split_list(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, value} when is_binary(value) ->
        Map.put(attrs, key, value |> String.split(",", trim: true) |> Enum.map(&String.trim/1))

      _other ->
        attrs
    end
  end

  defp with_lines(errors, file) do
    Map.new(errors, fn {key, message} ->
      case Map.get(file, to_string(key)) do
        {_value, line} -> {key, message <> " on line #{line}"}
        nil -> {key, message}
      end
    end)
  end

  defp load_smtp_password(%{smtp_password: password, smtp_password_file: path})
       when is_binary(password) and is_binary(path) do
    {:error, %{smtp_password_file: "cannot be combined with smtp_password"}}
  end

  defp load_smtp_password(%__MODULE__{smtp_password_file: path} = settings)
       when is_binary(path) do
    case File.read(path) do
      {:ok, contents} ->
        password = contents |> String.trim_trailing("\n") |> String.trim_trailing("\r")

        if password == "" do
          {:error, %{smtp_password_file: "must contain a password"}}
        else
          {:ok, %{settings | smtp_password: password}}
        end

      {:error, reason} ->
        {:error, %{smtp_password_file: "could not be read: #{:file.format_error(reason)}"}}
    end
  end

  defp load_smtp_password(settings), do: {:ok, settings}

  defp pesque_config(settings) do
    [
      {Pesque.Repo, repo_config(settings)},
      {PesqueWeb.Endpoint, endpoint_config(settings)}
    ] ++
      mailer_config(settings) ++
      [
        public_url: origin(settings),
        data_dir: settings.data_dir,
        hostname: host(settings.hostname),
        url_scheme: to_string(settings.url_scheme),
        port: settings.port,
        mode: settings.mode,
        handle_domain: host(settings.handle_domain),
        handle_domains: Enum.map(settings.handle_domains, &host/1),
        registration: settings.registration,
        plc_directory: url(settings.plc_directory),
        lexicon_aggregator: url(settings.lexicon_aggregator),
        default_appview: settings.default_appview,
        crawlers: Enum.map(settings.crawler, &url/1),
        blob_max_bytes: settings.blob_upload_limit,
        repo_import_max_bytes: settings.repo_import_limit,
        sync_blocks_max_bytes: settings.sync_blocks_limit,
        firehose_replay_max_bytes: settings.firehose_replay_limit,
        firehose_pending_frame_limit: settings.firehose_pending_frame_limit,
        firehose_pending_byte_limit: settings.firehose_pending_byte_limit,
        firehose_connection_rate_limit: settings.firehose_connection_rate_limit,
        firehose_ip_connection_limit: settings.firehose_ip_connection_limit,
        firehose_global_connection_limit: settings.firehose_global_connection_limit,
        proxy_timeout: settings.proxy_timeout,
        proxy_response_limit: settings.proxy_response_limit,
        privacy_policy_url: url(settings.privacy_policy_url) || "",
        terms_of_service_url: url(settings.terms_of_service_url) || "",
        admin_dids: settings.admin_dids || [],
        trusted_proxies: settings.trusted_proxies,
        email_delivery: settings.email_delivery,
        email_from: settings.email_from
      ]
  end

  defp mailer_config(%{email_delivery: :smtp} = settings) do
    [{Pesque.Mailer, smtp_config(settings)}]
  end

  defp mailer_config(_settings), do: []

  defp smtp_config(settings) do
    [
      adapter: Swoosh.Adapters.SMTP,
      relay: settings.smtp_host,
      port: settings.smtp_port,
      auth: smtp_auth(settings),
      retries: 1,
      timeout: @smtp_timeout
    ]
    |> put_optional(:username, settings.smtp_username)
    |> put_optional(:password, settings.smtp_password)
    |> smtp_security(settings.smtp_tls, settings.smtp_host)
  end

  # STARTTLS upgrades an ordinary connection, so ssl is off and tls is
  # mandatory. Implicit TLS starts encrypted, where gen_smtp reads the socket
  # options instead of tls_options.
  defp smtp_security(config, :starttls, host) do
    Keyword.merge(config, ssl: false, tls: :always, tls_options: tls_options(host))
  end

  defp smtp_security(config, :tls, host) do
    Keyword.merge(config, ssl: true, tls: :never, sockopts: tls_options(host))
  end

  defp smtp_auth(%{smtp_username: nil, smtp_password: nil}), do: :never
  defp smtp_auth(_settings), do: :always

  defp put_optional(config, _key, nil), do: config
  defp put_optional(config, _key, ""), do: config
  defp put_optional(config, key, value), do: Keyword.put(config, key, value)

  defp tls_options(host) do
    [
      versions: @tls_versions,
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: String.to_charlist(host),
      depth: 99,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]
  end

  defp repo_config(settings) do
    [database: Path.join(settings.data_dir, "pesque.db")]
  end

  defp endpoint_config(settings) do
    scheme = to_string(settings.url_scheme)
    host = host(settings.hostname)

    [
      http: [port: settings.port],
      url: [
        host: host,
        scheme: scheme,
        port: public_port(settings, scheme, host)
      ]
    ]
  end

  defp origin(settings) do
    scheme = to_string(settings.url_scheme)
    host = host(settings.hostname)
    port = public_port(settings, scheme, host)

    if port == URI.default_port(scheme) do
      "#{scheme}://#{host}"
    else
      "#{scheme}://#{host}:#{port}"
    end
  end

  # The listening port is internal when a proxy terminates TLS, so a public
  # host advertises the scheme's default port (443 or 80) instead. Loopback
  # and private hosts have no proxy to assume, so they keep the listening
  # port and source development works unchanged.
  defp public_port(settings, scheme, host) do
    if Pesque.Did.local_host?(host), do: settings.port, else: URI.default_port(scheme)
  end

  defp host(nil), do: nil
  defp host(""), do: nil
  defp host(host), do: host

  defp url(nil), do: nil
  defp url(%URI{} = uri), do: URI.to_string(uri)
  defp url(url), do: url

  defp changeset(%{} = attrs) do
    %__MODULE__{}
    |> cast(attrs, @fields)
    |> update_change(:hostname, &normalize_host/1)
    |> update_change(:handle_domain, &normalize_host/1)
    |> update_change(:handle_domains, &normalize_hosts/1)
    |> validate_change(:hostname, &validate_host/2)
    |> validate_change(:handle_domain, &validate_host/2)
    |> validate_change(:handle_domains, &validate_hosts/2)
    |> update_change(:lexicon_aggregator, &empty_to_nil/1)
    |> update_change(:default_appview, &empty_to_nil/1)
    |> validate_required(@required)
    |> validate_number(:port,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 65_535,
      message: @port_expectation
    )
    |> validate_number(:blob_upload_limit, greater_than: 0)
    |> validate_number(:repo_import_limit, greater_than: 0)
    |> validate_number(:sync_blocks_limit, greater_than: 0)
    |> validate_number(:firehose_replay_limit, greater_than: 0)
    |> validate_number(:firehose_pending_frame_limit, greater_than: 0)
    |> validate_number(:firehose_pending_byte_limit, greater_than: 0)
    |> validate_number(:firehose_connection_rate_limit, greater_than: 0)
    |> validate_number(:firehose_ip_connection_limit, greater_than: 0)
    |> validate_number(:firehose_global_connection_limit, greater_than: 0)
    |> validate_number(:proxy_timeout, greater_than: 0)
    |> validate_number(:proxy_response_limit, greater_than: 0)
    |> validate_number(:smtp_port,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 65_535,
      message: @port_expectation
    )
    |> validate_change(:email_from, &validate_email_from/2)
    |> validate_change(:smtp_tls, fn
      :smtp_tls, :never -> [smtp_tls: "must be starttls or tls"]
      _, _ -> []
    end)
    |> validate_smtp()
    |> validate_change(:lexicon_aggregator, fn
      _, nil -> []
      _, %URI{scheme: "https"} -> []
      _, _ -> [@lexicon_expectation]
    end)
    |> validate_change(:default_appview, &validate_default_appview/2)
    |> maybe_put_handle_domains()
  end

  defp validate_email_from(:email_from, address) do
    if Regex.match?(~r/^[^\s@]+@[^\s@]+$/, address) do
      []
    else
      [email_from: @email_expectation]
    end
  end

  defp validate_default_appview(_field, nil), do: []

  defp validate_default_appview(field, appview) do
    case Pesque.Entryway.Proxy.parse_header(appview) do
      {:ok, _} -> []
      {:error, _reason} -> [{field, @default_appview_expectation}]
    end
  end

  defp validate_smtp(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp validate_smtp(changeset) do
    if get_field(changeset, :email_delivery) == :smtp do
      validate_required(changeset, [:email_from, :smtp_host])
    else
      changeset
    end
  end

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(%URI{scheme: nil, host: nil, path: path}) when path in [nil, ""], do: nil
  defp empty_to_nil(uri), do: uri

  defp normalize_host(host) when is_binary(host) do
    case URI.new(host) do
      {:ok, %URI{host: parsed_host}} when is_binary(parsed_host) -> parsed_host
      {:ok, %URI{path: path}} when is_binary(path) -> path
      _result -> host
    end
  end

  defp validate_host(field, host) do
    case URI.new(host) do
      {:ok, _uri} -> []
      {:error, _reason} -> [{field, @host_expectation}]
    end
  end

  defp normalize_hosts(hosts) do
    hosts |> Enum.map(&(normalize_host(&1) |> String.downcase())) |> Enum.uniq()
  end

  defp validate_hosts(field, hosts) do
    case hosts do
      [] -> [{field, "must contain at least one domain"}]
      hosts -> Enum.flat_map(hosts, &validate_host(field, &1))
    end
  end

  defp maybe_put_handle_domains(%{valid?: false} = changeset), do: changeset

  defp maybe_put_handle_domains(%Ecto.Changeset{} = changeset) do
    hostname = get_change(changeset, :hostname)
    handle_domain = get_change(changeset, :handle_domain)
    handle_domains = get_change(changeset, :handle_domains)

    cond do
      is_list(handle_domains) and not is_nil(handle_domain) ->
        add_error(changeset, :handle_domains, "cannot be combined with handle_domain")

      is_list(handle_domains) ->
        put_change(changeset, :handle_domain, hd(handle_domains))

      is_binary(handle_domain) ->
        put_change(changeset, :handle_domains, [handle_domain])

      true ->
        changeset
        |> put_change(:handle_domain, hostname)
        |> put_change(:handle_domains, [hostname])
    end
  end

  defp traverse_changeset_errors(changeset) do
    traverse_errors(changeset, fn {msg, opts} ->
      msg = fold_error(msg, opts)

      type = Keyword.get(opts, :type)

      case type do
        nil ->
          msg

        {:parameterized, {Ecto.Enum, _}} ->
          msg <> ", expected one of [#{Enum.join(opts[:enum], ", ")}]"

        {:array, __MODULE__.TrustedProxy} ->
          msg <> ", expected IP addresses or CIDRs"

        {:array, __MODULE__.URI} ->
          msg <> ", expected URLs"

        {:array, inner} ->
          msg <> ", expected list of #{inner}"

        type ->
          msg <> ", expected #{type}"
      end
    end)
    |> Map.new(fn {k, v} -> {k, Enum.join(v, ", ")} end)
  end

  defp fold_error(msg, opts) do
    Enum.reduce(opts, msg, fn
      {_, {:parameterized, {Ecto.Enum, _}}}, acc ->
        acc

      {_, {:array, _}}, acc ->
        acc

      {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  defp parse_line(line) do
    case String.split(line, "=", parts: 2) do
      [key, value] ->
        case String.trim(key) do
          "default_appview" -> build("default_appview", String.trim(value))
          _other -> parse_line_comment(line)
        end

      [_no_equals] ->
        parse_line_comment(line)
    end
  end

  defp parse_line_comment(line) do
    [before | _comment] = String.split(line, "#", parts: 2)

    case String.split(before, "=", parts: 2) do
      [key, value] -> build(String.trim(key), String.trim(value))
      [_no_equals] -> if String.trim(before) == "", do: :skip, else: {:error, :invalid_line}
    end
  end

  defp build("", _value), do: {:error, :invalid_line}
  defp build(_key, ""), do: {:error, :missing_value}
  defp build(key, value), do: {:ok, key, value}

  @doc false
  def describe({:invalid, path, reason}),
    do: "config file #{path} is invalid:\n" <> describe(reason)

  def describe({:missing_file, path}),
    do: "config file #{path} does not exist; copy pesque.conf.example or set PDS_CONFIG"

  def describe({:unknown_key, key, line}),
    do: "unknown key #{inspect(key)} on line #{line}; see docs/installation.md#configuration"

  def describe({:duplicate_key, key, line}),
    do: "duplicate key #{inspect(key)} on line #{line}"

  def describe({:unreadable, path, reason}), do: "cannot read #{path}: #{inspect(reason)}"

  def describe(%{} = errors) do
    Enum.map_join(errors, "\n", fn {key, message} -> "#{key}: #{message}" end)
  end
end
