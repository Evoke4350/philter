defmodule Requestmythos.Accounts.Membership do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.{Org, User}

  @roles [:owner, :admin, :member]
  def roles, do: @roles

  schema "memberships" do
    field :role, Ecto.Enum, values: @roles, default: :member
    belongs_to :org, Org
    belongs_to :user, User
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:role, :org_id, :user_id])
    |> validate_required([:role, :org_id, :user_id])
    |> validate_inclusion(:role, @roles)
    |> unique_constraint([:org_id, :user_id])
    |> assoc_constraint(:org)
    |> assoc_constraint(:user)
  end
end
