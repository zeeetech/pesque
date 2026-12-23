defmodule Pesque.Cli.Debug do
  @moduledoc """
  Opt-in diagnostics for the CLI surface: dispatch decisions, control-socket
  attempts, and the raw reason behind a rendered error.

  Debug is per-process so a Mix task or test can enable it without affecting
  another caller. `PESQUE_DEBUG` provides the same switch for a release run.
  """

  alias Pesque.Cli.Style

  @env_name "PESQUE_DEBUG"
  @truthy ["1", "true", "yes"]

  @doc "Whether debug output is enabled for this process or environment."
  def enabled? do
    Process.get(:pesque_cli_debug, false) == true or System.get_env(@env_name) in @truthy
  end

  @doc "Sets the per-process debug flag."
  def put(value) do
    Process.put(:pesque_cli_debug, value == true)
  end

  @doc "Writes a debug line to stderr when debug is enabled."
  def log(message) do
    if enabled?() do
      IO.puts(:stderr, Style.dim("[debug] " <> to_string(message)))
    end

    :ok
  end

  @doc "Writes an operator note to stderr."
  def note(message) do
    IO.puts(:stderr, Style.warn("note:") <> " " <> to_string(message))
    :ok
  end
end
