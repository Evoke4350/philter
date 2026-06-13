defmodule Requestmythos.Catalog.Seeds do
  alias Requestmythos.Catalog

  @models [
    %{slug: "claude-fable-5", name: "Claude Fable 5", provider: "anthropic",
      input_price: "10", output_price: "50", cache_read_price: "1", cache_write_price: "12.5", active: true},
    %{slug: "claude-opus-4-8", name: "Claude Opus 4.8", provider: "anthropic",
      input_price: "5", output_price: "25", cache_read_price: "0.5", cache_write_price: "6.25", active: true}
  ]

  def seed do
    for m <- @models do
      {:ok, _} =
        Catalog.upsert_model(%{
          m
          | input_price: Decimal.new(m.input_price),
            output_price: Decimal.new(m.output_price),
            cache_read_price: Decimal.new(m.cache_read_price),
            cache_write_price: Decimal.new(m.cache_write_price)
        })
    end

    :ok
  end
end
