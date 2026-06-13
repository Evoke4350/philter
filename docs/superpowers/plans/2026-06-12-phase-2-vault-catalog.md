# Phase 2: Vault + Catalog Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax. Prefix every mix/elixir command with `mise exec --`. Postgres is Docker at 127.0.0.1:5433 (postgres/postgres). Never `rm -rf` in-repo; never `git add -A` without a pathspec. End every commit message with `Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>`.

**Goal:** Encrypt-at-rest storage of each org's Anthropic master key (Cloak/AES-256-GCM), a pricing catalog of models with exact cost math, seeds for Fable 5 + Opus 4.8, and a role-gated admin UI to set/rotate the org key (never displayed).

**Architecture:** Two new contexts. `Requestmythos.Vault` wraps Cloak and owns `org_credentials` (encrypted key, fetched-decrypted only by callers that need it). `Requestmythos.Catalog` owns `models` + pricing and the canonical `cost_usd/2` function used later by the proxy/ledger. Money is `Decimal` dollars on Postgres `numeric` columns — exact, no float.

**Tech Stack:** Elixir 1.20, Phoenix 1.8, Ecto/Postgres `numeric`, Cloak + Cloak.Ecto, Decimal.

**Reference spec:** `docs/superpowers/specs/2026-06-12-requestmythos-design.md` (Vault, Catalog, Security sections).

**Builds on:** Phase 1 (Accounts, `Scope{user, org, role}`, `Org`, `Membership`). All new tables carry `org_id` where org-owned. `models` is global (shared catalog), `org_credentials` is org-owned.

---

## Task 1: Cloak vault setup

**Files:**
- Modify: `mix.exs` (deps), `lib/requestmythos/application.ex` (supervise vault)
- Create: `lib/requestmythos/vault.ex`, `lib/requestmythos/encrypted/binary.ex`
- Modify: `config/config.exs`, `config/dev.exs`, `config/test.exs`, `config/runtime.exs`
- Test: `test/requestmythos/vault_cipher_test.exs`

- [ ] **Step 1: Add deps**

In `mix.exs` deps: add `{:cloak, "~> 1.1"}` and `{:cloak_ecto, "~> 1.3"}`. Run `mise exec -- mix deps.get`.

- [ ] **Step 2: Vault module**

`lib/requestmythos/vault.ex`:

```elixir
defmodule Requestmythos.Vault do
  use Cloak.Vault, otp_app: :requestmythos
end
```

- [ ] **Step 3: Encrypted Ecto type**

`lib/requestmythos/encrypted/binary.ex`:

```elixir
defmodule Requestmythos.Encrypted.Binary do
  use Cloak.Ecto.Binary, vault: Requestmythos.Vault
end
```

- [ ] **Step 4: Configure cipher**

In `config/config.exs` add a non-secret default (dev/test use a fixed local key; prod overridden in runtime.exs):

```elixir
config :requestmythos, Requestmythos.Vault,
  ciphers: [
    default: {
      Cloak.Ciphers.AES.GCM,
      tag: "AES.GCM.V1",
      key: Base.decode64!("3Jnb0hZiHIzHTOih7t2cTEPEpY98oRnL8uzAA3FoKvA="),
      iv_length: 12
    }
  ]
```

In `config/runtime.exs`, inside the `if config_env() == :prod do` block, override the key from env (fail fast if missing):

```elixir
cloak_key =
  System.get_env("CLOAK_KEY") ||
    raise "environment variable CLOAK_KEY is missing. Generate with: mix phx.gen.secret 32 | base64"

config :requestmythos, Requestmythos.Vault,
  ciphers: [
    default: {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.V1", key: Base.decode64!(cloak_key), iv_length: 12}
  ]
```

- [ ] **Step 5: Supervise the vault**

In `lib/requestmythos/application.ex`, add `Requestmythos.Vault` to the `children` list (before the Repo is fine, but after is also OK — put it right after `Requestmythos.Repo`).

- [ ] **Step 6: Write failing round-trip test**

`test/requestmythos/vault_cipher_test.exs`:

```elixir
defmodule Requestmythos.VaultCipherTest do
  use ExUnit.Case, async: true

  test "encrypt/decrypt round-trips a secret" do
    {:ok, ciphertext} = Requestmythos.Vault.encrypt("sk-ant-secret-123")
    assert is_binary(ciphertext)
    refute ciphertext == "sk-ant-secret-123"
    assert {:ok, "sk-ant-secret-123"} = Requestmythos.Vault.decrypt(ciphertext)
  end
end
```

