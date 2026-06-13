defmodule Requestmythos.RequestsTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.{Requests, Accounts, Catalog}
  alias Requestmythos.Accounts.Scope
  import Requestmythos.AccountsFixtures

  setup do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, model} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "Fable 5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    %{org: org, user: user, model: model, scope: Accounts.scope_for(user, org)}
  end

  test "create_request/2 creates a pending request", %{scope: scope, model: model} do
    assert {:ok, req} =
             Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("25"), justification: "Need Fable 5 for the migration audit"})
    assert req.status == :pending
    assert req.requester_id == scope.user.id
    assert req.org_id == scope.org.id
    assert Decimal.equal?(req.requested_amount, Decimal.new("25"))
  end

  test "create_request/2 requires a justification and positive amount", %{scope: scope, model: model} do
    assert {:error, cs} = Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("0"), justification: ""})
    errors = errors_on(cs)
    assert errors[:justification]
    assert errors[:requested_amount]
  end

  test "list_requests/1 is org-scoped", %{scope: scope, model: model} do
    {:ok, _} = Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("25"), justification: "reason enough here"})
    other_owner = user_fixture()
    {:ok, %{org: other_org}} = Accounts.create_org_with_owner(%{name: "Other"}, other_owner)
    other_scope = Accounts.scope_for(other_owner, other_org)
    assert Requests.list_requests(scope) |> length() == 1
    assert Requests.list_requests(other_scope) == []
  end

  describe "votes" do
    alias Requestmythos.Requests

    setup %{scope: scope, model: model} do
      {:ok, req} = Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("25"), justification: "Need it for the audit"})
      %{req: req}
    end

    test "cast_vote/3 records and updates an up/down vote (one per user)", %{scope: scope, req: req} do
      assert {:ok, _} = Requests.cast_vote(scope, req, :up)
      # same user re-votes → upsert, not a second row
      assert {:ok, _} = Requests.cast_vote(scope, req, :down)
      assert %{up: 0, down: 1} = Requests.vote_tally(scope, req)
    end

    test "vote_tally/2 sums across members", %{scope: scope, req: req, org: org} do
      {:ok, _} = Requests.cast_vote(scope, req, :up)
      other = Requestmythos.AccountsFixtures.user_fixture()
      Requestmythos.Repo.insert!(%Requestmythos.Accounts.Membership{org_id: org.id, user_id: other.id, role: :member})
      other_scope = Requestmythos.Accounts.scope_for(other, org)
      {:ok, _} = Requests.cast_vote(other_scope, req, :up)
      assert %{up: 2, down: 0} = Requests.vote_tally(scope, req)
    end
  end
end
