defmodule Pesque.Repo.Migrations.MultiDomainUsernames do
  use Ecto.Migration

  def up do
    drop_if_exists index(:users, [:username], name: :users_username_index)
  end

  def down do
    create unique_index(:users, [:username],
             where: "username IS NOT NULL",
             name: :users_username_index
           )
  end
end
