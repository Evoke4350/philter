defmodule RequestmythosWeb.DashboardLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog}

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
end
