defmodule Requestmythos.Proxy.RetrieveLoopTest do
  use Requestmythos.DataCase, async: false
  alias Requestmythos.Proxy.{RetrieveLoop, CCR}
  alias Requestmythos.{Accounts, Catalog, Budget}
  import Requestmythos.AccountsFixtures

  setup do
    bypass = Bypass.open()
    Application.put_env(:requestmythos, :anthropic_base_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.put_env(:requestmythos, :anthropic_base_url, "https://api.anthropic.com") end)

    user = user_fixture()
    {:ok, %{org: org}} = Accounts.create_org_with_owner(%{name: "Acme"}, user)
    {:ok, org} = Accounts.set_weekly_budget(org, Decimal.new("500"))
    {:ok, model} = Catalog.upsert_model(%{slug: "f5", name: "F5", provider: "anthropic", input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5"), active: true})
    {:ok, alloc} = Budget.allocate(%{org: org, user: user, model: model, amount: Decimal.new("100"), today: Date.utc_today(), request_id: nil, expires_at: ~U[2026-12-31 00:00:00Z]})
    %{bypass: bypass, org: org, model: model, alloc: alloc}
  end

  test "resolves a philter_retrieve tool_use from CCR, re-calls, returns the final answer", %{bypass: bypass, org: org, model: model, alloc: alloc} do
    :ok = CCR.store_many(org, [%{id: "blob1", content: "THE FULL ORIGINAL OUTPUT"}])
    agent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Bypass.expect(bypass, "POST", "/v1/messages", fn c ->
      {:ok, body, c} = Plug.Conn.read_body(c)
      n = Agent.get_and_update(counter, &{&1, &1 + 1})
      send(agent, {:call, n, Jason.decode!(body)})

      resp =
        if n == 0 do
          ~s({"stop_reason":"tool_use","content":[{"type":"tool_use","id":"tu1","name":"philter_retrieve","input":{"id":"blob1"}}],"usage":{"input_tokens":100,"output_tokens":10}})
        else
          ~s({"stop_reason":"end_turn","content":[{"type":"text","text":"done"}],"usage":{"input_tokens":200,"output_tokens":20}})
        end

      Plug.Conn.resp(c, 200, resp)
    end)

    params = %{"model" => "f5", "messages" => [%{"role" => "user", "content" => "hi"}], "tools" => [Requestmythos.Proxy.Compressor.retrieve_tool()]}
    assert {:ok, 200, body} = RetrieveLoop.run(org, params, "sk-master", alloc, model)
    assert Jason.decode!(body)["stop_reason"] == "end_turn"

    # second call must carry a tool_result with the retrieved original
    assert_received {:call, 0, _}
    assert_received {:call, 1, second}
    tr = second["messages"] |> List.last() |> Map.get("content") |> List.first()
    assert tr["type"] == "tool_result"
    assert tr["tool_use_id"] == "tu1"
    assert to_string(tr["content"]) =~ "THE FULL ORIGINAL OUTPUT"

    # two Anthropic calls → two ledger debits
    fresh = Requestmythos.Repo.get!(Budget.Allocation, alloc.id)
    # call0 $0.0011 + call1 $0.0021 ≈ settled twice; just assert spent > 0
    assert Decimal.compare(fresh.spent_amount, Decimal.new("0")) == :gt
  end

  test "a non-philter tool_use is returned to the client unchanged (no loop)", %{bypass: bypass, org: org, model: model, alloc: alloc} do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn c ->
      Plug.Conn.resp(c, 200, ~s({"stop_reason":"tool_use","content":[{"type":"tool_use","id":"x","name":"get_weather","input":{}}],"usage":{"input_tokens":10,"output_tokens":5}}))
    end)

    params = %{"model" => "f5", "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, 200, body} = RetrieveLoop.run(org, params, "sk-master", alloc, model)
    assert Jason.decode!(body)["content"] |> List.first() |> Map.get("name") == "get_weather"
  end

  test "expired/missing id yields an is_error tool_result, no crash", %{bypass: bypass, org: org, model: model, alloc: alloc} do
    agent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Bypass.expect(bypass, "POST", "/v1/messages", fn c ->
      {:ok, body, c} = Plug.Conn.read_body(c)
      n = Agent.get_and_update(counter, &{&1, &1 + 1})
      send(agent, {:call, n, Jason.decode!(body)})
      resp =
        if n == 0,
          do: ~s({"stop_reason":"tool_use","content":[{"type":"tool_use","id":"tu1","name":"philter_retrieve","input":{"id":"gone"}}],"usage":{"input_tokens":1,"output_tokens":1}}),
          else: ~s({"stop_reason":"end_turn","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":1,"output_tokens":1}})
      Plug.Conn.resp(c, 200, resp)
    end)

    params = %{"model" => "f5", "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, 200, _} = RetrieveLoop.run(org, params, "sk-master", alloc, model)
    assert_received {:call, 1, second}
    tr = second["messages"] |> List.last() |> Map.get("content") |> List.first()
    assert tr["is_error"] == true
  end
end
