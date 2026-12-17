defmodule AtMcp.Spaces.AgentPasswordsTest do
  @moduledoc "No agent's password is kept: an earlier file of them is removed at start."
  use ExUnit.Case, async: false
  alias AtMcp.Spaces.AgentPasswords

  setup do
    on_exit(fn -> File.rm(AgentPasswords.path()) end)
  end

  test "the kept passwords go, and nothing about revoked agents is kept instead" do
    File.mkdir_p!(Path.dirname(AgentPasswords.path()))

    File.write!(
      AgentPasswords.path(),
      Jason.encode!(%{
        version: 1,
        principals: %{"did:plc:p" => %{"did:plc:a" => %{password: "secret", stale: true}}}
      })
    )

    assert :ok = AgentPasswords.remove_kept()
    refute File.exists?(AgentPasswords.path())
    # Nothing to do the next time.
    assert :ok = AgentPasswords.remove_kept()
  end

  test "a symlink in its place is left alone, and its target untouched" do
    dir = Path.dirname(AgentPasswords.path())
    File.mkdir_p!(dir)
    target = Path.join(dir, "elsewhere-#{System.unique_integer([:positive])}.json")
    File.write!(target, "keep me")
    on_exit(fn -> File.rm(target) end)
    File.ln_s!(target, AgentPasswords.path())

    assert :ok = AgentPasswords.remove_kept()
    assert {:ok, %{type: :symlink}} = File.lstat(AgentPasswords.path())
    assert File.read!(target) == "keep me"
  end

  test "one that can't be removed is warned about, not said gone, and start goes on" do
    dir = Path.dirname(AgentPasswords.path())
    File.mkdir_p!(dir)
    File.write!(AgentPasswords.path(), "{}")
    File.chmod!(dir, 0o500)
    on_exit(fn -> File.chmod(dir, 0o700) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = AgentPasswords.remove_kept()
      end)

    File.chmod!(dir, 0o700)

    if File.exists?(AgentPasswords.path()) do
      assert log =~ "couldn't remove the kept agents' passwords"
      refute log =~ "none are kept now"
    end
  end
end
