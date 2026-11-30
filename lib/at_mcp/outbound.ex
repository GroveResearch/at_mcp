defmodule AtMcp.Outbound do
  @moduledoc """
  The hosts at_mcp may connect to, when `AT_MCP_ALLOWED_HOSTS` names them.

  Unset, at_mcp connects wherever its work takes it, as it always has. Set,
  every outbound connection is checked against the list first, by the host
  name as written in the URL, so a refused host is never looked up or
  connected to. That holds whatever the machine's DNS answers, which is the
  point: a guard that a reset `/etc/resolv.conf` undoes guards nothing.

  The list is comma-separated patterns, matched without regard to case:

    * `localhost`, `127.0.0.1`, `::1`, `pds.example`: that host exactly;
    * `*.example`: any host below `example` (`a.example`, `a.b.example`),
      not `example` itself.

  Ports are not part of a pattern. Where the checks are:

    * every Req request, through `AtMcp.Outbound.Adapter`, which `install/0`
      makes Req's default adapter at boot. Each redirect is a new request,
      so it is checked too. That is every HTTP call at_mcp makes: PDS and
      AppView calls (through proto_rune's Req adapter), DID documents, link
      cards, images, wake and delivery posts;
    * the Jetstream WebSocket (`AtMcp.Stream.Jetstream.HTTP1`);
    * the Spaces helper's `fetch`, OAuth included: `AtMcp.Spaces.Helper`
      passes the list on at `init`, and the helper checks it before every
      request and every redirect it follows.

  A refused request fails with `AtMcp.Outbound.Refused`, which names the
  host and this setting.

  Not covered: a handle's DNS TXT record (`_atproto.<handle>`) is a lookup,
  not a connection, and is not checked here.
  """

  defmodule Refused do
    @moduledoc "A request to a host `AT_MCP_ALLOWED_HOSTS` doesn't name."
    defexception [:host]

    @impl true
    def message(%{host: host}),
      do:
        "at_mcp didn't connect to #{inspect(host)}: it isn't in AT_MCP_ALLOWED_HOSTS, " <>
          "so the request was refused before any lookup or connection"
  end

  defmodule Adapter do
    @moduledoc """
    Req's adapter while `AT_MCP_ALLOWED_HOSTS` is set: checks the request's
    host, then hands it to Req's own adapter, `Req.Finch`.
    """

    @doc false
    def run(%Req.Request{url: url} = request) do
      case AtMcp.Outbound.check(url) do
        :ok -> Req.Finch.run(request)
        {:error, refused} -> {request, refused}
      end
    end
  end

  @doc """
  Parses `AT_MCP_ALLOWED_HOSTS`: `{:ok, patterns}`, or `{:error, entry}` for
  the first entry that is no host name, IP address or `*.` pattern.
  """
  def parse(value) when is_binary(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&(&1 |> String.trim() |> normalize()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      if valid?(entry), do: {:cont, {:ok, [entry | acc]}}, else: {:halt, {:error, entry}}
    end)
    |> case do
      {:ok, []} -> {:error, value}
      {:ok, patterns} -> {:ok, Enum.reverse(patterns)}
      error -> error
    end
  end

  @doc "The patterns in force, or nil when every host is allowed."
  def patterns, do: Application.get_env(:at_mcp, :allowed_hosts)

  @doc """
  Whether a request may go to `url` (a string or `URI`): `:ok`, or
  `{:error, %Refused{}}`. Always `:ok` when no list is set.
  """
  def check(url, patterns \\ patterns())

  def check(_url, nil), do: :ok

  def check(url, patterns) do
    host = host(url)
    if allowed?(host, patterns), do: :ok, else: {:error, %Refused{host: host}}
  end

  @doc "Whether `host` matches one of `patterns`."
  def allowed?(host, patterns) when is_binary(host) do
    host = normalize(host)

    host != "" and
      Enum.any?(patterns, fn
        "*." <> domain -> String.ends_with?(host, "." <> domain)
        exact -> host == exact
      end)
  end

  def allowed?(_host, _patterns), do: false

  @doc """
  Makes `AtMcp.Outbound.Adapter` Req's default adapter when a list is set,
  keeping every other default. Unset, Req's defaults are left as they are.
  """
  def install do
    if patterns() do
      Req.default_options()
      |> Keyword.put(:adapter, Adapter)
      |> Req.default_options()
    end

    :ok
  end

  defp host(%URI{host: host}), do: host
  defp host(url) when is_binary(url), do: URI.parse(url).host
  defp host(_), do: nil

  # Lower case, without an IPv6 literal's brackets or a fully qualified
  # name's final dot.
  defp normalize(host) do
    host
    |> String.downcase()
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
    |> String.trim_trailing(".")
  end

  defp valid?("*." <> domain), do: domain != "" and valid?(domain)

  defp valid?(entry) do
    match?({:ok, _}, :inet.parse_address(String.to_charlist(entry))) or
      Regex.match?(~r/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\z/, entry)
  end
end
