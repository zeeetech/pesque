defmodule Pesque.Cli.InviteTest do
  @moduledoc """
  What a mint prints: the ready signup link where a signup page exists
  (multi), the bare codes with the account verb where it does not
  (single, where /signup answers 404).
  """

  use Pesque.DataCase, async: false

  alias Pesque.Accounts.InviteCode
  alias Pesque.Cli.Invite
  alias Pesque.Repo

  setup do
    Gettext.put_locale(PesqueWeb.Gettext, "en")
    :ok
  end

  describe "invite help" do
    test "answers the usage for -h and help" do
      assert {:help, text} = Invite.run(["-h"])
      assert text =~ "usage: pesque invite create"

      assert {:help, ^text} = Invite.run(["help"])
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

  defp put_mode(mode) do
    previous = Application.get_env(:pesque, :mode)
    Application.put_env(:pesque, :mode, mode)
    on_exit(fn -> Application.put_env(:pesque, :mode, previous) end)
  end
end
