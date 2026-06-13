defmodule Requestmythos.Requests.UsageRequest do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.{Org, User}
  alias Requestmythos.Catalog.Model

  @statuses [:pending, :approved, :denied, :expired]
  def statuses, do: @statuses

  schema "usage_requests" do
    field :requested_amount, :decimal
    field :justification, :string
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :granted_amount, :decimal
    field :expires_at, :utc_datetime
    belongs_to :org, Org
    belongs_to :requester, User
    belongs_to :model, Model
    belongs_to :decided_by, User
    timestamps(type: :utc_datetime)
  end

  @doc false
  def create_changeset(req, attrs) do
    req
    |> cast(attrs, [:org_id, :requester_id, :model_id, :requested_amount, :justification])
    |> validate_required([:org_id, :requester_id, :model_id, :requested_amount, :justification])
    |> validate_number(:requested_amount, greater_than: 0)
    |> validate_length(:justification, min: 10, max: 2000)
    |> assoc_constraint(:model)
  end
end
