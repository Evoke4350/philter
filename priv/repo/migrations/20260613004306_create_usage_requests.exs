defmodule Requestmythos.Repo.Migrations.CreateUsageRequests do
  use Ecto.Migration

  def change do
    create table(:usage_requests) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :requester_id, references(:users, on_delete: :delete_all), null: false
      add :model_id, references(:models, on_delete: :restrict), null: false
      add :requested_amount, :numeric, precision: 14, scale: 6, null: false
      add :justification, :text, null: false
      add :status, :string, null: false, default: "pending"
      add :decided_by_id, references(:users, on_delete: :nilify_all)
      add :granted_amount, :numeric, precision: 14, scale: 6
      add :expires_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create index(:usage_requests, [:org_id])
    create index(:usage_requests, [:org_id, :status])
    create constraint(:usage_requests, :status_valid, check: "status IN ('pending','approved','denied','expired')")
  end
end
