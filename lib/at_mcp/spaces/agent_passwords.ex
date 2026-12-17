defmodule AtMcp.Spaces.AgentPasswords do
  @moduledoc """
  No agent's password is kept, and nothing about its sessions: whether an
  agent may act is its PDS's to say (`AtMcp.AgentState`). An installation
  that once kept agents' passwords (`agent-passwords.json`) has that file
  removed at start by `remove_kept/0`.
  """

  require Logger

  @doc false
  def path, do: Path.join(AtMcp.Inbound.Store.default_dir(), "agent-passwords.json")

  @doc "Removes the file of agents' passwords an earlier at_mcp kept. Run at start."
  def remove_kept do
    # Whatever its mode: a file of passwords readable by others is all the
    # more reason to remove it.
    case File.lstat(path()) do
      {:ok, %{type: :regular}} ->
        File.rm(path())
        Logger.info("removed the kept agents' passwords (#{path()}); none are kept now")
        :ok

      _ ->
        :ok
    end
  end
end
