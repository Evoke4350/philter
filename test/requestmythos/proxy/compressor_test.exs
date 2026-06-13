defmodule Requestmythos.Proxy.CompressorTest do
  use ExUnit.Case, async: true
  alias Requestmythos.Proxy.Compressor

  defp big(n), do: String.duplicate("x", n)

  test "truncates a large tool_result string and emits the original" do
    msg = %{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t1", "content" => big(10_000)}]}
    params = %{"messages" => [msg]}
    {out, originals} = Compressor.compress(params)
    [%{"content" => new_content}] = get_in(out, ["messages", Access.at(0), "content"])
    assert new_content =~ "[philter: truncated"
    assert String.length(new_content) < 10_000
    assert [%{id: id, content: orig}] = originals
    assert byte_size(orig) == 10_000
    assert new_content =~ id
  end

  test "small tool_result is left untouched, no original emitted" do
    msg = %{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t1", "content" => "small"}]}
    {out, originals} = Compressor.compress(%{"messages" => [msg]})
    assert out == %{"messages" => [msg]}
    assert originals == []
  end

  test "strips ANSI and minifies valid JSON losslessly (under threshold)" do
    json = "{\n  \"a\":   1,\n  \"b\": 2\n}"
    ansi = "\e[31mred\e[0m"
    msg = %{"role" => "user", "content" => [
      %{"type" => "tool_result", "tool_use_id" => "j", "content" => json},
      %{"type" => "tool_result", "tool_use_id" => "a", "content" => ansi}
    ]}
    {out, _} = Compressor.compress(%{"messages" => [msg]})
    [jb, ab] = get_in(out, ["messages", Access.at(0), "content"])
    assert jb["content"] == "{\"a\":1,\"b\":2}"
    assert ab["content"] == "red"
  end

  test "never touches the user's text blocks or system/model" do
    msg = %{"role" => "user", "content" => [%{"type" => "text", "text" => big(10_000)}]}
    params = %{"messages" => [msg], "system" => big(10_000), "model" => "claude-fable-5"}
    {out, originals} = Compressor.compress(params)
    assert out == params
    assert originals == []
  end

  test "is total: missing/malformed messages pass through" do
    assert Compressor.compress(%{"model" => "x"}) == {%{"model" => "x"}, []}
    assert Compressor.compress(%{"messages" => "nope"}) == {%{"messages" => "nope"}, []}
  end

  test "retrieve_tool/0 has the philter_retrieve shape" do
    t = Compressor.retrieve_tool()
    assert t["name"] == "philter_retrieve"
    assert t["input_schema"]["required"] == ["id"]
  end

  test "compress_lossless strips ANSI + minifies JSON but never truncates" do
    big_json = "{\n  \"k\": \"" <> String.duplicate("v", 8000) <> "\"\n}"
    ansi = "\e[31mred\e[0m"
    msg = %{"role" => "user", "content" => [
      %{"type" => "tool_result", "tool_use_id" => "a", "content" => ansi},
      %{"type" => "tool_result", "tool_use_id" => "j", "content" => big_json}
    ]}
    out = Compressor.compress_lossless(%{"messages" => [msg]})
    [a, j] = get_in(out, ["messages", Access.at(0), "content"])
    assert a["content"] == "red"
    refute j["content"] =~ "[philter: truncated"          # NOT truncated
    assert j["content"] == "{\"k\":\"" <> String.duplicate("v", 8000) <> "\"}"   # minified, intact
  end

  test "compress_lossless leaves user text/system/model untouched and is total" do
    params = %{"messages" => [%{"role" => "user", "content" => [%{"type" => "text", "text" => String.duplicate("x", 9000)}]}], "system" => "s", "model" => "m"}
    assert Compressor.compress_lossless(params) == params
    assert Compressor.compress_lossless(%{"model" => "m"}) == %{"model" => "m"}
  end
end
