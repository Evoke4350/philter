defmodule Requestmythos.Vault.Store do
  @moduledoc """
  Stores and retrieves each org's Anthropic master key, encrypted at rest.
  `fetch_decrypted/1` is the ONLY path that returns plaintext — call it only
  where the key is needed to authenticate an upstream request (the proxy).
  """
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Org
  alias Requestmythos.Vault.OrgCredential

  @spec put_key(Org.t(), String.t()) :: {:ok, OrgCredential.t()} | {:error, Ecto.Changeset.t()}
  def put_key(%Org{id: org_id}, raw_key) when is_binary(raw_key) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    attrs = %{
      org_id: org_id,
      anthropic_key: raw_key,
      key_hint: String.slice(raw_key, -4, 4),
      rotated_at: now
    }

    case Repo.get_by(OrgCredential, org_id: org_id) do
      nil -> %OrgCredential{}
      existing -> existing
    end
    |> OrgCredential.changeset(attrs)
    |> Repo.insert_or_update(log: false)
  end

  @spec fetch_decrypted(Org.t()) :: {:ok, String.t()} | {:error, :no_key}
  def fetch_decrypted(%Org{id: org_id}) do
    case Repo.one(from(c in OrgCredential, where: c.org_id == ^org_id, select: c.anthropic_key),
           log: false
         ) do
      nil -> {:error, :no_key}
      key -> {:ok, key}
    end
  end

  @spec key_hint(Org.t()) :: String.t() | nil
  def key_hint(%Org{id: org_id}) do
    Repo.one(from(c in OrgCredential, where: c.org_id == ^org_id, select: c.key_hint),
      log: false
    )
  end
end
