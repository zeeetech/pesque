defmodule PesqueWeb.ServiceAuthUploadBlobTest do
  @moduledoc """
  uploadBlob is the one route that accepts a user service auth JWT as well as
  an ordinary access token. These tests sign real ES256K tokens with the
  account's stored key and drive the endpoint, so the selection, verification
  and storage are exercised together.
  """

  use PesqueWeb.ConnCase, async: false

  alias Pesque.Blob
  alias Pesque.CID
  alias Pesque.Identity
  alias Pesque.Keys
  alias Pesque.Secp256k1

  @upload "/xrpc/com.atproto.repo.uploadBlob"
  @lxm "com.atproto.repo.uploadBlob"

  setup do
    alice = insert_repo_account("alice")
    {:ok, priv} = Keys.load(alice.did)

    %{alice: alice, priv: priv, token: token(alice)}
  end

  test "a Bearer service token uploads a blob under the issuer did", ctx do
    body = "video bytes"
    token = service_token(ctx.priv, ctx.alice.did)

    conn = upload(token, body, "video/mp4")

    assert conn.status == 200

    assert %{
             "mimeType" => "video/mp4",
             "size" => 11,
             "ref" => %{"$link" => cid}
           } = blob(conn)

    assert conn.assigns.did == ctx.alice.did
    assert conn.assigns.current_user.did == ctx.alice.did
    assert conn.assigns.grants == []
    assert conn.assigns.auth_kind == :service_auth
    assert conn.assigns.client_id == nil

    assert {:ok, ^body, "video/mp4"} = Blob.fetch(ctx.alice.did, CID.parse(cid))
  end

  test "the same service token is refused on an unrelated route", ctx do
    token = service_token(ctx.priv, ctx.alice.did)

    conn = request(:get, "/xrpc/com.atproto.repo.listMissingBlobs", "Bearer ", token)

    assert_rejected(conn)
  end

  test "a DPoP-scheme service token never enters the service auth path", ctx do
    body = "video over dpop"
    token = service_token(ctx.priv, ctx.alice.did)

    conn = upload(token, body, "video/mp4", "DPoP ")

    assert_rejected(conn)
    refute_stored(ctx.alice.did, body)
  end

  test "a service token without an lxm claim is not selected", ctx do
    body = "no lxm"
    token = service_token(ctx.priv, ctx.alice.did, lxm: nil)

    conn = upload(token, body, "video/mp4")

    assert_rejected(conn)
    refute_stored(ctx.alice.did, body)
  end

  test "a malformed Bearer token fails closed", ctx do
    body = "malformed"

    conn = upload("not-a-jwt", body, "video/mp4")

    assert_rejected(conn)
    refute_stored(ctx.alice.did, body)
  end

  test "a token for another audience is refused and stores nothing", ctx do
    body = "wrong aud"
    token = service_token(ctx.priv, ctx.alice.did, aud: "did:web:elsewhere.example")

    conn = upload(token, body, "video/mp4")

    assert_rejected(conn)
    refute_stored(ctx.alice.did, body)
  end

  test "a token for another method is refused and stores nothing", ctx do
    body = "wrong lxm"
    token = service_token(ctx.priv, ctx.alice.did, lxm: "com.atproto.repo.createRecord")

    conn = upload(token, body, "video/mp4")

    assert_rejected(conn)
    refute_stored(ctx.alice.did, body)
  end

  test "a token signed by another key is refused and stores nothing", ctx do
    body = "wrong signature"
    {_pub, other_priv} = Secp256k1.generate_keypair()
    token = service_token(other_priv, ctx.alice.did)

    conn = upload(token, body, "video/mp4")

    assert_rejected(conn)
    refute_stored(ctx.alice.did, body)
  end

  test "an expired token is refused and stores nothing", ctx do
    body = "expired"
    token = service_token(ctx.priv, ctx.alice.did, exp: System.system_time(:second) - 1)

    conn = upload(token, body, "video/mp4")

    assert_rejected(conn)
    refute_stored(ctx.alice.did, body)
  end

  test "replaying a service token is refused and the replay stores nothing", ctx do
    first = "first upload"
    second = "replayed upload"
    token = service_token(ctx.priv, ctx.alice.did)

    assert upload(token, first, "video/mp4").status == 200

    conn = upload(token, second, "video/mp4")

    assert_rejected(conn)
    refute_stored(ctx.alice.did, second)
  end

  test "an unhosted issuer is refused without resolving its DID", ctx do
    :persistent_term.put(:service_auth_upload_blob_test_resolver_pid, self())
    on_exit(fn -> :persistent_term.erase(:service_auth_upload_blob_test_resolver_pid) end)

    put_env(:did_resolver_directory, PesqueWeb.ServiceAuthUploadBlobTest.Resolver)
    put_env(:did_resolver_fetch, PesqueWeb.ServiceAuthUploadBlobTest.Resolver)

    ghost = "did:plc:" <> String.downcase(Pesque.Base32.encode(:crypto.strong_rand_bytes(15)))
    {_pub, ghost_priv} = Secp256k1.generate_keypair()
    body = "unhosted"

    conn = upload(service_token(ghost_priv, ghost), body, "video/mp4")

    assert_rejected(conn)
    refute_received {:resolved, _}
    refute_stored(ghost, body)
    refute_stored(ctx.alice.did, body)
  end

  test "an ordinary session token still uploads", ctx do
    body = "session bytes"

    conn = upload(ctx.token, body, "image/jpeg")

    assert conn.status == 200
    assert conn.assigns.auth_kind == :session
    assert %{"ref" => %{"$link" => cid}} = blob(conn)
    assert {:ok, ^body, "image/jpeg"} = Blob.fetch(ctx.alice.did, CID.parse(cid))
  end

  defmodule Resolver do
    @moduledoc false

    def resolve(did) do
      notify(did)
      {:error, :not_found}
    end

    def json(uri, _max_bytes) do
      notify(uri)
      {:error, :not_found}
    end

    defp notify(target) do
      case :persistent_term.get(:service_auth_upload_blob_test_resolver_pid, nil) do
        nil -> :ok
        pid -> send(pid, {:resolved, target})
      end
    end
  end

  defp upload(token, body, media_type, scheme \\ "Bearer ") do
    conn =
      build_conn()
      |> put_req_header("authorization", scheme <> token)
      |> put_req_header("content-type", media_type)

    dispatch(conn, Endpoint, :post, @upload, body)
  end

  defp request(method, path, scheme, token) do
    conn =
      build_conn()
      |> put_req_header("authorization", scheme <> token)

    dispatch(conn, Endpoint, method, path)
  end

  defp service_token(priv, iss, opts \\ []) do
    now = System.system_time(:second)

    claims =
      %{
        "iss" => iss,
        "aud" => Keyword.get(opts, :aud, Identity.did()),
        "iat" => Keyword.get(opts, :iat, now),
        "exp" => Keyword.get(opts, :exp, now + 60),
        "jti" => Keyword.get(opts, :jti, unique_jti())
      }
      |> put_unless_nil("lxm", Keyword.get(opts, :lxm, @lxm))

    header = %{"typ" => "JWT", "alg" => "ES256K"}

    input = encode(JSON.encode!(header)) <> "." <> encode(JSON.encode!(claims))
    input <> "." <> encode(Secp256k1.sign(priv, input))
  end

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)

  defp unique_jti, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp encode(bin), do: Base.url_encode64(bin, padding: false)

  defp blob(conn), do: conn.resp_body |> JSON.decode!() |> Map.fetch!("blob")

  defp assert_rejected(conn) do
    assert conn.status == 401
    assert %{"error" => "AuthenticationRequired"} = JSON.decode!(conn.resp_body)

    assert get_resp_header(conn, "www-authenticate") == [
             ~s(DPoP error="invalid_token")
           ]
  end

  defp refute_stored(did, bytes) do
    assert Blob.fetch(did, CID.from_data(bytes, CID.raw())) == {:error, :not_found}
  end

  defp put_env(key, value) do
    previous = Application.get_env(:pesque, key)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:pesque, key),
        else: Application.put_env(:pesque, key, previous)
    end)

    Application.put_env(:pesque, key, value)
    :ok
  end
end
