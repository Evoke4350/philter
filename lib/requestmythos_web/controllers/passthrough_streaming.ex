defmodule RequestmythosWeb.PassthroughStreaming do
  @moduledoc "Relays an Anthropic streaming response in passthrough mode (no cutoff, no budget)."
  import Plug.Conn
  alias Requestmythos.Proxy.Upstream

  def run(conn, body, headers) do
    initial = %{conn: put_resp_content_type(conn, "text/event-stream"), status: 200, open: false}

    final =
      case Upstream.stream_with_headers("/v1/messages", body, headers, initial, &handle/2) do
        {:ok, acc} -> acc
        {:error, _reason, acc} -> acc
      end

    final.conn
  end

  defp handle({:status, s}, acc), do: {:cont, %{acc | status: s}}

  defp handle({:headers, _h}, %{open: false} = acc), do: {:cont, open(acc)}
  defp handle({:headers, _h}, acc), do: {:cont, acc}

  defp handle({:data, bytes}, %{open: false} = acc), do: do_data(bytes, open(acc))
  defp handle({:data, bytes}, acc), do: do_data(bytes, acc)

  defp open(%{conn: conn, status: status} = acc),
    do: %{acc | conn: send_chunked(conn, status), open: true}

  defp do_data(bytes, %{conn: conn} = acc) do
    case chunk(conn, bytes) do
      {:ok, conn} -> {:cont, %{acc | conn: conn}}
      {:error, _} -> {:halt, acc}
    end
  end
end
