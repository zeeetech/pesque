defmodule Pesque.CBOR do
  @moduledoc """
  Deterministic DAG-CBOR.

  Data model mapping:
    nil / true / false        -> simple values
    integer                   -> major types 0/1 (uint64 range only)
    float                     -> rejected (DAG-CBOR bans floats)
    binary (valid UTF-8)      -> text string
    %Pesque.CBOR.Bytes{}      -> byte string
    list                      -> array
    map (binary keys)         -> map, keys sorted length-first then bytewise
    %Pesque.CID{}             -> tag 42 link
  """

  alias Pesque.CID

  @max_depth 64

  defmodule Bytes do
    @moduledoc "Explicit wrapper for CBOR byte strings."
    defstruct [:data]
  end

  @doc "Encodes one term as DAG-CBOR. Raises ArgumentError on anything the data model does not cover."
  def encode(term), do: IO.iodata_to_binary(enc(term))

  defp enc(nil), do: <<0xF6>>
  defp enc(false), do: <<0xF4>>
  defp enc(true), do: <<0xF5>>

  defp enc(%CID{} = cid) do
    payload = CID.to_bytes(cid)
    [head(6, 42), head(2, byte_size(payload) + 1), 0, payload]
  end

  defp enc(%Bytes{data: data}) when is_binary(data) do
    [head(2, byte_size(data)), data]
  end

  defp enc(int) when is_integer(int) and int >= 0, do: head(0, int)
  defp enc(int) when is_integer(int) and int < 0, do: head(1, -1 - int)

  defp enc(float) when is_float(float) do
    raise ArgumentError, "floats are not allowed in DAG-CBOR"
  end

  defp enc(bin) when is_binary(bin) do
    if !String.valid?(bin), do: raise(ArgumentError, "text strings must be valid UTF-8")
    [head(3, byte_size(bin)), bin]
  end

  defp enc(list) when is_list(list) do
    [head(4, length(list)) | Enum.map(list, &enc/1)]
  end

  defp enc(map) when is_map(map) do
    entries =
      map
      |> Map.to_list()
      |> Enum.map(fn
        {k, v} when is_binary(k) -> {k, v}
        {k, _v} -> raise ArgumentError, "map keys must be strings, got: #{inspect(k)}"
      end)
      |> Enum.sort_by(fn {k, _v} -> {byte_size(k), k} end)

    [head(5, length(entries)) | Enum.map(entries, fn {k, v} -> [enc(k), enc(v)] end)]
  end

  defp enc(other), do: raise(ArgumentError, "not encodable as DAG-CBOR: #{inspect(other)}")

  # Shortest-form argument encoding (the "head" of every item).
  defp head(mt, n) when n >= 0 and n < 24, do: <<mt::3, n::5>>
  defp head(mt, n) when n < 0x100, do: <<mt::3, 24::5, n::8>>
  defp head(mt, n) when n < 0x1_0000, do: <<mt::3, 25::5, n::16>>
  defp head(mt, n) when n < 0x1_0000_0000, do: <<mt::3, 26::5, n::32>>
  defp head(mt, n) when n < 0x1_0000_0000_0000_0000, do: <<mt::3, 27::5, n::64>>
  defp head(_mt, n), do: raise(ArgumentError, "out of uint64 range: #{n}")

  @doc "Decodes one item. Returns {term, rest}."
  def decode(bin), do: dec(bin, 0)

  @doc "Decodes exactly one item and requires the input to be fully consumed."
  def decode!(bin) do
    {term, ""} = dec(bin, 0)
    term
  end

  defp dec(<<7::3, 20::5, rest::binary>>, _depth), do: {false, rest}
  defp dec(<<7::3, 21::5, rest::binary>>, _depth), do: {true, rest}
  defp dec(<<7::3, 22::5, rest::binary>>, _depth), do: {nil, rest}
  defp dec(<<7::3, 26::5, f::float-32, rest::binary>>, _depth), do: {f, rest}
  defp dec(<<7::3, 27::5, f::float-64, rest::binary>>, _depth), do: {f, rest}

  defp dec(<<7::3, 25::5, _rest::binary>>, _depth) do
    raise ArgumentError, "16-bit floats are not valid DAG-CBOR"
  end

  defp dec(<<mt::3, ai::5, rest::binary>>, depth) when mt in 0..6 do
    {n, rest} = arg(ai, rest)

    case mt do
      0 ->
        {n, rest}

      1 ->
        {-1 - n, rest}

      2 ->
        <<data::binary-size(^n), tail::binary>> = rest
        {%Bytes{data: data}, tail}

      3 ->
        <<data::binary-size(^n), tail::binary>> = rest

        if !String.valid?(data) do
          raise ArgumentError, "invalid UTF-8 in text string"
        end

        {data, tail}

      4 ->
        dec_list(n, rest, [], next_depth(depth))

      5 ->
        dec_map(n, rest, %{}, next_depth(depth))

      6 ->
        if n != 42, do: raise(ArgumentError, "unsupported tag: #{n}")

        case dec(rest, next_depth(depth)) do
          {%Bytes{data: <<0, cid_bytes::binary>>}, tail} ->
            {CID.from_bytes(cid_bytes), tail}

          _ ->
            raise ArgumentError, "malformed CID link in tag 42"
        end
    end
  end

  defp dec_list(0, rest, acc, _depth), do: {Enum.reverse(acc), rest}

  defp dec_list(n, bin, acc, depth) do
    {term, rest} = dec(bin, depth)
    dec_list(n - 1, rest, [term | acc], depth)
  end

  defp dec_map(0, rest, acc, _depth), do: {acc, rest}

  defp dec_map(n, bin, acc, depth) do
    {key, rest} = dec(bin, depth)

    if !is_binary(key) do
      raise ArgumentError, "map keys must be strings"
    end

    {value, rest} = dec(rest, depth)
    dec_map(n - 1, rest, Map.put(acc, key, value), depth)
  end

  defp next_depth(depth) when depth >= @max_depth do
    raise ArgumentError, "cbor nesting depth exceeded"
  end

  defp next_depth(depth), do: depth + 1

  defp arg(ai, rest) when ai < 24, do: {ai, rest}
  defp arg(24, <<n::8, rest::binary>>), do: {n, rest}
  defp arg(25, <<n::16, rest::binary>>), do: {n, rest}
  defp arg(26, <<n::32, rest::binary>>), do: {n, rest}
  defp arg(27, <<n::64, rest::binary>>), do: {n, rest}

  defp arg(31, _rest), do: raise(ArgumentError, "indefinite-length items are not valid DAG-CBOR")
  defp arg(ai, _rest), do: raise(ArgumentError, "reserved additional info: #{ai}")
end
