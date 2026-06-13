defmodule Requestmythos.ProxyTokensTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.{ProxyTokens, Budget, Accounts, Catalog}
  import Requestmythos.AccountsFixtures

  setup do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, model} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-30 00:00:00Z]})
    %{org: org, alloc: alloc}
  end

  test "issue/1 returns a plaintext token once; stores only the hash + prefix", %{alloc: alloc} do
    assert {:ok, {token, raw}} = ProxyTokens.issue(alloc)
    assert String.starts_with?(raw, "rmp_")
    assert token.token_hash != raw
    assert String.starts_with?(raw, token.token_prefix)
    # raw is absent from the DB row
    %{rows: [[hash_col]]} = Requestmythos.Repo.query!("SELECT token_hash FROM proxy_tokens WHERE id = $1", [token.id])
    refute String.contains?(:erlang.list_to_binary(:erlang.binary_to_list(hash_col)), raw)
  end

  test "authenticate/1 resolves a live token to its allocation; rejects unknown/revoked", %{alloc: alloc} do
    {:ok, {token, raw}} = ProxyTokens.issue(alloc)
    assert {:ok, resolved} = ProxyTokens.authenticate(raw)
    assert resolved.allocation_id == alloc.id
    assert ProxyTokens.authenticate("rmp_nope") == {:error, :invalid_token}
    {:ok, _} = ProxyTokens.revoke(token)
    assert ProxyTokens.authenticate(raw) == {:error, :revoked}
  end
end
