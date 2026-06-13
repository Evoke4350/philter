defmodule RequestmythosWeb.OrgScope do
  import Phoenix.Component
  import Phoenix.LiveView
  use RequestmythosWeb, :verified_routes
  alias Requestmythos.Accounts

  def on_mount(:default, %{"slug" => slug}, _session, socket) do
    user = socket.assigns.current_scope.user

    case Accounts.get_member_org_by_slug(user, slug) do
      nil ->
        {:halt, socket |> put_flash(:error, "Not found") |> push_navigate(to: ~p"/")}

      org ->
        scope = Accounts.scope_for(user, org)
        {:cont, assign(socket, scope: scope)}
    end
  end

  def on_mount(:default, _params, _session, socket), do: {:cont, socket}
end
