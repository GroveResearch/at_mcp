defmodule AtMcp.PublishingQuotaTest do
  @moduledoc """
  The write quota bounds what an account publishes: a post, a reply and a
  repost. A like, a follow and every other mutation go out with no writes left,
  and each tool's description says which of the two it is.
  """
  use ExUnit.Case, async: true

  # A quota of one, spent by a post, so every case below runs with none left.
  defp exhausted do
    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend, quota_limit: 1)

    assert {:ok, _} = AtMcp.Effects.login(effects)
    assert {:ok, _} = AtMcp.Effects.post(effects, "spends the only write")
    assert %{used: 1, limit: 1} = AtMcp.Effects.quota_status(effects)
    effects
  end

  test "a like and a follow go out with no writes left and spend nothing" do
    effects = exhausted()

    assert {:ok, %{action: :like}} =
             AtMcp.Effects.like(
               effects,
               "at://did:plc:mock/app.bsky.feed.post/3k22222222222",
               "cid"
             )

    assert {:ok, %{action: :follow}} = AtMcp.Effects.follow(effects, "alice.example")
    assert AtMcp.Effects.quota_status(effects).used == 1
  end

  test "a post, a reply and a repost are refused with no writes left" do
    effects = exhausted()

    assert {:error, {:write_quota_exhausted, _}} = AtMcp.Effects.post(effects, "one more")

    assert {:error, {:write_quota_exhausted, _}} =
             AtMcp.Effects.reply(
               effects,
               "at://did:plc:x/app.bsky.feed.post/3k22222222222",
               "one more"
             )

    assert {:error, {:write_quota_exhausted, _}} =
             AtMcp.Effects.repost(
               effects,
               "at://did:plc:x/app.bsky.feed.post/3k22222222222",
               "cid"
             )

    assert AtMcp.Effects.quota_status(effects).used == 1
  end

  test "only publishing counts" do
    assert AtMcp.Effects.publishing() ==
             [:post, :reply, :repost, :put_record, :delete_record]
  end

  # Every mutating tool, called through the MCP surface with no writes left:
  # the tools that the classification says publish are refused, the rest are
  # not, and each description carries the sentence the classification gives it.
  @arguments %{
    "create_note" => %{"text" => "remember this"},
    "update_note" => %{"rkey" => "3k3333333333n", "text" => "changed"},
    "delete_note" => %{"rkey" => "3k3333333333n"},
    "put_space_record" => %{"collection" => "com.example.plan", "record" => %{"step" => 1}},
    "delete_space_record" => %{
      "collection" => "com.example.plan",
      "rkey" => "3k3333333333n",
      "cid" => "bafy"
    },
    "accept_group_invite" => %{"group" => "did:plc:group"},
    "join_group" => %{"group" => "did:plc:group"},
    "leave_group" => %{"group" => "did:plc:group"},
    "report_in_group" => %{
      "group" => "did:plc:group",
      "subject" => "did:plc:friend",
      "reason" => "spam"
    },
    "appeal_group_moderation" => %{"group" => "did:plc:group"},
    "confirm_group_membership" => %{"group" => "did:plc:group"},
    "set_agent_status" => %{"agent" => "did:plc:agent", "status" => "active"},
    "create_group" => %{"name" => "garden", "display_name" => "Garden"},
    "invite_to_group" => %{"group" => "did:plc:group", "who" => "did:plc:friend"},
    "approve_join_request" => %{"group" => "did:plc:group", "member" => "did:plc:friend"},
    "deny_join_request" => %{"group" => "did:plc:group", "member" => "did:plc:friend"},
    "remove_group_member" => %{"group" => "did:plc:group", "member" => "did:plc:friend"},
    "add_group_admin" => %{"group" => "did:plc:group", "member" => "did:plc:friend"},
    "approve_app_sign_in" => %{"url" => "https://pds.example/oauth/authorize?request_uri=x"},
    "approve_group_app" => %{
      "request_uri" => "urn:x",
      "group" => "did:plc:group",
      "deny" => false
    },
    "create_agent" => %{"handle" => "helper.test", "invite_code" => "town-abc"},
    "adopt_agent" => %{"agent" => "did:plc:agent"},
    "request_principal" => %{"handle" => "mira.test"},
    "name_principal" => %{"handle" => "mira.test"},
    "withdraw_principal_name" => %{},
    "make_code" => %{},
    "approve_request" => %{"agent" => "did:plc:agent"},
    "approve_key" => %{"agent" => "did:plc:agent", "key_code" => "DWPJ-X65Z-KTP7-B6DR"},
    "decline_request" => %{"agent" => "did:plc:agent"},
    "hand_on" => %{"agent" => "did:plc:agent", "to" => "mira.test"},
    "enroll_agent_key" => %{"agent" => "did:plc:agent"},
    "delete_agent" => %{"agent" => "did:plc:agent", "confirm" => true},
    "replace_key" => %{"agent" => "did:plc:agent"},
    "revoke_agent_sessions" => %{"agent" => "did:plc:agent"},
    "make_agent_sign_in_again" => %{"agent" => "did:plc:agent"},
    "endorse_agent" => %{"agent" => "did:plc:agent"},
    "withdraw_endorsement" => %{"agent" => "did:plc:agent"},
    "set_group_notifications" => %{"group" => "did:plc:group", "level" => "all"},
    "stop_agent" => %{"agent" => "did:plc:agent"},
    "start_agent" => %{"agent" => "did:plc:agent"},
    "offer_agent_handoff" => %{"agent" => "did:plc:agent", "to" => "did:plc:next"},
    "accept_agent_handoff" => %{"agent" => "did:plc:agent"},
    "post" => %{"text" => "t"},
    "reply" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222", "text" => "t"},
    "like" => %{"uri" => "at://u", "cid" => "c"},
    "unlike" => %{"uri" => "at://l"},
    "repost" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222", "cid" => "c"},
    "unrepost" => %{"uri" => "at://r"},
    "follow" => %{"actor" => "alice.example"},
    "unfollow" => %{"uri" => "at://f"},
    "block" => %{"actor" => "alice.example"},
    "unblock" => %{"uri" => "at://b"},
    "mute" => %{"actor" => "alice.example"},
    "unmute" => %{"actor" => "alice.example"},
    "delete_post" => %{"uri" => "at://p"},
    "put_record" => %{"collection" => "sh.tangled.repo.issue", "record" => %{"title" => "t"}},
    "delete_record" => %{"collection" => "sh.tangled.repo.issue", "rkey" => "3k22222222222"},
    "update_profile" => %{"display_name" => "n"},
    "update_seen" => %{},
    "create_list" => %{"name" => "n", "purpose" => "curate"},
    "update_list" => %{"uri" => "at://did:plc:mock/app.bsky.graph.list/l", "name" => "n"},
    "delete_list" => %{"uri" => "at://did:plc:mock/app.bsky.graph.list/l"},
    "add_to_list" => %{"list" => "at://did:plc:mock/app.bsky.graph.list/l", "actor" => "a.test"},
    "remove_from_list" => %{
      "list" => "at://did:plc:mock/app.bsky.graph.list/l",
      "actor" => "a.test"
    },
    "create_starter_pack" => %{"name" => "n"},
    "update_starter_pack" => %{
      "uri" => "at://did:plc:mock/app.bsky.graph.starterpack/p",
      "name" => "n"
    },
    "delete_starter_pack" => %{"uri" => "at://did:plc:mock/app.bsky.graph.starterpack/p"},
    "set_list_opt_out" => %{
      "list" => "at://did:plc:x/app.bsky.graph.starterpack/p",
      "opted_out" => true
    },
    "pin_post" => %{"uri" => "at://did:plc:mock/app.bsky.feed.post/3k22222222222"},
    "unpin_post" => %{},
    "mute_thread" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222"},
    "unmute_thread" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222"},
    "bookmark" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222"},
    "unbookmark" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222"},
    "save_draft" => %{"text" => "later"},
    "delete_draft" => %{"id" => "3mockdraft"},
    "set_post_interactions" => %{"uri" => "at://did:plc:mock/app.bsky.feed.post/3k22222222222"},
    "hide_reply" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222"},
    "unhide_reply" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222"},
    "detach_quote" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222"},
    "reattach_quote" => %{"uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222"},
    "save_feed" => %{"uri" => "at://did:plc:x/app.bsky.feed.generator/f", "pinned" => true},
    "unsave_feed" => %{"uri" => "at://did:plc:x/app.bsky.feed.generator/f"},
    "set_status" => %{
      "kind" => "live",
      "url" => "https://twitch.tv/x",
      "duration_minutes" => 30
    },
    "feed_feedback" => %{
      "feed" => "at://did:plc:x/app.bsky.feed.generator/f",
      "uri" => "at://did:plc:x/app.bsky.feed.post/3k22222222222",
      "kind" => "show_less"
    },
    "set_preference" => %{"kind" => "home_feed", "hide_reposts" => true},
    "set_notification_setting" => %{"reason" => "like", "push" => false},
    "subscribe_to_activity" => %{"actor" => "alice.example", "posts" => true, "replies" => false},
    "report" => %{"subject" => "alice.example", "reason" => "spam"},
    "mute_word" => %{"value" => "spoilers"},
    "unmute_word" => %{"value" => "spoilers"},
    "mute_list" => %{"uri" => "at://did:plc:x/app.bsky.graph.list/l"},
    "unmute_list" => %{"uri" => "at://did:plc:x/app.bsky.graph.list/l"},
    "block_list" => %{"uri" => "at://did:plc:x/app.bsky.graph.list/l"},
    "unblock_list" => %{"uri" => "at://did:plc:x/app.bsky.graph.list/l"},
    "subscribe_labeler" => %{"actor" => "labeler.example"},
    "unsubscribe_labeler" => %{"actor" => "labeler.example"},
    "set_label_visibility" => %{"label" => "porn", "visibility" => "hide"}
  }

  test "every mutating tool's description and annotation say what the quota does to it" do
    {:ok, tools, nil, :state} = AtMcp.MCP.Server.handle_list_tools(nil, :state)
    writes = Enum.reject(tools, &(&1.annotations[:readOnlyHint] == true))

    assert Enum.sort(Enum.map(writes, & &1.name)) == Enum.sort(Map.keys(@arguments))

    for tool <- writes do
      counts? = AtMcp.Effects.counts_against_quota?(String.to_existing_atom(tool.name))
      sentence = AtMcp.MCP.DSL.quota_sentence(counts?)

      assert tool.description =~ sentence, "#{tool.name}: #{tool.description}"
      assert tool.annotations[:"at_mcp/publicWrite"] == counts?, tool.name
      refute Map.has_key?(tool.annotations, :"kite/publicWrite"), tool.name
    end

    assert AtMcp.MCP.DSL.quota_sentence(true) =~ "Counts against"
    assert AtMcp.MCP.DSL.quota_sentence(false) =~ "Does not count against"
  end

  test "every mutating tool is refused at no writes left exactly when it publishes" do
    effects = exhausted()
    state = %{effects: effects}

    for {name, arguments} <- @arguments do
      {:ok, result, ^state} = AtMcp.MCP.Server.handle_call_tool(name, arguments, state)

      refused? =
        result[:isError] == true and
          get_in(result, [:structuredContent, :code]) == "write_quota_exhausted"

      assert refused? == AtMcp.Effects.counts_against_quota?(String.to_atom(name)),
             "#{name}: #{inspect(result)}"
    end

    assert AtMcp.Effects.quota_status(effects).used == 1
  end
end
