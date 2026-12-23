defmodule Pesque.Cli.Crawl do
  @moduledoc """
  Asks every configured relay to crawl this server: the announcement a boot
  makes, on demand.
  """

  alias Pesque.Cli.Input
  alias Pesque.Cli.Output
  alias Pesque.Cli.Runtime
  alias Pesque.Control.Client

  @usage """
  usage: pesque crawl [--json]

  Asks every configured relay to crawl this server.

  Examples:
    pesque crawl
    pesque crawl --json
  """

  def run(argv, opts \\ [])
  def run([help], _opts) when help in ["--help", "-h", "help"], do: {:help, @usage}

  def run(argv, opts) do
    with {:ok, flags, []} <- Input.options(argv, [json: :boolean], @usage),
         :ok <- runtime(opts).() do
      run_request(Keyword.merge(opts, flags))
    end
  end

  @doc false
  def run_request(opts \\ []) do
    case client(opts).() do
      {:ok, %{"results" => results}} ->
        finish(results, opts)

      {:error, :unavailable} ->
        run_direct(opts)

      {:error, {:remote, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def render_results(results) do
    Enum.each(results, &render_result/1)

    if Enum.any?(results, &success?/1) do
      :ok
    else
      {:error, :crawl_failed}
    end
  end

  defp run_direct(opts) do
    if crawlers(opts).() == [] do
      {:error, :no_crawler_configured}
    else
      note(opts).("live server is not running; requesting crawl directly")
      direct(opts).() |> finish(opts)
    end
  end

  defp finish(results, opts) do
    if opts[:json] do
      Output.json(%{"crawl" => %{"results" => normalized_results(results)}})

      if Enum.any?(results, &success?/1) do
        :ok
      else
        {:error, :crawl_failed}
      end
    else
      render_results(results)
    end
  end

  defp normalized_results(results), do: Enum.map(results, &normalize_result/1)

  defp normalize_result(%{"crawler" => crawler} = result) do
    ok? = Map.get(result, "ok") == true

    %{
      "crawler" => crawler,
      "ok" => ok?,
      "error" => normalized_error(ok?, Map.get(result, "error"))
    }
  end

  defp normalize_result(%{crawler: crawler} = result) do
    ok? = Map.get(result, :ok) == true or Map.get(result, :status) == :ok
    error = Map.get(result, :error) || Map.get(result, :reason)

    %{
      "crawler" => crawler,
      "ok" => ok?,
      "error" => normalized_error(ok?, error)
    }
  end

  defp normalized_error(true, _error), do: nil
  defp normalized_error(false, nil), do: nil
  defp normalized_error(false, error), do: format_reason(error)

  defp render_result(%{"crawler" => crawler, "ok" => true}) do
    IO.puts("asked #{crawler} to crawl this server")
  end

  defp render_result(%{"crawler" => crawler, "ok" => false, "error" => error}) do
    IO.puts(:stderr, "failed #{crawler}: #{error}")
  end

  defp render_result(%{crawler: crawler, status: :ok}) do
    IO.puts("asked #{crawler} to crawl this server")
  end

  defp render_result(%{crawler: crawler, status: :error, reason: reason}) do
    IO.puts(:stderr, "failed #{crawler}: #{format_reason(reason)}")
  end

  defp success?(%{"ok" => ok}), do: ok == true
  defp success?(%{status: :ok}), do: true
  defp success?(_result), do: false

  defp format_reason(r) when is_binary(r), do: r
  defp format_reason(r) when is_atom(r), do: Atom.to_string(r)
  defp format_reason(other), do: inspect(other)

  defp runtime(opts), do: Keyword.get(opts, :runtime, &Runtime.start/0)
  defp client(opts), do: Keyword.get(opts, :client, fn -> Client.call("crawl", %{}) end)
  defp crawlers(opts), do: Keyword.get(opts, :crawlers, &Pesque.crawlers/0)
  defp note(opts), do: Keyword.get(opts, :note, &Pesque.Cli.Debug.note/1)
  defp direct(opts), do: Keyword.get(opts, :direct, &Pesque.Crawl.request_all_results/0)
end
