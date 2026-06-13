defmodule Requestmythos.CatalogSeedsTest do
  use Requestmythos.DataCase, async: true
  alias Requestmythos.Catalog

  test "seed/0 inserts Fable 5 and Opus 4.8 with correct prices and is idempotent" do
    Catalog.Seeds.seed()
    Catalog.Seeds.seed()

    f = Catalog.get_model_by_slug("claude-fable-5")
    assert Decimal.equal?(f.input_price, Decimal.new("10"))
    assert Decimal.equal?(f.output_price, Decimal.new("50"))

    o = Catalog.get_model_by_slug("claude-opus-4-8")
    assert Decimal.equal?(o.input_price, Decimal.new("5"))
    assert Decimal.equal?(o.output_price, Decimal.new("25"))

    assert Requestmythos.Repo.aggregate(Catalog.Model, :count) == 2
  end
end
