defmodule Pesque.Accounts.WebSession do
  @moduledoc """
  A server-side record of a browser login.

  The session token is stored as its SHA-256 hash, so a row read out of this
  table is not a credential. The CSRF secret is stored as issued because the
  cookie check compares it directly.
  """

  use Ecto.Schema

  import Ecto.Changeset

  schema "web_sessions" do
    field :token_hash, :string
    field :did, :string
    field :csrf_token, :string
    field :expires_at, :utc_datetime

    timestamps(type: :utc_datetime, updated_at: false)
  end

  def changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:token_hash, :did, :csrf_token, :expires_at])
    |> validate_required([:token_hash, :did, :csrf_token, :expires_at])
    |> unique_constraint(:token_hash)
  end

  def hash(token), do: Base.encode16(:crypto.hash(:sha256, token), case: :lower)
end
