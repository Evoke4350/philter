# Phase 1: Foundation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stand up the Phoenix app with multi-tenant accounts — users, orgs, memberships with roles, invites — and a row-level `org_id` scoping layer proven by tenant-isolation tests.

**Architecture:** Single Phoenix 1.8 app on Elixir 1.20/OTP 27. `phx.gen.auth` provides user auth; we layer `Org`, `Membership`, and `Invite` on top, plus an extended `Scope` struct (`user + org + role`) that every context function takes. No domain query runs without an org scope.

**Tech Stack:** Elixir 1.20.0, Phoenix 1.8, Ecto/Postgres, bcrypt (via gen.auth), ExUnit.

**Reference spec:** `docs/superpowers/specs/2026-06-12-requestmythos-design.md`

---

## File structure (created/modified this phase)

- `lib/requestmythos/accounts.ex` — Accounts context (users via gen.auth + orgs/memberships/invites)
- `lib/requestmythos/accounts/user.ex` — gen.auth (generated)
- `lib/requestmythos/accounts/scope.ex` — gen.auth, **extended** with `org`, `role`
- `lib/requestmythos/accounts/org.ex` — Org schema
- `lib/requestmythos/accounts/membership.ex` — Membership schema (role enum)
- `lib/requestmythos/accounts/invite.ex` — Invite schema (hashed token)
- `lib/requestmythos_web/user_auth.ex` — gen.auth, **extended** with org assignment
- `priv/repo/migrations/*` — orgs, memberships, invites
- `test/requestmythos/accounts_test.exs` — context tests
- `test/requestmythos/tenant_isolation_test.exs` — cross-org leak tests

---

## Task 0: Toolchain + scaffold (setup)

**Files:** Create: whole project skeleton.

- [ ] **Step 1: Verify Elixir 1.20 / OTP 27 active**

Run: `cd /home/nathanib/Projects/requestmythos && mise exec -- elixir --version`
Expected: `Elixir 1.20.0` on `Erlang/OTP 27`. If not ready, wait for the mise install to finish.

- [ ] **Step 2: Install hex + phx archive**

Run:
```bash
mise exec -- mix local.hex --force
mise exec -- mix local.rebar --force
mise exec -- mix archive.install hex phx_new --force
```
Expected: archives installed, no error.

- [ ] **Step 3: Scaffold Phoenix app into the existing repo dir**

The repo dir already exists with `.git` and `docs/`. Generate into a temp dir then move, to avoid `phx.new` refusing a non-empty dir.

Run:
```bash
cd /home/nathanib/Projects && mise exec -- mix phx.new requestmythos_gen --module Requestmythos --app requestmythos
cp -r requestmythos_gen/. requestmythos/
rm -rf requestmythos_gen
```
NOTE: the `rm -rf` of the temp gen dir is destructive — if a guard blocks it, ask the human, or `mv requestmythos_gen /tmp/`. Do not delete anything under `requestmythos/`.
Expected: `lib/`, `mix.exs`, `config/` now present in `requestmythos/`.

- [ ] **Step 4: Fetch deps + configure Postgres**

Run:
```bash
cd /home/nathanib/Projects/requestmythos
mise exec -- mix deps.get
```
Edit `config/dev.exs` and `config/test.exs` DB config to match the local Postgres (default `postgres`/`postgres` on `localhost`; adjust username/password if the local `psql` needs it — check with `psql -l`).

- [ ] **Step 5: Enable the type checker gate**

The Elixir 1.20 type checker runs during compile automatically. Add `--warnings-as-errors` to the test/CI path. In `mix.exs`, confirm `elixir: "~> 1.20"`. No code change needed beyond ensuring `mix compile --warnings-as-errors` is clean.

Run:
```bash
mise exec -- mix ecto.create
mise exec -- mix compile --warnings-as-errors
```
Expected: DB created, clean compile.

- [ ] **Step 6: Baseline test + commit**

Run: `mise exec -- mix test`
Expected: generated tests pass.

```bash
git add -A -- lib config priv test mix.exs mix.lock assets .formatter.exs README.md
git commit -m "chore: scaffold Phoenix 1.8 app on Elixir 1.20"
```
(Use explicit pathspecs — the repo guard rejects `git add -A` with no pathspec.)

