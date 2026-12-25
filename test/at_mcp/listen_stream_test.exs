defmodule AtMcp.MCP.ListenStreamTest do
  @moduledoc """
  A `subscriptions/listen` stream lasts: past the listener's idle time, and,
  through `at_mcp-connect`'s relay, past a restart of the service. The plug
  runs in listeners of the test's own, with the service's options and short
  times.
  """
  use ExUnit.Case, async: false

  alias AtMcp.MCP.SharedStdio
  alias AtMcp.Test.Grant

  @idle_ms 600

  setup do
    Process.flag(:trap_exit, true)
    id = "listen-#{System.unique_integer([:positive])}"
    did = "did:plc:" <> id
    start_account(id, did)
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    ref = String.to_atom("listen_stream_#{port}")
    serve(ref, port)

    on_exit(fn ->
      Plug.Cowboy.shutdown(ref)
      AtMcp.Identities.stop_identity(id)
    end)

    %{
      id: id,
      did: did,
      uri: AtMcp.Wake.uri(did),
      grant: Grant.token(id),
      url: "http://127.0.0.1:#{port}/mcp",
      port: port,
      ref: ref
    }
  end

  defp start_account(id, did) do
    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        expected_did: did,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: did, handle: id}
      )
  end

  defp serve(ref, port) do
    {:ok, _} =
      Plug.Cowboy.http(AtMcp.MCP.HTTP, [port: port, keepalive_ms: 150],
        ip: {127, 0, 0, 1},
        port: port,
        ref: ref,
        protocol_options: AtMcp.MCP.HTTP.protocol_options(@idle_ms)
      )
  end

  defp mention(did) do
    AtMcp.Listen.notify(%{
      source: :notifications,
      matched_did: did,
      reason: "mention",
      uri: "at://did:plc:friend/app.bsky.feed.post/#{System.unique_integer([:positive])}",
      indexed_at: "2026-12-24T10:00:00.000Z"
    })
  end

  defp relayed(uri, ms) do
    receive do
      {:"$gen_cast", {:notify_resource_update, ^uri}} -> true
    after
      ms -> false
    end
  end

  defp relay(ctx, opts \\ []) do
    test = self()
    {:ok, client} = SharedStdio.connect(ctx.url, ctx.did, ctx.grant)

    pid =
      SharedStdio.relay_updates(
        client,
        self(),
        ctx.did,
        Keyword.merge([first_ms: 50, max_ms: 200, say: &send(test, {:said, &1})], opts)
      )

    on_exit(fn ->
      Process.exit(pid, :kill)
      if Process.alive?(client), do: Process.exit(client, :kill)
    end)

    # Subscribed once a mention comes through.
    assert Enum.any?(1..40, fn _ ->
             mention(ctx.did)
             relayed(ctx.uri, 100)
           end)

    drain(ctx.uri)
    pid
  end

  defp drain(uri), do: if(relayed(uri, 200), do: drain(uri), else: :ok)

  # A `subscriptions/listen` request sent by hand, so nothing reopens it.
  defp raw_listen(ctx) do
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, ctx.port, [:binary, active: false, packet: :raw])

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "subscriptions/listen",
        params: %{
          "notifications" => %{"resourceSubscriptions" => [ctx.uri]},
          "_meta" => %{
            "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
            "io.modelcontextprotocol/clientInfo" => %{"name" => "t", "version" => "1"},
            "io.modelcontextprotocol/clientCapabilities" => %{}
          }
        }
      })

    :ok =
      :gen_tcp.send(socket, [
        "POST /mcp HTTP/1.1\r\nhost: 127.0.0.1:#{ctx.port}\r\n",
        "authorization: Bearer #{ctx.grant}\r\ncontent-type: application/json\r\n",
        "accept: application/json, text/event-stream\r\n",
        "mcp-protocol-version: 2026-07-28\r\nmcp-method: subscriptions/listen\r\n",
        "content-length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    assert read_until(socket, "acknowledged", 2_000)
    socket
  end

  # Whether `text` comes before the stream ends or `ms` pass.
  defp read_until(socket, text, ms, seen \\ "") do
    case :gen_tcp.recv(socket, 0, ms) do
      {:ok, data} ->
        seen = seen <> data
        seen =~ text or read_until(socket, text, ms, seen)

      {:error, _} ->
        false
    end
  end

  defp connections(ref), do: ref |> :ranch.procs(:connections) |> length()

  test "a stream outlives the idle time, and says a mention that comes after it", ctx do
    socket = raw_listen(ctx)
    Process.sleep(3 * @idle_ms)
    mention(ctx.did)
    assert read_until(socket, "notifications/resources/updated", 2_000)

    # A client that is gone: its connection ends here too.
    assert connections(ctx.ref) == 1
    :ok = :gen_tcp.close(socket)
    Process.sleep(200)
    assert connections(ctx.ref) == 0
  end

  test "a connection silent both ways still ends", ctx do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, ctx.port, [:binary, active: false])
    # A body promised and never sent.
    :ok =
      :gen_tcp.send(
        socket,
        "POST /mcp HTTP/1.1\r\nhost: 127.0.0.1:#{ctx.port}\r\nauthorization: Bearer #{ctx.grant}\r\ncontent-length: 9\r\n\r\n"
      )

    refute read_until(socket, "never", 4 * @idle_ms)
    assert {:error, reason} = :gen_tcp.recv(socket, 0, 0)
    assert reason in [:closed, :enotconn]
  end

  test "the service's own listener has these options" do
    assert %{idle_timeout: 60_000, reset_idle_timeout_on_send: true} =
             :ranch.get_protocol_options(:at_mcp_http)
  end

  test "the relay passes on a mention after the idle time, and after the service restarted",
       ctx do
    relay(ctx)
    Process.sleep(3 * @idle_ms)
    refute relayed(ctx.uri, 0)
    mention(ctx.did)
    assert relayed(ctx.uri, 2_000)

    Plug.Cowboy.shutdown(ctx.ref)
    # Arrives while nobody listens: told once the stream is open again.
    mention(ctx.did)
    refute relayed(ctx.uri, 300)
    serve(ctx.ref, ctx.port)
    assert relayed(ctx.uri, 8_000)
    drain(ctx.uri)

    mention(ctx.did)
    assert relayed(ctx.uri, 2_000)
    refute_received {:said, _}

    # The client then reads what arrived, over the same connection.
    {:ok, client} = SharedStdio.connect(ctx.url, ctx.did, ctx.grant)
    {:ok, state} = SharedStdio.init(client: client)
    Plug.Cowboy.shutdown(ctx.ref)
    serve(ctx.ref, ctx.port)
    assert {:ok, %{"uri" => _}, ^state} = SharedStdio.handle_read_resource(ctx.uri, state)
    ExMCP.Client.stop(client)
  end

  test "the relay goes on after an account that wasn't running yet", ctx do
    pid = relay(ctx)
    # The service comes back before its account does: a refusal that passes.
    AtMcp.Identities.stop_identity(ctx.id)
    Plug.Cowboy.shutdown(ctx.ref)
    serve(ctx.ref, ctx.port)
    Process.sleep(1_000)
    assert Process.alive?(pid)
    drain(ctx.uri)

    start_account(ctx.id, ctx.did)
    assert relayed(ctx.uri, 8_000)
    drain(ctx.uri)
    mention(ctx.did)
    assert relayed(ctx.uri, 2_000)
  end

  test "a grant the service refuses ends the relay, and that is said", ctx do
    pid = relay(ctx)
    down = Process.monitor(pid)
    :ok = AtMcp.Grants.revoke(ctx.grant)
    Plug.Cowboy.shutdown(ctx.ref)
    serve(ctx.ref, ctx.port)

    assert_receive {:said, said}, 8_000
    assert said =~ "HTTP 401"
    assert said =~ "at_mcp-accounts connection NAME issues a new one"
    refute said =~ ctx.grant
    assert_receive {:DOWN, ^down, :process, ^pid, :normal}, 1_000
  end
end
