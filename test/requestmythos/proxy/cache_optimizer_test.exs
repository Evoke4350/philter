defmodule Requestmythos.Proxy.CacheOptimizerTest do
  use ExUnit.Case, async: true
  alias Requestmythos.Proxy.CacheOptimizer

  @cc %{"type" => "ephemeral"}

  test "adds cache_control to the last tool" do
    params = %{"model" => "claude-fable-5", "tools" => [%{"name" => "a"}, %{"name" => "b"}]}
    out = CacheOptimizer.optimize(params)
    assert [%{"name" => "a"}, %{"name" => "b", "cache_control" => @cc}] = out["tools"]
  end

  test "converts a string system prompt into a cached text block" do
    params = %{"system" => "You are helpful."}
    out = CacheOptimizer.optimize(params)
    assert out["system"] == [%{"type" => "text", "text" => "You are helpful.", "cache_control" => @cc}]
  end

  test "adds cache_control to the last block of an array system prompt" do
    params = %{"system" => [%{"type" => "text", "text" => "A"}, %{"type" => "text", "text" => "B"}]}
    out = CacheOptimizer.optimize(params)
    assert List.last(out["system"]) == %{"type" => "text", "text" => "B", "cache_control" => @cc}
  end

  test "leaves messages, model and other fields untouched" do
    params = %{"model" => "claude-fable-5", "messages" => [%{"role" => "user", "content" => "hi"}], "max_tokens" => 100}
    out = CacheOptimizer.optimize(params)
    assert out["messages"] == params["messages"]
    assert out["model"] == "claude-fable-5"
    assert out["max_tokens"] == 100
  end

  test "no tools / no system → unchanged" do
    params = %{"model" => "claude-fable-5", "messages" => []}
    assert CacheOptimizer.optimize(params) == params
  end

  test "empty tools list is left untouched (no breakpoint on nothing)" do
    params = %{"tools" => []}
    assert CacheOptimizer.optimize(params) == params
  end

  test "is idempotent (does not stack cache_control)" do
    params = %{"system" => "S", "tools" => [%{"name" => "a"}]}
    once = CacheOptimizer.optimize(params)
    twice = CacheOptimizer.optimize(once)
    assert once == twice
  end

  test "a non-map last element does not raise (passes through)" do
    params = %{"tools" => ["malformed"], "system" => ["also malformed"]}
    # must not raise; malformed elements left for Anthropic to validate
    assert CacheOptimizer.optimize(params) == params
  end

  test "leaves the request untouched when the client already set cache_control" do
    params = %{
      "system" => "S",
      "tools" => [%{"name" => "a", "cache_control" => %{"type" => "ephemeral"}}]
    }
    # client already manages caching → don't inject (avoids exceeding the 4-breakpoint limit)
    assert CacheOptimizer.optimize(params) == params
  end
end