---

## Task 1: Authentication via phx.gen.auth

**Files:** Generated: `lib/requestmythos/accounts.ex`, `accounts/user.ex`, `accounts/scope.ex`, `accounts/user_token.ex`, `lib/requestmythos_web/user_auth.ex`, auth LiveViews, migration, tests.

- [ ] **Step 1: Run the generator**

Run:
```bash
cd /home/nathanib/Projects/requestmythos
mise exec -- mix phx.gen.auth Accounts User users
mise exec -- mix deps.get
mise exec -- mix ecto.migrate
```
Expected: generator creates Accounts context + auth, migration runs.

- [ ] **Step 2: Run generated auth tests**

Run: `mise exec -- mix test`
Expected: PASS (all generated auth tests green).

- [ ] **Step 3: Commit**

```bash
git add -A -- lib priv test config
git commit -m "feat: add user authentication via phx.gen.auth"
```

---

## Task 2: Org schema

**Files:**
- Create: `lib/requestmythos/accounts/org.ex`
- Create migration via generator
- Modify: `lib/requestmythos/accounts.ex`
- Test: `test/requestmythos/accounts_test.exs`

- [ ] **Step 1: Write failing test for org creation**

Append to `test/requestmythos/accounts_test.exs` (create the file with `defmodule Requestmythos.AccountsTest do use Requestmythos.DataCase ... end` if needed):

```elixir
describe "orgs" do
  alias Requestmythos.Accounts
  alias Requestmythos.Accounts.Org

  test "create_org/1 with valid data creates an org with a slug" do
    assert {:ok, %Org{} = org} = Accounts.create_org(%{name: "Acme Inc"})
    assert org.name == "Acme Inc"
    assert org.slug == "acme-inc"
  end

  test "create_org/1 requires a name" do
    assert {:error, changeset} = Accounts.create_org(%{})
    assert %{name: ["can't be blank"]} = errors_on(changeset)
  end

  test "create_org/1 enforces unique slug" do
    {:ok, _} = Accounts.create_org(%{name: "Acme Inc"})
    assert {:error, changeset} = Accounts.create_org(%{name: "Acme Inc"})
    assert %{slug: ["has already been taken"]} = errors_on(changeset)
  end
end
```

- [ ] **Step 2: Run test, verify it fails**

Run: `mise exec -- mix test test/requestmythos/accounts_test.exs`
Expected: FAIL — `Accounts.create_org/1` undefined.

- [ ] **Step 3: Create the migration**

Run: `mise exec -- mix ecto.gen.migration create_orgs`
Edit the generated file:

```elixir
defmodule Requestmythos.Repo.Migrations.CreateOrgs do
  use Ecto.Migration

  def change do
    create table(:orgs) do
      add :name, :string, null: false
      add :slug, :string, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:orgs, [:slug])
  end
end
```

- [ ] **Step 4: Create the Org schema**

`lib/requestmythos/accounts/org.ex`:

```elixir
defmodule Requestmythos.Accounts.Org do
  use Ecto.Schema
  import Ecto.Changeset

  schema "orgs" do
    field :name, :string
    field :slug, :string
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(org, attrs) do
    org
    |> cast(attrs, [:name])
    |> validate_required([:name])
    |> validate_length(:name, max: 160)
    |> put_slug()
    |> unique_constraint(:slug)
  end

  defp put_slug(changeset) do
    case get_change(changeset, :name) do
      nil -> changeset
      name -> put_change(changeset, :slug, slugify(name))
    end
  end

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\s-]/u, "")
    |> String.replace(~r/[\s-]+/, "-")
    |> String.trim("-")
  end
end
```

- [ ] **Step 5: Add context function**

In `lib/requestmythos/accounts.ex` add (and ensure `alias Requestmythos.Accounts.Org`):

```elixir
def create_org(attrs) do
  %Org{}
  |> Org.changeset(attrs)
  |> Repo.insert()
end
```

- [ ] **Step 6: Migrate + run tests**

