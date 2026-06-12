defmodule Requestmythos.Repo.Migrations.AddRoleCheckConstraints do
  use Ecto.Migration

  def change do
    create constraint("memberships", :role_must_be_valid, check: "role IN ('owner','admin','member')")
    create constraint("invites", :role_must_be_valid, check: "role IN ('owner','admin','member')")
  end
end
