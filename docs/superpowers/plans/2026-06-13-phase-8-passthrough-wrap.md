# Phase 8: Passthrough Mode + `philter wrap` Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development. Checkbox (`- [ ]`) steps. Prefix every mix/elixir command with `mise exec --`. Postgres Docker 127.0.0.1:5433 (postgres/postgres). Never `rm -rf` in-repo; never `git add -A` without a pathspec. End every commit with `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`. Stale-test-DB → `MIX_ENV=test mise exec -- mix ecto.reset`.

**Goal:** A credential-passthrough proxy surface (`/passthrough/v1/*`, dev/localhost-gated) that forwards the client's OWN credential to Anthropic, applying lossless compression + cache-breakpoint injection, plus a `bin/philter wrap` shell shim that launches an agent pointed at it (keeping the agent's own OAuth/key).

**Architecture:** A second proxy surface independent of `ProxyAuth`/vault/budget. `Upstream` gains credential-agnostic variants; `Compressor` gains a lossless-only function; a `PassthroughGate` plug hides the surface in prod; `PassthroughController` forwards an allowlist of the client's headers verbatim + compresses message bodies. `bin/philter` only sets `ANTHROPIC_BASE_URL`.

**Tech Stack:** Elixir 1.20, Phoenix/Plug, Finch (existing `Proxy.Upstream`), Jason, Bypass (test), POSIX shell.

**Reference spec:** `docs/superpowers/specs/2026-06-13-passthrough-wrap-design.md`.

**Builds on:** Phase 4 (`Proxy.Upstream`, `Proxy.Streaming` pattern), Phase 4b (`Proxy.CacheOptimizer`), Phase 7 (`Proxy.Compressor`).

**Security note for the executor:** passthrough forwards arbitrary client credentials to Anthropic — that's why it's gated OFF in prod and intended for localhost/dev. The forwarded credential must NEVER be logged.

---

## Task 1: Upstream credential-agnostic variants

**Files:**
- Modify: `lib/requestmythos/proxy/upstream.ex`
- Test: `test/requestmythos/proxy/upstream_test.exs` (append)

- [ ] **Step 1: Write failing test**

Append:

```elixir
test "request_with_headers/4 forwards exactly the given headers", %{bypass: bypass} do
  Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
    assert ["Bearer oauth-tok-123"] = Plug.Conn.get_req_header(conn, "authorization")
    assert [] = Plug.Conn.get_req_header(conn, "x-api-key")
    Plug.Conn.resp(conn, 200, ~s({"ok":true}))
  end)

  headers = [{"authorization", "Bearer oauth-tok-123"}, {"content-type", "application/json"}]
  assert {:ok, %{status: 200}} = Requestmythos.Proxy.Upstream.request_with_headers(:post, "/v1/messages", "{}", headers)
end

test "request/3 still injects the master key as x-api-key (regression)", %{bypass: bypass} do
  Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
    assert ["sk-master"] = Plug.Conn.get_req_header(conn, "x-api-key")
    Plug.Conn.resp(conn, 200, "{}")
  end)

  assert {:ok, %{status: 200}} = Requestmythos.Proxy.Upstream.request("/v1/messages", "{}", "sk-master")
end
```

(The `setup` with Bypass already exists in this file from Phase 4.)

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

In `lib/requestmythos/proxy/upstream.ex`, add the generic variants and delegate the existing functions to them:

```elixir
@spec request_with_headers(atom(), String.t(), iodata(), [{String.t(), String.t()}]) ::
        {:ok, %{status: integer(), body: binary()}} | {:error, term()}
def request_with_headers(method, path, body, headers) do
  Finch.build(method, base_url() <> path, headers, body)
  |> Finch.request(Requestmythos.Finch)
  |> case do
    {:ok, %Finch.Response{status: status, body: body}} -> {:ok, %{status: status, body: body}}
    {:error, reason} -> {:error, reason}
  end
end

@spec stream_with_headers(String.t(), iodata(), [{String.t(), String.t()}], acc, (term(), acc -> {:cont, acc} | {:halt, acc})) ::
        {:ok, acc} | {:error, term()}
      when acc: term()
def stream_with_headers(path, body, headers, acc, fun) do
  Finch.build(:post, base_url() <> path, headers, body)
  |> Finch.stream_while(Requestmythos.Finch, acc, fun)
end
```

