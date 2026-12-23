defmodule Pesque.Cli do
  @moduledoc """
  Release-side verb dispatch: `bin/pesque <verb> <argv>` arrives here through
  one fixed eval, and the answer is the exit code alone: 0 ok, 1 domain
  failure, 2 usage. `run/1` answers `:ok | {:error, reason} | {:usage, text} |
  {:help, text}`, and the fourth is the pleasant one: a `--help` the verb
  asked for prints on stdout with exit 0. Mix tasks run the same verbs
  through `run/1`, which answers instead of halting, so tests exercise
  dispatch without leaving the VM.
  """

  alias Pesque.Cli.{
    Account,
    Backup,
    Config,
    Crawl,
    Debug,
    Doctor,
    Explain,
    Invite,
    Locale,
    Migrate,
    Restore,
    Status,
    Style
  }

  @verbs ~w(account invite migrate doctor status backup restore config crawl)
  @secret_flags ~w(--plc-token --code --password --secret --token)
  @redacted "[REDACTED]"

  @doc "The verbs the release wrapper dispatches, in the order it names them."
  def verbs, do: @verbs

  @doc "The release entry: halts 0, 1 or 2 off the answer. Tests never call it."
  def main do
    case run(System.argv()) do
      :ok ->
        System.halt(0)

      {:help, text} ->
        IO.puts(text)
        System.halt(0)

      {:error, :doctor_failed} ->
        System.halt(1)

      {:error, reason} ->
        IO.puts(:stderr, Style.error("error: ") <> Explain.render(reason))
        System.halt(1)

      {:usage, text} ->
        IO.puts(:stderr, text)
        System.halt(2)
    end
  end

  @doc """
  Answers the verb: puts the CLI locale for the calling process, then
  dispatches. `main/0` and the mix tasks both come through here.
  """
  def run(argv) do
    {debug?, argv} = extract_debug(argv)
    Debug.put(debug?)
    Locale.put()
    Debug.log("dispatching: #{inspect(redact_secrets(argv))}")
    dispatch(argv)
  end

  defp redact_secrets(argv), do: redact_secrets(argv, [])

  defp redact_secrets([flag, _value | rest], acc) when flag in @secret_flags do
    redact_secrets(rest, [@redacted, flag | acc])
  end

  defp redact_secrets([arg | rest], acc) do
    case redacted_argument(arg) do
      {:secret, prefix} -> redact_secrets(rest, [prefix <> @redacted | acc])
      :plain -> redact_secrets(rest, [arg | acc])
    end
  end

  defp redact_secrets([], acc), do: Enum.reverse(acc)

  defp redacted_argument(arg) do
    Enum.find_value(@secret_flags, :plain, fn flag ->
      prefix = flag <> "="
      if String.starts_with?(arg, prefix), do: {:secret, prefix}
    end)
  end

  defp extract_debug(argv) do
    {debug?, argv} =
      Enum.reduce(argv, {false, []}, fn
        "--debug", {_debug?, rest} -> {true, rest}
        arg, {debug?, rest} -> {debug?, [arg | rest]}
      end)

    {debug?, Enum.reverse(argv)}
  end

  defp dispatch(["--help"]), do: {:help, usage()}
  defp dispatch(["-h"]), do: {:help, usage()}
  defp dispatch(["help"]), do: {:help, usage()}

  defp dispatch(["help", verb | rest]) when verb in @verbs do
    dispatch([verb | rest ++ ["--help"]])
  end

  defp dispatch(["help", unknown | _rest]), do: unknown_command(unknown)

  defp dispatch(["account" | rest]), do: Account.run(rest)
  defp dispatch(["invite" | rest]), do: Invite.run(rest)
  defp dispatch(["migrate" | rest]), do: Migrate.run(rest)
  defp dispatch(["doctor" | rest]), do: Doctor.run(rest)
  defp dispatch(["status" | rest]), do: Status.run(rest)
  defp dispatch(["backup" | rest]), do: Backup.run(rest)
  defp dispatch(["restore" | rest]), do: Restore.run(rest)
  defp dispatch(["config" | rest]), do: Config.run(rest)
  defp dispatch(["crawl" | rest]), do: Crawl.run(rest)
  defp dispatch([]), do: {:usage, usage()}

  defp dispatch([unknown | _rest]), do: unknown_command(unknown)

  defp unknown_command(command) do
    suggestion =
      case closest_verb(command) do
        nil -> ""
        verb -> "did you mean: #{verb}?\n\n"
      end

    {:usage, "unknown command: #{command}\n\n" <> suggestion <> usage()}
  end

  defp closest_verb(command) do
    @verbs
    |> Enum.map(&{&1, String.jaro_distance(command, &1)})
    |> Enum.reduce(nil, fn
      {verb, score}, nil when score >= 0.75 -> {verb, score}
      {verb, score}, {_best_verb, best_score} when score > best_score -> {verb, score}
      _candidate, best -> best
    end)
    |> case do
      nil -> nil
      {verb, _score} -> verb
    end
  end

  @doc """
  The verb menu. The passwords line is the contract: no `--password VALUE`
  exists anywhere in this surface.
  """
  def usage do
    """
    usage: pesque <verb> [flags]

      account create --handle H --email E [--identity web|plc] [--public-ip IP] [--json]
      account list [--status active|deactivated] [--grep PATTERN] [--json]
      account show (--did D | --handle H) [--json]
      account delete (--did D | --handle H) [--dry-run]
      account deactivate (--did D | --handle H)
      account activate (--did D | --handle H)
      account reset-password (--did D | --handle H)
      account token --purpose plc|email|password-reset (--did D | --handle H) [--json]
      account app-passwords (--did D | --handle H) [--json]
      account revoke-app-password (--did D | --handle H) --name N
      invite create [--count N] [--uses N] [--for DID] [--json]
      invite list [--include-used] [--json]
      invite revoke --code CODE
      migrate --old-pds URL --handle H --email E [--plc-token T]
      doctor [--local] [--json]
      status [--json]
      backup [--out DIR]
      restore (--archive PATH | PATH) [--dry-run] [--yes]
      config validate [--json]
      config template [--out PATH]
      crawl [--json]

    Examples:
      pesque doctor
      pesque status --json
      pesque account create --handle alice.example.com --email alice@example.com
      pesque account token --purpose plc --handle alice.example.com

    Verbs that support --json write one JSON object on stdout and keep errors on
    stderr; every verb accepts --help (-h). Pass --debug (or set PESQUE_DEBUG=1)
    for dispatch and control-socket diagnostics; set NO_COLOR=1 to disable color.

    Passwords come from a no-echo prompt, or from a line on stdin so they can be
    piped, never argv or the environment.
    """
  end
end
