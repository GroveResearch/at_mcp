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
        # Said as it happened: a file that couldn't be removed (a state
        # folder this user can't write) is warned about, never said gone.
        # Start isn't held up for it.
        case File.rm(path()) do
          :ok ->
            Logger.info("removed the kept agents' passwords (#{path()}); none are kept now")

          {:error, reason} ->
            Logger.warning(
              "couldn't remove the kept agents' passwords (#{path()}): #{:file.format_error(reason)}. Delete it by hand; at_mcp no longer reads it."
            )
        end

        :ok

      _ ->
        :ok
    end
  end
end
