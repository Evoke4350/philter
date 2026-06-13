defmodule Requestmythos.Repo.Migrations.CreateWeeklyPools do
  use Ecto.Migration

  def change do
    create table(:weekly_pools) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :week_start, :date, null: false
      add :limit_amount, :numeric, precision: 14, scale: 6, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:weekly_pools, [:org_id, :week_start])
  end
end