Run:
```bash
mise exec -- mix ecto.migrate
mise exec -- mix test test/requestmythos/accounts_test.exs
```
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add -A -- lib priv test
git commit -m "feat: add Org schema with slug generation"
```

---

## Task 3: Membership + roles, owner on org creation

**Files:**
- Create: `lib/requestmythos/accounts/membership.ex`
- Migration
- Modify: `lib/requestmythos/accounts.ex` (`create_org_with_owner/2`, `member_role/2`)
- Test: `test/requestmythos/accounts_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
describe "memberships" do
  alias Requestmythos.Accounts

  import Requestmythos.AccountsFixtures

  test "create_org_with_owner/2 makes the user an owner" do
    user = user_fixture()
    assert {:ok, %{org: org, membership: membership}} =
             Accounts.create_org_with_owner(%{name: "Acme"}, user)
    assert membership.role == :owner
    assert membership.org_id == org.id
    assert membership.user_id == user.id
    assert Accounts.member_role(org, user) == :owner
  end

  test "member_role/2 returns nil for non-members" do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    assert Accounts.member_role(org, user) == nil
  end
end
```

- [ ] **Step 2: Run test, verify fail**

Run: `mise exec -- mix test test/requestmythos/accounts_test.exs`
Expected: FAIL — `create_org_with_owner/2` undefined.

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_memberships`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateMemberships do
  use Ecto.Migration

  def change do
    create table(:memberships) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :role, :string, null: false, default: "member"
      timestamps(type: :utc_datetime)
    end

    create unique_index(:memberships, [:org_id, :user_id])
    create index(:memberships, [:user_id])
  end
end
```

- [ ] **Step 4: Membership schema**

`lib/requestmythos/accounts/membership.ex`:

```elixir
defmodule Requestmythos.Accounts.Membership do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.{Org, User}

  @roles [:owner, :admin, :member]
  def roles, do: @roles

  schema "memberships" do
    field :role, Ecto.Enum, values: @roles, default: :member
    belongs_to :org, Org
    belongs_to :user, User
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:role, :org_id, :user_id])
    |> validate_required([:role, :org_id, :user_id])
    |> validate_inclusion(:role, @roles)
    |> unique_constraint([:org_id, :user_id])
    |> assoc_constraint(:org)
    |> assoc_constraint(:user)
  end
end
```

- [ ] **Step 5: Context functions**

In `lib/requestmythos/accounts.ex` (alias `Membership`, import `Ecto.Query`):

```elixir
def create_org_with_owner(attrs, %User{} = user) do
  Ecto.Multi.new()
  |> Ecto.Multi.insert(:org, Org.changeset(%Org{}, attrs))
  |> Ecto.Multi.insert(:membership, fn %{org: org} ->
    Membership.changeset(%Membership{}, %{
      org_id: org.id,
      user_id: user.id,
      role: :owner
    })
  end)
  |> Repo.transaction()
end

def member_role(%Org{} = org, %User{} = user) do
  Repo.one(
    from m in Membership,
      where: m.org_id == ^org.id and m.user_id == ^user.id,
      select: m.role
  )
end
```

- [ ] **Step 6: Migrate + test**

Run:
```bash
mise exec -- mix ecto.migrate
mise exec -- mix test test/requestmythos/accounts_test.exs
```
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add -A -- lib priv test
git commit -m "feat: add memberships with roles and org owner creation"
```

---

## Task 4: Extend Scope with org + role

**Files:**
- Modify: `lib/requestmythos/accounts/scope.ex`
- Modify: `lib/requestmythos/accounts.ex` (`scope_for/2`)
- Test: `test/requestmythos/accounts_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
describe "scope_for/2" do
  alias Requestmythos.Accounts
  alias Requestmythos.Accounts.Scope
  import Requestmythos.AccountsFixtures

  test "builds a scope with org and role for a member" do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    assert %Scope{user: ^user, org: ^org, role: :owner} = Accounts.scope_for(user, org)
  end

  test "returns scope with nil org/role when user is not a member" do
    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user_fixture())
    scope = Accounts.scope_for(user, org)
    assert scope.org == nil
    assert scope.role == nil
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/accounts_test.exs`
Expected: FAIL — Scope has no `org`/`role` and `scope_for/2` undefined.

- [ ] **Step 3: Extend Scope struct**

In `lib/requestmythos/accounts/scope.ex`, the generated struct holds `:user`. Add `:org` and `:role`:

