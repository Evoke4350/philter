# requestmythos.com — Budget-Gated Model Proxy Design

**Date:** 2026-06-12
**Status:** Approved (design)
**Domain:** requestmythos.com

## Goal

A multi-tenant SaaS that lets engineering teams grant *justified, budget-capped*
access to expensive frontier models (launch target: Claude **Fable 5**, the first
public Mythos-class model — $10/M input, $50/M output, 90% input-cache discount).

An org connects its **own** Anthropic master API key. Engineers submit a request
("$X of Fable 5, because…"), the team votes to signal support, an admin makes the
final call and sets the granted amount. The platform issues a capped allocation and
**proxies the engineer's Messages API calls to Anthropic on the org's master key**,
metering real token cost and enforcing the cap with a **live stream cutoff**.
Weekly shared pool → fair distribution of limited compute.

"$" is **internal cost accounting** of each org's own Anthropic spend in v1. No
payments through the platform yet — but the ledger is built so a Stripe billing
layer can bolt on later.

## Stack

| Concern        | Choice |
|----------------|--------|
| Language       | Elixir **1.20.0**, OTP **27** (type checker on; zero warnings = gate) |
| Framework      | Phoenix **1.8** |
| DB             | PostgreSQL |
| Upstream HTTP  | **Finch** (streaming forward to api.anthropic.com) |
| Key encryption | **Cloak.Ecto** — AES-256-GCM |
| Web UI         | LiveView (dashboards/admin) |
| Proxy          | Plain Plug pipeline (NOT LiveView) |
| Host           | fly.io |

## Confirmed decisions

- **Consumption:** Anthropic-compatible proxy. Engineers point `ANTHROPIC_BASE_URL`
  + an issued token at requestmythos; app forwards to real Anthropic on the org key.
- **Approval:** team vote (advisory) + admin final (sets $ amount).
- **Budget:** one shared **weekly pool per org**, approvals draw down, weekly reset.
- **Enforcement:** **live stream cutoff** for streaming; worst-case reservation for
  non-streaming.
- **Tenancy:** multi-tenant; **row-level `org_id` scoping** (one DB), not
  schema-per-tenant.
- **Auth:** email/password + org invites (SSO later).
- **Money:** internal accounting now; ledger designed billing-ready.
- **Key encryption:** Cloak + `CLOAK_KEY` env secret (fly secret / KMS-backed).

## Architecture

Single Phoenix app. Two front doors sharing the same contexts:

- **Web** (LiveView) — auth'd dashboards for engineers, voters, admins.
- **Proxy** (Plug pipeline) — Anthropic-compatible API endpoint authenticated by
  issued tokens; forwards to Anthropic, meters, enforces caps.

Every domain table carries `org_id`. All context functions take a current **scope**
(Phoenix 1.8 scopes pattern: `%Scope{org, user, role}`); the web pipeline derives
scope from the session, the proxy pipeline derives it from the token's allocation.
No query runs unscoped.

### Contexts & boundaries

- **`Accounts`** — orgs, users, memberships, roles (`owner | admin | member`),
  invites. phx.gen.auth (email + password). Owns auth + org membership; nothing
  else reads the users table directly.
- **`Vault`** — stores each org's Anthropic master key, encrypted at rest
  (Cloak AES-256-GCM). API: `put_key/rotate/2`, `fetch_decrypted/1` (only the proxy
  calls fetch). Master key is never logged, never returned to a client, decrypted
  only into proxy-worker memory for the duration of one upstream request.
- **`Catalog`** — `models` with pricing: `input_price`, `output_price`,
  `cache_write_price`, `cache_read_price` per million tokens. Seeded Fable 5
  ($10 / $50, cache read $1) and Opus 4.8. Admin-editable. Provider field present so
  non-Anthropic upstreams can be added later.
- **`Requests`** — `usage_requests` (requester, model_id, requested_cents,
  justification, status: `pending | approved | denied | expired`); `votes`
  (member, request, value, comment). Admin decision creates an **Allocation**.
