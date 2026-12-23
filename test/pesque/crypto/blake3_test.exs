defmodule Pesque.Crypto.Blake3Test do
  use ExUnit.Case, async: true

  alias Pesque.Crypto.Blake3

  @official_vectors [
    {0, "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"},
    {1, "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213"},
    {64, "4eed7141ea4a5cd4b788606bd23f46e212af9cacebacdc7d1f4c6dc7f2511b98"},
    {1024, "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7"},
    {1025, "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444"}
  ]

  @multi_chunk_lengths [2048, 3072, 10_000]

  describe "hash/1" do
    test "matches the official BLAKE3 test vectors" do
      Enum.each(@official_vectors, fn {length, expected} ->
        digest = length |> input() |> Blake3.hash()

        assert byte_size(digest) == 32
        assert Base.encode16(digest, case: :lower) == expected
      end)
    end

    test "is deterministic for multi-chunk inputs" do
      Enum.each(@multi_chunk_lengths, fn length ->
        data = input(length)

        assert Blake3.hash(data) == Blake3.hash(data)
      end)
    end

    test "produces distinct digests for multi-chunk inputs" do
      digests =
        Enum.map(@multi_chunk_lengths, fn length ->
          length |> input() |> Blake3.hash()
        end)

      assert length(Enum.uniq(digests)) == length(digests)
    end
  end

  describe "xof/2" do
    test "supports multi-chunk outputs and prefixes the standard hash" do
      Enum.each(@multi_chunk_lengths, fn length ->
        data = input(length)
        hash = Blake3.hash(data)
        xof = Blake3.xof(data, 2048)

        assert byte_size(hash) == 32
        assert byte_size(xof) == 2048
        assert binary_part(xof, 0, 32) == hash
        assert Blake3.xof(data, 0) == <<>>
      end)
    end
  end

  defp input(0), do: <<>>

  defp input(length) when length > 0 do
    for i <- 0..(length - 1), into: <<>>, do: <<rem(i, 251)>>
  end
end
