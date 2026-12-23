defmodule Pesque.Cli.Config do
  @moduledoc """
  Configuration verbs. Neither boots the application: `validate` reads and
  resolves the file the way the provider will, then prints the effective
  settings; `template` writes the example.
  """

  alias Pesque.Cli.Input
  alias Pesque.Cli.Output
  alias Pesque.Config

  @usage """
  usage: pesque config validate [--json]
         pesque config template [--out PATH]

  Examples:
    pesque config validate
    pesque config validate --json
    pesque config template --out pesque.conf
  """

  @validate_usage """
  usage: pesque config validate [--json]

  Examples:
    pesque config validate
    pesque config validate --json
  """
  @template_usage "usage: pesque config template [--out PATH]"

  def run(["--help"]), do: {:help, @usage}
  def run(["-h"]), do: {:help, @usage}
  def run(["help", "validate"]), do: {:help, @validate_usage}
  def run(["help", "template"]), do: {:help, @template_usage}
  def run(["help"]), do: {:help, @usage}

  def run(["validate" | argv]) do
    with {:ok, opts, []} <- Input.options(argv, [json: :boolean], @validate_usage),
         {:ok, settings} <- Config.effective() do
      if opts[:json] do
        Output.json(%{
          "config" => %{
            "path" => Config.path(),
            "settings" => settings_json(settings)
          }
        })
      else
        IO.puts("config file: #{Config.path()}")
        IO.puts("")
        Enum.each(Config.settings(settings), &print_setting/1)
      end

      :ok
    end
  end

  def run(["template" | argv]) do
    with {:ok, opts, []} <- Input.options(argv, [out: :string], @template_usage) do
      write(opts[:out], Config.template())
    end
  end

  def run(_argv), do: {:usage, @usage}

  defp write(nil, text) do
    IO.write(text)
    :ok
  end

  defp write(out, text) do
    case File.write(out, text) do
      :ok ->
        IO.puts("wrote #{out}")
        :ok

      {:error, reason} ->
        {:error, {:unwritable, out, reason}}
    end
  end

  defp print_setting({key, value}) do
    IO.puts(String.pad_trailing(to_string(key), 24) <> format(value))
  end

  defp format(nil), do: ""
  defp format(values) when is_list(values), do: Enum.join(values, ",")
  defp format(value) when is_atom(value), do: Atom.to_string(value)
  defp format(value), do: to_string(value)

  defp settings_json(settings) do
    settings
    |> Config.settings()
    |> Map.new(fn {key, value} -> {to_string(key), json_value(value)} end)
  end

  defp json_value(nil), do: nil
  defp json_value(value) when is_boolean(value), do: value
  defp json_value(values) when is_list(values), do: Enum.map(values, &json_value/1)
  defp json_value(value) when is_atom(value), do: Atom.to_string(value)
  defp json_value(value) when is_binary(value) or is_integer(value), do: value
end
