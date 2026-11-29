defmodule AtMcp.Spaces.TownChoice do
  @moduledoc """
  Groups whose founder chose, at founding, not to let the town AppView read
  them (`create_group` with `town_notifications: false`), kept in the state
  folder (`town-declined.json`). Routine sync approves the AppView's grant
  only to reconnect a group: never a first grant the founder turned down.
  """

  @doc false
  def path,
    do:
      Application.get_env(:at_mcp, :town_choice_path) ||
        Path.join(AtMcp.Inbound.Store.default_dir(), "town-declined.json")

  @doc "Records that `group`'s founder declined the town AppView's grant."
  def decline(group) when is_binary(group) do
    {:ok, :ok} =
      AtMcp.PrivateFile.mutate(path(), fn current ->
        groups = MapSet.put(decode(current), group)
        {:ok, Jason.encode!(%{"version" => 1, "declined" => Enum.sort(groups)}), :ok}
      end)

    :ok
  end

  @doc "Clears a declined group: a member let the town AppView in after all."
  def allow(group) when is_binary(group) do
    if declined?(group) do
      {:ok, :ok} =
        AtMcp.PrivateFile.mutate(path(), fn current ->
          groups = MapSet.delete(decode(current), group)
          {:ok, Jason.encode!(%{"version" => 1, "declined" => Enum.sort(groups)}), :ok}
        end)
    end

    :ok
  end

  @doc "Whether `group`'s founder declined it."
  def declined?(group) when is_binary(group) do
    case AtMcp.PrivateFile.read(path()) do
      {:ok, contents} -> MapSet.member?(decode(contents), group)
      _ -> false
    end
  end

  defp decode(contents) when is_binary(contents) do
    case Jason.decode(contents) do
      {:ok, %{"declined" => list}} when is_list(list) -> MapSet.new(list)
      _ -> MapSet.new()
    end
  end

  defp decode(_missing), do: MapSet.new()
end
