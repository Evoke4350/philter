defmodule Requestmythos.Proxy.UpstreamTest do
  use ExUnit.Case, async: false
  alias Requestmythos.Proxy.Upstream

  setup do
    bypass = Bypass.open()
    Application.put_env(:requestmythos, :anthropic_base_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.put_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com") end)
    %{bypass: bypass}
  end

  test "request/3 forwards body + injects the master key, returns status/body", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
      assert ["sk-ant-MASTER"] = Plug.Conn.get_req_header(conn, "x-api-key")
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body =~ "claude-fable-5"
      Plug.Conn.resp(conn, 200, ~s({"id":"msg_1","usage":{"input_tokens":10,"output_tokens":20}}))
    end)

    assert {:ok, %{status: 200, body: body}} =
             Upstream.request("/v1/messages", ~s({"model":"claude-fable-5"}), "sk-ant-MASTER")

    assert body =~ "msg_1"
  end

  test "stream/5 calls fun for each data chunk", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
      conn = Plug.Conn.put_resp_header(conn, "content-type", "text/event-stream")
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, ~s(data: {"type":"message_start"}\n\n))
      {:ok, conn} = Plug.Conn.chunk(conn, ~s(data: {"type":"message_stop"}\n\n))
      conn
    end)

    {:ok, chunks} =
      Upstream.stream("/v1/messages", ~s({}), "sk-ant-MASTER", [], fn
        {:data, bytes}, acc -> {:cont, [bytes | acc]}
        _other, acc -> {:cont, acc}
      end)

    body = chunks |> Enum.reverse() |> Enum.join()
    assert body =~ "message_start"
  end
end