Then refactor the existing functions to delegate (keep their public signatures + behavior):

```elixir
def request(path, body, master_key), do: request_with_headers(:post, path, body, headers(master_key))
def stream(path, body, master_key, acc, fun), do: stream_with_headers(path, body, headers(master_key), acc, fun)
```

(`headers/1` — the existing private builder of the `x-api-key` + `anthropic-version` + `content-type` list — stays.)

- [ ] **Step 4: Test + full proxy regression + commit**

```bash
mise exec -- mix test test/requestmythos/proxy/upstream_test.exs test/requestmythos_web/proxy_controller_test.exs
git add lib/requestmythos/proxy/upstream.ex test/requestmythos/proxy/upstream_test.exs
git commit -m "feat: credential-agnostic Upstream request/stream variants"
```

---

## Task 2: `Compressor.compress_lossless/1`

**Files:**
- Modify: `lib/requestmythos/proxy/compressor.ex`
- Test: `test/requestmythos/proxy/compressor_test.exs` (append)

Same `tool_result` walk as `compress/1`, but lossless ONLY (ANSI strip + JSON minify), never truncating, returning just the params (no originals).

- [ ] **Step 1: Write failing test**

```elixir
test "compress_lossless strips ANSI + minifies JSON but never truncates" do
  big_json = "{\n  \"k\": \"" <> String.duplicate("v", 8000) <> "\"\n}"
  ansi = "\e[31mred\e[0m"
  msg = %{"role" => "user", "content" => [
    %{"type" => "tool_result", "tool_use_id" => "a", "content" => ansi},
    %{"type" => "tool_result", "tool_use_id" => "j", "content" => big_json}
  ]}
  out = Requestmythos.Proxy.Compressor.compress_lossless(%{"messages" => [msg]})
  [a, j] = get_in(out, ["messages", Access.at(0), "content"])
  assert a["content"] == "red"
  refute j["content"] =~ "[philter: truncated"          # NOT truncated
  assert j["content"] == "{\"k\":\"" <> String.duplicate("v", 8000) <> "\"}"   # minified, intact
end

test "compress_lossless leaves user text/system/model untouched and is total" do
  params = %{"messages" => [%{"role" => "user", "content" => [%{"type" => "text", "text" => String.duplicate("x", 9000)}]}], "system" => "s", "model" => "m"}
  assert Requestmythos.Proxy.Compressor.compress_lossless(params) == params
  assert Requestmythos.Proxy.Compressor.compress_lossless(%{"model" => "m"}) == %{"model" => "m"}
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

In `lib/requestmythos/proxy/compressor.ex`, add a lossless-only public function reusing the existing private `strip_ansi/1` and `minify_json/1`:

```elixir
@spec compress_lossless(map()) :: map()
def compress_lossless(%{"messages" => messages} = params) when is_list(messages) do
  Map.put(params, "messages", Enum.map(messages, &lossless_message/1))
end

def compress_lossless(params), do: params

defp lossless_message(%{"content" => content} = msg) when is_list(content) do
  Map.put(msg, "content", Enum.map(content, &lossless_block/1))
end

defp lossless_message(msg), do: msg

defp lossless_block(%{"type" => "tool_result", "content" => content} = block) when is_binary(content) do
  Map.put(block, "content", content |> strip_ansi() |> minify_json())
end

defp lossless_block(%{"type" => "tool_result", "content" => inner} = block) when is_list(inner) do
  new_inner =
    Enum.map(inner, fn
      %{"type" => "text", "text" => t} = b -> Map.put(b, "text", t |> strip_ansi() |> minify_json())
      b -> b
    end)

  Map.put(block, "content", new_inner)
