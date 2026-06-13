# Phase 3: Requests + Budget Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development. Checkbox (`- [ ]`) steps. Prefix every mix/elixir command with `mise exec --`. Postgres Docker 127.0.0.1:5433 (postgres/postgres). Never `rm -rf` in-repo; never `git add -A` without a pathspec. End every commit with `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`. Stale-test-DB row counts → `MIX_ENV=test mise exec -- mix ecto.reset`, never weaken a test.

**Goal:** Engineers submit justified usage requests; members vote; an owner/admin approves with a granted $ amount, which mints a budget allocation drawn from the org's shared weekly pool. An append-only ledger records every debit/credit; allocation + pool balances derive from it. This is the accounting core the proxy (Phase 4) settles against.

**Architecture:** Two contexts. `Requestmythos.Requests` owns `usage_requests` + `votes` + the approval state machine. `Requestmythos.Budget` owns `weekly_pools`, `allocations`, and append-only `ledger_entries`, plus the reserve/settle/refund API the proxy will call. Money is `Decimal` USD on Postgres `numeric` columns (granted amounts coarse; ledger/spent at scale 8 to hold sub-cent token costs). Pool reservation is transactional with a row lock so concurrent approvals cannot exceed the weekly limit. `Budget.settle/4` consumes `Catalog.cost_usd/2` from Phase 2 as the single cost-truth source.

**Tech Stack:** Elixir 1.20, Phoenix 1.8, Ecto/Postgres `numeric`, Decimal, `Ecto.Multi`, `SELECT … FOR UPDATE`.

**Reference spec:** `docs/superpowers/specs/2026-06-12-requestmythos-design.md` (Requests, Budget sections).

**Builds on:** Phase 1 (`Accounts`, `Scope{user,org,role}`, `Org`, `Membership`, `User`), Phase 2 (`Catalog.Model`, `Catalog.cost_usd/2`). Every new table carries `org_id`.

---

## Money & scale conventions (read first)

- All monetary columns: Postgres `:numeric`. Coarse $ (pool limit, granted, org weekly budget): `precision: 14, scale: 6`. Ledger `amount` + allocation `spent_amount`: `precision: 16, scale: 8` (holds costs as small as $0.00000001).
- Ecto schema fields: `:decimal`. Always compare with `Decimal.compare/2` / `Decimal.equal?/2`, never `==`.
- "Week" = ISO week start (Monday) as a `:date`, computed by `Budget.week_start(date)`. Pass dates in explicitly (no `Date.utc_today()` deep in business logic — accept an optional `today` arg defaulting at the context boundary) to keep tests deterministic.

---

## Task 1: usage_requests schema + create/list

**Files:**
- Create: `lib/requestmythos/requests/usage_request.ex`, `lib/requestmythos/requests.ex`
- Migration
- Test: `test/requestmythos/requests_test.exs`

- [ ] **Step 1: Write failing test**

`test/requestmythos/requests_test.exs`:

```elixir
defmodule Requestmythos.RequestsTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.{Requests, Accounts, Catalog}
  alias Requestmythos.Accounts.Scope
  import Requestmythos.AccountsFixtures

  setup do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, model} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "Fable 5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    %{org: org, user: user, model: model, scope: Accounts.scope_for(user, org)}
  end

  test "create_request/2 creates a pending request", %{scope: scope, model: model} do
    assert {:ok, req} =
             Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("25"), justification: "Need Fable 5 for the migration audit"})
    assert req.status == :pending
    assert req.requester_id == scope.user.id
    assert req.org_id == scope.org.id
    assert Decimal.equal?(req.requested_amount, Decimal.new("25"))
  end

  test "create_request/2 requires a justification and positive amount", %{scope: scope, model: model} do
    assert {:error, cs} = Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("0"), justification: ""})
    errors = errors_on(cs)
    assert errors[:justification]
    assert errors[:requested_amount]
  end

  test "list_requests/1 is org-scoped", %{scope: scope, model: model} do
    {:ok, _} = Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("25"), justification: "reason enough here"})
    other_owner = user_fixture()
    {:ok, %{org: other_org}} = Accounts.create_org_with_owner(%{name: "Other"}, other_owner)
    other_scope = Accounts.scope_for(other_owner, other_org)
    assert Requests.list_requests(scope) |> length() == 1
    assert Requests.list_requests(other_scope) == []
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/requests_test.exs` → FAIL.

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_usage_requests`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateUsageRequests do
  use Ecto.Migration

  def change do
    create table(:usage_requests) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :requester_id, references(:users, on_delete: :delete_all), null: false
      add :model_id, references(:models, on_delete: :restrict), null: false
      add :requested_amount, :numeric, precision: 14, scale: 6, null: false
      add :justification, :text, null: false
      add :status, :string, null: false, default: "pending"
      add :decided_by_id, references(:users, on_delete: :nilify_all)
      add :granted_amount, :numeric, precision: 14, scale: 6
      add :expires_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create index(:usage_requests, [:org_id])
    create index(:usage_requests, [:org_id, :status])
    create constraint(:usage_requests, :status_valid, check: "status IN ('pending','approved','denied','expired')")
  end
end
```

