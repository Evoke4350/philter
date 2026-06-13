defmodule Requestmythos.Vault.OrgCredential do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.Org

  schema "org_credentials" do
    field :anthropic_key, Requestmythos.Encrypted.Binary, redact: true
    field :key_hint, :string
    field :rotated_at, :utc_datetime
    belongs_to :org, Org
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(cred, attrs) do
    cred
    |> cast(attrs, [:anthropic_key, :key_hint, :rotated_at, :org_id])
    |> validate_required([:anthropic_key, :key_hint, :rotated_at, :org_id])
    |> unique_constraint(:org_id)
  end
end
