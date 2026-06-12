defmodule Requestmythos.Accounts.Invite do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.Org

  @roles [:owner, :admin, :member]

  schema "invites" do
    field :email, :string
    field :role, Ecto.Enum, values: @roles, default: :member
    field :token_hash, :binary
    field :accepted_at, :utc_datetime
    field :expires_at, :utc_datetime
    belongs_to :org, Org
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(invite, attrs) do
    invite
    |> cast(attrs, [:email, :role, :token_hash, :expires_at, :org_id, :accepted_at])
    |> validate_required([:email, :role, :token_hash, :expires_at, :org_id])
    |> validate_format(:email, ~r/^[^@,;\s]+@[^@,;\s]+$/)
    |> unique_constraint(:token_hash)
  end
end
