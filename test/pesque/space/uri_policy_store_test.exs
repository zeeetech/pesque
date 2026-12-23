defmodule Pesque.Space.UriPolicyStoreTest do
  use Pesque.DataCase, async: false

  import Bitwise

  alias Pesque.Crypto.LtHash
  alias Pesque.Space.Policy
  alias Pesque.Space.Store
  alias Pesque.Space.Uri
  alias Pesque.Tid

  @authority "did:plc:alice123"
  @other_authority "did:plc:bob456"
  @client "did:plc:client123"
  @other_client "did:plc:otherclient456"

  @personal_policy_type "com.atproto.personalspace.policy"
  @members_policy_type "com.atproto.memberspace.policy"
  @managed_policy_type "com.atproto.managedspace.policy"

  @personal_space_type "com.atproto.personalspace"
  @members_space_type "com.atproto.memberspace"

  @space_skey "space1"
  @collection "app.bsky.feed.post"
  @other_collection "com.example.other"
  @policy_collection "com.atproto.space.policy"
  @member_collection "com.atproto.memberspace.member"
  @managing_app "did:plc:manager123#app.bsky.feed.post"

  describe "Pesque.Tid" do
    test "valid?/1 accepts 13-character TIDs and rejects malformed values" do
      tid = Tid.encode(1_700_000_000_000_000 <<< 10)

      assert byte_size(tid) == 13
      assert Tid.valid?(tid)
      assert Tid.valid?("2" <> String.duplicate("a", 12))

      refute Tid.valid?("2" <> String.duplicate("a", 11))
      refute Tid.valid?("2" <> String.duplicate("a", 11) <> "!")
      refute Tid.valid?("k" <> String.duplicate("a", 12))
      refute Tid.valid?("z" <> String.duplicate("a", 12))
    end

    test "decode/1 and timestamp_us/1 round-trip with encode/1 and next/2" do
      timestamp_us = 1_700_000_000_000_000
      value = timestamp_us <<< 10
      tid = Tid.encode(value)

      assert {:ok, ^value} = Tid.decode(tid)
      assert {:ok, ^timestamp_us} = Tid.timestamp_us(tid)

      {next_tid, next_value} = Tid.next(value, 7)

      assert Tid.valid?(next_tid)
      assert next_tid > tid
      assert next_value > value
      assert {:ok, ^next_value} = Tid.decode(next_tid)
      assert {:ok, next_timestamp_us} = Tid.timestamp_us(next_tid)
      assert next_timestamp_us >= timestamp_us

      assert :error = Tid.decode("too-short")
      assert :error = Tid.timestamp_us("too-short")
    end

    test "next_str/1 is strictly monotonic" do
      first = Tid.next_str("")
      second = Tid.next_str(first)
      third = Tid.next_str(second)

      assert Tid.valid?(first)
      assert Tid.valid?(second)
      assert Tid.valid?(third)
      assert first < second
      assert second < third
      assert Tid.valid?(Tid.next_str("not-a-tid"))
    end
  end

  describe "Pesque.Space.Uri" do
    test "parse_space/1 accepts valid space URIs" do
      uri_string = space_uri()

      assert {:ok, %Uri{} = uri} = Uri.parse_space(uri_string)
      assert uri.author_did == nil
      assert uri.collection == nil
      assert uri.rkey == nil
      assert uri.skey == @space_skey
      assert Uri.format_space(uri) == uri_string
      assert Uri.to_string(uri) == uri_string
    end

    test "parse_space/1 rejects invalid schemes, DIDs, NSIDs, skeys, and extra segments" do
      assert {:error, :invalid_space_uri} =
               Uri.parse_space("https://#{@authority}/#{@members_space_type}/#{@space_skey}")

      assert {:error, :invalid_space_uri} =
               Uri.parse_space("at:space/did:PLC:alice/#{@members_space_type}/#{@space_skey}")

      assert {:error, :invalid_space_uri} =
               Uri.parse_space("at:space/did:plc:/#{@members_space_type}/#{@space_skey}")

      assert {:error, :invalid_space_uri} =
               Uri.parse_space("at:space/#{@authority}/Space.type/#{@space_skey}")

      assert {:error, :invalid_space_uri} =
               Uri.parse_space("at:space/#{@authority}/space/#{@space_skey}")

      assert {:error, :invalid_space_uri} =
               Uri.parse_space("at:space/#{@authority}/#{@members_space_type}/bad%20skey")

      assert {:error, :invalid_space_uri} =
               Uri.parse_space(
                 "at:space/#{@authority}/#{@members_space_type}/#{@space_skey}/extra"
               )
    end

    test "parse_record/1 accepts valid record URIs" do
      uri_string = record_uri()

      assert {:ok, %Uri{} = uri} = Uri.parse_record(uri_string)
      assert uri.space_did == @authority
      assert uri.space_type == @members_space_type
      assert uri.skey == @space_skey
      assert uri.author_did == @other_authority
      assert uri.collection == @collection
      assert uri.rkey == "post1"
      assert Uri.format_record(uri) == uri_string
      assert Uri.to_string(uri) == uri_string
    end

    test "parse_record/1 rejects invalid author DIDs, collections, rkeys, and extra segments" do
      valid = "at:space/#{@authority}/#{@members_space_type}/#{@space_skey}"

      assert {:error, :invalid_space_uri} =
               Uri.parse_record("#{valid}/did:PLC:author/#{@collection}/post1")

      assert {:error, :invalid_space_uri} =
               Uri.parse_record("#{valid}/#{@other_authority}/Space.type/post1")

      assert {:error, :invalid_space_uri} =
               Uri.parse_record("#{valid}/#{@other_authority}/#{@collection}/bad%20rkey")

      assert {:error, :invalid_space_uri} =
               Uri.parse_record("#{valid}/#{@other_authority}/#{@collection}/post1/extra")

      assert {:error, :invalid_space_uri} =
               Uri.parse_record("#{valid}/#{@other_authority}/#{@collection}")
    end

    test "parse/1 dispatches and new/3 and the formatters round-trip" do
      assert {:ok, %Uri{} = parsed_space} = Uri.parse(space_uri())
      assert parsed_space.author_did == nil

      assert {:ok, %Uri{} = parsed_record} = Uri.parse(record_uri())
      assert parsed_record.author_did == @other_authority

      assert {:ok, %Uri{} = uri} = Uri.new(@authority, @members_space_type, "space2")
      assert Uri.format_space(uri) == "at:space/#{@authority}/#{@members_space_type}/space2"

      assert Uri.format_space(@authority, @members_space_type, "space2") ==
               "at:space/#{@authority}/#{@members_space_type}/space2"

      assert Uri.format_record(
               @authority,
               @members_space_type,
               "space2",
               @other_authority,
               @collection,
               "post1"
             ) ==
               "at:space/#{@authority}/#{@members_space_type}/space2/#{@other_authority}/#{@collection}/post1"

      assert {:error, :invalid_space_uri} = Uri.new("not-a-did", @members_space_type, "space2")
      assert {:error, :invalid_space_uri} = Uri.new(@authority, "Space.type", "space2")
      assert {:error, :invalid_space_uri} = Uri.new(@authority, @members_space_type, "bad skey")
      assert {:error, :invalid_space_uri} = Uri.parse("at:space/not-a-uri")
    end

    test "the component validators reject malformed values" do
      assert Uri.valid_did?(@authority)
      refute Uri.valid_did?("did:PLC:alice")
      refute Uri.valid_did?("did:plc:")
      refute Uri.valid_did?("not-a-did")

      assert Uri.valid_nsid?(@members_space_type)
      assert Uri.valid_nsid?(@collection)
      refute Uri.valid_nsid?("space")
      refute Uri.valid_nsid?("Space.type")
      refute Uri.valid_nsid?("space..type")

      assert Uri.valid_rkey?("self")
      assert Uri.valid_skey?("self")
      assert Uri.valid_skey?(@space_skey)
      refute Uri.valid_rkey?("")
      refute Uri.valid_rkey?(".")
      refute Uri.valid_rkey?("..")
      refute Uri.valid_rkey?("a/b")
      refute Uri.valid_rkey?(String.duplicate("a", 513))
      refute Uri.valid_skey?("bad skey")
    end
  end

  describe "Pesque.Space.Policy" do
    test "normalize/1 handles personal, member, and managed policies" do
      assert {:ok, %{"$type" => @personal_policy_type} = personal} =
               Policy.normalize(%{
                 "$type" => @personal_policy_type,
                 "publicRead" => true,
                 "ignored" => "value"
               })

      assert map_size(personal) == 1

      assert {:ok,
              %{
                "$type" => @members_policy_type,
                "publicRead" => false,
                "publicWrite" => false,
                "publishPolicy" => publish_policy,
                "publishMembers" => false
              } = default_members} = Policy.normalize(%{"$type" => @members_policy_type})

      assert is_boolean(publish_policy)
      refute Map.has_key?(default_members, "allowedApps")

      assert {:ok, members} =
               Policy.normalize(%{
                 "$type" => @members_policy_type,
                 "publicRead" => true,
                 "publicWrite" => true,
                 "publishPolicy" => publish_policy,
                 "publishMembers" => true,
                 "allowedApps" => [@client, @client, @other_client],
                 "ignored" => "value"
               })

      assert members["publicRead"] == true
      assert members["publicWrite"] == true
      assert members["publishPolicy"] == publish_policy
      assert members["publishMembers"] == true
      assert members["allowedApps"] == [@client, @other_client]
      refute Map.has_key?(members, "ignored")

      assert {:ok,
              %{
                "$type" => @managed_policy_type,
                "managingApp" => @managing_app,
                "publishPolicy" => managed_publish_policy
              } = managed} =
               Policy.normalize(%{
                 "$type" => @managed_policy_type,
                 "managingApp" => @managing_app
               })

      assert is_boolean(managed_publish_policy)
      assert map_size(managed) == 3

      assert {:error, :invalid_policy} =
               Policy.normalize(%{"$type" => @members_policy_type, "publicRead" => "yes"})

      assert {:error, :invalid_policy} =
               Policy.normalize(%{"$type" => @members_policy_type, "allowedApps" => "not-a-list"})

      assert {:error, :invalid_policy} =
               Policy.normalize(%{"$type" => @members_policy_type, "allowedApps" => [1]})

      assert {:error, :invalid_policy} = Policy.normalize(%{"$type" => @managed_policy_type})

      assert {:error, :invalid_policy} =
               Policy.normalize(%{
                 "$type" => @managed_policy_type,
                 "managingApp" => "did:plc:manager123"
               })

      assert {:error, :invalid_policy} =
               Policy.normalize(%{
                 "$type" => @managed_policy_type,
                 "managingApp" => "not-a-did#service"
               })

      assert {:error, :invalid_policy} = Policy.normalize(%{})
      assert {:error, :unsupported_policy} = Policy.normalize(%{"$type" => "com.example.unknown"})
    end

    test "normalize_members/1 normalizes, validates, and de-duplicates members" do
      assert {:ok, members} =
               Policy.normalize_members([
                 %{"did" => @other_authority, "read" => true, "write" => false},
                 %{"did" => @client, "read" => false, "write" => true},
                 %{"did" => @other_authority, "read" => false, "write" => true}
               ])

      assert length(members) == 2

      assert Enum.find(members, &(&1.did == @other_authority)) ==
               %{did: @other_authority, can_read: false, can_write: true}

      assert Enum.find(members, &(&1.did == @client)) ==
               %{did: @client, can_read: false, can_write: true}

      assert {:error, :invalid_members} = Policy.normalize_members([:not_a_member])

      assert {:error, :invalid_members} =
               Policy.normalize_members([%{"read" => true, "write" => true}])

      assert {:error, :invalid_members} = Policy.normalize_members(:not_a_list)
    end

    test "policy_collection?/1, policy_record/1, and member_record/2 build canonical records" do
      assert Policy.policy_collection?(@policy_collection)
      assert Policy.policy_collection?(@member_collection)
      refute Policy.policy_collection?(@collection)

      policy = members_policy()

      assert Policy.policy_record(policy) == %{
               "$type" => @policy_collection,
               "policy" => policy
             }

      assert Policy.member_record(true, false) == %{
               "$type" => @member_collection,
               "read" => true,
               "write" => false
             }
    end

    test "app_authorized?/2 allows every app when allowedApps is absent or empty" do
      assert Policy.app_authorized?(%{}, @client)
      assert Policy.app_authorized?(%{}, @other_client)
      assert Policy.app_authorized?(%{"allowedApps" => nil}, @client)
      assert Policy.app_authorized?(%{"allowedApps" => nil}, @other_client)

      assert Policy.app_authorized?(%{"allowedApps" => [@client]}, @client)
      refute Policy.app_authorized?(%{"allowedApps" => [@client]}, @other_client)
      refute Policy.app_authorized?(%{"allowedApps" => "not-a-list"}, @client)
    end

    test "personalspace authorization is owner-only" do
      policy = personal_policy()
      space = @authority

      assert {:ok, true} = Policy.authorize_repo(policy, space, @authority, :read, [])
      assert {:ok, true} = Policy.authorize_repo(policy, space, @authority, :write, [])
      assert :ok = Policy.authorize_read(policy, space, @authority, [])
      assert :ok = Policy.authorize_write(policy, space, @authority, [])

      assert {:ok, false} = Policy.authorize_repo(policy, space, @other_authority, :read, [])
      assert {:ok, false} = Policy.authorize_repo(policy, space, @other_authority, :write, [])

      assert {:error, :space_not_found} =
               Policy.authorize_read(policy, space, @other_authority, [])

      assert {:error, :not_authorized} =
               Policy.authorize_write(policy, space, @other_authority, [])
    end

    test "memberspace authorization follows member flags and public flags" do
      policy = members_policy()
      space = @authority
      reader = member(@other_authority, true, false)
      writer = member(@other_authority, false, true)

      assert {:ok, true} =
               Policy.authorize_repo(policy, space, @other_authority, :read, member: reader)

      assert :ok = Policy.authorize_read(policy, space, @other_authority, member: reader)

      assert {:ok, true} =
               Policy.authorize_repo(policy, space, @other_authority, :write, member: writer)

      assert :ok = Policy.authorize_write(policy, space, @other_authority, member: writer)

      assert {:ok, false} =
               Policy.authorize_repo(policy, space, @other_authority, :read, member: nil)

      assert {:error, :space_not_found} =
               Policy.authorize_read(policy, space, @other_authority, member: nil)

      assert {:error, :not_authorized} =
               Policy.authorize_write(policy, space, @other_authority, member: nil)

      public_read = members_policy(%{"publicRead" => true})
      assert :ok = Policy.authorize_read(public_read, space, @other_authority, [])

      public_write = members_policy(%{"publicWrite" => true})
      assert :ok = Policy.authorize_write(public_write, space, @other_authority, [])

      explicit_no_write = member(@other_authority, true, false)

      assert {:ok, false} =
               Policy.authorize_repo(public_write, space, @other_authority, :write,
                 member: explicit_no_write
               )

      assert {:error, :not_authorized} =
               Policy.authorize_write(public_write, space, @other_authority,
                 member: explicit_no_write
               )

      lookup = fn did ->
        if did == @other_authority, do: reader, else: nil
      end

      assert :ok = Policy.authorize_read(policy, space, @other_authority, member_lookup: lookup)

      assert {:error, :space_not_found} =
               Policy.authorize_read(policy, space, @client, member_lookup: lookup)
    end

    test "memberspace authorization enforces allowedApps" do
      policy = members_policy(%{"publicRead" => true, "allowedApps" => [@client]})
      space = @authority

      assert :ok = Policy.authorize_read(policy, space, @other_authority, client_id: @client)

      assert {:error, :app_not_authorized} =
               Policy.authorize_read(policy, space, @other_authority, client_id: @other_client)

      assert :ok =
               Policy.authorize_read(policy, space, @authority,
                 client_id: @other_client,
                 bypass_app_check_for_authority: true
               )
    end

    test "managedspace authorization always allows the authority and delegates writers" do
      policy = managed_policy()
      space = @authority

      assert :ok = Policy.authorize_read(policy, space, @authority, [])
      assert :ok = Policy.authorize_write(policy, space, @authority, [])

      checker = fn attrs ->
        assert attrs.space == space
        assert attrs.managing_app == @managing_app
        assert attrs.repo == @other_authority
        assert attrs.client_id == @client
        {:ok, %{read: true, write: false}}
      end

      assert {:ok, true} =
               Policy.authorize_repo(policy, space, @other_authority, :read,
                 managed_checker: checker,
                 client_id: @client
               )

      assert :ok =
               Policy.authorize_read(policy, space, @other_authority,
                 managed_checker: checker,
                 client_id: @client
               )

      assert {:ok, false} =
               Policy.authorize_repo(policy, space, @other_authority, :write,
                 managed_checker: checker,
                 client_id: @client
               )

      assert {:error, :not_authorized} =
               Policy.authorize_write(policy, space, @other_authority,
                 managed_checker: checker,
                 client_id: @client
               )

      writer_checker = fn _attrs -> {:ok, %{read: false, write: true}} end

      assert {:ok, false} =
               Policy.authorize_repo(policy, space, @other_authority, :read,
                 managed_checker: writer_checker
               )

      assert :ok =
               Policy.authorize_write(policy, space, @other_authority,
                 managed_checker: writer_checker
               )

      failure_checker = fn _attrs -> {:error, :upstream_failure} end

      assert {:error, :upstream_failure} =
               Policy.authorize_repo(policy, space, @other_authority, :read,
                 managed_checker: failure_checker
               )

      assert {:error, :upstream_failure} =
               Policy.authorize_read(policy, space, @other_authority,
                 managed_checker: failure_checker
               )
    end
  end

  describe "Pesque.Space.Store" do
    setup do
      ref = space_ref()
      policy = members_policy(%{"publicRead" => true})

      assert {:ok, _created} = Store.create_space(ref, policy)

      %{ref: ref, policy: policy}
    end

    test "create_space/2,3, get_space/1, get_active_space/1, and list_spaces/1", %{
      ref: ref,
      policy: policy
    } do
      expected_space = space_uri()
      expected_space2 = space_uri(@authority, @members_space_type, "space2")

      assert {:ok, %{space: ^expected_space2, commit: nil}} =
               Store.create_space(space_ref("space2"), policy)

      assert {:error, :space_already_exists} = Store.create_space(ref, policy)

      assert {:ok,
              %{
                space_did: @authority,
                space_type: @members_space_type,
                skey: @space_skey,
                space: ^expected_space,
                policy: ^policy,
                allowed_apps: _allowed_apps,
                deleted_at: nil
              }} = Store.get_space(ref)

      assert {:ok, %{space_did: @authority, deleted_at: nil}} = Store.get_active_space(ref)

      other_ref = space_ref(@other_authority, @members_space_type, "space1")
      assert {:ok, _created} = Store.create_space(other_ref, policy)

      assert {:ok, %{spaces: alice_spaces, cursor: nil}} =
               Store.list_spaces(authority: @authority)

      assert Enum.any?(alice_spaces, &(&1.space == expected_space))
      refute Enum.any?(alice_spaces, &(&1.space == Uri.to_string(other_ref)))

      assert {:error, :space_not_found} = Store.get_space(space_ref("missing"))
      assert {:error, :space_not_found} = Store.get_active_space(space_ref("missing"))
    end

    test "create_space/3 applies publish_writes", %{policy: policy} do
      ref = space_ref("space-with-writes")

      write =
        {:create, @collection, "seed", record_value(@collection, "seed"), nil}

      assert {:ok, %{commit: commit}} = Store.create_space(ref, policy, [write])
      assert is_binary(commit)

      assert {:ok, %{value: value}} = Store.get_record(ref, @authority, @collection, "seed")
      assert value["text"] == "seed"
    end

    test "list_spaces/1 filters by type and paginates with a cursor", %{policy: policy} do
      assert {:ok, _} = Store.create_space(space_ref("space2"), policy)
      assert {:ok, _} = Store.create_space(space_ref("space3"), policy)

      assert {:ok, %{spaces: page1, cursor: cursor}} =
               Store.list_spaces(
                 authority: @authority,
                 type: @members_space_type,
                 limit: 2
               )

      assert length(page1) == 2
      assert is_binary(cursor)

      assert {:ok, %{spaces: page2, cursor: nil}} =
               Store.list_spaces(
                 authority: @authority,
                 type: @members_space_type,
                 limit: 2,
                 cursor: cursor
               )

      assert length(page2) == 1

      uris = Enum.map(page1 ++ page2, & &1.space)
      assert uris == Enum.sort(uris)

      assert {:ok, _} =
               Store.create_space(
                 space_ref(@authority, @personal_space_type, "personal1"),
                 personal_policy()
               )

      assert {:ok, %{spaces: member_spaces}} =
               Store.list_spaces(authority: @authority, type: @members_space_type)

      assert Enum.all?(member_spaces, &(&1.space_type == @members_space_type))
      assert Enum.any?(member_spaces, &(&1.space == space_uri()))
    end

    test "update_space/2,3 updates policy, clears members, and applies publish_writes", %{
      ref: ref
    } do
      {:ok, [member]} =
        Policy.normalize_members([
          %{"did" => @other_authority, "read" => true, "write" => true}
        ])

      assert {:ok, _} = Store.put_members(ref, [member])
      assert %{did: @other_authority} = Store.get_member(ref, @other_authority)

      new_policy = members_policy(%{"publicRead" => false, "publicWrite" => true})

      assert {:ok,
              %{
                space: space,
                policy: ^new_policy,
                removed_writers: removed_writers
              }} = Store.update_space(ref, new_policy, clear_members: true)

      assert space == space_uri()
      assert is_list(removed_writers)
      assert {:ok, %{members: [], cursor: nil}} = Store.list_members(ref, [])

      write =
        {:create, @collection, "published", record_value(@collection, "published"), nil}

      assert {:ok, %{commit: commit}} =
               Store.update_space(ref, new_policy, publish_writes: [write])

      assert is_binary(commit)

      assert {:ok, %{value: value}} =
               Store.get_record(ref, @authority, @collection, "published")

      assert value["text"] == "published"
    end

    test "delete_space/1 tombstones a space and list_spaces/1 excludes it", %{ref: ref} do
      expected_space = space_uri()

      assert {:ok, %{space: ^expected_space, deleted_at: deleted_at}} = Store.delete_space(ref)
      assert not is_nil(deleted_at)

      assert {:error, :space_deleted} = Store.get_active_space(ref)
      assert {:ok, %{deleted_at: ^deleted_at}} = Store.get_space(ref)

      assert {:ok, %{spaces: spaces}} = Store.list_spaces(authority: @authority)
      refute Enum.any?(spaces, &(&1.space == expected_space))

      assert {:error, :space_deleted} = Store.delete_space(ref)
      assert {:error, :space_already_exists} = Store.create_space(ref, members_policy())
    end

    test "put_members/2,3, get_member/2, list_members/2, and all_members/1", %{ref: ref} do
      {:ok, members} =
        Policy.normalize_members([
          %{"did" => @other_authority, "read" => true, "write" => false},
          %{"did" => @client, "read" => false, "write" => true}
        ])

      assert {:ok, %{commit: nil, removed_writers: []}} = Store.put_members(ref, members)

      assert %{did: @other_authority, can_read: true, can_write: false, added_at: _} =
               Store.get_member(ref, @other_authority)

      assert %{did: @client, can_read: false, can_write: true, added_at: _} =
               Store.get_member(ref, @client)

      assert is_nil(Store.get_member(ref, "did:plc:missing123"))

      expected_dids = Enum.sort([@other_authority, @client])

      assert {:ok, %{members: listed, cursor: nil}} = Store.list_members(ref, [])
      assert Enum.map(listed, & &1.did) == expected_dids
      assert Enum.map(Store.all_members(ref), & &1.did) == expected_dids

      assert {:ok, %{members: [first], cursor: cursor}} =
               Store.list_members(ref, limit: 1)

      assert first.did == hd(expected_dids)
      assert is_binary(cursor)

      assert {:ok, %{members: [second], cursor: nil}} =
               Store.list_members(ref, limit: 1, cursor: cursor)

      assert second.did == List.last(expected_dids)

      updated = [member(@other_authority, false, true)]
      assert {:ok, %{removed_writers: []}} = Store.put_members(ref, updated)

      assert %{did: @other_authority, can_read: false, can_write: true} =
               Store.get_member(ref, @other_authority)

      assert {:ok, %{commit: nil, removed_writers: removed_writers}} =
               Store.remove_members(ref, [@other_authority, "did:plc:missing123"])

      assert is_list(removed_writers)
      assert is_nil(Store.get_member(ref, @other_authority))
      assert %{did: @client} = Store.get_member(ref, @client)
    end

    test "apply_writes/3,4 creates, updates, and deletes records", %{ref: ref} do
      value = record_value(@collection, "one")

      assert {:ok,
              %{
                rev: rev,
                space_rev: space_rev,
                commit_cid: commit_cid,
                data: data,
                results: [created]
              }} =
               Store.apply_writes(
                 ref,
                 @authority,
                 [{:create, @collection, "post1", value, nil}],
                 []
               )

      assert is_binary(rev)
      assert is_binary(space_rev)
      assert is_binary(commit_cid)
      assert is_binary(data)
      assert created.action == :create
      assert created.validation_status == "unknown"
      assert is_binary(created.cid)

      assert created.uri ==
               Uri.format_record(
                 @authority,
                 @members_space_type,
                 @space_skey,
                 @authority,
                 @collection,
                 "post1"
               )

      assert {:error, :space_record_already_exists} =
               Store.apply_writes(ref, @authority, [
                 {:create, @collection, "post1", value, nil}
               ])

      assert {:ok, %{cid: created_cid, value: stored}} =
               Store.get_record(ref, @authority, @collection, "post1", created.cid)

      assert created_cid == created.cid
      assert stored["text"] == "one"

      assert {:error, :space_record_not_found} =
               Store.get_record(ref, @authority, @collection, "post1", "not-the-current-cid")

      updated_value = record_value(@collection, "two")

      assert {:ok, %{results: [updated]}} =
               Store.apply_writes(ref, @authority, [
                 {:update, @collection, "post1", updated_value, created.cid}
               ])

      assert updated.action == :update
      assert updated.cid != created.cid

      assert {:ok, %{cid: updated_cid, value: updated_stored}} =
               Store.get_record(ref, @authority, @collection, "post1", updated.cid)

      assert updated_cid == updated.cid
      assert updated_stored["text"] == "two"

      assert {:error, :space_record_not_found} =
               Store.apply_writes(ref, @authority, [
                 {:update, @collection, "missing", updated_value, nil}
               ])

      assert {:error, :space_record_not_found} =
               Store.apply_writes(ref, @authority, [
                 {:delete, @collection, "missing", nil}
               ])

      assert {:ok, %{results: [deleted]}} =
               Store.apply_writes(ref, @authority, [
                 {:delete, @collection, "post1", updated.cid}
               ])

      assert deleted.action == :delete

      assert {:error, :space_record_not_found} =
               Store.get_record(ref, @authority, @collection, "post1")
    end

    test "list_records/3,4 supports cursors, limits, reverse, and excluded values", %{ref: ref} do
      create_record!(ref, "a")
      create_record!(ref, "b")
      create_record!(ref, "c")

      expected_a = record_uri(@space_skey, "a", @authority)
      expected_b = record_uri(@space_skey, "b", @authority)
      expected_c = record_uri(@space_skey, "c", @authority)

      assert {:ok, %{records: page1, cursor: cursor}} =
               Store.list_records(ref, @authority, @collection, limit: 2)

      assert Enum.map(page1, & &1["uri"]) == [expected_a, expected_b]
      assert cursor == "b"

      assert {:ok, %{records: page2, cursor: nil}} =
               Store.list_records(ref, @authority, @collection,
                 limit: 2,
                 cursor: cursor
               )

      assert Enum.map(page2, & &1["uri"]) == [expected_c]

      assert {:ok, %{records: reversed}} =
               Store.list_records(ref, @authority, @collection, reverse: true, limit: 2)

      assert Enum.map(reversed, & &1["uri"]) == [expected_c, expected_b]

      assert {:ok, %{records: without_values}} =
               Store.list_records(ref, @authority, @collection, exclude_values: true)

      assert Enum.all?(without_values, &Map.has_key?(&1, "uri"))
      assert Enum.all?(without_values, &Map.has_key?(&1, "cid"))
      refute Enum.any?(without_values, &Map.has_key?(&1, "value"))
    end

    test "clear_records/2,3 deletes records and honors keep_collections", %{ref: ref} do
      create_record!(ref, "post1")
      create_record!(ref, "other1", collection: @other_collection)

      assert {:ok, %{deleted_count: 1}} =
               Store.clear_records(ref, @authority, [@collection])

      assert {:ok, _} = Store.get_record(ref, @authority, @collection, "post1")

      assert {:error, :space_record_not_found} =
               Store.get_record(ref, @authority, @other_collection, "other1")

      assert {:ok, %{deleted_count: 1}} = Store.clear_records(ref, @authority)
      assert {:ok, nil} = Store.clear_records(ref, @authority)
    end

    test "swap_cid is enforced for updates and deletes", %{ref: ref} do
      first = create_record!(ref, "post1")
      second = create_record!(ref, "post2")

      assert {:error, :bad_record_swap} =
               Store.apply_writes(ref, @authority, [
                 {:update, @collection, "post1", record_value(@collection, "changed"), second.cid}
               ])

      assert {:ok, %{results: [updated]}} =
               Store.apply_writes(ref, @authority, [
                 {:update, @collection, "post1", record_value(@collection, "changed"), first.cid}
               ])

      assert updated.cid != first.cid

      assert {:error, :bad_record_swap} =
               Store.apply_writes(ref, @authority, [
                 {:delete, @collection, "post1", first.cid}
               ])

      assert {:ok, %{results: [deleted]}} =
               Store.apply_writes(ref, @authority, [
                 {:delete, @collection, "post1", updated.cid}
               ])

      assert deleted.action == :delete
    end

    test "LtHash data is continuous across create, update, and delete", %{ref: ref} do
      create_value = record_value(@collection, "one")

      assert {:ok, %{data: created_data, results: [created]}} =
               Store.apply_writes(ref, @authority, [
                 {:create, @collection, "post1", create_value, nil}
               ])

      expected_created =
        LtHash.empty()
        |> LtHash.add_record(@collection, "post1", created.cid)
        |> LtHash.digest()

      assert created_data == expected_created

      update_value = record_value(@collection, "two")

      assert {:ok, %{data: updated_data, results: [updated]}} =
               Store.apply_writes(ref, @authority, [
                 {:update, @collection, "post1", update_value, created.cid}
               ])

      expected_updated =
        LtHash.empty()
        |> LtHash.add_record(@collection, "post1", created.cid)
        |> LtHash.remove_record(@collection, "post1", created.cid)
        |> LtHash.add_record(@collection, "post1", updated.cid)
        |> LtHash.digest()

      assert updated_data == expected_updated
      assert updated_data != created_data

      assert {:ok, %{data: deleted_data, results: [deleted]}} =
               Store.apply_writes(ref, @authority, [
                 {:delete, @collection, "post1", updated.cid}
               ])

      assert deleted.action == :delete
      assert deleted_data == LtHash.digest(LtHash.empty())
    end

    test "space_ops records writes and list_ops/2,3 orders and paginates", %{ref: ref} do
      created = create_record!(ref, "post1")

      assert {:ok, %{results: [updated]}} =
               Store.apply_writes(ref, @authority, [
                 {:update, @collection, "post1", record_value(@collection, "updated"),
                  created.cid}
               ])

      assert {:ok, %{results: [deleted]}} =
               Store.apply_writes(ref, @authority, [
                 {:delete, @collection, "post1", updated.cid}
               ])

      assert deleted.action == :delete

      assert {:ok, %{ops: ops, cursor: nil}} = Store.list_ops(ref, @authority)
      assert Enum.map(ops, & &1.action) == ["create", "update", "delete"]
      assert Enum.map(ops, & &1.rkey) == ["post1", "post1", "post1"]
      assert Enum.all?(ops, &(&1.writer_did == @authority))
      assert Enum.map(ops, & &1.rev) == Enum.sort(Enum.map(ops, & &1.rev))

      assert {:ok, %{ops: [first_op], cursor: cursor}} =
               Store.list_ops(ref, @authority, limit: 1)

      assert first_op.action == "create"
      assert is_binary(cursor)

      assert {:ok, %{ops: [second_op]}} =
               Store.list_ops(ref, @authority, limit: 1, cursor: cursor)

      assert second_op.action == "update"
      assert second_op.seq > first_op.seq
    end

    test "space_record_blobs tracks blob references and removes them with records", %{ref: ref} do
      first = create_record!(ref, "post1")

      blob_value = %{
        "$type" => @other_collection,
        "text" => "record with a blob",
        "image" => %{"$type" => "blob", "ref" => %{"$link" => first.cid}}
      }

      assert {:ok, %{results: [blob_record]}} =
               Store.apply_writes(ref, @authority, [
                 {:create, @other_collection, "blob1", blob_value, nil}
               ])

      assert Store.blob_in_space?(ref, @authority, first.cid)

      assert {:ok, %{cids: cids, cursor: nil}} =
               Store.list_blobs(ref, @authority, limit: 1)

      assert first.cid in cids

      assert {:ok, %{results: [_deleted]}} =
               Store.apply_writes(ref, @authority, [
                 {:delete, @other_collection, "blob1", blob_record.cid}
               ])

      refute Store.blob_in_space?(ref, @authority, first.cid)

      assert {:ok, %{cids: after_delete}} = Store.list_blobs(ref, @authority)
      refute first.cid in after_delete
    end
  end

  defp space_ref(
         authority \\ @authority,
         space_type \\ @members_space_type,
         skey \\ @space_skey
       ) do
    {authority, space_type, skey} =
      if String.starts_with?(authority, "did:") do
        {authority, space_type, skey}
      else
        {@authority, @members_space_type, authority}
      end

    {:ok, ref} = Uri.new(authority, space_type, skey)
    ref
  end

  defp space_uri(
         authority \\ @authority,
         space_type \\ @members_space_type,
         skey \\ @space_skey
       ) do
    Uri.format_space(authority, space_type, skey)
  end

  defp record_uri(skey \\ @space_skey, rkey \\ "post1", author_did \\ @other_authority) do
    Uri.format_record(
      @authority,
      @members_space_type,
      skey,
      author_did,
      @collection,
      rkey
    )
  end

  defp personal_policy do
    {:ok, policy} = Policy.normalize(%{"$type" => @personal_policy_type})
    policy
  end

  defp members_policy(overrides \\ %{}) do
    defaults = %{
      "$type" => @members_policy_type,
      "publicRead" => false,
      "publicWrite" => false
    }

    {:ok, policy} = Policy.normalize(Map.merge(defaults, overrides))
    policy
  end

  defp managed_policy(overrides \\ %{}) do
    defaults = %{
      "$type" => @managed_policy_type,
      "managingApp" => @managing_app
    }

    {:ok, policy} = Policy.normalize(Map.merge(defaults, overrides))
    policy
  end

  defp member(did, can_read, can_write) do
    %{did: did, can_read: can_read, can_write: can_write}
  end

  defp record_value(collection, text) do
    %{"$type" => collection, "text" => text}
  end

  defp create_record!(ref, rkey, opts \\ []) do
    writer = Keyword.get(opts, :writer, @authority)
    collection = Keyword.get(opts, :collection, @collection)
    value = Keyword.get(opts, :value, record_value(collection, "text-#{rkey}"))

    assert {:ok, %{results: [result]}} =
             Store.apply_writes(ref, writer, [
               {:create, collection, rkey, value, nil}
             ])

    result
  end
end
