defmodule Requestmythos.Proxy.SSETest do
  use ExUnit.Case, async: true
  alias Requestmythos.Proxy.SSE

  test "parses complete frames and yields decoded JSON event maps" do
    {buf, events} = SSE.feed(SSE.new(), "event: message_start\ndata: {\"type\":\"message_start\"}\n\n")
    assert events == [%{"type" => "message_start"}]
    assert SSE.buffer(buf) == ""
  end

  test "handles a frame split across two chunks" do
    {buf, e1} = SSE.feed(SSE.new(), "data: {\"type\":\"message_de")
    assert e1 == []
    {buf, e2} = SSE.feed(buf, "lta\",\"usage\":{\"output_tokens\":5}}\n\n")
    assert e2 == [%{"type" => "message_delta", "usage" => %{"output_tokens" => 5}}]
    assert SSE.buffer(buf) == ""
  end

  test "ignores non-data lines and [DONE] sentinels" do
    {_buf, events} = SSE.feed(SSE.new(), "data: [DONE]\n\n")
    assert events == []
  end
end
