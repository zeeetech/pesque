defmodule PesqueWeb.Xrpc.SpaceControllerTest do
  use PesqueWeb.ConnCase, async: false

  alias PesqueWeb.OAuthCase

  @space_type "app.test.space"
  @policy_collection "com.atproto.space.policy"
  @member_collection "com.atproto.memberspace.member"

  @read_self_scope "atproto space:app.test.space?action=read_self"

  @all_scope "atproto space:app.test.space?action=read&action=create&action=update&action=delete&collection=*&manage=create&manage=update&manage=delete"

  @blob_scope "atproto blob:image/png space:app.test.space?action=read&action=create&action=update&action=delete&collection=*&manage=create"

  setup do
    authority = insert_repo_account("authority")
    %{authority: authority}
  end

  describe "authentication and DPoP enforcement" do
    test "rejects unauthenticated requests with AuthenticationRequired", %{authority: authority} do
      path = get_space_path("at://#{authority.did}/#{@space_type}/self")

      conn =
        build_conn(:get, path)
        |> dispatch(Endpoint, :get, path)

      assert_xrpc_error(conn, 401, "AuthenticationRequired")
    end

    test "rejects HS256 session tokens", %{authority: authority} do
      space = "at://#{authority.did}/#{@space_type}/self"
      path = get_space_path(space)
      session = token(authority)

      conn =
        build_conn(:get, path)
        |> put_req_header("authorization", "Bearer " <> session)
        |> dispatch(Endpoint, :get, path)

      assert conn.status == 401
    end

    test "rejects a request lacking manage=create with InsufficientScope", %{authority: authority} do
      token = oauth_user(authority, "atproto transition:generic")

      {conn, _token} =
        req(
          token,
          "POST",
          "/xrpc/com.atproto.space.createSpace",
          %{"spaceType" => @space_type, "policy" => personal_policy()}
        )

      assert_xrpc_error(conn, 403, "InsufficientScope")

      challenge = conn |> get_resp_header("www-authenticate") |> Enum.join(" ")
      assert challenge =~ "insufficient_scope"
    end
  end

  describe "space lifecycle" do
    test "creates personal and member spaces with and without skey", %{authority: authority} do
      token = oauth_user(authority, @all_scope)

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.createSpace", %{
          "spaceType" => @space_type,
          "policy" => personal_policy()
        })

      assert conn.status == 200
      personal = space_uri(OAuthCase.json(conn))
      assert is_binary(personal)

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.createSpace", %{
          "spaceType" => @space_type,
          "skey" => "team",
          "policy" => member_policy()
        })

      assert conn.status == 200
      member = space_uri(OAuthCase.json(conn))

      {conn, token} = req(token, "GET", get_space_path(personal))
      assert conn.status == 200
      %{"space" => view, "policy" => policy} = OAuthCase.json(conn)
      assert view_uri(view) == personal
      assert policy["$type"] == "com.atproto.personalspace.policy"

      {conn, _token} = req(token, "GET", get_space_path(member))
      assert conn.status == 200
      %{"policy" => member_policy} = OAuthCase.json(conn)
      assert member_policy["$type"] == "com.atproto.memberspace.policy"
    end

    test "updates a memberspace policy to personalspace and clears members", %{
      authority: authority
    } do
      token = oauth_user(authority, @all_scope)
      member = insert_repo_account("clear-member")

      {space, token} =
        create_space!(token, member_policy(), %{"skey" => "clear-members"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
          "space" => space,
          "members" => [%{"did" => member.did, "read" => true, "write" => true}]
        })

      assert conn.status == 200

      {conn, token} = req(token, "GET", list_members_path(space))
      assert conn.status == 200
      assert length(OAuthCase.json(conn)["members"]) == 1

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.updateSpace", %{
          "space" => space,
          "policy" => personal_policy()
        })

      assert conn.status == 200
      %{"policy" => updated} = OAuthCase.json(conn)
      assert updated["$type"] == "com.atproto.personalspace.policy"

      {conn, token} = req(token, "GET", get_space_path(space))
      assert conn.status == 200
      %{"policy" => fetched} = OAuthCase.json(conn)
      assert fetched["$type"] == "com.atproto.personalspace.policy"

      {conn, token} = req(token, "GET", list_members_path(space))
      assert_xrpc_error(conn, 400, "InvalidRequest")

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.updateSpace", %{
          "space" => space,
          "policy" => member_policy()
        })

      assert conn.status == 200

      {conn, _token} = req(token, "GET", list_members_path(space))
      assert conn.status == 200
      assert OAuthCase.json(conn)["members"] == []
    end

    test "lists spaces with type, authority, limit, and cursor", %{authority: authority} do
      token = oauth_user(authority, @all_scope)

      {_s1, token} = create_space!(token, personal_policy(), %{"skey" => "list-1"})
      {_s2, token} = create_space!(token, personal_policy(), %{"skey" => "list-2"})
      {_s3, token} = create_space!(token, personal_policy(), %{"skey" => "list-3"})

      path =
        q("/xrpc/com.atproto.space.listSpaces", %{
          "type" => @space_type,
          "authority" => authority.did,
          "limit" => "2"
        })

      {conn, token} = req(token, "GET", path)
      assert conn.status == 200
      %{"spaces" => first_page, "cursor" => cursor} = OAuthCase.json(conn)
      assert length(first_page) == 2
      assert is_binary(cursor)

      path =
        q("/xrpc/com.atproto.space.listSpaces", %{
          "type" => @space_type,
          "authority" => authority.did,
          "limit" => "2",
          "cursor" => cursor
        })

      {conn, _token} = req(token, "GET", path)
      assert conn.status == 200
      %{"spaces" => second_page} = OAuthCase.json(conn)

      all = Enum.map(first_page ++ second_page, &view_uri/1)
      assert length(Enum.uniq(all)) == 3
    end

    test "removes a writer", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      member = insert_repo_account("removed-writer")

      {space, token} =
        create_space!(token, member_policy(), %{"skey" => "remove-writer"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
          "space" => space,
          "members" => [%{"did" => member.did, "read" => true, "write" => true}]
        })

      assert conn.status == 200

      member_token = oauth_user(member, space_write_scope(authority.did))

      {conn, _member_token} =
        req(member_token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => member.did,
          "collection" => collection(),
          "rkey" => "writer-rec",
          "record" => post_record("from member")
        })

      assert conn.status == 200

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.removeWriter", %{
          "space" => space,
          "writer" => member.did
        })

      assert conn.status == 200
      assert OAuthCase.json(conn)["removed"] == true

      {conn, _token} =
        req(token, "POST", "/xrpc/com.atproto.space.removeWriter", %{
          "space" => space,
          "writer" => member.did
        })

      assert conn.status == 200
      assert OAuthCase.json(conn)["removed"] == false
    end

    test "deletes a space and makes it unavailable", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, personal_policy(), %{"skey" => "delete-me"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.deleteSpace", %{"space" => space})

      assert conn.status == 200

      {conn, _token} = req(token, "GET", get_space_path(space))
      assert conn.status == 400
      assert error_code(conn) in ["SpaceNotFound", "SpaceDeleted"]
    end
  end

  describe "record CRUD" do
    test "creates records with an automatic and an explicit rkey", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, personal_policy(), %{"skey" => "records-create"})
      repo = authority.did

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "record" => post_record("automatic rkey")
        })

      assert conn.status == 200
      %{"uri" => auto_uri, "cid" => auto_cid} = OAuthCase.json(conn)
      assert is_binary(auto_uri)
      assert is_binary(auto_cid)

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "rkey" => "explicit-rkey",
          "record" => post_record("explicit rkey")
        })

      assert conn.status == 200
      %{"uri" => explicit_uri, "cid" => explicit_cid} = OAuthCase.json(conn)
      assert rkey_from_uri(explicit_uri) == "explicit-rkey"

      {conn, token} =
        req(token, "GET", get_record_path(space, repo, collection(), "explicit-rkey"))

      assert conn.status == 200

      %{"uri" => ^explicit_uri, "cid" => ^explicit_cid, "value" => value} =
        OAuthCase.json(conn)

      assert value["text"] == "explicit rkey"

      {conn, token} =
        req(
          token,
          "GET",
          get_record_path(space, repo, collection(), "explicit-rkey", %{"cid" => explicit_cid})
        )

      assert conn.status == 200
      assert OAuthCase.json(conn)["cid"] == explicit_cid

      {conn, _token} =
        req(
          token,
          "GET",
          get_record_path(space, repo, collection(), "explicit-rkey", %{"cid" => auto_cid})
        )

      assert_xrpc_error(conn, 400, "RecordNotFound")
    end

    test "puts records for create and update and enforces swapCid", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, personal_policy(), %{"skey" => "records-put"})
      repo = authority.did

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.putRecord", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "rkey" => "put-rkey",
          "record" => post_record("first")
        })

      assert conn.status == 200
      %{"cid" => first_cid} = OAuthCase.json(conn)

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.putRecord", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "rkey" => "put-rkey",
          "record" => post_record("second"),
          "swapCid" => first_cid
        })

      assert conn.status == 200
      %{"cid" => second_cid} = OAuthCase.json(conn)
      assert second_cid != first_cid

      {conn, token} =
        req(token, "GET", get_record_path(space, repo, collection(), "put-rkey"))

      assert conn.status == 200
      assert OAuthCase.json(conn)["value"]["text"] == "second"

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "rkey" => "other-record",
          "record" => post_record("other")
        })

      assert conn.status == 200
      %{"cid" => other_cid} = OAuthCase.json(conn)

      {conn, _token} =
        req(token, "POST", "/xrpc/com.atproto.space.putRecord", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "rkey" => "put-rkey",
          "record" => post_record("third"),
          "swapCid" => other_cid
        })

      assert_xrpc_error(conn, 400, "BadRecordSwap")
    end

    test "lists records with limit, cursor, reverse, and excludeValues", %{
      authority: authority
    } do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, personal_policy(), %{"skey" => "records-list"})
      repo = authority.did

      {_cid1, token} = create_record!(token, space, repo, "list-a", "a")
      {_cid2, token} = create_record!(token, space, repo, "list-b", "b")
      {_cid3, token} = create_record!(token, space, repo, "list-c", "c")

      path =
        q("/xrpc/com.atproto.space.listRecords", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "limit" => "2"
        })

      {conn, token} = req(token, "GET", path)
      assert conn.status == 200
      %{"records" => first_page, "cursor" => cursor} = OAuthCase.json(conn)
      assert length(first_page) == 2
      assert is_binary(cursor)

      path =
        q("/xrpc/com.atproto.space.listRecords", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "limit" => "2",
          "cursor" => cursor
        })

      {conn, token} = req(token, "GET", path)
      assert conn.status == 200
      %{"records" => second_page} = OAuthCase.json(conn)

      all = first_page ++ second_page
      assert length(all) == 3
      assert length(Enum.uniq(Enum.map(all, &rkey_from_uri/1))) == 3

      path =
        q("/xrpc/com.atproto.space.listRecords", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "reverse" => "true"
        })

      {conn, token} = req(token, "GET", path)
      assert conn.status == 200
      reverse_rkeys = OAuthCase.json(conn)["records"] |> Enum.map(&rkey_from_uri/1)
      assert reverse_rkeys == Enum.sort(reverse_rkeys, :desc)

      path =
        q("/xrpc/com.atproto.space.listRecords", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "excludeValues" => "true"
        })

      {conn, _token} = req(token, "GET", path)
      assert conn.status == 200
      records = OAuthCase.json(conn)["records"]
      assert length(records) == 3
      assert Enum.all?(records, fn record -> is_nil(record["value"]) end)
    end

    test "applies mixed create, update, and delete writes", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, personal_policy(), %{"skey" => "records-apply"})
      repo = authority.did

      {_update_cid, token} = create_record!(token, space, repo, "apply-update", "before")
      {_delete_cid, token} = create_record!(token, space, repo, "apply-delete", "delete me")

      writes = [
        %{
          "$type" => "com.atproto.space.applyWrites#create",
          "collection" => collection(),
          "rkey" => "apply-create",
          "value" => post_record("created")
        },
        %{
          "$type" => "com.atproto.space.applyWrites#update",
          "collection" => collection(),
          "rkey" => "apply-update",
          "value" => post_record("after")
        },
        %{
          "$type" => "com.atproto.space.applyWrites#delete",
          "collection" => collection(),
          "rkey" => "apply-delete"
        }
      ]

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.applyWrites", %{
          "space" => space,
          "repo" => repo,
          "writes" => writes
        })

      assert conn.status == 200
      assert length(OAuthCase.json(conn)["results"]) == 3

      {conn, token} =
        req(token, "GET", get_record_path(space, repo, collection(), "apply-create"))

      assert conn.status == 200

      {conn, token} =
        req(token, "GET", get_record_path(space, repo, collection(), "apply-update"))

      assert conn.status == 200
      assert OAuthCase.json(conn)["value"]["text"] == "after"

      {conn, _token} =
        req(token, "GET", get_record_path(space, repo, collection(), "apply-delete"))

      assert_xrpc_error(conn, 400, "RecordNotFound")
    end

    test "deletes a single record and clears all records", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, personal_policy(), %{"skey" => "records-delete"})
      repo = authority.did

      {_cid, token} = create_record!(token, space, repo, "delete-single", "delete")

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.deleteRecord", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "rkey" => "delete-single"
        })

      assert conn.status == 200

      {conn, token} =
        req(token, "GET", get_record_path(space, repo, collection(), "delete-single"))

      assert_xrpc_error(conn, 400, "RecordNotFound")

      {_c1, token} = create_record!(token, space, repo, "clear-a", "a")
      {_c2, token} = create_record!(token, space, repo, "clear-b", "b")

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.clearRecords", %{
          "space" => space,
          "repo" => repo
        })

      assert conn.status == 200

      path =
        q("/xrpc/com.atproto.space.listRecords", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection()
        })

      {conn, _token} = req(token, "GET", path)
      assert conn.status == 200
      assert OAuthCase.json(conn)["records"] == []
    end
  end

  describe "dual-perimeter security and policies" do
    test "returns SpaceNotFound instead of leaking existence to unauthorized users", %{
      authority: authority
    } do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, personal_policy(), %{"skey" => "private-space"})
      repo = authority.did
      {cid, _token} = create_record!(token, space, repo, "private-record", "secret")

      intruder = insert_repo_account("intruder")
      intruder_scope = space_read_scope(authority.did)
      intruder_token = oauth_user(intruder, intruder_scope)

      {conn, intruder_token} = req(intruder_token, "GET", get_space_path(space))
      assert_xrpc_error(conn, 400, "NotAuthorized")

      {conn, intruder_token} =
        req(intruder_token, "GET", get_record_path(space, repo, collection(), "private-record"))

      assert_xrpc_error(conn, 400, "SpaceNotFound")

      path =
        q("/xrpc/com.atproto.space.listRecords", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection()
        })

      {conn, intruder_token} = req(intruder_token, "GET", path)
      assert_xrpc_error(conn, 400, "SpaceNotFound")

      path =
        q("/xrpc/com.atproto.space.getBlob", %{
          "space" => space,
          "repo" => repo,
          "cid" => cid
        })

      {conn, _intruder_token} = req(intruder_token, "GET", path)
      assert_xrpc_error(conn, 400, "SpaceNotFound")
    end

    test "enforces allowedApps against the requesting client_id", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      {space, token} = create_space!(token, member_policy(), %{"skey" => "apps"})

      {_cid, token} = create_record!(token, space, authority.did, "app-check", "hello")

      allowed_policy =
        member_policy(%{
          "allowedApps" => ["https://other.example/client-metadata.json"]
        })

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.updateSpace", %{
          "space" => space,
          "policy" => allowed_policy
        })

      assert conn.status == 200

      {conn, _token} =
        req(token, "GET", get_record_path(space, authority.did, collection(), "app-check"))

      assert_xrpc_error(conn, 400, "AppNotAuthorized")
    end

    test "action=read_self permits own records but not another writer's records", %{
      authority: authority
    } do
      token = oauth_user(authority, @all_scope)
      writer = insert_repo_account("read-self-writer")
      {space, token} = create_space!(token, member_policy(), %{"skey" => "read-self"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
          "space" => space,
          "members" => [%{"did" => writer.did, "read" => true, "write" => true}]
        })

      assert conn.status == 200

      {_own_cid, _token} =
        create_record!(token, space, authority.did, "authority-record", "mine")

      writer_token = oauth_user(writer, space_write_scope(authority.did))

      {conn, _writer_token} =
        req(writer_token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => writer.did,
          "collection" => collection(),
          "rkey" => "writer-record",
          "record" => post_record("theirs")
        })

      assert conn.status == 200

      read_self_token = oauth_user(authority, @read_self_scope)

      {conn, read_self_token} =
        req(
          read_self_token,
          "GET",
          get_record_path(space, authority.did, collection(), "authority-record")
        )

      assert conn.status == 200

      {conn, _read_self_token} =
        req(
          read_self_token,
          "GET",
          get_record_path(space, writer.did, collection(), "writer-record")
        )

      assert_xrpc_error(conn, 403, "InsufficientScope")
    end
  end

  describe "memberspace operations" do
    test "puts, lists with pagination, and removes members", %{authority: authority} do
      token = oauth_user(authority, @all_scope)

      members = [
        insert_repo_account("member-a"),
        insert_repo_account("member-b"),
        insert_repo_account("member-c")
      ]

      {space, token} = create_space!(token, member_policy(), %{"skey" => "members"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
          "space" => space,
          "members" =>
            Enum.map(members, fn member ->
              %{"did" => member.did, "read" => true, "write" => true}
            end)
        })

      assert conn.status == 200

      path = q("/xrpc/com.atproto.memberspace.listMembers", %{"space" => space, "limit" => "2"})
      {conn, token} = req(token, "GET", path)
      assert conn.status == 200
      %{"members" => first_page, "cursor" => cursor} = OAuthCase.json(conn)
      assert length(first_page) == 2
      assert is_binary(cursor)

      path =
        q("/xrpc/com.atproto.memberspace.listMembers", %{
          "space" => space,
          "limit" => "2",
          "cursor" => cursor
        })

      {conn, token} = req(token, "GET", path)
      assert conn.status == 200
      %{"members" => second_page} = OAuthCase.json(conn)

      all = first_page ++ second_page
      assert length(all) == 3
      assert length(Enum.uniq(Enum.map(all, & &1["did"]))) == 3

      [removed | _] = members

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.removeMembers", %{
          "space" => space,
          "dids" => [removed.did]
        })

      assert conn.status == 200

      {conn, _token} = req(token, "GET", list_members_path(space))
      assert conn.status == 200
      listed = Enum.map(OAuthCase.json(conn)["members"], & &1["did"])
      refute removed.did in listed
    end

    test "publishes policy and member records and rejects direct collection writes", %{
      authority: authority
    } do
      token = oauth_user(authority, @all_scope)
      member = insert_repo_account("published-member")

      policy =
        member_policy(%{
          "publishPolicy" => true,
          "publishMembers" => true
        })

      {space, token} = create_space!(token, policy, %{"skey" => "published"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
          "space" => space,
          "members" => [%{"did" => member.did, "read" => true, "write" => true}]
        })

      assert conn.status == 200

      {policy_conn, token} =
        req(token, "GET", get_record_path(space, authority.did, @policy_collection, "self"))

      assert policy_conn.status == 200
      published_policy = OAuthCase.json(policy_conn)["value"]
      assert published_policy["policy"]["$type"] == "com.atproto.memberspace.policy"

      {member_conn, token} =
        req(token, "GET", get_record_path(space, authority.did, @member_collection, member.did))

      assert member_conn.status == 200
      published_member = OAuthCase.json(member_conn)["value"]
      assert published_member["read"] == true
      assert published_member["write"] == true

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => authority.did,
          "collection" => @policy_collection,
          "rkey" => "direct",
          "record" => %{"policy" => policy}
        })

      assert_xrpc_error(conn, 400, "InvalidRequest")

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.putRecord", %{
          "space" => space,
          "repo" => authority.did,
          "collection" => @member_collection,
          "rkey" => member.did,
          "record" => %{"read" => true, "write" => true}
        })

      assert_xrpc_error(conn, 400, "InvalidRequest")

      {conn, _token} =
        req(token, "POST", "/xrpc/com.atproto.space.deleteRecord", %{
          "space" => space,
          "repo" => authority.did,
          "collection" => @policy_collection,
          "rkey" => "self"
        })

      assert_xrpc_error(conn, 400, "InvalidRequest")
    end

    test "grants a member read/write access and revokes it on removal", %{authority: authority} do
      token = oauth_user(authority, @all_scope)
      member = insert_repo_account("access-member")
      {space, token} = create_space!(token, member_policy(), %{"skey" => "member-access"})

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.putMembers", %{
          "space" => space,
          "members" => [%{"did" => member.did, "read" => true, "write" => true}]
        })

      assert conn.status == 200

      member_token = oauth_user(member, space_write_scope(authority.did))

      {conn, member_token} =
        req(member_token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => member.did,
          "collection" => collection(),
          "rkey" => "member-record",
          "record" => post_record("member write")
        })

      assert conn.status == 200

      {conn, member_token} =
        req(
          member_token,
          "GET",
          get_record_path(space, member.did, collection(), "member-record")
        )

      assert conn.status == 200
      assert OAuthCase.json(conn)["value"]["text"] == "member write"

      {conn, _token} =
        req(token, "POST", "/xrpc/com.atproto.memberspace.removeMembers", %{
          "space" => space,
          "dids" => [member.did]
        })

      assert conn.status == 200

      {conn, _member_token} =
        req(
          member_token,
          "GET",
          get_record_path(space, member.did, collection(), "member-record")
        )

      assert_xrpc_error(conn, 400, "SpaceNotFound")
    end
  end

  describe "blob isolation" do
    test "serves space blobs through the space perimeter only", %{authority: authority} do
      token = oauth_user(authority, @blob_scope)
      {space, token} = create_space!(token, personal_policy(), %{"skey" => "blobs"})
      repo = authority.did
      bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 1, 2, 3, 4, 5>>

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
      assert is_binary(cid)

      record = %{
        "$type" => "app.bsky.feed.post",
        "text" => "space blob",
        "createdAt" => "2026-01-01T00:00:00.000Z",
        "embed" => %{
          "$type" => "app.bsky.embed.images",
          "images" => [%{"alt" => "test pixel", "image" => blob}]
        }
      }

      {conn, token} =
        req(token, "POST", "/xrpc/com.atproto.space.createRecord", %{
          "space" => space,
          "repo" => repo,
          "collection" => collection(),
          "rkey" => "blob-record",
          "record" => record
        })

      assert conn.status == 200

      path =
        q("/xrpc/com.atproto.space.getBlob", %{
          "space" => space,
          "repo" => repo,
          "cid" => cid
        })

      {conn, token} = req(token, "GET", path)
      assert conn.status == 200
      assert conn.resp_body == bytes
      assert conn |> get_resp_header("content-type") |> Enum.join(" ") =~ "image/png"
      assert conn |> get_resp_header("x-content-type-options") |> Enum.join(" ") == "nosniff"

      path =
        q("/xrpc/com.atproto.space.listBlobs", %{
          "space" => space,
          "repo" => repo
        })

      {conn, _token} = req(token, "GET", path)
      assert conn.status == 200
      assert cid in OAuthCase.json(conn)["cids"]

      sync_blob_path =
        q("/xrpc/com.atproto.sync.getBlob", %{
          "did" => repo,
          "cid" => cid
        })

      sync_blob_conn =
        build_conn(:get, sync_blob_path)
        |> dispatch(Endpoint, :get, sync_blob_path)

      assert sync_blob_conn.status in [400, 404]

      sync_list_path =
        q("/xrpc/com.atproto.sync.listBlobs", %{"did" => repo})

      sync_list_conn =
        build_conn(:get, sync_list_path)
        |> dispatch(Endpoint, :get, sync_list_path)

      if sync_list_conn.status == 200 do
        refute cid in Map.get(OAuthCase.json(sync_list_conn), "cids", [])
      else
        assert sync_list_conn.status in [400, 404]
      end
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

  defp raw_req(
         %{key: key, token: access_token, nonce: nonce} = token,
         method,
         path,
         body,
         content_type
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
      |> put_req_header("content-type", content_type)

    conn = dispatch(conn, Endpoint, method_atom, path, body)
    next_nonce = OAuthCase.nonce_from(conn) || nonce

    {conn, %{token | nonce: next_nonce}}
  end

  defp create_space!(token, policy, opts) do
    body = Map.merge(%{"spaceType" => @space_type, "policy" => policy}, opts)

    {conn, token} =
      req(token, "POST", "/xrpc/com.atproto.space.createSpace", body)

    assert conn.status == 200
    {space_uri(OAuthCase.json(conn)), token}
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

  defp personal_policy do
    %{"$type" => "com.atproto.personalspace.policy"}
  end

  defp member_policy(overrides \\ %{}) do
    Map.merge(
      %{
        "$type" => "com.atproto.memberspace.policy",
        "publicRead" => false,
        "publicWrite" => false,
        "publishPolicy" => false,
        "publishMembers" => false
      },
      overrides
    )
  end

  defp space_read_scope(authority_did) do
    "atproto space:app.test.space?authority=#{authority_did}&action=read&collection=*"
  end

  defp space_write_scope(authority_did) do
    "atproto space:app.test.space?authority=#{authority_did}&action=read&action=create&action=update&action=delete&collection=*"
  end

  defp get_space_path(space) do
    q("/xrpc/com.atproto.space.getSpace", %{"space" => space})
  end

  defp list_members_path(space) do
    q("/xrpc/com.atproto.memberspace.listMembers", %{"space" => space})
  end

  defp get_record_path(space, repo, collection, rkey, extra \\ %{}) do
    q(
      "/xrpc/com.atproto.space.getRecord",
      Map.merge(
        %{
          "space" => space,
          "repo" => repo,
          "collection" => collection,
          "rkey" => rkey
        },
        extra
      )
    )
  end

  defp q(path, params) do
    path <> "?" <> URI.encode_query(params)
  end

  defp space_uri(%{"space" => %{"uri" => uri}}), do: uri
  defp space_uri(%{"space" => uri}) when is_binary(uri), do: uri

  defp view_uri(%{"space" => uri}) when is_binary(uri), do: uri
  defp view_uri(%{"uri" => uri}), do: uri
  defp view_uri(uri) when is_binary(uri), do: uri

  defp rkey_from_uri(%{"uri" => uri}), do: rkey_from_uri(uri)

  defp rkey_from_uri(uri) when is_binary(uri) do
    uri
    |> String.split("/")
    |> List.last()
  end

  defp blob_cid(%{"ref" => %{"$link" => cid}}), do: cid
  defp blob_cid(%{"ref" => cid}) when is_binary(cid), do: cid
  defp blob_cid(%{"cid" => cid}) when is_binary(cid), do: cid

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
