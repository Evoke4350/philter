defmodule Requestmythos.Accounts.Org do
  use Ecto.Schema
  import Ecto.Changeset

  schema "orgs" do
    field :name, :string
    field :slug, :string
    field :weekly_budget, :decimal, default: Decimal.new(0)
    field :cache_optimization, :boolean, default: false
    field :context_compression, :boolean, default: false
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(org, attrs) do
    org
    |> cast(attrs, [:name])
    |> validate_required([:name])
    |> validate_length(:name, max: 160)
    |> put_slug()
    |> validate_required(:slug)
    |> unique_constraint(:slug)
  end

  def budget_changeset(org, attrs) do
    org
    |> cast(attrs, [:weekly_budget])
    |> validate_required([:weekly_budget])
    |> validate_number(:weekly_budget, greater_than_or_equal_to: 0)
  end

  def cache_optimization_changeset(org, attrs) do
    cast(org, attrs, [:cache_optimization])
  end

  def context_compression_changeset(org, attrs) do
    cast(org, attrs, [:context_compression])
  end

  defp put_slug(changeset) do
    case get_change(changeset, :name) do
      nil -> changeset
      name -> put_change(changeset, :slug, slugify(name))
    end
  end

  defp slugify(name) do
    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9\s-]/u, "")
      |> String.replace(~r/[\s-]+/, "-")
      |> String.trim("-")

    if slug == "" do
      "org-" <>
        (:crypto.strong_rand_bytes(4)
         |> Base.url_encode64(padding: false)
         |> String.downcase())
    else
      slug
    end
  end
end
