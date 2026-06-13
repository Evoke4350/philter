defmodule RequestmythosWeb.ProxyController do
  @moduledoc """
  Proxies Anthropic Messages API requests.

  Security invariants:
  - The org master key is fetched only in the forward step, injected as `x-api-key`,
    and is never logged, never included in responses. `conn.assigns.proxy_ctx` is
    not logged (no Logger.info/debug calls on it).
  - The allocation is resolved from the authenticated token (ProxyAuth plug),
    never from the request body.
  - Model authorization: if `params["model"]` does not match the token allocation's
    model slug, returns 403.

  Raw body approach: uses `Jason.encode!(params)` (re-encode) rather than a
  CacheBodyReader. Phoenix parses the incoming JSON body; we re-encode it to forward
  to Anthropic. This avoids fragile endpoint.ex wiring and is safe because JSON
  key ordering does not affect Anthropic API behavior.
  """
  use RequestmythosWeb, :controller
  alias Requestmythos.{Vault, Budget, Proxy}
  alias Requestmythos.Proxy.{CacheOptimizer, Compressor, CCR, RetrieveLoop}

  def messages(conn, params) do
    %{allocation: alloc, model: model, org: org} = conn.assigns.proxy_ctx

    if model_mismatch?(params, model) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        403,
        Jason.encode!(%{
          type: "error",
          error: %{
            type: "model_mismatch",
            message: "Requested model does not match token allocation"
          }
        })
      )
    else
      {:ok, master_key} = Vault.Store.fetch_decrypted(org)
      params = if org.cache_optimization, do: CacheOptimizer.optimize(params), else: params

      {params, compressing?} =
        if org.context_compression do
          {compressed, originals} = Compressor.compress(params)
          CCR.store_many(org, originals)
          {compressed, true}
        else
          {params, false}
        end

      streaming? = streaming?(params)

      params =
        if compressing? and not streaming?,
          do: inject_retrieve_tool(params),
          else: params

      raw_body = Jason.encode!(params)

      cond do
        streaming? ->
          Proxy.Streaming.run(conn, raw_body, master_key, alloc, model)

        compressing? ->
          case RetrieveLoop.run(org, params, master_key, alloc, model) do
            {:ok, status, body} ->
              conn |> put_resp_content_type("application/json") |> send_resp(status, body)

            {:error, _} ->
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

        true ->
          forward_non_streaming(conn, raw_body, master_key, alloc, model)
      end
    end
  end

  defp inject_retrieve_tool(params) do
    tools = Map.get(params, "tools", [])
    Map.put(params, "tools", tools ++ [Compressor.retrieve_tool()])
  end

  defp model_mismatch?(%{"model" => requested}, %{slug: allocated})
       when is_binary(requested),
       do: requested != allocated

  # A request with no model field is rejected — tokens are scoped to a specific model.
  defp model_mismatch?(_params, _model), do: true

  defp streaming?(params), do: params["stream"] == true

  defp forward_non_streaming(conn, raw_body, master_key, alloc, model) do
    case Requestmythos.Proxy.Upstream.request("/v1/messages", raw_body, master_key) do
      {:ok, %{status: status, body: body}} ->
        maybe_settle(status, body, alloc, model)
        conn |> put_resp_content_type("application/json") |> send_resp(status, body)

      {:error, _reason} ->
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

  defp maybe_settle(200, body, alloc, model) do
    with {:ok, %{"usage" => usage}} <- Jason.decode(body) do
      Budget.settle(%{
        allocation: alloc,
        model: model,
        usage: normalize_usage(usage),
        upstream_request_id: extract_id(body)
      })
    end
  end

  defp maybe_settle(_status, _body, _alloc, _model), do: :ok

  defp normalize_usage(usage) do
    %{
      input_tokens: usage["input_tokens"] || 0,
      output_tokens: usage["output_tokens"] || 0,
      cache_read_input_tokens: usage["cache_read_input_tokens"] || 0,
      cache_creation_input_tokens: usage["cache_creation_input_tokens"] || 0
    }
  end

  defp extract_id(body) do
    case Jason.decode(body) do
      {:ok, %{"id" => id}} -> id
      _ -> nil
    end
  end
end
