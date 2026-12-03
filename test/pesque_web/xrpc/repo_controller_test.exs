defmodule PesqueWeb.Xrpc.RepoControllerTest do
  use PesqueWeb.ConnCase, async: false

  alias Pesque.RepoStore

  @create "/xrpc/com.atproto.repo.createRecord"
  @put "/xrpc/com.atproto.repo.putRecord"
  @delete "/xrpc/com.atproto.repo.deleteRecord"

  setup do
    alice = insert_repo_account("alice")

    %{alice: alice, token: token(alice)}
  end

  test "createRecord accepts a matching swapCommit and rejects a stale one", ctx do
    initial_head = head(ctx.alice.did)

    assert create(ctx, "accepted", %{"swapCommit" => initial_head}).status == 200

    conn = create(ctx, "rejected", %{"swapCommit" => initial_head})

    assert_invalid_swap(conn)
    assert RepoStore.get_record(ctx.alice.did, collection(), "rejected") == nil
  end

  test "createRecord rejects non-string swapCommit values", ctx do
    conn = create(ctx, "bad-swap", %{"swapCommit" => 42})

    assert conn.status == 400
    assert JSON.decode!(conn.resp_body)["error"] == "InvalidRequest"
    assert RepoStore.get_record(ctx.alice.did, collection(), "bad-swap") == nil
  end

  test "putRecord accepts matching swapCommit and rejects a stale one", ctx do
    assert create(ctx, "commit-swap").status == 200
    initial_head = head(ctx.alice.did)

    assert put_record(ctx, "commit-swap", %{"swapCommit" => initial_head}).status == 200

    conn = put_record(ctx, "commit-swap", %{"swapCommit" => initial_head})

    assert_invalid_swap(conn)
  end

  test "putRecord checks swapRecord against the current record CID", ctx do
    created = create(ctx, "record-swap")
    assert created.status == 200
    original_cid = JSON.decode!(created.resp_body)["cid"]

    assert put_record(ctx, "record-swap", %{"swapRecord" => original_cid}).status == 200

    conn = put_record(ctx, "record-swap", %{"swapRecord" => original_cid})

    assert_invalid_swap(conn)
  end

  test "putRecord swapRecord null only allows an absent key", ctx do
    assert put_record(ctx, "absent", %{"swapRecord" => nil}).status == 200

    assert create(ctx, "present").status == 200
    conn = put_record(ctx, "present", %{"swapRecord" => nil})

    assert_invalid_swap(conn)
  end

  test "deleteRecord accepts matching swapCommit and swapRecord", ctx do
    created = create(ctx, "delete-matching")
    assert created.status == 200
    cid = JSON.decode!(created.resp_body)["cid"]

    conn =
      delete_record(ctx, "delete-matching", %{
        "swapCommit" => head(ctx.alice.did),
        "swapRecord" => cid
      })

    assert conn.status == 200
    assert RepoStore.get_record(ctx.alice.did, collection(), "delete-matching") == nil
  end

  test "deleteRecord rejects a stale swapCommit without deleting the record", ctx do
    assert create(ctx, "delete-stale-commit").status == 200
    stale_head = head(ctx.alice.did)
    assert create(ctx, "advance-head").status == 200

    conn = delete_record(ctx, "delete-stale-commit", %{"swapCommit" => stale_head})

    assert_invalid_swap(conn)
    assert RepoStore.get_record(ctx.alice.did, collection(), "delete-stale-commit")
  end

  test "deleteRecord rejects a stale swapRecord without deleting the record", ctx do
    created = create(ctx, "delete-stale-record")
    assert created.status == 200
    stale_cid = JSON.decode!(created.resp_body)["cid"]
    assert put_record(ctx, "delete-stale-record").status == 200

    conn = delete_record(ctx, "delete-stale-record", %{"swapRecord" => stale_cid})

    assert_invalid_swap(conn)
    assert RepoStore.get_record(ctx.alice.did, collection(), "delete-stale-record")
  end

  defp create(ctx, rkey, extra \\ %{}) do
    params =
      %{
        "repo" => ctx.alice.did,
        "collection" => collection(),
        "rkey" => rkey,
        "record" => post_record("record " <> rkey)
      }
      |> Map.merge(extra)

    xrpc_post(@create, params, ctx.token)
  end

  defp put_record(ctx, rkey, extra \\ %{}) do
    params =
      %{
        "repo" => ctx.alice.did,
        "collection" => collection(),
        "rkey" => rkey,
        "record" => post_record("updated " <> rkey)
      }
      |> Map.merge(extra)

    xrpc_post(@put, params, ctx.token)
  end

  defp delete_record(ctx, rkey, extra) do
    params =
      %{
        "repo" => ctx.alice.did,
        "collection" => collection(),
        "rkey" => rkey
      }
      |> Map.merge(extra)

    xrpc_post(@delete, params, ctx.token)
  end

  defp assert_invalid_swap(conn) do
    assert conn.status == 400
    assert %{"error" => "InvalidSwap"} = JSON.decode!(conn.resp_body)
  end

  defp head(did), do: RepoStore.get_meta("commit:" <> did)
end
