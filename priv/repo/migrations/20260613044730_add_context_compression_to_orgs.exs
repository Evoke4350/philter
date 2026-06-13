defmodule Requestmythos.Repo.Migrations.AddContextCompressionToOrgs do
  use Ecto.Migration

  def change do
    alter table(:orgs) do
      add :context_compression, :boolean, null: false, default: false
    end
  end
end
