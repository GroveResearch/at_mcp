defmodule AtMcp.DuplicateReplyTest do
  use ExUnit.Case, async: false

  # Two sessions, two wakes or a retried handler: the duplicate answer is the
  # failure people see. A second reply by this account to the same post is
  # asked first, before a write slot is taken.
  setup do
    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend)
    assert {:ok, _} = AtMcp.Effects.login(effects)
    on_exit(fn -> Application.delete_env(:at_mcp, :mock_thread_replies) end)
    %{effects: effects, did: AtMcp.Effects.account_did(effects)}
  end

  @parent "at://did:plc:alice/app.bsky.feed.post/3kabcdefghij2"

  test "a second reply to the same post is refused, naming the first, unless again", ctx do
    mine = "at://#{ctx.did}/app.bsky.feed.post/mine"

    Application.put_env(:at_mcp, :mock_thread_replies, [
      %{uri: "at://did:plc:bob/app.bsky.feed.post/b", author_did: "did:plc:bob"},
      %{uri: mine, author_did: ctx.did}
    ])

    assert {:error, %AtMcp.Effects.Failure{detail: :already_replied, message: message}} =
             AtMcp.Effects.reply(ctx.effects, @parent, "again?", [])

    assert message =~ mine
    # Offered to operators, not in text the model reads.
    refute message =~ "again"

    assert {:ok, _} = AtMcp.Effects.reply(ctx.effects, @parent, "on purpose", again: true)
  end

  test "a post this account hasn't replied to takes the reply", ctx do
    Application.put_env(:at_mcp, :mock_thread_replies, [
      %{uri: "at://did:plc:bob/app.bsky.feed.post/b", author_did: "did:plc:bob"}
    ])

    assert {:ok, _} = AtMcp.Effects.reply(ctx.effects, @parent, "first", [])
  end
end