end

defp lossless_block(block), do: block
```

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos/proxy/compressor_test.exs
git add lib/requestmythos/proxy/compressor.ex test/requestmythos/proxy/compressor_test.exs
git commit -m "feat: Compressor.compress_lossless (no truncation, no originals)"
```

---

## Task 3: Passthrough gate + config

**Files:**
- Create: `lib/requestmythos_web/plugs/passthrough_gate.ex`
- Modify: `config/config.exs`, `config/dev.exs`, `config/test.exs`
- Test: covered by Task 4's controller tests (gate-off case)

- [ ] **Step 1: Config**

In `config/config.exs`: `config :requestmythos, :passthrough_enabled, false`
In `config/dev.exs` and `config/test.exs`: `config :requestmythos, :passthrough_enabled, true`
(Prod inherits the `false` default — passthrough is invisible in prod.)

- [ ] **Step 2: Gate plug**

`lib/requestmythos_web/plugs/passthrough_gate.ex`:

```elixir
defmodule RequestmythosWeb.Plugs.PassthroughGate do
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    if Application.get_env(:requestmythos, :passthrough_enabled, false) do
      conn
    else
      conn |> send_resp(404, "") |> halt()
    end
  end
end
```

- [ ] **Step 3: Commit**

```bash
git add lib/requestmythos_web/plugs/passthrough_gate.ex config/config.exs config/dev.exs config/test.exs
git commit -m "feat: passthrough_enabled gate (off in prod)"
```

---

## Task 4: PassthroughController (messages + count_tokens + catch-all) + routes

**Files:**
- Create: `lib/requestmythos_web/controllers/passthrough_controller.ex`
- Modify: `lib/requestmythos_web/router.ex`
- Test: `test/requestmythos_web/passthrough_controller_test.exs`

- [ ] **Step 1: Write failing test**

`test/requestmythos_web/passthrough_controller_test.exs`:

