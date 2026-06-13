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
    params
    |> optimize_tools()
    |> optimize_system()
  end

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
end
