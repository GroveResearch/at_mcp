defmodule AtMcp.KeyRequestTest do
  @moduledoc """
  A new login key for an agent whose key a principal replaced
  (`AtMcp.KeyRequest`, `at_mcp-accounts request-key NAME --code LINE`,
  `--resume`, `--cancel`): the town PDS's `sendRequest` with `kind: "key"`,
  filed with no session and the principal's Replace key code, the key code
  printed for the principal, every named refusal, and the key saved once it
  signs in. The helper, the PDS's reads and the unauthenticated POST are
  functions here.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.KeyRequest

  # The worked example of the join key code (#agents-and-spaces): this DID
  # and this did:key give DWPJ-X65Z.
  @agent "did:plc:agentexampleaaaaaaaaaaaa"
  @did_key "did:key:zDnaebhtjSgCXgN3uPg8pNTv5CCrxKvR3sZPYpYH3PyTqrgcb"
  @key_code "DWPJ-X65Z"
  @principal "did:plc:principalaaaaaaaaaaaaaaa"
  @other "did:plc:anotheragentaaaaaaaaaaaa"
  @service "https://pds.delve.town"
  @pds "did:web:pds.test"
  @send "town.delve.agent.sendRequest"
  @line "Code ABCD-EFGH-JKMN for @scout.delve.town from @boss.delve.town"

  setup do
    saved = for k <- [:network, :keys_dir], do: {k, Application.fetch_env(:at_mcp, k)}

    dir = Path.join(System.tmp_dir!(), "key-request-#{System.unique_integer([:positive])}")
    keys = Path.join(dir, "keys")
    File.mkdir_p!(keys)
    accounts = Path.join(dir, "accounts.json")
    old_key = Path.join(keys, "old-key.json")
    File.write!(old_key, ~s({"old":"key"}))
    File.chmod!(old_key, 0o600)

    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :keys_dir, keys)

    {:ok, _} =
      AtMcp.AccountConfig.add(accounts, %{
        "id" => "scout",
        "did" => @agent,
        "handle" => "scout.delve.town",
        "service" => @service,
        "key_file" => old_key
      })

    on_exit(fn ->
      for {k, v} <- saved do
        case v do
          {:ok, v} -> Application.put_env(:at_mcp, k, v)
          :error -> Application.delete_env(:at_mcp, k)
        end
      end

      File.rm_rf!(dir)
    end)

    %{accounts: accounts, old_key: old_key, pending: Path.join(keys, "request-key-scout.json")}
  end

  # The helper, the PDS's reads and its POST, each telling the test what it
  # was asked. The POST answers `answer` (filed, by default).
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
        @service <> "/xrpc/com.atproto.server.describeServer" ->
          {:ok, %{"did" => @pds}}

        @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.delve.town" ->
          send(test, :resolved)
          {:ok, %{"did" => @agent}}

        url ->
          flunk("unexpected GET #{url}")
      end,
      post_json: fn url, body ->
        send(test, {:posted, url, body})
        {:ok, %{"status" => "pendingApproval", "principals" => [@principal]}}
      end
    }
    |> Map.merge(extra)
  end

  defp refusing(status, body),
    do: deps(%{post_json: fn _, _ -> {:error, {:http, status, body}} end})

  defp file(ctx, deps, code \\ "ABCD-EFGH-JKMN", principal \\ "@Boss.delve.town"),
    do:
      KeyRequest.file(
        @service,
        @agent,
        %{principal: principal, code: code},
        ctx.pending,
        deps
      )

  # A requested key kept here, filed for `did`.
  defp pending_for(ctx, did \\ @agent) do
    File.write!(ctx.pending, ~s({"new":"key"}))
    File.chmod!(ctx.pending, 0o600)
    File.write!(ctx.pending <> ".did", did)
  end

  defp cli(ctx, args, deps_extra \\ %{}, more \\ []) do
    AtMcp.AccountSetup.execute(
      ["--file", ctx.accounts | args],
      [node_check: fn -> :ok end, pairing: deps(deps_extra)] ++ more
    )
  end

  # --- filing ---

  test "files kind key with no session: agent, principal, the normalized code, the new key and its proof (iss the key, sub the agent, aud the PDS, lxm sendRequest)",
       ctx do
    assert {:ok, filed} = file(ctx, deps(), "abcd efgh-jkmn")

    assert_received {:helper, "key.generate", %{keyFile: pending}}
    assert pending == ctx.pending

    assert_received {:helper, "key.prove", proof}
    assert proof.iss == @did_key
    assert proof.sub == @agent
    assert proof.aud == @pds
    assert proof.lxm == @send
    assert proof.keyFile == ctx.pending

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

    assert filed.login_key == @did_key
    assert filed.principals == [@principal]
  end

  test "the key code is the join code over the agent's DID and the new key (the worked example), never the key-only fingerprint",
       ctx do
    assert {:ok, filed} = file(ctx, deps())
    assert filed.key_code == @key_code
    assert filed.key_code == AtMcp.Pairing.join_code(@agent, @did_key)
    refute filed.key_code == AtMcp.Pairing.fingerprint(@did_key)
  end

  test "a kept key is asked with again; none is made", ctx do
    File.write!(ctx.pending, ~s({"kept":"key"}))

    assert {:ok, _} = file(ctx, deps())
    assert_received {:helper, "key.public", %{keyFile: _}}
    refute_received {:helper, "key.generate", _}
    assert File.read!(ctx.pending) == ~s({"kept":"key"})
  end

  test "a code that isn't one is refused before any key is made or anything sent", ctx do
    assert {:error, %Failure{kind: :refused, detail: :invalid_code}} =
             file(ctx, deps(%{post_json: fn _, _ -> flunk("sent") end}), "NOT-A-CODE")

    refute_received {:helper, "key.generate", _}
    refute File.exists?(ctx.pending)
  end

  test "each of sendRequest's refusals has its own code and words; nothing filed", ctx do
    cases = [
      {400, "ReplaceKeyRequired", :refused, :replace_key_required, "Replace key"},
      {400, "RootCredentialRequired", :refused, :replace_key_required, "Replace key"},
      {400, "KeyRequestPending", :refused, :key_request_pending,
       "a key request is already waiting; if it isn't yours, have a principal replace the key"},
      {400, "InvalidCode", :refused, :invalid_code, "Replace key again"},
      {400, "NotAPrincipal", :refused, :not_a_principal, "no longer this agent's principal"},
      {400, "AccountNotFound", :refused, :account_not_found, "doesn't host the agent"},
      {400, "InvalidKeyProof", :refused, :invalid_key_proof, "clock"},
      {400, "KeyInUse", :refused, :key_in_use, "Delete the pending key (#{ctx.pending})"},
      {400, "UnsupportedKeyType", :refused, :unsupported_key_type, "P-256"},
      {400, "NoPrincipal", :refused, :no_principal, "no principal by a live pair"},
      {401, "AuthRequired", :refused, :code_request_incomplete, "--principal and --code"},
      {429, "RateLimitExceeded", :refused, :key_request_rate_limited, "limiting"},
      {429, nil, :refused, :key_request_rate_limited, "limiting"},
      {501, "MethodNotImplemented", :refused, :key_requests_not_served,
       "doesn't take key requests yet"},
      {404, nil, :refused, :key_requests_not_served, "doesn't take key requests yet"},
      {503, "ReplayCheckUnavailable", :indeterminate, :replay_check_unavailable,
       "Nothing was filed"}
    ]

    for {status, name, kind, code, said} <- cases do
      body = if name, do: %{"error" => name, "message" => "the PDS's words"}, else: %{}

      assert {:error, %Failure{kind: ^kind, detail: ^code, message: text}} =
               file(ctx, refusing(status, body)),
             inspect(name)

      assert text =~ "Nothing was filed", inspect(name)
      assert text =~ said, inspect(name)
    end
  end

  test "a 5xx or a lost answer is unknown: --resume if it was filed, and what a retry's answer means",
       ctx do
    for reason <- [{:http, 502, %{"error" => "InternalServerError"}}, :timeout] do
      assert {:error, %Failure{kind: :indeterminate, message: text}} =
               file(ctx, deps(%{post_json: fn _, _ -> {:error, reason} end}))

      assert text =~ "isn't known whether the request was filed"
      assert text =~ "--resume"
      assert text =~ "the code is used"
      assert text =~ "Replace key again"
      assert File.exists?(ctx.pending)
    end
  end

  # --- at_mcp-accounts request-key ---

  # With --did, the PDS is the one the DID document names: a --service
  # elsewhere, or a PDS that isn't https, gets nothing, before any key is
  # made (#cutover-security-review).
  test "request-key NAME --did refuses a --service other than the DID document's PDS, or a PDS that isn't https",
       ctx do
    doc = fn pds ->
      fn
        "https://plc.directory/" <> _ ->
          {:ok,
           %{
             "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => pds}],
             "alsoKnownAs" => []
           }}

        url ->
          flunk("unexpected GET #{url}")
      end
    end

    line = "Code ABCD-EFGH-JKMN for #{@other} from @boss.delve.town"

    assert {:error, {:service_not_did, "https://evil.example", @service}} =
             cli(
               ctx,
               [
                 "request-key",
                 "other",
                 "--did",
                 @other,
                 "--service",
                 "https://evil.example",
                 "--code",
                 line
               ],
               %{get_json: doc.(@service)}
             )

    assert {:error, {:service_not_https, "http://pds.example"}} =
             cli(ctx, ["request-key", "other", "--did", @other, "--code", line], %{
               get_json: doc.("http://pds.example")
             })

    refute_received {:helper, "key.generate", _}
    refute_received {:posted, _, _}
  end

  test "request-key NAME without a code makes and sends nothing, and says Replace key and --code",
       ctx do
    for args <- [[], ["--principal", "boss.delve.town"]] do
      assert {:error, {:key_request_code_required, "scout"} = reason} =
               cli(ctx, ["request-key", "scout" | args]),
             inspect(args)

      text = AtMcp.AccountSetup.message_for(reason)
      assert text =~ "Replace key"
      assert text =~ "--code"
    end

    refute_received {:helper, "key.generate", _}
    refute_received {:posted, _, _}
    refute File.exists?(ctx.pending)
  end

  test "--code reads the web's line exactly: Code / for / from in any case, names with or without @, the code's case, spaces and dashes ignored" do
    for {line, want} <- [
          {"Code ABCD-EFGH-JKMN for @scout.delve.town from @alice.delve.town",
           {:line, "ABCD-EFGH-JKMN", "scout.delve.town", "alice.delve.town"}},
          {"code abcd efgh jkmn FOR Scout.Delve.Town FROM did:plc:principalaaaaaaaaaaaaaaa",
           {:line, "abcd efgh jkmn", "scout.delve.town", @principal}},
          {"  CODE ABCDEFGHJKMN\tfor @#{@agent}  from @alice.delve.town \n",
           {:line, "ABCDEFGHJKMN", @agent, "alice.delve.town"}},
          {"ABCD-EFGH-JKMN", {:bare, "ABCD-EFGH-JKMN"}},
          {"abcd efgh jkmn", {:bare, "abcd efgh jkmn"}}
        ] do
      assert KeyRequest.read_code(line) == want, line
    end

    # Anything else is refused whole, never half-read.
    for line <- [
          # setup's own shape: a code for joining, not a replacement.
          "ABCD-EFGH-JKMN for @alice.delve.town",
          "Code ABCD-EFGH-JKMN for @scout.delve.town",
          "Code ABCD-EFGH-JKMN from @alice.delve.town for @scout.delve.town",
          "ABCD-EFGH-JKMN for @scout.delve.town from @alice.delve.town",
          "Code ABCD-EFGH-JKM for @scout.delve.town from @alice.delve.town",
          "Code ABCD-EFGH-JKMU for @scout.delve.town from @alice.delve.town",
          "Code ABCD-EFGH-JKMN for @scout.delve.town from @alice.delve.town please",
          "Key code ABCD-EFGH-JKMN for @scout.delve.town from @alice.delve.town",
          # A sentence's final period is not part of a handle.
          "Code ABCD-EFGH-JKMN for @scout.delve.town from @alice.delve.town.",
          "Code ABCD-EFGH-JKMN for @scout..delve.town from @alice.delve.town",
          "Code ABCD-EFGH-JKMN for @scout.delve.town from @alice",
          "Code ABCD-EFGH-JKMN for @-scout.delve.town from @alice.delve.town",
          "Code ABCD-EFGH-JKMN for did:plc:abc:%2F from @alice.delve.town",
          "Code ABCD-EFGH-JKMN for did:plc:short from @alice.delve.town",
          "Code ABCD-EFGH-JKMN for did:key:zDnaeX from @alice.delve.town",
          # A DID as it must be written: lower case.
          "Code ABCD-EFGH-JKMN for did:plc:AGENTEXAMPLEAAAAAAAAAAAA from @alice.delve.town",
          "Code ABCD-EFGH-JKMN for DID:PLC:agentexampleaaaaaaaaaaaa from @alice.delve.town",
          # A handle's last label isn't a number.
          "Code ABCD-EFGH-JKMN for @1.2 from @alice.delve.town",
          ""
        ] do
      assert KeyRequest.read_code(line) == {:error, :code_line_unreadable}, line
    end
  end

  test "request-key --code-stdin reads the Replace key line from one line of standard input; never with --code, --resume or --cancel",
       ctx do
    test = self()

    post = fn _url, body ->
      send(test, {:posted, body})
      {:ok, %{"status" => "pendingApproval", "principals" => [@principal]}}
    end

    line = "Code ABCD-EFGH-JKMN for @scout.delve.town from @boss.delve.town\n"

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--code-stdin"], %{post_json: post},
               code: fn -> line end
             )

    assert_received {:posted, %{"principal" => "boss.delve.town", "code" => "ABCDEFGHJKMN"}}
    assert result.key_code == @key_code

    assert {:error, :code_given_twice} =
             cli(ctx, ["request-key", "other", "--code-stdin", "--code", "ABCD-EFGH-JKMN"], %{},
               code: fn -> flunk("read stdin") end
             )

    for flag <- ["--resume", "--cancel"] do
      assert {:error, :key_request_flags} =
               cli(ctx, ["request-key", "scout", "--code-stdin", flag], %{},
                 code: fn -> flunk("read stdin") end
               )
    end

    assert {:error, :code_stdin_empty} =
             cli(ctx, ["request-key", "other", "--code-stdin"], %{}, code: fn -> "\n" end)

    refute_received {:posted, _}
    assert AtMcp.AccountSetup.message_for(:code_stdin_empty) =~ "request-key NAME --code-stdin"
  end

  test "request-key names the principal it asked by the handle that resolves back to them, else by DID",
       ctx do
    doc = fn handle ->
      {:ok,
       %{
         "id" => @principal,
         "alsoKnownAs" => ["at://" <> handle],
         "service" => [
           %{
             "id" => "#atproto_pds",
             "type" => "AtprotoPersonalDataServer",
             "serviceEndpoint" => @service
           }
         ]
       }}
    end

    directory = fn handle, resolves_to ->
      fn
        @service <> "/xrpc/com.atproto.server.describeServer" ->
          {:ok, %{"did" => @pds}}

        @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.delve.town" ->
          {:ok, %{"did" => @agent}}

        @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=" <> ^handle ->
          {:ok, %{"did" => resolves_to}}

        url ->
          if String.ends_with?(url, "/" <> @principal), do: doc.(handle), else: {:error, :nope}
      end
    end

    line = "Code ABCD-EFGH-JKMN for @scout.delve.town from @boss.delve.town"

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--code", line], %{
               get_json: directory.("boss.delve.town", @principal)
             })

    assert result.message =~ "Asked @boss.delve.town for a new login key for @scout.delve.town"
    assert result.principals == [@principal]

    # A document claiming a handle that resolves to someone else: the DID.
    File.rm(ctx.pending)
    File.rm(ctx.pending <> ".did")

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--code", line], %{
               get_json: directory.("boss.delve.town", "did:plc:someoneelseaaaaaaaaaaaa")
             })

    assert result.message =~ "Asked #{@principal} for a new login key"
    refute result.message =~ "@boss.delve.town for a new"
  end

  test "request-key --code with the web's line files for this agent, its principal from the line",
       ctx do
    test = self()

    post = fn _url, body ->
      send(test, {:posted, body})
      {:ok, %{"status" => "pendingApproval", "principals" => [@principal]}}
    end

    resolve = fn
      @service <> "/xrpc/com.atproto.server.describeServer" ->
        {:ok, %{"did" => @pds}}

      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.delve.town" ->
        send(test, :resolved)
        {:ok, %{"did" => @agent}}
    end

    assert {:ok, result} =
             cli(
               ctx,
               [
                 "request-key",
                 "scout",
                 "--code",
                 "Code ABCD-EFGH-JKMN for @scout.delve.town from @boss.delve.town"
               ],
               %{post_json: post, get_json: resolve}
             )

    assert_received :resolved

    assert_received {:posted,
                     %{
                       "agent" => @agent,
                       "principal" => "boss.delve.town",
                       "code" => "ABCDEFGHJKMN"
                     }}

    assert result.key_code == @key_code
    assert result.message =~ "stays stopped"
    # The principal whose handle couldn't be read (this test's directory
    # has no DID document for them) by DID.
    assert result.message =~ "Asked #{@principal} for a new login key"

    # The agent's DID in the line needs no lookup.
    assert {:ok, _} =
             cli(
               ctx,
               [
                 "request-key",
                 "scout",
                 "--code",
                 "code ABCDEFGHJKMN for #{@agent} from #{@principal}"
               ],
               %{post_json: post}
             )

    assert_received {:posted, %{"principal" => @principal}}

    # A bare code goes with --principal.
    assert {:ok, _} =
             cli(
               ctx,
               [
                 "request-key",
                 "scout",
                 "--code",
                 "ABCD-EFGH-JKMN",
                 "--principal",
                 "@Boss.delve.town"
               ],
               %{post_json: post}
             )

    assert_received {:posted, %{"principal" => "boss.delve.town"}}
  end

  test "request-key --code refuses before anything is made or sent: another agent's line, a mismatched --principal, a bare code alone, another shape",
       ctx do
    post = fn _, _ -> flunk("sent") end

    other_handle = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=other.delve.town" ->
        {:ok, %{"did" => "did:plc:anotheragentaaaaaaaaaaaa"}}

      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=gone.delve.town" ->
        {:error, {:http, 400, %{"error" => "InvalidRequest"}}}

      url ->
        flunk("unexpected GET #{url}")
    end

    for line <- [
          "Code ABCD-EFGH-JKMN for @other.delve.town from @boss.delve.town",
          "Code ABCD-EFGH-JKMN for @gone.delve.town from @boss.delve.town",
          "Code ABCD-EFGH-JKMN for did:plc:anotheragentaaaaaaaaaaaa from @boss.delve.town"
        ] do
      assert {:error, %Failure{kind: :refused, detail: :code_for_other_agent, message: m}} =
               cli(ctx, ["request-key", "scout", "--code", line], %{
                 post_json: post,
                 get_json: other_handle
               }),
             line

      assert m =~ "not this agent (#{@agent})"
    end

    assert {:error, {:code_principal_mismatch, "boss.delve.town", "someone.else"}} =
             cli(ctx, [
               "request-key",
               "scout",
               "--code",
               "Code ABCD-EFGH-JKMN for #{@agent} from @boss.delve.town",
               "--principal",
               "someone.else"
             ])

    assert {:error, :key_request_principal_missing} =
             cli(ctx, ["request-key", "scout", "--code", "ABCD-EFGH-JKMN"])

    assert {:error, :code_line_unreadable = reason} =
             cli(ctx, ["request-key", "scout", "--code", "ABCD-EFGH-JKMN for @boss.delve.town"])

    assert AtMcp.AccountSetup.message_for(reason) =~
             "Code ABCD-EFGH-JKLM for @agent.handle from @principal.handle"

    refute_received {:helper, "key.generate", _}
    refute File.exists?(ctx.pending)
  end

  test "--resume before approval says it waits, with the key code, and changes nothing", ctx do
    pending_for(ctx)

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
    pending_for(ctx)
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
    assert result.app_password_removed == false
    refute result.message =~ "app password"
  end

  test "--resume: an approved key outranks a saved app password, which leaves the entry, and the output says the PDS ended it",
       ctx do
    signs_in = fn did, _key_file -> {:ok, %{did: did}} end

    # An entry with a key and an app password, then one with an app
    # password alone (its first key).
    for entry <- [
          &Map.put(&1, "password", "aaaa-bbbb-cccc-dddd"),
          &(&1 |> Map.delete("key_file") |> Map.put("password", "aaaa-bbbb-cccc-dddd"))
        ] do
      {:ok, _} = AtMcp.AccountConfig.change(ctx.accounts, "scout", &{:ok, entry.(&1)})
      pending_for(ctx)

      assert {:ok, result} =
               cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: signs_in)

      assert result.status == "approved"
      assert result.app_password_removed == true
      assert result.message =~ "The app password saved here for @"
      assert result.message =~ "The PDS ended it already"
      refute result.message =~ "revoke it there"
      refute result.message =~ "aaaa-bbbb-cccc-dddd"

      {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
      refute Map.has_key?(saved, "password")
      assert is_binary(saved["key_file"])
      assert File.read!(saved["key_file"]) == ~s({"new":"key"})
    end
  end

  test "--resume: when the entry can't be written, it never says the app password was removed",
       ctx do
    signs_in = fn did, _key_file -> {:ok, %{did: did}} end

    {:ok, _} =
      AtMcp.AccountConfig.change(
        ctx.accounts,
        "scout",
        &{:ok, Map.put(&1, "password", "aaaa-bbbb-cccc-dddd")}
      )

    pending_for(ctx)

    # Another process holds the accounts file's lock: the entry can't be
    # written, after the key is already in place.
    {:ok, held} =
      AtMcp.NativeLock.flock(ctx.accounts <> ".lock", wait: false, monitor_owner: false)

    result =
      try do
        cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: signs_in)
      after
        AtMcp.NativeLock.unflock(held)
      end

    refute match?({:ok, %{app_password_removed: true}}, result)
    refute match?({:ok, %{status: "approved"}}, result)
    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
    assert saved["password"] == "aaaa-bbbb-cccc-dddd"
  end

  test "--resume: an approved key on an agent still stopped by another stop is saved, and says so",
       ctx do
    pending_for(ctx)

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

  test "--resume: an approved key on a paused agent is saved, and says so", ctx do
    pending_for(ctx)

    paused = fn @agent, _ ->
      {:error, Failure.new(:refused, detail: "AgentPaused", message: "This agent is paused")}
    end

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: paused)

    assert result.status == "approved"
    assert result.message =~ "paused"
    assert File.read!(ctx.old_key) == ~s({"new":"key"})
    refute File.exists?(ctx.pending)
    refute File.exists?(ctx.pending <> ".did")
  end

  test "--resume saves only for the agent the key was filed for", ctx do
    pending_for(ctx, "did:plc:anotheragentaaaaaaaaaaaa")
    stopped = fn _, _ -> flunk("signed in") end

    assert {:error,
            {:key_request_other_agent, "scout", "did:plc:anotheragentaaaaaaaaaaaa", @agent}} =
             cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: stopped)

    assert File.read!(ctx.old_key) == ~s({"old":"key"})
    assert File.exists?(ctx.pending)

    # Filing again under NAME for this agent is refused too: the key was
    # asked for another one.
    assert {:error, {:key_request_other_agent, _, _, _}} =
             cli(ctx, [
               "request-key",
               "scout",
               "--code",
               "ABCD-EFGH-JKMN",
               "--principal",
               @principal
             ])

    refute_received {:posted, _, _}
  end

  test "--resume: a key that signs in as another account isn't saved", ctx do
    pending_for(ctx)
    other = fn _, _ -> {:ok, %{did: "did:plc:anotheragentaaaaaaaaaaaa"}} end

    assert {:error, :account_identity_changed} =
             cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: other)

    assert File.read!(ctx.old_key) == ~s({"old":"key"})
    assert File.exists?(ctx.pending)
  end

  test "one request-key per NAME at a time: filing and --resume are refused while another runs",
       ctx do
    pending_for(ctx)

    {:ok, held} =
      AtMcp.NativeLock.flock(ctx.pending <> ".lock", wait: false, monitor_owner: false)

    try do
      assert {:error, {:key_request_busy, "scout"}} =
               cli(ctx, ["request-key", "scout", "--code", @line])

      assert {:error, {:key_request_busy, "scout"}} =
               cli(ctx, ["request-key", "scout", "--resume"], %{},
                 key_login: fn _, _ -> flunk("signed in") end
               )

      assert {:error, {:key_request_busy, "scout"}} =
               cli(ctx, ["request-key", "scout", "--cancel"])
    after
      AtMcp.NativeLock.unflock(held)
    end

    refute_received {:posted, _, _}
    assert File.exists?(ctx.pending)
  end

  test "NAME is checked before any path is made; conflicting flags are refused", ctx do
    # Without the check, keys/request-key-../login-did_plc_x.json is this file.
    outside = Path.join(AtMcp.Spaces.keys_dir(), "login-did_plc_x.json")
    File.write!(outside, "live key")

    assert {:error, :invalid_account} =
             cli(ctx, ["request-key", "../login-did_plc_x", "--cancel"])

    assert File.read!(outside) == "live key"

    for args <- [
          ["--resume", "--cancel"],
          ["--resume", "--code", "ABCD-EFGH-JKMN for @boss.delve.town"],
          ["--cancel", "--principal", "boss.delve.town"],
          ["--code", @line, "--password-stdin"],
          # No key is asked for with a password: it starts with Replace key.
          ["--password-stdin"]
        ] do
      assert {:error, :key_request_flags} = cli(ctx, ["request-key", "scout" | args]),
             inspect(args)
    end

    refute File.exists?(ctx.pending)
  end

  test "a DID record left by a run that made no key doesn't block a retry for another agent",
       ctx do
    # An earlier run under this NAME (another --did) stopped before its key
    # was made: only the record is left.
    File.write!(ctx.pending <> ".did", @other)

    assert {:ok, %{key_code: @key_code}} =
             cli(ctx, [
               "request-key",
               "scout",
               "--code",
               "ABCD-EFGH-JKMN",
               "--principal",
               @principal
             ])

    assert File.read!(ctx.pending <> ".did") == @agent
  end

  test "a DID record that can't be read stops filing and --resume, with its own words", ctx do
    File.mkdir_p!(ctx.pending <> ".did")
    File.write!(ctx.pending, ~s({"new":"key"}))

    assert {:error, {:key_request_meta_unusable, meta} = reason} =
             cli(ctx, ["request-key", "scout", "--resume"], %{},
               key_login: fn _, _ -> flunk("signed in") end
             )

    assert meta == ctx.pending <> ".did"
    assert AtMcp.AccountSetup.message_for(reason) =~ "couldn't be read or written"

    assert {:error, {:key_request_meta_unusable, _}} =
             cli(ctx, ["request-key", "scout", "--code", @line])

    refute_received {:posted, _, _}
    assert File.read!(ctx.old_key) == ~s({"old":"key"})
  end
end
