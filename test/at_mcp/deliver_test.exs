defmodule AtMcp.DeliverTest do
  use ExUnit.Case, async: false

  alias AtMcp.Deliver

  @rounds 20

  setup do
    Deliver.clear_callback(:all)
    on_exit(fn -> Deliver.clear_callback(:all) end)
    :ok
  end

  test "per-DID callbacks set at the same moment are all kept" do
    for round <- 1..@rounds do
      Deliver.clear_callback(:all)
      dids = dids("set-#{round}", 50)

      at_once(Enum.map(dids, fn did -> fn -> Deliver.set_callback(did, tagged(did)) end end))

      for did <- dids do
        assert is_function(Deliver.callback(did), 1), "round #{round}: lost #{did}"
        assert Deliver.callback(did).(:event) == did
      end
    end
  end

  test "per-DID sets and clears at the same moment end in the expected state" do
    for round <- 1..@rounds do
      Deliver.clear_callback(:all)
      kept = dids("kept-#{round}", 25)
      cleared = dids("cleared-#{round}", 25)
      added = dids("added-#{round}", 25)

      for did <- kept ++ cleared, do: :ok = Deliver.set_callback(did, tagged(did))

      at_once(
        Enum.map(cleared, fn did -> fn -> Deliver.clear_callback(did) end end) ++
          Enum.map(added, fn did -> fn -> Deliver.set_callback(did, tagged(did)) end end)
      )

      for did <- kept ++ added do
        assert is_function(Deliver.callback(did), 1), "round #{round}: lost #{did}"
      end

      for did <- cleared do
        assert Deliver.callback(did) == nil, "round #{round}: #{did} came back"
      end
    end
  end

  defp dids(prefix, n), do: for(i <- 1..n, do: "did:plc:deliver-#{prefix}-#{i}")

  defp tagged(did), do: fn _event -> did end

  # Starts one process per function, lets them all go at once, and waits for
  # every one to return :ok.
  defp at_once(funs) do
    parent = self()

    pids =
      Enum.map(funs, fn fun ->
        spawn_link(fn ->
          receive do
            :go -> send(parent, {:done, self(), fun.()})
          end
        end)
      end)

    Enum.each(pids, &send(&1, :go))

    for pid <- pids do
      assert_receive {:done, ^pid, :ok}, 5_000
    end
  end
end
