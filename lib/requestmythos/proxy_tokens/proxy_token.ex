defmodule Requestmythos.ProxyTokens.ProxyToken do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.Org
  alias Requestmythos.Budget.Allocation

  schema "proxy_tokens" do
    field :token_hash, :binary, redact: true
    field :token_prefix, :string
    field :revoked_at, :utc_datetime
    field :last_used_at, :utc_datetime
    belongs_to :org, Org
    belongs_to :allocation, Allocation
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(token, attrs) do
    token
    |> cast(attrs, [:org_id, :allocation_id, :token_hash, :token_prefix, :revoked_at, :last_used_at])
    |> validate_required([:org_id, :allocation_id, :token_hash, :token_prefix])
    |> unique_constraint(:token_hash)
  end
end
