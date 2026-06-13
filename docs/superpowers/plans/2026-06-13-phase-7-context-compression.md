# Phase 7: Context Compression + CCR Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development. Checkbox (`- [ ]`) steps. Prefix every mix/elixir command with `mise exec --`. Postgres Docker 127.0.0.1:5433 (postgres/postgres). Never `rm -rf` in-repo; never `git add -A` without a pathspec. End every commit with `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`. Stale-test-DB → `MIX_ENV=test mise exec -- mix ecto.reset`.

**Goal:** Opt-in, per-org "headroom-style" context compression in the proxy: compress large `tool_result` content before forwarding to Anthropic (fewer input tokens → less spend), keep originals recoverable, and resolve a `philter_retrieve` tool server-side (true CCR) on non-streaming requests.

**Architecture:** A pure `Proxy.Compressor` rewrites large `tool_result` blocks (lossless transforms + bounded truncation with a marker) and emits the originals; `Proxy.CCR` stores them Cloak-encrypted + TTL'd; for non-streaming requests the controller injects a `philter_retrieve` tool and `Proxy.RetrieveLoop` resolves retrieve tool_uses server-side (≤4 round-trips, each metered + settled). Gated by a per-org `context_compression` flag; off = byte-identical to today. Streaming gets compression only (no tool/loop).

**Tech Stack:** Elixir 1.20, Phoenix, Ecto/Postgres, Cloak (reuse `Requestmythos.Encrypted.Binary`), Jason, Finch (existing `Proxy.Upstream`), Bypass (test).

**Reference spec:** `docs/superpowers/specs/2026-06-13-context-compression-ccr-design.md`.

**Builds on:** Phase 2 (`Requestmythos.Encrypted.Binary`, Cloak vault), Phase 3 (`Budget.settle/1`, `Budget.allocation_remaining/1`), Phase 4 (`Proxy.Upstream.request/3`, `ProxyController`, `proxy_ctx`), Phase 4b (`Proxy.CacheOptimizer`, the per-org-flag pattern), Phase 5 (`AdminLive` toggle pattern).

---

## Task 1: CCR store (`ccr_blobs`, encrypted, TTL'd, org-scoped)

**Files:**
- Create: `lib/requestmythos/proxy/ccr/blob.ex`, `lib/requestmythos/proxy/ccr.ex`
- Migration
- Test: `test/requestmythos/proxy/ccr_test.exs`

- [ ] **Step 1: Write failing test**

`test/requestmythos/proxy/ccr_test.exs`:

```elixir
defmodule Requestmythos.Proxy.CCRTest do
  use Requestmythos.DataCase, async: true
  alias Requestmythos.Proxy.CCR
  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  setup do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    {:ok, %{org: other}} = Accounts.create_org_with_owner(%{name: "Other"}, user_fixture())
    %{org: org, other: other}
  end

  test "store_many then fetch round-trips, scoped to org, ciphertext at rest", %{org: org} do
    :ok = CCR.store_many(org, [%{id: "abc123", content: "the full original"}])
    assert {:ok, "the full original"} = CCR.fetch(org, "abc123")
    %{rows: [[raw]]} = Requestmythos.Repo.query!("SELECT content FROM ccr_blobs WHERE id = $1", ["abc123"])
    refute String.contains?(raw, "the full original")
  end

  test "fetch is org-scoped (other org cannot read)", %{org: org, other: other} do
    :ok = CCR.store_many(org, [%{id: "xy", content: "secret tool output"}])
    assert CCR.fetch(other, "xy") == {:error, :not_found}
  end

  test "fetch returns :not_found for unknown id", %{org: org} do
    assert CCR.fetch(org, "nope") == {:error, :not_found}
  end

  test "expired blobs are not returned and purge removes them", %{org: org} do
    :ok = CCR.store_many(org, [%{id: "old", content: "stale"}])
    past = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.add(60, :second)
    assert {:error, :expired} = CCR.fetch(org, "old", past)   # check "now" in the future
    assert CCR.purge_expired(past) >= 1
    assert CCR.fetch(org, "old") == {:error, :not_found}
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_ccr_blobs`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateCcrBlobs do
  use Ecto.Migration

  def change do
    create table(:ccr_blobs, primary_key: false) do
      add :id, :string, primary_key: true
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :content, :binary, null: false        # Cloak ciphertext
      add :byte_size, :integer, null: false
      add :expires_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:ccr_blobs, [:org_id, :id])
    create index(:ccr_blobs, [:expires_at])
  end
