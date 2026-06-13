defmodule Requestmythos.Proxy.Meter do
  @moduledoc """
  Pure reducer over Anthropic streaming SSE events. Tracks token usage, computes
  running cost via Catalog.cost_usd/2, and decides when to cut off the stream
  because the running cost has reached the allocation's remaining budget.
  Used ONLY to trigger the cutoff; final billing uses Anthropic's reported usage.
  """
  alias Requestmythos.Catalog

  defstruct model: nil,
            remaining: nil,
            input_tokens: 0,
            output_tokens: 0,
            cache_read_input_tokens: 0,
            cache_creation_input_tokens: 0

  @type t :: %__MODULE__{}

  @spec new(Catalog.Model.t(), Decimal.t()) :: t()
  def new(model, %Decimal{} = remaining), do: %__MODULE__{model: model, remaining: remaining}

  @spec handle_event(t(), map()) :: t()
  def handle_event(%__MODULE__{} = m, %{"type" => "message_start", "message" => %{"usage" => u}}) do
    %{m |
      input_tokens: usage_int(u, "input_tokens", m.input_tokens),
      cache_read_input_tokens: usage_int(u, "cache_read_input_tokens", m.cache_read_input_tokens),
      cache_creation_input_tokens: usage_int(u, "cache_creation_input_tokens", m.cache_creation_input_tokens),
      output_tokens: usage_int(u, "output_tokens", m.output_tokens)
    }
  end

  def handle_event(%__MODULE__{} = m, %{"type" => "message_delta", "usage" => u}) do
    %{m | output_tokens: usage_int(u, "output_tokens", m.output_tokens)}
  end

  def handle_event(%__MODULE__{} = m, _other), do: m

  defp usage_int(u, key, default) do
    case Map.get(u, key) do
      n when is_integer(n) -> n
      _ -> default
    end
  end

  @spec final_usage(t()) :: map()
  def final_usage(%__MODULE__{} = m) do
    %{
      input_tokens: m.input_tokens,
      output_tokens: m.output_tokens,
      cache_read_input_tokens: m.cache_read_input_tokens,
      cache_creation_input_tokens: m.cache_creation_input_tokens
    }
  end

  @spec cost(t()) :: Decimal.t()
  def cost(%__MODULE__{model: model} = m), do: Catalog.cost_usd(model, final_usage(m))

  @spec decision(t()) :: :continue | :cutoff
  def decision(%__MODULE__{remaining: remaining} = m) do
    if Decimal.compare(cost(m), remaining) in [:gt, :eq], do: :cutoff, else: :continue
  end
end
