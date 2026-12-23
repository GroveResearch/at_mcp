defmodule AtMcp.UpgradeNoticeTest do
  @moduledoc """
  A newer at_mcp, as the account's PDS says it (`AtMcp.UpgradeNotice`):
  read when the account's session is made or refreshed, logged once,
  and listed by `get_account_context` while the PDS says it; never shown
  after a tool call.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias AtMcp.ServerNotices
  alias AtMcp.Test.FakePDS
  alias AtMcp.UpgradeNotice

  @url "https://pds.example/xrpc"
  @describe_server "com.atproto.server.describeServer"

  defp town(latest), do: %{"atMcp" => %{"latest" => latest}}

  describe "notice/3" do
    test "older than latest: both versions, the docs link and the server that said it" do
      n = UpgradeNotice.notice("0.6.10", town("0.7.0"), @url)
      line = "at_mcp 0.7.0 is out; this is 0.6.10. Upgrade: #{UpgradeNotice.docs()}"
      assert UpgradeNotice.log_line(n) == line
      assert n.text == line <> " (for the person who runs you)"
      assert UpgradeNotice.docs() =~ "docs/operations.md#upgrade"
      assert n.host == "pds.example"
      # No route is going away.
      refute AtMcp.ServerNotice.sentence(n) =~ "deprecated"
    end

    # Older versions keep working: only a dated notice says one won't.
    test "a minimum the server names changes nothing" do
      said = put_in(town("0.7.0"), ["atMcp", "minimum"], "0.6.20")

      assert UpgradeNotice.notice("0.6.10", said, @url) ==
               UpgradeNotice.notice("0.6.10", town("0.7.0"), @url)

      assert nil == UpgradeNotice.notice("0.6.10", %{"atMcp" => %{"minimum" => "0.7.0"}}, @url)
    end

    test "compared as versions, not as text; equal or newer says nothing" do
      assert %{} = UpgradeNotice.notice("0.6.9", town("0.6.10"), @url)

      for own <- ["0.6.10", "0.6.11", "0.7.0"],
          do: assert(nil == UpgradeNotice.notice(own, town("0.6.10"), @url))
    end

    test "nothing where it can't be sure: a dev build, no field, or no version" do
      assert nil == UpgradeNotice.notice("0.0.0-dev", town("0.7.0"), @url)

      for own <- ["", "unknown", nil],
          do: assert(nil == UpgradeNotice.notice(own, town("0.7.0"), @url))

      for said <-
            [nil, "town", 42, %{}, %{"agentModel" => true}, %{"atMcp" => nil}] ++
              [%{"atMcp" => "0.7.0"}, %{"atMcp" => %{"minimum" => "0.7.0"}}] ++
              for(l <- ["", "v0.7.0", "0.7", "0.7.0-rc.1", "0.7.0+x", 7, [], %{}], do: town(l)),
          do: assert(nil == UpgradeNotice.notice("0.6.10", said, @url), inspect(said))
    end
  end

  describe "for an account" do
    setup do
      was = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)
      Application.put_env(:at_mcp, :upgrade_notice, true)
      Application.put_env(:at_mcp, :upgrade_notice_version, "0.6.10")

      on_exit(fn ->
        Application.put_env(:at_mcp, :network, was)
        Application.put_env(:at_mcp, :upgrade_notice, false)
        Application.delete_env(:at_mcp, :upgrade_notice_version)
        Application.delete_env(:at_mcp, :upgrade_notice_reread_ms)
      end)
    end

    # Each `:refused` in `drafts` has at_mcp refresh the account's session.
    defp account(describes, drafts) do
      ended = {401, %{error: "InvalidToken", message: "Invalid token"}}
      renewed = %{accessJwt: "access-2", refreshJwt: "refresh-2"}

      answer = fn town ->
        {200,
         Map.merge(%{did: "did:web:pds.test"}, if(town, do: %{"town.delve" => town}, else: %{}))}
      end

      {session, pds} =
        FakePDS.start(
          answers: %{
            @describe_server => Enum.map(describes, &if(is_tuple(&1), do: &1, else: answer.(&1))),
            AtMcp.Network.nsid("draft.getDrafts") =>
              Enum.map(drafts, &if(&1 == :refused, do: ended, else: {200, %{drafts: []}})),
            "com.atproto.server.refreshSession" =>
              {200, Map.merge(renewed, %{did: "did:plc:self", handle: "self.example"})}
          }
        )

      effects =
        start_supervised!(
          {AtMcp.Effects,
           backend: AtMcp.Effects.ProtoRune,
           backend_state: session,
           write_quota: AtMcp.Test.QuotaFixture.quota(10)},
          id: make_ref()
        )

      %{effects: effects, pds: pds, state: %{effects: effects}}
    end

    defp drafts(state) do
      {:ok, result, _} = AtMcp.MCP.Server.handle_call_tool("get_drafts", %{}, state)
      refute result[:isError], inspect(result)
      for %{text: "Server notice" <> _ = t} <- result.content, do: t
    end

    defp until(fun),
      do: assert(Enum.any?(1..150, fn _ -> fun.() or (Process.sleep(20) && false) end))

    defp listed(effects), do: Enum.map(ServerNotices.listed(effects), & &1.text)
    defp reads(pds), do: length(FakePDS.sent(pds, @describe_server))

    # The tests' own level hides `info`, the level the notice is logged at.
    setup do
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    test "read at a refresh, logged once and listed, and never shown after a tool call" do
      log =
        capture_log([level: :info], fn ->
          %{effects: effects, pds: pds, state: state} =
            account([town("0.7.0")], [:refused, :ok, :refused, :ok])

          first = drafts(state)
          until(fn -> listed(effects) != [] end)
          assert first ++ drafts(state) ++ drafts(state) == []

          # Refreshed twice within the hour: read once.
          assert length(FakePDS.sent(pds, "com.atproto.server.refreshSession")) == 2
          assert reads(pds) == 1

          {:ok, context, _} =
            AtMcp.MCP.Server.handle_call_tool("get_account_context", %{}, state)

          assert Enum.map_join(context.content, "\n", & &1.text) =~
                   ~s(Server notices in force: "at_mcp 0.7.0 is out)
        end)

      assert length(String.split(log, "at_mcp 0.7.0 is out")) == 2
      # Nothing is wrong: no warning.
      assert log =~ ~r/\[info\] at_mcp 0\.7\.0 is out/
    end

    test "a newer one takes its place, a failed read keeps it, and it goes when the PDS stops saying it" do
      Application.put_env(:at_mcp, :upgrade_notice_reread_ms, 0)

      capture_log(fn ->
        %{effects: effects, pds: pds, state: state} =
          account(
            [town("0.7.0"), {400, %{error: "Nope"}}, town("0.7.1"), nil],
            Enum.flat_map(1..4, fn _ -> [:refused, :ok] end)
          )

        drafts(state)
        until(fn -> match?(["at_mcp 0.7.0" <> _], listed(effects)) end)

        drafts(state)
        until(fn -> reads(pds) == 2 end)
        Process.sleep(100)
        assert ["at_mcp 0.7.0" <> _] = listed(effects)

        drafts(state)
        until(fn -> match?(["at_mcp 0.7.1" <> _], listed(effects)) end)

        drafts(state)
        until(fn -> listed(effects) == [] end)
      end)
    end

    test "a PDS that says nothing of at_mcp: nothing shown, listed or logged" do
      log =
        capture_log([level: :info], fn ->
          %{effects: effects, pds: pds, state: state} =
            account([%{"agentModel" => true}], [:refused, :ok])

          assert drafts(state) == []
          until(fn -> reads(pds) == 1 end)
          Process.sleep(100)
          assert listed(effects) == []
          assert drafts(state) == []
        end)

      refute log =~ "is out"
    end
  end
end
