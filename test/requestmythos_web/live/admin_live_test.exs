defmodule RequestmythosWeb.AdminLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog, Requests, Budget}

  setup :register_and_log_in_user

  setup %{user: owner} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, owner)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))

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

    member = user_fixture()
    Requestmythos.Repo.insert!(%Accounts.Membership{org_id: org.id, user_id: member.id, role: :member})

    {:ok, req} =
      Requests.create_request(Accounts.scope_for(member, org), %{
        model_id: model.id,
        requested_amount: Decimal.new("100"),
        justification: "need it for the audit"
      })

    %{org: org, req: req}
  end

  test "owner approves a request, minting an allocation", %{conn: conn, org: org, req: req} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/admin")

    html =
      lv
      |> form("#approve-#{req.id}", approval: %{granted_amount: "150", expires_at: "2026-06-30T00:00"})
      |> render_submit()

    assert html =~ "approved"
    assert Decimal.equal?(Budget.pool_remaining(org, Date.utc_today()), Decimal.new("350"))
  end

  test "a member cannot reach admin", %{org: org} do
    member = user_fixture()
    Requestmythos.Repo.insert!(%Accounts.Membership{org_id: org.id, user_id: member.id, role: :member})
    # log in as the member instead — use a fresh conn
    member_conn = log_in_user(build_conn(), member)
    assert {:error, {:live_redirect, _}} = live(member_conn, ~p"/orgs/#{org.slug}/admin")
  end
end
