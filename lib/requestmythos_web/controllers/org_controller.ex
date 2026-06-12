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
