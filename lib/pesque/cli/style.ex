defmodule Pesque.Cli.Style do
  @moduledoc """
  Terminal color policy and the small set of semantic styles the CLI uses.

  Color is opt-in only on an ANSI terminal, and every caller gets plain text
  when it is disabled, so tests and pipes read exactly what a person reads.
  `NO_COLOR` and `TERM=dumb` disable color; a non-empty, non-zero
  `FORCE_COLOR` enables it even without a terminal. The process override is
  for a caller that already knows what it wants, and the `:env` and `:tty`
  seams keep the policy testable without touching the real environment.
  """

  @color_key :pesque_cli_color

  @doc "Sets the per-process color override; nil restores auto-detection."
  @spec put_color(boolean() | nil) :: :ok
  def put_color(value) when value in [true, false, nil] do
    case value do
      nil -> Process.delete(@color_key)
      value -> Process.put(@color_key, value)
    end

    :ok
  end

  @doc "Whether ANSI styling should be written by this process."
  @spec color_enabled?() :: boolean()
  def color_enabled?(), do: color_enabled?([])

  @doc """
  Whether ANSI styling should be written, with test seams for the environment
  and the terminal check.

  `:color` (or `:pesque_cli_color`) overrides the process setting; `:env` may
  be a map or a getter function; `:tty` may be a boolean, a `:io.columns/0`
  result, or a zero-arity function returning either.
  """
  @spec color_enabled?(keyword()) :: boolean()
  def color_enabled?(opts) when is_list(opts) do
    case explicit_color(opts) do
      value when is_boolean(value) ->
        value

      _unset ->
        env = Keyword.get(opts, :env)

        cond do
          color_disabled_by_env?(env) -> false
          color_forced_by_env?(env) -> true
          true -> IO.ANSI.enabled?() and tty?(Keyword.get(opts, :tty))
        end
    end
  end

  @doc "Green success text."
  def ok(text), do: paint(text, IO.ANSI.green())

  @doc "Yellow warning text."
  def warn(text), do: paint(text, IO.ANSI.yellow())

  @doc "Bright red failure text."
  def fail(text), do: paint(text, IO.ANSI.bright() <> IO.ANSI.red())

  @doc "Bright red error text."
  def error(text), do: paint(text, IO.ANSI.bright() <> IO.ANSI.red())

  @doc "Bright heading text."
  def heading(text), do: paint(text, IO.ANSI.bright())

  @doc "Faint secondary text."
  def dim(text), do: paint(text, IO.ANSI.faint())

  @doc "A human byte size with one decimal place for KiB and larger."
  @spec human_bytes(non_neg_integer()) :: String.t()
  def human_bytes(bytes) when is_integer(bytes) and bytes >= 0 and bytes < 1024 do
    "#{bytes} B"
  end

  def human_bytes(bytes)
      when is_integer(bytes) and bytes >= 1024 and bytes < 1024 * 1024 do
    "#{:erlang.float_to_binary(bytes / 1024, decimals: 1)} KiB"
  end

  def human_bytes(bytes)
      when is_integer(bytes) and bytes >= 1024 * 1024 and bytes < 1024 * 1024 * 1024 do
    "#{:erlang.float_to_binary(bytes / (1024 * 1024), decimals: 1)} MiB"
  end

  def human_bytes(bytes) when is_integer(bytes) and bytes >= 1024 * 1024 * 1024 do
    "#{:erlang.float_to_binary(bytes / (1024 * 1024 * 1024), decimals: 1)} GiB"
  end

  defp explicit_color(opts) do
    cond do
      is_boolean(Keyword.get(opts, :color)) ->
        Keyword.get(opts, :color)

      is_boolean(Keyword.get(opts, :pesque_cli_color)) ->
        Keyword.get(opts, :pesque_cli_color)

      true ->
        process_color()
    end
  end

  defp process_color do
    case Process.get(@color_key) do
      value when is_boolean(value) -> value
      _unset -> nil
    end
  end

  defp color_disabled_by_env?(env) do
    no_color = env_value(env, "NO_COLOR")

    non_empty?(no_color) or env_value(env, "TERM") == "dumb"
  end

  defp color_forced_by_env?(env) do
    force_color = env_value(env, "FORCE_COLOR")

    non_empty?(force_color) and force_color != "0"
  end

  defp non_empty?(value), do: is_binary(value) and value != ""

  defp env_value(nil, key), do: System.get_env(key)
  defp env_value(env, key) when is_map(env), do: Map.get(env, key)
  defp env_value(env, key) when is_function(env, 1), do: env.(key)
  defp env_value(env, key) when is_function(env, 0), do: env.() |> Map.get(key)

  defp tty?(nil), do: tty_available?()
  defp tty?(fun) when is_function(fun, 0), do: fun.() |> truthy_tty?()
  defp tty?(value), do: truthy_tty?(value)

  defp truthy_tty?(value) when is_boolean(value), do: value
  defp truthy_tty?(value), do: match?({:ok, _columns}, value)

  defp tty_available?, do: match?({:ok, _columns}, :io.columns())

  defp paint(text, ansi) do
    text = to_string(text)

    if color_enabled?() do
      ansi <> text <> IO.ANSI.reset()
    else
      text
    end
  end
end
