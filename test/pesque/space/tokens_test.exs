defmodule Pesque.Space.TokensTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias Pesque.Crypto.P256
  alias Pesque.Space.Tokens

  @owner_did "did:plc:alice123"
  @space_uri "at:space/did:plc:alice123/com.atproto.personalspace/space1"
  @aud "did:plc:pds456#atproto_pds"
  @now 1_700_000_000

  setup do
    {pub, priv} = P256.generate_keypair()

    %{
      pub: pub,
      priv: priv,
      now: @now,
      key_resolver: fn _did -> {:ok, {:es256, pub}} end
    }
  end

  describe "atproto-space-delegation+jwt" do
    test "issue_delegation/4 and verify_delegation/3 round-trip", ctx do
      jti = unique_jti("delegation")

      assert {:ok, token} =
               Tokens.issue_delegation(@owner_did, @space_uri, @aud,
                 key: {:es256, ctx.priv},
                 now: ctx.now,
                 ttl: 60,
                 jti: jti,
                 role: "syncer",
                 scope: "sync"
               )

      assert {:ok, claims} =
               Tokens.verify_delegation(token, @aud,
                 now: ctx.now,
                 key_resolver: ctx.key_resolver
               )

      assert claims.iss == @owner_did
      assert claims.sub == @space_uri
      assert claims.aud == @aud
      assert claims.jti == jti
      assert claims.exp == ctx.now + 60
      assert claims.role == "syncer"
      assert claims.scope == "sync"
      assert claims.space_ref.space_did == @owner_did
    end

    test "verify_delegation/3 rejects the wrong audience", ctx do
      assert {:ok, token} = issue_delegation(ctx)

      assert Tokens.verify_delegation(token, "did:plc:other#atproto_pds",
               now: ctx.now,
               key_resolver: ctx.key_resolver
             ) == {:error, :bad_jwt_audience}
    end

    test "verify_delegation/3 rejects an issuer that does not match the space DID", ctx do
      assert {:ok, token} = issue_delegation(ctx)

      tampered =
        resign(token, & &1, fn claims -> Map.put(claims, "iss", "did:plc:mallory") end, ctx.priv)

      assert Tokens.verify_delegation(tampered, @aud,
               now: ctx.now,
               key_resolver: ctx.key_resolver
             ) == {:error, :bad_jwt_iss}
    end

    test "verify_delegation/3 rejects an expired token", ctx do
      assert {:ok, token} = issue_delegation(ctx, ttl: 1)

      assert Tokens.verify_delegation(token, @aud,
               now: ctx.now + 10,
               key_resolver: ctx.key_resolver
             ) == {:error, :invalid_delegation_token}
    end

    test "verify_delegation/3 rejects a replayed jti", ctx do
      assert {:ok, token} = issue_delegation(ctx)

      assert {:ok, _claims} =
               Tokens.verify_delegation(token, @aud, now: ctx.now, key_resolver: ctx.key_resolver)

      assert Tokens.verify_delegation(token, @aud,
               now: ctx.now,
               key_resolver: ctx.key_resolver
             ) == {:error, :jwt_replayed}
    end

    test "verify_delegation/3 rejects a token with the wrong typ", ctx do
      assert {:ok, token} = issue_delegation(ctx)

      tampered = resign(token, fn header -> Map.put(header, "typ", "JWT") end, & &1, ctx.priv)

      assert Tokens.verify_delegation(tampered, @aud,
               now: ctx.now,
               key_resolver: ctx.key_resolver
             ) == {:error, :invalid_delegation_token}
    end

    test "issue_delegation/4 rejects a space owned by a different DID", ctx do
      other_space = "at:space/did:plc:bob456/com.atproto.personalspace/space1"

      assert Tokens.issue_delegation(@owner_did, other_space, @aud,
               key: {:es256, ctx.priv},
               now: ctx.now
             ) == {:error, :bad_jwt_iss}
    end
  end

  describe "atproto-space-credential+jwt" do
    test "issue_credential/3 and verify_credential/2 round-trip cnf, peer, and hpke_enc", ctx do
      {cnf_pub, _cnf_priv} = P256.generate_keypair()
      cnf_kid = P256.did_key(cnf_pub)
      hpke_enc = :crypto.strong_rand_bytes(65)
      jti = unique_jti("credential")

      assert {:ok, %{token: token, jti: ^jti, exp: exp}} =
               Tokens.issue_credential(@owner_did, @space_uri,
                 key: {:es256, ctx.priv},
                 cnf_kid: cnf_kid,
                 aud: @aud,
                 peer_did: "did:plc:peer789",
                 hpke_enc: hpke_enc,
                 now: ctx.now,
                 ttl: 120,
                 jti: jti
               )

      assert exp == ctx.now + 120

      assert {:ok, claims} =
               Tokens.verify_credential(token,
                 expected_aud: @aud,
                 now: ctx.now,
                 key_resolver: ctx.key_resolver
               )

      assert claims.iss == @owner_did
      assert claims.sub == @space_uri
      assert claims.jti == jti
      assert claims.cnf_kid == cnf_kid
      assert claims.cnf_pub == cnf_pub
      assert claims.peer_did == "did:plc:peer789"
      assert claims.hpke_enc == hpke_enc
    end

    test "verify_credential/2 rejects the wrong expected audience", ctx do
      assert {:ok, %{token: token}} = issue_credential(ctx)

      assert Tokens.verify_credential(token,
               expected_aud: "did:plc:other#atproto_pds",
               now: ctx.now,
               key_resolver: ctx.key_resolver
             ) == {:error, :bad_jwt_audience}
    end

    test "verify_credential/2 invokes the revocation callback", ctx do
      assert {:ok, %{token: token, jti: jti}} = issue_credential(ctx)

      assert Tokens.verify_credential(token,
               now: ctx.now,
               revoked?: fn revoked -> revoked == jti end,
               key_resolver: ctx.key_resolver
             ) == {:error, :credential_revoked}
    end

    test "issue_credential/3 rejects a cnf_kid that is not a P-256 did:key", ctx do
      assert Tokens.issue_credential(@owner_did, @space_uri,
               key: {:es256, ctx.priv},
               cnf_kid: "did:key:not-a-p256-key",
               now: ctx.now
             ) == {:error, :invalid_credential}
    end
  end

  describe "atproto-client-attestation+jwt" do
    test "issue_client_attestation/4 and verify_client_attestation/3 round-trip", ctx do
      client_id = "did:plc:client123"
      jti = unique_jti("attestation")

      assert {:ok, token} =
               Tokens.issue_client_attestation(client_id, @aud, ctx.priv,
                 now: ctx.now,
                 ttl: 60,
                 jti: jti
               )

      assert {:ok, claims} =
               Tokens.verify_client_attestation(token, @aud,
                 now: ctx.now,
                 key_resolver: fn _ -> {:ok, ctx.pub} end
               )

      assert claims.client_id == client_id
      assert claims.aud == @aud
      assert claims.jti == jti
      assert claims.exp == ctx.now + 60
    end

    test "verify_client_attestation/3 rejects the wrong audience", ctx do
      assert {:ok, token} = issue_attestation(ctx)

      assert Tokens.verify_client_attestation(token, "did:plc:other#atproto_pds",
               now: ctx.now,
               key_resolver: fn _ -> {:ok, ctx.pub} end
             ) == {:error, :bad_jwt_audience}
    end

    test "verify_client_attestation/3 rejects a tampered signature", ctx do
      assert {:ok, token} = issue_attestation(ctx)

      [header, payload, signature] = String.split(token, ".")
      <<first, rest::binary>> = Base.url_decode64!(signature, padding: false)
      bad_signature = b64(<<bxor(first, 1), rest::binary>>)
      tampered = Enum.join([header, payload, bad_signature], ".")

      assert Tokens.verify_client_attestation(tampered, @aud,
               now: ctx.now,
               key_resolver: fn _ -> {:ok, ctx.pub} end
             ) == {:error, :invalid_credential}
    end
  end

  defp issue_delegation(ctx, opts \\ []) do
    opts =
      Keyword.merge(
        [
          key: {:es256, ctx.priv},
          now: ctx.now,
          ttl: 60,
          jti: unique_jti("delegation")
        ],
        opts
      )

    Tokens.issue_delegation(@owner_did, @space_uri, @aud, opts)
  end

  defp issue_credential(ctx) do
    {cnf_pub, _cnf_priv} = P256.generate_keypair()

    Tokens.issue_credential(@owner_did, @space_uri,
      key: {:es256, ctx.priv},
      cnf_kid: P256.did_key(cnf_pub),
      aud: @aud,
      now: ctx.now,
      ttl: 120,
      jti: unique_jti("credential")
    )
  end

  defp issue_attestation(ctx) do
    Tokens.issue_client_attestation("did:plc:client123", @aud, ctx.priv,
      now: ctx.now,
      ttl: 60,
      jti: unique_jti("attestation")
    )
  end

  defp resign(token, header_fun, claims_fun, priv) do
    [header64, payload64, _signature64] = String.split(token, ".")

    header = header64 |> decode_segment() |> header_fun.()
    claims = payload64 |> decode_segment() |> claims_fun.()

    input = b64(JSON.encode!(header)) <> "." <> b64(JSON.encode!(claims))
    input <> "." <> b64(P256.sign(priv, input))
  end

  defp decode_segment(segment),
    do: segment |> Base.url_decode64!(padding: false) |> JSON.decode!()

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  defp unique_jti(prefix), do: "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"
end
