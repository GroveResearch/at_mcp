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
  name), `http_status`, `error` (the service's error name), `retry_after_s`
  and `message`, a sentence for a person. Nothing else of the error is kept.
  """
  def reason({:error, error}), do: reason(error)
  def reason({:authentication_failed, error}), do: reason(error)

  def reason(%AtMcp.Effects.Failure{} = f) do
    retry_after = retry_after(f)
    rate_limited? = f.detail == "rate_limited" or f.status == 429

    name =
      cond do
        rate_limited? -> "rate_limited"
        is_binary(f.detail) -> f.detail
        is_atom(f.detail) and not is_nil(f.detail) -> Atom.to_string(f.detail)
        true -> Atom.to_string(f.kind)
      end

    %{
      reason: name,
      http_status: f.status,
      error: if(is_binary(f.detail), do: f.detail),
      retry_after_s: retry_after
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
    |> Map.put(:message, sentence(name, f.status, retry_after))
  end

  def reason(atom) when is_atom(atom) do
    name = Atom.to_string(atom)
    %{reason: name, message: sentence(name, nil, nil)}
  end

  def reason(_other), do: %{reason: "unknown", message: sentence("unknown", nil, nil)}

  defp retry_after(%{retry_after: n}) when is_integer(n) and n >= 0, do: n
  defp retry_after(%{retry_after: n}) when is_float(n) and n >= 0, do: ceil(n)
  defp retry_after(_), do: nil

  defp sentence("rate_limited", _status, n) when is_integer(n),
    do: "Its PDS is rate limiting sign-ins: retry after #{n} s. at_mcp tries it again by itself."

  defp sentence("rate_limited", _status, _),
    do: "Its PDS is rate limiting sign-ins. at_mcp tries it again by itself."

  defp sentence(name, status, _) when is_integer(status),
    do: "Its sign-in failed: HTTP #{status} (#{name}). at_mcp tries it again by itself."

  defp sentence(name, _status, _),
    do: "It couldn't start (#{name}). at_mcp tries it again by itself."

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  defp table?, do: :ets.whereis(@table) != :undefined
end
