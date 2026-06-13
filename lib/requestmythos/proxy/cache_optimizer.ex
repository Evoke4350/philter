defmodule Requestmythos.Proxy.CacheOptimizer do
  @moduledoc """
  Injects Anthropic prompt-cache breakpoints onto the stable head of a request
  (tool definitions + system prompt) so the large, repeated prefix is cached at
  10% input cost. Technique adapted from pino (https://github.com/alxsuv/pino, MIT),
  reimplemented in Elixir.

  Pure and total: transforms the parsed request map, NEVER touches `messages`,
  `model`, or response content. Idempotent. Caller gates it on the per-org
  `cache_optimization` flag.
  """

  @cache_control %{"type" => "ephemeral"}

  @spec optimize(map()) :: map()
  def optimize(params) when is_map(params) do
    # If the client already manages caching (any cache_control present in tools or
    # system), leave the request untouched: respect their intent and avoid pushing
    # past Anthropic's 4-breakpoint limit.
    if already_cached?(params) do
      params
    else
      params
      |> optimize_tools()
      |> optimize_system()
    end
  end

  defp already_cached?(params) do
    has_cc?(Map.get(params, "tools")) or has_cc?(Map.get(params, "system"))
  end

  defp has_cc?(list) when is_list(list), do: Enum.any?(list, &has_cc?/1)
  defp has_cc?(%{"cache_control" => _}), do: true
  defp has_cc?(_), do: false

  defp optimize_tools(%{"tools" => tools} = params) when is_list(tools) and tools != [] do
    {init, [last]} = Enum.split(tools, length(tools) - 1)
    Map.put(params, "tools", init ++ [put_cc(last)])
  end

  defp optimize_tools(params), do: params

  defp optimize_system(%{"system" => system} = params) when is_binary(system) do
    Map.put(params, "system", [%{"type" => "text", "text" => system, "cache_control" => @cache_control}])
  end

  defp optimize_system(%{"system" => blocks} = params) when is_list(blocks) and blocks != [] do
    {init, [last]} = Enum.split(blocks, length(blocks) - 1)
    Map.put(params, "system", init ++ [put_cc(last)])
  end

  defp optimize_system(params), do: params

  # Add cache_control only if absent (idempotent — never stack).
  defp put_cc(%{"cache_control" => _} = block), do: block
  defp put_cc(block) when is_map(block), do: Map.put(block, "cache_control", @cache_control)
  # Non-map element (malformed client input) — pass through, let Anthropic validate.
  defp put_cc(block), do: block
end
