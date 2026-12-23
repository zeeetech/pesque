defmodule Pesque.Crypto.P256Test do
  use ExUnit.Case, async: true

  alias Pesque.Base58
  alias Pesque.Crypto.P256

  @p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
  @a 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC
  @b 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
  @group_order 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551

  @kimbia_multibase "zDnaesmudVCWNxKNCmVPjbM7oePD6eojwsHmKDPHkTRke2Wjv"
  @kimbia_did "did:key:zDnaesmudVCWNxKNCmVPjbM7oePD6eojwsHmKDPHkTRke2Wjv"

  test "generate_keypair/0 produces compressed public and 32-byte private keys" do
    {pub, priv} = P256.generate_keypair()

    assert byte_size(pub) == 33
    assert :binary.first(pub) in [0x02, 0x03]
    assert byte_size(priv) == 32

    assert P256.public_from_private(priv) == pub

    uncompressed = P256.uncompressed_public_from_private(priv)
    assert byte_size(uncompressed) == 65
    assert :binary.first(uncompressed) == 0x04
  end

  test "compress/1 and decompress/1 round-trip across both y parities" do
    keypairs =
      1..8
      |> Enum.map(fn _ -> P256.generate_keypair() end)
      |> ensure_both_parities()

    prefixes = Enum.map(keypairs, fn {pub, _priv} -> :binary.first(pub) end)

    assert 0x02 in prefixes
    assert 0x03 in prefixes

    Enum.each(keypairs, fn {compressed, _priv} ->
      assert byte_size(compressed) == 33

      assert {:ok, uncompressed} = P256.decompress(compressed)
      assert byte_size(uncompressed) == 65
      assert :binary.first(uncompressed) == 0x04

      assert P256.compress(uncompressed) == compressed
      assert P256.decompress(uncompressed) == {:ok, uncompressed}
    end)
  end

  test "decompress/1 returns {:error, :invalid_point} for invalid points" do
    assert P256.decompress(<<0x04, 0::256, 0::256>>) == {:error, :invalid_point}
    assert P256.decompress(<<0x04, @p::256, 1::256>>) == {:error, :invalid_point}
    assert P256.decompress(<<0x02, @p::256>>) == {:error, :invalid_point}
    assert P256.decompress(<<0x02>>) == {:error, :invalid_point}
    assert P256.decompress(<<0x05, 0::256>>) == {:error, :invalid_point}

    non_residue_x = find_non_residue_x()
    assert P256.decompress(<<0x02, non_residue_x::256>>) == {:error, :invalid_point}
  end

  test "multibase and did:key round-trip" do
    {pub, _priv} = P256.generate_keypair()
    multibase = P256.public_key_multibase(pub)

    assert String.starts_with?(multibase, "z")
    assert {:ok, ^pub} = P256.from_multibase(multibase)

    assert {:ok, decoded} = P256.from_multibase(multibase)
    assert P256.public_key_multibase(decoded) == multibase

    did = P256.did_key(pub)
    assert did == "did:key:" <> multibase
    assert P256.from_did_key(did) == {:ok, pub}
  end

  test "decodes and re-encodes the Kimbia atproto_kem key" do
    assert {:ok, pub} = P256.from_multibase(@kimbia_multibase)
    assert byte_size(pub) == 33
    assert :binary.first(pub) in [0x02, 0x03]

    assert P256.public_key_multibase(pub) == @kimbia_multibase

    assert P256.from_did_key(@kimbia_did) == {:ok, pub}
    assert P256.did_key(pub) == @kimbia_did
  end

  test "invalid multibase, prefix or length returns {:error, :invalid_key}" do
    assert P256.from_multibase("") == {:error, :invalid_key}
    assert P256.from_multibase("xabc") == {:error, :invalid_key}
    assert P256.from_multibase("z") == {:error, :invalid_key}

    assert P256.from_multibase("z" <> Base58.encode(<<1, 2, 3>>)) ==
             {:error, :invalid_key}

    assert P256.from_multibase("z" <> Base58.encode(<<0x12, 0x34, 0x02, 1::256>>)) ==
             {:error, :invalid_key}

    assert P256.from_multibase("z" <> Base58.encode(<<0x80, 0x24, 0x02, @p::256>>)) ==
             {:error, :invalid_key}

    assert P256.from_did_key("did:web:example.com") == {:error, :invalid_key}
    assert P256.from_did_key("did:key:not-a-multibase") == {:error, :invalid_key}
  end

  test "sign/2 produces a 64-byte low-S signature and verify/3 accepts both key encodings" do
    {pub, priv} = P256.generate_keypair()
    payload = "hello p256"

    signature = P256.sign(priv, payload)
    assert byte_size(signature) == 64

    <<_r::256, s::256>> = signature
    assert s <= div(@group_order, 2)

    assert P256.verify(pub, payload, signature)

    uncompressed = P256.uncompressed_public_from_private(priv)
    assert P256.verify(uncompressed, payload, signature)
  end

  test "verify/3 accepts high-S signatures but rejects tampered payloads, wrong keys and bad lengths" do
    {pub, priv} = P256.generate_keypair()
    {other_pub, _other_priv} = P256.generate_keypair()
    payload = "hello p256"

    signature = P256.sign(priv, payload)
    assert byte_size(signature) == 64

    refute P256.verify(pub, "tampered p256", signature)
    refute P256.verify(other_pub, payload, signature)

    refute P256.verify(pub, payload, <<>>)
    refute P256.verify(pub, payload, binary_part(signature, 0, 63))
    refute P256.verify(pub, payload, signature <> <<0>>)

    <<r::256, s::256>> = signature
    half_n = div(@group_order, 2)
    assert s <= half_n
    high_s = @group_order - s

    assert P256.verify(pub, payload, <<r::256, high_s::256>>)
  end

  defp ensure_both_parities(keypairs, attempts \\ 0)

  defp ensure_both_parities(keypairs, attempts) when attempts >= 512, do: keypairs

  defp ensure_both_parities(keypairs, attempts) do
    prefixes = Enum.map(keypairs, fn {pub, _priv} -> :binary.first(pub) end)

    if 0x02 in prefixes and 0x03 in prefixes do
      keypairs
    else
      ensure_both_parities(keypairs ++ [P256.generate_keypair()], attempts + 1)
    end
  end

  defp find_non_residue_x(x \\ 0) do
    rhs = rem(x * x * x + @a * x + @b, @p)
    y = :binary.decode_unsigned(:crypto.mod_pow(rhs, div(@p + 1, 4), @p))

    if rem(y * y, @p) == rhs do
      find_non_residue_x(x + 1)
    else
      x
    end
  end
end
