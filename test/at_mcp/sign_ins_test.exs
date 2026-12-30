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
             "Sign-in for @remote.example ends 2026-12-13 10:00 UTC; run at_mcp-accounts add remote --handle remote.example (with its app password; it isn't in this installation's accounts file yet, and login needs it there), then at_mcp-accounts login remote."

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
               browser_sign_in: fn _ -> {:ok, %{"did" => "did:plc:someone-else"}} end
             )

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

  # For a script that can't hold a prompt open: --begin prints the link, and
  # --finish --address-stdin, in another process, takes the address the
  # browser ended on. The helper keeps the sign-in's state between them
  # (spaces_helper's own tests); here, what at_mcp-accounts asks of it and
  # says, and that the address, a secret, is never said back.
  describe "login in two steps" do
    setup %{path: path} do
      add_elsewhere(path)
      log = Path.join(System.tmp_dir!(), "fake-log-#{System.unique_integer([:positive])}")
      fixture = Path.join(System.tmp_dir!(), "fake-fixture-#{System.unique_integer([:positive])}")
      System.put_env("FAKE_LOG", log)
      System.put_env("FAKE_FIXTURE", fixture)

      on_exit(fn ->
        System.delete_env("FAKE_LOG")
        System.delete_env("FAKE_FIXTURE")
        File.rm(log)
        File.rm(fixture)
      end)

      helper = [
        script: Path.expand("../support/fake_spaces_helper.mjs", __DIR__),
        enabled: true,
        state_dir: Path.join(System.tmp_dir!(), "two-step-#{System.unique_integer([:positive])}")
      ]

      calls = fn ->
        log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      end

      %{helper: helper, calls: calls, fixture: fixture}
    end

    test "--begin prints the link and asks the helper to keep the sign-in for another process",
         %{path: path, helper: helper, calls: calls} do
      assert {:ok, %{url: url, expires_at: expires_at, next: next}} =
               AtMcp.AccountSetup.execute(["--file", path, "login", "remote", "--begin"],
                 helper_opts: helper
               )

      assert url =~ "https://pds.invalid/oauth/authorize"
      assert {:ok, _, _} = DateTime.from_iso8601(expires_at)
      assert next =~ "at_mcp-accounts login remote --finish --address-stdin"

      assert [%{"params" => %{"persist" => true, "did" => "did:plc:remote", "scope" => _}}] =
               Enum.filter(calls.(), &(&1["method"] == "oauth.begin"))

      # Nothing is recorded as signed in yet.
      assert SignIns.status("did:plc:remote") == nil
    end

    test "--finish --address-stdin takes the address from standard input, records the sign-in, and never says the address",
         %{path: path, helper: helper, calls: calls, fixture: fixture} do
      address = "http://127.0.0.1/callback?state=st&code=secret-code-xyz&iss=https%3A%2F%2Fpds"
      File.write!(fixture, Jason.encode!(%{signs_in_as: "did:plc:remote"}))

      assert {:ok, %{signed_in: true, until: until} = done} =
               AtMcp.AccountSetup.execute(
                 ["--file", path, "login", "remote", "--finish", "--address-stdin"],
                 helper_opts: helper,
                 address: fn -> address <> "\n" end
               )

      assert [%{"params" => %{"url" => ^address}}] =
               Enum.filter(calls.(), &(&1["method"] == "oauth.finish"))

      assert %{status: "active", until: ^until} = SignIns.status("did:plc:remote")
      refute Jason.encode!(done) =~ "secret-code-xyz"

      # Another account than the one named: nothing recorded, the address
      # not said.
      File.write!(fixture, Jason.encode!(%{signs_in_as: "did:plc:someone-else"}))

      assert {:error, :account_identity_changed} =
               AtMcp.AccountSetup.execute(
                 ["--file", path, "login", "remote", "--finish", "--address-stdin"],
                 helper_opts: helper,
                 address: fn -> address end
               )

      refute AtMcp.AccountSetup.said(:account_identity_changed) =~ "secret-code-xyz"
    end

    test "the two steps are asked for plainly: not both, --address-stdin with --finish, and an address given",
         %{path: path} do
      for args <- [
            ["login", "remote", "--begin", "--finish", "--address-stdin"],
            ["login", "remote", "--begin", "--address-stdin"]
          ] do
        assert {:error, :usage} = AtMcp.AccountSetup.execute(["--file", path | args])
      end

      assert {:error, :address_stdin_required} =
               AtMcp.AccountSetup.execute(["--file", path, "login", "remote", "--finish"])

      assert AtMcp.AccountSetup.said(:address_stdin_required) =~ "--address-stdin"

      assert {:error, :no_address} =
               AtMcp.AccountSetup.execute(
                 ["--file", path, "login", "remote", "--finish", "--address-stdin"],
                 address: fn -> "  \n" end,
                 finish_sign_in: fn _ -> flunk("nothing to finish with") end
               )

      assert {:error, :no_address} =
               AtMcp.AccountSetup.execute(
                 ["--file", path, "login", "remote", "--finish", "--address-stdin"],
                 address: fn -> :eof end,
                 finish_sign_in: fn _ -> flunk("nothing to finish with") end
               )
    end
  end

  # Not a refresh error deep in a pass: what it needs, and the command.
  test "an app-password account with no OAuth session is told what Spaces need, and how" do
    # On the town's server; its DID is read once and kept.
    base = "https://pds.test"
    :persistent_term.put({AtMcp.Spaces, :service_did, base}, "did:web:pds.test")
    on_exit(fn -> :persistent_term.erase({AtMcp.Spaces, :service_did, base}) end)

    session = %ProtoRune.Atproto.Session{
      did: "did:plc:remote",
      handle: "remote.example",
      service_url: base <> "/xrpc"
    }

    helper_said =
      AtMcp.Effects.Failure.new(:auth_refused,
        detail: "no_session",
        message: "no OAuth session is held for did:plc:remote"
      )

    assert %AtMcp.Effects.Failure{detail: :sign_in_needed, message: message} =
             AtMcp.Spaces.sign_in_needed(session, helper_said)

    # Not in the accounts file (an at_mcp-stdio account, say): login can't
    # find it, so it is added first.
    assert message ==
             "Groups, notes and the invite inbox need an OAuth session with Spaces permission for @remote.example, and it has none: it signs in here with an app password, which can't give one. Sign it in with at_mcp-accounts login: its operator runs at_mcp-accounts add remote --handle remote.example (with its app password; it isn't in this installation's accounts file yet, and login needs it there), then at_mcp-accounts login remote on this installation."

    # Where the network has agent routes (delve.town), the other way: a key
    # its principal enrolls.
    previous_network = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    try do
      assert %AtMcp.Effects.Failure{detail: :sign_in_needed, message: on_delve} =
               AtMcp.Spaces.sign_in_needed(session, helper_said)

      # A login key first, as the exact command, even for an account this
      # installation hasn't saved (at_mcp-stdio's); then the browser sign-in.
      assert on_delve =~
               "Its operator runs at_mcp-accounts own-key remote --handle remote.example --service https://pds.test on this installation"

      # Only a test copy's server is named; Delvetown's own goes without.
      town = Application.get_env(:at_mcp, :town_pds_did)
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.delve.town")

      assert SignIns.key_steps("did:plc:remote", "remote.example") ==
               "at_mcp-accounts own-key remote --handle remote.example"

      Application.put_env(:at_mcp, :town_pds_did, town)

      assert on_delve =~ "Without the main password: at_mcp-accounts add remote"

      refute on_delve =~ "adopt_agent"
    after
      if previous_network,
        do: Application.put_env(:at_mcp, :network, previous_network),
        else: Application.delete_env(:at_mcp, :network)
    end

    # The accounts file names it: login by that name.
    path = Path.join(Path.dirname(SignIns.path()), "accounts.json")

    {:ok, _} =
      AtMcp.AccountConfig.add(path, %{
        "id" => "far",
        "did" => "did:plc:remote",
        "handle" => "remote.example",
        "password" => "fixture-password",
        "service" => "https://pds.example"
      })

    previous = Application.get_env(:at_mcp, :accounts_file)
    Application.put_env(:at_mcp, :accounts_file, path)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :accounts_file, previous),
        else: Application.delete_env(:at_mcp, :accounts_file)
    end)

    assert %AtMcp.Effects.Failure{detail: :sign_in_needed, message: named} =
             AtMcp.Spaces.sign_in_needed(session, helper_said)

    assert named =~ "its operator runs at_mcp-accounts login far on this installation."
    refute named =~ "add "

    # What it says to do is the operator's sign-in, not a change to the request.
    assert {:ok, %{isError: true, structuredContent: structured, content: [%{text: text}]},
            :state} =
             AtMcp.MCP.Tools.respond(
               {:error, AtMcp.Spaces.sign_in_needed(session, helper_said)},
               :state
             )

    assert %{code: "sign_in_needed", retry: "no"} = structured
    assert text =~ "Trying again won't help until the account's operator signs it in"
    refute text =~ "Change the request"
    refute text =~ "change it"

    # Its sign-in ended: said so, with when.
    SignIns.record("did:plc:remote", "remote.example", ~U[2026-01-01 00:00:00Z])

    assert %AtMcp.Effects.Failure{detail: :sign_in_ended, message: ended} =
             AtMcp.Spaces.sign_in_needed(session, helper_said)

    assert ended =~ "its sign-in ended at 2026-01-15T00:00:00Z"
  end

  # #476: the helper lost the session (its refresh was refused) hours after
  # the sign-in, well before its end: said as lost, when and why, never as
  # an account that has none and can't get one with its app password.
  test "a session the helper lost is said as ended, with when and why, not as never had", %{
    path: path
  } do
    add_elsewhere(path)
    previous = Application.get_env(:at_mcp, :accounts_file)
    Application.put_env(:at_mcp, :accounts_file, path)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :accounts_file, previous),
        else: Application.delete_env(:at_mcp, :accounts_file)
    end)

    SignIns.record("did:plc:remote", "remote.example", DateTime.utc_now())
    session = %ProtoRune.Atproto.Session{did: "did:plc:remote", handle: "remote.example"}
    helper_said = AtMcp.Effects.Failure.new(:auth_refused, detail: "no_session", message: "none")

    lost = fn "did:plc:remote" ->
      {:ok,
       %{
         "did" => "did:plc:remote",
         "held" => false,
         "lost" => %{
           "at" => "2026-12-04T03:45:40.640Z",
           "cause" => "TokenRefreshError: Refresh token replayed"
         }
       }}
    end

    assert %AtMcp.Effects.Failure{detail: :sign_in_ended, message: said} =
             AtMcp.Spaces.sign_in_needed(session, helper_said, lost)

    assert said =~ "its session ended at 2026-12-04T03:45:40.640Z"
    assert said =~ "Refresh token replayed"
    refute said =~ "it has none"

    # Nothing lost (or the helper can't be asked): as before.
    none = fn _ -> {:ok, %{"held" => false}} end

    assert %AtMcp.Effects.Failure{detail: :sign_in_needed} =
             AtMcp.Spaces.sign_in_needed(session, helper_said, none)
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
