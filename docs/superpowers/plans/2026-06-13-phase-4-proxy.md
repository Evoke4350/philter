# Phase 4: The Proxy Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development. Checkbox (`- [ ]`) steps. Prefix every mix/elixir command with `mise exec --`. Postgres Docker 127.0.0.1:5433 (postgres/postgres). Never `rm -rf` in-repo; never `git add -A` without a pathspec. End every commit with `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`. Stale-test-DB → `MIX_ENV=test mise exec -- mix ecto.reset`.

**Goal:** An Anthropic-Messages-compatible proxy endpoint. An engineer points their tool's base URL + an issued proxy token at requestmythos; the proxy authenticates the token to an allocation, forwards the request to `api.anthropic.com` on the org's decrypted master key, meters real token cost, and enforces the allocation cap with a live stream cutoff. Settlement bills the append-only ledger on Anthropic's reported usage.

**Architecture:** A `ProxyTokens` context issues per-allocation opaque tokens (SHA-256-hashed at rest). A Plug pipeline (`RequestmythosWeb.ProxyController` + plugs, NOT LiveView) authenticates the token, authorizes the model + remaining balance, and forwards via **Finch** with a streaming response. A pure `Requestmythos.Proxy.Meter` reducer folds upstream SSE events into a running token tally + cost and decides the cutoff. `Requestmythos.Proxy.Upstream` wraps Finch with an injectable base URL so tests stub it with **Bypass**. Settlement calls `Budget.settle/1` from Phase 3.

**Tech Stack:** Elixir 1.20, Phoenix 1.8, Finch, Plug, Bypass (test), Jason, Decimal.

**Reference spec:** `docs/superpowers/specs/2026-06-12-requestmythos-design.md` (The proxy section, steps 1-6).

**Builds on:** Phase 1 (`Accounts.Scope`), Phase 2 (`Vault.Store.fetch_decrypted/1`, `Catalog.get_model!/1`, `Catalog.cost_usd/2`), Phase 3 (`Budget.Allocation`, `Budget.allocation_remaining/1`, `Budget.settle/1`).

