# Phase 4b: Cache-Breakpoint Injection (pino-style) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development. Checkbox (`- [ ]`) steps. Prefix every mix/elixir command with `mise exec --`. Postgres Docker 127.0.0.1:5433 (postgres/postgres). Never `rm -rf` in-repo; never `git add -A` without a pathspec. End every commit with `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`. Stale-test-DB → `MIX_ENV=test mise exec -- mix ecto.reset`.

**Goal:** An opt-in, per-org request transform that injects Anthropic prompt-cache breakpoints onto the stable head of each forwarded request (tool definitions + system prompt). Reimplements the technique from pino (https://github.com/alxsuv/pino, MIT) natively in Elixir. With Fable 5's 90% input-cache discount, cache-stable agent loops cost a fraction, stretching each org's weekly pool. Strictly additive: off by default, never alters response content; billing stays truthful because we already meter Anthropic's reported `cache_read_input_tokens` / `cache_creation_input_tokens`.

**Architecture:** A pure `Requestmythos.Proxy.CacheOptimizer` module transforms the parsed request map (no HTTP, fully unit-tested). A per-org boolean `cache_optimization` gates it. The proxy controller applies the transform to `params` before forwarding when the org flag is on. An admin toggle flips the flag.

**Tech Stack:** Elixir 1.20, Phoenix, existing proxy.

**Reference spec:** `docs/superpowers/specs/2026-06-12-requestmythos-design.md` (Cost optimization — cache-breakpoint injection, Phase 4b).

**Builds on:** Phase 4 (`ProxyController`, `Proxy.Streaming`, the `proxy_ctx` carrying `org`), Phase 5 (`AdminLive`). Phase 2's `Catalog.cost_usd/2` already prices cache token classes — no billing change needed.

**Anthropic cache_control rules (get these right):**
- A cache breakpoint is `"cache_control" => %{"type" => "ephemeral"}` placed ON a content block. Everything in the prompt prefix up to and including that block is cached. Plain `ephemeral` = 5-minute TTL, GA, needs no beta header (we use this; 1h TTL would need a beta header — out of scope).
- Prompt prefix order: `tools` → `system` → `messages`. A breakpoint on the LAST tool caches all tool defs; a breakpoint on the LAST system block caches tools+system.
- `system` may be a string OR a list of blocks. `tools` is a list of tool objects. Max 4 breakpoints total.
- We add at most TWO breakpoints: last tool + last system block. We NEVER touch `messages`, `model`, or any other field.

---

## Task 1: CacheOptimizer pure transform

**Files:**
- Create: `lib/requestmythos/proxy/cache_optimizer.ex`
- Test: `test/requestmythos/proxy/cache_optimizer_test.exs`

- [ ] **Step 1: Write failing test**

`test/requestmythos/proxy/cache_optimizer_test.exs`:

```elixir
defmodule Requestmythos.Proxy.CacheOptimizerTest do
  use ExUnit.Case, async: true
  alias Requestmythos.Proxy.CacheOptimizer

  @cc %{"type" => "ephemeral"}

  test "adds cache_control to the last tool" do
    params = %{"model" => "claude-fable-5", "tools" => [%{"name" => "a"}, %{"name" => "b"}]}
    out = CacheOptimizer.optimize(params)
    assert [%{"name" => "a"}, %{"name" => "b", "cache_control" => @cc}] = out["tools"]
  end

  test "converts a string system prompt into a cached text block" do
    params = %{"system" => "You are helpful."}
    out = CacheOptimizer.optimize(params)
    assert out["system"] == [%{"type" => "text", "text" => "You are helpful.", "cache_control" => @cc}]
  end

  test "adds cache_control to the last block of an array system prompt" do
    params = %{"system" => [%{"type" => "text", "text" => "A"}, %{"type" => "text", "text" => "B"}]}
    out = CacheOptimizer.optimize(params)
    assert List.last(out["system"]) == %{"type" => "text", "text" => "B", "cache_control" => @cc}
  end

  test "leaves messages, model and other fields untouched" do
    params = %{"model" => "claude-fable-5", "messages" => [%{"role" => "user", "content" => "hi"}], "max_tokens" => 100}
    out = CacheOptimizer.optimize(params)
    assert out["messages"] == params["messages"]
    assert out["model"] == "claude-fable-5"
    assert out["max_tokens"] == 100
  end

  test "no tools / no system → unchanged" do
    params = %{"model" => "claude-fable-5", "messages" => []}
    assert CacheOptimizer.optimize(params) == params
  end

  test "empty tools list is left untouched (no breakpoint on nothing)" do
    params = %{"tools" => []}
    assert CacheOptimizer.optimize(params) == params
  end

  test "is idempotent (does not stack cache_control)" do
    params = %{"system" => "S", "tools" => [%{"name" => "a"}]}
    once = CacheOptimizer.optimize(params)
    twice = CacheOptimizer.optimize(once)
    assert once == twice
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

`lib/requestmythos/proxy/cache_optimizer.ex`:

```elixir
defmodule Requestmythos.Proxy.CacheOptimizer do
  @moduledoc """
  Injects Anthropic prompt-cache breakpoints onto the stable head of a request
  (tool definitions + system prompt) so the large, repeated prefix is cached at
  10% input cost. Technique adapted from pino (https://github.com/alxsuv/pino, MIT),
  reimplemented in Elixir.

  Pure and total: transforms the parsed request map, NEVER touches `messages`,
  `model`, or response content. Idempotent. Caller gates it on the per-org
  `cache_optimization` flag.
  """

  @cache_control %{"type" => "ephemeral"}

  @spec optimize(map()) :: map()
  def optimize(params) when is_map(params) do
    params
    |> optimize_tools()
    |> optimize_system()
  end

  defp optimize_tools(%{"tools" => tools} = params) when is_list(tools) and tools != [] do
    {init, [last]} = Enum.split(tools, length(tools) - 1)
    Map.put(params, "tools", init ++ [put_cc(last)])
  end

  defp optimize_tools(params), do: params

  defp optimize_system(%{"system" => system} = params) when is_binary(system) do
    Map.put(params, "system", [%{"type" => "text", "text" => system, "cache_control" => @cache_control}])
  end

  defp optimize_system(%{"system" => blocks} = params) when is_list(blocks) and blocks != [] do
    {init, [last]} = Enum.split(blocks, length(blocks) - 1)
    Map.put(params, "system", init ++ [put_cc(last)])
  end

  defp optimize_system(params), do: params

  # Add cache_control only if absent (idempotent — never stack).
  defp put_cc(%{"cache_control" => _} = block), do: block
  defp put_cc(block) when is_map(block), do: Map.put(block, "cache_control", @cache_control)
end
```

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos/proxy/cache_optimizer_test.exs
git add lib/requestmythos/proxy/cache_optimizer.ex test/requestmythos/proxy/cache_optimizer_test.exs
git commit -m "feat: pino-style cache-breakpoint injection (pure transform)"
```

---

## Task 2: Per-org cache_optimization flag

**Files:**
- Migration: add `cache_optimization` to orgs
- Modify: `lib/requestmythos/accounts/org.ex`, `lib/requestmythos/accounts.ex`
- Test: append to `test/requestmythos/accounts_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
describe "cache_optimization flag" do
  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  test "defaults to false and can be toggled" do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    assert org.cache_optimization == false
    assert {:ok, org2} = Accounts.set_cache_optimization(org, true)
    assert org2.cache_optimization == true
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Migration**

```bash
mise exec -- mix ecto.gen.migration add_cache_optimization_to_orgs
```

```elixir
defmodule Requestmythos.Repo.Migrations.AddCacheOptimizationToOrgs do
  use Ecto.Migration

  def change do
    alter table(:orgs) do
      add :cache_optimization, :boolean, null: false, default: false
    end
  end
end
```

- [ ] **Step 4: Schema + context**

In `org.ex` add `field :cache_optimization, :boolean, default: false` and:

```elixir
def cache_optimization_changeset(org, attrs) do
  cast(org, attrs, [:cache_optimization])
end
```

In `accounts.ex`:

```elixir
@spec set_cache_optimization(Org.t(), boolean()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
def set_cache_optimization(%Org{} = org, enabled) when is_boolean(enabled) do
  org |> Org.cache_optimization_changeset(%{cache_optimization: enabled}) |> Repo.update()
end
```

- [ ] **Step 5: Migrate + test + commit**

```bash
mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/accounts_test.exs
git add lib/requestmythos/accounts.ex lib/requestmythos/accounts/org.ex priv/repo/migrations test/requestmythos/accounts_test.exs
git commit -m "feat: per-org cache_optimization flag"
```

---

## Task 3: Wire the optimizer into the proxy

**Files:**
- Modify: `lib/requestmythos_web/controllers/proxy_controller.ex`
- Test: append to `test/requestmythos_web/proxy_controller_test.exs`

The controller already parses `params` and re-encodes the forwarded body. When `proxy_ctx.org.cache_optimization` is true, run `CacheOptimizer.optimize(params)` before encoding (both streaming and non-streaming branches must use the optimized body). This is the ONLY change — billing already handles cache token classes.

- [ ] **Step 1: Write failing test**

```elixir
test "with cache_optimization on, the forwarded body carries cache_control on system/tools", %{conn: conn, bypass: bypass, raw: raw, org: org} do
  {:ok, _} = Requestmythos.Accounts.set_cache_optimization(org, true)

  Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
    {:ok, body, c} = Plug.Conn.read_body(c)
    decoded = Jason.decode!(body)
    assert List.last(decoded["system"])["cache_control"] == %{"type" => "ephemeral"}
    Plug.Conn.resp(c, 200, ~s({"id":"msg_1","usage":{"input_tokens":10,"output_tokens":20}}))
  end)

  conn
  |> put_req_header("x-api-key", raw)
  |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false, "system" => "You are helpful."})

  # (assertion is inside the Bypass handler)
