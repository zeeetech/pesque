defmodule Pesque.Space.PurgeAndMigrateTest do
  @moduledoc """
  Phase 4 end-to-end tests for the two places account data and space data meet:

    * an account deletion has to purge every space row the deletion summary
      counted, including the KEM key file, without touching another account's
      own space; and
    * a migration has to import DASL STAR space archives while the account is
      still deactivated, skip an empty space cleanly, and leave the public
      repository tables alone.
  """

  use Pesque.DataCase, async: false

  alias Pesque.Accounts
  alias Pesque.Accounts.User
  alias Pesque.Blob
  alias Pesque.CBOR
  alias Pesque.CID
  alias Pesque.Crypto.Star
  alias Pesque.Keys
  alias Pesque.Migrate
  alias Pesque.RepoStore
  alias Pesque.Space.Policy
  alias Pesque.Space.Store
  alias Pesque.Space.Uri

  @password "hunter2hunter2"
  @collection "app.bsky.feed.post"
  @memberspace_type "com.atproto.memberspace"
  @memberspace_policy_type "com.atproto.memberspace.policy"

  setup do
    previous = Application.get_all_env(:pesque)

    Application.put_env(:pesque, :mode, :multi)
    Application.put_env(:pesque, :identity, :plc)
    Application.put_env(:pesque, :plc_client, Pesque.Plc.TestClient)

    Pesque.FakeStore.put(:plc_submit_result, :ok)

    on_exit(fn ->
      Enum.each([:mode, :identity, :plc_client], &Application.delete_env(:pesque, &1))
      Enum.each(previous, fn {key, value} -> Application.put_env(:pesque, key, value) end)
    end)

    :ok
  end

  describe "account deletion purge parity" do
    test "purges every space row and key file while another account's space survives" do
      {:ok, alice} = create_account("alice")
      {:ok, bob} = create_account("bob")
      alice_did = alice.did
      bob_did = bob.did

      # create_account/4 mints a did:plc, so the KEM key is already there. The
      # explicit ensure is what the deletion path is expected to remove.
      assert {:ok, _kem} = Keys.ensure_kem(alice_did)
      assert File.exists?(Keys.kem_path(alice_did))

      alice_ref = space_ref!(alice_did, "alice-space")
      bob_ref = space_ref!(bob_did, "bob-space")
      policy = members_policy()

      create_space!(alice_ref, policy, [member(bob_did, true, true)])
      create_space!(bob_ref, policy, [member(alice_did, true, true)])

      # Alice's own space: a plain record and a record carrying a real blob.
      assert {:ok, _} =
               Store.apply_writes(alice_ref, alice_did, [
                 {:create, @collection, "alice-post", record_value("alice"), nil}
               ])

      assert {:ok, blob} = Blob.upload(alice_did, "space blob bytes", "text/plain")

      blob_record = %{
        "$type" => @collection,
        "text" => "alice blob post",
        "blob" => %{"$type" => "blob", "ref" => %{"$link" => blob.cid}}
      }

      assert {:ok, _} =
               Store.apply_writes(alice_ref, alice_did, [
                 {:create, @collection, "alice-blob", blob_record, nil}
               ])

      # Bob's own space: Bob's own record survives, Alice's contribution is in
      # scope for her purge.
      assert {:ok, _} =
               Store.apply_writes(bob_ref, bob_did, [
                 {:create, @collection, "bob-post", record_value("bob"), nil}
               ])

      assert {:ok, _} =
               Store.apply_writes(bob_ref, alice_did, [
                 {:create, @collection, "alice-in-bob", record_value("alice in bob"), nil}
               ])

      credential_id = "cred-" <> unique("id")

      assert {:ok, _credential} =
               Store.put_sync_credential(%{
                 id: credential_id,
                 space: alice_ref,
                 peer_did: bob_did,
                 direction: "inbound",
                 hpke_enc: :crypto.strong_rand_bytes(32),
                 mac_key: :crypto.strong_rand_bytes(32)
               })

      :ok = Store.revoke_sync_credential(alice_ref, credential_id)
      assert Store.credential_revoked?(credential_id)

      assert {:ok, _registration} =
               Store.upsert_registration(
                 alice_ref,
                 bob_did,
                 "https://sync.bob.example/notify"
               )

      assert {:ok, _registration} = Store.confirm_registration(alice_ref, bob_did)

      summary = Accounts.describe_deletion(alice)

      assert summary.kem_key_path == Keys.kem_path(alice_did)
      assert summary.rotation_key_path == Pesque.Plc.Keys.rotation_path(alice_did)

      assert summary.spaces == %{
               owned_spaces: 1,
               memberships: 1,
               writer_entries: 2,
               records: 3,
               blobs: 1,
               sync_credentials: 1,
               registrations: 1
             }

      assert {:ok, %{token: token}} = Accounts.request_account_delete(alice)
      assert {:ok, ^alice_did} = Accounts.delete_account(alice, alice_did, @password, token)

      refute Accounts.get_user(alice_did)
      refute File.exists?(Keys.kem_path(alice_did))

      assert Store.account_deletion_summary(alice_did) == %{
               owned_spaces: 0,
               memberships: 0,
               writer_entries: 0,
               records: 0,
               blobs: 0,
               sync_credentials: 0,
               registrations: 0
             }

      refute Store.credential_revoked?(credential_id)

      # Bob's own space and record are untouched.
      assert {:ok, _bob_space} = Store.get_active_space(bob_ref)
      assert {:ok, bob_post} = Store.get_record(bob_ref, bob_did, @collection, "bob-post")
      assert is_binary(bob_post.cid)
      assert %{writer_did: writer_did} = Store.get_writer(bob_ref, bob_did)
      assert writer_did == bob_did

      assert {:ok, [bob_record]} = Store.list_writer_records(bob_ref, bob_did)
      assert bob_record.rkey == "bob-post"

      # Alice's record inside Bob's space went with Alice.
      assert {:error, :space_record_not_found} =
               Store.get_record(bob_ref, alice_did, @collection, "alice-in-bob")
    end
  end

  describe "space migration" do
    test "imports STAR spaces, members and records while the account is still deactivated" do
      did = old_did()
      handle = unique("migrate") <> ".localhost"
      member_did = old_did()

      configure_happy_path(did, handle)

      first_space = space_uri(did, "space-one")
      second_space = space_uri(did, "space-two")
      policy = star_members_policy()

      meta_first =
        meta_star!(first_space, policy, [member(member_did, true, true)])

      meta_second = meta_star!(second_space, policy, [])

      record_value = %{"$type" => @collection, "text" => "imported"}
      record_cbor = CBOR.encode(record_value)
      record_cid = record_cbor |> CID.from_data() |> CID.to_string()

      repo_first =
        repo_star!(first_space, did, [
          %{
            collection: @collection,
            rkey: "post1",
            cid: record_cid,
            value_cbor: record_cbor
          }
        ])

      space_client = %{
        list_spaces: fn migrating_did ->
          case Accounts.get_user(migrating_did) do
            %User{active: active?} ->
              Pesque.FakeStore.put(:space_import_active, active?)

            nil ->
              Pesque.FakeStore.put(:space_import_missing, true)
          end

          {:ok, [first_space, second_space]}
        end,
        export_space_meta: fn
          ^first_space -> {:ok, meta_first}
          ^second_space -> {:ok, meta_second}
        end,
        get_space_repo: fn
          ^first_space, ^did -> {:ok, repo_first}
          ^second_space, ^did -> {:error, :not_found}
        end
      }

      assert {:ok, %{spaces: 2}} = run(handle, space_client: space_client)

      # The import ran before activate/3, so the account was still deactivated.
      assert Pesque.FakeStore.get(:space_import_active) == false
      assert Pesque.FakeStore.get(:space_import_missing) == nil

      user = Accounts.get_user(did)
      assert user.active
      assert RepoStore.get_meta("commit:" <> did)

      {:ok, first_ref} = Uri.parse_space(first_space)
      {:ok, second_ref} = Uri.parse_space(second_space)

      assert {:ok, _space} = Store.get_active_space(first_ref)
      assert {:ok, _space} = Store.get_active_space(second_ref)

      assert %{did: ^member_did, can_read: true, can_write: true} =
               Store.get_member(first_ref, member_did)

      assert %{writer_did: ^did} = Store.get_writer(first_ref, did)

      assert {:ok, imported} = Store.get_record(first_ref, did, @collection, "post1")
      assert imported.value["text"] == "imported"

      assert {:ok, [writer_record]} = Store.list_writer_records(first_ref, did)
      assert writer_record.rkey == "post1"
      assert writer_record.value_cbor == record_cbor

      # The empty space landed from the meta archive alone.
      assert Store.get_writer(second_ref, did) == nil
      assert {:ok, []} = Store.list_writer_records(second_ref, did)

      # Space records never become public repository records.
      assert RepoStore.record_count(did) == 0
    end

    test "a migration without a space client still answers :ok" do
      did = old_did()
      handle = unique("plain") <> ".localhost"

      configure_happy_path(did, handle)

      assert :ok = run(handle)
      assert Accounts.get_user(did).active
    end
  end

  # ---------------------------------------------------------------------------
  # account/space fixtures
  # ---------------------------------------------------------------------------

  defp create_account(name) do
    username = unique(name)
    Accounts.create_account(username <> ".localhost", username <> "@localhost", @password)
  end

  defp space_ref!(did, skey) do
    {:ok, ref} = Uri.new(did, @memberspace_type, skey)
    ref
  end

  defp space_uri(did, skey), do: Uri.format_space(did, @memberspace_type, skey)

  defp members_policy do
    {:ok, policy} = Policy.normalize(%{"$type" => @memberspace_policy_type})
    policy
  end

  defp star_members_policy do
    %{"$type" => @memberspace_policy_type, "publicRead" => false, "publicWrite" => false}
  end

  defp create_space!(ref, policy, members) do
    assert {:ok, _created} = Store.create_space(ref, policy)
    assert {:ok, _members} = Store.put_members(ref, members)
    :ok
  end

  defp member(did, can_read, can_write) do
    %{did: did, can_read: can_read, can_write: can_write}
  end

  defp record_value(text) do
    %{"$type" => @collection, "text" => text}
  end

  # ---------------------------------------------------------------------------
  # migration fixtures
  # ---------------------------------------------------------------------------

  defp run(handle, extra \\ []) do
    defaults = [
      old_pds: "https://old.example.com",
      handle: handle,
      email: handle <> "@localhost",
      password: @password,
      client: Pesque.Migrate.FakeOldPds,
      prompt: fn _prompt -> "email-code" end,
      did_resolver: pds_resolver(),
      log: fn _line -> :ok end
    ]

    Migrate.run(Keyword.merge(defaults, extra))
  end

  defp configure_happy_path(did, handle) do
    Pesque.FakeStore.put(
      :fake_create_session,
      {:ok, %{access_jwt: "access", did: did, handle: handle}}
    )

    Pesque.FakeStore.put(:fake_repo_car, source_car())
    Pesque.FakeStore.put(:fake_blobs, {:ok, []})
    Pesque.FakeStore.put(:plc_resolve_result, {:ok, pds_document(did)})
  end

  # A real CAR, built from a throwaway account's genesis repo, so the public
  # repo import runs against bytes a repo actually exports.
  defp source_car do
    {:ok, user} = Accounts.create_account("source.localhost", "source@localhost", @password)
    {:ok, pid} = Pesque.RepoSupervisor.ensure_started(user.did)
    Pesque.RepoServer.entries(pid)

    commit = RepoStore.get_meta("commit:" <> user.did)

    blocks =
      user.did
      |> RepoStore.blocks_for()
      |> Map.new(fn block -> {CID.parse(block.cid), block.data} end)

    Pesque.Car.encode([CID.parse(commit)], blocks)
  end

  defp pds_resolver(endpoint \\ "https://old.example.com") do
    fn did -> {:ok, pds_document(did, endpoint)} end
  end

  defp pds_document(did), do: pds_document(did, Pesque.service_endpoint())

  defp pds_document(did, endpoint) do
    %{
      "id" => did,
      "service" => [
        %{
          "id" => did <> "#atproto_pds",
          "type" => "AtprotoPersonalDataServer",
          "serviceEndpoint" => endpoint
        }
      ]
    }
  end

  defp meta_star!(space_uri, policy, members) do
    {:ok, star} =
      Star.encode_space_meta(
        %{space: space_uri},
        %{policy: policy},
        members,
        []
      )

    star
  end

  defp repo_star!(space_uri, did, records) do
    {:ok, star} =
      Star.encode_space_repo(
        %{space: space_uri, repo: did},
        nil,
        records,
        []
      )

    star
  end

  defp old_did, do: "did:plc:" <> Pesque.Base32.encode(:crypto.strong_rand_bytes(15))

  defp unique(prefix), do: prefix <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
end
