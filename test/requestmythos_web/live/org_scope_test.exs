defmodule RequestmythosWeb.OrgScopeTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.Accounts

  setup :register_and_log_in_user

  test "member reaches the dashboard with scope assigned", %{conn: conn, user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, _lv, html} = live(conn, ~p"/orgs/#{org.slug}")
    assert html =~ "Acme"
  end

  test "non-member is redirected away from the dashboard", %{conn: conn} do
    {:ok, %{org: other}} = Accounts.create_org_with_owner(%{name: "Other"}, user_fixture())
    assert {:error, {:live_redirect, _}} = live(conn, ~p"/orgs/#{other.slug}")
  end
end
