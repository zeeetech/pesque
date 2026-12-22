defmodule PesqueWeb.ConsentPageTest do
  @moduledoc """
  The consent page's shell, its policy and its language, over a real pushed
  request. The flow itself is covered elsewhere; this is about what the page a
  person is asked to trust looks like and what it is allowed to load.
  """

  use PesqueWeb.ConnCase, async: false

  alias Pesque.OAuth.Request
  alias Pesque.Repo
  alias PesqueWeb.OAuthCase, as: Client

  setup do
    %{key: Client.dpop_key()}
  end

  defp consent(key, lang \\ nil) do
    pushed = Client.par(key)
    Client.authorize_page(pushed.request_uri, pushed.params["client_id"], lang)
  end

  test "the consent page renders the shared shell and no script", %{key: key} do
    conn = consent(key)

    assert conn.status == 200
    assert conn |> get_resp_header("content-type") |> hd() =~ "text/html"
    assert conn.resp_body =~ "/assets/zeetech.css"
    refute conn.resp_body =~ "<script"
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "the consent policy allows the form, its redirect and the stylesheet", %{key: key} do
    csp = consent(key) |> get_resp_header("content-security-policy") |> hd()

    assert csp =~ "form-action 'self' http://127.0.0.1:8080"
    assert csp =~ "style-src 'self'"
    refute csp =~ "unsafe-inline"
    refute csp =~ "unsafe-eval"
  end

  test "a native client's private-use scheme may receive the redirect", %{key: key} do
    client_id = "https://knoten.zeetech.io/client-metadata.json"
    redirect_uri = "io.zeetech.knoten:/callback"
    request_uri = "urn:ietf:params:oauth:request_uri:" <> Client.state()
    pkce = Client.pkce()

    Repo.insert!(%Request{
      request_uri_hash: Request.hash(request_uri),
      client_id: client_id,
      redirect_uri: redirect_uri,
      state: Client.state(),
      scope: "atproto",
      code_challenge: pkce.challenge,
      code_challenge_method: "S256",
      dpop_jkt: Client.dpop_key_jkt(key),
      expires_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(300, :second)
    })

    csp =
      Client.authorize_page(request_uri, client_id)
      |> get_resp_header("content-security-policy")
      |> hd()

    # RFC 8252 native apps redirect to a private-use scheme written `scheme:/path`,
    # which carries no host. The consent form's answer is a redirect there, and the
    # browser checks `form-action` against it, so the scheme has to be named or the
    # redirect is silently refused and the app never receives its code.
    assert csp =~ "form-action 'self' io.zeetech.knoten:"
  end

  test "the consent page defaults to Portuguese", %{key: key} do
    body = consent(key).resp_body

    assert body =~ "Autorizar"
    assert body =~ "Senha"
  end

  test "the consent page answers in English when the browser asks", %{key: key} do
    body = consent(key, "en").resp_body

    assert body =~ "Authorize"
    assert body =~ "Password"
  end

  test "the cancel button skips HTML validation so denying needs no credentials", %{key: key} do
    body = consent(key).resp_body

    assert body =~ ~r/<button[^>]*value="deny"[^>]*formnovalidate/
  end

  test "wrong credentials from a browser re-render the consent page with notice and preserved input",
       %{key: key} do
    scope = "atproto transition:generic transition:email"
    pushed = Client.par(key, client_id: Client.client_id(scope: scope), scope: scope)

    conn =
      build_conn()
      |> put_req_header("accept", "text/html,application/xhtml+xml")
      |> put_req_header("accept-language", "en")
      |> dispatch(Endpoint, :post, "/oauth/authorize", %{
        "client_id" => pushed.params["client_id"],
        "request_uri" => pushed.request_uri,
        "identifier" => "alice.localhost",
        "password" => "wrong-password",
        "decision" => "approve",
        "scopes" => ["transition:generic"]
      })

    assert conn.status == 401
    assert conn |> get_resp_header("content-type") |> hd() =~ "text/html"
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert conn.resp_body =~ ~s(class="notice error" role="alert")
    assert conn.resp_body =~ "Invalid handle, email, or password"
    assert conn.resp_body =~ ~s(value="alice.localhost")
    refute conn.resp_body =~ "wrong-password"
    assert conn.resp_body =~ ~s(value="transition:generic" checked)
    refute conn.resp_body =~ ~s(value="transition:email" checked)
  end

  test "an unknown request_uri renders HTML for a browser and JSON for a client" do
    query =
      URI.encode_query(%{
        "client_id" => "https://client.example/meta.json",
        "request_uri" => "urn:ietf:params:oauth:request_uri:does-not-exist"
      })

    browser =
      build_conn()
      |> put_req_header("accept", "text/html")
      |> put_req_header("accept-language", "en")
      |> dispatch(Endpoint, :get, "/oauth/authorize?" <> query, nil)

    assert browser.status == 400
    assert browser |> get_resp_header("content-type") |> hd() =~ "text/html"
    assert get_resp_header(browser, "cache-control") == ["no-store"]
    assert browser.resp_body =~ "This sign-in link is not valid."
    assert browser.resp_body =~ "/assets/zeetech.css"

    api = dispatch(build_conn(), Endpoint, :get, "/oauth/authorize?" <> query, nil)

    assert api.status == 400
    assert api |> get_resp_header("content-type") |> hd() =~ "application/json"
    assert JSON.decode!(api.resp_body)["error"] == "invalid_request"
  end
end
