defmodule Pesque.Cli.Invite do
  @moduledoc """
  Mints invite codes for closed registration. The admin gate lives in the
  XRPC plug, not in the domain function, so an operator verb can call it
  directly.
  """

  use Gettext, backend: PesqueWeb.Gettext

  alias Pesque.Accounts
  alias Pesque.Cli.Input
  alias Pesque.Cli.Runtime
  alias Pesque.Control.Client

  @usage "usage: pesque invite create [--count N] [--uses N] [--for DID]"

  def run(["--help"]), do: {:help, @usage}
  def run(["-h"]), do: {:help, @usage}
  def run(["help", "create"]), do: {:help, @usage}
  def run(["help"]), do: {:help, @usage}

  def run(["create" | argv]) do
    with {:ok, opts, []} <-
           Input.options(argv, [count: :integer, uses: :integer, for: :string], @usage),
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
          print_groups(
            Enum.map(groups, fn group ->
              %{account: group["account"], codes: group["codes"]}
            end),
            uses
          )

        {:error, :unavailable} ->
          Pesque.Cli.Debug.note("live server is not running; applying directly to database")

          case Accounts.create_invite_codes(count, uses, for_dids) do
            {:ok, groups} ->
              print_groups(groups, uses)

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
end