end

test "with cache_optimization off (default), the forwarded body is unchanged", %{conn: conn, bypass: bypass, raw: raw} do
  Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
    {:ok, body, c} = Plug.Conn.read_body(c)
    decoded = Jason.decode!(body)
    assert decoded["system"] == "You are helpful."   # untouched
    Plug.Conn.resp(c, 200, ~s({"id":"msg_1","usage":{"input_tokens":10,"output_tokens":20}}))
  end)

  conn
  |> put_req_header("x-api-key", raw)
  |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false, "system" => "You are helpful."})
end
```

(The `setup` already creates `org` with the master key + allocation + token. Confirm `org` is returned from setup; if not, add it.)

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

In `proxy_controller.ex` `messages/2`, after getting `%{org: org} = conn.assigns.proxy_ctx` and `params`:

```elixir
params = if org.cache_optimization, do: Requestmythos.Proxy.CacheOptimizer.optimize(params), else: params
raw_body = Jason.encode!(params)
```

Use this `raw_body` in both the streaming and non-streaming branches. (Remove the old `conn.assigns[:raw_body] || Jason.encode!(params)` fallback in favor of the optimized encode; the optimizer is a no-op when the flag is off, so behavior is identical for existing tests.)

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/proxy_controller_test.exs
git add lib/requestmythos_web/controllers/proxy_controller.ex test/requestmythos_web/proxy_controller_test.exs
git commit -m "feat: apply cache optimizer to forwarded requests when org opts in"
```

