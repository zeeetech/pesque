defmodule Pesque.Cli.InputTest do
  @moduledoc """
  The input order: the flag, then the environment, then a prompt, checked by
  watching the prompt, which is a seam, so a flag or an environment value
  that answers first is visible as a prompt never asked.
  """

  use ExUnit.Case, async: false

  alias Pesque.Cli.Input

  defp no_prompt do
    fn prompt ->
      flunk("the prompt #{inspect(prompt)} was asked; a flag or env should have answered")
    end
  end

  describe "options/3" do
    test "parses known flags" do
      assert {:ok, [keep: "1"], []} =
               Input.options(["--keep", "1"], [keep: :string], "usage: pesque")
    end

    test "an unknown flag is usage" do
      assert {:usage, text} = Input.options(["--bogus"], [], "usage: pesque")
      assert text =~ "unknown option: --bogus"
    end

    test "a known flag with an invalid value names the flag, value and type" do
      assert {:usage, text} =
               Input.options(["--count", "abc"], [count: :integer], "usage: pesque")

      assert text =~ "invalid value for --count: \"abc\" (expected integer)"
      refute text =~ "unknown option"
    end

    test "a known flag with no value names the flag and expected type" do
      assert {:usage, text} =
               Input.options(["--count"], [count: :integer], "usage: pesque")

      assert text =~ "missing value for --count (expected integer)"
      refute text =~ "unknown option"
    end

    test "--help answers the usage it was given, before any parsing" do
      assert {:help, "usage: pesque"} = Input.options(["--help"], [], "usage: pesque")
      assert {:help, "usage: pesque"} = Input.options(["--bogus", "--help"], [], "usage: pesque")
    end

    test "-h answers the same usage, before any parsing" do
      assert {:help, "usage: pesque"} = Input.options(["-h"], [], "usage: pesque")
      assert {:help, "usage: pesque"} = Input.options(["--bogus", "-h"], [], "usage: pesque")
    end

    test "a stray positional is usage unless the verb allows one" do
      assert {:usage, text} = Input.options(["stray"], [], "usage: pesque")
      assert text =~ "unexpected argument: stray"

      assert {:ok, [], ["stray"]} = Input.options(["stray"], [], "usage: pesque", true)
    end
  end

  describe "help_requested?/1" do
    test "recognizes the three root help spellings" do
      assert Input.help_requested?(["--help"])
      assert Input.help_requested?(["-h"])
      assert Input.help_requested?(["help"])
    end

    test "does not treat flags or subcommands around help as the bare request" do
      refute Input.help_requested?(["account", "--help"])
      refute Input.help_requested?(["--help", "account"])
      refute Input.help_requested?(["help", "account"])
      refute Input.help_requested?([])
    end
  end

  describe "text/5" do
    test "the flag wins and the prompt is never asked" do
      assert {:ok, "flag.example.com"} =
               Input.text(
                 [handle: "flag.example.com"],
                 :handle,
                 "ACCOUNT_HANDLE",
                 "handle: ",
                 no_prompt()
               )
    end

    test "the environment is second" do
      System.put_env("ACCOUNT_HANDLE", "env.example.com")
      on_exit(fn -> System.delete_env("ACCOUNT_HANDLE") end)

      assert {:ok, "env.example.com"} =
               Input.text([], :handle, "ACCOUNT_HANDLE", "handle: ", no_prompt())
    end

    test "the prompt is last" do
      previous = System.get_env("ACCOUNT_HANDLE")
      System.delete_env("ACCOUNT_HANDLE")
      on_exit(fn -> if previous, do: System.put_env("ACCOUNT_HANDLE", previous) end)

      assert {:ok, "prompt.example.com"} =
               Input.text([], :handle, "ACCOUNT_HANDLE", "handle: ", fn _ ->
                 {:ok, "prompt.example.com"}
               end)
    end
  end

  describe "password/2" do
    test "the prompt is the source, and stdin is the fallback" do
      assert {:ok, "prompted"} =
               Input.password("password: ", fn _ -> {:ok, "prompted"} end)
    end

    test "a closed stdin is :no_input, not an empty password" do
      assert {:error, :no_input} = Input.password("password: ", fn _ -> {:error, :no_input} end)
    end
  end

  describe "confirm/2" do
    test "yes: true answers without asking" do
      assert :ok =
               Input.confirm("continue? ",
                 yes: true,
                 prompt_fun: no_prompt()
               )
    end

    test "accepts y and yes in any case" do
      assert :ok = Input.confirm("continue? ", prompt_fun: fn _ -> {:ok, "y"} end)
      assert :ok = Input.confirm("continue? ", prompt_fun: fn _ -> {:ok, "yes"} end)
      assert :ok = Input.confirm("continue? ", prompt_fun: fn _ -> {:ok, " YES \n"} end)
    end

    test "anything else is aborted" do
      assert {:error, :aborted} =
               Input.confirm("continue? ", prompt_fun: fn _ -> {:ok, "n"} end)
    end

    test "closed stdin is aborted" do
      assert {:error, :aborted} =
               Input.confirm("continue? ", prompt_fun: fn _ -> {:error, :no_input} end)
    end
  end
end
