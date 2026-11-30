defmodule AtMcp.RecentRepliesTest do
  use ExUnit.Case, async: false

  alias AtMcp.RecentReplies

  setup do
    RecentReplies.clear()
    on_exit(&RecentReplies.clear/0)
  end

  test "a reply is remembered, and one older than 15 minutes is forgotten and cleared" do
    old = System.monotonic_time(:millisecond) - 15 * 60_000 - 1

    :ets.insert(
      RecentReplies,
      {{"did:plc:a", "at://p/1"}, "at://r/1", old, "2026-01-01T00:00:00Z"}
    )

    assert RecentReplies.get("did:plc:a", "at://p/1") == nil
    assert RecentReplies.size() == 1

    :ok = RecentReplies.put("did:plc:a", "at://p/2", "at://r/2")

    assert {"at://r/2", _sent_at} = RecentReplies.get("did:plc:a", "at://p/2")
    assert RecentReplies.size() == 1
  end

  test "a reply with no URI is remembered as sent, and one whose outcome is unknown as maybe" do
    :ok = RecentReplies.put("did:plc:a", "at://p/3", nil)
    :ok = RecentReplies.put("did:plc:a", "at://p/4", :maybe)
    assert {:sent, _} = RecentReplies.get("did:plc:a", "at://p/3")
    assert {:maybe, _} = RecentReplies.get("did:plc:a", "at://p/4")
    # Another account's isn't this one's.
    assert RecentReplies.get("did:plc:b", "at://p/3") == nil
  end
end
