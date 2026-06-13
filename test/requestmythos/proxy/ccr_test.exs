defmodule Requestmythos.Proxy.CCRTest do
  use Requestmythos.DataCase, async: true
  alias Requestmythos.Proxy.CCR
  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  setup do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    {:ok, %{org: other}} = Accounts.create_org_with_owner(%{name: "Other"}, user_fixture())
    %{org: org, other: other}
  end

  test "store_many then fetch round-trips, scoped to org, ciphertext at rest", %{org: org} do
    :ok = CCR.store_many(org, [%{id: "abc123", content: "the full original"}])
    assert {:ok, "the full original"} = CCR.fetch(org, "abc123")
    %{rows: [[raw]]} = Requestmythos.Repo.query!("SELECT content FROM ccr_blobs WHERE id = $1", ["abc123"])
    refute String.contains?(raw, "the full original")
  end

  test "fetch is org-scoped (other org cannot read)", %{org: org, other: other} do
    :ok = CCR.store_many(org, [%{id: "xy", content: "secret tool output"}])
    assert CCR.fetch(other, "xy") == {:error, :not_found}
  end

  test "fetch returns :not_found for unknown id", %{org: org} do
    assert CCR.fetch(org, "nope") == {:error, :not_found}
  end

  test "expired blobs are not returned and purge removes them", %{org: org} do
    :ok = CCR.store_many(org, [%{id: "old", content: "stale"}])
    past = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.add(60, :second)
    assert {:error, :expired} = CCR.fetch(org, "old", past)   # check "now" in the future
    assert CCR.purge_expired(past) >= 1
    assert CCR.fetch(org, "old") == {:error, :not_found}
  end
end
