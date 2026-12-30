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

      if url =~ "town.delve.agent.enrollKey" and
           Application.get_env(:at_mcp, :own_key_test_answer) == :raise,
         do: raise("an error page")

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
      for {app, key} <- [
            {:proto_rune, :http_client},
            {:at_mcp, :network},
            {:at_mcp, :keys_dir},
            {:at_mcp, :town_pds_did}
          ],
          do: {app, key, Application.fetch_env(app, key)}

    dir = Path.join(System.tmp_dir!(), "own-key-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    accounts = Path.join(dir, "accounts.json")

    Application.put_env(:proto_rune, :http_client, HTTP)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :town_pds_did, @pds)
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

  # getAgentState asked with the new key's proof, as the town PDS answers it:
  # 401 when the account has no live key, 400 when it has another one.
  defp no_key, do: fn _url -> {:error, {:http, 401, %{"error" => "InvalidKeyProof"}}} end
  defp has_key, do: fn _url -> {:error, {:http, 400, %{"error" => "InvalidKeyProof"}}} end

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
        get_json: no_key(),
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
      {
        403,
        "RootCredentialRequired",
        "Changing this account's own key needs this account's root credential (its password or own key); an app password can't change identity",
        # Sent without the password (enroll/2 here gives none): an at_mcp
        # too old for a PDS that takes it in the enrollment.
        "root_credential_required",
        "needs a newer at_mcp to add a key"
      }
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

  test "the command that checks such a key works with a space or a quote in the key folder's path",
       ctx do
    for folder <- ["Application Support", "scout's keys"] do
      keys = Path.join([Path.dirname(ctx.accounts), folder, "keys"])
      Application.put_env(:at_mcp, :keys_dir, keys)
      answer(500, %{"error" => "InternalServerError", "message" => "upstream failed"})

      assert {:error, %Failure{kind: :indeterminate, message: message}} = enroll(ctx)

      assert AtMcp.Test.ShellWords.after_flag(message, "--key-file", " saves it") ==
               [Spaces.key_path(@me) <> ".next"]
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

      # A check that fails may mean only that the PDS is down, and the key may
      # be the only way in: never told to delete it.
      for said <- [message, again] do
        assert said =~ "try again later" and said =~ "Don't delete the key"
        refute said =~ "they delete it"
      end

      # Moved aside, as the message says, it no longer stops a new one.
      File.rename!(next, next <> ".aside")
      assert {:error, %Failure{kind: :indeterminate}} = enroll(ctx)
      assert [_] = sent()
      File.rm!(next)
    end
  end

  test "an account that has a login key keeps it unless --replace-key says otherwise", ctx do
    answer(200, %{"did" => @me, "loginKey" => "did:key:zDnaeScoutKey"})
    next = Spaces.key_path(@me) <> ".next"

    enroll = fn get_json, replace ->
      Spaces.enroll_root_key(ctx.session,
        helper: helper(),
        get_json: get_json,
        replace_key: replace,
        accounts_file: ctx.accounts
      )
    end

    assert {:error, %Failure{detail: :key_present, message: said}} = enroll.(has_key(), false)
    assert said =~ "already has a login key"
    assert said =~ "--replace-key"

    # The question is signed by the new key, for the account, and nothing else.
    assert_received {:proved, %{lxm: "town.delve.agent.getAgentState", sub: @me}}

    # Anything but the PDS's own "no key" stops it too.
    for other <- [
          {:error, {:http, 401, %{"error" => "AuthMissing"}}},
          {:error, {:http, 401}},
          {:error, {:http, 501, %{"error" => "MethodNotImplemented"}}},
          {:error, {:http, 429, %{"error" => "RateLimitExceeded"}}},
          {:error, :timeout},
          {:ok, %{"did" => @me, "ok" => true}}
        ] do
      assert {:error, %Failure{detail: :key_present_unknown}} = enroll.(fn _ -> other end, false),
             inspect(other)
    end

    assert [] = sent()
    refute File.exists?(next)
    refute File.exists?(Spaces.key_path(@me))

    # Said so, it asks nothing and replaces the key.
    assert {:ok, _} = enroll.(fn _ -> flunk("asked") end, true)
    assert [_] = sent()
  end

  test "own-key saves an account that isn't saved yet, with its key and no password", ctx do
    answer(200, %{"did" => @me, "loginKey" => "did:key:zDnaeScoutKey"})
    empty = Path.join(Path.dirname(ctx.accounts), "new.json")
    full = %{ctx.session | access_jwt: jwt("com.atproto.access")}

    run = fn file, args ->
      AtMcp.AccountSetup.execute(["--file", file, "own-key" | args],
        node_check: fn -> :ok end,
        password: fn -> "the-account-password\n" end,
        login: fn "scout.delve.town", _, _ -> {:ok, full} end,
        resolve_pds: fn _ -> {:ok, "https://pds.delve.town"} end,
        pairing: %{helper: helper(), state_json: no_key()},
        key_login: fn did, _ -> {:ok, %{did: did}} end
      )
    end

    # Without its handle, the message gives the command that has it.
    assert {:error, {:own_key_unsaved, "scout"} = unsaved} = run.(empty, ["scout"])
    assert AtMcp.AccountSetup.said(unsaved) =~ "own-key scout --handle HANDLE"

    # Saved under another name: nothing is sent.
    assert {:error, {:own_key_saved_as, "scout"}} =
             run.(ctx.accounts, ["other", "--handle", "scout.delve.town"])

    assert {:error, :duplicate_id} =
             run.(ctx.accounts, ["scout", "--handle", "someone.delve.town"])

    assert [] = sent()

    assert {:ok, result} = run.(empty, ["scout", "--handle", "@Scout.delve.town"])
    assert result.key_saved and result.signs_in_with_key
    assert result.next =~ "restart the client"

    {:ok, [saved]} = AtMcp.AccountConfig.load(empty)
    assert %{"id" => "scout", "did" => @me, "handle" => "scout.delve.town"} = saved
    assert saved["key_file"] == Spaces.key_path(@me)
    refute Map.has_key?(saved, "password")
    refute inspect(result) <> File.read!(empty) =~ "the-account-password"

    # at_mcp-stdio finds it by the handle its client gives.
    assert {:ok, %{"did" => @me}} =
             AtMcp.Stdio.saved_key("@Scout.delve.town", nil, empty, &here/1)

    assert {:ok, _} =
             AtMcp.Stdio.saved_key("scout.delve.town", "https://pds.delve.town/", empty, &here/1)

    assert {:error, :no_key} =
             AtMcp.Stdio.saved_key("scout.delve.town", "https://elsewhere.example", empty)

    assert {:error, :no_key} = AtMcp.Stdio.saved_key("other.delve.town", nil, empty)
    # Saved, but with an app password only.
    assert {:error, :no_key} = AtMcp.Stdio.saved_key("scout.delve.town", nil, ctx.accounts)
  end

  @other "did:plc:someoneelsexxxxxxxxxxxx"

  test "the password isn't asked for, or sent, unless the account is on the town's own server",
       ctx do
    empty = Path.join(Path.dirname(ctx.accounts), "new.json")

    deps = [
      node_check: fn -> :ok end,
      password: fn -> flunk("asked for the password") end,
      login: fn _, _, _ -> flunk("signed in") end,
      resolve_pds: fn _ -> {:ok, "https://pds.evil.example"} end,
      pairing: %{helper: helper(), state_json: no_key()}
    ]

    run = fn file, args ->
      AtMcp.AccountSetup.execute(["--file", file, "own-key", "agent" | args], deps)
    end

    # Where the handle says it is hosted, with no network set and no account
    # saved yet, and where a pasted --service points.
    Application.put_env(:at_mcp, :network_detected, :no_accounts)
    on_exit(fn -> Application.delete_env(:at_mcp, :network_detected) end)

    assert {:error, {:own_key_elsewhere, "https://pds.evil.example"} = why} =
             run.(empty, ["--handle", "scout.example.com"])

    said = AtMcp.AccountSetup.said(why)
    assert said =~ "your password wasn't asked for"
    assert said =~ "pds.evil.example"
    assert said =~ "pds.delve.town"

    for service <- [
          "https://pds.delve.town.evil.example",
          "http://pds.delve.town",
          "https://pds.delve.town:8443",
          "https://pds.delve.town@evil.example"
        ] do
      assert {:error, _} = run.(empty, ["--handle", "scout.delve.town", "--service", service])
    end

    # --service or AT_MCP_NETWORK doesn't vouch for a handle hosted elsewhere.
    for detected <- [:no_accounts, nil] do
      if detected,
        do: Application.put_env(:at_mcp, :network_detected, detected),
        else: Application.delete_env(:at_mcp, :network_detected)

      for args <- [[], ["--service", "https://pds.delve.town"]] do
        assert {:error, {:own_key_elsewhere, "https://pds.evil.example"}} =
                 run.(empty, ["--handle", "scout.example.com" | args])
      end
    end

    nobody = Keyword.put(deps, :resolve_pds, fn _ -> {:error, "no such handle"} end)

    assert {:error, {:own_key_unresolved, "typo.delve.town", _} = unresolved} =
             AtMcp.AccountSetup.execute(
               ["--file", empty, "own-key", "agent", "--handle", "typo.delve.town"] ++
                 ["--service", "https://pds.delve.town"],
               nobody
             )

    assert AtMcp.AccountSetup.said(unresolved) =~ "spelled right"

    # A server that couldn't be asked says nothing about the spelling.
    unreached = put_elem(unresolved, 2, "https://typo.delve.town couldn't be reached (timeout)")
    refute AtMcp.AccountSetup.said(unreached) =~ "spelled right"

    # An account saved here on another server too.
    {:ok, _} =
      AtMcp.AccountConfig.add(empty, %{
        "id" => "agent",
        "did" => @other,
        "handle" => "agent.example.com",
        "password" => "app-password",
        "service" => "https://pds.evil.example"
      })

    assert {:error, {:own_key_elsewhere, _}} = run.(empty, [])
    assert [] = sent()
  end

  test "a session whose address isn't the town's enrolls nothing, whatever it calls itself",
       ctx do
    evil = %{ctx.session | service_url: "https://pds.evil.example/xrpc"}
    :persistent_term.put({Spaces, :service_did, "https://pds.evil.example"}, @pds)
    on_exit(fn -> :persistent_term.erase({Spaces, :service_did, "https://pds.evil.example"}) end)

    assert {:error, %Failure{detail: :own_key_not_served}} = enroll(ctx, evil)
    assert [] = sent()
    refute File.exists?(Spaces.key_path(@me) <> ".next")
  end

  test "a 200 that doesn't name the account and its new key isn't taken for an enrollment", ctx do
    final = Spaces.key_path(@me)
    File.mkdir_p!(Path.dirname(final))
    File.write!(final, "works today")

    for body <- [
          %{},
          %{"did" => @other, "loginKey" => "did:key:zDnaeScoutKey"},
          %{"did" => @me, "loginKey" => "did:key:zDnaeAnother"},
          :raise
        ] do
      if body == :raise,
        do: Application.put_env(:at_mcp, :own_key_test_answer, :raise),
        else: answer(200, body)

      assert {:error, %Failure{kind: :indeterminate, message: said}} = enroll(ctx), inspect(body)
      assert said =~ "isn't known"
      assert said =~ "add-agent NAME --did #{@me} --key-file"
      assert File.read!(final) == "works today"
      File.rm!(final <> ".next")
    end
  end

  test "a wrong password is said as this command's own, the main one", ctx do
    assert {:error, why} =
             AtMcp.AccountSetup.execute(["--file", ctx.accounts, "own-key", "scout"],
               node_check: fn -> :ok end,
               password: fn -> "wrong\n" end,
               login: fn _, _, _ -> {:error, :no} end,
               pairing: %{helper: helper(), state_json: no_key()}
             )

    said = AtMcp.AccountSetup.said(why)
    assert said =~ "main password"
    assert said =~ "not an app password"
    refute said =~ "No account was saved"
  end

  test "a key kept here before is moved aside, never written over", ctx do
    answer(200, %{"did" => @me, "loginKey" => "did:key:zDnaeScoutKey"})
    final = Spaces.key_path(@me)
    File.mkdir_p!(Path.dirname(final))
    File.write!(final, "the old key")

    assert {:ok, %{key_file: ^final, old_key_file: aside}} = enroll(ctx)
    assert File.read!(aside) == "the old key"
    refute File.read!(final) == "the old key"
  end

  test "stdio uses a saved key only while the handle still names its account", ctx do
    {:ok, [scout]} = AtMcp.AccountConfig.load(ctx.accounts)

    {:ok, _} =
      AtMcp.AccountConfig.update(ctx.accounts, "scout", Map.put(scout, "key_file", "/k.json"))

    find = &AtMcp.Stdio.saved_key("@Scout.delve.town", nil, ctx.accounts, &1)

    assert {:ok, %{"did" => @me}} = find.(fn "scout.delve.town" -> {:ok, @me} end)
    assert {:error, {:handle_moved, "scout"}} = find.(fn _ -> {:ok, @other} end)
    assert {:ok, %{"did" => @me}} = find.(fn _ -> {:error, "no answer"} end)
  end

  test "stdio falls back to the app password only when the key can't be used" do
    failed = &{:authentication_failed, Failure.new(&1, detail: &2)}

    for reason <- [
          failed.(:auth_refused, "InvalidClient"),
          failed.(:refused, :no_key),
          failed.(:indeterminate, :spaces_helper_exited),
          {:authentication_failed, Failure.new(:refused, detail: "authorize_failed", status: 400)}
        ],
        do: assert(AtMcp.Stdio.key_unusable?(reason), inspect(reason))

    for reason <- [
          failed.(:indeterminate, :timeout),
          failed.(:indeterminate, :spaces_helper_timeout),
          failed.(:refused, "authorize_failed"),
          {:authentication_failed,
           Failure.new(:refused, detail: "authorize_failed", status: 503)},
          failed.(:refused, "AgentAuthorizationOff"),
          :account_disconnected
        ],
        do: refute(AtMcp.Stdio.key_unusable?(reason), inspect(reason))
  end

  test "a request with a password in it follows no redirect" do
    for {name, status, location?} <- [{"password", 307, false}, {"other", 307, true}] do
      Req.Test.stub(__MODULE__.Redirect, fn conn ->
        if conn.request_path == "/xrpc/there" do
          send(self(), :followed)
          Req.Test.json(conn, %{})
        else
          conn
          |> Plug.Conn.put_resp_header("location", "/xrpc/there")
          |> Plug.Conn.send_resp(status, "")
        end
      end)

      {:ok, answer} =
        AtMcp.ProtoRuneHTTP.request(:post, "https://pds.delve.town/xrpc/here",
          json: %{name => "x"},
          plug: {Req.Test, __MODULE__.Redirect}
        )

      assert answer.status == if(location?, do: 200, else: 307)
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
             Spaces.enroll_root_key(ctx.session,
               helper: broken,
               get_json: no_key(),
               accounts_file: ctx.accounts
             )

    refute File.exists?(Spaces.key_path(@me) <> ".next")
    assert [] = sent()
  end

  # The second would find the first one's key file in its way, and remove it.
  test "a second own-key while one runs is refused, and the first one's key stays", ctx do
    answer(200, %{})
    next = Spaces.key_path(@me) <> ".next"

    helper = fn
      "key.prove", params ->
        assert {:error, %Failure{kind: :refused, detail: :own_key_running, message: m}} =
                 Task.await(Task.async(fn -> enroll(ctx) end))

        assert m =~ "Nothing was sent"
        assert File.exists?(next)
        helper().("key.prove", params)

      method, params ->
        helper().(method, params)
    end

    _ =
      Spaces.enroll_root_key(ctx.session,
        helper: helper,
        get_json: no_key(),
        accounts_file: ctx.accounts
      )

    assert [_] = sent()
    assert File.exists?(Spaces.key_path(@me)) or File.exists?(next)

    # The lock goes with the run.
    refute match?({:error, %Failure{detail: :own_key_running}}, enroll(ctx))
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

  defp here(_handle), do: {:ok, @me}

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
                 get_json: no_key(),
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
                   get_json: no_key(),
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
                 get_json: no_key(),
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
        pairing: %{
          helper: helper(),
          get_json: fn _ -> {:error, :unused} end,
          state_json: no_key()
        },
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
      assert result.message =~ "The app password stored here is removed"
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
                 pairing: %{
                   helper: helper(),
                   get_json: fn _ -> {:error, :unused} end,
                   state_json: no_key()
                 }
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
                 pairing: %{
                   helper: helper(),
                   get_json: fn _ -> {:error, :unused} end,
                   state_json: no_key()
                 },
                 key_login: fn did, _ -> {:ok, %{did: did}} end
               )

      # Spaces a real password may have are kept; only the line's end goes.
      assert_received {:login, "scout.delve.town", " the-account-password "}
      refute File.read!(key) == "principal-enrolled"
      refute inspect(result) =~ "the-account-password"
      assert result.message =~ "can still replace this key"

      assert result.message =~
               "It replaced the key the account had before; that key no longer works"

      assert result.message =~ "The agent now owns itself"

      assert result.key_saved

      {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
      refute Jason.encode!(saved) =~ "the-account-password"

      # The stored app password goes once the key signs the account in: a
      # stop by its principal ends every app password, and the account signs
      # in with its key from now on.
      refute Map.has_key?(saved, "password")
      assert saved["key_file"] == key
      assert result.password_forgotten
      refute Map.has_key?(result.account, "password")
      assert result.message =~ "The app password stored here is removed"
    end

    test "own-key keeps the stored app password while the new key doesn't sign in yet", ctx do
      answer(200, %{
        "did" => @me,
        "loginKey" => "did:key:zDnaeScoutKey",
        "enrolledAt" => "2026-12-02T18:30:00.000Z"
      })

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(["--file", ctx.accounts, "own-key", "scout"],
                 node_check: fn -> :ok end,
                 password: fn -> "pw\n" end,
                 login: fn _, _, _ -> {:ok, ctx.session} end,
                 pairing: %{
                   helper: helper(),
                   get_json: fn _ -> {:error, :unused} end,
                   state_json: no_key()
                 },
                 key_login: fn _, _ ->
                   {:error, Failure.new(:indeterminate, message: "no answer")}
                 end
               )

      {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
      assert saved["password"] == "app-password"
      assert saved["key_file"] == Spaces.key_path(@me)
      refute result.password_forgotten
      assert result.message =~ "forget-password scout removes it then"
    end

    test "own-key sends the password it just signed in with in enrollKey, and never says, logs or stores it",
         ctx do
      answer(200, %{
        "did" => @me,
        "loginKey" => "did:key:zDnaeScoutKey",
        "enrolledAt" => "2026-12-08T01:00:00.000Z"
      })

      full = %{ctx.session | access_jwt: jwt("com.atproto.access")}

      request_log =
        Path.join(System.tmp_dir!(), "own-key-log-#{System.unique_integer([:positive])}")

      Application.put_env(:at_mcp, :request_log, request_log)
      AtMcp.RequestLog.attach()

      on_exit(fn ->
        Application.delete_env(:at_mcp, :request_log)
        File.rm(request_log)
      end)

      logged =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          assert {:ok, result} =
                   AtMcp.AccountSetup.execute(["--file", ctx.accounts, "own-key", "scout"],
                     node_check: fn -> :ok end,
                     password: fn -> "s3cret-root pw\n" end,
                     login: fn _, _, _ -> {:ok, full} end,
                     pairing: %{
                       helper: helper(),
                       get_json: fn _ -> {:error, :unused} end,
                       state_json: no_key()
                     },
                     key_login: fn did, _ -> {:ok, %{did: did}} end
                   )

          send(self(), {:result, result})
        end)

      # In the same request as the key, as typed (only the line's end goes).
      assert [{:request, :post, _, _, body}] = sent()
      body = Jason.decode!(Jason.encode!(body))
      assert body["password"] == "s3cret-root pw"
      assert body["loginKey"] =~ "did:key:"
      assert is_binary(body["loginKeyProof"])

      # Nowhere else: not the result, the log, the request log, or a file.
      assert_received {:result, result}
      refute inspect(result) =~ "s3cret"
      refute logged =~ "s3cret"
      refute File.read(request_log) |> elem(1) |> to_string() =~ "s3cret"
      refute File.read!(ctx.accounts) =~ "s3cret"
      refute File.read!(Spaces.key_path(@me)) =~ "s3cret"
    end

    test "a PDS that wants the password says, to a call that didn't send it, to upgrade at_mcp",
         ctx do
      answer(401, %{"error" => "RootCredentialRequired", "message" => "password required"})
      full = %{ctx.session | access_jwt: jwt("com.atproto.access")}

      # Without the password (as an at_mcp before this sent it): upgrade.
      assert {:error, %Failure{detail: :root_credential_required, message: m}} =
               Spaces.enroll_root_key(full,
                 helper: helper(),
                 get_json: no_key(),
                 accounts_file: ctx.accounts
               )

      assert m =~ "this PDS needs a newer at_mcp to add a key; upgrade to 0.5.1"
      refute File.exists?(Spaces.key_path(@me) <> ".next")

      # With it, refused all the same: the password itself, said so.
      assert {:error, %Failure{detail: :root_credential_required, message: m}} =
               Spaces.enroll_root_key(full,
                 helper: helper(),
                 get_json: no_key(),
                 accounts_file: ctx.accounts,
                 password: "s3cret-root pw"
               )

      assert m =~ "check it is the account's own password"
      refute m =~ "upgrade"
      refute m =~ "s3cret"

      # An empty one counts as not sent, in the body and in what is said.
      assert {:error, %Failure{message: empty}} =
               Spaces.enroll_root_key(full,
                 helper: helper(),
                 get_json: no_key(),
                 accounts_file: ctx.accounts,
                 password: AtMcp.Secret.new("")
               )

      assert empty =~ "upgrade to 0.5.1"
    end

    test "a password on its way to enrollKey never inspects as itself" do
      secret = AtMcp.Secret.new("s3cret-root pw")
      refute inspect(secret) =~ "s3cret"
      refute inspect(password: secret, helper: :h) =~ "s3cret"
      assert AtMcp.Secret.reveal(secret) == "s3cret-root pw"
    end
  end
end
