defmodule Requestmythos.Budget do
  @moduledoc """
  Weekly pools, allocations, and the append-only ledger.

  Trust boundary: `settle/1`, `refund/3`, and `reconcile/1` TRUST the caller to pass an
  org-scoped allocation. The Phase-4 proxy layer must resolve the allocation from the
  authenticated token — never from raw client-supplied input. `expire_allocations/1` is a
  global cron sweep and must never be exposed as a tenant-facing API endpoint.
  """
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Org
  alias Requestmythos.Budget.{WeeklyPool, Allocation, LedgerEntry}
  alias Requestmythos.Catalog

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

  @spec settle(map()) :: {:ok, LedgerEntry.t(), Allocation.t()} | {:error, term()}
  def settle(%{allocation: alloc, model: model, usage: usage, upstream_request_id: upstream_id}) do
    cost = Catalog.cost_usd(model, usage)

    Repo.transaction(fn ->
      # I1: handle changeset errors gracefully instead of hard-matching
      changeset =
        %LedgerEntry{}
        |> LedgerEntry.changeset(%{
          org_id: alloc.org_id,
          allocation_id: alloc.id,
          request_id: alloc.request_id,
          kind: :debit,
          amount: cost,
          input_tokens: usage[:input_tokens] || usage["input_tokens"],
          output_tokens: usage[:output_tokens] || usage["output_tokens"],
          cache_read_tokens: usage[:cache_read_input_tokens] || usage["cache_read_input_tokens"],
          cache_write_tokens: usage[:cache_creation_input_tokens] || usage["cache_creation_input_tokens"],
          upstream_request_id: upstream_id
        })

      entry =
        case Repo.insert(changeset) do
          {:ok, e} -> e
          {:error, cs} -> Repo.rollback(cs)
        end

      alloc2 = bump_spent(alloc, cost)
      {entry, alloc2}
    end)
    |> case do
      {:ok, {entry, alloc2}} -> {:ok, entry, alloc2}
      other -> other
    end
  end

  @spec refund(Allocation.t(), Decimal.t(), String.t()) :: {:ok, LedgerEntry.t(), Allocation.t()} | {:error, term()}
  def refund(%Allocation{} = alloc, amount, reason) do
    Repo.transaction(fn ->
      # I1: handle changeset errors gracefully instead of hard-matching
      changeset =
        %LedgerEntry{}
        |> LedgerEntry.changeset(%{org_id: alloc.org_id, allocation_id: alloc.id, kind: :credit, amount: amount, reason: reason})

      entry =
        case Repo.insert(changeset) do
          {:ok, e} -> e
          {:error, cs} -> Repo.rollback(cs)
        end

      alloc2 = bump_spent(alloc, Decimal.negate(amount))
      {entry, alloc2}
    end)
    |> case do
      {:ok, {entry, alloc2}} -> {:ok, entry, alloc2}
      other -> other
    end
  end

  @spec ledger_balance(Allocation.t()) :: Decimal.t()
  def ledger_balance(%Allocation{id: id}) do
    debits = sum_entries(id, :debit)
    credits = sum_entries(id, :credit)
    Decimal.sub(debits, credits)
  end

  @spec reconcile(Allocation.t()) :: :ok | {:error, {:mismatch, Decimal.t(), Decimal.t()}}
  def reconcile(%Allocation{} = alloc) do
    fresh = Repo.get!(Allocation, alloc.id)
    net = ledger_balance(fresh)
    if Decimal.equal?(net, fresh.spent_amount), do: :ok, else: {:error, {:mismatch, net, fresh.spent_amount}}
  end

  # Atomic spent update: lock the allocation row FOR UPDATE, compute new spent in Elixir
  # with Decimal.add (exact arithmetic), then set the new value and update status.
  # C3: if the locked allocation is :expired or :revoked, preserve its status (do not resurrect it).
  # Always reads granted_amount from the locked row (not the passed struct) for correctness.
  defp bump_spent(%Allocation{id: id}, delta) do
    Repo.transaction(fn ->
      alloc = Repo.one!(from a in Allocation, where: a.id == ^id, lock: "FOR UPDATE")
      new_spent = Decimal.add(alloc.spent_amount, delta)

      status =
        if alloc.status in [:expired, :revoked] do
          # preserve terminal status — do not resurrect dead allocations
          alloc.status
        else
          if Decimal.compare(new_spent, alloc.granted_amount) in [:gt, :eq], do: :exhausted, else: :active
        end

      {1, _} =
        Repo.update_all(
          from(a in Allocation, where: a.id == ^id),
          set: [spent_amount: new_spent, status: status]
        )

      Repo.get!(Allocation, id)
    end)
    |> case do
      {:ok, alloc} -> alloc
      {:error, reason} -> raise "bump_spent failed: #{inspect(reason)}"
    end
  end

  @spec list_user_allocations(Requestmythos.Accounts.Scope.t()) :: [Allocation.t()]
  def list_user_allocations(%Requestmythos.Accounts.Scope{org: %{id: org_id}, user: %{id: user_id}}) do
    Repo.all(
      from a in Allocation,
        where: a.org_id == ^org_id and a.user_id == ^user_id,
        order_by: [desc: a.inserted_at],
        preload: [:model]
    )
  end

  @spec list_ledger_entries(Requestmythos.Accounts.Scope.t()) :: [LedgerEntry.t()]
  def list_ledger_entries(%Requestmythos.Accounts.Scope{org: %{id: org_id}}) do
    Repo.all(
      from e in LedgerEntry,
        where: e.org_id == ^org_id,
        order_by: [desc: e.inserted_at],
        limit: 200
    )
  end

  @spec list_user_ledger_entries(Requestmythos.Accounts.Scope.t()) :: [LedgerEntry.t()]
  def list_user_ledger_entries(%Requestmythos.Accounts.Scope{org: %{id: org_id}, user: %{id: user_id}}) do
    Repo.all(
      from e in LedgerEntry,
        join: a in Allocation,
        on: e.allocation_id == a.id,
        where: a.org_id == ^org_id and a.user_id == ^user_id,
        order_by: [desc: e.inserted_at],
        limit: 200
    )
  end

  @spec expire_allocations(DateTime.t()) :: non_neg_integer()
  def expire_allocations(%DateTime{} = now) do
    {count, _} =
      Repo.update_all(
        from(a in Allocation, where: a.status == ^:active and a.expires_at < ^now),
        set: [status: :expired]
      )

    count
  end

  defp sum_entries(alloc_id, kind) do
    Repo.one(
      from e in LedgerEntry,
        where: e.allocation_id == ^alloc_id and e.kind == ^kind,
        select: coalesce(sum(e.amount), 0)
    ) || Decimal.new(0)
  end
end
