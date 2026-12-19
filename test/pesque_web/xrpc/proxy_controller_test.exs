defmodule PesqueWeb.Xrpc.ProxyControllerTest do
  @moduledoc """
  The proxy controller's raw request body handling over the endpoint.
  """

  use PesqueWeb.ConnCase

  @target "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
  @request_id "0123456789abcdef0123456789abcdef"

  defmodule Directory do
    def resolve(_did), do: :persistent_term.get(:proxy_controller_test_document)
  end

  defmodule Fetch do
    def request(uri, method, headers, body, _opts) do
      case :persistent_term.get(:proxy_controller_test_pid, nil) do
        nil -> :ok
        pid -> send(pid, {:fetch, uri, method, headers, body})
      end

      {:ok, 200, [{"content-type", "application/json"}], "{}"}
    end
  end

  setup do
    :persistent_term.put(:proxy_controller_test_pid, self())
    :persistent_term.put(:proxy_controller_test_document, {:ok, document()})
    Application.put_env(:pesque, :did_resolver_directory, Directory)
    Application.put_env(:pesque, :entryway_fetch, Fetch)

    on_exit(fn ->
      :persistent_term.erase(:proxy_controller_test_pid)
      :persistent_term.erase(:proxy_controller_test_document)
      Application.delete_env(:pesque, :did_resolver_directory)
      Application.delete_env(:pesque, :entryway_fetch)
    end)

    %{user: insert_account("proxy_body")}
  end

  test "forwards a non-JSON POST body and content type unchanged", %{user: user} do
    body = <<0, 1, 2, 255, 0, 128, 10>>

    conn = post_proxy(body, "video/mp4", user)

    assert conn.status == 200

    assert_receive {:fetch, _uri, :post, headers, ^body}

    assert Enum.any?(headers, fn {name, value} ->
             String.downcase(name) == "content-type" and value == "video/mp4"
           end)
  end

  test "forwards a JSON-ish POST body the parsers left unfetched as raw bytes", %{user: user} do
    body = ~s({"hello":"world"})

    conn = post_proxy(body, "text/json", user)

    assert conn.status == 200

    assert_receive {:fetch, _uri, :post, headers, ^body}

    assert Enum.any?(headers, fn {name, value} ->
             String.downcase(name) == "content-type" and value == "text/json"
           end)
  end

  test "keeps re-encoding a JSON POST body the parsers fetched", %{user: user} do
    conn = post_proxy(~s({"hello":"world"}), "application/json", user)

    assert conn.status == 200
    assert_receive {:fetch, _uri, :post, _headers, body}
    assert JSON.decode!(body) == %{"hello" => "world"}
  end

  test "returns PayloadTooLarge when the raw request body exceeds the proxy limit", %{user: user} do
    previous_limit = Application.get_env(:pesque, :proxy_response_limit)
    Application.put_env(:pesque, :proxy_response_limit, 4)

    on_exit(fn ->
      if is_nil(previous_limit),
        do: Application.delete_env(:pesque, :proxy_response_limit),
        else: Application.put_env(:pesque, :proxy_response_limit, previous_limit)
    end)

    conn = post_proxy(<<0, 1, 2, 3, 4>>, "application/octet-stream", user)

    assert conn.status == 413
    assert JSON.decode!(conn.resp_body)["error"] == "PayloadTooLarge"
    refute_receive {:fetch, _, _, _, _}
  end

  defp post_proxy(body, content_type, user) do
    build_conn()
    |> put_req_header("x-request-id", @request_id)
    |> put_req_header("content-type", content_type)
    |> put_req_header("atproto-proxy", @target <> "#bsky_appview")
    |> put_req_header("authorization", "Bearer " <> token(user))
    |> dispatch(Endpoint, :post, "/xrpc/app.bsky.unspecced.uploadVideo", body)
  end

  defp document do
    %{
      "id" => @target,
      "service" => [
        %{
          "id" => @target <> "#bsky_appview",
          "type" => "AtprotoPersonalDataServer",
          "serviceEndpoint" => "https://api.bsky.app"
        }
      ]
    }
  end
end
