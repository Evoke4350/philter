defmodule Requestmythos.Repo.Migrations.CreateProxyTokens do
  use Ecto.Migration

  def change do
    create table(:proxy_tokens) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :allocation_id, references(:allocations, on_delete: :delete_all), null: false
      add :token_hash, :binary, null: false
      add :token_prefix, :string, null: false
      add :revoked_at, :utc_datetime
      add :last_used_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:proxy_tokens, [:token_hash])
    create index(:proxy_tokens, [:allocation_id])
  end
end
