defmodule Requestmythos.Requests do
  @moduledoc "Usage requests, voting, and the approval state machine."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Scope
  alias Requestmythos.Accounts
  alias Requestmythos.Requests.UsageRequest
  alias Requestmythos.Requests.Vote
  alias Requestmythos.Budget
  alias Requestmythos.Catalog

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

  @spec approve_request(Scope.t(), UsageRequest.t(), map()) ::
          {:ok, %{request: UsageRequest.t(), allocation: Requestmythos.Budget.Allocation.t()}}
          | {:error, :unauthorized | :insufficient_pool | Ecto.Changeset.t()}
  def approve_request(%Scope{role: role} = scope, %UsageRequest{} = req, %{granted_amount: amount, expires_at: expires_at, today: today}) do
    if role in [:owner, :admin] do
      Repo.transaction(fn ->
        model = Catalog.get_model!(req.model_id)
        requester = Accounts.get_user!(req.requester_id)

        case Budget.allocate(%{org: scope.org, user: requester, model: model, amount: amount, today: today, request_id: req.id, expires_at: expires_at}) do
          {:ok, alloc} ->
            {:ok, req2} =
              req
              |> Ecto.Changeset.change(status: :approved, granted_amount: amount, decided_by_id: scope.user.id, expires_at: expires_at)
              |> Repo.update()

            %{request: req2, allocation: alloc}

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)
    else
      {:error, :unauthorized}
    end
  end

  @spec deny_request(Scope.t(), UsageRequest.t(), String.t() | nil) ::
          {:ok, UsageRequest.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def deny_request(%Scope{role: role, user: user}, %UsageRequest{} = req, _reason)
      when role in [:owner, :admin] do
    req
    |> Ecto.Changeset.change(status: :denied, decided_by_id: user.id)
    |> Repo.update()
  end

  def deny_request(%Scope{}, _req, _reason), do: {:error, :unauthorized}
end
