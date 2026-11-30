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

  Ports are not part of a pattern. Hosts and patterns are compared after the
  same normalization: lower case, no final dot, no brackets, and an IP
  address in its canonical form. Write an internationalized name in its
  ASCII `xn--` form: at_mcp refuses a URL whose host isn't ASCII, and the
  Spaces helper reads such a host as its `xn--` form, as URLs do. Only
  dotted-quad IPv4 is read as an address here; the helper's URL parser also
  reads short and hex forms (`127.1`) as one, which at_mcp refuses. An
  IPv4-mapped IPv6 address is written `::ffff:1.2.3.4` here and
  `::ffff:102:304` by the helper: list it in both forms if it's needed.

  A request that carries a credential (Authorization, DPoP, cookies) or a
  body doesn't follow a redirect to another origin while the list is set:
  its caller gets the 3xx response back. In a sign-in, that reads as the
  server answering with a redirect.

  Where the checks are:

    * every Req request, through `AtMcp.Outbound.Adapter`, which `install/0`
      makes Req's default adapter at boot. Each redirect is a new request,
      so it is checked too. That is every HTTP call at_mcp makes: PDS and
      AppView calls (through proto_rune's Req adapter), DID documents, link
      cards, images, wake and delivery posts;
    * the Jetstream WebSocket (`AtMcp.Stream.Jetstream.HTTP1`);
    * the shared connection `at_mcp-connect` opens to the service
      (`AtMcp.MCP.SharedStdio`), whose MCP client makes its own requests;
    * `at_mcp-accounts`, which installs the guard itself, as it doesn't start
      AtMcp's application;
    * the Spaces helper's `fetch`, OAuth included: `AtMcp.Spaces.Helper`
      passes the list on at `init`, and the helper checks it before every
      request and every redirect it follows.

  A refused request fails with `AtMcp.Outbound.Refused`, which names the
  host and this setting.

  Not covered:

    * a handle's DNS TXT record (`_atproto.<handle>`) is a lookup, not a
      connection, and is not checked here;
    * a wake command (`AT_MCP_WAKE_COMMAND`) is a program of the operator's,
      which at_mcp starts but whose connections it doesn't see;
    * unset, at_mcp installs no guard at all.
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

    # Headers that carry a credential, and so never go to another origin.
    @credentials ~w(authorization dpop cookie proxy-authorization)

    @doc false
    def run(%Req.Request{url: url} = request) do
      case AtMcp.Outbound.check(url) do
        :ok -> request |> Req.Finch.run() |> keep_to_origin()
        {:error, refused} -> {request, refused}
      end
    end

    # A redirect to another origin is followed only for a request that
    # carries no credential and no body: Req drops Authorization on such a
    # hop, but not DPoP, cookies or a 307/308's body. One that does gets the
    # redirect itself back (Req's redirect step is turned off for it), as the
    # Spaces helper does.
    defp keep_to_origin({request, %Req.Response{status: status} = response})
         when status in [301, 302, 303, 307, 308] do
      with [location | _] <- Req.Response.get_header(response, "location"),
           true <- credentialed?(request),
           true <- cross_origin?(request.url, location) do
        # Req reads its legacy :follow_redirects before :redirect, so both go.
        options = request.options |> Map.delete(:follow_redirects) |> Map.put(:redirect, false)
        {%{request | options: options}, response}
      else
        _ -> {request, response}
      end
    end

    defp keep_to_origin(result), do: result

    defp credentialed?(request) do
      Enum.any?(@credentials, &(Req.Request.get_header(request, &1) != [])) or
        request.method not in [:get, :head] or request.body not in [nil, ""]
    end

    @doc """
    Whether a redirect from `url` to `location` (as a `location` header gives
    it: absolute, protocol-relative or a path) leaves `url`'s origin. Ports
    are compared as Req uses them: none means the scheme's default.
    """
    def cross_origin?(url, location) do
      from = URI.parse(url)
      to = URI.merge(from, location)
      origin(from) != origin(to)
    end

    defp origin(%URI{scheme: scheme, host: host, port: port}),
      do: {scheme, String.downcase(host || ""), port || URI.default_port(scheme || "")}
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

  @doc """
  Whether `host` matches one of `patterns`. A host that isn't ASCII (an
  internationalized name not in its `xn--` form) matches nothing: patterns
  are ASCII, and at_mcp has no IDNA mapping to compare it by.
  """
  def allowed?(host, patterns) when is_binary(host) do
    host = normalize(host)

    host != "" and host =~ ~r/\A[\x21-\x7e]+\z/ and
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
  # name's final dot, and an IP address in its one canonical form
  # (`0:0:0:0:0:0:0:1` is `::1`). Only strict dotted-quad IPv4 counts as an
  # address: `127.1` or `0x7f.0.0.1` stays a name, matches no address pattern,
  # and is refused.
  defp normalize(host) do
    host =
      host
      |> String.downcase()
      |> String.trim_leading("[")
      |> String.trim_trailing("]")
      |> String.trim_trailing(".")

    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, address} -> address |> :inet.ntoa() |> to_string()
      {:error, _} -> host
    end
  end

  defp valid?("*." <> domain), do: domain != "" and valid?(domain)

  defp valid?(entry) do
    match?({:ok, _}, :inet.parse_address(String.to_charlist(entry))) or
      Regex.match?(~r/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\z/, entry)
  end
end
