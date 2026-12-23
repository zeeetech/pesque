defmodule Pesque.Cli.InviteTest do
  @moduledoc """
  The invite verbs: what a mint prints, the list's prose and JSON shapes, and
  what a revocation answers when the code is there, absent, or unnamed.
  """

  use Pesque.DataCase, async: false

  alias Pesque.Accounts
  alias Pesque.Accounts.InviteCode
  alias Pesque.Accounts.Invites
  alias Pesque.Cli.Invite
  alias Pesque.Repo

  @used_by "did:web:example.com:invite-user"

  setup do
    Gettext.put_locale(PesqueWeb.Gettext, "en")
    :ok
  end

  describe "invite help" do
    test "answers the group usage for -h and help" do
      assert {:help, text} = Invite.run(["-h"])
      assert text =~ "usage: pesque invite <subcommand>"

      assert {:help, ^text} = Invite.run(["help"])
    end

    test "answers each subcommand's usage for --help and help <sub>" do
      for sub <- ~w(create list revoke) do
        assert {:help, text} = Invite.run([sub, "--help"])
        assert text =~ "usage: pesque invite #{sub}"
        assert {:help, ^text} = Invite.run(["help", sub])
      end
    end
  end

  describe "invite create --json" do
    test "prints the created groups with their use count" do
      output = capture_invite(["create", "--count", "2", "--uses", "3", "--json"])

      assert {:ok, %{"invites" => [group]}} = JSON.decode(output)
      assert %{"account" => nil, "codes" => codes, "uses" => 3} = group
      assert length(codes) == 2
      assert Enum.sort(codes) == Enum.sort(minted_codes())
    end
  end

  describe "invite list" do
    test "names the empty case in prose" do
      assert capture_invite(["list"]) =~ "no invite codes found"
    end

    test "prints active codes only until --include-used" do
      {active, used} = mint_active_and_used()

      output = capture_invite(["list"])

      assert output =~ "CODE"
      assert output =~ active
      refute output =~ used

      assert capture_invite(["list", "--include-used"]) =~ used
    end

    test "a long --for restriction keeps a separator before the timestamp" do
      for_did = "did:web:" <> String.duplicate("long-account", 6)
      {:ok, _groups} = Accounts.create_invite_codes(1, 1, [for_did])

      output = capture_invite(["list"])

      assert output =~ ~r/#{Regex.escape(for_did)} \d{4}-\d{2}-\d{2}T/
    end

    test "prints the storage fields as JSON" do
      {active, used} = mint_active_and_used()

      output = capture_invite(["list", "--json"])

      assert {:ok, %{"invites" => [row]}} = JSON.decode(output)
      assert row["code"] == active
      assert row["uses"] == 0
      assert row["use_count"] == 1
      assert row["for_accounts"] == nil
      assert row["used_by"] == nil
      assert row["used_at"] == nil
      assert is_binary(row["inserted_at"])

      output = capture_invite(["list", "--include-used", "--json"])

      assert {:ok, %{"invites" => rows}} = JSON.decode(output)
      used_row = Enum.find(rows, &(&1["code"] == used))
      assert used_row["used_by"] == @used_by
      assert is_binary(used_row["used_at"])
    end
  end

  describe "invite revoke" do
    test "deletes an existing code" do
      {:ok, [%{codes: [code]}]} = Accounts.create_invite_codes(1, 1)

      assert capture_invite(["revoke", "--code", code]) =~ "revoked invite code #{code}"
      refute Repo.get_by(InviteCode, code: code)
    end

    test "answers :not_found for a code that is not there" do
      parent = self()

      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        send(parent, {:invite_result, Invite.run(["revoke", "--code", "NOSUCHCODE"])})
      end)

      assert_receive {:invite_result, {:error, :not_found}}
    end

    test "answers usage when --code is missing or empty" do
      assert {:usage, usage} = Invite.run(["revoke"])
      assert usage =~ "an invite code is required"
      assert usage =~ "usage: pesque invite revoke"

      assert {:usage, ^usage} = Invite.run(["revoke", "--code", "  "])
    end
  end

  describe "invite create validation" do
    test "--count 0 answers invalid_code_count" do
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:error, :invalid_code_count} = Invite.run(["create", "--count", "0"])
      end)
    end

    test "--uses 0 answers invalid_use_count" do
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:error, :invalid_use_count} = Invite.run(["create", "--uses", "0"])
      end)
    end

    test "--count abc is usage naming the invalid value" do
      assert {:usage, text} = Invite.run(["create", "--count", "abc"])
      assert text =~ "invalid value for --count"
      assert text =~ "\"abc\""
      assert text =~ "usage: pesque invite create"
    end
  end

  test "under multi each code prints as the ready signup link" do
    put_mode(:multi)

    output = ExUnit.CaptureIO.capture_io(fn -> assert :ok = Invite.run(["create"]) end)

    assert [code] = minted_codes()
    assert output =~ "\n  #{Pesque.base_url()}/signup?code=#{code}\n"
    refute output =~ "pesque account create"
  end

  test "under single the codes print bare and name the account verb" do
    put_mode(:single)

    output = ExUnit.CaptureIO.capture_io(fn -> assert :ok = Invite.run(["create"]) end)

    assert [code] = minted_codes()
    assert output =~ "\n  #{code}\n"
    assert output =~ "pesque account create"
    refute output =~ "/signup?code="
  end

  # The verb mints its own codes, so what was printed is read back from the
  # row the run wrote. The default count is one.
  defp minted_codes do
    Repo.all(InviteCode) |> Enum.map(& &1.code)
  end

  defp mint_active_and_used do
    {:ok, [%{codes: [active]}]} = Accounts.create_invite_codes(1, 1)
    {:ok, [%{codes: [used]}]} = Accounts.create_invite_codes(1, 1)
    :ok = Invites.consume(used, @used_by)

    {active, used}
  end

  defp capture_invite(argv) do
    ExUnit.CaptureIO.capture_io(fn ->
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert :ok = Invite.run(argv)
      end)
    end)
  end

  defp put_mode(mode) do
    previous = Application.get_env(:pesque, :mode)
    Application.put_env(:pesque, :mode, mode)
    on_exit(fn -> Application.put_env(:pesque, :mode, previous) end)
  end
end
