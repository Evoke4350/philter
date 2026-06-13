defmodule Requestmythos.Budget.Allocation do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.{Org, User}
  alias Requestmythos.Catalog.Model
  alias Requestmythos.Requests.UsageRequest

  @statuses [:active, :exhausted, :expired, :revoked]
  def statuses, do: @statuses

  schema "allocations" do
    field :week_start, :date
    field :granted_amount, :decimal
    field :spent_amount, :decimal, default: Decimal.new(0)
    field :status, Ecto.Enum, values: @statuses, default: :active
    field :expires_at, :utc_datetime
    belongs_to :org, Org
    belongs_to :user, User
    belongs_to :model, Model
    belongs_to :request, UsageRequest
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(alloc, attrs) do
    alloc
    |> cast(attrs, [:org_id, :user_id, :model_id, :request_id, :week_start, :granted_amount, :spent_amount, :status, :expires_at])
    |> validate_required([:org_id, :user_id, :model_id, :week_start, :granted_amount, :expires_at])
    |> validate_number(:granted_amount, greater_than: 0)
  end
end