**Security invariants (must hold):**
- The org master key is fetched decrypted only inside the forward step, never logged, never returned downstream. The client's credential is replaced server-side.
- The proxy resolves the allocation from the **token** (server-side), never from anything in the client request body. (Phase 3's `settle/refund` trust the caller — the token is that trusted source here.)
- Tokens are stored only as SHA-256 hashes; the plaintext is shown once at issuance.

---

## Task 1: ProxyToken — issuance + hashed lookup

**Files:**
- Create: `lib/requestmythos/proxy_tokens/proxy_token.ex`, `lib/requestmythos/proxy_tokens.ex`
- Migration
- Test: `test/requestmythos/proxy_tokens_test.exs`

Token format: `rmp_` <> Base.url_encode64(32 random bytes). Stored: SHA-256 of the whole string. A `token_prefix` (first 12 chars) is stored plaintext for display/debugging (not enough to authenticate).

- [ ] **Step 1: Write failing test**

`test/requestmythos/proxy_tokens_test.exs`:

```elixir
defmodule Requestmythos.ProxyTokensTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.{ProxyTokens, Budget, Accounts, Catalog}
  import Requestmythos.AccountsFixtures

  setup do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, model} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-30 00:00:00Z]})
    %{org: org, alloc: alloc}
  end

  test "issue/1 returns a plaintext token once; stores only the hash + prefix", %{alloc: alloc} do
    assert {:ok, {token, raw}} = ProxyTokens.issue(alloc)
    assert String.starts_with?(raw, "rmp_")
    assert token.token_hash != raw
    assert String.starts_with?(raw, token.token_prefix)
    # raw is absent from the DB row
    %{rows: [[hash_col]]} = Requestmythos.Repo.query!("SELECT token_hash FROM proxy_tokens WHERE id = $1", [token.id])
    refute String.contains?(:erlang.list_to_binary(:erlang.binary_to_list(hash_col)), raw)
  end

  test "authenticate/1 resolves a live token to its allocation; rejects unknown/revoked", %{alloc: alloc} do
    {:ok, {token, raw}} = ProxyTokens.issue(alloc)
    assert {:ok, resolved} = ProxyTokens.authenticate(raw)
    assert resolved.allocation_id == alloc.id
    assert ProxyTokens.authenticate("rmp_nope") == {:error, :invalid_token}
    {:ok, _} = ProxyTokens.revoke(token)
    assert ProxyTokens.authenticate(raw) == {:error, :revoked}
  end
end
```

- [ ] **Step 2: Run, verify fail** — `mise exec -- mix test test/requestmythos/proxy_tokens_test.exs` → FAIL.

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_proxy_tokens`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateProxyTokens do
  use Ecto.Migration

  def change do
    create table(:proxy_tokens) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :allocation_id, references(:allocations, on_delete: :delete_all), null: false
      add :token_hash, :binary, null: false
      add :token_prefix, :string, null: false
      add :revoked_at, :utc_datetime
      add :last_used_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:proxy_tokens, [:token_hash])
    create index(:proxy_tokens, [:allocation_id])
  end
end
```

- [ ] **Step 4: Schema**

`lib/requestmythos/proxy_tokens/proxy_token.ex`:

```elixir
defmodule Requestmythos.ProxyTokens.ProxyToken do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.Org
  alias Requestmythos.Budget.Allocation

  schema "proxy_tokens" do
    field :token_hash, :binary, redact: true
    field :token_prefix, :string
    field :revoked_at, :utc_datetime
    field :last_used_at, :utc_datetime
    belongs_to :org, Org
    belongs_to :allocation, Allocation
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(token, attrs) do
    token
    |> cast(attrs, [:org_id, :allocation_id, :token_hash, :token_prefix, :revoked_at, :last_used_at])
    |> validate_required([:org_id, :allocation_id, :token_hash, :token_prefix])
    |> unique_constraint(:token_hash)
  end
end
```

- [ ] **Step 5: Context**

`lib/requestmythos/proxy_tokens.ex`:

```elixir
defmodule Requestmythos.ProxyTokens do
  @moduledoc "Issues and authenticates per-allocation proxy tokens (hashed at rest)."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Budget.Allocation
  alias Requestmythos.ProxyTokens.ProxyToken

  @spec issue(Allocation.t()) :: {:ok, {ProxyToken.t(), String.t()}} | {:error, Ecto.Changeset.t()}
  def issue(%Allocation{} = alloc) do
    raw = "rmp_" <> (:crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false))
    attrs = %{
      org_id: alloc.org_id,
      allocation_id: alloc.id,
      token_hash: :crypto.hash(:sha256, raw),
      token_prefix: String.slice(raw, 0, 12)
    }

    case %ProxyToken{} |> ProxyToken.changeset(attrs) |> Repo.insert() do
      {:ok, token} -> {:ok, {token, raw}}
      err -> err
    end
  end

  @spec authenticate(String.t()) :: {:ok, ProxyToken.t()} | {:error, :invalid_token | :revoked}
  def authenticate(raw) when is_binary(raw) do
    hash = :crypto.hash(:sha256, raw)

    case Repo.one(from t in ProxyToken, where: t.token_hash == ^hash) do
      nil -> {:error, :invalid_token}
      %ProxyToken{revoked_at: nil} = token -> {:ok, token}
      %ProxyToken{} -> {:error, :revoked}
    end
  end

  @spec revoke(ProxyToken.t()) :: {:ok, ProxyToken.t()} | {:error, Ecto.Changeset.t()}
  def revoke(%ProxyToken{} = token) do
    token |> ProxyToken.changeset(%{revoked_at: DateTime.utc_now() |> DateTime.truncate(:second)}) |> Repo.update()
  end

  @spec touch(ProxyToken.t()) :: :ok
  def touch(%ProxyToken{id: id}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    Repo.update_all(from(t in ProxyToken, where: t.id == ^id), set: [last_used_at: now])
    :ok
  end
end
```

- [ ] **Step 6: Migrate + test + commit**

```bash
mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/proxy_tokens_test.exs
git add lib/requestmythos/proxy_tokens.ex lib/requestmythos/proxy_tokens/ priv/repo/migrations test/requestmythos/proxy_tokens_test.exs
git commit -m "feat: per-allocation proxy tokens (hashed, revocable)"
```

---

## Task 2: Meter — pure SSE cost reducer + cutoff decision

**Files:**
- Create: `lib/requestmythos/proxy/meter.ex`
- Test: `test/requestmythos/proxy/meter_test.exs`

This is the novel, must-be-correct logic, isolated as a PURE module so it's fully unit-tested without HTTP. The Anthropic streaming protocol emits JSON SSE events. Relevant ones:
- `message_start` → `data: {"type":"message_start","message":{"usage":{"input_tokens":N,"cache_read_input_tokens":M,"cache_creation_input_tokens":K,"output_tokens":1}}}`
- `message_delta` → `data: {"type":"message_delta","usage":{"output_tokens":T}}` (cumulative output tokens so far)
- `message_stop` → end.

The meter holds the latest known usage and computes running cost via `Catalog.cost_usd/2`. After each event it returns `:continue` or `:cutoff` when running cost ≥ the allocation's remaining budget.

- [ ] **Step 1: Write failing test**

`test/requestmythos/proxy/meter_test.exs`:

```elixir
defmodule Requestmythos.Proxy.MeterTest do
  use ExUnit.Case, async: true
  alias Requestmythos.Proxy.Meter
  alias Requestmythos.Catalog.Model

  defp model do
    %Model{input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5")}
  end

  test "accumulates usage from message_start + message_delta and computes cost" do
    m = Meter.new(model(), Decimal.new("100"))   # remaining budget $100
    m = Meter.handle_event(m, %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 1_000_000, "output_tokens" => 1}}})
    m = Meter.handle_event(m, %{"type" => "message_delta", "usage" => %{"output_tokens" => 1_000_000}})
    # $10 input + $50 output = $60
    assert Decimal.equal?(Meter.cost(m), Decimal.new("60"))
    assert Meter.decision(m) == :continue
  end

  test "signals cutoff when running cost crosses remaining" do
    m = Meter.new(model(), Decimal.new("15"))    # only $15 left
    m = Meter.handle_event(m, %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 1_000_000, "output_tokens" => 1}}})
    # $10 so far < $15 → continue
    assert Meter.decision(m) == :continue
    m = Meter.handle_event(m, %{"type" => "message_delta", "usage" => %{"output_tokens" => 200_000}})
    # + $10 output = $20 ≥ $15 → cutoff
    assert Meter.decision(m) == :cutoff
  end

  test "final_usage/1 returns the Anthropic token classes for settlement" do
    m = Meter.new(model(), Decimal.new("100"))
    m = Meter.handle_event(m, %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 500, "cache_read_input_tokens" => 100, "output_tokens" => 1}}})
    m = Meter.handle_event(m, %{"type" => "message_delta", "usage" => %{"output_tokens" => 200}})
    assert Meter.final_usage(m) == %{input_tokens: 500, output_tokens: 200, cache_read_input_tokens: 100, cache_creation_input_tokens: 0}
  end
end
```

- [ ] **Step 2: Run, verify fail** — FAIL.

- [ ] **Step 3: Implement the meter**

`lib/requestmythos/proxy/meter.ex`:

```elixir
defmodule Requestmythos.Proxy.Meter do
  @moduledoc """
  Pure reducer over Anthropic streaming SSE events. Tracks token usage, computes
  running cost via Catalog.cost_usd/2, and decides when to cut off the stream
  because the running cost has reached the allocation's remaining budget.
  Used ONLY to trigger the cutoff; final billing uses Anthropic's reported usage.
  """
  alias Requestmythos.Catalog

  defstruct model: nil,
            remaining: nil,
            input_tokens: 0,
            output_tokens: 0,
            cache_read_input_tokens: 0,
            cache_creation_input_tokens: 0

  @type t :: %__MODULE__{}

  @spec new(Catalog.Model.t(), Decimal.t()) :: t()
  def new(model, %Decimal{} = remaining), do: %__MODULE__{model: model, remaining: remaining}

  @spec handle_event(t(), map()) :: t()
  def handle_event(%__MODULE__{} = m, %{"type" => "message_start", "message" => %{"usage" => u}}) do
    %{m |
      input_tokens: usage_int(u, "input_tokens", m.input_tokens),
      cache_read_input_tokens: usage_int(u, "cache_read_input_tokens", m.cache_read_input_tokens),
      cache_creation_input_tokens: usage_int(u, "cache_creation_input_tokens", m.cache_creation_input_tokens),
      output_tokens: usage_int(u, "output_tokens", m.output_tokens)
    }
  end

  def handle_event(%__MODULE__{} = m, %{"type" => "message_delta", "usage" => u}) do
    %{m | output_tokens: usage_int(u, "output_tokens", m.output_tokens)}
  end

  def handle_event(%__MODULE__{} = m, _other), do: m

  defp usage_int(u, key, default) do
    case Map.get(u, key) do
      n when is_integer(n) -> n
      _ -> default
    end
  end

  @spec final_usage(t()) :: map()
  def final_usage(%__MODULE__{} = m) do
    %{
      input_tokens: m.input_tokens,
      output_tokens: m.output_tokens,
      cache_read_input_tokens: m.cache_read_input_tokens,
      cache_creation_input_tokens: m.cache_creation_input_tokens
    }
  end

  @spec cost(t()) :: Decimal.t()
  def cost(%__MODULE__{model: model} = m), do: Catalog.cost_usd(model, final_usage(m))

  @spec decision(t()) :: :continue | :cutoff
  def decision(%__MODULE__{remaining: remaining} = m) do
    if Decimal.compare(cost(m), remaining) in [:gt, :eq], do: :cutoff, else: :continue
  end
end
```

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos/proxy/meter_test.exs
git add lib/requestmythos/proxy/meter.ex test/requestmythos/proxy/meter_test.exs
git commit -m "feat: pure SSE cost meter with cutoff decision"
```

---

## Task 3: SSE line parser

**Files:**
- Create: `lib/requestmythos/proxy/sse.ex`
- Test: `test/requestmythos/proxy/sse_test.exs`

Finch streams raw bytes; we need to split SSE frames (`data: {...}\n\n`) across chunk boundaries and decode the JSON. A small stateful buffer parser.

- [ ] **Step 1: Write failing test**

`test/requestmythos/proxy/sse_test.exs`:

```elixir
defmodule Requestmythos.Proxy.SSETest do
  use ExUnit.Case, async: true
  alias Requestmythos.Proxy.SSE

  test "parses complete frames and yields decoded JSON event maps" do
    {buf, events} = SSE.feed(SSE.new(), "event: message_start\ndata: {\"type\":\"message_start\"}\n\n")
    assert events == [%{"type" => "message_start"}]
    assert SSE.buffer(buf) == ""
  end

  test "handles a frame split across two chunks" do
    {buf, e1} = SSE.feed(SSE.new(), "data: {\"type\":\"message_de")
    assert e1 == []
    {buf, e2} = SSE.feed(buf, "lta\",\"usage\":{\"output_tokens\":5}}\n\n")
    assert e2 == [%{"type" => "message_delta", "usage" => %{"output_tokens" => 5}}]
    assert SSE.buffer(buf) == ""
  end

  test "ignores non-data lines and [DONE] sentinels" do
    {_buf, events} = SSE.feed(SSE.new(), "data: [DONE]\n\n")
    assert events == []
  end
end
```

- [ ] **Step 2: Run, verify fail** — FAIL.

- [ ] **Step 3: Implement**

`lib/requestmythos/proxy/sse.ex`:

```elixir
defmodule Requestmythos.Proxy.SSE do
  @moduledoc "Incremental SSE frame parser for Anthropic streaming responses."
  defstruct buffer: ""
  @type t :: %__MODULE__{}

  def new, do: %__MODULE__{}
  def buffer(%__MODULE__{buffer: b}), do: b

  @doc "Feed a chunk; returns {new_state, [decoded_event_map, ...]} for complete frames."
  @spec feed(t(), binary()) :: {t(), [map()]}
  def feed(%__MODULE__{buffer: buf}, chunk) do
    {frames, rest} = split_frames(buf <> chunk)
    events =
      frames
      |> Enum.flat_map(&data_payloads/1)
      |> Enum.reject(&(&1 == "[DONE]"))
      |> Enum.flat_map(fn json ->
        case Jason.decode(json) do
          {:ok, map} -> [map]
          _ -> []
        end
      end)

    {%__MODULE__{buffer: rest}, events}
  end

  # Split on blank-line frame delimiter; keep the trailing partial in `rest`.
  defp split_frames(data) do
    parts = String.split(data, "\n\n")
    {complete, [rest]} = Enum.split(parts, length(parts) - 1)
    {complete, rest}
  end

  defp data_payloads(frame) do
    frame
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "data:"))
    |> Enum.map(fn "data:" <> v -> String.trim(v) end)
  end
