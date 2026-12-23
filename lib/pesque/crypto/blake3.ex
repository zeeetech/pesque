defmodule Pesque.Crypto.Blake3 do
  @moduledoc """
  Pure-Elixir implementation of BLAKE3 (standard hash mode).

  Supports single-shot hashing via `hash/1` and extendable output via `xof/2`.
  No NIFs or external dependencies are used.
  """

  import Bitwise

  @iv {
    0x6A09E667,
    0xBB67AE85,
    0x3C6EF372,
    0xA54FF53A,
    0x510E527F,
    0x9B05688C,
    0x1F83D9AB,
    0x5BE0CD19
  }

  @msg_permutation {2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8}

  @chunk_start 1
  @chunk_end 2
  @parent 4
  @root 8

  @block_len 64
  @chunk_len 1024
  @out_len 32
  @mask 0xFFFFFFFF

  @spec hash(binary()) :: <<_::256>>
  def hash(data), do: xof(data, @out_len)

  @spec xof(binary(), non_neg_integer()) :: binary()
  def xof(data, out_len) when is_binary(data) and is_integer(out_len) and out_len >= 0 do
    if out_len == 0 do
      <<>>
    else
      data
      |> tree_output()
      |> root_bytes(out_len)
    end
  end

  defp tree_output(data) do
    len = byte_size(data)
    num_chunks = if len == 0, do: 1, else: div(len + @chunk_len - 1, @chunk_len)
    last_index = num_chunks - 1
    stack = process_chunks(data, 0, last_index, [])

    last_chunk =
      if len == 0 do
        <<>>
      else
        binary_part(data, last_index * @chunk_len, len - last_index * @chunk_len)
      end

    output =
      last_chunk
      |> chunk_output(last_index)

    merge_stack(stack, output)
  end

  defp process_chunks(_data, index, last_index, stack) when index >= last_index, do: stack

  defp process_chunks(data, index, last_index, stack) do
    chunk = binary_part(data, index * @chunk_len, @chunk_len)
    cv = chunk_output(chunk, index) |> output_chaining_value()
    stack = push_cv(stack, cv, index + 1)
    process_chunks(data, index + 1, last_index, stack)
  end

  defp push_cv(stack, cv, total_chunks) when rem(total_chunks, 2) == 0 do
    [left | rest] = stack
    push_cv(rest, parent_cv(left, cv), div(total_chunks, 2))
  end

  defp push_cv(stack, cv, _total_chunks), do: [cv | stack]

  defp merge_stack([], output), do: output

  defp merge_stack([left | rest], output) do
    merge_stack(rest, parent_output(left, output_chaining_value(output)))
  end

  defp chunk_output(chunk, chunk_counter) do
    len = byte_size(chunk)
    num_blocks = max(1, div(len + @block_len - 1, @block_len))
    last = num_blocks - 1

    {_cv, output} =
      Enum.reduce(0..last, {@iv, nil}, fn index, {cv, output} ->
        start = index * @block_len
        block_len = min(@block_len, len - start)
        block = binary_part(chunk, start, block_len)
        words = block_words(block)

        flags =
          if(index == 0, do: @chunk_start, else: 0) |||
            if index == last, do: @chunk_end, else: 0

        if index == last do
          {cv, {cv, words, chunk_counter, block_len, flags}}
        else
          cv = compress(cv, words, chunk_counter, block_len, flags) |> take8()
          {cv, output}
        end
      end)

    output
  end

  defp output_chaining_value({cv, words, counter, block_len, flags}) do
    compress(cv, words, counter, block_len, flags) |> take8()
  end

  defp parent_output(left_cv, right_cv) do
    {@iv, parent_words(left_cv, right_cv), 0, @block_len, @parent}
  end

  defp parent_cv(left_cv, right_cv) do
    parent_output(left_cv, right_cv) |> output_chaining_value()
  end

  defp parent_words(left_cv, right_cv) do
    (Tuple.to_list(left_cv) ++ Tuple.to_list(right_cv)) |> List.to_tuple()
  end

  defp root_bytes(output, out_len) do
    block_count = div(out_len + @block_len - 1, @block_len)

    blocks =
      for counter <- 0..(block_count - 1) do
        root_block(output, counter)
      end

    blocks
    |> :erlang.iolist_to_binary()
    |> binary_part(0, out_len)
  end

  defp root_block({cv, words, _counter, block_len, flags}, output_block_counter) do
    cv
    |> compress(words, output_block_counter, block_len, flags ||| @root)
    |> encode_words()
  end

  defp encode_words(words) do
    for word <- Tuple.to_list(words), into: <<>>, do: <<word::little-unsigned-32>>
  end

  defp block_words(block) do
    padded = block <> :binary.copy(<<0>>, @block_len - byte_size(block))
    words = for <<word::little-unsigned-32 <- padded>>, do: word
    List.to_tuple(words)
  end

  defp compress(cv, block_words, counter, block_len, flags) do
    {cv0, cv1, cv2, cv3, cv4, cv5, cv6, cv7} = cv
    counter_low = counter &&& @mask
    counter_high = counter >>> 32 &&& @mask

    v = {
      cv0,
      cv1,
      cv2,
      cv3,
      cv4,
      cv5,
      cv6,
      cv7,
      elem(@iv, 0),
      elem(@iv, 1),
      elem(@iv, 2),
      elem(@iv, 3),
      counter_low,
      counter_high,
      block_len,
      flags
    }

    {v, _words} =
      Enum.reduce(0..6, {v, block_words}, fn round_index, {state, words} ->
        state = compress_round(state, words)
        words = if round_index < 6, do: permute(words), else: words
        {state, words}
      end)

    {
      bxor(elem(v, 0), elem(v, 8)),
      bxor(elem(v, 1), elem(v, 9)),
      bxor(elem(v, 2), elem(v, 10)),
      bxor(elem(v, 3), elem(v, 11)),
      bxor(elem(v, 4), elem(v, 12)),
      bxor(elem(v, 5), elem(v, 13)),
      bxor(elem(v, 6), elem(v, 14)),
      bxor(elem(v, 7), elem(v, 15)),
      bxor(elem(v, 8), cv0),
      bxor(elem(v, 9), cv1),
      bxor(elem(v, 10), cv2),
      bxor(elem(v, 11), cv3),
      bxor(elem(v, 12), cv4),
      bxor(elem(v, 13), cv5),
      bxor(elem(v, 14), cv6),
      bxor(elem(v, 15), cv7)
    }
  end

  defp compress_round(v, words) do
    v
    |> g(0, 4, 8, 12, elem(words, 0), elem(words, 1))
    |> g(1, 5, 9, 13, elem(words, 2), elem(words, 3))
    |> g(2, 6, 10, 14, elem(words, 4), elem(words, 5))
    |> g(3, 7, 11, 15, elem(words, 6), elem(words, 7))
    |> g(0, 5, 10, 15, elem(words, 8), elem(words, 9))
    |> g(1, 6, 11, 12, elem(words, 10), elem(words, 11))
    |> g(2, 7, 8, 13, elem(words, 12), elem(words, 13))
    |> g(3, 4, 9, 14, elem(words, 14), elem(words, 15))
  end

  defp g(v, a, b, c, d, mx, my) do
    va = elem(v, a) + elem(v, b) + mx &&& @mask
    vd = rotr32(bxor(elem(v, d), va), 16)
    vc = elem(v, c) + vd &&& @mask
    vb = rotr32(bxor(elem(v, b), vc), 12)
    va = va + vb + my &&& @mask
    vd = rotr32(bxor(vd, va), 8)
    vc = vc + vd &&& @mask
    vb = rotr32(bxor(vb, vc), 7)

    v
    |> put_elem(a, va)
    |> put_elem(b, vb)
    |> put_elem(c, vc)
    |> put_elem(d, vd)
  end

  defp rotr32(x, n), do: (x >>> n ||| x <<< (32 - n)) &&& @mask

  defp permute(words) do
    Enum.map(0..15, fn index -> elem(words, elem(@msg_permutation, index)) end)
    |> List.to_tuple()
  end

  defp take8(words) do
    {
      elem(words, 0),
      elem(words, 1),
      elem(words, 2),
      elem(words, 3),
      elem(words, 4),
      elem(words, 5),
      elem(words, 6),
      elem(words, 7)
    }
  end
end
