defmodule Requestmythos.ProxyTokens do
  @moduledoc "Issues and authenticates per-allocation proxy tokens (hashed at rest)."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Budget.Allocation
  alias Requestmythos.ProxyTokens.ProxyToken

  @spec issue(Allocation.t()) :: {:ok, {ProxyToken.t(), String.t()}} | {:error, Ecto.Changeset.t()}
  def issue(%Allocation{} = alloc) do
    raw = "rmp_" <> (:crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false))
    attrs = %{
      org_id: alloc.org_id,
      allocation_id: alloc.id,
      token_hash: :crypto.hash(:sha256, raw),
      token_prefix: String.slice(raw, 0, 12)
    }

    case %ProxyToken{} |> ProxyToken.changeset(attrs) |> Repo.insert() do
      {:ok, token} -> {:ok, {token, raw}}
      err -> err
    end
  end

  @spec authenticate(String.t()) :: {:ok, ProxyToken.t()} | {:error, :invalid_token | :revoked}
  def authenticate(raw) when is_binary(raw) do
    hash = :crypto.hash(:sha256, raw)

    case Repo.one(from t in ProxyToken, where: t.token_hash == ^hash) do
      nil -> {:error, :invalid_token}
      %ProxyToken{revoked_at: nil} = token -> {:ok, token}
      %ProxyToken{} -> {:error, :revoked}
    end
  end

  @spec revoke(ProxyToken.t()) :: {:ok, ProxyToken.t()} | {:error, Ecto.Changeset.t()}
  def revoke(%ProxyToken{} = token) do
    token |> ProxyToken.changeset(%{revoked_at: DateTime.utc_now() |> DateTime.truncate(:second)}) |> Repo.update()
  end

  @spec touch(ProxyToken.t()) :: :ok
  def touch(%ProxyToken{id: id}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    Repo.update_all(from(t in ProxyToken, where: t.id == ^id), set: [last_used_at: now])
    :ok
  end
end
