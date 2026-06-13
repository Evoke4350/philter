defmodule Requestmythos.Budget.LedgerEntry do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.Org
  alias Requestmythos.Budget.Allocation

  @primary_key {:id, :id, autogenerate: true}
  schema "ledger_entries" do
    field :kind, Ecto.Enum, values: [:debit, :credit]
    field :amount, :decimal
    field :reason, :string
    field :input_tokens, :integer
    field :output_tokens, :integer
    field :cache_read_tokens, :integer
    field :cache_write_tokens, :integer
    field :upstream_request_id, :string
    field :inserted_at, :utc_datetime, read_after_writes: true
    belongs_to :org, Org
    belongs_to :allocation, Allocation
    belongs_to :request, Requestmythos.Requests.UsageRequest
  end

  @doc false
  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [:org_id, :allocation_id, :request_id, :kind, :amount, :reason, :input_tokens, :output_tokens, :cache_read_tokens, :cache_write_tokens, :upstream_request_id])
    |> validate_required([:org_id, :kind, :amount])
    |> validate_number(:amount, greater_than_or_equal_to: 0)
  end
end