- [ ] **Step 7: Run + commit**

Run: `mise exec -- mix test test/requestmythos/vault_cipher_test.exs` → PASS.
```bash
git add mix.exs mix.lock lib/requestmythos/vault.ex lib/requestmythos/encrypted/binary.ex lib/requestmythos/application.ex config/config.exs config/runtime.exs config/dev.exs config/test.exs test/requestmythos/vault_cipher_test.exs
git commit -m "feat: add Cloak vault for encryption at rest"
```

---

## Task 2: OrgCredential schema + Vault context

**Files:**
- Create: `lib/requestmythos/vault/org_credential.ex`, `lib/requestmythos/vault/store.ex`
- Migration
- Test: `test/requestmythos/vault_test.exs`

The Vault context (`Requestmythos.Vault.Store`) stores one Anthropic master key per org. Keep the Cloak vault module (`Requestmythos.Vault`) and the store separate so the `use Cloak.Vault` macro module isn't cluttered with context functions.

- [ ] **Step 1: Write failing test**

`test/requestmythos/vault_test.exs`:

```elixir
defmodule Requestmythos.VaultStoreTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.Vault.Store
  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  setup do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    %{org: org}
  end

  test "put_key/2 then fetch_decrypted/1 round-trips, stores ciphertext not plaintext", %{org: org} do
    assert {:ok, cred} = Store.put_key(org, "sk-ant-master-AAA")
    # last4 hint stored
    assert cred.key_hint == "AAA"
    # The RAW column (bypassing the Cloak type, which auto-decrypts on schema load)
    # must be ciphertext that does not contain the plaintext bytes.
    %{rows: [[raw_col]]} =
      Requestmythos.Repo.query!("SELECT anthropic_key FROM org_credentials WHERE id = $1", [cred.id])
    assert is_binary(raw_col)
    refute String.contains?(raw_col, "sk-ant-master-AAA")
    assert {:ok, "sk-ant-master-AAA"} = Store.fetch_decrypted(org)
  end

  test "put_key/2 rotates (replaces) the existing key", %{org: org} do
    {:ok, _} = Store.put_key(org, "sk-ant-OLD1")
    {:ok, _} = Store.put_key(org, "sk-ant-NEW2")
    assert {:ok, "sk-ant-NEW2"} = Store.fetch_decrypted(org)
    assert Requestmythos.Repo.aggregate(Requestmythos.Vault.OrgCredential, :count) == 1
  end

  test "fetch_decrypted/1 returns :no_key when org has none", %{org: org} do
    assert Store.fetch_decrypted(org) == {:error, :no_key}
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/vault_test.exs` → FAIL (module/functions undefined).

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_org_credentials`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateOrgCredentials do
  use Ecto.Migration

  def change do
    create table(:org_credentials) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :anthropic_key, :binary, null: false   # Cloak ciphertext
      add :key_hint, :string, null: false         # last 4 chars, for display
      add :rotated_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:org_credentials, [:org_id])
  end
end
```

- [ ] **Step 4: Schema**

`lib/requestmythos/vault/org_credential.ex`:

```elixir
defmodule Requestmythos.Vault.OrgCredential do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.Org

  schema "org_credentials" do
    field :anthropic_key, Requestmythos.Encrypted.Binary, redact: true
    field :key_hint, :string
    field :rotated_at, :utc_datetime
    belongs_to :org, Org
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(cred, attrs) do
    cred
    |> cast(attrs, [:anthropic_key, :key_hint, :rotated_at, :org_id])
    |> validate_required([:anthropic_key, :key_hint, :rotated_at, :org_id])
    |> unique_constraint(:org_id)
  end
end
```

(`redact: true` keeps the key out of `inspect/1` output and logs.)

- [ ] **Step 5: Store context**

`lib/requestmythos/vault/store.ex`:

