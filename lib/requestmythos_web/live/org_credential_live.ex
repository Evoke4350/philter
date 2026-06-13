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
         |> push_navigate(to: ~p"/")}

      org ->
        role = Accounts.member_role(org, user)

        if role in [:owner, :admin] do
          {:ok,
           assign(socket,
             org: org,
             hint: Store.key_hint(org),
             form: to_form(%{"anthropic_key" => ""}, as: :credential)
           )}
        else
          {:ok,
           socket
           |> put_flash(:error, "Admins only")
           |> push_navigate(to: ~p"/")}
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
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <.header>Anthropic master key — {@org.name}</.header>
      <p :if={@hint}>Current key: <span>••••{@hint}</span></p>
      <p :if={is_nil(@hint)}>No key set yet.</p>
      <.form for={@form} id="credential-form" phx-submit="save">
        <.input field={@form[:anthropic_key]} type="password" label="New Anthropic key" />
        <.button>Save key</.button>
      </.form>
    </Layouts.app>
    """
  end
end
