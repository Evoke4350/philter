defmodule Requestmythos.BudgetTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.{Budget, Accounts}
  import Requestmythos.AccountsFixtures

  setup do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    %{org: org, user: user}
  end

  test "week_start/1 returns the Monday of the week" do
    assert Budget.week_start(~D[2026-06-13]) == ~D[2026-06-08]  # Sat → Mon
    assert Budget.week_start(~D[2026-06-08]) == ~D[2026-06-08]  # Mon → Mon
  end

  test "current_pool/2 creates a pool seeded from the org weekly_budget, idempotent", %{org: org} do
    pool = Budget.current_pool(org, ~D[2026-06-13])
    assert pool.week_start == ~D[2026-06-08]
    assert Decimal.equal?(pool.limit_amount, Decimal.new("500"))
    pool2 = Budget.current_pool(org, ~D[2026-06-13])
    assert pool2.id == pool.id
  end

  test "pool_remaining/2 starts at the full limit", %{org: org} do
    assert Decimal.equal?(Budget.pool_remaining(org, ~D[2026-06-13]), Decimal.new("500"))
  end

  describe "allocations" do
    alias Requestmythos.{Budget, Catalog}

    setup _context do
      {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
      %{model: model}
    end

    test "allocate/1 reserves from the pool and draws it down", %{org: org, user: user, model: model} do
      today = ~D[2026-06-13]
      assert {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("200"), today: today, request_id: nil, expires_at: ~U[2026-06-15 00:00:00Z]})
      assert Decimal.equal?(alloc.granted_amount, Decimal.new("200"))
      assert Decimal.equal?(alloc.spent_amount, Decimal.new("0"))
      assert alloc.status == :active
      assert Decimal.equal?(Budget.pool_remaining(org, today), Decimal.new("300"))
    end

    test "allocate/1 refuses to exceed the weekly pool", %{org: org, user: user, model: model} do
      today = ~D[2026-06-13]
      {:ok, _} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("400"), today: today, request_id: nil, expires_at: ~U[2026-06-15 00:00:00Z]})
      assert {:error, :insufficient_pool} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("200"), today: today, request_id: nil, expires_at: ~U[2026-06-15 00:00:00Z]})
      assert Decimal.equal?(Budget.pool_remaining(org, today), Decimal.new("100"))
    end

    test "allocation_remaining/1 = granted - spent", %{org: org, user: user, model: model} do
      {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("50"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-15 00:00:00Z]})
      assert Decimal.equal?(Budget.allocation_remaining(alloc), Decimal.new("50"))
    end
  end
end
