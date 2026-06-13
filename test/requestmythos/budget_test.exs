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

  describe "ledger" do
    alias Requestmythos.{Budget, Catalog}

    setup _context do
      {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
      %{model: model}
    end

    setup %{org: org, user: user, model: model} do
      {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-20 00:00:00Z]})
      %{alloc: alloc}
    end

    test "settle/1 appends a debit, bumps spent, derives balance", %{alloc: alloc, model: model} do
      usage = %{input_tokens: 1_000_000, output_tokens: 1_000_000}  # $10 + $50 = $60
      assert {:ok, entry, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: usage, upstream_request_id: "req_abc"})
      assert entry.kind == :debit
      assert Decimal.equal?(entry.amount, Decimal.new("60"))
      assert Decimal.equal?(alloc2.spent_amount, Decimal.new("60"))
      assert Decimal.equal?(Budget.allocation_remaining(alloc2), Decimal.new("40"))
      assert Decimal.equal?(Budget.ledger_balance(alloc2), Decimal.new("60"))  # net debits
      assert alloc2.status == :active
    end

    test "settle/1 marks the allocation exhausted when spent >= granted", %{alloc: alloc, model: model} do
      usage = %{input_tokens: 2_000_000, output_tokens: 2_000_000}  # $20 + $100 = $120 > $100
      {:ok, _entry, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: usage, upstream_request_id: "req_big"})
      assert alloc2.status == :exhausted
    end

    test "refund/3 appends a credit and reduces spent", %{alloc: alloc, model: model} do
      {:ok, _e, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: %{input_tokens: 1_000_000, output_tokens: 0}, upstream_request_id: "r1"})  # $10
      {:ok, _c, alloc3} = Budget.refund(alloc2, Decimal.new("4"), "overcharge correction")
      assert Decimal.equal?(alloc3.spent_amount, Decimal.new("6"))
      assert Decimal.equal?(Budget.ledger_balance(alloc3), Decimal.new("6"))
    end

    test "reconcile/1 confirms spent == net ledger", %{alloc: alloc, model: model} do
      {:ok, _e, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: %{input_tokens: 500_000, output_tokens: 0}, upstream_request_id: "r1"})  # $5
      assert Budget.reconcile(alloc2) == :ok
    end

    test "two sequential settles accumulate correctly", %{alloc: alloc, model: model} do
      # $5 then $5 should give spent_amount = $10
      usage = %{input_tokens: 500_000, output_tokens: 0}  # $5
      {:ok, _e1, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: usage, upstream_request_id: "r1"})
      {:ok, _e2, alloc3} = Budget.settle(%{allocation: alloc2, model: model, usage: usage, upstream_request_id: "r2"})
      assert Decimal.equal?(alloc3.spent_amount, Decimal.new("10"))
      assert Budget.reconcile(alloc3) == :ok
    end
  end

  describe "expiry + weekly reset" do
    alias Requestmythos.{Budget, Catalog}

    setup _context do
      {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
      %{model: model}
    end

    test "new week gets a fresh pool independent of last week's allocations", %{org: org, user: user, model: model} do
      {:ok, _} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("400"), today: ~D[2026-06-08], request_id: nil, expires_at: ~U[2026-06-12 00:00:00Z]})
      # last week nearly drained
      assert Decimal.equal?(Budget.pool_remaining(org, ~D[2026-06-08]), Decimal.new("100"))
      # next week is full again
      assert Decimal.equal?(Budget.pool_remaining(org, ~D[2026-06-15]), Decimal.new("500"))
    end

    test "expire_allocations/1 marks past-due active allocations expired", %{org: org, user: user, model: model} do
      {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("50"), today: ~D[2026-06-08], request_id: nil, expires_at: ~U[2026-06-10 00:00:00Z]})
      count = Budget.expire_allocations(~U[2026-06-11 00:00:00Z])
      assert count >= 1
      assert Requestmythos.Repo.get!(Budget.Allocation, alloc.id).status == :expired
    end

    # C3 — bump_spent must not resurrect dead allocations
    test "C3: settle/1 on an :expired allocation leaves status :expired but still records spent", %{org: org, user: user, model: model} do
      {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("50"), today: ~D[2026-06-08], request_id: nil, expires_at: ~U[2026-06-10 00:00:00Z]})
      # expire it
      Budget.expire_allocations(~U[2026-06-11 00:00:00Z])
      expired_alloc = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
      assert expired_alloc.status == :expired

      # settle should not resurrect it
      usage = %{input_tokens: 500_000, output_tokens: 0}  # $5
      assert {:ok, _entry, alloc2} = Budget.settle(%{allocation: expired_alloc, model: model, usage: usage, upstream_request_id: "r_expire"})
      assert alloc2.status == :expired
      assert Decimal.compare(alloc2.spent_amount, Decimal.new("0")) == :gt
    end
  end

  describe "ledger error handling" do
    alias Requestmythos.{Budget, Catalog}

    setup _context do
      {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
      %{model: model}
    end

    setup %{org: org, user: user, model: model} do
      {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-20 00:00:00Z]})
      %{alloc: alloc}
    end

    # I1 — negative refund must not crash with MatchError
    test "I1: refund with a negative amount returns {:error, changeset} without raising MatchError", %{alloc: alloc} do
      result = Budget.refund(alloc, Decimal.new("-5"), "bad refund")
      assert {:error, %Ecto.Changeset{}} = result

      # No ledger entry was written
      entry_count = Requestmythos.Repo.one(
        from e in Requestmythos.Budget.LedgerEntry,
          where: e.allocation_id == ^alloc.id,
          select: count(e.id)
      )
      assert entry_count == 0

      # spent_amount is unchanged
      fresh = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
      assert Decimal.equal?(fresh.spent_amount, Decimal.new("0"))
    end
  end
end