- [ ] **Step 4: Schema**

`lib/requestmythos/requests/usage_request.ex`:

```elixir
defmodule Requestmythos.Requests.UsageRequest do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.{Org, User}
  alias Requestmythos.Catalog.Model

  @statuses [:pending, :approved, :denied, :expired]
  def statuses, do: @statuses

  schema "usage_requests" do
    field :requested_amount, :decimal
    field :justification, :string
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :granted_amount, :decimal
    field :expires_at, :utc_datetime
    belongs_to :org, Org
    belongs_to :requester, User
    belongs_to :model, Model
    belongs_to :decided_by, User
    timestamps(type: :utc_datetime)
  end

  @doc false
  def create_changeset(req, attrs) do
    req
    |> cast(attrs, [:org_id, :requester_id, :model_id, :requested_amount, :justification])
    |> validate_required([:org_id, :requester_id, :model_id, :requested_amount, :justification])
    |> validate_number(:requested_amount, greater_than: 0)
    |> validate_length(:justification, min: 10, max: 2000)
    |> assoc_constraint(:model)
  end
end
```

- [ ] **Step 5: Context**

`lib/requestmythos/requests.ex`:

```elixir
defmodule Requestmythos.Requests do
  @moduledoc "Usage requests, voting, and the approval state machine."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Scope
  alias Requestmythos.Requests.UsageRequest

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
end
```

- [ ] **Step 6: Migrate + test + commit**

Run: `mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/requests_test.exs` → PASS.
```bash
git add lib/requestmythos/requests.ex lib/requestmythos/requests/ priv/repo/migrations test/requestmythos/requests_test.exs
git commit -m "feat: usage requests context (create/list, org-scoped)"
```

---

## Task 2: votes

**Files:**
- Create: `lib/requestmythos/requests/vote.ex`
- Modify: `lib/requestmythos/requests.ex` (`cast_vote/3`, `vote_tally/2`)
- Migration
- Test: append to `test/requestmythos/requests_test.exs`

- [ ] **Step 1: Write failing test (append a describe)**

```elixir
describe "votes" do
  alias Requestmythos.Requests

  setup %{scope: scope, model: model} do
    {:ok, req} = Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("25"), justification: "Need it for the audit"})
    %{req: req}
  end

  test "cast_vote/3 records and updates an up/down vote (one per user)", %{scope: scope, req: req} do
    assert {:ok, _} = Requests.cast_vote(scope, req, :up)
    # same user re-votes → upsert, not a second row
    assert {:ok, _} = Requests.cast_vote(scope, req, :down)
    assert %{up: 0, down: 1} = Requests.vote_tally(scope, req)
  end

  test "vote_tally/2 sums across members", %{scope: scope, req: req, org: org} do
    {:ok, _} = Requests.cast_vote(scope, req, :up)
    other = Requestmythos.AccountsFixtures.user_fixture()
    {:ok, _} = Requestmythos.Accounts.create_invite(scope, "x@example.com", :member)
    {:ok, _m} = Requestmythos.Accounts.accept_invite_for_test(org, other, :member)  # see note
    other_scope = Requestmythos.Accounts.scope_for(other, org)
    {:ok, _} = Requests.cast_vote(other_scope, req, :up)
    assert %{up: 2, down: 0} = Requests.vote_tally(scope, req)
  end
end
```

