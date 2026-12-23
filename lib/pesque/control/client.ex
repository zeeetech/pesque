defmodule Pesque.Control.Client do
  @moduledoc """
  Client for the local live-node control socket.
  """

  alias Pesque.Cli.Debug

  @remote_errors ~w(
    invalid_arguments
    invalid_request
    invalid_response
    invalid_identity
    invalid_handle
    handle_not_available
    handle_not_under_domain
    web_not_supported_under_multi
    account_exists
    password_too_short
    password_mismatch
    email_required
    email_taken
    disallowed_handle
    not_found
    invalid_password
    account_not_updated
    token_failed
    not_a_plc_account
    no_crawler_configured
    invalid_code_count
    invalid_use_count
    invalid_invite_code
    invite_code_required
    invalid_token
    wrong_account_did
    app_password_name_required
    delete_failed
    unknown_operation
    locked
    plc_code_missing
    too_large
    crawl_failed
  )a

  def socket_path, do: Path.join(Pesque.data_dir(), "pesque.sock")

  def live?(path \\ socket_path()) do
    case call("ping", %{}, socket_path: path) do
      {:ok, %{"status" => "ok"}} -> true
      _ -> false
    end
  end

  def call(op, args \\ %{}, opts \\ [])

  def call(op, args, opts) when is_binary(op) and is_map(args) do
    path = Keyword.get(opts, :socket_path, socket_path())
    timeout = Keyword.get(opts, :timeout, 30_000)

    Debug.log("control socket attempt: op=#{op} path=#{path}")

    result =
      if File.exists?(path) do
        connect_and_call(path, op, args, timeout)
      else
        {:error, :unavailable}
      end

    Debug.log("control socket result: op=#{op} result=#{inspect(result)}")
    result
  end

  def call(_op, _args, _opts), do: {:error, :invalid_request}

  defp connect_and_call(path, op, args, timeout) do
    case :gen_tcp.connect(
           {:local, path},
           0,
           [:binary, {:packet, 4}, {:active, false}],
           timeout
         ) do
      {:ok, socket} ->
        try do
          request = %{"op" => op, "args" => args}

          with :ok <- :gen_tcp.send(socket, JSON.encode!(request)),
               {:ok, packet} <- :gen_tcp.recv(socket, 0, timeout),
               {:ok, response} <- JSON.decode(packet) do
            decode_response(response)
          else
            {:error, reason} -> {:error, {:socket, reason}}
          end
        after
          :gen_tcp.close(socket)
        end

      {:error, reason} when reason in [:enoent, :econnrefused] ->
        {:error, :unavailable}

      {:error, reason} ->
        {:error, {:socket, reason}}
    end
  end

  defp decode_response(%{"ok" => true, "result" => result}), do: {:ok, result}

  defp decode_response(%{"ok" => false, "error" => reason}) do
    case decode_remote_error(reason) do
      nil -> {:error, {:remote, {:remote_error, reason}}}
      error -> {:error, {:remote, error}}
    end
  end

  defp decode_response(_response), do: {:error, :invalid_response}

  # The socket is a trust boundary: an arbitrary string from the other side
  # must not mint atoms for this VM. Only names declared above cross over.
  @doc false
  def decode_remote_error(reason) when is_binary(reason) do
    Enum.find(@remote_errors, &(Atom.to_string(&1) == reason))
  end

  def decode_remote_error(_reason), do: nil
end
