defmodule Pesque.Accounts.Tokens do
  @moduledoc false

  alias Pesque.Accounts.Token

  defdelegate purposes(), to: Token
  defdelegate changeset(attrs), to: Token
  defdelegate issue(purpose, did, ttl_seconds, email \\ nil), to: Token
  defdelegate fetch(purpose, token, did \\ nil), to: Token
  defdelegate spend(row), to: Token
  defdelegate hash_token(token), to: Token
  defdelegate normalize(token), to: Token
end