NOTE on the second test: there is no `accept_invite_for_test`. Instead, add the second member directly via the existing membership path — simplest is to insert a `Membership` with `Requestmythos.Repo.insert!(%Requestmythos.Accounts.Membership{org_id: org.id, user_id: other.id, role: :member})`. Rewrite the test to do that rather than the invite dance. The behavioral assertion (two members → tally up: 2) is what matters.

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/requests_test.exs` → FAIL.

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_votes`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateVotes do
  use Ecto.Migration

  def change do
    create table(:votes) do
      add :request_id, references(:usage_requests, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :value, :string, null: false
      add :comment, :text
      timestamps(type: :utc_datetime)
    end

    create unique_index(:votes, [:request_id, :user_id])
    create constraint(:votes, :value_valid, check: "value IN ('up','down')")
  end
end
```

- [ ] **Step 4: Vote schema**

`lib/requestmythos/requests/vote.ex`:

```elixir
defmodule Requestmythos.Requests.Vote do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.User
  alias Requestmythos.Requests.UsageRequest

  schema "votes" do
    field :value, Ecto.Enum, values: [:up, :down]
    field :comment, :string
    belongs_to :request, UsageRequest
    belongs_to :user, User
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(vote, attrs) do
    vote
    |> cast(attrs, [:request_id, :user_id, :value, :comment])
    |> validate_required([:request_id, :user_id, :value])
    |> unique_constraint([:request_id, :user_id])
  end
end
```

- [ ] **Step 5: Context functions**

Add to `lib/requestmythos/requests.ex` (alias `Vote`):

```elixir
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
```

- [ ] **Step 6: Migrate + test + commit**

Run: `mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/requests_test.exs` → PASS.
```bash
git add lib/requestmythos/requests.ex lib/requestmythos/requests/vote.ex priv/repo/migrations test/requestmythos/requests_test.exs
git commit -m "feat: per-member up/down voting with tally"
```

---

## Task 3: Budget — weekly pools + org weekly budget

**Files:**
- Create: `lib/requestmythos/budget/weekly_pool.ex`, `lib/requestmythos/budget.ex`
- Migration: add `weekly_budget` to orgs; create `weekly_pools`
- Test: `test/requestmythos/budget_test.exs`

- [ ] **Step 1: Write failing test**

`test/requestmythos/budget_test.exs`:

```elixir
defmodule Requestmythos.BudgetTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.{Budget, Accounts}
  import Requestmythos.AccountsFixtures

  setup do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    %{org: org, user: user}
  end

  test "week_start/1 returns the Monday of the week" do
    assert Budget.week_start(~D[2026-06-13]) == ~D[2026-06-08]  # Sat → Mon
    assert Budget.week_start(~D[2026-06-08]) == ~D[2026-06-08]  # Mon → Mon
  end

  test "current_pool/2 creates a pool seeded from the org weekly_budget, idempotent", %{org: org} do
    pool = Budget.current_pool(org, ~D[2026-06-13])
    assert pool.week_start == ~D[2026-06-08]
    assert Decimal.equal?(pool.limit_amount, Decimal.new("500"))
    pool2 = Budget.current_pool(org, ~D[2026-06-13])
    assert pool2.id == pool.id
  end

  test "pool_remaining/2 starts at the full limit", %{org: org} do
    assert Decimal.equal?(Budget.pool_remaining(org, ~D[2026-06-13]), Decimal.new("500"))
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/budget_test.exs` → FAIL.

- [ ] **Step 3: Migrations**

Run: `mise exec -- mix ecto.gen.migration add_weekly_budget_to_orgs`

```elixir
defmodule Requestmythos.Repo.Migrations.AddWeeklyBudgetToOrgs do
  use Ecto.Migration

  def change do
    alter table(:orgs) do
      add :weekly_budget, :numeric, precision: 14, scale: 6, null: false, default: 0
    end
  end
end
```

Run: `mise exec -- mix ecto.gen.migration create_weekly_pools`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateWeeklyPools do
  use Ecto.Migration

  def change do
    create table(:weekly_pools) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :week_start, :date, null: false
      add :limit_amount, :numeric, precision: 14, scale: 6, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:weekly_pools, [:org_id, :week_start])
  end
end
```

- [ ] **Step 4: Add `weekly_budget` to Org schema + setter**

In `lib/requestmythos/accounts/org.ex` add `field :weekly_budget, :decimal, default: Decimal.new(0)` to the schema. Add a focused changeset:

```elixir
def budget_changeset(org, attrs) do
  org
  |> cast(attrs, [:weekly_budget])
  |> validate_required([:weekly_budget])
  |> validate_number(:weekly_budget, greater_than_or_equal_to: 0)
end
```

In `lib/requestmythos/accounts.ex`:

```elixir
@spec set_weekly_budget(Org.t(), Decimal.t()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
def set_weekly_budget(%Org{} = org, amount) do
  org |> Org.budget_changeset(%{weekly_budget: amount}) |> Repo.update()
end
```

- [ ] **Step 5: WeeklyPool schema + Budget context**

`lib/requestmythos/budget/weekly_pool.ex`:

```elixir
defmodule Requestmythos.Budget.WeeklyPool do
  use Ecto.Schema
  alias Requestmythos.Accounts.Org

  schema "weekly_pools" do
    field :week_start, :date
    field :limit_amount, :decimal
    belongs_to :org, Org
    timestamps(type: :utc_datetime)
  end
end
```

`lib/requestmythos/budget.ex`:

```elixir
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

  # sum of granted_amount across non-revoked allocations for the week (defined in Task 4)
  defp reserved_in_week(_org, _ws), do: Decimal.new(0)
end
```

(The `reserved_in_week/2` stub returns 0 now; Task 4 replaces it with a real query over allocations.)

- [ ] **Step 6: Migrate + test + commit**

Run: `mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/budget_test.exs` → PASS.
```bash
git add lib/requestmythos/budget.ex lib/requestmythos/budget/ lib/requestmythos/accounts.ex lib/requestmythos/accounts/org.ex priv/repo/migrations test/requestmythos/budget_test.exs
git commit -m "feat: weekly pools seeded from org weekly budget"
```

---

## Task 4: allocations + transactional pool draw-down

**Files:**
- Create: `lib/requestmythos/budget/allocation.ex`
- Modify: `lib/requestmythos/budget.ex` (`allocate/1`, real `reserved_in_week/2`, `allocation_remaining/1`)
- Migration
- Test: append to `test/requestmythos/budget_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
describe "allocations" do
  alias Requestmythos.{Budget, Catalog}

  setup %{org: org, user: user} do
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    %{model: model}
  end

  test "allocate/1 reserves from the pool and draws it down", %{org: org, user: user, model: model} do
    today = ~D[2026-06-13]
    assert {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("200"), today: today, request_id: nil, expires_at: ~U[2026-06-15 00:00:00Z]})
    assert Decimal.equal?(alloc.granted_amount, Decimal.new("200"))
    assert Decimal.equal?(alloc.spent_amount, Decimal.new("0"))
    assert alloc.status == :active
    assert Decimal.equal?(Budget.pool_remaining(org, today), Decimal.new("300"))
  end

  test "allocate/1 refuses to exceed the weekly pool", %{org: org, user: user, model: model} do
    today = ~D[2026-06-13]
    {:ok, _} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("400"), today: today, request_id: nil, expires_at: ~U[2026-06-15 00:00:00Z]})
    assert {:error, :insufficient_pool} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("200"), today: today, request_id: nil, expires_at: ~U[2026-06-15 00:00:00Z]})
    assert Decimal.equal?(Budget.pool_remaining(org, today), Decimal.new("100"))
  end

  test "allocation_remaining/1 = granted - spent", %{org: org, user: user, model: model} do
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("50"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-15 00:00:00Z]})
    assert Decimal.equal?(Budget.allocation_remaining(alloc), Decimal.new("50"))
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/budget_test.exs` → FAIL.

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_allocations`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateAllocations do
  use Ecto.Migration

  def change do
    create table(:allocations) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :model_id, references(:models, on_delete: :restrict), null: false
      add :request_id, references(:usage_requests, on_delete: :nilify_all)
      add :week_start, :date, null: false
      add :granted_amount, :numeric, precision: 14, scale: 6, null: false
      add :spent_amount, :numeric, precision: 16, scale: 8, null: false, default: 0
      add :status, :string, null: false, default: "active"
      add :expires_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime)
    end

    create index(:allocations, [:org_id, :week_start])
    create index(:allocations, [:user_id])
    create constraint(:allocations, :status_valid, check: "status IN ('active','exhausted','expired','revoked')")
  end
end
```

- [ ] **Step 4: Allocation schema**

`lib/requestmythos/budget/allocation.ex`:

```elixir
defmodule Requestmythos.Budget.Allocation do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.{Org, User}
  alias Requestmythos.Catalog.Model
  alias Requestmythos.Requests.UsageRequest

  @statuses [:active, :exhausted, :expired, :revoked]
  def statuses, do: @statuses

  schema "allocations" do
    field :week_start, :date
    field :granted_amount, :decimal
    field :spent_amount, :decimal, default: Decimal.new(0)
    field :status, Ecto.Enum, values: @statuses, default: :active
    field :expires_at, :utc_datetime
    belongs_to :org, Org
    belongs_to :user, User
    belongs_to :model, Model
    belongs_to :request, UsageRequest
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(alloc, attrs) do
    alloc
    |> cast(attrs, [:org_id, :user_id, :model_id, :request_id, :week_start, :granted_amount, :spent_amount, :status, :expires_at])
    |> validate_required([:org_id, :user_id, :model_id, :week_start, :granted_amount, :expires_at])
    |> validate_number(:granted_amount, greater_than: 0)
  end
end
```

- [ ] **Step 5: `allocate/1` (transactional, pool-locked) + helpers**

In `lib/requestmythos/budget.ex` add aliases for `Allocation` and replace the `reserved_in_week/2` stub:

```elixir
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
      where: a.org_id == ^org_id and a.week_start == ^ws and a.status != "revoked",
      select: coalesce(sum(a.granted_amount), 0)
  ) || Decimal.new(0)
end
```

(Note: `reserved_in_week/2` now takes an `%Org{}` and a week_start — update the earlier `pool_remaining/2` call accordingly; it already passes `org` and `pool.week_start`.)

- [ ] **Step 6: Migrate + test + commit**

Run: `mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/budget_test.exs` → PASS.
```bash
git add lib/requestmythos/budget.ex lib/requestmythos/budget/allocation.ex priv/repo/migrations test/requestmythos/budget_test.exs
git commit -m "feat: allocations with transactional weekly-pool draw-down"
```

---

## Task 5: append-only ledger — settle/refund

**Files:**
- Create: `lib/requestmythos/budget/ledger_entry.ex`
- Modify: `lib/requestmythos/budget.ex` (`settle/1`, `refund/3`, `ledger_balance/1`, `reconcile/1`)
- Migration
- Test: append to `test/requestmythos/budget_test.exs`

`settle/1` is what the proxy calls after a request completes: it appends a `debit` for the real cost and atomically bumps `spent_amount`, marking the allocation `exhausted` when spent ≥ granted.

- [ ] **Step 1: Write failing test**

```elixir
describe "ledger" do
  alias Requestmythos.{Budget, Catalog}

  setup %{org: org, user: user} do
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-20 00:00:00Z]})
    %{model: model, alloc: alloc}
  end

  test "settle/1 appends a debit, bumps spent, derives balance", %{alloc: alloc, model: model} do
    usage = %{input_tokens: 1_000_000, output_tokens: 1_000_000}  # $10 + $50 = $60
    assert {:ok, entry, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: usage, upstream_request_id: "req_abc"})
    assert entry.kind == :debit
    assert Decimal.equal?(entry.amount, Decimal.new("60"))
    assert Decimal.equal?(alloc2.spent_amount, Decimal.new("60"))
    assert Decimal.equal?(Budget.allocation_remaining(alloc2), Decimal.new("40"))
    assert Decimal.equal?(Budget.ledger_balance(alloc2), Decimal.new("60"))  # net debits
    assert alloc2.status == :active
  end

  test "settle/1 marks the allocation exhausted when spent >= granted", %{alloc: alloc, model: model} do
    usage = %{input_tokens: 2_000_000, output_tokens: 2_000_000}  # $20 + $100 = $120 > $100
    {:ok, _entry, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: usage, upstream_request_id: "req_big"})
    assert alloc2.status == :exhausted
  end

  test "refund/3 appends a credit and reduces spent", %{alloc: alloc, model: model} do
    {:ok, _e, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: %{input_tokens: 1_000_000, output_tokens: 0}, upstream_request_id: "r1"})  # $10
    {:ok, _c, alloc3} = Budget.refund(alloc2, Decimal.new("4"), "overcharge correction")
    assert Decimal.equal?(alloc3.spent_amount, Decimal.new("6"))
    assert Decimal.equal?(Budget.ledger_balance(alloc3), Decimal.new("6"))
  end

  test "reconcile/1 confirms spent == net ledger", %{alloc: alloc, model: model} do
    {:ok, _e, alloc2} = Budget.settle(%{allocation: alloc, model: model, usage: %{input_tokens: 500_000, output_tokens: 0}, upstream_request_id: "r1"})  # $5
    assert Budget.reconcile(alloc2) == :ok
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/budget_test.exs` → FAIL.

- [ ] **Step 3: Migration (append-only — no updated_at)**

Run: `mise exec -- mix ecto.gen.migration create_ledger_entries`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateLedgerEntries do
  use Ecto.Migration

  def change do
    create table(:ledger_entries) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :allocation_id, references(:allocations, on_delete: :delete_all)
      add :request_id, references(:usage_requests, on_delete: :nilify_all)
      add :kind, :string, null: false
      add :amount, :numeric, precision: 16, scale: 8, null: false
      add :reason, :string
      add :input_tokens, :integer
      add :output_tokens, :integer
      add :cache_read_tokens, :integer
      add :cache_write_tokens, :integer
      add :upstream_request_id, :string
      add :inserted_at, :utc_datetime, null: false, default: fragment("now()")
    end

    create index(:ledger_entries, [:org_id])
    create index(:ledger_entries, [:allocation_id])
    create constraint(:ledger_entries, :kind_valid, check: "kind IN ('debit','credit')")
    create constraint(:ledger_entries, :amount_nonneg, check: "amount >= 0")
  end
end
```

- [ ] **Step 4: LedgerEntry schema (insert-only timestamp)**

`lib/requestmythos/budget/ledger_entry.ex`:

```elixir
defmodule Requestmythos.Budget.LedgerEntry do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.Org
  alias Requestmythos.Budget.Allocation

  schema "ledger_entries" do
    field :kind, Ecto.Enum, values: [:debit, :credit]
    field :amount, :decimal
    field :reason, :string
    field :input_tokens, :integer
    field :output_tokens, :integer
    field :cache_read_tokens, :integer
    field :cache_write_tokens, :integer
    field :upstream_request_id, :string
    field :inserted_at, :utc_datetime, read_after_writes: true
    belongs_to :org, Org
    belongs_to :allocation, Allocation
    belongs_to :request, Requestmythos.Requests.UsageRequest
  end

  @doc false
  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [:org_id, :allocation_id, :request_id, :kind, :amount, :reason, :input_tokens, :output_tokens, :cache_read_tokens, :cache_write_tokens, :upstream_request_id])
    |> validate_required([:org_id, :kind, :amount])
    |> validate_number(:amount, greater_than_or_equal_to: 0)
  end
