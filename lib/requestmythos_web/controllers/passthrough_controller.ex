defmodule RequestmythosWeb.PassthroughController do
  @moduledoc """
  Passthrough proxy: forwards the CLIENT's own credential to Anthropic verbatim.
  Applies lossless compression (ANSI strip + JSON minify) to message bodies.
  NEVER swaps in a master key. NEVER logs the forwarded credential.
  """
  use RequestmythosWeb, :controller
  require Logger
  alias Requestmythos.Proxy.{Upstream, CacheOptimizer, Compressor}

  @forward_headers ~w(authorization x-api-key anthropic-version anthropic-beta content-type accept)

  # NOTE: operate on conn.body_params (the actual JSON body), NOT the `params` arg
  # (which Plug merges with query+path params). Otherwise a client query param like
  # `?beta=true` leaks into the forwarded BODY ("beta: Extra inputs are not permitted")
  # AND the real query string is dropped from the upstream URL. Claude Code 2.x does
  # exactly this. Forward the body clean + preserve the query string.
  def messages(conn, _params) do
    headers = forwarded_headers(conn)
    base = conn.body_params
    pre = byte_size(Jason.encode!(base))
    optimized = base |> CacheOptimizer.optimize() |> Compressor.compress_lossless()
    body = Jason.encode!(optimized)
    post = byte_size(body)
    path = "/v1/messages" <> query_suffix(conn)

    if optimized["stream"] == true do
      RequestmythosWeb.PassthroughStreaming.run(conn, path, body, headers)
    else
      case Upstream.request_with_headers(:post, path, body, headers) do
        {:ok, %{status: status, body: resp}} ->
          log_usage(optimized["model"], resp, pre, post)
          conn |> put_resp_content_type("application/json") |> send_resp(status, resp)

        {:error, _} ->
          send_error(conn)
      end
    end
  end

  def count_tokens(conn, _params) do
    headers = forwarded_headers(conn)
    body = conn.body_params |> Compressor.compress_lossless() |> Jason.encode!()
    path = "/v1/messages/count_tokens" <> query_suffix(conn)

    case Upstream.request_with_headers(:post, path, body, headers) do
      {:ok, %{status: status, body: resp}} ->
        conn |> put_resp_content_type("application/json") |> send_resp(status, resp)

      {:error, _} ->
        send_error(conn)
    end
  end

  @methods %{"GET" => :get, "POST" => :post, "PUT" => :put, "PATCH" => :patch, "DELETE" => :delete, "HEAD" => :head}

  # Catch-all: transparent forward for other /v1/* endpoints (no body transform).
  def forward(conn, _params) do
    case Map.fetch(@methods, conn.method) do
      {:ok, method} ->
        headers = forwarded_headers(conn)
        # Drop "passthrough" prefix to get "/v1/...", preserving the query string.
        path = "/" <> Enum.join(tl(conn.path_info), "/") <> query_suffix(conn)
        body = if conn.method in ["POST", "PUT", "PATCH"], do: encode_body(conn.body_params), else: ""

        case Upstream.request_with_headers(method, path, body, headers) do
          {:ok, %{status: status, body: resp}} ->
            conn |> put_resp_content_type("application/json") |> send_resp(status, resp)

          {:error, _} ->
            send_error(conn)
        end

      :error ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(405, Jason.encode!(%{type: "error", error: %{type: "method_not_allowed", message: "unsupported method"}}))
    end
  end

  # body_params is always a map (Plug parsed JSON); fall back to "{}" if encoding fails.
  defp encode_body(params) do
    case Jason.encode(params) do
      {:ok, json} -> json
      _ -> "{}"
    end
  end

  defp query_suffix(%{query_string: qs}) when is_binary(qs) and qs != "", do: "?" <> qs
  defp query_suffix(_), do: ""

  defp forwarded_headers(conn) do
    Enum.filter(conn.req_headers, fn {k, _v} -> k in @forward_headers end)
  end

  defp log_usage(model, resp, pre, post) do
    usage =
      case Jason.decode(resp) do
        {:ok, %{"usage" => u}} -> u
        _ -> %{}
      end

    :telemetry.execute(
      [:requestmythos, :passthrough, :usage],
      %{pre_bytes: pre, post_bytes: post},
      %{model: model, usage: usage}
    )

    # Log model + byte sizes + usage only — credential is NEVER logged
    Logger.info(
      "passthrough model=#{model} pre_bytes=#{pre} post_bytes=#{post} usage=#{inspect(usage)}"
    )
  end

  defp send_error(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(
      502,
      Jason.encode!(%{
        type: "error",
        error: %{type: "upstream_error", message: "upstream request failed"}
      })
    )
  end
end
