defmodule Pesque.Cli.AccountTest do
  @moduledoc """
  The account verbs this slice owns, at their own door: the list filters, the
  show report, and both delete summaries. The locale is pinned and the
  assertions read the English msgids, so the tests do not move under the
  translations, and the verbs are called as `Account.run/1` rather than
  through `Pesque.Cli.run/1`, whose entry locale resolution would override
  the pin from the environment.
  """

  use Pesque.DataCase, async: false

  import Ecto.Query

  alias Pesque.Accounts
  alias Pesque.Accounts.Token
  alias Pesque.Cli.Account
  alias Pesque.Cli.Input
  alias Pesque.Keys
  alias Pesque.Repo
  alias Pesque.RepoStore

  @password "hunter2hunter2"

  setup do
    Gettext.put_locale(PesqueWeb.Gettext, "en")

    # multi so the account gets a handle: under single the
    # seeded server row has no handle and every account compares as taken.
    previous = Application.get_env(:pesque, :mode)
    on_exit(fn -> Application.put_env(:pesque, :mode, previous) end)
    Application.put_env(:pesque, :mode, :multi)

    handle = "opview" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower) <> ".localhost"
    {:ok, user} = Accounts.create_account(handle, "alice@localhost", @password)

    %{user: user}
  end

  describe "account help" do
    test "answers the group usage for -h and help" do
      assert {:help, text} = Account.run(["-h"])
      assert text =~ "usage: pesque account <subcommand>"

      assert {:help, ^text} = Account.run(["help"])
    end

    test "answers the subcommand usage for help <sub>" do
      assert {:help, text} = Account.run(["help", "create"])
      assert text =~ "usage: pesque account create"
    end
  end

  describe "account create --json" do
    test "answers the new account as one object" do
      handle = other_handle()
      email = "json" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower) <> "@localhost"

      output =
        ExUnit.CaptureIO.capture_io(@password <> "\n", fn ->
          ExUnit.CaptureIO.capture_io(:stderr, fn ->
            assert :ok =
                     Account.run([
                       "create",
                       "--handle",
                       handle,
                       "--email",
                       email,
                       "--json"
                     ])
          end)
        end)

      assert {:ok, %{"account" => account}} = JSON.decode(output)
      assert account["did"] =~ "did:"
      assert account["handle"] == handle
      assert account["email"] == email
    end
  end

  describe "Input.password_confirm/3" do
    test "interactive matching reads the password twice" do
      prompt_fun = fn prompt ->
        send(self(), {:prompt, prompt})
        {:ok, "secret"}
      end

      assert {:ok, "secret"} =
               Input.password_confirm("password: ", "confirm: ",
                 prompt_fun: prompt_fun,
                 interactive: true,
                 stdin_terminal?: fn -> flunk("interactive override was not preserved") end
               )

      assert_received {:prompt, "password: "}
      assert_received {:prompt, "confirm: "}
    end

    test "interactive mismatch is password_mismatch" do
      prompt_fun = fn
        "password: " -> {:ok, "first"}
        "confirm: " -> {:ok, "second"}
      end

      assert {:error, :password_mismatch} =
               Input.password_confirm("password: ", "confirm: ",
                 prompt_fun: prompt_fun,
                 interactive: true
               )
    end

    test "non-interactive stdin reads only once" do
      prompt_fun = fn prompt ->
        send(self(), {:prompt, prompt})
        {:ok, "secret"}
      end

      assert {:ok, "secret"} =
               Input.password_confirm("password: ", "confirm: ",
                 prompt_fun: prompt_fun,
                 interactive: false,
                 stdin_terminal?: fn -> flunk("interactive override was not preserved") end
               )

      assert_received {:prompt, "password: "}
      refute_received {:prompt, "confirm: "}
    end

    test "auto-detection reads stdin's terminal status instead of stdout's" do
      prompt_fun = fn prompt ->
        send(self(), {:prompt, prompt})
        {:ok, "secret"}
      end

      assert {:ok, "secret"} =
               Input.password_confirm("password: ", "confirm: ",
                 prompt_fun: prompt_fun,
                 stdin_terminal?: fn -> false end
               )

      assert_received {:prompt, "password: "}
      refute_received {:prompt, "confirm: "}
    end

    test "auto-detection still confirms when stdin is a terminal" do
      prompt_fun = fn
        "password: " -> {:ok, "first"}
        "confirm: " -> {:ok, "second"}
      end

      assert {:error, :password_mismatch} =
               Input.password_confirm("password: ", "confirm: ",
                 prompt_fun: prompt_fun,
                 stdin_terminal?: fn -> true end
               )
    end
  end

  describe "account list --status" do
    test "answers the accounts that can write, and not the deactivated one", %{user: user} do
      {:ok, other} = Accounts.create_account(other_handle(), "bob@localhost", @password)
      {:ok, _} = Accounts.deactivate_account(other)

      output = capture(fn -> assert :ok = Account.run(["list", "--status", "active"]) end)

      assert output =~ user.did
      refute output =~ other.did
    end

    test "answers the deactivated accounts, and not the active one", %{user: user} do
      {:ok, other} = Accounts.create_account(other_handle(), "bob@localhost", @password)
      {:ok, _} = Accounts.deactivate_account(other)

      output = capture(fn -> assert :ok = Account.run(["list", "--status", "deactivated"]) end)

      assert output =~ other.did
      refute output =~ user.did
    end

    test "without --status every account answers, as before", %{user: user} do
      {:ok, other} = Accounts.create_account(other_handle(), "bob@localhost", @password)
      {:ok, _} = Accounts.deactivate_account(other)

      output = capture(fn -> assert :ok = Account.run(["list"]) end)

      assert output =~ user.did
      assert output =~ other.did
    end

    test "an unknown status is usage, not an empty list that reads as no accounts" do
      assert {:usage, text} = Account.run(["list", "--status", "archived"])
      assert text =~ "usage"
    end
  end

  describe "account list --grep" do
    test "matches a substring of the handle, case-insensitively", %{user: user} do
      {:ok, other} = Accounts.create_account(other_handle(), "bob@localhost", @password)

      output =
        capture(fn ->
          assert :ok = Account.run(["list", "--grep", String.upcase(user.handle)])
        end)

      assert output =~ user.did
      refute output =~ other.did
    end

    test "matches over the email too", %{user: user} do
      {:ok, other} = Accounts.create_account(other_handle(), "bob@localhost", @password)

      output = capture(fn -> assert :ok = Account.run(["list", "--grep", "ALICE@LOCALHOST"]) end)

      assert output =~ user.did
      refute output =~ other.did
    end

    test "composes with --status, and a miss names the empty case", %{user: user} do
      output =
        capture(fn ->
          assert :ok =
                   Account.run(["list", "--status", "deactivated", "--grep", user.handle])
        end)

      refute output =~ user.did
      assert output =~ "no accounts found"
      refute output =~ "deactivated at"
    end
  end

  describe "account list empty" do
    test "answers prose, while --json answers an empty accounts array", %{user: user} do
      missing = "missing-" <> user.did

      output = capture(fn -> assert :ok = Account.run(["list", "--grep", missing]) end)
      assert output == "no accounts found\n"

      output =
        capture(fn -> assert :ok = Account.run(["list", "--grep", missing, "--json"]) end)

      assert {:ok, %{"accounts" => []}} = JSON.decode(output)
    end
  end

  describe "account show" do
    test "answers the row, its app passwords and the repo rev", %{user: user} do
      RepoStore.put_meta!("rev:" <> user.did, "rev-from-the-test")
      {:ok, _} = Accounts.create_app_password(user, "shown", true)

      output = capture(fn -> assert :ok = Account.run(["show", "--did", user.did]) end)

      assert output =~ user.did
      assert output =~ user.handle
      assert output =~ "alice@localhost"
      assert output =~ "active"
      assert output =~ "rev-from-the-test"
      assert output =~ "shown"
      assert output =~ "privileged"
    end

    test "resolves by handle and answers the empty cases", %{user: user} do
      output = capture(fn -> assert :ok = Account.run(["show", "--handle", user.handle]) end)

      assert output =~ user.did
      assert output =~ "no app passwords"
      assert output =~ "repo rev"
      assert output =~ "deactivated at"
    end

    test "an account this server does not host answers not_found" do
      assert {:error, :not_found} = Account.run(["show", "--did", "did:web:nope:nobody"])
    end
  end

  describe "account delete --dry-run" do
    test "prints what would go and changes nothing", %{user: user} do
      RepoStore.put_record!(user.did, "app.bsky.feed.post", "3kat", "cid-1", "record bytes")
      RepoStore.insert_blocks!(user.did, %{"cid-1" => "block bytes"})
      # create_account already emitted the account's first event row.

      before = Accounts.describe_deletion(user)

      output =
        capture(fn ->
          assert :ok = Account.run(["delete", "--did", user.did, "--dry-run"])
        end)

      assert output =~ "this permanently deletes the account and its repo; it cannot be undone"
      assert output =~ "firehose events already emitted survive this deletion"
      assert output =~ "dry run: nothing was deleted"
      assert output =~ user.did
      assert output =~ before.key_path
      assert output =~ before.rotation_key_path
      assert output =~ before.blob_dir
      assert output =~ "repo records"
      assert output =~ "repo blocks"
      assert output =~ "firehose events"

      # The dry run read; it did not write. The facts are the same after, the
      # account and its key file are still here, and no deletion token was
      # minted (the real run mints one before it asks for the password).
      assert Accounts.describe_deletion(user) == before
      assert Accounts.get_user(user.did)
      assert File.exists?(Keys.path(user.did))

      refute Repo.exists?(
               from t in Token, where: t.did == ^user.did and t.purpose == :account_delete
             )
    end
  end

  describe "account list --json" do
    test "answers one accounts object with the storage fields", %{user: user} do
      {:ok, other} = Accounts.create_account(other_handle(), "bob@localhost", @password)
      {:ok, _} = Accounts.deactivate_account(other)

      output = capture(fn -> assert :ok = Account.run(["list", "--json"]) end)

      assert {:ok, %{"accounts" => rows}} = JSON.decode(output)
      assert length(rows) == 2

      by_did = Map.new(rows, &{&1["did"], &1})

      assert by_did[user.did] == %{
               "did" => user.did,
               "handle" => user.handle,
               "email" => "alice@localhost",
               "active" => true,
               "deactivated_at" => nil
             }

      assert by_did[other.did]["active"] == false
      assert by_did[other.did]["deactivated_at"] =~ "Z"
    end

    test "composes with --status and --grep", %{user: user} do
      {:ok, other} = Accounts.create_account(other_handle(), "bob@localhost", @password)
      {:ok, _} = Accounts.deactivate_account(other)

      output =
        capture(fn ->
          assert :ok = Account.run(["list", "--json", "--status", "deactivated", "--grep", "BOB"])
        end)

      assert {:ok, %{"accounts" => [%{"did" => did}]}} = JSON.decode(output)
      assert did == other.did
      _ = user
    end

    test "an unknown --status stays usage, so stdout carries no payload" do
      assert {:usage, _text} = Account.run(["list", "--status", "archived", "--json"])
    end
  end

  describe "account show --json" do
    test "answers one account object with its rev and app passwords", %{user: user} do
      RepoStore.put_meta!("rev:" <> user.did, "rev-from-the-test")
      {:ok, _} = Accounts.create_app_password(user, "shown", true)

      output = capture(fn -> assert :ok = Account.run(["show", "--did", user.did, "--json"]) end)

      assert {:ok, %{"account" => one}} = JSON.decode(output)

      assert one["did"] == user.did
      assert one["handle"] == user.handle
      assert one["email"] == "alice@localhost"
      assert one["active"] == true
      assert one["deactivated_at"] == nil
      assert one["repo_rev"] == "rev-from-the-test"

      assert [%{"name" => "shown", "privileged" => true, "inserted_at" => at}] =
               one["app_passwords"]

      assert at =~ "Z"
    end

    test "an account this server does not host answers not_found, stdout empty" do
      assert {:error, :not_found} =
               Account.run(["show", "--did", "did:web:nope:nobody", "--json"])
    end
  end

  describe "account token" do
    test "answers every purpose as prose", %{user: user} do
      for {purpose, label} <- [
            {"plc", "plc"},
            {"email", "email"},
            {"password-reset", "reset"}
          ] do
        output =
          capture(fn ->
            assert :ok = Account.run(["token", "--purpose", purpose, "--did", user.did])
          end)

        assert output =~ "#{label} token for #{user.handle || user.did}: "
        assert output =~ "(expires "
        assert output =~ "Z)"
      end
    end

    test "answers every purpose as one token object with --json", %{user: user} do
      for purpose <- ["plc", "email", "password-reset"] do
        output =
          capture(fn ->
            assert :ok = Account.run(["token", "--purpose", purpose, "--did", user.did, "--json"])
          end)

        assert {:ok, %{"token" => token}} = JSON.decode(output)
        assert token["purpose"] == purpose
        assert token["did"] == user.did
        assert is_binary(token["token"])
        assert token["expires_at"] =~ "Z"
      end
    end

    test "a missing or invalid purpose is usage", %{user: user} do
      assert {:usage, missing} = Account.run(["token", "--did", user.did])
      assert missing =~ "purpose must be plc, email, or password-reset"
      assert missing =~ "usage: pesque account token"

      assert {:usage, invalid} =
               Account.run(["token", "--purpose", "login", "--did", user.did])

      assert invalid =~ "purpose must be plc, email, or password-reset"
    end

    test "the old per-purpose spellings are usage", %{user: user} do
      for verb <- ["plc-token", "email-token", "reset-token"] do
        assert {:usage, text} = Account.run([verb, "--did", user.did])
        assert text =~ "usage: pesque account <subcommand>"
      end
    end
  end

  describe "account app-passwords --json" do
    test "answers one app_passwords array", %{user: user} do
      {:ok, _} = Accounts.create_app_password(user, "listed", false)

      output =
        capture(fn ->
          assert :ok = Account.run(["app-passwords", "--did", user.did, "--json"])
        end)

      assert {:ok, %{"app_passwords" => rows}} = JSON.decode(output)
      assert [%{"name" => "listed", "privileged" => false, "inserted_at" => at}] = rows
      assert at =~ "Z"
    end

    test "an empty list is an empty array, not prose", %{user: user} do
      output =
        capture(fn ->
          assert :ok = Account.run(["app-passwords", "--did", user.did, "--json"])
        end)

      assert {:ok, %{"app_passwords" => []}} = JSON.decode(output)
    end
  end

  describe "account deactivate" do
    test "notes the control-socket fallback on stderr, leaving stdout to the verb", %{
      user: user
    } do
      stderr =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          stdout =
            capture(fn ->
              assert :ok = Account.run(["deactivate", "--did", user.did])
            end)

          assert stdout =~ "deactivated"
          refute stdout =~ "live server is not running"
        end)

      assert stderr =~ "live server is not running; applying directly to database"
      refute Accounts.get_user(user.did).active
    end

    test "the old takedown spelling is usage", %{user: user} do
      assert {:usage, text} = Account.run(["takedown", "--did", user.did])
      assert text =~ "usage: pesque account <subcommand>"
      refute text =~ "takedown --did"
    end
  end

  defp capture(fun), do: ExUnit.CaptureIO.capture_io(fun)

  defp other_handle do
    "grepped" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower) <> ".localhost"
  end
end
