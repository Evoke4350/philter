defmodule RequestmythosWeb.AdminLive do
  use RequestmythosWeb, :live_view
  alias Requestmythos.{Requests, Accounts}

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.scope

    if scope.role not in [:owner, :admin] do
      {:ok,
       socket
       |> put_flash(:error, "Admin access required")
       |> push_navigate(to: ~p"/orgs/#{scope.org.slug}")}
    else
      {:ok,
       assign(socket,
         org: scope.org,
         requests: pending_requests(scope),
         members: Accounts.list_memberships(scope),
         budget_form: to_form(%{"weekly_budget" => scope.org.weekly_budget}, as: :org)
       )}
    end
  end

  @impl true
  def handle_event("approve", params, socket) do
    scope = socket.assigns.scope
    %{"request_id" => id, "approval" => %{"granted_amount" => amt, "expires_at" => exp}} = params

    with {id_int, ""} <- Integer.parse(id || ""),
         false <- (exp == nil or String.trim(exp) == ""),
         {:ok, naive} <- NaiveDateTime.from_iso8601(exp <> ":00"),
         {:ok, expires_at} <- DateTime.from_naive(naive, "Etc/UTC"),
         {_, _} <- Decimal.parse(amt || "") do
      case Requests.get_request(scope, id_int) do
        nil ->
          {:noreply, put_flash(socket, :error, "Request not found")}

        req ->
          attrs = %{
            granted_amount: Decimal.new(amt),
            expires_at: expires_at,
            today: Date.utc_today()
          }

          case Requests.approve_request(scope, req, attrs) do
            {:ok, _result} ->
              {:noreply,
               socket
               |> put_flash(:info, "Request approved")
               |> assign(requests: pending_requests(scope))}

            {:error, :insufficient_pool} ->
              {:noreply, put_flash(socket, :error, "Insufficient pool budget")}

            {:error, reason} when is_atom(reason) ->
              {:noreply, put_flash(socket, :error, "Could not approve: #{reason}")}

            {:error, _cs} ->
              {:noreply, put_flash(socket, :error, "Could not approve request")}
          end
      end
    else
      true ->
        {:noreply, put_flash(socket, :error, "Pick an expiry date")}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid input")}
    end
  end

  @impl true
  def handle_event("deny", %{"id" => id}, socket) do
    scope = socket.assigns.scope
    id = String.to_integer(id)

    case Requests.get_request(scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "Request not found")}

      req ->
        case Requests.deny_request(scope, req, nil) do
          {:ok, _req} ->
            {:noreply,
             socket
             |> put_flash(:info, "Request denied")
             |> assign(requests: pending_requests(scope))}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Could not deny request")}
        end
    end
  end

  @impl true
  def handle_event("toggle_cache_optimization", _params, socket) do
    if socket.assigns.scope.role in [:owner, :admin] do
      {:ok, org} = Accounts.set_cache_optimization(socket.assigns.org, !socket.assigns.org.cache_optimization)
      {:noreply, socket |> assign(org: org) |> put_flash(:info, "Cache optimization #{if org.cache_optimization, do: "enabled", else: "disabled"}")}
    else
      {:noreply, put_flash(socket, :error, "Admin access required")}
    end
  end

  @impl true
  def handle_event("toggle_context_compression", _params, socket) do
    if socket.assigns.scope.role in [:owner, :admin] do
      {:ok, org} = Accounts.set_context_compression(socket.assigns.org, !socket.assigns.org.context_compression)
      {:noreply, socket |> assign(org: org) |> put_flash(:info, "Context compression #{if org.context_compression, do: "enabled", else: "disabled"}")}
    else
      {:noreply, put_flash(socket, :error, "Admin access required")}
    end
  end

  @impl true
  def handle_event("set_budget", %{"org" => %{"weekly_budget" => v}}, socket) do
    if socket.assigns.scope.role not in [:owner, :admin] do
      {:noreply, put_flash(socket, :error, "Admin access required")}
    else
      case Decimal.parse(v || "") do
        {amount, ""} ->
          case Accounts.set_weekly_budget(socket.assigns.org, amount) do
            {:ok, org} ->
              {:noreply,
               socket
               |> put_flash(:info, "Weekly budget updated")
               |> assign(
                 org: org,
                 budget_form: to_form(%{"weekly_budget" => org.weekly_budget}, as: :org)
               )}

            {:error, _cs} ->
              {:noreply, put_flash(socket, :error, "Could not update budget")}
          end

        _ ->
          {:noreply, put_flash(socket, :error, "Invalid budget amount")}
      end
    end
  end

  defp pending_requests(scope) do
    scope
    |> Requests.list_requests()
    |> Enum.filter(&(&1.status == :pending))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <.header>{@org.name} — admin</.header>

      <h2 class="text-lg font-semibold mt-6">Pending requests</h2>
      <div id="pending-requests" class="mt-4 space-y-4">
        <div :for={req <- @requests} id={"request-#{req.id}"} class="border rounded p-4">
          <p class="font-medium">{req.justification}</p>
          <p class="text-sm text-base-content/70">Requested: ${req.requested_amount}</p>

          <.form
            for={to_form(%{"granted_amount" => req.requested_amount, "expires_at" => ""}, as: :approval)}
            id={"approve-#{req.id}"}
            phx-submit="approve"
          >
            <input type="hidden" name="request_id" value={req.id} />
            <.input
              name="approval[granted_amount]"
              type="number"
              label="Granted amount ($)"
              value={req.requested_amount}
              step="0.01"
              min="0.01"
            />
            <.input
              name="approval[expires_at]"
              type="datetime-local"
              label="Expires at"
              value=""
            />
            <button type="submit" class="btn btn-primary">Approve</button>
          </.form>

          <button
            phx-click="deny"
            phx-value-id={req.id}
            class="btn btn-sm btn-error mt-2"
          >
            Deny
          </button>
        </div>
        <p :if={@requests == []}>No pending requests.</p>
      </div>

      <h2 class="text-lg font-semibold mt-6">Weekly budget</h2>
      <.form for={@budget_form} id="budget-form" phx-submit="set_budget">
        <.input field={@budget_form[:weekly_budget]} type="number" label="Weekly budget ($)" step="0.01" min="0" />
        <.button>Update budget</.button>
      </.form>

      <h2 class="text-lg font-semibold mt-6">Cache optimization</h2>
      <p class="text-sm text-base-content/70 mt-1">
        Injects prompt-cache breakpoints on tools + system prompt (90% input-cache discount on cache hits).
        Stretches your weekly budget on repeated agent loops.
      </p>
      <div class="mt-2 flex items-center gap-4">
        <span class="text-sm">Status: <strong>{if @org.cache_optimization, do: "Enabled", else: "Disabled"}</strong></span>
        <button phx-click="toggle_cache_optimization" class="btn btn-sm btn-outline">
          {if @org.cache_optimization, do: "Disable", else: "Enable"}
        </button>
      </div>

      <h2 class="text-lg font-semibold mt-6">Context compression</h2>
      <p class="text-sm text-base-content/70 mt-1">
        Compress large tool outputs before they reach Claude (fewer input tokens, lower spend).
        Originals are recoverable via an injected retrieve tool on non-streaming requests.
      </p>
      <div class="mt-2 flex items-center gap-4">
        <span class="text-sm">Status: <strong>{if @org.context_compression, do: "Enabled", else: "Disabled"}</strong></span>
        <button phx-click="toggle_context_compression" class="btn btn-sm btn-outline">
          {if @org.context_compression, do: "Disable", else: "Enable"}
        </button>
      </div>

      <h2 class="text-lg font-semibold mt-6">Members</h2>
      <.table id="members-table" rows={@members}>
        <:col :let={m} label="User ID">{m.user_id}</:col>
        <:col :let={m} label="Role">{m.role}</:col>
      </.table>
    </Layouts.app>
    """
  end
end
