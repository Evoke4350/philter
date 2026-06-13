defmodule RequestmythosWeb.UsageLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog, Budget}

  setup :register_and_log_in_user

  test "usage page lists ledger debits", %{conn: conn, user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: Date.utc_today(), request_id: nil, expires_at: ~U[2026-12-31 00:00:00Z]})
    {:ok, _e, _a} = Budget.settle(%{allocation: alloc, model: model, usage: %{input_tokens: 1_000_000, output_tokens: 0}, upstream_request_id: "r1"})

    {:ok, _lv, html} = live(conn, ~p"/orgs/#{org.slug}/usage")
    assert html =~ "debit"
    assert html =~ "10"
  end

  # I2: each member sees only their own ledger entries, not other members' entries
  test "member A's usage page shows A's debit but not member B's debit", %{conn: conn, user: user_a} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Corp"}, user_a)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("1000"))

    {:ok, model} =
      Catalog.upsert_model(%{
        slug: "f6",
        name: "F6",
        provider: "anthropic",
        input_price: Decimal.new("10"),
        output_price: Decimal.new("50"),
        cache_read_price: Decimal.new("1"),
        cache_write_price: Decimal.new("12.5"),
        active: true
      })

    # Create user B and add them to the org
    user_b = user_fixture()
    Requestmythos.Repo.insert!(%Accounts.Membership{org_id: org.id, user_id: user_b.id, role: :member})

    # Allocate and settle for user A
    {:ok, alloc_a} = Budget.allocate(%{org: org, user: user_a, model: model, amount: Decimal.new("100"), today: Date.utc_today(), request_id: nil, expires_at: ~U[2027-12-31 00:00:00Z]})
    {:ok, _e_a, _} = Budget.settle(%{allocation: alloc_a, model: model, usage: %{input_tokens: 1_000_000, output_tokens: 0}, upstream_request_id: "req-user-a-upstream"})

    # Allocate and settle for user B
    {:ok, alloc_b} = Budget.allocate(%{org: org, user: user_b, model: model, amount: Decimal.new("100"), today: Date.utc_today(), request_id: nil, expires_at: ~U[2027-12-31 00:00:00Z]})
    {:ok, _e_b, _} = Budget.settle(%{allocation: alloc_b, model: model, usage: %{input_tokens: 2_000_000, output_tokens: 0}, upstream_request_id: "req-user-b-upstream"})

    # User A visits usage page — should see A's entry, not B's
    {:ok, _lv, html} = live(conn, ~p"/orgs/#{org.slug}/usage")

    assert html =~ "req-user-a-upstream"
    refute html =~ "req-user-b-upstream"
  end
end
