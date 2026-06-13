defmodule Requestmythos.Proxy.CCR do
  @moduledoc """
  Canonical Context Retrieval store: holds the originals of blocks the Compressor
  truncated, Cloak-encrypted and TTL'd, scoped per org. The proxy resolves
  `philter_retrieve` tool calls against this store.
  """
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Org
  alias Requestmythos.Proxy.CCR.Blob

  @ttl_seconds 3600

  @spec store_many(Org.t(), [%{id: String.t(), content: binary()}]) :: :ok
  def store_many(%Org{id: org_id}, originals) when is_list(originals) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    exp = DateTime.add(now, @ttl_seconds, :second)

    Enum.each(originals, fn %{id: id, content: content} ->
      %Blob{}
      |> Blob.changeset(%{
        id: id,
        org_id: org_id,
        content: content,
        byte_size: byte_size(content),
        expires_at: exp
      })
      |> Repo.insert!(on_conflict: :nothing, conflict_target: :id)
    end)

    :ok
  end

  @spec fetch(Org.t(), String.t(), DateTime.t() | nil) ::
          {:ok, binary()} | {:error, :not_found | :expired}
  def fetch(%Org{id: org_id}, id, now \\ nil) do
    now = now || DateTime.utc_now()

    case Repo.one(from b in Blob, where: b.id == ^id and b.org_id == ^org_id) do
      nil ->
        {:error, :not_found}

      %Blob{expires_at: exp, content: content} ->
        if DateTime.compare(exp, now) == :lt, do: {:error, :expired}, else: {:ok, content}
    end
  end

  @spec purge_expired(DateTime.t() | nil) :: non_neg_integer()
  def purge_expired(now \\ nil) do
    now = now || DateTime.utc_now()
    {count, _} = Repo.delete_all(from b in Blob, where: b.expires_at < ^now)
    count
  end
end
