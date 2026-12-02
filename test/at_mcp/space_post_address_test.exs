defmodule AtMcp.SpacePostAddressTest do
  @moduledoc """
  A group post tool given a post address that isn't well formed (#408) says
  so itself, before anything is sent: never the server's raw error.

  Each refusal is at_mcp's own words, given before the call reaches the
  backend: a call that reached it would answer as the backend does.
  """
  use ExUnit.Case, async: false

  @good "at:space/did:plc:group/town.delve.space.feed/general/did:plc:friend/town.delve.feed.post/3k1"

  @bad [
    {"at:space/did:plc:group/town.delve.space.feed/general/did:plc:friend/town.delve.feed.post/!!bad",
     "its record key !!bad isn't a valid record key"},
    {"at:space/did:plc:group/town.delve.space.feed/general/friend/town.delve.feed.post/3k1",
     "its author friend isn't a DID"},
    {"at:space/did:plc:group/town.delve.space.feed/general/did:plc:friend/not a collection/3k1",
     "its collection not a collection isn't an NSID"},
    {"at:space/group/town.delve.space.feed/general/did:plc:friend/town.delve.feed.post/3k1",
     "its group group isn't a DID"},
    {"at:space/did:plc:group/town.delve.space.feed/general",
     "it doesn't name a record in a space"}
  ]

  test "the address check takes a well-formed post address and names what's wrong with one that isn't" do
    assert :ok = AtMcp.Spaces.post_address(@good, "uri")

    for {uri, why} <- @bad do
      assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
               AtMcp.Spaces.post_address(uri, "uri")

      assert message =~ "uri isn't a valid post address (#{why})"
      assert message =~ "Nothing was sent."
    end
  end

  test "reply, like, repost, delete_post and report_in_group refuse a malformed address without a request" do
    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend)
    assert {:ok, _} = AtMcp.Effects.login(effects)

    for {uri, why} <- @bad do
      calls = [
        {"reply", fn -> AtMcp.Effects.reply(effects, uri, "hello") end, "uri"},
        {"like", fn -> AtMcp.Effects.like(effects, uri) end, "uri"},
        {"repost", fn -> AtMcp.Effects.repost(effects, uri) end, "uri"},
        {"delete_post", fn -> AtMcp.Effects.delete_post(effects, uri) end, "uri"},
        {"report_in_group",
         fn ->
           AtMcp.Effects.spaces(effects, :report_in_group, [
             "did:plc:group",
             uri,
             "spam",
             nil,
             nil
           ])
         end, "subject"}
      ]

      # A space alone isn't a record: report_in_group says that in its own
      # words (the reports tests), so it is checked only for a record's parts.
      calls =
        if why == "it doesn't name a record in a space",
          do: Enum.reject(calls, &(elem(&1, 0) == "report_in_group")),
          else: calls

      for {tool, call, field} <- calls do
        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
                 call.(),
               "#{tool} #{uri}"

        assert message =~ "#{field} isn't a valid post address (#{why})", "#{tool}"
      end
    end

    # What the agent reads: at_mcp's own refusal, saying the request must change.
    {:error, failure} = AtMcp.Effects.like(effects, elem(hd(@bad), 0))

    assert {:ok, %{isError: true, structuredContent: structured, content: [%{text: text}]},
            :state} = AtMcp.MCP.Tools.respond({:error, failure}, :state)

    assert text =~ "isn't a valid post address"
    refute text =~ "the account's service answered"
    assert structured.retry != "now"
  end
end
