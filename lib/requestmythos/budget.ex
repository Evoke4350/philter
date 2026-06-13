defmodule Requestmythos.Budget do
  @moduledoc "Weekly pools, allocations, and the append-only ledger."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Org
  alias Requestmythos.Budget.WeeklyPool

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

  # sum of granted_amount across non-revoked allocations for the week (stub; replaced in Task 4)
  defp reserved_in_week(_org, _ws), do: Decimal.new(0)
end
