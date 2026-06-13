defmodule PhilterCliTest do
  use ExUnit.Case, async: true

  @script Path.expand("../bin/philter", __DIR__)

  test "wrap sets ANTHROPIC_BASE_URL to <PHILTER_URL>/passthrough and execs the command" do
    {out, 0} = System.cmd(@script, ["wrap", "printenv", "ANTHROPIC_BASE_URL"], env: [{"PHILTER_URL", "http://example:9999"}])
    assert String.trim(out) == "http://example:9999/passthrough"
  end

  test "wrap defaults PHILTER_URL to localhost:4000" do
    {out, 0} = System.cmd(@script, ["wrap", "printenv", "ANTHROPIC_BASE_URL"], env: [{"PHILTER_URL", ""}])
    assert String.trim(out) == "http://localhost:4000/passthrough"
  end

  test "wrap does NOT set ANTHROPIC_API_KEY (keeps the agent's own auth)" do
    # printenv exits 1 when the var is unset; capture via sh -c
    {out, _} = System.cmd(@script, ["wrap", "sh", "-c", "echo key=${ANTHROPIC_API_KEY:-unset}"], env: [{"ANTHROPIC_API_KEY", ""}])
    assert String.trim(out) == "key=unset"
  end

  test "help prints usage" do
    {out, _} = System.cmd(@script, ["help"], stderr_to_stdout: true)
    assert out =~ "philter wrap"
  end
end