end
```

- [ ] **Step 4: Schema**

`lib/requestmythos/proxy/ccr/blob.ex`:

```elixir
defmodule Requestmythos.Proxy.CCR.Blob do
  use Ecto.Schema
  import Ecto.Changeset
  alias Requestmythos.Accounts.Org

  @primary_key {:id, :string, autogenerate: false}
  schema "ccr_blobs" do
    field :content, Requestmythos.Encrypted.Binary, redact: true
    field :byte_size, :integer
    field :expires_at, :utc_datetime
    belongs_to :org, Org, define_field: true
    timestamps(type: :utc_datetime, updated_at: false)
  end

  @doc false
  def changeset(blob, attrs) do
    blob
    |> cast(attrs, [:id, :org_id, :content, :byte_size, :expires_at])
    |> validate_required([:id, :org_id, :content, :byte_size, :expires_at])
    |> unique_constraint(:id, name: "ccr_blobs_pkey")
  end
end
```

(NOTE: `belongs_to :org` with a string primary key on the schema needs care — `org_id` is a normal `:id`. The `belongs_to` defines `org_id`; keep `@primary_key` as the string `:id`. If Ecto complains about the association + custom pk, drop `belongs_to` and use a plain `field :org_id, :id` + `cast`/`validate_required` — the queries below only need `org_id`, not the assoc.)

- [ ] **Step 5: Context**

`lib/requestmythos/proxy/ccr.ex`:

```elixir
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
      |> Blob.changeset(%{id: id, org_id: org_id, content: content, byte_size: byte_size(content), expires_at: exp})
      |> Repo.insert!(on_conflict: :nothing, conflict_target: :id)
    end)

    :ok
  end

  @spec fetch(Org.t(), String.t(), DateTime.t()) :: {:ok, binary()} | {:error, :not_found | :expired}
  def fetch(%Org{id: org_id}, id, now \\ nil) do
    now = now || DateTime.utc_now()

    case Repo.one(from b in Blob, where: b.id == ^id and b.org_id == ^org_id) do
      nil -> {:error, :not_found}
      %Blob{expires_at: exp, content: content} ->
        if DateTime.compare(exp, now) == :lt, do: {:error, :expired}, else: {:ok, content}
    end
  end

  @spec purge_expired(DateTime.t()) :: non_neg_integer()
  def purge_expired(now \\ nil) do
    now = now || DateTime.utc_now()
    {count, _} = Repo.delete_all(from b in Blob, where: b.expires_at < ^now)
    count
  end
