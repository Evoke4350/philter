defmodule RequestmythosWeb.DashboardLive do
  use RequestmythosWeb, :live_view
  alias Requestmythos.{Requests, Budget, Catalog, ProxyTokens}

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.scope
    today = Date.utc_today()

    {:ok,
     assign(socket,
       org: scope.org,
       role: scope.role,
       requests: Requests.list_requests(scope),
       allocations: Budget.list_user_allocations(scope),
       pool_remaining: Budget.pool_remaining(scope.org, today),
       models: Catalog.list_active_models(),
       form: to_form(%{"model_id" => "", "requested_amount" => "", "justification" => ""}, as: :request),
       issued_token: nil,
       issued_for: nil
     )}
  end

  @impl true
  def handle_event("create_request", %{"request" => params}, socket) do
    scope = socket.assigns.scope

    with {model_id, ""} <- Integer.parse(params["model_id"] || ""),
         {_, _} <- Decimal.parse(params["requested_amount"] || "") do
      attrs = %{
        model_id: model_id,
        requested_amount: Decimal.new(params["requested_amount"]),
        justification: params["justification"]
      }

      case Requests.create_request(scope, attrs) do
        {:ok, _req} ->
          {:noreply,
           socket
           |> assign(
             requests: Requests.list_requests(scope),
             form: to_form(%{"model_id" => "", "requested_amount" => "", "justification" => ""}, as: :request)
           )}

        {:error, cs} ->
          {:noreply, assign(socket, form: to_form(cs, as: :request))}
      end
    else
      _ ->
        {:noreply, put_flash(socket, :error, "Invalid model or amount")}
    end
  end

  @impl true
  def handle_event("issue_token", %{"id" => id}, socket) do
    id = String.to_integer(id)

    case Enum.find(socket.assigns.allocations, fn a -> a.id == id end) do
      nil ->
        {:noreply, put_flash(socket, :error, "Allocation not found")}

      alloc ->
        case ProxyTokens.issue(alloc) do
          {:ok, {_token, raw}} ->
            {:noreply, assign(socket, issued_token: raw, issued_for: id)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to issue token")}
        end
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <.header>{@org.name} — dashboard</.header>
      <p>Weekly pool remaining: ${@pool_remaining}</p>

      <nav class="flex gap-4 mt-2">
        <.link navigate={~p"/orgs/#{@org.slug}/requests"}>Requests</.link>
        <.link :if={@role in [:owner, :admin]} navigate={~p"/orgs/#{@org.slug}/admin"}>Admin</.link>
        <.link navigate={~p"/orgs/#{@org.slug}/usage"}>Usage</.link>
      </nav>

      <h2 class="text-lg font-semibold mt-6">Submit a usage request</h2>
      <.form for={@form} id="request-form" phx-submit="create_request">
        <.input
          field={@form[:model_id]}
          type="select"
          label="Model"
          options={Enum.map(@models, &{&1.name, &1.id})}
          prompt="Select a model"
        />
        <.input field={@form[:requested_amount]} type="number" label="Requested amount ($)" step="0.01" min="0.01" />
        <.input field={@form[:justification]} type="textarea" label="Justification" />
        <button type="submit" class="btn btn-primary">Submit request</button>
      </.form>

      <h2 class="text-lg font-semibold mt-6">My requests</h2>
      <.table id="requests-table" rows={@requests}>
        <:col :let={r} label="Model">{r.model_id}</:col>
        <:col :let={r} label="Amount">{r.requested_amount}</:col>
        <:col :let={r} label="Status">{r.status}</:col>
        <:col :let={r} label="Justification">{r.justification}</:col>
      </.table>

      <h2 class="text-lg font-semibold mt-6">My allocations</h2>
      <.table id="allocations-table" rows={@allocations}>
        <:col :let={a} label="Model">{a.model && a.model.name}</:col>
        <:col :let={a} label="Granted">{a.granted_amount}</:col>
        <:col :let={a} label="Remaining">{Budget.allocation_remaining(a)}</:col>
        <:col :let={a} label="Status">{a.status}</:col>
        <:action :let={a}>
          <button
            :if={a.status == :active}
            phx-click="issue_token"
            phx-value-id={a.id}
            class="btn btn-sm btn-outline"
          >
            Issue proxy token
          </button>
        </:action>
      </.table>

      <div :if={@issued_token} class="mt-6 p-4 border border-warning rounded">
        <p class="font-semibold text-warning">Your proxy token (shown once — copy it now):</p>
        <pre class="mt-2 text-sm font-mono break-all">{@issued_token}</pre>
        <p class="mt-4 font-semibold">Set up snippet:</p>
        <pre class="mt-1 text-sm font-mono"><code>ANTHROPIC_BASE_URL={RequestmythosWeb.Endpoint.url() <> "/proxy"}</code>
          <code>ANTHROPIC_API_KEY={@issued_token}</code></pre>
      </div>
    </Layouts.app>
    """
  end
end
