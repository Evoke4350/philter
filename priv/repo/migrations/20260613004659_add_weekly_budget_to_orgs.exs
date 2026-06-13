defmodule Requestmythos.Repo.Migrations.AddWeeklyBudgetToOrgs do
  use Ecto.Migration

  def change do
    alter table(:orgs) do
      add :weekly_budget, :numeric, precision: 14, scale: 6, null: false, default: 0
    end
  end
end
