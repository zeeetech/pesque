defmodule PesqueWeb.AccountController do
  @moduledoc """
  The signed-in account overview and the actions that change or export the
  account itself.
  """

  use Phoenix.Controller, formats: [:html]
  use Gettext, backend: PesqueWeb.Gettext

  import Plug.Conn, only: [put_resp_header: 3]

  alias Pesque.Accounts
  alias Pesque.Did
  alias PesqueWeb.AccountHTML
  alias PesqueWeb.AccountPage
  alias PesqueWeb.Plugs.AccountSession
  alias PesqueWeb.Xrpc.SyncController

  def show(conn, _params) do
    render_overview(conn, conn.assigns.current_user, nil)
  end

  def handle(conn, params) do
    user = conn.assigns.current_user

    with {:ok, handle} <- desired_handle(user, params),
         {:ok, _updated} <- Accounts.update_handle(user, handle) do
      conn
      |> AccountSession.put_flash(:handle_updated)
      |> redirect(to: "/account")
    else
      {:error, reason} ->
        render_overview(conn, user, reason, handle_domain: params["handle_domain"])
    end
  end

  def export(conn, _params) do
    user = conn.assigns.current_user

    conn
    |> put_resp_header(
      "content-disposition",
      ~s(attachment; filename="#{export_filename(user.handle)}")
    )
    |> SyncController.get_repo(%{"did" => user.did})
  end

  def deactivate(conn, _params) do
    user = conn.assigns.current_user

    case Accounts.deactivate_account(user) do
      {:ok, _did} ->
        conn
        |> AccountSession.put_flash(:account_deactivated)
        |> redirect(to: "/account")

      {:error, reason} ->
        render_overview(conn, user, reason)
    end
  end

  def activate(conn, _params) do
    user = conn.assigns.current_user

    case Accounts.activate_account(user) do
      {:ok, _did} ->
        conn
        |> AccountSession.put_flash(:account_activated)
        |> redirect(to: "/account")

      {:error, reason} ->
        render_overview(conn, user, reason)
    end
  end

  def request_delete(conn, _params) do
    user = conn.assigns.current_user

    case Accounts.request_account_delete(user) do
      {:ok, _issued} ->
        conn
        |> AccountSession.put_flash(:account_delete_requested)
        |> redirect(to: "/account")

      {:error, reason} ->
        render_overview(conn, user, reason)
    end
  end

  def delete(conn, params) do
    user = conn.assigns.current_user

    case Accounts.delete_account(user, user.did, params["password"], params["token"]) do
      {:ok, _did} ->
        conn
        |> AccountSession.log_out()
        |> redirect(to: "/")

      {:error, reason} ->
        render_overview(conn, user, reason)
    end
  end

  defp desired_handle(user, params) do
    if handle_fixed?(user) do
      {:ok, Pesque.handle_domain()}
    else
      with label when is_binary(label) <- params["handle"],
           {:ok, label} <- Did.normalize_username(label),
           {:ok, domain} <- wanted_domain(params["handle_domain"]) do
        {:ok, label <> "." <> domain}
      else
        _other -> {:error, :invalid_handle}
      end
    end
  end

  defp wanted_domain(domain) when is_binary(domain) do
    domain = domain |> String.trim() |> String.downcase()

    if domain in Pesque.handle_domains() do
      {:ok, domain}
    else
      {:error, :invalid_handle}
    end
  end

  defp wanted_domain(_domain), do: {:error, :invalid_handle}

  defp selected_domain(user) do
    case handle_domain_from(user.handle, Pesque.handle_domains()) do
      nil -> Pesque.handle_domain()
      domain -> domain
    end
  end

  defp handle_domain_from(handle, domains) do
    domains
    |> Enum.filter(&handle_under_domain?(handle, &1))
    |> Enum.sort_by(&String.length/1, :desc)
    |> List.first()
  end

  defp handle_under_domain?(handle, domain) when is_binary(handle) and is_binary(domain) do
    handle == domain or String.ends_with?(handle, "." <> domain)
  end

  defp handle_under_domain?(_handle, _domain), do: false

  defp handle_fixed?(user) do
    Pesque.mode() == :single and String.starts_with?(user.did, "did:web:")
  end

  defp render_overview(conn, user, error, opts \\ []) do
    assigns = %{
      user: user,
      csrf_token: conn.assigns.account_csrf_token,
      handle_domains: Pesque.handle_domains(),
      handle_domain: Keyword.get(opts, :handle_domain) || selected_domain(user),
      handle_fixed: handle_fixed?(user),
      flash: conn.assigns[:account_flash],
      page: :overview,
      error: error,
      invite_codes: invite_codes(user)
    }

    AccountPage.render(conn, gettext("your account"), AccountHTML.overview(assigns))
  end

  defp invite_codes(user) do
    case Pesque.mode() do
      :multi -> Accounts.invite_codes_for(user.did)
      _other -> []
    end
  end

  defp export_filename(handle) when is_binary(handle) do
    handle =
      handle
      |> String.replace(~r/[^A-Za-z0-9.-]/, "_")
      |> String.trim(".")

    if(handle == "", do: "account", else: handle) <> ".car"
  end

  defp export_filename(_handle), do: "account.car"
end
