defmodule Pesque.CarTest do
  use ExUnit.Case, async: true

  alias Pesque.Car
  alias Pesque.CBOR
  alias Pesque.CID
  alias Pesque.Mst
  alias Pesque.Varint

  setup do
    root = CID.from_data(CBOR.encode(%{"did" => "did:web:localhost"}))

    blocks =
      for i <- 0..2, into: %{} do
        {CID.from_data(CBOR.encode(%{"i" => i})), CBOR.encode(%{"i" => i})}
      end

    %{root: root, blocks: blocks}
  end

  test "returns a binary", context do
    assert is_binary(car(context))
  end

  test "the header is a varint length followed by the dag-cbor header", context do
    {header, sections, _total} = parse(car(context))

    assert CBOR.decode!(header) == %{"version" => 1, "roots" => [context.root]}
    assert length(sections) == map_size(context.blocks)
  end

  test "each section length covers the cid bytes and the block bytes", context do
    {_header, sections, _total} = parse(car(context))

    for {{declared_len, actual_len}, cid, bytes} <- sections do
      assert declared_len == actual_len
      assert actual_len == byte_size(CID.to_bytes(cid)) + byte_size(bytes)
    end
  end

  test "slices round trip back to the original blocks", context do
    {_header, sections, _total} = parse(car(context))

    # parse/1 slices the cid off the front of each section payload, so the
    # remainder is the trailing block bytes.
    recovered = Map.new(sections, fn {_lens, cid, trailing} -> {cid, trailing} end)

    assert recovered == context.blocks
  end

  test "the total length is the sum of its parts", context do
    {header, sections, total} = parse(car(context))

    sections_len =
      Enum.reduce(sections, 0, fn {{_declared_len, actual_len}, _cid, _bytes}, acc ->
        acc + byte_size(Varint.encode(actual_len)) + actual_len
      end)

    header_len = byte_size(header)

    assert total == byte_size(Varint.encode(header_len)) + header_len + sections_len
  end

  test "an empty block map yields header only", %{root: root} do
    {header_len, rest} = Varint.decode(Car.encode([root], %{}))

    assert <<_header::binary-size(^header_len), "">> = rest
  end

  describe "decode_repo/1 trust checks" do
    test "refuses a block whose bytes do not hash to its declared CID" do
      {car, record_cid} = repo_car()
      {roots, blocks} = Car.decode(car)

      tampered = Map.update!(blocks, record_cid, fn bytes -> bytes <> <<0x00>> end)

      assert Car.decode_repo(Car.encode(roots, tampered)) == {:error, :invalid_car}
    end

    test "refuses a cyclic MST instead of walking it forever" do
      # A real cycle cannot also satisfy the CID hash check: each block would
      # have to hash a link to the other. These links are declared, so the
      # hash check or the cycle check behind it has to refuse the CAR.
      a = CID.from_data("cycle-a")
      b = CID.from_data("cycle-b")

      blocks = %{
        a => CBOR.encode(%{"l" => b, "e" => []}),
        b => CBOR.encode(%{"l" => a, "e" => []})
      }

      {commit_cid, blocks} = add_commit(blocks, a)

      assert decode_repo_within(Car.encode([commit_cid], blocks)) == {:error, :invalid_car}
    end

    test "refuses an MST deeper than 64 levels" do
      {leaf, blocks} = add_block(%{}, %{"l" => nil, "e" => []})

      {root_cid, blocks} =
        Enum.reduce(1..70, {leaf, blocks}, fn _level, {child, blocks} ->
          add_block(blocks, %{"l" => child, "e" => []})
        end)

      {commit_cid, blocks} = add_commit(blocks, root_cid)

      assert Car.decode_repo(Car.encode([commit_cid], blocks)) == {:error, :invalid_car}
    end

    test "refuses an MST pointer that names a non-MST block" do
      record = CBOR.encode(%{"$type" => "app.bsky.feed.post", "text" => "hello"})
      record_cid = CID.from_data(record)

      for subtree <- [
            %{"foo" => "bar"},
            %{"$type" => "app.bsky.feed.post", "text" => "a record, not a node"}
          ] do
        {tree_cid, blocks} = add_block(%{record_cid => record}, subtree)

        {root_cid, blocks} =
          add_block(blocks, %{
            "l" => nil,
            "e" => [entry("app.bsky.feed.post/1", 0, tree_cid, record_cid)]
          })

        {commit_cid, blocks} = add_commit(blocks, root_cid)

        assert Car.decode_repo(Car.encode([commit_cid], blocks)) == {:error, :invalid_car}
      end
    end

    test "refuses an entry whose shared prefix is longer than the previous key" do
      record = CBOR.encode(%{"$type" => "app.bsky.feed.post", "text" => "hello"})
      record_cid = CID.from_data(record)

      {root_cid, blocks} =
        add_block(%{record_cid => record}, %{
          "l" => nil,
          "e" => [entry("app.bsky.feed.post/1", 25, nil, record_cid)]
        })

      {commit_cid, blocks} = add_commit(blocks, root_cid)

      assert Car.decode_repo(Car.encode([commit_cid], blocks)) == {:error, :invalid_car}
    end
  end

  defp car(context), do: Car.encode([context.root], context.blocks)

  # A valid repo-shaped CAR: one record, the MST node that names it, and a
  # commit over the tree. decode_repo/1 accepts it as-is, which is what makes
  # each corruption a test of the one check it targets.
  defp repo_car do
    record = CBOR.encode(%{"$type" => "app.bsky.feed.post", "text" => "hello"})
    record_cid = CID.from_data(record)
    {root, mst_blocks} = Mst.build(%{"app.bsky.feed.post/1" => record_cid})
    {commit_cid, blocks} = add_commit(Map.put(mst_blocks, record_cid, record), root)
    {Car.encode([commit_cid], blocks), record_cid}
  end

  defp add_commit(blocks, root) do
    bytes =
      CBOR.encode(%{
        "did" => "did:web:localhost",
        "version" => 3,
        "data" => root,
        "rev" => "3jzfcijpj2z2a",
        "prev" => nil
      })

    cid = CID.from_data(bytes)
    {cid, Map.put(blocks, cid, bytes)}
  end

  defp add_block(blocks, term) do
    bytes = CBOR.encode(term)
    cid = CID.from_data(bytes)
    {cid, Map.put(blocks, cid, bytes)}
  end

  defp entry(suffix, shared, tree, value) do
    %{"k" => %CBOR.Bytes{data: suffix}, "p" => shared, "t" => tree, "v" => value}
  end

  # A cycle makes today's walk recurse forever. Wait a short window so the RED
  # run fails an assertion instead of hanging the suite.
  defp decode_repo_within(car, timeout \\ 250) do
    task = Task.async(fn -> Car.decode_repo(car) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _other -> :timeout
    end
  end

  # Returns {header_bytes, [{{declared_len, section_len}, cid, block}], total_len}
  defp parse(car) do
    {header_len, rest} = Varint.decode(car)
    <<header::binary-size(^header_len), sections::binary>> = rest

    entries =
      Enum.map(split_sections(sections), fn {declared_len, payload} ->
        cid_len = cid_byte_size(payload)
        <<cid_bytes::binary-size(^cid_len), bytes::binary>> = payload
        {{declared_len, byte_size(payload)}, CID.from_bytes(cid_bytes), bytes}
      end)

    {header, entries, byte_size(car)}
  end

  # A CIDv1 is four varints (version, codec, hash algo, digest length) then the digest.
  defp cid_byte_size(bin) do
    {_version, rest1} = Varint.decode(bin)
    {_codec, rest2} = Varint.decode(rest1)
    {_algo, rest3} = Varint.decode(rest2)
    {digest_len, rest4} = Varint.decode(rest3)

    byte_size(bin) - byte_size(rest4) + digest_len
  end

  defp split_sections(<<>>), do: []

  defp split_sections(bin) do
    {len, rest} = Varint.decode(bin)
    <<payload::binary-size(^len), tail::binary>> = rest
    [{len, payload} | split_sections(tail)]
  end
end
