defmodule RequestmythosWeb.OrgControllerTest do
  use RequestmythosWeb.ConnCase, async: true

  import Requestmythos.AccountsFixtures

  setup :register_and_log_in_user

  test "POST /orgs creates an org and makes the user owner", %{conn: conn, user: user} do
    conn = post(conn, ~p"/orgs", org: %{name: "Acme"})
    assert redirected_to(conn) =~ "/"
    assert Requestmythos.Accounts.member_role_by_slug("acme", user) == :owner
  end

  test "GET /orgs/:slug shows the org name", %{conn: conn, user: user} do
    {:ok, %{org: org}} = Requestmythos.Accounts.create_org_with_owner(%{name: "Show Me"}, user)
    conn = get(conn, ~p"/orgs/#{org.slug}")
    assert html_response(conn, 200) =~ "Show Me"
  end

  test "GET /orgs/:slug returns 404 for a non-member", %{conn: conn} do
    other_user = user_fixture()
    {:ok, %{org: other_org}} =
      Requestmythos.Accounts.create_org_with_owner(%{name: "Other Org"}, other_user)

    assert_error_sent 404, fn ->
      get(conn, ~p"/orgs/#{other_org.slug}")
    end
  end
end
