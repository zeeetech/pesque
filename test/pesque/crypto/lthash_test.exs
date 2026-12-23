defmodule Pesque.Crypto.LtHashTest do
  use ExUnit.Case, async: true

  alias Pesque.Crypto.LtHash

  test "empty/0 returns a 2048-byte state" do
    assert byte_size(LtHash.empty()) == 2048
  end

  test "digest/1 of the empty state is the SHA-256 of 2048 zero bytes" do
    expected = "e5a00aa9991ac8a5ee3109844d84a55583bd20572ad3ffcd42792f3c36b183ad"
    digest = LtHash.empty() |> LtHash.digest() |> Base.encode16(case: :lower)

    assert digest == expected
    assert LtHash.digest(LtHash.empty()) == :crypto.hash(:sha256, :binary.copy(<<0>>, 2048))
  end

  test "add/2 is commutative" do
    a = "element-a"
    b = "element-b"

    assert LtHash.empty() |> LtHash.add(a) |> LtHash.add(b) ==
             LtHash.empty() |> LtHash.add(b) |> LtHash.add(a)
  end

  test "add/2 and sub/2 are invertible" do
    a = "element-a"
    b = "element-b"

    state =
      LtHash.empty()
      |> LtHash.add(a)
      |> LtHash.add(b)
      |> LtHash.sub(a)
      |> LtHash.sub(b)

    assert state == LtHash.empty()
  end

  test "duplicate additions self-cancel and subtraction wraps at uint16" do
    item = "duplicate-element"

    state =
      LtHash.empty()
      |> LtHash.add(item)
      |> LtHash.add(item)
      |> LtHash.sub(item)
      |> LtHash.sub(item)

    assert state == LtHash.empty()
    refute LtHash.empty() |> LtHash.sub(item) == LtHash.empty()
    assert LtHash.empty() |> LtHash.sub(item) |> LtHash.add(item) == LtHash.empty()
  end

  test "record helpers format elements with slash separators and round-trip" do
    collection = "collection"
    rkey = "record-key"
    cid = "content-id"
    element = "#{collection}/#{rkey}/#{cid}"

    assert LtHash.format_element(collection, rkey, cid) == element

    assert LtHash.add_record(LtHash.empty(), collection, rkey, cid) ==
             LtHash.add(LtHash.empty(), element)

    state = LtHash.add_record(LtHash.empty(), collection, rkey, cid)
    refute state == LtHash.empty()

    assert LtHash.remove_record(state, collection, rkey, cid) == LtHash.empty()
  end
end
