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
end
