defmodule Requestmythos.Repo.Migrations.AddAllocationsRequestIdUniqueIndex do
  use Ecto.Migration

  def change do
    create unique_index(:allocations, [:request_id],
      where: "request_id IS NOT NULL",
      name: :allocations_request_id_index
    )
  end
end
