defmodule PesqueWeb.AccountCase do
  @moduledoc """
  A small cookie-aware browser for the account pages.

  Requests still go through the real endpoint. The helpers only carry response
  cookies into the next request and add the CSRF field a browser would submit.
  """

  import ExUnit.Assertions
  import Phoenix.ConnTest
  import Plug.Conn

  alias PesqueWeb.Endpoint

  @password "hunter2hunter2"
  @session_cookie "pesque_account"
  @csrf_cookie "pesque_account_csrf"

  def password, do: @password

  def account_get(path, cookies \\ %{}, host \\ Pesque.hostname()) do
    :get
    |> request(path, nil, cookies, host)
  end

  def account_post(path, params \\ %{}, cookies \\ %{}, host \\ Pesque.hostname()) do
    params = Map.put_new(params, "_csrf_token", Map.get(cookies, @csrf_cookie, ""))
    request(:post, path, params, cookies, host)
  end

  def browser_cookies(conn, previous \\ %{}) do
    Enum.reduce(conn.resp_cookies, previous, fn
      {name, %{value: value}}, cookies -> Map.put(cookies, name, value)
      {name, _deleted}, cookies -> Map.delete(cookies, name)
    end)
  end

  def log_in(user, password \\ @password) do
    page = account_get("/account/login")
    cookies = browser_cookies(page)

    conn =
      account_post(
        "/account/login",
        %{"identifier" => user.handle, "password" => password},
        cookies
      )

    assert conn.status == 302
    assert get_resp_header(conn, "location") == ["/account"]
    browser_cookies(conn, cookies)
  end

  def confirm_email(user) do
    user
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.force_change(:email_confirmed_at, DateTime.utc_now(:second))
    |> Pesque.Repo.update!()
  end

  def session_cookie, do: @session_cookie
  def csrf_cookie, do: @csrf_cookie

  defp request(method, path, params, cookies, host) do
    conn =
      build_conn()
      |> Map.put(:host, host)
      |> Map.put(:remote_ip, {203, 0, 113, unique_address()})
      |> put_req_header("accept", "text/html")
      |> put_req_header("accept-language", "en")

    conn =
      Enum.reduce(cookies, conn, fn {name, value}, acc -> put_req_cookie(acc, name, value) end)

    dispatch(conn, Endpoint, method, path, params)
  end

  defp unique_address, do: :erlang.unique_integer([:positive]) |> rem(253) |> Kernel.+(1)
end