end
```

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos/proxy/sse_test.exs
git add lib/requestmythos/proxy/sse.ex test/requestmythos/proxy/sse_test.exs
git commit -m "feat: incremental SSE frame parser"
```

---

## Task 4: Upstream client (Finch) + Finch in the supervision tree

**Files:**
- Modify: `mix.exs` (add `{:bypass, "~> 2.1", only: :test}`; Finch is already a Phoenix 1.8 dep via `req`/`Finch` — if not present add `{:finch, "~> 0.18"}`)
- Modify: `lib/requestmythos/application.ex` (start a `Finch` pool named `Requestmythos.Finch`)
- Create: `lib/requestmythos/proxy/upstream.ex`
- Modify: `config/config.exs` / `config/runtime.exs` (anthropic base URL, default `https://api.anthropic.com`)
- Test: `test/requestmythos/proxy/upstream_test.exs`

- [ ] **Step 1: Add Finch to supervision + config**

In `application.ex` children add: `{Finch, name: Requestmythos.Finch}`.
In `config/config.exs`: `config :requestmythos, :anthropic_base_url, "https://api.anthropic.com"`.
The base URL is read via `Application.get_env(:requestmythos, :anthropic_base_url)` so tests can override it to a Bypass URL.

- [ ] **Step 2: Write failing test (non-streaming forward against Bypass)**

