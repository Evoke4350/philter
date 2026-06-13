defmodule RequestmythosWeb.PassthroughControllerTest do
  use RequestmythosWeb.ConnCase, async: false

  setup do
    bypass = Bypass.open()
    Application.put_env(:requestmythos, :anthropic_base_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.put_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com") end)
    %{bypass: bypass}
  end

  test "preserves the query string and does NOT leak query params into the body (Claude Code ?beta=true)", %{conn: conn, bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      assert c.query_string =~ "beta=true"                       # query forwarded to upstream
      {:ok, body, c} = Plug.Conn.read_body(c)
      decoded = Jason.decode!(body)
      refute Map.has_key?(decoded, "beta")                       # NOT injected into the body
      assert decoded["model"] == "claude-fable-5"
      Plug.Conn.resp(c, 200, ~s({"id":"m","usage":{"input_tokens":1,"output_tokens":1}}))
    end)

    conn
    |> put_req_header("authorization", "Bearer t")
    |> put_req_header("content-type", "application/json")
    |> post("/passthrough/v1/messages?beta=true", %{"model" => "claude-fable-5", "stream" => false, "messages" => []})
    |> json_response(200)
  end

  test "forwards the client's Authorization bearer UNCHANGED and lossless-compresses the body", %{conn: conn, bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      assert ["Bearer my-oauth-token"] = Plug.Conn.get_req_header(c, "authorization")
      {:ok, body, c} = Plug.Conn.read_body(c)
      decoded = Jason.decode!(body)
      tr = decoded["messages"] |> List.first() |> Map.get("content") |> List.first()
      assert tr["content"] == "red"                       # ANSI stripped, not truncated
      Plug.Conn.resp(c, 200, ~s({"id":"m","usage":{"input_tokens":5,"output_tokens":2}}))
    end)

    conn
    |> put_req_header("authorization", "Bearer my-oauth-token")
    |> put_req_header("content-type", "application/json")
    |> post(~p"/passthrough/v1/messages", %{
      "model" => "claude-fable-5",
      "stream" => false,
      "messages" => [%{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => "\e[31mred\e[0m"}]}]
    })
    |> json_response(200)
  end

  test "count_tokens is forwarded", %{conn: conn, bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages/count_tokens", fn c ->
      Plug.Conn.resp(c, 200, ~s({"input_tokens":42}))
    end)

    assert %{"input_tokens" => 42} =
             conn
             |> put_req_header("authorization", "Bearer t")
             |> post(~p"/passthrough/v1/messages/count_tokens", %{"model" => "claude-fable-5", "messages" => []})
             |> json_response(200)
  end

  test "gate off → 404", %{conn: conn} do
    Application.put_env(:requestmythos, :passthrough_enabled, false)
    on_exit(fn -> Application.put_env(:requestmythos, :passthrough_enabled, true) end)
    conn = post(conn, ~p"/passthrough/v1/messages", %{"model" => "m", "messages" => []})
    assert conn.status == 404
  end

  test "streaming passthrough relays chunks and forwards the client credential", %{conn: conn, bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      assert ["Bearer s"] = Plug.Conn.get_req_header(c, "authorization")
      c = Plug.Conn.send_chunked(c, 200)
      {:ok, c} = Plug.Conn.chunk(c, "data: {\"type\":\"message_start\"}\n\n")
      {:ok, c} = Plug.Conn.chunk(c, "data: {\"type\":\"message_stop\"}\n\n")
      c
    end)

    conn =
      conn
      |> put_req_header("authorization", "Bearer s")
      |> post(~p"/passthrough/v1/messages", %{"model" => "claude-fable-5", "stream" => true, "messages" => []})

    assert conn.status == 200
    assert conn.resp_body =~ "message_start"
  end
end
