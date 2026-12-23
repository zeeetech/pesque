defmodule Pesque.Space.MacTest do
  use ExUnit.Case, async: true

  alias Pesque.Crypto.HttpSig
  alias Pesque.Crypto.P256
  alias Pesque.Space.Mac

  @space_uri "at:space/did:plc:alice123/com.atproto.personalspace/space1"
  @record_uri "at:space/did:plc:alice123/com.atproto.personalspace/space1/did:plc:author123/app.bsky.feed.post/post1"

  setup do
    {pub, priv} = P256.generate_keypair()
    {:ok, uncompressed} = P256.decompress(pub)

    %{
      pub: pub,
      priv: priv,
      uncompressed: uncompressed,
      did_key: P256.did_key(pub),
      now: System.system_time(:second)
    }
  end

  describe "HPKE export MAC key derivation" do
    test "derive_sender_key/2 and derive_receiver_key/2 agree for every recipient encoding",
         ctx do
      for recipient <- [ctx.pub, ctx.uncompressed, ctx.did_key] do
        assert {:ok, sender} = Mac.derive_sender_key(recipient)
        assert byte_size(sender.mac_key) == 32
        assert byte_size(sender.enc) == 65
        assert byte_size(sender.enc_compressed) == 33
        assert sender.enc_did_key == P256.did_key(sender.enc_compressed)

        mac_key = sender.mac_key

        assert {:ok, ^mac_key} = Mac.derive_receiver_key(sender.enc, ctx.priv)
        assert {:ok, ^mac_key} = Mac.derive_receiver_key(sender.enc_compressed, ctx.priv)
        assert {:ok, ^mac_key} = Mac.derive_receiver_key(sender.enc_did_key, ctx.priv)
      end
    end

    test "a different private key derives a different MAC key", ctx do
      {_other_pub, other_priv} = P256.generate_keypair()
      assert {:ok, sender} = Mac.derive_sender_key(ctx.did_key)

      assert {:ok, other_key} = Mac.derive_receiver_key(sender.enc, other_priv)
      refute other_key == sender.mac_key
    end

    test "invalid recipients and encapsulated keys are rejected", ctx do
      assert Mac.derive_sender_key("not-a-key") == {:error, :invalid_space_mac}
      assert Mac.derive_receiver_key(<<1, 2, 3>>, ctx.priv) == {:error, :invalid_space_mac}
      assert Mac.derive_receiver_key(ctx.pub, <<1, 2, 3>>) == {:error, :invalid_space_mac}
    end
  end

  describe "envelope HMAC" do
    test "sign_envelope/2 and verify_envelope/3 round-trip and reject tampering" do
      key = :crypto.strong_rand_bytes(32)
      envelope = %{"space" => @space_uri, "rev" => "3kaaa", "cid" => "bafyexample"}

      mac = Mac.sign_envelope(envelope, key)
      assert byte_size(mac) == 32
      assert Mac.verify_envelope(envelope, key, mac) == :ok

      tampered = Map.put(envelope, "rev", "3kbbb")
      assert Mac.verify_envelope(tampered, key, mac) == {:error, :invalid_space_mac}

      other_key = :crypto.strong_rand_bytes(32)
      assert Mac.verify_envelope(envelope, other_key, mac) == {:error, :invalid_space_mac}
      assert Mac.verify_envelope(envelope, key, <<0::256>>) == {:error, :invalid_space_mac}
    end
  end

  describe "parse_accept_signature/1" do
    test "extracts the label, keyid, components, and params", ctx do
      header =
        HttpSig.format_accept_signature(
          "mac",
          [{"atproto-space-commit", [{"sf", true}]}],
          keyid: ctx.did_key,
          alg: "hmac-sha256"
        )

      assert {:ok, parsed} = Mac.parse_accept_signature(header)
      assert parsed.label == "mac"
      assert parsed.keyid == ctx.did_key
      assert parsed.components == [{"atproto-space-commit", [{"sf", true}]}]
      assert parsed.params == %{"keyid" => ctx.did_key, "alg" => "hmac-sha256"}
    end

    test "rejects invalid headers" do
      assert Mac.parse_accept_signature("") == {:error, :invalid_space_mac}
      assert Mac.parse_accept_signature("not-a-valid-header") == {:error, :invalid_space_mac}
      assert Mac.parse_accept_signature("sig1=1") == {:error, :invalid_space_mac}
      assert Mac.parse_accept_signature(%{}) == {:error, :invalid_space_mac}
    end
  end

  describe "commit response MAC headers" do
    test "sign_commit_headers/3 round-trips through {:kem_priv, priv} and includes space-rev",
         ctx do
      fields = commit_fields()

      assert {:ok, headers} =
               Mac.sign_commit_headers(fields, %{label: "sig1", keyid: ctx.did_key}, now: ctx.now)

      assert is_binary(headers["atproto-space-commit"])
      assert headers["vary"] == "Accept-Signature"
      assert String.starts_with?(headers["signature-input"], "sig1=")
      assert String.starts_with?(headers["signature"], "sig1=:")
      assert headers["atproto-space-commit"] =~ ~s(space="at:space/)
      assert headers["atproto-space-commit"] =~ ~s(space-rev="3space")

      assert {:ok, parsed} =
               Mac.verify_commit_headers(headers, {:kem_priv, ctx.priv}, now: ctx.now)

      assert parsed["space"] == fields.space
      assert parsed["repo"] == fields.repo
      assert parsed["rev"] == fields.rev
      assert parsed["cid"] == fields.cid
      assert parsed["space-rev"] == fields.space_rev
    end

    test "sign_commit_headers/3 accepts a pre-derived {:mac_key, key} and enc_did_key", ctx do
      fields = commit_fields()

      assert {:ok, sender} = Mac.derive_sender_key(ctx.did_key)

      assert {:ok, headers} =
               Mac.sign_commit_headers(fields, ctx.did_key,
                 mac_key: sender.mac_key,
                 enc_did_key: sender.enc_did_key,
                 now: ctx.now
               )

      assert headers["signature-input"] =~ ~s(keyid="#{sender.enc_did_key}")

      assert {:ok, parsed} =
               Mac.verify_commit_headers(headers, {:mac_key, sender.mac_key}, now: ctx.now)

      assert parsed["cid"] == fields.cid

      assert {:ok, _parsed} =
               Mac.verify_commit_headers(headers, {:kem_priv, ctx.priv}, now: ctx.now)
    end

    test "verify_commit_headers/3 rejects tampering and handles an absent space-rev", ctx do
      fields = Map.delete(commit_fields(), :space_rev)

      assert {:ok, headers} = Mac.sign_commit_headers(fields, ctx.did_key, now: ctx.now)
      refute headers["atproto-space-commit"] =~ "space-rev"

      assert {:ok, parsed} =
               Mac.verify_commit_headers(headers, {:kem_priv, ctx.priv}, now: ctx.now)

      refute Map.has_key?(parsed, "space-rev")

      tampered =
        Map.update!(
          headers,
          "atproto-space-commit",
          &String.replace(&1, "bafycommit", "bafyother")
        )

      assert Mac.verify_commit_headers(tampered, {:kem_priv, ctx.priv}, now: ctx.now) ==
               {:error, :invalid_space_mac}
    end
  end

  describe "record response MAC headers" do
    test "sign_record_headers/3 round-trips and rejects tampering", ctx do
      fields = %{uri: @record_uri, cid: "bafyrecord", rev: "3krecord"}

      assert {:ok, headers} = Mac.sign_record_headers(fields, ctx.did_key, now: ctx.now)

      assert is_binary(headers["atproto-space-record"])
      assert headers["vary"] == "Accept-Signature"
      assert String.starts_with?(headers["signature-input"], "mac=")
      assert String.starts_with?(headers["signature"], "mac=:")
      assert headers["atproto-space-record"] =~ ~s(uri="at:space/)

      assert {:ok, parsed} =
               Mac.verify_record_headers(headers, {:kem_priv, ctx.priv}, now: ctx.now)

      assert parsed["uri"] == fields.uri
      assert parsed["cid"] == fields.cid
      assert parsed["rev"] == fields.rev

      tampered =
        Map.update!(
          headers,
          "atproto-space-record",
          &String.replace(&1, "bafyrecord", "bafyother")
        )

      assert Mac.verify_record_headers(tampered, {:kem_priv, ctx.priv}, now: ctx.now) ==
               {:error, :invalid_space_mac}
    end

    test "an absent optional rev is omitted from the signed record headers", ctx do
      fields = %{uri: @record_uri, cid: "bafyrecord"}

      assert {:ok, headers} = Mac.sign_record_headers(fields, ctx.did_key, now: ctx.now)
      refute headers["atproto-space-record"] =~ "rev"

      assert {:ok, parsed} =
               Mac.verify_record_headers(headers, {:kem_priv, ctx.priv}, now: ctx.now)

      refute Map.has_key?(parsed, "rev")
    end
  end

  defp commit_fields do
    %{
      space: @space_uri,
      repo: "did:plc:repo123",
      rev: "3kcommit",
      cid: "bafycommit",
      space_rev: "3space"
    }
  end
end