`test/requestmythos/proxy/upstream_test.exs`:

```elixir
defmodule Requestmythos.Proxy.UpstreamTest do
  use ExUnit.Case, async: false
  alias Requestmythos.Proxy.Upstream

  setup do
    bypass = Bypass.open()
    Application.put_env(:requestmythos, :anthropic_base_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.put_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com") end)
    %{bypass: bypass}
  end

  test "request/3 forwards body + injects the master key, returns status/body", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
      assert ["sk-ant-MASTER"] = Plug.Conn.get_req_header(conn, "x-api-key")
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body =~ "claude-fable-5"
      Plug.Conn.resp(conn, 200, ~s({"id":"msg_1","usage":{"input_tokens":10,"output_tokens":20}}))
    end)

    assert {:ok, %{status: 200, body: body}} =
             Upstream.request("/v1/messages", ~s({"model":"claude-fable-5"}), "sk-ant-MASTER")
    assert body =~ "msg_1"
  end
end
```

- [ ] **Step 3: Implement Upstream (non-streaming + streaming entry points)**

`lib/requestmythos/proxy/upstream.ex`:

```elixir
defmodule Requestmythos.Proxy.Upstream do
  @moduledoc "Finch-based forwarder to the Anthropic API. Base URL is configurable for tests."

  @spec base_url() :: String.t()
  def base_url, do: Application.get_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com")

  @spec request(String.t(), iodata(), String.t()) :: {:ok, %{status: integer(), body: binary()}} | {:error, term()}
  def request(path, body, master_key) do
    Finch.build(:post, base_url() <> path, headers(master_key), body)
    |> Finch.request(Requestmythos.Finch)
    |> case do
      {:ok, %Finch.Response{status: status, body: body}} -> {:ok, %{status: status, body: body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Streams a POST. Calls `fun.({:status, s})`, `fun.({:headers, h})`, `fun.({:data, bytes})`.
  Return `{:halt, acc}` from `fun` to abort the upstream connection (the cutoff path).
  """
  @spec stream(String.t(), iodata(), String.t(), acc, (term(), acc -> {:cont, acc} | {:halt, acc})) ::
          {:ok, acc} | {:error, term()}
        when acc: term()
  def stream(path, body, master_key, acc, fun) do
    Finch.build(:post, base_url() <> path, headers(master_key), body)
    |> Finch.stream(Requestmythos.Finch, acc, fn
      {:status, s}, a -> reduce(fun, {:status, s}, a)
      {:headers, h}, a -> reduce(fun, {:headers, h}, a)
      {:data, d}, a -> reduce(fun, {:data, d}, a)
    end)
  end

  defp reduce(fun, event, acc) do
    case fun.(event, acc) do
      {:cont, a} -> a
      {:halt, a} -> throw({:halt_stream, a})
    end
  end

  defp headers(master_key) do
    [
      {"x-api-key", master_key},
      {"anthropic-version", "2023-06-01"},
      {"content-type", "application/json"}
    ]
  end
end
```

