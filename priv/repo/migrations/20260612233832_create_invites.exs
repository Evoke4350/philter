defmodule Requestmythos.Repo.Migrations.CreateInvites do
  use Ecto.Migration

  def change do
    create table(:invites) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :email, :string, null: false
      add :role, :string, null: false, default: "member"
      add :token_hash, :binary, null: false
      add :accepted_at, :utc_datetime
      add :expires_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:invites, [:token_hash])
    create index(:invites, [:org_id])
  end
end
