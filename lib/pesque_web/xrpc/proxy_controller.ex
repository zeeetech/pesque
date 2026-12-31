defmodule PesqueWeb.Xrpc.ProxyController do
  @moduledoc """
  The catch-all for XRPC methods this server does not implement.

  An explicit `atproto-proxy` target wins. Without one, a configured
  `default_appview` forwards only `app.bsky.*` methods. With no applicable
  target the response is `501 MethodNotImplemented`. The upstream's own status
  is passed through, so a 404, 403 or 429 from the target reaches the client as
  one.
  """

  use Phoenix.Controller, formats: [:json]

  plug PesqueWeb.Plugs.Auth, [require: :proxy] when action in [:forward]

  alias Pesque.Entryway
  alias Pesque.Entryway.{Call, Response}
  alias PesqueWeb.Xrpc

  # The upstream headers worth carrying back. Anything else (content-length,
  # set-cookie, hop-by-hop headers) is either recomputed by the connection or
  # not the target's to set on this server's response.
  @forwarded_headers ~w(content-type content-encoding cache-control www-authenticate)

  def forward(conn, _params) do
    case call(conn) do
      {:ok, %Call{method: :unsupported}, conn} ->
        Xrpc.error(conn, 400, "InvalidRequest", "XRPC uses GET or POST")

      {:ok, %Call{} = call, conn} ->
        case Entryway.forward(call, conn.assigns.did) do
          {:ok, %Response{} = response} -> respond(conn, response)
          {:error, reason} -> Xrpc.error(conn, reason)
        end

      {:error, {status, name, message}, conn} ->
        Xrpc.error(conn, status, name, message)
    end
  end

  defp call(conn) do
    request_method = method(conn.method)

    if request_method == :unsupported do
      {:ok, build_call(conn, request_method, nil), conn}
    else
      case body(conn) do
        {:ok, request_body, conn} ->
          {:ok, build_call(conn, request_method, request_body), conn}

        {:error, reason, conn} ->
          {:error, reason, conn}
      end
    end
  end

  defp build_call(conn, request_method, request_body) do
    %Call{
      method: request_method,
      nsid: String.replace_prefix(conn.request_path, "/xrpc/", ""),
      proxy: List.first(get_req_header(conn, "atproto-proxy")),
      query: conn.query_string,
      body: request_body,
      headers: conn.req_headers
    }
  end

  defp method("GET"), do: :get
  defp method("POST"), do: :post
  defp method(_other), do: :unsupported

  # JSON params have already been parsed, so re-encoding preserves the existing
  # JSON forwarding behavior. Other POST bodies are passed through as bytes,
  # which is required for blob and other binary XRPC payloads.
  defp body(%{method: "POST"} = conn) do
    # A JSON-ish content type the parsers did not recognize leaves body_params
    # unfetched; reading the raw bytes forwards exactly what the client sent
    # instead of handing the encoder a struct it cannot represent.
    if json?(conn) and not match?(%Plug.Conn.Unfetched{}, conn.body_params) do
      {:ok, JSON.encode!(conn.body_params), conn}
    else
      read_raw_body(conn)
    end
  end

  defp body(conn), do: {:ok, nil, conn}

  defp read_raw_body(conn) do
    max_bytes = Pesque.proxy_response_limit()

    case Plug.Conn.read_body(conn, length: max_bytes) do
      {:ok, body, conn} ->
        {:ok, body, conn}

      {:more, _partial, conn} ->
        {:error, {413, "PayloadTooLarge", "proxy request body is larger than #{max_bytes} bytes"},
         conn}

      {:error, reason} ->
        {:error, {400, "InvalidRequest", "could not read the request body: #{reason}"}, conn}
    end
  end

  defp json?(conn) do
    case get_req_header(conn, "content-type") do
      [value | _] -> String.contains?(String.downcase(value), "json")
      [] -> false
    end
  end

  defp respond(conn, %Response{status: status, headers: headers, body: body}) do
    conn
    |> put_forwarded(headers)
    |> send_resp(status, body)
  end

  defp put_forwarded(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, acc ->
      if String.downcase(name) in @forwarded_headers,
        do: put_resp_header(acc, String.downcase(name), value),
        else: acc
    end)
  end
end
