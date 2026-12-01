defmodule AtMcp.Spaces.Host do
  @moduledoc """
  Whether each account's own host serves Spaces, as far as at_mcp knows:

    * `true` when its PDS's `com.atproto.server.describeServer` says
      `spacesAlpha: true` (as Spaces PDSes said before the Spaces release),
      or a Spaces call succeeded;
    * `false` only when a real Spaces call was answered that the host has no
      such method (`MethodNotImplemented`, `XRPCNotSupported`, 404 or 501),
      and only for #{div(10 * 60_000, 60_000)} minutes, so a host that gains Spaces
      later serves them again without a restart;
    * otherwise `:unknown`, which hides nothing.

  A sign-in never decides `false`: a PDS on the Spaces release doesn't say
  `spacesAlpha`, and a host in front of an authenticated proxy answers 401
  to any method, a made-up one too, so neither proves anything. Spaces are
  used directly; a host without them says so on the first call, and the
  tool says so plainly.
  """

  @unsupported_ttl_ms 10 * 60_000

  @doc "Reads `base`'s describeServer for `did` and keeps the answer."
  def check(did, base) when is_binary(did) and is_binary(base) do
    root = base |> String.trim_trailing("/") |> String.trim_trailing("/xrpc")
    :persistent_term.put({__MODULE__, :host, did}, host_name(root))
    url = root <> "/xrpc/com.atproto.server.describeServer"

    # Only a yes is taken from a sign-in; anything else leaves what a real
    # call showed (or nothing).
    case Req.get(url, retry: false, receive_timeout: 5_000, connect_options: [timeout: 5_000]) do
      {:ok, %{status: 200, body: %{"spacesAlpha" => true}}} ->
        :persistent_term.put({__MODULE__, did}, true)

      _ ->
        :ok
    end

    spaces?(did)
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  def check(_did, _base), do: :unknown

  @doc "`true`, `false` (a Spaces call just showed its host has none), or `:unknown`."
  def spaces?(did) when is_binary(did) do
    case :persistent_term.get({__MODULE__, did}, :unknown) do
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
  def mark(did, true) when is_binary(did), do: :persistent_term.put({__MODULE__, did}, true)

  def mark(did, false) when is_binary(did),
    do: :persistent_term.put({__MODULE__, did}, {false, System.monotonic_time(:millisecond)})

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
    :persistent_term.erase({__MODULE__, did})
    :persistent_term.erase({__MODULE__, :host, did})
  end

  @doc "What an account whose host serves no Spaces is told, in one line."
  def none_sentence,
    do:
      "This account's server doesn't support Spaces yet, so it can't keep notes or join groups here for now (it still sees group invites); it can post, reply, follow, be mentioned and be woken."
end
