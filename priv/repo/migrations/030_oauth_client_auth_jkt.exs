defmodule Pesque.Repo.Migrations.OauthClientAuthJkt do
  use Ecto.Migration

  def change do
    alter table(:oauth_requests) do
      add :client_auth_jkt, :text
    end

    alter table(:oauth_tokens) do
      add :client_auth_jkt, :text
    end
  end
end
