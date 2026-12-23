defmodule Pesque.Control.Server do
  @moduledoc """
  A local Unix domain socket for commands that must run in the serving BEAM.
  """

  use GenServer

  alias Pesque.Accounts
  alias Pesque.Accounts.User
  alias Pesque.Events
  alias Pesque.RepoServer
  alias Pesque.RepoStore

  @request_timeout 30_000
  @max_packet_bytes 6 * 1024 * 1024

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    socket_path = Keyword.get(opts, :socket_path, Path.join(Pesque.data_dir(), "pesque.sock"))

    with :ok <- File.mkdir_p(Path.dirname(socket_path)),
         :ok <- remove_stale_socket(socket_path),
         {:ok, listen_socket} <- listen(socket_path) do
      File.chmod!(socket_path, 0o600)
      acceptor = spawn_link(fn -> accept_loop(listen_socket) end)

      {:ok, %{listen_socket: listen_socket, socket_path: socket_path, acceptor: acceptor}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, %{listen_socket: listen_socket, socket_path: socket_path}) do
    :gen_tcp.close(listen_socket)
    _ = File.rm(socket_path)
    :ok
  end

  defp listen(socket_path) do
    :gen_tcp.listen(0, [
      :binary,
      {:ifaddr, {:local, socket_path}},
      {:packet, 4},
      {:packet_size, @max_packet_bytes},
      {:active, false},
      {:reuseaddr, true}
    ])
  end

  defp remove_stale_socket(socket_path) do
    case File.lstat(socket_path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{mode: mode}} ->
        if Bitwise.band(mode, 0o170000) == 0o140000 do
          remove_if_unreachable(socket_path)
        else
          {:error, :socket_path_exists}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remove_if_unreachable(socket_path) do
    case :gen_tcp.connect({:local, socket_path}, 0, [:binary], 100) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, reason} when reason in [:econnrefused, :enoent] ->
        case File.rm(socket_path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, remove_reason} -> {:error, remove_reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp accept_loop(listen_socket) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        serve_in_worker(socket)
        accept_loop(listen_socket)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        Process.sleep(100)
        accept_loop(listen_socket)
    end
  end

  defp serve_in_worker(socket) do
    case Task.Supervisor.start_child(Pesque.TaskSupervisor, fn -> await_socket(socket) end) do
      {:ok, worker} ->
        case :gen_tcp.controlling_process(socket, worker) do
          :ok ->
            send(worker, :serve)

          {:error, _reason} ->
            Process.exit(worker, :kill)
            :gen_tcp.close(socket)
        end

      {:error, _reason} ->
        :gen_tcp.close(socket)
    end
  end

  defp await_socket(socket) do
    receive do
      :serve ->
        case :gen_tcp.recv(socket, 0, @request_timeout) do
          {:ok, packet} ->
            _ = :gen_tcp.send(socket, JSON.encode!(request_response(packet)))
            :gen_tcp.close(socket)

          {:error, reason} when reason in [:emsgsize, :closed] ->
            :gen_tcp.close(socket)

          {:error, reason} ->
            _ = :gen_tcp.send(socket, JSON.encode!(error_response(reason)))
            :gen_tcp.close(socket)
        end
    end
  end

  defp request_response(packet) do
    case JSON.decode(packet) do
      {:ok, %{"op" => op, "args" => args}} when is_binary(op) and is_map(args) ->
        op
        |> dispatch(args)
        |> response()

      {:ok, _request} ->
        error_response(:invalid_request)

      {:error, reason} ->
        error_response({:invalid_json, reason})
    end
  rescue
    exception -> error_response({:exception, Exception.message(exception)})
  catch
    kind, reason -> error_response({kind, reason})
  end

  defp dispatch("ping", _args), do: {:ok, %{"status" => "ok"}}

  defp dispatch("status", _args) do
    repo_servers = DynamicSupervisor.count_children(Pesque.RepoSupervisor).active
    firehose_subscribers = Registry.count(Pesque.EventRegistry)

    {:ok,
     %{
       "repo_servers" => repo_servers,
       "firehose_subscribers" => firehose_subscribers,
       "last_seq" => RepoStore.event_cursor()
     }}
  end

  defp dispatch(
         "account.create",
         %{
           "handle" => handle,
           "email" => email,
           "password" => password
         } = args
       )
       when is_binary(handle) and is_binary(email) and is_binary(password) do
    with {:ok, opts} <- identity_option(Map.get(args, "identity")) do
      create_account(handle, email, password, opts)
    end
  end

  defp dispatch("account.create", _args), do: {:error, :invalid_arguments}

  defp dispatch("account.delete", %{"did" => did, "password" => password})
       when is_binary(did) and is_binary(password) do
    with %User{} = user <- Accounts.get_user(did),
         {:ok, %{token: token}} <- Accounts.request_account_delete(user),
         {:ok, ^did} <- Accounts.delete_account(user, did, password, token) do
      {:ok, did}
    else
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
      _other -> {:error, :delete_failed}
    end
  end

  defp dispatch("account.delete", _args), do: {:error, :invalid_arguments}

  defp dispatch(op, %{"did" => did})
       when op in [
              "account.activate",
              "account.deactivate"
            ] and is_binary(did) do
    with %User{} = user <- Accounts.get_user(did) do
      update_account(op, user)
    else
      nil -> {:error, :not_found}
    end
  end

  defp dispatch(op, _args)
       when op in [
              "account.activate",
              "account.deactivate"
            ],
       do: {:error, :invalid_arguments}

  defp dispatch("account.reset_password", %{"did" => did, "password" => password})
       when is_binary(did) and is_binary(password) do
    with %User{} = user <- Accounts.get_user(did),
         :ok <- Accounts.reset_password(user, password) do
      {:ok, %{"status" => "ok"}}
    else
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch("account.reset_password", _args), do: {:error, :invalid_arguments}

  defp dispatch("account.revoke_app_password", %{"did" => did, "name" => name})
       when is_binary(did) and is_binary(name) do
    with %User{} = user <- Accounts.get_user(did),
         :ok <- Accounts.revoke_app_password(user, name) do
      {:ok, %{"status" => "ok"}}
    else
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch("account.revoke_app_password", _args), do: {:error, :invalid_arguments}

  defp dispatch("invite.create", %{
         "count" => count,
         "uses" => uses,
         "for_dids" => for_dids
       })
       when is_integer(count) and is_integer(uses) and is_list(for_dids) do
    case Accounts.create_invite_codes(count, uses, for_dids) do
      {:ok, groups} -> {:ok, %{"groups" => Enum.map(groups, &invite_group/1)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch("invite.create", _args), do: {:error, :invalid_arguments}

  defp dispatch("invite.revoke", %{"code" => code}) when is_binary(code) do
    case Accounts.revoke_invite_code(code) do
      :ok -> {:ok, %{"status" => "ok", "code" => code}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch("invite.revoke", _args), do: {:error, :invalid_arguments}

  defp dispatch("crawl", _args) do
    if Pesque.crawlers() == [] do
      {:error, :no_crawler_configured}
    else
      results = Pesque.Crawl.request_all_results()
      {:ok, %{"results" => Enum.map(results, &crawl_result_json/1)}}
    end
  end

  defp dispatch("repo.stop", %{"did" => did}) when is_binary(did) do
    _ = RepoServer.stop(did)
    {:ok, %{"status" => "stopped"}}
  end

  defp dispatch("repo.stop", _args), do: {:error, :invalid_arguments}

  defp dispatch("events.sync_seq", %{"did" => did}) when is_binary(did) do
    case Events.emit_account_and_sync(did) do
      {:ok, _seqs} -> {:ok, %{"status" => "ok"}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch("events.sync_seq", args) when args == %{} do
    case Events.drain() do
      :ok -> {:ok, %{"status" => "ok"}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch("events.sync_seq", _args), do: {:error, :invalid_arguments}

  defp dispatch("events.broadcast", %{"frame" => frame}) when is_binary(frame) do
    case Events.broadcast(frame) do
      :ok -> {:ok, %{"status" => "ok"}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch("events.broadcast", _args), do: {:error, :invalid_arguments}

  defp dispatch(_op, _args), do: {:error, :unknown_operation}

  defp identity_option(nil), do: {:ok, []}
  defp identity_option("web"), do: {:ok, [identity: :web]}
  defp identity_option("plc"), do: {:ok, [identity: :plc]}
  defp identity_option(_identity), do: {:error, :invalid_identity}

  defp create_account(handle, email, password, opts) do
    case Accounts.create_account(handle, email, password, opts) do
      {:ok, user} ->
        {:ok, %{"did" => user.did, "handle" => user.handle}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_account(op, user) do
    result =
      case op do
        "account.activate" -> Accounts.activate_account(user)
        "account.deactivate" -> Accounts.deactivate_account(user)
      end

    case result do
      {:ok, did} -> {:ok, did}
      {:error, reason} -> {:error, reason}
    end
  end

  defp invite_group(%{account: account, codes: codes}) do
    %{"account" => account, "codes" => codes}
  end

  defp crawl_result_json(%{crawler: crawler, status: status} = result) do
    %{
      "crawler" => crawler,
      "ok" => status == :ok,
      "error" => if(status == :error, do: reason_string(Map.get(result, :reason)), else: nil)
    }
  end

  defp response({:ok, result}), do: %{"ok" => true, "result" => json_value(result)}
  defp response({:error, reason}), do: error_response(reason)

  defp error_response(reason), do: %{"ok" => false, "error" => reason_string(reason)}

  defp reason_string(reason) when is_binary(reason), do: reason
  defp reason_string(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_string(reason), do: inspect(reason)

  defp json_value(value)
       when is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value) or
              is_nil(value),
       do: value

  defp json_value(value) when is_list(value), do: Enum.map(value, &json_value/1)

  defp json_value(value) when is_map(value) do
    Map.new(value, fn {key, item} -> {to_string(key), json_value(item)} end)
  end

  defp json_value(_value), do: nil
end
