defmodule PesqueWeb.AccountManagementTest do
  use PesqueWeb.ConnCase, async: false

  import Ecto.Query
  import PesqueWeb.AccountCase

  alias Pesque.OAuth
  alias Pesque.OAuth.Token
  alias Pesque.Repo
  alias PesqueWeb.OAuthCase, as: Client

  setup do
    user = insert_account("account-manager")
    %{user: user, cookies: log_in(user)}
  end

  test "the handle form offers only configured domains and updates the selected handle" do
    user = create_account("handle-manager")
    cookies = log_in(user)

    on_exit(fn -> Application.delete_env(:pesque, :handle_domains) end)
    Application.put_env(:pesque, :handle_domains, ["localhost", "example.com"])

    page = account_get("/account", cookies)
    assert page.resp_body =~ ~s(<select id="handle_domain")
    assert page.resp_body =~ ~s(<option value="example.com")
    refute page.resp_body =~ ~s(<option value="evil.example")

    conn =
      account_post(
        "/account/handle",
        %{"handle" => "moved-account", "handle_domain" => "example.com"},
        cookies
      )

    assert conn.status == 302
    assert Accounts.get_user(user.did).handle == "moved-account.example.com"

    conn =
      account_post(
        "/account/handle",
        %{"handle" => "intruder", "handle_domain" => "evil.example"},
        cookies
      )

    assert conn.status == 200
    assert Accounts.get_user(user.did).handle == "moved-account.example.com"
  end

  test "repo export is an authenticated CAR download", %{cookies: cookies} do
    user = insert_repo_account("download-account")
    cookies = Map.merge(cookies, log_in(user))

    conn = account_get("/account/export", cookies)
    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["application/vnd.ipld.car; charset=utf-8"]
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "attachment"
    assert disposition =~ user.handle
    assert {_roots, blocks} = Pesque.Car.decode(conn.resp_body)
    assert map_size(blocks) > 0
  end

  test "email confirmation, address updates and the email factor follow the domain rules", ctx do
    page = account_get("/account/security", ctx.cookies)
    assert page.status == 200
    assert page.resp_body =~ ctx.user.email

    {:ok, %{token: confirmation}} = Accounts.request_email_confirmation(ctx.user)

    assert account_post(
             "/account/email/confirm",
             %{"token" => confirmation},
             ctx.cookies
           ).status == 302

    confirmed = Accounts.get_user(ctx.user.did)
    assert confirmed.email_confirmed_at

    assert account_post(
             "/account/email/2fa",
             %{"enabled" => "true"},
             ctx.cookies
           ).status == 302

    assert Accounts.get_user(ctx.user.did).email_auth_factor

    {:ok, %{token: update}} = Accounts.request_email_update(confirmed)

    assert account_post(
             "/account/email/update",
             %{"email" => "new-address@localhost", "token" => update},
             ctx.cookies
           ).status == 302

    updated = Accounts.get_user(ctx.user.did)
    assert updated.email == "new-address@localhost"
    assert is_nil(updated.email_confirmed_at)
    refute updated.email_auth_factor
  end

  test "changing a password checks the current password and confirmation", ctx do
    mismatch =
      account_post(
        "/account/password",
        %{
          "current_password" => password(),
          "password" => "a replacement password",
          "password_confirmation" => "different"
        },
        ctx.cookies
      )

    assert mismatch.status == 200
    assert {:ok, _} = Accounts.verify_login(ctx.user.handle, password())

    wrong =
      account_post(
        "/account/password",
        %{
          "current_password" => "wrong password",
          "password" => "a replacement password",
          "password_confirmation" => "a replacement password"
        },
        ctx.cookies
      )

    assert wrong.status == 200

    changed =
      account_post(
        "/account/password",
        %{
          "current_password" => password(),
          "password" => "a replacement password",
          "password_confirmation" => "a replacement password"
        },
        ctx.cookies
      )

    assert changed.status == 302
    assert {:ok, _} = Accounts.verify_login(ctx.user.handle, "a replacement password")
    assert Accounts.fetch_web_session(ctx.cookies[session_cookie()]) == {:error, :invalid_session}
  end

  test "OAuth apps and app passwords are listed and revocable", ctx do
    _granted = Client.tokens_for(ctx.user, Client.dpop_key())
    {:ok, app_password} = Accounts.create_app_password(ctx.user, "existing-client", true)

    page = account_get("/account/apps", ctx.cookies)
    assert page.status == 200
    assert page.resp_body =~ "http://localhost"
    assert page.resp_body =~ "transition:generic"
    assert page.resp_body =~ "existing-client"
    refute page.resp_body =~ app_password.password

    [session] = OAuth.list_sessions(ctx.user.did)

    assert account_post(
             "/account/oauth/revoke",
             %{"session_id" => session.session_id},
             ctx.cookies
           ).status == 302

    assert OAuth.list_sessions(ctx.user.did) == []

    created =
      account_post(
        "/account/app-passwords",
        %{"name" => "new-client", "privileged" => "true"},
        ctx.cookies
      )

    assert created.status == 200
    assert created.resp_body =~ "new-client"

    assert [new_password] =
             Accounts.list_app_passwords(ctx.user.did)
             |> Enum.filter(&(&1.name == "new-client"))

    assert new_password.privileged
    refute created.resp_body =~ new_password.password_hash

    next_page = account_get("/account/apps", ctx.cookies)
    refute Regex.run(~r/[a-z2-7]{4}-[a-z2-7]{4}-[a-z2-7]{4}-[a-z2-7]{4}/, next_page.resp_body)

    assert account_post(
             "/account/app-passwords/revoke",
             %{"name" => "new-client"},
             ctx.cookies
           ).status == 302

    refute Enum.any?(Accounts.list_app_passwords(ctx.user.did), &(&1.name == "new-client"))
    refute Repo.exists?(from t in Token, where: t.did == ^ctx.user.did and t.revoked == false)
  end

  test "deactivation is reversible and deletion requires its emailed code and password" do
    user = create_account("lifecycle-manager")
    cookies = log_in(user)

    assert account_post("/account/deactivate", %{}, cookies).status == 302
    refute Accounts.get_user(user.did).active

    page = account_get("/account", cookies)
    assert page.resp_body =~ "deactivated"

    assert account_post("/account/activate", %{}, cookies).status == 302
    assert Accounts.get_user(user.did).active

    assert account_post("/account/delete/request", %{}, cookies).status == 302
    {:ok, %{token: code}} = Accounts.request_account_delete(user)

    refused =
      account_post(
        "/account/delete",
        %{"token" => code, "password" => "wrong password"},
        cookies
      )

    assert refused.status == 200
    assert Accounts.get_user(user.did)

    deleted =
      account_post(
        "/account/delete",
        %{"token" => code, "password" => password()},
        cookies
      )

    assert deleted.status == 302
    refute Accounts.get_user(user.did)
    assert Accounts.fetch_web_session(cookies[session_cookie()]) == {:error, :invalid_session}
  end
end
