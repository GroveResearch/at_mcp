defmodule AtMcp.HostedReviewTest do
  @moduledoc """
  Review of the hosted-agent mode (feat/agent-state). Each test states the
  behaviour a network endpoint needs and fails on 80fd18d.
  """
  use ExUnit.Case, async: false
  alias AtMcp.MCP.GrantAttempts

  # A grant's scope bounds what its holder can do. approve_app_sign_in lets
  # the holder sign an outside app in as the account with any scope the app
  # asks for (transition:generic, rpc: agent control, ...), so a `write`
  # grant would hand out more than `write`. The guide recommends `write` for
  # a hosted platform.
  test "approving an app's sign-in needs a manage grant" do
    refute AtMcp.Grants.permits_scope?(:write, "approve_app_sign_in")
    refute AtMcp.Grants.permits_scope?(:read, "approve_app_sign_in")
  end

  # approve_group_app signs an app in as the group, with the caller's own
  # permissions there: a delegation a write grant mustn't make.
  test "approving an app's sign-in as a group needs a manage grant" do
    refute AtMcp.Grants.permits_scope?(:write, "approve_group_app")
    refute AtMcp.Grants.permits_scope?(:read, "approve_group_app")
    assert AtMcp.Grants.permits_scope?(:manage, "approve_group_app")
  end

  # Each makes or vouches for an identity, or decides who a group holds:
  # what a write grant handed to a model mustn't decide alone.
  test "making agents and deciding a group's members needs a manage grant" do
    for tool <-
          ~w(make_code approve_request approve_key decline_request hand_on endorse_agent withdraw_endorsement create_group invite_to_group approve_join_request) do
      refute AtMcp.Grants.permits_scope?(:write, tool), tool
      assert AtMcp.Grants.permits_scope?(:manage, tool), tool
    end

    # Joining, accepting an invite and confirming a membership are the
    # account's own steps, and stay with write; so is asking someone to be
    # its principal, which they and its other principals decide.
    for tool <- ~w(join_group accept_group_invite confirm_group_membership request_principal) do
      assert AtMcp.Grants.permits_scope?(:write, tool), tool
    end
  end

  # The records each tool beyond a write grant writes in this account's
  # repository. put_record and delete_record need only write, so they must
  # refuse every one of these collections, or a write grant reaches past
  # its tier through them.
  @repo_writes %{
    "block" => [:block],
    "unblock" => [:block],
    "block_list" => [:list_block],
    "unblock_list" => [:list_block],
    "delete_list" => [:list, :list_item],
    "remove_from_list" => [:list_item],
    "delete_post" => [:post],
    "delete_starter_pack" => [:starter_pack],
    "detach_quote" => [:postgate],
    "reattach_quote" => [:postgate],
    "hide_reply" => [:threadgate],
    "unhide_reply" => [:threadgate],
    "endorse_agent" => [:endorsement],
    "withdraw_endorsement" => [:endorsement],
    # This account's endorsement of the agent, where the PDS didn't write it.
    "accept_agent_handoff" => [:endorsement],
    "set_preference" => [:content_visibility, :notification_declaration],
    "set_status" => [:status],
    "unfollow" => [:follow],
    "unlike" => [:like],
    "unrepost" => [:repost],
    "unpin_post" => [:profile]
  }

  # Tools beyond write that write no record in this account's repository:
  # they call a service (account, preferences, a group host) or write in a
  # Spaces space.
  # create_agent, adopt_agent, make_code, approve_request and decline_request
  # are retired: they refuse and write nothing. hand_on writes in an agent
  # inbox. replace_key and approve_key call the agent's PDS (replaceKey,
  # approveKey), which changes the agent's key.
  @no_repo_record ~w(add_group_admin adopt_agent create_agent make_code approve_request approve_key decline_request hand_on offer_agent_handoff approve_app_sign_in approve_group_app approve_join_request
    create_group delete_agent delete_draft delete_note delete_record deny_join_request
    enroll_agent_key invite_to_group leave_group make_agent_sign_in_again mute mute_list mute_thread mute_word
    remove_group_member replace_key revoke_agent_sessions set_agent_status set_label_visibility
    set_notification_setting start_agent stop_agent subscribe_labeler subscribe_to_activity
    unbookmark unmute unmute_list unmute_thread unmute_word unsave_feed unsubscribe_labeler
    update_note)

  test "put_record and delete_record refuse every collection a tool beyond write writes" do
    beyond_write =
      for {tool, scope} <- AtMcp.Grants.tool_scopes(),
          scope != :write and scope != :read,
          do: tool

    # A new tool beyond write is placed in one list or the other, so this
    # test sees what it writes.
    unplaced = Enum.sort(beyond_write -- (Map.keys(@repo_writes) ++ @no_repo_record))
    assert unplaced == [], "say what these write: #{inspect(unplaced)}"

    for {tool, kinds} <- @repo_writes, kind <- kinds do
      collection = AtMcp.Network.collection(kind)

      assert {:error, {:own_collection, ^collection, _}} =
               AtMcp.Effects.put_record(nil, collection, nil, %{}),
             "#{tool}: #{collection}"

      assert {:error, {:own_collection, ^collection, _}} =
               AtMcp.Effects.delete_record(nil, collection, "self"),
             "#{tool}: #{collection}"
    end
  end

  # Hosted agent platforms share egress addresses. Anyone else sending from
  # the same address (another tenant) can present 10 bad grants a minute and
  # keep a valid grant from that address refused. Grants are 256-bit random,
  # so refusing a valid one buys nothing against guessing.
  test "failed presentations by others from the same address don't refuse a valid grant" do
    Application.put_env(:at_mcp, :grant_failures_per_minute, 3)
    on_exit(fn -> Application.delete_env(:at_mcp, :grant_failures_per_minute) end)

    # In the grants file the endpoint reads (the installation's own): a grant
    # anywhere else is no grant to it.
    {:ok, good} = AtMcp.Grants.issue("nobody-here")
    on_exit(fn -> AtMcp.Grants.revoke(good.token) end)

    shared = "198.51.100.#{rem(System.unique_integer([:positive]), 250) + 1}"
    for _ <- 1..3, do: GrantAttempts.failed(shared)

    conn =
      Plug.Test.conn(
        :post,
        "/mcp",
        Jason.encode!(%{
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: %{name: "identity_status", arguments: %{}}
        })
      )
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> Plug.Conn.put_req_header("x-forwarded-for", shared)
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> good.token)
      |> AtMcp.MCP.HTTP.call(AtMcp.MCP.HTTP.init(effects: :unused, port: 4499))

    refute conn.status == 429
    # Served: past the grant, to the account (which isn't running here).
    assert Jason.decode!(conn.resp_body)["result"]["structuredContent"]["code"] ==
             "account_unavailable"
  end
end
