defmodule AtMcp.RequestCounts do
  @moduledoc """
  Owns the ETS table proto_rune counts outgoing requests in, for as long as
  at_mcp runs (#627).

  `ProtoRune.HTTPClient.RateLimiter` makes the table in whichever process
  sends the first request, and an ETS table goes with the process that made
  it. In at_mcp those are short-lived, so the counts were lost with each, and
  a request that had just seen the table could find it gone and raise
  `ArgumentError`. Made here, before anything sends, the table is always
  there.

  Retires when proto_rune keeps the table in a process of its own.
  """
  use GenServer

  @table ProtoRune.HTTPClient.RateLimiter

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    make()
    {:ok, nil}
  end

  # As proto_rune makes it. Another process may have made one first, when this
  # one starts again: that one is taken over once it goes.
  defp make do
    :ets.new(@table, [:named_table, :public, :set])
  rescue
    ArgumentError -> watch(:ets.info(@table, :owner))
  end

  defp watch(owner) when is_pid(owner), do: Process.monitor(owner)
  defp watch(:undefined), do: make()

  @impl true
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    make()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end
