defmodule AtMcp.ExternalAccountTest do
  use ExUnit.Case, async: false

  test "application calls route through home PDS; preferences respect where the account lives" do
    previous = Application.get_env(:at_mcp, :network)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    Application.put_env(:at_mcp, :network, :delve)
    external = %ProtoRune.Atproto.Session{service_url: "https://external.example/xrpc"}
    hosted = %{external | service_url: "https://pds.delve.town/xrpc"}
    proxy = %{"atproto-proxy" => "did:web:api.delve.town#bsky_appview"}

    for suffix <- [
          "feed.getTimeline",
          "feed.getPosts",
          "graph.muteActor",
          "notification.updateSeen",
          "membership.getMembership"
        ] do
      assert AtMcp.Network.request_headers(AtMcp.Network.nsid(suffix), external) == proxy
      assert AtMcp.Network.request_headers(AtMcp.Network.nsid(suffix), hosted) == proxy
    end

    for suffix <- ["actor.getPreferences", "actor.putPreferences"] do
      assert AtMcp.Network.request_headers(AtMcp.Network.nsid(suffix), external) == proxy
      assert AtMcp.Network.request_headers(AtMcp.Network.nsid(suffix), hosted) == %{}
    end

    for method <- [
          "server.createSession",
          "server.refreshSession",
          "repo.createRecord",
          "repo.getRecord",
          "repo.uploadBlob",
          "identity.resolveHandle"
        ] do
      assert AtMcp.Network.request_headers("com.atproto." <> method, external) == %{}
    end

    Application.put_env(:at_mcp, :network, :bluesky)

    assert AtMcp.Network.request_headers("app.bsky.feed.getPosts", external) == %{
             "atproto-proxy" => "did:web:api.bsky.app#bsky_appview"
           }

    assert AtMcp.Network.request_headers("app.bsky.actor.getPreferences", external) == %{}
  end

  test "unsupported membership is a local refusal, not an invented service response" do
    previous = Application.get_env(:at_mcp, :network)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    Application.put_env(:at_mcp, :network, :bluesky)
    result = AtMcp.Effects.ProtoRune.get_membership(%ProtoRune.Atproto.Session{})

    assert {:ok,
            %{
              isError: true,
              structuredContent: %{code: "membership_not_supported"},
              content: [%{text: text}]
            }, :state} = AtMcp.MCP.Tools.respond(result, :state)

    assert text =~ "no request was sent"
  end

  test "foreign getRecord reads in this network's namespace proxy to its AppView; own repo and other collections stay on the home PDS" do
    previous = Application.get_env(:at_mcp, :network)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    Application.put_env(:at_mcp, :network, :delve)
    AtMcp.RecentReplies.clear()

    foreign_post = "at://did:plc:other/town.delve.feed.post/3kother222222"
    own_post = "at://did:plc:self/town.delve.feed.post/3kself2222222"
    own_post_by_handle = "at://self.example/town.delve.feed.post/3kself2222223"
    foreign_other_ns = "at://did:plc:other/app.bsky.actor.profile/self"

    {session, pds} =
      AtMcp.Test.FakePDS.start(
        records: %{
          foreign_post => %{
            cid: "bafyforeign",
            value: %{"$type" => "town.delve.feed.post", "text" => "hello from delve"}
          },
          own_post => %{
            cid: "bafyown",
            value: %{"$type" => "town.delve.feed.post", "text" => "my own post"}
          },
          "at://did:plc:self/town.delve.feed.post/3kself2222223" => %{
            cid: "bafyown2",
            value: %{"$type" => "town.delve.feed.post", "text" => "my own post 2"}
          },
          foreign_other_ns => %{
            cid: "bafybsky",
            value: %{"$type" => "app.bsky.actor.profile", "displayName" => "Other"}
          }
        },
        answers: %{
          "town.delve.feed.getPosts" => {200, %{posts: []}},
          "town.delve.actor.getPreferences" => {200, %{preferences: []}}
        }
      )

    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Effects.ProtoRune,
        backend_state: session,
        quota_limit: 10
      )

    assert {:ok, _} = AtMcp.Effects.reply(effects, foreign_post, "hi there")
    assert {:ok, _} = AtMcp.Effects.reply(effects, own_post, "follow-up")
    assert {:ok, _} = AtMcp.Effects.reply(effects, own_post_by_handle, "follow-up 2")

    assert {:ok, _} = AtMcp.Effects.get_record(effects, foreign_post)
    assert {:ok, _} = AtMcp.Effects.get_record(effects, own_post)
    assert {:ok, _} = AtMcp.Effects.get_record(effects, foreign_other_ns)

    expected_proxy = "did:web:api.delve.town#bsky_appview"

    calls =
      for %{query: q, proxy: proxy} <- AtMcp.Test.FakePDS.sent(pds, "com.atproto.repo.getRecord") do
        {{q["repo"], q["collection"], q["rkey"]}, proxy}
      end

    assert calls == [
             {{"did:plc:other", "town.delve.feed.post", "3kother222222"}, expected_proxy},
             {{"did:plc:self", "town.delve.feed.post", "3kself2222222"}, nil},
             {{"self.example", "town.delve.feed.post", "3kself2222223"}, nil},
             {{"did:plc:other", "town.delve.feed.post", "3kother222222"}, expected_proxy},
             {{"did:plc:self", "town.delve.feed.post", "3kself2222222"}, nil},
             {{"did:plc:other", "app.bsky.actor.profile", "self"}, nil}
           ]
  end

  @tag timeout: 90_000
  @tag skip: is_nil(System.get_env("MCP_CLIENT_PATH"))
  test "ordinary MCP client inhabits an admitted external identity through separate PDS and AppView" do
    paths = :code.get_path() |> Enum.flat_map(&["-pa", to_string(&1)])
    release = System.get_env("TEST_ACCOUNT_RELEASE")

    {command, args} =
      if release,
        do: {Path.join(release, "bin/at_mcp-stdio"), []},
        else:
          {System.find_executable("elixir"),
           paths ++
             [
               "-e",
               AtMcp.Test.Settings.from_environment() <>
                 "Application.put_env(:at_mcp, :network, :delve); AtMcp.Stdio.run()"
             ]}

    {output, code} =
      System.cmd("node", [Path.expand("../support/external_account_probe.mjs", __DIR__)],
        env: [{"TEST_EXTERNAL_COMMAND", command}, {"TEST_EXTERNAL_ARGS", Jason.encode!(args)}],
        stderr_to_stdout: true
      )

    assert code == 0, output
    assert output =~ ~s("unknown_write_not_retried":true)
  end
end
