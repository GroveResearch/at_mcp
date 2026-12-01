defmodule AtMcp.MCP.PrincipalNameKeptTest do
  # The state folder's binding file is set per test.
  use ExUnit.Case, async: false

  alias AtMcp.MCP.PrincipalName
  alias AtMcp.Spaces.StateHome

  @agent "did:plc:agentkeptfixtureaaaaaaaa"
  @principal "did:plc:principalkeptfixturebbb"
  @doc_with_pds %{
    "alsoKnownAs" => ["at://maya.test"],
    "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => "https://pds.test"}]
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "principal-kept-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :state_home_path, Path.join(dir, "agent-state-spaces.json"))

    on_exit(fn ->
      Application.delete_env(:at_mcp, :state_home_path)
      :persistent_term.erase({PrincipalName, @principal})
      File.rm_rf!(dir)
    end)

    :ok = StateHome.bind(@agent, @principal)
    :ok
  end

  defp resolving(answer) do
    fn
      "https://pds.test/xrpc/com.atproto.identity.resolveHandle?" <> _ -> answer
      _url -> {:ok, @doc_with_pds}
    end
  end

  # agent_paused is said when the principal's account is deactivated, and a
  # deactivated account's handle doesn't resolve (HandleNotFound): the handle
  # verified while it was active still names them.
  test "a principal whose handle no longer resolves is named by the handle verified before" do
    assert PrincipalName.named(@agent, @principal, resolving({:ok, %{"did" => @principal}})) ==
             {:verified, "maya.test"}

    assert StateHome.principal_handle(@agent, @principal) == "maya.test"

    :persistent_term.erase({PrincipalName, @principal})

    assert {:kept, "maya.test", at} =
             PrincipalName.named(@agent, @principal, resolving({:error, {:http, 400}}))

    assert {:ok, _, _} = DateTime.from_iso8601(at)
  end

  test "never verified, it isn't named; nor once the agent is bound to another principal" do
    assert PrincipalName.named(@agent, @principal, resolving({:error, {:http, 400}})) == nil

    :persistent_term.erase({PrincipalName, @principal})
    PrincipalName.named(@agent, @principal, resolving({:ok, %{"did" => @principal}}))
    assert StateHome.principal_handle(@agent, @principal) == "maya.test"

    :ok = StateHome.bind(@agent, "did:plc:someoneelseprincipalccc")
    assert StateHome.principal_handle(@agent, @principal) == nil
  end

  # A handle claimed but resolving to someone else is never kept.
  test "a claimed handle that resolves to someone else isn't kept" do
    PrincipalName.named(@agent, @principal, resolving({:ok, %{"did" => "did:plc:someoneelse"}}))
    assert StateHome.principal_handle(@agent, @principal) == nil
  end

  # The time kept is when the handle was last verified: a fresh verification
  # moves it, an answer from the 10-minute cache doesn't.
  test "the kept time is the last verification, not the first, and not a cached answer" do
    ok = resolving({:ok, %{"did" => @principal}})
    PrincipalName.named(@agent, @principal, ok)
    {_, first} = StateHome.principal_handle_kept(@agent, @principal)

    Process.sleep(1100)
    PrincipalName.named(@agent, @principal, ok)
    assert {_, ^first} = StateHome.principal_handle_kept(@agent, @principal)

    :persistent_term.erase({PrincipalName, @principal})
    PrincipalName.named(@agent, @principal, ok)
    {_, last} = StateHome.principal_handle_kept(@agent, @principal)
    assert last > first
  end

  # One principal, several agents (each agent's binding is confirmed at
  # boot, one lookup serves them all): each agent keeps the handle, with
  # the time of that one verification.
  test "every agent of one principal keeps the handle, from one verification" do
    other = "did:plc:agentkeptfixturesecondaa"
    :ok = StateHome.bind(other, @principal)
    ok = resolving({:ok, %{"did" => @principal}})

    PrincipalName.named(@agent, @principal, ok)
    PrincipalName.named(other, @principal, ok)

    assert {"maya.test", at} = StateHome.principal_handle_kept(@agent, @principal)
    assert {"maya.test", ^at} = StateHome.principal_handle_kept(other, @principal)

    :persistent_term.erase({PrincipalName, @principal})

    assert {:kept, "maya.test", ^at} =
             PrincipalName.named(other, @principal, resolving({:error, {:http, 400}}))
  end
end