end
```

- [ ] **Step 5: `settle/1`, `refund/3`, `ledger_balance/1`, `reconcile/1`**

Add to `lib/requestmythos/budget.ex` (alias `LedgerEntry`, and `alias Requestmythos.Catalog`):

```elixir
@spec settle(map()) :: {:ok, LedgerEntry.t(), Allocation.t()} | {:error, term()}
def settle(%{allocation: alloc, model: model, usage: usage, upstream_request_id: upstream_id}) do
  cost = Catalog.cost_usd(model, usage)

  Repo.transaction(fn ->
    {:ok, entry} =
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
      |> Repo.insert()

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
    {:ok, entry} =
      %LedgerEntry{}
      |> LedgerEntry.changeset(%{org_id: alloc.org_id, allocation_id: alloc.id, kind: :credit, amount: amount, reason: reason})
      |> Repo.insert()

    alloc2 = bump_spent(alloc, Decimal.negate(amount))
    {entry, alloc2}
  end)
  |> case do
    {:ok, {entry, alloc2}} -> {:ok, entry, alloc2}
    other -> other
  end
end

# Atomic spent update via SQL; recompute status from the new spent value.
defp bump_spent(%Allocation{id: id, granted_amount: granted}, delta) do
  {1, [new_spent]} =
    Repo.update_all(
      from(a in Allocation, where: a.id == ^id, select: a.spent_amount),
      inc: [spent_amount: delta]
    )

  status = if Decimal.compare(new_spent, granted) in [:gt, :eq], do: "exhausted", else: "active"
  {1, _} = Repo.update_all(from(a in Allocation, where: a.id == ^id), set: [status: status])
  Repo.get!(Allocation, id)
