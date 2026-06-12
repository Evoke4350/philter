defmodule Requestmythos.TenantIsolationTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.Accounts
  alias Requestmythos.Accounts.Scope
  import Requestmythos.AccountsFixtures

  test "list_memberships/1 only returns the scope's org members" do
    owner_a = user_fixture()
    owner_b = user_fixture()
    {:ok, %{org: org_a}} = Accounts.create_org_with_owner(%{name: "Org A"}, owner_a)
    {:ok, %{org: org_b}} = Accounts.create_org_with_owner(%{name: "Org B"}, owner_b)

    scope_a = Accounts.scope_for(owner_a, org_a)
    scope_b = Accounts.scope_for(owner_b, org_b)

    ids_a = Accounts.list_memberships(scope_a) |> Enum.map(& &1.user_id)
    ids_b = Accounts.list_memberships(scope_b) |> Enum.map(& &1.user_id)

    assert ids_a == [owner_a.id]
    assert ids_b == [owner_b.id]
    refute owner_b.id in ids_a
    refute owner_a.id in ids_b
  end

  test "list_memberships/1 with a scope with nil org returns []" do
    user = user_fixture()
    scope = %Scope{user: user, org: nil, role: nil}
    assert Accounts.list_memberships(scope) == []
  end

  # Cross-org show denial is covered by the controller test in
  # RequestmythosWeb.OrgControllerTest ("GET /orgs/:slug returns 404 for a non-member").
end
