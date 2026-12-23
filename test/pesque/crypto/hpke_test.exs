defmodule Pesque.Crypto.HPKETest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Pesque.Crypto.HPKE
  alias Pesque.Crypto.P256

  @p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF

  test "send_export_base/4 and receive_export_base/5 derive identical exported secrets" do
    info = "atproto-mac"
    exporter_context = "test-exporter-context"

    for _ <- 1..4 do
      {recipient_pub, recipient_priv} = P256.generate_keypair()

      assert {:ok, enc, sender_secret} =
               HPKE.send_export_base(recipient_pub, info, exporter_context, 32)

      assert byte_size(sender_secret) == 32
      assert byte_size(enc) == 65
      assert :binary.first(enc) == 0x04

      assert {:ok, ^sender_secret} =
               HPKE.receive_export_base(enc, recipient_priv, info, exporter_context, 32)
    end
  end

  test "works with compressed and uncompressed recipient keys and enc points" do
    {compressed_pub, recipient_priv} = P256.generate_keypair()
    uncompressed_pub = P256.uncompressed_public_from_private(recipient_priv)

    info = "atproto-mac"
    exporter_context = "test-exporter-context"

    assert {:ok, enc_from_compressed, secret_from_compressed} =
             HPKE.send_export_base(compressed_pub, info, exporter_context, 32)

    assert {:ok, ^secret_from_compressed} =
             HPKE.receive_export_base(
               enc_from_compressed,
               recipient_priv,
               info,
               exporter_context,
               32
             )

    compressed_enc = P256.compress(enc_from_compressed)
    assert byte_size(compressed_enc) == 33

    assert {:ok, ^secret_from_compressed} =
             HPKE.receive_export_base(
               compressed_enc,
               recipient_priv,
               info,
               exporter_context,
               32
             )

    assert {:ok, enc_from_uncompressed, secret_from_uncompressed} =
             HPKE.send_export_base(uncompressed_pub, info, exporter_context, 32)

    assert {:ok, ^secret_from_uncompressed} =
             HPKE.receive_export_base(
               enc_from_uncompressed,
               recipient_priv,
               info,
               exporter_context,
               32
             )

    assert {:ok, ^secret_from_uncompressed} =
             HPKE.receive_export_base(
               P256.compress(enc_from_uncompressed),
               recipient_priv,
               info,
               exporter_context,
               32
             )
  end

  test "wrong info, exporter context, recipient key or tampered enc changes the secret" do
    {recipient_pub, recipient_priv} = P256.generate_keypair()
    {_other_pub, other_priv} = P256.generate_keypair()

    info = "atproto-mac"
    exporter_context = "test-exporter-context"

    assert {:ok, enc, secret} =
             HPKE.send_export_base(recipient_pub, info, exporter_context, 32)

    assert_mismatch_or_error(
      HPKE.receive_export_base(enc, recipient_priv, "other-info", exporter_context, 32),
      secret
    )

    assert_mismatch_or_error(
      HPKE.receive_export_base(enc, recipient_priv, info, "other-exporter-context", 32),
      secret
    )

    assert_mismatch_or_error(
      HPKE.receive_export_base(enc, other_priv, info, exporter_context, 32),
      secret
    )

    <<0x04, x::256, y::256>> = enc
    tampered_enc = <<0x04, bxor(x, 1)::256, y::256>>

    assert_mismatch_or_error(
      HPKE.receive_export_base(tampered_enc, recipient_priv, info, exporter_context, 32),
      secret
    )
  end

  test "derive_key_pair/1 is deterministic and matches send_export_base with ikm_e" do
    ikm = :binary.copy(<<7>>, 32)

    {derived_pub, derived_priv} = HPKE.derive_key_pair(ikm)
    assert {^derived_pub, ^derived_priv} = HPKE.derive_key_pair(ikm)

    assert byte_size(derived_pub) == 65
    assert :binary.first(derived_pub) == 0x04
    assert byte_size(derived_priv) == 32
    assert P256.public_from_private(derived_priv) == P256.compress(derived_pub)

    info = "atproto-mac"
    exporter_context = "test-exporter-context"

    assert {:ok, enc, secret} =
             HPKE.send_export_base(derived_pub, info, exporter_context, 32, ikm_e: ikm)

    assert enc == derived_pub

    assert {:ok, ^secret} =
             HPKE.receive_export_base(enc, derived_priv, info, exporter_context, 32)
  end

  test "invalid public keys and enc points return {:error, _}" do
    {_recipient_pub, recipient_priv} = P256.generate_keypair()

    info = "atproto-mac"
    exporter_context = "test-exporter-context"

    assert {:error, _} = HPKE.send_export_base(<<0x05, 0::512>>, info, exporter_context, 32)
    assert {:error, _} = HPKE.send_export_base(<<0x02, @p::256>>, info, exporter_context, 32)
    assert {:error, _} = HPKE.send_export_base(<<>>, info, exporter_context, 32)

    assert {:error, _} =
             HPKE.send_export_base(:binary.copy(<<0>>, 64), info, exporter_context, 32)

    assert {:error, _} =
             HPKE.receive_export_base(
               <<0x05, 0::512>>,
               recipient_priv,
               info,
               exporter_context,
               32
             )

    assert {:error, _} =
             HPKE.receive_export_base(
               <<0x02, @p::256>>,
               recipient_priv,
               info,
               exporter_context,
               32
             )

    assert {:error, _} =
             HPKE.receive_export_base(
               :binary.copy(<<0>>, 64),
               recipient_priv,
               info,
               exporter_context,
               32
             )
  end

  defp assert_mismatch_or_error(result, secret) do
    case result do
      {:ok, ^secret} ->
        flunk("expected a different secret or an error, got the original secret")

      {:ok, other_secret} ->
        refute other_secret == secret

      {:error, _reason} ->
        :ok
    end
  end
end
