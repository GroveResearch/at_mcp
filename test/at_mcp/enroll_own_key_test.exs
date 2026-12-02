defmodule AtMcp.EnrollOwnKeyTest do
  @moduledoc """
  An account giving itself its first login key (`enroll_own_key`, the town
  PDS's `enrollKey` on itself, #438) from its own app-password session: the
  key made here, the call and its proof, the key saved as the account's
  key_file, and each of the PDS's refusals. The PDS is a stub HTTP client
  that records each request; the Spaces helper is a function.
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
        access_jwt: "app-password-jwt",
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
      Spaces.enroll_own_key(session || ctx.session, helper: helper(), accounts_file: ctx.accounts)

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

  test "enrolls the account's own first key with its app-password session, and saves it", ctx do
    answer(200, %{
      "did" => @me,
      "loginKey" => "did:key:zDnaeScoutKey",
      "enrolledAt" => "2026-12-02T17:30:00.000Z"
    })

    assert {:ok, result} = enroll(ctx)

    key_file = Spaces.key_path(@me)
    assert result.key_file == key_file
    assert result.login_key == "did:key:zDnaeScoutKey"
    assert result.fingerprint =~ ~r/\A[A-Z2-7]{4}-[A-Z2-7]{4}\z/
    assert result.enrolled_at == "2026-12-02T17:30:00.000Z"
    assert result.saved_as == ["scout"]

    # The key is where the helper finds it, and only there.
    assert File.exists?(key_file)
    refute File.exists?(key_file <> ".next")
    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
    assert saved["key_file"] == key_file
    assert saved["password"] == "app-password"

    # The proof binds the account to itself, at its PDS, for this method.
    assert_received {:proved, %{iss: @me, sub: @me, aud: @pds, lxm: "town.delve.agent.enrollKey"}}

    # One POST to its own PDS, with its own bearer token and no proxy.
    assert [{:request, :post, url, headers, body}] = sent()
    assert url == "https://pds.delve.town/xrpc/town.delve.agent.enrollKey"
    assert headers["authorization"] == "Bearer app-password-jwt"
    refute Map.has_key?(headers, "atproto-proxy")

    assert Jason.decode!(Jason.encode!(body)) == %{
             "did" => @me,
             "loginKey" => "did:key:zDnaeScoutKey",
             "loginKeyProof" => "proof-jwt"
           }

    text = AtMcp.Reading.written("enroll_own_key", Jason.decode!(Jason.encode!(result)))
    assert text =~ "Enrolled this account's own login key"
    assert text =~ "can't change the account's handle, email or status"
    assert text =~ "stops working if the app password it was enrolled with is deleted"
    assert text =~ "at_mcp-accounts forget-password NAME"
    assert text =~ "that app password must stay at the PDS"
    refute text =~ ~r/revoke/i
  end

  test "each of the PDS's refusals is said with its code, and no key is kept", ctx do
    cases = [
      {403, "KeyPresent", nil, "login_key_exists", "already has a live login key"},
      {403, "AgentStopped", nil, "agent_stopped", "this account is stopped"},
      {403, "SessionRevoked", nil, "session_revoked", "sessions were revoked"},
      {401, "ExpiredToken", "This session was revoked", "session_revoked",
       "sessions were revoked"},
      {400, "InvalidKeyProof", nil, "invalid_key_proof", "didn't accept the new key's proof"},
      {400, "KeyInUse", nil, "key_in_use", "enrolled on another account"},
      {429, "RateLimitExceeded", nil, "own_key_rate_limited", "limiting key enrollments"},
      {501, "MethodNotImplemented", nil, "own_key_not_served", "hasn't been upgraded"},
      # A PDS without #438: an app password's self call fails its auth check,
      # and a full session's on an account with a principal is NotPrincipal.
      {400, "InvalidToken", "Bad token scope", "own_key_not_served", "hasn't been upgraded"},
      {403, "NotPrincipal", "not the principal", "own_key_not_served", "hasn't been upgraded"}
    ]

    for {status, name, message, code, said} <- cases do
      answer(status, %{"error" => name, "message" => message || "the PDS's words"})

      assert {:error, %Failure{kind: :refused, message: text} = failure} = enroll(ctx), name
      assert text =~ "Nothing changed: "
      assert text =~ said, name
      assert Atom.to_string(failure.detail) == code, name

      {:ok, response, :state} = AtMcp.MCP.Tools.respond({:error, failure}, :state)
      assert response.isError
      assert response.structuredContent.code == code, name

      refute File.exists?(Spaces.key_path(@me)), name
      refute File.exists?(Spaces.key_path(@me) <> ".next"), name
    end

    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
    refute Map.has_key?(saved, "key_file")
  end

  test "an InvalidToken or ExpiredToken that isn't the not-upgraded or revoked pair stays the PDS's",
       ctx do
    for {status, name, message} <- [
          {400, "InvalidToken", "Malformed token"},
          {401, "ExpiredToken", "Token has expired"}
        ] do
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
             Spaces.enroll_own_key(ctx.session, helper: broken, accounts_file: ctx.accounts)

    refute File.exists?(Spaces.key_path(@me) <> ".next")
    assert [] = sent()
  end

  test "refused before anything is sent: another network, another kind of session, a key kept here",
       ctx do
    Application.put_env(:at_mcp, :network, :bluesky)
    assert {:error, %Failure{detail: :spaces_not_served, message: off}} = enroll(ctx)
    assert off =~ "Nothing was sent"
    Application.put_env(:at_mcp, :network, :delve)

    oauth = struct(ProtoRune.Atproto.OAuth.Session, did: @me, handle: "scout.delve.town")
    assert {:error, %Failure{detail: :app_password_needed, message: m}} = enroll(ctx, oauth)
    assert m =~ "Nothing was sent"

    File.write!(Spaces.key_path(@me), "{}")
    assert {:error, %Failure{detail: :key_kept_here, message: kept}} = enroll(ctx)
    assert kept =~ "at_mcp-accounts key NAME --key-file"
    assert File.read!(Spaces.key_path(@me)) == "{}"

    assert [] = sent()
  end

  describe "at_mcp-accounts enroll-own-key" do
    test "signs in with the stored app password, enrolls, saves the key and checks it signs in",
         ctx do
      answer(200, %{
        "did" => @me,
        "loginKey" => "did:key:zDnaeScoutKey",
        "enrolledAt" => "2026-12-02T17:30:00.000Z"
      })

      owner = self()

      deps = [
        node_check: fn -> :ok end,
        login: fn handle, password, opts ->
          send(owner, {:login, handle, password, opts})
          {:ok, ctx.session}
        end,
        pairing: %{helper: helper(), get_json: fn _ -> {:error, :unused} end},
        key_login: fn did, key_file ->
          send(owner, {:key_login, did, key_file})
          {:ok, %{did: did}}
        end
      ]

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 ["--file", ctx.accounts, "enroll-own-key", "scout"],
                 deps
               )

      assert_received {:login, "scout.delve.town", "app-password", _}
      key_file = Spaces.key_path(@me)
      assert_received {:key_login, @me, ^key_file}
      assert result.key_file == key_file
      assert result.signs_in_with_key
      assert result.message =~ "can't change the account's handle, email or status"
      assert result.next =~ "forget-password scout"
      assert result.next =~ "it must stay at the PDS"

      {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
      assert saved["key_file"] == key_file

      # Again: it has a key now, so nothing is sent.
      assert {:error, :has_login_key} =
               AtMcp.AccountSetup.execute(
                 ["--file", ctx.accounts, "enroll-own-key", "scout"],
                 deps
               )

      assert AtMcp.AccountSetup.said(:has_login_key) =~ "only a first key"
    end

    test "refuses a sign-in that turns out to be another account, and says when the key didn't sign in",
         ctx do
      answer(200, %{
        "did" => @me,
        "loginKey" => "did:key:zDnaeScoutKey",
        "enrolledAt" => "2026-12-02T17:30:00.000Z"
      })

      other = %{ctx.session | did: "did:plc:someoneelsexxxxxxxxxxxx"}

      deps = [
        node_check: fn -> :ok end,
        login: fn _, _, _ -> {:ok, other} end,
        pairing: %{helper: helper(), get_json: fn _ -> {:error, :unused} end}
      ]

      assert {:error, :account_identity_changed} =
               AtMcp.AccountSetup.execute(
                 ["--file", ctx.accounts, "enroll-own-key", "scout"],
                 deps
               )

      assert [] = sent()

      deps =
        deps
        |> Keyword.put(:login, fn _, _, _ -> {:ok, ctx.session} end)
        |> Keyword.put(:key_login, fn _, _ ->
          {:error, AtMcp.Effects.Failure.new(:auth_refused, detail: "key_refused")}
        end)

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 ["--file", ctx.accounts, "enroll-own-key", "scout"],
                 deps
               )

      refute result.signs_in_with_key
      assert result.key_saved
      assert result.message =~ "didn't sign in yet here"
    end
  end
end
