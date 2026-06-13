defmodule Requestmythos.Requests.Vote do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.User
  alias Requestmythos.Requests.UsageRequest

  schema "votes" do
    field :value, Ecto.Enum, values: [:up, :down]
    field :comment, :string
    belongs_to :request, UsageRequest
    belongs_to :user, User
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(vote, attrs) do
    vote
    |> cast(attrs, [:request_id, :user_id, :value, :comment])
    |> validate_required([:request_id, :user_id, :value])
    |> unique_constraint([:request_id, :user_id])
  end
end
