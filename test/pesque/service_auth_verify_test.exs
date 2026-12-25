defmodule Pesque.ServiceAuthVerifyTest do
  use Pesque.DataCase, async: false

  alias Pesque.Accounts.User
  alias Pesque.Base58
  alias Pesque.Keys
  alias Pesque.Repo
  alias Pesque.Secp256k1
  alias Pesque.ServiceAuth

  @did "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
  @hosted_did "did:web:hosted.example.com"
  @audience "did:web:pds.example.com"
  @lxm "com.atproto.server.createAccount"

  # The injected directory answers the account's document, and tells the test
  # process when it is asked, so a token refused before resolution is
  # observable as an absent message.
  defmodule Directory do
    def resolve(did) do
      case :persistent_term.get(:service_auth_test_pid, nil) do
        nil -> :ok
        pid -> send(pid, {:resolved, did})
      end

      :persistent_term.get(:service_auth_test_result, {:error, :not_found})
    end
  end

  setup do
    {pub, priv} = Secp256k1.generate_keypair()

    :persistent_term.put(:service_auth_test_pid, self())
    :persistent_term.put(:service_auth_test_result, {:ok, document(pub)})
    Application.put_env(:pesque, :did_resolver_directory, Directory)

    on_exit(fn ->
      :persistent_term.erase(:service_auth_test_pid)
      :persistent_term.erase(:service_auth_test_result)
      Application.delete_env(:pesque, :did_resolver_directory)
    end)

    %{priv: priv, pub: pub}
  end

  test "a correctly signed token verifies and answers the issuer", %{priv: priv} do
    assert ServiceAuth.verify(token(priv, claims()), @audience, @lxm) == {:ok, @did}
    assert_received {:resolved, @did}
  end

  test "a token signed by the wrong key fails", %{priv: _priv} do
    {_other_pub, other_priv} = Secp256k1.generate_keypair()

    assert ServiceAuth.verify(token(other_priv, claims()), @audience, @lxm) ==
             {:error, :invalid_signature}
  end

  test "a token for another audience fails", %{priv: priv} do
    other = claims(%{"aud" => "did:web:other.example.com"})

    assert ServiceAuth.verify(token(priv, other), @audience, @lxm) == {:error, :aud_mismatch}
  end

  test "a token for another method fails", %{priv: priv} do
    other = claims(%{"lxm" => "com.atproto.sync.getRepo"})

    assert ServiceAuth.verify(token(priv, other), @audience, @lxm) == {:error, :lxm_mismatch}
  end

  test "a token without lxm fails", %{priv: priv} do
    without = Map.delete(claims(), "lxm")

    assert ServiceAuth.verify(token(priv, without), @audience, @lxm) == {:error, :lxm_mismatch}
  end

  test "an expired token fails", %{priv: priv} do
    expired = claims(%{"exp" => System.system_time(:second) - 1})

    assert ServiceAuth.verify(token(priv, expired), @audience, @lxm) == {:error, :expired}
  end

  test "a token with alg none fails before any resolution", %{priv: priv} do
    header = %{"typ" => "JWT", "alg" => "none"}

    assert ServiceAuth.verify(token(priv, claims(), header), @audience, @lxm) ==
             {:error, :unsupported_alg}

    refute_received {:resolved, _}
  end

  test "an ES256 token is refused", %{priv: priv} do
    header = %{"typ" => "JWT", "alg" => "ES256"}

    assert ServiceAuth.verify(token(priv, claims(), header), @audience, @lxm) ==
             {:error, :unsupported_alg}
  end

  test "a token whose typ is not JWT is refused", %{priv: priv} do
    header = %{"typ" => "at+jwt", "alg" => "ES256K"}

    assert ServiceAuth.verify(token(priv, claims(), header), @audience, @lxm) ==
             {:error, :invalid_typ}
  end

  test "a malformed token fails before any resolution" do
    assert ServiceAuth.verify("not-a-jwt", @audience, @lxm) == {:error, :malformed_jwt}
    assert ServiceAuth.verify("a.b.c.d", @audience, @lxm) == {:error, :malformed_jwt}
    refute_received {:resolved, _}
  end

  test "a token whose issuer does not resolve is an error, not a raise", %{priv: priv} do
    :persistent_term.put(:service_auth_test_result, {:error, :not_found})

    assert ServiceAuth.verify(token(priv, claims()), @audience, @lxm) == {:error, :not_found}
  end

  test "a legacy uncompressed verification method verifies", %{priv: priv} do
    {uncompressed, ^priv} = :crypto.generate_key(:ecdh, :secp256k1, priv)
    :persistent_term.put(:service_auth_test_result, {:ok, legacy_document(uncompressed)})

    assert ServiceAuth.verify(token(priv, claims()), @audience, @lxm) == {:ok, @did}
  end

  test "a did:key verification method verifies", %{priv: priv, pub: pub} do
    :persistent_term.put(:service_auth_test_result, {:ok, did_key_document(pub)})

    assert ServiceAuth.verify(token(priv, claims()), @audience, @lxm) == {:ok, @did}
  end

  test "a token without a jti fails before any resolution", %{priv: priv} do
    without = Map.delete(claims(), "jti")

    assert ServiceAuth.verify(token(priv, without), @audience, @lxm) == {:error, :missing_jti}
    refute_received {:resolved, _}
  end

  test "a token with an empty or oversized jti fails before any resolution", %{priv: priv} do
    for bad_jti <- ["", String.duplicate("a", 257)] do
      assert ServiceAuth.verify(
               token(priv, claims(%{"jti" => bad_jti})),
               @audience,
               @lxm
             ) == {:error, :invalid_jti}
    end

    refute_received {:resolved, _}
  end

  test "a token whose expiration is beyond the maximum lifetime fails before any resolution",
       %{priv: priv} do
    too_long = claims(%{"exp" => System.system_time(:second) + 7_200})

    assert ServiceAuth.verify(token(priv, too_long), @audience, @lxm) ==
             {:error, :bad_expiration}

    refute_received {:resolved, _}
  end

  test "replaying the exact same service auth token is refused", %{priv: priv} do
    replay = token(priv, claims())

    assert ServiceAuth.verify(replay, @audience, @lxm) == {:ok, @did}
    assert ServiceAuth.verify(replay, @audience, @lxm) == {:error, :replayed_jti}
  end

  test "an invalid signature does not poison the replay cache", %{priv: priv} do
    jti = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    {_other_pub, other_priv} = Secp256k1.generate_keypair()

    assert ServiceAuth.verify(
             token(other_priv, claims(%{"jti" => jti})),
             @audience,
             @lxm
           ) == {:error, :invalid_signature}

    assert ServiceAuth.verify(token(priv, claims(%{"jti" => jti})), @audience, @lxm) ==
             {:ok, @did}
  end

  describe "verify_hosted/3" do
    test "a hosted account's token verifies without resolving its DID" do
      {_user, key} = hosted_account()

      assert ServiceAuth.verify_hosted(
               token(key.priv, hosted_claims()),
               @audience,
               @lxm
             ) == {:ok, @hosted_did}

      refute_received {:resolved, _}
    end

    test "an issuer this server does not host is rejected before any resolution", %{priv: priv} do
      assert ServiceAuth.verify_hosted(token(priv, claims()), @audience, @lxm) ==
               {:error, :unknown_issuer}

      refute_received {:resolved, _}
    end

    test "a hosted account's token signed by another key fails" do
      {_user, _key} = hosted_account()
      {_other_pub, other_priv} = Secp256k1.generate_keypair()

      assert ServiceAuth.verify_hosted(
               token(other_priv, hosted_claims()),
               @audience,
               @lxm
             ) == {:error, :invalid_signature}
    end

    test "a hosted account's token for another audience fails" do
      {_user, key} = hosted_account()

      other = hosted_claims(%{"aud" => "did:web:other.example.com"})

      assert ServiceAuth.verify_hosted(token(key.priv, other), @audience, @lxm) ==
               {:error, :aud_mismatch}
    end

    test "a hosted account's token for another method fails" do
      {_user, key} = hosted_account()

      other = hosted_claims(%{"lxm" => "com.atproto.sync.getRepo"})

      assert ServiceAuth.verify_hosted(token(key.priv, other), @audience, @lxm) ==
               {:error, :lxm_mismatch}
    end

    test "an expired hosted account token fails" do
      {_user, key} = hosted_account()
      expired = hosted_claims(%{"exp" => System.system_time(:second) - 1})

      assert ServiceAuth.verify_hosted(token(key.priv, expired), @audience, @lxm) ==
               {:error, :expired}
    end

    test "a hosted account token with a future nbf fails" do
      {_user, key} = hosted_account()
      future = hosted_claims(%{"nbf" => System.system_time(:second) + 3_600})

      assert ServiceAuth.verify_hosted(token(key.priv, future), @audience, @lxm) ==
               {:error, :not_yet_valid}
    end

    test "replaying a hosted account token is refused" do
      {_user, key} = hosted_account()
      replay = token(key.priv, hosted_claims())

      assert ServiceAuth.verify_hosted(replay, @audience, @lxm) == {:ok, @hosted_did}
      assert ServiceAuth.verify_hosted(replay, @audience, @lxm) == {:error, :replayed_jti}
    end

    test "a hosted account with no signing key is refused" do
      insert_hosted_user()
      {_pub, priv} = Secp256k1.generate_keypair()

      assert ServiceAuth.verify_hosted(
               token(priv, hosted_claims()),
               @audience,
               @lxm
             ) == {:error, :key_unavailable}
    end
  end

  defp token(priv, claims, header \\ %{"typ" => "JWT", "alg" => "ES256K"}) do
    input = encode(JSON.encode!(header)) <> "." <> encode(JSON.encode!(claims))
    input <> "." <> encode(Secp256k1.sign(priv, input))
  end

  defp encode(bin), do: Base.url_encode64(bin, padding: false)

  defp claims(overrides \\ %{}) do
    Enum.into(overrides, %{
      "iss" => @did,
      "aud" => @audience,
      "lxm" => @lxm,
      "jti" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
      "iat" => System.system_time(:second),
      "exp" => System.system_time(:second) + 60
    })
  end

  defp hosted_claims(overrides \\ %{}) do
    claims(Map.put(overrides, "iss", @hosted_did))
  end

  defp hosted_account do
    {:ok, key} = Keys.create_exclusive(@hosted_did)
    {insert_hosted_user(key.pub_multibase), key}
  end

  defp insert_hosted_user(pub_multibase \\ "zHosted") do
    Repo.insert!(
      User.changeset(%{
        did: @hosted_did,
        handle: "hosted.localhost",
        email: "hosted@localhost",
        password_hash: "not-a-real-hash",
        pubkey_multibase: pub_multibase
      })
    )
  end

  defp document(pub) do
    %{
      "id" => @did,
      "verificationMethod" => [
        %{
          "id" => @did <> "#atproto",
          "type" => "Multikey",
          "controller" => @did,
          "publicKeyMultibase" => Secp256k1.public_key_multibase(pub)
        }
      ]
    }
  end

  defp legacy_document(uncompressed_pub) do
    %{
      "id" => @did,
      "verificationMethod" => [
        %{
          "id" => @did <> "#atproto",
          "type" => "EcdsaSecp256k1VerificationKey2019",
          "controller" => @did,
          "publicKeyMultibase" => "z" <> Base58.encode(uncompressed_pub)
        }
      ]
    }
  end

  defp did_key_document(pub) do
    %{
      "id" => @did,
      "verificationMethod" => [
        %{
          "id" => @did <> "#atproto",
          "type" => "Multikey",
          "controller" => @did,
          "publicKeyMultibase" => "did:key:" <> Secp256k1.public_key_multibase(pub)
        }
      ]
    }
  end
end
