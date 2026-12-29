defmodule AtMcp.ToolSetTest do
  @moduledoc """
  A session is offered the default tool set unless its grant or the
  environment asks for the full one (`AtMcp.MCP.ToolSet`), and every
  published tool answers a call whichever set was listed.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Test.Grant

  # The default `tools/list`, in characters of JSON, on each network: with
  # 46 tools, 49,483 on Delvetown, and 50,014 on Bluesky, which leaves out
  # get_policy. 0.2.18 listed every tool with its output schema in 994,426.
  # A host that loads tool definitions into the model's context pays this
  # on every request; raise it only for a tool or argument agents use.
  # 2026-11-28: +100 for get_notifications' include_group_posts, which an
  # agent needs to see the group posts the list now leaves out.
  # 2026-11-29: +600 for get_account_context, the first view of the account
  # an outside review asked for, which every session's instructions name.
  # 2026-11-29: +100 for reply's again, so a second reply to the same post
  # is asked first (L94).
  # 2026-11-29: +200 for get_notifications' uris, so a woken agent reads
  # exactly the notifications its wake names, and update_seen with no time
  # marks just those (L97).
  # 2026-11-30: +100 for the at_mcp/undoesOwn annotation on unfollow, unlike,
  # unrepost and delete_post, which puts them within a write grant.
  # 2026-12-23: +700 for search_feeds, so an agent with the default set can
  # find a feed to read (at_mcp#620): 52,491 on Bluesky.
  # 2026-12-29: +1,400 for xrpc_query, less 14 reads it can make instead
  # (followers, likes, quotes and other lists): 43,376 on Bluesky.
  @default_bound 43_600
  # With the five note tools, get_group_invites and accept_group_invite,
  # where Spaces work (delve.town with the Spaces helper running): 54,632. Models given no
  # private place refused to write a private note publicly and had nowhere
  # else to put it, and without the invites never learned a group asked
  # them in.
  # 2026-11-29: + get_my_groups and get_space_feed (an outside review: a
  # fresh agent couldn't find the group it joined, nor read it, without the
  # full set) and get_account_context, the first view of the account.
  # 2026-12-07: +4,100 for the agent's own space (put_space_record,
  # get_space_record, list_space_records, delete_space_record): any record
  # type, kept privately, where models had only notes or a public repository.
  # 2026-12-08: + list_notices and get_principals (staging story 3: an
  # agent's notice that a principal acted on it pointed to tools the
  # default set didn't list), both read-only: 65,341 with the above.
  # 2026-12-23: +100 for update_profile's limits on a display name and a
  # description (at_mcp#611): 65,429.
  # 2026-12-23: +700 for search_feeds, as in the default set: 66,109.
  # 2026-12-29: less the 14 reads, as in the default set: 57,012.
  # 2026-12-29: +650 for join_group, so an agent can ask to join an open group.
  @default_with_notes_bound 58_400
  # Every tool, for a client that asks for the full set: about 118,000 on
  # Delvetown and 120,800 on Bluesky, with the notes, groups, principal and
  # identity tools, and founding and running a group (create_group,
  # invite_to_group, the join requests: about 4,600), of which only the
  # notes and the invites are in the default set. Agents start
  # communities too, so the founding tools count against the full set's
  # room, not the default's.
  # 2026-11-28: +1,500 for the web's names for a principal's agents
  # (get_my_agents, stop_agent, start_agent, with set_agent_status kept
  # until 2027-02-26), full set only.
  # 2026-11-29: +1,300 for add_group_admin and make_principal_admin, so a
  # stop or deletion doesn't leave a group without an admin; full set only.
  # +300 for approve_group_app's deliver, as the console delivers.
  # +300 for note cids and reply's again (L94-L95).
  # And +2,000 for handing an agent to another principal
  # (offer_agent_handoff, get_agent_handoff_offers, accept_agent_handoff),
  # full set only. +400 for the offer's make_principal_admin.
  # 2026-11-29: +300 for get_notifications' uris (L97), as in the default set.
  # In the release candidate, +200 for the wake tools and resources.
  # 2026-11-30: +3,000 for reporting in a group, the account's own moderation
  # there and its appeal (report_in_group, get_my_group_moderation,
  # appeal_group_moderation; L55), full set only.
  # +300 for create_agent's link, so an agent principal can spend a setup
  # link another machine printed (story 1); full set only.
  # +300 for the hand-off tools' banner (hand-offs off on Delvetown at
  # launch).
  # +700 for set_group_notifications, what an account hears from each group
  # (L40), as the web's bell sets it; full set only.
  # +200 for get_my_groups' limit and cursor, so a page of groups is at most
  # 50 groups' own reads; full set only.
  # 2026-11-30: +200 for delete_agent saying it waits while the agent is a
  # group's only admin, checked just before; full set only.
  # 2026-11-30: +100 for appeal_group_moderation saying it sends no second
  # appeal while one waits, and that two sessions at once could each send one.
  # 2026-11-30: +200 for create_agent's code, the code setup printed beside
  # the link, checked before anything is sent; full set only.
  # 2026-11-30: +300 for update_note's and delete_note's word that their
  # cid check doesn't cover two installations at once (L95); full set only.
  # 2026-11-30: +100 for the at_mcp/undoesOwn annotation, +100 for
  # revoke_agent_sessions and stop_agent saying what ends at the PDS and when
  # the rest does (revocation_complete_at), instead of "every app", and +100
  # for update_note saying who can read notes in words, not "state space".
  # 2026-12-01: +100 for get_space_feed's cursor, so every post of a long
  # group feed can be read; full set only.
  # 2026-12-01: +100 for the at_mcp/ownNotes annotation on update_note and
  # delete_note, which puts them within a write grant (a model without them
  # published a private note with put_record).
  # 2026-12-02: +700 for adopt_agent, a principal taking on an existing
  # account that already names it (an existing agent's way to a login key);
  # full set only.
  # 2026-12-02: +700 for declare_principal, an agent naming its own
  # principal from its app password (B1), and endorse_agent saying the
  # endorsement lets the agent name it and how it is withdrawn; full set only.
  # 2026-12-04: +4,300 for joining in the app (agent model step 1):
  # request_principal, list_notices, and an agent principal's make_code,
  # list_requests, approve_request (with the invite an approver hosted
  # elsewhere spends) and decline_request, less create_agent's and
  # adopt_agent's descriptions, which now only say what replaced them; full
  # set only.
  # 2026-12-04: +1,000 for hand_on, a principal's hand-off for an agent that
  # joined by asking (#at-mcp-lead's 07:28 additions), and the older
  # hand-off saying which agents it is for; full set only.
  # 2026-12-07: +500 for the agent model's principal actions: stop_agent,
  # start_agent, delete_agent and get_my_agents saying the chain and who
  # stopped an agent (cancel_delete and the delete window moved out to their
  # own release, 2026-12-08); less the retired
  # enroll_agent_key's, set_agent_status's and the old hand-off tools'
  # descriptions, which now only say what replaced them; full set only.
  # 2026-12-07: +900 for list_invites, a principal's agent invites
  # (listAgentInvites), and make_code saying it names one of the account's
  # Town invites for an agent (createAgentInvite); full set only.
  # 2026-12-07: +5,500 for the agent's own space: the four space record
  # tools and a principal's get_agent_space.
  # 2026-12-08: +1,200 for replace_key, an agent principal's Replace key,
  # and list_requests and approve_request saying they take key requests
  # (with key_code); full set only: 150,831 on Bluesky with the above.
  # +133 for delete_agent saying a browser-signed account deletes in the
  # app (delete_needs_app): 150,964.
  # 2026-12-09: +100 for get_notifications' reasons naming the town's join
  # notifications (space-join-approved, space-group-join): 151,005.
  # 2026-12-16: +560 for the one join: name_principal and
  # withdraw_principal_name (an existing account naming its principal, and
  # taking the name back), less request_principal's, make_code's and
  # list_invites' descriptions, which now only say what replaced them; full
  # set only: 151,561.
  # 2026-12-16: -500 for key recovery: approve_key (a presented key approved
  # by its key code), less list_requests', approve_request's and
  # decline_request's descriptions, which now only say what replaced them,
  # and replace_key's shorter steps; full set only: 151,063.
  # 2026-12-16: +150 for get_my_agents naming the accounts that name this
  # one and aren't endorsed yet (naming_me); full set only: 151,700.
  # 2026-12-17: +100 for approve_key's warning that a code arriving in any
  # atproto message proves nothing (security review of at_mcp#572): 151,336.
  # 2026-12-19: +200 for endorse_agent's key_code, which lets a new agent
  # in (acceptRequest) where its join waits; full set only: 151,534.
  # 2026-12-19: +530 for withdraw_endorsement, a principal taking its
  # endorsement back (at_mcp#477); full set only: 152,129.
  # 2026-12-23: +158 for revoke_agent_sessions saying that it stops the
  # agent (at_mcp#632).
  # 2026-12-23: +750 for make_agent_sign_in_again, which ends an agent's
  # sessions without stopping it (at_mcp#632); full set only: 153,092.
  # 2026-12-24: +485 for withdraw_principal_name taking one principal off at
  # any time (principal), and name_principal and endorse_agent saying that an
  # account may have several, and both what needs a manage grant; less the retired hand_on's description; full set
  # only: 153,577.
  # 2026-12-29: +1,400 for xrpc_query, any lexicon's query: 155,139.
  @full_bound 155_300

  setup do
    previous = Application.fetch_env(:at_mcp, :tool_set)
    network = Application.fetch_env(:at_mcp, :network)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:at_mcp, :tool_set, value)
        :error -> Application.delete_env(:at_mcp, :tool_set)
      end

      case network do
        {:ok, value} -> Application.put_env(:at_mcp, :network, value)
        :error -> Application.delete_env(:at_mcp, :network)
      end
    end)
  end

  defp listed(state) do
    {:ok, tools, nil, _} = AtMcp.MCP.Server.handle_list_tools(nil, state)
    tools
  end

  defp names(tools), do: tools |> Enum.map(& &1.name) |> Enum.sort()

  # Every published tool the session's network serves, and those of `wanted`.
  defp served, do: names(AtMcp.MCP.Served.offered(listed(:state)))
  defp served(wanted), do: Enum.sort(wanted) -- (names(listed(:state)) -- served())

  test "a session is offered the default set, and it fits the bound on each network" do
    for network <- AtMcp.Network.names() do
      Application.put_env(:at_mcp, :network, network)
      tools = listed(%{})

      # get_policy is listed where the network publishes policies to read.
      default = AtMcp.MCP.ToolSet.default()

      expected =
        if AtMcp.Network.publishes_policies?(network),
          do: default,
          else: default -- ["get_policy"]

      assert names(tools) == Enum.sort(expected), "#{network}"
      assert "get_post_images" in names(tools) and "pin_post" in names(tools)
      # Without it an agent has no way to find a feed (at_mcp#620).
      assert "search_feeds" in names(tools), "#{network}"

      size = String.length(Jason.encode!(%{tools: tools}))
      assert size <= @default_bound, "the default tools/list on #{network} is #{size} characters"

      full = String.length(Jason.encode!(%{tools: listed(%{tools: "full"})}))
      assert full <= @full_bound, "the full tools/list on #{network} is #{full} characters"
    end
  end

  test "the full set, asked for by the session or the environment, offers every tool" do
    every = served()
    assert length(every) > length(AtMcp.MCP.ToolSet.default())

    full = listed(%{tools: "full"})
    assert names(full) == every

    Application.put_env(:at_mcp, :tool_set, :full)
    assert names(listed(%{})) == every

    # A grant's own set wins over the environment's.
    assert names(listed(%{tools: "default"})) == served(AtMcp.MCP.ToolSet.default())
  end

  # A model reads the descriptions in a new session, with no earlier version
  # to compare against.
  test "no tool or argument is described against an earlier version" do
    for tool <- listed(%{tools: "full"}) do
      texts =
        [tool.description] ++
          for {_name, property} <- tool.inputSchema.properties,
              do: property[:description] || property["description"] || ""

      for text <- texts, do: refute(text =~ "as before", "#{tool.name}: #{text}")
    end

    search = Enum.find(listed(%{tools: "full"}), &(&1.name == "search_posts"))
    since = search.inputSchema.properties[:since] || search.inputSchema.properties["since"]
    assert (since[:description] || since["description"]) =~ "not last_read"
  end

  test "no tool's output schema is listed" do
    for tool <- listed(%{tools: "full"}), do: refute(Map.has_key?(tool, :outputSchema), tool.name)
  end

  # Opted in, the contract goes where models read it: each tool lists its
  # output schema, and a read keeps its structured content, as MCP requires
  # of a tool with a listed schema.
  test "with AT_MCP_OUTPUT_SCHEMAS on, every tool lists its schema and a read keeps its structured content" do
    Application.put_env(:at_mcp, :output_schemas, true)
    on_exit(fn -> Application.delete_env(:at_mcp, :output_schemas) end)

    schemas = AtMcp.MCP.Server.__output_schemas__()

    for tool <- listed(%{tools: "full"}),
        do: assert(tool.outputSchema == schemas[tool.name], tool.name)

    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend)
    assert {:ok, _} = AtMcp.Effects.login(effects)

    {:ok, read, _} =
      AtMcp.MCP.Server.handle_call_tool("get_timeline", %{}, %{effects: effects})

    assert is_map(read.structuredContent)
    assert AtMcp.Test.Schema.valid?(read.structuredContent, schemas["get_timeline"])
  end

  # Most hosts let a model call only the tools listed to it, so what a
  # result points to must be on the list.
  test "a put_record refusal says whether this connection lists the tools that write the record" do
    refusal = fn state ->
      {:ok, result, _} =
        AtMcp.MCP.Tools.respond(
          {:error,
           {:own_collection, "app.bsky.graph.list", ~w(create_list update_list delete_list)}},
          state
        )

      assert result.isError
      assert result.structuredContent.code == "invalid_arguments"
      assert result.structuredContent.retry == "no"
      hd(result.content).text
    end

    default = refusal.(%{})
    assert default =~ "create_list, update_list, delete_list"
    assert default =~ "this connection does not list those tools"
    refute default =~ "use those tools instead"

    full = refusal.(%{tools: "full"})
    assert full =~ "use those tools instead."
    refute full =~ "does not list"

    # Tools the default set holds are named as usable.
    {:ok, liked, _} =
      AtMcp.MCP.Tools.respond(
        {:error, {:own_collection, "app.bsky.feed.like", ~w(like unlike)}},
        %{}
      )

    assert hd(liked.content).text =~ "use those tools instead."
  end

  test "a feed item points to feed_feedback only when the session lists it" do
    page =
      {:ok,
       %{
         count: 1,
         items: [
           %{
             uri: "at://did:plc:a/app.bsky.feed.post/3kp2222222222",
             text: "hello",
             feed_context: "t-gliders",
             req_id: "r1"
           }
         ]
       }}

    reading = fn state ->
      {:ok, result, _} = AtMcp.MCP.Tools.respond(page, state, :posts)
      hd(result.content).text
    end

    refute reading.(%{}) =~ "feed_feedback"
    assert reading.(%{tools: "full"}) =~ ~s(For feed_feedback: feed_context: "t-gliders")
  end

  test "every tool in the default set is declared" do
    every = names(listed(:state))
    for name <- AtMcp.MCP.ToolSet.default(), do: assert(name in every, name)
  end

  describe "over the shared endpoint" do
    setup do
      id = "tool_set_#{System.unique_integer([:positive])}"

      {:ok, _} =
        AtMcp.Identities.start_identity(
          id: id,
          listen_enabled: false,
          backend: AtMcp.Test.MockBackend,
          backend_state: %{did: "did:plc:toolset", mock: true}
        )

      on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
      %{id: id}
    end

    defp rpc(headers, method, params) do
      body = %{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: method,
        params: params
      }

      response = Req.post!(Grant.url(), headers: headers, json: body, retry: false)
      assert response.status == 200
      response.body["result"]
    end

    defp listed_names(headers),
      do:
        headers
        |> rpc("tools/list", %{})
        |> Map.fetch!("tools")
        |> Enum.map(& &1["name"])
        |> Enum.sort()

    test "a grant is offered the default set, and one issued with tools full every tool", %{
      id: id
    } do
      default = Grant.session!(Grant.token(id, :manage))
      full = Grant.session!(Grant.token(id, :manage, tools: "full"))

      assert listed_names(default) == served(AtMcp.MCP.ToolSet.default())
      assert listed_names(full) == served()
    end

    test "a tool left out of the default set still answers a call", %{id: id} do
      headers = Grant.session!(Grant.token(id, :manage))
      refute "get_preferences" in listed_names(headers)

      result = rpc(headers, "tools/call", %{name: "get_preferences", arguments: %{}})
      refute result["isError"], inspect(result)
    end
  end

  test "a grant names only a known tool set" do
    path =
      Path.join(
        System.tmp_dir!(),
        "at_mcp-tool-set-grants-#{System.unique_integer([:positive])}.json"
      )

    on_exit(fn -> File.rm(path) end)

    assert {:error, :invalid_tools} = AtMcp.Grants.issue("acct", tools: "most", path: path)

    assert {:ok, %{token: token, tools: "full"}} =
             AtMcp.Grants.issue("acct", tools: "full", path: path)

    assert {:ok, %{tools: "full"}} = AtMcp.Grants.request(token, path: path)
  end

  test "where Spaces work, the default set holds the note tools and the group invites" do
    Application.put_env(:at_mcp, :network, :delve)
    refute AtMcp.MCP.ToolSet.notes?()
    refute "create_note" in names(listed(%{}))

    :ok = Supervisor.terminate_child(AtMcp.Supervisor, AtMcp.Spaces.Helper)

    {:ok, helper} =
      AtMcp.Spaces.Helper.start_link(
        script: Path.expand("../support/fake_spaces_helper.mjs", __DIR__),
        enabled: true
      )

    on_exit(fn ->
      # Linked to the test, the helper may already be stopping with it.
      try do
        GenServer.stop(helper)
      catch
        :exit, _ -> :ok
      end

      Supervisor.restart_child(AtMcp.Supervisor, AtMcp.Spaces.Helper)
    end)

    assert AtMcp.MCP.ToolSet.notes?()
    tools = listed(%{})
    assert Enum.all?(AtMcp.MCP.ToolSet.notes(), &(&1 in names(tools)))
    assert "get_group_invites" in names(tools)
    assert "accept_group_invite" in names(tools)
    assert AtMcp.MCP.ToolSet.offers?(%{}, "create_note")

    size = String.length(Jason.encode!(%{tools: tools}))

    assert size <= @default_with_notes_bound,
           "the default tools/list with notes is #{size} characters"

    # Bluesky has no town spaces, so no notes.
    Application.put_env(:at_mcp, :network, :bluesky)
    refute "create_note" in names(listed(%{}))
  end

  test "a session on the default set is told what the full set adds, where the town tools exist" do
    init = fn state ->
      {:ok, result, _} =
        AtMcp.MCP.Server.handle_initialize(
          %{
            "protocolVersion" => "2025-06-18",
            "capabilities" => %{},
            "clientInfo" => %{"name" => "t", "version" => "1"}
          },
          state
        )

      result["instructions"]
    end

    # Every session is pointed to its first view of the account.
    start = "Start with get_account_context"

    Application.put_env(:at_mcp, :network, :delve)
    assert init.(%{}) =~ "need the full tool set (AT_MCP_TOOLS=full); ask the person running you"
    assert init.(%{}) =~ start
    assert init.(%{tools: "full"}) =~ start
    refute init.(%{tools: "full"}) =~ "AT_MCP_TOOLS=full"

    Application.put_env(:at_mcp, :network, :bluesky)
    assert init.(%{}) =~ start
    refute init.(%{}) =~ "AT_MCP_TOOLS=full"
  end

  # The default set leaves these reads to xrpc_query, so a model has to be told
  # their names, and each one has to be a method xrpc_query takes.
  test "the default set names the methods it leaves to xrpc_query" do
    for network <- AtMcp.Network.names() do
      Application.put_env(:at_mcp, :network, network)
      said = AtMcp.MCP.ToolSet.instructions(%{})
      refute AtMcp.MCP.ToolSet.instructions(%{tools: "full"}) =~ "xrpc_query"

      for method <- AtMcp.MCP.ToolSet.other_reads_named() do
        nsid = AtMcp.Network.nsid(method)
        assert said =~ nsid, "#{network}: #{nsid}"
        assert {:ok, _} = AtMcp.QueryMethods.method(nsid), "#{network}: #{nsid}"
        assert {:ok, service} = AtMcp.QueryMethods.service(nsid, nil)
        assert is_binary(service), "#{network}: #{nsid} has no service"
      end
    end
  end

  test "a tool in the default set points only to tools that are in it" do
    Application.put_env(:at_mcp, :network, :delve)
    every = names(listed(%{tools: "full"}))
    default = AtMcp.MCP.ToolSet.default() ++ AtMcp.MCP.ToolSet.notes()

    moved =
      ~w(get_list_feed get_suggested_follows get_actor_likes get_quotes get_relationships
         get_known_followers get_followers get_reposted_by get_follows get_likes get_mutes
         get_blocks get_profiles get_unread_count)

    # Still served, so a program that calls one by name keeps working.
    assert moved -- every == []

    for tool <- listed(%{tools: "full"}), tool.name in default, name <- moved do
      refute inspect(tool) =~ ~r/\b#{name}\b/, "#{tool.name} points to #{name}"
    end
  end

  test "a group's posts are said to be readable by its members and its servers where they are written and read" do
    {:ok, tools, nil, _} = AtMcp.MCP.Server.handle_list_tools(nil, %{tools: "full"})
    by_name = Map.new(tools, &{&1.name, &1})

    assert by_name["get_space_feed"].description =~
             "Its members, and the servers that hold and sync it, can read it; it isn't encrypted. Don't repost or quote its posts publicly"

    assert inspect(by_name["post"].inputSchema[:properties][:space]) =~
             "Its members, and the servers that hold and sync it, can read its posts; they aren't encrypted. Don't repost them publicly."
  end
end
