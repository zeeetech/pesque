defmodule Pesque.Config.TrustedProxy do
  @moduledoc false

  use Ecto.Type

  @type address :: :inet.ip_address()
  @type entry :: address() | {address(), non_neg_integer()}

  @impl true
  def type, do: :string

  @impl true
  def load(value), do: cast(value)

  @impl true
  def dump(value) do
    case cast(value) do
      {:ok, entry} -> {:ok, format(entry)}
      :error -> :error
    end
  end

  @impl true
  def cast(value) when is_binary(value) do
    case String.split(String.trim(value), "/") do
      [address] ->
        parse_address(address)

      [address, prefix] ->
        with {:ok, ip} <- parse_address(address),
             {:ok, len} <- parse_prefix(prefix, ip) do
          {:ok, {ip, len}}
        end

      _other ->
        :error
    end
  end

  def cast({ip, prefix}) when is_integer(prefix) do
    if valid_address?(ip) and valid_prefix?(ip, prefix) do
      {:ok, {ip, prefix}}
    else
      :error
    end
  end

  def cast(ip) do
    if valid_address?(ip), do: {:ok, ip}, else: :error
  end

  @doc "Formats a parsed IP address or CIDR back to config syntax."
  @spec format(entry()) :: String.t()
  def format({ip, prefix}) when is_integer(prefix), do: "#{format(ip)}/#{prefix}"
  def format(ip), do: ip |> :inet.ntoa() |> to_string()

  defp parse_address(address) do
    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _reason} -> :error
    end
  end

  defp parse_prefix(prefix, ip) do
    if String.match?(prefix, ~r/^\d+$/) do
      len = String.to_integer(prefix)
      if valid_prefix?(ip, len), do: {:ok, len}, else: :error
    else
      :error
    end
  end

  defp valid_prefix?({_, _, _, _}, len), do: len in 0..32
  defp valid_prefix?({_, _, _, _, _, _, _, _}, len), do: len in 0..128
  defp valid_prefix?(_ip, _len), do: false

  defp valid_address?({a, b, c, d})
       when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) do
    a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255
  end

  defp valid_address?({a, b, c, d, e, f, g, h})
       when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) and
              is_integer(e) and is_integer(f) and is_integer(g) and is_integer(h) do
    Enum.all?([a, b, c, d, e, f, g, h], &(&1 in 0..65_535))
  end

  defp valid_address?(_other), do: false
end
