defmodule Requestmythos.Proxy.Streaming do
  @moduledoc """
  Streams an Anthropic response to the client while metering cost and enforcing
  a live cutoff when the running cost reaches the allocation's remaining budget.

  Uses `Finch.stream_while/5` (via `Upstream.stream/5`) whose reducer natively
  returns `{:cont, acc}` / `{:halt, acc}`, so no throw/catch is needed.

  On completion or cutoff, settles the ledger via `Budget.settle/1` using the
  meter's final usage (not Anthropic-reported usage, which may be absent on cutoff).
  """
  import Plug.Conn
  alias Requestmythos.Proxy.{Upstream, SSE, Meter}
  alias Requestmythos.Budget

  @doc """
  Opens a chunked HTTP response to the client and streams the upstream response
  through SSE parsing and cost metering.
  """
  def run(conn, raw_body, master_key, alloc, model) do
    remaining = Budget.allocation_remaining(alloc)
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

    initial = %{
      conn: conn,
      sse: SSE.new(),
      meter: Meter.new(model, remaining),
      halted: false
    }

    final =
      case Upstream.stream("/v1/messages", raw_body, master_key, initial, &handle/2) do
        {:ok, acc} -> acc
        # {:error, reason, acc} — partial acc still has meter data for settlement
        {:error, _reason, acc} -> acc
      end

    settle(final, alloc, model)
    final.conn
  end

  # Ignore status line from upstream (we already sent 200 to client)
  defp handle({:status, _s}, acc), do: {:cont, acc}
  # Ignore upstream headers
  defp handle({:headers, _h}, acc), do: {:cont, acc}

  defp handle({:data, bytes}, %{conn: conn, sse: sse, meter: meter} = acc) do
    # Re-emit raw SSE bytes to the client
    {:ok, conn} = chunk(conn, bytes)

    # Parse SSE frames and update the meter
    {sse, events} = SSE.feed(sse, bytes)
    meter = Enum.reduce(events, meter, &Meter.handle_event(&2, &1))

    acc = %{acc | conn: conn, sse: sse, meter: meter}

    case Meter.decision(meter) do
      # Native halt via stream_while/5 — no throw/catch needed
      :cutoff -> {:halt, %{acc | halted: true}}
      :continue -> {:cont, acc}
    end
  end

  defp settle(%{meter: meter}, alloc, model) do
    usage = Meter.final_usage(meter)

    if usage.input_tokens > 0 or usage.output_tokens > 0 do
      Budget.settle(%{
        allocation: alloc,
        model: model,
        usage: usage,
        upstream_request_id: nil
      })
    end
  end
end
