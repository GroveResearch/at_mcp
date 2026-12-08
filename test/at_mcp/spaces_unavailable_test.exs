defmodule AtMcp.SpacesUnavailableTest do
  @moduledoc """
  Spaces are optional: with no Node, no built helper, or `AT_MCP_SPACES`
  false, the Spaces tools are refused before anything is sent, saying why,
  and the rest of AtMcp works as before.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Spaces.Helper

  setup do
    :ok = Supervisor.terminate_child(AtMcp.Supervisor, Helper)
    on_exit(fn -> {:ok, _} = Supervisor.restart_child(AtMcp.Supervisor, Helper) end)
    :ok
  end

  defp start(opts) do
    {:ok, pid} = Helper.start_link(opts)
    # The helper may exit between the check and the stop: that's stopped too.
    on_exit(fn ->
      try do
        if Process.alive?(pid), do: GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    pid
  end

  test "each reason Spaces are off is answered, and a call is refused with it" do
    for {opts, reason, says} <- [
          {[enabled: false], :disabled, "AT_MCP_SPACES is false"},
          {[enabled: true, node: "/nonexistent/node"], :no_node, "no node executable"},
          {[enabled: true, script: "/nonexistent/at_mcp-spaces.mjs"], :no_script,
           "no built Spaces helper"}
        ] do
      pid = start(opts)
      assert Helper.available() == {:error, reason}

      assert {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :spaces_unavailable} = f} =
               Helper.call("space.all", %{did: "did:plc:x", space: "at:space/did:plc:x/t/s"})

      assert f.message =~ says
      GenServer.stop(pid)
    end
  end

  # Signing in isn't a Spaces feature: an agent that signs in with its key
  # does so through the helper, so Spaces off must not cost it posting and
  # notifications. Only the helper being unable to run does.
  test "with Spaces switched off, the helper still serves sign-in, and nothing else" do
    pid = start(enabled: false, script: Path.expand("../support/fake_spaces_helper.mjs", __DIR__))
    assert Helper.available() == {:error, :disabled}
    assert Helper.can_sign_in() == :ok

    assert {:ok, %{"held" => _}} = Helper.call("oauth.status", %{did: "did:plc:x"})

    assert {:error, %AtMcp.Effects.Failure{detail: :spaces_unavailable}} =
             Helper.call("space.all", %{did: "did:plc:x", space: "at:space/did:plc:x/t/s"})

    GenServer.stop(pid)

    # A helper that can't run at all serves no sign-in either, and says why.
    start(enabled: false, node: "/nonexistent/node")
    assert {:error, :no_node} = Helper.can_sign_in()

    assert {:error, %AtMcp.Effects.Failure{detail: :spaces_unavailable}} =
             Helper.call("oauth.status", %{did: "did:plc:x"})

    assert AtMcp.Spaces.SignIns.helper_down(Helper.why(:no_node)) =~
             "can't sign in. Its operator fixes that, or gives the account an app password too"
  end

  test "a notes tool is refused as unavailable, while the account's other tools work" do
    start(enabled: false)

    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Effects.ProtoRune,
        backend_state: %ProtoRune.Atproto.Session{
          did: "did:plc:plain",
          handle: "plain.test",
          access_jwt: "a",
          refresh_jwt: "r",
          service_url: "https://pds.invalid/xrpc"
        }
      )

    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    state = %{effects: effects}
    {:ok, result, _} = AtMcp.MCP.Server.handle_call_tool("get_notes", %{}, state)
    assert result[:isError]
    assert hd(result.content).text =~ "Spaces are not available in this installation"

    {:ok, status, _} = AtMcp.MCP.Server.handle_call_tool("identity_status", %{}, state)
    refute status[:isError]
  end

  # Two switches, apart: the inbox reader is on unless set to false, the
  # member path off unless set, and neither turns the other on.
  test "the town AppView is a listed reader of new inboxes by default; the member path stays off" do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :town_inbox_reader)
      Application.delete_env(:at_mcp, :spaces_member_path)

      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    # On by default: listed, and the inbox's scope can add it; the member
    # path stays off.
    Application.delete_env(:at_mcp, :town_inbox_reader)
    Application.delete_env(:at_mcp, :spaces_member_path)
    assert AtMcp.Spaces.inbox_reader?()
    refute AtMcp.Spaces.member_path?()
    assert [reader] = AtMcp.Spaces.inbox_readers()
    assert reader =~ "did:"

    assert AtMcp.Spaces.scope_for("did:plc:x") =~
             "org.atgrp.inbox?action=read&manage=create&manage=update"

    # Set to false: an inbox has no members, and its scope can't add any.
    Application.put_env(:at_mcp, :town_inbox_reader, false)
    refute AtMcp.Spaces.inbox_reader?()
    assert AtMcp.Spaces.inbox_readers() == []
    scope = String.split(AtMcp.Spaces.scope_for("did:plc:x"), " ")
    assert "space:org.atgrp.inbox?action=read&manage=create" in scope
    refute "space:org.atgrp.inbox?action=read&manage=create&manage=update" in scope

    # The member path on doesn't list the reader.
    Application.put_env(:at_mcp, :spaces_member_path, true)
    assert AtMcp.Spaces.inbox_readers() == []

    # Off the town's network, nothing is listed.
    Application.delete_env(:at_mcp, :spaces_member_path)
    Application.delete_env(:at_mcp, :town_inbox_reader)
    Application.put_env(:at_mcp, :network, :bluesky)
    assert AtMcp.Spaces.inbox_readers() == []
  end

  test "whether a sign-in can update the inbox is read from its granted scope, in any order" do
    can = &AtMcp.Spaces.inbox_updatable?(%{scope: &1})
    assert can.("atproto space:org.atgrp.inbox?action=read&manage=create&manage=update")
    assert can.("atproto space:org.atgrp.inbox?manage=update&action=read&manage=create")
    refute can.("atproto space:org.atgrp.inbox?action=read&manage=create")
    refute can.("space:org.atgrp.members?authority=*&manage=update")
    refute can.(nil)
  end

  test "identity_status says plainly when the account is logged out" do
    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Effects.ProtoRune,
        handle: "out.test",
        password: "p",
        logged_in: false
      )

    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool("identity_status", %{}, %{effects: effects})

    status = Jason.decode!(Jason.encode!(result.structuredContent))
    assert status["logged_in"] == false
    assert status["logged_out"] =~ "This account is logged out"

    {:ok, logged_in} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:in", handle: "in.test"}
      )

    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool("identity_status", %{}, %{effects: logged_in})

    refute Map.has_key?(Jason.decode!(Jason.encode!(result.structuredContent)), "logged_out")
  end

  # Starting isn't logged out (`starting`), unless the helper can't run: then
  # an account that signs in with its key can't sign in at all, and that is
  # said, starting or not.
  test "a starting account whose helper can't run is said to be logged out, with why" do
    start(enabled: false, node: "/nonexistent/node")
    Application.put_env(:at_mcp, :mock_login_delay_ms, 500)
    on_exit(fn -> Application.delete_env(:at_mcp, :mock_login_delay_ms) end)

    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Test.MockBackend,
        handle: "key.test",
        key_file: "/nonexistent/key.json",
        expected_did: "did:plc:mock"
      )

    login = Task.async(fn -> AtMcp.Effects.login(effects) end)
    Process.sleep(100)

    assert {:ok, %{state: "starting", logged_in: false} = status} =
             AtMcp.MCP.Tools.identity_status(effects)

    assert status.logged_out =~ "can't sign in"
    refute Map.has_key?(status, :starting)
    Task.await(login)
  end

  # A release bundles Node.js (rel/node.exs); AT_MCP_NODE still wins, and a
  # build from source without one uses the PATH's.
  test "the helper runs on AT_MCP_NODE, else the bundled Node.js, else the PATH's" do
    dir = Path.join(System.tmp_dir!(), "bundled-node-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    bundled = Path.join(dir, "node")
    File.write!(bundled, "#!/bin/sh\necho v22.23.5\n")
    File.chmod!(bundled, 0o755)
    own = Path.join(dir, "own-node")
    File.write!(own, "#!/bin/sh\necho v24.0.0\n")
    File.chmod!(own, 0o755)

    assert Helper.node(bundled_node: bundled) == bundled
    assert Helper.node(bundled_node: bundled, node: own) == own
    assert Helper.node(bundled_node: nil) == System.find_executable("node")
    assert Helper.node(bundled_node: Path.join(dir, "none")) == System.find_executable("node")
  end
end