```elixir
defmodule RequestmythosWeb.PassthroughControllerTest do
  use RequestmythosWeb.ConnCase, async: false

  setup do
    bypass = Bypass.open()
    Application.put_env(:requestmythos, :anthropic_base_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.put_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com") end)
    %{bypass: bypass}
  end

  test "forwards the client's Authorization bearer UNCHANGED and lossless-compresses the body", %{conn: conn, bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      assert ["Bearer my-oauth-token"] = Plug.Conn.get_req_header(c, "authorization")
      {:ok, body, c} = Plug.Conn.read_body(c)
      decoded = Jason.decode!(body)
      tr = decoded["messages"] |> List.first() |> Map.get("content") |> List.first()
      assert tr["content"] == "red"                       # ANSI stripped, not truncated
      Plug.Conn.resp(c, 200, ~s({"id":"m","usage":{"input_tokens":5,"output_tokens":2}}))
    end)

    conn
    |> put_req_header("authorization", "Bearer my-oauth-token")
    |> put_req_header("content-type", "application/json")
    |> post(~p"/passthrough/v1/messages", %{
      "model" => "claude-fable-5",
      "stream" => false,
      "messages" => [%{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => "\e[31mred\e[0m"}]}]
    })
    |> json_response(200)
  end

  test "count_tokens is forwarded", %{conn: conn, bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages/count_tokens", fn c ->
      Plug.Conn.resp(c, 200, ~s({"input_tokens":42}))
    end)

    assert %{"input_tokens" => 42} =
             conn
             |> put_req_header("authorization", "Bearer t")
             |> post(~p"/passthrough/v1/messages/count_tokens", %{"model" => "claude-fable-5", "messages" => []})
             |> json_response(200)
  end

  test "gate off → 404", %{conn: conn} do
    Application.put_env(:requestmythos, :passthrough_enabled, false)
    on_exit(fn -> Application.put_env(:requestmythos, :passthrough_enabled, true) end)
    conn = post(conn, ~p"/passthrough/v1/messages", %{"model" => "m", "messages" => []})
    assert conn.status == 404
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Controller**

`lib/requestmythos_web/controllers/passthrough_controller.ex`:

```elixir
defmodule RequestmythosWeb.PassthroughController do
  use RequestmythosWeb, :controller
  require Logger
  alias Requestmythos.Proxy.{Upstream, CacheOptimizer, Compressor}

  @forward_headers ~w(authorization x-api-key anthropic-version anthropic-beta content-type accept)

  def messages(conn, params) do
    headers = forwarded_headers(conn)
    pre = byte_size(Jason.encode!(params))
    optimized = params |> CacheOptimizer.optimize() |> Compressor.compress_lossless()
    body = Jason.encode!(optimized)
    post = byte_size(body)

    if optimized["stream"] == true do
      RequestmythosWeb.PassthroughStreaming.run(conn, body, headers)  # Task 5
    else
      case Upstream.request_with_headers(:post, "/v1/messages", body, headers) do
        {:ok, %{status: status, body: resp}} ->
          log_usage(optimized["model"], resp, pre, post)
          conn |> put_resp_content_type("application/json") |> send_resp(status, resp)

        {:error, _} ->
          send_error(conn)
      end
    end
  end

  def count_tokens(conn, params) do
    headers = forwarded_headers(conn)
    body = params |> Compressor.compress_lossless() |> Jason.encode!()

    case Upstream.request_with_headers(:post, "/v1/messages/count_tokens", body, headers) do
      {:ok, %{status: status, body: resp}} -> conn |> put_resp_content_type("application/json") |> send_resp(status, resp)
      {:error, _} -> send_error(conn)
    end
  end

  # Catch-all: transparent forward for other /v1/* endpoints (no body transform).
  def forward(conn, _params) do
    headers = forwarded_headers(conn)
    path = "/" <> Enum.join(tl(conn.path_info), "/")   # drop "passthrough" → "/v1/..."
    method = conn.method |> String.downcase() |> String.to_existing_atom()
    body = if conn.method == "POST", do: Jason.encode!(conn.body_params), else: ""

    case Upstream.request_with_headers(method, path, body, headers) do
      {:ok, %{status: status, body: resp}} -> conn |> put_resp_content_type("application/json") |> send_resp(status, resp)
      {:error, _} -> send_error(conn)
    end
  end

  defp forwarded_headers(conn) do
    Enum.filter(conn.req_headers, fn {k, _v} -> k in @forward_headers end)
  end

  defp log_usage(model, resp, pre, post) do
    usage = case Jason.decode(resp) do
      {:ok, %{"usage" => u}} -> u
      _ -> %{}
    end

    :telemetry.execute([:requestmythos, :passthrough, :usage], %{pre_bytes: pre, post_bytes: post}, %{model: model, usage: usage})
    Logger.info("passthrough model=#{model} pre_bytes=#{pre} post_bytes=#{post} usage=#{inspect(usage)}")
  end

  defp send_error(conn) do
    conn |> put_resp_content_type("application/json") |> send_resp(502, Jason.encode!(%{type: "error", error: %{type: "upstream_error", message: "upstream request failed"}}))
  end
end
```

- [ ] **Step 4: Routes**

In `router.ex`:

```elixir
pipeline :passthrough do
  plug RequestmythosWeb.Plugs.PassthroughGate
end

scope "/passthrough", RequestmythosWeb do
  pipe_through :passthrough
  post "/v1/messages", PassthroughController, :messages
  post "/v1/messages/count_tokens", PassthroughController, :count_tokens
  match :*, "/v1/*path", PassthroughController, :forward
end
```

(Order matters: specific `messages`/`count_tokens` routes BEFORE the `match :*` catch-all.)

- [ ] **Step 5: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/passthrough_controller_test.exs
git add lib/requestmythos_web/controllers/passthrough_controller.ex lib/requestmythos_web/router.ex test/requestmythos_web/passthrough_controller_test.exs
git commit -m "feat: passthrough controller (forward client creds + lossless compress)"
```

