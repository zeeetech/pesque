defmodule PesqueWeb.AccountAppsController do
  @moduledoc """
  The OAuth sessions and app passwords an account can review and revoke.
  """

  use Phoenix.Controller, formats: [:html]
  use Gettext, backend: PesqueWeb.Gettext

  alias Pesque.Accounts
  alias Pesque.OAuth
  alias PesqueWeb.AccountHTML
  alias PesqueWeb.AccountPage
  alias PesqueWeb.Plugs.AccountSession

  def show(conn, _params) do
    render_apps(conn)
  end

  def revoke_oauth(conn, params) do
    user = conn.assigns.current_user
    session_id = params["session_id"]

    if is_binary(session_id) do
      {:ok, _count} = OAuth.revoke_session(user.did, session_id)

      conn
      |> AccountSession.put_flash(:oauth_session_revoked)
      |> redirect(to: "/account/apps")
    else
      render_apps(conn, :invalid_session)
    end
  end

  def revoke_all_oauth(conn, _params) do
    user = conn.assigns.current_user
    {:ok, _count} = OAuth.revoke_all(user.did)

    conn
    |> AccountSession.put_flash(:oauth_sessions_revoked)
    |> redirect(to: "/account/apps")
  end

  def create_app_password(conn, params) do
    user = conn.assigns.current_user
    privileged = params["privileged"] in [true, "true", "on", "1"]

    case Accounts.create_app_password(user, params["name"], privileged) do
      {:ok, app_password} ->
        render_apps(conn, nil, app_password)

      {:error, reason} ->
        render_apps(conn, reason)
    end
  end

  def revoke_app_password(conn, params) do
    user = conn.assigns.current_user

    case Accounts.revoke_app_password(user, params["name"]) do
      :ok ->
        conn
        |> AccountSession.put_flash(:app_password_revoked)
        |> redirect(to: "/account/apps")

      {:error, reason} ->
        render_apps(conn, reason)
    end
  end

  defp render_apps(conn, error \\ nil, new_app_password \\ nil) do
    user = conn.assigns.current_user

    assigns = %{
      user: user,
      csrf_token: conn.assigns.account_csrf_token,
      sessions: OAuth.list_sessions(user.did),
      app_passwords: Accounts.list_app_passwords(user.did),
      new_app_password: new_app_password,
      flash: conn.assigns[:account_flash],
      page: :apps,
      error: error
    }

    AccountPage.render(conn, gettext("apps"), AccountHTML.apps(assigns))
  end
end
