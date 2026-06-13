defmodule Requestmythos.VaultCipherTest do
  use ExUnit.Case, async: true

  test "encrypt/decrypt round-trips a secret" do
    {:ok, ciphertext} = Requestmythos.Vault.encrypt("sk-ant-secret-123")
    assert is_binary(ciphertext)
    refute ciphertext == "sk-ant-secret-123"
    assert {:ok, "sk-ant-secret-123"} = Requestmythos.Vault.decrypt(ciphertext)
  end
end
