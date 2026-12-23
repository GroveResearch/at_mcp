defmodule AtMcp.AccountSetupTest do
  use ExUnit.Case, async: false

  setup do
    dir = Path.join(System.tmp_dir!(), "at_mcp-setup-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{path: Path.join(dir, "accounts.json")}
  end

  # The prompt itself is bin/at_mcp-accounts's (scripts/hidden_prompt_check.py).
  test "without --password-stdin a password is never read here, and nothing is saved", %{
    path: path
  } do
    add = [
      "--file",
      path,
      "add",
      "grug",
      "--handle",
      "grug.test",
      "--service",
      "https://pds.test"
    ]

    login = fn _, _, _ -> flunk("signed in without a password") end

    out =
      ExUnit.CaptureIO.capture_io("typed-secret\n", fn ->
        assert {:error, :no_hidden_prompt} = AtMcp.AccountSetup.execute(add, login: login)
        # Not read: still there for whoever reads next.
        assert IO.read(:stdio, :line) == "typed-secret\n"
      end)

    assert out == ""
    refute File.exists?(path)

    # A command that can't go ahead says that first.
    assert {:error, reason} = AtMcp.AccountSetup.execute(["--file", path, "update", "nobody"])
    assert reason != :no_hidden_prompt
  end

  test "three named accounts survive reload and produce credential-free attachments", %{
    path: path
  } do
    for name <- ["grug", "gregory", "reader"] do
      assert {:ok, %{account: account, next: next}} =
               AtMcp.AccountSetup.execute(
                 ["--file", path, "add", name, "--handle", name <> ".test"],
                 password: fn -> "private-password" end,
                 login: fn handle, "private-password", [service: "https://bsky.social"] ->
                   {:ok, %{did: "did:plc:" <> name, handle: handle}}
                 end
               )

      assert account["did"] == "did:plc:" <> name
      refute Map.has_key?(account, "password")
      # A service running on this file reloads it; one not yet running starts.
      assert next =~ "apply this file with at_mcp-accounts reload, or restart it"
      refute next =~ "Start or restart the shared service"
    end

    assert {:ok, %{accounts: accounts}} = AtMcp.AccountSetup.execute(["--file", path, "list"])
    refute Enum.any?(accounts, &Map.has_key?(&1, "mcp_port"))
    refute Jason.encode!(accounts) =~ "private-password"

    # The endpoint every identity is reached through, read off the bound
    # listener rather than from the code that generates descriptors.
    endpoint = "http://127.0.0.1:#{:ranch.get_port(:at_mcp_http)}/mcp"
    grants = AtMcp.Grants.path_for(path)

    assert {:ok, result} = AtMcp.AccountSetup.execute(["--file", path, "connection", "reader"])

    # What is printed holds no grant: the entry with it is in a 0600 file.
    assert %{
             name: "at_mcp-reader",
             type: "http",
             url: ^endpoint,
             headers: [
               %{name: "authorization", value: "Bearer <in " <> _},
               %{name: "x-at-mcp-account-did", value: "did:plc:reader"}
             ]
           } = result.mcp

    assert Bitwise.band(File.stat!(result.mcp_file).mode, 0o777) == 0o600
    reader_token = token_in(result.mcp_file, "at_mcp-reader")

    # Same URL, different identity: what distinguishes the two attachments is
    # the credential, which is the whole point of there being one endpoint.
    assert {:ok, other} = AtMcp.AccountSetup.execute(["--file", path, "connection", "grug"])
    assert other.mcp.url == endpoint
    grug_token = token_in(other.mcp_file, "at_mcp-grug")

    assert AtMcp.Grants.resolve(reader_token, path: grants) == {:ok, "reader"}
    assert AtMcp.Grants.resolve(grug_token, path: grants) == {:ok, "grug"}
    refute reader_token == grug_token

    # The token is in the descriptor and nowhere else: the file keeps a digest,
    # so a grants file somebody reads does not hand them a credential.
    refute File.read!(grants) =~ reader_token

    refute Jason.encode!(result) =~ "private-password"

    assert {:ok, stdio} =
             AtMcp.AccountSetup.execute(
               ["--file", path, "connection", "reader", "--transport", "stdio"],
               release_root: "/opt/at_mcp"
             )

    assert %{
             name: "at_mcp-reader",
             command: "/opt/at_mcp/bin/at_mcp-connect",
             args: ["--url", ^endpoint, "--did", "did:plc:reader"],
             env: %{"AT_MCP_GRANT" => "<in " <> _}
           } = stdio.mcp

    %{"mcpServers" => %{"at_mcp-reader" => %{"env" => %{"AT_MCP_GRANT" => stdio_token}}}} =
      Jason.decode!(File.read!(stdio.mcp_file))

    refute Jason.encode!(stdio) =~ stdio_token
    # Not in argv, where every process on the machine could read it.
    refute Enum.any?(stdio.mcp.args, &(&1 =~ stdio_token))
    assert AtMcp.Grants.resolve(stdio_token, path: grants) == {:ok, "reader"}

    refute Jason.encode!(stdio.mcp) =~ "private-password"

    # A program's grant can answer its reads in json without asking each time.
    assert {:ok, json} =
             AtMcp.AccountSetup.execute([
               "--file",
               path,
               "connection",
               "reader",
               "--format",
               "json"
             ])

    assert %{scope: :write, format: "json", expires_in_days: 90, id: json_id, expires_at: _} =
             json.grant

    json_token = token_in(json.mcp_file, json.mcp.name)
    assert {:ok, %{format: "json"}} = AtMcp.Grants.request(json_token, path: grants)

    # The id said is the grant's own: revoking it ends exactly that grant.
    {:ok, before} = AtMcp.Grants.list(path: grants)
    assert Enum.any?(before, &(&1.id == json_id and &1.format == "json"))

    # Every order that worked before still does (#456's review): the file
    # after the command, with = or apart; extra arguments are still usage.
    assert {:error, :usage} =
             AtMcp.AccountSetup.execute(["revoke", json_id, "other", "--file", path])

    assert {:error, :unknown_grant} =
             AtMcp.AccountSetup.execute(["revoke", "--file=#{path}", "nosuchid"])

    # An account named revoke is just a name to the other commands.
    assert {:error, :not_found} = AtMcp.AccountSetup.execute(["remove", "revoke", "--file", path])

    assert {:ok, %{revoked: true}} =
             AtMcp.AccountSetup.execute(["revoke", "--file", path, json_id])

    assert AtMcp.Grants.resolve(json_token, path: grants) == {:error, :unknown_grant}
    assert AtMcp.Grants.resolve(reader_token, path: grants) == {:ok, "reader"}

    # A stdio connection that can't be described outside a release leaves no
    # grant behind.
    {:ok, counted} = AtMcp.Grants.list(path: grants)
    previous = System.get_env("RELEASE_ROOT")
    System.delete_env("RELEASE_ROOT")

    try do
      assert {:error, :release_required} =
               AtMcp.AccountSetup.execute([
                 "--file",
                 path,
                 "connection",
                 "reader",
                 "--transport",
                 "stdio"
               ])
    after
      if previous, do: System.put_env("RELEASE_ROOT", previous)
    end

    assert AtMcp.Grants.list(path: grants) == {:ok, counted}

    assert {:error, :invalid_format} =
             AtMcp.AccountSetup.execute([
               "--file",
               path,
               "connection",
               "reader",
               "--format",
               "xml"
             ])

    # A connection's grant is write and ends in 90 days unless asked
    # otherwise; manage only on request.
    assert {:ok, plain} = AtMcp.AccountSetup.execute(["--file", path, "connection", "reader"])
    plain_token = token_in(plain.mcp_file, plain.mcp.name)
    assert {:ok, %{scope: :write}} = AtMcp.Grants.request(plain_token, path: grants)
    {:ok, listed} = AtMcp.Grants.list(path: grants)

    {:ok, ends, _} =
      DateTime.from_iso8601(List.last(listed)["expires_at"] || List.last(listed).expires_at)

    assert DateTime.diff(ends, DateTime.utc_now(), :day) in 89..90

    assert {:ok, %{grant: %{scope: :manage}}} =
             AtMcp.AccountSetup.execute([
               "--file",
               path,
               "connection",
               "reader",
               "--scope",
               "manage"
             ])

    # A client that wants every tool listed asks for the full set.
    assert {:ok, full} =
             AtMcp.AccountSetup.execute([
               "--file",
               path,
               "connection",
               "reader",
               "--tools",
               "full"
             ])

    assert %{scope: :write, tools: "full", expires_in_days: 90, id: _} = full.grant
    full_token = token_in(full.mcp_file, full.mcp.name)
    assert {:ok, %{tools: "full"}} = AtMcp.Grants.request(full_token, path: grants)

    assert {:error, :invalid_tools} =
             AtMcp.AccountSetup.execute([
               "--file",
               path,
               "connection",
               "reader",
               "--tools",
               "all"
             ])

    refute Jason.encode!(stdio.mcp) =~ path
    assert Process.whereis(AtMcp.Accounts)
    # Setup changed only configuration, not the already-running runtime.
    refute "reader" in AtMcp.Identities.list_ids()
  end

  # A release unpacked as the README says, under AT_MCP/releases beside
  # AT_MCP/current, is named through `current`: an old release's directory is
  # deleted sooner or later, and a host configuration naming it would stop
  # working.
  test "a stdio descriptor names the installation's current release", %{path: path} do
    at_mcp = Path.join(Path.dirname(path), "at_mcp")
    release = Path.join(at_mcp, "releases/at_mcp-v0.1.0-aaaaaaa")
    File.mkdir_p!(release)
    File.ln_s!("releases/at_mcp-v0.1.0-aaaaaaa", Path.join(at_mcp, "current"))

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(
               ["--file", path, "add", "reader", "--handle", "reader.test"],
               password: fn -> "private-password" end,
               login: fn handle, _, _ -> {:ok, %{did: "did:plc:reader", handle: handle}} end
             )

    connection = fn release ->
      {:ok, stdio} =
        AtMcp.AccountSetup.execute(
          ["--file", path, "connection", "reader", "--transport", "stdio"],
          release_root: release
        )

      stdio.mcp.command
    end

    assert connection.(release) == Path.join(at_mcp, "current/bin/at_mcp-connect")
    # Anywhere else, such as a build directory, the release's own path.
    assert connection.(Path.join(at_mcp, "loose")) ==
             Path.join(at_mcp, "loose/bin/at_mcp-connect")
  end

  test "failed login saves nothing and never exposes backend details", %{path: path} do
    assert {:error, :authentication_failed} =
             AtMcp.AccountSetup.execute(
               ["--file", path, "add", "alice", "--handle", "alice.test"],
               password: fn -> "private-password" end,
               login: fn _, _, _ -> {:error, %{password: "private-password"}} end
             )

    refute File.exists?(path)
  end

  test "duplicate name does not ask for another password or log in", %{path: path} do
    args = ["--file", path, "add", "alice", "--handle", "alice.test"]

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(args,
               password: fn -> "private-password" end,
               login: fn _, _, _ -> {:ok, %{did: "did:plc:alice"}} end
             )

    before = File.read!(path)

    assert {:error, :duplicate_id} =
             AtMcp.AccountSetup.execute(args,
               password: fn -> flunk("must not request credentials") end
             )

    assert File.read!(path) == before
  end

  test "named configuration keeps its own authorization and supports three accounts",
       %{path: path} do
    AtMcp.Test.Settings.put(boot_from_env: true)

    for name <- ["alice", "bob", "carol"] do
      assert {:ok, _} =
               AtMcp.AccountConfig.add(path, %{
                 "id" => name,
                 "handle" => name <> ".test",
                 "did" => "did:plc:" <> name,
                 "password" => "private-password",
                 "service" => "https://pds.example"
               })
    end

    AtMcp.Test.Settings.put(accounts_file: path)
    specs = AtMcp.Identities.env_identity_specs()
    assert Enum.map(specs, & &1[:id]) == ["alice", "bob", "carol"]
    assert Enum.all?(specs, &(&1[:expected_did] == "did:plc:" <> &1[:id]))
    refute Enum.any?(specs, &Keyword.has_key?(&1, :host_token))

    # A file that does not exist yet is an installation still being set up. A
    # file that disappeared under a running service is a different thing, and
    # reload still refuses it rather than reading it as no accounts.
    AtMcp.Test.Settings.put(accounts_file: path <> ".missing")
    assert AtMcp.Identities.env_identity_specs() == []
    assert {:error, :config_missing} = AtMcp.Identities.named_identity_specs(path <> ".missing")

    Application.put_env(:at_mcp, :boot_from_env, false)
    assert AtMcp.Identities.env_identity_specs() == []
  end

  @tag :tmp_dir
  test "an installation configured by account variables migrates itself into the accounts file",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "accounts.json")

    AtMcp.Test.Settings.put(
      env_accounts: [
        default: [
          service: "https://pds.example",
          handle: "grug.test",
          password: "app-password"
        ],
        second: [handle: "second.test", password: "app-password-2"]
      ]
    )

    login = fn handle, _password, _opts -> {:ok, %{did: "did:plc:" <> handle, handle: handle}} end
    assert :ok = AtMcp.AccountSetup.bootstrap_from_env(path, login: login)
    assert {:ok, accounts} = AtMcp.AccountConfig.load(path)

    # The ids are the ones that installation already had, so `default` still
    # names the same account. The port is the installation's one endpoint now,
    # not an account's, so it is not migrated onto either of them.
    assert Enum.map(accounts, & &1["id"]) == ["default", "second"]
    refute Enum.any?(accounts, &Map.has_key?(&1, "mcp_port"))
    assert Enum.map(accounts, & &1["did"]) == ["did:plc:grug.test", "did:plc:second.test"]
    assert Enum.map(accounts, & &1["service"]) == ["https://pds.example", "https://bsky.social"]

    # It happens once. With a file present the environment is never read again,
    # so which accounts exist cannot change underneath an installation.
    AtMcp.Test.Settings.put(env_accounts: [default: [handle: "someone.else", password: "x"]])

    assert :ok =
             AtMcp.AccountSetup.bootstrap_from_env(path,
               login: fn _, _, _ -> flunk("an existing file must not be migrated over") end
             )

    assert {:ok, ^accounts} = AtMcp.AccountConfig.load(path)
  end

  @tag :tmp_dir
  test "a migration that cannot log in leaves no half-written configuration", %{tmp_dir: dir} do
    path = Path.join(dir, "accounts.json")

    AtMcp.Test.Settings.put(
      env_accounts: [default: [handle: "grug.test", password: "wrong-password"]]
    )

    assert {:error, :authentication_failed} =
             AtMcp.AccountSetup.bootstrap_from_env(path, login: fn _, _, _ -> {:error, :nope} end)

    refute File.exists?(path)
  end

  describe "an account with a login key" do
    setup %{path: path} do
      key = Path.join(Path.dirname(path), "agent-key.json")
      File.mkdir_p!(Path.dirname(path))
      File.write!(key, "{}")
      File.chmod!(key, 0o600)
      %{key: key}
    end

    defp key_login(did, service \\ "https://pds.delve.town") do
      owner = self()

      fn asked, key_file ->
        send(owner, {:key_login, asked, key_file})
        {:ok, %{did: did, service: service, handle: "agent.test"}}
      end
    end

    test "add-agent saves a key-only account once its key has logged it in", %{
      path: path,
      key: key
    } do
      assert {:ok, %{account: account, key_file: ^key}} =
               AtMcp.AccountSetup.execute(
                 [
                   "--file",
                   path,
                   "add-agent",
                   "helper",
                   "--did",
                   "did:plc:agent",
                   "--key-file",
                   key
                 ],
                 key_login: key_login("did:plc:agent")
               )

      assert_received {:key_login, "did:plc:agent", ^key}

      assert account == %{
               "id" => "helper",
               "handle" => "agent.test",
               "did" => "did:plc:agent",
               "service" => "https://pds.delve.town"
             }

      {:ok, [saved]} = AtMcp.AccountConfig.load(path)
      assert saved["key_file"] == key
      refute Map.has_key?(saved, "password")
      assert :ok = AtMcp.AccountConfig.validate(saved)

      # The same DID under a second name is refused.
      assert {:error, :duplicate_did} =
               AtMcp.AccountSetup.execute(
                 [
                   "--file",
                   path,
                   "add-agent",
                   "again",
                   "--did",
                   "did:plc:agent",
                   "--key-file",
                   key
                 ],
                 key_login: key_login("did:plc:agent")
               )
    end

    # agents.md's worked example key, used for a join request: the code its
    # person types, over the agent's DID and the key.
    test "add-agent with a key made elsewhere prints the join request's key code", %{
      path: path,
      key: key
    } do
      File.write!(
        key,
        ~s({"kty":"EC","crv":"P-256","x":"p4T4w86vS8i6-tYjZPp71HZLMWupWnFSnMEB9Rv6mnQ","y":"J5Ik8bsz8mkglRlaOprfRPqLG53ZXSvoqXNfw69GVUo","d":"R4zwPoTpjhT1Y1lqjDydlqdwjzwdw47TVtkp0OaGPvU"})
      )

      # The worked example of agents.md J5 (delvetown-web#734) and the web's tests.
      did = "did:plc:agentexampleaaaaaaaaaaaa"

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 ["--file", path, "add-agent", "helper", "--did", did, "--key-file", key],
                 key_login: key_login(did)
               )

      did_key = "did:key:zDnaebhtjSgCXgN3uPg8pNTv5CCrxKvR3sZPYpYH3PyTqrgcb"
      assert result.login_key == did_key
      assert result.join_key_code == "DWPJ-X65Z"
      assert result.key_code =~ "Key code for a join request: DWPJ-X65Z"
      # The key-only form of the same key, for the link and code-first routes.
      assert AtMcp.Pairing.fingerprint(did_key) == "N25I-C3SN"
    end

    test "nothing is saved when the key logs in as another account, or is refused, or is missing",
         %{path: path, key: key} do
      args = ["--file", path, "add-agent", "helper", "--did", "did:plc:agent", "--key-file", key]

      assert {:error, :account_identity_changed} =
               AtMcp.AccountSetup.execute(args, key_login: key_login("did:plc:someone-else"))

      assert {:error, :key_refused} =
               AtMcp.AccountSetup.execute(args,
                 key_login: fn _, _ ->
                   {:error, AtMcp.Effects.Failure.new(:auth_refused, detail: "key_refused")}
                 end
               )

      assert {:error, :key_file_missing} =
               AtMcp.AccountSetup.execute(
                 [
                   "--file",
                   path,
                   "add-agent",
                   "helper",
                   "--did",
                   "did:plc:agent",
                   "--key-file",
                   key <> ".none"
                 ],
                 key_login: key_login("did:plc:agent")
               )

      assert {:ok, []} = AtMcp.AccountConfig.load(path)
    end

    # The stored password goes only once the key signs the account in now:
    # never leaving an account with nothing to sign in with.
    test "forget-password removes the stored app password only once the account's key signs it in",
         %{path: path, key: key} do
      {:ok, _} =
        AtMcp.AccountSetup.execute(
          ["--file", path, "add", "alice", "--handle", "alice.test"],
          password: fn -> "private-password" end,
          login: fn handle, _, _ -> {:ok, %{did: "did:plc:alice", handle: handle}} end
        )

      # No key yet: refused, nothing changed.
      assert {:error, :no_key_to_keep} =
               AtMcp.AccountSetup.execute(["--file", path, "forget-password", "alice"],
                 key_login: fn _, _ -> flunk("no key to try") end
               )

      assert AtMcp.AccountSetup.said(:no_key_to_keep) =~ "at_mcp-accounts key NAME"

      {:ok, _} =
        AtMcp.AccountSetup.execute(["--file", path, "key", "alice", "--key-file", key],
          key_login: key_login("did:plc:alice")
        )

      # A key the PDS refuses now, or that signs in as another account:
      # refused, the password kept.
      refused = fn _, _ ->
        {:error, AtMcp.Effects.Failure.new(:auth_refused, detail: "key_refused")}
      end

      assert {:error, :key_refused} =
               AtMcp.AccountSetup.execute(["--file", path, "forget-password", "alice"],
                 key_login: refused
               )

      assert {:error, :account_identity_changed} =
               AtMcp.AccountSetup.execute(["--file", path, "forget-password", "alice"],
                 key_login: key_login("did:plc:someone-else")
               )

      {:ok, [kept]} = AtMcp.AccountConfig.load(path)
      assert kept["password"] == "private-password"

      # A key that signs in: the password goes, the key stays.
      assert {:ok, %{password_forgotten: true, next: next} = done} =
               AtMcp.AccountSetup.execute(["--file", path, "forget-password", "alice"],
                 key_login: key_login("did:plc:alice")
               )

      assert_received {:key_login, "did:plc:alice", ^key}
      assert next =~ "reload"
      refute Jason.encode!(done) =~ "private-password"
      {:ok, [saved]} = AtMcp.AccountConfig.load(path)
      refute Map.has_key?(saved, "password")
      assert saved["key_file"] == key
      assert :ok = AtMcp.AccountConfig.validate(saved)

      # Again: nothing stored, nothing changed.
      assert {:ok, %{password_forgotten: false}} =
               AtMcp.AccountSetup.execute(["--file", path, "forget-password", "alice"],
                 key_login: key_login("did:plc:alice")
               )

      assert {:error, :not_found} =
               AtMcp.AccountSetup.execute(["--file", path, "forget-password", "nobody"])
    end

    test "key gives an account with an app password a login key beside it", %{
      path: path,
      key: key
    } do
      {:ok, _} =
        AtMcp.AccountSetup.execute(
          ["--file", path, "add", "alice", "--handle", "alice.test"],
          password: fn -> "private-password" end,
          login: fn handle, _, _ -> {:ok, %{did: "did:plc:alice", handle: handle}} end
        )

      assert {:ok, _} =
               AtMcp.AccountSetup.execute(["--file", path, "key", "alice", "--key-file", key],
                 key_login: key_login("did:plc:alice")
               )

      {:ok, [saved]} = AtMcp.AccountConfig.load(path)
      assert saved["key_file"] == key
      assert saved["password"] == "private-password"
    end
  end

  test "rotation-key makes an account a principal with its public rotation key, and takes nothing else",
       %{path: path} do
    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "add", "principal", "--handle", "principal.test"],
        password: fn -> "private-password" end,
        login: fn handle, _, _ -> {:ok, %{did: "did:plc:principal", handle: handle}} end
      )

    key = "did:key:zDnaeTiq1PdzvZXUaMdezchcMJQpBdH2VN4pgrrEhMCCbmwSb"

    assert {:ok, %{rotation_key: ^key, next: next}} =
             AtMcp.AccountSetup.execute([
               "--file",
               path,
               "rotation-key",
               "principal",
               "--did-key",
               key
             ])

    assert next =~ "private half"
    # The key is read when it's used, so nothing needs reloading.
    assert next =~ "needs no reload"
    refute next =~ "reload or restart"
    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["rotation_key"] == key

    # A private key, a file path or anything but a did:key is refused.
    for not_public <- [~s({"kty":"EC","d":"secret"}), "/keys/rotation.json", "did:plc:principal"] do
      assert {:error, :invalid_rotation_key} =
               AtMcp.AccountSetup.execute([
                 "--file",
                 path,
                 "rotation-key",
                 "principal",
                 "--did-key",
                 not_public
               ])
    end
  end

  # The grant in a connection file, as the agent's MCP client reads it.
  defp token_in(file, name) do
    %{"mcpServers" => %{^name => %{"headers" => %{"authorization" => "Bearer " <> token}}}} =
      Jason.decode!(File.read!(file))

    token
  end

  test "connection prints no grant, for a text or a JSON grant; --show-secret prints it", %{
    path: path
  } do
    assert {:ok, _} =
             AtMcp.AccountSetup.execute(
               ["--file", path, "add", "quiet", "--handle", "quiet.test"],
               password: fn -> "private-password" end,
               login: fn handle, _, _ -> {:ok, %{did: "did:plc:quiet", handle: handle}} end
             )

    # What main/1 prints is this result as JSON: no grant in it.
    for extra <- [[], ["--format", "json"]] do
      assert {:ok, result} =
               AtMcp.AccountSetup.execute(["--file", path, "connection", "quiet"] ++ extra)

      token = token_in(result.mcp_file, "at_mcp-quiet")
      refute Jason.encode!(result) =~ token
      assert result.secret_note =~ "--show-secret"
    end

    assert {:ok, shown} =
             AtMcp.AccountSetup.execute(["--file", path, "connection", "quiet", "--show-secret"])

    assert [%{name: "authorization", value: "Bearer " <> token} | _] = shown.mcp.headers
    assert {:ok, "quiet"} = AtMcp.Grants.resolve(token, path: AtMcp.Grants.path_for(path))
    refute Map.has_key?(shown, :mcp_file)
  end
end
