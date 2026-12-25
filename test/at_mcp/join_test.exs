defmodule AtMcp.JoinTest do
  @moduledoc """
  An agent joining by naming its principal (`AtMcp.Join`, `at_mcp-accounts
  setup NAME --principal HANDLE`, `--resume`, `--cancel`), or with a Town
  invite and no principal (`--code`, `--code-stdin`): the signup's body and
  proof, every named refusal, the invite never said, the account saved with
  nothing kept about the wait, and `--resume` / `--cancel` asking the PDS
  (getAgentState by keyProof) each time. The helper, the PDS's reads and
  the signup's POST are functions here.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.Test.ShellWords
  alias AtMcp.Join

  @service "https://pds.example"
  @pds_did "did:web:pds.example"
  @principal "did:plc:principalxxxxxxxxxxxxxx"
  @agent "did:plc:agentxxxxxxxxxxxxxxxxxxx"
  @did_key "did:key:zDnaeJoinKey"

  setup do
    saved = for k <- [:network, :keys_dir], do: {k, Application.fetch_env(:at_mcp, k)}
    dir = Path.join(System.tmp_dir!(), "at_mcp-join-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :keys_dir, Path.join(dir, "keys"))

    on_exit(fn ->
      for {k, v} <- saved do
        case v do
          {:ok, v} -> Application.put_env(:at_mcp, k, v)
          :error -> Application.delete_env(:at_mcp, k)
        end
      end

      File.rm_rf!(dir)
    end)

    %{path: Path.join(dir, "accounts.json")}
  end

  # The helper, the PDS's reads and requestAgent, each telling the test what
  # it was asked. `answer` is requestAgent's; `terms` whether /tos is served;
  # `state` getAgentState's (by keyProof).
  defp fakes(opts \\ []) do
    test = self()
    answer = Keyword.get(opts, :answer, {:ok, ok_answer()})
    terms = Keyword.get(opts, :terms, true)
    state = Keyword.get(opts, :state, {:ok, waiting_state()})
    taken = Keyword.get(opts, :taken, [])
    join_status = Keyword.get(opts, :join_status, {:ok, %{"status" => "pendingApproval"}})
    # The PDS's describeServer saying it enforces its agent check.
    policy =
      if Keyword.get(opts, :enforced, false),
        do: %{"town.delve" => %{"agentPolicy" => %{"enforced" => true}}},
        else: %{}

    helper = fn
      "key.generate", %{keyFile: file} ->
        send(test, {:generated, file})
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, ~s({"kty":"EC","d":"join"}))
        File.chmod!(file, 0o600)
        {:ok, %{"didKey" => @did_key, "jkt" => "jkt"}}

      "key.public", %{keyFile: file} ->
        send(test, {:public, file})
        {:ok, %{"didKey" => @did_key, "jkt" => "jkt"}}

      "key.signTos", params ->
        send(test, {:signed_tos, params})

        if terms,
          do: {:ok, %{"tosSignature" => "tos-sig", "tosHash" => "tos-hash"}},
          else: {:error, Failure.new(:refused, detail: "terms_not_served", message: "none")}

      "key.prove", params ->
        send(test, {:proved, params})
        {:ok, %{"proof" => "proof-jwt"}}
    end

    get_json = fn
      @service <> "/xrpc/com.atproto.server.describeServer" ->
        {:ok, Map.merge(%{"did" => @pds_did, "availableUserDomains" => [".example"]}, policy)}

      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=boss.example" ->
        {:ok, %{"did" => @principal}}

      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=" <> handle = url ->
        send(test, {:looked, url})

        if handle in taken,
          do: {:ok, %{"did" => "did:plc:someone"}},
          else: {:error, {:http, 400}}

      @service <> "/xrpc/com.atproto.repo.describeRepo?repo=" <> repo ->
        send(test, {:described, URI.decode_www_form(repo)})

        if URI.decode_www_form(repo) == @principal,
          do:
            {:ok, %{"did" => @principal, "handle" => "boss.example", "handleIsCorrect" => true}},
          else: {:error, {:http, 400}}

      @service <> "/xrpc/town.delve.agent.getAgentState?" <> query ->
        send(test, {:agent_state, URI.decode_query(query)})
        state

      @service <> "/xrpc/town.delve.agent.getJoinStatus?" <> query ->
        send(test, {:join_status, URI.decode_query(query)})
        join_status

      url ->
        send(test, {:unexpected_get, url})
        {:error, :not_found}
    end

    post_json = fn url, body ->
      send(test, {:posted, url, body})
      answer
    end

    %{helper: helper, get_json: get_json, post_json: post_json}
  end

  # getAgentState for an agent whose join waits: its identity names no
  # principal until the join completes.
  defp waiting_state,
    do: %{
      "did" => @agent,
      "agent" => false,
      "ok" => false,
      "stopped" => false,
      "principals" => [],
      "rotationKeys" => "hostOnly",
      "refusals" => [
        %{
          "reason" => "AgentNoPrincipal",
          "message" =>
            "The account's identity names no principal (https://ident.link/agent-of/<principal DID> in alsoKnownAs)"
        }
      ]
    }

  defp active_state,
    do: %{
      "did" => @agent,
      "agent" => true,
      "ok" => true,
      "stopped" => false,
      "principals" => [%{"did" => @principal, "pair" => "complete", "standing" => "good"}],
      "rotationKeys" => "hostOnly",
      "refusals" => []
    }

  defp ok_answer,
    do: %{"did" => @agent, "status" => "pendingApproval", "expiresAt" => "2026-12-11T02:00:00Z"}

  defp drain(acc \\ []) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp signup(opts, deps),
    do:
      Join.signup(
        @service,
        Map.merge(
          %{
            handle: "Scout.example",
            principal: "boss.example",
            key_file: Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
          },
          opts
        ),
        deps
      )

  defp setup_args(path, extra),
    do:
      ["--file", path, "setup", "scout", "--principal", "boss.example", "--service", @service] ++
        extra

  # --- the signup ---

  test "signup sends the handle, the key and its proof bound to the principal, and the terms signature" do
    assert {:ok, joined} = signup(%{}, fakes())

    assert joined == %{
             did: @agent,
             handle: "scout.example",
             principal: @principal,
             login_key: @did_key,
             fingerprint: AtMcp.Pairing.join_code(@agent, @did_key),
             status: "pendingApproval",
             expires_at: "2026-12-11T02:00:00Z",
             tos_hash: "tos-hash"
           }

    msgs = drain()
    assert {:signed_tos, %{origin: @service}} = Enum.find(msgs, &match?({:signed_tos, _}, &1))
    assert {:proved, proof} = Enum.find(msgs, &match?({:proved, _}, &1))

    assert proof == %{
             keyFile: Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json"),
             iss: @did_key,
             sub: "scout.example",
             aud: @pds_did,
             lxm: "town.delve.agent.requestAgent",
             principal: @principal
           }

    assert {:posted, url, body} = Enum.find(msgs, &match?({:posted, _, _}, &1))
    assert url == @service <> "/xrpc/town.delve.agent.requestAgent"

    assert body == %{
             "handle" => "scout.example",
             "loginKey" => @did_key,
             "loginKeyProof" => "proof-jwt",
             "principal" => @principal,
             "tosSignature" => "tos-sig"
           }

    # A PDS that serves no terms: signed up without a signature.
    drain()
    assert {:ok, _} = signup(%{}, fakes(terms: false))
    assert {:posted, _, body} = Enum.find(drain(), &match?({:posted, _, _}, &1))
    refute Map.has_key?(body, "code")
    refute Map.has_key?(body, "tosSignature")
  end

  @invite "delve-town-abcde-fghij"

  defp active_answer,
    do: %{"did" => @agent, "status" => "active", "expiresAt" => "2026-12-22T23:00:00Z"}

  test "signup with an invite sends it with a proof bound to its hash, and names no principal anywhere" do
    assert {:ok, %{did: @agent, principal: nil, status: "active"}} =
             signup(%{principal: nil, code: @invite}, fakes(answer: {:ok, active_answer()}))

    msgs = drain()
    assert {:proved, proof} = Enum.find(msgs, &match?({:proved, _}, &1))

    # The PDS's own hash: upper case, without dashes and spaces.
    assert proof.codeHash ==
             Base.url_encode64(:crypto.hash(:sha256, "DELVETOWNABCDEFGHIJ"), padding: false)

    refute Map.has_key?(proof, :principal)

    assert {:posted, _, body} = Enum.find(msgs, &match?({:posted, _, _}, &1))

    assert body == %{
             "handle" => "scout.example",
             "loginKey" => @did_key,
             "loginKeyProof" => "proof-jwt",
             "code" => @invite,
             "tosSignature" => "tos-sig"
           }

    # Both: refused before a key is made or anything is sent.
    assert {:error, %Failure{detail: :code_and_principal}} = signup(%{code: @invite}, fakes())
    refute Enum.any?(drain(), &match?({t, _} when t in [:generated, :proved], &1))
  end

  test "an invite the PDS refuses is said in plain words, and never repeated" do
    for {error, detail} <- [
          {"InvalidCode", :invalid_code},
          {"InviteRequired", :invite_required},
          {"KeyInUse", :key_in_use}
        ] do
      answer =
        {:error, {:http, 400, %{"error" => error, "message" => "no good: #{@invite}"}}}

      assert {:error, %Failure{kind: :refused, detail: ^detail, message: m}} =
               signup(%{principal: nil, code: @invite}, fakes(answer: answer))

      assert m =~ "This run made nothing", error
      refute m =~ @invite, error
      # The key may be an active account's only way in.
      refute m =~ "Delete ", error
    end
  end

  # An earlier run of the same signup may still be making the account, which
  # is active at once: a refusal at_mcp doesn't know never says it wasn't.
  test "with an invite, a refusal at_mcp doesn't know leaves the outcome unknown, and only its name is said" do
    invites = [@invite, String.upcase(@invite), String.replace(@invite, "-", "")]

    for error <- ["InvalidRequest", "SomethingNew", "bad #{@invite}", nil], spelled <- invites do
      body = %{"error" => error, "message" => "Signup is already in progress: #{spelled}"}
      answer = {:error, {:http, 400, body}}

      assert {:error, %Failure{kind: :indeterminate, detail: :signup_unknown, message: m}} =
               signup(%{principal: nil, code: @invite}, fakes(answer: answer))

      assert m =~ "It isn't known whether the account was made"
      assert m =~ "Run the same setup command again in a minute"
      refute m =~ "Nothing was made"
      refute m =~ spelled
      if error in ["InvalidRequest", "SomethingNew"], do: assert(m =~ "(#{error})")

      # Naming a principal: the PDS's own words, as before.
      assert {:error, %Failure{kind: :refused, message: "Nothing was made: " <> said}} =
               signup(%{}, fakes(answer: answer))

      assert said =~ "Signup is already in progress"
    end
  end

  test "a signup without a principal is refused before anything is made or sent" do
    assert {:error, %Failure{kind: :refused, detail: :principal_missing}} =
             signup(%{principal: nil}, fakes())

    msgs = drain()
    refute Enum.any?(msgs, &match?({:generated, _}, &1))
    refute Enum.any?(msgs, &match?({:posted, _, _}, &1))
  end

  test "a join's key code is over the agent's DID and its key, as the spec's worked example" do
    assert AtMcp.Pairing.join_code(@agent, @did_key) =~ ~r/^[A-Z2-7]{4}-[A-Z2-7]{4}$/

    refute AtMcp.Pairing.join_code(@agent, @did_key) ==
             AtMcp.Pairing.join_code(@principal, @did_key)
  end

  test "each refusal of requestAgent has its own code; a 5xx or a lost answer is unknown" do
    for {status, error, code} <- [
          {400, "PrincipalNotFound", :principal_not_found},
          {400, "HandleNotAvailable", :handle_not_available},
          {400, "InvalidHandle", :invalid_handle},
          {400, "UnsupportedDomain", :invalid_handle},
          {400, "KeyInUse", :key_in_use},
          {400, "UnsupportedKeyType", :key_refused},
          {400, "InvalidKeyProof", :invalid_key_proof},
          {400, "InvalidTosSignature", :invalid_tos_signature},
          {400, "AgentDeclined", :agent_declined},
          {400, "AgentSignupDisabled", :agent_signup_disabled},
          {503, "ReplayCheckUnavailable", :replay_check_unavailable},
          {429, "RateLimitExceeded", :rate_limited},
          {429, nil, :rate_limited},
          {404, nil, :join_not_served},
          {501, "MethodNotImplemented", :join_not_served}
        ] do
      body = if error, do: %{"error" => error}, else: %{}

      # A key in use may be an earlier run's own account's.
      made = if error == "KeyInUse", do: "This run made nothing: ", else: "Nothing was made: "

      assert {:error, %Failure{kind: :refused, detail: ^code, message: said}} =
               signup(%{}, fakes(answer: {:error, {:http, status, body}})),
             "#{status} #{error}"

      assert String.starts_with?(said, made)
    end

    for answer <- [
          {:error, {:http, 502, %{"error" => "InternalServerError"}}},
          {:error, :timeout},
          {:ok, %{"status" => "pendingApproval"}}
        ] do
      assert {:error, %Failure{kind: :indeterminate, message: m}} =
               signup(%{}, fakes(answer: answer))

      assert m =~ "Run the same setup command again"
    end
  end

  test "an account the PDS makes active at once is answered as it is" do
    assert {:ok, %{status: "active", did: @agent}} =
             signup(%{}, fakes(answer: {:ok, %{"did" => @agent, "status" => "active"}}))
  end

  test "a principal's handle the PDS can't resolve is looked up at the AppView" do
    base = fakes()
    appview = AtMcp.Network.appview_url() |> String.trim_trailing("/xrpc")

    get_json = fn
      ^appview <> "/xrpc/com.atproto.identity.resolveHandle?handle=far.elsewhere" ->
        {:ok, %{"did" => @principal}}

      ^appview <> "/xrpc/com.atproto.identity.resolveHandle?" <> _ ->
        {:error, {:http, 400}}

      url ->
        base.get_json.(url)
    end

    assert {:ok, %{principal: @principal}} =
             signup(%{principal: "@far.elsewhere"}, %{base | get_json: get_json})

    base = %{base | get_json: get_json}

    assert {:error, %Failure{detail: :principal_not_found}} =
             signup(%{principal: "nobody.example"}, base)
  end

  # --- the command ---

  defp invite_args(path, extra),
    do: ["--file", path, "setup", "scout", "--service", @service] ++ extra

  test "setup with an invite, on the command line or on stdin, saves an agent that is in with no principal, and says so",
       %{path: path} do
    for {extra, stdin} <- [
          {["--code", @invite], fn -> flunk("stdin read") end},
          {["--code-stdin"], fn -> "  #{@invite}\n" end}
        ] do
      assert {:ok, result} =
               AtMcp.AccountSetup.execute(invite_args(path, extra),
                 pairing: fakes(answer: {:ok, active_answer()}),
                 code: stdin,
                 release_root: nil
               )

      key_file = AtMcp.Spaces.key_path(@agent)
      assert result.status == "active"
      assert result.principal == nil
      assert result.message =~ "@scout.example is in, and may act now. It has no principal"
      assert result.message =~ "name_principal"
      assert result.message =~ "keep a copy of #{key_file}"
      assert result.message =~ "Only a principal hosted on Delvetown can approve a new login key"
      refute result.message =~ "Waiting"
      refute result.next =~ "Waiting"
      refute result.next =~ "--resume"
      assert is_map(result.mcp)

      # The invite is in no output and no file.
      refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ @invite
      refute File.read!(path) =~ @invite

      for f <- Path.wildcard(Path.join(Path.dirname(path), "**/*")),
          File.regular?(f),
          do: refute(File.read!(f) =~ @invite, f)

      assert {:posted, _, %{"code" => @invite} = body} =
               Enum.find(drain(), &match?({:posted, _, _}, &1))

      refute Map.has_key?(body, "principal")
      assert {:ok, [%{"id" => "scout", "key_file" => ^key_file}]} = AtMcp.AccountConfig.load(path)

      {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
      File.rm(key_file)
    end
  end

  test "setup refuses what no PDS would take, before a key is made or anything is sent", %{
    path: path
  } do
    boss = ["--principal", "boss.example"]

    for {extra, stdin, reason, words} <- [
          {[], "", {:principal_missing, "scout"}, "setup scout --principal HANDLE"},
          {["--code", @invite | boss], "", {:code_and_principal, "scout"}, "not both"},
          {["--code", @invite, "--code-stdin"], @invite, :code_given_twice, "not both"},
          {["--code", @invite, "--note", "hi"], "", :note_without_principal, "--note"},
          {["--code", " "], "", :code_empty, "no invite was given"},
          {["--code-stdin"], "\n", :code_empty, "no invite was given"},
          # The old "Create an agent" codes, however they are typed.
          {["--code", "ABCD-EFGH-JKMN"], "", {:old_agent_code, "scout"}, "no longer work"},
          {["--code", "abcdefghjkmn" | boss], "", {:old_agent_code, "scout"}, "no longer work"},
          {["--code-stdin"], "ABCD-EFGH-JKMN for @mira.delve.town\n", {:old_agent_code, "scout"},
           "Create an agent"}
        ] do
      assert {:error, ^reason} =
               AtMcp.AccountSetup.execute(invite_args(path, extra),
                 pairing: fakes(),
                 code: fn -> stdin end,
                 release_root: nil
               )

      said = AtMcp.AccountSetup.said(reason)
      assert said =~ words
      assert said =~ ~r/Nothing was made/, inspect(reason)
      refute said =~ @invite
    end

    seen = drain()
    refute Enum.any?(seen, &match?({:posted, _, _}, &1))
    refute Enum.any?(seen, &match?({:generated, _}, &1))
  end

  test "--resume of an agent in with no principal signs it in; one whose join waits still waits",
       %{
         path: path
       } do
    assert {:ok, _} =
             AtMcp.AccountSetup.execute(invite_args(path, ["--code", @invite]),
               pairing: fakes(answer: {:ok, active_answer()}),
               release_root: nil
             )

    # What the PDS answers for both: not counted as an agent, nothing refused.
    state = %{active_state() | "agent" => false, "principals" => []}

    resume = fn status ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--resume"],
        pairing: fakes(state: {:ok, state}, join_status: status),
        key_login: fn _, _ -> {:ok, %{did: @agent, handle: "scout.example"}} end,
        release_root: nil
      )
    end

    assert {:ok, %{status: "active", principals: [], message: m}} =
             resume.({:ok, %{"status" => "active"}})

    assert m =~ "It has no principal"
    refute m =~ "endorsed"
    # Nobody may be able to approve a new key for it (#619).
    assert m =~ "Keep a copy of its key file, #{AtMcp.Spaces.key_path(@agent)},"
    assert m =~ "Anyone who has the copy can act as the agent"

    assert {:ok, %{status: "waiting", message: m, next: next}} =
             resume.({:ok, %{"status" => "pendingApproval"}})

    assert m =~ "waits for its principal's endorsement"
    assert next =~ "once its principal has endorsed it"

    # Not known: never said to wait for a principal, which it may not have.
    for status <- [{:error, :timeout}, {:error, {:http, 500}}, {:ok, %{"status" => "new"}}] do
      assert {:ok, %{status: "unknown", message: m, next: next}} = resume.(status)
      assert m =~ "couldn't say just now whether it is in, so nothing was started"
      refute m <> next =~ "principal"
    end

    assert {:ok, %{status: "lapsed", message: m, next: next}} =
             resume.({:ok, %{"status" => "lapsed"}})

    assert m =~ "Its wait lapsed" and m =~ "setup scout --cancel"
    refute m <> next =~ "hosted outside"

    assert {:error, {:join_gone, "scout"}} =
             resume.({:error, {:http, 400, %{"error" => "AccountNotFound"}}})
  end

  # The account may be active already, never lapses, and has no principal who
  # could approve another key: this one is never deleted.
  test "--cancel after an invite signup whose answer was lost moves its key aside, and putting it back finds the account",
       %{path: path} do
    setup = fn answer ->
      AtMcp.AccountSetup.execute(invite_args(path, ["--code", @invite]),
        pairing: fakes(answer: answer),
        release_root: nil
      )
    end

    cancel = fn ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"], pairing: fakes())
    end

    key = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")

    # Asked with an invite, or with a record that can't be read.
    for record <- [nil, "not json"] do
      assert {:error, %Failure{kind: :indeterminate}} = setup.({:error, :timeout})
      File.write!(key, "the only key")
      if record, do: File.write!(key <> ".for", record)
      asked = File.read!(key <> ".for")

      assert {:ok, %{status: "set_aside", key_file: kept, message: m}} = cancel.()
      refute File.exists?(key)
      refute File.exists?(key <> ".for")
      assert File.read!(kept) == "the only key"
      assert File.read!(kept <> ".for") == asked
      assert m =~ "moved to #{kept}, not deleted"
      assert m =~ "put both files back"

      if record == nil do
        File.rename!(kept, key)
        File.rename!(kept <> ".for", key <> ".for")
        drain()
        assert {:ok, %{status: "active", key_file: saved}} = setup.({:ok, active_answer()})
        refute Enum.any?(drain(), &match?({:generated, _}, &1))
        assert File.read!(saved) == "the only key"
        {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
        File.rm!(saved)
      end
    end
  end

  test "a signup with an invite whose answer was lost is retried with the same key; another invite may follow a refused one",
       %{path: path} do
    setup = fn extra, answer ->
      AtMcp.AccountSetup.execute(invite_args(path, extra),
        pairing: fakes(answer: answer),
        release_root: nil
      )
    end

    refused = {:error, {:http, 400, %{"error" => "InvalidCode"}}}
    assert {:error, %Failure{detail: :invalid_code}} = setup.(["--code", "town-typo-x"], refused)
    pending_key = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    assert File.exists?(pending_key)
    refute File.read!(pending_key <> ".for") =~ "town-typo-x"

    assert {:error, %Failure{kind: :indeterminate}} =
             setup.(["--code", @invite], {:error, :timeout})

    # Asked another way with that key: refused, saying how to start over.
    assert {:error, {:join_retry_differs, "scout", _} = reason} =
             setup.(["--principal", "boss.example"], {:ok, ok_answer()})

    said = AtMcp.AccountSetup.said(reason)
    assert said =~ "asked for an invite and no principal"
    assert said =~ "Run it again as it was first asked: the account may exist already"
    refute said =~ "discard"
    drain()

    assert {:ok, %{status: "active"}} = setup.(["--code", @invite], {:ok, active_answer()})
    refute Enum.any?(drain(), &match?({:generated, _}, &1))
    refute File.exists?(pending_key)
  end

  test "setup --note sends a few words for the principal; a longer one is refused before anything is made",
       %{path: path} do
    assert {:ok, _} =
             AtMcp.AccountSetup.execute(setup_args(path, ["--note", "Hi, it's Scout"]),
               pairing: fakes(),
               release_root: nil
             )

    assert_received {:posted, _url, %{"note" => "Hi, it's Scout"}}

    # Without --note: no note key at all.
    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
    File.rm(AtMcp.Spaces.key_path(@agent))
    drain()

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes(), release_root: nil)

    assert_received {:posted, _url, body}
    refute Map.has_key?(body, "note")

    # Over 300 characters: refused, no key made and nothing posted.
    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
    File.rm(AtMcp.Spaces.key_path(@agent))
    drain()

    assert {:error, %Failure{detail: :invalid_note}} =
             AtMcp.AccountSetup.execute(
               setup_args(path, ["--note", String.duplicate("a", 301)]),
               pairing: fakes(),
               release_root: nil
             )

    seen = drain()
    refute Enum.any?(seen, &match?({:posted, _, _}, &1))
    refute Enum.any?(seen, &match?({:generated, _}, &1))
  end

  test "setup signs up and saves the account with its key and no password; nothing about the wait is kept",
       %{path: path} do
    assert {:ok, result} =
             AtMcp.AccountSetup.execute(setup_args(path, []),
               pairing: fakes(),
               release_root: nil
             )

    key_file = AtMcp.Spaces.key_path(@agent)
    assert result.key_file == key_file
    assert result.status == "pendingApproval"
    assert result.principal == @principal
    assert result.message =~ "Asked boss.example to answer for @scout.example"
    assert result.message =~ "endorse_agent"
    # An endorsement from outside Delvetown doesn't let a waiting agent in.
    assert result.message =~ "hosted outside Delvetown"
    assert result.message =~ "setup OTHER_NAME --code-stdin"
    assert result.message =~ "they can't approve a new login key for it"
    assert result.message =~ "name_principal"
    assert result.message =~ "lapses at 2026-12-11T02:00:00Z"
    code = AtMcp.Pairing.join_code(@agent, @did_key)
    assert result.fingerprint == code
    assert result.message =~ "Key code: #{code}"
    assert result.next =~ "setup scout --resume"
    assert is_map(result.mcp)

    {:ok, [saved]} = AtMcp.AccountConfig.load(path)

    assert saved == %{
             "id" => "scout",
             "did" => @agent,
             "handle" => "scout.example",
             "service" => @service,
             "key_file" => key_file
           }

    assert File.stat!(key_file).mode |> Bitwise.band(0o777) == 0o600
    refute File.exists?(Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json"))

    # Set up again under the same name: refused, nothing asked twice.
    drain()

    assert {:error, :duplicate_id} =
             AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes())

    refute Enum.any?(drain(), &match?({:posted, _, _}, &1))
  end

  test "an unknown outcome keeps the key; the retry asks with it and doesn't call its own handle taken",
       %{path: path} do
    assert {:error, %Failure{kind: :indeterminate}} =
             AtMcp.AccountSetup.execute(setup_args(path, []),
               pairing: fakes(answer: {:error, :timeout})
             )

    pending_key = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    assert File.exists?(pending_key)
    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    assert {:generated, ^pending_key} = Enum.find(drain(), &match?({:generated, _}, &1))

    # The account was made meanwhile: its handle resolves now. The retry
    # asks with the kept key, so its key code is that key's.
    assert {:ok, %{account: %{"did" => @agent}, fingerprint: code}} =
             AtMcp.AccountSetup.execute(setup_args(path, []),
               pairing: fakes(taken: ["scout.example"]),
               release_root: nil
             )

    msgs = drain()
    assert {:public, ^pending_key} = Enum.find(msgs, &match?({:public, _}, &1))
    refute Enum.any?(msgs, &match?({:generated, _}, &1))
    refute Enum.any?(msgs, &match?({:looked, _}, &1))
    refute File.exists?(pending_key)
    assert code == AtMcp.Pairing.join_code(@agent, @did_key)
  end

  test "setup refuses a handle the PDS would refuse before any key is made", %{path: path} do
    setup = fn args ->
      AtMcp.AccountSetup.execute(
        ["--file", path, "setup" | args] ++ ["--principal", "boss.example", "--service", @service],
        pairing: fakes(taken: ["taken.example"])
      )
    end

    for {args, said} <- [
          {["ab"], "Handle too short: at least 3 characters before .example"},
          {["admin"], "Reserved handle: admin.example is a name the PDS keeps back"},
          {["abcdefghijklmnopqrs"], "Handle too long: at most 18 characters before .example"},
          {["taken"], "Handle already taken: @taken.example belongs to another account"},
          {["scout", "--handle", "scout.elsewhere.net"],
           "Unsupported handle domain: this server gives handles under .example"},
          {["scout", "--handle", "a.b.example"],
           "Invalid characters in handle: only letters, digits and hyphens before .example"}
        ] do
      assert {:error, {:handle_refused, ^said}} = setup.(args)
    end

    # NAME starts the handle: one that can't is refused first.
    assert {:error, :invalid_agent_name} = setup.(["my_agent"])

    msgs = drain()
    refute Enum.any?(msgs, &match?({:generated, _}, &1))
    refute Enum.any?(msgs, &match?({:posted, _, _}, &1))
  end

  test "setup takes names the PDS takes, and --name; the longest domain counts", %{path: path} do
    base = fakes()

    get_json = fn
      @service <> "/xrpc/com.atproto.server.describeServer" ->
        {:ok, %{"did" => @pds_did, "availableUserDomains" => [".example", ".town.example"]}}

      url ->
        base.get_json.(url)
    end

    for {args, handle} <- [
          {["setup", "abc"], "abc.example"},
          {["setup", "abcdefghijklmnopqr"], "abcdefghijklmnopqr.example"},
          {["setup", "my-agent"], "my-agent.example"},
          {["setup", "Wren"], "wren.example"},
          {["setup", "--name", "wren"], "wren.example"}
        ] do
      File.rm(path)
      File.rm_rf!(AtMcp.Spaces.keys_dir())
      drain()

      assert {:ok, %{account: %{"handle" => ^handle}}} =
               AtMcp.AccountSetup.execute(
                 ["--file", path] ++
                   args ++ ["--principal", "boss.example", "--service", @service],
                 pairing: %{base | get_json: get_json},
                 release_root: nil
               ),
             inspect(args)

      assert {:posted, _, %{"handle" => ^handle}} =
               Enum.find(drain(), &match?({:posted, _, _}, &1))
    end

    assert {:error,
            {:handle_refused, "Handle too short: at least 3 characters before .town.example"}} =
             AtMcp.AccountSetup.execute(
               setup_args(path, ["--handle", "ab.town.example"]) |> List.replace_at(3, "short"),
               pairing: %{base | get_json: get_json}
             )
  end

  test "connection flags are checked before any key is made or anything sent", %{path: path} do
    for extra <- [
          ["--scope", "admin"],
          ["--format", "xml"],
          ["--transport", "ftp"],
          ["--wake", ""]
        ] do
      assert {:error, _} = AtMcp.AccountSetup.execute(setup_args(path, extra), pairing: fakes())
    end

    assert {:error, {:principal_missing, "scout"}} =
             AtMcp.AccountSetup.execute(
               ["--file", path, "setup", "scout", "--service", @service],
               pairing: fakes()
             )

    assert drain() == []
    # Only the signup's lock: no key.
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "*.json")) == []
  end

  # The running service, as `at_mcp-accounts reload` reaches it.
  defp service(answer) do
    test = self()

    [
      release_root: "/opt/at_mcp",
      rpc: fn command, ["rpc", expression], _ ->
        send(test, {:rpc, command, expression})
        answer
      end
    ]
  end

  test "--wake is saved and the file applied; an account waiting isn't told to reload", %{
    path: path
  } do
    answer =
      ~s({"ok":false,"accounts":[{"id":"scout","status":"unavailable","reason":"pending_approval","retried":false,"message":"This agent's join is waiting for its principal to endorse it."}],"unchanged":[],"dids":{"scout":"#{@agent}"}}\n)

    assert {:ok, result} =
             AtMcp.AccountSetup.execute(
               setup_args(path, ["--wake", "run-agent --inbox scout", "--scope", "manage"]),
               [pairing: fakes()] ++ service({answer, 0})
             )

    assert_received {:rpc, "/opt/at_mcp/bin/at_mcp", "AtMcp.CLI.account(\"reload\"" <> _}
    assert result.wake == "command"
    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["wake"] == %{"command" => "run-agent --inbox scout"}
    assert result.reason == "pending_approval"
    assert result.status == "pendingApproval"
    refute Map.has_key?(result, :left)
    assert result.next =~ "Waiting for boss.example"
    assert result.next =~ "setup scout --resume"

    # What the principal needs stays, though the service answered (#673): its
    # own words are in applied_note.
    assert result.message =~ "Asked boss.example to answer for"
    assert result.message =~ "Key code: #{result.fingerprint}"
    assert result.message =~ "The wait lapses at #{result.expires_at}"
    assert result.message =~ "endorse_agent"
    assert result.applied_note =~ "This agent's join is waiting for its principal"

    assert {:ok, [%{scope: :manage, account: "scout"}]} =
             AtMcp.Grants.list(path: AtMcp.Grants.path_for(path))
  end

  test "a step that doesn't take effect is still said as what is left", %{path: path} do
    assert {:ok, result} =
             AtMcp.AccountSetup.execute(
               setup_args(path, ["--wake", "run-agent 'scout'", "--transport", "stdio"]),
               [pairing: fakes()] ++ service({"nodedown", 1})
             )

    assert result.left == ["at_mcp-accounts reload"]
    assert result.next =~ "What is left, in order: at_mcp-accounts reload"
    assert result.next =~ "setup scout --resume"
  end

  # --- --resume and --cancel: the PDS asked each time ---

  defp signed_up(path) do
    {:ok, _} =
      AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes(), release_root: nil)

    drain()
    :ok
  end

  test "--resume asks getAgentState by keyProof: not yet says the wait plainly; ok signs in and starts it",
       %{path: path} do
    signed_up(path)
    resume = ["--file", path, "setup", "scout", "--resume"]

    assert {:ok, %{status: "waiting", message: m}} =
             AtMcp.AccountSetup.execute(resume, pairing: fakes())

    assert m =~ "Not yet: its principal hasn't endorsed it"
    assert m =~ "hosted outside Delvetown"
    refute m =~ "alsoKnownAs"
    assert_received {:agent_state, %{"did" => @agent, "keyProof" => "proof-jwt"}}

    assert_received {:proved,
                     %{
                       iss: @agent,
                       sub: @agent,
                       aud: @pds_did,
                       lxm: "town.delve.agent.getAgentState"
                     }}

    # Endorsed, but the join can't complete: why, in plain words (#770).
    # As the PDS answers a pending signup: agent false, ok true (#601); no
    # key login is tried.
    blocked = %{
      "did" => @agent,
      "agent" => false,
      "ok" => true,
      "principals" => [],
      "blocked" => "noInviteAvailable"
    }

    assert {:ok, %{status: "waiting", blocked: "noInviteAvailable", message: m, next: n}} =
             AtMcp.AccountSetup.execute(resume, pairing: fakes(state: {:ok, blocked}))

    assert m =~ "its principal has no invite left"
    refute m =~ "hasn't endorsed"
    assert n =~ "Nothing to do here"
    refute_received {:key_login, _, _}

    # Not endorsed yet, as the PDS answers it (agent false, ok true): the
    # wait, not a failed key login.
    pending = Map.delete(blocked, "blocked")

    assert {:ok, %{status: "waiting", blocked: nil, message: m}} =
             AtMcp.AccountSetup.execute(resume, pairing: fakes(state: {:ok, pending}))

    assert m =~ "its join still waits for its principal's endorsement"
    assert m =~ "hosted outside Delvetown"

    # Another refusal is the PDS's own sentence.
    stopped = %{
      waiting_state()
      | "refusals" => [%{"reason" => "AgentStopped", "message" => "Stopped by its principal."}]
    }

    assert {:ok,
            %{
              status: "waiting",
              message: "Not yet: its PDS says it may not act. Stopped by its principal.",
              next: "Run the same command again once the stop is lifted."
            }} =
             AtMcp.AccountSetup.execute(resume, pairing: fakes(state: {:ok, stopped}))

    # Endorsed but with a refusal its PDS reports and doesn't enforce yet
    # (observe mode): it starts, as 0.6.0's check before writes lets it
    # write, and says what its PDS reports. Stopped as well, it waits.
    foreign = %{
      active_state()
      | "ok" => false,
        "rotationKeys" => "foreign",
        "refusals" => [
          %{
            "reason" => "AgentForeignRotationKey",
            "message" => "A rotation key isn't the host's."
          }
        ]
    }

    assert {:ok, %{status: "active", message: observed}} =
             AtMcp.AccountSetup.execute(resume,
               pairing: fakes(state: {:ok, foreign}),
               key_login: fn did, _ -> {:ok, %{did: did}} end,
               release_root: nil
             )

    assert observed =~ "A rotation key isn't the host's."
    assert observed =~ "doesn't refuse on that yet"

    assert {:ok, %{status: "waiting"}} =
             AtMcp.AccountSetup.execute(resume,
               pairing: fakes(state: {:ok, %{foreign | "stopped" => true}})
             )

    # Once its PDS enforces the check, that refusal keeps it waiting.
    assert {:ok, %{status: "waiting"}} =
             AtMcp.AccountSetup.execute(resume,
               pairing: fakes(state: {:ok, foreign}, enforced: true)
             )

    # The wait itself never starts it, whatever else the answer says.
    assert {:ok, %{status: "waiting"}} =
             AtMcp.AccountSetup.execute(resume,
               pairing:
                 fakes(
                   state:
                     {:ok,
                      %{
                        foreign
                        | "refusals" => [%{"reason" => "AgentNoPrincipal", "message" => "none"}]
                      }}
                 )
             )

    # Endorsed: the key must sign in before it is said to be in.
    assert {:error, :key_refused} =
             AtMcp.AccountSetup.execute(resume,
               pairing: fakes(state: {:ok, active_state()}),
               key_login: fn _, _ ->
                 {:error, Failure.new(:auth_refused, detail: "key_refused", message: "no")}
               end
             )

    test = self()

    assert {:ok, %{status: "active", message: message, principals: [@principal]} = result} =
             AtMcp.AccountSetup.execute(resume,
               pairing: fakes(state: {:ok, active_state()}),
               key_login: fn did, key_file ->
                 send(test, {:key_login, did, key_file})
                 {:ok, %{did: did}}
               end,
               release_root: nil
             )

    assert message =~ "In: its principal has endorsed @scout.example"
    refute message =~ "Keep a copy"

    # Named, but not endorsed, or not readable now: in, and never said to be
    # endorsed.
    for {pair, words} <- [
          {"noEndorsement", "If they just did, it can take up to a minute to show"},
          {"unknown", "couldn't be read now"}
        ] do
      named = [%{"did" => @principal, "pair" => pair, "standing" => "good"}]

      assert {:ok, %{status: "active", message: unpaired}} =
               AtMcp.AccountSetup.execute(resume,
                 pairing: fakes(state: {:ok, %{active_state() | "principals" => named}}),
                 key_login: fn did, _ -> {:ok, %{did: did}} end,
                 release_root: nil
               )

      assert unpaired =~ "In: @scout.example may act"
      assert unpaired =~ words
      assert unpaired =~ "Keep a copy of its key file, #{AtMcp.Spaces.key_path(@agent)},"
      refute unpaired =~ "In: its principal has endorsed"
    end

    assert_received {:key_login, @agent, key_file}
    assert key_file == AtMcp.Spaces.key_path(@agent)
    refute result.applied

    # In, but the service doesn't run it, though nothing of it changed: never
    # "Done" (#652).
    resumed = fn rows ->
      answer =
        Jason.encode!(%{
          ok: true,
          accounts: [],
          unchanged: ["scout"],
          not_running: rows,
          dids: %{"scout" => @agent}
        })

      {:ok, result} =
        AtMcp.AccountSetup.execute(
          resume,
          [
            pairing: fakes(state: {:ok, active_state()}),
            key_login: fn did, _ -> {:ok, %{did: did}} end
          ] ++ service({answer <> "\n", 0})
        )

      result
    end

    assert %{applied: true, next: "Done: the service runs it now."} = resumed.([])

    paused = resumed.([%{id: "scout", status: "disconnected"}])
    refute paused.applied
    refute paused.next =~ "Done"
    assert paused.next =~ "at_mcp-accounts reconnect scout"
    assert paused.applied_note =~ "at_mcp-accounts reconnect scout"

    starting =
      resumed.([
        %{
          id: "scout",
          status: "unavailable",
          reason: "starting",
          retried: true,
          message: "The service's words."
        }
      ])

    assert starting.message == paused.message
    assert starting.applied_note =~ "The service's words."

    refute starting.applied
    refute starting.next =~ "Done"
    assert starting.next =~ "tries it again by itself"

    # Another account's row says nothing of this one.
    assert %{applied: true} = resumed.([%{id: "other", status: "disconnected"}])

    # The PDS couldn't be asked: nothing is guessed.
    assert {:error, %Failure{kind: :indeterminate}} =
             AtMcp.AccountSetup.execute(resume, pairing: fakes(state: {:error, :timeout}))

    # The key's proof refused: gone only when getJoinStatus says the PDS
    # has no such account; otherwise not said as gone.
    proof_refused = {:error, {:http, 401, %{"error" => "InvalidKeyProof"}}}

    assert {:error, {:join_gone, "scout"} = reason} =
             AtMcp.AccountSetup.execute(resume,
               pairing:
                 fakes(
                   state: proof_refused,
                   join_status: {:error, {:http, 400, %{"error" => "AccountNotFound"}}}
                 )
             )

    assert AtMcp.AccountSetup.said(reason) =~ "setup scout --cancel"

    for status <- [{:ok, %{"status" => "active"}}, {:error, :timeout}] do
      assert {:error, %Failure{detail: "InvalidKeyProof"}} =
               AtMcp.AccountSetup.execute(resume,
                 pairing: fakes(state: proof_refused, join_status: status)
               )
    end
  end

  test "--cancel forgets a waiting signup, its entry and grants, and keeps its key", %{path: path} do
    signed_up(path)
    key_file = AtMcp.Spaces.key_path(@agent)
    key = File.read!(key_file)
    grants = AtMcp.Grants.path_for(path)
    assert {:ok, [_]} = AtMcp.Grants.list(path: grants)
    connection = Path.join([Path.dirname(path), "connections", "scout.json"])
    assert File.exists?(connection)

    # While its grants can't be revoked nothing is taken, so none outlives
    # the account, and the same command works later.
    entry = File.read!(path)
    {:ok, held} = AtMcp.NativeLock.flock(grants <> ".lock", wait: false, monitor_owner: false)

    assert {:error, {:grants_not_revoked, "scout", ^grants, :config_busy, false}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    AtMcp.NativeLock.unflock(held)
    assert File.read!(path) == entry
    assert File.read!(key_file) == key
    assert Path.wildcard(key_file <> ".kept-*") == []
    assert File.exists?(connection)
    assert {:ok, [_]} = AtMcp.Grants.list(path: grants)

    assert {:ok, %{status: "cancelled", message: m}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    # The PDS says it waits also when its principal has endorsed it and has no
    # invite to spend: once they have one, this key is its only way in.
    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    refute File.exists?(key_file)
    assert [kept] = Path.wildcard(key_file <> ".kept-*")
    assert File.read!(kept) == key
    assert m =~ "Its login key was moved to #{kept}"

    assert m =~
             "If the principal has endorsed the agent, or still does, this key is its only way in"

    assert m =~
             "at_mcp-accounts add-agent scout --did #{@agent} --key-file #{kept} saves it here again."

    assert m =~ "lapses"
    assert {:ok, []} = AtMcp.Grants.list(path: AtMcp.Grants.path_for(path))
    assert_received {:join_status, %{"did" => @agent}}

    # Its saved MCP entry, which held the grant, goes too.
    refute File.exists?(Path.join([Path.dirname(path), "connections", "scout.json"]))

    # A name never set up here is no join either.
    assert {:error, :not_found} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "nobody", "--cancel"],
               pairing: fakes()
             )
  end

  # The key folder is under "Application Support" on a Mac.
  test "a printed command's path is one word to a shell, with a space or a quote in it", %{
    path: path
  } do
    cancel = ["--file", path, "setup", "scout", "--cancel"]

    for folder <- ["Application Support", "scout's keys"] do
      keys = Path.join([Path.dirname(path), folder, "keys"])
      Application.put_env(:at_mcp, :keys_dir, keys)

      # A saved account that waits, whose key is moved aside.
      signed_up(path)
      assert {:ok, %{message: m}} = AtMcp.AccountSetup.execute(cancel, pairing: fakes())
      assert [kept] = Path.wildcard(Path.join(keys, "login-*.kept-*"))
      assert ShellWords.after_flag(m, "--key-file", " saves it here again") == [kept]

      # A signup that never finished.
      assert {:error, _} =
               AtMcp.AccountSetup.execute(setup_args(path, []),
                 pairing: fakes(answer: {:error, :timeout}),
                 release_root: nil
               )

      assert {:ok, %{key_file: kept, message: m}} =
               AtMcp.AccountSetup.execute(cancel, pairing: fakes())

      assert ShellWords.after_flag(m, "--key-file", " (the principal sees") == [kept]
    end
  end

  # The DID and the handle are the account server's words.
  test "a DID or handle with a shell command in it is quoted in every command that is printed",
       %{path: path} do
    ran = Path.join(Path.dirname(path), "ran")
    did = "did:plc:x;touch${IFS}#{ran};echo"
    signed_up(path)
    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    File.write!(path, Jason.encode!(%{version: 1, accounts: [%{saved | "did" => did}]}))

    assert {:ok, %{status: "cancelled", message: m}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    assert ShellWords.after_flag(m, "--did", " --key-file") == [did]

    said = &AtMcp.AccountSetup.message_for/1
    stopped = said.({:found_but_stopped, "setup", "scout", "scout.example", did, "/k/key.json"})
    assert ShellWords.after_flag(stopped, "--did", " --key-file") == [did]
    gone = said.({:found_but_cancelled, "setup", "scout", "scout.example", did, nil})
    assert ShellWords.after_flag(gone, "--did", ", and a principal") == [did]

    handle = "x;touch${IFS}#{ran};echo"
    steps = AtMcp.Spaces.SignIns.steps("did:plc:nobody", handle)
    assert ShellWords.after_flag(steps, "--handle", " (with its") == [handle]
    refute File.exists?(ran)
  end

  test "--cancel leaves a waiting signup's key where it is when it can't be moved, and says so",
       %{
         path: path
       } do
    signed_up(path)
    key_file = AtMcp.Spaces.key_path(@agent)
    key = File.read!(key_file)
    keys = Path.dirname(key_file)
    mode = File.stat!(keys).mode
    File.chmod!(keys, 0o500)
    on_exit(fn -> File.chmod(keys, mode) end)

    assert {:ok, %{status: "cancelled", message: m}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    assert File.read!(key_file) == key
    assert m =~ "Its login key was left at #{key_file}, since it couldn't be moved"
    assert m =~ "add-agent scout --did #{@agent} --key-file #{key_file} saves it here again."
    assert {:ok, []} = AtMcp.AccountConfig.load(path)
  end

  test "--cancel of a waiting signup whose key file is missing says so, not that it was left", %{
    path: path
  } do
    signed_up(path)
    key_file = AtMcp.Spaces.key_path(@agent)
    File.rm!(key_file)

    assert {:ok, %{status: "cancelled", message: m}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    assert m =~ "wasn't found at #{key_file}"
    refute m =~ "left at" or m =~ "moved to" or m =~ "add-agent"
  end

  test "--cancel never takes the key of an agent its PDS lets act; it still cancels one gone; unknown takes nothing",
       %{path: path} do
    signed_up(path)
    key_file = AtMcp.Spaces.key_path(@agent)
    cancel = ["--file", path, "setup", "scout", "--cancel"]

    # No join waits (an agent let in, a stopped one, a person's account
    # given a key all answer active), whatever getAgentState says.
    for state <- [
          {:ok, active_state()},
          {:ok,
           %{
             waiting_state()
             | "refusals" => [%{"reason" => "AgentStopped", "message" => "Stopped."}]
           }},
          {:error, {:http, 401, %{"error" => "InvalidKeyProof"}}}
        ],
        status <- [{:ok, %{"status" => "active"}}, {:ok, %{"status" => "accepted"}}] do
      assert {:error, {:join_already_active, "scout"} = reason} =
               AtMcp.AccountSetup.execute(cancel,
                 pairing: fakes(state: state, join_status: status)
               )

      assert is_binary(AtMcp.AccountSetup.said(reason))
      assert {:ok, [%{"id" => "scout"}]} = AtMcp.AccountConfig.load(path)
      assert File.exists?(key_file)
    end

    # Unknown now: nothing is taken.
    for status <- [{:error, :timeout}, {:error, {:http, 500}}, {:ok, %{}}] do
      assert {:error, %Failure{kind: :indeterminate}} =
               AtMcp.AccountSetup.execute(cancel, pairing: fakes(join_status: status))

      assert File.exists?(key_file)
    end

    # Lapsed, not yet deleted: cancelled.
    assert {:ok, %{status: "cancelled"}} =
             AtMcp.AccountSetup.execute(cancel,
               pairing: fakes(join_status: {:ok, %{"status" => "lapsed"}})
             )

    refute File.exists?(key_file)
    assert [lapsed] = Path.wildcard(key_file <> ".kept-*")
    File.rm!(lapsed)
    signed_up(path)

    # Gone at the PDS (lapsed and deleted, or taken down, which can be
    # lifted): cancelled, and the key set aside.
    assert {:ok, %{status: "cancelled", message: m}} =
             AtMcp.AccountSetup.execute(cancel,
               pairing:
                 fakes(
                   state: {:error, {:http, 401, %{"error" => "InvalidKeyProof"}}},
                   join_status: {:error, {:http, 400, %{"error" => "AccountNotFound"}}}
                 )
             )

    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    refute File.exists?(key_file)
    assert [kept] = Path.wildcard(key_file <> ".kept-*")
    assert m =~ "Its login key was moved to #{kept}"
    assert m =~ "A takedown can be lifted"
  end

  # The answer is lost, the principal endorses the agent, and the retry gets
  # KeyInUse: at_mcp's own advice then is --cancel, and the key is the active
  # agent's only way in.
  test "after a lost answer and KeyInUse, --cancel keeps the key, and says how to save the agent",
       %{
         path: path
       } do
    setup = fn answer ->
      AtMcp.AccountSetup.execute(setup_args(path, []),
        pairing: fakes(answer: answer),
        release_root: nil
      )
    end

    assert {:error, %Failure{kind: :indeterminate}} = setup.({:error, :timeout})
    pending_key = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    key = File.read!(pending_key)
    asked = File.read!(pending_key <> ".for")

    assert {:error, %Failure{detail: :key_in_use, message: m}} =
             setup.({:error, {:http, 400, %{"error" => "KeyInUse"}}})

    assert m =~ "Don't delete the key" and m =~ "setup scout --cancel moves it aside"
    assert m =~ "run setup again with another NAME or --handle"

    assert {:ok, %{status: "set_aside", key_file: kept, message: m}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    refute File.exists?(pending_key)
    assert File.read!(kept) == key
    assert File.read!(kept <> ".for") == asked
    assert m =~ "moved to #{kept}, not deleted"
    assert m =~ "add-agent scout --did <its DID> --key-file #{kept}"
    assert m =~ "the principal sees its DID on delve.town/agents"
    assert m =~ "if no file is there now"
    refute m =~ "can't act"

    # The next setup makes a new key.
    drain()

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes(), release_root: nil)

    assert {:generated, ^pending_key} = Enum.find(drain(), &match?({:generated, _}, &1))
  end

  # A key beside a saved account of the same name can be another agent's.
  test "--cancel of a saved account moves aside the key of another signup too, and says so",
       %{path: path} do
    other = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    waits = {:ok, %{"status" => "pendingApproval"}}
    gone = {:error, {:http, 400, %{"error" => "AccountNotFound"}}}

    cancel = fn status ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
        pairing: fakes(join_status: status)
      )
    end

    for status <- [waits, gone],
        record <- [
          ~s({"invite":true}),
          "not json",
          nil,
          ~s({"principal":"boss.example","handle":"scout.example"})
        ] do
      signed_up(path)
      File.write!(other, "another agent's key")
      if record, do: File.write!(other <> ".for", record)

      assert {:ok, %{status: "cancelled", message: m}} = cancel.(status)
      refute File.exists?(other)
      refute File.exists?(other <> ".for")
      kept = Path.wildcard(other <> ".kept-*") |> Enum.reject(&String.ends_with?(&1, ".for"))

      assert [kept] = kept
      assert File.read!(kept) == "another agent's key"
      assert m =~ "moved to #{kept}, not deleted"
      if record, do: assert(File.read!(kept <> ".for") == record)

      for f <- Path.wildcard(other <> ".kept-*"), do: File.rm!(f)
      for f <- Path.wildcard(AtMcp.Spaces.key_path(@agent) <> ".kept-*"), do: File.rm!(f)
    end

    # None there: nothing is said of one.
    signed_up(path)
    assert {:ok, %{message: m}} = cancel.(waits)
    refute m =~ "kept for a signup"
    refute m =~ "Another key"

    # A signup under the name runs now: its key is left alone, and that's said.
    signed_up(path)
    File.write!(other, "another agent's key")
    {:ok, held} = AtMcp.NativeLock.flock(other <> ".lock", wait: false, monitor_owner: false)

    try do
      assert {:ok, %{message: m}} = cancel.(waits)
      assert m =~ "it stays where it is"
      assert File.read!(other) == "another agent's key"
    after
      AtMcp.NativeLock.unflock(held)
    end
  end

  # Put back without its record, or parted from it by a stop: nothing shows
  # that it named a principal.
  test "--cancel moves aside a kept key with no record beside it, and names no record", %{
    path: path
  } do
    key = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    File.mkdir_p!(Path.dirname(key))
    File.write!(key, "the only key")

    assert {:ok, %{status: "set_aside", key_file: kept, message: m}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    refute File.exists?(key)
    assert File.read!(kept) == "the only key"
    assert m =~ "put it back (as #{key}, if no file is there now)"
    refute m =~ ".for"
  end

  test "a key another account holds is never said to be deleted, and --cancel is the way on", %{
    path: path
  } do
    in_use = {:error, {:http, 400, %{"error" => "KeyInUse"}}}

    for args <- [setup_args(path, []), invite_args(path, ["--code", @invite])] do
      assert {:error, %Failure{detail: :key_in_use, message: m}} =
               AtMcp.AccountSetup.execute(args, pairing: fakes(answer: in_use))

      assert m =~ "setup scout --cancel"
      # An earlier run may have made the account.
      assert m =~ "This run made nothing"
      refute m =~ "Nothing was made"
      refute m =~ "Delete"

      assert {:ok, _} =
               AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
                 pairing: fakes()
               )
    end

    # An answer that stays unknown has a way out too.
    busy = {:error, {:http, 400, %{"error" => "InvalidRequest"}}}

    assert {:error, %Failure{kind: :indeterminate, message: m}} =
             AtMcp.AccountSetup.execute(invite_args(path, ["--code", @invite]),
               pairing: fakes(answer: busy)
             )

    assert m =~ "--cancel" and m =~ "keeps the key and says where"
  end

  test "a retry of an unfinished signup asks as it was first asked, or is refused", %{path: path} do
    assert {:error, %Failure{kind: :indeterminate}} =
             AtMcp.AccountSetup.execute(setup_args(path, []),
               pairing: fakes(answer: {:error, :timeout})
             )

    pending_key = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    assert File.exists?(pending_key)
    drain()

    other =
      Enum.map(setup_args(path, []), fn
        "boss.example" -> "other.example"
        arg -> arg
      end)

    refute other == setup_args(path, [])

    assert {:error, {:join_retry_differs, "scout", %{"principal" => "boss.example"}} = reason} =
             AtMcp.AccountSetup.execute(other, pairing: fakes())

    assert AtMcp.AccountSetup.said(reason) =~ "setup scout --cancel"
    refute Enum.any?(drain(), &match?({:posted, _, _}, &1))
    assert File.exists?(pending_key)

    # As first asked: it goes on with the same key, and the record goes once
    # the account is saved.
    assert {:ok, _} =
             AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes(), release_root: nil)

    refute Enum.any?(drain(), &match?({:generated, _}, &1))
    refute File.exists?(pending_key)
    refute File.exists?(pending_key <> ".for")
  end

  test "two setups of one name at once: the second is refused as busy", %{path: path} do
    lock = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json.lock")
    {:ok, held} = AtMcp.NativeLock.flock(lock, wait: false, monitor_owner: false)

    try do
      assert {:error, :pairing_busy} =
               AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes())

      refute Enum.any?(drain(), &match?({:generated, _}, &1))
    after
      AtMcp.NativeLock.unflock(held)
    end

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes(), release_root: nil)
  end

  # What a GET of describeServer gives, and what is said of the server.
  @undescribed [
    {{:error, %Req.TransportError{reason: :econnrefused}},
     "https://pds.example couldn't be reached (connection refused)."},
    {{:error, {:http, 404}},
     "https://pds.example answered, but not as an account server (HTTP 404 to describeServer)."},
    {{:error, {:http, 404, %{"message" => "a page's words"}}},
     "https://pds.example answered, but not as an account server (HTTP 404 to describeServer)."},
    {{:error, %Jason.DecodeError{position: 0, token: nil, data: "<html>"}},
     "https://pds.example answered, but not as an account server (describeServer named no DID)."},
    {{:ok, %{"availableUserDomains" => []}},
     "https://pds.example answered, but not as an account server (describeServer named no DID)."},
    {{:error, {:http, 503}},
     "https://pds.example was reached, but answered HTTP 503. It may work again shortly."},
    {{:error, {:http, 429, %{}}},
     "https://pds.example was reached, but answered HTTP 429. It may work again shortly."}
  ]

  test "a server that doesn't describe itself is named, with whether it was reached", %{
    path: path
  } do
    for {result, said} <- @undescribed do
      deps = %{fakes() | get_json: fn _ -> result end}

      # The reads setup makes first.
      assert {:error, reason} = AtMcp.AccountSetup.execute(setup_args(path, []), pairing: deps)
      text = AtMcp.AccountSetup.message_for(reason)
      assert String.starts_with?(text, said <> " Check --service"), text
      assert text =~ "without it, at_mcp uses #{AtMcp.Network.default_service()}"
      assert text =~ "For a test copy, give its account server's address with --service URL."

      # The signup's own.
      assert {:error, %Failure{kind: :indeterminate, detail: :unreadable_server} = failure} =
               signup(%{}, deps)

      assert String.starts_with?(failure.message, said <> " Nothing was sent. Check --service"),
             failure.message

      # An account that is saved has its server: nothing about --service.
      assert {:error, %Failure{kind: :indeterminate, detail: :unreadable_server} = failure} =
               Join.pds_did(@service, deps)

      assert failure.message == said <> " Nothing was sent."
    end

    refute Enum.any?(drain(), &match?({:posted, _, _}, &1))
  end
end