NOTE: `Finch.stream/5`'s reducer cannot natively halt; the `throw({:halt_stream, acc})` is caught by the caller (Task 5) wrapping `stream/5` in a `try/catch` to implement the cutoff (closing the Finch connection). The executor: confirm the installed Finch version's streaming API (`Finch.stream/5` vs `Finch.stream_while/5`). If `Finch.stream_while/5` exists (Finch ≥ 0.17), prefer it — its reducer returns `{:cont, acc}`/`{:halt, acc}` natively, so drop the throw/catch. Adapt to the actual API; the contract is: forward bytes, and be able to stop early.

- [ ] **Step 4: deps.get, test, commit**

```bash
mise exec -- mix deps.get
mise exec -- mix test test/requestmythos/proxy/upstream_test.exs
git add mix.exs mix.lock lib/requestmythos/application.ex lib/requestmythos/proxy/upstream.ex config/config.exs test/requestmythos/proxy/upstream_test.exs
git commit -m "feat: Finch upstream forwarder (configurable base URL)"
```

---

## Task 5: Proxy auth plug + non-streaming endpoint + settlement

**Files:**
- Create: `lib/requestmythos_web/plugs/proxy_auth.ex`
- Create: `lib/requestmythos_web/controllers/proxy_controller.ex`
- Modify: `lib/requestmythos_web/router.ex` (a separate `:proxy_api` pipeline + scope, NO browser/CSRF)
- Test: `test/requestmythos_web/proxy_controller_test.exs`

The proxy auth plug reads the bearer/`x-api-key` token, authenticates it, loads the allocation + model, and rejects: missing/invalid → 401; revoked → 401; allocation not active / expired → 403; remaining ≤ 0 → 402; model mismatch → 403. On success it assigns `:proxy_ctx` = `%{token, allocation, model, org}`.

For Task 5 implement the **non-streaming** path (`"stream": false` or absent): forward via `Upstream.request/3`, parse the response `usage`, `Budget.settle/1`, return the upstream status + body verbatim. Streaming is Task 6.

- [ ] **Step 1: Write failing test**

`test/requestmythos_web/proxy_controller_test.exs`:

