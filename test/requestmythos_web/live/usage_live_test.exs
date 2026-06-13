defmodule RequestmythosWeb.UsageLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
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
end
