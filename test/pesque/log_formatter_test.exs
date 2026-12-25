defmodule Pesque.LogFormatterTest do
  use ExUnit.Case, async: true

  alias Pesque.LogFormatter

  @timestamp {{2026, 12, 25}, {15, 4, 5, 123}}

  test "emits one JSON line with the timestamp, level, message and metadata" do
    line =
      LogFormatter.format(
        :warning,
        ["upload failed", "\nretrying"],
        @timestamp,
        requester: "indigo-sdk",
        count: 3,
        mode: :multi
      )

    encoded = IO.iodata_to_binary(line)
    assert String.ends_with?(encoded, "\n")

    assert encoded |> String.trim_trailing("\n") |> JSON.decode!() == %{
             "timestamp" => "2026-12-25T15:04:05.123Z",
             "level" => "warning",
             "message" => "upload failed\nretrying",
             "requester" => "indigo-sdk",
             "count" => 3,
             "mode" => "multi"
           }
  end

  test "represents opaque metadata and invalid UTF-8 without failing the logger" do
    line =
      LogFormatter.format(
        :error,
        <<"failed", 0xFF>>,
        @timestamp,
        reason: {:timeout, self()},
        remote_ip: [203, 0, 113, 7],
        user_agent: <<"agent", 0xFF>>
      )

    decoded = line |> IO.iodata_to_binary() |> JSON.decode!()
    assert decoded["message"] == "failed�"
    assert decoded["user_agent"] == "agent�"
    assert decoded["reason"] =~ ":timeout"
    assert decoded["reason"] =~ "#PID<"
    assert decoded["remote_ip"] == [203, 0, 113, 7]
  end
end
