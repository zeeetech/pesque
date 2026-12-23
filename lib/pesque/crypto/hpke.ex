defmodule Pesque.Crypto.HPKE do
  @moduledoc """
  RFC 9180 HPKE in base mode with `DHKEM(P-256, HKDF-SHA256)` and the
  export-only AEAD (`0xFFFF`).

  Only the exporter interface is exposed. Since the negotiated AEAD is
  export-only, this module intentionally does not implement sealing or
  opening.
  """

  alias Pesque.Crypto.P256

  @kem_id <<0x00, 0x10>>
  @kdf_id <<0x00, 0x01>>
  @aead_id <<0xFF, 0xFF>>
  @mode_base <<0x00>>

  @suite_id_kem "KEM" <> @kem_id
  @suite_id_hpke "HPKE" <> @kem_id <> @kdf_id <> @aead_id

  @nsecret 32
  @nh 32
  @nsk 32

  @order 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551

  @type key_pair :: {binary(), binary()}

  @spec derive_key_pair(binary()) :: key_pair()
  def derive_key_pair(ikm) when is_binary(ikm) do
    dkp_prk = labeled_extract(@suite_id_kem, <<>>, "dkp_prk", ikm)

    case derive_key_pair_candidate(dkp_prk, 0) do
      nil ->
        raise ArgumentError, "unable to derive a valid P-256 key pair from the supplied IKM"

      key_pair ->
        key_pair
    end
  end

  @spec send_export_base(binary(), binary(), binary(), non_neg_integer(), keyword()) ::
          {:ok, <<_::520>>, binary()} | {:error, term()}
  def send_export_base(
        recipient_pub,
        info \\ "atproto-mac",
        exporter_context \\ "",
        length \\ 32,
        opts \\ []
      ) do
    with :ok <- validate_binary(recipient_pub, :recipient_public_key),
         :ok <- validate_binary(info, :info),
         :ok <- validate_binary(exporter_context, :exporter_context),
         :ok <- validate_length(length),
         :ok <- validate_options(opts),
         {:ok, recipient_pub_uncompressed} <- normalize_public_key(recipient_pub),
         {:ok, shared_secret, enc} <- encap(recipient_pub_uncompressed, opts) do
      exporter_secret = key_schedule_base(shared_secret, info)
      {:ok, enc, export_secret(exporter_secret, exporter_context, length)}
    end
  rescue
    error -> {:error, error}
  end

  @spec receive_export_base(binary(), binary(), binary(), binary(), non_neg_integer()) ::
          {:ok, binary()} | {:error, term()}
  def receive_export_base(
        enc,
        recipient_priv,
        info \\ "atproto-mac",
        exporter_context \\ "",
        length \\ 32
      ) do
    with :ok <- validate_binary(enc, :enc),
         :ok <- validate_binary(recipient_priv, :recipient_private_key),
         :ok <- validate_binary(info, :info),
         :ok <- validate_binary(exporter_context, :exporter_context),
         :ok <- validate_length(length),
         {:ok, enc_uncompressed} <- normalize_public_key(enc),
         {:ok, shared_secret} <- decap(enc_uncompressed, recipient_priv) do
      exporter_secret = key_schedule_base(shared_secret, info)
      {:ok, export_secret(exporter_secret, exporter_context, length)}
    end
  rescue
    error -> {:error, error}
  end

  defp derive_key_pair_candidate(_dkp_prk, counter) when counter > 255, do: nil

  defp derive_key_pair_candidate(dkp_prk, counter) do
    bytes = labeled_expand(@suite_id_kem, dkp_prk, "candidate", <<counter::8>>, @nsk)
    sk_int = :binary.decode_unsigned(bytes)

    if sk_int > 0 and sk_int < @order do
      {P256.uncompressed_public_from_private(bytes), bytes}
    else
      derive_key_pair_candidate(dkp_prk, counter + 1)
    end
  end

  defp encap(recipient_pub_uncompressed, opts) do
    case Keyword.get(opts, :ikm_e) do
      nil ->
        {_pk_e_compressed, sk_e} = P256.generate_keypair()
        pk_e = P256.uncompressed_public_from_private(sk_e)
        encap_with_key(recipient_pub_uncompressed, pk_e, sk_e)

      ikm_e when is_binary(ikm_e) ->
        {pk_e, sk_e} = derive_key_pair(ikm_e)
        encap_with_key(recipient_pub_uncompressed, pk_e, sk_e)

      _other ->
        {:error, :invalid_ikm_e}
    end
  end

  defp encap_with_key(recipient_pub_uncompressed, pk_e, sk_e)
       when is_binary(recipient_pub_uncompressed) and is_binary(pk_e) and is_binary(sk_e) do
    dh = :crypto.compute_key(:ecdh, recipient_pub_uncompressed, sk_e, :secp256r1)
    kem_context = pk_e <> recipient_pub_uncompressed
    {:ok, extract_and_expand(dh, kem_context), pk_e}
  end

  defp encap_with_key(_recipient_pub_uncompressed, _pk_e, _sk_e),
    do: {:error, :invalid_key_material}

  defp decap(enc_uncompressed, recipient_priv) do
    recipient_pub_uncompressed = P256.uncompressed_public_from_private(recipient_priv)
    dh = :crypto.compute_key(:ecdh, enc_uncompressed, recipient_priv, :secp256r1)
    kem_context = enc_uncompressed <> recipient_pub_uncompressed
    {:ok, extract_and_expand(dh, kem_context)}
  end

  defp key_schedule_base(shared_secret, info) do
    psk_id_hash = labeled_extract(@suite_id_hpke, <<>>, "psk_id_hash", <<>>)
    info_hash = labeled_extract(@suite_id_hpke, <<>>, "info_hash", info)
    ks_context = @mode_base <> psk_id_hash <> info_hash
    secret = labeled_extract(@suite_id_hpke, shared_secret, "secret", <<>>)

    labeled_expand(@suite_id_hpke, secret, "exp", ks_context, @nh)
  end

  defp export_secret(exporter_secret, exporter_context, length) do
    labeled_expand(@suite_id_hpke, exporter_secret, "sec", exporter_context, length)
  end

  defp extract_and_expand(dh, kem_context) do
    eae_prk = labeled_extract(@suite_id_kem, <<>>, "eae_prk", dh)
    labeled_expand(@suite_id_kem, eae_prk, "shared_secret", kem_context, @nsecret)
  end

  defp labeled_extract(suite_id, salt, label, ikm) do
    hkdf_extract(salt, "HPKE-v1" <> suite_id <> label <> ikm)
  end

  defp labeled_expand(suite_id, prk, label, info, length) do
    hkdf_expand(
      prk,
      <<length::big-unsigned-16>> <> "HPKE-v1" <> suite_id <> label <> info,
      length
    )
  end

  defp hkdf_extract(salt, ikm) do
    salt = if salt == <<>>, do: <<0::256>>, else: salt
    :crypto.mac(:hmac, :sha256, salt, ikm)
  end

  defp hkdf_expand(_prk, _info, 0), do: <<>>

  defp hkdf_expand(prk, info, length) when is_integer(length) and length > 0 do
    blocks_needed = div(length + @nh - 1, @nh)

    if blocks_needed > 255 do
      raise ArgumentError, "HKDF-Expand output length exceeds 255 * HashLen"
    end

    {_previous, blocks} =
      Enum.reduce(1..blocks_needed, {<<>>, []}, fn counter, {previous, blocks} ->
        block = :crypto.mac(:hmac, :sha256, prk, previous <> info <> <<counter::8>>)
        {block, [block | blocks]}
      end)

    okm = blocks |> Enum.reverse() |> IO.iodata_to_binary()
    binary_part(okm, 0, length)
  end

  defp normalize_public_key(<<4, _::binary>> = public_key) when byte_size(public_key) == 65,
    do: {:ok, public_key}

  defp normalize_public_key(<<prefix, _::binary>> = public_key)
       when byte_size(public_key) == 33 and prefix in [2, 3] do
    case P256.decompress(public_key) do
      {:ok, uncompressed} -> validate_uncompressed_public_key(uncompressed)
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_public_key(_public_key), do: {:error, :invalid_public_key}

  defp validate_uncompressed_public_key(<<4, _::binary>> = public_key)
       when byte_size(public_key) == 65,
       do: {:ok, public_key}

  defp validate_uncompressed_public_key(_public_key), do: {:error, :invalid_public_key}

  defp validate_binary(value, _field) when is_binary(value), do: :ok
  defp validate_binary(_value, field), do: {:error, {:invalid_argument, field}}

  defp validate_length(length) when is_integer(length) and length >= 0 and length <= 65_535,
    do: :ok

  defp validate_length(_length), do: {:error, :invalid_length}

  defp validate_options(options) when is_list(options) do
    if Keyword.keyword?(options), do: :ok, else: {:error, :invalid_options}
  end

  defp validate_options(_options), do: {:error, :invalid_options}
end
