defmodule AtMcp.RequestCountsTest do
  @moduledoc """
  #627: proto_rune's table of request counts went with the process that sent
  the first request, under the requests of others.
  """
  # Restarts the process that owns the one table.
  use ExUnit.Case, async: false

  alias ProtoRune.HTTPClient.RateLimiter

  defp request(key), do: RateLimiter.await_turn(key, requests_per_minute: 1_000)

  defp count(key),
    do: RateLimiter |> :ets.match({{key, :_}, :"$1"}) |> List.flatten() |> Enum.sum()

  defp owner, do: :ets.info(RateLimiter, :owner)

  defp eventually(check, left \\ 200) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("never happened")
      true -> Process.sleep(10) && eventually(check, left - 1)
    end
  end

  test "the counts outlive the processes that send the requests" do
    key = "counts-#{System.unique_integer([:positive])}.test"
    for _ <- 1..3, do: Task.await(Task.async(fn -> request(key) end))
    assert count(key) == 3
    assert owner() == Process.whereis(AtMcp.RequestCounts)
  end

  test "a table a request made while the owner was away is replaced once it goes" do
    parent = self()
    :ok = Supervisor.terminate_child(AtMcp.Supervisor, AtMcp.RequestCounts)
    on_exit(fn -> Supervisor.restart_child(AtMcp.Supervisor, AtMcp.RequestCounts) end)

    asker =
      spawn(fn ->
        request("away.test")
        send(parent, :asked)
        receive do: (:leave -> :ok)
      end)

    assert_receive :asked
    assert owner() == asker

    {:ok, counts} = Supervisor.restart_child(AtMcp.Supervisor, AtMcp.RequestCounts)
    assert owner() == asker
    send(asker, :leave)
    eventually(fn -> owner() == counts end)
    assert request("away.test") == :ok
  end
end
