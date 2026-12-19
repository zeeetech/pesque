defmodule Pesque.RepoGenesisTest do
  @moduledoc """
  Genesis: the commit that gives a repo a head before it has any record.

  The failure this covers is the one that used to be silent. `commit/2` takes
  the write lock at BEGIN and answers `{:error, :busy}` when another writer
  took the event seq first, which left the repo with no head at all: nothing
  retried it, so the account stayed headless until somebody happened to write
  to it. These tests hold the event seq hostage to force exactly that answer
  and then release it, which is the same thing two RepoServers racing at boot
  do to each other, so the retry is exercised without a production-only seam.

  Waiting is real rather than injected. The first retry is a fifth of a second
  away, so a test that waits for the head pays only what production pays.

  What the assertions read is the RepoServer's own `rev`, not the stored one.
  Inside the sandbox the RepoServer's transaction is nested in the test's, and
  Ecto answers a rollback there by catching it at the inner boundary without
  unwinding the outer transaction, so the `rev` meta row of a rolled-back
  attempt survives in the test's database. The process state is the honest
  signal of what the commit answered, and it is the thing the bug was about.
  """

  use Pesque.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Pesque.Accounts
  alias Pesque.Accounts.InviteCode
  alias Pesque.Accounts.Invites
  alias Pesque.CID
  alias Pesque.Identity
  alias Pesque.Keys
  alias Pesque.Mst
  alias Pesque.Repo
  alias Pesque.RepoServer
  alias Pesque.RepoStore
  alias Pesque.RepoStore.Event
  alias Pesque.RepoSupervisor
  alias Pesque.Storage
  alias Pesque.Tid

  test "a genesis that rolls back is retried until it lands" do
    did = did("genesis-retry")
    held = hold_the_next_seq()

    log =
      capture_log(fn ->
        {:ok, pid} = RepoSupervisor.ensure_started(did)

        # A call, so it is answered after the genesis attempt that ran at
        # init: the seq was taken and the transaction rolled back whole, which
        # is what leaves the rev unset and the retry pending.
        assert RepoServer.entries(pid) == %{}
        assert rev(pid) == nil

        # The other writer finishing, which is what lets the retry through.
        release(held)

        assert eventually(fn -> rev(pid) != nil end)
        assert head(did) == rev(pid)

        # Past the first retry by a wide margin: the retry that landed wrote
        # one genesis commit and then stopped, rather than one per attempt.
        Process.sleep(600)
        assert events(did) == 1
        assert Process.alive?(pid)
      end)

    assert log =~ "genesis commit rolled back"
    assert log =~ did
    assert log =~ ":busy"
  end

  test "a retry firing after the head exists writes nothing" do
    did = did("genesis-late-retry")
    {:ok, pid} = RepoSupervisor.ensure_started(did)

    assert eventually(fn -> rev(pid) != nil end)
    settled = rev(pid)
    assert events(did) == 1

    # What a timer left pending would send. The rev guard answers it, so the
    # answer is that nothing happened: no second commit, no second frame.
    send(pid, :genesis_retry)
    Process.sleep(200)

    assert rev(pid) == settled
    assert events(did) == 1
  end

  test "a repo that already has a head neither genesis nor schedules a retry" do
    did = did("genesis-not-needed")
    {existing, _} = Tid.next(0, 0)
    RepoStore.put_meta!("rev:" <> did, existing)
    RepoStore.put_meta!("tid_int:" <> did, "0")
    before = RepoStore.max_seq()
    {:ok, pid} = RepoSupervisor.ensure_started(did)

    # Long enough for a first retry to have fired, and been logged, if one had
    # been scheduled.
    log = capture_log(fn -> Process.sleep(600) end)

    assert Process.alive?(pid)
    assert rev(pid) == existing
    assert RepoStore.max_seq() == before
    refute log =~ "genesis"
  end

  test "genesis builds its tree from records already in the database" do
    did = did("genesis-existing-record")
    key = "app.bsky.feed.post/preexisting"
    data = "existing record bytes"
    cid = CID.from_data(data)
    RepoStore.put_record!(did, "app.bsky.feed.post", "preexisting", CID.to_string(cid), data)

    {:ok, pid} = RepoSupervisor.ensure_started(did)

    assert eventually(fn -> rev(pid) != nil end)
    assert RepoServer.entries(pid) == %{key => cid}

    {root, _blocks} = Mst.build(%{key => cid})
    assert RepoStore.get_meta("root:" <> did) == CID.to_string(root)
  end

  test "single create returns a corrupt explicit-key CID error without stopping" do
    did = did("corrupt-explicit-key")
    {:ok, pid} = RepoSupervisor.ensure_started(did)
    assert eventually(fn -> rev(pid) != nil end)

    key = "app.bsky.feed.post/broken"
    RepoStore.put_record!(did, "app.bsky.feed.post", "broken", "not-a-cid", <<>>)
    cursor = RepoStore.max_seq()
    head = RepoStore.get_meta("commit:" <> did)

    assert {:error, {:corrupt_record, ^key}} =
             RepoServer.create_record(pid, "app.bsky.feed.post", "broken", %{
               "$type" => "app.bsky.feed.post",
               "text" => "attempt",
               "createdAt" => "2024-01-01T00:00:00.000Z"
             })

    assert Process.alive?(pid)
    assert RepoStore.get_meta("commit:" <> did) == head
    assert RepoStore.events_after(cursor) == []
  end

  test "a rolled back batch keeps overlays and tids out of process state" do
    did = did("batch-rollback")
    {:ok, pid} = RepoSupervisor.ensure_started(did)
    assert eventually(fn -> rev(pid) != nil end)
    before = :sys.get_state(pid)
    held = hold_the_next_seq()

    assert {:error, :busy} = RepoServer.apply_writes(pid, [create(nil)])

    after_rollback = :sys.get_state(pid)
    assert after_rollback == before
    refute Map.has_key?(after_rollback, :entries)

    release(held)

    assert {:ok, _} = RepoServer.apply_writes(pid, [create("after")])
    assert Map.has_key?(RepoServer.entries(pid), "app.bsky.feed.post/after")
    assert rev(pid) != before.rev
  end

  test "failed genesis during create_account cleans up user, repo process, keys, and invite code" do
    put_mode(:multi)
    {:ok, [%{codes: [code]}]} = Accounts.create_invite_codes(1, 1)

    keys_before = File.ls!(Storage.keys_dir()) |> MapSet.new()
    children_before = running_repo_pids()

    held = hold_the_next_seq()
    handle = "alice-#{suffix()}.localhost"
    email = "alice-#{suffix()}@localhost"

    capture_log(fn ->
      assert {:error, :genesis_pending} =
               Accounts.create_account(handle, email, "password123", invite_code: code)
    end)

    assert {:error, :not_found} = Accounts.repo_did(handle)
    assert running_repo_pids() == children_before
    assert MapSet.new(File.ls!(Storage.keys_dir())) == keys_before

    assert %InviteCode{} = invite = Repo.get_by!(InviteCode, code: code)
    assert invite.uses == 0
    assert invite.used_by == nil
    assert invite.used_at == nil

    release(held)

    assert {:ok, _user} =
             Accounts.create_account(handle, email, "password123", invite_code: code)
  end

  test "Invites.release/2 refunds multi-use codes without clobbering another account and floors at zero" do
    {:ok, [%{codes: [code]}]} = Accounts.create_invite_codes(1, 2)

    assert :ok = Invites.consume(code, "did:plc:first")
    assert :ok = Invites.consume(code, "did:plc:second")

    assert :ok = Invites.release(code, "did:plc:first")

    assert %InviteCode{} = invite = Repo.get_by!(InviteCode, code: code)
    assert invite.uses == 1
    assert invite.used_by == "did:plc:second"
    assert invite.used_at != nil

    assert :ok = Invites.release(code, "did:plc:second")

    assert %InviteCode{} = invite = Repo.get_by!(InviteCode, code: code)
    assert invite.uses == 0
    assert invite.used_by == nil
    assert invite.used_at == nil

    assert :ok = Invites.release(code, "did:plc:second")
    assert Repo.get_by!(InviteCode, code: code).uses == 0
  end

  test "single-mode did:web creation failures preserve the host signing key and clean up on genesis failure" do
    put_mode(:single)

    {:ok, host_key} = Keys.ensure(Identity.did())
    key_path = Keys.path(Identity.did())
    key_bytes = File.read!(key_path)

    assert {:error, :invalid_invite_code} =
             Accounts.create_account(
               Identity.handle(),
               "single-#{suffix()}@localhost",
               "password123",
               invite_code: "NOPE"
             )

    assert File.exists?(key_path)
    assert File.read!(key_path) == key_bytes

    held = hold_the_next_seq()

    capture_log(fn ->
      assert {:error, :genesis_pending} =
               Accounts.create_account(
                 Identity.handle(),
                 "single-#{suffix()}@localhost",
                 "password123"
               )
    end)

    assert Accounts.get_user(Identity.did()) == nil
    assert File.exists?(key_path)
    assert File.read!(key_path) == key_bytes
    assert alive_repo_pids(Identity.did()) == []

    release(held)

    assert {:ok, user} =
             Accounts.create_account(
               Identity.handle(),
               "single-#{suffix()}@localhost",
               "password123"
             )

    assert user.did == Identity.did()
    assert user.pubkey_multibase == host_key.pub_multibase
  end

  defp create(rkey) do
    %{
      "$type" => "com.atproto.repo.applyWrites#create",
      "collection" => "app.bsky.feed.post",
      "rkey" => rkey,
      "value" => %{
        "$type" => "app.bsky.feed.post",
        "text" => "after rollback",
        "createdAt" => "2024-01-01T00:00:00.000Z"
      }
    }
  end

  # The seq claim is a read of the mark plus one, and insert_event!/3 rolls the
  # transaction back when the log already holds it. Pinning the mark and
  # writing a row at the seq it claims is the same collision, from outside the
  # process, that two racing commits produce between themselves: the mark goes
  # down first because otherwise the claim falls back to the log's own maximum,
  # which the row below has just moved.
  defp hold_the_next_seq do
    held = RepoStore.claim_event_seq()
    RepoStore.put_meta!("event:seq", Integer.to_string(held - 1))

    Repo.insert!(%Event{
      seq: held,
      did: "did:web:localhost:user:seq-holder",
      payload: <<>>,
      inserted_at: DateTime.truncate(DateTime.utc_now(), :second)
    })

    held
  end

  defp release(seq), do: Repo.delete_all(from e in Event, where: e.seq == ^seq)

  defp rev(pid), do: :sys.get_state(pid).rev

  defp head(did), do: RepoStore.get_meta("rev:" <> did)

  defp events(did), do: Repo.aggregate(from(e in Event, where: e.did == ^did), :count)

  defp running_repo_pids do
    DynamicSupervisor.which_children(RepoSupervisor)
    |> Enum.map(fn {_id, pid, _type, _mods} -> pid end)
    |> Enum.filter(&Process.alive?/1)
    |> MapSet.new()
  end

  defp alive_repo_pids(did) do
    Registry.lookup(Pesque.RepoRegistry, did)
    |> Enum.map(fn {pid, _} -> pid end)
    |> Enum.filter(&Process.alive?/1)
  end

  defp put_mode(mode) do
    previous = Application.get_env(:pesque, :mode)
    on_exit(fn -> Application.put_env(:pesque, :mode, previous) end)
    Application.put_env(:pesque, :mode, mode)
  end

  defp eventually(fun, attempts \\ 100) do
    Enum.reduce_while(1..attempts, false, fn _, _ ->
      if fun.() do
        {:halt, true}
      else
        Process.sleep(20)
        {:cont, false}
      end
    end)
  end

  defp did(name), do: "did:web:localhost:user:" <> name <> suffix()
  defp suffix, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
end
