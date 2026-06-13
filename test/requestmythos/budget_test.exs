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
end
