defmodule RequestmythosWeb.Plugs.PassthroughGate do
  @moduledoc """
  Guards the passthrough surface: returns 404 unless `:passthrough_enabled` is `true`.
  Passthrough is disabled in production (the default) and enabled in dev/test only.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    if Application.get_env(:requestmythos, :passthrough_enabled, false) do
      conn
    else
      conn |> send_resp(404, "") |> halt()
    end
  end
end
