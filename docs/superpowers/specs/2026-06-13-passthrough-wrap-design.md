# Passthrough Mode + `philter wrap` Design

**Date:** 2026-06-13
**Status:** Approved (design)
**Feature:** "Phase 8" — a credential-passthrough proxy mode + a `wrap` launcher, so a user (esp. an OAuth/subscription Claude Code) can route their agent through philter for compression + visibility, without the budget-gating machinery.

## Goal

Let `philter wrap claude` launch Claude Code pointed at philter, where philter
forwards the user's **own** credential unchanged to Anthropic and applies lossless
context compression + cache-breakpoint injection on the way. No `rmp_` token, no org,
no credential swap, no `$` cap. This is the only model compatible with OAuth
subscription auth (which the budget-gated path cannot meter).

## Confirmed decisions

- **Passthrough = lossless compression + cache optimizer only** (NO truncation/CCR —
  those are org-scoped, which passthrough lacks).
- **`wrap` = a zero-dep shell shim** `bin/philter` that sets `ANTHROPIC_BASE_URL` and
  execs the agent; the user's OAuth login is untouched.
- Passthrough forwards the client's original credential headers verbatim.

## Honest caveats (carried into README/spec, not hidden)

1. **OAuth-through-a-proxy may be rejected by Anthropic and/or breach subscription
   ToS.** Subscription OAuth tokens may only be honored from the official client;
   sending them via a third-party base URL can bounce. **Must be verified by trying.**
   Passthrough works regardless for API-key credentials.
2. **Open-relay risk:** passthrough forwards arbitrary client credentials to Anthropic.
   It is **gated by `passthrough_enabled` (default OFF in prod, ON in dev) and meant
   for localhost/dev use only** — never exposed on the public requestmythos.com app.
3. **On a flat-rate subscription, compression saves context-window / rate-limit
   headroom, not `$`.** The `$`-savings story is the API-key/budget-gated path.

## Architecture

A second, independent proxy surface that does NOT touch `ProxyAuth`, the vault, or the
budget. Distinct route prefix and pipeline.

```
Claude Code (its own OAuth/key)
  → philter /passthrough/v1/*   (passthrough_enabled gate; localhost)
      → CacheOptimizer.optimize (cache breakpoints)
      → Compressor.compress_lossless (ANSI strip + JSON minify; NO truncation)
      → forward to api.anthropic.com WITH the client's original cred headers
      → relay response (stream or not); log token counts + pre/post input size
```

### Components & boundaries

- **`Requestmythos.Proxy.Upstream`** — add credential-agnostic variants:
  - `request_with_headers(method, path, body, headers) :: {:ok, %{status, body}} | {:error, term}` (method-first so the catch-all can forward arbitrary verbs)
  - `stream_with_headers(path, body, headers, acc, fun)` (Finch `stream_while`)
  - Refactor the existing `request/3` and `stream/5` to delegate to these with the
    `x-api-key: master_key` header (no behavior change to the budget path).
- **`Requestmythos.Proxy.Compressor`** — add `compress_lossless(params) :: map()`:
  the same `tool_result` walk, applying ONLY the lossless transforms (ANSI strip,
  JSON minify), never truncating and emitting no originals. (Extract the lossless step
  the existing `compress/1` already uses.)
- **`RequestmythosWeb.PassthroughController`** — three actions:
  - `messages/2` (`POST /passthrough/v1/messages`): forward-with-compression. If
    `stream == true`, relay the stream; else single forward. Logs usage.
  - `count_tokens/2` (`POST /passthrough/v1/messages/count_tokens`): apply the same
    body compression, forward, return verbatim.
  - `forward/2` (catch-all `GET|POST /passthrough/v1/*`): transparent forward, NO body
    transform, for endpoints like `/v1/models`.
- **`RequestmythosWeb.Plugs.PassthroughGate`** — halts with 404 unless
  `Application.get_env(:requestmythos, :passthrough_enabled)` is true. Keeps the
  surface invisible in prod.
- **Header forwarding** — an allowlist built from the incoming `conn.req_headers`:
  `authorization`, `x-api-key`, `anthropic-version`, `anthropic-beta`, `content-type`,
  `accept`. NEVER forward `host`/connection-level headers (Finch sets its own). The
  client's credential is thus passed through unchanged; philter adds nothing of its own.
- **`bin/philter`** (POSIX shell shim):
  - `philter wrap <cmd> [args...]` → `export ANTHROPIC_BASE_URL="${PHILTER_URL:-http://localhost:4000}/passthrough"`, then `exec "$cmd" "$@"`.
  - `philter help` / no args → usage.
  - Reads `PHILTER_URL` from env (default `http://localhost:4000`). Does NOT set/alter
    `ANTHROPIC_API_KEY` (the agent keeps its own OAuth/key).

### Usage logging

No content stored. On each `messages` response, emit a telemetry event
`[:requestmythos, :passthrough, :usage]` and a `Logger.info` with: model,
`input_tokens`/`output_tokens`/cache classes (from Anthropic's reported `usage`), and
`pre_bytes`/`post_bytes` (request body size before/after compression). Enough for a
"what did compression save" signal without new tables. A richer stats view is future
work (YAGNI).

## Data flow (non-streaming `messages`)

1. Gate passes (dev). Build forwarded header allowlist from `conn.req_headers`.
2. `params = conn.body_params` → `CacheOptimizer.optimize` →
   `Compressor.compress_lossless`. `pre_bytes`/`post_bytes` measured around it.
3. `Upstream.request_with_headers("/v1/messages", Jason.encode!(params), headers)`.
4. Return upstream status + body verbatim. Log usage from the decoded `usage`.

Streaming mirrors this with `stream_with_headers`, re-emitting chunks (no cutoff, no
budget — passthrough has none); usage logging is best-effort from the final
`message_delta`.

## Error handling

- Gate off → 404 (surface invisible).
- Missing client credential → philter does NOT inject one; Anthropic returns 401 and
  philter relays it verbatim (the user sees Anthropic's own auth error).
- Upstream/network error → 502 with a JSON error (no credential in the body).
- Compressor is total (already hardened); malformed bodies pass through.
- The forwarded credential is never logged (allowlist headers are forwarded, not logged).

## Testing (TDD)

- **Upstream variants:** `request_with_headers` sends exactly the given headers
  (Bypass asserts the forwarded `authorization`/`x-api-key`); existing `request/3`
  still injects the master key (regression).
- **Compressor.compress_lossless:** ANSI stripped, valid JSON minified, large blocks
  NOT truncated (no `[philter: truncated` marker), no originals emitted, user
  text/system/model untouched.
- **PassthroughController:** forwards the client's `authorization` bearer UNCHANGED to
  Anthropic (Bypass asserts); applies lossless compression to the body; `count_tokens`
  forwarded; catch-all forwards verbatim; usage logged. Gate off → 404.
- **Header hygiene:** `host` not forwarded; only the allowlist forwarded.
- **`bin/philter`:** `philter wrap printenv ANTHROPIC_BASE_URL` prints
  `http://localhost:4000/passthrough` (and respects `PHILTER_URL`); does not set
  `ANTHROPIC_API_KEY`.

## Out of scope (v1, YAGNI)

- Truncation/CCR in passthrough (org-scoped; stays in the budget path).
- A stats dashboard/table for passthrough usage (telemetry + logs only).
- Escript packaging of `philter` (shell shim v1; escript later if wanted).
- Exposing passthrough on the public deployment (intentionally dev/localhost-only).
- Cutoff/metering on passthrough streams (passthrough has no budget).
