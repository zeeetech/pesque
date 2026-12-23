defmodule Pesque.DoctorTest do
  use Pesque.DataCase, async: false

  import ExUnit.CaptureIO

  alias Pesque.Accounts.User
  alias Pesque.Doctor
  alias Pesque.Identity
  alias Pesque.Keys
  alias Pesque.Plc.Keys, as: PlcKeys
  alias Pesque.Repo
  alias Pesque.RepoStore
  alias Pesque.Storage

  setup do
    previous = %{
      hostname: Application.fetch_env(:pesque, :hostname),
      crawlers: Application.fetch_env(:pesque, :crawlers),
      public_url: Application.fetch_env(:pesque, :public_url),
      mode: Application.fetch_env(:pesque, :mode),
      config: System.get_env("PDS_CONFIG")
    }

    config_path =
      Path.join(System.tmp_dir!(), "pesque-doctor-#{System.unique_integer([:positive])}.conf")

    File.write!(config_path, "hostname = pds.example.com\n")
    System.put_env("PDS_CONFIG", config_path)
    Application.put_env(:pesque, :hostname, "pds.example.com")
    Application.put_env(:pesque, :crawlers, ["https://bsky.network"])
    Application.put_env(:pesque, :public_url, "http://localhost:4002")
    Application.put_env(:pesque, :mode, :single)

    unless File.exists?(Keys.path(Identity.did())) do
      {:ok, _key} = Keys.create_exclusive(Identity.did())
    end

    on_exit(fn ->
      restore_app_env(:hostname, previous.hostname)
      restore_app_env(:crawlers, previous.crawlers)
      restore_app_env(:public_url, previous.public_url)
      restore_app_env(:mode, previous.mode)
      restore_system_env("PDS_CONFIG", previous.config)
      File.rm(config_path)
    end)

    :ok
  end

  defp did_document do
    %{
      "id" => Identity.did(),
      "verificationMethod" => [
        %{
          "id" => Identity.did() <> "#atproto",
          "publicKeyMultibase" => Identity.public_key_multibase()
        }
      ]
    }
  end

  defp http_ok do
    fn url ->
      cond do
        String.ends_with?(url, "describeServer") ->
          {:ok, 200, JSON.encode!(%{"did" => Identity.did()})}

        String.ends_with?(url, "/.well-known/did.json") ->
          {:ok, 200, JSON.encode!(did_document())}

        String.ends_with?(url, "/.well-known/oauth-authorization-server") ->
          {:ok, 200, JSON.encode!(Pesque.OAuth.metadata())}

        String.ends_with?(url, "/.well-known/oauth-protected-resource") ->
          {:ok, 200, JSON.encode!(Pesque.OAuth.resource_metadata())}

        String.ends_with?(url, "/oauth/jwks.json") ->
          {:ok, 200, JSON.encode!(Pesque.OAuth.Keys.jwks())}

        String.contains?(url, "getHostStatus") ->
          {:ok, 200, JSON.encode!(host_status(1))}

        true ->
          {:ok, 404, ""}
      end
    end
  end

  defp host_status(account_count, seq \\ 42) do
    %{
      "hostname" => "pds.example.com",
      "status" => "active",
      "accountCount" => account_count,
      "seq" => if(account_count > 0, do: seq, else: -1)
    }
  end

  defp deep_opts(overrides \\ []) do
    [
      http: http_ok(),
      resolver: fn _host -> {:ok, ["203.0.113.7", "2001:db8::7"]} end,
      resolves: fn _handle, _did -> true end,
      ws_probe: fn _url -> :ok end,
      plc_verify: fn _did -> :ok end,
      live_status: fn ->
        {:ok, %{"repo_servers" => 1, "firehose_subscribers" => 2, "last_seq" => 42}}
      end,
      db_probe: fn -> {:ok, "sqlite ok (journal_mode=wal, migrations up to date)"} end,
      disk_free: fn _dir -> {:ok, 20 * 1024 * 1024 * 1024, 80} end,
      perm_stat: &File.stat/1
    ]
    |> Keyword.merge(overrides)
  end

  defp all_ok(overrides \\ []), do: Doctor.detailed_checks(deep_opts(overrides))

  defp status(results, title) do
    Enum.find_value(results, fn check ->
      if check.title == title, do: check.status
    end)
  end

  defp detail(results, title) do
    Enum.find_value(results, fn check ->
      if check.title == title, do: check.detail
    end)
  end

  defp titles(results), do: Enum.map(results, & &1.title)
  defp groups(results), do: results |> Enum.map(& &1.group) |> Enum.uniq()

  defp insert_user(attrs) do
    n = System.unique_integer([:positive])
    did = Keyword.get(attrs, :did, "did:plc:doctor#{n}")
    handle = Keyword.get(attrs, :handle, "doctor#{n}.localhost")
    username = handle |> String.split(".", parts: 2) |> hd()

    Repo.insert!(%User{
      did: did,
      handle: handle,
      username: username,
      email: "doctor#{n}@localhost",
      password_hash: "test-password-hash",
      pubkey_multibase: "zDoctor#{n}",
      active: Keyword.get(attrs, :active, true)
    })
  end

  defp create_signing_key(did) do
    {:ok, key} = Keys.create_exclusive(did)
    key
  end

  defp create_rotation_key(did) do
    {:ok, _key} = PlcKeys.create_rotation(did)
    :ok
  end

  defp start_fragmented_websocket_server(chunks) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        :inet6,
        ip: {0, 0, 0, 0, 0, 0, 0, 1},
        packet: :raw,
        active: false,
        reuseaddr: true
      ])

    {:ok, {_address, port}} = :inet.sockname(listen)
    parent = self()

    server =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listen, 5_000)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)

        Enum.each(chunks, fn chunk ->
          :ok = :gen_tcp.send(socket, chunk)
          Process.sleep(100)
        end)

        send(parent, :websocket_response_sent)
        :gen_tcp.close(socket)
      end)

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listen)
    end)

    port
  end

  defp insert_blob(did, cid) do
    RepoStore.put_blob!(did, cid, "text/plain", 3)
    {did, cid}
  end

  defp blob_path(did, cid) do
    Path.join([Storage.blobs_dir(), Storage.digest_name(did), cid])
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:pesque, key)

    on_exit(fn -> restore_app_env(key, previous) end)
    Application.put_env(:pesque, key, value)
  end

  defp put_system_env(key, value) do
    previous = System.get_env(key)

    on_exit(fn -> restore_system_env(key, previous) end)
    System.put_env(key, value)
  end

  defp restore_app_env(key, :error), do: Application.delete_env(:pesque, key)
  defp restore_app_env(key, {:ok, value}), do: Application.put_env(:pesque, key, value)

  defp restore_system_env(key, nil), do: System.delete_env(key)
  defp restore_system_env(key, value), do: System.put_env(key, value)

  test "all checks pass in default deep mode" do
    results = all_ok()

    assert groups(results) == [:local, :integrity, :federation, :accounts, :relay]

    assert titles(results) == [
             "configuration",
             "config file",
             "live node",
             "database",
             "storage & permissions",
             "account keys",
             "blobs",
             "dns",
             "describeServer",
             "did document",
             "oauth metadata",
             "firehose",
             "handles",
             "plc directory",
             "relay"
           ]

    assert length(results) == 15
    assert Enum.all?(results, &(&1.status == :ok))
  end

  test "local mode runs only the local and integrity groups" do
    results = all_ok(local: true)

    assert groups(results) == [:local, :integrity]
    assert length(results) == 7

    for title <- [
          "dns",
          "describeServer",
          "did document",
          "oauth metadata",
          "firehose",
          "handles",
          "plc directory",
          "relay"
        ] do
      refute title in titles(results)
    end

    assert Enum.all?(results, &(&1.status == :ok))
  end

  test "the three-tuple API stays compatible" do
    assert [{"configuration", _detail, :ok} | _rest] =
             Enum.map(Doctor.checks(deep_opts()), fn {status, title, detail} ->
               {title, detail, status}
             end)
  end

  test "http on a public hostname warns in configuration" do
    put_env(:public_url, "http://pds.example.com")
    results = all_ok()

    assert status(results, "configuration") == :warn
    assert detail(results, "configuration") =~ "public_url uses http:// on a non-local host"
  end

  test "a missing config file warns" do
    path = "/nonexistent/pesque-doctor-#{System.unique_integer([:positive])}.conf"
    put_system_env("PDS_CONFIG", path)

    results = all_ok()

    assert status(results, "config file") == :warn
    assert detail(results, "config file") =~ "no file at #{path}"
  end

  test "a readable config file passes and names the file" do
    path = Pesque.Config.path()
    results = all_ok()

    assert status(results, "config file") == :ok
    assert detail(results, "config file") =~ "#{path} is read"
  end

  test "live node reports reachable, stopped, and socket errors" do
    assert status(all_ok(), "live node") == :ok
    assert detail(all_ok(), "live node") =~ "repo_servers=1"

    stopped = all_ok(live_status: fn -> {:error, :unavailable} end)
    assert status(stopped, "live node") == :warn

    socket_error = all_ok(live_status: fn -> {:error, {:socket, :eacces}} end)
    assert status(socket_error, "live node") == :fail
  end

  test "relay refreshes live status while local node keeps the first sample" do
    parent = self()
    calls = :counters.new(1, [])

    live_status = fn ->
      :counters.add(calls, 1, 1)
      call = :counters.get(calls, 1)
      seq = if call == 1, do: 42, else: 500
      send(parent, {:live_status_called, call})
      {:ok, %{"repo_servers" => 1, "firehose_subscribers" => 2, "last_seq" => seq}}
    end

    http = fn url ->
      if String.contains?(url, "getHostStatus"),
        do: {:ok, 200, JSON.encode!(host_status(1, 42))},
        else: http_ok().(url)
    end

    results = all_ok(http: http, live_status: live_status)

    assert_received {:live_status_called, 1}
    assert_received {:live_status_called, 2}
    refute_received {:live_status_called, _call}

    assert detail(results, "live node") =~ "last_seq=42"
    assert status(results, "relay") == :warn
    assert detail(results, "relay") =~ "is behind live seq (42 vs 500)"
  end

  test "database pending migrations and bad quick check fail" do
    pending = all_ok(db_probe: fn -> {:fail, "2 pending migration(s)"} end)
    assert status(pending, "database") == :fail
    assert detail(pending, "database") =~ "pending"

    corrupt = all_ok(db_probe: fn -> {:fail, "quick_check returned \"corrupt\""} end)
    assert status(corrupt, "database") == :fail
    assert detail(corrupt, "database") =~ "quick_check"
  end

  test "database non-WAL journal mode warns" do
    results = all_ok(db_probe: fn -> {:warn, "sqlite journal_mode=delete, expected wal"} end)

    assert status(results, "database") == :warn
    assert detail(results, "database") =~ "journal_mode=delete"
  end

  test "storage warns for a world-readable private key" do
    target = Pesque.OAuth.Keys.path()

    perm_stat = fn path ->
      case File.stat(path) do
        {:ok, stat} when path == target -> {:ok, %{stat | mode: 0o644}}
        other -> other
      end
    end

    results = all_ok(perm_stat: perm_stat)

    assert status(results, "storage & permissions") == :warn
    assert detail(results, "storage & permissions") =~ "group/other accessible"
  end

  test "storage fails for a missing private key" do
    target = Pesque.OAuth.Keys.path()
    perm_stat = fn path -> if path == target, do: {:error, :enoent}, else: File.stat(path) end

    results = all_ok(perm_stat: perm_stat)

    assert status(results, "storage & permissions") == :fail
    assert detail(results, "storage & permissions") =~ "missing"
  end

  test "storage warns and fails on low disk space" do
    warning = all_ok(disk_free: fn _dir -> {:ok, 400 * 1024 * 1024, 50} end)
    assert status(warning, "storage & permissions") == :warn

    failure = all_ok(disk_free: fn _dir -> {:ok, 10 * 1024 * 1024, 5} end)
    assert status(failure, "storage & permissions") == :fail
  end

  test "account keys fail for a missing signing key without regenerating it" do
    user = insert_user(did: "did:plc:missingsigning#{System.unique_integer([:positive])}")

    results = all_ok()

    assert status(results, "account keys") == :fail
    assert detail(results, "account keys") =~ user.did
    refute File.exists?(Keys.path(user.did))
  end

  test "account keys warn for a missing did:plc rotation key" do
    did = "did:plc:missingrotation#{System.unique_integer([:positive])}"
    create_signing_key(did)
    insert_user(did: did)

    results = all_ok()

    assert status(results, "account keys") == :warn
    assert detail(results, "account keys") =~ "rotation key"
  end

  test "account keys pass when both key files are present and private" do
    did = "did:plc:validkeys#{System.unique_integer([:positive])}"
    create_signing_key(did)
    create_rotation_key(did)
    insert_user(did: did)

    results = all_ok()

    assert status(results, "account keys") == :ok
    assert detail(results, "account keys") =~ "1 account key(s)"
  end

  test "account keys warn when signing or rotation key stats fail" do
    did = "did:plc:keyinspection#{System.unique_integer([:positive])}"
    create_signing_key(did)
    create_rotation_key(did)
    insert_user(did: did)

    signing_path = Keys.path(did)
    rotation_path = PlcKeys.rotation_path(did)

    perm_stat = fn path ->
      cond do
        path == signing_path -> {:error, :eacces}
        path == rotation_path -> {:error, :eio}
        true -> File.stat(path)
      end
    end

    results = all_ok(perm_stat: perm_stat)

    assert status(results, "account keys") == :warn
    assert detail(results, "account keys") =~ "cannot inspect account signing key"
    assert detail(results, "account keys") =~ "cannot inspect account rotation key"
    assert detail(results, "account keys") =~ "eacces"
    assert detail(results, "account keys") =~ "eio"
    refute detail(results, "account keys") =~ "present and private"
  end

  test "blobs fail when a row has no file on disk" do
    did = "did:plc:missingblob#{System.unique_integer([:positive])}"
    insert_blob(did, "bafy-missing-blob")

    results = all_ok()

    assert status(results, "blobs") == :fail
    assert detail(results, "blobs") =~ "1 of 1 blob file(s) missing"
  end

  test "blobs pass when the file on disk exists" do
    did = "did:plc:validblob#{System.unique_integer([:positive])}"
    cid = "bafy-valid-blob"
    path = blob_path(did, cid)

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "abc")
    insert_blob(did, cid)

    results = all_ok()

    assert status(results, "blobs") == :ok
    assert detail(results, "blobs") =~ "1 blob file(s) verified"
  end

  test "oauth metadata fails for a bad issuer" do
    http = fn url ->
      if String.ends_with?(url, "/.well-known/oauth-authorization-server") do
        document = Map.put(Pesque.OAuth.metadata(), "issuer", "https://evil.example")
        {:ok, 200, JSON.encode!(document)}
      else
        http_ok().(url)
      end
    end

    results = all_ok(http: http)

    assert status(results, "oauth metadata") == :fail
    assert detail(results, "oauth metadata") =~ "oauth-authorization-server"
    assert detail(results, "oauth metadata") =~ "issuer"
  end

  test "oauth metadata fails when jwks_uri is not the advertised JWKS endpoint" do
    http = fn url ->
      if String.ends_with?(url, "/.well-known/oauth-authorization-server") do
        document =
          Map.put(
            Pesque.OAuth.metadata(),
            "jwks_uri",
            "https://evil.example/oauth/jwks.json"
          )

        {:ok, 200, JSON.encode!(document)}
      else
        http_ok().(url)
      end
    end

    results = all_ok(http: http)

    assert status(results, "oauth metadata") == :fail
    assert detail(results, "oauth metadata") =~ "jwks_uri is"
    assert detail(results, "oauth metadata") =~ "expected #{Pesque.base_url()}/oauth/jwks.json"
  end

  test "oauth metadata fails when protected resource omits authorization_servers" do
    http = fn url ->
      if String.ends_with?(url, "/.well-known/oauth-protected-resource") do
        document = Map.delete(Pesque.OAuth.resource_metadata(), "authorization_servers")
        {:ok, 200, JSON.encode!(document)}
      else
        http_ok().(url)
      end
    end

    results = all_ok(http: http)

    assert status(results, "oauth metadata") == :fail
    assert detail(results, "oauth metadata") =~ "authorization_servers"
  end

  test "oauth metadata fails for a JWKS with the wrong kid" do
    http = fn url ->
      if String.ends_with?(url, "/oauth/jwks.json") do
        [jwk | rest] = Pesque.OAuth.Keys.jwks()["keys"]
        jwks = %{"keys" => [Map.put(jwk, "kid", "wrong-kid") | rest]}
        {:ok, 200, JSON.encode!(jwks)}
      else
        http_ok().(url)
      end
    end

    results = all_ok(http: http)

    assert status(results, "oauth metadata") == :fail
    assert detail(results, "oauth metadata") =~ "does not publish kid"
  end

  test "oauth metadata fails on an HTTP error" do
    http = fn url ->
      if String.ends_with?(url, "/oauth/jwks.json") do
        {:ok, 500, "boom"}
      else
        http_ok().(url)
      end
    end

    results = all_ok(http: http)

    assert status(results, "oauth metadata") == :fail
    assert detail(results, "oauth metadata") =~ "HTTP 500"
  end

  test "firehose fails when the websocket upgrade is refused" do
    results = all_ok(ws_probe: fn _url -> {:error, {:http_status, 403}} end)

    assert status(results, "firehose") == :fail
    assert detail(results, "firehose") =~ "upgrade failed"
  end

  test "firehose reads a fragmented 101 response from an IPv6-only host" do
    port =
      start_fragmented_websocket_server([
        "HTTP/1.1 ",
        "101 Switching",
        " Protocols\r\n"
      ])

    put_env(:public_url, "http://[::1]:#{port}")
    results = Doctor.detailed_checks(Keyword.delete(deep_opts(), :ws_probe))

    assert status(results, "firehose") == :ok
    assert_receive :websocket_response_sent, 5_000
  end

  test "handles fail for a hosted active account handle" do
    user = insert_user(did: "did:web:alice.example.com", handle: "alice.localhost")

    resolves = fn handle, _did -> handle != user.handle end
    results = all_ok(resolves: resolves)

    assert status(results, "handles") == :fail
    assert detail(results, "handles") =~ user.handle
    assert detail(results, "handles") =~ user.did
  end

  test "plc directory fails for a PDS mismatch" do
    insert_user(did: "did:plc:plcmismatch#{System.unique_integer([:positive])}")

    results = all_ok(plc_verify: fn _did -> {:error, :pds_mismatch} end)

    assert status(results, "plc directory") == :fail
    assert detail(results, "plc directory") =~ "another PDS"
  end

  test "plc directory warns when the directory is unreachable" do
    insert_user(did: "did:plc:plcunreachable#{System.unique_integer([:positive])}")

    results = all_ok(plc_verify: fn _did -> {:error, :plc_unreachable} end)

    assert status(results, "plc directory") == :warn
    assert detail(results, "plc directory") =~ "could not be checked"
  end

  test "plc directory passes for active did:plc accounts that point here" do
    did = "did:plc:plcvalid#{System.unique_integer([:positive])}"
    insert_user(did: did)

    results = all_ok(plc_verify: fn checked -> if checked == did, do: :ok end)

    assert status(results, "plc directory") == :ok
    assert detail(results, "plc directory") =~ Pesque.service_endpoint()
  end

  test "relay warns when it is behind the live sequence" do
    http = fn url ->
      if String.contains?(url, "getHostStatus"),
        do: {:ok, 200, JSON.encode!(host_status(1, 42))},
        else: http_ok().(url)
    end

    live_status = fn ->
      {:ok, %{"repo_servers" => 1, "firehose_subscribers" => 2, "last_seq" => 500}}
    end

    results = all_ok(http: http, live_status: live_status)

    assert status(results, "relay") == :warn
    assert detail(results, "relay") =~ "is behind live seq (42 vs 500)"
  end

  test "relay warns when it holds the host but has no accounts" do
    http = fn url ->
      if String.contains?(url, "getHostStatus"),
        do: {:ok, 200, JSON.encode!(host_status(0))},
        else: http_ok().(url)
    end

    results = all_ok(http: http)

    assert status(results, "relay") == :warn
    assert detail(results, "relay") =~ "no accounts"
  end

  test "relay warns when it cannot be reached" do
    http = fn url ->
      if String.contains?(url, "getHostStatus"),
        do: {:error, :timeout},
        else: http_ok().(url)
    end

    results = all_ok(http: http)

    assert status(results, "relay") == :warn
    assert detail(results, "relay") =~ "could not be reached"
  end

  test "relay warns when no crawler is configured" do
    Application.put_env(:pesque, :crawlers, [])

    results = all_ok()

    assert status(results, "relay") == :warn
    assert detail(results, "relay") =~ "no crawler configured"
  end

  test "to_json describes the deep payload" do
    results = all_ok()
    payload = Doctor.to_json(results)

    assert %{
             "doctor" => %{
               "ok" => true,
               "mode" => "deep",
               "summary" => %{"ok" => 15, "warn" => 0, "fail" => 0},
               "checks" => checks
             }
           } = payload

    assert length(checks) == 15

    assert hd(checks) == %{
             "group" => "local",
             "name" => "configuration",
             "status" => "ok",
             "detail" => detail(results, "configuration"),
             "hint" => nil
           }
  end

  test "to_json describes local mode and failures" do
    local = Doctor.to_json(all_ok(local: true), local: true)
    assert local["doctor"]["mode"] == "local"
    assert local["doctor"]["summary"] == %{"ok" => 7, "warn" => 0, "fail" => 0}

    failed = Doctor.to_json(all_ok(ws_probe: fn _url -> {:error, :timeout} end))
    assert failed["doctor"]["ok"] == false
    assert failed["doctor"]["summary"]["fail"] == 1
  end

  test "run returns :ok and prints every section" do
    output = capture_io(fn -> assert Doctor.run(deep_opts()) == :ok end)

    assert output =~ "Pesque doctor\n"
    assert output =~ "Local & runtime"
    assert output =~ "Data integrity"
    assert output =~ "Public & OAuth"
    assert output =~ "Accounts & relays"
    assert output =~ "All checks passed."
  end

  test "run returns :error when a check fails" do
    output =
      capture_io(fn ->
        assert Doctor.run(deep_opts(ws_probe: fn _url -> {:error, :timeout} end)) == :error
      end)

    assert output =~ "1 check(s) failed."
    assert output =~ "fail  firehose"
  end

  test "run uses the local header in local mode" do
    output = capture_io(fn -> assert Doctor.run(deep_opts(local: true)) == :ok end)

    assert output =~ "Pesque doctor (local)"
    refute output =~ "Public & OAuth"
  end

  test "under multi the did:web server document and plc accounts are distinct checks" do
    put_env(:mode, :multi)
    did = "did:plc:multidoc#{System.unique_integer([:positive])}"
    insert_user(did: did, handle: "alice.localhost")

    assert Identity.did() == "did:web:pds.example.com"

    results = all_ok(plc_verify: fn checked -> if checked == did, do: :ok end)

    assert status(results, "did document") == :ok
    assert status(results, "plc directory") == :ok
    assert status(results, "plc document") == nil
    assert "plc directory" in titles(results)
  end

  describe "Pesque.hostname_is_ip?/0" do
    test "is true for an address and false for a name" do
      Application.put_env(:pesque, :hostname, "192.241.176.198")
      assert Pesque.hostname_is_ip?()

      Application.put_env(:pesque, :hostname, "pds.example.com")
      refute Pesque.hostname_is_ip?()
    end
  end
end
