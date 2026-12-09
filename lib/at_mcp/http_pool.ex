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
  deadline stays its own), and no other method is retried.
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
    # A caller that names its own Finch (or its options) keeps it.
    request = if request.options[:finch], do: request, else: on_capped_pool(request)

    case Req.Finch.run(request) do
      {request, %Req.TransportError{reason: reason}} = failed
      when reason in @dead_connection and request.method in [:get, :head] ->
        if request.private[:at_mcp_resent], do: failed, else: resend(request)

      result ->
        result
    end
  end

  defp resend(request) do
    request
    |> Req.Request.put_private(:at_mcp_resent, true)
    |> Req.Finch.run()
  end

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

    case DynamicSupervisor.start_child(
           Req.FinchSupervisor,
           {Finch, name: name, pools: %{default: pool_options}}
         ) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    # The pool now carries what these options said, so Req is given the
    # pool by name and not the options (it takes one or the other).
    %{
      request
      | options: request.options |> Map.drop(@pool_option_keys) |> Map.put(:finch, name: name)
    }
  end

  # Req connects to an IPv6 literal host over IPv6 by itself; the pool has
  # to say so too, as it is started here.
  defp inet6_for_literal(%{url_host: host} = options) when is_binary(host) do
    options = Map.delete(options, :url_host)
    if String.contains?(host, ":"), do: Map.put_new(options, :inet6, true), else: options
  end

  defp inet6_for_literal(options), do: Map.delete(options, :url_host)
end
