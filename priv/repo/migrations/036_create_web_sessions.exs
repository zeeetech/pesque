defmodule Pesque.Repo.Migrations.CreateWebSessions do
  use Ecto.Migration

  def change do
    create table(:web_sessions) do
      add :token_hash, :text, null: false
      add :did, :text, null: false
      add :csrf_token, :text, null: false
      add :expires_at, :utc_datetime, null: false

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:web_sessions, [:token_hash])
    create index(:web_sessions, [:did])
  end
end
