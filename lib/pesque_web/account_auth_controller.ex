defmodule PesqueWeb.AccountAuthController do
  @moduledoc """
  The browser sign-in and password recovery pages.

  Sign-in establishes a server-side web session only after the account
  password, and its email factor when one is enabled, has been proven. An app
  password is a client credential, not a browser credential, so it is refused
  here rather than narrowed into a session.
  """

  use Phoenix.Controller, formats: [:html]
  use Gettext, backend: PesqueWeb.Gettext

  alias Pesque.Accounts
  alias PesqueWeb.AccountHTML
  alias PesqueWeb.AccountPage
  alias PesqueWeb.Plugs.AccountSession

  def login(%{method: "GET"} = conn, params) do
    if conn.assigns[:current_user] do
      redirect(conn, to: "/account")
    else
      render_login(conn, params["identifier"], nil, false)
    end
  end

  def login(conn, params) do
    password = params["password"]

    if is_binary(password) and password != "" do
      login_with_password(conn, params)
    else
      login_with_factor(conn, params["auth_factor_token"])
    end
  end

  def logout(conn, _params) do
    conn
    |> AccountSession.log_out()
    |> redirect(to: "/account/login")
  end

  def forgot_password(conn, _params) do
    render_forgot_password(conn, nil, nil)
  end

  def request_password_reset(conn, params) do
    if is_binary(params["email"]) do
      _ = Accounts.request_password_reset(params["email"])
    end

    redirect(conn, to: "/account/reset-password")
  end

  def reset_password(conn, params) do
    render_reset_password(conn, params["token"], nil)
  end

  def reset_password_with_token(conn, params) do
    token = params["token"]

    with :ok <- confirm_password(params),
         :ok <- Accounts.reset_password_with_token(token, params["password"]) do
      conn
      |> AccountSession.log_out()
      |> AccountSession.put_flash(:password_reset)
      |> redirect(to: "/account/login")
    else
      {:error, reason} ->
        render_reset_password(conn, token, reason)
    end
  end

  defp confirm_password(%{"password" => password, "password_confirmation" => password})
       when is_binary(password),
       do: :ok

  defp confirm_password(_params), do: {:error, :password_mismatch}

  defp login_with_password(conn, params) do
    identifier = params["identifier"]

    case Accounts.verify_session_credentials(
           identifier,
           params["password"],
           params["auth_factor_token"]
         ) do
      {:ok, user, nil} ->
        conn
        |> AccountSession.log_in(user)
        |> redirect(to: "/account")

      {:ok, _user, app_password} when not is_nil(app_password) ->
        render_login(conn, identifier, :app_password_not_allowed, false)

      {:error, :auth_factor_required} ->
        start_login_challenge(conn, identifier, params["password"])

      _other ->
        render_login(conn, identifier, :invalid_credentials, false)
    end
  end

  defp login_with_factor(conn, token) when is_binary(token) and token != "" do
    with %{did: _did} = user <- AccountSession.login_challenge_user(conn),
         {:ok, verified, nil} <- Accounts.verify_email_factor(user, token) do
      conn
      |> AccountSession.log_in(verified)
      |> redirect(to: "/account")
    else
      _other -> render_login(conn, nil, :invalid_auth_factor, true)
    end
  end

  defp login_with_factor(conn, _token) do
    render_login(conn, nil, :invalid_credentials, false)
  end

  defp start_login_challenge(conn, identifier, password) do
    case Accounts.verify_login(identifier, password) do
      {:ok, user} ->
        conn
        |> AccountSession.start_login_challenge(user)
        |> render_login(identifier, nil, true)

      :error ->
        render_login(conn, identifier, :invalid_credentials, false)
    end
  end

  defp render_login(conn, identifier, error, two_factor) do
    body =
      AccountHTML.login(%{
        csrf_token: conn.assigns.account_csrf_token,
        identifier: identifier,
        error: error,
        two_factor: two_factor
      })

    AccountPage.render(conn, gettext("sign in"), body)
  end

  defp render_forgot_password(conn, email, error) do
    body =
      AccountHTML.forgot_password(%{
        csrf_token: conn.assigns.account_csrf_token,
        email: email,
        error: error
      })

    AccountPage.render(conn, gettext("forgot password"), body)
  end

  defp render_reset_password(conn, token, error) do
    body =
      AccountHTML.reset_password(%{
        csrf_token: conn.assigns.account_csrf_token,
        token: token,
        error: error
      })

    AccountPage.render(conn, gettext("reset password"), body)
  end
end