```elixir
defmodule RequestmythosWeb.ProxyControllerTest do
  use RequestmythosWeb.ConnCase, async: false
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog, Budget, ProxyTokens, Vault}

  setup do
    bypass = Bypass.open()
    Application.put_env(:requestmythos, :anthropic_base_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.put_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com") end)

    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, _cred} = Vault.Store.put_key(org, "sk-ant-MASTER-KEY")
    {:ok, model} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-30 00:00:00Z]})
    {:ok, {_t, raw}} = ProxyTokens.issue(alloc)
    %{bypass: bypass, raw: raw, alloc: alloc}
  end

  test "401 without a token", %{conn: conn} do
    conn = post(conn, ~p"/proxy/v1/messages", %{"model" => "claude-fable-5"})
    assert json_response(conn, 401)
  end

  test "non-streaming forward settles the ledger on Anthropic usage", %{conn: conn, bypass: bypass, raw: raw, alloc: alloc} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      assert ["sk-ant-MASTER-KEY"] = Plug.Conn.get_req_header(c, "x-api-key")
      Plug.Conn.resp(c, 200, ~s({"id":"msg_1","usage":{"input_tokens":1000000,"output_tokens":1000000}}))
    end)

    conn =
      conn
      |> put_req_header("x-api-key", raw)
      |> put_req_header("content-type", "application/json")
      |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false})

    assert json_response(conn, 200)["id"] == "msg_1"
    # $10 + $50 = $60 settled
    fresh = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
    assert Decimal.equal?(fresh.spent_amount, Decimal.new("60"))
  end

  test "402 when the allocation has no remaining budget", %{conn: conn, raw: raw, alloc: alloc} do
    # drain it
    {:ok, _e, _a} = Budget.settle(%{allocation: alloc, model: Catalog.get_model_by_slug("claude-fable-5"), usage: %{input_tokens: 10_000_000, output_tokens: 0}, upstream_request_id: "drain"})
    conn = conn |> put_req_header("x-api-key", raw) |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false})
    assert json_response(conn, 402)
  end
end
```

- [ ] **Step 2: Run, verify fail** — FAIL.

- [ ] **Step 3: Implement the auth plug**

`lib/requestmythos_web/plugs/proxy_auth.ex`:

```elixir
defmodule RequestmythosWeb.Plugs.ProxyAuth do
  import Plug.Conn
  alias Requestmythos.{ProxyTokens, Budget, Catalog, Accounts}

  def init(opts), do: opts

  def call(conn, _opts) do
    with {:ok, raw} <- extract_token(conn),
         {:ok, token} <- ProxyTokens.authenticate(raw),
         alloc <- Requestmythos.Repo.get!(Budget.Allocation, token.allocation_id),
         :ok <- check_active(alloc),
         :ok <- check_remaining(alloc) do
      ProxyTokens.touch(token)
      model = Catalog.get_model!(alloc.model_id)
      org = Accounts.get_org!(alloc.org_id)
      assign(conn, :proxy_ctx, %{token: token, allocation: alloc, model: model, org: org})
    else
      {:error, reason} -> halt_json(conn, status_for(reason), reason)
    end
  end

  defp extract_token(conn) do
    header =
      get_req_header(conn, "x-api-key") ++ (get_req_header(conn, "authorization") |> Enum.map(&String.replace_prefix(&1, "Bearer ", "")))

    case header do
      [raw | _] when is_binary(raw) and raw != "" -> {:ok, raw}
      _ -> {:error, :missing_token}
    end
  end

  defp check_active(%{status: :active}), do: :ok
  defp check_active(%{status: :exhausted}), do: {:error, :exhausted}
  defp check_active(_), do: {:error, :allocation_inactive}

  defp check_remaining(alloc) do
    if Decimal.compare(Budget.allocation_remaining(alloc), Decimal.new(0)) == :gt, do: :ok, else: {:error, :exhausted}
  end

  defp status_for(:missing_token), do: 401
  defp status_for(:invalid_token), do: 401
  defp status_for(:revoked), do: 401
  defp status_for(:exhausted), do: 402
  defp status_for(:allocation_inactive), do: 403
  defp status_for(_), do: 400

  defp halt_json(conn, status, reason) do
    body = Jason.encode!(%{type: "error", error: %{type: to_string(reason), message: error_message(reason)}})
    conn |> put_resp_content_type("application/json") |> send_resp(status, body) |> halt()
  end

  defp error_message(:exhausted), do: "Allocation budget exhausted"
  defp error_message(:invalid_token), do: "Invalid proxy token"
  defp error_message(:revoked), do: "Proxy token revoked"
  defp error_message(:missing_token), do: "Missing proxy token"
  defp error_message(other), do: to_string(other)
end
```

ADD `Accounts.get_org!/1` (`Repo.get!(Org, id)`) to the Accounts context if missing.

- [ ] **Step 4: Implement the controller (non-streaming)**

`lib/requestmythos_web/controllers/proxy_controller.ex`:

