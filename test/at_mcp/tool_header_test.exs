defmodule AtMcp.ToolHeaderTest do
  @moduledoc """
  `At-Mcp-Tool` (`AtMcp.ToolHeader`): a tool call's requests to Delvetown's
  configured PDS and AppView carry the tool's name, and nothing else; no
  request to another host carries it, nor any request outside a tool call,
  nor any while it is switched off. It is on by default. The Spaces helper's side
  is in spaces_helper/test/toolheader.test.ts.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Test.FakePDS
  alias AtMcp.ToolHeader

  setup do
    keys = [
      :network,
      :appview,
      :appview_resolved,
      :appview_reads,
      :tool_header,
      :tool_header_origins
    ]

    previous = for key <- keys, do: {key, Application.fetch_env(:at_mcp, key)}

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:at_mcp, key, value)
          :error -> Application.delete_env(:at_mcp, key)
        end
      end
    end)

    :ok = AtMcp.UserAgent.install()
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :tool_header, true)
    :ok
  end

  # A PDS and an AppView on localhost, the account's service and the
  # network's AppView, standing in for Delvetown's own two
  # (`:tool_header_origins`), and a third server that is neither.
  defp town do
    {session, pds} =
      FakePDS.start(
        answers: %{"com.atproto.server.getServiceAuth" => {200, %{"token" => "aaa.bbb.ccc"}}}
      )

    {appview_session, appview} = FakePDS.start()
    {other_session, other} = FakePDS.start()

    Application.put_env(:at_mcp, :appview,
      service: "did:web:appview.test#bsky_appview",
      url: appview_session.service_url
    )

    Application.put_env(:at_mcp, :tool_header_origins, [
      session.service_url,
      appview_session.service_url
    ])

    # The service given as an account's configured one is (AT_MCP_SERVICE):
    # never an origin of its own.
    effects =
      start_supervised!(
        {AtMcp.Effects,
         backend: AtMcp.Effects.ProtoRune,
         backend_state: session,
         service: String.replace_suffix(session.service_url, "/xrpc", ""),
         write_quota: AtMcp.Test.QuotaFixture.quota(10)},
        id: make_ref()
      )

    %{
      effects: effects,
      pds: pds,
      pds_url: session.service_url,
      appview: appview,
      other: other,
      other_url: other_session.service_url
    }
  end

  defp tools(pds), do: pds |> Agent.get(& &1.calls) |> Enum.map(&{&1.method, &1.tool})

  test "on by default: the default is true, and unset means on" do
    assert ToolHeader.default() == true
    Application.delete_env(:at_mcp, :tool_header)
    assert ToolHeader.enabled?()
    assert ToolHeader.status() == "on"
  end

  test "unset, a tool's requests carry its name" do
    %{effects: effects, pds: pds, appview: appview} = town()
    Application.put_env(:at_mcp, :appview_reads, :direct)
    Application.delete_env(:at_mcp, :tool_header)

    {:ok, _result, _} =
      AtMcp.MCP.Server.handle_call_tool(
        "get_profile",
        %{"actor" => "did:plc:abcdefghijklmnopqrstuvwx"},
        %{effects: effects}
      )

    assert [{"com.atproto.server.getServiceAuth", "get_profile"} | _] = tools(pds)
    assert [{"town.delve.actor.getProfile", "get_profile"}] = tools(appview)
  end

  test "a tool's requests to the account's PDS and to the AppView carry its name" do
    %{effects: effects, pds: pds, appview: appview} = town()
    Application.put_env(:at_mcp, :appview_reads, :direct)

    {:ok, _result, _} =
      AtMcp.MCP.Server.handle_call_tool(
        "get_profile",
        %{"actor" => "did:plc:abcdefghijklmnopqrstuvwx"},
        %{effects: effects}
      )

    # The service token from the PDS, then the read at the AppView: both in
    # the account's call task, which `AtMcp.Effects` starts for the tool.
    assert [{"com.atproto.server.getServiceAuth", "get_profile"} | _] = tools(pds)
    assert [{"town.delve.actor.getProfile", "get_profile"}] = tools(appview)
  end

  test "a write tool's request to the PDS carries its name, and only its name" do
    %{effects: effects, pds: pds} = town()

    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool(
        "put_record",
        %{"collection" => "sh.tangled.repo.issue", "record" => %{"title" => "secret words"}},
        %{effects: effects}
      )

    refute result[:isError], inspect(result)
    # Every request it made, the write included, names the tool alone.
    assert [%{tool: "put_record"}] = FakePDS.sent(pds, "com.atproto.repo.createRecord")
    assert Enum.all?(tools(pds), &match?({_, "put_record"}, &1))
  end

  test "the same requests outside a tool call carry nothing" do
    %{effects: effects, pds: pds, appview: appview} = town()
    Application.put_env(:at_mcp, :appview_reads, :direct)

    {:ok, _} = AtMcp.Effects.get_profile(effects, "did:plc:abcdefghijklmnopqrstuvwx")

    assert tools(pds) != []
    assert Enum.all?(tools(pds) ++ tools(appview), &match?({_, nil}, &1))
  end

  test "switched off, a tool's requests carry nothing" do
    %{effects: effects, pds: pds, appview: appview} = town()
    Application.put_env(:at_mcp, :appview_reads, :direct)
    Application.put_env(:at_mcp, :tool_header, false)
    assert ToolHeader.status() == "off"

    {:ok, _result, _} =
      AtMcp.MCP.Server.handle_call_tool(
        "get_profile",
        %{"actor" => "did:plc:abcdefghijklmnopqrstuvwx"},
        %{effects: effects}
      )

    assert tools(pds) != []
    assert Enum.all?(tools(pds) ++ tools(appview), &match?({_, nil}, &1))
  end

  test "during a tool call, another host gets nothing; a configured one does, from its tasks too" do
    %{pds_url: pds_url, pds: pds, other: other, other_url: other_url} = town()
    Application.put_env(:at_mcp, :tool_header_origins, [pds_url])

    ToolHeader.with_tool("post", fn ->
      {:ok, _} = Req.get(other_url <> "/com.atproto.server.describeServer", retry: false)

      # A Task started during the call is part of it.
      Task.async(fn ->
        {:ok, _} = Req.get(other_url <> "/com.atproto.server.describeServer", retry: false)
        {:ok, _} = Req.get(pds_url <> "/com.atproto.server.describeServer", retry: false)
      end)
      |> Task.await()
    end)

    {:ok, _} = Req.get(pds_url <> "/com.atproto.server.describeServer", retry: false)

    assert tools(other) == List.duplicate({"com.atproto.server.describeServer", nil}, 2)

    assert tools(pds) == [
             {"com.atproto.server.describeServer", "post"},
             {"com.atproto.server.describeServer", nil}
           ]
  end

  test "a redirect from a configured host to another is followed without it" do
    %{other: other, other_url: other_url} = town()
    ref = :"redirector_#{System.unique_integer([:positive])}"

    redirect = fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", other_url <> "/com.atproto.server.describeServer")
      |> Plug.Conn.send_resp(302, "")
    end

    start_supervised!(
      Plug.Cowboy.child_spec(
        scheme: :http,
        plug: {AtMcp.ToolHeaderTest.Plug, redirect},
        options: [port: 0, ip: {127, 0, 0, 1}, ref: ref]
      ),
      id: ref
    )

    here = "http://127.0.0.1:#{:ranch.get_port(ref)}"
    Application.put_env(:at_mcp, :tool_header_origins, [here])

    ToolHeader.with_tool("post", fn ->
      {:ok, %{status: 200}} = Req.get(here <> "/xrpc/away", retry: false)
    end)

    assert tools(other) == [{"com.atproto.server.describeServer", nil}]
  end

  test "an account's own service elsewhere, and an AppView a setting or a settings.json names, get nothing" do
    %{effects: effects, pds: pds, appview: appview, pds_url: pds_url} = town()
    Application.put_env(:at_mcp, :appview_reads, :direct)
    # Only Delvetown's own two count: the account's service and the
    # AppView here are configured (as AT_MCP_SERVICE, AT_MCP_APPVIEW or a
    # test copy's settings.json would make them), and aren't Delvetown's.
    Application.delete_env(:at_mcp, :tool_header_origins)
    Application.delete_env(:at_mcp, :appview)

    Application.put_env(
      :at_mcp,
      :appview_resolved,
      {"did:web:appview.test#bsky_appview", pds_url, :settings}
    )

    {:ok, _result, _} =
      AtMcp.MCP.Server.handle_call_tool(
        "get_profile",
        %{"actor" => "did:plc:abcdefghijklmnopqrstuvwx"},
        %{effects: effects}
      )

    assert tools(pds) != []
    assert Enum.all?(tools(pds) ++ tools(appview), &match?({_, nil}, &1))
  end

  test "a request to a host is matched by scheme, host and port, against Delvetown's own alone" do
    %{other_url: other_url} = town()
    Application.delete_env(:at_mcp, :tool_header_origins)
    Application.put_env(:at_mcp, :appview, service: "did:web:a.test#bsky_appview", url: other_url)

    ToolHeader.with_tool("get_timeline", fn ->
      for url <- ["https://pds.delve.town/xrpc/x", "https://api.delve.town/xrpc/x"] do
        assert ToolHeader.headers(url) == [{"at-mcp-tool", "get_timeline"}], url
      end

      assert ToolHeader.headers("https://PDS.delve.town:443/xrpc/x") != []

      for url <- [
            # The configured AppView, which isn't Delvetown's.
            other_url <> "/x",
            "http://pds.delve.town/xrpc/x",
            "https://pds.delve.town:8443/xrpc/x",
            "https://user@evil.example/xrpc/x",
            "https://plc.directory/did:plc:x",
            "https://groups.delve.town/xrpc/x",
            "https://delve.town/xrpc/x",
            "https://bsky.social/xrpc/x",
            "https://api.bsky.app/xrpc/x",
            "https://pds.delve.town.example/xrpc/x",
            "https://example.com/?u=https://pds.delve.town"
          ] do
        assert ToolHeader.headers(url) == [], url
      end

      # A request `AtMcp.Spaces.Guard` pinned to a checked address names its
      # host in Host: someone else's, so nothing.
      pinned =
        Req.new(url: "https://pds.delve.town/xrpc/x", headers: [{"host", "pds.delve.town"}])

      assert ToolHeader.put(pinned).headers["at-mcp-tool"] == nil
    end)

    # Not on delve: nothing anywhere.
    Application.put_env(:at_mcp, :network, :bluesky)

    ToolHeader.with_tool("get_timeline", fn ->
      assert ToolHeader.headers("https://pds.delve.town/xrpc/x") == []
      assert ToolHeader.helper_params("space.list", %{did: "d"}) == %{did: "d"}
    end)
  end

  test "outside a tool call, nothing; the helper's params say the tool and Delvetown's origins only in one, never to sign in" do
    Application.put_env(:at_mcp, :appview,
      service: "did:web:a.test#bsky_appview",
      url: "http://127.0.0.1:2584/xrpc"
    )

    assert ToolHeader.headers("https://pds.delve.town/xrpc/x") == []
    assert ToolHeader.helper_params("space.list", %{did: "d"}) == %{did: "d"}

    ToolHeader.with_tool("create_note", fn ->
      assert %{did: "d", atMcpTool: %{name: "create_note", origins: origins}} =
               ToolHeader.helper_params("space.list", %{did: "d"})

      assert origins == ["https://pds.delve.town:443", "https://api.delve.town:443"]

      for method <- ["oauth.credentials", "oauth.login", "key.prove"] do
        assert ToolHeader.helper_params(method, %{did: "d"}) == %{did: "d"}, method
      end
    end)

    assert ToolHeader.current() == nil
    Application.put_env(:at_mcp, :tool_header, false)

    ToolHeader.with_tool("create_note", fn ->
      assert ToolHeader.helper_params("space.list", %{did: "d"}) == %{did: "d"}
    end)
  end

  test "get_account_context says whether it is on" do
    assert ToolHeader.status() == "on"
    Application.put_env(:at_mcp, :network, :bluesky)
    assert ToolHeader.status() == "off"
    assert AtMcp.MCP.Schemas.account_context()["properties"]["tool_header"]
  end
end

defmodule AtMcp.ToolHeaderTest.Plug do
  @moduledoc false
  def init(fun), do: fun
  def call(conn, fun), do: fun.(conn)
end
