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

  An address the operator configured (`AT_MCP_GROUP_HOST`, the PLC
  directory) isn't anyone else's to name, so it is `trusted: true`: the
  address checks are skipped, and the limits and the no-redirect rule hold.

  The request log (`AtMcp.RequestLog`) names each request's origin, never
  the address it connected to, and never a token.
  """

  alias AtMcp.Effects.Failure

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
  `{:error, %AtMcp.Effects.Failure{detail: :address_refused}}`.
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
        connect_options:
          [timeout: @connect_timeout] ++
            if(connect.address == uri.host, do: [], else: [hostname: uri.host]),
        into: fn {:data, data}, {req, resp} ->
          size = IO.iodata_length(resp.body) + byte_size(data)

          if size > cap,
            do: {:halt, {req, Req.Response.put_private(resp, :too_large, true)}},
            else: {:cont, {req, %{resp | body: [resp.body, data]}}}
        end
      )

    case Req.request(req_options) do
      {:ok, %Req.Response{} = resp} ->
        if Req.Response.get_private(resp, :too_large),
          do: {:error, too_large(uri, cap)},
          else: {:ok, decode(%{resp | body: IO.iodata_to_binary(resp.body)})}

      error ->
        error
    end
  end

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
  # first of its addresses, once every one of them is public.
  defp connect_to(uri, true), do: {:ok, %{address: uri.host}}

  defp connect_to(uri, false) do
    case resolve(uri.host) do
      {:ok, ips} ->
        cond do
          allow_private?() ->
            {:ok, %{address: uri.host}}

          Enum.all?(ips, &public?/1) ->
            {:ok,
             %{address: ips |> Enum.sort_by(&tuple_size/1) |> hd() |> :inet.ntoa() |> to_string()}}

          true ->
            refused(URI.to_string(uri), "#{uri.host} resolves to an address that isn't public")
        end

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

  defp resolve(host) do
    charhost = String.to_charlist(host)

    case :inet.parse_address(charhost) do
      {:ok, ip} ->
        {:ok, [ip]}

      _ ->
        v4 = :inet.getaddrs(charhost, :inet)
        v6 = :inet.getaddrs(charhost, :inet6)

        case {v4, v6} do
          {{:ok, a}, {:ok, b}} -> {:ok, a ++ b}
          {{:ok, a}, _} -> {:ok, a}
          {_, {:ok, b}} -> {:ok, b}
          {{:error, :nxdomain}, {:error, :nxdomain}} -> {:error, :nxdomain}
          {{:error, reason}, _} -> {:error, reason}
        end
    end
  end

  @doc """
  Whether `ip` (an `:inet` address tuple) is a public unicast address:
  none of the special-purpose ranges of RFC 6890 and its successors.
  """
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

  # IPv4-mapped (::ffff:a.b.c.d) and IPv4-compatible: the IPv4 address's.
  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: public?(v4(hi, lo))
  def public?({0, 0, 0, 0, 0, 0, _hi, _lo}), do: false
  # NAT64 (64:ff9b::/96, 64:ff9b:1::/48): translated into IPv4 by a gateway.
  def public?({0x64, 0xFF9B, _, _, _, _, _, _}), do: false

  def public?({a, b, _, _, _, _, _, _} = _ip) do
    not (a in 0xFC00..0xFDFF or a in 0xFE80..0xFEBF or a in 0xFEC0..0xFFFF or
           a == 0x0100 or
           (a == 0x2001 and b == 0x0DB8) or
           (a == 0x2001 and b < 0x0200) or
           a == 0x2002 or
           a == 0x3FFF)
  end

  def public?(_), do: false

  defp v4(hi, lo), do: {div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)}

  defp refused(url, why),
    do:
      {:error,
       Failure.new(:refused,
         detail: :address_refused,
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
