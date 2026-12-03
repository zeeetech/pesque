defmodule Pesque.OAuth.ClientAssertionTest do
  use ExUnit.Case, async: false

  alias Pesque.OAuth.ClientAssertion
  alias Pesque.OAuth.Jwt

  @assertion_type "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"

  test "an assertion jti cannot be replayed" do
    client_id = "https://client.example/metadata.json"
    {public_key, private_key} = :crypto.generate_key(:ecdh, :secp256r1)
    jwk = public_key |> Jwt.public_jwk() |> Map.put("kid", "signing-key")
    now = System.system_time(:second)
    jti = "assertion-replay-#{System.unique_integer([:positive])}"

    metadata = %{
      "token_endpoint_auth_method" => "private_key_jwt",
      "token_endpoint_auth_signing_alg" => "ES256",
      "jwks" => %{"keys" => [jwk]}
    }

    assertion =
      Jwt.sign_es256(
        %{
          "iss" => client_id,
          "sub" => client_id,
          "aud" => Pesque.base_url(),
          "jti" => jti,
          "iat" => now,
          "exp" => now + 60
        },
        private_key,
        "signing-key"
      )

    assert {:ok, %{jkt: jkt}} =
             ClientAssertion.verify(client_id, metadata, @assertion_type, assertion)

    assert jkt == Jwt.thumbprint(jwk)

    assert {:error, :invalid_client_assertion} =
             ClientAssertion.verify(client_id, metadata, @assertion_type, assertion)
  end
end