end

@spec ledger_balance(Allocation.t()) :: Decimal.t()
def ledger_balance(%Allocation{id: id}) do
  debits = sum_entries(id, :debit)
  credits = sum_entries(id, :credit)
  Decimal.sub(debits, credits)
end

defp sum_entries(alloc_id, kind) do
  k = Atom.to_string(kind)
  Repo.one(from e in LedgerEntry, where: e.allocation_id == ^alloc_id and e.kind == ^k, select: coalesce(sum(e.amount), 0)) || Decimal.new(0)
end

@spec reconcile(Allocation.t()) :: :ok | {:error, {:mismatch, Decimal.t(), Decimal.t()}}
def reconcile(%Allocation{} = alloc) do
  fresh = Repo.get!(Allocation, alloc.id)
  net = ledger_balance(fresh)
  if Decimal.equal?(net, fresh.spent_amount), do: :ok, else: {:error, {:mismatch, net, fresh.spent_amount}}
end
```

NOTE on `inc:` with Decimal: Ecto's `update_all(inc:)` emits SQL `spent_amount = spent_amount + $1`; Postgres numeric addition is exact. If Ecto rejects a Decimal in `inc:`, fall back to a `fragment`-based `set:` that reads-and-adds inside the same locked transaction (lock the allocation row `FOR UPDATE`, compute in Elixir with Decimal, `set:` the new value). Either way the update must be atomic within the transaction.

- [ ] **Step 6: Migrate + test + commit**

Run: `mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/budget_test.exs` → PASS.
```bash
git add lib/requestmythos/budget.ex lib/requestmythos/budget/ledger_entry.ex priv/repo/migrations test/requestmythos/budget_test.exs
git commit -m "feat: append-only ledger with settle/refund/reconcile"
```

---

## Task 6: approval state machine (Requests × Budget)

**Files:**
- Modify: `lib/requestmythos/requests.ex` (`approve_request/4`, `deny_request/3`)
- Test: append to `test/requestmythos/requests_test.exs`

Approval is the integration point: only owner/admin may approve; approving mints an allocation from the pool; if the pool can't cover it, the whole thing fails and the request stays pending.

- [ ] **Step 1: Write failing test**

```elixir
describe "approval" do
  alias Requestmythos.{Requests, Budget, Accounts, Catalog}
  import Requestmythos.AccountsFixtures

  setup do
    owner = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, owner)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    member = user_fixture()
    Repo.insert!(%Accounts.Membership{org_id: org.id, user_id: member.id, role: :member})
    owner_scope = Accounts.scope_for(owner, org)
    member_scope = Accounts.scope_for(member, org)
    {:ok, req} = Requests.create_request(member_scope, %{model_id: model.id, requested_amount: Decimal.new("200"), justification: "need it for audit work"})
    %{org: org, owner_scope: owner_scope, member_scope: member_scope, req: req, today: ~D[2026-06-13]}
  end

  test "approve_request mints an allocation and draws the pool", %{owner_scope: s, req: req, org: org, today: today} do
    assert {:ok, %{request: req2, allocation: alloc}} =
             Requests.approve_request(s, req, %{granted_amount: Decimal.new("150"), expires_at: ~U[2026-06-20 00:00:00Z], today: today})
    assert req2.status == :approved
    assert Decimal.equal?(req2.granted_amount, Decimal.new("150"))
    assert req2.decided_by_id == s.user.id
    assert Decimal.equal?(alloc.granted_amount, Decimal.new("150"))
    assert Decimal.equal?(Budget.pool_remaining(org, today), Decimal.new("350"))
  end

  test "a member cannot approve", %{member_scope: s, req: req, today: today} do
    assert {:error, :unauthorized} = Requests.approve_request(s, req, %{granted_amount: Decimal.new("150"), expires_at: ~U[2026-06-20 00:00:00Z], today: today})
  end

  test "approval over the pool fails and leaves the request pending", %{owner_scope: s, req: req, today: today} do
    assert {:error, :insufficient_pool} = Requests.approve_request(s, req, %{granted_amount: Decimal.new("600"), expires_at: ~U[2026-06-20 00:00:00Z], today: today})
    assert Requests.get_request(s, req.id).status == :pending
  end

  test "deny_request marks it denied", %{owner_scope: s, req: req} do
    assert {:ok, req2} = Requests.deny_request(s, req, "out of scope this week")
    assert req2.status == :denied
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/requests_test.exs` → FAIL.

- [ ] **Step 3: Implement approval**

Add to `lib/requestmythos/requests.ex` (alias `Requestmythos.Budget`, `Requestmythos.Catalog`, and import `Ecto.Changeset` if needed):

```elixir
@spec approve_request(Scope.t(), UsageRequest.t(), map()) ::
        {:ok, %{request: UsageRequest.t(), allocation: Requestmythos.Budget.Allocation.t()}}
        | {:error, :unauthorized | :insufficient_pool | Ecto.Changeset.t()}
