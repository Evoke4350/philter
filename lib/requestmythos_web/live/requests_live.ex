defmodule RequestmythosWeb.RequestsLive do
  use RequestmythosWeb, :live_view
  alias Requestmythos.Requests

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.scope
    requests = load_requests_with_tallies(scope)

    {:ok,
     assign(socket,
       org: scope.org,
       requests: requests
     )}
  end

  @impl true
  def handle_event("vote", %{"id" => id_raw, "value" => value}, socket) do
    scope = socket.assigns.scope

    with {id, ""} <- Integer.parse(to_string(id_raw)),
         req when not is_nil(req) <- Requests.get_request(scope, id) do
      direction =
        case value do
          "up" -> :up
          "down" -> :down
          _ -> :invalid
        end

      if direction == :invalid do
        {:noreply, put_flash(socket, :error, "Invalid vote value")}
      else
        Requests.cast_vote(scope, req, direction)
        requests = load_requests_with_tallies(scope)
        {:noreply, assign(socket, requests: requests)}
      end
    else
      nil ->
        {:noreply, put_flash(socket, :error, "Request not found")}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid request id")}
    end
  end

  defp load_requests_with_tallies(scope) do
    scope
    |> Requests.list_requests()
    |> Enum.map(fn req ->
      tally = Requests.vote_tally(scope, req)
      Map.put(req, :tally, tally)
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <.header>{@org.name} — requests</.header>

      <div id="requests-list" class="mt-4 space-y-4">
        <div :for={req <- @requests} id={"request-#{req.id}"} class="border rounded p-4">
          <p class="font-medium">{req.justification}</p>
          <p class="text-sm text-base-content/70">Status: {req.status}</p>
          <div class="mt-2 flex gap-4 items-center">
            <button
              phx-click="vote"
              phx-value-id={req.id}
              phx-value-value="up"
              class="btn btn-sm"
            >
              ▲ {req.tally.up}
            </button>
            <button
              phx-click="vote"
              phx-value-id={req.id}
              phx-value-value="down"
              class="btn btn-sm"
            >
              ▼ {req.tally.down}
            </button>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
