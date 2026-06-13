defmodule Requestmythos.Budget.WeeklyPool do
  use Ecto.Schema
  alias Requestmythos.Accounts.Org

  schema "weekly_pools" do
    field :week_start, :date
    field :limit_amount, :decimal
    belongs_to :org, Org
    timestamps(type: :utc_datetime)
  end
end
