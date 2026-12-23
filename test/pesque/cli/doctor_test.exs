defmodule Pesque.Cli.DoctorTest do
  @moduledoc """
  The doctor verb's flags and two output paths. Every run uses the runtime,
  checks, and report seams, so no test boots the app or reaches the network.
  """

  use ExUnit.Case, async: false

  alias Pesque.Cli
  alias Pesque.Cli.Doctor

  test "doctor help names the local and json flags" do
    for flag <- ["--help", "-h"] do
      assert {:help, text} = Cli.run(["doctor", flag])

      assert text =~ "usage: pesque doctor [--local] [--json]"
      assert text =~ "--local"
      assert text =~ "--json"
      assert text =~ "without making external network requests"
    end
  end

  test "an unknown doctor flag is usage" do
    assert {:usage, text} = Cli.run(["doctor", "--bogus"])

    assert text =~ "unknown option: --bogus"
    assert text =~ "usage: pesque doctor"
  end

  test "json output reports deep mode and passes when every check passes" do
    output =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok =
                 Doctor.run(
                   ["--json"],
                   deps(
                     detailed_checks: fn opts ->
                       send(self(), {:detailed_checks, opts})
                       [ok_result()]
                     end,
                     run_doctor: fn _opts ->
                       flunk("the text report ran in json mode")
                     end
                   )
                 )
      end)

    assert_received {:detailed_checks, [local: false]}

    assert %{
             "ok" => true,
             "mode" => "deep",
             "summary" => summary,
             "checks" => checks
           } = doctor_json(output)

    assert is_map(summary)
    assert is_list(checks)
  end

  test "--local narrows json mode and passes local true" do
    output =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok =
                 Doctor.run(
                   ["--local", "--json"],
                   deps(
                     detailed_checks: fn opts ->
                       send(self(), {:detailed_checks, opts})
                       [ok_result()]
                     end,
                     run_doctor: fn _opts ->
                       flunk("the text report ran in json mode")
                     end
                   )
                 )
      end)

    assert_received {:detailed_checks, [local: true]}
    assert %{"ok" => true, "mode" => "local"} = doctor_json(output)
  end

  test "a failing json check reports ok false and returns doctor_failed" do
    output =
      ExUnit.CaptureIO.capture_io(fn ->
        assert {:error, :doctor_failed} =
                 Doctor.run(
                   ["--json"],
                   deps(
                     detailed_checks: fn _opts ->
                       [ok_result(), failing_result()]
                     end,
                     run_doctor: fn _opts ->
                       flunk("the text report ran in json mode")
                     end
                   )
                 )
      end)

    assert %{"ok" => false, "mode" => "deep", "summary" => summary} =
             doctor_json(output)

    assert is_map(summary)
  end

  test "the text path passes local false by default and returns ok" do
    ExUnit.CaptureIO.capture_io(fn ->
      assert :ok =
               Doctor.run(
                 [],
                 deps(
                   run_doctor: fn opts ->
                     assert opts == [local: false]
                     :ok
                   end,
                   detailed_checks: fn _opts ->
                     flunk("detailed checks ran for the text report")
                   end
                 )
               )
    end)
  end

  test "the text path returns doctor_failed when the report fails" do
    ExUnit.CaptureIO.capture_io(fn ->
      assert {:error, :doctor_failed} =
               Doctor.run(
                 [],
                 deps(
                   run_doctor: fn opts ->
                     assert opts == [local: false]
                     :error
                   end,
                   detailed_checks: fn _opts ->
                     flunk("detailed checks ran for the text report")
                   end
                 )
               )
    end)
  end

  test "--local narrows the text path" do
    ExUnit.CaptureIO.capture_io(fn ->
      assert :ok =
               Doctor.run(
                 ["--local"],
                 deps(
                   run_doctor: fn opts ->
                     assert opts == [local: true]
                     :ok
                   end,
                   detailed_checks: fn _opts ->
                     flunk("detailed checks ran for the text report")
                   end
                 )
               )
    end)
  end

  defp deps(overrides) do
    Keyword.merge(
      [
        runtime: fn -> :ok end,
        detailed_checks: fn _opts -> [ok_result()] end,
        run_doctor: fn _opts -> :ok end
      ],
      overrides
    )
  end

  defp ok_result do
    %{
      group: :local,
      title: "configuration",
      status: :ok,
      detail: "configured",
      hint: nil
    }
  end

  defp failing_result do
    %{
      group: :public,
      title: "describeServer",
      status: :fail,
      detail: "unreachable",
      hint: "check the proxy"
    }
  end

  defp doctor_json(output) do
    assert {:ok, %{"doctor" => doctor}} = JSON.decode(output)
    doctor
  end
end
