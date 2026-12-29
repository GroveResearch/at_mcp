defmodule AtMcp.XrpcQueryTest do
  @moduledoc """
  `xrpc_query`: any lexicon's query, through the account's own PDS. What it
  refuses before anything is sent, what reaches the wire, and that a service
  the caller chose can't cost the account its session.
  """
  use ExUnit.Case, async: false

  alias AtMcp.QueryMethods
  alias AtMcp.Test.FakePDS

  @feedgen "did:web:feeds.example.com#bsky_fg"

  setup do
    before = Application.get_env(:at_mcp, :network)
    on_exit(fn -> Application.put_env(:at_mcp, :network, before) end)
    :ok
  end

  defp pds(opts \\ []) do
    {session, pds} = FakePDS.start(opts)

    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Effects.ProtoRune,
        backend_state: session,
        quota_limit: 1
      )

    {%{effects: effects}, pds}
  end

  defp query(state, arguments) do
    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool("xrpc_query", arguments, Map.put(state, :format, "json"))

    result
  end

  defp refused(state, arguments, path) do
    result = query(state, arguments)
    assert result.isError, inspect(result)
    assert %{code: "invalid_arguments", problems: [%{path: ^path}]} = result.structuredContent
    hd(result.content).text
  end

  describe "what reaches the wire" do
    test "another app's query goes to the account's own PDS, naming the service, and its answer comes back as sent" do
      answer = %{"feed" => [%{"post" => "at://did:plc:a/x.y.z/1", "feedContext" => "aB"}]}
      method = "app.bsky.feed.getFeedSkeleton"
      {state, pds} = pds(answers: %{method => {200, answer}})

      result =
        query(state, %{
          "method" => method,
          "service" => @feedgen,
          "params" => %{
            "feed" => "at://did:plc:a/app.bsky.feed.generator/f",
            "limit" => 5,
            "tags" => ["a b", "c&d"],
            "raw" => true
          }
        })

      refute result[:isError], inspect(result)

      assert %{"method" => ^method, "service" => @feedgen, "output" => ^answer} =
               result.structuredContent

      assert [%{proxy: @feedgen, raw: raw}] = FakePDS.sent(pds, method)

      assert raw ==
               "feed=at%3A%2F%2Fdid%3Aplc%3Aa%2Fapp.bsky.feed.generator%2Ff&limit=5&raw=true&tags=a+b&tags=c%26d"
    end

    test "without a service, a network's namespace goes to its own AppView and com.atproto stays home" do
      Application.put_env(:at_mcp, :network, :delve)
      {state, pds} = pds()

      for {method, proxy} <- [
            {"town.delve.feed.getFeedGenerators", "did:web:api.delve.town#bsky_appview"},
            {"app.bsky.feed.getPosts", "did:web:api.bsky.app#bsky_appview"},
            {"com.atproto.lexicon.resolveLexicon", nil}
          ] do
        result = query(state, %{"method" => method})
        refute result[:isError], inspect(result)
        assert [%{proxy: ^proxy}] = FakePDS.sent(pds, method)
      end
    end

    test "reading counts against no quota" do
      {state, _pds} = pds()

      for _ <- 1..3 do
        refute query(state, %{"method" => "app.bsky.feed.getPosts"})[:isError]
      end
    end
  end

  describe "what is refused before anything is sent" do
    test "queries that hand out a credential, private messages, preferences and administration" do
      Application.put_env(:at_mcp, :network, :delve)
      {state, pds} = pds()

      for method <- [
            "com.atproto.server.getServiceAuth",
            "com.atproto.server.getSession",
            "com.atproto.server.listAppPasswords",
            "com.atproto.server.getAccountInviteCodes",
            "com.atproto.space.getDelegationToken",
            "com.atproto.admin.getAccountInfo",
            "com.atproto.sync.getRepo",
            "com.atproto.sync.getBlob",
            "com.atproto.notYetWritten.getAnything",
            "COM.ATPROTO.Server.getServiceAuth",
            "com.atproto.server.GETSERVICEAUTH",
            "chat.bsky.convo.listConvos",
            "Chat.Bsky.convo.listConvos",
            "app.bsky.actor.getPreferences",
            "town.delve.actor.getpreferences",
            "town.delve.agent.listAgents",
            "town.delve.Agent.listAgents",
            "town.delve.admin.getInviteCodes"
          ] do
        assert refused(state, %{"method" => method, "service" => @feedgen}, "method") =~
                 "Nothing was sent"
      end

      assert FakePDS.methods(pds) == []
    end

    test "a method that isn't an NSID, so nothing can be added to the address" do
      {state, pds} = pds()

      for method <- [
            "getFeed",
            "app.bsky",
            "app.bsky.feed.getFeed?x=1",
            "app.bsky.feed.getFeed/../com.atproto.server.getSession",
            "app.bsky.feed.getFeed\n",
            "../com.atproto.server.getSession",
            "app.bsky.feed.get%46eed"
          ] do
        refused(state, %{"method" => method}, "method")
      end

      assert FakePDS.methods(pds) == []
    end

    test "a service that isn't a DID and a service id, so nothing can be added to the header" do
      {state, pds} = pds()

      for service <- [
            "did:web:feeds.example.com",
            "https://feeds.example.com",
            "did:web:feeds.example.com#a\r\nx-evil: 1",
            "did:web:feeds.example.com#a\n",
            "did:plc:short#a",
            "#bsky_fg"
          ] do
        refused(state, %{"method" => "app.bsky.feed.getPosts", "service" => service}, "service")
      end

      assert FakePDS.methods(pds) == []
    end

    test "a method no network here runs, until the caller names its service" do
      {state, _pds} = pds()

      assert refused(state, %{"method" => "sh.tangled.repo.listIssues"}, "service") =~
               "sh.tangled.repo.listIssues"
    end

    test "a nested parameter" do
      {state, _pds} = pds()
      method = "app.bsky.feed.getPosts"

      assert refused(state, %{"method" => method, "params" => %{"a" => %{"b" => 1}}}, "params") =~
               "a must be"

      refused(state, %{"method" => method, "params" => %{"a" => [["b"]]}}, "params")
    end

    test "what this network's AppView is known not to serve" do
      Application.put_env(:at_mcp, :network, :delve)
      {state, pds} = pds()

      result = query(state, %{"method" => "town.delve.unspecced.getTrends"})
      assert result.isError
      assert result.structuredContent.code == "not_served"
      assert FakePDS.methods(pds) == []
    end
  end

  describe "what a service answers" do
    @method "com.example.feed.getThing"

    test "a refusal is passed on" do
      {state, _pds} =
        pds(
          answers: %{
            @method => {400, %{"error" => "InvalidRequest", "message" => "thing is required"}}
          }
        )

      result = query(state, %{"method" => @method, "service" => @feedgen})
      assert result.isError
      assert hd(result.content).text =~ "thing is required"
    end

    test "a chosen service that refuses the credential doesn't have the session renewed" do
      {state, pds} =
        pds(
          answers: %{
            @method => {401, %{"error" => "ExpiredToken", "message" => "no"}},
            "com.atproto.server.getSession" => {200, %{"did" => "did:plc:self"}}
          }
        )

      assert query(state, %{"method" => @method, "service" => @feedgen}).isError

      # The account's own server still accepts the session, so it is asked
      # once and the query isn't repeated under a new one.
      assert FakePDS.methods(pds) == [@method, "com.atproto.server.getSession"]
    end

    test "an answer past the cap is refused, not cut" do
      big = %{"x" => String.duplicate("a", AtMcp.ATProto.query_answer_cap())}
      {state, _pds} = pds(answers: %{@method => {200, big}})

      result = query(state, %{"method" => @method, "service" => @feedgen})
      assert result.isError
      assert result.structuredContent.code == "answer_too_large"
      assert hd(result.content).text =~ "limit"
      assert byte_size(hd(result.content).text) < 1_000
    end
  end

  test "every com.atproto query in the lexicons is either listed or refused with the list" do
    asked =
      for line <- File.stream!("test/fixtures/lexicon_endpoints.txt"),
          [nsid, "query"] <- [String.split(line)],
          String.starts_with?(nsid, "com.atproto."),
          match?({:ok, _}, QueryMethods.method(nsid)),
          do: nsid

    # A new entry is a decision: read the method's lexicon first
    # (`AtMcp.QueryMethods`).
    assert length(asked) == 16
    refute Enum.any?(asked, &String.starts_with?(&1, "com.atproto.admin."))
  end
end