def approve_request(%Scope{role: role} = scope, %UsageRequest{} = req, %{granted_amount: amount, expires_at: expires_at, today: today}) do
  if role in [:owner, :admin] do
    Repo.transaction(fn ->
      model = Catalog.get_model_by_slug_or_id(req.model_id)

      case Budget.allocate(%{org: scope.org, user_struct_for(req), model: model, amount: amount, today: today, request_id: req.id, expires_at: expires_at}) do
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

@spec deny_request(Scope.t(), UsageRequest.t(), String.t() | nil) :: {:ok, UsageRequest.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
def deny_request(%Scope{role: role, user: user}, %UsageRequest{} = req, _reason) when role in [:owner, :admin] do
  req |> Ecto.Changeset.change(status: :denied, decided_by_id: user.id) |> Repo.update()
end

def deny_request(%Scope{}, _req, _reason), do: {:error, :unauthorized}
```

IMPLEMENTATION NOTES for the executor (resolve these cleanly — the pseudocode above is illustrative):
- `Catalog.get_model_by_slug_or_id/1` does not exist. The request stores `model_id`. Add `Catalog.get_model!/1` (`Repo.get!(Model, id)`) and use it. Do NOT invent a slug lookup.
- `user_struct_for(req)` is illustrative — `Budget.allocate/1` needs a `%User{}` for `user_id`. The allocation's user is the **requester**. Load it: `requester = Requestmythos.Accounts.get_user!(req.requester_id)` (that function exists from gen.auth) and pass `user: requester`. Fix the map syntax accordingly (the pseudocode's `user_struct_for(req)` mid-map is not valid — write a proper map).
- Ensure the whole approval is atomic: allocation + request update in one `Repo.transaction`; on `:insufficient_pool` the request stays pending (rollback covers it).

- [ ] **Step 4: Test + commit**

Run: `mise exec -- mix test test/requestmythos/requests_test.exs` → PASS.
```bash
git add lib/requestmythos/requests.ex lib/requestmythos/catalog.ex test/requestmythos/requests_test.exs
git commit -m "feat: request approval mints pool-backed allocation; deny path"
```

---

## Task 7: weekly reset + expiry semantics

**Files:**
- Modify: `lib/requestmythos/budget.ex` (`expire_allocations/1`)
- Test: append to `test/requestmythos/budget_test.exs`

Weekly reset is implicit: pools are keyed by `week_start`, so a new week starts with a fresh pool at the org's `weekly_budget` and `reserved_in_week` only counts that week's allocations. This task adds explicit expiry of allocations past `expires_at`.

- [ ] **Step 1: Write failing test**

```elixir
describe "expiry + weekly reset" do
  alias Requestmythos.{Budget, Catalog}

  setup %{org: org, user: user} do
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    %{model: model}
  end

  test "new week gets a fresh pool independent of last week's allocations", %{org: org, user: user, model: model} do
    {:ok, _} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("400"), today: ~D[2026-06-08], request_id: nil, expires_at: ~U[2026-06-12 00:00:00Z]})
    # last week nearly drained
    assert Decimal.equal?(Budget.pool_remaining(org, ~D[2026-06-08]), Decimal.new("100"))
    # next week is full again
    assert Decimal.equal?(Budget.pool_remaining(org, ~D[2026-06-15]), Decimal.new("500"))
  end

  test "expire_allocations/1 marks past-due active allocations expired", %{org: org, user: user, model: model} do
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("50"), today: ~D[2026-06-08], request_id: nil, expires_at: ~U[2026-06-10 00:00:00Z]})
    count = Budget.expire_allocations(~U[2026-06-11 00:00:00Z])
    assert count >= 1
    assert Requestmythos.Repo.get!(Budget.Allocation, alloc.id).status == :expired
  end
