defmodule AtMcp.InboxTokensToldTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AtMcp.Spaces.InboxTokens

  # A pass that fails every minute (a session that can't be refreshed) is
  # logged once, in words, and again only after the same step has worked.
  test "a failing pass is logged once per run of failures, in words, per account" do
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: :warning) end)

    failure =
      AtMcp.Effects.Failure.new(:auth_refused,
        detail: "session_lost",
        message: "the OAuth session can no longer be refreshed"
      )

    log =
      capture_log([level: :info], fn ->
        for _ <- 1..3, do: InboxTokens.told("alice", :groups, {:error, failure}, "groups")
        # Another account's failure is its own.
        InboxTokens.told("bob", :groups, {:error, failure}, "groups")
        InboxTokens.told("alice", :groups, {:ok, []}, nil)
        InboxTokens.told("alice", :groups, {:error, failure}, "groups")
      end)

    said = for line <- String.split(log, "\n"), line =~ "groups: ", do: line
    assert length(said) == 3
    assert Enum.all?(said, &(&1 =~ "the OAuth session can no longer be refreshed"))
    refute log =~ "%AtMcp.Effects.Failure"
  end
end