```elixir
defstruct user: nil, org: nil, role: nil
```

Keep the generated `for_user/1` builder; add:

```elixir
def put_org(%__MODULE__{} = scope, org, role) do
  %{scope | org: org, role: role}
end
```

- [ ] **Step 4: Add `scope_for/2`**

In `lib/requestmythos/accounts.ex`:

```elixir
def scope_for(%User{} = user, %Org{} = org) do
  role = member_role(org, user)
  base = Scope.for_user(user)
  if role, do: Scope.put_org(base, org, role), else: base
end
```

(Ensure `alias Requestmythos.Accounts.Scope`.)

- [ ] **Step 5: Run tests**

Run: `mise exec -- mix test test/requestmythos/accounts_test.exs`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add -A -- lib test
git commit -m "feat: extend Scope with org and role"
```

---

## Task 5: Invites

**Files:**
- Create: `lib/requestmythos/accounts/invite.ex`
- Migration
- Modify: `lib/requestmythos/accounts.ex` (`create_invite/3`, `accept_invite/2`)
- Test: `test/requestmythos/accounts_test.exs`

- [ ] **Step 1: Write failing test**

```elixir
describe "invites" do
  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  test "create_invite/3 returns a raw token; only the hash is stored" do
    owner = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, owner)
    assert {:ok, {invite, raw_token}} =
             Accounts.create_invite(org, "new@example.com", :member)
    assert is_binary(raw_token) and byte_size(raw_token) > 20
    assert invite.token_hash != raw_token
    assert invite.email == "new@example.com"
    assert invite.role == :member
  end

  test "accept_invite/2 makes the user a member with the invited role" do
    owner = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, owner)
    {:ok, {_invite, raw_token}} = Accounts.create_invite(org, "new@example.com", :admin)
    user = user_fixture()
    assert {:ok, membership} = Accounts.accept_invite(raw_token, user)
    assert membership.role == :admin
    assert Accounts.member_role(org, user) == :admin
  end

  test "accept_invite/2 rejects an unknown token" do
    user = user_fixture()
    assert {:error, :invalid_token} = Accounts.accept_invite("nope", user)
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/accounts_test.exs`
Expected: FAIL — invite functions undefined.

- [ ] **Step 3: Migration**

Run: `mise exec -- mix ecto.gen.migration create_invites`

```elixir
defmodule Requestmythos.Repo.Migrations.CreateInvites do
  use Ecto.Migration

  def change do
    create table(:invites) do
      add :org_id, references(:orgs, on_delete: :delete_all), null: false
      add :email, :string, null: false
      add :role, :string, null: false, default: "member"
      add :token_hash, :binary, null: false
      add :accepted_at, :utc_datetime
      add :expires_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:invites, [:token_hash])
    create index(:invites, [:org_id])
  end
end
```

- [ ] **Step 4: Invite schema**

`lib/requestmythos/accounts/invite.ex`:

```elixir
defmodule Requestmythos.Accounts.Invite do
  use Ecto.Schema
  import Ecto.Changeset

  alias Requestmythos.Accounts.Org

  @roles [:owner, :admin, :member]

  schema "invites" do
    field :email, :string
    field :role, Ecto.Enum, values: @roles, default: :member
    field :token_hash, :binary
    field :accepted_at, :utc_datetime
    field :expires_at, :utc_datetime
    belongs_to :org, Org
    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(invite, attrs) do
    invite
    |> cast(attrs, [:email, :role, :token_hash, :expires_at, :org_id, :accepted_at])
    |> validate_required([:email, :role, :token_hash, :expires_at, :org_id])
    |> validate_format(:email, ~r/^[^@,;\s]+@[^@,;\s]+$/)
    |> unique_constraint(:token_hash)
  end
end
```

- [ ] **Step 5: Context functions**

In `lib/requestmythos/accounts.ex`:

```elixir
@invite_ttl_days 7

def create_invite(%Org{} = org, email, role) when role in [:owner, :admin, :member] do
  raw = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  hash = :crypto.hash(:sha256, raw)
  expires_at = DateTime.utc_now() |> DateTime.add(@invite_ttl_days * 86_400, :second) |> DateTime.truncate(:second)

  changeset =
    Invite.changeset(%Invite{}, %{
      org_id: org.id,
      email: email,
      role: role,
      token_hash: hash,
      expires_at: expires_at
    })

  case Repo.insert(changeset) do
    {:ok, invite} -> {:ok, {invite, raw}}
    error -> error
  end