```elixir
defmodule RequestmythosWeb.ProxyController do
  use RequestmythosWeb, :controller
  alias Requestmythos.{Vault, Budget, Proxy}

  # Phoenix has already parsed the JSON body into conn.body_params for us; but we
  # also need the raw body to forward verbatim. The proxy pipeline uses a custom
  # body reader that caches the raw body (see router note). Fall back to re-encoding.
  def messages(conn, params) do
    %{allocation: alloc, model: model, org: org} = conn.assigns.proxy_ctx
    {:ok, master_key} = Vault.Store.fetch_decrypted(org)
    raw_body = conn.assigns[:raw_body] || Jason.encode!(params)

    if streaming?(params) do
      Proxy.Streaming.run(conn, raw_body, master_key, alloc, model)   # Task 6
    else
      case Requestmythos.Proxy.Upstream.request("/v1/messages", raw_body, master_key) do
        {:ok, %{status: status, body: body}} ->
          maybe_settle(status, body, alloc, model)
          conn |> put_resp_content_type("application/json") |> send_resp(status, body)

        {:error, _reason} ->
          conn |> put_resp_content_type("application/json") |> send_resp(502, Jason.encode!(%{type: "error", error: %{type: "upstream_error", message: "upstream request failed"}}))
      end
    end
  end

  defp streaming?(params), do: params["stream"] == true

  defp maybe_settle(200, body, alloc, model) do
    with {:ok, %{"usage" => usage}} <- Jason.decode(body) do
      Budget.settle(%{allocation: alloc, model: model, usage: normalize_usage(usage), upstream_request_id: extract_id(body)})
    end
  end

  defp maybe_settle(_status, _body, _alloc, _model), do: :ok

  defp normalize_usage(usage) do
    %{
      input_tokens: usage["input_tokens"] || 0,
      output_tokens: usage["output_tokens"] || 0,
      cache_read_input_tokens: usage["cache_read_input_tokens"] || 0,
      cache_creation_input_tokens: usage["cache_creation_input_tokens"] || 0
    }
  end

  defp extract_id(body) do
    case Jason.decode(body) do
      {:ok, %{"id" => id}} -> id
      _ -> nil
    end
  end
end
```

- [ ] **Step 5: Router — separate proxy pipeline + raw-body cache**

In `router.ex`:

```elixir
pipeline :proxy_api do
  plug :accepts, ["json"]
  plug RequestmythosWeb.Plugs.ProxyAuth
end

scope "/proxy", RequestmythosWeb do
  pipe_through :proxy_api
  post "/v1/messages", ProxyController, :messages
end
```

