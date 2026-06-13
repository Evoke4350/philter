# Context Compression + CCR (headroom-style) Design

**Date:** 2026-06-13
**Status:** Approved (design)
**Feature:** "Phase 7" — opt-in proxy context compression with reversible CCR retrieval.

## Goal

Make the proxy "wrap Claude like headroom does": compress large content (tool
outputs, logs, RAG chunks) in a request **before forwarding to Anthropic**, cutting
input tokens (and therefore spend), while keeping originals recoverable. Reimplements
the headroom technique (https://github.com/chopratejas/headroom, context-compression
layer) natively in Elixir — no Python, no ML model. Composes with the existing pino
cache optimizer as another opt-in proxy transform stage.

## Confirmed decisions

- **Native Elixir heuristics** (no ML / Python sidecar).
- **Lossless + bounded truncation + reversible retrieval (CCR).**
- **True CCR via an injected `philter_retrieve` tool**: the proxy participates in the
  tool-use loop and resolves retrievals server-side.
- **Streaming = compression-only** (lossless + truncation, no retrieve tool / loop);
  **true-CCR retrieve loop = non-streaming only** in v1.
- **MAX_RETRIEVE = 4** round-trips per client request (bounds spend).
- **CCR originals: Cloak-encrypted, ~1h TTL, DB-backed** (`ccr_blobs`), org-scoped.
- Opt-in per org via a `context_compression` flag (mirrors `cache_optimization`).

## Architecture

Two new transform stages + a store + a retrieve-loop orchestrator, all behind the
per-org flag. Order in the proxy controller (when flag on):

```
parse params
  → CacheOptimizer.optimize (Phase 4b, if cache_optimization on)
  → Compressor.compress       → {compressed_params, originals}
  → CCR.store_many(org, originals)
  → (non-streaming only) inject philter_retrieve tool
  → Jason.encode! → forward
  → (non-streaming) RetrieveLoop.run: forward, resolve philter_retrieve tool_use
       server-side up to MAX_RETRIEVE, settle each call, return final
  → (streaming) existing streaming path (no loop)
```

When the flag is OFF, the proxy behaves exactly as today (no compression, single
forward). All new behavior is additive and gated.

### Components & boundaries

- **`Requestmythos.Proxy.Compressor`** (pure) — `compress(params) :: {map(), [%{id, content}]}`.
  Walks `messages`; transforms **`tool_result` blocks only** (clearly context, not the
  user's query). Per block:
  - *Lossless:* strip ANSI escape sequences; minify embedded JSON **only when the text
    parses as valid JSON and re-encodes** (otherwise leave untouched). No aggressive
    whitespace mangling (would corrupt code/logs).
  - *Bounded truncation:* if a block's text length > `@threshold` (default 4096 chars),
    store the (post-lossless) original and replace the block text with
    `head(@head)` + a marker + `tail(@tail)`:
    `"[philter: truncated {N} chars — call philter_retrieve(id=\"{id}\") for the full content]"`.
    Defaults: head 1024, tail 512 chars. `id` = 8 random url-safe bytes.
  - Returns the rewritten params and the list of `{id, original_content}` to store.
  - NEVER touches the user's prompt text blocks, `system`, `model`, `tools` (other than
    via the separate injection step), or response content.
- **`Requestmythos.Proxy.CCR`** — the originals store over `ccr_blobs`.
  - `store_many(org, originals)` — bulk insert, each with `expires_at = now + @ttl` (1h).
  - `fetch(org, id) :: {:ok, binary} | {:error, :not_found | :expired}` — org-scoped,
    expiry-checked.
  - `purge_expired(now)` — cron-able cleanup (manual/CronCreate later, out of scope to schedule).
  - `content` column is **Cloak-encrypted** (reuse `Requestmythos.Encrypted.Binary`) —
    tool outputs may contain sensitive data.
- **Retrieve-tool injection** (`Compressor.retrieve_tool/0` + a controller helper) —
  appends a `philter_retrieve` tool definition to `params["tools"]` (creating the list
  if absent). Schema: `{id: string}` required. Description tells the model to pass the
  id from a truncation marker. Injected ONLY for non-streaming + flag-on requests.
