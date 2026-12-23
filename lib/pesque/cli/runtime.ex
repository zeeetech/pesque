defmodule Pesque.Cli.Runtime do
  @moduledoc """
  Starts the application for an operator verb.

  The endpoint stays down and startup-only recovery, retention and relay work
  are skipped, so a one-off can run against a data directory a live server
  already holds. The configuration and the installation are not touched: the
  provider installed the former, and preparation owns the latter.
  """

  @handler :default

  @doc "Starts Pesque for an operator verb. Returns a tagged error, never raises."
  def start do
    route_logs_to_stderr()
    Application.put_env(:pesque, :serve, false)
    Application.put_env(:pesque, :operator_boot, true)

    case Application.ensure_all_started(:pesque) do
      {:ok, _apps} -> :ok
      {:error, reason} -> {:error, {:boot_failed, reason}}
    end
  end

  @doc false
  def route_logs_to_stderr do
    case :logger.get_handler_config(@handler) do
      {:ok, %{config: %{type: :standard_io}} = handler} -> replace_handler(handler)
      _already_elsewhere_or_missing -> :ok
    end
  end

  # `type` is a write-once logger_std_h option, so update_handler_config would
  # refuse this change. Re-add the handler with its formatter, filters and level
  # intact, and put the original configuration back if the new one is refused.
  defp replace_handler(handler) do
    with :ok <- :logger.remove_handler(@handler) do
      case :logger.add_handler(@handler, :logger_std_h, handler_config(handler, :standard_error)) do
        :ok ->
          :ok

        {:error, _reason} ->
          _ = :logger.add_handler(@handler, :logger_std_h, handler_config(handler, :standard_io))
          :ok
      end
    end
  end

  defp handler_config(handler, type) do
    handler
    |> Map.take([:level, :filters, :filter_default, :formatter])
    |> Map.put(:config, Map.put(handler.config, :type, type))
  end
end
