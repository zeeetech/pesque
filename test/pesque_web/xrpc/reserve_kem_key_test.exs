defmodule PesqueWeb.XRPC.ReserveKemKeyTest do
  use PesqueWeb.ConnCase, async: false

  alias Pesque.Keys

  @reserve_path "/xrpc/com.atproto.server.reserveKemKey"
  @credentials_path "/xrpc/com.atproto.identity.getRecommendedDidCredentials"

  setup do
    user = insert_account("kem")
    on_exit(fn -> _ = Keys.delete_kem(user.did) end)

    %{user: user}
  end

  describe "POST #{@reserve_path}" do
    test "requires authentication" do
      conn = xrpc_post(@reserve_path, %{}, nil)

      assert conn.status == 401
    end

    test "returns the account KEM key and is idempotent", %{user: user} do
      token = token(user)

      assert %{"kemKey" => kem_key} =
               @reserve_path
               |> xrpc_post(%{}, token)
               |> json_response(200)

      assert String.starts_with?(kem_key, "did:key:zDna")

      assert %{"kemKey" => ^kem_key} =
               @reserve_path
               |> xrpc_post(%{}, token)
               |> json_response(200)

      assert {:ok, kem_priv} = Keys.load_kem(user.did)
      assert "did:key:" <> Keys.kem_public_key_multibase(kem_priv) == kem_key
    end

    test "accepts the requesting account DID", %{user: user} do
      token = token(user)

      assert %{"kemKey" => kem_key} =
               @reserve_path
               |> xrpc_post(%{}, token)
               |> json_response(200)

      assert %{"kemKey" => ^kem_key} =
               @reserve_path
               |> xrpc_post(%{"did" => user.did}, token)
               |> json_response(200)

      assert String.starts_with?(kem_key, "did:key:zDna")
      assert {:ok, kem_priv} = Keys.load_kem(user.did)
      assert "did:key:" <> Keys.kem_public_key_multibase(kem_priv) == kem_key
    end

    test "rejects a DID that does not belong to the account", %{user: user} do
      token = token(user)

      assert %{"error" => "InvalidRequest"} =
               @reserve_path
               |> xrpc_post(%{"did" => "did:plc:wrong"}, token)
               |> json_response(400)
    end
  end

  test "getRecommendedDidCredentials includes the reserved KEM key", %{user: user} do
    token = token(user)

    assert %{"kemKey" => kem_key} =
             @reserve_path
             |> xrpc_post(%{}, token)
             |> json_response(200)

    assert %{"verificationMethods" => %{"atproto_kem" => ^kem_key}} =
             @credentials_path
             |> xrpc_get(token)
             |> json_response(200)
  end
end
