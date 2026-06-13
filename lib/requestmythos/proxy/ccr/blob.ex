defmodule Requestmythos.Proxy.CCR.Blob do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  schema "ccr_blobs" do
    field :content, Requestmythos.Encrypted.Binary, redact: true
    field :byte_size, :integer
    field :expires_at, :utc_datetime
    # Use a plain field instead of belongs_to to avoid conflicts with the string PK
    field :org_id, :id
    timestamps(type: :utc_datetime, updated_at: false)
  end

  @doc false
  def changeset(blob, attrs) do
    blob
    |> cast(attrs, [:id, :org_id, :content, :byte_size, :expires_at])
    |> validate_required([:id, :org_id, :content, :byte_size, :expires_at])
    |> unique_constraint(:id, name: "ccr_blobs_pkey")
  end
end
