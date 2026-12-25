defmodule AtMcp.MCP.SharedStdio do
  @moduledoc """
  Stdio tool connection to one identity of a running local AtMcp service
  (`at_mcp-connect`).

  The identity is named by the grant in `AT_MCP_GRANT`, which is what the shared
  endpoint resolves. The `--did` argument is still checked against the identity
  the service actually serves, so a stale descriptor is refused rather than used;
  it selects nothing.

  It relays the tools and the account's notifications resource: listing,
  reading and subscribing to it go to the service, and the service's
  `notifications/resources/updated` for it comes back to this client.
  """
  use ExMCP.Server.Handler

  @request_options [
    format: :map,
    retry_policy: false,
    http_stream_retry: :safe_only,
    retry_safe: false,
    max_mrtr_rounds: 0
  ]

  @doc "Serve standard streams until EOF, without starting or stopping the account owner."
  def run(url, expected_did, grant) do
    Logger.configure(level: :none)
    Process.flag(:trap_exit, true)

    with {:ok, _} <- Application.ensure_all_started(:ex_mcp),
         {:ok, client} <- connect(url, expected_did, grant) do
      try do
        case ExMCP.Server.Transport.start_server(
               __MODULE__,
               AtMcp.MCP.Server.server_info(),
               [],
               transport: :stdio,
               client: client
             ) do
          {:ok, server} ->
            relay_updates(client, server, expected_did)

            receive do
              {:EXIT, ^server, :normal} ->
                :ok

              {:EXIT, ^server, _} ->
                fail()

              {:EXIT, ^client, _} ->
                GenServer.stop(server, :normal)
                fail()
            end

          _ ->
            fail()
        end
      after
        if Process.alive?(client), do: ExMCP.Client.stop(client)
      end
    else
      _ -> fail()
    end
  end

  # The service tells this connection when the account's notifications
  # change; pass that on to the stdio client, for as long as it runs. A
  # stream that ends (the service restarted) is opened again: ExMCP does so
  # itself while the service can't be reached, and `follow/3` when it gave
  # up, waiting longer each time. What arrived in between isn't known, so
  # the client is told once that its notifications changed, and reads them.
  # A grant the service refuses ends it, said on standard error. A service
  # that offers no such subscription leaves the tools as they were.
  #
  # `opts`: `:first_ms` and `:max_ms`, the waits between tries; `:stuck_ms`,
  # how long ExMCP's own reopening may take; `:say`, for the tests.
  @doc false
  def relay_updates(client, server, did, opts \\ []) do
    relay = %{
      client: client,
      server: server,
      uri: AtMcp.Wake.uri(did),
      first_ms: Keyword.get(opts, :first_ms, 1_000),
      max_ms: Keyword.get(opts, :max_ms, 30_000),
      stuck_ms: Keyword.get(opts, :stuck_ms, 60_000),
      say: Keyword.get(opts, :say, &IO.puts(:stderr, &1))
    }

    spawn_link(fn -> follow(relay, relay.first_ms, false) end)
  end

  # `missed?`: whether something may have arrived with nobody listening.
  defp follow(relay, wait_ms, missed?) do
    {reason, wait_ms} =
      case ExMCP.Client.listen(relay.client, %{"resourceSubscriptions" => [relay.uri]}) do
        {:ok, %{pid: pid}} ->
          if missed?, do: updated(relay)
          ref = Process.monitor(pid)
          since = System.monotonic_time(:millisecond)
          reason = relay(relay, pid, ref, :infinity)
          Process.demonitor(ref, [:flush])
          stop_listening(pid)
          lasted = System.monotonic_time(:millisecond) - since
          {reason, if(lasted > relay.max_ms, do: relay.first_ms, else: wait_ms)}

        {:error, reason} ->
          {reason, wait_ms}
      end

    case next(reason) do
      :again ->
        Process.sleep(wait_ms)
        follow(relay, min(wait_ms * 2, relay.max_ms), true)

      :stop ->
        :ok

      {:refused, status} ->
        relay.say.(
          "AtMcp: the service refused this connection (HTTP #{status}), so its client is no longer told of new notifications. " <>
            "Its grant was revoked or has expired, or is for another account: at_mcp-accounts connection NAME issues a new one. Then restart the client."
        )
    end
  end

  # Passes updates on until the subscription is over; answers why. A
  # reopened subscription keeps its process and has a new reference.
  defp relay(relay, pid, ref, timeout) do
    receive do
      {:ex_mcp_subscription, %{pid: ^pid}, "notifications/resources/updated", _} ->
        updated(relay)
        relay(relay, pid, ref, timeout)

      {:ex_mcp_subscription_resync, ^pid, :started} ->
        relay(relay, pid, ref, relay.stuck_ms)

      {:ex_mcp_subscription_resync, %{pid: ^pid}, {:complete, _}} ->
        updated(relay)
        relay(relay, pid, ref, :infinity)

      {:ex_mcp_subscription_resync, ^pid, {:failed, reason}} ->
        reason

      {:ex_mcp_subscription_closed, %{pid: ^pid}, reason} ->
        reason

      {:ex_mcp_subscription_closed, ^pid, reason} ->
        reason

      {:DOWN, ^ref, :process, ^pid, reason} ->
        reason

      _other ->
        relay(relay, pid, ref, timeout)
    after
      timeout -> :stuck
    end
  end

  defp updated(relay), do: ExMCP.Server.notify_resource_update(relay.server, relay.uri)

  defp stop_listening(pid) do
    GenServer.stop(pid, :normal, 1_000)
  catch
    :exit, _ -> :ok
  end

  defp next({:error, reason}), do: next(reason)

  defp next({:stream_error, {:http_error, status}}) when status in [401, 403, 409],
    do: {:refused, status}

  defp next({:client_unavailable, _}), do: :stop
  defp next(:client_disconnected), do: :stop
  defp next(%{"code" => -32601}), do: :stop
  defp next(:subscriptions_require_mcp_2026_07_28), do: :stop
  defp next(:subscription_requires_streaming_transport), do: :stop
  defp next(_), do: :again

  defp fail do
    IO.puts(
      :stderr,
      "AtMcp shared connection unavailable. Check that the service is running, that AT_MCP_GRANT holds a current grant for this account, and that the account matches."
    )

    System.halt(1)
  end

  @doc false
  def connect(url, expected_did, grant) do
    with :ok <- validate_target(url, expected_did),
         :ok <- validate_grant(grant),
         {:ok, client} <-
           ExMCP.Client.start_link(
             transport: :http,
             url: url,
             headers: [
               {"authorization", "Bearer " <> grant},
               {"x-at-mcp-account-did", expected_did}
             ],
             reconnect: false,
             retry_policy: [max_attempts: 1],
             conformance_mode: false
           ) do
      case request(client, "tools/call", %{"name" => "identity_status", "arguments" => %{}}) do
        {:ok, result} ->
          if identity?(result, expected_did) do
            {:ok, client}
          else
            ExMCP.Client.stop(client)
            {:error, :account_identity_mismatch}
          end

        _ ->
          ExMCP.Client.stop(client)
          {:error, :account_unavailable}
      end
    else
      # A target or grant this process can see is wrong is a configuration
      # problem, and saying "service unavailable" for it sends an operator to
      # restart something that is running.
      {:error, :invalid_connection} -> {:error, :invalid_connection}
      _ -> {:error, :account_unavailable}
    end
  end

  @doc false
  def validate_target(url, did) when is_binary(url) and is_binary(did) do
    uri = URI.parse(url)

    if uri.scheme == "http" and uri.host in ["127.0.0.1", "localhost", "::1"] and
         is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) and
         uri.path == "/mcp" and is_integer(uri.port) and uri.port in 1..65535 and
         String.valid?(did) and Regex.match?(~r/\Adid:[a-z0-9]+:[^\s]+\z/, did),
       do: :ok,
       else: {:error, :invalid_connection}
  rescue
    _ -> {:error, :invalid_connection}
  end

  def validate_target(_, _), do: {:error, :invalid_connection}

  @doc false
  def validate_grant(grant) when is_binary(grant) do
    # Refused here rather than on the wire, so a missing AT_MCP_GRANT reads as a
    # configuration problem instead of as an unavailable service.
    if String.trim(grant) != "" and String.valid?(grant) and
         not Regex.match?(~r/[^\x21-\x7e]/, grant),
       do: :ok,
       else: {:error, :invalid_connection}
  end

  def validate_grant(_), do: {:error, :invalid_connection}

  defp identity?(%{"content" => content} = result, did) do
    result["isError"] != true and
      Enum.any?(content, fn
        %{"type" => "text", "text" => text} ->
          case Jason.decode(text) do
            {:ok, %{"did" => ^did}} -> true
            _ -> false
          end

        _ ->
          false
      end)
  end

  defp identity?(_, _), do: false

  @impl true
  def init(opts), do: {:ok, %{client: Keyword.fetch!(opts, :client)}}

  @capabilities %{tools: %{}, resources: %{subscribe: true}}

  # Modern server/discover reads these handler metadata callbacks, while
  # legacy initialize reads handle_initialize/2. Both expose the tools and
  # the notifications resource.
  @doc false
  def __server_capabilities__, do: @capabilities
  @doc false
  def __server_info__, do: AtMcp.MCP.Server.server_info()

  @impl true
  def handle_initialize(params, state) do
    {:ok,
     ExMCP.Protocol.Initialize.build_initialize_result(params, %{
       serverInfo: AtMcp.MCP.Server.server_info(),
       capabilities: @capabilities
     }), state}
  end

  @impl true
  def handle_list_resources(cursor, state) do
    params = if is_nil(cursor), do: %{}, else: %{"cursor" => cursor}

    case request(state.client, "resources/list", params) do
      {:ok, %{"resources" => resources} = result} -> {:ok, resources, result["nextCursor"], state}
      _ -> {:error, "AtMcp account service unavailable", state}
    end
  end

  @impl true
  def handle_read_resource(uri, state) do
    case request(state.client, "resources/read", %{"uri" => uri}) do
      {:ok, %{"contents" => [contents | _]}} -> {:ok, contents, state}
      _ -> {:error, "Resource not found: #{uri}", state}
    end
  end

  # The service sends this connection the account's updates from the start
  # (relay_updates/3); a subscription here only checks the resource is the
  # account's own.
  @impl true
  def handle_subscribe_resource(uri, state) do
    case request(state.client, "resources/list", %{}) do
      {:ok, %{"resources" => resources}} ->
        if Enum.any?(resources, &(&1["uri"] == uri)),
          do: {:ok, %{}, state},
          else: {:error, "Resource not found: #{uri}", state}

      _ ->
        {:error, "AtMcp account service unavailable", state}
    end
  end

  @impl true
  def handle_unsubscribe_resource(_uri, state), do: {:ok, %{}, state}

  @impl true
  def handle_list_tools(cursor, state) do
    params = if is_nil(cursor), do: %{}, else: %{"cursor" => cursor}

    case request(state.client, "tools/list", params) do
      {:ok, %{"tools" => tools} = result} -> {:ok, tools, result["nextCursor"], state}
      _ -> {:error, "AtMcp account service unavailable", state}
    end
  end

  @impl true
  def handle_call_tool(name, arguments, state) do
    case request(state.client, "tools/call", %{"name" => name, "arguments" => arguments}) do
      {:ok, result} ->
        {:ok, result, state}

      other ->
        {:ok, not_answered(refused(other)), state}
    end
  end

  @new_grant "On the machine at_mcp runs on, at_mcp-accounts connection NAME issues a new one. Then restart this MCP client with it."

  # Refused at the endpoint's door, before any tool ran (`AtMcp.MCP.HTTP`
  # checks the grant first): nothing was done, whatever the tool.
  defp not_answered({:refused, code, why}) do
    text = "Nothing was done: " <> why <> " Trying again won't help. " <> @new_grant

    %{
      isError: true,
      content: [%{type: "text", text: "error: " <> text}],
      structuredContent: %{code: code, message: text, retry: "no"}
    }
  end

  defp not_answered(:unknown) do
    {sentence, fields} = AtMcp.MCP.Tools.advice_for(:check_first)

    text =
      "AtMcp could not confirm the upstream tool outcome. The operation may have completed. " <>
        sentence

    %{
      isError: true,
      content: [%{type: "text", text: text}],
      structuredContent:
        Map.merge(fields, %{
          code: "upstream_outcome_unknown",
          outcome: "unknown",
          message: text
        })
    }
  end

  @refused_grant {:refused, "grant_refused",
                  "the service refused this connection's grant. It was revoked, has expired, or belongs to another accounts file than the one the service reads."}

  # Only what the endpoint is known to answer before a tool runs. Everything
  # else, a 5xx or a lost connection included, may have come after it.
  #
  # A 401 arrives without its body: ExMCP takes it for an invitation to sign
  # in with OAuth, which this endpoint doesn't have, and reports that failure.
  # It reports a 403 with a `WWW-Authenticate: Bearer` header the same way. The
  # endpoint sends none: one sent after a tool ran would make "Nothing was
  # done" wrong here.
  defp refused({:error, error}), do: refused(error)
  defp refused(%{reason: reason}), do: refused(reason)
  defp refused({:oauth_failed, _}), do: @refused_grant
  defp refused({:unauthorized, 401, _body, _header}), do: @refused_grant

  defp refused({:http_error, status, body}) when status in [409, 429] and is_binary(body) do
    case {status, Jason.decode(body)} do
      # Too many refused grants from this address: a good one is still served,
      # so this one was refused too.
      {429, {:ok, %{"error" => "too_many_failed_grants"}}} ->
        @refused_grant

      {409, {:ok, %{"error" => "account_identity_mismatch" = code}}} ->
        {:refused, code,
         "this connection's grant is for another account than the one it was set up for."}

      _ ->
        :unknown
    end
  end

  defp refused(_), do: :unknown

  # One loopback HTTP round trip on top of the endpoint's own limit.
  @relay_margin_ms 5_000

  defp request(client, method, params) do
    # call_tool/4 has an independent header-mismatch retry. Use the pinned
    # client's request API to retain MCP framing without that tool reissue.
    # safe_only also forbids modern stream reissue for every tools/call.
    # The service answers every call before its endpoint gives up on it; this
    # relay waits `@relay_margin_ms` longer than that, so the answer it relays
    # is the service's own.
    timeout = AtMcp.MCP.HTTP.handler_call_timeout() + @relay_margin_ms

    ExMCP.Client.make_request(
      client,
      method,
      params,
      Keyword.put(@request_options, :timeout, timeout),
      timeout
    )
  rescue
    _ -> {:error, :upstream_unavailable}
  catch
    :exit, _ -> {:error, :upstream_unavailable}
  end
end
