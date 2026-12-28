defmodule Pesque.Repo.Migrations.AddEmailAuthFactorToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :email_auth_factor, :boolean, null: false, default: false
    end
  end
end
