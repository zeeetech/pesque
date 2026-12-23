defmodule Pesque.Cli.Invite do
  @moduledoc """
  Mints, lists, and revokes invite codes for closed registration. The admin
  gate lives in the XRPC plug, not in the domain function, so an operator verb
  can call it directly.
  """

  use Gettext, backend: PesqueWeb.Gettext

  alias Pesque.Accounts
  alias Pesque.Accounts.InviteCode
  alias Pesque.Cli.Input
  alias Pesque.Cli.Output
  alias Pesque.Cli.Runtime
  alias Pesque.Control.Client

  @code_width 16
  @uses_width 10
  @for_width 40

  @usage """
  usage: pesque invite <subcommand> [flags]

    create [--count N] [--uses N] [--for DID] [--json]
    list [--include-used] [--json]
    revoke --code CODE

  Examples:
    pesque invite create --count 3 --uses 1
    pesque invite list --json
    pesque invite revoke --code ABCD1234
  """

  @sub_usage %{
    "create" => """
    usage: pesque invite create [--count N] [--uses N] [--for DID] [--json]
    """,
    "list" => "usage: pesque invite list [--include-used] [--json]\n",
    "revoke" => "usage: pesque invite revoke --code CODE\n"
  }

  def run(["--help"]), do: {:help, @usage}
  def run(["-h"]), do: {:help, @usage}

  def run(["help", sub]) do
    case @sub_usage do
      %{^sub => usage} -> {:help, usage}
      _ -> {:usage, @usage}
    end
  end

  def run(["help"]), do: {:help, @usage}

  def run(["create" | argv]) do
    with {:ok, opts, []} <-
           Input.options(
             argv,
             [count: :integer, uses: :integer, for: :string, json: :boolean],
             @sub_usage["create"]
           ),
         :ok <- Runtime.start() do
      count = opts[:count] || 1
      uses = opts[:uses] || 1
      for_dids = if opts[:for], do: [opts[:for]], else: []

      case Client.call("invite.create", %{
             "count" => count,
             "uses" => uses,
             "for_dids" => for_dids
           }) do
        {:ok, %{"groups" => groups}} ->
          groups =
            Enum.map(groups, fn group ->
              %{account: group_value(group, :account), codes: group_value(group, :codes)}
            end)

          print_created(groups, uses, opts)

        {:error, :unavailable} ->
          Pesque.Cli.Debug.note("live server is not running; applying directly to database")

          case Accounts.create_invite_codes(count, uses, for_dids) do
            {:ok, groups} ->
              print_created(groups, uses, opts)

            {:error, reason} ->
              {:error, reason}
          end

        {:error, {:remote, reason}} ->
          {:error, reason}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def run(["list" | argv]) do
    with {:ok, opts, []} <-
           Input.options(
             argv,
             [include_used: :boolean, json: :boolean],
             @sub_usage["list"]
           ),
         :ok <- Runtime.start() do
      codes = Accounts.list_invite_codes(include_used: opts[:include_used] == true)

      if opts[:json] do
        Output.json(%{"invites" => Enum.map(codes, &invite_json/1)})
      else
        print_codes(codes)
      end

      :ok
    end
  end

  def run(["revoke" | argv]) do
    with {:ok, opts, []} <-
           Input.options(argv, [code: :string], @sub_usage["revoke"]),
         {:ok, code} <- invite_code(opts),
         :ok <- Runtime.start() do
      case Client.call("invite.revoke", %{"code" => code}) do
        {:ok, %{"status" => "ok"}} ->
          IO.puts("revoked invite code #{code}")
          :ok

        {:error, :unavailable} ->
          Pesque.Cli.Debug.note("live server is not running; applying directly to database")

          case Accounts.revoke_invite_code(code) do
            :ok ->
              IO.puts("revoked invite code #{code}")
              :ok

            {:error, reason} ->
              {:error, reason}
          end

        {:error, {:remote, reason}} ->
          {:error, reason}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def run(_argv), do: {:usage, @usage}

  defp print_created(groups, uses, opts) do
    if opts[:json] do
      Output.json(%{
        "invites" =>
          Enum.map(groups, fn group ->
            %{
              "account" => group_value(group, :account),
              "codes" => group_value(group, :codes),
              "uses" => uses
            }
          end)
      })
    else
      print_groups(groups, uses)
    end
  end

  # /signup exists only under multi (the SignupController is gated on the
  # mode), so the ready link is printed only there. Under single the
  # codes print bare, with the one line that says how accounts get made instead.
  defp print_groups(groups, uses) do
    for %{account: account, codes: codes} <- groups do
      case account do
        nil -> IO.puts("codes any account can spend, each good for #{uses}:")
        did -> IO.puts("codes for #{did}, each good for #{uses}:")
      end

      Enum.each(codes, &IO.puts(code_line(&1)))
    end

    if Pesque.mode() != :multi do
      IO.puts(
        gettext(
          "under single there is no signup page; accounts are made with pesque account create"
        )
      )
    end

    :ok
  end

  defp code_line(code) do
    if Pesque.mode() == :multi do
      "  #{Pesque.base_url()}/signup?code=#{code}"
    else
      "  #{code}"
    end
  end

  defp group_value(group, key) do
    Map.get(group, key) || Map.get(group, Atom.to_string(key))
  end

  defp print_codes([]), do: IO.puts(gettext("no invite codes found"))

  defp print_codes(codes) do
    IO.puts(invite_header())
    Enum.each(codes, &print_invite_row/1)
  end

  defp invite_header do
    String.pad_trailing("CODE", @code_width) <>
      String.pad_trailing("USES", @uses_width) <>
      String.pad_trailing("FOR", @for_width) <> " CREATED"
  end

  defp print_invite_row(invite) do
    (String.pad_trailing(invite.code, @code_width) <>
       String.pad_trailing("#{invite.uses}/#{invite.use_count}", @uses_width) <>
       String.pad_trailing(for_label(invite.for_accounts), @for_width) <>
       " " <>
       stamp(invite.inserted_at))
    |> IO.puts()
  end

  defp for_label(nil), do: "any"
  defp for_label([]), do: "any"
  defp for_label(accounts), do: Enum.join(accounts, ", ")

  defp invite_json(%InviteCode{} = invite) do
    %{
      "code" => invite.code,
      "uses" => invite.uses,
      "use_count" => invite.use_count,
      "for_accounts" => invite.for_accounts,
      "used_by" => invite.used_by,
      "used_at" => stamp_json(invite.used_at),
      "inserted_at" => stamp_json(invite.inserted_at)
    }
  end

  defp stamp(nil), do: "-"
  defp stamp(datetime), do: DateTime.to_iso8601(datetime)

  defp stamp_json(nil), do: nil
  defp stamp_json(datetime), do: DateTime.to_iso8601(datetime)

  defp invite_code(opts) do
    case String.trim(opts[:code] || "") do
      "" -> {:usage, "an invite code is required\n\n" <> @sub_usage["revoke"]}
      code -> {:ok, code}
    end
  end
end
