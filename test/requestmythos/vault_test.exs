defmodule Requestmythos.VaultStoreTest do
  use Requestmythos.DataCase, async: true

  import ExUnit.CaptureLog
  alias Requestmythos.Vault.Store
  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  setup do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    %{org: org}
  end

  # Fix #3: key_hint uses last 4 chars raw (no replace_prefix wart).
  # Use a key whose last 4 chars are unambiguous alphanumeric.
  test "put_key/2 then fetch_decrypted/1 round-trips, stores ciphertext not plaintext", %{org: org} do
    assert {:ok, cred} = Store.put_key(org, "sk-ant-masterABCD")
    # last 4 chars of "sk-ant-masterABCD" are "ABCD"
    assert cred.key_hint == "ABCD"
    # The RAW column (bypassing the Cloak type, which auto-decrypts on schema load)
    # must be ciphertext that does not contain the plaintext bytes.
    %{rows: [[raw_col]]} =
      Requestmythos.Repo.query!("SELECT anthropic_key FROM org_credentials WHERE id = $1", [cred.id])
    assert is_binary(raw_col)
    refute String.contains?(raw_col, "sk-ant-masterABCD")
    assert {:ok, "sk-ant-masterABCD"} = Store.fetch_decrypted(org)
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

  # Regression: guards the spec's "key never logged" guarantee.
  # Ecto logs SQL bind parameters at :debug level. Without `log: false` on the
  # Repo calls that touch the encrypted column, the plaintext key would be
  # visible in debug logs on every save. This test verifies it does NOT appear.
  #
  # To confirm this test catches the regression: temporarily remove `log: false`
  # from Store.put_key/2's Repo.insert_or_update call — this test will fail
  # because the canary value appears in captured log output.
  test "put_key/2 does not leak plaintext key into logger output", %{org: org} do
    canary = "sk-ant-CANARY-LEAK-7777"

    # Force :debug level so Ecto query logging fires if log: false is absent.
    old_level = Logger.level()
    Logger.configure(level: :debug)

    log_output =
      capture_log(fn ->
        assert {:ok, _cred} = Store.put_key(org, canary)
        # Also exercise fetch_decrypted — it reads the encrypted column.
        assert {:ok, ^canary} = Store.fetch_decrypted(org)
        # And key_hint — it reads from the same table.
        assert Store.key_hint(org) != nil
      end)

    Logger.configure(level: old_level)

    refute String.contains?(log_output, canary),
           "Plaintext key leaked into logs. Ensure log: false is set on all Repo calls touching the encrypted column in Vault.Store."
  end
end
