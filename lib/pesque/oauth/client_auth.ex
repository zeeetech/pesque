defmodule Pesque.OAuth.ClientAuth do
  @moduledoc """
  Authenticate OAuth clients using the metadata document at their client_id.

  Public clients do not send an assertion. Confidential clients prove
  possession of their published signing key on every authenticated request.
  """

  alias Pesque.OAuth.Client
  alias Pesque.OAuth.ClientAssertion

  @doc "Resolves and authenticates a client's OAuth request parameters."
  def authenticate(params) when is_map(params) do
    with {:ok, client_id} <- client_id(params),
         {:ok, metadata} <- Client.resolve(client_id) do
      authenticate(client_id, params, metadata)
    end
  end

  def authenticate(_params), do: {:error, :invalid_client}

  defp authenticate(client_id, params, metadata) do
    if Client.confidential?(metadata) do
      authenticate_confidential(client_id, params, metadata)
    else
      authenticate_public(client_id, params, metadata)
    end
  end

  defp authenticate_confidential(client_id, params, metadata) do
    with assertion_type when is_binary(assertion_type) <- params["client_assertion_type"],
         assertion when is_binary(assertion) <- params["client_assertion"],
         {:ok, %{jkt: jkt}} <-
           ClientAssertion.verify(client_id, metadata, assertion_type, assertion) do
      {:ok, %{client_id: client_id, metadata: metadata, client_auth_jkt: jkt}}
    else
      _ -> {:error, :invalid_client}
    end
  end

  defp authenticate_public(client_id, params, metadata) do
    if ClientAssertion.requested?(params) do
      {:error, :invalid_client}
    else
      {:ok, %{client_id: client_id, metadata: metadata, client_auth_jkt: nil}}
    end
  end

  defp client_id(%{"client_id" => client_id}) when is_binary(client_id) and client_id != "",
    do: {:ok, client_id}

  defp client_id(_params), do: {:error, :invalid_client}
end
