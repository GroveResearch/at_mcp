defmodule AtMcp.Wake.Held do
  @moduledoc """
  The time update_seen must stay before, for notifications held for an
  account's wake and not yet delivered: its oldest, on the AppView's clock.
  A notification's own time (`indexedAt`) is the AppView's; another (the
  stream's) is taken a minute earlier, since the clocks differ. Anything held
  with no time it can read, or only the time its author's client set
  (`createdAt`), makes the answer unknown, never none.
  """

  @margin_ms 60_000

  @doc "`{:ok, iso}` for the oldest, `{:ok, nil}` for none, or `:unknown`."
  def oldest(items) do
    Enum.reduce_while(items, {:ok, nil}, fn item, {:ok, oldest} ->
      case time(item) do
        {:ok, at} -> {:cont, {:ok, earlier(oldest, at)}}
        :error -> {:halt, :unknown}
      end
    end)
    |> case do
      {:ok, %DateTime{} = at} -> {:ok, DateTime.to_iso8601(at)}
      other -> other
    end
  end

  defp time(%{clock: :unknown}), do: :error

  defp time(item) do
    with at when is_binary(at) <- item[:indexed_at],
         {:ok, dt, _} <- DateTime.from_iso8601(at) do
      {:ok,
       if(item[:clock] == :appview, do: dt, else: DateTime.add(dt, -@margin_ms, :millisecond))}
    else
      _ -> :error
    end
  end

  defp earlier(nil, at), do: at
  defp earlier(a, b), do: if(DateTime.compare(b, a) == :lt, do: b, else: a)
end
