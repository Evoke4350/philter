defmodule Requestmythos.Catalog.Model do
  use Ecto.Schema
  import Ecto.Changeset

  schema "models" do
    field :slug, :string
    field :name, :string
    field :provider, :string, default: "anthropic"
    field :input_price, :decimal
    field :output_price, :decimal
    field :cache_read_price, :decimal
    field :cache_write_price, :decimal
    field :active, :boolean, default: true
    timestamps(type: :utc_datetime)
  end

  @price_fields [:input_price, :output_price, :cache_read_price, :cache_write_price]

  @doc false
  def changeset(model, attrs) do
    changeset =
      model
      |> cast(attrs, [:slug, :name, :provider, :active | @price_fields])
      |> validate_required([:slug, :name, :provider, :active | @price_fields])
      |> unique_constraint(:slug)

    Enum.reduce(@price_fields, changeset, fn field, cs ->
      validate_number(cs, field, greater_than_or_equal_to: 0)
    end)
  end
end
