defmodule AtMcp.DuplicateReplyTest do
  use ExUnit.Case, async: false

  # Two sessions, two wakes or a retried handler: the duplicate answer is the
  # failure people see. A second reply by this account to the same post is
  # asked first, before a write slot is taken.
  setup do
    AtMcp.RecentReplies.clear()
    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend)
    assert {:ok, _} = AtMcp.Effects.login(effects)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :mock_thread_replies)
      Application.delete_env(:at_mcp, :mock_write_outcome_unknown)
    end)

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

  test "a reply sent here is refused again before the thread shows it", ctx do
    # Two sessions answered one mention a moment
    # apart, both before the app server had indexed either reply.
    Application.put_env(:at_mcp, :mock_thread_replies, [])
    parent = "at://did:plc:alice/app.bsky.feed.post/3kunindexed2a"

    assert {:ok, _} = AtMcp.Effects.reply(ctx.effects, parent, "first", [])

    assert {:error, %AtMcp.Effects.Failure{detail: :already_replied, message: message}} =
             AtMcp.Effects.reply(ctx.effects, parent, "second session", [])

    assert message =~ "already replied"
    refute message =~ "again"

    assert {:ok, _} = AtMcp.Effects.reply(ctx.effects, parent, "on purpose", again: true)
  end

  test "a reply whose outcome is unknown may have gone out: the next is refused until again",
       ctx do
    Application.put_env(:at_mcp, :mock_thread_replies, [])
    Application.put_env(:at_mcp, :mock_write_outcome_unknown, true)
    parent = "at://did:plc:alice/app.bsky.feed.post/3kunknown2aaa"

    assert {:error, {:write_outcome_unknown, _}} =
             AtMcp.Effects.reply(ctx.effects, parent, "first", [])

    Application.delete_env(:at_mcp, :mock_write_outcome_unknown)

    assert {:error, %AtMcp.Effects.Failure{detail: :maybe_replied, message: message}} =
             AtMcp.Effects.reply(ctx.effects, parent, "retry", [])

    assert message ==
             "A reply to this may already have gone out; nothing was sent now. Check the thread: if it shows no reply from this account, you may send it with again: true."

    assert {:ok, _} = AtMcp.Effects.reply(ctx.effects, parent, "on purpose", again: true)
  end

  test "a reply in a group's space is remembered too, and again: true passes it", ctx do
    Application.put_env(:at_mcp, :mock_thread_replies, [])

    parent =
      "at:space/did:plc:group/town.delve.space.feed/general/did:plc:bob/town.delve.feed.post/3kabc"

    assert {:ok, _} = AtMcp.Effects.reply(ctx.effects, parent, "first", [])

    assert {:error, %AtMcp.Effects.Failure{detail: :already_replied}} =
             AtMcp.Effects.reply(ctx.effects, parent, "second session", [])

    assert {:ok, _} = AtMcp.Effects.reply(ctx.effects, parent, "on purpose", again: true)
  end

  test "a reply refused for sure is forgotten; one whose call raised stays a maybe", ctx do
    Application.put_env(:at_mcp, :mock_thread_replies, [])
    parent = "at://did:plc:alice/app.bsky.feed.post/3krefused2aaa"

    # Refused for sure: nothing went out, so the next reply goes ahead.
    Application.put_env(:at_mcp, :mock_write_outcome_unknown, :refused)
    assert {:error, _} = AtMcp.Effects.reply(ctx.effects, parent, "first", [])
    assert AtMcp.RecentReplies.get(ctx.did, parent) == nil

    # The call raised mid-send: it may have gone out.
    Application.put_env(:at_mcp, :mock_write_outcome_unknown, :raise)

    assert {:error, {:write_outcome_unknown, _}} =
             AtMcp.Effects.reply(ctx.effects, parent, "second", [])

    Application.delete_env(:at_mcp, :mock_write_outcome_unknown)

    assert {:error, %AtMcp.Effects.Failure{detail: :maybe_replied}} =
             AtMcp.Effects.reply(ctx.effects, parent, "third", [])

    # A deliberate reply again: true, refused for sure, puts back what was
    # there (the maybe), rather than forgetting it.
    Application.put_env(:at_mcp, :mock_write_outcome_unknown, :refused)
    assert {:error, _} = AtMcp.Effects.reply(ctx.effects, parent, "again, refused", again: true)
    Application.delete_env(:at_mcp, :mock_write_outcome_unknown)
    assert {:maybe, _} = AtMcp.RecentReplies.get(ctx.did, parent)

    # Sent with again: the maybe becomes its URI.
    assert {:ok, _} = AtMcp.Effects.reply(ctx.effects, parent, "on purpose", again: true)
    assert {uri, _} = AtMcp.RecentReplies.get(ctx.did, parent)
    assert is_binary(uri)
  end
end
