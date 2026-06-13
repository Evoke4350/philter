# Deploy Runbook — requestmythos on Fly.io

This runbook is written for nathanib@pm.me. Execute each step in order.
Do NOT skip ahead — several steps depend on outputs from prior steps.

---

## Prerequisites

- `flyctl` installed and authenticated as nathanib@pm.me.
  Verify: `fly auth whoami` should return your email.
- You are on the `phase-6-deploy-prep` branch (or merged into main).
- The committed `fly.toml` is present at the repo root.

---

## Step 1 — Create the Fly app

If `fly launch` prompts interactively (it sometimes does), use the lower-level create command instead:

```sh
# Option A — reuses the committed fly.toml without interactive prompts:
fly apps create requestmythos

# Option B — if you want fly to scan the project (will ask questions):
fly launch --no-deploy --copy-config --name requestmythos --region iad
```

After either command, confirm the app exists:

```sh
fly apps list | grep requestmythos
```

---

## Step 2 — Provision Postgres

Create a managed Postgres cluster (Fly Postgres). Choose a name distinct from
the app so you can reuse the cluster later if needed:

```sh
fly postgres create --name requestmythos-db --region iad
```

When prompted, select the smallest plan for a hobby deployment (1x shared CPU, 256 MB).
Note the connection string shown — it is saved internally by Fly and NOT needed manually.

Attach the database to the app (this sets the `DATABASE_URL` secret automatically):

```sh
fly postgres attach requestmythos-db -a requestmythos
```

Verify:

```sh
fly secrets list -a requestmythos | grep DATABASE_URL
```

---

## Step 3 — Set secrets

All secrets below must be set before the first deploy. Each `fly secrets set`
call stores the value encrypted in Fly's vault — never commit these values.

### SECRET_KEY_BASE

Generate a 64-byte hex key with mix and set it in one shot:

```sh
fly secrets set SECRET_KEY_BASE="$(cd /home/nathanib/Projects/requestmythos && mise exec -- mix phx.gen.secret)" -a requestmythos
```

### CLOAK_KEY

CLOAK_KEY encrypts every org master key stored in the database.

WARNING: If this key is lost or rotated without re-encrypting all rows,
every stored org master key becomes permanently undecryptable. Back this
value up in a password manager or secrets vault before setting it.

Generate a 32-byte base64 key (decodes to exactly 32 bytes as required by the app):

```sh
openssl rand -base64 32
```

Copy the output and set it:

```sh
fly secrets set CLOAK_KEY="<paste output of openssl rand -base64 32 here>" -a requestmythos
```

Verify the key length is correct: `openssl rand -base64 32` always produces
44 characters of base64 that decode to exactly 32 bytes — do not truncate or pad it.

### PHX_HOST (already in fly.toml [env])

`PHX_HOST` and `PHX_SERVER` are set as plain env vars in `fly.toml` and do not
need to be set as secrets. They are already present.

---

## Step 4 — Deploy

```sh
fly deploy -a requestmythos
```

What happens:
1. Fly builds the Docker image from `Dockerfile`.
2. Before starting the new machine, Fly runs the `release_command`:
   `/app/bin/migrate` — this executes `Requestmythos.Release.migrate/0`
   which runs all pending Ecto migrations.
3. The app starts with `PHX_SERVER=true` and binds on port 4000.

Watch logs in a second terminal while deploying:

```sh
fly logs -a requestmythos
```

---

## Step 5 — TLS certificates and DNS cutover for requestmythos.com

Issue certificates (Fly uses Let's Encrypt automatically):

```sh
fly certs add requestmythos.com -a requestmythos
fly certs add www.requestmythos.com -a requestmythos
```

Get the IP addresses Fly assigned to the app:

```sh
fly ips list -a requestmythos
```

At your domain registrar, add DNS records pointing to those IPs:

- For the apex (`requestmythos.com`): add A record (IPv4) and AAAA record (IPv6).
- For `www.requestmythos.com`: add A and AAAA records with the same IPs.

DNS propagation can take a few minutes to a few hours depending on your registrar's TTL.

Verify certificate issuance (run until status shows "Issued"):

```sh
fly certs show requestmythos.com -a requestmythos
```

---

## Step 6 — Post-deploy setup

### Create the first user / org owner

Registration is open via the app UI. Navigate to:

```
https://requestmythos.com/users/register
```

Register the first account, then create an org via the dashboard.

### Seed the model catalog

The `bin/migrate` release command runs Ecto migrations ONLY — it does NOT
run `priv/repo/seeds.exs`. The catalog seeds must be run manually after
the first deploy:

```sh
fly ssh console -C "/app/bin/requestmythos eval 'Requestmythos.Catalog.Seeds.seed()'" -a requestmythos
```

This is idempotent (uses upsert), so it is safe to re-run.

### Set the org's Anthropic API key

Once logged in as an org owner, navigate to:

```
https://requestmythos.com/orgs/<your-org-slug>/credential
```

Enter the real Anthropic API key for this org. The key is encrypted at rest
using CLOAK_KEY before being stored.

### Set a weekly budget

From the org dashboard, configure a weekly budget to cap Anthropic spend.

---

## Step 7 — End-to-end proxy verification

Send a test request through the proxy to verify the full pipeline:

```sh
# Obtain a proxy token from the engineer dashboard first
curl -X POST https://requestmythos.com/proxy/v1/messages \
  -H "x-proxy-token: <your-proxy-token>" \
  -H "Content-Type: application/json" \
  -d '{"model":"claude-haiku-4-5","max_tokens":64,"messages":[{"role":"user","content":"ping"}]}'
```

NOTE: This makes a real Anthropic API call and will incur real cost against
the org's Anthropic key. Use a small `max_tokens` for verification.

---

## Rollback

To roll back to the previous version:

```sh
fly releases list -a requestmythos
fly deploy --image <previous-image-ref> -a requestmythos
```

---

## Secrets reference

| Secret           | How to generate                  | Notes                                  |
|------------------|----------------------------------|----------------------------------------|
| SECRET_KEY_BASE  | `mise exec -- mix phx.gen.secret`| 64-char hex string                     |
| CLOAK_KEY        | `openssl rand -base64 32`        | 44-char base64, decodes to 32 bytes    |
| DATABASE_URL     | Set automatically by `fly postgres attach` | Do not set manually          |
