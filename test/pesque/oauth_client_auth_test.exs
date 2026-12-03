defmodule Pesque.OAuth.ClientAuthTest do
  use ExUnit.Case, async: true

  alias Pesque.OAuth.ClientAuth

  test "a public client authenticates without an assertion" do
    params = %{
      "client_id" => "http://localhost?redirect_uri=http%3A%2F%2F127.0.0.1%3A8080%2Fcallback"
    }

    assert {:ok, %{client_auth_jkt: nil, metadata: metadata}} = ClientAuth.authenticate(params)
    assert metadata["token_endpoint_auth_method"] == "none"
  end

  test "a public client cannot attach a client assertion" do
    params = %{
      "client_id" => "http://localhost",
      "client_assertion_type" => "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
      "client_assertion" => "not-an-assertion"
    }

    assert {:error, :invalid_client} = ClientAuth.authenticate(params)
  end

  test "client_id is required for authentication" do
    assert {:error, :invalid_client} = ClientAuth.authenticate(%{})
  end
end
