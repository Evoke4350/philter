defmodule Requestmythos.Proxy.Streaming do
  @moduledoc """
  Streams an Anthropic response to the client while metering cost and enforcing
  a live cutoff when the running cost reaches the allocation's remaining budget.

  Uses `Finch.stream_while/5` (via `Upstream.stream/5`) whose reducer natively
  returns `{:cont, acc}` / `{:halt, acc}`, so no throw/catch is needed.

  On completion or cutoff, settles the ledger via `Budget.settle/1` using the
  meter's final usage (not Anthropic-reported usage, which may be absent on cutoff).

  ## Status propagation (I1)

  We do NOT open the chunked response until we receive the upstream `{:status, s}`
  event. The chunked response is opened on the first `{:headers, _}` or `{:data, _}`
  event, using the real upstream status code. This means a 500 from Anthropic is
  correctly forwarded to the client rather than silently mapped to 200.

  ## Settle-exactly-once guarantee (C1)

  `run/5` wraps the stream loop in `try/after`. The `after` block always calls
  `settle/3` using the last accumulator stored in a local variable that is updated
  on every iteration via the try's return value.  Because the `after` block runs
  regardless of whether the `try` body returns normally, raises, or throws, this
  guarantees settle is called exactly once on every exit path:

  - Normal completion
  - Caller-initiated cutoff (`:halt`)
  - Client disconnect (`chunk/2` → `{:error, :closed}` → clean `:halt`, no raise)
  - Upstream Finch error (returns `{:error, reason, partial_acc}`)
  - Any unexpected raise from inside the reducer

  ## Client-disconnect handling (C1)

  `Plug.Conn.chunk/2` returns `{:error, :closed}` when the client has disconnected.
  We match on this in `handle/2` and return `{:halt, acc}` (with `halted: true`),
  closing the upstream connection cleanly instead of raising a MatchError.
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
    conn = put_resp_content_type(conn, "text/event-stream")

    initial = %{
      conn: conn,
      sse: SSE.new(),
      meter: Meter.new(model, remaining),
      halted: false,
      # upstream status, populated by the {:status, s} handler before send_chunked
      upstream_status: 200,
      # true once send_chunked has been called
      chunked_open: false
    }

    # Reset the per-request settle holder BEFORE the stream starts. The connection
    # process is reused across keep-alive requests; without this reset, an upstream
    # error before the first event would make the `after` block settle a STALE acc
    # from a previous request against THIS allocation (cross-request mis-billing).
    Process.put(:streaming_acc, initial)

    # try/after guarantees settle runs on every exit path (C1)
    final =
      try do
        case Upstream.stream("/v1/messages", raw_body, master_key, initial, &handle/2) do
          {:ok, acc} -> acc
          # partial acc still has meter data for settlement (settle runs in `after`)
          {:error, _reason, acc} -> acc
        end
      after
        # `final` is not yet bound here — we use a different name inside `after`
        # to avoid the "variable used before binding" issue.  The `after` block
        # runs BEFORE the try-expression value is returned, so we cannot read
        # `final` here.  Instead we store the last-known accumulator via the
        # process dictionary so the after block can always reach it.
        last_acc = Process.get(:streaming_acc, initial)
        settle(last_acc, alloc, model)
      end

    final.conn
  end

  # ── Upstream event handlers ──────────────────────────────────────────────────

  # Store the real upstream status; we haven't sent anything to the client yet.
  defp handle({:status, s}, acc) do
    Process.put(:streaming_acc, acc)
    {:cont, %{acc | upstream_status: s}}
  end

  # Open the chunked response on the first headers event using the real status.
  defp handle({:headers, _h}, %{chunked_open: false} = acc) do
    acc = open_chunked(acc)
    Process.put(:streaming_acc, acc)
    {:cont, acc}
  end

  defp handle({:headers, _h}, acc) do
    Process.put(:streaming_acc, acc)
    {:cont, acc}
  end

  defp handle({:data, bytes}, %{chunked_open: false} = acc) do
    # If we somehow get data before headers, open the chunked response now.
    acc = open_chunked(acc)
    do_data(bytes, acc)
  end

  defp handle({:data, bytes}, acc), do: do_data(bytes, acc)

  # ── Internal helpers ─────────────────────────────────────────────────────────

  defp open_chunked(%{conn: conn, upstream_status: status} = acc) do
    conn = send_chunked(conn, status)
    %{acc | conn: conn, chunked_open: true}
  end

  defp do_data(bytes, %{conn: conn, sse: sse, meter: meter} = acc) do
    # Re-emit raw SSE bytes to the client.
    case chunk(conn, bytes) do
      {:ok, conn} ->
        # Parse SSE frames and update the meter.
        {sse, events} = SSE.feed(sse, bytes)
        meter = Enum.reduce(events, meter, &Meter.handle_event(&2, &1))
        acc = %{acc | conn: conn, sse: sse, meter: meter}
        Process.put(:streaming_acc, acc)

        case Meter.decision(meter) do
          # Native halt via stream_while/5 — no throw/catch needed
          :cutoff -> {:halt, %{acc | halted: true}}
          :continue -> {:cont, acc}
        end

      {:error, _reason} ->
        # Client disconnected — clean halt, no raise.  The upstream is closed
        # naturally when stream_while/5 processes the {:halt, acc} return.
        acc = %{acc | halted: true}
        Process.put(:streaming_acc, acc)
        {:halt, acc}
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