- **`Budget`** — `weekly_pools` (org, week_start, limit_cents), `allocations`
  (org, user, model, granted_cents, spent_cents, expires_at, status), and an
  **append-only `ledger_entries`** table (org, allocation, request_id, kind:
  `debit | credit`, cents, token breakdown, upstream_request_id, inserted_at).
  Pool/allocation balances are derived from the ledger (source of truth), with
  cached counters for fast checks. Reconciliation job verifies counters == ledger.
- **`ProxyTokens`** — per allocation: random 32-byte token (prefix + secret), shown
  once, stored as **SHA-256 hash**. Scoped to org + allocation + model. Revocable.
  Rate-limited per token.

### The proxy (load-bearing path)

Plug pipeline at the proxy host/route, mimicking the Anthropic Messages API shape so
existing tooling (Claude Code, SDKs) works by only changing base URL + key.

Per request:
1. **Auth** — bearer/`x-api-key` token → look up by hash → resolve allocation +
   scope. Reject if missing/revoked.
2. **Authorize** — requested model ∈ allocation.model and allocation.status active;
   `remaining = granted_cents - spent_cents > 0`; weekly pool has headroom.
3. **Reserve** —
   - *streaming:* no reservation; rely on live cutoff (below).
   - *non-streaming:* reserve worst-case `max_tokens × output_price (+ input est)`;
     reject up front if pool/allocation can't cover.
4. **Forward** — fetch+decrypt org master key, stream request to
   `api.anthropic.com` via Finch, **replacing the client's credential with the org
   master key**. Master key never echoed back downstream.
5. **Meter (streaming)** — parse upstream SSE: `message_start` → input (+ cache)
   tokens; `message_delta` → cumulative output tokens. Running cost = catalog price ×
   tokens. **When running cost ≥ remaining, abort the upstream connection, flush a
   terminal event, and close the client stream.** (Truncation is the accepted
   behavior.)
6. **Settle** — on completion (or cutoff), bill from **Anthropic's reported final
   `usage`** (authoritative; includes `cache_creation_input_tokens`,
   `cache_read_input_tokens`, `input_tokens`, `output_tokens`) × catalog price.
   Write a `debit` ledger entry, increment `spent_cents` on allocation + pool. For
   non-streaming, refund the unused reservation as the delta. Running estimate is
   used ONLY to trigger the cutoff, never for billing.

### Cost optimization — cache-breakpoint injection (Phase 4b, optional, off by default)

