# Phase 5: Dashboards Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development. Checkbox (`- [ ]`) steps. Prefix every mix/elixir command with `mise exec --`. Postgres Docker 127.0.0.1:5433 (postgres/postgres). Never `rm -rf` in-repo; never `git add -A` without a pathspec. End every commit with `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`. Stale-test-DB → `MIX_ENV=test mise exec -- mix ecto.reset`.

**Goal:** The web UI tying the backend together: an engineer submits usage requests, copies a proxy token + setup snippet for an approved allocation, and watches remaining budget; any member votes on pending requests; an owner/admin approves/denies (setting $), sets the weekly budget, and sees org usage.

**Architecture:** LiveViews under `/orgs/:slug/...`, all gated by a shared `OrgScope` on_mount that resolves the current org from the slug and the member role, putting a `%Scope{user, org, role}` on the socket. Each LiveView is thin and calls the existing contexts (`Requests`, `Budget`, `ProxyTokens`, `Catalog`, `Accounts`). No new business logic — this phase is presentation + wiring. Reuse the generated `core_components.ex` (`<.header>`, `<.table>`, `<.input>`, `<.button>`, `<.form>`, flash).

**Tech Stack:** Phoenix 1.8 LiveView, existing contexts.

**Reference spec:** `docs/superpowers/specs/2026-06-12-requestmythos-design.md` (Web UI section).

**Builds on:** all prior phases. Relevant context functions:
- `Accounts.get_member_org_by_slug(user, slug)`, `Accounts.member_role/2`, `Accounts.scope_for/2`, `Accounts.set_weekly_budget/2`, `Accounts.list_memberships/1`.
- `Catalog.list_active_models/0`, `Catalog.get_model!/1`.
- `Requests.create_request/2`, `Requests.list_requests/1`, `Requests.get_request/2`, `Requests.cast_vote/4`, `Requests.vote_tally/2`, `Requests.approve_request/3`, `Requests.deny_request/3`.
- `Budget.pool_remaining/2`, `Budget.current_pool/2`, `Budget.allocation_remaining/1`, plus you will ADD small read helpers below.
- `ProxyTokens.issue/1`.

---

## Task 1: OrgScope on_mount + authenticated org LiveView shell

**Files:**
- Create: `lib/requestmythos_web/live/org_scope.ex` (on_mount hook)
- Modify: `lib/requestmythos_web/router.ex` (a `live_session :org` with `on_mount`)
- Test: `test/requestmythos_web/live/org_scope_test.exs`

- [ ] **Step 1: Write failing test** — a LiveView mounted under `/orgs/:slug/...` for a member gets `@scope.org`/`@scope.role`; a non-member is redirected. (Mirror the pattern from `OrgCredentialLive` in Phase 2, which already resolves org + role in `mount/3`. You may model the test on `org_credential_live_test.exs`.)

```elixir
defmodule RequestmythosWeb.OrgScopeTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.Accounts

  setup :register_and_log_in_user

  test "member reaches the dashboard with scope assigned", %{conn: conn, user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, _lv, html} = live(conn, ~p"/orgs/#{org.slug}")
    assert html =~ "Acme"
  end

  test "non-member is redirected away from the dashboard", %{conn: conn} do
    {:ok, %{org: other}} = Accounts.create_org_with_owner(%{name: "Other"}, user_fixture())
    assert {:error, {:live_redirect, _}} = live(conn, ~p"/orgs/#{other.slug}")
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement `OrgScope` on_mount**

`lib/requestmythos_web/live/org_scope.ex`:

```elixir
defmodule RequestmythosWeb.OrgScope do
  import Phoenix.Component
  import Phoenix.LiveView
  use RequestmythosWeb, :verified_routes
  alias Requestmythos.Accounts

  def on_mount(:default, %{"slug" => slug}, _session, socket) do
    user = socket.assigns.current_scope.user

    case Accounts.get_member_org_by_slug(user, slug) do
      nil ->
        {:halt, socket |> put_flash(:error, "Not found") |> push_navigate(to: ~p"/")}

      org ->
        scope = Accounts.scope_for(user, org)
        {:cont, assign(socket, scope: scope)}
    end
  end

  def on_mount(:default, _params, _session, socket), do: {:cont, socket}
