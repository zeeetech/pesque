defmodule PesqueWeb.Xrpc.SpaceArchiveTest do
  @moduledoc """
  End-to-end DASL STAR archival for ATProto Spaces.

  The tests drive the real XRPC endpoints, OAuth/DPoP, STAR codec, space
  storage, and blob isolation. They intentionally assert nothing about private
  helpers: every result is read back through another public endpoint or a
  public storage table.
  """

  use PesqueWeb.ConnCase, async: false

  alias Pesque.{Blob, Keys, Repo, RepoStore}
  alias Pesque.Crypto.{HttpSig, Star}
  alias Pesque.Space.{Mac, Uri}
  alias PesqueWeb.OAuthCase

  @space_type "app.test.space"

  @star_magic <<0x2A, 0x6C, 0x01, 0x00>>

  @all_scope "atproto space:app.test.space?action=read&action=create&action=update&action=delete&collection=*&manage=create&manage=update&manage=delete"

  @blob_scope "atproto blob:image/png space:app.test.space?action=read&action=create&action=update&action=delete&collection=*&manage=create"

  @export_meta "/xrpc/com.atproto.space.exportSpaceMeta"
  @import_meta "/xrpc/com.atproto.space.importSpaceMeta"
  @get_repo "/xrpc/com.atproto.space.getRepo"
  @import_repo "/xrpc/com.atproto.space.importRepo"

  setup do
    authority = insert_repo_account("archive-authority")
    %{authority: authority}
  end

  describe "STAR space metadata" do
    test "exportSpaceMeta -> importSpaceMeta round-trips policy and members", %{
      authority: authority
    } do
      token = oauth_user(authority, @all_scope)
      reader = insert_repo_account("archive-reader")
      writer = insert_repo_account("archive-writer")

      {space, token} =
        create_space!(token, member_policy(), %{"skey" => "meta-source"})

      members = [
        %{"did" => reader.did, "read" => true, "write" => false},
        %{"did" => writer.did, "read" => true, "write" => true}
      ]

      token = put_members!(token, space, members)

      {conn, token} = req(token, "GET", export_meta_path(space))
      assert_star_response(conn)
      meta_star = conn.resp_body

      assert {:ok, decoded} = Star.decode_space_meta(meta_star)
      assert decoded.space == space
      assert decoded.space_info.policy == member_policy()
      assert decoded_members(decoded.members) == sorted_members(members)

      # Change the source to a personalspace so the import has to restore both
      # the policy type and the members it removed.
      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.updateSpace", %{
          "space" => space,
          "policy" => personal_policy()
        })

      assert conn.status == 200

      {conn, token} = req(token, "GET", get_space_path(space))
      assert conn.status == 200
      assert OAuthCase.json(conn)["policy"] == personal_policy()

      {conn, token} = req(token, "GET", list_members_path(space))
      assert_xrpc_error(conn, 400, "InvalidRequest")

      {conn, token} =
        raw_req(token, "POST", import_meta_path(space), meta_star, Star.content_type())

      assert conn.status == 200, "importSpaceMeta failed: #{conn.status} #{conn.resp_body}"

      assert %{"space" => ^space, "importedMembers" => 2} = OAuthCase.json(conn)

      {conn, token} = req(token, "GET", get_space_path(space))
      assert conn.status == 200
      assert OAuthCase.json(conn)["policy"] == member_policy()

      {conn, token} = req(token, "GET", list_members_path(space))
      assert conn.status == 200
      assert OAuthCase.json(conn)["members"] |> sorted_members() == sorted_members(members)

      # A fresh skey in the archive header must create a new space rather than
      # update the source.
      fresh_space =
        Uri.format_space(authority.did, @space_type, unique("meta-restored"))

      fresh_star = rewrite_archive_space(meta_star, fresh_space)

      {conn, token} =
        raw_req(
          token,
          "POST",
          import_meta_path(fresh_space),
          fresh_star,
          Star.content_type()
        )

      assert conn.status == 200,
             "fresh importSpaceMeta failed: #{conn.status} #{conn.resp_body}"

      assert %{"space" => ^fresh_space, "importedMembers" => 2} = OAuthCase.json(conn)

      {conn, token} = req(token, "GET", get_space_path(fresh_space))
      assert conn.status == 200
      assert OAuthCase.json(conn)["policy"] == member_policy()

      {conn, _token} = req(token, "GET", list_members_path(fresh_space))
      assert conn.status == 200
      assert OAuthCase.json(conn)["members"] |> sorted_members() == sorted_members(members)
    end

    test "rejects non-authority meta export and import", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, member_policy(), %{"skey" => "meta-owner-only"})

      {conn, _token} = req(token, "GET", export_meta_path(space))
      assert_star_response(conn)
      meta_star = conn.resp_body

      stranger = insert_repo_account("meta-stranger")
      stranger_token = oauth_user(stranger, space_all_scope(authority.did))

      {conn, stranger_token} = req(stranger_token, "GET", export_meta_path(space))
      assert_xrpc_error(conn, 400, "NotAuthorized")

      {conn, _stranger_token} =
        raw_req(
          stranger_token,
          "POST",
          import_meta_path(space),
          meta_star,
          Star.content_type()
        )

      assert_xrpc_error(conn, 400, "NotAuthorized")
    end
  end

  describe "STAR space repositories" do
    test "getRepo -> importRepo round-trips records and blobs without public exposure", %{
      authority: authority
    } do
      token = oauth_user(authority, @blob_scope)

      {space, token} =
        create_space!(token, personal_policy(), %{"skey" => "repo-source"})

      bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 4, 8, 15, 16, 23, 42>>

      {conn, token} =
        raw_req(
          token,
          "POST",
          "/xrpc/com.atproto.repo.uploadBlob",
          bytes,
          "image/png"
        )

      assert conn.status == 200
      blob = OAuthCase.json(conn)["blob"]
      cid = blob_cid(blob)

      blob_record = %{
        "$type" => collection(),
        "text" => "record with a space blob",
        "createdAt" => "2026-01-01T00:00:00.000Z",
        "embed" => %{
          "$type" => "app.bsky.embed.images",
          "images" => [%{"alt" => "space-only pixel", "image" => blob}]
        }
      }

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => authority.did,
          "collection" => collection(),
          "rkey" => "blob-record",
          "record" => blob_record
        })

      assert conn.status == 200
      blob_record_cid = OAuthCase.json(conn)["cid"]

      {_plain_cid, token} =
        create_record!(token, space, authority.did, "plain-record", "plain record")

      format_path =
        q(@get_repo, %{
          "space" => space,
          "repo" => authority.did,
          "format" => "star"
        })

      {conn, token} = req(token, "GET", format_path)
      assert_star_response(conn)
      repo_star = conn.resp_body

      assert {:ok, decoded} = Star.decode_space_repo(repo_star)
      assert decoded.space == space
      assert decoded.repo == authority.did
      assert decoded.commit
      assert decoded.commit.cid == decoded.commit_cid

      assert decoded.records |> Enum.map(& &1.rkey) |> Enum.sort() == [
               "blob-record",
               "plain-record"
             ]

      assert Enum.any?(decoded.records, fn record ->
               record.rkey == "blob-record" and record.cid == blob_record_cid
             end)

      assert [%{cid: ^cid, mime_type: "image/png", bytes: ^bytes}] = decoded.blobs

      accept_path = q(@get_repo, %{"space" => space, "repo" => authority.did})

      {conn, token} =
        req(token, "GET", accept_path, nil, [{"accept", Star.content_type()}])

      assert_star_response(conn)
      assert {:ok, %{space: ^space, repo: repo}} = Star.decode_space_repo(conn.resp_body)
      assert repo == authority.did

      {:ok, kem} = Keys.ensure_kem(authority.did)

      accept_signature =
        HttpSig.format_accept_signature(
          "space-commit",
          ["atproto-space-commit"],
          keyid: kem.did_key,
          alg: "hmac-sha256",
          tag: "atproto-space-commit"
        )

      {conn, token} =
        req(token, "GET", accept_path, nil, [
          {"accept", Star.content_type()},
          {"accept-signature", accept_signature}
        ])

      assert_star_response(conn)
      assert {:ok, signed} = Star.decode_space_repo(conn.resp_body)

      headers = Map.new(conn.resp_headers)
      assert is_binary(headers["atproto-space-commit"])
      assert is_binary(headers["signature-input"])
      assert is_binary(headers["signature"])
      assert Enum.join(get_resp_header(conn, "vary"), ",") =~ "Accept-Signature"

      assert {:ok, mac} = Mac.verify_commit_headers(headers, {:kem_priv, kem.priv})
      assert mac["space"] == signed.space
      assert mac["repo"] == signed.repo
      assert mac["rev"] == signed.rev
      assert mac["cid"] == signed.commit_cid
      assert mac["space-rev"] == signed.space_rev

      {restored_space, token} =
        create_space!(token, personal_policy(), %{"skey" => unique("repo-restored")})

      restored_star = rewrite_archive_space(repo_star, restored_space)

      {conn, token} =
        raw_req(
          token,
          "POST",
          import_repo_path(restored_space),
          restored_star,
          Star.content_type()
        )

      assert conn.status == 200, "importRepo failed: #{conn.status} #{conn.resp_body}"

      assert %{
               "space" => ^restored_space,
               "repo" => repo,
               "importedRecords" => 2,
               "importedBlobs" => 1
             } = OAuthCase.json(conn)

      assert repo == authority.did

      {conn, token} =
        req(
          token,
          "GET",
          get_record_path(restored_space, authority.did, collection(), "blob-record")
        )

      assert conn.status == 200
      restored_blob_record = OAuthCase.json(conn)
      assert restored_blob_record["cid"] == blob_record_cid
      assert restored_blob_record["value"]["text"] == "record with a space blob"

      {conn, token} =
        req(
          token,
          "GET",
          get_record_path(restored_space, authority.did, collection(), "plain-record")
        )

      assert conn.status == 200
      assert OAuthCase.json(conn)["value"]["text"] == "plain record"

      blob_path =
        q("/xrpc/com.atproto.space.getBlob", %{
          "space" => restored_space,
          "repo" => authority.did,
          "cid" => cid
        })

      {conn, _token} = req(token, "GET", blob_path)
      assert conn.status == 200
      assert conn.resp_body == bytes
      assert Enum.join(get_resp_header(conn, "content-type"), " ") =~ "image/png"

      assert %{rows: [[1]]} = space_blob_link(restored_space, authority.did, cid)

      # Public sync must not expose the space-only blob. The public records
      # table is the repository linkage in this schema; no public record may
      # name the blob either.
      public_list = public_get(q("/xrpc/com.atproto.sync.listBlobs", %{"did" => authority.did}))
      assert public_list.status == 200
      refute cid in OAuthCase.json(public_list)["cids"]

      refute cid in public_record_blob_cids(authority.did)

      assert RepoStore.records_with_data(authority.did)
             |> Enum.all?(fn record -> cid not in Blob.refs_in_record(record.data) end)

      strict_public_blob = public_get(public_blob_path(authority.did, cid))

      # ATProto sync.getBlob reports a missing blob as BlobNotFound.
      assert strict_public_blob.status == 400
      assert JSON.decode!(strict_public_blob.resp_body)["error"] == "BlobNotFound"
    end
  end

  describe "archive validation and authentication" do
    test "rejects garbage archives and the wrong STAR profile", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      garbage = "this is not a STAR archive"

      {conn, token} =
        raw_req(token, "POST", @import_repo, garbage, Star.content_type())

      assert_xrpc_error(conn, 400, "InvalidRequest")

      {conn, token} =
        raw_req(token, "POST", @import_meta, garbage, Star.content_type())

      assert_xrpc_error(conn, 400, "InvalidRequest")

      {space, token} = create_space!(token, member_policy(), %{"skey" => "wrong-profile"})

      {conn, token} = req(token, "GET", export_meta_path(space))
      assert_star_response(conn)
      meta_star = conn.resp_body

      {conn, _token} =
        raw_req(token, "POST", @import_repo, meta_star, Star.content_type())

      assert_xrpc_error(conn, 400, "InvalidRequest")
    end

    test "rejects legacy HS256 session tokens on archive endpoints", %{authority: authority} do
      session = token(authority)

      space =
        Uri.format_space(authority.did, @space_type, unique("legacy-archive-token"))

      requests = [
        {"GET", export_meta_path(space), nil, nil},
        {"POST", @import_meta, "not a STAR archive", Star.content_type()},
        {"POST", @import_repo, "not a STAR archive", Star.content_type()}
      ]

      Enum.each(requests, fn {method, path, body, content_type} ->
        method_atom = method |> String.downcase() |> String.to_atom()

        conn =
          build_conn(method_atom, path)
          |> put_req_header("authorization", "Bearer " <> session)
          |> maybe_put_content_type(content_type)

        conn = dispatch(conn, Endpoint, method_atom, path, body)
        assert conn.status == 401, "#{method} #{path} answered #{conn.status}"
      end)
    end
  end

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

  defp req(
         %{key: key, token: access_token, nonce: nonce} = token,
         method,
         path,
         body \\ nil,
         headers \\ []
       ) do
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
      |> put_extra_headers(headers)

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

  defp raw_req(token, method, path, body, content_type) do
    req(token, method, path, body, [{"content-type", content_type}])
  end

  defp put_extra_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, acc ->
      put_req_header(acc, name, value)
    end)
  end

  defp maybe_put_content_type(conn, nil), do: conn
  defp maybe_put_content_type(conn, type), do: put_req_header(conn, "content-type", type)

  defp create_space!(token, policy, opts) do
    body = Map.merge(%{"spaceType" => @space_type, "policy" => policy}, opts)

    {conn, token} =
      req(token, "POST", "/xrpc/com.atproto.space.createSpace", body)

    assert conn.status == 200, "createSpace failed: #{conn.status} #{conn.resp_body}"
    {space_uri(OAuthCase.json(conn)), token}
  end

  defp put_members!(token, space, members) do
    {conn, token} =
      req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
        "space" => space,
        "members" => members
      })

    assert conn.status == 200, "putMembers failed: #{conn.status} #{conn.resp_body}"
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

    assert conn.status == 200, "createRecord failed: #{conn.status} #{conn.resp_body}"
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

  defp space_all_scope(authority_did) do
    "atproto space:app.test.space?authority=#{authority_did}&action=read&action=create&action=update&action=delete&collection=*&manage=create&manage=update&manage=delete"
  end

  defp export_meta_path(space), do: q(@export_meta, %{"space" => space})

  defp import_meta_path(space), do: q(@import_meta, %{"space" => space})

  defp import_repo_path(space), do: q(@import_repo, %{"space" => space})

  defp get_space_path(space), do: q("/xrpc/com.atproto.space.getSpace", %{"space" => space})

  defp list_members_path(space) do
    q("/xrpc/com.atproto.memberspace.listMembers", %{"space" => space})
  end

  defp get_record_path(space, repo, collection, rkey) do
    q("/xrpc/com.atproto.space.getRecord", %{
      "space" => space,
      "repo" => repo,
      "collection" => collection,
      "rkey" => rkey
    })
  end

  defp public_blob_path(did, cid) do
    q("/xrpc/com.atproto.sync.getBlob", %{"did" => did, "cid" => cid})
  end

  defp q(path, params), do: path <> "?" <> URI.encode_query(params)

  defp public_get(path) do
    build_conn(:get, path)
    |> dispatch(Endpoint, :get, path)
  end

  defp rewrite_archive_space(archive, space) do
    assert <<@star_magic, _::binary>> = archive

    assert {:ok, %{header: header, entries: entries}} = Star.decode(archive)
    refute header["space"] == space

    assert {:ok, rewritten} = Star.encode(Map.put(header, "space", space), entries)
    assert {:ok, %{header: %{"space" => ^space}}} = Star.decode(rewritten)
    rewritten
  end

  defp assert_star_response(conn) do
    assert conn.status == 200, "expected STAR success, got #{conn.status} #{conn.resp_body}"
    assert Enum.join(get_resp_header(conn, "content-type"), " ") =~ Star.content_type()
    assert <<@star_magic, _::binary>> = conn.resp_body
    conn
  end

  defp decoded_members(members) do
    Enum.map(members, fn member ->
      %{
        "did" => member.did,
        "read" => member.can_read,
        "write" => member.can_write
      }
    end)
  end

  defp sorted_members(members) do
    Enum.sort_by(members, &Map.fetch!(&1, "did"))
  end

  defp space_uri(%{"space" => %{"uri" => uri}}), do: uri
  defp space_uri(%{"space" => uri}) when is_binary(uri), do: uri

  defp blob_cid(%{"ref" => %{"$link" => cid}}), do: cid
  defp blob_cid(%{"ref" => cid}) when is_binary(cid), do: cid
  defp blob_cid(%{"cid" => cid}) when is_binary(cid), do: cid

  defp public_record_blob_cids(did) do
    %{rows: tables} =
      Repo.query!(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'record_blobs'",
        []
      )

    case tables do
      [] ->
        []

      [_table] ->
        %{rows: rows} = Repo.query!("SELECT cid FROM record_blobs WHERE did = ?1", [did])
        Enum.map(rows, fn [cid] -> cid end)
    end
  end

  defp space_blob_link(space, writer_did, cid) do
    {:ok, ref} = Uri.parse_space(space)

    Repo.query!(
      """
      SELECT COUNT(*)
      FROM space_record_blobs
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        AND writer_did = ?4 AND cid = ?5
      """,
      [ref.space_did, ref.space_type, ref.skey, writer_did, cid]
    )
  end

  defp assert_xrpc_error(conn, status, error) do
    assert conn.status == status
    assert error_code(conn) == error
    conn
  end

  defp error_code(conn) do
    case OAuthCase.error(conn) do
      code when is_binary(code) -> code
    end
  end
end
