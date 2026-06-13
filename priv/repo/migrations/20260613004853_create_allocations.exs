defmodule Requestmythos.Repo.Migrations.CreateAllocations do
  use Ecto.Migration

  def change do
    create table(:allocations) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :model_id, references(:models, on_delete: :restrict), null: false
      add :request_id, references(:usage_requests, on_delete: :nilify_all)
      add :week_start, :date, null: false
      add :granted_amount, :numeric, precision: 14, scale: 6, null: false
      add :spent_amount, :numeric, precision: 16, scale: 8, null: false, default: 0
      add :status, :string, null: false, default: "active"
      add :expires_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime)
    end

    create index(:allocations, [:org_id, :week_start])
    create index(:allocations, [:user_id])
    create constraint(:allocations, :status_valid, check: "status IN ('active','exhausted','expired','revoked')")
  end
end