---

## Task 4: Admin toggle for cache optimization

**Files:**
- Modify: `lib/requestmythos_web/live/admin_live.ex`
- Test: append to `test/requestmythos_web/live/admin_live_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
test "admin can toggle cache optimization", %{conn: conn, org: org} do
  {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/admin")
  lv |> element("button[phx-click='toggle_cache_optimization']") |> render_click()
  assert Requestmythos.Repo.get!(Requestmythos.Accounts.Org, org.id).cache_optimization == true
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

In `admin_live.ex`: render the current `@org.cache_optimization` state and a toggle button (`phx-click="toggle_cache_optimization"`). Handler (re-check role like `set_budget`):

```elixir
def handle_event("toggle_cache_optimization", _params, socket) do
  if socket.assigns.scope.role in [:owner, :admin] do
    {:ok, org} = Accounts.set_cache_optimization(socket.assigns.org, !socket.assigns.org.cache_optimization)
    {:noreply, socket |> assign(org: org) |> put_flash(:info, "Cache optimization #{if org.cache_optimization, do: "enabled", else: "disabled"}")}
  else
    {:noreply, put_flash(socket, :error, "Admin access required")}
  end
end
```

Render a short explainer: "Injects prompt-cache breakpoints on tools + system prompt (90% input-cache discount on cache hits). Stretches your weekly budget on repeated agent loops."

- [ ] **Step 4: Test + full suite + strict compile + commit**

```bash
mise exec -- mix test test/requestmythos_web/live/admin_live_test.exs
mise exec -- mix test
mise exec -- mix compile --warnings-as-errors
git add lib/requestmythos_web/live/admin_live.ex test/requestmythos_web/live/admin_live_test.exs
git commit -m "feat: admin toggle for cache optimization"
```

---

## Self-review checklist

- [ ] `mise exec -- mix test` green; `mise exec -- mix compile --warnings-as-errors` clean.
- [ ] Optimizer NEVER touches `messages`/`model`/response content; idempotent; total (handles missing/empty tools+system).
- [ ] Off by default; identical forwarding behavior when the flag is off (existing proxy tests unchanged).
- [ ] Billing unchanged — still on Anthropic's reported usage incl. cache token classes; the optimizer only affects the request, and cache hits show up truthfully as cheaper `cache_read` tokens in the ledger.
- [ ] Admin toggle is owner/admin-gated (mount + event re-check).

## Notes for the executor

- Plain `ephemeral` (5-min) cache_control needs no beta header. Do NOT add `ttl: "1h"` (that needs an `anthropic-beta` header) — out of scope.
- The optimizer is a request-shape transform; it must be a no-op for requests with neither `tools` nor `system`. Existing proxy tests (no system/tools) must stay green with the flag both on and off.
- This is the pluggable transform stage the spec mentions — keep `CacheOptimizer.optimize/1` a plain `map -> map` so future transforms (dropping unused tools, etc.) can compose in the controller.
