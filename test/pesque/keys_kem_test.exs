defmodule Pesque.KeysKEMTest do
  use ExUnit.Case, async: false

  alias Pesque.Did
  alias Pesque.Keys

  @kem_suite "https://w3id.org/security/suites/ecdsa-2019/v1"
  @pub_multibase "zQ3shYkUJ2lPvBNGaJmZJXGPFYqQCnEBWcVGY7DKZqFmVKZ"

  describe "KEM key storage" do
    test "ensure_kem/1 creates a P-256 did:key and is idempotent" do
      did = unique_did()
      on_exit(fn -> _ = Keys.delete_kem(did) end)

      assert {:ok, first} = Keys.ensure_kem(did)
      assert first.did_key =~ ~r/^did:key:zDna/
      assert first.pub_multibase =~ ~r/^zDna/
      assert first.did_key == "did:key:" <> first.pub_multibase
      assert Keys.kem_public_key_multibase(first.priv) == first.pub_multibase

      assert {:ok, second} = Keys.ensure_kem(did)
      assert second.pub_multibase == first.pub_multibase
      assert second.did_key == first.did_key

      assert {:ok, priv} = Keys.load_kem(did)
      assert priv == first.priv
      assert Keys.kem_public_key_multibase(priv) == first.pub_multibase
    end

    test "create_kem_exclusive/1 fails with :eexist when the key already exists" do
      did = unique_did()
      on_exit(fn -> _ = Keys.delete_kem(did) end)

      assert {:ok, created} = Keys.create_kem_exclusive(did)
      assert created.did_key =~ ~r/^did:key:zDna/

      assert {:error, :eexist} = Keys.create_kem_exclusive(did)

      assert {:ok, priv} = Keys.load_kem(did)
      assert priv == created.priv
      assert Keys.kem_public_key_multibase(priv) == created.pub_multibase
    end

    test "delete_kem/1 removes the stored key so load_kem/1 returns :enoent" do
      did = unique_did()
      on_exit(fn -> _ = Keys.delete_kem(did) end)

      assert {:ok, _} = Keys.ensure_kem(did)
      assert :ok = Keys.delete_kem(did)
      refute File.exists?(Keys.kem_path(did))
      assert {:error, :enoent} = Keys.load_kem(did)
    end
  end

  describe "DID documents" do
    test "did_document/2 includes #atproto_kem only when a KEM key is provided" do
      did = unique_did()
      kem = ensure_kem!(did)

      with_kem =
        Did.did_document(:multi, %{
          username: nil,
          hostname: "example.com",
          port: 443,
          handle_domain: "example.com",
          pub_multibase: @pub_multibase,
          kem_pub_multibase: kem
        })

      assert_kem_method(with_kem, kem)

      without_kem =
        Did.did_document(:multi, %{
          username: nil,
          hostname: "example.com",
          port: 443,
          handle_domain: "example.com",
          pub_multibase: @pub_multibase
        })

      refute_kem_method(without_kem)
    end

    test "plc_document/1 includes #atproto_kem only when a KEM key is provided" do
      did = unique_did()
      kem = ensure_kem!(did)

      with_kem =
        Did.plc_document(%{
          did: did,
          handle: "alice.example.com",
          pub_multibase: @pub_multibase,
          endpoint: "https://example.com",
          kem_pub_multibase: kem
        })

      assert_kem_method(with_kem, kem)

      without_kem =
        Did.plc_document(%{
          did: did,
          handle: "alice.example.com",
          pub_multibase: @pub_multibase,
          endpoint: "https://example.com"
        })

      refute_kem_method(without_kem)
    end
  end

  defp ensure_kem!(did) do
    on_exit(fn -> _ = Keys.delete_kem(did) end)

    assert {:ok, kem} = Keys.ensure_kem(did)
    kem.pub_multibase
  end

  defp assert_kem_method(document, pub_multibase) do
    method = find_kem_method(document)

    assert method, "expected the DID document to include a #atproto_kem verification method"

    id = field(method, "id")
    assert is_binary(id)
    assert String.ends_with?(id, "#atproto_kem")
    assert field(method, "type") == "Multikey"
    assert field(method, "publicKeyMultibase") == pub_multibase
    assert @kem_suite in document["@context"]
  end

  defp refute_kem_method(document) do
    refute find_kem_method(document),
           "expected the DID document to omit the #atproto_kem verification method"

    refute @kem_suite in document["@context"]
  end

  defp find_kem_method(document) do
    document
    |> all_nodes()
    |> Enum.find(fn node ->
      id = field(node, "id")
      is_binary(id) and String.ends_with?(id, "#atproto_kem")
    end)
  end

  defp all_nodes(node) when is_map(node) do
    [node | Enum.flat_map(Map.values(node), &all_nodes/1)]
  end

  defp all_nodes(node) when is_list(node), do: Enum.flat_map(node, &all_nodes/1)
  defp all_nodes(_node), do: []

  defp field(map, key), do: Map.get(map, key) || Map.get(map, String.to_atom(key))

  defp unique_did do
    suffix =
      15
      |> :crypto.strong_rand_bytes()
      |> Base.encode32(case: :lower, padding: false)

    "did:plc:" <> suffix
  end
end
