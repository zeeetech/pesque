defmodule PesqueWeb.Plugs.RequireAccount do
  @moduledoc """
  Requires the browser session loaded by `PesqueWeb.Plugs.AccountSession`.

  The redirect is to the account login page, not the root: a protected account
  page is asking the person to continue the account flow, not to start over.
  """

  import Phoenix.Controller, only: [redirect: 2]
  import Plug.Conn, only: [halt: 1]

  alias Pesque.Accounts.User

  def init(opts), do: opts

  def call(conn, _opts) do
    case conn.assigns[:current_user] do
      %User{} ->
        conn

      _other ->
        conn
        |> redirect(to: "/account/login")
        |> halt()
    end
  end
end
