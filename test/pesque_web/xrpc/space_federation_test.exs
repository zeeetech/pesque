defmodule PesqueWeb.Xrpc.SpaceFederationTest do
  @moduledoc """
  End-to-end Phase 3 ATProto Spaces federated sync over the XRPC surface.

  These tests drive the real endpoint, the real OAuth/DPoP and
  `Atproto-Space-Credential` plugs, the real HPKE-derived MACs, and the real
  notifier drain. Nothing here reaches into `lib/`: every assertion either
  reads a response or a Store row the response claims to have written.
  """

  use PesqueWeb.ConnCase, async: false

  alias Pesque.{Car, CID, Keys, Tid}
  alias Pesque.Crypto.{HttpSig, P256}
  alias Pesque.Space.{Mac, Notifier, Store, Tokens, Uri}
  alias PesqueWeb.OAuthCase

  @space_type "app.test.space"

  @all_scope "atproto space:app.test.space?action=read&action=create&action=update&action=delete&collection=*&manage=create&manage=update&manage=delete"

  setup do
    authority = insert_repo_account("federation-authority")
    peer = insert_repo_account("federation-peer")

    %{authority: authority, peer: peer}
  end

  describe "body-carried delegation" do
    test "authorizeSpaceSync accepts the delegation token and syncer from the body",
         %{authority: authority, peer: peer} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, member_policy(), %{"skey" => "body-delegation"})
      {delegation, _token} = get_delegation!(token, space, Tokens.space_host_aud(authority.did))

      # `space` selects the space on the wire; the JSON body carries only the
      # body-delegation token and the syncer DID, and no Authorization header
      # is sent at all.
      path = q("/xrpc/com.atproto.space.authorizeSpaceSync", %{"space" => space})
      body = JSON.encode!(%{"delegationToken" => delegation, "syncer" => peer.did})

      conn =
        build_conn(:post, path)
        |> put_req_header("content-type", "application/json")
        |> dispatch(Endpoint, :post, path, body)

      assert conn.status == 200,
             "authorizeSpaceSync failed: #{conn.status} #{conn.resp_body}"

      %{"jti" => jti} = OAuthCase.json(conn)
      {:ok, credential} = Store.get_sync_credential(jti)
      assert credential.peer_did == peer.did
    end
  end

  describe "full two-actor federated sync lifecycle" do
    test "delegates, issues a credential, derives the MAC key, and serves signed sync reads",
         %{authority: authority, peer: peer} do
      stranger = insert_repo_account("federation-stranger")

      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, member_policy(), %{"skey" => "federation"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
          "space" => space,
          "members" => [%{"did" => peer.did, "read" => true, "write" => true}]
        })

      assert conn.status == 200

      {_first_cid, token} = create_record!(token, space, authority.did, "rec-1", "first")
      {_second_cid, token} = create_record!(token, space, authority.did, "rec-2", "second")
      {updated_cid, token} = put_record!(token, space, authority.did, "rec-1", "updated")

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.deleteRecord", %{
          "space" => space,
          "repo" => authority.did,
          "collection" => collection(),
          "rkey" => "rec-2"
        })

      assert conn.status == 200

      ref = space_ref!(space)
      writer = Store.get_writer(ref, authority.did)
      assert is_binary(writer.commit_cid)
      assert is_binary(writer.rev)
      assert is_binary(writer.space_rev)

      # Invariant 4: a stranger learns nothing about whether the space exists.
      stranger_token = oauth_user(stranger, @all_scope)

      {conn, _stranger_token} =
        req(
          stranger_token,
          "GET",
          q("/xrpc/com.atproto.space.getDelegationToken", %{
            "space" => space,
            "aud" => Tokens.space_host_aud(authority.did)
          })
        )

      assert_xrpc_error(conn, 400, "SpaceNotFound")

      {sync, _token} = federate!(token, space, authority, peer)
      credential = credential_material!(sync, peer)
      assert credential.space_rev == Store.get_space_rev(ref)

      assert Enum.any?(Store.due_notifications(), &(&1.endpoint == "confirmRegistration"))
      confirm_via_notifier!(space, peer)

      writers_path = q("/xrpc/com.atproto.space.listWriters", %{"space" => space})

      latest_path =
        q("/xrpc/com.atproto.space.getLatestCommit", %{
          "space" => space,
          "repo" => authority.did
        })

      repo_path =
        q("/xrpc/com.atproto.space.getRepo", %{
          "space" => space,
          "repo" => authority.did
        })

      ops_path =
        q("/xrpc/com.atproto.space.listRepoOps", %{
          "space" => space,
          "repo" => authority.did,
          "limit" => "2"
        })

      record_path =
        q("/xrpc/com.atproto.space.getRecord", %{
          "space" => space,
          "repo" => authority.did,
          "collection" => collection(),
          "rkey" => "rec-1"
        })

      # Both proof-of-possession kinds sign a real credential request: the
      # ES256 key from the credential's cnf, and the HPKE-derived HMAC key.
      for mode <- [:es256, :hmac] do
        conn = cred_get(credential, mode, writers_path)
        assert conn.status == 200, "listWriters #{mode}: #{conn.status} #{conn.resp_body}"

        entry =
          conn
          |> OAuthCase.json()
          |> Map.fetch!("writers")
          |> Enum.find(&(&1["repo"] == authority.did))

        assert entry
        assert entry["commitCid"] == writer.commit_cid
        assert entry["rev"] == writer.rev
        assert entry["spaceRev"] == writer.space_rev

        accept = accept_signature(:commit, credential.kem)
        conn = cred_get(credential, mode, latest_path, [{"accept-signature", accept}])
        assert conn.status == 200, "getLatestCommit #{mode}: #{conn.status} #{conn.resp_body}"

        body = OAuthCase.json(conn)
        assert body["cid"] == writer.commit_cid
        assert body["rev"] == writer.rev
        assert body["spaceRev"] == writer.space_rev
        assert body["repo"] == authority.did

        mac = verify_commit_mac!(conn, credential.kem)
        assert mac["cid"] == writer.commit_cid
        assert mac["repo"] == authority.did
        assert mac["rev"] == writer.rev
        assert mac["space-rev"] == writer.space_rev

        conn = cred_get(credential, mode, repo_path)
        assert conn.status == 200, "getRepo #{mode}: #{conn.status} #{conn.resp_body}"
        assert List.first(get_resp_header(conn, "content-type")) == "application/vnd.ipld.car"

        {roots, blocks} = Car.decode(conn.resp_body)
        assert Enum.map(roots, &CID.to_string/1) == [writer.commit_cid]
        assert Map.has_key?(blocks, CID.parse(writer.commit_cid))
        assert Map.has_key?(blocks, CID.parse(updated_cid))
        assert map_size(blocks) == 2

        conn = cred_get(credential, mode, ops_path)
        assert conn.status == 200, "listRepoOps #{mode}: #{conn.status} #{conn.resp_body}"
        first_page = OAuthCase.json(conn)
        assert length(first_page["ops"]) == 2
        cursor = first_page["cursor"]
        assert is_binary(cursor)

        second_page_path =
          q("/xrpc/com.atproto.space.listRepoOps", %{
            "space" => space,
            "repo" => authority.did,
            "limit" => "2",
            "cursor" => cursor
          })

        conn = cred_get(credential, mode, second_page_path)
        assert conn.status == 200
        ops = first_page["ops"] ++ OAuthCase.json(conn)["ops"]

        assert Enum.map(ops, & &1["action"]) == ["create", "create", "update", "delete"]
        assert Enum.at(ops, 0)["value"]["text"] == "first"
        assert Enum.at(ops, 1)["value"]["text"] == "second"
        assert Enum.at(ops, 2)["value"]["text"] == "updated"
        assert Enum.at(ops, 3)["value"] == nil

        accept = accept_signature(:record, credential.kem)
        conn = cred_get(credential, mode, record_path, [{"accept-signature", accept}])
        assert conn.status == 200, "getRecord #{mode}: #{conn.status} #{conn.resp_body}"

        body = OAuthCase.json(conn)
        assert body["cid"] == updated_cid
        assert body["value"]["text"] == "updated"

        mac = verify_record_mac!(conn, credential.kem)
        assert mac["cid"] == body["cid"]
        assert mac["uri"] == body["uri"]
      end

      # A credential without RFC 9421 proof headers is refused, and the
      # challenge names the credential scheme.
      conn = missing_signature_get(credential, writers_path)
      assert_xrpc_error(conn, 401, "InvalidToken")
      assert_credential_challenge(conn)

      # A signature over the request made with the wrong key is refused too.
      conn = bad_signature_get(credential, writers_path)
      assert_xrpc_error(conn, 401, "InvalidToken")
      assert_credential_challenge(conn)

      # The credential is scoped to one space; naming another is an audience
      # mismatch, not a silent read of the wrong space.
      wrong_space = Uri.format_space(authority.did, @space_type, "other-skey")

      conn =
        cred_get(
          credential,
          :es256,
          q("/xrpc/com.atproto.space.listWriters", %{"space" => wrong_space})
        )

      assert_xrpc_error(conn, 401, "BadSpaceAudience")
    end
  end

  describe "notifyRepoUpdate and notifySpaceUpdate" do
    test "a newer writer head advances the space revision and notifies confirmed syncers",
         %{authority: authority, peer: peer} do
      reader = insert_repo_account("federation-reader")

      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, member_policy(), %{"skey" => "notify"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
          "space" => space,
          "members" => [
            %{"did" => peer.did, "read" => true, "write" => true},
            %{"did" => reader.did, "read" => true, "write" => false}
          ]
        })

      assert conn.status == 200

      {_cid, token} = create_record!(token, space, authority.did, "notify-rec", "hello")
      {sync, token} = federate!(token, space, authority, peer)
      credential_material!(sync, peer)
      confirm_via_notifier!(space, peer)

      ref = space_ref!(space)
      writer = Store.get_writer(ref, authority.did)
      new_rev = Tid.next_str(writer.rev)
      assert new_rev > writer.rev

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.notifyRepoUpdate", %{
          "space" => space,
          "repo" => authority.did,
          "rev" => new_rev,
          "commitCid" => writer.commit_cid
        })

      assert conn.status == 200
      body = OAuthCase.json(conn)
      assert body["updated"] == true

      new_space_rev = body["spaceRev"]
      assert is_binary(new_space_rev)
      refute new_space_rev == writer.space_rev
      assert Store.get_space_rev(ref) == new_space_rev

      updated_writer = Store.get_writer(ref, authority.did)
      assert updated_writer.rev == new_rev
      assert updated_writer.space_rev == new_space_rev

      notification =
        Store.due_notifications()
        |> Enum.find(&(&1.endpoint == "notifySpaceUpdate"))

      assert notification
      assert notification.target_pds == local_endpoint()
      assert notification.payload["repo"] == authority.did
      assert notification.payload["rev"] == new_rev
      assert notification.payload["spaceRev"] == new_space_rev

      # The acknowledged space revision lands on the confirmed registration.
      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.notifySpaceUpdate", %{
          "space" => space,
          "spaceRev" => new_space_rev,
          "syncer" => peer.did
        })

      assert conn.status == 200
      assert OAuthCase.json(conn)["acknowledged"] == true

      {:ok, registration} = Store.get_registration(ref, peer.did)
      assert registration.last_space_rev == new_space_rev

      # A revision far enough ahead of the clock is refused before it can
      # overwrite the writer's known head.
      future_rev =
        Tid.encode(Bitwise.bsl(System.system_time(:microsecond) + 400_000_000, 10))

      {conn, _token} =
        req(token, "POST", "/xrpc/com.atproto.space.notifyRepoUpdate", %{
          "space" => space,
          "repo" => authority.did,
          "rev" => future_rev,
          "commitCid" => writer.commit_cid
        })

      assert_xrpc_error(conn, 400, "FutureRev")

      # A member without write permission cannot report a repo head.
      reader_token = oauth_user(reader, space_read_scope(authority.did))

      {conn, _reader_token} =
        req(reader_token, "POST", "/xrpc/com.atproto.space.notifyRepoUpdate", %{
          "space" => space,
          "repo" => reader.did,
          "rev" => Tid.next_str(),
          "commitCid" => writer.commit_cid
        })

      assert_xrpc_error(conn, 400, "NotAuthorized")
    end
  end

  describe "credential revocation" do
    test "notifyCredentialsRevoked by jti refuses subsequent credential reads",
         %{authority: authority, peer: peer} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, member_policy(), %{"skey" => "revoke-jti"})
      token = add_member!(token, space, peer)
      {_cid, token} = create_record!(token, space, authority.did, "revoke-rec", "hello")
      {sync, token} = federate!(token, space, authority, peer)
      confirm_via_notifier!(space, peer)
      credential = credential_material!(sync, peer)

      writers_path = q("/xrpc/com.atproto.space.listWriters", %{"space" => space})

      repo_path =
        q("/xrpc/com.atproto.space.getRepo", %{"space" => space, "repo" => authority.did})

      conn = cred_get(credential, :es256, writers_path)
      assert conn.status == 200

      {conn, _token} =
        req(token, "POST", "/xrpc/com.atproto.space.notifyCredentialsRevoked", %{
          "space" => space,
          "jti" => credential.jti
        })

      assert conn.status == 200
      assert OAuthCase.json(conn)["revoked"] == 1

      conn = cred_get(credential, :es256, writers_path)
      assert_xrpc_error(conn, 401, "CredentialRevoked")
      assert_credential_challenge(conn)

      conn = cred_get(credential, :hmac, repo_path)
      assert_xrpc_error(conn, 401, "CredentialRevoked")
    end

    test "removing a member revokes their credentials and notifies a confirmed registration",
         %{authority: authority, peer: peer} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, member_policy(), %{"skey" => "remove-member"})
      token = add_member!(token, space, peer)
      {_cid, token} = create_record!(token, space, authority.did, "remove-rec", "hello")
      {sync, token} = federate!(token, space, authority, peer)
      confirm_via_notifier!(space, peer)
      credential = credential_material!(sync, peer)

      {conn, _token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.removeMembers", %{
          "space" => space,
          "dids" => [peer.did]
        })

      assert conn.status == 200

      ref = space_ref!(space)
      {:ok, registration} = Store.get_registration(ref, peer.did)
      refute is_nil(registration.confirmed_at)

      notification =
        Store.due_notifications()
        |> Enum.find(&(&1.endpoint == "notifyCredentialsRevoked"))

      assert notification
      assert notification.target_pds == local_endpoint()
      assert notification.payload["peer"] == peer.did
      assert credential.jti in notification.payload["jtis"]

      conn =
        cred_get(
          credential,
          :es256,
          q("/xrpc/com.atproto.space.listWriters", %{"space" => space})
        )

      assert_xrpc_error(conn, 401, "CredentialRevoked")
    end
  end

  describe "no legacy session auth on the federation surface" do
    test "HS256 session tokens are refused by every Phase 3 endpoint", %{authority: authority} do
      legacy = token(authority)
      oauth = oauth_user(authority, @all_scope)
      {space, _oauth} = create_space!(oauth, personal_policy(), %{"skey" => "legacy"})

      paths = [
        q("/xrpc/com.atproto.space.getDelegationToken", %{
          "space" => space,
          "aud" => Tokens.space_host_aud(authority.did)
        }),
        q("/xrpc/com.atproto.space.listWriters", %{"space" => space}),
        q("/xrpc/com.atproto.space.getRepo", %{"space" => space, "repo" => authority.did}),
        q("/xrpc/com.atproto.space.listRepoOps", %{"space" => space, "repo" => authority.did})
      ]

      for path <- paths do
        conn =
          build_conn(:get, path)
          |> put_req_header("authorization", "Bearer " <> legacy)
          |> dispatch(Endpoint, :get, path)

        assert conn.status == 401, "expected 401 for #{path}, got #{conn.status}"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Federation helpers
  # ---------------------------------------------------------------------------

  defp federate!(token, space, authority, peer, notify_endpoint \\ nil) do
    notify_endpoint = notify_endpoint || local_endpoint()
    {delegation, token} = get_delegation!(token, space, Tokens.space_host_aud(authority.did))
    peer_token = oauth_user(peer, space_write_scope(authority.did))

    {sync, _peer_token} =
      authorize_sync!(peer_token, space, delegation, peer.did, notify_endpoint)

    {sync, token}
  end

  defp get_delegation!(token, space, aud) do
    path =
      q("/xrpc/com.atproto.space.getDelegationToken", %{
        "space" => space,
        "aud" => aud
      })

    {conn, token} = req(token, "GET", path)
    assert conn.status == 200, "getDelegationToken failed: #{conn.status} #{conn.resp_body}"
    %{"token" => delegation} = OAuthCase.json(conn)

    {:ok, header, claims, _input, _sig} = Pesque.OAuth.Jwt.decode(delegation)
    assert header["typ"] == "atproto-space-delegation+jwt"
    assert claims["sub"] == space
    assert claims["aud"] == aud

    {delegation, token}
  end

  defp authorize_sync!(peer_token, space, delegation, syncer_did, notify_endpoint) do
    {conn, peer_token} =
      req(peer_token, "POST", "/xrpc/com.atproto.space.authorizeSpaceSync", %{
        "space" => space,
        "delegationToken" => delegation,
        "syncer" => syncer_did,
        "notifyEndpoint" => notify_endpoint
      })

    assert conn.status == 200,
           "authorizeSpaceSync failed: #{conn.status} #{conn.resp_body}"

    {OAuthCase.json(conn), peer_token}
  end

  defp credential_material!(sync, peer) do
    %{
      "credential" => credential,
      "jti" => jti,
      "enc" => enc,
      "encDidKey" => enc_did_key,
      "spaceRev" => space_rev,
      "expiresAt" => expires_at
    } = sync

    assert is_binary(credential)
    assert is_binary(jti)
    assert is_binary(space_rev)
    assert is_binary(expires_at)

    {:ok, header, claims, _input, _sig} = Pesque.OAuth.Jwt.decode(credential)
    assert header["typ"] == "atproto-space-credential+jwt"
    assert claims["jti"] == jti
    assert claims["peer"] == peer.did

    {:ok, kem} = Keys.ensure_kem(peer.did)
    enc_bytes = Base.url_decode64!(enc, padding: false)
    assert enc_did_key == P256.did_key(enc_bytes)

    {:ok, mac_key} = Mac.derive_receiver_key(enc_bytes, kem.priv)
    assert byte_size(mac_key) == 32

    {:ok, stored} = Store.get_sync_credential(jti)
    assert stored.mac_key == mac_key

    %{credential: credential, jti: jti, mac_key: mac_key, kem: kem, space_rev: space_rev}
  end

  defp confirm_via_notifier!(space, peer) do
    result = Notifier.drain_once(now: DateTime.utc_now())
    assert result.delivered >= 1

    {:ok, registration} = Store.get_registration(space_ref!(space), peer.did)
    refute is_nil(registration.confirmed_at)
    registration
  end

  # ---------------------------------------------------------------------------
  # Credential-signed requests
  # ---------------------------------------------------------------------------

  defp cred_get(credential, mode, full_path, headers \\ []) when mode in [:es256, :hmac] do
    path = full_path |> String.split("?") |> hd()

    {alg, key_spec} =
      case mode do
        :es256 -> {"es256", {:es256, credential.kem.priv}}
        :hmac -> {"hmac-sha256", {:hmac_sha256, credential.mac_key}}
      end

    {:ok, signed} =
      HttpSig.sign(
        "sig1",
        ["@method", "@path"],
        [created: System.system_time(:second), alg: alg, keyid: credential.kem.did_key],
        %{method: "GET", path: path},
        key_spec
      )

    conn =
      build_conn(:get, full_path)
      |> put_req_header("authorization", "Atproto-Space-Credential " <> credential.credential)
      |> put_req_header("signature-input", signed.signature_input)
      |> put_req_header("signature", signed.signature)
      |> put_extra_headers(headers)

    dispatch(conn, Endpoint, :get, full_path)
  end

  defp missing_signature_get(credential, full_path) do
    build_conn(:get, full_path)
    |> put_req_header("authorization", "Atproto-Space-Credential " <> credential.credential)
    |> dispatch(Endpoint, :get, full_path)
  end

  defp bad_signature_get(credential, full_path) do
    path = full_path |> String.split("?") |> hd()
    {_pub, other_priv} = P256.generate_keypair()

    {:ok, signed} =
      HttpSig.sign(
        "sig1",
        ["@method", "@path"],
        [created: System.system_time(:second), alg: "es256"],
        %{method: "GET", path: path},
        {:es256, other_priv}
      )

    build_conn(:get, full_path)
    |> put_req_header("authorization", "Atproto-Space-Credential " <> credential.credential)
    |> put_req_header("signature-input", signed.signature_input)
    |> put_req_header("signature", signed.signature)
    |> dispatch(Endpoint, :get, full_path)
  end

  defp put_extra_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, acc ->
      put_req_header(acc, name, value)
    end)
  end

  defp accept_signature(kind, kem) do
    header = if kind == :commit, do: "atproto-space-commit", else: "atproto-space-record"

    HttpSig.format_accept_signature(
      "space-#{kind}",
      [header],
      keyid: kem.did_key,
      alg: "hmac-sha256",
      tag: header
    )
  end

  defp verify_commit_mac!(conn, kem) do
    headers = Map.new(conn.resp_headers)
    assert is_binary(headers["atproto-space-commit"])
    assert is_binary(headers["signature-input"])
    assert is_binary(headers["signature"])
    assert Enum.join(get_resp_header(conn, "vary"), ",") =~ "Accept-Signature"

    {:ok, dict} = Mac.verify_commit_headers(headers, {:kem_priv, kem.priv})
    dict
  end

  defp verify_record_mac!(conn, kem) do
    headers = Map.new(conn.resp_headers)
    assert is_binary(headers["atproto-space-record"])
    assert is_binary(headers["signature-input"])
    assert is_binary(headers["signature"])
    assert Enum.join(get_resp_header(conn, "vary"), ",") =~ "Accept-Signature"

    {:ok, dict} = Mac.verify_record_headers(headers, {:kem_priv, kem.priv})
    dict
  end

  defp assert_credential_challenge(conn) do
    assert List.first(get_resp_header(conn, "www-authenticate")) ==
             ~s(Atproto-Space-Credential error="invalid_token")
  end

  # ---------------------------------------------------------------------------
  # OAuth helpers
  # ---------------------------------------------------------------------------

  defp oauth_user(user, scope) do
    key = OAuthCase.dpop_key()
    client = OAuthCase.client_id(scope: scope)

    granted =
      OAuthCase.tokens_for(user, key,
        client_id: client,
        scope: scope
      )

    assert granted.token_conn.status == 200
    %{"access_token" => access_token} = OAuthCase.json(granted.token_conn)
    nonce = OAuthCase.nonce_from(granted.token_conn) || granted.nonce

    %{key: key, token: access_token, nonce: nonce, client_id: client}
  end

  defp req(%{key: key, token: access_token, nonce: nonce} = token, method, path, body \\ nil) do
    proof =
      OAuthCase.proof(key, method, path,
        ath: access_token,
        nonce: nonce
      )

    method_atom = method |> String.downcase() |> String.to_atom()

    conn =
      build_conn(method_atom, path)
      |> put_req_header("authorization", "DPoP " <> access_token)
      |> put_req_header("dpop", proof)

    {body, conn} =
      if is_map(body) do
        {JSON.encode!(body), put_req_header(conn, "content-type", "application/json")}
      else
        {body, conn}
      end

    conn = dispatch(conn, Endpoint, method_atom, path, body)
    next_nonce = OAuthCase.nonce_from(conn) || nonce

    {conn, %{token | nonce: next_nonce}}
  end

  # ---------------------------------------------------------------------------
  # Space record helpers
  # ---------------------------------------------------------------------------

  defp create_space!(token, policy, opts) do
    body = Map.merge(%{"spaceType" => @space_type, "policy" => policy}, opts)

    {conn, token} =
      req(token, "POST", "/xrpc/com.atproto.space.createSpace", body)

    assert conn.status == 200
    {space_uri(OAuthCase.json(conn)), token}
  end

  defp add_member!(token, space, member) do
    {conn, token} =
      req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
        "space" => space,
        "members" => [%{"did" => member.did, "read" => true, "write" => true}]
      })

    assert conn.status == 200
    token
  end

  defp create_record!(token, space, repo, rkey, text) do
    {conn, token} =
      req(token, "POST", "/xrpc/com.atproto.space.createRecord", %{
        "space" => space,
        "repo" => repo,
        "collection" => collection(),
        "rkey" => rkey,
        "record" => post_record(text)
      })

    assert conn.status == 200
    %{"cid" => cid} = OAuthCase.json(conn)
    {cid, token}
  end

  defp put_record!(token, space, repo, rkey, text) do
    {conn, token} =
      req(token, "POST", "/xrpc/com.atproto.space.putRecord", %{
        "space" => space,
        "repo" => repo,
        "collection" => collection(),
        "rkey" => rkey,
        "record" => post_record(text)
      })

    assert conn.status == 200
    %{"cid" => cid} = OAuthCase.json(conn)
    {cid, token}
  end

  defp personal_policy do
    %{"$type" => "com.atproto.personalspace.policy"}
  end

  defp member_policy do
    %{
      "$type" => "com.atproto.memberspace.policy",
      "publicRead" => false,
      "publicWrite" => false,
      "publishPolicy" => false,
      "publishMembers" => false
    }
  end

  defp space_read_scope(authority_did) do
    "atproto space:app.test.space?authority=#{authority_did}&action=read&collection=*"
  end

  defp space_write_scope(authority_did) do
    "atproto space:app.test.space?authority=#{authority_did}&action=read&action=create&action=update&action=delete&collection=*"
  end

  # ---------------------------------------------------------------------------
  # Generic helpers
  # ---------------------------------------------------------------------------

  defp local_endpoint, do: PesqueWeb.Endpoint.url()

  defp space_ref!(space) do
    {:ok, ref} = Uri.parse_space(space)
    ref
  end

  defp q(path, params) do
    path <> "?" <> URI.encode_query(params)
  end

  defp space_uri(%{"space" => %{"uri" => uri}}), do: uri
  defp space_uri(%{"space" => uri}) when is_binary(uri), do: uri

  defp assert_xrpc_error(conn, status, error) do
    assert conn.status == status
    assert error_code(conn) == error
    conn
  end

  defp error_code(conn) do
    case OAuthCase.error(conn) do
      %{"error" => code} -> code
      code when is_binary(code) -> code
    end
  end
end
