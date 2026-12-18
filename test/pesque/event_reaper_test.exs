defmodule Pesque.EventReaperTest do
  @moduledoc """
  The maintenance sweep as one call: events past their window go, blocks no
  current tree reaches go, and everything reachable stays.
  """

  use Pesque.DataCase, async: false

  import Ecto.Query

  alias Pesque.Accounts.RefreshToken
  alias Pesque.Accounts.Token, as: AccountToken
  alias Pesque.Accounts.User
  alias Pesque.Blob
  alias Pesque.CBOR
  alias Pesque.CID
  alias Pesque.Migrate.Job
  alias Pesque.OAuth.Request
  alias Pesque.OAuth.Token, as: OAuthToken
  alias Pesque.Repo
  alias Pesque.RepoServer
  alias Pesque.RepoStore
  alias Pesque.RepoStore.Blob, as: BlobRow
  alias Pesque.RepoStore.Event

  setup do
    alice = account("alice")

    %{alice: alice, repo: start_repo(alice.did)}
  end

  test "the reaper is running under the application supervisor" do
    assert is_pid(Process.whereis(Pesque.EventReaper))
  end

  test "a sweep drops aged events and unreachable blocks, and keeps the rest", ctx do
    {:ok, _} = RepoServer.create_record(ctx.repo, "app.bsky.feed.post", "1", post("one"))

    RepoStore.insert_blocks!(ctx.alice.did, %{("bafyreiorphan" <> unique("x")) => <<1, 2, 3>>})

    age_all_events()

    before_blocks = RepoStore.block_count(ctx.alice.did)

    Pesque.EventReaper.sweep()

    assert Repo.aggregate(Event, :count) == 0

    after_blocks = RepoStore.block_count(ctx.alice.did)

    assert after_blocks < before_blocks
    assert RepoStore.get_record(ctx.alice.did, "app.bsky.feed.post", "1")
    assert RepoStore.get_block(ctx.alice.did, RepoStore.get_meta("root:" <> ctx.alice.did))
    assert RepoStore.get_block(ctx.alice.did, RepoStore.get_meta("commit:" <> ctx.alice.did))
  end

  test "a sweep removes expired and old revoked credentials and completed migrations", ctx do
    now = now()

    expired_refresh = refresh_token(ctx.alice.did, older(now, 1), false)
    revoked_refresh = refresh_token(ctx.alice.did, later(now, 60), true)
    recent_revoked_refresh = refresh_token(ctx.alice.did, later(now, 60), true)
    live_refresh = refresh_token(ctx.alice.did, later(now, 60), false)
    age_refresh(revoked_refresh, older(now, 25 * 60 * 60))

    expired_request = oauth_request(older(now, 1), nil)
    expired_code_request = oauth_request(older(now, 1), older(now, 1))
    live_code_request = oauth_request(older(now, 1), later(now, 60))
    live_request = oauth_request(later(now, 60), nil)

    expired_oauth = oauth_token(older(now, 1), false)
    revoked_oauth = oauth_token(later(now, 60), true)
    recent_revoked_oauth = oauth_token(later(now, 60), true)
    live_oauth = oauth_token(later(now, 60), false)
    age_oauth(revoked_oauth, older(now, 25 * 60 * 60))

    expired_account_token = account_token(ctx.alice.did, older(now, 1), nil)
    used_account_token = account_token(ctx.alice.did, later(now, 60), older(now, 25 * 60 * 60))
    recent_used_account_token = account_token(ctx.alice.did, later(now, 60), older(now, 1))
    live_account_token = account_token(ctx.alice.did, later(now, 60), nil)

    old_done_job = migration_job(:done, older(now, 8 * 24 * 60 * 60))
    old_failed_job = migration_job(:failed, older(now, 8 * 24 * 60 * 60))
    recent_done_job = migration_job(:done, older(now, 1))
    old_running_job = migration_job(:running, older(now, 8 * 24 * 60 * 60))

    assert {:ok, _summary} = Pesque.EventReaper.sweep(now)

    assert Repo.get(RefreshToken, expired_refresh.id) == nil
    assert Repo.get(RefreshToken, revoked_refresh.id) == nil
    assert Repo.get(RefreshToken, recent_revoked_refresh.id)
    assert Repo.get(RefreshToken, live_refresh.id)

    assert Repo.get(Request, expired_request.id) == nil
    assert Repo.get(Request, expired_code_request.id) == nil
    assert Repo.get(Request, live_code_request.id)
    assert Repo.get(Request, live_request.id)

    assert Repo.get(OAuthToken, expired_oauth.id) == nil
    assert Repo.get(OAuthToken, revoked_oauth.id) == nil
    assert Repo.get(OAuthToken, recent_revoked_oauth.id)
    assert Repo.get(OAuthToken, live_oauth.id)

    assert Repo.get(AccountToken, expired_account_token.id) == nil
    assert Repo.get(AccountToken, used_account_token.id) == nil
    assert Repo.get(AccountToken, recent_used_account_token.id)
    assert Repo.get(AccountToken, live_account_token.id)

    assert Repo.get(Job, old_done_job.id) == nil
    assert Repo.get(Job, old_failed_job.id) == nil
    assert Repo.get(Job, recent_done_job.id)
    assert Repo.get(Job, old_running_job.id)
  end

  test "a sweep removes only old blobs that no current record references", ctx do
    now = now()
    {young_cid, young} = upload_blob(ctx.alice.did, "young")
    {referenced_cid, referenced} = upload_blob(ctx.alice.did, "referenced")
    {orphan_cid, orphan} = upload_blob(ctx.alice.did, "orphan")

    age_blob(ctx.alice.did, young_cid, older(now, 23 * 60 * 60))
    age_blob(ctx.alice.did, referenced_cid, older(now, 25 * 60 * 60))
    age_blob(ctx.alice.did, orphan_cid, older(now, 25 * 60 * 60))

    data =
      CBOR.encode(%{
        "$type" => "app.bsky.feed.post",
        "embed" => %{
          "images" => [
            %{"image" => %{"$type" => "blob", "ref" => referenced, "mimeType" => "image/png"}}
          ]
        }
      })

    RepoStore.put_record!(
      ctx.alice.did,
      "app.bsky.feed.post",
      "blob-reference",
      CID.to_string(CID.from_data(data)),
      data
    )

    assert File.exists?(Blob.path(ctx.alice.did, young))
    assert File.exists?(Blob.path(ctx.alice.did, referenced))
    assert File.exists?(Blob.path(ctx.alice.did, orphan))

    assert {:ok, %{blobs: 1}} = Pesque.EventReaper.sweep(now)

    assert RepoStore.get_blob(ctx.alice.did, young_cid)
    assert RepoStore.get_blob(ctx.alice.did, referenced_cid)
    assert RepoStore.get_blob(ctx.alice.did, orphan_cid) == nil
    assert File.exists?(Blob.path(ctx.alice.did, young))
    assert File.exists?(Blob.path(ctx.alice.did, referenced))
    refute File.exists?(Blob.path(ctx.alice.did, orphan))
  end

  # The record still reaches the blob, so neither the row that serves it nor
  # the file behind the row may go: a reader asking for that record gets the
  # blob it names.
  test "an old blob a current record references keeps its row and file", ctx do
    now = now()
    {cid, cid_struct} = upload_blob(ctx.alice.did, "old-referenced")
    age_blob(ctx.alice.did, cid, older(now, 25 * 60 * 60))

    data =
      CBOR.encode(%{
        "$type" => "app.bsky.feed.post",
        "embed" => %{
          "images" => [
            %{"image" => %{"$type" => "blob", "ref" => cid_struct, "mimeType" => "image/png"}}
          ]
        }
      })

    RepoStore.put_record!(
      ctx.alice.did,
      "app.bsky.feed.post",
      "old-blob-reference",
      CID.to_string(CID.from_data(data)),
      data
    )

    assert {:ok, %{blobs: 0}} = Pesque.EventReaper.sweep(now)

    assert RepoStore.get_blob(ctx.alice.did, cid)
    assert File.exists?(Blob.path(ctx.alice.did, cid_struct))
  end

  # The row is the authority: a file with no row cannot be deleted by the
  # blob reap, because the reap only ever visits blobs it read a row for.
  test "a sweep leaves a blob file whose row is already gone", ctx do
    now = now()
    {cid, cid_struct} = upload_blob(ctx.alice.did, "rowless")
    path = Blob.path(ctx.alice.did, cid_struct)

    assert {1, _} = RepoStore.delete_blob(ctx.alice.did, cid)

    assert {:ok, %{blobs: 0}} = Pesque.EventReaper.sweep(now)

    refute RepoStore.get_blob(ctx.alice.did, cid)
    assert File.exists?(path)
  end

  # Unlinking first turns a refused row delete into a lost file: the row is
  # still there and every read of it now misses. Refusing the delete in the
  # database makes that ordering visible without a second connection.
  test "a blob row delete the database refuses leaves the file on disk", ctx do
    now = now()
    {cid, cid_struct} = upload_blob(ctx.alice.did, "guarded")
    age_blob(ctx.alice.did, cid, older(now, 25 * 60 * 60))
    path = Blob.path(ctx.alice.did, cid_struct)

    assert File.exists?(path)

    trigger = "reaper_blob_guard_#{System.unique_integer([:positive])}"

    Repo.query!("""
    CREATE TRIGGER #{trigger}
    BEFORE DELETE ON blobs
    BEGIN
      SELECT RAISE(ABORT, 'blob row delete refused');
    END
    """)

    on_exit(fn ->
      try do
        Repo.query!("DROP TRIGGER IF EXISTS #{trigger}")
      rescue
        _ -> :ok
      end
    end)

    try do
      Pesque.EventReaper.sweep(now)
    rescue
      _ -> :ok
    end

    assert RepoStore.get_blob(ctx.alice.did, cid)
    assert File.exists?(path)
  end

  defp age_all_events do
    old = DateTime.add(DateTime.utc_now(), -8, :day) |> DateTime.truncate(:second)
    Repo.update_all(Event, set: [inserted_at: old])
  end

  defp refresh_token(did, expires_at, revoked) do
    Repo.insert!(%RefreshToken{
      jti_hash: unique("refresh"),
      did: did,
      expires_at: expires_at,
      revoked: revoked
    })
  end

  defp age_refresh(token, inserted_at) do
    Repo.update_all(
      from(t in RefreshToken, where: t.id == ^token.id),
      set: [inserted_at: inserted_at]
    )
  end

  defp oauth_request(expires_at, code_expires_at) do
    Repo.insert!(%Request{
      request_uri_hash: unique("request"),
      client_id: "https://client.example",
      redirect_uri: "https://client.example/callback",
      state: unique("state"),
      scope: "atproto",
      code_challenge: unique("challenge"),
      code_challenge_method: "S256",
      dpop_jkt: unique("jkt"),
      expires_at: expires_at,
      code_expires_at: code_expires_at
    })
  end

  defp oauth_token(expires_at, revoked) do
    Repo.insert!(%OAuthToken{
      token_hash: unique("oauth-token"),
      jti: unique("jti"),
      kind: "access",
      did: "did:web:localhost:user:client",
      client_id: "https://client.example",
      scope: "atproto",
      dpop_jkt: unique("jkt"),
      session_id: unique("session"),
      expires_at: expires_at,
      revoked: revoked
    })
  end

  defp age_oauth(token, inserted_at) do
    Repo.update_all(
      from(t in OAuthToken, where: t.id == ^token.id),
      set: [inserted_at: inserted_at]
    )
  end

  defp account_token(did, expires_at, used_at) do
    Repo.insert!(%AccountToken{
      token_hash: unique("account-token"),
      purpose: :email,
      did: did,
      expires_at: expires_at,
      used_at: used_at
    })
  end

  defp migration_job(phase, updated_at) do
    Repo.insert!(%Job{
      token: unique("job"),
      handle: "person.example",
      old_pds: "https://old.example",
      phase: phase,
      inserted_at: updated_at,
      updated_at: updated_at
    })
  end

  defp upload_blob(did, prefix) do
    {:ok, %{cid: cid}} =
      Blob.upload(did, prefix <> unique("blob-bytes"), "image/png")

    {:ok, parsed} = Blob.parse_cid(cid)
    {cid, parsed}
  end

  defp age_blob(did, cid, inserted_at) do
    Repo.update_all(
      from(b in BlobRow, where: b.did == ^did and b.cid == ^cid),
      set: [inserted_at: inserted_at]
    )
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp older(now, seconds), do: DateTime.add(now, -seconds, :second)
  defp later(now, seconds), do: DateTime.add(now, seconds, :second)

  defp account(name) do
    username = unique(name)

    %{
      did: "did:web:localhost:user:" <> username,
      handle: username <> ".localhost",
      email: username <> "@localhost",
      password_hash: "not-a-real-hash"
    }
    |> User.changeset()
    |> Repo.insert!()
  end

  # A call round trip, not the pid, guarantees the genesis commit in
  # handle_continue/2 has already run.
  defp start_repo(did) do
    {:ok, pid} = Pesque.RepoSupervisor.ensure_started(did)
    RepoServer.entries(pid)
    pid
  end

  defp post(text) do
    %{"$type" => "app.bsky.feed.post", "text" => text, "createdAt" => "2026-01-01T00:00:00.000Z"}
  end

  defp unique(prefix), do: prefix <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
end
