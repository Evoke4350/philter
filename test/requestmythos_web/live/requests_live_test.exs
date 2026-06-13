defmodule RequestmythosWeb.RequestsLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias Requestmythos.{Accounts, Catalog, Requests}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)

    {:ok, model} =
      Catalog.upsert_model(%{
        slug: "f5",
        name: "F5",
        provider: "anthropic",
        input_price: Decimal.new("10"),
        output_price: Decimal.new("50"),
        cache_read_price: Decimal.new("1"),
        cache_write_price: Decimal.new("12.5"),
        active: true
      })

    scope = Accounts.scope_for(user, org)

    {:ok, req} =
      Requests.create_request(scope, %{
        model_id: model.id,
        requested_amount: Decimal.new("25"),
        justification: "need it for audit"
      })

    %{org: org, req: req}
  end

  test "casting an up vote updates the tally", %{conn: conn, org: org} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/requests")
    html = lv |> element("button[phx-click='vote'][phx-value-value='up']") |> render_click()
    assert html =~ "▲ 1"
  end

  # I1: a vote event with a bogus value must not crash the LiveView
  test "a vote event with a bogus value shows a flash and does not crash", %{conn: conn, org: org, req: req} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/requests")

    html = lv |> render_hook("vote", %{"id" => "#{req.id}", "value" => "sideways"})

    assert html =~ "Invalid vote value"
    # The view is still alive and renders the request
    assert html =~ "need it for audit"
  end
end