end
```

- [ ] **Step 4: Engineer dashboard LiveView (minimal shell for now)**

`lib/requestmythos_web/live/dashboard_live.ex`:

```elixir
defmodule RequestmythosWeb.DashboardLive do
  use RequestmythosWeb, :live_view
  alias Requestmythos.{Requests, Budget}

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.scope
    today = Date.utc_today()

    {:ok,
     assign(socket,
       org: scope.org,
       role: scope.role,
       requests: Requests.list_requests(scope),
       allocations: Budget.list_user_allocations(scope),
       pool_remaining: Budget.pool_remaining(scope.org, today)
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.header>{@org.name} — dashboard</.header>
    <p>Weekly pool remaining: ${@pool_remaining}</p>
    <.link navigate={~p"/orgs/#{@org.slug}/requests"}>Requests</.link>
    <.link :if={@role in [:owner, :admin]} navigate={~p"/orgs/#{@org.slug}/admin"}>Admin</.link>
    <.link navigate={~p"/orgs/#{@org.slug}/usage"}>Usage</.link>
    """
    end
end
```

- [ ] **Step 5: Add `Budget.list_user_allocations/1`**

In `lib/requestmythos/budget.ex` (org + user scoped):

```elixir
@spec list_user_allocations(Requestmythos.Accounts.Scope.t()) :: [Allocation.t()]
def list_user_allocations(%Requestmythos.Accounts.Scope{org: %{id: org_id}, user: %{id: user_id}}) do
  Repo.all(from a in Allocation, where: a.org_id == ^org_id and a.user_id == ^user_id, order_by: [desc: a.inserted_at], preload: [:model])
end
```

- [ ] **Step 6: Router**

In `router.ex`, inside the authenticated `live_session :require_authenticated_user` (so `current_scope` is present), add a nested mount for org routes. The simplest robust approach: add the org `on_mount` to the existing authenticated `live_session` by giving these routes their own `live_session :org` that chains BOTH the auth on_mount AND `RequestmythosWeb.OrgScope`:

```elixir
live_session :org,
  on_mount: [{RequestmythosWeb.UserAuth, :require_authenticated}, {RequestmythosWeb.OrgScope, :default}] do
  scope "/", RequestmythosWeb do
    pipe_through [:browser, :require_authenticated_user]
    live "/orgs/:slug", DashboardLive, :index
    # (further org routes added in later tasks)
  end
end
```

(Confirm the exact auth on_mount name from `user_auth.ex` — Phase 2's credential route used `:require_authenticated`. Match it.)

- [ ] **Step 7: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/live/org_scope_test.exs
git add lib/requestmythos_web/live/org_scope.ex lib/requestmythos_web/live/dashboard_live.ex lib/requestmythos/budget.ex lib/requestmythos_web/router.ex test/requestmythos_web/live/org_scope_test.exs
git commit -m "feat: org-scoped LiveView shell + engineer dashboard"
```

---

## Task 2: Request submission + my requests/allocations

**Files:**
- Modify: `lib/requestmythos_web/live/dashboard_live.ex` (add a new-request form + lists)
- Test: `test/requestmythos_web/live/dashboard_live_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
defmodule RequestmythosWeb.DashboardLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, _m} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "Fable 5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    %{org: org}
  end

  test "submitting a request shows it in the list", %{conn: conn, org: org} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}")
    html =
      lv
      |> form("#request-form", request: %{model_id: Catalog.get_model_by_slug("claude-fable-5").id, requested_amount: "25", justification: "Need Fable 5 for the audit work"})
      |> render_submit()

    assert html =~ "Need Fable 5 for the audit work"
    assert html =~ "pending"
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Add the form + lists to `DashboardLive`**

Extend `mount/3` to assign `models: Catalog.list_active_models()` and `form: to_form(...)`. Add `handle_event("create_request", %{"request" => params}, socket)` that calls `Requests.create_request(scope, parsed_params)` (parse `requested_amount` to Decimal, `model_id` to integer), reloads `requests`, and resets the form. Render: a `<.form id="request-form" phx-submit="create_request">` with a model `<select>`, an amount `<.input>`, a justification textarea, and a `<.table>` of `@requests` (model, amount, status, justification) and a `<.table>` of `@allocations` (model, granted, remaining via `Budget.allocation_remaining/1`, status). Show validation errors via changeset (on `{:error, cs}` assign the form with errors).

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/live/dashboard_live_test.exs
git add lib/requestmythos_web/live/dashboard_live.ex test/requestmythos_web/live/dashboard_live_test.exs
git commit -m "feat: usage request submission + my requests/allocations on dashboard"
```

---

## Task 3: Requests + voting LiveView

**Files:**
- Create: `lib/requestmythos_web/live/requests_live.ex`
- Modify: `router.ex` (route inside `live_session :org`)
- Test: `test/requestmythos_web/live/requests_live_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
defmodule RequestmythosWeb.RequestsLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog, Requests}

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    scope = Accounts.scope_for(user, org)
    {:ok, req} = Requests.create_request(scope, %{model_id: model.id, requested_amount: Decimal.new("25"), justification: "need it for audit"})
    %{org: org, req: req}
  end

  test "casting an up vote updates the tally", %{conn: conn, org: org} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/requests")
    html = lv |> element("button[phx-click='vote'][phx-value-value='up']") |> render_click()
    assert html =~ "▲ 1"
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement `RequestsLive`**

Mount: assign `requests` (from `Requests.list_requests(scope)`) each with `tally: Requests.vote_tally(scope, req)`. `handle_event("vote", %{"id" => id, "value" => v}, socket)` → load the request via `Requests.get_request(scope, id)`, `Requests.cast_vote(scope, req, String.to_existing_atom(v))`, reload tallies. Render each request with `▲ <up>` / `▼ <down>` buttons (`phx-click="vote"`, `phx-value-id`, `phx-value-value`) and the justification + requester. Route: `live "/orgs/:slug/requests", RequestsLive, :index` inside `live_session :org`.

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/live/requests_live_test.exs
git add lib/requestmythos_web/live/requests_live.ex lib/requestmythos_web/router.ex test/requestmythos_web/live/requests_live_test.exs
git commit -m "feat: requests list with member voting"
```

---

## Task 4: Admin LiveView — approve/deny + weekly budget

**Files:**
- Create: `lib/requestmythos_web/live/admin_live.ex`
- Modify: `router.ex`
- Test: `test/requestmythos_web/live/admin_live_test.exs`

Admin is role-gated in `mount` (owner/admin only; else redirect). It lists pending requests with an approve form (granted $ + expiry) and a deny button, plus a weekly-budget form and a members list.

- [ ] **Step 1: Write failing test**

```elixir
defmodule RequestmythosWeb.AdminLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog, Requests, Budget}

  setup :register_and_log_in_user

  setup %{user: owner} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, owner)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    member = user_fixture()
    Requestmythos.Repo.insert!(%Accounts.Membership{org_id: org.id, user_id: member.id, role: :member})
    {:ok, req} = Requests.create_request(Accounts.scope_for(member, org), %{model_id: model.id, requested_amount: Decimal.new("100"), justification: "need it for the audit"})
    %{org: org, req: req}
  end

  test "owner approves a request, minting an allocation", %{conn: conn, org: org, req: req} do
    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/admin")
    html =
      lv
      |> form("#approve-#{req.id}", approval: %{granted_amount: "150", expires_at: "2026-06-30T00:00"})
      |> render_submit()

    assert html =~ "approved"
    assert Decimal.equal?(Budget.pool_remaining(org, Date.utc_today()), Decimal.new("350"))
  end

  test "a member cannot reach admin", %{conn: conn, org: org} do
    member = user_fixture()
    Requestmythos.Repo.insert!(%Accounts.Membership{org_id: org.id, user_id: member.id, role: :member})
    # log in as the member instead — use a fresh conn
    member_conn = log_in_user(build_conn(), member)
    assert {:error, {:live_redirect, _}} = live(member_conn, ~p"/orgs/#{org.slug}/admin")
  end
end
```

NOTE: `log_in_user/2` and `build_conn/0` come from `ConnCase`/gen.auth test helpers; confirm the helper name (`log_in_user` is the gen.auth convention). The contract: a `:member` cannot reach `/admin`.

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement `AdminLive`**

Mount: if `scope.role not in [:owner, :admin]` → redirect with flash. Assign pending `requests` (filter `Requests.list_requests(scope)` to `:pending`), `org`, `members: Accounts.list_memberships(scope)`, a weekly-budget form, and the `expires_at` default. Events:
- `"approve"` with `%{"approval" => %{"granted_amount" => amt, "expires_at" => exp}}` and a request id (use a per-request form id `#approve-<id>` and a hidden field or `phx-value-id`): parse `amt`→Decimal, `exp`→`NaiveDateTime`→`DateTime` (UTC), call `Requests.approve_request(scope, req, %{granted_amount: amt, expires_at: dt, today: Date.utc_today()})`. On `{:error, :insufficient_pool}` flash an error. Reload.
- `"deny"` with a request id → `Requests.deny_request(scope, req, nil)`.
- `"set_budget"` with `%{"org" => %{"weekly_budget" => v}}` → `Accounts.set_weekly_budget(scope.org, Decimal.new(v))`, reassign org.
Render pending requests each with an approve `<.form id={"approve-#{req.id}"}>` (amount + datetime-local input) + deny button; a weekly-budget form; a members table. Route: `live "/orgs/:slug/admin", AdminLive, :index` inside `live_session :org`.

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/live/admin_live_test.exs
git add lib/requestmythos_web/live/admin_live.ex lib/requestmythos_web/router.ex test/requestmythos_web/live/admin_live_test.exs
git commit -m "feat: admin LiveView — approve/deny requests, set weekly budget"
```

---

## Task 5: Proxy token issuance UI (show once + setup snippet)

**Files:**
- Modify: `lib/requestmythos_web/live/dashboard_live.ex` (issue-token action per active allocation)
- Test: append to `test/requestmythos_web/live/dashboard_live_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
test "issuing a token for an active allocation shows it once with the base URL", %{conn: conn, org: org, user: user} do
  {:ok, model} = Catalog.upsert_model(%{slug: "f5b", name: "F5b", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
  {:ok, org2} = Accounts.set_weekly_budget(org, Decimal.new("500"))
  {:ok, alloc} = Requestmythos.Budget.allocate(%{org: org2, user: user, model: model, amount: Decimal.new("100"), today: Date.utc_today(), request_id: nil, expires_at: ~U[2026-12-31 00:00:00Z]})

  {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}")
  html = lv |> element("button[phx-click='issue_token'][phx-value-id='#{alloc.id}']") |> render_click()

  assert html =~ "rmp_"               # the one-time token
  assert html =~ "/proxy"             # base URL hint
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

In `DashboardLive`, render an "Issue proxy token" button on each `:active` allocation (`phx-click="issue_token"`, `phx-value-id`). `handle_event("issue_token", %{"id" => id}, socket)`: find the allocation among `@allocations` (it belongs to the current user/org), call `ProxyTokens.issue/1`, and assign `issued_token: raw` + `issued_for: id`. Render a one-time panel showing the raw token, the base URL (`url(~p"/proxy")` via the endpoint, or just the path with a note), and a snippet:

```
ANTHROPIC_BASE_URL=https://requestmythos.com/proxy
ANTHROPIC_API_KEY=<the token>
```

Make clear it is shown once. Do NOT persist the raw token in assigns beyond the render (acceptable to keep in socket assign for the session; it is the user's own token).

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/live/dashboard_live_test.exs
git add lib/requestmythos_web/live/dashboard_live.ex test/requestmythos_web/live/dashboard_live_test.exs
git commit -m "feat: issue proxy token + setup snippet from the dashboard"
```

---

## Task 6: Usage / ledger view

**Files:**
- Create: `lib/requestmythos_web/live/usage_live.ex`
- Modify: `router.ex`, `lib/requestmythos/budget.ex` (`list_ledger_entries/1`)
- Test: `test/requestmythos_web/live/usage_live_test.exs`

- [ ] **Step 1: Add `Budget.list_ledger_entries/1` (org-scoped)**

```elixir
@spec list_ledger_entries(Requestmythos.Accounts.Scope.t()) :: [LedgerEntry.t()]
def list_ledger_entries(%Requestmythos.Accounts.Scope{org: %{id: org_id}}) do
  Repo.all(from e in LedgerEntry, where: e.org_id == ^org_id, order_by: [desc: e.inserted_at], limit: 200)
end
```

- [ ] **Step 2: Write failing test** — visiting `/orgs/:slug/usage` after a settle shows a debit row.

```elixir
defmodule RequestmythosWeb.UsageLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog, Budget}

  setup :register_and_log_in_user

  test "usage page lists ledger debits", %{conn: conn, user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: Date.utc_today(), request_id: nil, expires_at: ~U[2026-12-31 00:00:00Z]})
    {:ok, _e, _a} = Budget.settle(%{allocation: alloc, model: model, usage: %{input_tokens: 1_000_000, output_tokens: 0}, upstream_request_id: "r1"})

    {:ok, _lv, html} = live(conn, ~p"/orgs/#{org.slug}/usage")
    assert html =~ "debit"
    assert html =~ "10"
  end
end
```

- [ ] **Step 3: Implement `UsageLive`** — mount assigns `entries: Budget.list_ledger_entries(scope)`, `allocations: Budget.list_user_allocations(scope)`, `pool_remaining`. Render a `<.table>` of entries (kind, amount, tokens, inserted_at). Route inside `live_session :org`.

- [ ] **Step 4: Test + full suite + strict compile + commit**

```bash
mise exec -- mix test test/requestmythos_web/live/usage_live_test.exs
mise exec -- mix test
mise exec -- mix compile --warnings-as-errors
git add lib/requestmythos_web/live/usage_live.ex lib/requestmythos/budget.ex lib/requestmythos_web/router.ex test/requestmythos_web/live/usage_live_test.exs
git commit -m "feat: usage/ledger view"
```

---

## Self-review checklist

- [ ] `mise exec -- mix test` green; `mise exec -- mix compile --warnings-as-errors` clean.
- [ ] Every org LiveView is membership-gated (non-member redirected); admin pages are owner/admin-gated.
- [ ] All reads go through scoped context functions (no cross-org data on any page).
- [ ] The issued proxy token is shown once; only the hash is stored (ProxyTokens already guarantees this).
- [ ] Money rendered from Decimal (no float formatting surprises).

## Notes for the executor

- Follow the exact `core_components.ex` function-component signatures in this app; adjust `<.input>`/`<.table>`/`<.form>` attrs to match.
- Confirm the gen.auth on_mount name (`:require_authenticated` vs `:mount_current_scope`) and the test helper `log_in_user/2` by reading `user_auth.ex` and `conn_case.ex`.
- Keep LiveViews thin — no business logic; all of it already exists in the contexts.
- Datetime-local inputs return `"2026-06-30T00:00"`; parse with `NaiveDateTime.from_iso8601!/1` (append `:00` seconds if needed) then `DateTime.from_naive!(_, "Etc/UTC")`.
