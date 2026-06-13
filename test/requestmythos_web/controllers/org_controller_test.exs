defmodule RequestmythosWeb.OrgControllerTest do
  use RequestmythosWeb.ConnCase, async: true

  import Requestmythos.AccountsFixtures

  setup :register_and_log_in_user

  test "POST /orgs creates an org and makes the user owner", %{conn: conn, user: user} do
    conn = post(conn, ~p"/orgs", org: %{name: "Acme"})
    assert redirected_to(conn) =~ "/"
    assert Requestmythos.Accounts.member_role_by_slug("acme", user) == :owner
  end

  test "GET /orgs/:slug (LiveView) shows the org name for a member", %{conn: conn, user: user} do
    import Phoenix.LiveViewTest
    {:ok, %{org: org}} = Requestmythos.Accounts.create_org_with_owner(%{name: "Show Me"}, user)
    {:ok, _lv, html} = live(conn, ~p"/orgs/#{org.slug}")
    assert html =~ "Show Me"
  end

  test "GET /orgs/:slug (LiveView) redirects non-member", %{conn: conn} do
    import Phoenix.LiveViewTest
    other_user = user_fixture()
    {:ok, %{org: other_org}} =
      Requestmythos.Accounts.create_org_with_owner(%{name: "Other Org"}, other_user)

    assert {:error, {:live_redirect, _}} = live(conn, ~p"/orgs/#{other_org.slug}")
  end
end
