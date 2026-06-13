defmodule Requestmythos.Proxy.SSE do
  @moduledoc "Incremental SSE frame parser for Anthropic streaming responses."
  defstruct buffer: ""
  @type t :: %__MODULE__{}

  def new, do: %__MODULE__{}
  def buffer(%__MODULE__{buffer: b}), do: b

  @doc "Feed a chunk; returns {new_state, [decoded_event_map, ...]} for complete frames."
  @spec feed(t(), binary()) :: {t(), [map()]}
  def feed(%__MODULE__{buffer: buf}, chunk) do
    {frames, rest} = split_frames(buf <> chunk)
    events =
      frames
      |> Enum.flat_map(&data_payloads/1)
      |> Enum.reject(&(&1 == "[DONE]"))
      |> Enum.flat_map(fn json ->
        case Jason.decode(json) do
          {:ok, map} -> [map]
          _ -> []
        end
      end)

    {%__MODULE__{buffer: rest}, events}
  end

  # Split on blank-line frame delimiter; keep the trailing partial in `rest`.
  defp split_frames(data) do
    parts = String.split(data, "\n\n")
    {complete, [rest]} = Enum.split(parts, length(parts) - 1)
    {complete, rest}
  end

  defp data_payloads(frame) do
    frame
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "data:"))
    |> Enum.map(fn "data:" <> v -> String.trim(v) end)
  end
end
