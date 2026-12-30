defmodule AtMcp.Spaces.Guard do
  @moduledoc """
  Every request to an address someone else names: a group's host, from the
  group's DID document, and a `did:web` document, from the DID itself. Any
  group can name any address there, so at_mcp checks each one before it
  connects, the way the shared group-resolution contract says
  (delvetown-web#596, `group-resolution.md` §6):

  - **https only**, on its own port or any other, and no user info in it;
  - **public addresses only**: the name is resolved here, every address it
    resolves to must be public (no private, loopback, link-local, shared,
    documentation, multicast or reserved range, IPv4 or IPv6, and none
    mapped or translated from one), and the connection goes to the address
    that was checked, so a second answer from DNS can't swap in another
    (the name stays the TLS name and the `Host` header);
  - **no redirects followed**: a redirect is an answer, refused as one;
  - **limits**: #{div(5_000, 1000)} s to connect, #{div(10_000, 1000)} s for the whole
    answer, and a cap on its size (`cap/1`): 256 KiB for a DID document or
    `describeServer`, more for a listing. An answer past its cap is
    refused, never read in part.

  `AT_MCP_SPACES_ALLOW_HTTP` (a local test network or a staging lane) also
  allows http and private addresses, so a lane's own hosts answer; the rest
  holds there too.

  Where DNS answers every name with a fake address in 198.18.0.0/15 (a
  proxy many agent sandboxes and some VPNs use), that range is the proxy's
  own door to the public host, and is connected to. "Where" is read from
  the PLC directory's name, which the operator chose and no document can,
  itself answering there (`fake_dns?/1`); a literal address in the range is
  refused as before, and so is every other private address. As the Spaces
  helper does (spaces_helper/src/guard.ts).

  An address the operator configured (`AT_MCP_GROUP_HOST`, the PLC
  directory) isn't anyone else's to name, so it is `trusted: true`: the
  address checks are skipped, and the limits and the no-redirect rule hold.

  The request log (`AtMcp.RequestLog`) names each request's origin, never
  the address it connected to, and never a token.
  """

  alias AtMcp.Effects.Failure
  require Logger

  @connect_timeout 5_000
  @total_timeout 10_000

  @doc """
  The size cap for an answer of `kind`, in bytes: `:document` (a DID
  document, `describeServer`) or `:listing` (a page of records or groups).
  """
  def cap(:document), do: 256 * 1024
  def cap(:listing), do: 4 * 1024 * 1024

  @doc """
  `Req.request/1` with the guard: `options` as Req takes them (`:method`,
  `:url`, `:headers`, `:params`, `:json`), and `opts`: `:cap` (bytes,
  default `cap(:document)`) and `:trusted`. Answers as Req does,
  `{:ok, %Req.Response{}}` with the body decoded from JSON where it is
  JSON, or `{:error, reason}`; a refused address is
  `{:error, %AtMcp.Effects.Failure{detail: :host_refused}}`.
  """
  def request(options, opts \\ []) do
    url = Keyword.fetch!(options, :url)
    cap = Keyword.get(opts, :cap, cap(:document))

    with {:ok, uri} <- address(url, Keyword.get(opts, :trusted, false)),
         {:ok, connect} <- connect_to(uri, Keyword.get(opts, :trusted, false)) do
      task = Task.async(fn -> send_request(options, uri, connect, cap) end)

      case Task.yield(task, @total_timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _ -> {:error, %Req.TransportError{reason: :timeout}}
      end
    end
  end

  @doc """
  Whether `url` may be fetched as an address someone else named: `:ok`, or
  the refusal. Its name isn't looked up here; `request/2` does that too.
  """
  def check_url(url) do
    with {:ok, _uri} <- address(url, false), do: :ok
  end

  defp send_request(options, uri, connect, cap) do
    port = uri.port
    pinned = %{uri | host: connect.address}

    headers =
      Keyword.get(options, :headers, []) ++
        if(connect.address == uri.host,
          do: [],
          else: [{"host", host_header(uri.host, port, uri.scheme)}]
        )

    # Over the installation's own connect options (its CA bundle,
    # `AT_MCP_CA_FILE`), never in place of them.
    connect_options =
      (Req.default_options()[:connect_options] || [])
      |> Keyword.merge(timeout: @connect_timeout)
      |> Keyword.merge(if(connect.address == uri.host, do: [], else: [hostname: uri.host]))

    # A pinned IPv6 address is connected to as one.
    inet6? = Map.get(connect, :inet6, false)

    req_options =
      options
      |> Keyword.drop([:url, :headers])
      |> Keyword.merge(
        url: URI.to_string(pinned),
        headers: headers,
        redirect: false,
        retry: false,
        compressed: false,
        decode_body: false,
        receive_timeout: @total_timeout,
        inet6: inet6?,
        connect_options: connect_options,
        into: fn {:data, data}, {req, resp} ->
          size = IO.iodata_length(resp.body) + byte_size(data)

          if size > cap,
            do: {:halt, {req, Req.Response.put_private(resp, :too_large, true)}},
            else: {:cont, {req, %{resp | body: [resp.body, data]}}}
        end
      )

    # Marked used before the request, so the pool in use is the most
    # recent and the cap stops another (`pool_used/2`).
    if connect.address != uri.host, do: pool_used(connect_options, inet6?)
    result = Req.request(req_options)

    case result do
      {:ok, %Req.Response{} = resp} ->
        if Req.Response.get_private(resp, :too_large),
          do: {:error, too_large(uri, cap)},
          else: {:ok, decode(%{resp | body: collected(resp.body)})}

      error ->
        error
    end
  end

  # Each name connected to by a pinned address has a connection pool of
  # its own (the TLS name is part of the pool's options), which Req keeps
  # until it is stopped. At most 32 are kept, the least recently used
  # stopped first, so names any DID document can make up don't each keep
  # one for good. A pool is marked used before its request, and a request
  # here is cut off at 10 s (`@total_timeout`), so one
  # unused for twice that has no request in flight: only such a pool is
  # stopped (Finch doesn't make stopping a pool in use safe). Past the cap
  # with none that old, the stop waits for a later request: the cap is
  # soft, over by at most the names first used in the last 20 s.
  @pools 32

  defp pool_min_idle,
    do:
      System.convert_time_unit(
        Application.get_env(:at_mcp, :guard_pool_min_idle_ms, 2 * @total_timeout),
        :millisecond,
        :native
      )

  @doc false
  # Public for a test.
  def pool_used(connect_options, inet6?) do
    name = AtMcp.HTTPPool.pool_name(%{connect_options: connect_options, inet6: inet6?})
    table = AtMcp.Spaces.GroupHosts
    :ets.insert(table, {{:pool, name}, System.monotonic_time(), :pool})
    stop_stale_pools(table)
  rescue
    _ -> :ok
  end

  # The least recently used pools past the cap, while they are old enough
  # to have no request in flight.
  defp stop_stale_pools(table) do
    pools = :ets.match(table, {{:pool, :"$1"}, :"$2", :pool})
    [stale, at] = Enum.min_by(pools, fn [_name, at] -> at end)

    if length(pools) > @pools and System.monotonic_time() - at >= pool_min_idle() do
      # Deleted only as it was read, in one step: of two callers picking the
      # same pool, only one stops it, and none stops a pool marked used
      # again since it was read.
      taken = :ets.select_delete(table, [{{{:pool, stale}, at, :pool}, [], [true]}]) == 1

      # Finch registers the pool's supervisor (the child under
      # Req.FinchSupervisor) as `<name>.Supervisor`; `<name>` itself is
      # its Registry, which terminate_child doesn't know.
      with true <- taken,
           pid when is_pid(pid) <- Process.whereis(Module.concat(stale, "Supervisor")),
           {:error, reason} <- DynamicSupervisor.terminate_child(Req.FinchSupervisor, pid) do
        Logger.warning("the connection pool #{inspect(stale)} wasn't stopped: #{inspect(reason)}")
      end

      stop_stale_pools(table)
    else
      :ok
    end
  end

  @doc false
  # The pools kept for pinned names, for a test.
  def pools, do: length(:ets.match(AtMcp.Spaces.GroupHosts, {{:pool, :"$1"}, :_, :pool}))

  # What `into` collected; a body an adapter already decoded (a test's
  # stand-in) is taken as it is.
  defp collected(body) when is_binary(body) or is_list(body), do: IO.iodata_to_binary(body)
  defp collected(body), do: body

  defp decode(%Req.Response{body: body} = resp) when not is_binary(body), do: resp
  defp decode(%Req.Response{body: ""} = resp), do: resp

  defp decode(%Req.Response{body: body} = resp) do
    case Jason.decode(body) do
      {:ok, decoded} -> %{resp | body: decoded}
      _ -> resp
    end
  end

  defp too_large(uri, cap),
    do:
      Failure.new(:refused,
        detail: :answer_too_large,
        message: "#{uri.host}'s answer was larger than at_mcp reads (#{div(cap, 1024)} KiB)"
      )

  defp host_header(host, port, scheme) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    if (scheme == "https" and port == 443) or (scheme == "http" and port == 80),
      do: host,
      else: "#{host}:#{port}"
  end

  defp allow_private?, do: Application.get_env(:at_mcp, :spaces_allow_http) == true

  # The address as written: https (or http on a test network or lane),
  # a host, and no user info.
  defp address(url, trusted?) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      not is_binary(uri.host) or uri.host == "" ->
        refused(url, "it names no host")

      is_binary(uri.userinfo) ->
        refused(url, "it carries user info")

      uri.scheme == "https" ->
        {:ok, uri}

      uri.scheme == "http" and (trusted? or allow_private?()) ->
        {:ok, uri}

      true ->
        refused(url, "it isn't https")
    end
  end

  defp address(_url, _trusted?), do: refused("(none)", "it isn't an address")

  # Where to connect: for a trusted address, its own name; otherwise the
  # first of its addresses (IPv4 first), once every one of them is public
  # (any address at all on a lane with the override), pinned so the
  # connection goes where the check looked.
  defp connect_to(uri, true), do: {:ok, %{address: uri.host}}

  defp connect_to(uri, false) do
    case resolve(uri.host) do
      {:ok, [_ | _] = ips} ->
        if allow_private?() or Enum.all?(ips, &public?/1) or
             (named?(uri) and not local_name?(uri.host) and Enum.all?(ips, &fake?/1) and
                fake_dns?()) do
          ip = ips |> Enum.sort_by(&tuple_size/1) |> hd()
          {:ok, %{address: ip |> :inet.ntoa() |> to_string(), inet6: tuple_size(ip) == 8}}
        else
          refused(URI.to_string(uri), "#{uri.host} resolves to an address that isn't public")
        end

      {:ok, []} ->
        {:error,
         Failure.new(:refused,
           detail: :no_such_host,
           message: "#{uri.host} doesn't exist: DNS has no such name"
         )}

      {:error, :nxdomain} ->
        {:error,
         Failure.new(:refused,
           detail: :no_such_host,
           message: "#{uri.host} doesn't exist: DNS has no such name"
         )}

      {:error, _} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :dns_unavailable,
           message: "#{uri.host}'s address couldn't be looked up just now"
         )}
    end
  end

  # Whether an address is in the range a proxy's fake DNS answers from.
  defp fake?({198, b, _, _}) when b in 18..19, do: true
  defp fake?(_ip), do: false

  # A name used inside a network, not on the internet. Behind a proxy that
  # answers every name, the address no longer tells the two apart, so such a
  # name is refused: the proxy might reach it.
  @local_suffixes ~w(local localhost localdomain internal intranet private corp lan home home.arpa)

  defp local_name?(host) do
    host = host |> String.downcase() |> String.trim_trailing(".")

    not String.contains?(host, ".") or
      Enum.any?(@local_suffixes, &String.ends_with?(host, "." <> &1))
  end

  # Only a name over https, never a literal address. The certificate then
  # shows the host is the one named, not that it is a public one.
  defp named?(%URI{scheme: "https", host: host}),
    do: match?({:error, _}, :inet.parse_address(String.to_charlist(host)))

  defp named?(_uri), do: false

  @doc false
  # Whether this machine's DNS answers with fake addresses: the PLC
  # directory's name does. Asked only about a name that itself did.
  def fake_dns?(lookup \\ &resolve/1) do
    with %URI{host: host} = plc when is_binary(host) <- URI.parse(AtMcp.Network.plc_url()),
         true <- named?(%{plc | scheme: "https"}),
         {:ok, [_ | _] = ips} <- lookup.(host) do
      Enum.all?(ips, &fake?/1)
    else
      _ -> false
    end
  end

  @doc false
  # Where `url` would be connected to, after the address checks: for tests.
  def connect_address(url) do
    with {:ok, uri} <- address(url, false), do: connect_to(uri, false)
  end

  defp resolve(host) do
    charhost = String.to_charlist(host)

    found =
      case :inet.parse_address(charhost) do
        {:ok, ip} ->
          {:ok, [ip]}

        _ ->
          lookups(:inet.getaddrs(charhost, :inet), :inet.getaddrs(charhost, :inet6))
      end

    # An IPv4 address written as IPv6 is that IPv4 address: checked as one,
    # and connected to as one.
    with {:ok, ips} <- found, do: {:ok, ips |> Enum.map(&unmap/1) |> Enum.uniq()}
  end

  @doc false
  # One answer from a name's A and AAAA lookups. The name doesn't exist only
  # when both say so: an AAAA lookup that timed out after the A lookup said
  # no such name may be an IPv6-only host's, so it is unknown (#533's
  # review: a did:web principal there would otherwise read as gone).
  def lookups({:ok, a}, {:ok, b}), do: {:ok, a ++ b}
  def lookups({:ok, a}, _), do: {:ok, a}
  def lookups(_, {:ok, b}), do: {:ok, b}
  def lookups({:error, :nxdomain}, {:error, :nxdomain}), do: {:error, :nxdomain}
  def lookups({:error, :nxdomain}, {:error, reason}), do: {:error, reason}
  def lookups({:error, reason}, _), do: {:error, reason}

  @doc """
  An IPv4 address carried in IPv6 as itself: IPv4-mapped
  (`::ffff:a.b.c.d`, as some resolvers answer AAAA for a name with only an
  A record) and the deprecated IPv4-compatible form (`::a.b.c.d`) become
  `a.b.c.d`, so the IPv4 rules decide them. Every other IPv6 address is
  left as it is, NAT64's `64:ff9b::/96` and SIIT's `::ffff:0:a.b.c.d`
  among them: those reach IPv4 through a translator whose network at_mcp
  can't see, so they are refused (`public?/1`).
  """
  def unmap({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: v4(hi, lo)
  def unmap({0, 0, 0, 0, 0, 0, hi, lo}) when hi > 0 or lo > 1, do: v4(hi, lo)
  def unmap(ip), do: ip

  defp v4(hi, lo), do: {div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)}

  @doc """
  Whether `ip` (an `:inet` address tuple) is a public unicast address:
  none of the special-purpose ranges of RFC 6890 and its successors. An
  IPv4 address written as IPv6 is judged as the IPv4 address (`unmap/1`).
  """
  def public?({0, 0, 0, 0, 0, _, _, _} = ip)
      when ip != {0, 0, 0, 0, 0, 0, 0, 0} and ip != {0, 0, 0, 0, 0, 0, 0, 1} do
    case unmap(ip) do
      {_, _, _, _} = v4 -> public?(v4)
      _ -> false
    end
  end

  def public?({a, b, c, _d}) do
    not (a == 0 or a == 10 or a == 127 or a >= 224 or
           (a == 100 and b in 64..127) or
           (a == 169 and b == 254) or
           (a == 172 and b in 16..31) or
           (a == 192 and b == 0 and c in [0, 2]) or
           (a == 192 and b == 88 and c == 99) or
           (a == 192 and b == 168) or
           (a == 198 and b in 18..19) or
           (a == 198 and b == 51 and c == 100) or
           (a == 203 and b == 0 and c == 113))
  end

  # IPv6: only global unicast (2000::/3) is public, less the parts of it
  # set aside for documentation (2001:db8::/32, 3fff::/20), 6to4
  # (2002::/16) and the IETF protocol assignments (2001::/23, Teredo among
  # them). Everything else (the rest of ::/8, SIIT's ::ffff:0:a.b.c.d,
  # NAT64's 64:ff9b::/96, unique local, link-local, multicast) is not.
  def public?({a, b, _, _, _, _, _, _}) do
    a in 0x2000..0x3FFF and
      not ((a == 0x2001 and b == 0x0DB8) or
             (a == 0x2001 and b < 0x0200) or
             a == 0x2002 or
             (a == 0x3FFF and b < 0x1000))
  end

  def public?(_), do: false

  defp refused(url, why),
    do:
      {:error,
       Failure.new(:refused,
         detail: :host_refused,
         message:
           "at_mcp doesn't fetch #{origin(url)}: #{why}. Group hosts and DID documents are fetched over https from public addresses only."
       )}

  @doc "An address as the request log and messages name it: scheme, host and port."
  def origin(url) do
    case URI.parse(to_string(url)) do
      %URI{scheme: s, host: h, port: p} when is_binary(s) and is_binary(h) ->
        if (s == "https" and p == 443) or (s == "http" and p == 80),
          do: "#{s}://#{h}",
          else: "#{s}://#{h}:#{p}"

      _ ->
        "an address that isn't one"
    end
  end
end
