defmodule AtMcp.MCP.SharedStdioTest do
  use ExUnit.Case, async: false
  alias AtMcp.MCP.SharedStdio

  # The service, but for a call of `post`, which it answers as told.
  defmodule Refusing do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, {url, status, answer}) do
      {:ok, body, conn} = read_body(conn)

      if body =~ ~s("name":"post") do
        conn |> put_resp_content_type("application/json") |> send_resp(status, answer)
      else
        headers =
          Enum.reject(conn.req_headers, fn {k, _} -> k in ["host", "origin", "content-length"] end)

        got =
          Req.request!(
            method: conn.method,
            url: url,
            headers: headers,
            body: body,
            raw: true,
            retry: false
          )

        got.headers
        |> Enum.reject(fn {k, _} -> k in ["transfer-encoding", "content-length"] end)
        |> Enum.reduce(conn, fn {k, [v | _]}, conn -> put_resp_header(conn, k, v) end)
        |> send_resp(got.status, got.body)
      end
    end
  end

  setup do
    # The release entrypoint traps exits; failed linked client init may also
    # deliver an EXIT after returning its error tuple. Exercise that same context.
    Process.flag(:trap_exit, true)
    id = "shared-front-#{System.unique_integer([:positive])}"
    did = "did:plc:" <> id

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        expected_did: did,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: did, handle: id}
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
    %{url: AtMcp.Test.Grant.url(), did: did, id: id, grant: AtMcp.Test.Grant.token(id)}
  end

  test "two connections preserve tools and results from one owner", %{
    url: url,
    did: did,
    id: id,
    grant: grant
  } do
    login_count = AtMcp.Effects.login_count(AtMcp.Identity.effects_name(id))
    a = start_connection(:a, url, did, grant)
    b = start_connection(:b, url, did, grant)
    {:ok, sa} = SharedStdio.init(client: a)
    {:ok, sb} = SharedStdio.init(client: b)
    {:ok, tools, nil, ^sa} = SharedStdio.handle_list_tools(nil, sa)
    {:ok, direct} = ExMCP.Client.list_tools(a, format: :map)
    assert tools == direct["tools"]
    assert Enum.find(tools, &(&1["name"] == "post"))["annotations"]["readOnlyHint"] == false
    {:ok, first, ^sa} = SharedStdio.handle_call_tool("post", %{"text" => "one"}, sa)
    refute first["isError"]
    {:ok, status, ^sb} = SharedStdio.handle_call_tool("identity_status", %{}, sb)
    {:ok, body} = Jason.decode(hd(status["content"])["text"])
    assert body["did"] == did
    assert body["login_count"] == login_count
    assert body["write_quota"]["used"] == 1
    ExMCP.Client.stop(a)
    assert is_pid(AtMcp.Identity.whereis(id))
    {:ok, _, ^sb} = SharedStdio.handle_call_tool("identity_status", %{}, sb)
  end

  test "the account's notifications resource is relayed: listed, read, subscribed and updated", %{
    url: url,
    did: did,
    grant: grant
  } do
    client = start_connection(:res, url, did, grant)
    {:ok, state} = SharedStdio.init(client: client)
    own = AtMcp.Wake.uri(did)

    {:ok, [resource], nil, ^state} = SharedStdio.handle_list_resources(nil, state)
    assert resource["uri"] == own
    {:ok, contents, ^state} = SharedStdio.handle_read_resource(own, state)
    assert contents["uri"] == own and is_binary(contents["text"])
    assert {:ok, _, ^state} = SharedStdio.handle_subscribe_resource(own, state)
    other = AtMcp.Wake.uri("did:plc:someone-else")
    assert {:error, _, ^state} = SharedStdio.handle_subscribe_resource(other, state)
    assert {:error, _, ^state} = SharedStdio.handle_read_resource(other, state)

    # The service's update reaches the stdio server, for this account only.
    relay = SharedStdio.relay_updates(client, self(), did)
    on_exit(fn -> Process.exit(relay, :kill) end)

    # The relay's listen is acknowledged before updates are published to it.
    Process.sleep(300)

    for {who, reason} <- [{"did:plc:someone-else", "mention"}, {did, "like"}, {did, "mention"}] do
      AtMcp.Listen.notify(%{
        source: :notifications,
        matched_did: who,
        reason: reason,
        uri: "at://did:plc:friend/app.bsky.feed.post/#{reason}",
        indexed_at: "2026-11-28T10:00:00.000Z"
      })
    end

    assert_receive {:"$gen_cast", {:notify_resource_update, ^own}}, 2_000
    refute_receive {:"$gen_cast", {:notify_resource_update, _}}, 300
  end

  test "wrong account fails initialization without granting tools", %{url: url, grant: grant} do
    assert {:error, _} = SharedStdio.connect(url, "did:plc:other", grant)
  end

  # The grant is what names the identity now, so a stdio bridge without one is a
  # misconfigured bridge rather than an unavailable service, and it never reaches
  # the wire to find that out.
  test "a connection with no grant is refused before it is attempted", %{url: url, did: did} do
    for absent <- [nil, "", "   ", "has space", "has\nnewline"] do
      assert {:error, :invalid_connection} = SharedStdio.connect(url, did, absent)
    end
  end

  test "a grant for another identity cannot front this one", %{url: url, did: did} do
    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: "shared-front-other",
        listen_enabled: false,
        expected_did: "did:plc:shared-front-other",
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:shared-front-other"}
      )

    on_exit(fn -> AtMcp.Identities.stop_identity("shared-front-other") end)

    assert {:error, _} =
             SharedStdio.connect(url, did, AtMcp.Test.Grant.token("shared-front-other"))
  end

  test "dead upstream reports unknown outcome without throwing raw errors", %{
    url: url,
    did: did,
    grant: grant
  } do
    {:ok, client} = SharedStdio.connect(url, did, grant)
    {:ok, state} = SharedStdio.init(client: client)
    ExMCP.Client.stop(client)

    {:ok, result, ^state} =
      SharedStdio.handle_call_tool("post", %{"text" => "sentinel-secret"}, state)

    assert result.isError
    assert result.structuredContent.outcome == "unknown"
    refute Jason.encode!(result) =~ "sentinel-secret"
  end

  # The endpoint checks the grant before any tool runs, so a refused one means
  # that nothing was done (#672).
  test "a refused grant says that nothing was done and how to get a new one", %{
    url: url,
    did: did,
    id: id
  } do
    on_exit(fn -> :ets.delete(AtMcp.MCP.GrantAttempts, "127.0.0.1") end)
    :ets.delete(AtMcp.MCP.GrantAttempts, "127.0.0.1")
    {:ok, grant} = AtMcp.Grants.issue(id, scope: :manage)
    {:ok, client} = SharedStdio.connect(url, did, grant.token)
    {:ok, state} = SharedStdio.init(client: client)
    AtMcp.Grants.revoke(grant.token)

    refused = fn ->
      {:ok, result, ^state} = SharedStdio.handle_call_tool("post", %{"text" => "x"}, state)
      assert result.isError
      assert %{code: "grant_refused", retry: "no", message: message} = result.structuredContent
      refute Map.has_key?(result.structuredContent, :outcome)
      assert message =~ "Nothing was done: the service refused this connection's grant"
      assert message =~ "at_mcp-accounts connection NAME issues a new one"
      assert message =~ "restart this MCP client"
      refute message =~ "may have"
      assert [%{text: "error: " <> ^message}] = result.content
      refute inspect(result) =~ grant.token
    end

    refused.()

    # Past the limit of refused grants the endpoint answers 429 instead.
    for _ <- 1..20, do: AtMcp.MCP.GrantAttempts.failed("127.0.0.1")
    assert {:wait, _} = AtMcp.MCP.GrantAttempts.check("127.0.0.1")
    refused.()
  end

  test "only the endpoint's own refusals count as nothing done", %{
    url: url,
    did: did,
    grant: grant
  } do
    answer = fn status, body ->
      ref = make_ref()
      {:ok, _} = Plug.Cowboy.http(Refusing, {url, status, body}, port: 0, ref: ref)
      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
      front = "http://127.0.0.1:#{:ranch.get_port(ref)}/mcp"
      {:ok, client} = SharedStdio.connect(front, did, grant)
      {:ok, state} = SharedStdio.init(client: client)
      {:ok, result, ^state} = SharedStdio.handle_call_tool("post", %{"text" => "x"}, state)
      assert result.isError
      result.structuredContent
    end

    assert %{code: "account_identity_mismatch", retry: "no", message: m} =
             answer.(409, ~s({"error":"account_identity_mismatch"}))

    assert m =~ "Nothing was done" and m =~ "is for another account"

    for {status, body} <- [
          {409, "{}"},
          {409, "not json"},
          {429, ~s({"error":"slow_down"})},
          {429, ~s({"error":"account_identity_mismatch"})},
          {500, ~s({"error":"account_identity_mismatch"})},
          {503, ~s({"error":"account_unavailable"})}
        ] do
      assert %{code: "upstream_outcome_unknown", outcome: "unknown", retry: "check_first"} =
               answer.(status, body),
             inspect({status, body})
    end
  end

  test "modern discovery advertises the same surface as legacy initialize: the tools and the notifications resource" do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "server/discover",
      "params" => %{
        "_meta" => %{
          "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
          "io.modelcontextprotocol/clientInfo" => %{"name" => "test", "version" => "1"},
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }

    assert {:response, %{"result" => result}, _} =
             ExMCP.Server.Dispatch.dispatch(request, SharedStdio, %{})

    assert result["capabilities"]["tools"] == %{}
    assert result["capabilities"]["resources"] == %{"subscribe" => true}
    refute Map.has_key?(result["capabilities"], "prompts")
    assert result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "at_mcp"
  end

  test "initialize and discovery report the running release's version" do
    version = to_string(Application.spec(:at_mcp, :vsn))

    initialize = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-06-18",
        "clientInfo" => %{"name" => "test", "version" => "1"},
        "capabilities" => %{}
      }
    }

    assert {:response, %{"result" => result}, _} =
             ExMCP.Server.Dispatch.dispatch(initialize, SharedStdio, %{})

    assert result["serverInfo"]["version"] == version

    discover = %{
      "jsonrpc" => "2.0",
      "id" => 2,
      "method" => "server/discover",
      "params" => %{
        "_meta" => %{
          "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
          "io.modelcontextprotocol/clientInfo" => %{"name" => "test", "version" => "1"},
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }

    assert {:response, %{"result" => result}, _} =
             ExMCP.Server.Dispatch.dispatch(discover, SharedStdio, %{})

    assert result["_meta"]["io.modelcontextprotocol/serverInfo"]["version"] == version
  end

  # AtMcp.MCP.Server's ExMCP DSL builds a version into the module when it
  # compiles; the server answers with the running application's instead.
  test "the account server's initialize and server info report the running release's version" do
    version = to_string(Application.spec(:at_mcp, :vsn))

    initialize = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-06-18",
        "clientInfo" => %{"name" => "test", "version" => "1"},
        "capabilities" => %{}
      }
    }

    assert {:response, %{"result" => result}, _} =
             ExMCP.Server.Dispatch.dispatch(initialize, AtMcp.MCP.Server, %{})

    assert result["serverInfo"] == %{"name" => "at_mcp", "version" => version}
    assert AtMcp.MCP.Server.__server_info__() == %{"name" => "at_mcp", "version" => version}
  end

  test "rejects nonloopback, credential-bearing or malformed targets" do
    for url <- [
          "https://example.com/mcp",
          "http://example.com/mcp",
          "http://user:secret@localhost/mcp",
          "http://localhost/mcp?secret=1",
          "http://127.0.0.1:0/mcp"
        ] do
      assert {:error, _} = SharedStdio.validate_target(url, "did:plc:account")
    end

    assert {:error, _} =
             SharedStdio.validate_target(
               "http://127.0.0.1/mcp",
               "did:plc:account\r\nX-Secret: value"
             )
  end

  defp start_connection(id, url, did, grant) do
    start_supervised!(%{
      id: id,
      start: {SharedStdio, :connect, [url, did, grant]},
      restart: :temporary
    })
  end
end
