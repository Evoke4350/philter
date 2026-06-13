defmodule Requestmythos.Budget do
  @moduledoc "Weekly pools, allocations, and the append-only ledger."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Org
  alias Requestmythos.Budget.{WeeklyPool, Allocation}

  @spec week_start(Date.t()) :: Date.t()
  def week_start(%Date{} = date), do: Date.beginning_of_week(date, :monday)

  @spec current_pool(Org.t(), Date.t()) :: WeeklyPool.t()
  def current_pool(%Org{} = org, %Date{} = today) do
    ws = week_start(today)

    case Repo.get_by(WeeklyPool, org_id: org.id, week_start: ws) do
      nil ->
        %WeeklyPool{}
        |> Ecto.Changeset.change(org_id: org.id, week_start: ws, limit_amount: org.weekly_budget)
        |> Repo.insert!(on_conflict: :nothing, conflict_target: [:org_id, :week_start])
        |> case do
          %WeeklyPool{id: nil} -> Repo.get_by!(WeeklyPool, org_id: org.id, week_start: ws)
          pool -> pool
        end

      pool ->
        pool
    end
  end

  @spec pool_remaining(Org.t(), Date.t()) :: Decimal.t()
  def pool_remaining(%Org{} = org, %Date{} = today) do
    pool = current_pool(org, today)
    reserved = reserved_in_week(org, pool.week_start)
    Decimal.sub(pool.limit_amount, reserved)
  end

  @spec allocate(map()) :: {:ok, Allocation.t()} | {:error, :insufficient_pool | Ecto.Changeset.t()}
  def allocate(%{org: org, user: user, model: model, amount: amount, today: today, request_id: request_id, expires_at: expires_at}) do
    ws = week_start(today)

    Repo.transaction(fn ->
      # ensure pool row exists, then lock it
      _ = current_pool(org, today)
      pool = Repo.one!(from p in WeeklyPool, where: p.org_id == ^org.id and p.week_start == ^ws, lock: "FOR UPDATE")

      reserved = reserved_in_week(org, ws)
      remaining = Decimal.sub(pool.limit_amount, reserved)

      if Decimal.compare(amount, remaining) == :gt do
        Repo.rollback(:insufficient_pool)
      else
        %Allocation{}
        |> Allocation.changeset(%{
          org_id: org.id, user_id: user.id, model_id: model.id, request_id: request_id,
          week_start: ws, granted_amount: amount, spent_amount: Decimal.new(0),
          status: :active, expires_at: expires_at
        })
        |> Repo.insert()
        |> case do
          {:ok, alloc} -> alloc
          {:error, cs} -> Repo.rollback(cs)
        end
      end
    end)
  end

  @spec allocation_remaining(Allocation.t()) :: Decimal.t()
  def allocation_remaining(%Allocation{granted_amount: g, spent_amount: s}), do: Decimal.sub(g, s)

  defp reserved_in_week(%Org{id: org_id}, ws) do
    Repo.one(
      from a in Allocation,
        where: a.org_id == ^org_id and a.week_start == ^ws and a.status != ^:revoked,
        select: coalesce(sum(a.granted_amount), 0)
    ) || Decimal.new(0)
  end
end
