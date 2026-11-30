defmodule AtMcp.RecentReplies do
  @moduledoc """
  The replies this running installation sent lately, by account and parent
  post.

  The duplicate-reply check reads the parent's thread from the app server,
  which shows a reply only once it has indexed it. Two sessions of one
  account answering the same mention a moment apart both passed that check:
  the account's writes run one at a time, but the second checked before the
  first was indexed. A reply sent here is remembered for 15 minutes, which
  covers that gap, and the check asks this first. A reply is remembered as
  maybe before it is sent, and stays so when its outcome is unknown (a lost
  answer, a deadline, a crash): the next one is refused until the thread is
  checked, or `again: true` is passed. A reply refused for sure is
  forgotten. Each new entry clears the ones older than 15 minutes.

  Its scope is the running process alone: it is kept in memory, so a
  restart forgets it, and another installation of the same account never
  sees it. After a restart, or from another installation, only the thread
  shows a reply, once the app server has indexed it.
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
  Remember that `account` replied to `parent`: with the reply's `uri`, or
  `:sent` when its result named none, or `:maybe` when the outcome is
  unknown.
  """
  def put(account, parent, reply) when is_binary(account) and is_binary(parent) do
    reply = if is_binary(reply) or reply == :maybe, do: reply, else: :sent

    if table?() do
      now = now()
      :ets.select_delete(@table, [{{:_, :_, :"$1", :_}, [{:<, :"$1", now - @ttl_ms}], [true]}])

      :ets.insert(
        @table,
        {{account, parent}, reply, now, DateTime.utc_now() |> DateTime.to_iso8601()}
      )
    end

    :ok
  end

  def put(_account, _parent, _reply), do: :ok

  @doc "The entry for `account` and `parent` as it is, to put back with `restore/3`; nil if none."
  def entry(account, parent) when is_binary(account) and is_binary(parent) do
    with true <- table?(),
         [row] <- :ets.lookup(@table, {account, parent}),
         do: row,
         else: (_ -> nil)
  end

  def entry(_account, _parent), do: nil

  @doc "Put back an entry taken with `entry/2`, or forget it when there was none."
  def restore(account, parent, nil), do: delete(account, parent)

  def restore(_account, _parent, row) when is_tuple(row) do
    if table?(), do: :ets.insert(@table, row)
    :ok
  end

  @doc "Forget what `account` sent to `parent`."
  def delete(account, parent) when is_binary(account) and is_binary(parent) do
    if table?(), do: :ets.delete(@table, {account, parent})
    :ok
  end

  def delete(_account, _parent), do: :ok

  @doc """
  What `account` sent to `parent` here lately, as `{uri | :sent | :maybe,
  sent_at}`, or nil.
  """
  def get(account, parent) when is_binary(account) and is_binary(parent) do
    with true <- table?(),
         [{_key, reply, at, sent_at}] <- :ets.lookup(@table, {account, parent}),
         true <- now() - at < @ttl_ms do
      {reply, sent_at}
    else
      _ -> nil
    end
  end

  def get(_account, _parent), do: nil

  @doc false
  # For tests: forget every remembered reply.
  def clear, do: if(table?(), do: :ets.delete_all_objects(@table), else: true)

  @doc false
  # For tests: how many replies are remembered.
  def size, do: if(table?(), do: :ets.info(@table, :size), else: 0)

  defp table?, do: :ets.whereis(@table) != :undefined
  defp now, do: System.monotonic_time(:millisecond)
end
