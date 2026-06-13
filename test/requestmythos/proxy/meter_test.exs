defmodule Requestmythos.Proxy.MeterTest do
  use ExUnit.Case, async: true
  alias Requestmythos.Proxy.Meter
  alias Requestmythos.Catalog.Model

  defp model do
    %Model{input_price: Decimal.new("10"), output_price: Decimal.new("50"), cache_read_price: Decimal.new("1"), cache_write_price: Decimal.new("12.5")}
  end

  test "accumulates usage from message_start + message_delta and computes cost" do
    m = Meter.new(model(), Decimal.new("100"))   # remaining budget $100
    m = Meter.handle_event(m, %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 1_000_000, "output_tokens" => 1}}})
    m = Meter.handle_event(m, %{"type" => "message_delta", "usage" => %{"output_tokens" => 1_000_000}})
    # $10 input + $50 output = $60
    assert Decimal.equal?(Meter.cost(m), Decimal.new("60"))
    assert Meter.decision(m) == :continue
  end

  test "signals cutoff when running cost crosses remaining" do
    m = Meter.new(model(), Decimal.new("15"))    # only $15 left
    m = Meter.handle_event(m, %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 1_000_000, "output_tokens" => 1}}})
    # $10 so far < $15 → continue
    assert Meter.decision(m) == :continue
    m = Meter.handle_event(m, %{"type" => "message_delta", "usage" => %{"output_tokens" => 200_000}})
    # + $10 output = $20 ≥ $15 → cutoff
    assert Meter.decision(m) == :cutoff
  end

  test "final_usage/1 returns the Anthropic token classes for settlement" do
    m = Meter.new(model(), Decimal.new("100"))
    m = Meter.handle_event(m, %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 500, "cache_read_input_tokens" => 100, "output_tokens" => 1}}})
    m = Meter.handle_event(m, %{"type" => "message_delta", "usage" => %{"output_tokens" => 200}})
    assert Meter.final_usage(m) == %{input_tokens: 500, output_tokens: 200, cache_read_input_tokens: 100, cache_creation_input_tokens: 0}
  end
end
