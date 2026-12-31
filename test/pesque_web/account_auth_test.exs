defmodule PesqueWeb.AccountAuthTest do
  use PesqueWeb.ConnCase, async: false

  import Ecto.Query
  import PesqueWeb.AccountCase

  alias Pesque.Accounts.Token
  alias Pesque.Accounts.WebSession
  alias Pesque.Repo

  setup do
    %{user: insert_account("browser-login")}
  end

  test "protected pages redirect to login and public pages are uncached forms", %{user: user} do
    conn = account_get("/account")
    assert conn.status == 302
    assert get_resp_header(conn, "location") == ["/account/login"]

    conn = account_get("/account/login")
    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "form-action 'self'"
    refute conn.resp_body =~ "<script"
    assert conn.resp_body =~ ~s(name="_csrf_token")
    assert conn.resp_body =~ ~s(value="#{conn.resp_cookies[csrf_cookie()].value}")
    assert conn.resp_cookies[csrf_cookie()].http_only
    refute conn.resp_body =~ user.email
  end

  test "the account area is not served on a hosted handle", %{user: user} do
    conn = account_get("/account/login", %{}, user.handle)
    assert conn.status == 404
  end

  test "the main password signs in with secure scoped cookies", %{user: user} do
    page = account_get("/account/login")
    cookies = browser_cookies(page)

    conn =
      account_post(
        "/account/login",
        %{"identifier" => user.handle, "password" => password()},
        cookies
      )

    assert conn.status == 302
    assert get_resp_header(conn, "location") == ["/account"]
    assert conn.resp_cookies[session_cookie()].http_only
    assert conn.resp_cookies[session_cookie()].same_site == "Lax"
    assert conn.resp_cookies[session_cookie()].path == "/account"
    assert conn.resp_cookies[session_cookie()].secure == false

    cookies = browser_cookies(conn, cookies)
    overview = account_get("/account", cookies)
    assert overview.status == 200
    assert overview.resp_body =~ user.handle
    assert overview.resp_body =~ user.did
    assert overview.resp_body =~ user.email
    assert overview.resp_body =~ ~s(href="/account/security")
    assert overview.resp_body =~ ~s(href="/account/apps")
  end

  test "an app password cannot open account management", %{user: user} do
    {:ok, app_password} = Accounts.create_app_password(user, "browser", false)
    page = account_get("/account/login")
    cookies = browser_cookies(page)

    conn =
      account_post(
        "/account/login",
        %{"identifier" => user.handle, "password" => app_password.password},
        cookies
      )

    assert conn.status == 200
    assert conn.resp_body =~ "App passwords"
    refute Map.has_key?(conn.resp_cookies, session_cookie())
    assert Repo.aggregate(WebSession, :count) == 0
  end

  test "a bad CSRF token cannot log in or mutate an account", %{user: user} do
    page = account_get("/account/login")
    cookies = browser_cookies(page)

    conn =
      account_post(
        "/account/login",
        %{"identifier" => user.handle, "password" => password(), "_csrf_token" => "wrong"},
        cookies
      )

    assert conn.status == 403
    assert Repo.aggregate(WebSession, :count) == 0

    cookies = log_in(user)

    conn =
      account_post(
        "/account/deactivate",
        %{"_csrf_token" => "wrong"},
        cookies
      )

    assert conn.status == 403
    assert Accounts.get_user(user.did).active
  end

  test "email two-factor sign-in uses a password-proven challenge and spends its code", %{
    user: user
  } do
    user = confirm_email(user)

    user =
      user
      |> Ecto.Changeset.change(email_auth_factor: true)
      |> Repo.update!()

    page = account_get("/account/login")
    cookies = browser_cookies(page)

    challenge =
      account_post(
        "/account/login",
        %{"identifier" => user.handle, "password" => password()},
        cookies
      )

    assert challenge.status == 200
    assert challenge.resp_body =~ "verification code"
    refute challenge.resp_body =~ ~s(name="password")
    refute challenge.resp_body =~ password()
    cookies = browser_cookies(challenge, cookies)

    assert Repo.exists?(from t in Token, where: t.did == ^user.did and t.purpose == :email)
    {:ok, %{token: code}} = Accounts.request_email_confirmation(user)

    conn = account_post("/account/login", %{"auth_factor_token" => code}, cookies)
    assert conn.status == 302
    cookies = browser_cookies(conn, cookies)
    assert account_get("/account", cookies).status == 200

    reused = account_post("/account/login", %{"auth_factor_token" => code}, cookies)
    assert reused.status != 302 or get_resp_header(reused, "location") != ["/account"]
  end

  test "password recovery is uniform and a reset signs out browser sessions", %{user: user} do
    cookies = log_in(user)
    page = account_get("/account/forgot-password")
    request_cookies = browser_cookies(page)

    known =
      account_post(
        "/account/forgot-password",
        %{"email" => user.email},
        request_cookies
      )

    unknown_page = account_get("/account/forgot-password")

    unknown =
      account_post(
        "/account/forgot-password",
        %{"email" => "nobody@localhost"},
        browser_cookies(unknown_page)
      )

    assert known.status == unknown.status
    assert get_resp_header(known, "location") == get_resp_header(unknown, "location")
    assert Repo.aggregate(from(t in Token, where: t.purpose == :reset_password), :count) == 1

    {:ok, %{token: code}} = Accounts.request_password_reset(user)
    reset_page = account_get("/account/reset-password?token=" <> code)
    reset_cookies = browser_cookies(reset_page)

    mismatch =
      account_post(
        "/account/reset-password",
        %{
          "token" => code,
          "password" => "new browser password",
          "password_confirmation" => "different"
        },
        reset_cookies
      )

    assert mismatch.status == 200

    reset =
      account_post(
        "/account/reset-password",
        %{
          "token" => code,
          "password" => "new browser password",
          "password_confirmation" => "new browser password"
        },
        reset_cookies
      )

    assert reset.status == 302
    assert {:ok, _} = Accounts.verify_login(user.handle, "new browser password")
    assert Accounts.fetch_web_session(cookies[session_cookie()]) == {:error, :invalid_session}
    assert account_get("/account", cookies).status == 302
  end

  test "logout is a POST and destroys the server-side session", %{user: user} do
    cookies = log_in(user)
    raw_token = cookies[session_cookie()]

    assert account_get("/account/logout", cookies).status == 404

    conn = account_post("/account/logout", %{}, cookies)
    assert conn.status == 302
    assert get_resp_header(conn, "location") == ["/account/login"]
    assert Accounts.fetch_web_session(raw_token) == {:error, :invalid_session}
  end
end