```elixir
defmodule Requestmythos.Vault.Store do
  @moduledoc """
  Stores and retrieves each org's Anthropic master key, encrypted at rest.
  `fetch_decrypted/1` is the ONLY path that returns plaintext — call it only
  where the key is needed to authenticate an upstream request (the proxy).
  """
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Accounts.Org
  alias Requestmythos.Vault.OrgCredential

  @spec put_key(Org.t(), String.t()) :: {:ok, OrgCredential.t()} | {:error, Ecto.Changeset.t()}
  def put_key(%Org{id: org_id}, raw_key) when is_binary(raw_key) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    attrs = %{
      org_id: org_id,
      anthropic_key: raw_key,
      key_hint: String.slice(raw_key, -4, 4),
      rotated_at: now
    }

    case Repo.get_by(OrgCredential, org_id: org_id) do
      nil -> %OrgCredential{}
      existing -> existing
    end
    |> OrgCredential.changeset(attrs)
    |> Repo.insert_or_update()
  end

  @spec fetch_decrypted(Org.t()) :: {:ok, String.t()} | {:error, :no_key}
  def fetch_decrypted(%Org{id: org_id}) do
    case Repo.one(from c in OrgCredential, where: c.org_id == ^org_id, select: c.anthropic_key) do
      nil -> {:error, :no_key}
      key -> {:ok, key}
    end
  end

  @spec key_hint(Org.t()) :: String.t() | nil
  def key_hint(%Org{id: org_id}) do
    Repo.one(from c in OrgCredential, where: c.org_id == ^org_id, select: c.key_hint)
  end
end
```

- [ ] **Step 6: Migrate + test**

Run: `mise exec -- mix ecto.migrate` then `mise exec -- mix test test/requestmythos/vault_test.exs` → PASS.

- [ ] **Step 7: Commit**

```bash
git add lib/requestmythos/vault/ priv/repo/migrations test/requestmythos/vault_test.exs
git commit -m "feat: encrypted per-org Anthropic key storage (Vault.Store)"
```

---

## Task 3: Catalog — models, pricing, cost math

**Files:**
- Create: `lib/requestmythos/catalog/model.ex`, `lib/requestmythos/catalog.ex`
- Migration
- Test: `test/requestmythos/catalog_test.exs`

Prices are `Decimal` **US dollars per 1,000,000 tokens**, stored in Postgres `numeric`. The canonical cost function `Catalog.cost_usd/2` is what the proxy + ledger will use in Phase 3/4.

- [ ] **Step 1: Write failing test**

`test/requestmythos/catalog_test.exs`:

```elixir
defmodule Requestmythos.CatalogTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.Catalog
  alias Requestmythos.Catalog.Model

  defp fable5 do
    {:ok, m} =
      Catalog.upsert_model(%{
        slug: "claude-fable-5",
        name: "Claude Fable 5",
        provider: "anthropic",
        input_price: Decimal.new("10"),
        output_price: Decimal.new("50"),
        cache_read_price: Decimal.new("1"),
        cache_write_price: Decimal.new("12.5"),
        active: true
      })
    m
  end

  test "upsert_model/1 creates then updates by slug" do
    m1 = fable5()
    assert m1.slug == "claude-fable-5"
    {:ok, m2} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "Claude Fable 5", provider: "anthropic", input_price: Decimal.new("11"), output_price: Decimal.new("55"), cache_read_price: Decimal.new("1.1"), cache_write_price: Decimal.new("13.75"), active: true})
    assert m2.id == m1.id
    assert Decimal.equal?(m2.input_price, Decimal.new("11"))
  end

  test "cost_usd/2 computes exact cost across token classes" do
    m = fable5()
    # 1,000,000 input @ $10 + 2,000,000 output @ $50 + 500,000 cache_read @ $1 + 100,000 cache_write @ $12.5
    usage = %{
      input_tokens: 1_000_000,
      output_tokens: 2_000_000,
      cache_read_input_tokens: 500_000,
      cache_creation_input_tokens: 100_000
    }
    # 10 + 100 + 0.5 + 1.25 = 111.75
    assert Decimal.equal?(Catalog.cost_usd(m, usage), Decimal.new("111.75"))
  end

  test "cost_usd/2 tolerates missing token classes (treated as 0)" do
    m = fable5()
    assert Decimal.equal?(Catalog.cost_usd(m, %{input_tokens: 1_000_000, output_tokens: 0}), Decimal.new("10"))
  end

  test "list_active_models/0 returns only active" do
    fable5()
    {:ok, _} = Catalog.upsert_model(%{slug: "old", name: "Old", provider: "anthropic", input_price: Decimal.new("1"), output_price: Decimal.new("1"), cache_read_price: Decimal.new("0.1"), cache_write_price: Decimal.new("1.25"), active: false})
    slugs = Catalog.list_active_models() |> Enum.map(& &1.slug)
    assert "claude-fable-5" in slugs
    refute "old" in slugs
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/catalog_test.exs` → FAIL.

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_models`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateModels do
  use Ecto.Migration

  def change do
    create table(:models) do
      add :slug, :string, null: false
      add :name, :string, null: false
      add :provider, :string, null: false, default: "anthropic"
      add :input_price, :numeric, precision: 12, scale: 4, null: false
      add :output_price, :numeric, precision: 12, scale: 4, null: false
      add :cache_read_price, :numeric, precision: 12, scale: 4, null: false
      add :cache_write_price, :numeric, precision: 12, scale: 4, null: false
      add :active, :boolean, null: false, default: true
      timestamps(type: :utc_datetime)
    end

    create unique_index(:models, [:slug])
  end
end
```

