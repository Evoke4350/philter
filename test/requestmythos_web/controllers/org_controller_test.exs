defmodule RequestmythosWeb.OrgControllerTest do
  use RequestmythosWeb.ConnCase, async: true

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
end
