defmodule AtMcp.MCP.GrantWatchTest do
  @moduledoc """
  An open stream outlives the request that opened it, so it is watched: it is
  closed once its grant is revoked or expires, and kept while the grant lives.
  """
  use ExUnit.Case, async: false

  defp stream, do: spawn(fn -> Process.sleep(:infinity) end)

  test "a stream whose grant is revoked is closed; one whose grant lives is kept" do
    {:ok, kept} = AtMcp.Grants.issue("nobody-here")
    {:ok, revoked} = AtMcp.Grants.issue("nobody-here")
    on_exit(fn -> AtMcp.Grants.revoke(kept.token) end)

    live = stream()
    gone = stream()
    live_ref = Process.monitor(live)
    gone_ref = Process.monitor(gone)
    AtMcp.MCP.HTTP.watch_grant(live, kept.token, 20)
    AtMcp.MCP.HTTP.watch_grant(gone, revoked.token, 20)

    Process.sleep(100)
    assert Process.alive?(live) and Process.alive?(gone)

    :ok = AtMcp.Grants.revoke(revoked.token)
    assert_receive {:DOWN, ^gone_ref, :process, ^gone, :killed}, 1_000
    refute_receive {:DOWN, ^live_ref, _, _, _}, 200
    Process.exit(live, :kill)
  end

  test "the watcher ends with its stream" do
    {:ok, grant} = AtMcp.Grants.issue("nobody-here")
    on_exit(fn -> AtMcp.Grants.revoke(grant.token) end)
    s = stream()
    watcher = AtMcp.MCP.HTTP.watch_grant(s, grant.token, 20)
    ref = Process.monitor(watcher)
    Process.exit(s, :kill)
    assert_receive {:DOWN, ^ref, :process, ^watcher, :normal}, 1_000
  end

  describe "over HTTP" do
    alias AtMcp.Test.Grant

    setup do
      id = "watch-#{System.unique_integer([:positive])}"
      did = "did:plc:#{id}"
      saved = Application.fetch_env(:at_mcp, :grant_watch_ms)
      Application.put_env(:at_mcp, :grant_watch_ms, 50)

      on_exit(fn ->
        case saved do
          {:ok, ms} -> Application.put_env(:at_mcp, :grant_watch_ms, ms)
          :error -> Application.delete_env(:at_mcp, :grant_watch_ms)
        end

        AtMcp.Identities.stop_identity(id)
      end)

      {:ok, _} =
        AtMcp.Identities.start_identity(
          id: id,
          listen_enabled: false,
          backend: AtMcp.Test.MockBackend,
          backend_state: %{did: did, mock: true},
          expected_did: did
        )

      %{id: id, uri: AtMcp.Wake.uri(did)}
    end

    # Opens a `subscriptions/listen` stream, and returns once it is open.
    defp listen(token, uri) do
      response =
        Req.post!(Grant.url(),
          headers:
            Grant.headers(token) ++
              [
                {"accept", "application/json, text/event-stream"},
                {"mcp-protocol-version", "2026-07-28"},
                {"mcp-method", "subscriptions/listen"}
              ],
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "subscriptions/listen",
            params: %{
              "notifications" => %{"resourceSubscriptions" => [uri]},
              "_meta" => %{
                "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                "io.modelcontextprotocol/clientInfo" => %{"name" => "t", "version" => "1"},
                "io.modelcontextprotocol/clientCapabilities" => %{}
              }
            }
          },
          into: :self,
          retry: false,
          receive_timeout: 10_000
        )

      assert response.status == 200, inspect(response)
      assert ["text/event-stream" <> _] = Req.Response.get_header(response, "content-type")
      response.body.ref
    end

    # Whether the stream ends within `ms`.
    defp ended?(ref, ms) do
      receive do
        {^ref, {:data, _}} -> ended?(ref, ms)
        {^ref, :done} -> true
        {^ref, {:error, _}} -> true
      after
        ms -> false
      end
    end

    test "a subscriptions/listen stream ends once its grant is revoked or expires, and stays while it lives",
         %{id: id, uri: uri} do
      live = listen(Grant.token(id), uri)
      revoked_token = Grant.token(id)
      revoked = listen(revoked_token, uri)
      expired = listen(Grant.token(id, :manage, expires_in_days: 1), uri)

      refute ended?(revoked, 200)
      refute ended?(expired, 200)

      :ok = AtMcp.Grants.revoke(revoked_token)
      assert ended?(revoked, 1_000)
      refute ended?(expired, 200)

      # Past its time (the file edited as a clock passing would leave it).
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
      data = AtMcp.Grants.path() |> File.read!() |> Jason.decode!()

      data =
        update_in(data["grants"], fn rows ->
          Enum.map(rows, &if(&1["expires_at"], do: Map.put(&1, "expires_at", past), else: &1))
        end)

      File.write!(AtMcp.Grants.path(), Jason.encode!(data))
      assert ended?(expired, 1_000)

      refute ended?(live, 300)
    end

    test "a tool call under way when its grant is revoked is still answered", %{id: id} do
      token = Grant.token(id)
      session = Grant.session!(token)
      # The tool's answer waits on this for a while, as on a slow server.
      quota = Process.whereis(AtMcp.WriteQuota)
      :ok = :sys.suspend(quota)
      on_exit(fn -> :sys.resume(quota) end)

      call =
        Task.async(fn ->
          Req.post!(Grant.url(),
            headers: session,
            json: %{
              jsonrpc: "2.0",
              id: 2,
              method: "tools/call",
              params: %{name: "identity_status", arguments: %{}}
            },
            retry: false
          )
        end)

      Process.sleep(200)
      :ok = AtMcp.Grants.revoke(token)
      Process.sleep(300)
      assert Task.yield(call, 0) == nil
      :ok = :sys.resume(quota)

      assert %{status: 200, body: %{"result" => result}} = Task.await(call)
      refute result["isError"]
    end
  end
end
