defmodule AtMcp.DPoPNonces do
  @moduledoc """
  The DPoP nonce each server last gave, by origin, so an OAuth session's next
  proof to it carries that nonce from the first try.

  A PDS asks for its current nonce in every DPoP proof (RFC 9449 §8). It
  gives one in the `DPoP-Nonce` header of each answer, and it refuses a proof
  without it with a 401 `use_dpop_nonce`. proto_rune's client then sends the
  request once more with the given nonce, but it keeps the nonce only for
  that one call ("nonces are not persisted"). So every OAuth request was
  sent twice: a refusal, then the request. A town PDS saw about one in five
  at_mcp requests refused this way.

  `AtMcp.ProtoRuneHTTP` records the nonce from every answer to a request that
  carried a DPoP proof (`put/2`). `AtMcp.ATProto` puts the origin's last
  nonce into the session before it signs a proof (`into/2`). A nonce that went
  stale since (a PDS rotates its nonce about every minute and takes the
  last few) is refused as before, and proto_rune's retry with the new one
  goes through, so it is never worse than no cache. The nonce is the server's,
  the same for every account it serves, and not a secret: it binds no key.

  It is kept in memory for this running process alone.
  """
  use GenServer

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  @doc "Remember `nonce` as the last one `url`'s origin gave."
  def put(url, nonce) when is_binary(nonce) and nonce != "" do
    with {:ok, origin} <- origin(url), true <- table?() do
      :ets.insert(@table, {origin, nonce})
    end

    :ok
  end

  def put(_url, _nonce), do: :ok

  @doc "The last nonce `url`'s origin gave, or nil."
  def get(url) do
    with {:ok, origin} <- origin(url),
         true <- table?(),
         [{_, nonce}] <- :ets.lookup(@table, origin) do
      nonce
    else
      _ -> nil
    end
  end

  @doc """
  `session` with the last nonce `url`'s origin gave, for an OAuth session
  (the one kind whose proof carries a nonce); any other session as it is.
  """
  def into(%ProtoRune.Atproto.OAuth.Session{} = session, url) do
    case get(url) do
      nil -> session
      nonce -> %{session | dpop_nonce: nonce}
    end
  end

  def into(session, _url), do: session

  @doc "Forget every nonce (tests)."
  def clear do
    if table?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  defp origin(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port} when is_binary(scheme) and is_binary(host) ->
        {:ok, {String.downcase(scheme), String.downcase(host), port}}

      _ ->
        :error
    end
  end

  defp origin(_url), do: :error

  defp table?, do: :ets.whereis(@table) != :undefined
end