---

## Task 5: Passthrough streaming relay

**Files:**
- Create: `lib/requestmythos_web/controllers/passthrough_streaming.ex`
- Test: append to `test/requestmythos_web/passthrough_controller_test.exs`

A simple relay: open a chunked response with the upstream status, forward bytes, no cutoff/metering (passthrough has no budget). Handles client disconnect by halting.

- [ ] **Step 1: Write failing test**

```elixir
test "streaming passthrough relays chunks and forwards the client credential", %{conn: conn, bypass: bypass} do
  Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
    assert ["Bearer s"] = Plug.Conn.get_req_header(c, "authorization")
    c = Plug.Conn.send_chunked(c, 200)
    {:ok, c} = Plug.Conn.chunk(c, "data: {\"type\":\"message_start\"}\n\n")
    {:ok, c} = Plug.Conn.chunk(c, "data: {\"type\":\"message_stop\"}\n\n")
    c
  end)

  conn =
    conn
    |> put_req_header("authorization", "Bearer s")
    |> post(~p"/passthrough/v1/messages", %{"model" => "claude-fable-5", "stream" => true, "messages" => []})

  assert conn.status == 200
  assert conn.resp_body =~ "message_start"
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement**

`lib/requestmythos_web/controllers/passthrough_streaming.ex`:

```elixir
defmodule RequestmythosWeb.PassthroughStreaming do
  @moduledoc "Relays an Anthropic streaming response in passthrough mode (no cutoff, no budget)."
  import Plug.Conn
  alias Requestmythos.Proxy.Upstream

  def run(conn, body, headers) do
    initial = %{conn: put_resp_content_type(conn, "text/event-stream"), status: 200, open: false}

    final =
      case Upstream.stream_with_headers("/v1/messages", body, headers, initial, &handle/2) do
        {:ok, acc} -> acc
        {:error, _reason, acc} -> acc
      end

    final.conn
  end

  defp handle({:status, s}, acc), do: {:cont, %{acc | status: s}}

  defp handle({:headers, _h}, %{open: false} = acc), do: {:cont, open(acc)}
  defp handle({:headers, _h}, acc), do: {:cont, acc}

  defp handle({:data, bytes}, %{open: false} = acc), do: do_data(bytes, open(acc))
  defp handle({:data, bytes}, acc), do: do_data(bytes, acc)

  defp open(%{conn: conn, status: status} = acc), do: %{acc | conn: send_chunked(conn, status), open: true}

  defp do_data(bytes, %{conn: conn} = acc) do
    case chunk(conn, bytes) do
      {:ok, conn} -> {:cont, %{acc | conn: conn}}
      {:error, _} -> {:halt, acc}
    end
  end
end
```

- [ ] **Step 4: Test + commit**

```bash
mise exec -- mix test test/requestmythos_web/passthrough_controller_test.exs
git add lib/requestmythos_web/controllers/passthrough_streaming.ex test/requestmythos_web/passthrough_controller_test.exs
git commit -m "feat: passthrough streaming relay"
```

---

## Task 6: `bin/philter` wrap shim

**Files:**
- Create: `bin/philter`
- Test: `test/philter_cli_test.exs`

- [ ] **Step 1: Write failing test**

`test/philter_cli_test.exs`:

```elixir
defmodule PhilterCliTest do
  use ExUnit.Case, async: true

  @script Path.expand("../bin/philter", __DIR__)

  test "wrap sets ANTHROPIC_BASE_URL to <PHILTER_URL>/passthrough and execs the command" do
    {out, 0} = System.cmd(@script, ["wrap", "printenv", "ANTHROPIC_BASE_URL"], env: [{"PHILTER_URL", "http://example:9999"}])
    assert String.trim(out) == "http://example:9999/passthrough"
  end

  test "wrap defaults PHILTER_URL to localhost:4000" do
    {out, 0} = System.cmd(@script, ["wrap", "printenv", "ANTHROPIC_BASE_URL"], env: [{"PHILTER_URL", ""}])
    assert String.trim(out) == "http://localhost:4000/passthrough"
  end

  test "wrap does NOT set ANTHROPIC_API_KEY (keeps the agent's own auth)" do
    # printenv exits 1 when the var is unset; capture via sh -c
    {out, _} = System.cmd(@script, ["wrap", "sh", "-c", "echo key=${ANTHROPIC_API_KEY:-unset}"], env: [{"ANTHROPIC_API_KEY", ""}])
    assert String.trim(out) == "key=unset"
  end

  test "help prints usage" do
    {out, _} = System.cmd(@script, ["help"], stderr_to_stdout: true)
    assert out =~ "philter wrap"
  end