- [ ] **Step 4: Model schema**

`lib/requestmythos/catalog/model.ex`:

```elixir
defmodule Requestmythos.Catalog.Model do
  use Ecto.Schema
  import Ecto.Changeset

  schema "models" do
    field :slug, :string
    field :name, :string
    field :provider, :string, default: "anthropic"
    field :input_price, :decimal
    field :output_price, :decimal
    field :cache_read_price, :decimal
    field :cache_write_price, :decimal
    field :active, :boolean, default: true
    timestamps(type: :utc_datetime)
  end

  @price_fields [:input_price, :output_price, :cache_read_price, :cache_write_price]

  @doc false
  def changeset(model, attrs) do
    changeset =
      model
      |> cast(attrs, [:slug, :name, :provider, :active | @price_fields])
      |> validate_required([:slug, :name, :provider, :active | @price_fields])
      |> unique_constraint(:slug)

    Enum.reduce(@price_fields, changeset, fn field, cs ->
      validate_number(cs, field, greater_than_or_equal_to: 0)
    end)
  end
end
```

- [ ] **Step 5: Catalog context**

`lib/requestmythos/catalog.ex`:

```elixir
defmodule Requestmythos.Catalog do
  @moduledoc "Model pricing catalog and canonical cost computation."
  import Ecto.Query
  alias Requestmythos.Repo
  alias Requestmythos.Catalog.Model

  @million Decimal.new(1_000_000)

  @spec upsert_model(map()) :: {:ok, Model.t()} | {:error, Ecto.Changeset.t()}
  def upsert_model(%{slug: slug} = attrs) do
    case Repo.get_by(Model, slug: slug) do
      nil -> %Model{}
      existing -> existing
    end
    |> Model.changeset(attrs)
    |> Repo.insert_or_update()
  end

  @spec get_model_by_slug(String.t()) :: Model.t() | nil
  def get_model_by_slug(slug), do: Repo.get_by(Model, slug: slug)

  @spec list_active_models() :: [Model.t()]
  def list_active_models, do: Repo.all(from m in Model, where: m.active == true, order_by: m.name)

  @doc "Exact cost in USD (Decimal) for a usage map with Anthropic token classes."
  @spec cost_usd(Model.t(), map()) :: Decimal.t()
  def cost_usd(%Model{} = m, usage) do
    line(m.input_price, usage[:input_tokens] || usage["input_tokens"] || 0)
    |> Decimal.add(line(m.output_price, usage[:output_tokens] || usage["output_tokens"] || 0))
    |> Decimal.add(line(m.cache_read_price, usage[:cache_read_input_tokens] || usage["cache_read_input_tokens"] || 0))
    |> Decimal.add(line(m.cache_write_price, usage[:cache_creation_input_tokens] || usage["cache_creation_input_tokens"] || 0))
  end

  defp line(price_per_mtok, tokens) do
    Decimal.mult(price_per_mtok, Decimal.div(Decimal.new(tokens), @million))
  end
end
```

- [ ] **Step 6: Migrate + test**

Run: `mise exec -- mix ecto.migrate` then `mise exec -- mix test test/requestmythos/catalog_test.exs` → PASS.

- [ ] **Step 7: Commit**

```bash
git add lib/requestmythos/catalog.ex lib/requestmythos/catalog/ priv/repo/migrations test/requestmythos/catalog_test.exs
git commit -m "feat: model catalog with exact Decimal cost math"
```

---

## Task 4: Seed Fable 5 + Opus 4.8

**Files:**
- Create: `lib/requestmythos/catalog/seeds.ex`
- Modify: `priv/repo/seeds.exs`
- Test: `test/requestmythos/catalog_seeds_test.exs`

