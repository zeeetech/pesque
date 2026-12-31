defmodule Pesque.Accounts.WebSessions do
  @moduledoc false

  import Ecto.Query

  alias Pesque.Accounts.User
  alias Pesque.Accounts.WebSession
  alias Pesque.Repo

  @ttl_seconds 7 * 24 * 60 * 60

  def create_web_session(%User{did: did}) do
    token = random_token()
    csrf_token = random_token()

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(@ttl_seconds, :second)
      |> DateTime.truncate(:second)

    attrs = %{
      token_hash: WebSession.hash(token),
      did: did,
      csrf_token: csrf_token,
      expires_at: expires_at
    }

    case WebSession.changeset(attrs) |> Repo.insert() do
      {:ok, _row} ->
        {:ok, %{token: token, csrf_token: csrf_token, expires_at: expires_at}}

      {:error, _changeset} ->
        {:error, :session_not_created}
    end
  end

  def fetch_web_session(token) when is_binary(token) do
    case Repo.get_by(WebSession, token_hash: WebSession.hash(token)) do
      %WebSession{expires_at: expires_at} = row ->
        if DateTime.before?(expires_at, DateTime.utc_now()) do
          {:error, :invalid_session}
        else
          {:ok, row}
        end

      nil ->
        {:error, :invalid_session}
    end
  end

  def fetch_web_session(_token), do: {:error, :invalid_session}

  def delete_web_session(token) when is_binary(token) do
    Repo.delete_all(from s in WebSession, where: s.token_hash == ^WebSession.hash(token))
    :ok
  end

  def delete_web_session(_token), do: :ok

  def delete_all_web_sessions(did) when is_binary(did) do
    Repo.delete_all(from s in WebSession, where: s.did == ^did)
    :ok
  end

  def delete_all_web_sessions(_did), do: :ok

  defp random_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
end
