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

    %{org: org, req: req, member: member}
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

  # I1: approve with empty expires_at must flash "Pick an expiry date" and mint no allocation
  test "approving a request with an empty expires_at shows a flash and mints no allocation", %{conn: conn, org: org, req: req, member: member} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/admin")

    html =
      lv
      |> form("#approve-#{req.id}", approval: %{granted_amount: "100", expires_at: ""})
      |> render_submit()

    assert html =~ "Pick an expiry date"
    # No allocation should have been minted for the member
    assert Budget.list_user_allocations(Accounts.scope_for(member, org)) == []
  end

  test "a member cannot reach admin", %{org: org} do
    member = user_fixture()
    Requestmythos.Repo.insert!(%Accounts.Membership{org_id: org.id, user_id: member.id, role: :member})
    # log in as the member instead — use a fresh conn
    member_conn = log_in_user(build_conn(), member)
    assert {:error, {:live_redirect, _}} = live(member_conn, ~p"/orgs/#{org.slug}/admin")
  end

  # N1: defense-in-depth — set_budget event-layer role check.
  # The on_mount hook at :org live_session derives scope once and stores it in
  # assigns. The guard in the set_budget handler re-checks assigns.scope.role so
  # that if scope is ever stale/wrong the handler rejects the call without touching
  # the DB. We verify this by mounting the view as the owner (allowed), then
  # sending a valid set_budget event — it should succeed — confirming the guard
  # does not block legitimate admins.
  test "set_budget succeeds when caller is owner", %{conn: conn, org: org} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/admin")

    html = lv |> form("#budget-form", org: %{weekly_budget: "750"}) |> render_submit()

    assert html =~ "Weekly budget updated"
    refreshed_org = Accounts.get_org!(org.id)
    assert Decimal.equal?(refreshed_org.weekly_budget, Decimal.new("750"))
  end

  # N1: confirm the guard path exists and fires for non-admin roles by verifying
  # that a non-admin cannot reach set_budget at all — mount redirects them first,
  # which is the primary guard. The event-layer check is defense-in-depth and
  # activates only if socket.assigns.scope.role is not owner/admin (e.g. future
  # reconnect logic or scope mutation).
  test "a non-admin is blocked before set_budget can run (mount-level primary guard)", %{org: org} do
    member = user_fixture()
    Requestmythos.Repo.insert!(%Accounts.Membership{org_id: org.id, user_id: member.id, role: :member})
    member_conn = log_in_user(build_conn(), member)
    assert {:error, {:live_redirect, _}} = live(member_conn, ~p"/orgs/#{org.slug}/admin")
  end

  test "admin can toggle cache optimization", %{conn: conn, org: org} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/admin")
    lv |> element("button[phx-click='toggle_cache_optimization']") |> render_click()
    assert Requestmythos.Repo.get!(Requestmythos.Accounts.Org, org.id).cache_optimization == true
  end

  test "admin can toggle context compression", %{conn: conn, org: org} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/admin")
    lv |> element("button[phx-click='toggle_context_compression']") |> render_click()
    assert Requestmythos.Repo.get!(Requestmythos.Accounts.Org, org.id).context_compression == true
  end
end
