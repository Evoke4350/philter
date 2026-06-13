defmodule Requestmythos.Repo.Migrations.CreateLedgerEntries do
  use Ecto.Migration

  def change do
    create table(:ledger_entries) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :allocation_id, references(:allocations, on_delete: :delete_all)
      add :request_id, references(:usage_requests, on_delete: :nilify_all)
      add :kind, :string, null: false
      add :amount, :numeric, precision: 16, scale: 8, null: false
      add :reason, :string
      add :input_tokens, :integer
      add :output_tokens, :integer
      add :cache_read_tokens, :integer
      add :cache_write_tokens, :integer
      add :upstream_request_id, :string
      add :inserted_at, :utc_datetime, null: false, default: fragment("now()")
    end

    create index(:ledger_entries, [:org_id])
    create index(:ledger_entries, [:allocation_id])
    create constraint(:ledger_entries, :kind_valid, check: "kind IN ('debit','credit')")
    create constraint(:ledger_entries, :amount_nonneg, check: "amount >= 0")
  end
end