- **`Requestmythos.Proxy.RetrieveLoop`** — non-streaming orchestrator:
  - Forwards the (compressed, tool-injected) request via `Upstream.request/3`; settles
    each call via `Budget.settle/1` on Anthropic-reported usage.
  - Inspects the response: if `stop_reason == "tool_use"`:
    - If ANY tool_use block is NOT `philter_retrieve` → return the response to the
      client unchanged (the client must run its own tools; graceful degrade — documented).
    - If ALL tool_use blocks are `philter_retrieve` → for each, `CCR.fetch(org, id)`
      and build a `tool_result` block (the original content, or an error string if
      not_found/expired). Append the assistant message + a user message carrying the
      tool_results, then re-call Anthropic. Loop, incrementing count.
  - Stops when `stop_reason != "tool_use"`, after `MAX_RETRIEVE` (4) iterations, or when
    the allocation has no remaining budget (return what we have). Returns the final body.

### Per-org flag + admin toggle

- `orgs.context_compression :boolean, default false` (migration).
- `Accounts.set_context_compression/2`.
- `AdminLive` toggle (mount + event role-gated), with an explainer:
  "Compress large tool outputs before they reach Claude (fewer input tokens, lower
  spend); originals are recoverable via an injected retrieve tool on non-streaming
  requests."

## Data model

```
ccr_blobs
  id           string  pk     # the retrieve id (8 url-safe bytes)
  org_id       bigint  fk → orgs (delete_all), not null
  content      binary  not null   # Cloak ciphertext of the original block
  byte_size    integer not null   # original size, for stats
  inserted_at  utc_datetime not null
  expires_at   utc_datetime not null
index (org_id, id)   # retrieval lookup
index (expires_at)   # purge
```

(Composite natural key would also work; using a surrogate `id` string as PK keeps the
retrieve marker simple. Ensure `id` is unique — generate from 8 random bytes; collision
risk negligible, and a unique index guards it.)

## Billing

Compression reduces input tokens → Anthropic reports the smaller count → the ledger
debits the truthfully-lower cost. Each retrieve round-trip is a separate Anthropic call,
metered + settled normally (extra ledger debits), and bounded by MAX_RETRIEVE +
the allocation's remaining budget. The optimizer never fabricates or alters usage
numbers. Net effect on big-tool-output workloads: large input savings; retrieves only
cost when the model actually needs the data.

## Error handling

- `CCR.fetch` miss/expired → the retrieve loop returns a `tool_result` with
  `is_error: true` and a short message ("content expired or not found"); the model
  proceeds with the preview it already has. Never crashes the request.
- Compressor is total: malformed/missing `messages`, non-list content, non-map blocks →
  pass through untouched (mirror the cache optimizer's hardening).
- Retrieve loop respects the budget: if the allocation is exhausted mid-loop, stop and
  return the latest response rather than forwarding again.
- Loop bound (MAX_RETRIEVE) prevents infinite retrieve cycles / runaway spend.
- Streaming with the flag on: compression applied, originals stored, NO tool injection /
  loop. Truncation markers are visible to the model (it sees the preview); auto-retrieve
  is a documented non-streaming-only capability in v1.

## Testing (TDD)

- **Compressor:** ANSI strip; JSON minify only on valid JSON; truncation threshold +
  marker format + head/tail; originals captured with ids; tool_result-only targeting
  (user prompt / system / model untouched); total on malformed input; idempotent-ish.
- **CCR store:** store→fetch round-trip; org-scoping (org A can't fetch org B's id);
  TTL/expiry; ciphertext at rest (raw column ≠ plaintext); miss → error.
- **RetrieveLoop:** mock upstream returns a `philter_retrieve` tool_use → loop resolves
  from CCR, re-calls, returns final; bounded at MAX_RETRIEVE; non-philter tool_use →
  passed through unchanged; each call settled (multiple ledger debits); budget-exhausted
  mid-loop stops; expired/missing id → is_error tool_result, no crash.
- **Wiring/flag:** flag off → byte-identical to today (no compression, no tool, single
  call); flag on non-streaming → compressed body + retrieve tool present; flag on
  streaming → compressed body, NO retrieve tool, no loop; admin toggle role-gated.

## Type system (Elixir 1.20)

`@spec`s on the public functions (`Compressor.compress/1`, `CCR.fetch/2`,
`RetrieveLoop.run/*`); zero type-checker warnings as the merge gate.

## Out of scope (v1, YAGNI)

- ML / AST-aware compression (headroom's Kompress/CodeCompressor) — heuristics only.
- Mid-stream retrieve interception (streaming gets compression-only).
- Cross-block dedup and aggressive whitespace collapse (risky; later).
- Cross-session/cross-agent shared memory; `headroom learn`; image compression.
- Scheduling the `purge_expired` cron (function provided; wiring later).
- Per-org tuning of thresholds (global defaults v1).
