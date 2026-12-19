defmodule Pesque.Accounts.DeleteAccountTest do
  @moduledoc """
  The password check on the deletion path, called directly rather than over HTTP.

  What these pin is the answer delete_account/4 gives for each password, and
  where it stops. They do not observe the hash gate that sits behind the check:
  a permit is an internal counter and a timing property, so nothing on this path
  answers differently once the gate is taken. That the check goes through the
  gate is a claim about the source, and the argon2 gate test is where it is
  asserted.
  """

  use Pesque.DataCase, async: false

  import Ecto.Query

  alias Pesque.Accounts
  alias Pesque.Accounts.Tokens
  alias Pesque.CBOR
  alias Pesque.OAuth.Request, as: OAuthRequest
  alias Pesque.OAuth.Token, as: OAuthToken
  alias Pesque.Preferences.Preference
  alias Pesque.Repo
  alias Pesque.RepoServer
  alias Pesque.RepoStore.Event
  alias Pesque.RepoSupervisor

  @password "hunter2hunter2"

  setup do
    # multi so the account gets a handle: under single the
    # seeded server row has no handle and every account compares as taken.
    put_mode(:multi)

    handle = "delete" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower) <> ".localhost"
    {:ok, user} = Accounts.create_account(handle, "alice@localhost", @password)

    %{user: user}
  end

  test "the wrong password answers invalid_password and the account stays", %{user: user} do
    assert Accounts.delete_account(user, user.did, "wrong", "token") ==
             {:error, :invalid_password}

    assert Accounts.get_user(user.did)
  end

  # Stops at the token rather than at the password, which is how a correct
  # password is shown to get past the check: the next clause in the chain is
  # what answers instead.
  test "the account's own password gets past the check and on to the token", %{user: user} do
    assert Accounts.delete_account(user, user.did, @password, "not-a-token") ==
             {:error, :invalid_token}
  end

  test "a did that is not the account's is refused before the password is read", %{user: user} do
    assert Accounts.delete_account(user, "did:plc:notthisone", @password, "token") ==
             {:error, :wrong_account_did}
  end

  # argon2 raises ArgumentError out of the NIF on anything that is not a string,
  # and deleteAccount is reachable without a rate limit, so a raise here is a
  # 500 an unauthenticated caller can ask for on demand.
  test "a non-binary password answers invalid_password instead of raising", %{user: user} do
    assert Accounts.delete_account(user, user.did, ["hunter2"], "token") ==
             {:error, :invalid_password}

    assert Accounts.delete_account(user, user.did, nil, "token") ==
             {:error, :invalid_password}

    assert Accounts.get_user(user.did)
  end

  test "the deletion code is the shape the official client accepts", %{user: user} do
    assert {:ok, %{token: token}} = Accounts.request_account_delete(user)
    assert token =~ ~r/^[A-Z2-7]{5}-[A-Z2-7]{5}$/

    assert {:ok, did} = Accounts.delete_account(user, user.did, @password, token)
    assert did == user.did
  end

  test "delete purges OAuth tokens, requests, and preferences for the account only",
       %{user: user} do
    other = other_account()

    for did <- [user.did, other.did] do
      oauth_token(did)
      oauth_request(did)
      preference(did)
    end

    assert {:ok, %{token: token}} = Accounts.request_account_delete(user)
    assert {:ok, did} = Accounts.delete_account(user, user.did, @password, token)
    assert did == user.did

    assert oauth_tokens(user.did) == 0
    assert oauth_requests(user.did) == 0
    assert preferences(user.did) == 0

    assert oauth_tokens(other.did) == 1
    assert oauth_requests(other.did) == 1
    assert preferences(other.did) == 1
  end

  test "one deletion token racing two calls succeeds once and emits one event", %{user: user} do
    assert {:ok, %{token: token}} = Accounts.request_account_delete(user)
    start_repo_for_delete(user.did)

    results =
      [1, 2]
      |> Enum.map(fn _ ->
        Task.async(fn ->
          Accounts.delete_account(user, user.did, @password, token)
        end)
      end)
      |> Enum.map(&Task.await(&1, 30_000))

    assert Enum.count(results, &(&1 == {:ok, user.did})) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_token})) == 1
    assert deleted_account_events(user.did) == 1
  end

  test "a spent deletion token stops nothing and emits no deleted event", %{user: user} do
    assert {:ok, %{token: token}} = Accounts.request_account_delete(user)
    assert {:ok, row} = Tokens.fetch(:account_delete, token, user.did)
    assert :ok = Tokens.spend(row)
    pid = start_repo_for_delete(user.did)

    assert Accounts.delete_account(user, user.did, @password, token) == {:error, :invalid_token}
    assert Process.alive?(pid)
    assert deleted_account_events(user.did) == 0
  end

  defp put_mode(mode) do
    previous = Application.get_env(:pesque, :mode)

    on_exit(fn -> Application.put_env(:pesque, :mode, previous) end)

    Application.put_env(:pesque, :mode, mode)
  end

  defp start_repo_for_delete(did) do
    {:ok, pid} = RepoSupervisor.ensure_started(did)
    RepoServer.entries(pid)
    pid
  end

  defp other_account do
    label = "other" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    {:ok, user} = Accounts.create_account(label <> ".localhost", label <> "@localhost", @password)
    user
  end

  defp oauth_token(did) do
    Repo.insert!(%OAuthToken{
      token_hash: unique("oauth-token"),
      jti: unique("jti"),
      kind: "access",
      did: did,
      client_id: "https://client.example",
      scope: "atproto",
      dpop_jkt: unique("jkt"),
      session_id: unique("session"),
      expires_at: DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)
    })
  end

  defp oauth_request(did) do
    Repo.insert!(%OAuthRequest{
      request_uri_hash: unique("request"),
      client_id: "https://client.example",
      redirect_uri: "https://client.example/callback",
      state: unique("state"),
      code_challenge: unique("challenge"),
      code_challenge_method: "S256",
      scope: "atproto",
      dpop_jkt: unique("jkt"),
      did: did,
      expires_at: DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)
    })
  end

  defp preference(did) do
    Repo.insert!(%Preference{did: did, preferences: "[]"})
  end

  defp oauth_tokens(did) do
    Repo.aggregate(from(t in OAuthToken, where: t.did == ^did), :count)
  end

  defp oauth_requests(did) do
    Repo.aggregate(from(r in OAuthRequest, where: r.did == ^did), :count)
  end

  defp preferences(did) do
    Repo.aggregate(from(p in Preference, where: p.did == ^did), :count)
  end

  defp deleted_account_events(did) do
    from(e in Event, where: e.did == ^did, select: e.payload)
    |> Repo.all()
    |> Enum.count(fn frame ->
      {header, rest} = CBOR.decode(frame)
      {body, ""} = CBOR.decode(rest)
      header["t"] == "#account" and body["status"] == "deleted"
    end)
  end

  defp unique(prefix) do
    prefix <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  end
end
