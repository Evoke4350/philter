defmodule Requestmythos.Repo.Migrations.CreateOrgCredentials do
  use Ecto.Migration

  def change do
    create table(:org_credentials) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :anthropic_key, :binary, null: false   # Cloak ciphertext
      add :key_hint, :string, null: false         # last 4 chars, for display
      add :rotated_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:org_credentials, [:org_id])
  end
end
