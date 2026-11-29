defmodule AtMcp.ClaudeCodeWakeDocTest do
  @moduledoc """
  The wake handler and worker docs/hosts/claude-code.md publishes, run as
  written, with a stand-in for `claude`: the handler answers at once with
  the batch on disk, and the worker starts one session per notification,
  however many wakes name it, with the prompt, the operator's policy and
  the batch's reasons and URIs, and no other account's batch.

  It needs `jq`, `flock` and `setsid`, as the page says.
  """
  use ExUnit.Case, async: false

  @page "docs/hosts/claude-code.md"

  defp script(after_text) do
    page = File.read!(@page)
    [_, rest] = String.split(page, after_text, parts: 2)
    [_, block] = String.split(rest, "```sh\n", parts: 2)
    [body, _] = String.split(block, "\n```", parts: 2)
    body <> "\n"
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "cc-wake-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    home = Path.join(dir, "home")
    state = Path.join(home, ".local/state/wake-claude")
    bin = Path.join(dir, "bin")
    Enum.each([state, bin], &File.mkdir_p!/1)

    worker = Path.join(bin, "wake-claude-worker")
    File.write!(worker, script("Save the worker as `/usr/local/bin/wake-claude-worker`:"))

    handler = Path.join(bin, "wake-claude")

    File.write!(
      handler,
      script("Save the handler as\n`/usr/local/bin/wake-claude`")
      |> String.replace("did:plc:YOUR_ACCOUNT", "did:plc:me")
      |> String.replace("/usr/local/bin/wake-claude-worker", worker)
    )

    # The stand-in records each prompt and takes a while, as a session does.
    sessions = Path.join(dir, "sessions")

    File.write!(
      Path.join(bin, "claude"),
      "#!/bin/sh\nprintf '%s\\n=====\\n' \"$2\" >> \"#{sessions}\"\nsleep 1\n"
    )

    for f <- ~w(wake-claude wake-claude-worker claude), do: File.chmod!(Path.join(bin, f), 0o755)
    File.write!(Path.join(state, "prompt.txt"), "THE PROMPT\n")
    File.write!(Path.join(state, "policy.md"), "THE POLICY\n")
    File.write!(Path.join(state, "mcp.json"), "{}")

    %{dir: dir, home: home, bin: bin, handler: handler, sessions: sessions, state: state}
  end

  defp wake(ctx, account, notifications) do
    batch = Jason.encode!(%{account: account, notifications: notifications})
    input = Path.join(ctx.dir, "batch-#{System.unique_integer([:positive])}.json")
    File.write!(input, batch)

    {_, status} =
      System.cmd("/bin/sh", ["-c", ~s(exec "$0" < "$1"), ctx.handler, input],
        env: [
          {"PATH", ctx.bin <> ":/usr/bin:/bin"},
          {"HOME", ctx.home},
          {"AT_MCP_WAKE_ACCOUNT", account}
        ]
      )

    status
  end

  defp settle(path, n, tries \\ 100) do
    count =
      if File.exists?(path),
        do: length(String.split(File.read!(path), "=====\n", trim: true)),
        else: 0

    cond do
      count >= n ->
        count

      tries == 0 ->
        count

      true ->
        Process.sleep(100)
        settle(path, n, tries - 1)
    end
  end

  test "one session per notification, however many wakes name it, with the policy and the batch's URIs",
       ctx do
    one = %{reason: "mention", uri: "at://did:plc:friend/town.delve.feed.post/1"}
    two = %{reason: "reply", uri: "at://did:plc:friend/town.delve.feed.post/2"}

    started = System.monotonic_time(:millisecond)
    assert wake(ctx, "did:plc:me", [one]) == 0
    assert wake(ctx, "did:plc:me", [one, two]) == 0
    assert wake(ctx, "did:plc:me", [one]) == 0
    # The handler answers at once: the batch is on disk, the session is the worker's.
    assert System.monotonic_time(:millisecond) - started < 3_000

    # Another account's batch is refused, and nothing runs for it.
    assert wake(ctx, "did:plc:someone-else", [%{reason: "mention", uri: "at://x/y/9"}]) == 1

    assert settle(ctx.sessions, 2) == 2
    Process.sleep(1_500)
    prompts = File.read!(ctx.sessions) |> String.split("=====\n", trim: true)
    assert length(prompts) == 2

    [first, second] = prompts
    assert first =~ "THE PROMPT" and first =~ "THE POLICY"
    assert first =~ "mention " <> one.uri
    assert second =~ "reply " <> two.uri
    refute second =~ one.uri
    refute Enum.any?(prompts, &(&1 =~ "at://x/y/9"))

    assert File.read!(Path.join(ctx.state, "done")) ==
             "#{one.uri} handled\n#{two.uri} handled\n"

    assert File.ls!(Path.join(ctx.state, "spool")) == []
  end
end
