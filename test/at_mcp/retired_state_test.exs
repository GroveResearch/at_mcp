defmodule AtMcp.Spaces.RetiredStateTest do
  use ExUnit.Case, async: false

  alias AtMcp.Spaces.RetiredState

  @moduletag :capture_log

  test "the files earlier releases kept for acting as an agent are removed at start, and nothing else" do
    [passwords, revocations] = RetiredState.paths()
    dir = Path.dirname(passwords)
    File.mkdir_p!(dir)
    on_exit(fn -> Enum.each(RetiredState.paths(), &File.rm/1) end)

    File.write!(passwords, ~s({"principals":{"did:plc:p":{"did:plc:a":{"password":"secret"}}}}))
    File.write!(revocations, ~s({"did:plc:p":{"did:plc:a":true}}))
    keep = Path.join(dir, "agent-state-spaces.json")
    existed = File.exists?(keep)
    unless existed, do: File.write!(keep, "{}")
    on_exit(fn -> unless existed, do: File.rm(keep) end)

    assert :ok = RetiredState.clean()
    refute File.exists?(passwords)
    refute File.exists?(revocations)
    assert File.exists?(keep)

    # Nothing there: nothing to do.
    assert :ok = RetiredState.clean()
  end

  test "a link in a retired file's place is left alone" do
    [passwords, _] = RetiredState.paths()
    File.mkdir_p!(Path.dirname(passwords))
    target = Path.join(System.tmp_dir!(), "retired-target-#{System.unique_integer([:positive])}")
    File.write!(target, "elsewhere")
    File.ln_s!(target, passwords)

    on_exit(fn ->
      File.rm(passwords)
      File.rm(target)
    end)

    assert :ok = RetiredState.clean()
    assert File.read!(target) == "elsewhere"
  end
end
