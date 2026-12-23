defmodule AtMcp.HTTPPool do
  @moduledoc """
  The Req adapter every at_mcp request goes through (`AtMcp.UserAgent.install/0`
  makes it Req's default): Req's own Finch adapter, on connection pools that
  never hand out a connection idle longer than `max_idle_ms/0`.

  A pooled keep-alive connection that sits idle can be dropped on the way
  without either end being told: a NAT or proxy forgets it, or the machine
  is suspended and resumed. Reused, it takes the request and never answers,
  so the call waits out its whole timeout (#529: `describeServer` to the
  account's PDS failing at its deadline after a few minutes idle, while
  busier requests to the same host were fine). Finch closes a connection
  idle longer than `conn_max_idle_time` at checkout and opens a fresh one,
  but Req gives no way to set it beside `:connect_options`, and a call with
  its own `:connect_options` (a shorter connect timeout, the guard's pinned
  address) gets a pool of its own, whose one connection idles longest. So
  this adapter starts each pool itself, from the same options Req would,
  with the cap added: every pool, the default one included.

  A GET or HEAD whose reused connection turns out closed or reset at once is
  sent once more, on a fresh connection: nothing was answered, and the
  request is idempotent. Nothing is retried after a timeout (a caller's
  deadline stays its own), and no other method is retried. Nor is a request
  carrying a DPoP proof (`AtMcp.ProtoRuneHTTP`): a proof sent twice is
  refused as a replay. Nor one streaming its body into a collectable or a
  process, which would receive what it already got a second time; an
  `into:` function rebuilds its accumulator on each run.

  A request naming its own Finch pool by `finch: [name: ...]` keeps it, as
  configured; one giving Finch pool options under `:finch` gets the cap
  added to them.
  """

  @max_idle_ms 30_000
  @pool_option_keys [:connect_options, :inet6, :pool_max_idle_time]
  @dead_connection [:closed, :econnreset, :epipe, :enotconn]

  @doc """
  How long, in milliseconds, a pooled connection may sit idle and still be
  reused: 30 s, under the 60 s idle timeout common to load balancers and
  NATs. `:http_conn_max_idle_ms` sets it for a test.
  """
  def max_idle_ms, do: Application.get_env(:at_mcp, :http_conn_max_idle_ms, @max_idle_ms)

  @doc "Runs `request` (a `Req.Request`) as `Req.Finch.run/1` does, on a capped pool."
  def run(%Req.Request{} = request) do
    # A tool call's name, for Delvetown's own services alone (`AtMcp.ToolHeader`).
    request = AtMcp.ToolHeader.put(request)

    case run_once(request) do
      {sent, %Req.TransportError{reason: reason}} = failed when reason in @dead_connection ->
        # Sent again from the request as given, so a pool stopped meanwhile
        # (`AtMcp.Spaces.Guard`'s cap) is started again.
        if resendable?(sent),
          do: run_once(Req.Request.put_private(request, :at_mcp_resent, true)),
          else: failed

      result ->
        result
    end
    |> noticed()
  end

  # Where every answer arrives, so where a server's notice is read
  # (`AtMcp.ServerNotice`) and handed to the call that asked
  # (`AtMcp.ServerNotices`).
  defp noticed({request, %Req.Response{headers: headers}} = result) do
    # A request pinned to an address it checked (`AtMcp.Spaces.Guard`)
    # names its origin in its Host header.
    url =
      case Req.Request.get_header(request, "host") do
        [host | _] -> %{request.url | host: URI.parse("//" <> host).host || request.url.host}
        [] -> request.url
      end

    url
    |> URI.to_string()
    |> AtMcp.ServerNotice.from_headers(headers)
    |> AtMcp.ServerNotices.heard()

    result
  end

  defp noticed(result), do: result

  defp run_once(request) do
    request =
      case request.options[:finch] do
        nil -> on_capped_pool(request)
        finch -> capped_finch(request, finch)
      end

    try do
      Req.Finch.run(request)
    rescue
      # The pool was stopped between its lookup and the request (Finch's
      # registry is gone): said as a closed connection, so a GET is sent
      # again on the pool started anew. Anything else is raised as it was.
      error in ArgumentError ->
        if pool_gone?(request),
          do: {request, %Req.TransportError{reason: :closed}},
          else: reraise(error, __STACKTRACE__)
    catch
      # Stopped while Finch was starting its pool for this host: the
      # same, as an exit from the pool's supervisor.
      :exit, reason ->
        if pool_gone?(request),
          do: {request, %Req.TransportError{reason: :closed}},
          else: exit(reason)
    end
  end

  defp pool_gone?(request) do
    case request.options[:finch] do
      [name: name] -> is_nil(Process.whereis(name))
      _ -> false
    end
  end

  defp resendable?(request) do
    request.method in [:get, :head] and not Map.has_key?(request.private, :at_mcp_resent) and
      Req.Request.get_header(request, "dpop") == [] and
      (is_nil(request.into) or is_function(request.into, 2))
  end

  # Finch pool options under `:finch` (no `:name`) start a pool Req names
  # from them: the cap goes with them.
  defp capped_finch(request, finch) when is_list(finch) do
    if Keyword.has_key?(finch, :name),
      do: request,
      else:
        put_in(
          request.options[:finch],
          Keyword.put_new(finch, :conn_max_idle_time, max_idle_ms())
        )
  end

  defp capped_finch(request, _name), do: request

  @doc """
  The Finch pool options a request with Req `options` runs on: Req's own
  for them, plus the idle cap. `pool_name/1` of these names the pool.
  """
  def pool_options(options) do
    options
    |> Map.new()
    |> inet6_for_literal()
    |> Req.Finch.pool_options()
    |> Keyword.put(:conn_max_idle_time, max_idle_ms())
  end

  @doc "The name of the pool for Req `options` (`AtMcp.Spaces.Guard` stops idle ones)."
  def pool_name(options), do: options |> pool_options() |> Req.Finch.pool_name()

  defp on_capped_pool(request) do
    options = Map.put_new(request.options, :url_host, request.url.host)
    pool_options = pool_options(options)
    name = Req.Finch.pool_name(pool_options)

    # Started once; after that only looked up, as Req's static pool was,
    # not a call to the one supervisor per request. Looked up by the last of
    # its processes to be registered: Finch registers its top supervisor
    # before it starts the rest, and a request in between would call a
    # process that isn't there yet (#627). Until then, start_child waits: it
    # answers `already_started` only once the pool has started whole.
    if is_nil(Process.whereis(Finch.Pool.Manager.supervisor_name(name))) do
      case DynamicSupervisor.start_child(
             Req.FinchSupervisor,
             {Finch, name: name, pools: %{default: pool_options}}
           ) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end
    end

    # The pool now carries what these options said, so Req is given the
    # pool by name and not the options (it takes one or the other).
    %{
      request
      | options: request.options |> Map.drop(@pool_option_keys) |> Map.put(:finch, name: name)
    }
  end

  # Req connects to an IPv6 literal host over IPv6 by itself, whatever
  # `:inet6` said (`Req.Finch`'s build: `!options[:inet6]`, so false too);
  # the pool has to say so as well, as it is started here.
  defp inet6_for_literal(%{url_host: host} = options) when is_binary(host) do
    options = Map.delete(options, :url_host)

    if !options[:inet6] and String.contains?(host, ":"),
      do: Map.put(options, :inet6, true),
      else: options
  end

  defp inet6_for_literal(options), do: Map.delete(options, :url_host)
end
