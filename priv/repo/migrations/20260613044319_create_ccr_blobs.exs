defmodule Requestmythos.Repo.Migrations.CreateCcrBlobs do
  use Ecto.Migration

  def change do
    create table(:ccr_blobs, primary_key: false) do
      add :id, :string, primary_key: true
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :content, :binary, null: false        # Cloak ciphertext
      add :byte_size, :integer, null: false
      add :expires_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:ccr_blobs, [:org_id, :id])
    create index(:ccr_blobs, [:expires_at])
  end
end
