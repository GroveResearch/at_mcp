defmodule AtMcp.UpgradeNoticeTest do
  @moduledoc """
  `AtMcp.UpgradeNotice`: what a PDS's `town.delve.atMcp` makes at_mcp say.
  The read through describeServer, and the notice in `get_account_context`,
  are in `AtMcp.SpacesSessionTest` ("the switch").
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias AtMcp.UpgradeNotice

  @did "did:plc:upgradenoticexxxxxxxxxx"

  setup do
    Application.put_env(:at_mcp, :upgrade_notice_version, "0.4.9")
    UpgradeNotice.forget(@did)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :upgrade_notice_version)
      UpgradeNotice.forget(@did)
    end)
  end

  describe "notice/2" do
    test "older than latest: the notice, with both versions and the docs link" do
      n = UpgradeNotice.notice("0.4.9", %{"latest" => "0.5.2", "minimum" => "0.4.0"})

      assert n.message ==
               "at_mcp 0.5.2 is out; this is 0.4.9. Upgrade: #{UpgradeNotice.docs()}"

      assert n.version == "0.4.9"
      assert n.latest == "0.5.2"
      assert n.below_minimum == false
      assert n.minimum == nil
      assert n.docs =~ "docs/operations.md#upgrade"
      refute n.message =~ "stop accepting"
    end

    test "compared as versions, not as text" do
      assert %{} = UpgradeNotice.notice("0.5.9", %{"latest" => "0.5.10"})
      assert nil == UpgradeNotice.notice("0.5.10", %{"latest" => "0.5.9"})
    end

    test "equal or newer: nothing" do
      assert nil == UpgradeNotice.notice("0.5.2", %{"latest" => "0.5.2", "minimum" => "0.4.0"})
      assert nil == UpgradeNotice.notice("0.6.0", %{"latest" => "0.5.2", "minimum" => "0.4.0"})
    end

    test "older than minimum: the notice and the warning" do
      n = UpgradeNotice.notice("0.2.4", %{"latest" => "0.5.2", "minimum" => "0.4.0"})
      assert n.message =~ "at_mcp 0.5.2 is out; this is 0.2.4. Upgrade: "
      assert n.message =~ "the PDS may stop accepting this version"
      assert n.below_minimum == true
      assert n.minimum == "0.4.0"
    end

    test "no atMcp field: nothing" do
      assert nil == UpgradeNotice.notice("0.4.9", nil)
      assert nil == UpgradeNotice.notice("0.4.9", %{})
      assert nil == UpgradeNotice.notice("0.4.9", %{"minimum" => "0.5.0"})
    end

    test "a dev build says nothing" do
      assert nil ==
               UpgradeNotice.notice("0.0.0-dev", %{"latest" => "0.5.2", "minimum" => "0.4.0"})
    end

    test "malformed versions: nothing, and no crash" do
      for latest <- ["", "v0.5.2", "0.5", "latest", "0.5.2-rc.1", 5, 0.5, nil, [], %{}] do
        assert nil == UpgradeNotice.notice("0.4.9", %{"latest" => latest}),
               "latest: #{inspect(latest)}"
      end

      for own <- ["", "unknown", nil, 4] do
        assert nil == UpgradeNotice.notice(own, %{"latest" => "0.5.2"}), "own: #{inspect(own)}"
      end

      # A minimum that isn't a version adds no warning; the notice stays.
      for minimum <- ["", "zero", 1, nil, %{}] do
        n = UpgradeNotice.notice("0.2.4", %{"latest" => "0.5.2", "minimum" => minimum})
        assert n.below_minimum == false, "minimum: #{inspect(minimum)}"
        refute n.message =~ "stop accepting"
      end
    end
  end

  describe "observe/2: what a describeServer's town.delve said" do
    test "older than latest: logged once, kept for get_account_context" do
      town = %{"atMcp" => %{"latest" => "0.5.2", "minimum" => "0.4.0"}}

      log = capture_log([level: :warning], fn -> UpgradeNotice.observe(@did, town) end)
      assert log =~ "at_mcp 0.5.2 is out; this is 0.4.9. Upgrade: #{UpgradeNotice.docs()}"
      assert %{latest: "0.5.2", version: "0.4.9"} = UpgradeNotice.for_did(@did)

      # The same answer again, as at the next hourly read: no second line.
      again = capture_log([level: :warning], fn -> UpgradeNotice.observe(@did, town) end)
      refute again =~ "is out"
    end

    test "older than minimum: logged with the warning" do
      Application.put_env(:at_mcp, :upgrade_notice_version, "0.2.4")

      log =
        capture_log([level: :warning], fn ->
          UpgradeNotice.observe(@did, %{"atMcp" => %{"latest" => "0.5.2", "minimum" => "0.4.0"}})
        end)

      assert log =~ "this is 0.2.4"
      assert log =~ "the PDS may stop accepting this version"
    end

    test "up to date, no town.delve, or town.delve without atMcp: nothing kept, nothing logged" do
      Application.put_env(:at_mcp, :upgrade_notice_version, "0.5.2")

      for town <- [
            %{"atMcp" => %{"latest" => "0.5.2", "minimum" => "0.4.0"}},
            nil,
            %{"agentModel" => true, "agentFeatures" => %{"managedSpace" => true}}
          ] do
        log =
          capture_log([level: :info], fn -> assert nil == UpgradeNotice.observe(@did, town) end)

        assert log == ""
        assert nil == UpgradeNotice.for_did(@did)
      end
    end

    test "a notice goes once the PDS no longer says one" do
      capture_log(fn -> UpgradeNotice.observe(@did, %{"atMcp" => %{"latest" => "0.5.2"}}) end)
      assert %{} = UpgradeNotice.for_did(@did)
      UpgradeNotice.observe(@did, %{"agentModel" => false})
      assert nil == UpgradeNotice.for_did(@did)
    end

    test "malformed atMcp: nothing kept, nothing logged above debug, and no crash" do
      for town <- [
            %{"atMcp" => "0.5.2"},
            %{"atMcp" => nil},
            %{"atMcp" => ["0.5.2"]},
            %{"atMcp" => %{"latest" => 52}},
            %{"atMcp" => %{"latest" => "five"}},
            %{"atMcp" => %{"latest" => nil, "minimum" => "0.4.0"}},
            "town",
            42
          ] do
        log =
          capture_log([level: :info], fn -> assert nil == UpgradeNotice.observe(@did, town) end)

        assert log == "", "town: #{inspect(town)}"
        assert nil == UpgradeNotice.for_did(@did)
      end
    end
  end
end
