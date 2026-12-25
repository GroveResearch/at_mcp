defmodule AtMcp.KeyRequestTest do
  @moduledoc """
  A new login key for an agent that lost its own (`AtMcp.KeyRequest`,
  `at_mcp-accounts request-key NAME`, `--resume`, `--cancel`): the town
  PDS's `presentKey` with no session, the key code checked against the key
  made here, every named refusal, and the key saved once it signs in. The
  helper, the PDS's reads and the unauthenticated POST are functions here.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.KeyRequest

  # The worked example: this DID and this did:key give this key code, as
  # delvetown-atproto's `recoveryKeyCode` computes it (SHA-256 over
  # "<DID>|<did:key>", its first 80 bits in RFC 4648 base32).
  @agent "did:plc:agentexampleaaaaaaaaaaaa"
  @did_key "did:key:zDnaebhtjSgCXgN3uPg8pNTv5CCrxKvR3sZPYpYH3PyTqrgcb"
  @key_code "DWPJ-X65Z-KTP7-B6DR"
  @other "did:plc:anotheragentaaaaaaaaaaaa"
  @other_code "2V7B-2KTB-X6TG-ATRI"
  @service "https://pds.delve.town"
  @pds "did:web:pds.test"
  @present "town.delve.agent.presentKey"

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
  # was asked. The POST answers the key code of the key presented.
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

        url ->
          flunk("unexpected GET #{url}")
      end,
      post_json: fn url, %{"agent" => agent, "loginKey" => key} = body ->
        send(test, {:posted, url, body})
        {:ok, %{"keyCode" => KeyRequest.key_code(agent, key)}}
      end
    }
    |> Map.merge(extra)
  end

  defp refusing(status, body),
    do: deps(%{post_json: fn _, _ -> {:error, {:http, status, body}} end})

  test "a server that can't be reached is named, and nothing is sent", ctx do
    down = fn _ -> {:error, %Req.TransportError{reason: :econnrefused}} end

    assert {:error, %Failure{kind: :indeterminate, detail: :unreadable_server, message: text}} =
             present(ctx, deps(%{get_json: down}))

    assert text == "#{@service} couldn't be reached (connection refused). Nothing was sent."
    refute_received {:posted, _, _}
  end

  defp present(ctx, deps), do: KeyRequest.present(@service, @agent, ctx.pending, deps)

  # A new key kept here.
  defp pending_key(ctx) do
    File.write!(ctx.pending, ~s({"new":"key"}))
    File.chmod!(ctx.pending, 0o600)
  end

  defp cli(ctx, args, deps_extra \\ %{}, more \\ []) do
    AtMcp.AccountSetup.execute(
      ["--file", ctx.accounts | args],
      [node_check: fn -> :ok end, pairing: deps(deps_extra)] ++ more
    )
  end

  # --- presenting ---

  test "presents with no session: the agent, the new key and its proof (iss the key, sub the agent, aud the PDS, lxm presentKey)",
       ctx do
    assert {:ok, presented} = present(ctx, deps())

    assert_received {:helper, "key.generate", %{keyFile: pending}}
    assert pending == ctx.pending

    assert_received {:helper, "key.prove", proof}
    assert proof.iss == @did_key
    assert proof.sub == @agent
    assert proof.aud == @pds
    assert proof.lxm == @present
    assert proof.keyFile == ctx.pending

    assert_received {:posted, url, body}
    assert url == @service <> "/xrpc/" <> @present

    assert body == %{"agent" => @agent, "loginKey" => @did_key, "loginKeyProof" => "proof-jwt"}

    assert presented == %{did: @agent, login_key: @did_key, key_code: @key_code}
  end

  test "the key code is the PDS's recovery code over the agent's DID and the new key (the worked example)" do
    assert KeyRequest.key_code(@agent, @did_key) == @key_code
    assert KeyRequest.key_code(@other, @did_key) == @other_code
    # 80 bits, not the 40-bit join code it begins like.
    assert String.starts_with?(@key_code, AtMcp.Pairing.join_code(@agent, @did_key))
  end

  test "a key code the PDS answers that isn't this key's is never shown", ctx do
    for answer <- [%{"keyCode" => @other_code}, %{"keyCode" => 7}, %{}] do
      assert {:error, %Failure{kind: :indeterminate, detail: :key_code_unreadable, message: text}} =
               present(ctx, deps(%{post_json: fn _, _ -> {:ok, answer} end})),
             inspect(answer)

      refute text =~ @other_code
    end

    # Its case, spaces and dashes aside, the same code is taken.
    assert {:ok, %{key_code: @key_code}} =
             present(
               ctx,
               deps(%{post_json: fn _, _ -> {:ok, %{"keyCode" => "dwpjx65zktp7b6dr"}} end})
             )
  end

  test "a kept key is presented again; none is made", ctx do
    File.write!(ctx.pending, ~s({"kept":"key"}))

    assert {:ok, _} = present(ctx, deps())
    assert_received {:helper, "key.public", %{keyFile: _}}
    refute_received {:helper, "key.generate", _}
    assert File.read!(ctx.pending) == ~s({"kept":"key"})
  end

  test "each of presentKey's refusals has its own code and words; this run changed nothing",
       ctx do
    cases = [
      {400, "AccountNotFound", :refused, :account_not_found, "doesn't host the agent"},
      {400, "NotAnAgent", :refused, :not_an_agent, "name_principal"},
      {400, "InvalidKeyProof", :refused, :invalid_key_proof, "clock"},
      {400, "KeyInUse", :refused, :key_in_use, "Don't delete it (#{ctx.pending})"},
      {501, "MethodNotImplemented", :refused, :key_requests_not_served,
       "doesn't take presented keys yet"},
      {404, nil, :refused, :key_requests_not_served, "doesn't take presented keys yet"},
      {429, "RateLimitExceeded", :refused, :key_request_rate_limited, "limiting"},
      {429, nil, :refused, :key_request_rate_limited, "limiting"}
    ]

    for {status, name, kind, code, said} <- cases do
      body = if name, do: %{"error" => name, "message" => "the PDS's words"}, else: %{}

      assert {:error, %Failure{kind: ^kind, detail: ^code, message: text}} =
               present(ctx, refusing(status, body)),
             inspect(name)

      assert text =~ "This run changed nothing at the PDS", inspect(name)
      assert text =~ "a key presented earlier stays held", inspect(name)
      assert text =~ said, inspect(name)
    end
  end

  test "a 5xx or a lost answer is unknown, and presenting again is safe", ctx do
    for reason <- [{:http, 502, %{"error" => "InternalServerError"}}, :timeout] do
      assert {:error, %Failure{kind: :indeterminate, message: text}} =
               present(ctx, deps(%{post_json: fn _, _ -> {:error, reason} end}))

      assert text =~ "isn't known whether the PDS holds the key"
      assert text =~ "Run the same command again"
      assert File.exists?(ctx.pending)
    end
  end

  # --- at_mcp-accounts request-key ---

  test "request-key names the account in the command a key in use calls for", ctx do
    in_use = %{post_json: fn _, _ -> {:error, {:http, 400, %{"error" => "KeyInUse"}}} end}

    assert {:error, %Failure{detail: :key_in_use, message: text}} =
             cli(ctx, ["request-key", "scout"], in_use)

    assert text =~ "Run at_mcp-accounts request-key scout --cancel"
  end

  test "request-key NAME presents the key and prints its key code, keeping only the key file",
       ctx do
    assert {:ok, result} = cli(ctx, ["request-key", "scout"])

    assert result.status == "pendingApproval"
    assert result.key_code == @key_code
    assert result.login_key == @did_key
    assert result.pending_key_file == ctx.pending
    assert result.message =~ "Key code: #{@key_code}"
    assert result.message =~ "another channel"
    assert result.message =~ "24 hours"
    assert result.message =~ "lifts no stop"
    assert result.next =~ "request-key scout --resume"

    assert_received {:posted, _, %{"agent" => @agent}}
    keys = AtMcp.Spaces.keys_dir() |> File.ls!() |> Enum.sort()
    assert "request-key-scout.json" in keys
    refute Enum.any?(keys, &String.ends_with?(&1, ".did"))
    assert File.read!(ctx.old_key) == ~s({"old":"key"})
  end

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

    assert {:error, {:service_not_did, "https://evil.example", @service}} =
             cli(
               ctx,
               [
                 "request-key",
                 "other",
                 "--did",
                 @other,
                 "--service",
                 "https://evil.example"
               ],
               %{get_json: doc.(@service)}
             )

    assert {:error, {:service_not_https, "http://pds.example"}} =
             cli(ctx, ["request-key", "other", "--did", @other], %{
               get_json: doc.("http://pds.example")
             })

    refute_received {:helper, "key.generate", _}
    refute_received {:posted, _, _}
  end

  test "request-key NAME --did prints the DID quoted for the shell", ctx do
    ran = Path.join(Path.dirname(ctx.accounts), "ran")
    did = "did:plc:x;touch${IFS}#{ran};echo"

    get_json = fn
      "https://plc.directory/" <> _ ->
        {:ok,
         %{
           "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => @service}],
           "alsoKnownAs" => []
         }}

      _ ->
        {:ok, %{"did" => @pds}}
    end

    assert {:ok, %{next: next}} =
             cli(ctx, ["request-key", "other", "--did", did], %{get_json: get_json})

    assert AtMcp.Test.ShellWords.after_flag(
             String.trim_trailing(next, ".") <> " END",
             "--did",
             " END"
           ) ==
             [did]

    refute File.exists?(ran)
  end

  test "request-key with a Replace key code, --code-stdin or --principal makes and sends nothing, and names the new flow",
       ctx do
    for args <- [
          ["--code", "Code ABCD-EFGH-JKMN for @scout.delve.town from @boss.delve.town"],
          ["--code-stdin"],
          ["--principal", "boss.delve.town"],
          ["--resume", "--code", "ABCD-EFGH-JKMN"]
        ] do
      assert {:error, {:key_request_code_retired, "scout"} = reason} =
               cli(ctx, ["request-key", "scout" | args], %{}, code: fn -> flunk("read stdin") end),
             inspect(args)

      text = AtMcp.AccountSetup.message_for(reason)
      assert text =~ "takes no code or principal"
      assert text =~ "request-key scout"
      assert text =~ "--resume"
    end

    refute_received {:helper, "key.generate", _}
    refute_received {:posted, _, _}
    refute File.exists?(ctx.pending)
  end

  test "--resume before approval says it waits, with the key code, and changes nothing", ctx do
    pending_key(ctx)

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
    assert result.message =~ "24 hours"
    assert result.next =~ "request-key scout"
    assert File.exists?(ctx.pending)
    assert File.read!(ctx.old_key) == ~s({"old":"key"})
  end

  test "--resume once approved puts the new key in the account's key file and drops the new one",
       ctx do
    pending_key(ctx)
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
      pending_key(ctx)

      assert {:ok, result} =
               cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: signs_in)

      assert result.status == "approved"
      assert result.app_password_removed == true
      assert result.message =~ "The app password saved here for @"
      assert result.message =~ "The PDS ended it already"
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

    pending_key(ctx)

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

  defp stopped_login(@agent, _),
    do:
      {:error,
       Failure.new(:auth_refused,
         detail: "key_refused",
         message:
           "the PDS refused this account's login key (AgentStopped). Its principal may have stopped the agent"
       )}

  test "--resume: an approved key on a stopped agent is saved once the PDS says it is this agent's, and says a principal starts it",
       ctx do
    pending_key(ctx)
    test = self()

    state = fn service, did, key_file, _deps ->
      send(test, {:asked_state, service, did, key_file})
      {:ok, %{"ok" => false, "did" => did}}
    end

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--resume"], %{},
               key_login: &stopped_login/2,
               agent_state: state
             )

    assert_received {:asked_state, @service, @agent, pending}
    assert pending == ctx.pending
    assert result.status == "approved"
    assert result.message =~ "stopped"
    assert result.message =~ "start_agent"
    assert File.read!(ctx.old_key) == ~s({"new":"key"})
    refute File.exists?(ctx.pending)
  end

  test "--resume: a stopped refusal for a key that isn't this agent's isn't saved", ctx do
    pending_key(ctx)

    # The PDS refuses a proof as this agent from a key it doesn't hold for it.
    not_its = fn _, _, _, _ ->
      {:error, Failure.new(:refused, status: 400, detail: "InvalidKeyProof")}
    end

    assert {:ok, %{status: "pendingApproval"}} =
             cli(ctx, ["request-key", "scout", "--resume"], %{},
               key_login: &stopped_login/2,
               agent_state: not_its
             )

    # Not known now: nothing is saved, and the error is said.
    unknown = fn _, _, _, _ ->
      {:error, Failure.new(:indeterminate, detail: :agent_state_unavailable)}
    end

    assert {:error, %Failure{detail: :agent_state_unavailable}} =
             cli(ctx, ["request-key", "scout", "--resume"], %{},
               key_login: &stopped_login/2,
               agent_state: unknown
             )

    assert File.read!(ctx.old_key) == ~s({"old":"key"})
    assert File.exists?(ctx.pending)
  end

  test "--resume: an approved key on a paused agent is saved, and says so", ctx do
    pending_key(ctx)

    paused = fn @agent, _ ->
      {:error, Failure.new(:refused, detail: "AgentPaused", message: "This agent is paused")}
    end

    assert {:ok, result} =
             cli(ctx, ["request-key", "scout", "--resume"], %{},
               key_login: paused,
               agent_state: fn _, did, _, _ -> {:ok, %{"ok" => false, "did" => did}} end
             )

    assert result.status == "approved"
    assert result.message =~ "paused"
    assert File.read!(ctx.old_key) == ~s({"new":"key"})
    refute File.exists?(ctx.pending)
  end

  # An earlier release kept `request-key-NAME.json.did`, the agent its key
  # was filed for: that key is presented or saved only for that agent, the
  # record then goes, and --cancel moves both aside.
  test "a key an earlier release filed for another agent is refused until --cancel; one for this agent loses its record",
       ctx do
    meta = ctx.pending <> ".did"
    File.write!(ctx.pending, ~s({"kept":"key"}))
    File.write!(meta, "did:plc:otheragentxxxxxxxxxxxxx")

    for args <- [["request-key", "scout"], ["request-key", "scout", "--resume"]] do
      assert {:error,
              {:key_request_earlier_for, "scout", "did:plc:otheragentxxxxxxxxxxxxx", @agent}} =
               cli(ctx, args),
             inspect(args)
    end

    refute_received {:posted, _, _}
    assert File.read!(ctx.pending) == ~s({"kept":"key"})

    assert {:ok, %{status: "cancelled", key_file: kept}} =
             cli(ctx, ["request-key", "scout", "--cancel"])

    refute File.exists?(ctx.pending)
    refute File.exists?(meta)
    assert File.read!(kept) == ~s({"kept":"key"})
    assert File.read!(kept <> ".did") == "did:plc:otheragentxxxxxxxxxxxxx"

    # A record with no key beside it (that run made none) binds nothing:
    # it goes, and a new key is presented.
    File.write!(meta, "did:plc:otheragentxxxxxxxxxxxxx")
    assert {:ok, %{status: "pendingApproval"}} = cli(ctx, ["request-key", "scout"])
    assert_received {:posted, _, %{"agent" => @agent}}
    refute File.exists?(meta)
    File.rm!(ctx.pending)

    # Filed for this agent: presented, and the record goes.
    File.write!(ctx.pending, ~s({"kept":"key"}))
    File.write!(meta, @agent <> "\n")
    assert {:ok, %{status: "pendingApproval"}} = cli(ctx, ["request-key", "scout"])
    assert_received {:posted, _, %{"agent" => @agent}}
    refute File.exists?(meta)
  end

  test "--resume with no key here, and --cancel, each say plainly what they found", ctx do
    assert {:error, {:no_key_request, "scout"}} = cli(ctx, ["request-key", "scout", "--resume"])
    assert {:error, {:no_key_request, "scout"}} = cli(ctx, ["request-key", "scout", "--cancel"])

    File.write!(ctx.pending, ~s({"new":"key"}))

    assert {:ok, %{status: "cancelled", key_file: kept, message: text}} =
             cli(ctx, ["request-key", "scout", "--cancel"])

    # Approved already, it would be the agent's only key: moved, not deleted,
    # and put back it is found.
    assert File.read!(kept) == ~s({"new":"key"})
    assert text =~ "set aside, at #{kept}"
    assert text =~ "move it back to #{ctx.pending} and run request-key scout --resume"

    assert text =~ "up to 24 hours"
    assert text =~ "don't let anyone approve its key code"
    refute File.exists?(ctx.pending)
    assert File.read!(ctx.old_key) == ~s({"old":"key"})
  end

  test "--resume: a key that signs in as another account isn't saved", ctx do
    pending_key(ctx)
    other = fn _, _ -> {:ok, %{did: @other}} end

    assert {:error, :account_identity_changed} =
             cli(ctx, ["request-key", "scout", "--resume"], %{}, key_login: other)

    assert File.read!(ctx.old_key) == ~s({"old":"key"})
    assert File.exists?(ctx.pending)
  end

  test "one request-key per NAME at a time: presenting, --resume and --cancel are refused while another runs",
       ctx do
    pending_key(ctx)

    {:ok, held} =
      AtMcp.NativeLock.flock(ctx.pending <> ".lock", wait: false, monitor_owner: false)

    try do
      assert {:error, {:key_request_busy, "scout"}} = cli(ctx, ["request-key", "scout"])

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

    # No key is asked for with a password: the new key's proof is the request.
    for args <- [["--resume", "--cancel"], ["--password-stdin"]] do
      assert {:error, :key_request_flags} = cli(ctx, ["request-key", "scout" | args]),
             inspect(args)
    end

    refute File.exists?(ctx.pending)
  end
end
