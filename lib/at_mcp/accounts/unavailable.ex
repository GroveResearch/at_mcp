defmodule AtMcp.Accounts.Unavailable do
  @moduledoc """
  Why each account last failed to start, so `at_mcp-accounts reload` and an
  `account_unavailable` answer can say so instead of a bare "unavailable":
  the service's HTTP status and error name, and for a rate limit how long
  it asked to wait. Never a credential: only those fields, and a sentence
  made from them. Cleared when the account starts. An ETS table this
  process owns.
  """
  use GenServer

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Records why `id` failed to start, from the error `prepare` returned."
  def put(id, error) do
    if table?(), do: :ets.insert(@table, {id, reason(error)})
    :ok
  end

  @doc "Forgets `id`'s failure: it started."
  def clear(id) do
    if table?(), do: :ets.delete(@table, id)
    :ok
  end

  @doc "Why `id` last failed to start, or nil."
  def get(id) do
    case table?() && :ets.lookup(@table, id) do
      [{_, reason}] -> reason
      _ -> nil
    end
  end

  @doc """
  The reason for an error, as a map with only these keys: `reason` (a
  name), `http_status`, `error` (the service's error name), `retry_after_s`,
  `retried` (whether at_mcp tries the account again by itself, by the rule
  `AtMcp.Accounts` retries with) and `message`, a sentence for a person.
  Nothing else of the error is kept.
  """
  def reason({:error, _} = result) do
    retried? = AtMcp.Accounts.retry?(result)
    result |> elem(1) |> unwrap() |> describe(retried?)
  end

  def reason(other), do: describe(unwrap(other), AtMcp.Accounts.retry?({:error, other}))

  defp unwrap({:authentication_failed, error}), do: error
  defp unwrap(error), do: error

  defp describe(%AtMcp.Effects.Failure{} = f, retried?) do
    retry_after = retry_after(f)
    rate_limited? = f.detail == "rate_limited" or f.status == 429

    name =
      cond do
        rate_limited? -> "rate_limited"
        is_binary(f.detail) -> f.detail
        is_atom(f.detail) and not is_nil(f.detail) -> Atom.to_string(f.detail)
        true -> Atom.to_string(f.kind)
      end

    # A join waiting or lapsed says its own line (`AtMcp.Join.held/3`).
    message =
      if f.detail in [
           "pending_approval",
           "join_lapsed",
           "join_account_gone",
           "join_not_served",
           :scope_lexicon_missing
         ] and
           is_binary(f.message),
         do: f.message,
         else: sentence(name, f.status, retry_after, daily?(f)) <> next(retried?)

    %{
      reason: name,
      http_status: f.status,
      error: if(is_binary(f.detail), do: f.detail),
      retry_after_s: retry_after
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
    |> Map.merge(%{
      retried: retried?,
      message: message
    })
  end

  defp describe(atom, retried?) when is_atom(atom) do
    name = Atom.to_string(atom)
    %{reason: name, retried: retried?, message: sentence(name, nil, nil) <> next(retried?)}
  end

  defp describe(_other, retried?),
    do: %{
      reason: "unknown",
      retried: retried?,
      message: sentence("unknown", nil, nil) <> next(retried?)
    }

  # at_mcp's own daily cap, which its helper names in the message (no
  # credential is in it: it is at_mcp's own sentence).
  defp daily?(%AtMcp.Effects.Failure{status: nil, message: m}) when is_binary(m),
    do: String.contains?(m, "key sign-ins a day")

  defp daily?(_failure), do: false

  defp limiter(429), do: "The PDS is limiting sign-ins from this address"

  defp limiter(_status),
    do: "at_mcp is pacing its key sign-ins to stay under the PDS's limit"

  defp next(true), do: " at_mcp tries it again by itself."
  defp next(false), do: " It isn't tried again until the account is reconnected or reloaded."

  defp retry_after(%{retry_after: n}) when is_integer(n) and n >= 0, do: n
  defp retry_after(%{retry_after: n}) when is_float(n) and n >= 0, do: ceil(n)
  defp retry_after(_), do: nil

  @doc """
  The one line every place says for a held sign-in: the PDS's limit when it
  answered 429 (`status`), else at_mcp's own pacing; with the wait in
  seconds when known. `setup` and `repair` say it too.
  """
  def limited_sentence(status, retry_after_s), do: sentence("rate_limited", status, retry_after_s)

  @doc "The same line for `failure` itself: at_mcp's daily cap said as that."
  def limited_sentence(%AtMcp.Effects.Failure{} = failure, status, retry_after_s),
    do: sentence("rate_limited", status, retry_after_s, daily?(failure))

  # A 429 is the PDS's own answer; without one, the refusal was at_mcp's
  # own sign-in budget keeping it under the PDS's limit.
  defp sentence(name, status, n, daily? \\ false)

  defp sentence("rate_limited", nil, n, true),
    do:
      "at_mcp has sent as many key sign-ins today as it allows itself, to stay under the PDS's daily limit" <>
        if(is_integer(n), do: ": retry after #{n} s.", else: ".")

  defp sentence("rate_limited", status, n, _daily?),
    do: limiter(status) <> if(is_integer(n), do: ": retry after #{n} s.", else: ".")

  defp sentence(name, status, _, _) when is_integer(status),
    do: "Its sign-in failed: HTTP #{status} (#{name})."

  defp sentence(name, _status, _, _),
    do: "It couldn't start (#{name})."

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  defp table?, do: :ets.whereis(@table) != :undefined
end
