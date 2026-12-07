defmodule AtMcp.OwnKeyTest do
  @moduledoc """
  An account's own root key from its password (`at_mcp-accounts own-key`,
  the town PDS's `enrollKey` on the account itself from a full session,
  delvetown-atproto#451): the key made here, the call and its proof, the key
  saved over any other, the checks before sending, and each of the PDS's
  refusals. The PDS is a stub HTTP client that records each request; the
  Spaces helper is a function.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.Spaces

  @me "did:plc:scoutxxxxxxxxxxxxxxxxxxx"
  @pds "did:web:pds.delve.town"

  defmodule HTTP do
    def request(method, url, opts) do
      owner = Application.fetch_env!(:at_mcp, :own_key_test_owner)
      headers = Map.new(Keyword.get(opts, :headers, []), fn {k, v} -> {String.downcase(k), v} end)
      send(owner, {:request, method, url, headers, Keyword.get(opts, :json)})

      {status, body} =
        if url =~ "town.delve.agent.enrollKey",
          do: Application.get_env(:at_mcp, :own_key_test_answer),
          else: {404, %{"error" => "NotFound"}}

      {:ok,
       %Req.Response{
         status: status,
         headers: %{"content-type" => ["application/json"]},
         body: Jason.encode!(body)
       }}
    end
  end

  setup do
    saved =
      for {app, key} <- [{:proto_rune, :http_client}, {:at_mcp, :network}, {:at_mcp, :keys_dir}],
          do: {app, key, Application.fetch_env(app, key)}

    dir = Path.join(System.tmp_dir!(), "own-key-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    accounts = Path.join(dir, "accounts.json")

    Application.put_env(:proto_rune, :http_client, HTTP)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :keys_dir, Path.join(dir, "keys"))
    Application.put_env(:at_mcp, :own_key_test_owner, self())
    :persistent_term.put({Spaces, :service_did, "https://pds.delve.town"}, @pds)

    {:ok, _} =
      AtMcp.AccountConfig.add(accounts, %{
        "id" => "scout",
        "did" => @me,
        "handle" => "scout.delve.town",
        "password" => "app-password",
        "service" => "https://pds.delve.town"
      })

    on_exit(fn ->
      for {app, key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(app, key, v)
          :error -> Application.delete_env(app, key)
        end
      end

      for k <- [:own_key_test_owner, :own_key_test_answer],
          do: Application.delete_env(:at_mcp, k)

      :persistent_term.erase({Spaces, :service_did, "https://pds.delve.town"})
      File.rm_rf!(dir)
    end)

    %{
      accounts: accounts,
      session: %ProtoRune.Atproto.Session{
        did: @me,
        handle: "scout.delve.town",
        access_jwt: jwt("com.atproto.access"),
        refresh_jwt: "unused",
        service_url: "https://pds.delve.town/xrpc"
      }
    }
  end

  # The helper: a key file written where asked, and a proof that says what
  # it was asked to bind.
  defp helper do
    owner = self()

    fn
      "key.generate", %{keyFile: file} ->
        File.write!(file, ~s({"private":"fixture"}))
        {:ok, %{"didKey" => "did:key:zDnaeScoutKey"}}

      "key.prove", params ->
        send(owner, {:proved, params})
        {:ok, %{"proof" => "proof-jwt"}}
    end
  end

  defp answer(status, body),
    do: Application.put_env(:at_mcp, :own_key_test_answer, {status, body})

  defp enroll(ctx, session \\ nil),
    do:
      Spaces.enroll_root_key(session || ctx.session,
        helper: helper(),
        accounts_file: ctx.accounts
      )

  defp sent do
    receive_all()
    |> Enum.filter(fn {:request, _, url, _, _} -> url =~ "enrollKey" end)
  end

  defp receive_all(acc \\ []) do
    receive do
      {:request, _, _, _, _} = r -> receive_all([r | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "each of the PDS's refusals is said with its code, and no key is kept", ctx do
    cases = [
      {403, "AgentStopped", nil, "agent_stopped", "this account is stopped"},
      {403, "SessionRevoked", nil, "session_revoked", "sessions were revoked"},
      {401, "ExpiredToken", "This session was revoked", "session_revoked",
       "sessions were revoked"},
      {400, "InvalidKeyProof", nil, "invalid_key_proof", "didn't accept the new key's proof"},
      {400, "KeyInUse", nil, "key_in_use", "enrolled on another account"},
      {400, "NotAnAgent", nil, "not_an_agent", "without --retire-password"},
      {429, "RateLimitExceeded", nil, "own_key_rate_limited", "a few of these calls a day"},
      {501, "MethodNotImplemented", nil, "own_key_not_served", "hasn't been upgraded"},
      # A PDS without #451 refuses a full session on an account with a principal.
      {403, "NotPrincipal", "not the principal", "own_key_not_served", "hasn't been upgraded"},
      {403, "RootCredentialRequired",
       "Changing this account's own key needs this account's root credential (its password or own key); an app password can't change identity",
       "root_credential_required", "needs its root credential"}
    ]

    for {status, name, message, code, said} <- cases do
      answer(status, %{"error" => name, "message" => message || "the PDS's words"})

      assert {:error, %Failure{kind: :refused, message: text} = failure} = enroll(ctx), name
      assert text =~ "Nothing changed: "
      assert text =~ said, name
      assert Atom.to_string(failure.detail) == code, name

      refute File.exists?(Spaces.key_path(@me)), name
      refute File.exists?(Spaces.key_path(@me) <> ".next"), name
    end

    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
    refute Map.has_key?(saved, "key_file")
    assert [_ | _] = sent()
  end

  test "an ExpiredToken that isn't a revocation stays the PDS's", ctx do
    for {status, name, message} <- [{401, "ExpiredToken", "Token has expired"}] do
      answer(status, %{"error" => name, "message" => message})
      assert {:error, %Failure{detail: detail}} = enroll(ctx)
      refute detail in [:own_key_not_served, :session_revoked], name
    end
  end

  test "a key whose enrollment outcome isn't known is kept, and the next try is refused until it's checked",
       ctx do
    for status <- [500, 502] do
      answer(status, %{"error" => "InternalServerError", "message" => "upstream failed"})
      next = Spaces.key_path(@me) <> ".next"

      assert {:error, %Failure{kind: :indeterminate, message: message}} = enroll(ctx)
      assert File.exists?(next)
      assert message =~ "at_mcp-accounts key NAME --key-file #{next}"
      assert [_] = sent()

      # The next try sends nothing while that key is unchecked.
      assert {:error, %Failure{detail: :key_kept_here, message: again}} = enroll(ctx)
      assert again =~ "Nothing was sent"
      assert again =~ next
      assert [] = sent()

      File.rm!(next)
    end
  end

  test "a helper answer that isn't a key and its proof sends nothing and keeps nothing", ctx do
    broken = fn
      "key.generate", %{keyFile: file} ->
        File.write!(file, "{}")
        {:ok, %{"didKey" => "did:key:zDnaeScoutKey"}}

      "key.prove", _ ->
        {:ok, %{"unexpected" => 1}}
    end

    assert {:error, %Failure{kind: :indeterminate}} =
             Spaces.enroll_root_key(ctx.session, helper: broken, accounts_file: ctx.accounts)

    refute File.exists?(Spaces.key_path(@me) <> ".next")
    assert [] = sent()
  end

  test "refused before anything is sent: another network, another kind of session",
       ctx do
    Application.put_env(:at_mcp, :network, :bluesky)
    assert {:error, %Failure{detail: :spaces_not_served, message: off}} = enroll(ctx)
    assert off =~ "Nothing was sent"
    Application.put_env(:at_mcp, :network, :delve)

    oauth = struct(ProtoRune.Atproto.OAuth.Session, did: @me, handle: "scout.delve.town")
    assert {:error, %Failure{detail: :app_password_needed, message: m}} = enroll(ctx, oauth)
    assert m =~ "Nothing was sent"

    assert [] = sent()
  end

  defp jwt(scope) do
    part = &Base.url_encode64(Jason.encode!(&1), padding: false)
    part.(%{"alg" => "ES256K"}) <> "." <> part.(%{"scope" => scope, "sub" => @me}) <> ".sig"
  end

  describe "the root key, from the account's own password" do
    test "replaces the key the account had, here and in the accounts file (the PDS decides it is uncapped)",
         ctx do
      answer(200, %{
        "did" => @me,
        "loginKey" => "did:key:zDnaeScoutKey",
        "enrolledAt" => "2026-12-02T18:30:00.000Z"
      })

      full = %{ctx.session | access_jwt: jwt("com.atproto.access")}

      # A key its principal enrolled, kept here and saved for the account.
      old = Spaces.key_path(@me)
      File.mkdir_p!(Path.dirname(old))
      File.write!(old, "principal-enrolled")
      {:ok, [scout]} = AtMcp.AccountConfig.load(ctx.accounts)

      {:ok, _} =
        AtMcp.AccountConfig.update(
          ctx.accounts,
          "scout",
          Map.put(scout, "key_file", "/old/key.json")
        )

      assert {:ok, %{key_file: ^old, saved_as: ["scout"]}} =
               Spaces.enroll_root_key(full,
                 helper: helper(),
                 accounts_file: ctx.accounts
               )

      refute File.read!(old) == "principal-enrolled"
      {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
      assert saved["key_file"] == old

      assert [{:request, :post, _, headers, body}] = sent()
      assert headers["authorization"] == "Bearer " <> full.access_jwt

      assert Jason.decode!(Jason.encode!(body)) |> Map.keys() |> Enum.sort() == [
               "did",
               "loginKey",
               "loginKeyProof"
             ]
    end

    test "is refused before sending from anything but the password's own session", ctx do
      for token <- [jwt("com.atproto.appPass"), jwt("com.atproto.appPassPrivileged"), "not-a-jwt"] do
        app = %{ctx.session | access_jwt: token}

        assert {:error, %Failure{detail: :root_password_needed, message: message}} =
                 Spaces.enroll_root_key(app,
                   helper: helper(),
                   accounts_file: ctx.accounts,
                   root: true
                 ),
               token

        assert message =~ "needs the account's own password"
      end

      assert [] = sent()
    end

    test "a PDS without #451 refuses a full session on an account with a principal: not upgraded",
         ctx do
      answer(403, %{"error" => "NotPrincipal", "message" => "not the principal"})
      full = %{ctx.session | access_jwt: jwt("com.atproto.access")}

      assert {:error, %Failure{detail: :own_key_not_served}} =
               Spaces.enroll_root_key(full,
                 helper: helper(),
                 accounts_file: ctx.accounts
               )

      refute File.exists?(Spaces.key_path(@me) <> ".next")
    end

    test "--retire-password asks the PDS to retire the password, and says what that means", ctx do
      answer(200, %{
        "did" => @me,
        "loginKey" => "did:key:zDnaeScoutKey",
        "enrolledAt" => "2026-12-02T18:30:00.000Z"
      })

      deps = [
        node_check: fn -> :ok end,
        password: fn -> "pw\n" end,
        login: fn _, _, _ -> {:ok, ctx.session} end,
        pairing: %{helper: helper(), get_json: fn _ -> {:error, :unused} end},
        key_login: fn did, _ -> {:ok, %{did: did}} end
      ]

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 ["--file", ctx.accounts, "own-key", "scout", "--retire-password"],
                 deps
               )

      assert [{:request, :post, _, _, body}] = sent()
      assert Jason.decode!(Jason.encode!(body))["retirePassword"] == true
      assert result.message =~ "password is retired: it no longer signs in"
      assert result.message =~ "deleted the app passwords"
      assert result.message =~ "forget-password scout"
      refute Map.has_key?(Jason.decode!(Jason.encode!(body)), "keepAppPasswords")

      # Keeping the app passwords is asked for in so many words.
      File.rm!(Spaces.key_path(@me))

      assert {:ok, keeping} =
               AtMcp.AccountSetup.execute(
                 [
                   "--file",
                   ctx.accounts,
                   "own-key",
                   "scout",
                   "--retire-password",
                   "--keep-app-passwords"
                 ],
                 deps
               )

      assert [{:request, :post, _, _, body}] = sent()

      assert %{"retirePassword" => true, "keepAppPasswords" => true} =
               Jason.decode!(Jason.encode!(body))

      assert keeping.message =~ "the app passwords were kept"

      # Without the flag, nothing is retired.
      File.rm!(Spaces.key_path(@me))

      assert {:ok, kept} =
               AtMcp.AccountSetup.execute(["--file", ctx.accounts, "own-key", "scout"], deps)

      assert [{:request, :post, _, _, body}] = sent()
      refute Map.has_key?(Jason.decode!(Jason.encode!(body)), "retirePassword")
      assert kept.message =~ "can still replace this key"
      assert kept.message =~ "If the password is changed or reset, this key stops working"
    end

    test "at_mcp-accounts own-key refuses a sign-in that turns out to be another account", ctx do
      other = %{
        ctx.session
        | did: "did:plc:someoneelsexxxxxxxxxxxx",
          access_jwt: jwt("com.atproto.access")
      }

      assert {:error, :account_identity_changed} =
               AtMcp.AccountSetup.execute(["--file", ctx.accounts, "own-key", "scout"],
                 node_check: fn -> :ok end,
                 password: fn -> "pw\n" end,
                 login: fn _, _, _ -> {:ok, other} end,
                 pairing: %{helper: helper(), get_json: fn _ -> {:error, :unused} end}
               )

      assert [] = sent()
    end

    test "at_mcp-accounts own-key signs in with the password once, enrolls, and stores no password",
         ctx do
      answer(200, %{
        "did" => @me,
        "loginKey" => "did:key:zDnaeScoutKey",
        "enrolledAt" => "2026-12-02T18:30:00.000Z"
      })

      owner = self()
      full = %{ctx.session | access_jwt: jwt("com.atproto.access")}

      # Its principal's key is saved for it already: only the root replaces it.
      key = Spaces.key_path(@me)
      File.mkdir_p!(Path.dirname(key))
      File.write!(key, "principal-enrolled")
      {:ok, [scout]} = AtMcp.AccountConfig.load(ctx.accounts)

      {:ok, _} =
        AtMcp.AccountConfig.update(ctx.accounts, "scout", Map.put(scout, "key_file", key))

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(["--file", ctx.accounts, "own-key", "scout"],
                 node_check: fn -> :ok end,
                 password: fn -> " the-account-password \n" end,
                 login: fn handle, password, _ ->
                   send(owner, {:login, handle, password})
                   {:ok, full}
                 end,
                 pairing: %{helper: helper(), get_json: fn _ -> {:error, :unused} end},
                 key_login: fn did, _ -> {:ok, %{did: did}} end
               )

      # Spaces a real password may have are kept; only the line's end goes.
      assert_received {:login, "scout.delve.town", " the-account-password "}
      refute File.read!(key) == "principal-enrolled"
      refute inspect(result) =~ "the-account-password"
      assert result.message =~ "can still replace this key"

      assert result.message =~
               "It replaced the key the account had before, the one its principal approved included"

      assert result.message =~ "The agent now owns itself"

      assert result.key_saved

      {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
      refute Jason.encode!(saved) =~ "the-account-password"
      assert saved["password"] == "app-password"
    end

    test "at_mcp-accounts add-key gives any account a key, says it plainly, and signs in with it",
         ctx do
      answer(200, %{
        "did" => @me,
        "loginKey" => "did:key:zDnaeScoutKey",
        "enrolledAt" => "2026-12-07T08:00:00.000Z"
      })

      full = %{ctx.session | access_jwt: jwt("com.atproto.access")}

      deps = [
        node_check: fn -> :ok end,
        password: fn -> "the-account-password\n" end,
        login: fn _, _, _ -> {:ok, full} end,
        pairing: %{helper: helper(), get_json: fn _ -> {:error, :unused} end},
        key_login: fn did, _ -> {:ok, %{did: did}} end
      ]

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(["--file", ctx.accounts, "add-key", "scout"], deps)

      # The same enrollment as own-key, nothing retired.
      assert [{:request, :post, url, _, body}] = sent()
      assert url =~ "town.delve.agent.enrollKey"
      refute Map.has_key?(Jason.decode!(Jason.encode!(body)), "retirePassword")

      # Said for any account: no agent, no principal.
      assert result.message =~ "now holds a login key of its own"
      refute result.message =~ ~r/agent|principal/i
      refute inspect(result) =~ "the-account-password"

      # Signing in uses the key: the stored app password is gone from the file.
      assert result.password_forgotten
      assert result.message =~ "Reload first"
      {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
      refute Map.has_key?(saved, "password")
      assert saved["key_file"] == Spaces.key_path(@me)

      # --keep-password keeps it.
      {:ok, _} =
        AtMcp.AccountConfig.update(
          ctx.accounts,
          "scout",
          Map.put(saved, "password", "app-password")
        )

      File.rm!(Spaces.key_path(@me))

      assert {:ok, kept} =
               AtMcp.AccountSetup.execute(
                 ["--file", ctx.accounts, "add-key", "scout", "--keep-password"],
                 deps
               )

      assert [{:request, :post, _, _, _}] = sent()
      refute kept.password_forgotten
      assert kept.message =~ "--keep-password"
      {:ok, [still]} = AtMcp.AccountConfig.load(ctx.accounts)
      assert still["password"] == "app-password"

      # The password isn't add-key's to retire.
      assert {:error, :add_key_retire = reason} =
               AtMcp.AccountSetup.execute(
                 ["--file", ctx.accounts, "add-key", "scout", "--retire-password"],
                 deps
               )

      assert AtMcp.AccountSetup.said(reason) =~ "own-key NAME --retire-password"
      assert [] = sent()
    end

    test "add-key enrolls only from the password typed for it: never the stored app password, an app-password session or OAuth",
         ctx do
      owner = self()

      deps = fn session ->
        [
          node_check: fn -> :ok end,
          password: fn -> "the-account-password\n" end,
          login: fn handle, password, _ ->
            send(owner, {:login, handle, password})
            {:ok, session}
          end,
          pairing: %{helper: helper(), get_json: fn _ -> {:error, :unused} end},
          key_login: fn did, _ -> {:ok, %{did: did}} end
        ]
      end

      # The accounts file holds an app password: it is never what signs in.
      {:ok, [scout]} = AtMcp.AccountConfig.load(ctx.accounts)
      assert scout["password"] == "app-password"

      app_pass = %{ctx.session | access_jwt: jwt("com.atproto.appPass")}
      oauth = struct(ProtoRune.Atproto.OAuth.Session, did: @me, handle: "scout.delve.town")

      for {session, code} <- [{app_pass, :root_password_needed}, {oauth, :app_password_needed}] do
        assert {:error, %Failure{kind: :refused, detail: ^code}} =
                 AtMcp.AccountSetup.execute(
                   ["--file", ctx.accounts, "add-key", "scout"],
                   deps.(session)
                 )

        assert_received {:login, "scout.delve.town", "the-account-password"}
        refute_received {:login, _, "app-password"}
        # Refused before anything is sent: no enrollKey.
        assert [] = sent()
      end

      {:ok, [still]} = AtMcp.AccountConfig.load(ctx.accounts)
      assert still["password"] == "app-password"
      refute Map.has_key?(still, "key_file")
    end
  end
end
