defmodule Requestmythos.Repo.Migrations.CreateVotes do
  use Ecto.Migration

  def change do
    create table(:votes) do
      add :request_id, references(:usage_requests, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :value, :string, null: false
      add :comment, :text
      timestamps(type: :utc_datetime)
    end

    create unique_index(:votes, [:request_id, :user_id])
    create constraint(:votes, :value_valid, check: "value IN ('up','down')")
  end
end