For verbatim forwarding + correct metering, the JSON body parser must cache the raw body. In `endpoint.ex`, configure `Plug.Parsers` with a `body_reader` that stores the raw body. The simplest robust approach for this phase: add a custom body reader module `RequestmythosWeb.CacheBodyReader` that stores `raw_body` in `conn.assigns`, and pass `body_reader: {RequestmythosWeb.CacheBodyReader, :read_body, []}` to the existing `Plug.Parsers` in `endpoint.ex`. (If wiring the endpoint parser is risky, the controller's `Jason.encode!(params)` fallback is acceptable for v1 since we control the JSON shape — but prefer the raw body to avoid key reordering affecting nothing functional. Document the choice.)

- [ ] **Step 6: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/proxy_controller_test.exs
git add lib/requestmythos_web/plugs/proxy_auth.ex lib/requestmythos_web/controllers/proxy_controller.ex lib/requestmythos_web/router.ex lib/requestmythos/accounts.ex
git commit -m "feat: proxy auth plug + non-streaming forward with settlement"
```

---

## Task 6: Streaming endpoint with live cutoff

**Files:**
- Create: `lib/requestmythos/proxy/streaming.ex`
- Test: append streaming cases to `test/requestmythos_web/proxy_controller_test.exs`

Streaming path: open a chunked response to the client, stream from Anthropic via `Upstream.stream/5`, feed bytes through `SSE` → `Meter`, re-emit each chunk to the client, and when `Meter.decision/1 == :cutoff` halt the upstream and stop. On completion or cutoff, `Budget.settle/1` on `Meter.final_usage/1`.

- [ ] **Step 1: Write failing test (streaming forward + settlement + cutoff)**

Append:

```elixir
test "streaming forward re-emits chunks and settles on final usage", %{conn: conn, bypass: bypass, raw: raw, alloc: alloc} do
  Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
    c = Plug.Conn.put_resp_header(c, "content-type", "text/event-stream")
    c = Plug.Conn.send_chunked(c, 200)
    {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_start","message":{"usage":{"input_tokens":1000000,"output_tokens":1}}}\n\n))
    {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_delta","usage":{"output_tokens":1000000}}\n\n))
    {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_stop"}\n\n))
    c
  end)

  conn =
    conn
    |> put_req_header("x-api-key", raw)
    |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => true})

  assert conn.status == 200
  assert conn.resp_body =~ "message_start"
  fresh = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
  # $10 input + $50 output = $60
  assert Decimal.equal?(fresh.spent_amount, Decimal.new("60"))
end
```

(Also add a cutoff test: an allocation with only ~$15 remaining and an upstream that keeps emitting deltas — assert `spent_amount` lands at/above the remaining and the response stream stopped early. Build it analogously; keep the upstream emitting enough deltas to cross the threshold.)

- [ ] **Step 2: Run, verify fail** — FAIL.

- [ ] **Step 3: Implement streaming**

`lib/requestmythos/proxy/streaming.ex`:

```elixir
defmodule Requestmythos.Proxy.Streaming do
  @moduledoc "Streams an Anthropic response to the client while metering and enforcing the cutoff."
  import Plug.Conn
  alias Requestmythos.Proxy.{Upstream, SSE, Meter}
  alias Requestmythos.Budget

  def run(conn, raw_body, master_key, alloc, model) do
    remaining = Budget.allocation_remaining(alloc)
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

    initial = %{conn: conn, sse: SSE.new(), meter: Meter.new(model, remaining), halted: false}

    final =
      try do
        case Upstream.stream("/v1/messages", raw_body, master_key, initial, &handle/2) do
          {:ok, acc} -> acc
          {:error, _} -> initial
        end
      catch
        {:halt_stream, acc} -> acc
      end

    settle(final, alloc, model)
    final.conn
  end

  defp handle({:status, _s}, acc), do: {:cont, acc}
  defp handle({:headers, _h}, acc), do: {:cont, acc}

  defp handle({:data, bytes}, %{conn: conn, sse: sse, meter: meter} = acc) do
    # re-emit to client
    {:ok, conn} = chunk(conn, bytes)
    {sse, events} = SSE.feed(sse, bytes)
    meter = Enum.reduce(events, meter, &Meter.handle_event(&2, &1))
    acc = %{acc | conn: conn, sse: sse, meter: meter}

    case Meter.decision(meter) do
      :cutoff -> {:halt, %{acc | halted: true}}   # aborts upstream (Task 4 stream contract)
      :continue -> {:cont, acc}
    end
  end

  defp settle(%{meter: meter}, alloc, model) do
    usage = Meter.final_usage(meter)
    if usage.input_tokens > 0 or usage.output_tokens > 0 do
      Budget.settle(%{allocation: alloc, model: model, usage: usage, upstream_request_id: nil})
    end
  end
end
```

NOTE: align the `{:halt, acc}` mechanism with the actual Finch API chosen in Task 4 (`stream_while/5` native halt vs `stream/5` + throw/catch). The `try/catch {:halt_stream, acc}` here pairs with the Task 4 `throw`. If you used `Finch.stream_while/5`, return `{:halt, acc}` directly from `handle/2` and remove the try/catch.

- [ ] **Step 4: Test + full suite + strict compile + commit**

```bash
mise exec -- mix test test/requestmythos_web/proxy_controller_test.exs
mise exec -- mix test
mise exec -- mix compile --warnings-as-errors
git add lib/requestmythos/proxy/streaming.ex test/requestmythos_web/proxy_controller_test.exs
git commit -m "feat: streaming proxy with live cost cutoff and settlement"
```

---

## Self-review checklist (before declaring Phase 4 done)

- [ ] `mise exec -- mix test` green; `mise exec -- mix compile --warnings-as-errors` clean.
- [ ] Master key: fetched decrypted only in the forward step, injected as `x-api-key`, NEVER logged, NEVER in the downstream response. (Grep streaming/controller for any log of the key or the ctx.)
- [ ] Allocation is resolved from the TOKEN, never from request body. Model authorization enforced (token's allocation.model vs requested model — add this check if the test surfaces it).
- [ ] Non-streaming settles on Anthropic's reported `usage`; streaming settles on `Meter.final_usage/1`.
- [ ] Cutoff actually stops the upstream and the client stream when running cost ≥ remaining.
- [ ] Error JSON shapes: 401 (missing/invalid/revoked), 402 (exhausted), 403 (inactive/model mismatch), 502 (upstream).
- [ ] The proxy pipeline does NOT run browser/CSRF plugs.

## Notes for the executor

- Confirm the Finch streaming API version FIRST (Task 4) and make Task 6 consistent with it. This is the one real integration risk; everything else is unit-testable.
- Tests use Bypass (`async: false` for the ones that set the global base-url env). Do not hit real Anthropic in tests.
- Model authorization: the spec says a token is scoped to its allocation's model. If `params["model"]` differs from `alloc.model.slug`, return 403. Add this check in the controller or plug and a test for it.
- Live end-to-end against real Anthropic (real key, real spend) is a separate manual verification (Phase 6 / `/verify`), explicitly out of this phase's automated tests.
