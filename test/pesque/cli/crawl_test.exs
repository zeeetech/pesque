defmodule Pesque.Cli.CrawlTest do
  @moduledoc """
  The crawl verb's two paths: the live server answers with one result per
  crawler, or an unavailable server makes the verb ask directly. The control
  client, crawler list and direct request are seams, so these tests never
  reach the network.
  """

  use ExUnit.Case, async: false

  alias Pesque.Cli.Crawl

  @usage """
  usage: pesque crawl [--json]

  Asks every configured relay to crawl this server.

  Examples:
    pesque crawl
    pesque crawl --json
  """

  test "every help spelling answers the usage" do
    for argv <- [["--help"], ["-h"], ["help"]] do
      assert Crawl.run(argv) == {:help, @usage}
    end
  end

  test "an unknown flag is usage before the runtime starts" do
    assert {:usage, text} =
             Crawl.run(["--wat"], deps(runtime: fn -> flunk("runtime started") end))

    assert text =~ "unknown option: --wat"
    assert text =~ @usage
  end

  test "request is an unexpected argument, not a subcommand" do
    assert {:usage, text} =
             Crawl.run(["request"], deps(runtime: fn -> flunk("runtime started") end))

    assert text =~ "unexpected argument: request"
    assert text =~ @usage
  end

  test "the live server's successful results are all printed" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          [],
          deps(
            client: fn ->
              {:ok,
               %{
                 "results" => [
                   %{"crawler" => "https://relay-a.test", "ok" => true, "error" => nil},
                   %{"crawler" => "https://relay-b.test", "ok" => true, "error" => nil}
                 ]
               }}
            end
          )
        )
      end)

    assert result == :ok

    assert stdout ==
             "asked https://relay-a.test to crawl this server\n" <>
               "asked https://relay-b.test to crawl this server\n"

    assert stderr == ""
  end

  test "one failed result does not fail the command, but is written to stderr" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          [],
          deps(
            client: fn ->
              {:ok,
               %{
                 "results" => [
                   %{"crawler" => "https://relay-a.test", "ok" => true, "error" => nil},
                   %{
                     "crawler" => "https://relay-b.test",
                     "ok" => false,
                     "error" => "connection refused"
                   }
                 ]
               }}
            end
          )
        )
      end)

    assert result == :ok
    assert stdout =~ "asked https://relay-a.test to crawl this server"
    refute stdout =~ "relay-b"
    assert stderr == "failed https://relay-b.test: connection refused\n"
  end

  test "every failed result is a crawl failure" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          [],
          deps(
            client: fn ->
              {:ok,
               %{
                 "results" => [
                   %{"crawler" => "https://relay-a.test", "ok" => false, "error" => "refused"},
                   %{"crawler" => "https://relay-b.test", "ok" => false, "error" => "timeout"}
                 ]
               }}
            end
          )
        )
      end)

    assert result == {:error, :crawl_failed}
    assert stdout == ""

    assert stderr ==
             "failed https://relay-a.test: refused\nfailed https://relay-b.test: timeout\n"
  end

  test "an unavailable server with no crawler configured refuses without asking directly" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          [],
          deps(
            client: fn -> {:error, :unavailable} end,
            crawlers: fn -> [] end,
            direct: fn -> flunk("request_all_results called with no crawler") end
          )
        )
      end)

    assert result == {:error, :no_crawler_configured}
    assert stdout == ""
    assert stderr == ""
  end

  test "an unavailable server asks directly and prints every result" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          [],
          deps(
            client: fn -> {:error, :unavailable} end,
            crawlers: fn -> ["https://relay-a.test"] end,
            direct: fn ->
              [
                %{crawler: "https://relay-a.test", status: :ok},
                %{crawler: "https://relay-b.test", status: :error, reason: :econnrefused}
              ]
            end
          )
        )
      end)

    assert result == :ok
    assert stdout == "asked https://relay-a.test to crawl this server\n"
    assert stderr =~ "note: live server is not running; requesting crawl directly"
    assert stderr =~ "failed https://relay-b.test: econnrefused"
  end

  test "an unavailable server fails when every direct request fails" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          [],
          deps(
            client: fn -> {:error, :unavailable} end,
            direct: fn ->
              [
                %{crawler: "https://relay-a.test", status: :error, reason: :timeout}
              ]
            end
          )
        )
      end)

    assert result == {:error, :crawl_failed}
    assert stdout == ""
    assert stderr =~ "note: live server is not running; requesting crawl directly"
    assert stderr =~ "failed https://relay-a.test: timeout"
  end

  test "a tuple error reason is rendered without raising" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          [],
          deps(
            client: fn -> {:error, :unavailable} end,
            direct: fn ->
              [
                %{
                  crawler: "https://relay-a.test",
                  status: :error,
                  reason: {:http_status, 502}
                }
              ]
            end
          )
        )
      end)

    assert result == {:error, :crawl_failed}
    assert stdout == ""
    assert stderr =~ "failed https://relay-a.test: {:http_status, 502}"
  end

  test "crawl --json writes one normalized object to stdout" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          ["--json"],
          deps(
            client: fn ->
              {:ok,
               %{
                 "results" => [
                   %{"crawler" => "https://relay-a.test", "ok" => true, "error" => nil},
                   %{
                     "crawler" => "https://relay-b.test",
                     "ok" => false,
                     "error" => "connection refused"
                   }
                 ]
               }}
            end
          )
        )
      end)

    assert result == :ok
    assert stderr == ""

    assert {:ok, %{"crawl" => %{"results" => results}}} = JSON.decode(stdout)

    assert results == [
             %{"crawler" => "https://relay-a.test", "ok" => true, "error" => nil},
             %{
               "crawler" => "https://relay-b.test",
               "ok" => false,
               "error" => "connection refused"
             }
           ]
  end

  test "crawl --json still writes the object when every result failed" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          ["--json"],
          deps(
            client: fn ->
              {:ok,
               %{
                 "results" => [
                   %{"crawler" => "https://relay-a.test", "ok" => false, "error" => "timeout"}
                 ]
               }}
            end
          )
        )
      end)

    assert result == {:error, :crawl_failed}
    assert stderr == ""

    assert {:ok, %{"crawl" => %{"results" => [result]}}} = JSON.decode(stdout)
    assert result == %{"crawler" => "https://relay-a.test", "ok" => false, "error" => "timeout"}
  end

  test "crawl --json normalizes a direct atom-shaped result" do
    {result, stdout, stderr} =
      capture_both(fn ->
        Crawl.run(
          ["--json"],
          deps(
            client: fn -> {:error, :unavailable} end,
            direct: fn ->
              [
                %{crawler: "https://relay-a.test", status: :ok},
                %{crawler: "https://relay-b.test", status: :error, reason: :econnrefused}
              ]
            end
          )
        )
      end)

    assert result == :ok
    assert stderr =~ "note: live server is not running; requesting crawl directly"

    assert {:ok, %{"crawl" => %{"results" => results}}} = JSON.decode(stdout)

    assert results == [
             %{"crawler" => "https://relay-a.test", "ok" => true, "error" => nil},
             %{"crawler" => "https://relay-b.test", "ok" => false, "error" => "econnrefused"}
           ]
  end

  defp deps(overrides) do
    Keyword.merge(
      [
        runtime: fn -> :ok end,
        client: fn -> {:ok, %{"results" => []}} end,
        crawlers: fn -> ["https://relay-a.test"] end,
        direct: fn -> [] end
      ],
      overrides
    )
  end

  defp capture_both(fun) do
    {{result, stderr}, stdout} =
      ExUnit.CaptureIO.with_io(fn ->
        ExUnit.CaptureIO.with_io(:stderr, fun)
      end)

    {result, stdout, stderr}
  end
end
