defmodule AtMcp.NodePreflightTest do
  @moduledoc """
  The Spaces helper needs Node.js 22 or later (#429). Where it can't work
  without one, that is said before anything else is done: by at_mcp-accounts
  for the commands that run the helper, by `add` on a network with Spaces,
  and by the server's start there. A build without the helper, a network
  without Spaces, or AT_MCP_SPACES=false goes on as before.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Spaces.Helper

  setup do
    dir = Path.join(System.tmp_dir!(), "node-preflight-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    network = Application.get_env(:at_mcp, :network)
    spaces = Application.get_env(:at_mcp, :spaces_enabled)

    on_exit(fn ->
      File.rm_rf!(dir)
      restore(:network, network)
      restore(:spaces_enabled, spaces)
      Application.put_env(:at_mcp, :node_preflight, false)
    end)

    %{dir: dir, path: Path.join(dir, "accounts.json")}
  end

  defp restore(key, nil), do: Application.delete_env(:at_mcp, key)
  defp restore(key, value), do: Application.put_env(:at_mcp, key, value)

  defp fake_node(dir, version) do
    path = Path.join(dir, "node-#{version}")
    File.write!(path, "#!/bin/sh\necho v#{version}\n")
    File.chmod!(path, 0o755)
    path
  end

  test "node_check says whether the node is there and new enough, and needs_node says what to do" do
    dir = Path.join(System.tmp_dir!(), "node-check-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    assert Helper.node_check(node: fake_node(dir, "22.23.5"), bundled_node: nil) == :ok
    assert Helper.node_check(node: fake_node(dir, "24.1.0"), bundled_node: nil) == :ok

    assert Helper.node_check(node: fake_node(dir, "18.19.1"), bundled_node: nil) ==
             {:error, {:old_node, "18.19.1"}}

    assert Helper.node_check(node: Path.join(dir, "none"), bundled_node: nil) ==
             {:error, :no_node}

    said = Helper.needs_node({:old_node, "18.19.1"})
    assert said =~ "needs Node.js 22 or later, and the node found is 18.19.1, too old"
    assert said =~ "AT_MCP_NODE"
    refute said =~ "AT_MCP_SPACES=false"
    assert Helper.needs_node(:no_node, true) =~ "or set AT_MCP_SPACES=false"
  end

  test "the commands that run the helper refuse up front without Node 22, and change nothing",
       %{path: path} do
    old = fn -> {:error, {:old_node, "18.19.1"}} end

    for args <- [
          ["login", "remote"],
          ["login", "remote", "--begin"],
          ["login", "remote", "--finish", "--address-stdin"],
          ["setup", "scout", "--principal", "alice.test"],
          ["repair", "scout"],
          ["key", "remote", "--key-file", "/abs/key.json"],
          ["add-agent", "scout", "--did", "did:plc:scout"],
          ["forget-password", "remote"]
        ] do
      assert {:error, {:needs_node, {:old_node, "18.19.1"}, false} = reason} =
               AtMcp.AccountSetup.execute(["--file", path | args],
                 node_check: old,
                 browser_sign_in: fn _ -> flunk("no sign-in without node") end,
                 begin_sign_in: fn _ -> flunk("no sign-in without node") end,
                 key_login: fn _, _ -> flunk("no key login without node") end
               ),
             inspect(args)

      assert AtMcp.AccountSetup.said(reason) =~ "too old"
    end

    refute File.exists?(path)
  end

  test "add asks for Node only where the network has Spaces, the helper is on and built",
       %{path: path} do
    none = fn -> {:error, :no_node} end

    login = fn handle, _, _ ->
      {:ok, %{did: "did:plc:" <> hd(String.split(handle, ".")), handle: handle}}
    end

    add = fn name, extra ->
      AtMcp.AccountSetup.execute(
        ["--file", path, "add", name, "--handle", name <> ".test"],
        [node_check: none, password: fn -> "pw" end, login: login] ++ extra
      )
    end

    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :spaces_enabled, true)

    assert {:error, {:needs_node, :no_node, true} = reason} =
             add.("alice", helper_built?: fn -> true end)

    said = AtMcp.AccountSetup.said(reason)
    assert said =~ "no node executable was found"
    assert said =~ "or set AT_MCP_SPACES=false to run without the helper"
    refute File.exists?(path)

    # A build without the helper, AT_MCP_SPACES=false, or a network without
    # Spaces: the account is saved as before.
    assert {:ok, _} = add.("bob", helper_built?: fn -> false end)
    Application.put_env(:at_mcp, :spaces_enabled, false)
    assert {:ok, _} = add.("carol", helper_built?: fn -> true end)
    Application.put_env(:at_mcp, :spaces_enabled, true)
    Application.put_env(:at_mcp, :network, :bluesky)
    assert {:ok, _} = add.("dave", helper_built?: fn -> true end)
  end

  test "the server doesn't start on a network with Spaces without Node 22, and says why" do
    Application.put_env(:at_mcp, :node_preflight, true)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :spaces_enabled, true)
    none = fn -> {:error, :no_node} end
    yes = fn -> true end

    said =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:error, {:spaces_needs_node, message}} = AtMcp.Application.spaces_node(none, yes)
        assert message =~ "Nothing was started."
      end)

    assert said =~ "needs Node.js 22 or later"
    assert said =~ "AT_MCP_SPACES=false"

    # With a node, without the helper built, with Spaces off, or on a
    # network without them: it starts.
    assert AtMcp.Application.spaces_node(fn -> :ok end, yes) == :ok
    assert AtMcp.Application.spaces_node(none, fn -> false end) == :ok
    Application.put_env(:at_mcp, :spaces_enabled, false)
    assert AtMcp.Application.spaces_node(none, yes) == :ok
    Application.put_env(:at_mcp, :spaces_enabled, true)
    Application.put_env(:at_mcp, :network, :bluesky)
    assert AtMcp.Application.spaces_node(none, yes) == :ok
  end
end
