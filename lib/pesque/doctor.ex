defmodule Pesque.Doctor do
  @moduledoc """
  A local and federation health preflight.

  The default mode is deep: it checks the local installation, the data it can
  read, and the public identity and federation surfaces a peer needs. The
  `local: true` mode keeps only the checks that do not need a network, which
  is what an operator wants before starting a server or in a sealed
  environment.

  Every check is read-only. The checks answer a list of maps with a group,
  title, status, detail and optional hint; `checks/1` keeps the older
  three-tuple API, and `to_json/2` is the machine-readable form.

  The network and probe primitives are injectable through `opts`, so the
  logic can be exercised without a network. Their defaults are the real
  primitives.
  """

  import Ecto.Query, only: [from: 2]

  alias Pesque.Cli.Debug
  alias Pesque.Cli.Style
  alias Pesque.Control.Client
  alias Pesque.HandleResolver
  alias Pesque.HTTP
  alias Pesque.Identity
  alias Pesque.OAuth.Keys, as: OAuthKeys
  alias Pesque.Plc
  alias Pesque.Plc.Keys, as: PlcKeys
  alias Pesque.Repo
  alias Pesque.RepoStore
  alias Pesque.RepoStore.Blob
  alias Pesque.Storage
  alias Pesque.Storage.SQLite

  @section_headings %{
    local: "Local & runtime",
    integrity: "Data integrity",
    federation: "Public & OAuth",
    accounts: "Accounts & relays",
    relay: "Accounts & relays"
  }

  @oauth_hint "check public_url, url_scheme, and that your reverse proxy forwards " <>
                "/.well-known/oauth-* and /oauth/jwks.json to Pesque"

  @firehose_hint "ensure your reverse proxy forwards Upgrade and Connection headers for " <>
                   "/xrpc/com.atproto.sync.subscribeRepos"

  @missing_signing_hint "restore missing key files from backup before starting writes; " <>
                          "starting a repo without its key would mint an unpublished key"

  @handles_hint "set DNS TXT _atproto.<handle> or serve https://<handle>/.well-known/atproto-did " <>
                  "returning the account DID"

  @storage_fail_hint "fix the reported permissions or missing files, free disk space, and rerun pesque doctor"
  @storage_warn_hint "restrict group/other access (chmod 700 directories and chmod 600 private files)"
  @websocket_connect_timeout 5_000
  @websocket_status_line_limit 8_192

  @doc """
  Runs every applicable check and answers a list of detailed result maps.

  Groups are emitted in this order: `:local`, `:integrity`, `:federation`,
  `:accounts`, `:relay`. With `local: true`, only the first two groups run.
  """
  def detailed_checks(opts \\ []) do
    local? = Keyword.get(opts, :local, false) == true

    context =
      opts
      |> context()
      |> evaluate_live_status()

    local_and_integrity =
      local_checks(context) ++
        integrity_checks(context)

    if local? do
      local_and_integrity
    else
      local_and_integrity ++
        federation_checks(context) ++
        account_checks(context) ++
        relay_checks(context)
    end
  end

  @doc "The historical three-tuple view of `detailed_checks/1`."
  def checks(opts \\ []) do
    Enum.map(detailed_checks(opts), &{&1.status, &1.title, &1.detail})
  end

  @doc "The machine-readable doctor payload."
  def to_json(results, opts \\ []) do
    ok_count = Enum.count(results, &(&1.status == :ok))
    warn_count = Enum.count(results, &(&1.status == :warn))
    fail_count = Enum.count(results, &(&1.status == :fail))

    %{
      "doctor" => %{
        "ok" => fail_count == 0,
        "mode" => if(Keyword.get(opts, :local, false), do: "local", else: "deep"),
        "summary" => %{"ok" => ok_count, "warn" => warn_count, "fail" => fail_count},
        "checks" =>
          Enum.map(results, fn check ->
            %{
              "group" => Atom.to_string(check.group),
              "name" => check.title,
              "status" => Atom.to_string(check.status),
              "detail" => check.detail,
              "hint" => check.hint
            }
          end)
      }
    }
  end

  @doc """
  Runs the checks, prints them by section, and answers `:ok` or `:error`.
  """
  def run(opts \\ []) do
    results = detailed_checks(opts)

    IO.puts(
      Style.heading(
        if(Keyword.get(opts, :local, false), do: "Pesque doctor (local)", else: "Pesque doctor")
      )
    )

    IO.puts("")

    Enum.reduce(results, nil, fn check, previous_heading ->
      heading = Map.fetch!(@section_headings, check.group)

      if heading != previous_heading do
        if previous_heading != nil, do: IO.puts("")
        IO.puts(Style.heading(heading))
      end

      IO.puts("#{label(check.status)} #{check.title}: #{check.detail}")

      if check.hint != nil do
        IO.puts(Style.dim("       -> " <> check.hint))
      end

      heading
    end)

    failed = Enum.count(results, &(&1.status == :fail))
    warned = Enum.count(results, &(&1.status == :warn))

    IO.puts("")

    if failed > 0 do
      IO.puts(Style.fail("#{failed} check(s) failed#{warnings(warned)}."))
      :error
    else
      IO.puts(Style.ok("All checks passed#{warnings(warned)}."))
      :ok
    end
  end

  defp context(opts) do
    %{
      http: Keyword.get(opts, :http, &http_get/1),
      resolver: Keyword.get(opts, :resolver, &resolve/1),
      resolves: Keyword.get(opts, :resolves, &HandleResolver.resolves_to?/2),
      ws_probe: Keyword.get(opts, :ws_probe, &ws_upgrade_probe/1),
      plc_verify: Keyword.get(opts, :plc_verify, &Plc.verify_pds/1),
      live_status: Keyword.get(opts, :live_status, &default_live_status/0),
      db_probe: Keyword.get(opts, :db_probe, &default_db_probe/0),
      disk_free: Keyword.get(opts, :disk_free, &default_disk_free/1),
      perm_stat: Keyword.get(opts, :perm_stat, &File.stat/1)
    }
  end

  defp evaluate_live_status(context) do
    Debug.log("doctor live status probe")
    status = safe_call(context.live_status, [])
    Debug.log("doctor live status result: #{inspect(status)}")

    context
    |> Map.put(:live_status_probe, context.live_status)
    |> Map.put(:live_status, status)
  end

  defp local_checks(context) do
    [
      configuration_check(),
      config_file_check(),
      live_node_check(context.live_status),
      database_check(context.db_probe),
      storage_check(context.perm_stat, context.disk_free)
    ]
  end

  defp integrity_checks(context) do
    [
      account_keys_check(context.perm_stat),
      blobs_check()
    ]
  end

  defp federation_checks(context) do
    [
      dns_check(context.resolver),
      describe_check(context.http),
      did_document_check(context.http),
      oauth_metadata_check(context.http),
      firehose_check(context.ws_probe)
    ]
  end

  defp account_checks(context) do
    [
      handles_check(context.resolves),
      plc_directory_check(context.plc_verify)
    ]
  end

  defp relay_checks(context), do: [relay_check(context)]

  defp refresh_live_status(context) do
    Debug.log("doctor relay live status probe")
    status = safe_call(context.live_status_probe, [])
    Debug.log("doctor relay live status result: #{inspect(status)}")
    status
  end

  defp result(group, title, status, detail, hint \\ nil) do
    %{group: group, title: title, status: status, detail: detail, hint: hint}
  end

  defp configuration_check do
    detail =
      "mode=#{Pesque.mode()} hostname=#{Pesque.hostname()} " <>
        "base_url=#{Pesque.base_url()} handle=#{Identity.handle()} did=#{Identity.did()}"

    cond do
      Pesque.hostname_is_ip?() ->
        result(
          :local,
          "configuration",
          :warn,
          detail <> " (hostname is an IP literal; handles will not resolve)",
          "point a DNS name at this server and set hostname to that name"
        )

      public_http_url?() ->
        result(
          :local,
          "configuration",
          :warn,
          detail <>
            " (public_url uses http:// on a non-local host; OAuth and federation require https://)",
          "serve the public origin over TLS and set url_scheme = https"
        )

      true ->
        result(:local, "configuration", :ok, detail)
    end
  end

  defp public_http_url? do
    String.starts_with?(Pesque.base_url(), "http://") and
      case URI.parse(Pesque.base_url()) do
        %URI{host: host} when is_binary(host) -> host not in ["localhost", "127.0.0.1", "::1"]
        _other -> false
      end
  end

  defp config_file_check do
    path = Pesque.Config.path()

    case File.read(path) do
      {:ok, _text} ->
        result(
          :local,
          "config file",
          :ok,
          "#{path} is read; settings there are the server configuration"
        )

      {:error, :enoent} ->
        result(
          :local,
          "config file",
          :warn,
          "no file at #{path}; only the built-in defaults apply",
          "create a config file with pesque config template --out #{path}"
        )

      {:error, reason} ->
        result(:local, "config file", :fail, "cannot read #{path}: #{inspect(reason)}")
    end
  end

  defp live_node_check(status) do
    case status do
      {:ok, info} when is_map(info) ->
        result(
          :local,
          "live node",
          :ok,
          "control socket reachable (repo_servers=#{field(info, "repo_servers") || 0}, " <>
            "firehose_subscribers=#{field(info, "firehose_subscribers") || 0}, " <>
            "last_seq=#{field(info, "last_seq") || 0})"
        )

      {:error, :unavailable} ->
        result(
          :local,
          "live node",
          :warn,
          "live server control socket is not reachable; server may be stopped",
          "start the server if you expect it to be running"
        )

      {:ok, other} ->
        result(
          :local,
          "live node",
          :fail,
          "control socket returned an invalid status: #{inspect(other)}",
          "check server health and socket permissions at #{Client.socket_path()}"
        )

      {:error, reason} ->
        result(
          :local,
          "live node",
          :fail,
          "control socket error: #{inspect(reason)}",
          "check server health and socket permissions at #{Client.socket_path()}"
        )

      other ->
        result(
          :local,
          "live node",
          :fail,
          "control socket error: #{inspect(other)}",
          "check server health and socket permissions at #{Client.socket_path()}"
        )
    end
  end

  defp database_check(db_probe) do
    Debug.log("doctor database probe")
    status = safe_call(db_probe, [])
    Debug.log("doctor database result: #{inspect(status)}")

    case status do
      {:ok, detail} ->
        result(:local, "database", :ok, to_detail(detail, "sqlite ok"))

      {:warn, detail} ->
        result(:local, "database", :warn, to_detail(detail, "sqlite needs attention"))

      {:warn, detail, hint} ->
        result(:local, "database", :warn, to_detail(detail, "sqlite needs attention"), hint)

      {:fail, detail} ->
        result(:local, "database", :fail, to_detail(detail, "sqlite health check failed"))

      {:fail, detail, hint} ->
        result(:local, "database", :fail, to_detail(detail, "sqlite health check failed"), hint)

      {:error, reason} ->
        result(:local, "database", :fail, "database probe failed: #{inspect(reason)}")

      :ok ->
        result(:local, "database", :ok, "sqlite ok")

      :warn ->
        result(:local, "database", :warn, "sqlite needs attention")

      :fail ->
        result(:local, "database", :fail, "sqlite health check failed")

      %{status: status, detail: detail} = map ->
        database_check_result(status, detail, Map.get(map, :hint))

      other ->
        result(:local, "database", :fail, "database probe answered #{inspect(other)}")
    end
  end

  defp database_check_result(:ok, detail, hint),
    do: result(:local, "database", :ok, to_detail(detail, "sqlite ok"), hint)

  defp database_check_result(:warn, detail, hint),
    do: result(:local, "database", :warn, to_detail(detail, "sqlite needs attention"), hint)

  defp database_check_result(:fail, detail, hint),
    do: result(:local, "database", :fail, to_detail(detail, "sqlite health check failed"), hint)

  defp database_check_result(status, detail, hint),
    do:
      result(
        :local,
        "database",
        :fail,
        "#{status}: #{to_detail(detail, "sqlite health check failed")}",
        hint
      )

  defp storage_check(perm_stat, disk_free) do
    data_dir = Pesque.data_dir()
    keys_dir = Storage.keys_dir()
    socket_path = Client.socket_path()

    {problems, warnings} =
      Enum.reduce([data_dir, keys_dir], {[], []}, fn dir, {problems, warnings} ->
        case file_mode(perm_stat, dir) do
          {:ok, mode} ->
            if permissive_mode?(mode) do
              {problems ++ ["#{dir} is group/other accessible (mode #{mode_string(mode)})"],
               warnings}
            else
              {problems, warnings}
            end

          {:error, :enoent} ->
            {problems ++ ["#{dir} is missing"], warnings}

          {:error, reason} ->
            {problems ++ ["cannot stat #{dir}: #{inspect(reason)}"], warnings}
        end
      end)

    private_files = [
      Path.join(data_dir, "server.secret"),
      Pesque.Keys.path(Identity.did()),
      OAuthKeys.path()
    ]

    {problems, warnings} =
      Enum.reduce(private_files, {problems, warnings}, fn path, {problems, warnings} ->
        if File.exists?(path) do
          case file_mode(perm_stat, path) do
            {:ok, mode} ->
              if permissive_mode?(mode) do
                {problems,
                 warnings ++ ["#{path} is group/other accessible (mode #{mode_string(mode)})"]}
              else
                {problems, warnings}
              end

            {:error, :enoent} ->
              {problems ++ ["#{path} is missing"], warnings}

            {:error, reason} ->
              {problems ++ ["cannot stat #{path}: #{inspect(reason)}"], warnings}
          end
        else
          {problems ++ ["#{path} is missing"], warnings}
        end
      end)

    warnings =
      case file_mode(perm_stat, socket_path) do
        {:ok, mode} ->
          if permissive_mode?(mode),
            do:
              warnings ++ ["#{socket_path} is group/other accessible (mode #{mode_string(mode)})"],
            else: warnings

        {:error, :enoent} ->
          warnings

        {:error, reason} ->
          warnings ++ ["cannot stat #{socket_path}: #{inspect(reason)}"]
      end

    Debug.log("doctor disk free probe: #{data_dir}")
    disk = safe_call(disk_free, [data_dir])
    Debug.log("doctor disk free result: #{inspect(disk)}")
    {disk_problems, disk_warnings, disk_summary} = disk_state(disk)
    problems = problems ++ disk_problems
    warnings = warnings ++ disk_warnings

    cond do
      problems != [] ->
        result(
          :local,
          "storage & permissions",
          :fail,
          Enum.join(problems, "; "),
          @storage_fail_hint
        )

      warnings != [] ->
        result(
          :local,
          "storage & permissions",
          :warn,
          Enum.join(warnings, "; "),
          @storage_warn_hint
        )

      true ->
        result(
          :local,
          "storage & permissions",
          :ok,
          "data and key directories are private; required private files are present; #{disk_summary}"
        )
    end
  end

  defp disk_state({:ok, free_bytes, free_pct})
       when is_number(free_bytes) and is_number(free_pct) do
    free_bytes = trunc(free_bytes)
    free_pct = free_pct * 1.0
    summary = "#{format_bytes(free_bytes)} free (#{round(free_pct)}%)"

    cond do
      free_bytes < 64 * 1024 * 1024 ->
        {["only #{summary}, below the 64 MiB minimum"], [], summary}

      free_bytes < 512 * 1024 * 1024 or free_pct < 10 ->
        {[], ["low disk space: #{summary}"], summary}

      true ->
        {[], [], summary}
    end
  end

  defp disk_state({:error, reason}) do
    {["cannot read free disk space: #{inspect(reason)}"], [], "disk free space unknown"}
  end

  defp disk_state(other) do
    {["disk free probe answered #{inspect(other)}"], [], "disk free space unknown"}
  end

  defp default_db_probe do
    db_path = Repo.config()[:database] || Path.join(Pesque.data_dir(), "pesque.db")
    sandbox? = Repo.config()[:pool] == Ecto.Adapters.SQL.Sandbox

    with {:ok, journal_mode} <- sql_value("PRAGMA journal_mode"),
         {:ok, quick_check} <- sql_value("PRAGMA quick_check"),
         {:ok, migrations} <- migration_status() do
      pending =
        for {:down, version, name} <- migrations do
          {version, name}
        end

      write_result = write_probe(db_path, sandbox?)

      failures =
        []
        |> add_failure(
          quick_check != "ok",
          "quick_check returned #{inspect(quick_check)}"
        )
        |> add_failure(
          pending != [],
          "#{length(pending)} pending migration(s)#{migration_names(pending)}"
        )
        |> add_failure(
          match?({:error, _reason}, write_result),
          "write lock probe failed: #{write_error(write_result)}"
        )

      cond do
        failures != [] ->
          {:fail, Enum.join(failures, "; ")}

        journal_mode != "wal" and not sandbox? and not memory_database?(db_path) ->
          {:warn, "sqlite journal_mode=#{journal_mode}, expected wal"}

        true ->
          {:ok, "sqlite ok (journal_mode=#{journal_mode}, migrations up to date)"}
      end
    else
      {:error, reason} -> {:fail, "database probe failed: #{inspect(reason)}"}
    end
  rescue
    exception ->
      {:fail, "database probe failed: #{Exception.message(exception)}"}
  catch
    kind, reason ->
      {:fail, "database probe failed: #{inspect({kind, reason})}"}
  end

  defp sql_value(sql) do
    case Ecto.Adapters.SQL.query(Repo, sql, []) do
      {:ok, %{rows: [[value] | _rest]}} when value != nil -> {:ok, value}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:ok, result} -> {:error, {:unexpected_sql_result, result}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp migration_status do
    case Ecto.Migrator.migrations(Repo) do
      migrations when is_list(migrations) -> {:ok, migrations}
      {:ok, migrations} when is_list(migrations) -> {:ok, migrations}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_migrations_result, other}}
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp write_probe(_db_path, true) do
    case sql_value("SELECT 1") do
      {:ok, 1} -> :ok
      {:ok, other} -> {:error, {:unexpected_result, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_probe(db_path, false), do: SQLite.write_lock(db_path, 2_000)

  defp add_failure(failures, true, detail), do: failures ++ [detail]
  defp add_failure(failures, false, _detail), do: failures

  defp migration_names([]), do: ""

  defp migration_names(pending) do
    names =
      pending
      |> Enum.take(3)
      |> Enum.map_join(", ", fn {version, name} -> "#{version} #{name}" end)

    " (" <> names <> ")"
  end

  defp write_error({:error, reason}), do: inspect(reason)
  defp write_error(_other), do: "unknown error"

  defp memory_database?(db_path) do
    db_path = to_string(db_path)
    db_path == ":memory:" or String.starts_with?(db_path, "file::memory:") or db_path == ""
  end

  defp account_keys_check(perm_stat) do
    case safe_call(&RepoStore.list_users/0, []) do
      users when is_list(users) ->
        if users == [] do
          result(:integrity, "account keys", :ok, "no hosted accounts yet")
        else
          account_keys_result(users, perm_stat)
        end

      {:error, reason} ->
        result(
          :integrity,
          "account keys",
          :fail,
          "cannot read hosted accounts: #{inspect(reason)}"
        )

      other ->
        result(
          :integrity,
          "account keys",
          :fail,
          "cannot read hosted accounts: #{inspect(other)}"
        )
    end
  end

  defp account_keys_result(users, perm_stat) do
    inspected =
      Enum.flat_map(users, fn user ->
        [{user, :signing, Pesque.Keys.path(user.did)}] ++
          if(plc_user?(user), do: [{user, :rotation, PlcKeys.rotation_path(user.did)}], else: [])
      end)
      |> Enum.map(fn {user, kind, path} -> {user, kind, path, file_mode(perm_stat, path)} end)

    missing_signing =
      for {user, :signing, _path, {:error, :enoent}} <- inspected, do: user

    missing_rotation =
      for {user, :rotation, _path, {:error, :enoent}} <- inspected, do: user

    inspection_warnings =
      for {user, kind, path, {:error, reason}} <- inspected, reason != :enoent do
        "cannot inspect account #{kind} key for #{user.did} at #{path}: #{inspect(reason)}"
      end

    permissive =
      for {_user, _kind, path, {:ok, mode}} <- inspected, permissive_mode?(mode), do: {path, mode}

    warnings =
      []
      |> add_when(
        missing_rotation != [],
        "#{length(missing_rotation)} did:plc rotation key(s) missing on disk (e.g. " <>
          "#{sample_did(missing_rotation)})"
      )

    warnings = warnings ++ inspection_warnings

    warnings =
      if permissive != [] do
        {path, _mode} = hd(permissive)

        warnings ++
          [
            "#{length(permissive)} account key file(s) are group/other accessible (e.g. " <>
              "#{path})"
          ]
      else
        warnings
      end

    cond do
      missing_signing != [] ->
        detail =
          "#{length(missing_signing)} account signing key(s) missing on disk (e.g. " <>
            "#{sample_did(missing_signing)})"

        detail =
          if warnings == [], do: detail, else: detail <> "; " <> Enum.join(warnings, "; ")

        result(
          :integrity,
          "account keys",
          :fail,
          detail,
          @missing_signing_hint
        )

      warnings != [] ->
        result(
          :integrity,
          "account keys",
          :warn,
          Enum.join(warnings, "; "),
          "restore missing rotation keys from backup and chmod account key files to 600"
        )

      true ->
        result(
          :integrity,
          "account keys",
          :ok,
          "#{length(users)} account key(s) present and private"
        )
    end
  end

  defp add_when(items, true, item), do: items ++ [item]
  defp add_when(items, false, _item), do: items

  defp sample_did([%{did: did} | _rest]), do: did
  defp sample_did([%{"did" => did} | _rest]), do: did
  defp sample_did([_ | _rest]), do: "(unknown DID)"
  defp sample_did([]), do: "(none)"

  defp plc_user?(%{did: "did:plc:" <> _rest}), do: true
  defp plc_user?(_user), do: false

  defp blobs_check do
    case safe_call(fn -> Repo.all(from(b in Blob, select: {b.did, b.cid})) end, []) do
      [] ->
        result(:integrity, "blobs", :ok, "no blobs stored")

      blobs when is_list(blobs) ->
        missing =
          Enum.reject(blobs, fn {did, cid} ->
            File.exists?(Path.join([Storage.blobs_dir(), Storage.digest_name(did), cid]))
          end)

        case missing do
          [] ->
            result(:integrity, "blobs", :ok, "#{length(blobs)} blob file(s) verified on disk")

          _missing ->
            {_did, first_cid} = hd(missing)

            result(
              :integrity,
              "blobs",
              :fail,
              "#{length(missing)} of #{length(blobs)} blob file(s) missing on disk (e.g. #{first_cid})",
              "restore missing blob files from backup"
            )
        end

      {:error, reason} ->
        result(:integrity, "blobs", :fail, "cannot read blobs: #{inspect(reason)}")

      other ->
        result(:integrity, "blobs", :fail, "blob query answered #{inspect(other)}")
    end
  end

  defp dns_check(resolver) do
    host = Pesque.hostname()

    cond do
      Pesque.hostname_is_ip?() ->
        result(
          :federation,
          "dns",
          :fail,
          "#{host} is an IP literal, not a DNS name",
          "point an A or AAAA record at this server and use that DNS name as hostname"
        )

      host == "localhost" ->
        result(
          :federation,
          "dns",
          :warn,
          "hostname is localhost; nothing outside this machine can resolve it",
          "use a public DNS name with an A or AAAA record before going live"
        )

      true ->
        Debug.log("doctor dns probe: #{host}")
        resolution = safe_call(resolver, [host])
        Debug.log("doctor dns result: #{inspect(resolution)}")

        case resolution do
          {:ok, addresses} when is_list(addresses) and addresses != [] ->
            result(
              :federation,
              "dns",
              :ok,
              "#{host} -> #{Enum.map_join(addresses, ", ", &to_string/1)}"
            )

          _other ->
            result(
              :federation,
              "dns",
              :fail,
              "#{host} does not resolve to an A or AAAA record",
              "point an A or AAAA record at this server"
            )
        end
    end
  end

  defp describe_check(http) do
    url = Pesque.base_url() <> "/xrpc/com.atproto.server.describeServer"

    with {:ok, 200, body} <- fetch(http, url),
         {:ok, %{"did" => did}} <- JSON.decode(body) do
      if did == Identity.did() do
        result(:federation, "describeServer", :ok, "#{url} answers did=#{did}")
      else
        result(
          :federation,
          "describeServer",
          :fail,
          "#{url} answers did=#{inspect(did)}, expected #{Identity.did()}",
          "check the proxy forwards to the server and that hostname and url_scheme are the origin clients use"
        )
      end
    else
      {:ok, status, _body} ->
        result(
          :federation,
          "describeServer",
          :fail,
          "#{url} answered HTTP #{status}",
          "check the proxy forwards to the server and that hostname and url_scheme are the origin clients use"
        )

      {:error, reason} ->
        result(
          :federation,
          "describeServer",
          :fail,
          "#{url} could not be reached: #{inspect(reason)}",
          "check the proxy forwards to the server and that hostname and url_scheme are the origin clients use"
        )

      _other ->
        result(
          :federation,
          "describeServer",
          :fail,
          "#{url} answered something that is not a JSON object",
          "check the proxy forwards to the server and that hostname and url_scheme are the origin clients use"
        )
    end
  end

  defp did_document_check(http) do
    check_document(http, Pesque.base_url() <> "/.well-known/did.json", "did document")
  end

  defp check_document(http, url, title) do
    with {:ok, 200, body} <- fetch(http, url),
         {:ok, document} <- JSON.decode(body) do
      published = published_key(document)

      if published == Identity.public_key_multibase() do
        result(:federation, title, :ok, "#{url} publishes the server key")
      else
        result(
          :federation,
          title,
          :fail,
          "#{url} publishes #{inspect(published)}, expected #{inspect(Identity.public_key_multibase())}",
          "the domain publishes a different key; restart the server and check hostname"
        )
      end
    else
      {:ok, status, _body} ->
        result(:federation, title, :fail, "#{url} answered HTTP #{status}")

      {:error, reason} ->
        result(:federation, title, :fail, "#{url} could not be reached: #{inspect(reason)}")

      _other ->
        result(:federation, title, :fail, "#{url} answered something that is not a JSON object")
    end
  end

  defp oauth_metadata_check(http) do
    base = Pesque.base_url()

    case safe_call(&OAuthKeys.kid/0, []) do
      expected_kid when is_binary(expected_kid) ->
        failures =
          [
            oauth_authorization_server(http, base),
            oauth_protected_resource(http, base),
            oauth_jwks(http, base, expected_kid)
          ]
          |> Enum.reject(&(&1 == :ok))

        case failures do
          [] ->
            result(
              :federation,
              "oauth metadata",
              :ok,
              "authorization server, protected resource, and JWKS (#{expected_kid}) match #{base}"
            )

          _failures ->
            result(
              :federation,
              "oauth metadata",
              :fail,
              Enum.join(failures, "; "),
              @oauth_hint
            )
        end

      {:error, reason} ->
        result(
          :federation,
          "oauth metadata",
          :fail,
          "cannot read the OAuth signing key: #{inspect(reason)}",
          @oauth_hint
        )
    end
  end

  defp oauth_authorization_server(http, base) do
    url = base <> "/.well-known/oauth-authorization-server"
    jwks_uri = base <> "/oauth/jwks.json"

    case fetch_json(http, url) do
      {:ok, document} ->
        cond do
          document["issuer"] != base ->
            "#{url} issuer is #{inspect(document["issuer"])}, expected #{base}"

          document["jwks_uri"] == jwks_uri ->
            :ok

          is_binary(document["jwks_uri"]) ->
            "#{url} jwks_uri is #{inspect(document["jwks_uri"])}, expected #{jwks_uri}"

          true ->
            "#{url} does not name a jwks_uri"
        end

      {:error, message} ->
        message
    end
  end

  defp oauth_protected_resource(http, base) do
    url = base <> "/.well-known/oauth-protected-resource"

    case fetch_json(http, url) do
      {:ok, document} ->
        cond do
          document["resource"] != base ->
            "#{url} resource is #{inspect(document["resource"])}, expected #{base}"

          base not in List.wrap(document["authorization_servers"]) ->
            "#{url} authorization_servers does not include #{base}"

          true ->
            :ok
        end

      {:error, message} ->
        message
    end
  end

  defp oauth_jwks(http, base, expected_kid) do
    url = base <> "/oauth/jwks.json"

    case fetch_json(http, url) do
      {:ok, document} ->
        keys = document["keys"]

        if is_list(keys) and Enum.any?(keys, &(is_map(&1) and &1["kid"] == expected_kid)) do
          :ok
        else
          "#{url} does not publish kid #{expected_kid}"
        end

      {:error, message} ->
        message
    end
  end

  defp fetch_json(http, url) do
    case fetch(http, url) do
      {:ok, 200, body} ->
        case JSON.decode(body) do
          {:ok, document} when is_map(document) ->
            {:ok, document}

          _other ->
            {:error, "#{url} did not answer a JSON object"}
        end

      {:ok, status, _body} ->
        {:error, "#{url} answered HTTP #{status}"}

      {:error, reason} ->
        {:error, "#{url} could not be reached: #{inspect(reason)}"}

      other ->
        {:error, "#{url} answered #{inspect(other)}"}
    end
  end

  defp firehose_check(ws_probe) do
    url = Pesque.base_url() <> "/xrpc/com.atproto.sync.subscribeRepos"

    Debug.log("doctor firehose probe: #{url}")
    probe = safe_call(ws_probe, [url])
    Debug.log("doctor firehose result: #{inspect(probe)}")

    case probe do
      :ok ->
        result(:federation, "firehose", :ok, "websocket upgrade accepted at #{url}")

      {:error, reason} ->
        result(
          :federation,
          "firehose",
          :fail,
          "websocket upgrade failed at #{url}: #{inspect(reason)}",
          @firehose_hint
        )

      other ->
        result(
          :federation,
          "firehose",
          :fail,
          "websocket upgrade failed at #{url}: #{inspect(other)}",
          @firehose_hint
        )
    end
  end

  defp handles_check(resolves) do
    subjects =
      ([handle_subject()] ++ active_user_subjects())
      |> Enum.uniq()

    failing =
      Enum.reject(subjects, fn {handle, did} ->
        resolved?(safe_call(resolves, [handle, did]))
      end)

    cond do
      failing != [] ->
        detail =
          failing
          |> Enum.map_join(", ", fn {handle, did} -> "#{handle} -> #{did}" end)

        result(
          :accounts,
          "handles",
          :fail,
          "#{length(failing)} handle(s) do not resolve to their DIDs: #{detail}",
          @handles_hint
        )

      length(subjects) == 1 ->
        {handle, did} = hd(subjects)
        result(:accounts, "handles", :ok, "#{handle} resolves back to #{did}")

      true ->
        result(
          :accounts,
          "handles",
          :ok,
          "#{length(subjects)} handle(s) resolve back to their DIDs"
        )
    end
  end

  defp active_user_subjects do
    case safe_call(&RepoStore.list_users/0, []) do
      users when is_list(users) ->
        users
        |> Enum.filter(fn user ->
          user.active == true and is_binary(user.handle) and user.handle != ""
        end)
        |> Enum.map(&{&1.handle, &1.did})

      _other ->
        []
    end
  end

  defp resolved?(true), do: true
  defp resolved?(:ok), do: true
  defp resolved?({:ok, _did}), do: true
  defp resolved?(_other), do: false

  defp handle_subject do
    case Pesque.mode() do
      :single ->
        case safe_call(&Pesque.Accounts.resolve_handle/1, [Identity.handle()]) do
          {:ok, did} -> {Identity.handle(), did}
          _other -> {Identity.handle(), Identity.did()}
        end

      :multi ->
        {Identity.handle(), Identity.did()}
    end
  end

  defp plc_directory_check(plc_verify) do
    users =
      case safe_call(&RepoStore.list_users/0, []) do
        users when is_list(users) ->
          Enum.filter(users, &(&1.active == true and plc_user?(&1)))

        _other ->
          []
      end

    case users do
      [] ->
        result(:accounts, "plc directory", :ok, "no active did:plc accounts")

      _users ->
        results =
          Enum.map(users, fn user ->
            Debug.log("doctor plc verify: #{user.did}")
            verified = safe_call(plc_verify, [user.did])
            Debug.log("doctor plc result: #{inspect(verified)}")
            {user.did, verified}
          end)

        mismatched =
          results
          |> Enum.filter(fn {_did, result} -> plc_mismatch?(result) end)
          |> Enum.map(&elem(&1, 0))

        unreachable =
          results
          |> Enum.reject(fn {_did, result} ->
            plc_mismatch?(result) or result == :ok
          end)
          |> Enum.map(&elem(&1, 0))

        cond do
          mismatched != [] ->
            result(
              :accounts,
              "plc directory",
              :fail,
              "#{length(mismatched)} did:plc account(s) point to another PDS: " <>
                Enum.join(mismatched, ", "),
              "the PLC directory document points to a different PDS endpoint than " <>
                Pesque.service_endpoint()
            )

          unreachable != [] ->
            result(
              :accounts,
              "plc directory",
              :warn,
              "#{length(unreachable)} did:plc account(s) could not be checked: " <>
                Enum.join(unreachable, ", "),
              "check connectivity to #{Pesque.plc_directory()}"
            )

          true ->
            result(
              :accounts,
              "plc directory",
              :ok,
              "#{length(users)} did:plc account(s) point to #{Pesque.service_endpoint()}"
            )
        end
    end
  end

  defp plc_mismatch?({:error, :pds_mismatch}), do: true
  defp plc_mismatch?(:pds_mismatch), do: true
  defp plc_mismatch?(_other), do: false

  defp relay_check(context) do
    cond do
      Pesque.hostname_is_ip?() or Pesque.hostname() == "localhost" ->
        result(
          :relay,
          "relay",
          :warn,
          "not checked: #{Pesque.hostname()} is not a name a relay can crawl"
        )

      Pesque.crawlers() == [] ->
        result(
          :relay,
          "relay",
          :warn,
          "no crawler configured, so no relay was asked to crawl this server " <>
            "(set crawler = https://bsky.network)"
        )

      true ->
        live_status = refresh_live_status(context)
        Debug.log("doctor relay live seq: #{inspect(live_status)}")

        checks =
          Enum.map(Pesque.crawlers(), fn crawler ->
            relay_crawler_check(context.http, crawler, live_status)
          end)

        failures = Enum.filter(checks, &match?({:fail, _detail}, &1))
        warnings = Enum.filter(checks, &match?({:warn, _detail}, &1))
        successes = Enum.filter(checks, &match?({:ok, _detail}, &1))

        cond do
          failures != [] ->
            result(:relay, "relay", :fail, join_relay_details(failures))

          warnings != [] ->
            result(
              :relay,
              "relay",
              :warn,
              join_relay_details(warnings),
              "check that a relay can reach this server (proxy, firewall) and that crawler is set"
            )

          true ->
            result(:relay, "relay", :ok, join_relay_details(successes))
        end
    end
  end

  defp relay_crawler_check(http, crawler, live_status) do
    url =
      String.trim_trailing(crawler, "/") <>
        "/xrpc/com.atproto.sync.getHostStatus?" <>
        URI.encode_query(%{"hostname" => Pesque.hostname()})

    case fetch(http, url) do
      {:ok, 200, body} ->
        relay_status(crawler, JSON.decode(body), live_status)

      {:ok, status, _body} ->
        {:warn, "#{crawler} answered HTTP #{status} for this host"}

      {:error, reason} ->
        {:warn, "#{crawler} could not be reached: #{inspect(reason)}"}

      _other ->
        {:warn, "#{crawler} answered something that is not a host status"}
    end
  end

  defp relay_status(crawler, {:ok, %{"accountCount" => count} = status}, live_status)
       when is_integer(count) do
    cond do
      count > 0 and relay_lag?(status, live_status) ->
        {:warn, "#{crawler} is behind live seq (#{status["seq"]} vs #{live_seq(live_status)})"}

      count > 0 ->
        seq = if is_integer(status["seq"]), do: " (seq #{status["seq"]})", else: ""
        {:ok, "#{crawler} has crawled #{count} account(s) from this server#{seq}"}

      status["status"] == "active" ->
        {:warn,
         "#{crawler} holds this host but has no accounts yet; it accepted the crawl but has " <>
           "not indexed anything"}

      true ->
        {:warn,
         "#{crawler} marked this host #{inspect(status["status"])}, so its crawler could not " <>
           "reach this server"}
    end
  end

  defp relay_status(crawler, _other, _live_status) do
    {:warn, "#{crawler} answered something that is not a host status"}
  end

  defp relay_lag?(status, live_status) do
    relay_seq = status["seq"]
    live_seq = live_seq(live_status)

    is_integer(relay_seq) and is_integer(live_seq) and relay_seq >= 0 and
      live_seq - relay_seq > 100
  end

  defp live_seq({:ok, info}) when is_map(info), do: field(info, "last_seq")
  defp live_seq(_other), do: nil

  defp join_relay_details(results),
    do: Enum.map_join(results, "; ", fn {_status, detail} -> detail end)

  defp published_key(%{"verificationMethod" => methods}) when is_list(methods) do
    Enum.find_value(methods, fn
      %{"id" => id, "publicKeyMultibase" => key} when is_binary(id) ->
        if String.ends_with?(id, "#atproto"), do: key

      _method ->
        nil
    end)
  end

  defp published_key(_document), do: nil

  defp file_mode(perm_stat, path) do
    case safe_call(perm_stat, [path]) do
      {:ok, stat} when is_map(stat) ->
        case Map.get(stat, :mode) || Map.get(stat, "mode") do
          mode when is_integer(mode) -> {:ok, mode}
          _other -> {:error, {:invalid_stat, stat}}
        end

      {:ok, other} ->
        {:error, {:invalid_stat, other}}

      {:error, reason} ->
        {:error, reason}

      %{mode: mode} when is_integer(mode) ->
        {:ok, mode}

      other ->
        {:error, {:invalid_stat, other}}
    end
  end

  defp permissive_mode?(mode), do: Bitwise.band(mode, 0o077) != 0

  defp mode_string(mode) do
    mode
    |> Bitwise.band(0o777)
    |> Integer.to_string(8)
    |> String.pad_leading(3, "0")
  end

  defp format_bytes(bytes) when bytes >= 1024 * 1024 * 1024 do
    "#{Float.round(bytes / (1024 * 1024 * 1024), 1)} GiB"
  end

  defp format_bytes(bytes) when bytes >= 1024 * 1024 do
    "#{Float.round(bytes / (1024 * 1024), 1)} MiB"
  end

  defp format_bytes(bytes) when bytes >= 1024, do: "#{div(bytes, 1024)} KiB"
  defp format_bytes(bytes), do: "#{bytes} B"

  defp default_live_status, do: Client.call("status", %{})

  defp default_disk_free(dir) do
    case System.cmd("df", ["-kP", dir], stderr_to_stdout: true) do
      {output, 0} ->
        case String.split(output, "\n", trim: true) do
          [_header, line | _rest] ->
            case String.split(String.trim(line)) do
              [_filesystem, _blocks, _used, available, capacity | _rest] ->
                with {available_kib, ""} <- Integer.parse(available),
                     {used_pct, ""} <- capacity |> String.trim_trailing("%") |> Integer.parse() do
                  {:ok, available_kib * 1024, 100 - used_pct}
                else
                  _other -> {:error, {:cannot_parse_df, line}}
                end

              _columns ->
                {:error, {:cannot_parse_df, line}}
            end

          _output ->
            {:error, {:cannot_parse_df, output}}
        end

      {output, status} ->
        {:error, {:df_failed, status, String.trim(output)}}
    end
  rescue
    exception -> {:error, {:df_failed, Exception.message(exception)}}
  end

  defp resolve(host) do
    addresses =
      [:inet, :inet6]
      |> Enum.flat_map(fn family ->
        case :inet.getaddrs(String.to_charlist(host), family) do
          {:ok, addresses} -> addresses
          _other -> []
        end
      end)
      |> Enum.map(&format_address/1)
      |> Enum.uniq()

    case addresses do
      [] -> :error
      addresses -> {:ok, addresses}
    end
  end

  defp format_address(address), do: address |> :inet.ntoa() |> to_string()

  defp ws_upgrade_probe(url) do
    {:ok, _} = Application.ensure_all_started(:ssl)

    with {:ok, uri} <- URI.new(url),
         {:ok, transport, port} <- websocket_transport(uri),
         {:ok, socket} <- websocket_connect(transport, uri.host, port) do
      try do
        key = Base.encode64(:crypto.strong_rand_bytes(16))
        path = uri.path || "/"
        path = if uri.query, do: path <> "?" <> uri.query, else: path

        request =
          "GET #{path} HTTP/1.1\r\n" <>
            "Host: #{websocket_host_header(uri, port)}\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Key: #{key}\r\n" <>
            "Sec-WebSocket-Version: 13\r\n\r\n"

        with :ok <- websocket_send(transport, socket, request),
             {:ok, status_line} <- websocket_recv(transport, socket) do
          case Regex.run(~r/^HTTP\/1\.[01] (\d{3})/, status_line) do
            [_, "101"] -> :ok
            [_, status] -> {:error, {:http_status, String.to_integer(status)}}
            _other -> {:error, {:unexpected_response, status_line}}
          end
        end
      after
        websocket_close(transport, socket)
      end
    end
  end

  defp websocket_transport(%URI{scheme: "http", host: host, port: port}) when is_binary(host),
    do: {:ok, :gen_tcp, port || 80}

  defp websocket_transport(%URI{scheme: "https", host: host, port: port}) when is_binary(host),
    do: {:ok, :ssl, port || 443}

  defp websocket_transport(uri), do: {:error, {:unsupported_websocket_url, URI.to_string(uri)}}

  defp websocket_host_header(uri, port) do
    default_port = if uri.scheme == "https", do: 443, else: 80

    if port == default_port, do: uri.host, else: "#{uri.host}:#{port}"
  end

  defp websocket_connect(:gen_tcp, host, port) do
    host_charlist = String.to_charlist(host)
    options = [:binary, active: false]

    case :gen_tcp.connect(host_charlist, port, [:inet | options], @websocket_connect_timeout) do
      {:ok, socket} ->
        {:ok, socket}

      {:error, _reason} ->
        :gen_tcp.connect(host_charlist, port, [:inet6 | options], @websocket_connect_timeout)
    end
  end

  defp websocket_connect(:ssl, host, port) do
    host_charlist = String.to_charlist(host)

    options = [
      :binary,
      active: false,
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 3,
      server_name_indication: host_charlist,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]

    case :ssl.connect(
           host_charlist,
           port,
           [:inet | options],
           @websocket_connect_timeout
         ) do
      {:ok, socket} ->
        {:ok, socket}

      {:error, _reason} ->
        :ssl.connect(host_charlist, port, [:inet6 | options], @websocket_connect_timeout)
    end
  end

  defp websocket_send(:gen_tcp, socket, request), do: :gen_tcp.send(socket, request)
  defp websocket_send(:ssl, socket, request), do: :ssl.send(socket, request)

  defp websocket_recv(transport, socket) do
    deadline = System.monotonic_time(:millisecond) + @websocket_connect_timeout
    websocket_recv(transport, socket, "", deadline)
  end

  defp websocket_recv(transport, socket, buffer, deadline) do
    case :binary.match(buffer, "\r\n") do
      {position, 2} when position <= @websocket_status_line_limit ->
        {:ok, binary_part(buffer, 0, position)}

      {position, 2} ->
        {:error, {:response_line_too_large, position}}

      :nomatch when byte_size(buffer) >= @websocket_status_line_limit ->
        {:error, {:response_line_too_large, @websocket_status_line_limit}}

      :nomatch ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :timeout}
        else
          case websocket_recv_chunk(transport, socket, remaining) do
            {:ok, chunk} when is_binary(chunk) ->
              websocket_recv(transport, socket, buffer <> chunk, deadline)

            other ->
              other
          end
        end
    end
  end

  defp websocket_recv_chunk(:gen_tcp, socket, timeout), do: :gen_tcp.recv(socket, 0, timeout)
  defp websocket_recv_chunk(:ssl, socket, timeout), do: :ssl.recv(socket, 0, timeout)

  defp websocket_close(:gen_tcp, socket), do: :gen_tcp.close(socket)
  defp websocket_close(:ssl, socket), do: :ssl.close(socket)

  defp http_get(url) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    with {:ok, uri} <- URI.new(url),
         {:ok, status, _headers, body} <-
           HTTP.request(uri, :get, [], nil, connect_timeout: 5_000, timeout: 10_000) do
      {:ok, status, body}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch(http, url) do
    Debug.log("doctor http GET #{url}")
    response = safe_call(http, [url])
    Debug.log("doctor http result #{url}: #{inspect(response)}")
    response
  end

  defp safe_call(fun, args) when is_function(fun) do
    apply(fun, args)
  rescue
    exception -> {:error, {:exception, exception}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> field_atom(map, key)
    end
  end

  defp field_atom(map, key) do
    Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> nil
  end

  defp to_detail(detail, _fallback) when is_binary(detail), do: detail
  defp to_detail(_detail, fallback), do: fallback

  defp warnings(0), do: ""
  defp warnings(count), do: ", #{count} warning(s)"

  defp label(:ok), do: Style.ok("  ok ")
  defp label(:warn), do: Style.warn("warn ")
  defp label(:fail), do: Style.fail("fail ")
end
