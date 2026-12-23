defmodule Pesque.Tid do
  @moduledoc """
  Timestamp IDs: 13 chars of base32-sortable encoding
  (timestamp_micros <<< 10 ||| clock_id). Two calls with the same `last` can
  answer the same value, because both read the same clock. Strict increase
  comes from threading the integer the previous call returned back in as
  `last`, which is how the repo writes use it.
  """

  import Bitwise

  @alphabet ~c"234567abcdefghijklmnopqrstuvwxyz"
  @first_alphabet ~c"234567abcdefghij"
  @decode_map Map.new(Enum.with_index(@alphabet))

  @doc "Returns {tid_string, integer_value}, strictly greater than `last`."
  def next(last, clock_id) when is_integer(clock_id) and clock_id >= 0 and clock_id <= 1023 do
    now = System.system_time(:microsecond)
    n = max(last + 1, now <<< 10 ||| clock_id)
    {encode(n), n}
  end

  @doc "Encodes an integer as the 13-char sortable form. The encoding is only defined up to 64 bits."
  def encode(n) when is_integer(n) and n >= 0 do
    for i <- 0..12, into: "" do
      <<Enum.fetch!(@alphabet, n >>> (60 - i * 5) &&& 0x1F)>>
    end
  end

  @doc """
  Decodes a 13-character TID into its non-negative integer value.
  """
  @spec decode(String.t()) :: {:ok, non_neg_integer()} | :error
  def decode(tid) when is_binary(tid) and byte_size(tid) == 13 do
    chars = :binary.bin_to_list(tid)

    with [first | rest] <- chars,
         true <- first in @first_alphabet,
         true <- Enum.all?(rest, &Map.has_key?(@decode_map, &1)) do
      value =
        Enum.reduce(chars, 0, fn char, acc ->
          acc <<< 5 ||| Map.fetch!(@decode_map, char)
        end)

      {:ok, value}
    else
      _ -> :error
    end
  end

  def decode(_tid), do: :error

  @doc "Returns true when `tid` is a valid 13-character TID."
  @spec valid?(term()) :: boolean()
  def valid?(tid), do: match?({:ok, _}, decode(tid))

  @doc "Returns the timestamp in microseconds encoded in `tid`."
  @spec timestamp_us(String.t()) :: {:ok, non_neg_integer()} | :error
  def timestamp_us(tid) do
    case decode(tid) do
      {:ok, n} -> {:ok, n >>> 10}
      :error -> :error
    end
  end

  @doc """
  Returns a new TID string. An invalid or missing `prev` starts from zero.
  """
  @spec next_str(String.t() | nil) :: String.t()
  def next_str(prev \\ nil) do
    last =
      case prev do
        nil ->
          0

        s when is_binary(s) ->
          case decode(s) do
            {:ok, n} -> n
            :error -> 0
          end
      end

    clock_id = :rand.uniform(1024) - 1
    {tid_string, _} = next(last, clock_id)
    tid_string
  end
end
