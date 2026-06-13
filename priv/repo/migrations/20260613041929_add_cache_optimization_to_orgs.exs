defmodule Requestmythos.Repo.Migrations.AddCacheOptimizationToOrgs do
  use Ecto.Migration

  def change do
    alter table(:orgs) do
      add :cache_optimization, :boolean, null: false, default: false
    end
  end
end
