defmodule AtMcp.Spaces.Host do
  @moduledoc """
  Whether each account's own host serves Spaces, as far as at_mcp knows:

    * `true` once a Spaces call to it succeeded;
    * `false` only when a real Spaces call was answered that the host has no
      such method (`MethodNotImplemented`, `XRPCNotSupported`, or a bare 404
      or 501), and only for #{div(10 * 60_000, 60_000)} minutes, so a host that gains Spaces
      later serves them again without a restart;
    * otherwise `:unknown`, which hides nothing.

  A sign-in decides nothing: it only records the host's name. Its
  describeServer isn't read for a hint (`spacesAlpha` was the alpha's flag,
  and a released Spaces PDS doesn't send it). Spaces are used directly; a
  host without them says so on the first call, and the tool says so
  plainly.

  The marks are in an ETS table this process owns, so a mark costs one row,
  not a copy of every process's view as `:persistent_term` did.
  """
  use GenServer

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  @unsupported_ttl_ms 10 * 60_000

  @doc "Records the account\'s host, at a sign-in, and says what is known of it."
  def check(did, base) when is_binary(did) and is_binary(base) do
    root = base |> String.trim_trailing("/") |> String.trim_trailing("/xrpc")
    put({:host, did}, host_name(root))
    spaces?(did)
  end

  def check(_did, _base), do: :unknown

  @doc "`true`, `false` (a Spaces call just showed its host has none), or `:unknown`."
  def spaces?(did) when is_binary(did) do
    case get(did, :unknown) do
      {false, at} ->
        if System.monotonic_time(:millisecond) - at < @unsupported_ttl_ms,
          do: false,
          else: :unknown

      true ->
        true

      _ ->
        :unknown
    end
  end

  def spaces?(_did), do: :unknown

  @doc "The account's PDS, as `host` or `host:port`, from its last sign-in; nil before one."
  def host(did) when is_binary(did), do: get({:host, did}, nil)
  def host(_did), do: nil

  defp host_name(url) do
    case URI.parse(url) do
      %URI{host: h, port: p, scheme: s} when is_binary(h) ->
        if (s == "https" and p == 443) or (s == "http" and p == 80), do: h, else: "#{h}:#{p}"

      _ ->
        nil
    end
  end

  @doc "Whether `did`'s host is known to serve no Spaces."
  def none?(did), do: spaces?(did) == false

  @doc "Records what a Spaces call itself showed about `did`'s host."
  def mark(did, true) when is_binary(did), do: put(did, true)

  def mark(did, false) when is_binary(did),
    do: put(did, {false, System.monotonic_time(:millisecond)})

  @doc """
  Whether a Spaces call's failure says the host has no such method:
  `MethodNotImplemented` or `XRPCNotSupported`, or a bare 404 or 501 with no
  error name. A named error (`SpaceNotFound`, …) is the route answering; a
  401 (an authenticated proxy in front answers that to any method) or a
  scope refusal proves nothing.
  """
  def unsupported?(%{detail: detail}) when detail in ["MethodNotImplemented", "XRPCNotSupported"],
    do: true

  # A bare 404 or 501, with no error name: the route isn't there. A named
  # error (SpaceNotFound, RecordNotFound, …) is the route answering.
  def unsupported?(%{status: status, detail: detail}) when status in [404, 501],
    do: detail in [nil, "", "NotFound", "Not Found"]

  def unsupported?(_), do: false

  @doc false
  def forget(did) do
    if table?() do
      :ets.delete(@table, did)
      :ets.delete(@table, {:host, did})
    end

    :ok
  end

  defp put(key, value) do
    if table?(), do: :ets.insert(@table, {key, value})
    :ok
  end

  defp get(key, default) do
    case table?() && :ets.lookup(@table, key) do
      [{_, value}] -> value
      _ -> default
    end
  end

  defp table?, do: :ets.whereis(@table) != :undefined

  @doc "What an account whose host serves no Spaces is told, in one line."
  def none_sentence,
    do:
      "This account's server doesn't support Spaces yet, so it can't keep notes or join groups here for now (it still sees group invites); it can post, reply, follow, be mentioned and be woken."
end
