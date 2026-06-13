defmodule RequestmythosWeb.ProxyControllerTest do
  use RequestmythosWeb.ConnCase, async: false
  import Requestmythos.AccountsFixtures
  alias Requestmythos.{Accounts, Catalog, Budget, ProxyTokens, Vault}

  setup do
    bypass = Bypass.open()
    Application.put_env(:requestmythos, :anthropic_base_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.put_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com") end)

    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, _cred} = Vault.Store.put_key(org, "sk-ant-MASTER-KEY")
    {:ok, model} = Catalog.upsert_model(%{slug: "claude-fable-5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: ~D[2026-06-13], request_id: nil, expires_at: ~U[2026-06-30 00:00:00Z]})
    {:ok, {_t, raw}} = ProxyTokens.issue(alloc)
    %{bypass: bypass, raw: raw, alloc: alloc, model: model, org: org}
  end

  test "401 without a token", %{conn: conn} do
    conn = post(conn, ~p"/proxy/v1/messages", %{"model" => "claude-fable-5"})
    assert json_response(conn, 401)
  end

  test "401 with an invalid token", %{conn: conn} do
    conn =
      conn
      |> put_req_header("x-api-key", "rmp_notreal")
      |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5"})

    assert json_response(conn, 401)
  end

  test "403 when requested model differs from token's allocation model", %{conn: conn, raw: raw} do
    conn =
      conn
      |> put_req_header("x-api-key", raw)
      |> post(~p"/proxy/v1/messages", %{"model" => "claude-other-model", "stream" => false})

    assert json_response(conn, 403)["error"]["type"] == "model_mismatch"
  end

  test "non-streaming forward settles the ledger on Anthropic usage", %{conn: conn, bypass: bypass, raw: raw, alloc: alloc} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      assert ["sk-ant-MASTER-KEY"] = Plug.Conn.get_req_header(c, "x-api-key")
      # Verify master key is NOT in request body (it should never be forwarded downstream)
      {:ok, body, c} = Plug.Conn.read_body(c)
      refute body =~ "sk-ant-MASTER-KEY"
      Plug.Conn.resp(c, 200, ~s({"id":"msg_1","usage":{"input_tokens":1000000,"output_tokens":1000000}}))
    end)

    conn =
      conn
      |> put_req_header("x-api-key", raw)
      |> put_req_header("content-type", "application/json")
      |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false})

    assert json_response(conn, 200)["id"] == "msg_1"
    # Canary: master key must not appear in the response body
    refute conn.resp_body =~ "sk-ant-MASTER-KEY"
    # $10 input + $50 output = $60 settled
    fresh = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
    assert Decimal.equal?(fresh.spent_amount, Decimal.new("60"))
  end

  test "402 when the allocation has no remaining budget", %{conn: conn, raw: raw, alloc: alloc} do
    # Drain the allocation — $100 at $10/MTok input → need 10M tokens
    {:ok, _e, _a} = Budget.settle(%{allocation: alloc, model: Catalog.get_model_by_slug("claude-fable-5"), usage: %{input_tokens: 10_000_000, output_tokens: 0, cache_read_input_tokens: 0, cache_creation_input_tokens: 0}, upstream_request_id: "drain"})

    conn =
      conn
      |> put_req_header("x-api-key", raw)
      |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false})

    assert json_response(conn, 402)
  end

  # ── Task 6: Streaming ───────────────────────────────────────────────────────

  test "streaming forward re-emits chunks and settles on final usage", %{conn: conn, bypass: bypass, raw: raw, alloc: alloc} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      c = Plug.Conn.put_resp_header(c, "content-type", "text/event-stream")
      c = Plug.Conn.send_chunked(c, 200)
      {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_start","message":{"usage":{"input_tokens":1000000,"output_tokens":1}}}\n\n))
      {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_delta","usage":{"output_tokens":1000000}}\n\n))
      {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_stop"}\n\n))
      c
    end)

    conn =
      conn
      |> put_req_header("x-api-key", raw)
      |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => true})

    assert conn.status == 200
    assert conn.resp_body =~ "message_start"
    # Canary: master key must not appear in the streaming response body
    refute conn.resp_body =~ "sk-ant-MASTER-KEY"
    # $10 input + $50 output = $60 settled
    fresh = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
    assert Decimal.equal?(fresh.spent_amount, Decimal.new("60"))
  end

  test "streaming cutoff stops early when running cost crosses remaining budget", %{conn: conn, bypass: bypass, alloc: alloc, model: model} do
    # Give a fresh allocation with only $15 remaining
    user = Requestmythos.Repo.get!(Requestmythos.Accounts.User, alloc.user_id)
    org = Accounts.get_org!(alloc.org_id)

    {:ok, small_alloc} =
      Budget.allocate(%{
        org: org,
        user: user,
        model: model,
        amount: Decimal.new("15"),
        today: ~D[2026-06-13],
        request_id: nil,
        expires_at: ~U[2026-06-30 00:00:00Z]
      })

    {:ok, {_t, small_raw}} = ProxyTokens.issue(small_alloc)

    # The upstream emits:
    #   message_start: input_tokens=1_000_000 → $10 cost (< $15, continue)
    #   message_delta: output_tokens=200_000  → +$10 = $20 cost (≥ $15, cutoff)
    # We emit a third delta that should NOT be forwarded.
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      c = Plug.Conn.put_resp_header(c, "content-type", "text/event-stream")
      c = Plug.Conn.send_chunked(c, 200)
      {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_start","message":{"usage":{"input_tokens":1000000,"output_tokens":1}}}\n\n))
      {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_delta","usage":{"output_tokens":200000}}\n\n))
      # This third delta would raise cost further but cutoff already triggered
      {:ok, c} = Plug.Conn.chunk(c, ~s(data: {"type":"message_delta","usage":{"output_tokens":9000000}}\n\n))
      c
    end)

    conn =
      conn
      |> put_req_header("x-api-key", small_raw)
      |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => true})

    assert conn.status == 200

    # Settlement should have occurred: cost at cutoff = $20 (> $15 remaining)
    fresh = Requestmythos.Repo.get!(Budget.Allocation, small_alloc.id)
    # spent_amount should be ≥ $15 (the remaining) and ≤ $20 (what the meter saw)
    assert Decimal.compare(fresh.spent_amount, Decimal.new("15")) in [:gt, :eq]
    assert Decimal.compare(fresh.spent_amount, Decimal.new("20")) in [:lt, :eq]
  end

  # ── I1: Upstream status propagation ────────────────────────────────────────

  test "streaming upstream 500 is forwarded to client as 500 and ledger is not billed",
       %{conn: conn, bypass: bypass, raw: raw, alloc: alloc} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      c = Plug.Conn.put_resp_header(c, "content-type", "text/event-stream")
      c = Plug.Conn.send_chunked(c, 500)

      {:ok, c} =
        Plug.Conn.chunk(
          c,
          ~s(data: {"type":"error","error":{"type":"api_error","message":"Internal server error"}}\n\n)
        )

      c
    end)

    conn =
      conn
      |> put_req_header("x-api-key", raw)
      |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => true})

    # Client must see 500, not 200 (I1 fix)
    assert conn.status == 500

    # No tokens were billed (error payload has no usage events)
    fresh = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
    assert Decimal.equal?(fresh.spent_amount, Decimal.new("0"))

    # Canary: master key must not appear in the streaming response body
    refute conn.resp_body =~ "sk-ant-MASTER-KEY"
  end

  # ── N2: Missing model rejected with 403 ────────────────────────────────────

  test "403 when request has no model field", %{conn: conn, raw: raw} do
    conn =
      conn
      |> put_req_header("x-api-key", raw)
      |> post(~p"/proxy/v1/messages", %{"stream" => false})

    assert json_response(conn, 403)["error"]["type"] == "model_mismatch"
  end

  # ── Task 4b: Cache optimizer wiring ────────────────────────────────────────

  test "with cache_optimization on, the forwarded body carries cache_control on system/tools", %{conn: conn, bypass: bypass, raw: raw, org: org} do
    {:ok, _} = Requestmythos.Accounts.set_cache_optimization(org, true)

    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      {:ok, body, c} = Plug.Conn.read_body(c)
      decoded = Jason.decode!(body)
      assert List.last(decoded["system"])["cache_control"] == %{"type" => "ephemeral"}
      Plug.Conn.resp(c, 200, ~s({"id":"msg_1","usage":{"input_tokens":10,"output_tokens":20}}))
    end)

    conn
    |> put_req_header("x-api-key", raw)
    |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false, "system" => "You are helpful."})

    # (assertion is inside the Bypass handler)
  end

  test "with cache_optimization off (default), the forwarded body is unchanged", %{conn: conn, bypass: bypass, raw: raw} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      {:ok, body, c} = Plug.Conn.read_body(c)
      decoded = Jason.decode!(body)
      assert decoded["system"] == "You are helpful."   # untouched
      Plug.Conn.resp(c, 200, ~s({"id":"msg_1","usage":{"input_tokens":10,"output_tokens":20}}))
    end)

    conn
    |> put_req_header("x-api-key", raw)
    |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false, "system" => "You are helpful."})
  end

  # ── Task 7: Context compression wiring ────────────────────────────────────

  test "with context_compression on, a large tool_result is truncated in the forwarded body and retrievable", %{conn: conn, bypass: bypass, raw: raw, org: org} do
    {:ok, _} = Requestmythos.Accounts.set_context_compression(org, true)

    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      {:ok, body, c} = Plug.Conn.read_body(c)
      decoded = Jason.decode!(body)
      # the big tool_result is truncated + a philter_retrieve tool was injected
      tr = decoded["messages"] |> List.last() |> Map.get("content") |> List.first()
      assert tr["content"] =~ "[philter: truncated"
      assert Enum.any?(decoded["tools"] || [], &(&1["name"] == "philter_retrieve"))
      Plug.Conn.resp(c, 200, ~s({"stop_reason":"end_turn","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":10,"output_tokens":5}}))
    end)

    big = String.duplicate("y", 9000)
    conn
    |> put_req_header("x-api-key", raw)
    |> post(~p"/proxy/v1/messages", %{
      "model" => "claude-fable-5",
      "stream" => false,
      "messages" => [%{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => big}]}]
    })
  end

  test "with context_compression OFF, the forwarded tool_result is unchanged", %{conn: conn, bypass: bypass, raw: raw} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      {:ok, body, c} = Plug.Conn.read_body(c)
      decoded = Jason.decode!(body)
      tr = decoded["messages"] |> List.last() |> Map.get("content") |> List.first()
      refute tr["content"] =~ "[philter: truncated"
      refute Enum.any?(decoded["tools"] || [], &(&1["name"] == "philter_retrieve"))
      Plug.Conn.resp(c, 200, ~s({"id":"m","usage":{"input_tokens":10,"output_tokens":5}}))
    end)

    big = String.duplicate("y", 9000)
    conn
    |> put_req_header("x-api-key", raw)
    |> post(~p"/proxy/v1/messages", %{"model" => "claude-fable-5", "stream" => false, "messages" => [%{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => big}]}]})
  end
end
