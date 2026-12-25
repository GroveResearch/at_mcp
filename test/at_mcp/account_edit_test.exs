defmodule AtMcp.AccountEditTest do
  use ExUnit.Case, async: true
  alias AtMcp.{AccountConfig, AccountSetup}
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "accounts.json")

    account = %{
      "id" => "owner",
      "did" => "did:plc:owner",
      "handle" => "old.test",
      "password" => "old-secret",
      "service" => "https://old.example"
    }

    {:ok, _} = AccountConfig.add(path, account)
    %{path: path, account: account}
  end

  # Asked for, the usage is printed and the command ends normally (exit 0),
  # never as the usage error.
  test "--help prints the usage and isn't an error" do
    for args <- [["--help"], ["-h"], ["help"]] do
      out = ExUnit.CaptureIO.capture_io(fn -> assert :ok = AccountSetup.main(args) end)
      assert out =~ "Usage: at_mcp-accounts"
    end
  end

  test "credential update verifies the saved DID and redacts output", %{
    path: path
  } do
    assert {:ok, result} =
             AccountSetup.execute(["--file", path, "update", "owner"],
               password: fn -> "new-secret" end,
               login: fn "old.test", "new-secret", [service: "https://old.example"] ->
                 {:ok, %{did: "did:plc:owner", handle: "renamed.test"}}
               end
             )

    assert {:ok, [saved]} = AccountConfig.load(path)
    assert saved["password"] == "new-secret"
    assert saved["handle"] == "renamed.test"
    assert result.next =~ "running service is unchanged"
    refute Jason.encode!(result) =~ "secret"
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
  end

  test "wrong identity and failed authentication leave bytes unchanged", %{
    path: path,
    account: account
  } do
    {:ok, _} =
      AccountConfig.add(path, %{account | "id" => "other", "did" => "did:plc:other"})

    before = File.read!(path)

    for {login, expected} <- [
          {fn _, _, _ -> {:ok, %{did: "did:plc:impostor"}} end, :account_identity_changed},
          {fn _, _, _ -> {:error, %{password: "new-secret"}} end, :authentication_failed}
        ] do
      assert {:error, ^expected} =
               AccountSetup.execute(["--file", path, "update", "owner"],
                 password: fn -> "new-secret" end,
                 login: login
               )

      assert File.read!(path) == before
    end
  end

  test "explicit PDS changes retain account identity", %{path: path} do
    assert {:ok, _} =
             AccountSetup.execute(
               ["--file", path, "update", "owner", "--service", "https://new.example"],
               password: fn -> "new-secret" end,
               login: fn _, _, [service: "https://new.example"] ->
                 {:ok, %{did: "did:plc:owner"}}
               end
             )

    assert {:ok, [saved]} = AccountConfig.load(path)
    assert saved["service"] == "https://new.example"
  end

  # A grant names an account. One left behind for a removed account is a
  # credential that starts working again the moment the name is reused.
  test "removing an account revokes the grants that name it", %{path: path} do
    grants = AtMcp.Grants.path_for(path)
    {:ok, kept} = AtMcp.Grants.issue("other", scope: :read, path: grants)
    {:ok, _} = AtMcp.Grants.issue("owner", scope: :manage, path: grants)
    {:ok, _} = AtMcp.Grants.issue("owner", scope: :read, path: grants)

    assert {:ok, %{grants_revoked: 2}} = AccountSetup.execute(["--file", path, "remove", "owner"])

    assert {:ok, remaining} = AtMcp.Grants.list(path: grants)
    assert Enum.map(remaining, & &1.account) == ["other"]
    assert Enum.map(remaining, & &1.id) == [kept.id]
  end

  # The grants go first: when they can't be revoked, the account stays, so
  # the command can be run again and no grant outlives its account.
  test "remove takes nothing away while its grants can't be revoked", %{path: path} do
    grants = AtMcp.Grants.path_for(path)
    {:ok, issued} = AtMcp.Grants.issue("owner", scope: :manage, path: grants)
    before = File.read!(path)
    remove = fn -> AccountSetup.execute(["--file", path, "remove", "owner"]) end

    {:ok, held} = AtMcp.NativeLock.flock(grants <> ".lock", wait: false, monitor_owner: false)

    assert {:error, {:grants_not_revoked, "owner", ^grants, :config_busy, false} = why} =
             remove.()

    assert AccountSetup.said(why) =~ "nothing was removed here"
    assert AccountSetup.said(why) =~ "Run the same command again."
    assert File.read!(path) == before
    assert {:ok, [%{id: id}]} = AtMcp.Grants.list(path: grants)
    assert id == issued.id
    AtMcp.NativeLock.unflock(held)

    # A grants file that can't be read isn't one without grants.
    kept = File.read!(grants)
    File.write!(grants, "damaged")
    assert {:error, {:grants_not_revoked, _, _, :config_corrupt, _} = why} = remove.()
    assert AccountSetup.said(why) =~ "Fix that file"
    assert File.read!(path) == before
    File.write!(grants, kept)

    assert {:ok, %{grants_revoked: 1}} = remove.()
    assert {:ok, []} = AtMcp.Grants.list(path: grants)
    assert {:ok, []} = AccountConfig.load(path)
  end

  test "no grant is issued for an account being removed at that moment", %{
    path: path,
    account: account
  } do
    grants = AtMcp.Grants.path_for(path)
    # As `connection` does it, with the entry it read before.
    issue = fn -> AtMcp.Grants.issue("owner", path: grants, for: {path, account}) end
    assert {:ok, _} = issue.()

    # Between the grants and the entry, the grants file is locked.
    between = fn count ->
      assert {:error, :config_busy} = issue.()
      {count, AccountConfig.remove(path, "owner")}
    end

    assert {:ok, {1, {:ok, _}}} =
             AtMcp.Grants.revoke_account("owner", path: grants, then: between)

    # After it, the entry read before is gone, or is another account's.
    assert {:error, :not_found} = issue.()
    {:ok, _} = AccountConfig.add(path, %{account | "did" => "did:plc:another"})
    assert {:error, :account_replaced} = issue.()
    assert {:ok, []} = AtMcp.Grants.list(path: grants)
  end

  # The two commands take part in that: nothing else can show it, since no
  # test can stop a command between its steps.
  test "connection names the entry it read, and remove takes the entry under the grants' lock",
       %{path: path} do
    for call <- [{AtMcp.Grants, :issue, 2}, {AtMcp.Grants, :revoke_account, 2}],
        do: :erlang.trace_pattern(call, true, [])

    on_exit(fn -> :erlang.trace_pattern({AtMcp.Grants, :_, :_}, false, []) end)

    run = fn args ->
      task =
        Task.async(fn ->
          receive do
            :go -> AccountSetup.execute(["--file", path | args])
          end
        end)

      :erlang.trace(task.pid, true, [:call])
      send(task.pid, :go)
      Task.await(task)
    end

    assert {:ok, _} = run.(["connection", "owner"])
    assert_receive {:trace, _, :call, {_, :issue, ["owner", opts]}}
    assert {^path, %{"id" => "owner", "did" => "did:plc:" <> _}} = opts[:for]

    assert {:ok, %{grants_revoked: 1}} = run.(["remove", "owner"])
    assert_receive {:trace, _, :call, {_, :revoke_account, ["owner", opts]}}
    assert is_function(opts[:then], 1)
  end

  test "remove with the accounts file busy keeps the account, and the command can be run again",
       %{path: path} do
    grants = AtMcp.Grants.path_for(path)
    {:ok, _} = AtMcp.Grants.issue("owner", path: grants)

    # The accounts file is busy: the grants are revoked, the entry stays.
    {:ok, held} = AtMcp.NativeLock.flock(path <> ".lock", wait: false, monitor_owner: false)

    assert {:error, {:entry_not_removed, "owner", :config_busy, false} = why} =
             AccountSetup.execute(["--file", path, "remove", "owner"])

    assert AccountSetup.said(why) =~ "owner's grants are revoked, but its entry couldn't be"
    AtMcp.NativeLock.unflock(held)
    assert {:ok, [_]} = AccountConfig.load(path)
    assert {:ok, []} = AtMcp.Grants.list(path: grants)

    assert {:ok, %{grants_revoked: 0}} = AccountSetup.execute(["--file", path, "remove", "owner"])
  end

  # `--file` names a configuration that is not the running installation's, so
  # the grant it issues must not land in the running installation's file.
  test "a grant follows the accounts file it was issued against", %{path: path} do
    assert {:ok, result} = AccountSetup.execute(["--file", path, "connection", "owner"])
    assert [%{name: "authorization", value: "Bearer " <> token} | _] = result.mcp.headers

    assert {:ok, [grant]} = AtMcp.Grants.list(path: AtMcp.Grants.path_for(path))
    assert grant.account == "owner"
    refute File.exists?(AtMcp.Grants.path())
    assert AtMcp.Grants.resolve(token) == {:error, :unknown_grant}
  end

  test "remove deletes only selected config and never claims runtime or PDS revocation", %{
    path: path,
    account: account
  } do
    {:ok, _} =
      AccountConfig.add(path, %{account | "id" => "other", "did" => "did:plc:other"})

    assert {:ok, result} = AccountSetup.execute(["--file", path, "remove", "owner"])
    assert result.removed
    assert result.next =~ "running service is unchanged"
    assert result.next =~ "does not revoke"
    refute Jason.encode!(result) =~ "old-secret"
    assert {:ok, [%{"id" => "other"}]} = AccountConfig.load(path)
    before = File.read!(path)
    assert {:error, :not_found} = AccountSetup.execute(["--file", path, "remove", "owner"])
    assert File.read!(path) == before
  end

  # The account's OAuth session is revoked too, and the result says whether
  # its server confirmed it, never assumed.
  test "remove revokes the account's sign-in session and says whether that worked", %{
    path: path,
    account: account
  } do
    me = self()

    assert {:ok, result} =
             AccountSetup.execute(["--file", path, "remove", "owner"],
               logout: fn did ->
                 send(me, {:logout, did})
                 {:ok, %{"did" => did, "held" => false, "revoked" => true}}
               end
             )

    assert_received {:logout, "did:plc:owner"}
    assert result.session_revoked
    assert result.next =~ "was revoked at its server"

    for answer <- [
          {:ok, %{"did" => "did:plc:owner", "held" => false, "revoked" => false}},
          {:error, :spaces_unavailable}
        ] do
      {:ok, _} = AccountConfig.add(path, account)

      assert {:ok, result} =
               AccountSetup.execute(["--file", path, "remove", "owner"],
                 logout: fn _ -> answer end
               )

      refute result.session_revoked
      assert result.next =~ "was not revoked at its server"
      assert {:ok, []} = AccountConfig.load(path)
    end

    # The helper couldn't check the revoke: never said to have worked.
    {:ok, _} = AccountConfig.add(path, account)

    assert {:ok, result} =
             AccountSetup.execute(["--file", path, "remove", "owner"],
               logout: fn did ->
                 {:ok, %{"did" => did, "held" => false, "revoked" => "unknown"}}
               end
             )

    assert result.session_revoked == "unknown"
    assert result.next =~ "couldn't be checked"
    refute result.next =~ "was revoked"
  end

  test "low-level replacement cannot rename or rebind a saved account", %{
    path: path,
    account: account
  } do
    before = File.read!(path)

    for replacement <- [%{account | "did" => "did:plc:other"}, %{account | "id" => "other"}] do
      assert {:error, :account_identity_changed} =
               AccountConfig.update(path, "owner", replacement)

      assert File.read!(path) == before
    end

    assert {:error, :not_found} = AccountConfig.update(path, "missing", account)
  end

  test "update and remove retain private-file and contention checks", %{
    path: path,
    account: account
  } do
    {:ok, lock} = AtMcp.NativeLock.flock(path <> ".lock", wait: false, monitor_owner: false)

    try do
      assert {:error, :config_busy} = AccountConfig.update(path, "owner", account)
      assert {:error, :config_busy} = AccountConfig.remove(path, "owner")
    after
      AtMcp.NativeLock.unflock(lock)
    end

    File.chmod!(path, 0o644)
    assert {:error, :config_insecure} = AccountConfig.update(path, "owner", account)
    assert {:error, :config_insecure} = AccountConfig.remove(path, "owner")
  end
end
