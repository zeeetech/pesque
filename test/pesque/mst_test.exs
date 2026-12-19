defmodule Pesque.MstTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Pesque.CBOR
  alias Pesque.CID
  alias Pesque.Mst

  @tree_size 64

  test "matches the root CID produced by the reference implementation" do
    entries =
      for i <- 0..9, into: %{} do
        key = "com.example.record/" <> String.pad_leading(Integer.to_string(i), 4, "0")
        {key, CID.from_data(CBOR.encode(%{"i" => i}))}
      end

    {root, blocks} = Mst.build(entries)

    assert CID.to_string(root) == "bafyreiauu4dlrmesbnb7i24u7niyunmpxb6bg4dmpo7ul7wnslx5b77gf4"
    assert map_size(blocks) == 4
  end

  test "depth returns an integer and is deterministic" do
    key = "com.example.record/0000"

    assert is_integer(Mst.depth(key))
    assert Mst.depth(key) == Mst.depth(key)
    assert Mst.depth("") == Mst.depth("")
  end

  test "an empty entry map produces a root and one block" do
    {root, blocks} = Mst.build(%{})

    assert %CID{} = root
    assert map_size(blocks) == 1
    assert CBOR.decode!(blocks[root]) == %{"e" => [], "l" => nil}
  end

  test "the same entry set always produces the same root" do
    {first_root, _} = Mst.build(sample())
    {second_root, _} = Mst.build(sample())

    assert first_root == second_root
  end

  test "insertion order does not matter" do
    forward = for i <- 0..5, into: %{}, do: {key(i), value(i)}
    backward = for i <- 5..0//-1, into: %{}, do: {key(i), value(i)}

    assert {forward_root, _} = Mst.build(forward)
    assert {backward_root, _} = Mst.build(backward)
    assert forward_root == backward_root
  end

  test "adding an entry changes the root" do
    entries = sample()
    {before_root, _} = Mst.build(entries)
    {after_root, _} = Mst.build(Map.put(entries, key(99), value(99)))

    assert CID.to_string(before_root) != CID.to_string(after_root)
  end

  test "removing an entry restores the previous root" do
    entries = sample()
    {base_root, _} = Mst.build(entries)
    grown = Map.put(entries, key(99), value(99))
    {grown_root, _} = Mst.build(grown)
    {rebuilt_root, _} = Mst.build(Map.delete(grown, key(99)))

    assert CID.to_string(base_root) != CID.to_string(grown_root)
    assert base_root == rebuilt_root
  end

  test "blocks_for_key walks only the path to the key and returns the record last" do
    %{root: root, entries: entries, blocks: blocks} = tree()
    target = target_key(entries)
    expected = expected_path(blocks, root, target)

    assert map_size(entries) >= 50
    assert entries |> Map.keys() |> Enum.map(&Mst.depth/1) |> Enum.uniq() |> length() > 1
    assert length(expected) >= 3

    {:ok, counter} = Agent.start_link(fn -> 0 end)
    fetch = counting_fetch(blocks, counter)

    assert {:ok, path} = Mst.blocks_for_key(fetch, root, target)

    fetches = Agent.get(counter, & &1)
    root_string = CID.to_string(root)
    record_cid_string = CID.to_string(Map.fetch!(entries, target))
    record_bytes = Map.fetch!(blocks, Map.fetch!(entries, target))

    assert path == expected
    assert [{^root_string, _bytes} | _rest] = path
    assert {^record_cid_string, ^record_bytes} = List.last(path)

    # A 64-key tree is dozens of records plus dozens of nodes. A walk that
    # follows subtrees by key reads a handful of them, never the whole tree.
    assert fetches < 15
    assert fetches < map_size(blocks) / 4
  end

  test "blocks_for_key answers :not_found without visiting unrelated subtrees" do
    %{root: root, blocks: blocks} = tree()

    {:ok, counter} = Agent.start_link(fn -> 0 end)
    fetch = counting_fetch(blocks, counter)

    assert {:error, :not_found} = Mst.blocks_for_key(fetch, root, "app.bsky.feed.post/zzzz")

    fetches = Agent.get(counter, & &1)
    assert fetches > 0
    assert fetches < 15
    assert fetches < map_size(blocks) / 4
  end

  test "blocks_for_key answers :corrupt without logging for a missing or undecodable node" do
    %{root: root, entries: entries, blocks: blocks} = tree()
    target = target_key(entries)
    path = expected_path(blocks, root, target)
    corrupt_cid = path |> Enum.at(1) |> elem(0)

    corrupt_fetch = fn %CID{} = cid ->
      if CID.to_string(cid) == corrupt_cid do
        {:ok, <<0xFF>>}
      else
        Map.fetch(blocks, cid)
      end
    end

    log =
      capture_log([level: :warning], fn ->
        assert {:error, :corrupt} = Mst.blocks_for_key(corrupt_fetch, root, target)
      end)

    assert log == ""

    missing_fetch = fn %CID{} = cid ->
      if CID.to_string(cid) == corrupt_cid,
        do: {:error, :missing_block},
        else: Map.fetch(blocks, cid)
    end

    log =
      capture_log([level: :warning], fn ->
        assert {:error, :corrupt} = Mst.blocks_for_key(missing_fetch, root, target)
      end)

    assert log == ""
  end

  test "blocks_for_path answers :corrupt without logging for a missing or undecodable block" do
    %{root: root, entries: entries, blocks: blocks} = tree()
    target = target_key(entries)
    root_string = CID.to_string(root)
    target_string = CID.to_string(Map.fetch!(entries, target))
    stored = Map.new(blocks, fn {cid, bytes} -> {CID.to_string(cid), bytes} end)

    assert {:ok, _path} = Mst.blocks_for_path(stored, root_string, target_string)

    log =
      capture_log([level: :warning], fn ->
        assert {:error, :corrupt} =
                 Mst.blocks_for_path(Map.delete(stored, root_string), root_string, target_string)
      end)

    assert log == ""

    log =
      capture_log([level: :warning], fn ->
        assert {:error, :corrupt} =
                 Mst.blocks_for_path(
                   Map.put(stored, root_string, <<0xFF>>),
                   root_string,
                   target_string
                 )
      end)

    assert log == ""
  end

  defp sample, do: for(i <- 0..5, into: %{}, do: {key(i), value(i)})
  defp key(i), do: "com.example.record/" <> String.pad_leading(Integer.to_string(i), 4, "0")
  defp value(i), do: CID.from_data(CBOR.encode(%{"i" => i}))

  defp tree do
    entries =
      for i <- 0..(@tree_size - 1), into: %{} do
        key = "app.bsky.feed.post/" <> Integer.to_string(i, 36)
        {key, CID.from_data(record_bytes(key))}
      end

    records = Map.new(entries, fn {key, cid} -> {cid, record_bytes(key)} end)
    {root, nodes} = Mst.build(entries)

    %{root: root, entries: entries, blocks: Map.merge(nodes, records)}
  end

  # A key on a layer below the root, so the path has an intermediate node to
  # corrupt rather than the root's own leaf.
  defp target_key(entries) do
    entries
    |> Map.keys()
    |> Enum.filter(&(Mst.depth(&1) == 0))
    |> Enum.max()
  end

  defp record_bytes(key),
    do: CBOR.encode(%{"$type" => "app.bsky.feed.post", "text" => key})

  defp counting_fetch(blocks, counter) do
    fn %CID{} = cid ->
      Agent.update(counter, &(&1 + 1))

      case Map.fetch(blocks, cid) do
        {:ok, bytes} -> {:ok, bytes}
        :error -> {:error, {:missing_block, CID.to_string(cid)}}
      end
    end
  end

  # The path a key-guided walk should take, decoded from the stored nodes. This
  # is the oracle the implementation has to match: root first, record last.
  defp expected_path(blocks, root, key), do: walk_path(blocks, root, key, [])

  defp walk_path(blocks, cid, key, acc) do
    bytes = Map.fetch!(blocks, cid)
    acc = [{CID.to_string(cid), bytes} | acc]

    case link_for(bytes, key) do
      {:record, record_cid} ->
        record = Map.fetch!(blocks, record_cid)
        Enum.reverse([{CID.to_string(record_cid), record} | acc])

      {:node, child} ->
        walk_path(blocks, child, key, acc)
    end
  end

  defp link_for(bytes, key) do
    %{"l" => left, "e" => encoded} = CBOR.decode!(bytes)
    entries = decode_entries(encoded)

    case Enum.find(entries, &(&1.key == key)) do
      %{value: value} ->
        {:record, value}

      nil ->
        child =
          case Enum.filter(entries, &(&1.key < key)) do
            [] -> left
            before -> before |> List.last() |> Map.fetch!(:tree)
          end

        {:node, child}
    end
  end

  defp decode_entries(encoded) do
    {entries, _last} =
      Enum.map_reduce(encoded, "", fn entry, previous ->
        %{"k" => %CBOR.Bytes{data: suffix}, "p" => shared, "v" => value, "t" => tree} = entry
        key = binary_part(previous, 0, min(shared, byte_size(previous))) <> suffix
        {%{key: key, value: value, tree: tree}, key}
      end)

    entries
  end
end
