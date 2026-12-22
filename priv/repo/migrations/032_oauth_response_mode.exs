defmodule Pesque.Repo.Migrations.OauthResponseMode do
  use Ecto.Migration

  def change do
    alter table(:oauth_requests) do
      add :response_mode, :text, null: false, default: "query"
    end
  end
end
