defmodule Requestmythos.Proxy.RetrieveLoop do
  @moduledoc """
  Non-streaming orchestrator that resolves `philter_retrieve` tool calls server-side
  (true CCR). Forwards the request, settles each Anthropic call, and — when the only
  tool_use blocks are `philter_retrieve` — fetches the originals from CCR, appends the
  turn, and re-calls, up to @max_retrieve times (also stopping when the allocation is
  exhausted). Returns {:ok, status, body} or {:error, :upstream}.
  """
  alias Requestmythos.Proxy.{Upstream, CCR}
  alias Requestmythos.Budget

  @max_retrieve 4

  @spec run(Requestmythos.Accounts.Org.t(), map(), String.t(), Budget.Allocation.t(), Requestmythos.Catalog.Model.t()) ::
          {:ok, integer(), binary()} | {:error, :upstream}
  def run(org, params, master_key, alloc, model), do: do_run(org, params, master_key, alloc, model, 0)

  defp do_run(org, params, master_key, alloc, model, count) do
    case Upstream.request("/v1/messages", Jason.encode!(params), master_key) do
      {:ok, %{status: 200, body: resp}} ->
        alloc = settle(resp, alloc, model)
        decoded = Jason.decode(resp)

        cond do
          count >= @max_retrieve -> {:ok, 200, resp}
          match?({:ok, %{}}, decoded) and retrieve_only?(elem(decoded, 1)) and remaining_pos?(alloc) ->
            params = append_retrieve_turn(org, params, elem(decoded, 1))
            do_run(org, params, master_key, alloc, model, count + 1)

          true ->
            {:ok, 200, resp}
        end

      {:ok, %{status: status, body: body}} ->
        {:ok, status, body}

      {:error, _} ->
        {:error, :upstream}
    end
  end

  defp settle(resp, alloc, model) do
    with {:ok, %{"usage" => usage}} <- Jason.decode(resp),
         norm <- normalize_usage(usage),
         true <- norm.input_tokens > 0 or norm.output_tokens > 0,
         {:ok, _entry, alloc2} <- Budget.settle(%{allocation: alloc, model: model, usage: norm, upstream_request_id: nil}) do
      alloc2
    else
      _ -> alloc
    end
  end

  defp normalize_usage(u) do
    %{
      input_tokens: u["input_tokens"] || 0,
      output_tokens: u["output_tokens"] || 0,
      cache_read_input_tokens: u["cache_read_input_tokens"] || 0,
      cache_creation_input_tokens: u["cache_creation_input_tokens"] || 0
    }
  end

  defp remaining_pos?(alloc), do: Decimal.compare(Budget.allocation_remaining(alloc), Decimal.new(0)) == :gt

  defp tool_uses(%{"content" => content}) when is_list(content), do: Enum.filter(content, &(&1["type"] == "tool_use"))
  defp tool_uses(_), do: []

  defp retrieve_only?(decoded) do
    tus = tool_uses(decoded)
    tus != [] and Enum.all?(tus, &(&1["name"] == "philter_retrieve"))
  end

  defp append_retrieve_turn(org, params, decoded) do
    assistant = %{"role" => "assistant", "content" => decoded["content"]}

    results =
      decoded
      |> tool_uses()
      |> Enum.map(fn tu ->
        id = get_in(tu, ["input", "id"])

        case CCR.fetch(org, to_string(id)) do
          {:ok, content} -> %{"type" => "tool_result", "tool_use_id" => tu["id"], "content" => content}
          {:error, _} -> %{"type" => "tool_result", "tool_use_id" => tu["id"], "content" => "content expired or not found", "is_error" => true}
        end
      end)

    user = %{"role" => "user", "content" => results}
    Map.update(params, "messages", [assistant, user], &(&1 ++ [assistant, user]))
  end
end
