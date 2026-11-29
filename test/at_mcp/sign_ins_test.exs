defmodule AtMcp.SignInsTest do
  use ExUnit.Case, async: false

  alias AtMcp.Spaces.SignIns

  setup do
    dir = Path.join(System.tmp_dir!(), "at_mcp-sign-ins-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :sign_ins_path, Path.join(dir, "oauth-sign-ins.json"))

    on_exit(fn ->
      Application.delete_env(:at_mcp, :sign_ins_path)
      File.rm_rf!(dir)
    end)

    %{path: Path.join(dir, "accounts.json")}
  end

  defp add_elsewhere(path) do
    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "add", "remote", "--handle", "remote.example"],
        password: fn -> "private-password" end,
        login: fn handle, _password, _opts -> {:ok, %{did: "did:plc:remote", handle: handle}} end
      )
  end

  # A loopback client's session lasts two weeks, and with no key at_mcp
  # can't renew it alone: the end is said plainly, and from two days
  # before it on, every Spaces result says to sign in again.
  test "a browser sign-in ends two weeks after it was made, and is said to need renewing from two days before" do
    at = ~U[2026-11-29 10:00:00Z]
    until = SignIns.record("did:plc:remote", "remote.example", at)
    assert until == ~U[2026-12-13 10:00:00Z]

    assert %{status: "active"} = SignIns.status("did:plc:remote", ~U[2026-12-11 09:59:59Z])
    assert SignIns.notice("did:plc:remote", ~U[2026-12-11 09:59:59Z]) == nil

    assert %{status: "renew_soon", until: "2026-12-13T10:00:00Z"} =
             SignIns.status("did:plc:remote", ~U[2026-12-11 10:00:00Z])

    assert SignIns.notice("did:plc:remote", ~U[2026-12-11 10:00:00Z]) ==
             "Sign-in for @remote.example ends 2026-12-13 10:00 UTC; run at_mcp-accounts login @remote.example."

    assert %{status: "ended"} = SignIns.status("did:plc:remote", ~U[2026-12-13 10:00:00Z])

    assert SignIns.notice("did:plc:remote", ~U[2026-12-14 00:00:00Z]) =~
             "ended 2026-12-13 10:00 UTC"

    assert SignIns.status("did:plc:other") == nil
    assert File.stat!(SignIns.path()).mode |> Bitwise.band(0o777) == 0o600
  end

  test "login signs an app-password account in through a browser and says when it ends", %{
    path: path
  } do
    add_elsewhere(path)
    owner = self()

    sign_in = fn account ->
      send(owner, {:sign_in, account["did"], account["handle"]})
      {:ok, %{"did" => "did:plc:remote"}}
    end

    assert {:ok, %{signed_in: true, until: until, message: message}} =
             AtMcp.AccountSetup.execute(["--file", path, "login", "@remote.example"],
               browser_sign_in: sign_in
             )

    assert_received {:sign_in, "did:plc:remote", "remote.example"}
    assert message =~ "Signed in. This sign-in lasts until "
    assert message =~ "; run the same command again before then."
    assert %{until: ^until, status: "active"} = SignIns.status("did:plc:remote")

    # By its name too; a sign-in that comes back as another account saves
    # nothing.
    assert {:error, :account_identity_changed} =
             AtMcp.AccountSetup.execute(["--file", path, "login", "remote"],
               browser_sign_in: fn _ -> {:ok, %{"did" => "did:plc:someone-else"}} end,
               sign_out: fn did -> send(owner, {:signed_out, did}) end
             )

    # The session it made is let go.
    assert_received {:signed_out, "did:plc:someone-else"}

    assert {:error, :not_found} =
             AtMcp.AccountSetup.execute(["--file", path, "login", "nobody"],
               browser_sign_in: sign_in
             )
  end

  test "an account with a login key signs in with it, not in a browser", %{path: path} do
    key = Path.join(Path.dirname(path), "agent-key.json")
    File.write!(key, "{}")
    File.chmod!(key, 0o600)

    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "add-agent", "helper", "--did", "did:plc:agent", "--key-file", key],
        key_login: fn _, _ ->
          {:ok, %{did: "did:plc:agent", service: "https://pds.test", handle: "agent.test"}}
        end
      )

    assert {:error, :signs_in_with_key} =
             AtMcp.AccountSetup.execute(["--file", path, "login", "helper"],
               browser_sign_in: fn _ -> flunk("no browser sign-in for a key account") end
             )
  end

  # Not a refresh error deep in a pass: what it needs, and the command.
  test "an app-password account with no OAuth session is told what Spaces need, and how" do
    session = %ProtoRune.Atproto.Session{did: "did:plc:remote", handle: "remote.example"}

    helper_said =
      AtMcp.Effects.Failure.new(:auth_refused,
        detail: "no_session",
        message: "no OAuth session is held for did:plc:remote"
      )

    assert %AtMcp.Effects.Failure{detail: :sign_in_needed, message: message} =
             AtMcp.Spaces.sign_in_needed(session, helper_said)

    assert message ==
             "Groups, notes and the invite inbox need an OAuth sign-in for @remote.example; it signs in here with an app password. Run at_mcp-accounts login @remote.example on this installation."

    # Its sign-in ended: said so, with when.
    SignIns.record("did:plc:remote", "remote.example", ~U[2026-01-01 00:00:00Z])

    assert %AtMcp.Effects.Failure{detail: :sign_in_ended, message: ended} =
             AtMcp.Spaces.sign_in_needed(session, helper_said)

    assert ended =~ "its sign-in ended at 2026-01-15T00:00:00Z"
  end

  test "every Spaces tool result carries the notice from two days before the end; others don't" do
    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend)
    assert {:ok, _} = AtMcp.Effects.login(effects)
    state = %{effects: effects}
    did = AtMcp.Effects.session_did(effects)
    SignIns.record(did, "mock.test", DateTime.add(DateTime.utc_now(), -13 * 86_400, :second))

    {:ok, groups, ^state} = AtMcp.MCP.Server.handle_call_tool("get_my_groups", %{}, state)
    assert List.last(groups.content).text =~ "Sign-in for @mock.test ends "

    {:ok, status, ^state} = AtMcp.MCP.Server.handle_call_tool("identity_status", %{}, state)
    refute Enum.any?(status.content, &(&1.text =~ "Sign-in for"))
    assert %{"status" => "renew_soon"} = status.structuredContent["oauth_sign_in"]
  end
end
