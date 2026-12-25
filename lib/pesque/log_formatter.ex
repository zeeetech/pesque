defmodule Pesque.LogFormatter do
  @moduledoc """
  Formats Logger events as one JSON object per line for container log shippers.

  Logger has already normalized reports and filtered the metadata when this
  callback runs. Keeping this as a formatter, rather than a Loki client, leaves
  transport, buffering and retries to the host's log pipeline.
  """

  @spec format(atom(), IO.chardata(), Logger.Formatter.date_time_ms(), keyword()) ::
          IO.chardata()
  def format(level, message, timestamp, metadata) do
    fields =
      Map.new(metadata, fn {key, value} ->
        {key, json_value(value)}
      end)

    fields
    |> Map.merge(%{
      timestamp: timestamp(timestamp),
      level: level,
      message: message |> IO.chardata_to_string() |> Logger.Formatter.prune()
    })
    |> JSON.encode!()
    |> then(&[&1, "\n"])
  end

  defp timestamp({date, {hour, minute, second, millisecond}}) do
    {year, month, day} = date

    :io_lib.format(
      "~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0B.~3..0BZ",
      [year, month, day, hour, minute, second, millisecond]
    )
    |> IO.iodata_to_binary()
  end

  # Binaries arrive from HTTP metadata as well as application code, so remove
  # invalid UTF-8 before JSON encoding. PIDs, tuples and other opaque terms are
  # representations for a log reader, not JSON container types.
  defp json_value(value) when is_binary(value), do: Logger.Formatter.prune(value)
  defp json_value(value) when is_atom(value) or is_number(value), do: value
  defp json_value(value) when is_list(value), do: Enum.map(value, &json_value/1)

  defp json_value(value) when is_map(value) do
    Map.new(value, fn {key, item} -> {json_value(key), json_value(item)} end)
  end

  defp json_value(value), do: inspect(value)
end
