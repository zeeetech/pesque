defmodule PesqueWeb.Plugs.AccountSession do
  @moduledoc """
  Loads the browser session used by the account pages.

  The session is a raw token in `pesque_account`; the domain stores only its
  hash. A request without one, or with one whose row is expired or gone, is an
  anonymous account request. The CSRF token is a double-submit value: an
  anonymous GET gets one, and an authenticated request takes the token stored
  with its web session and writes it back to the cookie.

  The flash and login challenge are signed because they carry state a browser
  must not be able to choose. The login challenge only proves that the password
  step happened; the controller still decides whether the second factor is
  satisfied before calling `log_in/2`.
  """

  import Plug.Conn

  alias Pesque.Accounts
  alias Pesque.Accounts.User
  alias Pesque.Secret
  alias PesqueWeb.Csp
  alias PesqueWeb.ErrorHTML
  alias PesqueWeb.Host

  @session_cookie "pesque_account"
  @csrf_cookie "pesque_account_csrf"
  @flash_cookie "pesque_account_flash"
  @login_cookie "pesque_account_login"

  @cookie_path "/account"
  @session_max_age 7 * 24 * 60 * 60
  @challenge_max_age 5 * 60

  @flash_salt "account flash"
  @challenge_salt "account login challenge"

  @safe_methods ["GET", "HEAD"]

  @doc """
  Adds the account session to a request under this server's own name.

  A handle page is a different surface, so an account path reached under a
  hosted handle is answered as not found before any cookie is read.
  """
  def init(opts), do: opts

  def call(conn, _opts) do
    if Host.server_host?(conn.host, [Pesque.hostname()]) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("content-security-policy", Csp.form())
      |> fetch_cookies()
      |> load_session()
      |> load_flash()
      |> prepare_csrf()
      |> verify_csrf()
    else
      conn
      |> ErrorHTML.not_found()
      |> halt()
    end
  end

  @doc """
  Starts a browser session and makes it the request's identity.

  The login challenge is spent here: once a session exists, the proof that a
  password was checked is no longer useful and should not outlive it.
  """
  def log_in(conn, %User{} = user) do
    conn = fetch_cookies(conn)
    {:ok, web_session} = Accounts.create_web_session(user)

    conn
    |> put_resp_cookie(@session_cookie, web_session.token, session_cookie_opts())
    |> put_resp_cookie(@csrf_cookie, web_session.csrf_token, cookie_opts())
    |> delete_cookie(@login_cookie)
    |> assign(:web_session, web_session)
    |> assign(:current_user, user)
    |> assign(:account_csrf_token, web_session.csrf_token)
  end

  @doc """
  Ends the server-side session and expires the browser's account cookies.

  The raw cookie is the only token this request holds: the fetched session has
  the hash, not the token, so deletion is keyed by the cookie itself.
  """
  def log_out(conn) do
    conn = fetch_cookies(conn)
    _ = delete_web_session(conn)

    conn
    |> delete_cookie(@session_cookie)
    |> delete_cookie(@csrf_cookie)
    |> delete_cookie(@login_cookie)
    |> assign(:web_session, nil)
    |> assign(:current_user, nil)
    |> assign(:account_csrf_token, nil)
  end

  @doc "Stores a single-use flash message for the next account page."
  def put_flash(conn, message) when is_atom(message) do
    value = Plug.Crypto.sign(Secret.get(), @flash_salt, message)
    put_resp_cookie(conn, @flash_cookie, value, cookie_opts())
  end

  @doc "Records that the password step succeeded, for the next five minutes."
  def start_login_challenge(conn, %User{} = user) do
    expires_at = System.system_time(:second) + @challenge_max_age

    value =
      Plug.Crypto.sign(
        Secret.get(),
        @challenge_salt,
        %{did: user.did, expires_at: expires_at},
        max_age: @challenge_max_age
      )

    put_resp_cookie(
      conn,
      @login_cookie,
      value,
      Keyword.put(cookie_opts(), :max_age, @challenge_max_age)
    )
  end

  @doc "The account a valid, unexpired login challenge names, or nil."
  def login_challenge_user(conn) do
    conn = fetch_cookies(conn)
    challenge = conn.cookies[@login_cookie]
    now = System.system_time(:second)

    with true <- is_binary(challenge) and challenge != "",
         {:ok, %{did: did, expires_at: expires_at}} <-
           Plug.Crypto.verify(Secret.get(), @challenge_salt, challenge,
             max_age: @challenge_max_age
           ),
         true <- is_binary(did) and is_integer(expires_at) and expires_at > now,
         %User{} = user <- Accounts.get_user(did) do
      user
    else
      _other -> nil
    end
  end

  @doc "Expires the password-proven login challenge without starting a session."
  def clear_login_challenge(conn), do: delete_cookie(conn, @login_cookie)

  defp load_session(conn) do
    case conn.cookies[@session_cookie] do
      token when is_binary(token) and token != "" ->
        case Accounts.fetch_web_session(token) do
          {:ok, web_session} -> load_user(conn, web_session)
          _other -> no_session(conn)
        end

      _other ->
        no_session(conn)
    end
  end

  defp load_user(conn, web_session) do
    case Accounts.get_user(web_session.did) do
      %User{} = user ->
        conn
        |> assign(:web_session, web_session)
        |> assign(:current_user, user)

      _other ->
        no_session(conn)
    end
  end

  defp no_session(conn) do
    conn
    |> assign(:web_session, nil)
    |> assign(:current_user, nil)
  end

  defp load_flash(conn) do
    case Map.fetch(conn.cookies, @flash_cookie) do
      {:ok, flash} ->
        conn = delete_cookie(conn, @flash_cookie)

        case Plug.Crypto.verify(Secret.get(), @flash_salt, flash) do
          {:ok, message} when is_atom(message) -> assign(conn, :account_flash, message)
          _other -> assign(conn, :account_flash, nil)
        end

      :error ->
        assign(conn, :account_flash, nil)
    end
  end

  defp prepare_csrf(conn) do
    case session_csrf(conn) do
      csrf when is_binary(csrf) ->
        assign(conn, :account_csrf_token, csrf)

      nil ->
        conn = maybe_issue_csrf(conn)

        csrf =
          conn.cookies[@csrf_cookie] ||
            get_in(conn.resp_cookies, [@csrf_cookie, :value])

        assign(conn, :account_csrf_token, csrf)
    end
  end

  defp maybe_issue_csrf(%{method: "GET"} = conn) do
    case conn.cookies[@csrf_cookie] do
      token when is_binary(token) and token != "" ->
        conn

      _other ->
        put_resp_cookie(conn, @csrf_cookie, random_token(), cookie_opts())
    end
  end

  defp maybe_issue_csrf(conn), do: conn

  defp verify_csrf(conn) do
    if conn.method in @safe_methods or valid_csrf?(conn) do
      synchronize_csrf(conn)
    else
      conn
      |> ErrorHTML.render_status(403, cache_control: "no-store")
      |> halt()
    end
  end

  defp valid_csrf?(conn) do
    submitted = submitted_csrf(conn)
    cookie = conn.cookies[@csrf_cookie]
    session = session_csrf(conn)

    secure_equal?(submitted, cookie) and
      (is_nil(session) or secure_equal?(submitted, session))
  end

  defp submitted_csrf(conn) do
    case conn.body_params do
      %{} = params -> Map.get(params, "_csrf_token")
      _other -> nil
    end
  end

  defp synchronize_csrf(conn) do
    case session_csrf(conn) do
      csrf when is_binary(csrf) ->
        conn
        |> put_resp_cookie(@csrf_cookie, csrf, cookie_opts())
        |> assign(:account_csrf_token, csrf)

      nil ->
        conn
    end
  end

  defp session_csrf(conn) do
    case {conn.assigns[:current_user], conn.assigns[:web_session]} do
      {%User{}, %{csrf_token: csrf}} when is_binary(csrf) -> csrf
      _other -> nil
    end
  end

  defp secure_equal?(left, right)
       when is_binary(left) and is_binary(right) and byte_size(left) > 0 and
              byte_size(left) == byte_size(right) do
    Plug.Crypto.secure_compare(left, right)
  end

  defp secure_equal?(_left, _right), do: false

  defp delete_web_session(conn) do
    case conn.cookies[@session_cookie] do
      token when is_binary(token) and token != "" -> Accounts.delete_web_session(token)
      _other -> :ok
    end
  end

  defp delete_cookie(conn, name) do
    delete_resp_cookie(conn, name, cookie_opts())
  end

  defp session_cookie_opts do
    Keyword.put(cookie_opts(), :max_age, @session_max_age)
  end

  defp cookie_opts do
    [
      path: @cookie_path,
      http_only: true,
      same_site: "Lax",
      secure: secure_cookies?()
    ]
  end

  defp secure_cookies? do
    match?(%URI{scheme: "https"}, URI.parse(Pesque.base_url()))
  end

  defp random_token do
    Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end
end
