defmodule AtMcp.Spaces.RouteHold do
  @moduledoc """
  A hold on fresh sign-ins for an agent route the PDS didn't grant
  (`agent_routes_not_granted`), per account and route: a sign-in it
  accepts without the route is no refusal of the key, so the key's own
  hold (`key_refused`) doesn't cover it, and each call would otherwise
  sign in again, spending the address's sign-in budget. 30 s after the
  first, doubling to 10 minutes while it keeps being refused; a grant
  clears it.
  """
  use GenServer

  @table __MODULE__
  @first_ms 30_000
  @cap_ms 10 * 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, write_concurrency: true])
    {:ok, nil}
  end

  @doc "`:ok`, or `:held` while a refused route's hold stands."
  def check(did, method) do
    case table?() && :ets.lookup(@table, {did, method}) do
      [{_, until, _hold}] -> if now() < until, do: :held, else: :ok
      _ -> :ok
    end
  end

  @doc "Holds the route after a sign-in that wasn't granted it."
  def hold(did, method) do
    if table?() do
      hold =
        case :ets.lookup(@table, {did, method}) do
          # Refused again within its last hold's span after it ended:
          # doubled. An old refusal long past starts over.
          [{_, until, previous}] ->
            if now() - until < previous,
              do: min(previous * 2, @cap_ms),
              else: Application.get_env(:at_mcp, :route_hold_ms, @first_ms)

          _ ->
            Application.get_env(:at_mcp, :route_hold_ms, @first_ms)
        end

      :ets.insert(@table, {{did, method}, now() + hold, hold})
    end

    :ok
  end

  @doc "Clears the route's hold: a sign-in was granted it."
  def clear(did, method) do
    if table?(), do: :ets.delete(@table, {did, method})
    :ok
  end

  @doc false
  # Tests: every hold forgotten.
  def clear_all do
    if table?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  defp table?, do: :ets.whereis(@table) != :undefined
  defp now, do: System.monotonic_time(:millisecond)
end
