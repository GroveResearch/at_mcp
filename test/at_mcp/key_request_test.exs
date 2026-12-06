defmodule AtMcp.KeyRequestTest do
  @moduledoc """
  A new login key asked of the agent's principals (`AtMcp.KeyRequest`,
  `at_mcp-accounts request-key NAME`, `--code`, `--resume`, `--cancel`): the
  town PDS's `sendRequest` with `kind: "key"`, filed from the agent's root
  session or with a principal's replacement code, the key code printed for
  the principal, every named refusal, and the key saved once it signs in.

  The session path goes through the real `AtMcp.ATProto.agent_route/3`
  against a stub HTTP client that records each request; the helper, the
  PDS's reads and the unauthenticated POST are functions.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.KeyRequest

  # The worked example of the join key code (#agents-and-spaces): this DID
  # and this did:key give DWPJ-X65Z.
  @agent "did:plc:agentexampleaaaaaaaaaaaa"
  @did_key "did:key:zDnaebhtjSgCXgN3uPg8pNTv5CCrxKvR3sZPYpYH3PyTqrgcb"
  @key_code "DWPJ-X65Z"
  @principal "did:plc:principalxxxxxxxxxxxxxx"
  @service "https://pds.delve.town"
  # The town PDS in config/test.exs: an agent hosted there.
  @pds "did:web:pds.test"
  @send "town.delve.agent.sendRequest"

  defmodule HTTP do
    def request(method, url, opts) do
      owner = Application.fetch_env!(:at_mcp, :key_request_test_owner)
      headers = Map.new(Keyword.get(opts, :headers, []), fn {k, v} -> {String.downcase(k), v} end)
      send(owner, {:request, method, url, headers, Keyword.get(opts, :json)})

      {status, body} =
        if url =~ "town.delve.agent.sendRequest",
          do:
            Application.get_env(
              :at_mcp,
              :key_request_test_answer,
              {200,
               %{
                 "status" => "pendingApproval",
                 "principals" => ["did:plc:principalxxxxxxxxxxxxxx"]
               }}
            ),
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

    dir = Path.join(System.tmp_dir!(), "key-request-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    keys = Path.join(dir, "keys")
    File.mkdir_p!(keys)
    accounts = Path.join(dir, "accounts.json")
    old_key = Path.join(keys, "old-key.json")
    File.write!(old_key, ~s({"old":"key"}))
    File.chmod!(old_key, 0o600)

    Application.put_env(:proto_rune, :http_client, HTTP)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :keys_dir, keys)
    Application.put_env(:at_mcp, :key_request_test_owner, self())
    :persistent_term.put({AtMcp.Spaces, :service_did, @service}, @pds)

    {:ok, _} =
      AtMcp.AccountConfig.add(accounts, %{
        "id" => "scout",
        "did" => @agent,
        "handle" => "scout.delve.town",
        "service" => @service,
        "key_file" => old_key
      })

    on_exit(fn ->
      for {app, key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(app, key, v)
          :error -> Application.delete_env(app, key)
        end
      end

      for k <- [:key_request_test_owner, :key_request_test_answer],
          do: Application.delete_env(:at_mcp, k)

      :persistent_term.erase({AtMcp.Spaces, :service_did, @service})
      File.rm_rf!(dir)
    end)

    %{
      accounts: accounts,
      old_key: old_key,
      pending: Path.join(keys, "request-key-scout.json"),
      session: %ProtoRune.Atproto.Session{
        did: @agent,
        handle: "scout.delve.town",
        access_jwt: "root-session-jwt",
        refresh_jwt: "unused",
        service_url: @service <> "/xrpc"
      }
    }
  end

  # The helper and the PDS's reads, each telling the test what it was asked.
  defp deps(extra \\ %{}) do
    test = self()

    %{
      helper: fn
        "key.generate", %{keyFile: file} = p ->
          send(test, {:helper, "key.generate", p})
          File.mkdir_p!(Path.dirname(file))
          File.write!(file, ~s({"new":"key"}))
          File.chmod!(file, 0o600)
          {:ok, %{"didKey" => @did_key}}

        "key.public", p ->
          send(test, {:helper, "key.public", p})
          {:ok, %{"didKey" => @did_key}}

        "key.prove", p ->
          send(test, {:helper, "key.prove", p})
          {:ok, %{"proof" => "proof-jwt"}}
      end,
      get_json: fn
        @service <> "/xrpc/com.atproto.server.describeServer" -> {:ok, %{"did" => @pds}}
        url -> flunk("unexpected GET #{url}")
      end
    }
    |> Map.merge(extra)
  end

  defp answer(status, body),
    do: Application.put_env(:at_mcp, :key_request_test_answer, {status, body})

  # The body as it goes on the wire (proto_rune keeps some keys as atoms).
  defp wire(body), do: body |> Jason.encode!() |> Jason.decode!()

  defp sent do
    receive_all()
    |> Enum.filter(fn {:request, _, url, _, _} -> url =~ @send end)
  end

  defp receive_all(acc \\ []) do
    receive do
      {:request, _, _, _, _} = r -> receive_all([r | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp cli(ctx, args, deps_extra \\ %{}, more \\ []) do
    AtMcp.AccountSetup.execute(
      ["--file", ctx.accounts | args],
      [
        node_check: fn -> :ok end,
        pairing: deps(deps_extra),
        key_session: fn %{"did" => @agent} -> {:ok, ctx.session, fn -> :ok end} end
      ] ++ more
    )
  end

  # --- filing from the agent's own session ---

  test "files kind key with the new key and its proof (iss the key, sub the agent, aud the PDS, lxm sendRequest), from the root session",
       ctx do
    assert {:ok, filed} = KeyRequest.file(ctx.session, ctx.pending, "@Boss.Delve.Town", deps())

    assert_received {:helper, "key.generate", %{keyFile: pending}}
    assert pending == ctx.pending

    assert_received {:helper, "key.prove", proof}
    assert proof.iss == @did_key
    assert proof.sub == @agent
    assert proof.aud == @pds
    assert proof.lxm == @send
    assert proof.keyFile == ctx.pending

    assert [{:request, :post, url, headers, body}] = sent()
    assert url == @service <> "/xrpc/" <> @send
    # The agent's own session, sent to its own PDS (no proxy to the AppView).
    assert headers["authorization"] == "Bearer root-session-jwt"
    refute Map.has_key?(headers, "atproto-proxy")

    assert wire(body) == %{
             "kind" => "key",
             "loginKey" => @did_key,
             "loginKeyProof" => "proof-jwt",
             "principal" => "boss.delve.town"
           }

    assert filed.login_key == @did_key
    assert filed.principals == [@principal]
  end

  test "the key code is the join code over the agent's DID and the new key (the worked example), never the key-only fingerprint",
       ctx do
    assert {:ok, filed} = KeyRequest.file(ctx.session, ctx.pending, nil, deps())
    assert filed.key_code == @key_code
    assert filed.key_code == AtMcp.Pairing.join_code(@agent, @did_key)
    refute filed.key_code == AtMcp.Pairing.fingerprint(@did_key)
  end

  test "without a principal the request names none (it goes to all of them); a kept key is asked with again",
       ctx do
    File.write!(ctx.pending, ~s({"kept":"key"}))

    assert {:ok, _} = KeyRequest.file(ctx.session, ctx.pending, nil, deps())
    assert [{:request, :post, _, _, body}] = sent()
    refute Map.has_key?(wire(body), "principal")

    # The key kept from an earlier try is the one asked with: none is made.
    assert_received {:helper, "key.public", %{keyFile: _}}
    refute_received {:helper, "key.generate", _}
    assert File.read!(ctx.pending) == ~s({"kept":"key"})
  end

  test "each of sendRequest's refusals from the session has its own code and words; nothing filed",
       ctx do
    cases = [
      {400, "RootCredentialRequired", :refused, :root_credential_required,
       "never an app password"},
      {400, "InvalidKeyProof", :refused, :invalid_key_proof, "clock"},
      {400, "KeyInUse", :refused, :key_in_use, "Delete the pending key (#{ctx.pending})"},
      {400, "UnsupportedKeyType", :refused, :unsupported_key_type, "P-256"},
      {400, "NoPrincipal", :refused, :no_principal, "no principal by a live pair"},
      {400, "NotAPrincipal", :refused, :not_a_principal, "Leave --principal out"},
      {429, "RateLimitExceeded", :refused, :key_request_rate_limited, "limiting"},
      {501, "MethodNotImplemented", :refused, :key_requests_not_served,
       "doesn't take key requests yet"},
      {503, "ReplayCheckUnavailable", :indeterminate, :replay_check_unavailable,
       "Nothing was filed"}
    ]

    for {status, name, kind, code, said} <- cases do
      answer(status, %{"error" => name, "message" => "the PDS's words"})

      assert {:error, %Failure{kind: ^kind, detail: ^code, message: text}} =
               KeyRequest.file(ctx.session, ctx.pending, nil, deps()),
             name

      assert text =~ "Nothing was filed", name
      assert text =~ said, name
    end
  end

  test "a 5xx or a lost answer is unknown: said so, and the same command asks with the same key",
       ctx do
    answer(502, %{"error" => "InternalServerError", "message" => "upstream failed"})

    assert {:error, %Failure{kind: :indeterminate, message: text}} =
             KeyRequest.file(ctx.session, ctx.pending, nil, deps())

    assert text =~ "isn't known whether the request was filed"
    assert text =~ "same key"
    assert File.exists?(ctx.pending)
  end

  # --- filing with a principal's replacement code, with no session ---

  test "with a code: an unauthenticated POST with agent, principal, the normalized code, the key and its proof",
       ctx do
    test = self()

    post = fn url, body ->
      send(test, {:posted, url, body})
      {:ok, %{"status" => "pendingApproval", "principals" => [@principal, "did:plc:other"]}}
    end

    assert {:ok, filed} =
             KeyRequest.file_with_code(
               @service <> "/",
               @agent,
               %{principal: "@Boss.delve.town", code: "abcd efgh-jkmn"},
               ctx.pending,
               deps(%{post_json: post})
             )

    assert_received {:posted, url, body}
    assert url == @service <> "/xrpc/" <> @send

    assert body == %{
             "kind" => "key",
             "agent" => @agent,
             "principal" => "boss.delve.town",
             "code" => "ABCDEFGHJKMN",
             "loginKey" => @did_key,
             "loginKeyProof" => "proof-jwt"
           }

    assert_received {:helper, "key.prove", %{sub: @agent, aud: @pds, lxm: @send, iss: @did_key}}
    assert filed.key_code == @key_code
    assert filed.principals == [@principal, "did:plc:other"]
    # Nothing went through a session.
    assert [] = sent()
  end

  test "a code that isn't one is refused before any key is made or anything sent", ctx do
    post = fn _, _ -> flunk("sent") end

    assert {:error, %Failure{kind: :refused, detail: :invalid_code}} =
             KeyRequest.file_with_code(
               @service,
               @agent,
               %{principal: "boss.delve.town", code: "NOT-A-CODE"},
               ctx.pending,
               deps(%{post_json: post})
             )

    refute_received {:helper, "key.generate", _}
    refute File.exists?(ctx.pending)
  end

  test "each refusal of the code path has its own code; NotAPrincipal says the principal is no longer one",
       ctx do
    cases = [
      {400, "InvalidCode", :invalid_code, "Replace key again"},
      {400, "NotAPrincipal", :not_a_principal, "no longer this agent's principal"},
      {400, "AccountNotFound", :account_not_found, "doesn't host the agent"},
      {400, "KeyInUse", :key_in_use, "Delete the pending key"},
      {400, "InvalidKeyProof", :invalid_key_proof, "clock"},
      {429, nil, :key_request_rate_limited, "limiting"},
      {404, nil, :key_requests_not_served, "doesn't take key requests yet"}
    ]

    for {status, name, code, said} <- cases do
      body = if name, do: %{"error" => name}, else: %{}
      post = fn _, _ -> {:error, {:http, status, body}} end

      assert {:error, %Failure{kind: :refused, detail: ^code, message: text}} =
               KeyRequest.file_with_code(
                 @service,
                 @agent,
                 %{principal: @principal, code: "ABCD-EFGH-JKMN"},
                 ctx.pending,
                 deps(%{post_json: post})
               ),
             inspect(name)

      assert text =~ said, inspect(name)
    end

    # Unknown: a lost answer may have spent the code; --resume is the way on.
    post = fn _, _ -> {:error, :timeout} end

    assert {:error, %Failure{kind: :indeterminate, message: text}} =
             KeyRequest.file_with_code(
               @service,
               @agent,
               %{principal: @principal, code: "ABCD-EFGH-JKMN"},
               ctx.pending,
               deps(%{post_json: post})
             )

    assert text =~ "InvalidCode"
    assert text =~ "--resume"
  end

  # --- at_mcp-accounts request-key ---

  test "request-key NAME files from the current key's session and prints the key code and how to finish",
       ctx do
    assert {:ok, result} = cli(ctx, ["request-key", "scout", "--principal", "boss.delve.town"])

    assert result.status == "pendingApproval"
    assert result.key_code == @key_code
    assert result.pending_key_file == ctx.pending
    assert result.message =~ "Key code: #{@key_code}"
    assert result.message =~ "another channel"
    assert result.message =~ "@boss.delve.town"
    assert result.next =~ "at_mcp-accounts request-key scout --resume"

    assert [{:request, :post, _, _, body}] = sent()
    assert %{"kind" => "key", "principal" => "boss.delve.town"} = wire(body)

    # The account isn't touched until the key is approved.
    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
    assert saved["key_file"] == ctx.old_key
    assert File.read!(ctx.old_key) == ~s({"old":"key"})
  end

  test "the default key session signs in for sendRequest on the agent's own PDS, and a refused current key says the two ways on",
       ctx do
    test = self()

    helper = fn
      "oauth.login", p ->
        send(test, {:oauth_login, p})

        {:error,
         Failure.new(:auth_refused,
           detail: "key_refused",
           message: "the PDS refused this account's login key (AgentStopped)."
         )}

      "oauth.logout", _ ->
        {:ok, %{}}

      name, p ->
        send(test, {:helper, name, p})
        {:ok, %{}}
    end

    assert {:error, {:request_key_old_key_refused, "scout"} = reason} =
             AtMcp.AccountSetup.execute(
               ["--file", ctx.accounts, "request-key", "scout"],
               node_check: fn -> :ok end,
               pairing: %{deps() | helper: helper}
             )

    assert_received {:oauth_login, %{account: @agent, keyFile: key_file, scope: scope}}
    assert key_file == ctx.old_key
    assert scope =~ "rpc:#{@send}?aud=#{URI.encode_www_form(@pds <> "#atproto_pds")}"

    # Nothing was made or sent.
    refute_received {:helper, "key.generate", _}
    assert [] = sent()

    text = AtMcp.AccountSetup.message_for(reason)
    assert text =~ "request-key scout --code"
    assert text =~ "--password-stdin"
  end

  test "with no key here and no password, nothing is made or sent, and the two ways are said",
       ctx do
    {:ok, _} =
      AtMcp.AccountConfig.update(ctx.accounts, "scout", %{
        "id" => "scout",
        "did" => @agent,
        "handle" => "scout.delve.town",
        "service" => @service,
        "password" => "app-password"
      })

    assert {:error, {:request_key_no_root, "scout"} = reason} =
             cli(ctx, ["request-key", "scout"])

    refute_received {:helper, "key.generate", _}
    assert [] = sent()
    assert AtMcp.AccountSetup.message_for(reason) =~ "--password-stdin"
  end

  test "--password-stdin signs in with the main password for one full session, never stored",
       ctx do
    test = self()

    login = fn handle, password, opts ->
      send(test, {:login, handle, password, opts})
      {:ok, ctx.session}
    end

    assert {:ok, %{key_code: @key_code}} =
             cli(ctx, ["request-key", "scout", "--password-stdin"], %{},
               password: fn -> "main password \n" end,
               login: login
             )

    # A password may end in spaces: only the line's end goes.
    assert_received {:login, "scout.delve.town", "main password ", [service: @service]}
    assert [{:request, :post, _, %{"authorization" => "Bearer root-session-jwt"}, _}] = sent()
    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
    refute Map.has_key?(saved, "password")
  end

  test "request-key --code takes what the principal gave as it is; a mismatched --principal or none is refused locally",
       ctx do
    test = self()

    post = fn _url, body ->
      send(test, {:posted, body})
      {:ok, %{"status" => "pendingApproval", "principals" => [@principal]}}
    end

    assert {:ok, result} =
             cli(
               ctx,
               ["request-key", "scout", "--code", "ABCD-EFGH-JKMN for @boss.delve.town"],
               %{
                 post_json: post
               }
             )

    assert_received {:posted, %{"principal" => "boss.delve.town", "code" => "ABCDEFGHJKMN"}}
    assert result.key_code == @key_code
    assert result.message =~ "stays stopped"
    # No session: the current key isn't asked for one.
    assert [] = sent()

    assert {:error, {:code_principal_mismatch, "boss.delve.town", "someone.else"}} =
             cli(ctx, [
               "request-key",
               "scout",
               "--code",
               "ABCD-EFGH-JKMN for @boss.delve.town",
               "--principal",
               "someone.else"
             ])

    assert {:error, :key_request_principal_missing} =
             cli(ctx, ["request-key", "scout", "--code", "ABCD-EFGH-JKMN"])

    refute_received {:posted, _}
  end

  test "--resume before approval says it waits, with the key code, and changes nothing", ctx do
    File.write!(ctx.pending, ~s({"new":"key"}))

    refused = fn @agent, _ ->
      {:error,
       Failure.new(:auth_refused,
         detail: "key_refused",
         message: "the PDS refused this account's login key (invalid_grant)."
       )}
    end

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: refused)

    assert result.status == "pendingApproval"
    assert result.key_code == @key_code
    assert result.message =~ "Not approved yet"
    assert File.exists?(ctx.pending)
    assert File.read!(ctx.old_key) == ~s({"old":"key"})
  end

  test "--resume once approved puts the new key in the account's key file and drops the pending one",
       ctx do
    File.write!(ctx.pending, ~s({"new":"key"}))
    File.chmod!(ctx.pending, 0o600)
    test = self()

    signs_in = fn did, key_file ->
      send(test, {:signed_in_with, key_file})
      {:ok, %{did: did}}
    end

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: signs_in)

    assert_received {:signed_in_with, pending}
    assert pending == ctx.pending
    assert result.status == "approved"
    assert result.key_file == ctx.old_key
    assert result.message =~ "Approved"
    assert File.read!(ctx.old_key) == ~s({"new":"key"})
    refute File.exists?(ctx.pending)

    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
    assert saved["key_file"] == ctx.old_key
  end

  test "--resume: an approved key on an agent still stopped by another stop is saved, and says so",
       ctx do
    File.write!(ctx.pending, ~s({"new":"key"}))
    File.chmod!(ctx.pending, 0o600)

    stopped = fn @agent, _ ->
      {:error,
       Failure.new(:auth_refused,
         detail: "key_refused",
         message:
           "the PDS refused this account's login key (AgentStopped). Its principal may have stopped the agent"
       )}
    end

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: stopped)

    assert result.status == "approved"
    assert result.message =~ "still stopped"
    assert File.read!(ctx.old_key) == ~s({"new":"key"})
    refute File.exists?(ctx.pending)
  end

  test "--resume with no request here, and --cancel, each say plainly what they found", ctx do
    assert {:error, {:no_key_request, "scout"}} = cli(ctx, ["request-key", "scout", "--resume"])
    assert {:error, {:no_key_request, "scout"}} = cli(ctx, ["request-key", "scout", "--cancel"])

    File.write!(ctx.pending, ~s({"new":"key"}))

    assert {:ok, %{status: "cancelled", message: text}} =
             cli(ctx, ["request-key", "scout", "--cancel"])

    assert text =~ "decline"
    refute File.exists?(ctx.pending)
    assert File.read!(ctx.old_key) == ~s({"old":"key"})
  end
end
