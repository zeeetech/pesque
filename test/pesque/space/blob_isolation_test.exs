defmodule Pesque.Space.BlobIsolationTest do
  @moduledoc """
  Space blobs stay inside the space: they are linked through
  `space_record_blobs`, and the public sync surface must neither serve them nor
  list them unless a public record also references them.
  """

  use PesqueWeb.ConnCase, async: false

  import Ecto.Query

  alias Pesque.Blob
  alias Pesque.CID
  alias Pesque.Repo
  alias Pesque.RepoServer
  alias Pesque.RepoStore
  alias Pesque.RepoStore.Blob, as: BlobRow
  alias Pesque.Space.BlobGuard

  @get_blob "/xrpc/com.atproto.sync.getBlob"
  @list_blobs "/xrpc/com.atproto.sync.listBlobs"

  @space_tables ~w(
    spaces
    space_members
    space_writers
    space_records
    space_record_blobs
    space_ops
    space_sync_credentials
    space_notifications
  )

  setup do
    alice = insert_repo_account("alice")
    {:ok, repo} = Pesque.RepoSupervisor.ensure_started(alice.did)

    %{alice: alice, repo: repo}
  end

  test "the space migration created every table" do
    %{rows: rows} = Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'", [])
    existing = MapSet.new(rows, fn [name] -> name end)

    for table <- @space_tables do
      assert MapSet.member?(existing, table), "missing table #{table}"
    end
  end

  test "BlobGuard.referenced_pairs/0 includes space links", ctx do
    {:ok, blob} = Blob.upload(ctx.alice.did, "space-pair", "image/png")
    link_space_blob(ctx.alice.did, blob.cid)

    assert {ctx.alice.did, blob.cid} in BlobGuard.referenced_pairs()
  end

  test "BlobGuard.space_only_blob?/2 is true only for unshared space blobs", ctx do
    {:ok, blob} = Blob.upload(ctx.alice.did, "space-only-blob", "image/png")

    refute BlobGuard.space_only_blob?(ctx.alice.did, blob.cid)

    link_space_blob(ctx.alice.did, blob.cid)

    assert BlobGuard.space_only_blob?(ctx.alice.did, blob.cid)
  end

  test "BlobGuard.space_only_cids/1 omits a space blob a public record shares", ctx do
    {:ok, space_blob} = Blob.upload(ctx.alice.did, "space-cids-only", "image/png")
    {:ok, shared_blob} = Blob.upload(ctx.alice.did, "space-cids-shared", "image/png")

    link_space_blob(ctx.alice.did, space_blob.cid)
    link_space_blob(ctx.alice.did, shared_blob.cid)
    put_public_post_with_blob(ctx.repo, shared_blob, "1")

    space_only = BlobGuard.space_only_cids(ctx.alice.did)

    assert space_blob.cid in space_only
    refute shared_blob.cid in space_only
  end

  test "a space-only blob is neither served nor listed", ctx do
    {:ok, secret} = Blob.upload(ctx.alice.did, "space-secret", "image/png")
    {:ok, one} = Blob.upload(ctx.alice.did, "public-one", "image/png")
    {:ok, two} = Blob.upload(ctx.alice.did, "public-two", "image/png")

    link_space_blob(ctx.alice.did, secret.cid)

    conn = get_blob(ctx.alice.did, secret.cid)
    assert conn.status == 400
    assert JSON.decode!(conn.resp_body)["error"] == "BlobNotFound"

    body = list_blobs(ctx.alice.did)
    assert Enum.sort(body["cids"]) == Enum.sort([one.cid, two.cid])
    refute secret.cid in body["cids"]

    first = list_blobs(ctx.alice.did, "&limit=1")
    assert length(first["cids"]) == 1
    assert is_binary(first["cursor"])
    refute secret.cid in first["cids"]

    second = list_blobs(ctx.alice.did, "&limit=1&cursor=#{enc(first["cursor"])}")
    paged = first["cids"] ++ second["cids"]

    assert Enum.sort(paged) == Enum.sort([one.cid, two.cid])
    refute secret.cid in paged
  end

  test "a space blob referenced by a public record is served and listed", ctx do
    {:ok, blob} = Blob.upload(ctx.alice.did, "space-shared", "image/png")

    link_space_blob(ctx.alice.did, blob.cid)
    put_public_post_with_blob(ctx.repo, blob, "1")

    refute BlobGuard.space_only_blob?(ctx.alice.did, blob.cid)

    conn = get_blob(ctx.alice.did, blob.cid)
    assert conn.status == 200
    assert conn.resp_body == "space-shared"

    assert blob.cid in list_blobs(ctx.alice.did)["cids"]
  end

  test "an unattached uploaded blob is served and listed", ctx do
    {:ok, blob} = Blob.upload(ctx.alice.did, "public-unattached", "image/png")

    conn = get_blob(ctx.alice.did, blob.cid)
    assert conn.status == 200
    assert conn.resp_body == "public-unattached"

    assert blob.cid in list_blobs(ctx.alice.did)["cids"]
  end

  test "the reaper keeps an aged blob linked only from a space", ctx do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    {:ok, linked} = Blob.upload(ctx.alice.did, "space-aged-linked", "image/png")
    {:ok, orphan} = Blob.upload(ctx.alice.did, "space-aged-orphan", "image/png")

    link_space_blob(ctx.alice.did, linked.cid)
    age_blob(ctx.alice.did, linked.cid, DateTime.add(now, -25, :hour))
    age_blob(ctx.alice.did, orphan.cid, DateTime.add(now, -25, :hour))

    assert {:ok, %{blobs: 1}} = Pesque.EventReaper.sweep()

    assert RepoStore.get_blob(ctx.alice.did, linked.cid)
    assert File.exists?(Blob.path(ctx.alice.did, CID.parse(linked.cid)))

    assert RepoStore.get_blob(ctx.alice.did, orphan.cid) == nil
    refute File.exists?(Blob.path(ctx.alice.did, CID.parse(orphan.cid)))
  end

  defp link_space_blob(did, cid) do
    Repo.query!(
      """
      INSERT INTO space_record_blobs
        (space_did, space_type, skey, writer_did, collection, rkey, cid)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      """,
      [
        "did:web:space.example",
        "com.example.space",
        "self",
        did,
        "app.bsky.feed.post",
        unique("rkey"),
        cid
      ]
    )
  end

  defp put_public_post_with_blob(repo, blob, rkey) do
    record = %{
      "$type" => "app.bsky.feed.post",
      "text" => "hi",
      "embed" => %{
        "$type" => "blob",
        "ref" => %{"$link" => blob.cid},
        "mimeType" => "image/png",
        "size" => blob.size
      },
      "createdAt" => "2026-01-01T00:00:00Z"
    }

    assert {:ok, _} = RepoServer.create_record(repo, "app.bsky.feed.post", rkey, record)
  end

  defp age_blob(did, cid, inserted_at) do
    Repo.update_all(
      from(b in BlobRow, where: b.did == ^did and b.cid == ^cid),
      set: [inserted_at: inserted_at]
    )
  end

  defp get_blob(did, cid) do
    xrpc_get("#{@get_blob}?did=#{enc(did)}&cid=#{enc(cid)}")
  end

  defp list_blobs(did, query \\ "") do
    conn = xrpc_get("#{@list_blobs}?did=#{enc(did)}#{query}")

    assert conn.status == 200
    JSON.decode!(conn.resp_body)
  end
end
