defmodule RequestmythosWeb.Plugs.ProxyAuth do
  @moduledoc """
  Authenticates a proxy API request by reading the bearer token from either the
  `x-api-key` header or the `Authorization: Bearer <token>` header.

  On success assigns `:proxy_ctx` = `%{token, allocation, model, org}`.

  Halts with:
  - 401 for missing/invalid/revoked tokens
  - 402 for exhausted allocation budgets
  - 403 for inactive allocations
  """
  import Plug.Conn
  alias Requestmythos.{ProxyTokens, Budget, Catalog, Accounts}

  def init(opts), do: opts

  def call(conn, _opts) do
    with {:ok, raw} <- extract_token(conn),
         {:ok, token} <- ProxyTokens.authenticate(raw),
         alloc = Requestmythos.Repo.get!(Budget.Allocation, token.allocation_id),
         :ok <- check_active(alloc),
         :ok <- check_remaining(alloc) do
      ProxyTokens.touch(token)
      model = Catalog.get_model!(alloc.model_id)
      org = Accounts.get_org!(alloc.org_id)
      assign(conn, :proxy_ctx, %{token: token, allocation: alloc, model: model, org: org})
    else
      {:error, reason} -> halt_json(conn, status_for(reason), reason)
    end
  end

  defp extract_token(conn) do
    x_api_key = get_req_header(conn, "x-api-key")

    bearer =
      get_req_header(conn, "authorization")
      |> Enum.map(&String.replace_prefix(&1, "Bearer ", ""))

    case x_api_key ++ bearer do
      [raw | _] when is_binary(raw) and raw != "" -> {:ok, raw}
      _ -> {:error, :missing_token}
    end
  end

  defp check_active(%{status: :active}), do: :ok
  defp check_active(%{status: :exhausted}), do: {:error, :exhausted}
  defp check_active(_), do: {:error, :allocation_inactive}

  defp check_remaining(alloc) do
    if Decimal.compare(Budget.allocation_remaining(alloc), Decimal.new(0)) == :gt,
      do: :ok,
      else: {:error, :exhausted}
  end

  defp status_for(:missing_token), do: 401
  defp status_for(:invalid_token), do: 401
  defp status_for(:revoked), do: 401
  defp status_for(:exhausted), do: 402
  defp status_for(:allocation_inactive), do: 403

  defp halt_json(conn, status, reason) do
    body =
      Jason.encode!(%{
        type: "error",
        error: %{type: to_string(reason), message: error_message(reason)}
      })

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
    |> halt()
  end

  defp error_message(:exhausted), do: "Allocation budget exhausted"
  defp error_message(:invalid_token), do: "Invalid proxy token"
  defp error_message(:revoked), do: "Proxy token revoked"
  defp error_message(:missing_token), do: "Missing proxy token"
  defp error_message(other), do: to_string(other)
end
