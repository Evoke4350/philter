defmodule RequestmythosWeb.OrgCredentialLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.Accounts

  setup :register_and_log_in_user

  test "owner can set the key; only the hint is shown afterward", %{conn: conn, user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)

    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/credential")
    html =
      lv
      |> form("#credential-form", credential: %{anthropic_key: "sk-ant-master-XYZ9"})
      |> render_submit()

    assert html =~ "XYZ9"
    refute html =~ "sk-ant-master-XYZ9"
    assert {:ok, "sk-ant-master-XYZ9"} = Requestmythos.Vault.Store.fetch_decrypted(org)
  end

  test "non-member cannot access another org's credential page", %{conn: conn} do
    {:ok, %{org: other}} = Accounts.create_org_with_owner(%{name: "Other"}, user_fixture())
    assert {:error, {:live_redirect, _}} = live(conn, ~p"/orgs/#{other.slug}/credential")
  end
end
