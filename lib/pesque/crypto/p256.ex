defmodule Pesque.Crypto.P256 do
  @moduledoc """
  NIST P-256 (secp256r1) key and signature helpers.
  """

  alias Pesque.Base58

  @p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
  @a 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC
  @b 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
  @group_order 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
  @half_group_order div(@group_order, 2)
  @multicodec_prefix <<0x80, 0x24>>
  @curve :secp256r1

  @spec generate_keypair() :: {<<_::264>>, <<_::256>>}
  def generate_keypair do
    {pub, priv} = :crypto.generate_key(:ecdh, @curve)
    {compress(pub), pad_private(priv)}
  end

  @spec public_from_private(binary()) :: <<_::264>>
  def public_from_private(priv) do
    {pub, _priv} = :crypto.generate_key(:ecdh, @curve, priv)
    compress(pub)
  end

  @spec uncompressed_public_from_private(binary()) :: <<_::520>>
  def uncompressed_public_from_private(priv) do
    {:ok, uncompressed} = decompress(public_from_private(priv))
    uncompressed
  end

  @spec compress(binary()) :: <<_::264>>
  def compress(<<0x04, x::256, y::256>>) do
    prefix = if rem(y, 2) == 0, do: 0x02, else: 0x03
    <<prefix, x::256>>
  end

  def compress(<<prefix, _x::256>> = pub) when prefix in [0x02, 0x03], do: pub

  @spec decompress(binary()) :: {:ok, <<_::520>>} | {:error, :invalid_point}
  def decompress(<<0x04, x::256, y::256>> = pub) do
    if valid_point?(x, y), do: {:ok, pub}, else: {:error, :invalid_point}
  end

  def decompress(<<prefix, x::256>>) when prefix in [0x02, 0x03] do
    if x < @p do
      rhs = curve_rhs(x)
      y = :binary.decode_unsigned(:crypto.mod_pow(rhs, div(@p + 1, 4), @p))

      if rem(y * y, @p) == rhs do
        y = if rem(y, 2) == rem(prefix, 2), do: y, else: @p - y

        if valid_point?(x, y) do
          {:ok, <<0x04, x::256, y::256>>}
        else
          {:error, :invalid_point}
        end
      else
        {:error, :invalid_point}
      end
    else
      {:error, :invalid_point}
    end
  end

  def decompress(_pub), do: {:error, :invalid_point}

  @spec public_key_multibase(binary()) :: String.t()
  def public_key_multibase(pub) do
    "z" <> Base58.encode(@multicodec_prefix <> compress(pub))
  end

  @spec did_key(binary()) :: String.t()
  def did_key(pub) do
    "did:key:" <> public_key_multibase(pub)
  end

  @spec from_multibase(String.t()) :: {:ok, <<_::264>>} | {:error, :invalid_key}
  def from_multibase(<<"z", encoded::binary>>) do
    decoded = Base58.decode!(encoded)

    case decoded do
      <<0x80, 0x24, compressed::binary-size(33)>> ->
        case decompress(compressed) do
          {:ok, _uncompressed} -> {:ok, compressed}
          {:error, :invalid_point} -> {:error, :invalid_key}
        end

      _other ->
        {:error, :invalid_key}
    end
  rescue
    ArgumentError -> {:error, :invalid_key}
  end

  def from_multibase(_str), do: {:error, :invalid_key}

  @spec from_did_key(String.t()) :: {:ok, <<_::264>>} | {:error, :invalid_key}
  def from_did_key(<<"did:key:", multibase::binary>>), do: from_multibase(multibase)
  def from_did_key(_str), do: {:error, :invalid_key}

  @spec sign(binary(), binary()) :: <<_::512>>
  def sign(priv, payload) do
    der = :crypto.sign(:ecdsa, :sha256, payload, [priv, @curve])
    {r, s} = der_to_rs(der)
    s = if s > @half_group_order, do: @group_order - s, else: s
    <<r::256, s::256>>
  end

  @spec verify(binary(), binary(), binary()) :: boolean()
  def verify(pub, payload, sig) when is_binary(sig) and byte_size(sig) == 64 do
    case decompress(pub) do
      {:ok, uncompressed} ->
        :crypto.verify(:ecdsa, :sha256, payload, raw_to_der(sig), [uncompressed, @curve])

      {:error, :invalid_point} ->
        false
    end
  end

  def verify(_pub, _payload, _sig), do: false

  defp pad_private(priv) when byte_size(priv) < 32 do
    :binary.copy(<<0>>, 32 - byte_size(priv)) <> priv
  end

  defp pad_private(priv), do: priv

  defp curve_rhs(x) do
    rem(x * x * x + @a * x + @b, @p)
  end

  defp valid_point?(x, y) when x >= 0 and x < @p and y >= 0 and y < @p do
    rem(y * y, @p) == curve_rhs(x)
  end

  defp valid_point?(_x, _y), do: false

  defp der_to_rs(<<0x30, length, body::binary-size(length)>>) when length < 0x80 do
    <<0x02, r_length, r::binary-size(r_length), 0x02, s_length, s::binary-size(s_length)>> =
      body

    {:binary.decode_unsigned(r), :binary.decode_unsigned(s)}
  end

  defp raw_to_der(<<r::256, s::256>>) do
    body = der_integer(r) <> der_integer(s)
    <<0x30, byte_size(body)>> <> body
  end

  defp der_integer(0), do: <<0x02, 0x01, 0x00>>

  defp der_integer(integer) do
    bytes = :binary.encode_unsigned(integer)
    bytes = if :binary.first(bytes) >= 0x80, do: <<0>> <> bytes, else: bytes
    <<0x02, byte_size(bytes)>> <> bytes
  end
end
