defmodule Pesque.AccountWebSessionsTest do
  use Pesque.DataCase, async: false

  import Ecto.Query

  alias Pesque.Accounts
  alias Pesque.Accounts.WebSession
  alias Pesque.OAuth
  alias Pesque.OAuth.Token
  alias Pesque.Repo
  alias PesqueWeb.ConnCase
  alias PesqueWeb.OAuthCase, as: Client

  setup do
    ConnCase.put_mode(:multi)
    %{user: ConnCase.insert_account("web-session")}
  end

  test "a browser session stores only token hashes and expires", %{user: user} do
    assert {:ok, issued} = Accounts.create_web_session(user)
    assert is_binary(issued.token)
    assert is_binary(issued.csrf_token)

    assert [row] = Repo.all(WebSession)
    refute row.token_hash == issued.token
    refute row.csrf_token == issued.token
    assert {:ok, fetched} = Accounts.fetch_web_session(issued.token)
    assert fetched.did == user.did

    row
    |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(:second), -1, :second))
    |> Repo.update!()

    assert Accounts.fetch_web_session(issued.token) == {:error, :invalid_session}
  end

  test "logout and password changes revoke browser sessions", %{user: user} do
    {:ok, first} = Accounts.create_web_session(user)
    {:ok, second} = Accounts.create_web_session(user)

    assert :ok = Accounts.delete_web_session(first.token)
    assert Accounts.fetch_web_session(first.token) == {:error, :invalid_session}
    assert {:ok, _} = Accounts.fetch_web_session(second.token)

    assert :ok = Accounts.reset_password(user, "a much better password")
    assert Accounts.fetch_web_session(second.token) == {:error, :invalid_session}
    refute Repo.exists?(from s in WebSession, where: s.did == ^user.did)
    assert {:ok, _} = Accounts.verify_login(user.handle, "a much better password")
  end

  test "OAuth sessions are listed by account and revoked without touching another account", %{
    user: user
  } do
    other = ConnCase.insert_account("other-oauth")
    key = Client.dpop_key()
    granted = Client.tokens_for(user, key)
    _other_granted = Client.tokens_for(other, Client.dpop_key())

    assert [session] = OAuth.list_sessions(user.did)
    assert session.client_id == granted.params["client_id"]
    assert session.scope == granted.params["scope"]
    assert is_binary(session.session_id)
    assert %DateTime{} = session.inserted_at

    stranger = Repo.one!(from t in Token, where: t.did == ^other.did, limit: 1)

    assert {:ok, 0} = OAuth.revoke_session(user.did, stranger.session_id)
    assert {:ok, 2} = OAuth.revoke_session(user.did, session.session_id)
    assert OAuth.list_sessions(user.did) == []
    assert length(OAuth.list_sessions(other.did)) == 1
  end
end
