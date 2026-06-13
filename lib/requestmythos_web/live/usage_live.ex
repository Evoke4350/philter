defmodule RequestmythosWeb.UsageLive do
  use RequestmythosWeb, :live_view
  alias Requestmythos.Budget

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.scope
    today = Date.utc_today()

    {:ok,
     assign(socket,
       org: scope.org,
       entries: Budget.list_user_ledger_entries(scope),
       allocations: Budget.list_user_allocations(scope),
       pool_remaining: Budget.pool_remaining(scope.org, today)
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <.header>{@org.name} — usage</.header>
      <p>Weekly pool remaining: ${@pool_remaining}</p>

      <nav class="flex gap-4 mt-2">
        <.link navigate={~p"/orgs/#{@org.slug}"}>Dashboard</.link>
      </nav>

      <h2 class="text-lg font-semibold mt-6">Ledger entries</h2>
      <.table id="ledger-table" rows={@entries}>
        <:col :let={e} label="Kind">{e.kind}</:col>
        <:col :let={e} label="Amount">{e.amount}</:col>
        <:col :let={e} label="Input tokens">{e.input_tokens}</:col>
        <:col :let={e} label="Output tokens">{e.output_tokens}</:col>
        <:col :let={e} label="Request ID">{e.upstream_request_id}</:col>
        <:col :let={e} label="Date">{e.inserted_at}</:col>
      </.table>
    </Layouts.app>
    """
  end
end
