defmodule Requestmythos.CatalogTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.Catalog

  defp fable5 do
    {:ok, m} =
      Catalog.upsert_model(%{
        slug: "claude-fable-5",
        name: "Claude Fable 5",
        provider: "anthropic",
        input_price: Decimal.new("10"),
        output_price: Decimal.new("50"),
        cache_read_price: Decimal.new("1"),
        cache_write_price: Decimal.new("12.5"),
        active: true
      })
    m
  end

  test "upsert_model/1 creates then updates by slug" do
    m1 = fable5()
    assert m1.slug == "claude-fable-5"
    {:ok, m2} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "Claude Fable 5", provider: "anthropic", input_price: Decimal.new("11"), output_price: Decimal.new("55"), cache_read_price: Decimal.new("1.1"), cache_write_price: Decimal.new("13.75"), active: true})
    assert m2.id == m1.id
    assert Decimal.equal?(m2.input_price, Decimal.new("11"))
  end

  test "cost_usd/2 computes exact cost across token classes" do
    m = fable5()
    # 1,000,000 input @ $10 + 2,000,000 output @ $50 + 500,000 cache_read @ $1 + 100,000 cache_write @ $12.5
    usage = %{
      input_tokens: 1_000_000,
      output_tokens: 2_000_000,
      cache_read_input_tokens: 500_000,
      cache_creation_input_tokens: 100_000
    }
    # 10 + 100 + 0.5 + 1.25 = 111.75
    assert Decimal.equal?(Catalog.cost_usd(m, usage), Decimal.new("111.75"))
  end

  test "cost_usd/2 tolerates missing token classes (treated as 0)" do
    m = fable5()
    assert Decimal.equal?(Catalog.cost_usd(m, %{input_tokens: 1_000_000, output_tokens: 0}), Decimal.new("10"))
  end

  test "list_active_models/0 returns only active" do
    fable5()
    {:ok, _} = Catalog.upsert_model(%{slug: "old", name: "Old", provider: "anthropic", input_price: Decimal.new("1"), output_price: Decimal.new("1"), cache_read_price: Decimal.new("0.1"), cache_write_price: Decimal.new("1.25"), active: false})
    slugs = Catalog.list_active_models() |> Enum.map(& &1.slug)
    assert "claude-fable-5" in slugs
    refute "old" in slugs
  end
end
