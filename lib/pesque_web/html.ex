defmodule PesqueWeb.HTML do
  @moduledoc """
  Escaping and small browser helpers shared across the HTML surface.

  Built on Phoenix.HTML rather than a local replace list so the pages share the
  escaping rules the rest of the ecosystem uses, and a value that is already
  safe passes through instead of being escaped a second time.
  """

  import Phoenix.HTML, only: [html_escape: 1, safe_to_string: 1]
  import Plug.Conn, only: [get_req_header: 2]

  # Crisp 16x16 square-cap directional arrow used on external links and actions.
  @arrow_icon ~s(<svg class="ico" width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3 8h9M8.5 3.5L13 8l-4.5 4.5" stroke="currentColor" stroke-width="1.5" stroke-linecap="square" stroke-linejoin="miter"/></svg>)

  @doc "Escapes a value for HTML text or an attribute, returning a binary."
  @spec escape(term()) :: binary()
  def escape(value), do: value |> html_escape() |> safe_to_string()

  @doc "Whether the request advertises that it accepts an HTML document."
  @spec accepts_html?(Plug.Conn.t()) :: boolean()
  def accepts_html?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.any?(&String.contains?(&1, "text/html"))
  end

  @doc "An inline directional arrow icon matching the square brand geometry."
  @spec arrow_icon() :: binary()
  def arrow_icon, do: @arrow_icon
end
