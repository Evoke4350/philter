defmodule Requestmythos.Repo.Migrations.CreateModels do
  use Ecto.Migration

  def change do
    create table(:models) do
      add :slug, :string, null: false
      add :name, :string, null: false
      add :provider, :string, null: false, default: "anthropic"
      add :input_price, :numeric, precision: 12, scale: 4, null: false
      add :output_price, :numeric, precision: 12, scale: 4, null: false
      add :cache_read_price, :numeric, precision: 12, scale: 4, null: false
      add :cache_write_price, :numeric, precision: 12, scale: 4, null: false
      add :active, :boolean, null: false, default: true
      timestamps(type: :utc_datetime)
    end

    create unique_index(:models, [:slug])
  end
end
