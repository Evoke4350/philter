defmodule Requestmythos.Accounts do
  @moduledoc """
  The Accounts context.
  """

  import Ecto.Query, warn: false
  alias Requestmythos.Repo

  alias Requestmythos.Accounts.{User, UserToken, UserNotifier, Org, Membership, Scope, Invite}

  ## Database getters

  @doc """
  Gets a user by email.

  ## Examples

      iex> get_user_by_email("foo@example.com")
      %User{}

      iex> get_user_by_email("unknown@example.com")
      nil

  """
  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: email)
  end

  @doc """
  Gets a user by email and password.

  ## Examples

      iex> get_user_by_email_and_password("foo@example.com", "correct_password")
      %User{}

      iex> get_user_by_email_and_password("foo@example.com", "invalid_password")
      nil

  """
  def get_user_by_email_and_password(email, password)
      when is_binary(email) and is_binary(password) do
    user = Repo.get_by(User, email: email)
    if User.valid_password?(user, password), do: user
  end

  @doc """
  Gets a single user.

  Raises `Ecto.NoResultsError` if the User does not exist.

  ## Examples

      iex> get_user!(123)
      %User{}

      iex> get_user!(456)
      ** (Ecto.NoResultsError)

  """
  def get_user!(id), do: Repo.get!(User, id)

  ## User registration

  @doc """
  Registers a user.

  ## Examples

      iex> register_user(%{field: value})
      {:ok, %User{}}

      iex> register_user(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def register_user(attrs) do
    %User{}
    |> User.email_changeset(attrs)
    |> Repo.insert()
  end

  ## Settings

  @doc """
  Checks whether the user is in sudo mode.

  The user is in sudo mode when the last authentication was done no further
  than 20 minutes ago. The limit can be given as second argument in minutes.
  """
  def sudo_mode?(user, minutes \\ -20)

  def sudo_mode?(%User{authenticated_at: ts}, minutes) when is_struct(ts, DateTime) do
    DateTime.after?(ts, DateTime.utc_now() |> DateTime.add(minutes, :minute))
  end

  def sudo_mode?(_user, _minutes), do: false

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user email.

  See `Requestmythos.Accounts.User.email_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_email(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_email(user, attrs \\ %{}, opts \\ []) do
    User.email_changeset(user, attrs, opts)
  end

  @doc """
  Updates the user email using the given token.

  If the token matches, the user email is updated and the token is deleted.
  """
  def update_user_email(user, token) do
    context = "change:#{user.email}"

    Repo.transact(fn ->
      with {:ok, query} <- UserToken.verify_change_email_token_query(token, context),
           %UserToken{sent_to: email} <- Repo.one(query),
           {:ok, user} <- Repo.update(User.email_changeset(user, %{email: email})),
           {_count, _result} <-
             Repo.delete_all(from(UserToken, where: [user_id: ^user.id, context: ^context])) do
        {:ok, user}
      else
        _ -> {:error, :transaction_aborted}
      end
    end)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user password.

  See `Requestmythos.Accounts.User.password_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_password(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_password(user, attrs \\ %{}, opts \\ []) do
    User.password_changeset(user, attrs, opts)
  end

  @doc """
  Updates the user password.

  Returns a tuple with the updated user, as well as a list of expired tokens.

  ## Examples

      iex> update_user_password(user, %{password: ...})
      {:ok, {%User{}, [...]}}

      iex> update_user_password(user, %{password: "too short"})
      {:error, %Ecto.Changeset{}}

  """
  def update_user_password(user, attrs) do
    user
    |> User.password_changeset(attrs)
    |> update_user_and_delete_all_tokens()
  end

  ## Session

  @doc """
  Generates a session token.
  """
  def generate_user_session_token(user) do
    {token, user_token} = UserToken.build_session_token(user)
    Repo.insert!(user_token)
    token
  end

  @doc """
  Gets the user with the given signed token.

  If the token is valid `{user, token_inserted_at}` is returned, otherwise `nil` is returned.
  """
  def get_user_by_session_token(token) do
    {:ok, query} = UserToken.verify_session_token_query(token)
    Repo.one(query)
  end

  @doc """
  Gets the user with the given magic link token.
  """
  def get_user_by_magic_link_token(token) do
    with {:ok, query} <- UserToken.verify_magic_link_token_query(token),
         {user, _token} <- Repo.one(query) do
      user
    else
      _ -> nil
    end
  end

  @doc """
  Logs the user in by magic link.

  There are three cases to consider:

  1. The user has already confirmed their email. They are logged in
     and the magic link is expired.

  2. The user has not confirmed their email and no password is set.
     In this case, the user gets confirmed, logged in, and all tokens -
     including session ones - are expired. In theory, no other tokens
     exist but we delete all of them for best security practices.

  3. The user has not confirmed their email but a password is set.
     This cannot happen in the default implementation but may be the
     source of security pitfalls. See the "Mixing magic link and password registration" section of
     `mix help phx.gen.auth`.
  """
  def login_user_by_magic_link(token) do
    {:ok, query} = UserToken.verify_magic_link_token_query(token)

    case Repo.one(query) do
      # Prevent session fixation attacks by disallowing magic links for unconfirmed users with password
      {%User{confirmed_at: nil, hashed_password: hash}, _token} when not is_nil(hash) ->
        raise """
        magic link log in is not allowed for unconfirmed users with a password set!

        This cannot happen with the default implementation, which indicates that you
        might have adapted the code to a different use case. Please make sure to read the
        "Mixing magic link and password registration" section of `mix help phx.gen.auth`.
        """

      {%User{confirmed_at: nil} = user, _token} ->
        user
        |> User.confirm_changeset()
        |> update_user_and_delete_all_tokens()

      {user, token} ->
        Repo.delete!(token)
        {:ok, {user, []}}

      nil ->
        {:error, :not_found}
    end
  end

  @doc ~S"""
  Delivers the update email instructions to the given user.

  ## Examples

      iex> deliver_user_update_email_instructions(user, current_email, &url(~p"/users/settings/confirm-email/#{&1}"))
      {:ok, %{to: ..., body: ...}}

  """
  def deliver_user_update_email_instructions(%User{} = user, current_email, update_email_url_fun)
      when is_function(update_email_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "change:#{current_email}")

    Repo.insert!(user_token)
    UserNotifier.deliver_update_email_instructions(user, update_email_url_fun.(encoded_token))
  end

  @doc """
  Delivers the magic link login instructions to the given user.
  """
  def deliver_login_instructions(%User{} = user, magic_link_url_fun)
      when is_function(magic_link_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "login")
    Repo.insert!(user_token)
    UserNotifier.deliver_login_instructions(user, magic_link_url_fun.(encoded_token))
  end

  @doc """
  Deletes the signed token with the given context.
  """
  def delete_user_session_token(token) do
    Repo.delete_all(from(UserToken, where: [token: ^token, context: "session"]))
    :ok
  end

  ## Orgs

  @spec create_org(map()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
  def create_org(attrs) do
    %Org{}
    |> Org.changeset(attrs)
    |> Repo.insert()
  end

  @spec create_org_with_owner(map(), User.t()) ::
          {:ok, %{org: Org.t(), membership: Membership.t()}}
          | {:error, atom(), Ecto.Changeset.t(), map()}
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

  @spec member_role(Org.t(), User.t()) :: :owner | :admin | :member | nil
  def member_role(%Org{} = org, %User{} = user) do
    Repo.one(
      from m in Membership,
        where: m.org_id == ^org.id and m.user_id == ^user.id,
        select: m.role
    )
  end

  @spec scope_for(User.t(), Org.t()) :: Scope.t()
  def scope_for(%User{} = user, %Org{} = org) do
    role = member_role(org, user)
    base = Scope.for_user(user)
    if role, do: Scope.put_org(base, org, role), else: base
  end

  @spec set_weekly_budget(Org.t(), Decimal.t()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
  def set_weekly_budget(%Org{} = org, amount) do
    org |> Org.budget_changeset(%{weekly_budget: amount}) |> Repo.update()
  end

  @spec set_cache_optimization(Org.t(), boolean()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
  def set_cache_optimization(%Org{} = org, enabled) when is_boolean(enabled) do
    org |> Org.cache_optimization_changeset(%{cache_optimization: enabled}) |> Repo.update()
  end

  @spec set_context_compression(Org.t(), boolean()) :: {:ok, Org.t()} | {:error, Ecto.Changeset.t()}
  def set_context_compression(%Org{} = org, enabled) when is_boolean(enabled) do
    org |> Org.context_compression_changeset(%{context_compression: enabled}) |> Repo.update()
  end

  @spec get_org!(integer()) :: Org.t()
  def get_org!(id), do: Repo.get!(Org, id)

  @spec get_org_by_slug(String.t()) :: Org.t() | nil
  def get_org_by_slug(slug), do: Repo.get_by(Org, slug: slug)

  @spec get_member_org_by_slug(User.t(), String.t()) :: Org.t() | nil
  def get_member_org_by_slug(%User{} = user, slug) do
    Repo.one(
      from o in Org,
        join: m in Membership,
        on: m.org_id == o.id and m.user_id == ^user.id,
        where: o.slug == ^slug
    )
  end

  @spec member_role_by_slug(String.t(), User.t()) :: :owner | :admin | :member | nil
  def member_role_by_slug(slug, %User{} = user) do
    case get_org_by_slug(slug) do
      nil -> nil
      org -> member_role(org, user)
    end
  end

  ## Scoped queries

  @spec list_memberships(Scope.t()) :: [Membership.t()]
  def list_memberships(%Scope{org: %Org{id: org_id}}) do
    Repo.all(from m in Membership, where: m.org_id == ^org_id)
  end

  def list_memberships(%Scope{org: nil}), do: []

  ## Invites

  @invite_ttl_days 7

  @spec create_invite(Scope.t(), String.t(), :owner | :admin | :member) ::
          {:ok, {Invite.t(), String.t()}} | {:error, :unauthorized} | {:error, Ecto.Changeset.t()}
  def create_invite(%Scope{org: %Org{} = org, role: inviter_role}, email, role)
      when role in [:owner, :admin, :member] do
    cond do
      inviter_role not in [:owner, :admin] ->
        {:error, :unauthorized}

      role == :owner and inviter_role != :owner ->
        {:error, :unauthorized}

      true ->
        raw = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
        hash = :crypto.hash(:sha256, raw)

        expires_at =
          DateTime.utc_now()
          |> DateTime.add(@invite_ttl_days * 86_400, :second)
          |> DateTime.truncate(:second)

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
  end

  # BEARER-TOKEN NOTE: the invite token is a bearer capability — the stored
  # `email` field is NOT enforced against the accepting user. This is intentional:
  # it allows forwarding invites without re-issuing them. Expiry and the
  # `accepted_at` guard are checked at the application level (low-risk TOCTOU);
  # the memberships unique index on (org_id, user_id) is the backstop that
  # prevents a user from being added twice regardless of race conditions.
  @spec accept_invite(String.t(), User.t()) ::
          {:ok, Membership.t()}
          | {:error, :invalid_token}
          | {:error, :expired}
          | {:error, :already_member}
          | {:error, Ecto.Changeset.t()}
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
            {:ok, %{membership: membership}} ->
              {:ok, membership}

            {:error, :membership, changeset, _} ->
              if unique_constraint_error?(changeset, [:org_id, :user_id]) do
                {:error, :already_member}
              else
                {:error, changeset}
              end

            {:error, _, changeset, _} ->
              {:error, changeset}
          end
        end
    end
  end

  defp unique_constraint_error?(changeset, fields) do
    Enum.any?(changeset.errors, fn {field, {_msg, opts}} ->
      field in fields and Keyword.get(opts, :constraint) == :unique
    end)
  end

  ## Token helper

  defp update_user_and_delete_all_tokens(changeset) do
    Repo.transact(fn ->
      with {:ok, user} <- Repo.update(changeset) do
        tokens_to_expire = Repo.all_by(UserToken, user_id: user.id)

        Repo.delete_all(from(t in UserToken, where: t.id in ^Enum.map(tokens_to_expire, & &1.id)))

        {:ok, {user, tokens_to_expire}}
      end
    end)
  end
end
