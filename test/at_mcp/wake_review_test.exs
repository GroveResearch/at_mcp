defmodule AtMcp.WakeReviewTest do
  @moduledoc """
  Review of waking agents (feat/agent-wake). Fails on c052517.
  """
  use ExUnit.Case, async: false

  # The wake command is meant not to inherit at_mcp's own settings, where an
  # app password lives. at_mcp still reads an account's app password under
  # its deprecated BLUESKY_ name (config/runtime.exs), which the command
  # inherits.
  test "the wake command inherits no app password, under any name at_mcp reads" do
    out = Path.join(System.tmp_dir!(), "wake-env-#{System.unique_integer([:positive])}")
    System.put_env("BLUESKY_APP_PASSWORD", "review-app-password")
    System.put_env("AT_MCP_APP_PASSWORD", "review-app-password-2")

    on_exit(fn ->
      System.delete_env("BLUESKY_APP_PASSWORD")
      System.delete_env("AT_MCP_APP_PASSWORD")
      File.rm(out)
    end)

    payload = AtMcp.Wake.payload("did:plc:review", [])
    assert :ok = AtMcp.Wake.run({:command, "env > " <> out}, payload)
    env = File.read!(out)

    refute env =~ "review-app-password-2"
    refute env =~ "review-app-password"
  end
end
