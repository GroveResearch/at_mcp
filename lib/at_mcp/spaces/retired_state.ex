defmodule AtMcp.Spaces.RetiredState do
  @moduledoc """
  Files earlier releases kept for a principal acting as its agents, removed
  at start (`clean/0`): `agent-passwords.json`, the agents' passwords an
  at_mcp before 0.4 kept, and `agent-revocations.json`, which agents' sessions
  their principal had revoked, so that one started again got a new key. A
  principal no longer signs in as its agent or gives it keys: the agent's own
  key is its root, and `startAgent` restores it.
  """

  require Logger

  @files ["agent-passwords.json", "agent-revocations.json"]

  @doc "The files `clean/0` removes, in the state folder."
  def paths, do: Enum.map(@files, &Path.join(AtMcp.Inbound.Store.default_dir(), &1))

  @doc "Removes each file there is (a regular file only, never through a link). Run at start."
  def clean do
    for path <- paths(), match?({:ok, %{type: :regular}}, File.lstat(path)) do
      case File.rm(path) do
        :ok ->
          Logger.info(["removed ", Path.basename(path), ", which this release no longer keeps"])

        {:error, reason} ->
          Logger.warning(["couldn't remove ", path, ": ", inspect(reason)])
      end
    end

    :ok
  end
end
