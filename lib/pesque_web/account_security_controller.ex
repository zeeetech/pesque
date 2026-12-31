defmodule PesqueWeb.AccountSecurityController do
  @moduledoc """
  The account's email, two-factor and password settings.
  """

  use Phoenix.Controller, formats: [:html]
  use Gettext, backend: PesqueWeb.Gettext

  alias Pesque.Accounts
  alias PesqueWeb.AccountHTML
  alias PesqueWeb.AccountPage
  alias PesqueWeb.Plugs.AccountSession

  def show(conn, _params) do
    render_security(conn, nil)
  end

  def request_email_confirmation(conn, _params) do
    user = conn.assigns.current_user

    case Accounts.request_email_confirmation(user) do
      {:ok, _issued} ->
        conn
        |> AccountSession.put_flash(:email_confirmation_sent)
        |> redirect(to: "/account/security")

      {:error, reason} ->
        render_security(conn, reason)
    end
  end

  def confirm_email(conn, params) do
    user = conn.assigns.current_user

    case Accounts.confirm_email(user, user.email, params["token"]) do
      :ok ->
        conn
        |> AccountSession.put_flash(:email_confirmed)
        |> redirect(to: "/account/security")

      {:error, reason} ->
        render_security(conn, reason)
    end
  end

  def request_email_update(conn, _params) do
    user = conn.assigns.current_user

    case Accounts.request_email_update(user) do
      {:ok, _issued} ->
        conn
        |> AccountSession.put_flash(:email_update_requested)
        |> redirect(to: "/account/security")

      {:error, reason} ->
        render_security(conn, reason)
    end
  end

  def update_email(conn, params) do
    user = conn.assigns.current_user

    case Accounts.update_email(user, params["email"], params["token"]) do
      {:ok, _updated} ->
        conn
        |> AccountSession.put_flash(:email_updated)
        |> redirect(to: "/account/security")

      {:error, reason} ->
        render_security(conn, reason)
    end
  end

  def update_email_factor(conn, params) do
    user = conn.assigns.current_user

    case enabled(params["enabled"]) do
      true ->
        update_email_factor(conn, user, params["token"], true, :email_factor_enabled)

      false ->
        update_email_factor(conn, user, params["token"], false, :email_factor_disabled)

      :error ->
        render_security(conn, :invalid_email_auth_factor)
    end
  end

  defp update_email_factor(conn, user, token, enabled, flash) do
    case Accounts.update_email(user, user.email, token, enabled) do
      {:ok, _updated} ->
        conn
        |> AccountSession.put_flash(flash)
        |> redirect(to: "/account/security")

      {:error, reason} ->
        render_security(conn, reason)
    end
  end

  def update_password(conn, params) do
    user = conn.assigns.current_user

    result =
      with {:ok, _user} <- verify_current_password(user, params["current_password"]),
           :ok <- check_password_confirmation(params["password"], params["password_confirmation"]),
           :ok <- Accounts.reset_password(user, params["password"]) do
        :ok
      end

    case result do
      :ok ->
        conn
        |> AccountSession.log_out()
        |> AccountSession.put_flash(:password_changed)
        |> redirect(to: "/account/login")

      {:error, reason} ->
        render_security(conn, reason)
    end
  end

  defp verify_current_password(user, current_password) when is_binary(current_password) do
    case Accounts.verify_login(user.handle, current_password) do
      {:ok, _user} -> {:ok, user}
      :error -> {:error, :invalid_password}
    end
  end

  defp verify_current_password(_user, _current_password),
    do: {:error, :invalid_password}

  defp check_password_confirmation(password, confirmation)
       when is_binary(password) and password == confirmation,
       do: :ok

  defp check_password_confirmation(_password, _confirmation),
    do: {:error, :password_mismatch}

  defp enabled(true), do: true
  defp enabled("true"), do: true
  defp enabled(false), do: false
  defp enabled("false"), do: false
  defp enabled(_other), do: :error

  defp render_security(conn, error) do
    assigns = %{
      user: conn.assigns.current_user,
      csrf_token: conn.assigns.account_csrf_token,
      flash: conn.assigns[:account_flash],
      page: :security,
      error: error
    }

    AccountPage.render(conn, gettext("security"), AccountHTML.security(assigns))
  end
end
