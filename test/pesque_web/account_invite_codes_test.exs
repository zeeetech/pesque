defmodule PesqueWeb.AccountInviteCodesTest do
  @moduledoc """
  com.atproto.server.getAccountInviteCodes.
  """

  use PesqueWeb.ConnCase, async: false

  import Ecto.Query

  alias Pesque.Accounts
  alias Pesque.Accounts.InviteCode
  alias Pesque.Repo
  alias PesqueWeb.OAuthCase, as: Client

  @path "/xrpc/com.atproto.server.getAccountInviteCodes"
  @request_id "0123456789abcdef0123456789abcdef"

  setup do
    alice = insert_account("alice")

    %{alice: alice, token: token(alice)}
  end

  test "needs a token" do
    assert xrpc_get(@path).status == 401
  end

  test "answers the codes earmarked for the account", ctx do
    {:ok, [%{codes: [code]}]} = Accounts.create_invite_codes(1, 2, [ctx.alice.did])

    assert [entry] = read(ctx.token)["codes"]
    assert entry["code"] == code
    assert entry["available"] == 2
    assert entry["forAccount"] == ctx.alice.did
    assert entry["disabled"] == false
    assert entry["uses"] == []
    assert is_binary(entry["createdBy"])
  end

  test "a code created for nobody belongs to no account", ctx do
    {:ok, _} = Accounts.create_invite_codes(1, 1, [])

    assert read(ctx.token)["codes"] == []
  end

  test "includeUsed false drops a code with no uses left", ctx do
    {:ok, [%{codes: [code]}]} = Accounts.create_invite_codes(1, 1, [ctx.alice.did])

    Repo.update_all(
      from(i in InviteCode, where: i.code == ^code),
      set: [uses: 1, used_by: ctx.alice.did, used_at: DateTime.utc_now()]
    )

    assert read(ctx.token, "?includeUsed=false")["codes"] == []

    assert [entry] = read(ctx.token, "?includeUsed=true")["codes"]
    assert entry["available"] == 0
    assert [%{"usedBy" => _did, "usedAt" => _at}] = entry["uses"]
  end

  test "app password sessions cannot read account invite codes", ctx do
    for privileged <- [false, true] do
      conn = xrpc_get(@path, app_password_session(ctx.alice, privileged))

      assert conn.status == 403
      assert JSON.decode!(conn.resp_body)["error"] == "InsufficientScope"
    end
  end

  test "a bare atproto OAuth token cannot read account invite codes", ctx do
    conn = authorized_get(oauth_session(ctx.alice, "atproto"), @path)

    assert conn.status == 403
    assert JSON.decode!(conn.resp_body)["error"] == "InsufficientScope"
  end

  defp read(token, query \\ "") do
    conn = xrpc_get(@path <> query, token)

    assert conn.status == 200
    JSON.decode!(conn.resp_body)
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

  defp authorized_get(session, path) do
    build_conn()
    |> put_req_header("x-request-id", @request_id)
    |> put_req_header("x-forwarded-for", address())
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "DPoP " <> session.token)
    |> put_req_header(
      "dpop",
      Client.proof(session.key, "GET", path, nonce: session.nonce, ath: session.token)
    )
    |> dispatch(Endpoint, :get, path, nil)
  end

  defp address do
    <<a, b, _::binary>> = :crypto.strong_rand_bytes(4)
    "203.0.#{a}.#{b}"
  end
end
