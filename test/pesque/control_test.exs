defmodule Pesque.ControlTest do
  use Pesque.DataCase, async: false

  alias Pesque.Accounts
  alias Pesque.Control.Client
  alias Pesque.Control.Server
  alias Pesque.EventFrames
  alias Pesque.RepoStore

  @password "control-password"

  setup do
    put_mode(:multi)
    :ok
  end

  test "serves ping and live-node status over its socket" do
    {path, _server} = start_server()

    assert Client.live?(path)
    assert {:ok, %{"status" => "ok"}} = Client.call("ping", %{}, socket_path: path)

    assert {:ok, status} = Client.call("status", %{}, socket_path: path)
    assert is_integer(status["repo_servers"])
    assert is_integer(status["firehose_subscribers"])
    assert is_integer(status["last_seq"])
  end

  test "creates a private socket and removes it when stopped" do
    {path, server} = start_server()
    stat = File.stat!(path)

    assert Bitwise.band(stat.mode, 0o777) == 0o600
    assert File.exists?(path)

    assert :ok = GenServer.stop(server)
    refute File.exists?(path)
  end

  test "removes a stale socket before listening" do
    path = socket_path()

    assert {:ok, stale_listener} =
             :gen_tcp.listen(0, [
               :binary,
               {:ifaddr, {:local, path}},
               {:packet, 4},
               {:active, false},
               {:reuseaddr, true}
             ])

    :ok = :gen_tcp.close(stale_listener)
    assert File.exists?(path)

    {^path, _server} = start_server(path)

    assert {:ok, %{"status" => "ok"}} = Client.call("ping", %{}, socket_path: path)
  end

  test "rejects an oversized packet and keeps serving other connections" do
    {path, server} = start_server()

    assert {:ok, socket} =
             :gen_tcp.connect({:local, path}, 0, [:binary, {:active, false}], 1_000)

    assert :ok = :gen_tcp.send(socket, <<100_000_000::32>> <> "ping")

    result = :gen_tcp.recv(socket, 0, 2_000)
    :gen_tcp.close(socket)

    case result do
      {:error, reason} -> assert reason in [:closed, :emsgsize]
      {:ok, packet} -> assert {:ok, %{"ok" => false}} = JSON.decode(packet)
    end

    assert Process.alive?(server)
    assert {:ok, %{"status" => "ok"}} = Client.call("ping", %{}, socket_path: path)
  end

  test "decodes known remote domain errors back to atoms" do
    for error <-
          ~w(invalid_arguments invalid_code_count crawl_failed password_mismatch invite_code_required) do
      {path, _fake} = fake_server(%{"ok" => false, "error" => error})

      assert {:error, {:remote, reason}} = Client.call("ping", %{}, socket_path: path)
      assert Atom.to_string(reason) == error
    end
  end

  test "wraps an unknown remote error string instead of creating an atom" do
    {path, _fake} = fake_server(%{"ok" => false, "error" => "not_a_known_domain_error"})

    assert {:error, {:remote, {:remote_error, "not_a_known_domain_error"}}} =
             Client.call("ping", %{}, socket_path: path)
  end

  test "crawl reports no crawler configured without asking anyone" do
    previous = Application.get_env(:pesque, :crawlers)
    Application.put_env(:pesque, :crawlers, [])
    on_exit(fn -> Application.put_env(:pesque, :crawlers, previous) end)

    {path, _server} = start_server()

    assert {:error, {:remote, :no_crawler_configured}} =
             Client.call("crawl", %{}, socket_path: path)
  end

  test "crawl answers the per-crawler results map" do
    previous = Application.get_env(:pesque, :crawlers)
    Application.put_env(:pesque, :crawlers, ["https://127.0.0.1:9"])
    on_exit(fn -> Application.put_env(:pesque, :crawlers, previous) end)

    {path, _server} = start_server()

    assert {:ok, %{"results" => [result]}} =
             Client.call("crawl", %{}, socket_path: path)

    assert result["crawler"] == "https://127.0.0.1:9"
    assert result["ok"] == false
    assert is_binary(result["error"])
  end

  test "events.sync_seq with empty args drains persisted events to live subscribers" do
    {path, _server} = start_server()
    Registry.register(Pesque.EventRegistry, :firehose, [])

    did = "did:web:example.com:user:sync#{System.unique_integer([:positive])}"
    seq = RepoStore.claim_event_seq()
    frame = EventFrames.account(seq, did, :activated)
    assert RepoStore.insert_event!(did, seq, frame) == seq

    assert {:ok, %{"status" => "ok"}} =
             Client.call("events.sync_seq", %{}, socket_path: path)

    assert_receive {:firehose_frame, ^frame}, 1_000
  end

  test "events.sync_seq rejects a non-binary did" do
    {path, _server} = start_server()

    assert {:error, {:remote, :invalid_arguments}} =
             Client.call("events.sync_seq", %{"did" => 123}, socket_path: path)
  end

  test "runs account lifecycle operations in the live VM and broadcasts account events" do
    {path, _server} = start_server()
    Registry.register(Pesque.EventRegistry, :firehose, [])

    handle = unique_handle()
    email = "control-#{System.unique_integer([:positive])}@localhost"

    assert {:ok, %{"did" => did, "handle" => ^handle}} =
             Client.call(
               "account.create",
               %{
                 "handle" => handle,
                 "email" => email,
                 "password" => @password,
                 "identity" => "plc"
               },
               socket_path: path
             )

    assert_account_frame()

    {:ok, repo_pid} = Pesque.RepoSupervisor.ensure_started(did)
    assert Process.alive?(repo_pid)

    assert {:ok, ^did} =
             Client.call("account.deactivate", %{"did" => did}, socket_path: path)

    assert_account_frame()
    assert %Accounts.User{active: false} = Accounts.get_user(did)

    assert {:ok, ^did} =
             Client.call("account.activate", %{"did" => did}, socket_path: path)

    assert_account_frame()
    assert %Accounts.User{active: true} = Accounts.get_user(did)

    assert {:ok, ^did} =
             Client.call(
               "account.delete",
               %{"did" => did, "password" => @password},
               socket_path: path
             )

    assert_account_frame()
    assert is_nil(Accounts.get_user(did))
    refute Process.alive?(repo_pid)
  end

  test "revokes an invite code over the socket and reports a missing one" do
    {path, _server} = start_server()
    {:ok, [%{codes: [code]}]} = Accounts.create_invite_codes(1, 1)

    assert {:ok, %{"status" => "ok", "code" => ^code}} =
             Client.call("invite.revoke", %{"code" => code}, socket_path: path)

    assert {:error, {:remote, :not_found}} =
             Client.call("invite.revoke", %{"code" => code}, socket_path: path)
  end

  test "returns unavailable when there is no control server" do
    assert {:error, :unavailable} = Client.call("ping", %{}, socket_path: socket_path())
    refute Client.live?(socket_path())
  end

  defp start_server(path \\ socket_path()) do
    {:ok, pid} = Server.start_link(socket_path: path)
    Process.unlink(pid)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
    end)

    {path, pid}
  end

  defp socket_path do
    Path.join(
      System.tmp_dir!(),
      "pesque-control-#{System.unique_integer([:positive])}.sock"
    )
  end

  defp fake_server(response) do
    path = socket_path()

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        {:ifaddr, {:local, path}},
        {:packet, 4},
        {:active, false},
        {:reuseaddr, true}
      ])

    on_exit(fn ->
      :gen_tcp.close(listener)
      File.rm(path)
    end)

    pid =
      spawn(fn ->
        case :gen_tcp.accept(listener) do
          {:ok, socket} ->
            _ = :gen_tcp.recv(socket, 0, 1_000)
            _ = :gen_tcp.send(socket, JSON.encode!(response))
            :gen_tcp.close(socket)

          {:error, _reason} ->
            :ok
        end
      end)

    {path, pid}
  end

  defp unique_handle do
    "control#{System.unique_integer([:positive])}.localhost"
  end

  defp assert_account_frame(attempts \\ 8)

  defp assert_account_frame(0) do
    flunk("expected a #account firehose frame")
  end

  defp assert_account_frame(attempts) do
    assert_receive {:firehose_frame, frame}, 1_000

    if :binary.match(frame, "#account") == :nomatch do
      assert_account_frame(attempts - 1)
    else
      assert is_binary(frame)
    end
  end

  defp put_mode(mode) do
    previous = Application.get_env(:pesque, :mode)
    on_exit(fn -> Application.put_env(:pesque, :mode, previous) end)
    Application.put_env(:pesque, :mode, mode)
  end
end
