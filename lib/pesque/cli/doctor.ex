defmodule Pesque.Cli.Doctor do
  @moduledoc """
  The federation preflight, run with the endpoint down: the release-side half
  of `pesque doctor`.
  """

  alias Pesque.Cli.Input
  alias Pesque.Cli.Output
  alias Pesque.Cli.Runtime

  @usage """
  usage: pesque doctor [--local] [--json]

  Runs local, data-integrity, public/OAuth, firehose, handle, PLC, and relay
  checks by default. Pass --local to run only local and data-integrity checks
  without making external network requests. Pass --json for machine-readable
  output on stdout.
  """

  def run(argv, deps \\ []) do
    with {:ok, opts, []} <-
           Input.options(argv, [local: :boolean, json: :boolean], @usage),
         :ok <- runtime(deps).() do
      report(opts, deps)
    end
  end

  defp report(opts, deps) do
    local = opts[:local] == true

    if opts[:json] do
      results = detailed_checks(deps).(local: local)

      Output.json(Pesque.Doctor.to_json(results, local: local))

      if Enum.any?(results, &(&1.status == :fail)) do
        {:error, :doctor_failed}
      else
        :ok
      end
    else
      case run_doctor(deps).(local: local) do
        :ok -> :ok
        :error -> {:error, :doctor_failed}
      end
    end
  end

  defp runtime(deps), do: Keyword.get(deps, :runtime, &Runtime.start/0)

  defp detailed_checks(deps) do
    Keyword.get(deps, :detailed_checks, &Pesque.Doctor.detailed_checks/1)
  end

  defp run_doctor(deps) do
    Keyword.get(deps, :run_doctor, &Pesque.Doctor.run/1)
  end
end