end
```

- [ ] **Step 6: Migrate + test + commit**

```bash
mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/proxy/ccr_test.exs
git add lib/requestmythos/proxy/ccr.ex lib/requestmythos/proxy/ccr/ priv/repo/migrations test/requestmythos/proxy/ccr_test.exs
git commit -m "feat: CCR store for compressed-block originals (encrypted, TTL'd, org-scoped)"
```

---

## Task 2: Compressor (pure) — lossless + truncation + retrieve tool

**Files:**
- Create: `lib/requestmythos/proxy/compressor.ex`
- Test: `test/requestmythos/proxy/compressor_test.exs`

Targets `tool_result` blocks ONLY (clearly context, not the user's prompt). Lossless = strip ANSI + minify valid JSON. Truncate over threshold with a marker; emit originals.

- [ ] **Step 1: Write failing test**

`test/requestmythos/proxy/compressor_test.exs`:

```elixir
defmodule Requestmythos.Proxy.CompressorTest do
  use ExUnit.Case, async: true
  alias Requestmythos.Proxy.Compressor

  defp big(n), do: String.duplicate("x", n)

  test "truncates a large tool_result string and emits the original" do
    msg = %{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t1", "content" => big(10_000)}]}
    params = %{"messages" => [msg]}
    {out, originals} = Compressor.compress(params)
    [%{"content" => new_content}] = get_in(out, ["messages", Access.at(0), "content"])
    assert new_content =~ "[philter: truncated"
    assert String.length(new_content) < 10_000
    assert [%{id: id, content: orig}] = originals
    assert byte_size(orig) == 10_000
    assert new_content =~ id
  end

  test "small tool_result is left untouched, no original emitted" do
    msg = %{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t1", "content" => "small"}]}
    {out, originals} = Compressor.compress(%{"messages" => [msg]})
    assert out == %{"messages" => [msg]}
    assert originals == []
  end

  test "strips ANSI and minifies valid JSON losslessly (under threshold)" do
    json = "{\n  \"a\":   1,\n  \"b\": 2\n}"
    ansi = "\e[31mred\e[0m"
    msg = %{"role" => "user", "content" => [
      %{"type" => "tool_result", "tool_use_id" => "j", "content" => json},
      %{"type" => "tool_result", "tool_use_id" => "a", "content" => ansi}
    ]}
    {out, _} = Compressor.compress(%{"messages" => [msg]})
    [jb, ab] = get_in(out, ["messages", Access.at(0), "content"])
    assert jb["content"] == "{\"a\":1,\"b\":2}"
    assert ab["content"] == "red"
  end

  test "never touches the user's text blocks or system/model" do
    msg = %{"role" => "user", "content" => [%{"type" => "text", "text" => big(10_000)}]}
    params = %{"messages" => [msg], "system" => big(10_000), "model" => "claude-fable-5"}
    {out, originals} = Compressor.compress(params)
    assert out == params
    assert originals == []
  end

  test "is total: missing/malformed messages pass through" do
    assert Compressor.compress(%{"model" => "x"}) == {%{"model" => "x"}, []}
    assert Compressor.compress(%{"messages" => "nope"}) == {%{"messages" => "nope"}, []}
  end

  test "retrieve_tool/0 has the philter_retrieve shape" do
    t = Compressor.retrieve_tool()
    assert t["name"] == "philter_retrieve"
    assert t["input_schema"]["required"] == ["id"]
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

`lib/requestmythos/proxy/compressor.ex`:

```elixir
defmodule Requestmythos.Proxy.Compressor do
  @moduledoc """
  Headroom-style context compression (reimplemented in Elixir). Rewrites large
  `tool_result` blocks in a request: lossless transforms (ANSI strip, JSON minify)
  plus bounded truncation with a `philter_retrieve` marker, emitting the originals
  for the CCR store. Pure and total: never touches the user's prompt, `system`,
  `model`, or response content.
  """
  @threshold 4096
  @head 1024
  @tail 512

  @type original :: %{id: String.t(), content: binary()}

  @spec compress(map()) :: {map(), [original()]}
  def compress(%{"messages" => messages} = params) when is_list(messages) do
    {new_messages, originals} = Enum.map_reduce(messages, [], &compress_message/2)
    {Map.put(params, "messages", new_messages), Enum.reverse(originals)}
  end

  def compress(params), do: {params, []}

  @spec retrieve_tool() :: map()
  def retrieve_tool do
    %{
      "name" => "philter_retrieve",
      "description" =>
        "Retrieve the full original content of a block the proxy truncated. " <>
          "Pass the id shown in a '[philter: truncated ...]' marker.",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{"id" => %{"type" => "string", "description" => "id from the truncation marker"}},
        "required" => ["id"]
      }
    }
  end

  # --- message/block walking (tool_result only) ---

  defp compress_message(%{"content" => content} = msg, acc) when is_list(content) do
    {new_content, acc} = Enum.map_reduce(content, acc, &compress_block/2)
    {Map.put(msg, "content", new_content), acc}
  end

  defp compress_message(msg, acc), do: {msg, acc}

  # tool_result with a string content
  defp compress_block(%{"type" => "tool_result", "content" => content} = block, acc) when is_binary(content) do
    {new_text, maybe_original} = transform_text(content)
    {Map.put(block, "content", new_text), prepend(maybe_original, acc)}
  end

  # tool_result whose content is a list of inner blocks (text blocks)
  defp compress_block(%{"type" => "tool_result", "content" => inner} = block, acc) when is_list(inner) do
    {new_inner, acc} =
      Enum.map_reduce(inner, acc, fn
        %{"type" => "text", "text" => t} = b, a ->
          {new_t, maybe_original} = transform_text(t)
          {Map.put(b, "text", new_t), prepend(maybe_original, a)}

        b, a ->
          {b, a}
      end)

    {Map.put(block, "content", new_inner), acc}
  end

  defp compress_block(block, acc), do: {block, acc}

  defp prepend(nil, acc), do: acc
  defp prepend(original, acc), do: [original | acc]

  # --- text transforms ---

  defp transform_text(text) do
    lossless = text |> strip_ansi() |> minify_json()

    if String.length(lossless) > @threshold do
      id = :crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false)
      head = String.slice(lossless, 0, @head)
      tail = String.slice(lossless, -@tail, @tail)
      n = String.length(lossless)

      marker =
        "\n…[philter: truncated #{n} chars — call philter_retrieve(id=\"#{id}\") for the full content]…\n"

      {head <> marker <> tail, %{id: id, content: lossless}}
    else
      {lossless, nil}
    end
  end

  @ansi ~r/\e\[[0-9;?]*[ -\/]*[@-~]/
  defp strip_ansi(text), do: Regex.replace(@ansi, text, "")

  defp minify_json(text) do
    case Jason.decode(text) do
      {:ok, term} ->
        case Jason.encode(term) do
          {:ok, compact} -> compact
          _ -> text
        end

      _ ->
        text
    end
  end
end
```

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos/proxy/compressor_test.exs
git add lib/requestmythos/proxy/compressor.ex test/requestmythos/proxy/compressor_test.exs
git commit -m "feat: context compressor (lossless + bounded truncation of tool_results)"
```

---

## Task 3: Per-org `context_compression` flag

**Files:**
- Migration (alter orgs)
- Modify: `lib/requestmythos/accounts/org.ex`, `lib/requestmythos/accounts.ex`
- Test: append to `test/requestmythos/accounts_test.exs`

Mirror the existing `cache_optimization` flag exactly.

- [ ] **Step 1: Write failing test**

```elixir
describe "context_compression flag" do
  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  test "defaults false, toggles" do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    assert org.context_compression == false
    assert {:ok, org2} = Accounts.set_context_compression(org, true)
    assert org2.context_compression == true
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Migration**

```bash
mise exec -- mix ecto.gen.migration add_context_compression_to_orgs
```

```elixir
defmodule Requestmythos.Repo.Migrations.AddContextCompressionToOrgs do
  use Ecto.Migration

  def change do
    alter table(:orgs) do
      add :context_compression, :boolean, null: false, default: false
    end
  end
end
```

- [ ] **Step 4: Schema + context**

In `org.ex` add `field :context_compression, :boolean, default: false` and:

```elixir
def context_compression_changeset(org, attrs) do
  cast(org, attrs, [:context_compression])
end
```

In `accounts.ex`:

```elixir
@spec set_context_compression(Org.t(), boolean()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
def set_context_compression(%Org{} = org, enabled) when is_boolean(enabled) do
  org |> Org.context_compression_changeset(%{context_compression: enabled}) |> Repo.update()
end
```

- [ ] **Step 5: Migrate + test + commit**

```bash
mise exec -- mix ecto.migrate && mise exec -- mix test test/requestmythos/accounts_test.exs
git add lib/requestmythos/accounts.ex lib/requestmythos/accounts/org.ex priv/repo/migrations test/requestmythos/accounts_test.exs
git commit -m "feat: per-org context_compression flag"
```

---

## Task 4: RetrieveLoop — server-side philter_retrieve resolution (non-streaming)

**Files:**
- Create: `lib/requestmythos/proxy/retrieve_loop.ex`
- Test: `test/requestmythos/proxy/retrieve_loop_test.exs`

Operates on the parsed params MAP (re-encodes per call). Forwards, settles each call, and if the response's only tool_use(s) are `philter_retrieve`, resolves them from CCR, appends the turn, and re-calls — up to `@max_retrieve`, also stopping if the allocation is exhausted.

- [ ] **Step 1: Write failing test (Bypass)**

`test/requestmythos/proxy/retrieve_loop_test.exs`:

```elixir
defmodule Requestmythos.Proxy.RetrieveLoopTest do
  use Requestmythos.DataCase, async: false
  alias Requestmythos.Proxy.{RetrieveLoop, CCR}
  alias Requestmythos.{Accounts, Catalog, Budget}
  import Requestmythos.AccountsFixtures

  setup do
    bypass = Bypass.open()
    Application.put_env(:requestmythos, :anthropic_base_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.put_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com") end)

    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: Date.utc_today(), request_id: nil, expires_at: ~U[2026-12-31 00:00:00Z]})
    %{bypass: bypass, org: org, model: model, alloc: alloc}
  end

  test "resolves a philter_retrieve tool_use from CCR, re-calls, returns the final answer", %{bypass: bypass, org: org, model: model, alloc: alloc} do
    :ok = CCR.store_many(org, [%{id: "blob1", content: "THE FULL ORIGINAL OUTPUT"}])
    agent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Bypass.expect(bypass, "POST", "/v1/messages", fn c ->
      {:ok, body, c} = Plug.Conn.read_body(c)
      n = Agent.get_and_update(counter, &{&1, &1 + 1})
      send(agent, {:call, n, Jason.decode!(body)})

      resp =
        if n == 0 do
          ~s({"stop_reason":"tool_use","content":[{"type":"tool_use","id":"tu1","name":"philter_retrieve","input":{"id":"blob1"}}],"usage":{"input_tokens":100,"output_tokens":10}})
        else
          ~s({"stop_reason":"end_turn","content":[{"type":"text","text":"done"}],"usage":{"input_tokens":200,"output_tokens":20}})
        end

      Plug.Conn.resp(c, 200, resp)
    end)

    params = %{"model" => "f5", "messages" => [%{"role" => "user", "content" => "hi"}], "tools" => [Requestmythos.Proxy.Compressor.retrieve_tool()]}
    assert {:ok, 200, body} = RetrieveLoop.run(org, params, "sk-master", alloc, model)
    assert Jason.decode!(body)["stop_reason"] == "end_turn"

    # second call must carry a tool_result with the retrieved original
    assert_received {:call, 0, _}
    assert_received {:call, 1, second}
    tr = second["messages"] |> List.last() |> Map.get("content") |> List.first()
    assert tr["type"] == "tool_result"
    assert tr["tool_use_id"] == "tu1"
    assert to_string(tr["content"]) =~ "THE FULL ORIGINAL OUTPUT"

    # two Anthropic calls → two ledger debits
    fresh = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
    # call0 $0.0011 + call1 $0.0021 ≈ settled twice; just assert spent > 0
    assert Decimal.compare(fresh.spent_amount, Decimal.new("0")) == :gt
  end

  test "a non-philter tool_use is returned to the client unchanged (no loop)", %{bypass: bypass, org: org, model: model, alloc: alloc} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      Plug.Conn.resp(c, 200, ~s({"stop_reason":"tool_use","content":[{"type":"tool_use","id":"x","name":"get_weather","input":{}}],"usage":{"input_tokens":10,"output_tokens":5}}))
    end)

    params = %{"model" => "f5", "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, 200, body} = RetrieveLoop.run(org, params, "sk-master", alloc, model)
    assert Jason.decode!(body)["content"] |> List.first() |> Map.get("name") == "get_weather"
  end

  test "expired/missing id yields an is_error tool_result, no crash", %{bypass: bypass, org: org, model: model, alloc: alloc} do
    agent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Bypass.expect(bypass, "POST", "/v1/messages", fn c ->
      {:ok, body, c} = Plug.Conn.read_body(c)
      n = Agent.get_and_update(counter, &{&1, &1 + 1})
      send(agent, {:call, n, Jason.decode!(body)})
      resp =
        if n == 0,
          do: ~s({"stop_reason":"tool_use","content":[{"type":"tool_use","id":"tu1","name":"philter_retrieve","input":{"id":"gone"}}],"usage":{"input_tokens":1,"output_tokens":1}}),
          else: ~s({"stop_reason":"end_turn","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":1,"output_tokens":1}})
      Plug.Conn.resp(c, 200, resp)
    end)

    params = %{"model" => "f5", "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, 200, _} = RetrieveLoop.run(org, params, "sk-master", alloc, model)
    assert_received {:call, 1, second}
    tr = second["messages"] |> List.last() |> Map.get("content") |> List.first()
    assert tr["is_error"] == true
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

`lib/requestmythos/proxy/retrieve_loop.ex`:

```elixir
defmodule Requestmythos.Proxy.RetrieveLoop do
  @moduledoc """
  Non-streaming orchestrator that resolves `philter_retrieve` tool calls server-side
  (true CCR). Forwards the request, settles each Anthropic call, and — when the only
  tool_use blocks are `philter_retrieve` — fetches the originals from CCR, appends the
  turn, and re-calls, up to @max_retrieve times (also stopping when the allocation is
  exhausted). Returns {:ok, status, body} or {:error, :upstream}.
  """
  alias Requestmythos.Proxy.{Upstream, CCR}
  alias Requestmythos.Budget

  @max_retrieve 4

  @spec run(Requestmythos.Accounts.Org.t(), map(), String.t(), Budget.Allocation.t(), Requestmythos.Catalog.Model.t()) ::
          {:ok, integer(), binary()} | {:error, :upstream}
  def run(org, params, master_key, alloc, model), do: do_run(org, params, master_key, alloc, model, 0)

  defp do_run(org, params, master_key, alloc, model, count) do
    case Upstream.request("/v1/messages", Jason.encode!(params), master_key) do
      {:ok, %{status: 200, body: resp}} ->
        alloc = settle(resp, alloc, model)
        decoded = Jason.decode(resp)

        cond do
          count >= @max_retrieve -> {:ok, 200, resp}
          match?({:ok, %{}}, decoded) and retrieve_only?(elem(decoded, 1)) and remaining_pos?(alloc) ->
            params = append_retrieve_turn(org, params, elem(decoded, 1))
            do_run(org, params, master_key, alloc, model, count + 1)

          true ->
            {:ok, 200, resp}
        end

      {:ok, %{status: status, body: body}} ->
        {:ok, status, body}

      {:error, _} ->
        {:error, :upstream}
    end
  end

  defp settle(resp, alloc, model) do
    with {:ok, %{"usage" => usage}} <- Jason.decode(resp),
         norm <- normalize_usage(usage),
         true <- norm.input_tokens > 0 or norm.output_tokens > 0,
         {:ok, _entry, alloc2} <- Budget.settle(%{allocation: alloc, model: model, usage: norm, upstream_request_id: nil}) do
      alloc2
    else
      _ -> alloc
    end
  end

  defp normalize_usage(u) do
    %{
      input_tokens: u["input_tokens"] || 0,
      output_tokens: u["output_tokens"] || 0,
      cache_read_input_tokens: u["cache_read_input_tokens"] || 0,
      cache_creation_input_tokens: u["cache_creation_input_tokens"] || 0
    }
  end

  defp remaining_pos?(alloc), do: Decimal.compare(Budget.allocation_remaining(alloc), Decimal.new(0)) == :gt

  defp tool_uses(%{"content" => content}) when is_list(content), do: Enum.filter(content, &(&1["type"] == "tool_use"))
  defp tool_uses(_), do: []

  defp retrieve_only?(decoded) do
    tus = tool_uses(decoded)
    tus != [] and Enum.all?(tus, &(&1["name"] == "philter_retrieve"))
  end

  defp append_retrieve_turn(org, params, decoded) do
    assistant = %{"role" => "assistant", "content" => decoded["content"]}

    results =
      decoded
      |> tool_uses()
      |> Enum.map(fn tu ->
        id = get_in(tu, ["input", "id"])

        case CCR.fetch(org, to_string(id)) do
          {:ok, content} -> %{"type" => "tool_result", "tool_use_id" => tu["id"], "content" => content}
          {:error, _} -> %{"type" => "tool_result", "tool_use_id" => tu["id"], "content" => "content expired or not found", "is_error" => true}
        end
      end)

    user = %{"role" => "user", "content" => results}
    Map.update(params, "messages", [assistant, user], &(&1 ++ [assistant, user]))
  end
end
```

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos/proxy/retrieve_loop_test.exs
git add lib/requestmythos/proxy/retrieve_loop.ex test/requestmythos/proxy/retrieve_loop_test.exs
git commit -m "feat: server-side philter_retrieve loop (true CCR, non-streaming)"
```

---

## Task 5: Wire compression into the proxy controller

**Files:**
- Modify: `lib/requestmythos_web/controllers/proxy_controller.ex`
- Test: append to `test/requestmythos_web/proxy_controller_test.exs`

When `proxy_ctx.org.context_compression` is true: run `Compressor.compress(params)`, `CCR.store_many`, and — for non-streaming — inject the retrieve tool and route through `RetrieveLoop.run`. Streaming: compression applied, NO tool injection, existing streaming path. Flag off: unchanged.

- [ ] **Step 1: Write failing test**

```elixir
test "with context_compression on, a large tool_result is truncated in the forwarded body and retrievable", %{conn: conn, bypass: bypass, raw: raw, org: org} do
  {:ok, _} = Requestmythos.Accounts.set_context_compression(org, true)

  Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
    {:ok, body, c} = Plug.Conn.read_body(c)
    decoded = Jason.decode!(body)
    # the big tool_result is truncated + a philter_retrieve tool was injected
    tr = decoded["messages"] |> List.last() |> Map.get("content") |> List.first()
    assert tr["content"] =~ "[philter: truncated"
    assert Enum.any?(decoded["tools"] || [], &(&1["name"] == "philter_retrieve"))
    Plug.Conn.resp(c, 200, ~s({"stop_reason":"end_turn","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":10,"output_tokens":5}}))
  end)

  big = String.duplicate("y", 9000)
  conn
  |> put_req_header("x-api-key", raw)
  |> post(~p"/proxy/v1/messages", %{
    "model" => "claude-fable-5",
    "stream" => false,
    "messages" => [%{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => big}]}]
  })
end

test "with context_compression OFF, the forwarded tool_result is unchanged", %{conn: conn, bypass: bypass, raw: raw} do
  Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
    {:ok, body, c} = Plug.Conn.read_body(c)
    decoded = Jason.decode!(body)
    tr = decoded["messages"] |> List.last() |> Map.get("content") |> List.first()
    refute tr["content"] =~ "[philter: truncated"
    refute Enum.any?(decoded["tools"] || [], &(&1["name"] == "philter_retrieve"))
    Plug.Conn.resp(c, 200, ~s({"id":"m","usage":{"input_tokens":10,"output_tokens":5}}))
  end)

  big = String.duplicate("y", 9000)
  conn
  |> put_req_header("x-api-key", raw)
  |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false, "messages" => [%{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => big}]}]})
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

In `proxy_controller.ex` `messages/2`, after the cache-optimizer line and before `raw_body = Jason.encode!(params)`:

```elixir
alias Requestmythos.Proxy.{Compressor, CCR, RetrieveLoop}

# ... inside messages/2, after CacheOptimizer step:
{params, compressing?} =
  if org.context_compression do
    {compressed, originals} = Compressor.compress(params)
    CCR.store_many(org, originals)
    {compressed, true}
  else
    {params, false}
  end

streaming? = streaming?(params)

params =
  if compressing? and not streaming?,
    do: Compressor_inject(params),   # see below
    else: params

raw_body = Jason.encode!(params)
```

Define a small private helper rather than calling a non-existent function:

```elixir
defp inject_retrieve_tool(params) do
  tools = Map.get(params, "tools", [])
  Map.put(params, "tools", tools ++ [Requestmythos.Proxy.Compressor.retrieve_tool()])
end
```

(Use `inject_retrieve_tool(params)` above — the `Compressor_inject` token is illustrative; do NOT define a function with that name.)

Then branch the non-streaming send: when `compressing?` is true and not streaming, use the RetrieveLoop instead of the single-call path:

```elixir
cond do
  streaming? ->
    Requestmythos.Proxy.Streaming.run(conn, raw_body, master_key, alloc, model)

  compressing? ->
    case RetrieveLoop.run(org, params, master_key, alloc, model) do
      {:ok, status, body} -> conn |> put_resp_content_type("application/json") |> send_resp(status, body)
      {:error, _} -> conn |> put_resp_content_type("application/json") |> send_resp(502, Jason.encode!(%{type: "error", error: %{type: "upstream_error", message: "upstream request failed"}}))
    end

  true ->
    # existing non-streaming single-call + settle path (UNCHANGED)
    case Requestmythos.Proxy.Upstream.request("/v1/messages", raw_body, master_key) do
      {:ok, %{status: status, body: body}} -> maybe_settle(status, body, alloc, model); conn |> put_resp_content_type("application/json") |> send_resp(status, body)
      {:error, _} -> conn |> put_resp_content_type("application/json") |> send_resp(502, Jason.encode!(%{type: "error", error: %{type: "upstream_error", message: "upstream request failed"}}))
    end
end
```

IMPLEMENTATION NOTE: read the current `messages/2` and integrate cleanly — keep the existing helpers (`maybe_settle/4`, `normalize_usage/1`, `streaming?/1`). RetrieveLoop operates on the `params` MAP (it re-encodes per call), so pass `params` (post-injection) to it, not `raw_body`. For streaming, pass `raw_body` to `Streaming.run` as today. `alloc`/`model`/`org`/`master_key` all come from `conn.assigns.proxy_ctx` + `Vault.Store.fetch_decrypted`.

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/proxy_controller_test.exs
git add lib/requestmythos_web/controllers/proxy_controller.ex test/requestmythos_web/proxy_controller_test.exs
git commit -m "feat: wire context compression + CCR retrieve loop into the proxy"
```

---

## Task 6: Admin toggle for context compression

**Files:**
- Modify: `lib/requestmythos_web/live/admin_live.ex`
- Test: append to `test/requestmythos_web/live/admin_live_test.exs`

Mirror the `toggle_cache_optimization` handler exactly.

- [ ] **Step 1: Write failing test**

```elixir
test "admin can toggle context compression", %{conn: conn, org: org} do
  {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/admin")
  lv |> element("button[phx-click='toggle_context_compression']") |> render_click()
  assert Requestmythos.Repo.get!(Requestmythos.Accounts.Org, org.id).context_compression == true
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

In `admin_live.ex` add a toggle button (`phx-click="toggle_context_compression"`) showing `@org.context_compression`, and the handler (role re-checked like the cache one):

```elixir
def handle_event("toggle_context_compression", _params, socket) do
  if socket.assigns.scope.role in [:owner, :admin] do
    {:ok, org} = Accounts.set_context_compression(socket.assigns.org, !socket.assigns.org.context_compression)
    {:noreply, socket |> assign(org: org) |> put_flash(:info, "Context compression #{if org.context_compression, do: "enabled", else: "disabled"}")}
  else
    {:noreply, put_flash(socket, :error, "Admin access required")}
  end
end
```

Explainer text: "Compress large tool outputs before they reach Claude (fewer input tokens, lower spend). Originals are recoverable via an injected retrieve tool on non-streaming requests."

- [ ] **Step 4: Test + full suite + strict compile + commit**

```bash
mise exec -- mix test test/requestmythos_web/live/admin_live_test.exs
mise exec -- mix test
mise exec -- mix compile --warnings-as-errors
git add lib/requestmythos_web/live/admin_live.ex test/requestmythos_web/live/admin_live_test.exs
git commit -m "feat: admin toggle for context compression"
```

---

## Self-review checklist

- [ ] `mise exec -- mix test` green; `mise exec -- mix compile --warnings-as-errors` clean.
- [ ] Compressor targets `tool_result` only; never touches user prompt/system/model; total on malformed input.
- [ ] CCR content encrypted at rest (raw column ≠ plaintext); fetch org-scoped; TTL enforced.
- [ ] RetrieveLoop bounded at MAX_RETRIEVE; stops when budget exhausted; each call settled; non-philter tool_use passed through; missing id → is_error.
- [ ] Flag off → byte-identical forwarding (no compression, no tool, single call). Streaming → compression only (no tool/loop).
- [ ] Admin toggle owner/admin-gated.
- [ ] Billing unchanged — settlement still on Anthropic-reported usage.

## Notes for the executor

- READ the current `proxy_controller.ex messages/2` before editing — integrate the compression branch without breaking the existing flag-off / streaming / cache-optimizer behavior. All Phase 4/4b proxy tests must stay green.
- RetrieveLoop works on the params MAP; the controller passes the post-injection `params` to it (not `raw_body`).
- Each retrieve round-trip is a real Anthropic call (real cost) — that's why MAX_RETRIEVE + the budget check matter. Tests use Bypass; never hit real Anthropic.
- If `belongs_to :org` on the string-PK `Blob` schema fights Ecto, use a plain `field :org_id, :id` instead (queries only need `org_id`).
