defmodule AtMcp.RecentReplies do
  @moduledoc """
  The replies this installation sent lately, by account and parent post.

  The duplicate-reply check reads the parent's thread from the app server,
  which shows a reply only once it has indexed it. Two sessions of one
  account answering the same mention a moment apart both passed that check
  (story 3's acceptance run 1): the account's writes run one at a time, but
  the second checked before the first was indexed. A reply sent here is
  remembered for 15 minutes, which covers that gap,
  and the check asks this first. Kept in memory only: after a restart the
  app server has long since indexed it.
  """
  use GenServer

  @table __MODULE__
  @ttl_ms 15 * 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  Remember that `account` replied to `parent` with `uri`. `scope` is the
  account's own process (AtMcp.Effects), so the memory goes with it.
  """
  def put(scope, account, parent, uri)
      when is_binary(account) and is_binary(parent) and is_binary(uri) do
    if table?(),
      do:
        :ets.insert(
          @table,
          {{scope, account, parent}, uri, now(), DateTime.utc_now() |> DateTime.to_iso8601()}
        )

    :ok
  end

  def put(_scope, _account, _parent, _uri), do: :ok

  @doc "The reply `account` sent to `parent` here lately, as `{uri, sent_at}`, or nil."
  def get(scope, account, parent) when is_binary(account) and is_binary(parent) do
    with true <- table?(),
         [{_key, uri, at, sent_at}] <- :ets.lookup(@table, {scope, account, parent}),
         true <- now() - at < @ttl_ms do
      {uri, sent_at}
    else
      _ -> nil
    end
  end

  def get(_scope, _account, _parent), do: nil

  @doc false
  # For tests: forget every remembered reply.
  def clear, do: if(table?(), do: :ets.delete_all_objects(@table), else: true)

  defp table?, do: :ets.whereis(@table) != :undefined
  defp now, do: System.monotonic_time(:millisecond)
end
