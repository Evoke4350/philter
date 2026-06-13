defmodule Requestmythos.VaultStoreTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.Vault.Store
  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  setup do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    %{org: org}
  end

  test "put_key/2 then fetch_decrypted/1 round-trips, stores ciphertext not plaintext", %{org: org} do
    assert {:ok, cred} = Store.put_key(org, "sk-ant-master-AAA")
    # last4 hint stored
    assert cred.key_hint == "AAA"
    # The RAW column (bypassing the Cloak type, which auto-decrypts on schema load)
    # must be ciphertext that does not contain the plaintext bytes.
    %{rows: [[raw_col]]} =
      Requestmythos.Repo.query!("SELECT anthropic_key FROM org_credentials WHERE id = $1", [cred.id])
    assert is_binary(raw_col)
    refute String.contains?(raw_col, "sk-ant-master-AAA")
    assert {:ok, "sk-ant-master-AAA"} = Store.fetch_decrypted(org)
  end

  test "put_key/2 rotates (replaces) the existing key", %{org: org} do
    {:ok, _} = Store.put_key(org, "sk-ant-OLD1")
    {:ok, _} = Store.put_key(org, "sk-ant-NEW2")
    assert {:ok, "sk-ant-NEW2"} = Store.fetch_decrypted(org)
    assert Requestmythos.Repo.aggregate(Requestmythos.Vault.OrgCredential, :count) == 1
  end

  test "fetch_decrypted/1 returns :no_key when org has none", %{org: org} do
    assert Store.fetch_decrypted(org) == {:error, :no_key}
  end
end
