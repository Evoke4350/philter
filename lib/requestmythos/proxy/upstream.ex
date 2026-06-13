defmodule Requestmythos.Proxy.Upstream do
  @moduledoc """
  Finch-based forwarder to the Anthropic API.

  The base URL is read from `:anthropic_base_url` application config so tests
  can override it to a Bypass URL without hitting real Anthropic.

  Uses `Finch.stream_while/5` (Finch 0.22.0) whose reducer natively returns
  `{:cont, acc}` / `{:halt, acc}`, enabling a clean early-abort for the live
  cost cutoff without needing throw/catch.
  """

  @spec base_url() :: String.t()
  def base_url,
    do: Application.get_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com")

  @doc "Non-streaming POST; returns `{:ok, %{status, body}}` or `{:error, reason}`."
  @spec request(String.t(), iodata(), String.t()) ::
          {:ok, %{status: integer(), body: binary()}} | {:error, term()}
  def request(path, body, master_key) do
    case Finch.build(:post, base_url() <> path, headers(master_key), body)
         |> Finch.request(Requestmythos.Finch) do
      {:ok, %Finch.Response{status: status, body: resp_body}} ->
        {:ok, %{status: status, body: resp_body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Streaming POST via `Finch.stream_while/5`.

  Calls `fun.({:status, s}, acc)`, `fun.({:headers, h}, acc)`,
  `fun.({:data, bytes}, acc)`. Return `{:cont, acc}` to continue or
  `{:halt, acc}` to abort the upstream connection early (the cutoff path).

  Returns `{:ok, acc}` on normal completion, `{:ok, acc}` on caller-initiated
  halt, or `{:error, reason, acc}` on Finch error.
  """
  @spec stream(String.t(), iodata(), String.t(), acc, (term(), acc -> {:cont, acc} | {:halt, acc})) ::
          {:ok, acc} | {:error, term(), acc}
        when acc: term()
  def stream(path, body, master_key, acc, fun) do
    Finch.build(:post, base_url() <> path, headers(master_key), body)
    |> Finch.stream_while(Requestmythos.Finch, acc, fun)
    |> case do
      {:ok, final_acc} -> {:ok, final_acc}
      {:error, reason, partial_acc} -> {:error, reason, partial_acc}
    end
  end

  defp headers(master_key) do
    [
      {"x-api-key", master_key},
      {"anthropic-version", "2023-06-01"},
      {"content-type", "application/json"}
    ]
  end
end
