defmodule Requestmythos.Catalog do
  @moduledoc "Model pricing catalog and canonical cost computation."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Catalog.Model

  @million Decimal.new(1_000_000)

  @spec upsert_model(map()) :: {:ok, Model.t()} | {:error, Ecto.Changeset.t()}
  def upsert_model(%{slug: slug} = attrs) do
    case Repo.get_by(Model, slug: slug) do
      nil -> %Model{}
      existing -> existing
    end
    |> Model.changeset(attrs)
    |> Repo.insert_or_update()
  end

  @spec get_model_by_slug(String.t()) :: Model.t() | nil
  def get_model_by_slug(slug), do: Repo.get_by(Model, slug: slug)

  @spec get_model!(integer()) :: Model.t()
  def get_model!(id), do: Repo.get!(Model, id)

  @spec list_active_models() :: [Model.t()]
  def list_active_models, do: Repo.all(from m in Model, where: m.active == true, order_by: m.name)

  @doc "Exact cost in USD (Decimal) for a usage map with Anthropic token classes."
  @spec cost_usd(Model.t(), map()) :: Decimal.t()
  def cost_usd(%Model{} = m, usage) do
    line(m.input_price, usage[:input_tokens] || usage["input_tokens"] || 0)
    |> Decimal.add(line(m.output_price, usage[:output_tokens] || usage["output_tokens"] || 0))
    |> Decimal.add(line(m.cache_read_price, usage[:cache_read_input_tokens] || usage["cache_read_input_tokens"] || 0))
    |> Decimal.add(line(m.cache_write_price, usage[:cache_creation_input_tokens] || usage["cache_creation_input_tokens"] || 0))
  end

  defp line(price_per_mtok, tokens) do
    Decimal.mult(price_per_mtok, Decimal.div(Decimal.new(tokens), @million))
  end
end
