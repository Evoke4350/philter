defmodule Requestmythos.Requests do
  @moduledoc "Usage requests, voting, and the approval state machine."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Scope
  alias Requestmythos.Requests.UsageRequest
  alias Requestmythos.Requests.Vote

  @spec create_request(Scope.t(), map()) :: {:ok, UsageRequest.t()} | {:error, Ecto.Changeset.t()}
  def create_request(%Scope{org: org, user: user}, attrs) when not is_nil(org) do
    %UsageRequest{}
    |> UsageRequest.create_changeset(Map.merge(attrs, %{org_id: org.id, requester_id: user.id}))
    |> Repo.insert()
  end

  @spec list_requests(Scope.t()) :: [UsageRequest.t()]
  def list_requests(%Scope{org: %{id: org_id}}) do
    Repo.all(from r in UsageRequest, where: r.org_id == ^org_id, order_by: [desc: r.inserted_at])
  end

  def list_requests(%Scope{org: nil}), do: []

  @spec get_request(Scope.t(), integer()) :: UsageRequest.t() | nil
  def get_request(%Scope{org: %{id: org_id}}, id) do
    Repo.one(from r in UsageRequest, where: r.org_id == ^org_id and r.id == ^id)
  end

  @spec cast_vote(Scope.t(), UsageRequest.t(), :up | :down, String.t() | nil) ::
          {:ok, Vote.t()} | {:error, Ecto.Changeset.t()}
  def cast_vote(%Scope{user: user}, %UsageRequest{id: req_id}, value, comment \\ nil) do
    attrs = %{request_id: req_id, user_id: user.id, value: value, comment: comment}

    %Vote{}
    |> Vote.changeset(attrs)
    |> Repo.insert(
      on_conflict: [set: [value: value, comment: comment, updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]],
      conflict_target: [:request_id, :user_id]
    )
  end

  @spec vote_tally(Scope.t(), UsageRequest.t()) :: %{up: non_neg_integer(), down: non_neg_integer()}
  def vote_tally(%Scope{}, %UsageRequest{id: req_id}) do
    rows =
      Repo.all(from v in Vote, where: v.request_id == ^req_id, group_by: v.value, select: {v.value, count(v.id)})
      |> Map.new()

    %{up: Map.get(rows, :up, 0), down: Map.get(rows, :down, 0)}
  end
end
