defmodule AtMcp.MCP.SharedStdioTest do
  use ExUnit.Case, async: false
  alias AtMcp.MCP.SharedStdio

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

  # ex_mcp connects through :httpc, outside Req's guard, so the shared
  # connection checks AT_MCP_ALLOWED_HOSTS itself: the service under a name
  # the list doesn't give is refused, and under the one it gives is reached.
  test "AT_MCP_ALLOWED_HOSTS bounds the shared connection", %{url: url, did: did, grant: grant} do
    previous = Application.fetch_env(:at_mcp, :allowed_hosts)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:at_mcp, :allowed_hosts, value)
        :error -> Application.delete_env(:at_mcp, :allowed_hosts)
      end
    end)

    host = URI.parse(url).host
    Application.put_env(:at_mcp, :allowed_hosts, [host])
    other = String.replace(url, host, if(host == "localhost", do: "127.0.0.1", else: "localhost"))

    assert {:error, {:host_not_allowed, %AtMcp.Outbound.Refused{}}} =
             SharedStdio.connect(other, did, grant)

    assert {:ok, client} = SharedStdio.connect(url, did, grant)
    ExMCP.Client.stop(client)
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