end
```

- [ ] **Step 2: Run, verify fail** — `mise exec -- mix test test/requestmythos/budget_test.exs` → FAIL.

- [ ] **Step 3: Implement**

```elixir
@spec expire_allocations(DateTime.t()) :: non_neg_integer()
def expire_allocations(%DateTime{} = now) do
  {count, _} =
    Repo.update_all(
      from(a in Allocation, where: a.status == "active" and a.expires_at < ^now),
      set: [status: "expired"]
    )

  count
end
```

- [ ] **Step 4: Test + full suite + strict compile + commit**

Run:
```bash
mise exec -- mix test test/requestmythos/budget_test.exs
mise exec -- mix test
mise exec -- mix compile --warnings-as-errors
```
All green, zero warnings.
```bash
git add lib/requestmythos/budget.ex test/requestmythos/budget_test.exs
git commit -m "feat: allocation expiry; weekly pool reset is key-based"
```

---

## Self-review checklist (before declaring Phase 3 done)

- [ ] `mise exec -- mix test` green; `mise exec -- mix compile --warnings-as-errors` clean.
- [ ] Pool cannot be over-drawn: the `allocate/1` transaction locks the pool row `FOR UPDATE` and rejects with `:insufficient_pool`. (A concurrency test is a bonus; the lock is the guarantee.)
- [ ] Money is Decimal/numeric throughout; ledger + spent at scale 8; no float.
- [ ] Ledger is append-only (no update/delete of entries; corrections are credits). `reconcile/1` proves spent == net ledger.
- [ ] `settle/1` bills on `Catalog.cost_usd/2` (single cost truth) and marks `exhausted` at the threshold.
- [ ] Everything org-scoped; approval gated to owner/admin; requests stay pending on failed approval.
- [ ] Weekly reset works by `week_start` keying (new week = fresh pool).

## Notes for the executor

- `Budget.settle/1` and `allocation_remaining/1` are the functions the Phase 4 proxy will call per request — keep their signatures stable.
- If `Repo.update_all(inc: [spent_amount: decimal])` is rejected by Ecto/Postgres for the Decimal type, switch `bump_spent/2` to: lock the allocation row `FOR UPDATE`, read `spent_amount`, compute the new value with `Decimal.add/2`, and `set:` it — all inside the existing transaction. Add a test asserting two sequential settles accumulate correctly.
- Keep `today`/`now` as explicit args (already threaded through) so tests stay deterministic; the web/proxy layer passes `Date.utc_today()` / `DateTime.utc_now()` at the boundary.
