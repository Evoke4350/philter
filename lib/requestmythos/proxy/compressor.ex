defmodule Requestmythos.Proxy.Compressor do
  @moduledoc """
  Headroom-style context compression (reimplemented in Elixir). Rewrites large
  `tool_result` blocks in a request: lossless transforms (ANSI strip, JSON minify)
  plus bounded truncation with a `philter_retrieve` marker, emitting the originals
  for the CCR store. Pure and total: never touches the user's prompt, `system`,
  `model`, or response content.
  """
  @threshold 4096
  @head 1024
  @tail 512

  @type original :: %{id: String.t(), content: binary()}

  @spec compress_lossless(map()) :: map()
  def compress_lossless(%{"messages" => messages} = params) when is_list(messages) do
    Map.put(params, "messages", Enum.map(messages, &lossless_message/1))
  end

  def compress_lossless(params), do: params

  @spec compress(map()) :: {map(), [original()]}
  def compress(%{"messages" => messages} = params) when is_list(messages) do
    {new_messages, originals} = Enum.map_reduce(messages, [], &compress_message/2)
    {Map.put(params, "messages", new_messages), Enum.reverse(originals)}
  end

  def compress(params), do: {params, []}

  @spec retrieve_tool() :: map()
  def retrieve_tool do
    %{
      "name" => "philter_retrieve",
      "description" =>
        "Retrieve the full original content of a block the proxy truncated. " <>
          "Pass the id shown in a '[philter: truncated ...]' marker.",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{"id" => %{"type" => "string", "description" => "id from the truncation marker"}},
        "required" => ["id"]
      }
    }
  end

  # --- lossless-only message/block walking ---

  defp lossless_message(%{"content" => content} = msg) when is_list(content) do
    Map.put(msg, "content", Enum.map(content, &lossless_block/1))
  end

  defp lossless_message(msg), do: msg

  defp lossless_block(%{"type" => "tool_result", "content" => content} = block)
       when is_binary(content) do
    Map.put(block, "content", content |> strip_ansi() |> minify_json())
  end

  defp lossless_block(%{"type" => "tool_result", "content" => inner} = block)
       when is_list(inner) do
    new_inner =
      Enum.map(inner, fn
        %{"type" => "text", "text" => t} = b ->
          Map.put(b, "text", t |> strip_ansi() |> minify_json())

        b ->
          b
      end)

    Map.put(block, "content", new_inner)
  end

  defp lossless_block(block), do: block

  # --- message/block walking (tool_result only) ---

  defp compress_message(%{"content" => content} = msg, acc) when is_list(content) do
    {new_content, acc} = Enum.map_reduce(content, acc, &compress_block/2)
    {Map.put(msg, "content", new_content), acc}
  end

  defp compress_message(msg, acc), do: {msg, acc}

  # tool_result with a string content
  defp compress_block(%{"type" => "tool_result", "content" => content} = block, acc)
       when is_binary(content) do
    {new_text, maybe_original} = transform_text(content)
    {Map.put(block, "content", new_text), prepend(maybe_original, acc)}
  end

  # tool_result whose content is a list of inner blocks (text blocks)
  defp compress_block(%{"type" => "tool_result", "content" => inner} = block, acc)
       when is_list(inner) do
    {new_inner, acc} =
      Enum.map_reduce(inner, acc, fn
        %{"type" => "text", "text" => t} = b, a ->
          {new_t, maybe_original} = transform_text(t)
          {Map.put(b, "text", new_t), prepend(maybe_original, a)}

        b, a ->
          {b, a}
      end)

    {Map.put(block, "content", new_inner), acc}
  end

  defp compress_block(block, acc), do: {block, acc}

  defp prepend(nil, acc), do: acc
  defp prepend(original, acc), do: [original | acc]

  # --- text transforms ---

  defp transform_text(text) do
    lossless = text |> strip_ansi() |> minify_json()

    if String.length(lossless) > @threshold do
      id = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
      head = String.slice(lossless, 0, @head)
      tail = String.slice(lossless, -@tail, @tail)
      n = String.length(lossless)

      marker =
        "\n…[philter: truncated #{n} chars — call philter_retrieve(id=\"#{id}\") for the full content]…\n"

      {head <> marker <> tail, %{id: id, content: lossless}}
    else
      {lossless, nil}
    end
  end

  @ansi ~r/\e\[[0-9;?]*[ -\/]*[@-~]/
  defp strip_ansi(text), do: Regex.replace(@ansi, text, "")

  defp minify_json(text) do
    case Jason.decode(text) do
      {:ok, term} ->
        case Jason.encode(term) do
          {:ok, compact} -> compact
          _ -> text
        end

      _ ->
        text
    end
  end
end
