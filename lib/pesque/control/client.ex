defmodule Pesque.Control.Client do
  @moduledoc """
  Client for the local live-node control socket.
  """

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

    if File.exists?(path) do
      connect_and_call(path, op, args, timeout)
    else
      {:error, :unavailable}
    end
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
  defp decode_response(%{"ok" => false, "error" => reason}), do: {:error, {:remote, reason}}
  defp decode_response(_response), do: {:error, :invalid_response}
end
