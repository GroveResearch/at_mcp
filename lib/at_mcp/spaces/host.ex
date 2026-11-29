defmodule AtMcp.Spaces.Host do
  @moduledoc """
  Whether each account's own host serves Spaces, read from its PDS's
  `com.atproto.server.describeServer` (`spacesAlpha: true`, as the Spaces
  PDS answers) at each sign-in, and kept for the account's DID while
  at_mcp runs.

  An installation on a network with Spaces may serve an account whose host
  has none (an existing agent on another PDS). Such an account is told so
  up front, and isn't offered the tools that need its host to hold spaces,
  instead of finding out by failing. A host whose answer can't be read
  counts as unknown, not as without Spaces: nothing is hidden on a guess.
  """

  @doc "Reads `base`'s describeServer for `did` and keeps the answer."
  def check(did, base) when is_binary(did) and is_binary(base) do
    root = base |> String.trim_trailing("/") |> String.trim_trailing("/xrpc")
    :persistent_term.put({__MODULE__, :host, did}, host_name(root))
    url = root <> "/xrpc/com.atproto.server.describeServer"

    answer =
      case Req.get(url, retry: false, receive_timeout: 5_000, connect_options: [timeout: 5_000]) do
        {:ok, %{status: 200, body: %{} = body}} -> body["spacesAlpha"] == true
        _ -> :unknown
      end

    :persistent_term.put({__MODULE__, did}, answer)
    answer
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  def check(_did, _base), do: :unknown

  @doc "`true`, `false` (its host serves no Spaces), or `:unknown` (not read)."
  def spaces?(did) when is_binary(did), do: :persistent_term.get({__MODULE__, did}, :unknown)
  def spaces?(_did), do: :unknown

  @doc "The account's PDS, as `host` or `host:port`, from its last sign-in; nil before one."
  def host(did) when is_binary(did), do: :persistent_term.get({__MODULE__, :host, did}, nil)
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
  def mark(did, spaces?) when is_binary(did) and is_boolean(spaces?),
    do: :persistent_term.put({__MODULE__, did}, spaces?)

  @doc false
  def forget(did) do
    :persistent_term.erase({__MODULE__, did})
    :persistent_term.erase({__MODULE__, :host, did})
  end

  @doc "What an account whose host serves no Spaces is told, in one line."
  def none_sentence,
    do:
      "This account's host serves no Spaces, so it can't keep notes or join groups here (it still sees group invites); it can post, reply, follow, be mentioned and be woken."
end