Real 2026 prices (USD per 1M tokens): Fable 5 input 10 / output 50 / cache_read 1 / cache_write 12.5. Opus 4.8 input 5 / output 25 / cache_read 0.5 / cache_write 6.25.

- [ ] **Step 1: Write failing test**

`test/requestmythos/catalog_seeds_test.exs`:

```elixir
defmodule Requestmythos.CatalogSeedsTest do
  use Requestmythos.DataCase, async: true
  alias Requestmythos.Catalog

  test "seed/0 inserts Fable 5 and Opus 4.8 with correct prices and is idempotent" do
    Catalog.Seeds.seed()
    Catalog.Seeds.seed()

    f = Catalog.get_model_by_slug("claude-fable-5")
    assert Decimal.equal?(f.input_price, Decimal.new("10"))
    assert Decimal.equal?(f.output_price, Decimal.new("50"))

    o = Catalog.get_model_by_slug("claude-opus-4-8")
    assert Decimal.equal?(o.input_price, Decimal.new("5"))
    assert Decimal.equal?(o.output_price, Decimal.new("25"))

    assert Requestmythos.Repo.aggregate(Catalog.Model, :count) == 2
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/catalog_seeds_test.exs` → FAIL.

- [ ] **Step 3: Implement seeds**

`lib/requestmythos/catalog/seeds.ex`:

```elixir
defmodule Requestmythos.Catalog.Seeds do
  alias Requestmythos.Catalog

  @models [
    %{slug: "claude-fable-5", name: "Claude Fable 5", provider: "anthropic",
      input_price: "10", output_price: "50", cache_read_price: "1", cache_write_price: "12.5", active: true},
    %{slug: "claude-opus-4-8", name: "Claude Opus 4.8", provider: "anthropic",
      input_price: "5", output_price: "25", cache_read_price: "0.5", cache_write_price: "6.25", active: true}
  ]

  def seed do
    for m <- @models do
      {:ok, _} =
        Catalog.upsert_model(%{
          m
          | input_price: Decimal.new(m.input_price),
            output_price: Decimal.new(m.output_price),
            cache_read_price: Decimal.new(m.cache_read_price),
            cache_write_price: Decimal.new(m.cache_write_price)
        })
    end

    :ok
  end
end
```

In `priv/repo/seeds.exs` append: `Requestmythos.Catalog.Seeds.seed()`.

- [ ] **Step 4: Test + commit**

Run: `mise exec -- mix test test/requestmythos/catalog_seeds_test.exs` → PASS.
```bash
git add lib/requestmythos/catalog/seeds.ex priv/repo/seeds.exs test/requestmythos/catalog_seeds_test.exs
git commit -m "feat: seed Fable 5 and Opus 4.8 into the catalog"
```

---

## Task 5: Admin key-management LiveView (set/rotate, never display)

**Files:**
- Create: `lib/requestmythos_web/live/org_credential_live.ex`
- Modify: `lib/requestmythos_web/router.ex`
- Test: `test/requestmythos_web/live/org_credential_live_test.exs`

Only an org `:owner`/`:admin` may set/rotate the org's Anthropic key. The page shows the masked hint (`••••AAA`) and a form to set a new key; it NEVER renders the plaintext key.

- [ ] **Step 1: Write failing LiveView test**

`test/requestmythos_web/live/org_credential_live_test.exs`:

```elixir
defmodule RequestmythosWeb.OrgCredentialLiveTest do
  use RequestmythosWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Requestmythos.AccountsFixtures
  alias Requestmythos.Accounts

  setup :register_and_log_in_user

  test "owner can set the key; only the hint is shown afterward", %{conn: conn, user: user} do
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)

    {:ok, lv, _html} = live(conn, ~p"/orgs/#{org.slug}/credential")
    html =
      lv
      |> form("#credential-form", credential: %{anthropic_key: "sk-ant-master-XYZ9"})
      |> render_submit()

    assert html =~ "XYZ9"
    refute html =~ "sk-ant-master-XYZ9"
    assert {:ok, "sk-ant-master-XYZ9"} = Requestmythos.Vault.Store.fetch_decrypted(org)
  end

  test "non-member cannot access another org's credential page", %{conn: conn} do
    {:ok, %{org: other}} = Accounts.create_org_with_owner(%{name: "Other"}, user_fixture())
    assert {:error, {:live_redirect, _}} = live(conn, ~p"/orgs/#{other.slug}/credential")
  end
end
```