end
```

- [ ] **Step 2: Run, verify fail.**

- [ ] **Step 3: Implement the shim**

`bin/philter`:

```bash
#!/usr/bin/env bash
set -euo pipefail

PHILTER_URL="${PHILTER_URL:-}"
[ -n "$PHILTER_URL" ] || PHILTER_URL="http://localhost:4000"

cmd="${1:-help}"

case "$cmd" in
  wrap)
    shift
    if [ "$#" -lt 1 ]; then
      echo "usage: philter wrap <command> [args...]" >&2
      exit 2
    fi
    export ANTHROPIC_BASE_URL="${PHILTER_URL%/}/passthrough"
    exec "$@"
    ;;
  help|-h|--help)
    cat >&2 <<'EOF'
philter — route an agent through a philter passthrough proxy

  philter wrap <command> [args...]
      Run <command> with ANTHROPIC_BASE_URL pointed at $PHILTER_URL/passthrough.
      Your agent keeps its own auth (OAuth/API key) — philter only redirects the base URL.

Environment:
  PHILTER_URL   philter base URL (default: http://localhost:4000)

Example:
  PHILTER_URL=http://localhost:4000 philter wrap claude
EOF
    ;;
  *)
    echo "philter: unknown command '$cmd' (try 'philter help')" >&2
    exit 2
    ;;
esac
```

- [ ] **Step 4: Make executable, test, full suite, strict compile, commit**

```bash
chmod +x bin/philter
mise exec -- mix test test/philter_cli_test.exs
mise exec -- mix test
mise exec -- mix compile --warnings-as-errors
git add bin/philter test/philter_cli_test.exs
git commit -m "feat: bin/philter wrap shim"
```

---

## Self-review checklist

- [ ] `mise exec -- mix test` green; `mise exec -- mix compile --warnings-as-errors` clean.
- [ ] Passthrough forwards the client's credential UNCHANGED (no master-key swap, no `rmp_` requirement); credential never logged.
- [ ] `compress_lossless` never truncates and emits no originals; user prompt/system/model untouched.
- [ ] Gate OFF in prod (config default false); ON in dev/test. Gate-off → 404.
- [ ] Existing budget-path proxy tests (Phase 4/4b/7) still green (Upstream refactor preserved behavior).
- [ ] `bin/philter wrap` sets only `ANTHROPIC_BASE_URL`, defaults to localhost:4000, never sets `ANTHROPIC_API_KEY`.

## Notes for the executor

- `conn.req_headers` keys are already lowercased by Plug — the allowlist compares lowercase.
- The catch-all `match :*, "/v1/*path"` MUST come after the specific routes. `String.to_existing_atom` on the method is safe (GET/POST/etc are existing atoms in Plug).
- Bypass tests that set `:anthropic_base_url` are `async: false` and restore it.
- Do NOT log the forwarded credential. `log_usage` logs only model + byte sizes + Anthropic usage (no headers).
- This surface is intentionally dev/localhost-only; do not add it to `fly.toml`/prod config.