Inspired by `pino` (https://github.com/alxsuv/pino), a ~500-line reverse proxy that
rewrites Claude Code requests to place prompt-cache breakpoints the client omits.
Because the proxy already sits in the request path and rewrites the body, it can
inject `cache_control` breakpoints on the large, stable head of a request (tool
definitions + system prompt) before forwarding. With Fable 5's **90% input-cache
discount** this directly stretches every org's weekly pool — the same justified $
buys ~5× the work on cache-stable agent loops.

Rules: opt-in per org (a `cache_optimization` flag); **never change response
content**, only caching metadata; bill on Anthropic's reported `cache_read` /
`cache_creation` token classes (already in step 6), so savings show up truthfully
in the ledger. Implemented as a pluggable request-transform stage in the proxy
pipeline so other transforms (e.g. dropping unused tools) can be added later.
Strictly additive — if the flag is off, the proxy forwards bytes unchanged.

### Web UI (LiveView)

- **Engineer:** submit usage request (model + $ + justification); list allocations
  with remaining $; **copy proxy token + base URL + setup snippet**; usage history.
- **Voter (any member):** pending requests, cast vote + comment.
- **Admin:** approve/deny requests + set granted $ + expiry; manage org master key
  (set/rotate, never displayed after save); set weekly pool limit; CRUD models +
  prices; org-wide usage + ledger dashboard; manage members/invites/roles.

## Security (load-bearing)

- **Master keys:** AES-256-GCM via Cloak; encryption key from `CLOAK_KEY`
  (fly secret, ideally KMS-backed). Decrypted only into proxy-worker memory for one
  upstream call. Never logged, never sent downstream, never rendered in UI after
  save. Rotation supported and audited.
- **Proxy tokens:** 32 random bytes, displayed once, stored as SHA-256 hash; scoped
  to org+allocation+model; revocable; per-token rate limit + max body size.
- **Tenant isolation:** `org_id` on every table; all queries go through scoped
  context functions. Dedicated tests assert no cross-tenant read/write is possible.
- **Forwarding hygiene:** strip the client credential, inject the org master key
  server-side; pass through only Anthropic's response bytes; never surface upstream
  error bodies that could leak the master key.

## Error handling

- Proxy: 401 unknown/revoked token; 403 model not in allocation; 402 (or 429-style)
  budget exhausted with a clear JSON error; 5xx upstream surfaced without leaking the
  master key; cutoff emits a terminal SSE event explaining truncation.
- Web: changeset errors inline; vote/approve guarded by role; pool/allocation race
  conditions handled with DB-level checks (atomic decrement, `SELECT … FOR UPDATE`
  or constraint) so concurrent requests can't overshoot the pool.
- Ledger: append-only; corrections are compensating entries, never edits.

## Testing (TDD)

- **Accounts:** org/user/membership, roles, invites, auth.
- **Vault:** encrypt→store→decrypt round-trip; key never present in logs/render.
- **Catalog:** pricing math per model incl. cache token classes.
- **Requests:** state machine (pending→approved/denied/expired); votes tally;
  admin grant mints allocation with correct amount + expiry.
- **Budget/ledger:** debit/credit math; balance == ledger; weekly reset; concurrent
  draw-down cannot exceed pool (race test).
- **Proxy:** token auth (hash match, revoked); model authorization; non-streaming
  worst-case reservation + refund; **streaming live cutoff** (mock upstream SSE,
  assert connection aborts exactly when running cost crosses remaining); billing uses
  Anthropic-reported usage; master key never echoed downstream.
- **Tenant isolation:** cross-org access attempts fail across every context.

## Type system (Elixir 1.20)

Compile with the type checker on; **zero type warnings** is a merge gate. Add
`@spec`s on context public functions, especially Budget math and proxy metering, to
sharpen inference and document interfaces.

## Implementation phasing (feeds the plan)

1. **Foundation** — Phoenix app, Elixir 1.20/OTP 27, Postgres, phx.gen.auth, orgs +
   memberships + roles + invites, `Scope` + row-level `org_id` scoping, tenant-leak
   tests.
2. **Vault + Catalog** — Cloak setup, org master-key management UI, models + pricing
   table + seeds (Fable 5, Opus 4.8).
3. **Requests + Budget** — usage requests, voting, admin approval → allocations,
   weekly pools, append-only ledger, balance derivation, weekly reset.
4. **Proxy** — token issuance, Plug auth pipeline, Finch streaming forward, SSE
   metering + live cutoff, non-streaming reservation/refund, settlement on
   Anthropic-reported usage, reconciliation.
   - **4b (optional):** pluggable request-transform stage; cache-breakpoint
     injection (pino-style) behind a per-org flag to stretch the pool via the
     90% input-cache discount.
5. **Dashboards** — engineer / voter / admin LiveViews; usage + ledger views;
   token copy + setup snippet.
6. **Deploy** — fly.io, Postgres, secrets (`CLOAK_KEY`, `SECRET_KEY_BASE`,
   `DATABASE_URL`), certs for requestmythos.com, streaming timeouts/backpressure.

## Out of scope (v1, YAGNI)

- Stripe billing / markup (ledger is built ready for it).
- SSO / SCIM.
- Non-Anthropic upstream providers (Catalog carries a provider field for later).
- Per-request human-in-the-loop approval (approval is per-allocation).
- Auto-publishing / scheduling.
