defmodule AtMcp.Spaces.Hearing do
  @moduledoc """
  Whether the town AppView was reading each of an account's groups when
  at_mcp last registered the group's members space, and when that was. The
  background sync (`AtMcp.Spaces.InboxTokens`) writes it, a group at a
  time; `get_my_groups` reads it and never asks the AppView itself. An ETS
  table this process owns, so a write costs one row, never a global copy.
  """
  use GenServer

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Records what a check of `group` for `account` found: `%{lost: boolean, at: iso8601}`."
  def put(account, group, found) do
    if table?(), do: :ets.insert(@table, {{account, group}, found})
    :ok
  end

  @doc "What the last check of `group` for `account` found, or nil."
  def get(account, group) do
    case table?() && :ets.lookup(@table, {account, group}) do
      [{_, found}] -> found
      _ -> nil
    end
  end

  @doc false
  # Forgets every check: for tests.
  def clear do
    if table?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  defp table?, do: :ets.whereis(@table) != :undefined
end
