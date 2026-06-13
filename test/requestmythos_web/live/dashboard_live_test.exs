defmodule RequestmythosWeb.DashboardLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias Requestmythos.{Accounts, Catalog, Budget}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, _m} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "Fable 5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    %{org: org}
  end

  test "submitting a request shows it in the list", %{conn: conn, org: org} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}")
    html =
      lv
      |> form("#request-form", request: %{model_id: Catalog.get_model_by_slug("claude-fable-5").id, requested_amount: "25", justification: "Need Fable 5 for the audit work"})
      |> render_submit()

    assert html =~ "Need Fable 5 for the audit work"
    assert html =~ "pending"
  end

  # I1: bad input must flash an error and not crash the LiveView
  test "submitting a request with an empty amount shows a flash and creates no request", %{conn: conn, org: org, user: user} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}")
    scope = Accounts.scope_for(user, org)

    html =
      lv
      |> form("#request-form", request: %{
        model_id: Catalog.get_model_by_slug("claude-fable-5").id,
        requested_amount: "",
        justification: "should not be created"
      })
      |> render_submit()

    assert html =~ "Invalid model or amount"
    refute html =~ "should not be created"
    assert Requestmythos.Requests.list_requests(scope) == []
  end

  test "submitting a request with a non-numeric amount shows a flash and creates no request", %{conn: conn, org: org, user: user} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}")
    scope = Accounts.scope_for(user, org)

    html =
      lv
      |> form("#request-form", request: %{
        model_id: Catalog.get_model_by_slug("claude-fable-5").id,
        requested_amount: "not-a-number",
        justification: "should not be created"
      })
      |> render_submit()

    assert html =~ "Invalid model or amount"
    refute html =~ "should not be created"
    assert Requestmythos.Requests.list_requests(scope) == []
  end

  test "issuing a token for an active allocation shows it once with the base URL", %{conn: conn, org: org, user: user} do
    {:ok, model} = Catalog.upsert_model(%{slug: "f5b", name: "F5b", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, org2} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, alloc} = Budget.allocate(%{org: org2, user: user, model: model, amount: Decimal.new("100"), today: Date.utc_today(), request_id: nil, expires_at: ~U[2026-12-31 00:00:00Z]})

    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}")
    html = lv |> element("button[phx-click='issue_token'][phx-value-id='#{alloc.id}']") |> render_click()

    assert html =~ "rmp_"               # the one-time token
    assert html =~ "/proxy"             # base URL hint
  end
end
