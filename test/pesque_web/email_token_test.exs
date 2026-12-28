defmodule PesqueWeb.EmailTokenTest do
  @moduledoc """
  The four email-code endpoints: requestEmailConfirmation/confirmEmail and
  requestPasswordReset/resetPassword.
  """

  use PesqueWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog, only: [capture_log: 2]

  alias Pesque.Accounts
  alias Pesque.Accounts.Token
  alias Pesque.Repo
  alias PesqueWeb.OAuthCase, as: Client

  @request_email "/xrpc/com.atproto.server.requestEmailConfirmation"
  @confirm_email "/xrpc/com.atproto.server.confirmEmail"
  @request_update "/xrpc/com.atproto.server.requestEmailUpdate"
  @update_email "/xrpc/com.atproto.server.updateEmail"
  @request_reset "/xrpc/com.atproto.server.requestPasswordReset"
  @reset "/xrpc/com.atproto.server.resetPassword"
  @request_id "0123456789abcdef0123456789abcdef"

  setup do
    clear_email_rate_limits()
    alice = insert_account("alice")

    %{alice: alice, token: token(alice)}
  end

  describe "requestEmailConfirmation" do
    test "needs a token" do
      assert xrpc_post(@request_email, %{}, nil).status == 401
    end

    test "records a code and answers an empty object", ctx do
      conn = xrpc_post(@request_email, %{}, ctx.token)

      assert conn.status == 200
      assert JSON.decode!(conn.resp_body) == %{}
      assert Repo.aggregate(from(t in Token, where: t.purpose == :email), :count) == 1
    end
  end

  describe "confirmEmail" do
    test "spends the code and stamps the account", ctx do
      code = issue_email_code(ctx.alice)

      conn = xrpc_post(@confirm_email, %{"email" => ctx.alice.email, "token" => code}, ctx.token)

      assert conn.status == 200
      assert JSON.decode!(conn.resp_body) == %{}
      assert Accounts.get_user(ctx.alice.did).email_confirmed_at
    end

    test "an email that is not the account's answers InvalidEmail", ctx do
      code = issue_email_code(ctx.alice)

      conn =
        xrpc_post(@confirm_email, %{"email" => "else@localhost", "token" => code}, ctx.token)

      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"] == "InvalidEmail"
    end

    test "an unknown code answers InvalidToken", ctx do
      conn =
        xrpc_post(@confirm_email, %{"email" => ctx.alice.email, "token" => "nope"}, ctx.token)

      assert conn.status == 401
      assert JSON.decode!(conn.resp_body)["error"] == "InvalidToken"
    end

    test "a spent code answers InvalidToken", ctx do
      code = issue_email_code(ctx.alice)
      xrpc_post(@confirm_email, %{"email" => ctx.alice.email, "token" => code}, ctx.token)

      conn = xrpc_post(@confirm_email, %{"email" => ctx.alice.email, "token" => code}, ctx.token)

      assert conn.status == 401
    end
  end

  describe "requestPasswordReset" do
    test "is reachable with no token and mints a code silently", ctx do
      conn = xrpc_post(@request_reset, %{"email" => ctx.alice.email}, nil)

      assert conn.status == 200
      assert JSON.decode!(conn.resp_body) == %{}
      assert Repo.aggregate(from(t in Token, where: t.purpose == :reset_password), :count) == 1
    end

    test "an unknown address answers the same and mints nothing", _ctx do
      conn = xrpc_post(@request_reset, %{"email" => "nobody@localhost"}, nil)

      assert conn.status == 200
      assert Repo.aggregate(from(t in Token, where: t.purpose == :reset_password), :count) == 0
    end

    test "needs an email" do
      assert xrpc_post(@request_reset, %{}, nil).status == 400
    end
  end

  describe "resetPassword" do
    test "spends the code and changes the password", ctx do
      code = issue_reset_code(ctx.alice)

      conn = xrpc_post(@reset, %{"token" => code, "password" => "a new password"}, nil)

      assert conn.status == 200
      assert {:ok, _user} = Accounts.verify_login(ctx.alice.handle, "a new password")
    end

    test "a bad code answers InvalidToken", _ctx do
      conn = xrpc_post(@reset, %{"token" => "nope", "password" => "a new password"}, nil)

      assert conn.status == 401
      assert JSON.decode!(conn.resp_body)["error"] == "InvalidToken"
    end

    test "a too-short password is refused", ctx do
      code = issue_reset_code(ctx.alice)

      conn = xrpc_post(@reset, %{"token" => code, "password" => "short"}, nil)

      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"] == "InvalidRequest"
    end
  end

  describe "requestEmailUpdate / updateEmail" do
    test "an unconfirmed account needs no token to move", ctx do
      conn = xrpc_post(@request_update, %{}, ctx.token)

      assert conn.status == 200
      assert JSON.decode!(conn.resp_body) == %{"tokenRequired" => false}

      conn = xrpc_post(@update_email, %{"email" => "new@localhost"}, ctx.token)

      assert conn.status == 200
      assert Accounts.get_user(ctx.alice.did).email == "new@localhost"
    end

    test "a confirmed account is told a token is required, then accepts the code", ctx do
      confirmed = confirm(ctx.alice)

      conn = xrpc_post(@request_update, %{}, ctx.token)

      assert conn.status == 200
      assert JSON.decode!(conn.resp_body) == %{"tokenRequired" => true}

      # Without the code the move is refused with the lexicon's own error.
      conn = xrpc_post(@update_email, %{"email" => "new@localhost"}, ctx.token)

      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"] == "TokenRequired"

      {:ok, %{token: code}} = Accounts.request_email_update(confirmed)

      conn = xrpc_post(@update_email, %{"email" => "new@localhost", "token" => code}, ctx.token)

      assert conn.status == 200

      updated = Accounts.get_user(ctx.alice.did)
      assert updated.email == "new@localhost"
      # The new address is unconfirmed until its own code is spent.
      assert is_nil(updated.email_confirmed_at)
    end

    test "needs an authenticated session", _ctx do
      assert xrpc_post(@update_email, %{"email" => "new@localhost"}, nil).status == 401
    end

    test "the official client's enable-2FA request needs no token", ctx do
      confirmed = confirm(ctx.alice)

      conn =
        xrpc_post(
          @update_email,
          %{"email" => confirmed.email, "emailAuthFactor" => true},
          ctx.token
        )

      assert conn.status == 200
      assert Accounts.get_user(confirmed.did).email_auth_factor
    end

    test "enabling 2FA is idempotent for the same confirmed address", ctx do
      confirmed = confirm(ctx.alice)
      body = %{"email" => confirmed.email, "emailAuthFactor" => true}

      assert xrpc_post(@update_email, body, ctx.token).status == 200
      assert xrpc_post(@update_email, body, ctx.token).status == 200
    end

    test "2FA cannot be enabled while changing or without confirming the address", ctx do
      for email <- [ctx.alice.email, "new@localhost"] do
        conn =
          xrpc_post(
            @update_email,
            %{"email" => email, "emailAuthFactor" => true},
            ctx.token
          )

        assert conn.status == 400
        assert error(conn) == "InvalidRequest"
      end

      refute Accounts.get_user(ctx.alice.did).email_auth_factor
    end

    test "changing the address disables 2FA with the old address", ctx do
      confirmed = confirm(ctx.alice)

      assert xrpc_post(
               @update_email,
               %{"email" => confirmed.email, "emailAuthFactor" => true},
               ctx.token
             ).status == 200

      {:ok, %{token: code}} = Accounts.request_email_update(confirmed)

      assert xrpc_post(
               @update_email,
               %{"email" => "new@localhost", "token" => code},
               ctx.token
             ).status == 200

      refute Accounts.get_user(confirmed.did).email_auth_factor
    end

    test "a stale enable request cannot arm 2FA after a concurrent email change", ctx do
      stale = confirm(ctx.alice)

      stale
      |> Pesque.Accounts.User.email_changeset("new@localhost")
      |> Repo.update!()

      assert {:error, :email_auth_factor_requires_verified_email} =
               Accounts.update_email(stale, stale.email, nil, true)

      current = Accounts.get_user(stale.did)
      assert current.email == "new@localhost"
      refute current.email_auth_factor
    end
  end

  describe "email second-factor login" do
    @session "/xrpc/com.atproto.server.createSession"
    @password "hunter2hunter2"

    test "a password alone requests a code and does not create a session", ctx do
      confirmed = confirm(ctx.alice)

      assert xrpc_post(
               @update_email,
               %{"email" => confirmed.email, "emailAuthFactor" => true},
               ctx.token
             ).status == 200

      conn = login(confirmed, nil)

      assert conn.status == 401
      assert error(conn) == "AuthFactorTokenRequired"
      refute JSON.decode!(conn.resp_body)["accessJwt"]
    end

    test "the emailed code completes login and session responses expose the factor", ctx do
      confirmed = confirm(ctx.alice)

      assert xrpc_post(
               @update_email,
               %{"email" => confirmed.email, "emailAuthFactor" => true},
               ctx.token
             ).status == 200

      assert login(confirmed, nil).status == 401
      {:ok, %{token: code}} = Accounts.request_email_confirmation(confirmed)
      conn = login(confirmed, code)

      assert conn.status == 200
      body = JSON.decode!(conn.resp_body)
      assert body["emailAuthFactor"] == true

      session =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> body["accessJwt"])
        |> dispatch(Endpoint, :get, "/xrpc/com.atproto.server.getSession")

      assert JSON.decode!(session.resp_body)["emailAuthFactor"] == true
    end

    test "an app password bypasses the email factor", ctx do
      confirmed = confirm(ctx.alice)

      assert xrpc_post(
               @update_email,
               %{"email" => confirmed.email, "emailAuthFactor" => true},
               ctx.token
             ).status == 200

      {:ok, app_password} = Accounts.create_app_password(confirmed, "client", false)

      conn =
        xrpc_post(
          @session,
          %{"identifier" => confirmed.handle, "password" => app_password.password},
          nil
        )

      assert conn.status == 200
    end

    defp login(user, auth_factor_token) do
      body = %{"identifier" => user.handle, "password" => @password}

      body =
        if auth_factor_token, do: Map.put(body, "authFactorToken", auth_factor_token), else: body

      xrpc_post(@session, body, nil)
    end
  end

  describe "authorization" do
    test "app password sessions cannot request or change the email", ctx do
      for privileged <- [false, true],
          {path, body} <- email_mutations(ctx.alice) do
        conn = post_json(path, body, app_password_session(ctx.alice, privileged))

        assert conn.status == 403, "#{path} accepted an app password session"
        assert error(conn) == "InsufficientScope"
      end
    end

    test "account:email?action=read cannot request or change the email", ctx do
      session = oauth_session(ctx.alice, "atproto account:email?action=read")

      for {path, body} <- email_mutations(ctx.alice) do
        conn = authorized_post(session, path, body)

        assert conn.status == 403, "#{path} accepted a read-only email grant"
        assert error(conn) == "InsufficientScope"
      end
    end

    test "account:email?action=manage requests confirmation and update", ctx do
      session = oauth_session(ctx.alice, "atproto account:email?action=manage")

      assert authorized_post(session, @request_email, %{}).status == 200
      clear_email_rate_limits()
      assert authorized_post(session, @request_update, %{}).status == 200
    end
  end

  test "requestEmailConfirmation spends the write budget on address and account", ctx do
    address = address()
    address_key = {:address, :write, address}
    account_key = {:account, :write, :did, digest(ctx.alice.did)}

    on_exit(fn ->
      forget_rate_limit(address_key)
      forget_rate_limit(account_key)
    end)

    conn = post_json(@request_email, %{}, ctx.token, address)

    assert conn.status == 200
    assert {"ratelimit-limit", "600"} in conn.resp_headers
    assert rate_limit_count(address_key) >= 1
    assert rate_limit_count(account_key) >= 1

    exhaust_rate_limit(address_key)
    exhaust_rate_limit(account_key)

    conn = post_json(@request_email, %{}, ctx.token, address)

    assert conn.status == 429
    assert error(conn) == "RateLimitExceeded"
  end

  test "email delivery requests have a resend cooldown", ctx do
    assert post_json(@request_email, %{}, ctx.token).status == 200
    conn = post_json(@request_email, %{}, ctx.token)

    assert conn.status == 429
    assert error(conn) == "RateLimitExceeded"
  end

  describe "token logging" do
    test "email and reset tokens stay out of info logs by default", ctx do
      put_log_tokens(false)
      user = confirm(ctx.alice)

      output =
        with_info_logs(fn ->
          assert {:ok, _issued} = Accounts.request_email_confirmation(user)
          assert {:ok, _issued} = Accounts.request_email_update(user)
          assert {:ok, _issued} = Accounts.request_password_reset(user)
        end)

      refute output =~ "token="
      refute Regex.match?(~r/[A-Z2-7]{5}-[A-Z2-7]{5}/, output)
    end

    test "log_tokens true writes the issued email tokens", ctx do
      put_log_tokens(true)
      _user = confirm(ctx.alice)

      output =
        with_info_logs(fn ->
          assert post_json(@request_update, %{}, ctx.token).status == 200
        end)

      assert output =~ "token="
      assert Regex.match?(~r/[A-Z2-7]{5}-[A-Z2-7]{5}/, output)
    end
  end

  defp confirm(user) do
    {:ok, %{token: token}} = Accounts.request_email_confirmation(user)
    :ok = Accounts.confirm_email(user, user.email, token)
    Accounts.get_user(user.did)
  end

  defp issue_email_code(user) do
    {:ok, %{token: token}} = Accounts.request_email_confirmation(user)
    token
  end

  defp issue_reset_code(user) do
    {:ok, %{token: token}} = Accounts.request_password_reset(user)
    token
  end

  defp email_mutations(user) do
    [
      {@request_email, %{}},
      {@confirm_email, %{"email" => user.email, "token" => "nope"}},
      {@request_update, %{}},
      {@update_email, %{"email" => "new@localhost", "token" => "nope"}}
    ]
  end

  defp app_password_session(user, privileged) do
    {:ok, credential} =
      Accounts.create_app_password(user, "matrix" <> unique("tier"), privileged)

    row =
      Enum.find(Accounts.list_app_passwords(user.did), &(&1.name == credential.name)) ||
        flunk("the credential row is gone")

    {:ok, session} = Accounts.issue_session(user.did, app_password: row)
    session.access_jwt
  end

  defp oauth_session(user, scope) do
    key = Client.dpop_key()

    granted =
      Client.tokens_for(user, key,
        client_id: Client.client_id(scope: scope),
        scope: scope
      )

    %{
      key: key,
      token: Client.json(granted.token_conn)["access_token"],
      nonce: Client.nonce_from(granted.token_conn)
    }
  end

  defp post_json(path, body, token, address \\ address()) do
    build_conn()
    |> put_req_header("x-request-id", @request_id)
    |> put_req_header("x-forwarded-for", address)
    |> put_req_header("content-type", "application/json")
    |> maybe_auth(token)
    |> dispatch(Endpoint, :post, path, JSON.encode!(body))
  end

  defp authorized_post(session, path, body, address \\ address()) do
    build_conn()
    |> put_req_header("x-request-id", @request_id)
    |> put_req_header("x-forwarded-for", address)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "DPoP " <> session.token)
    |> put_req_header(
      "dpop",
      Client.proof(session.key, "POST", path, nonce: session.nonce, ath: session.token)
    )
    |> dispatch(Endpoint, :post, path, JSON.encode!(body))
  end

  defp maybe_auth(conn, nil), do: conn
  defp maybe_auth(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  defp address do
    <<a, b, _::binary>> = :crypto.strong_rand_bytes(4)
    "203.0.#{a}.#{b}"
  end

  defp rate_limit_count(key) do
    :pesque_rate_limit
    |> :ets.tab2list()
    |> Enum.filter(fn {{bucket_key, _window}, _count, _window_ms} -> bucket_key == key end)
    |> Enum.map(fn {_bucket, count, _window_ms} -> count end)
    |> Enum.max(fn -> 0 end)
  end

  defp exhaust_rate_limit(key) do
    for {{bucket_key, window}, _count, window_ms} <- :ets.tab2list(:pesque_rate_limit),
        bucket_key == key do
      :ets.insert(:pesque_rate_limit, {{bucket_key, window}, 600, window_ms})
    end
  end

  defp forget_rate_limit(key) do
    for {{bucket_key, window}, _count, _window_ms} <- :ets.tab2list(:pesque_rate_limit),
        bucket_key == key do
      :ets.delete(:pesque_rate_limit, {bucket_key, window})
    end
  end

  defp digest(value) do
    value
    |> String.slice(0, 320)
    |> then(&:crypto.hash(:sha256, &1))
    |> binary_part(0, 16)
  end

  defp with_info_logs(fun) do
    Logger.configure(level: :info)

    try do
      capture_log([metadata: [:token]], fun)
    after
      Logger.configure(level: :warning)
    end
  end

  defp put_log_tokens(value) do
    previous = Application.fetch_env(:pesque, :log_tokens)

    on_exit(fn ->
      case previous do
        {:ok, previous_value} -> Application.put_env(:pesque, :log_tokens, previous_value)
        :error -> Application.delete_env(:pesque, :log_tokens)
      end
    end)

    Application.put_env(:pesque, :log_tokens, value)
  end

  defp error(conn), do: JSON.decode!(conn.resp_body)["error"]

  defp clear_email_rate_limits do
    for {{bucket_key, _window} = key, _count, _window_ms} <-
          :ets.tab2list(:pesque_rate_limit),
        elem(bucket_key, 1) in [:email_delivery, :email_cooldown] do
      :ets.delete(:pesque_rate_limit, key)
    end
  end
end
