defmodule Pesque.Crypto.LtHash do
  @moduledoc """
  LtHash implementation over 1024 little-endian unsigned 16-bit lanes.

  The state is a 2048-byte binary. Each element is hashed with BLAKE3 XOF to
  2048 bytes and combined lane-wise with wrapping addition/subtraction modulo
  `0xFFFF`. The digest is the SHA-256 hash of the current state.
  """

  import Bitwise

  @state_size 2048
  @lane_mask 0xFFFF

  @spec empty() :: binary()
  def empty, do: :binary.copy(<<0>>, @state_size)

  @spec add(binary(), binary()) :: binary()
  def add(state, item_bytes) do
    combine(state, item_bytes, fn a, b -> a + b &&& @lane_mask end)
  end

  @spec sub(binary(), binary()) :: binary()
  def sub(state, item_bytes) do
    combine(state, item_bytes, fn a, b -> a - b &&& @lane_mask end)
  end

  @spec digest(binary()) :: binary()
  def digest(state), do: :crypto.hash(:sha256, state)

  @spec format_element(binary(), binary(), binary()) :: binary()
  def format_element(collection, rkey, cid) do
    "#{collection}/#{rkey}/#{cid}"
  end

  @spec add_record(binary(), binary(), binary(), binary()) :: binary()
  def add_record(state, collection, rkey, cid) do
    add(state, format_element(collection, rkey, cid))
  end

  @spec remove_record(binary(), binary(), binary(), binary()) :: binary()
  def remove_record(state, collection, rkey, cid) do
    sub(state, format_element(collection, rkey, cid))
  end

  defp combine(state, item_bytes, fun) do
    element = Pesque.Crypto.Blake3.xof(item_bytes, @state_size)

    state
    |> lanes()
    |> Enum.zip(lanes(element))
    |> Enum.map(fn {a, b} -> fun.(a, b) end)
    |> encode_lanes()
  end

  defp lanes(binary) do
    for <<lane::little-unsigned-16 <- binary>>, do: lane
  end

  defp encode_lanes(lanes) do
    for lane <- lanes, into: <<>>, do: <<lane::little-unsigned-16>>
  end
end
