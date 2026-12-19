defmodule PesqueWeb.GetRepoTest do
  @moduledoc """
  getRepo over real requests, with the streaming the endpoint answers from
  checked against what it used to send.

  A CAR is content-addressed: the bytes on the wire are what a consumer
  verifies, caches and dedupes against. So this asserts on the raw body against
  a CAR built the buffered way, rather than decoding both and comparing the
  maps, which would pass even if the block order changed. Block order is the
  one thing a re-parse cannot see.
  """

  use PesqueWeb.ConnCase, async: false

  import Ecto.Query

  alias Pesque.Car
  alias Pesque.CID
  alias Pesque.Repo
  alias Pesque.RepoStore

  @get_repo "/xrpc/com.atproto.sync.getRepo"

  setup do
    alice = insert_repo_account("alice")

    %{alice: alice, token: token(alice)}
  end

  test "answers a chunked CAR for the repo", ctx do
    write_post(ctx.alice, ctx.token, "hello", "1")

    conn = get_repo(ctx.alice.did)

    assert conn.status == 200
    assert ["application/vnd.ipld.car" <> _] = get_resp_header(conn, "content-type")
    assert byte_size(conn.resp_body) > 0
  end

  test "reads the head and blocks in one transaction and fetches the head once", ctx do
    write_post(ctx.alice, ctx.token, "hello", "1")

    handler_id = "get-repo-queries-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:pesque, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        send(test_pid, {:repo_query, metadata.query, metadata.params})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert get_repo(ctx.alice.did).status == 200

    queries = collect_repo_queries()
    head = "commit:" <> ctx.alice.did

    meta_indexes =
      queries
      |> Enum.with_index()
      |> Enum.filter(fn {{query, params}, _index} -> meta_lookup?(query, params, head) end)
      |> Enum.map(fn {_query, index} -> index end)

    assert [meta_index] = meta_indexes

    begin_index = query_index(queries, fn {query, _params} -> transaction_begin?(query) end)

    cid_index =
      query_index(queries, fn {query, params} ->
        block_cids_query?(query, params, ctx.alice.did)
      end)

    blocks_index =
      query_index(queries, fn {query, params} ->
        blocks_fetch_query?(query, params, ctx.alice.did)
      end)

    end_index =
      Enum.find_index(Enum.drop(queries, blocks_index + 1), fn {query, _params} ->
        transaction_end?(query)
      end)

    assert end_index
    end_index = end_index + blocks_index + 1

    begin_query = queries |> Enum.at(begin_index) |> elem(0)
    end_query = queries |> Enum.at(end_index) |> elem(0)

    assert begin_index < meta_index
    assert meta_index < cid_index
    assert cid_index < blocks_index
    assert blocks_index < end_index
    assert transaction_end_matches?(begin_query, end_query)
  end

  # The point of the streaming: the same bytes the buffered implementation sent,
  # which is what keeps every consumer that already fetched from this server
  # working. Rebuilt here from the store with Car.encode/2, the way send_stored_car/3
  # still builds the getBlocks CAR, and compared as raw bytes.
  test "the streamed CAR is byte-identical to the buffered one for the same repo", ctx do
    for n <- 1..6, do: write_post(ctx.alice, ctx.token, "post #{n}", Integer.to_string(n))

    streamed = get_repo(ctx.alice.did).resp_body
    buffered = Car.encode([CID.parse(commit(ctx.alice.did))], blocks(ctx.alice.did))

    assert streamed == buffered
  end

  # A CAR that answers short looks exactly like a repo that does not have the
  # block, so the whole request fails instead. The check happens before the
  # header is written, which is what lets it still be a JSON error.
  test "a block that is not stored answers a JSON error, not a short CAR", ctx do
    write_post(ctx.alice, ctx.token, "hello", "1")

    # The commit block row is deleted while the meta row still names it, which is
    # the one block that can be named and not stored. Checked before the
    # header, so it can still be answered as JSON.
    delete_block(ctx.alice.did, commit(ctx.alice.did))

    conn = get_repo(ctx.alice.did)

    assert conn.status == 500

    assert %{"error" => "InternalServerError", "message" => message} =
             JSON.decode!(conn.resp_body)

    assert message =~ "missing"
  end

  # The other failure that has to be caught before the header: a stored CID that
  # does not parse. Same JSON-answerable shape, different reason, so the two
  # are told apart rather than one silently covering the other.
  test "a stored cid that does not parse answers a JSON error", ctx do
    write_post(ctx.alice, ctx.token, "hello", "1")

    RepoStore.insert_blocks!(ctx.alice.did, [{"not-a-cid", <<0>>}])

    conn = get_repo(ctx.alice.did)

    assert conn.status == 500

    assert %{"error" => "InternalServerError", "message" => message} =
             JSON.decode!(conn.resp_body)

    assert message =~ "block could not be decoded"
  end

  test "a repo this server does not host answers RepoNotFound as JSON", ctx do
    write_post(ctx.alice, ctx.token, "hello", "1")

    conn =
      xrpc_get("#{@get_repo}?did=#{enc("did:web:localhost%3A4000:user:nobody")}")

    assert conn.status == 400
    assert JSON.decode!(conn.resp_body)["error"] == "RepoNotFound"
  end

  test "did is required" do
    assert xrpc_get(@get_repo).status == 400
  end

  test "since is explicitly rejected", ctx do
    conn = xrpc_get("#{@get_repo}?did=#{enc(ctx.alice.did)}&since=3")

    assert conn.status == 400
    assert JSON.decode!(conn.resp_body)["error"] == "InvalidRequest"
  end

  # getBlocks is the other CAR endpoint and still answers from send_stored_car/3, so
  # the two framings are compared against each other here as well: same store,
  # same blocks, different entry point.
  test "getRepo and getBlocks agree on the framing of a shared block", ctx do
    cid = write_post(ctx.alice, ctx.token, "hello", "1")
    root = CID.parse(commit(ctx.alice.did))

    repo = get_repo(ctx.alice.did).resp_body
    blocks_conn = get_blocks(ctx.alice.did, [cid])

    {repo_roots, repo_blocks} = Car.decode(repo)
    {blocks_roots, blocks_car} = Car.decode(blocks_conn.resp_body)

    assert repo_roots == [root]
    assert blocks_roots == [root]

    for {cid, data} <- blocks_car do
      assert repo_blocks[cid] == data
    end
  end

  defp write_post(user, token, text, rkey) do
    conn =
      xrpc_post(
        "/xrpc/com.atproto.repo.createRecord",
        %{
          "repo" => user.did,
          "collection" => collection(),
          "rkey" => rkey,
          "record" => post_record(text)
        },
        token
      )

    assert conn.status == 200
    JSON.decode!(conn.resp_body)["cid"]
  end

  defp get_repo(did), do: xrpc_get("#{@get_repo}?did=#{enc(did)}")

  defp get_blocks(did, cid_strings) do
    query = Enum.map_join(cid_strings, "", &("&cids=" <> enc(&1)))
    xrpc_get("/xrpc/com.atproto.sync.getBlocks?did=#{enc(did)}" <> query)
  end

  defp commit(did), do: RepoStore.get_meta("commit:" <> did)

  defp delete_block(did, cid_string) do
    {1, _} =
      Repo.delete_all(from(b in RepoStore.Block, where: b.did == ^did and b.cid == ^cid_string))

    :ok
  end

  defp collect_repo_queries(acc \\ []) do
    receive do
      {:repo_query, query, params} -> collect_repo_queries([{query, params} | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  defp query_index(queries, predicate) do
    case Enum.find_index(queries, predicate) do
      nil -> flunk("expected query not found")
      index -> index
    end
  end

  defp meta_lookup?(query, params, key) do
    is_binary(query) and query =~ ~r/FROM\s+"?meta"?/i and key in params_list(params)
  end

  defp block_cids_query?(query, params, did) do
    is_binary(query) and String.contains?(query, "blocks") and
      String.contains?(query, "cid") and params_list(params) == [did]
  end

  defp blocks_fetch_query?(query, params, did) do
    params = params_list(params)

    is_binary(query) and String.contains?(query, "blocks") and
      String.contains?(query, "cid") and did in params and
      Enum.any?(params, &(&1 != did))
  end

  defp transaction_begin?(query) do
    is_binary(query) and String.match?(query, ~r/^\s*(SAVEPOINT|BEGIN)\b/i)
  end

  defp transaction_end?(query) do
    is_binary(query) and
      String.match?(query, ~r/^\s*(RELEASE(?:\s+SAVEPOINT)?|COMMIT)\b/i)
  end

  defp transaction_end_matches?(begin_query, end_query) do
    if String.match?(begin_query, ~r/^\s*SAVEPOINT\b/i) do
      String.match?(end_query, ~r/^\s*RELEASE(?:\s+SAVEPOINT)?\b/i)
    else
      String.match?(end_query, ~r/^\s*COMMIT\b/i)
    end
  end

  defp params_list(params) when is_list(params), do: params
  defp params_list(_params), do: []

  # The buffered path's own view of the repo: every block, keyed by parsed CID.
  # This is the map Car.encode/2 is specified over, so comparing the streamed
  # bytes against encode/2 over this map compares the two implementations.
  defp blocks(did) do
    did
    |> RepoStore.blocks_for()
    |> Map.new(fn block -> {CID.parse(block.cid), block.data} end)
  end
end
