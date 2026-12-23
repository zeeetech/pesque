defmodule Pesque.Cli.MigrateTest do
  @moduledoc """
  The migrate verb's help and flags, and the step after the move commits: a
  live server that cannot be notified is a warning, not a failed migration.
  """

  use ExUnit.Case, async: false

  alias Pesque.Cli.Migrate

  test "help answers the migration usage" do
    assert {:help, usage} = Migrate.run(["--help"])
    assert usage =~ "usage: pesque migrate --old-pds URL --handle H --email E [--plc-token T]"
  end

  test "an unknown flag is usage before any input is read" do
    assert {:usage, text} = Migrate.run(["--wat"])
    assert text =~ "unknown option: --wat"
    assert text =~ "usage: pesque migrate"
  end

  test "a flag with no value is named as the missing input" do
    assert {:usage, text} = Migrate.run(["--handle"])
    assert text =~ "missing value for --handle (expected string)"
  end

  test "a successful notification prints only the completion line" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Migrate.finish_migration("alice.test", fn handle ->
          assert handle == "alice.test"
          :ok
        end)
      end)

    assert result == :ok
    assert stdout == "migration complete\n"
    assert stderr == ""
  end

  test "a notification failure warns on stderr and still completes" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Migrate.finish_migration("alice.test", fn handle ->
          assert handle == "alice.test"
          {:error, :unavailable}
        end)
      end)

    assert result == :ok
    assert stdout == "migration complete\n"

    assert stderr ==
             "warning: migration succeeded, but could not notify the live server (:unavailable); restart the server to pick up the migrated account\n"
  end

  defp capture_both(fun) do
    {{result, stderr}, stdout} =
      ExUnit.CaptureIO.with_io(fn ->
        ExUnit.CaptureIO.with_io(:stderr, fun)
      end)

    {result, stdout, stderr}
  end
end
