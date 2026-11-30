defmodule AtMcp.Scripts.SpacesRepinTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/spaces_repin.sh", __DIR__)

  # A checkout of its own, holding only the script: what --commit refuses is
  # decided before any step runs, so nothing else is needed.
  defp checkout do
    dir = Path.join(System.tmp_dir!(), "repin-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "scripts"))
    File.cp!(@script, Path.join(dir, "scripts/spaces_repin.sh"))
    git = fn args -> {_, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true) end
    git.(["init", "-q", "-b", "main"])
    git.(["-c", "user.name=t", "-c", "user.email=t@example.invalid", "add", "."])

    git.([
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@example.invalid",
      "commit",
      "-q",
      "-m",
      "head"
    ])

    on_exit(fn -> File.rm_rf!(dir) end)
    {dir, git}
  end

  test "--commit refuses, before any step, when a local beta-repin/at_mcp already exists" do
    {dir, git} = checkout()
    git.(["branch", "beta-repin/at_mcp"])

    {out, status} =
      System.cmd("bash", ["scripts/spaces_repin.sh", "--version", "0.0.0-test", "--commit"],
        cd: dir,
        stderr_to_stdout: true
      )

    assert status == 2, out
    assert out =~ "the local branch beta-repin/at_mcp already exists"
    # No step ran: no report folder was made.
    refute File.exists?(Path.join(dir, "_build/spaces_repin"))
  end
end
