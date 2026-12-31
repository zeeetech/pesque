defmodule PesqueWeb.AccountPage do
  @moduledoc false

  import Phoenix.Controller, only: [html: 2]
  import Plug.Conn

  alias PesqueWeb.Csp
  alias PesqueWeb.Layout

  def render(conn, title, body) do
    html =
      Layout.render(title, body,
        locale: conn.assigns.locale,
        locale_hrefs: conn.assigns.locale_hrefs,
        home: "/",
        year: Date.utc_today().year
      )

    conn
    |> put_resp_content_type("text/html")
    |> put_resp_header("content-security-policy", Csp.form())
    |> put_resp_header("cache-control", "no-store")
    |> html(html)
  end
end
