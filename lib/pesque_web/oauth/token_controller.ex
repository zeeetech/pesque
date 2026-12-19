defmodule PesqueWeb.OAuth.TokenController do
  @moduledoc """
  The token and revocation endpoints.

  Both take form-encoded parameters, both require a DPoP proof, and both answer
  `no-store`: a token response is a credential and must not sit in a shared
  cache.

  The token endpoint handles two grants and refuses anything else. The
  authorization_code grant validates PKCE and the DPoP binding; the
  refresh_token grant rotates. A confidential client adds a client assertion,
  which is checked here against the client's own published keys and the same
  DPoP key the session was created with.

  Revocation follows RFC 7009: an unknown token is not an error, because
  telling a caller whether the token it presented existed is a way of testing
  guesses.
  """

  use Phoenix.Controller, formats: [:json]

  alias Pesque.OAuth
  alias Pesque.OAuth.ClientAuth
  alias PesqueWeb.OAuth.Errors
  alias PesqueWeb.OAuth.Proof

  def token(conn, params) do
    with {:ok, checked} <- Proof.check(conn),
         {:ok, client_auth} <- ClientAuth.authenticate(params),
         {:ok, response} <-
           grant(params, checked.assigns.dpop_jkt, client_auth.client_auth_jkt) do
      checked
      |> Errors.no_store()
      |> Proof.with_nonce()
      |> json(response)
    else
      {:error, reason, failed} -> Errors.render(failed, reason)
      {:error, reason} -> Errors.render(conn, client_auth_error(reason))
    end
  end

  defp grant(%{"grant_type" => "authorization_code"} = params, jkt, client_auth_jkt) do
    OAuth.exchange_code(params, jkt, client_auth_jkt)
  end

  defp grant(%{"grant_type" => "refresh_token"} = params, jkt, client_auth_jkt) do
    OAuth.refresh(params, jkt, client_auth_jkt)
  end

  defp grant(_params, _jkt, _client_auth_jkt), do: {:error, :unsupported_grant_type}

  def revoke(conn, params) do
    with {:ok, checked} <- Proof.check(conn),
         {:ok, client_auth} <- authenticate_revocation(params) do
      _ =
        OAuth.revoke(params["token"], %{
          dpop_jkt: checked.assigns.dpop_jkt,
          client_auth: client_auth
        })

      checked |> Errors.no_store() |> Proof.with_nonce() |> send_resp(200, "")
    else
      {:error, reason, failed} -> Errors.render(failed, reason)
      {:error, reason} -> Errors.render(conn, client_auth_error(reason))
    end
  end

  defp authenticate_revocation(params) do
    if Map.has_key?(params, "client_id") do
      ClientAuth.authenticate(params)
    else
      {:ok, nil}
    end
  end

  defp client_auth_error(:invalid_client), do: :invalid_client_assertion
  defp client_auth_error(reason), do: reason
end
