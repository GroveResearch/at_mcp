defmodule AtMcp.AccountDeleteTest do
  # `at_mcp-accounts remove NAME --delete`: the agent account deleted at its
  # PDS with deleteSelf, over a one-off sign-in with its own login key, and
  # removed here only once its PDS answers RepoNotFound.
  # Not async: one test reads the join on the delve network (:network).
  use ExUnit.Case, async: false
  alias AtMcp.{AccountConfig, AccountSetup}
  alias AtMcp.Effects.Failure
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "accounts.json")
    key_file = Path.join(dir, "agent-key.json")
    File.write!(key_file, "{}")

    account = %{
      "id" => "scout",
      "did" => "did:plc:scout",
      "handle" => "scout.town.test",
      "service" => "https://pds.town.test",
      "key_file" => key_file
    }

    {:ok, _} = AccountConfig.add(path, account)
    %{path: path, account: account, key_file: key_file}
  end

  # A fake helper: answers each method from `answers` (a map of method to a
  # result, or a function of the params), and tells the test every call.
  defp helper(answers) do
    me = self()

    fn method, params ->
      send(me, {:helper, method, params})

      case Map.fetch(answers, method) do
        {:ok, f} when is_function(f, 1) -> f.(params)
        {:ok, answer} -> answer
        :error -> {:error, Failure.new(:refused, detail: :unexpected)}
      end
    end
  end

  @granted "atproto rpc:town.delve.agent.deleteSelf?aud=did%3Aweb%3Apds.town.test%23atproto_pds"

  defp signed_in(extra \\ %{}) do
    Map.merge(
      %{
        "oauth.loginOnce" =>
          {:ok, %{"did" => "did:plc:scout", "handle" => "once-1", "scope" => @granted}},
        "oauth.deleteSelfOnce" => {:ok, %{"deleted" => true}},
        "oauth.endOnce" => {:ok, %{"ended" => true}}
      },
      extra
    )
  end

  # The repository's state, first before anything is sent, then after.
  defp states(list) do
    {:ok, agent} = Agent.start_link(fn -> list end)

    fn _service, _did ->
      Agent.get_and_update(agent, fn
        [one] -> {one, [one]}
        [one | rest] -> {one, rest}
      end)
    end
  end

  defp deps(answers, more) do
    more ++
      [
        node_check: fn -> :ok end,
        pairing: %{helper: helper(answers), get_json: fn _ -> {:error, :unused} end},
        pds_did: fn "https://pds.town.test", "did:plc:scout" -> {:ok, "did:web:pds.town.test"} end,
        repo_state: states(["active", "deleted"]),
        doc_repo_state: fn "did:plc:scout" -> "deleted" end,
        logout: fn _ -> {:ok, %{"revoked" => false}} end
      ]
  end

  test "with the name typed back, it signs in once for deleteSelf alone with the login key, deletes, ends the sign-in, checks RepoNotFound and removes the account here",
       %{path: path, key_file: key_file} do
    me = self()

    confirm = fn prompt ->
      send(me, {:prompt, prompt})
      "scout\n"
    end

    assert {:ok, result} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete"],
               deps(signed_in(), confirm: confirm)
             )

    assert_received {:prompt, prompt}
    assert prompt =~ "scout.town.test"
    assert prompt =~ "did:plc:scout"
    assert prompt =~ "Type the account's name (scout)"
    assert prompt =~ "its key at the PDS"

    assert_received {:helper, "oauth.loginOnce", login}

    assert login == %{
             account: "did:plc:scout",
             keyFile: key_file,
             scope: @granted,
             priority: true,
             bindLoginKey: true
           }

    assert_received {:helper, "oauth.deleteSelfOnce", %{handle: "once-1"}}
    assert_received {:helper, "oauth.endOnce", %{handle: "once-1"}}

    assert result.deleted
    refute result.already_deleted
    assert result.removed
    assert result.key_file == key_file
    assert result.next =~ "RepoNotFound"
    assert {:ok, []} = AccountConfig.load(path)
    # The key file stays.
    assert File.exists?(key_file)
  end

  test "deleted at its PDS while its grants can't be revoked: said, and the same command finishes it here",
       %{path: path} do
    grants = AtMcp.Grants.path_for(path)
    {:ok, _} = AtMcp.Grants.issue("scout", scope: :manage, path: grants)
    before = File.read!(path)

    remove = fn deps ->
      AccountSetup.execute(["--file", path, "remove", "scout", "--delete", "--yes"], deps)
    end

    {:ok, held} = AtMcp.NativeLock.flock(grants <> ".lock", wait: false, monitor_owner: false)

    assert {:error, {:grants_not_revoked, "scout", _, :config_busy, true} = why} =
             remove.(deps(signed_in(), []))

    assert AccountSetup.said(why) =~ "scout is deleted at its PDS, but not yet removed here."
    assert File.read!(path) == before
    AtMcp.NativeLock.unflock(held)

    # Its repository is gone, so nothing more is sent.
    gone =
      deps(signed_in(),
        repo_state: fn _, _ -> "deleted" end,
        doc_repo_state: fn _ -> "deleted" end
      )

    assert {:ok, %{already_deleted: true, grants_revoked: 1}} = remove.(gone)
    assert {:ok, []} = AccountConfig.load(path)
    assert {:ok, []} = AtMcp.Grants.list(path: grants)
  end

  test "--yes asks nothing", %{path: path} do
    assert {:ok, %{deleted: true}} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(), confirm: fn _ -> flunk("asked") end)
             )
  end

  test "another name typed back sends nothing and keeps the account", %{path: path} do
    before = File.read!(path)

    for typed <- ["scou\n", "", nil, "scout.town.test\n"] do
      assert {:error, {:delete_not_confirmed, "scout"}} =
               AccountSetup.execute(
                 ["--file", path, "remove", "scout", "--delete"],
                 deps(signed_in(), confirm: fn _ -> typed end)
               )
    end

    refute_received {:helper, _, _}
    assert File.read!(path) == before
  end

  test "the PDS's refusals are named, nothing is removed here and the sign-in ends", %{
    path: path
  } do
    before = File.read!(path)

    for {code, said} <- [
          {"RootCredentialRequired", "live login key"},
          {"AgentStopped", "stopped by its principal"},
          {"HasAgents", "agents of its own"},
          {"SoleGroupAdmin", "only admin of a group"},
          {"GroupCheckUnavailable", "try again"}
        ] do
      refusal =
        {:error,
         Failure.new(if(code == "GroupCheckUnavailable", do: :indeterminate, else: :refused),
           detail: code,
           message: "Deleting the account failed: no"
         )}

      assert {:error, {:delete_refused, "scout", ^code} = reason} =
               AccountSetup.execute(
                 ["--file", path, "remove", "scout", "--delete", "--yes"],
                 deps(signed_in(%{"oauth.deleteSelfOnce" => refusal}),
                   repo_state: fn _, _ -> "active" end
                 )
               )

      assert_received {:helper, "oauth.endOnce", %{handle: "once-1"}}
      assert AccountSetup.message_for(reason) =~ said
      assert AccountSetup.message_for(reason) =~ "Nothing was deleted"
      assert File.read!(path) == before
    end
  end

  test "a stopped agent, refused at the sign-in, is said as stopped; nothing is sent", %{
    path: path
  } do
    stopped =
      {:error,
       Failure.new(:refused,
         detail: "key_refused",
         message: "The PDS refused the login key (AgentStopped)."
       )}

    assert {:error, {:delete_refused, "scout", "AgentStopped"}} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(%{"oauth.loginOnce" => stopped}),
                 repo_state: fn _, _ -> "active" end
               )
             )

    refute_received {:helper, "oauth.deleteSelfOnce", _}
    assert {:ok, [_]} = AccountConfig.load(path)
  end

  test "a deletion the PDS took whose repository still answers keeps the account here", %{
    path: path
  } do
    before = File.read!(path)

    assert {:error, {:delete_unconfirmed, "scout", "active"}} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(), repo_state: fn _, _ -> "active" end)
             )

    assert File.read!(path) == before
  end

  test "a deletion with no answer is checked at the repository: gone is deleted, else unknown",
       %{path: path, account: account} do
    lost = {:error, Failure.new(:indeterminate, detail: "delete_unreached", message: "no answer")}

    assert {:ok, %{deleted: true}} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(%{"oauth.deleteSelfOnce" => lost}),
                 repo_state: states(["active", "deleted"])
               )
             )

    {:ok, _} = AccountConfig.add(path, account)

    assert {:error, {:delete_unknown, "scout", %Failure{}}} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(%{"oauth.deleteSelfOnce" => lost}),
                 repo_state: fn _, _ -> "unknown" end
               )
             )

    assert {:ok, [_]} = AccountConfig.load(path)
  end

  test "no repository at its saved PDS: removed here with nothing sent or asked, said as deleted only when the PDS its DID document names agrees",
       %{path: path, account: account} do
    assert {:ok, %{deleted: true, already_deleted: true, sent: false, next: next}} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete"],
               deps(signed_in(),
                 repo_state: fn _, _ -> "deleted" end,
                 confirm: fn _ -> flunk("asked") end
               )
             )

    assert next =~ "Its saved PDS has no repository for it; nothing was sent; it is removed here."
    assert next =~ "already deleted"
    refute_received {:helper, _, _}
    assert {:ok, []} = AccountConfig.load(path)

    # Moved, or the entry named the wrong PDS: removed here, never said
    # deleted.
    for {doc_state, said} <- [{"active", "answers active"}, {"unknown", "couldn't be asked"}] do
      {:ok, _} = AccountConfig.add(path, account)

      assert {:ok, %{deleted: false, already_deleted: false, sent: false, next: next}} =
               AccountSetup.execute(
                 ["--file", path, "remove", "scout", "--delete"],
                 deps(signed_in(),
                   repo_state: fn _, _ -> "deleted" end,
                   doc_repo_state: fn _ -> doc_state end
                 )
               )

      assert next =~ "nothing was sent; it is removed here"
      assert next =~ said
      refute next =~ "already deleted"
      refute_received {:helper, _, _}
      assert {:ok, []} = AccountConfig.load(path)
    end
  end

  test "a failure before deleteSelf is sent says nothing was sent", %{path: path} do
    before = File.read!(path)

    for more <- [
          [
            pds_did: fn _, _ -> {:error, Failure.new(:indeterminate, detail: :pds_unreadable)} end
          ],
          []
        ] do
      answers =
        if more == [],
          do:
            signed_in(%{
              "oauth.loginOnce" =>
                {:error, Failure.new(:indeterminate, detail: "login_unknown", message: "timeout")}
            }),
          else: signed_in()

      assert {:error, {:delete_not_sent, "scout", %Failure{}} = reason} =
               AccountSetup.execute(
                 ["--file", path, "remove", "scout", "--delete", "--yes"],
                 deps(answers, more ++ [repo_state: fn _, _ -> "active" end])
               )

      assert AccountSetup.message_for(reason) =~ "Nothing was sent"
      refute AccountSetup.message_for(reason) =~ "unknown"
      refute_received {:helper, "oauth.deleteSelfOnce", _}
      assert File.read!(path) == before
    end
  end

  test "a sign-in not granted deleteSelf sends nothing; another account's sign-in is ended", %{
    path: path
  } do
    narrow = {:ok, %{"did" => "did:plc:scout", "handle" => "once-1", "scope" => "atproto"}}

    assert {:error, {:delete_refused, "scout", "route_not_granted"}} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(%{"oauth.loginOnce" => narrow}), [])
             )

    refute_received {:helper, "oauth.deleteSelfOnce", _}
    assert_received {:helper, "oauth.endOnce", %{handle: "once-1"}}

    other = {:ok, %{"did" => "did:plc:other", "handle" => "once-2", "scope" => @granted}}

    assert {:error, :account_identity_changed} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(%{"oauth.loginOnce" => other}), [])
             )

    refute_received {:helper, "oauth.deleteSelfOnce", _}
    assert_received {:helper, "oauth.endOnce", %{handle: "once-2"}}
    assert {:ok, [_]} = AccountConfig.load(path)
  end

  test "a pending agent can't sign in to delete itself: nothing sent, and when its join lapses",
       %{path: path} do
    pending =
      {:error,
       Failure.new(:refused,
         detail: "pending_approval",
         message: "This agent's join is waiting for its principal to endorse it"
       )}

    saved = Application.fetch_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      case saved do
        {:ok, v} -> Application.put_env(:at_mcp, :network, v)
        :error -> Application.delete_env(:at_mcp, :network)
      end
    end)

    join = fn url ->
      assert url =~ "getJoinStatus"
      {:ok, %{"status" => "pendingApproval", "expiresAt" => "2026-12-27T20:00:00Z"}}
    end

    assert {:error, {:delete_pending, "scout", "2026-12-27T20:00:00Z"} = reason} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(%{"oauth.loginOnce" => pending}),
                 repo_state: fn _, _ -> "deactivated" end,
                 join_get_json: join
               )
             )

    said = AccountSetup.message_for(reason)
    assert said =~ "Nothing was sent"
    assert said =~ "deletes it when the wait lapses, at 2026-12-27T20:00:00Z"
    refute_received {:helper, "oauth.deleteSelfOnce", _}
    assert {:ok, [_]} = AccountConfig.load(path)
  end

  test "with no login key nothing is sent", %{path: path, key_file: key_file} do
    File.rm!(key_file)

    assert {:error, {:delete_refused, "scout", "no_login_key"}} =
             AccountSetup.execute(
               ["--file", path, "remove", "scout", "--delete", "--yes"],
               deps(signed_in(), [])
             )

    refute_received {:helper, _, _}
  end
end