end

def accept_invite(raw_token, %User{} = user) when is_binary(raw_token) do
  hash = :crypto.hash(:sha256, raw_token)
  now = DateTime.utc_now()

  case Repo.one(from i in Invite, where: i.token_hash == ^hash and is_nil(i.accepted_at)) do
    nil ->
      {:error, :invalid_token}

    %Invite{} = invite ->
      if DateTime.compare(invite.expires_at, now) == :lt do
        {:error, :expired}
      else
        Ecto.Multi.new()
        |> Ecto.Multi.insert(:membership,
          Membership.changeset(%Membership{}, %{
            org_id: invite.org_id,
            user_id: user.id,
            role: invite.role
          })
        )
        |> Ecto.Multi.update(:invite, Invite.changeset(invite, %{accepted_at: DateTime.truncate(now, :second)}))
        |> Repo.transaction()
        |> case do
          {:ok, %{membership: membership}} -> {:ok, membership}
          {:error, _, changeset, _} -> {:error, changeset}
        end
      end
  end
end
```

(Ensure `alias Requestmythos.Accounts.Invite`.)

- [ ] **Step 6: Migrate + test**

Run:
```bash
mise exec -- mix ecto.migrate
mise exec -- mix test test/requestmythos/accounts_test.exs
```
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add -A -- lib priv test
git commit -m "feat: add org invites with hashed tokens"
```

---

## Task 6: Tenant isolation guarantee + test

**Files:**
- Create: `test/requestmythos/tenant_isolation_test.exs`
- Modify: `lib/requestmythos/accounts.ex` (add `list_memberships/1` taking a Scope, scoped by org)

This task proves the scoping contract: a function that lists data takes a `Scope` and only ever returns the scope's org rows.

- [ ] **Step 1: Write failing test**

`test/requestmythos/tenant_isolation_test.exs`:

```elixir
defmodule Requestmythos.TenantIsolationTest do
  use Requestmythos.DataCase, async: true

  alias Requestmythos.Accounts
  import Requestmythos.AccountsFixtures

  test "list_memberships/1 only returns the scope's org members" do
    owner_a = user_fixture()
    owner_b = user_fixture()
    {:ok, %{org: org_a}} = Accounts.create_org_with_owner(%{name: "Org A"}, owner_a)
    {:ok, %{org: org_b}} = Accounts.create_org_with_owner(%{name: "Org B"}, owner_b)

    scope_a = Accounts.scope_for(owner_a, org_a)
    scope_b = Accounts.scope_for(owner_b, org_b)

    ids_a = Accounts.list_memberships(scope_a) |> Enum.map(& &1.user_id)
    ids_b = Accounts.list_memberships(scope_b) |> Enum.map(& &1.user_id)

    assert ids_a == [owner_a.id]
    assert ids_b == [owner_b.id]
    refute owner_b.id in ids_a
    refute owner_a.id in ids_b
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos/tenant_isolation_test.exs`
Expected: FAIL — `list_memberships/1` undefined.

- [ ] **Step 3: Implement scoped list**

In `lib/requestmythos/accounts.ex`:

```elixir
def list_memberships(%Scope{org: %Org{id: org_id}}) do
  Repo.all(from m in Membership, where: m.org_id == ^org_id)
end

def list_memberships(%Scope{org: nil}), do: []
```

- [ ] **Step 4: Run test**

Run: `mise exec -- mix test test/requestmythos/tenant_isolation_test.exs`
Expected: PASS.

- [ ] **Step 5: Full suite + strict compile**

Run:
```bash
mise exec -- mix test
mise exec -- mix compile --warnings-as-errors
```
Expected: all green, zero warnings.

- [ ] **Step 6: Commit**

```bash
git add -A -- lib test
git commit -m "feat: scoped membership listing with tenant-isolation test"
```

---

## Task 7: Web wiring — org context plug + minimal org UI