(If the framework raises rather than live-redirects for the unauthorized case, assert with `assert_raise` / `assert {:error, {:redirect, _}}` — match the app's actual `UserAuth` behavior; the contract is: a non-member must NOT reach the page.)

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos_web/live/org_credential_live_test.exs` → FAIL.

- [ ] **Step 3: Implement the LiveView**

`lib/requestmythos_web/live/org_credential_live.ex`:

```elixir
defmodule RequestmythosWeb.OrgCredentialLive do
  use RequestmythosWeb, :live_view

  alias Requestmythos.Accounts
  alias Requestmythos.Vault.Store

  @impl true
  def mount(%{"slug" => slug}, _session, socket) do
    user = socket.assigns.current_scope.user

    case Accounts.get_member_org_by_slug(user, slug) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "Not found")
         |> redirect(to: ~p"/")}

      org ->
        role = Accounts.member_role(org, user)

        if role in [:owner, :admin] do
          {:ok, assign(socket, org: org, hint: Store.key_hint(org), form: to_form(%{"anthropic_key" => ""}, as: :credential))}
        else
          {:ok, socket |> put_flash(:error, "Admins only") |> redirect(to: ~p"/orgs/#{slug}")}
        end
    end
  end

  @impl true
  def handle_event("save", %{"credential" => %{"anthropic_key" => key}}, socket) do
    case Store.put_key(socket.assigns.org, key) do
      {:ok, cred} ->
        {:noreply,
         socket
         |> assign(hint: cred.key_hint, form: to_form(%{"anthropic_key" => ""}, as: :credential))
         |> put_flash(:info, "Key saved")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not save key")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.header>Anthropic master key — {@org.name}</.header>
    <p :if={@hint}>Current key: <span>••••{@hint}</span></p>
    <p :if={is_nil(@hint)}>No key set yet.</p>
    <.form for={@form} id="credential-form" phx-submit="save">
      <.input field={@form[:anthropic_key]} type="password" label="New Anthropic key" />
      <.button>Save key</.button>
    </.form>
    """
  end
end
```

(Match the generated component names — `<.header>`, `<.form>`, `<.input>`, `<.button>` — used elsewhere in `lib/requestmythos_web/components/core_components.ex`. Adjust attribute syntax if the generated components differ.)

- [ ] **Step 4: Route**

In `router.ex`, inside the existing `live_session :require_authenticated_user` block (the authenticated LiveView scope generated by gen.auth):

```elixir
live "/orgs/:slug/credential", OrgCredentialLive, :edit
```

- [ ] **Step 5: Test + full suite + strict compile**

Run:
```bash
mise exec -- mix test test/requestmythos_web/live/org_credential_live_test.exs
mise exec -- mix test
mise exec -- mix compile --warnings-as-errors
```
Expected: all green, zero warnings.

- [ ] **Step 6: Commit**

```bash
git add lib/requestmythos_web/live/org_credential_live.ex lib/requestmythos_web/router.ex test/requestmythos_web/live/org_credential_live_test.exs
git commit -m "feat: admin LiveView to set/rotate org Anthropic key (masked)"
```

---

## Self-review checklist (before declaring Phase 2 done)

- [ ] `mise exec -- mix test` green; `mise exec -- mix compile --warnings-as-errors` clean.
- [ ] Plaintext master key is NEVER in a DB column, log, or rendered HTML (only the 4-char hint). Verify: grep the test DB row + the LiveView render.
- [ ] `cost_usd/2` uses Decimal end-to-end (no float). Spot-check 111.75 case.
- [ ] Seeds idempotent (running twice → 2 models, not 4).
- [ ] `fetch_decrypted/1` is the only function returning plaintext; it's documented as proxy-only.
- [ ] Key-management page is role-gated (owner/admin) and tenant-scoped (non-member denied).

## Notes for the executor

- If `cloak_ecto` version differs, use the latest `~> 1.x` that compiles on Elixir 1.20.
- The dev/test Cloak key in `config.exs` is a fixed local non-secret — fine for local + CI. Prod uses `CLOAK_KEY` via `runtime.exs`.
- After any test that commits rows outside the sandbox, reset with `MIX_ENV=test mise exec -- mix ecto.reset` (a prior phase hit a stale-test-DB user-count issue).
- Money is Decimal dollars per 1M tokens throughout; the proxy/ledger phase will consume `Catalog.cost_usd/2` as the single source of cost truth.
