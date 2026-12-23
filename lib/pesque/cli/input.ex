defmodule Pesque.Cli.Input do
  @moduledoc """
  One input order for every verb, implemented here so they cannot drift: the
  flag, then the environment, then a prompt. Passwords are the exception:
  they never travel by argv or the environment, so a password is only ever
  read from a no-echo prompt or a line on stdin.
  """

  @doc """
  Parses verb flags. An unknown flag is usage (exit 2), not a crash or a
  silently ignored typo, and so is a stray positional argument for a verb
  that takes none; `allow_positional` is for the one that does.

  `--help` (or its `-h` alias) is not parsed at all: asking for help is not
  a usage error, so it answers `{:help, usage}`, the most specific usage the
  calling clause knows, which prints on stdout and exits 0.
  """
  def help_requested?(argv), do: argv in [["--help"], ["-h"], ["help"]]

  def options(argv, strict, usage, allow_positional \\ false) do
    if "--help" in argv or "-h" in argv do
      {:help, usage}
    else
      parse(argv, strict, usage, allow_positional)
    end
  end

  defp parse(argv, strict, usage, allow_positional) do
    case OptionParser.parse(argv, strict: strict) do
      {_opts, _args, invalid} when invalid != [] ->
        errors = Enum.map_join(invalid, "\n", &invalid_option(&1, strict))
        {:usage, errors <> "\n\n" <> usage}

      {opts, args, _invalid} ->
        if args == [] or allow_positional do
          {:ok, opts, args}
        else
          {:usage, "unexpected argument: #{hd(args)}\n\n" <> usage}
        end
    end
  end

  defp invalid_option({flag, value}, strict) do
    case strict_option(flag, strict) do
      nil ->
        "unknown option: #{flag}"

      {_key, type} when value == nil ->
        "missing value for #{flag} (expected #{type})"

      {_key, type} ->
        "invalid value for #{flag}: #{inspect(value)} (expected #{type})"
    end
  end

  # Match the argv spelling against a known atom's spelling, so a flag can be
  # identified without ever turning untrusted argv into an atom.
  defp strict_option(flag, strict) do
    Enum.find(strict, fn {key, _type} ->
      "--" <> String.replace(Atom.to_string(key), "_", "-") == flag
    end)
  end

  @doc """
  A plain value: the flag, then `env`, then an echoed prompt.

  The prompt is a seam (a 1-arity fun) so tests can watch the resolution
  order without a terminal.
  """
  def text(opts, flag, env, prompt \\ "value: ", prompt_fun \\ &echo_line/1) do
    with :no_value <- flag_or_env(opts, flag, env) do
      prompt_fun.(prompt)
    end
  end

  @doc """
  A password: a no-echo prompt on a terminal, or a plain line on stdin (so
  `echo secret | pesque ...` works). Never a flag, never the environment.
  """
  def password(prompt \\ "password: ", prompt_fun \\ &no_echo_line/1) do
    prompt_fun.(prompt)
  end

  @doc """
  Reads a password and, when stdin is a terminal, asks again and refuses a
  mismatch. The terminal check is on stdin, so a piped line stays one line even
  when stdout is a terminal.

  `interactive: false` is the piped-stdin shape: only one line is consumed,
  so `echo secret | pesque account create ...` keeps working. The prompts are
  a seam like `password/2`'s, so tests can drive both sides without a terminal.
  """
  def password_confirm(prompt, confirm_prompt \\ "Confirm password: ", opts \\ []) do
    prompt_fun = Keyword.get(opts, :prompt_fun, &no_echo_line/1)

    interactive =
      case Keyword.fetch(opts, :interactive) do
        {:ok, interactive} -> interactive
        :error -> stdin_terminal?(opts)
      end

    with {:ok, first} <- password(prompt, prompt_fun) do
      if interactive do
        case password(confirm_prompt, prompt_fun) do
          {:ok, ^first} -> {:ok, first}
          {:ok, _other} -> {:error, :password_mismatch}
          {:error, _reason} = error -> error
        end
      else
        {:ok, first}
      end
    end
  end

  defp stdin_terminal?(opts) do
    case Keyword.get(opts, :stdin_terminal?, &io_stdin_terminal?/0) do
      fun when is_function(fun, 0) -> fun.()
      value -> value == true
    end
  end

  defp io_stdin_terminal? do
    case :io.getopts() do
      opts when is_list(opts) -> Keyword.get(opts, :stdin, false) == true
      _ -> false
    end
  catch
    _kind, _reason -> false
  end

  @doc """
  Asks a yes/no question, unless `yes: true` already answered it for a
  non-interactive run. Anything other than an explicit yes is `:aborted`.
  """
  def confirm(prompt, opts \\ []) do
    if Keyword.get(opts, :yes) == true do
      :ok
    else
      prompt_fun = Keyword.get(opts, :prompt_fun, &echo_line/1)

      case prompt_fun.(prompt) do
        {:ok, answer} ->
          if String.downcase(String.trim(answer)) in ["y", "yes"] do
            :ok
          else
            {:error, :aborted}
          end

        {:error, :no_input} ->
          {:error, :aborted}
      end
    end
  end

  defp flag_or_env(opts, flag, env) do
    case Keyword.get(opts, flag) do
      nil -> env_value(env)
      value -> {:ok, value}
    end
  end

  # Trimmed like a prompt line: a value written with `echo` or `$(cat file)`
  # carries a trailing newline, and a value hashed from "secret\n" is not the
  # "secret" a browser sends back. The prompt already trims, so this only
  # makes the two sources agree.
  defp env_value(name) do
    case System.get_env(name) do
      nil -> :no_value
      value -> {:ok, String.trim(value)}
    end
  end

  # An echoed read for values that are not secrets. :eof is what a closed
  # stdin answers: refuse rather than pretend nothing was asked.
  defp echo_line(prompt) do
    IO.write(:stderr, prompt)

    case IO.gets("") do
      :eof -> {:error, :no_input}
      line -> {:ok, String.trim(line)}
    end
  end

  # :io.get_password/0 takes an io device, not a prompt, so the prompt is
  # written first. The no-echo primitive needs a terminal (OTP 28 and up),
  # so a pipe falls back to an echoed read; a closed stdin answers
  # :no_input there, which is the refusal. A line that was read but cannot
  # become a string answers :no_input too: the echo fallback would read a
  # second line after the first was already consumed.
  defp no_echo_line(prompt) do
    case no_echo_read(prompt) do
      {:ok, value} -> {:ok, String.trim(value)}
      :fallback -> echo_line("")
      error -> error
    end
  end

  defp no_echo_read(prompt) do
    if function_exported?(:io, :get_password, 0) do
      IO.write(:stderr, prompt)

      try do
        case :io.get_password() do
          answer when is_list(answer) or is_binary(answer) -> {:ok, to_string(answer)}
          _no_data -> :fallback
        end
      rescue
        _ -> {:error, :no_input}
      catch
        _kind, _reason -> :fallback
      end
    else
      :fallback
    end
  end
end