**Files:**
- Modify: `lib/requestmythos_web/user_auth.ex` (add `fetch_current_org`)
- Modify: `lib/requestmythos_web/router.ex`
- Create: `lib/requestmythos_web/controllers/org_controller.ex` + HTML
- Test: `test/requestmythos_web/controllers/org_controller_test.exs`

- [ ] **Step 1: Write failing controller test**

`test/requestmythos_web/controllers/org_controller_test.exs`:

```elixir
defmodule RequestmythosWeb.OrgControllerTest do
  use RequestmythosWeb.ConnCase, async: true

  import Requestmythos.AccountsFixtures

  setup :register_and_log_in_user

  test "POST /orgs creates an org and makes the user owner", %{conn: conn, user: user} do
    conn = post(conn, ~p"/orgs", org: %{name: "Acme"})
    assert redirected_to(conn) =~ "/"
    assert Requestmythos.Accounts.member_role_by_slug("acme", user) == :owner
  end
end
```

- [ ] **Step 2: Run, verify fail**

Run: `mise exec -- mix test test/requestmythos_web/controllers/org_controller_test.exs`
Expected: FAIL — route/controller/`member_role_by_slug` missing.

- [ ] **Step 3: Add helper**

In `lib/requestmythos/accounts.ex`:

```elixir
def get_org_by_slug(slug), do: Repo.get_by(Org, slug: slug)

def member_role_by_slug(slug, %User{} = user) do
  case get_org_by_slug(slug) do
    nil -> nil
    org -> member_role(org, user)
  end
end
```

- [ ] **Step 4: Controller**

`lib/requestmythos_web/controllers/org_controller.ex`:

```elixir
defmodule RequestmythosWeb.OrgController do
  use RequestmythosWeb, :controller

  alias Requestmythos.Accounts

  def create(conn, %{"org" => org_params}) do
    user = conn.assigns.current_scope.user

    case Accounts.create_org_with_owner(org_params, user) do
      {:ok, %{org: org}} ->
        conn
        |> put_flash(:info, "Org created")
        |> redirect(to: ~p"/orgs/#{org.slug}")

      {:error, _step, _changeset, _} ->
        conn
        |> put_flash(:error, "Could not create org")
        |> redirect(to: ~p"/")
    end
  end

  def show(conn, %{"slug" => slug}) do
    org = Accounts.get_org_by_slug(slug)
    render(conn, :show, org: org)
  end
end
```

Create a minimal `lib/requestmythos_web/controllers/org_html.ex` + `org_html/show.html.heex` rendering `@org.name`. (Match the generated controller/HTML pattern from `mix phx.gen.html` output style.)

- [ ] **Step 5: Routes**

In `lib/requestmythos_web/router.ex`, inside the authenticated `live_session`/`scope` that requires a logged-in user:

```elixir
post "/orgs", OrgController, :create
get "/orgs/:slug", OrgController, :show
```

(Place inside the `require_authenticated_user` pipeline scope generated by gen.auth.)

- [ ] **Step 6: Run test + suite**

Run:
```bash
mise exec -- mix test test/requestmythos_web/controllers/org_controller_test.exs
mise exec -- mix test
```
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add -A -- lib test
git commit -m "feat: org creation controller and show page"
```

---

## Self-review checklist (run before handing off Phase 1 as done)

- [ ] Every spec Phase-1 item present: users ✓ orgs ✓ memberships+roles ✓ invites ✓ Scope+org_id scoping ✓ tenant-leak test ✓
- [ ] `mise exec -- mix test` green
- [ ] `mise exec -- mix compile --warnings-as-errors` clean (type checker gate)
- [ ] No raw `Repo` query in a context function that omits an org scope (grep `from ` in `accounts.ex`; each domain list/get is org-scoped or explicitly user/global like auth)
- [ ] All commits made with explicit pathspecs

## Notes for the executor

- Always prefix mix/elixir with `mise exec --` (toolchain is mise-managed, not global).
- The repo has a destructive-command guard: never `rm -rf` inside the repo; never `git add -A` without a pathspec. Use explicit pathspecs.
- If `phx.gen.auth` output differs from assumptions (e.g. Scope builder named differently), adapt: the contract that matters is `Scope` carrying `user/org/role` and `scope_for/2` building it.
