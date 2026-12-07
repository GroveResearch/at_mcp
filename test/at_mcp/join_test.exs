defmodule AtMcp.JoinTest do
  @moduledoc """
  An agent joining by asking its principal (`AtMcp.Join`, `at_mcp-accounts
  setup NAME --code INVITE` or `setup NAME --principal HANDLE [--code
  CODE]`, `--resume`, `--cancel`): the
  code's format and hash, the signup's body and proof, every named refusal,
  the account saved as waiting, and the gate that keeps a waiting account
  from signing in. The helper, the PDS's reads and the signup's POST are
  functions here.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.Join

  @service "https://pds.example"
  @pds_did "did:web:pds.example"
  @principal "did:plc:principalxxxxxxxxxxxxxx"
  @agent "did:plc:agentxxxxxxxxxxxxxxxxxxx"
  @did_key "did:key:zDnaeJoinKey"
  @crockford ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"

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
  # `status` getJoinStatus's.
  defp fakes(opts \\ []) do
    test = self()
    answer = Keyword.get(opts, :answer, {:ok, ok_answer()})
    terms = Keyword.get(opts, :terms, true)
    status = Keyword.get(opts, :status, {:ok, %{"status" => "pendingApproval"}})
    taken = Keyword.get(opts, :taken, [])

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
        {:ok, %{"did" => @pds_did, "availableUserDomains" => [".example"]}}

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

      @service <> "/xrpc/town.delve.agent.getJoinStatus?" <> query ->
        send(test, {:join_status, URI.decode_query(query)})
        status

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
            code: nil,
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

  # --- the code ---

  test "a code is 12 Crockford base32 characters in groups of 4, hashed as the spec says" do
    for _ <- 1..50 do
      code = Join.new_code()
      assert code =~ ~r/\A[0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]{4}\z/
      plain = String.replace(code, "-", "")
      assert Enum.all?(String.to_charlist(plain), &(&1 in @crockford))
      assert Join.code?(code)
    end

    # Case, dashes and spaces don't count.
    assert Join.normalize_code("abcd-1234 wxyz") == "ABCD1234WXYZ"
    assert Join.show_code("abcd1234wxyz") == "ABCD-1234-WXYZ"
    # base64url(SHA-256("ABCD1234WXYZ")), unpadded, computed outside at_mcp.
    assert Join.code_hash("abcd-1234-wxyz") == "O7NIzzXAsl_M-da3lzDjngB3YsLEFggX3TLJvEDt7Bs"
    assert Join.code_hash("ABCD 1234 WXYZ") == Join.code_hash("abcd-1234-wxyz")

    # Not Crockford (I, L, O, U), or the wrong length.
    refute Join.code?("ABCD-1234-WXYI")
    refute Join.code?("ABCD-1234-WXYU")
    refute Join.code?("ABCD-1234-WXY")
    refute Join.code?(nil)
  end

  # --- the signup ---

  test "signup sends the handle, the key and its proof bound to the principal, the terms signature, and no code unless given" do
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
  end

  test "with a code the proof carries its hash and the body the normalized code; without terms no signature" do
    assert {:ok, _} = signup(%{code: "abcd-1234-wxyz"}, fakes(terms: false))
    msgs = drain()
    assert {:proved, proof} = Enum.find(msgs, &match?({:proved, _}, &1))
    assert proof.codeHash == "O7NIzzXAsl_M-da3lzDjngB3YsLEFggX3TLJvEDt7Bs"
    assert {:posted, _, body} = Enum.find(msgs, &match?({:posted, _, _}, &1))
    assert body["code"] == "ABCD1234WXYZ"
    refute Map.has_key?(body, "tosSignature")
  end

  test "a join's key code is over the agent's DID and its key, as the spec's worked example" do
    did = "did:plc:agentexampleaaaaaaaaaaaa"
    key = "did:key:zDnaebhtjSgCXgN3uPg8pNTv5CCrxKvR3sZPYpYH3PyTqrgcb"
    assert AtMcp.Pairing.join_code(did, key) == "DWPJ-X65Z"
    # Not the key's own fingerprint, which repair and key requests keep.
    refute AtMcp.Pairing.join_code(did, key) == AtMcp.Pairing.fingerprint(key)
    refute AtMcp.Pairing.join_code("did:plc:otherexampleaaaaaaaaaaa", key) == "DWPJ-X65Z"
  end

  # Create's line under the agent model (delvetown-web#734): the word Code,
  # an invite exactly as issued, and the person's handle. The invite goes to
  # requestAgent as issued; only codeHash is over its normalized form, as
  # the PDS (#556) hashes it.
  test "Create's line with a Town invite: Code stripped, the invite sent as issued, codeHash normalized" do
    {code, handle} = Join.read_given("Code delve-town-abc2d-efg3h for @mira.delve.town")
    assert handle == "mira.delve.town"
    assert Join.code_kind(code) == :invite
    assert Join.code_to_send(code) == "delve-town-abc2d-efg3h"

    assert Join.code_hash(code) ==
             Base.url_encode64(:crypto.hash(:sha256, "DELVETOWNABC2DEFG3H"), padding: false)
  end

  test "what a person gives is read leniently: code and handle, or a bare code" do
    for given <- [
          "ABCD-EFGH-JKMN for @mira.delve.town",
          "  abcd-efgh-jkmn   FOR   mira.delve.town  ",
          "ABCD EFGH JKMN for @Mira.Delve.Town.",
          "abcdefghjkmn for @mira.delve.town\n",
          # The web's line, as Replace key's: "Code <code> for @handle".
          "Code ABCD-EFGH-JKMN for @mira.delve.town",
          "code abcd-efgh-jkmn for mira.delve.town"
        ] do
      assert {code, "mira.delve.town"} = Join.read_given(given), given
      assert Join.normalize_code(code) == "ABCDEFGHJKMN"
    end

    assert Join.read_given("ABCD-EFGH-JKMN") == {"ABCD-EFGH-JKMN", nil}
    assert Join.read_given("Code ABCD-EFGH-JKMN") == {"ABCD-EFGH-JKMN", nil}
    assert Join.read_given(nil) == {nil, nil}
    assert Join.same_principal?("@Mira.delve.town", "mira.delve.town")
    refute Join.same_principal?("mira.delve.town", "boss.example")
  end

  test "setup --code with the person's string needs no --principal; the code goes with it",
       %{path: path} do
    args = [
      "--file",
      path,
      "setup",
      "scout",
      "--service",
      @service,
      "--code",
      "abcd-efgh-jkmn for @Boss.example"
    ]

    assert {:ok, result} = AtMcp.AccountSetup.execute(args, pairing: fakes(), release_root: nil)
    assert result.message =~ "Asked boss.example to let @scout.example in, with their code"

    assert_received {:posted, _url, %{"principal" => @principal, "code" => "ABCDEFGHJKMN"}}
  end

  test "a bare code still goes with --principal; a string naming someone else is refused locally",
       %{path: path} do
    assert {:ok, _} =
             AtMcp.AccountSetup.execute(setup_args(path, ["--code", "ABCD-EFGH-JKMN"]),
               pairing: fakes(),
               release_root: nil
             )

    assert_received {:posted, _url, %{"principal" => @principal, "code" => "ABCDEFGHJKMN"}}

    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
    AtMcp.Join.Pending.delete(@agent)
    File.rm(AtMcp.Spaces.key_path(@agent))
    drain()

    # The same handle as --principal (case and @ aside) is fine.
    assert {:ok, _} =
             AtMcp.AccountSetup.execute(
               setup_args(path, ["--code", "ABCD-EFGH-JKMN for @BOSS.example"]),
               pairing: fakes(),
               release_root: nil
             )

    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
    AtMcp.Join.Pending.delete(@agent)
    File.rm(AtMcp.Spaces.key_path(@agent))
    drain()

    assert {:error, {:code_principal_mismatch, "mira.delve.town", "boss.example"} = reason} =
             AtMcp.AccountSetup.execute(
               setup_args(path, ["--code", "ABCD-EFGH-JKMN for @mira.delve.town"]),
               pairing: fakes(),
               release_root: nil
             )

    assert AtMcp.AccountSetup.said(reason) =~
             "The code is for @mira.delve.town, but --principal names boss.example"

    seen = drain()
    refute Enum.any?(seen, &match?({:posted, _, _}, &1))
    refute Enum.any?(seen, &match?({:generated, _}, &1))
  end

  test "bare setup NAME says the exact command, and makes nothing", %{path: path} do
    assert {:error, {:principal_missing, "scout"} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--service", @service],
               pairing: fakes(),
               release_root: nil
             )

    said = AtMcp.AccountSetup.said(reason)
    assert said =~ ~s(at_mcp-accounts setup scout --code "<what your person gave you>")
    assert said =~ "at_mcp-accounts setup scout --invite CODE"
    assert said =~ "at_mcp-accounts setup scout --principal HANDLE"
    seen = drain()
    refute Enum.any?(seen, &match?({:posted, _, _}, &1))
    refute Enum.any?(seen, &match?({:generated, _}, &1))
  end

  test "setup --invite signs up with the invite and no principal; the account is active at once",
       %{path: path} do
    active = %{"did" => @agent, "status" => "active", "expiresAt" => "2026-12-11T02:00:00Z"}

    assert {:ok, result} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--service",
                 @service,
                 "--invite",
                 "delve-town-abcde-fghij"
               ],
               pairing: fakes(answer: {:ok, active}),
               release_root: nil
             )

    # Key-first, the terms signed, the invite as the code: no principal at all.
    assert_received {:signed_tos, _}
    assert_received {:posted, url, body}
    assert url =~ "town.delve.agent.requestAgent"
    # As given: an invite has its own format, so it isn't normalized.
    assert body["code"] == "delve-town-abcde-fghij"
    assert body["tosSignature"] == "tos-sig"
    refute Map.has_key?(body, "principal")
    assert_received {:proved, proof}
    refute Map.has_key?(proof, :principal)
    # Hashed normalized, as the PDS compares it (inboxCodeHash).
    assert proof.codeHash == AtMcp.Join.code_hash("delve-town-abcde-fghij")

    # Active: saved as a key account, nothing waiting.
    assert result.status == "active"
    assert result.principal == nil
    assert result.message =~ "its account is active now"
    assert AtMcp.Join.Pending.get(@agent) == nil
    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["key_file"] == AtMcp.Spaces.key_path(@agent)
    refute Map.has_key?(saved, "password")
    refute File.exists?(Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json"))
  end

  test "--invite goes alone; the PDS's InviteRequired and PrincipalMismatch are said", %{
    path: path
  } do
    assert {:error, :invite_with_principal = reason} =
             AtMcp.AccountSetup.execute(
               setup_args(path, ["--invite", "delve-town-abcde-fghij"]),
               pairing: fakes(),
               release_root: nil
             )

    assert AtMcp.AccountSetup.said(reason) =~ "goes without --code and --principal"
    refute Enum.any?(drain(), &match?({:generated, _}, &1))

    for {name, code} <- [
          {"InviteRequired", :invite_required},
          {"PrincipalMismatch", :principal_mismatch}
        ] do
      assert {:error, %Failure{kind: :refused, detail: ^code, message: "Nothing was made: " <> _}} =
               signup(
                 %{principal: nil, code: "delve-town-abcde-fghij", invite: true},
                 fakes(answer: {:error, {:http, 400, %{"error" => name}}})
               )
    end
  end

  test "--invite refuses a blank invite and a note before anything is made", %{path: path} do
    base = ["--file", path, "setup", "scout", "--service", @service]

    for {extra, reason} <- [
          {["--invite", "   "], :invite_blank},
          {["--invite", "delve-town-abcde-fghij", "--note", "hi"], :invite_with_note}
        ] do
      assert {:error, ^reason} =
               AtMcp.AccountSetup.execute(base ++ extra, pairing: fakes(), release_root: nil)
    end

    seen = drain()
    refute Enum.any?(seen, &match?({:generated, _}, &1))
    refute Enum.any?(seen, &match?({:posted, _, _}, &1))
  end

  test "a join whose answer was lost and that was approved before the retry is saved as approved",
       %{path: path} do
    active = %{"did" => @agent, "status" => "active", "expiresAt" => "2026-12-11T02:00:00Z"}
    approved = {:ok, %{"status" => "active", "principal" => @principal}}

    assert {:ok, result} =
             AtMcp.AccountSetup.execute(setup_args(path, []),
               pairing: fakes(answer: {:ok, active}, status: approved),
               release_root: nil
             )

    assert result.status == "active"
    assert result.principal == @principal
    assert result.message =~ "Approved: boss.example let @scout.example in"
    assert result.message =~ "The PDS names #{@principal} as its principal"
    # Saved as an approved join: its key in place, nothing waiting, no note.
    assert AtMcp.Join.Pending.get(@agent) == nil
    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["key_file"] == AtMcp.Spaces.key_path(@agent)
    refute File.exists?(Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json"))

    # Where the PDS names no principal, it is a plain invite's account.
    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
    File.rm(AtMcp.Spaces.key_path(@agent))
    drain()

    assert {:error, {:plain_invite_made, "scout", @agent, _, _}} =
             AtMcp.AccountSetup.execute(setup_args(path, []),
               pairing: fakes(answer: {:ok, active}, status: {:ok, %{"status" => "active"}}),
               release_root: nil
             )

    assert {:ok, []} = AtMcp.AccountConfig.load(path)
  end

  test "an unknown --invite's key isn't taken by a --code or --principal signup of the same NAME",
       %{path: path} do
    kept = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    File.mkdir_p!(Path.dirname(kept))
    File.write!(kept, ~s({"kty":"EC","d":"join"}))
    File.write!(kept <> ".invite", "")
    drain()

    assert {:error, {:invite_key_kept, "scout", ^kept}} =
             AtMcp.AccountSetup.execute(setup_args(path, ["--code", "ABCD-EFGH-JKMN"]),
               pairing: fakes(),
               release_root: nil
             )

    assert File.exists?(kept) and File.exists?(kept <> ".invite")
    refute Enum.any?(drain(), &match?({:posted, _, _}, &1))
    File.rm!(kept)
    File.rm!(kept <> ".invite")
  end

  test "a first --invite the PDS refused leaves no key or note: a corrected invite starts afresh",
       %{path: path} do
    kept = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")

    assert {:error, %Failure{kind: :refused, detail: :handle_not_available}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--service",
                 @service,
                 "--invite",
                 "delve-town-abcde-fghij"
               ],
               pairing: fakes(answer: {:error, {:http, 400, %{"error" => "HandleNotAvailable"}}}),
               release_root: nil
             )

    refute File.exists?(kept)
    refute File.exists?(kept <> ".invite")
  end

  test "an invite retried with its kept key and refused InvalidCode is unknown, and the key stays",
       %{path: path} do
    kept = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    File.mkdir_p!(Path.dirname(kept))
    File.write!(kept, ~s({"kty":"EC","d":"join"}))
    File.chmod!(kept, 0o600)

    assert {:error, %Failure{kind: :indeterminate, detail: :signup_unknown, message: m}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--service",
                 @service,
                 "--invite",
                 "delve-town-abcde-fghij"
               ],
               pairing: fakes(answer: {:error, {:http, 400, %{"error" => "InvalidCode"}}}),
               release_root: nil
             )

    assert m =~ "don't delete it"
    assert File.exists?(kept)

    # --cancel, the command reached for next, never discards that key.
    assert {:error, {:invite_key_kept, "scout", ^kept} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes(),
               release_root: nil
             )

    assert AtMcp.AccountSetup.said(reason) =~ "setup scout --invite with the same invite"
    assert File.exists?(kept)
    File.rm!(kept <> ".invite")

    # A first try refused InvalidCode is the invite's fault, said so.
    File.rm!(kept)

    assert {:error, %Failure{kind: :refused, detail: :invalid_code, message: first}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--service",
                 @service,
                 "--invite",
                 "delve-town-abcde-fghij"
               ],
               pairing: fakes(answer: {:error, {:http, 400, %{"error" => "InvalidCode"}}}),
               release_root: nil
             )

    assert first =~ "the invite is unknown, used or expired"
  end

  test "a code that isn't one is refused before anything is made or sent" do
    assert {:error, %Failure{kind: :refused, detail: :invalid_code}} =
             signup(%{code: "not-a-code"}, fakes())

    msgs = drain()
    refute Enum.any?(msgs, &match?({:generated, _}, &1))
    refute Enum.any?(msgs, &match?({:posted, _, _}, &1))
  end

  test "each refusal of requestAgent has its own code; a 5xx or a lost answer is unknown" do
    for {status, error, code} <- [
          {400, "InvalidCode", :invalid_code},
          {400, "PrincipalNotFound", :principal_not_found},
          {400, "HandleNotAvailable", :handle_not_available},
          {400, "InvalidHandle", :invalid_handle},
          {400, "KeyInUse", :key_in_use},
          {400, "UnsupportedKeyType", :key_refused},
          {400, "InvalidKeyProof", :invalid_key_proof},
          {400, "InvalidTosSignature", :invalid_tos_signature},
          {400, "AgentDeclined", :agent_declined},
          {400, "AgentSignupDisabled", :agent_signup_disabled},
          {400, "PrincipalMismatch", :principal_mismatch},
          {400, "InviteRequired", :invite_required},
          {503, "ReplayCheckUnavailable", :replay_check_unavailable},
          {429, "RateLimitExceeded", :rate_limited},
          {429, nil, :rate_limited},
          {404, nil, :join_not_served},
          {501, "MethodNotImplemented", :join_not_served}
        ] do
      body = if error, do: %{"error" => error}, else: %{}

      assert {:error, %Failure{kind: :refused, detail: ^code, message: "Nothing was made: " <> _}} =
               signup(%{}, fakes(answer: {:error, {:http, status, body}})),
             "#{status} #{error}"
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

  # --- agent invites (createAgentInvite) ---

  @invite "delve-town-abcd2-efgh3"

  test "codes are told apart: an inbox code, a Town invite, or neither" do
    assert Join.code_kind("ABCD-EFGH-JKMN") == :inbox
    assert Join.code_kind("abcdefghjkmn") == :inbox
    assert Join.code_kind(@invite) == :invite
    assert Join.code_kind("  " <> @invite <> " ") == :invite
    assert Join.code_kind("bsky-app-abc23-567xy") == :invite
    # A short host's invite is 12 Crockford characters once normalized: its
    # shape says invite, and it goes as written.
    assert Join.code_kind("x-y-abcde-fghj2") == :invite
    assert Join.code_to_send("x-y-abcde-fghj2") == "x-y-abcde-fghj2"

    for not_one <- ["not-a-code", "delve-town-abcd1-efgh3", "abcde-fghij x", "", nil] do
      assert Join.code_kind(not_one) == :invalid, inspect(not_one)
    end

    # An invite goes as written (the PDS matches Town invites as issued); an
    # inbox code normalized. The hash is over the normalized code either way.
    assert Join.code_to_send(" " <> @invite) == @invite
    assert Join.code_to_send("abcd-efgh-jkmn") == "ABCDEFGHJKMN"

    assert Join.code_hash(@invite) ==
             Base.url_encode64(:crypto.hash(:sha256, "DELVETOWNABCD2EFGH3"), padding: false)
  end

  test "an agent invite alone: no principal in the body or the proof, the invite as written, its hash in the proof; the principal read back from the join status" do
    status = {:ok, %{"status" => "pendingApproval", "principal" => @principal}}

    assert {:ok, joined} =
             signup(%{principal: nil, code: @invite}, fakes(status: status))

    assert joined.principal == @principal
    assert joined.principal_handle == "boss.example"
    assert joined.status == "pendingApproval"
    msgs = drain()
    assert {:proved, proof} = Enum.find(msgs, &match?({:proved, _}, &1))
    refute Map.has_key?(proof, :principal)
    assert proof.codeHash == Join.code_hash(@invite)
    assert {:posted, _, body} = Enum.find(msgs, &match?({:posted, _, _}, &1))
    refute Map.has_key?(body, "principal")
    assert body["code"] == @invite
    # Nothing resolved: no principal was given.
    refute Enum.any?(msgs, &match?({:looked, _}, &1))
    assert Enum.any?(msgs, &match?({:join_status, %{"did" => @agent}}, &1))
  end

  test "a handle its PDS doesn't say is correct isn't shown: the DID alone names the principal" do
    status = {:ok, %{"status" => "pendingApproval", "principal" => @principal}}
    deps = fakes(status: status)
    plain = deps.get_json

    get_json = fn url ->
      if url =~ "describeRepo",
        do: {:ok, %{"did" => @principal, "handle" => "boss.example", "handleIsCorrect" => false}},
        else: plain.(url)
    end

    assert {:ok, joined} =
             signup(%{principal: nil, code: @invite}, %{deps | get_json: get_json})

    assert joined.principal == @principal
    refute Map.has_key?(joined, :principal_handle)
  end

  test "an active account whose note can't be written says not to --cancel", %{path: path} do
    answer =
      {:ok, %{"did" => @agent, "status" => "active", "expiresAt" => "2026-12-07T00:00:00Z"}}

    marker = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json.active")
    # A directory where the note would go: it can't be written.
    File.mkdir_p!(marker)
    on_exit(fn -> File.rm_rf(marker) end)
    args = ["--file", path, "setup", "scout", "--service", @service, "--code", @invite]

    assert {:error, {:plain_invite_made_unmarked, "scout", @agent, _, _} = reason} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(answer: answer), release_root: nil)

    assert AtMcp.AccountSetup.said(reason) =~ "don't run setup scout --cancel"
  end

  test "an agent invite with --principal sends both, and a mismatch is said plainly" do
    assert {:ok, _} = signup(%{code: @invite}, fakes())
    assert {:posted, _, body} = Enum.find(drain(), &match?({:posted, _, _}, &1))
    assert body["principal"] == @principal and body["code"] == @invite

    assert {:error, %Failure{detail: :principal_mismatch, message: m}} =
             signup(
               %{code: @invite},
               fakes(answer: {:error, {:http, 400, %{"error" => "PrincipalMismatch"}}})
             )

    assert m =~ "Leave --principal"
  end

  test "an account the PDS makes active at once (a plain Town invite) is answered as it is, never as a join" do
    answer =
      {:ok, %{"did" => @agent, "status" => "active", "expiresAt" => "2026-12-07T00:00:00Z"}}

    assert {:ok, %{status: "active", principal: nil, did: @agent}} =
             signup(%{principal: nil, code: @invite}, fakes(answer: answer))

    # Named a principal now, the same key's account is still nobody's join.
    assert {:ok, %{status: "active", principal: nil}} =
             signup(%{code: @invite}, fakes(answer: answer))
  end

  test "setup with a plain Town invite saves nothing as a join, keeps the only key, and --cancel never discards it",
       %{path: path} do
    answer =
      {:ok, %{"did" => @agent, "status" => "active", "expiresAt" => "2026-12-07T00:00:00Z"}}

    key_file = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    args = ["--file", path, "setup", "scout", "--service", @service, "--code", @invite]

    assert {:error, {:plain_invite_made, "scout", @agent, "scout.example", ^key_file} = reason} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(answer: answer), release_root: nil)

    said = AtMcp.AccountSetup.said(reason)
    assert said =~ "made @scout.example (#{@agent}) active at once, with no principal"
    assert said =~ "keep it"
    assert File.exists?(key_file)
    assert AtMcp.Join.Pending.get(@agent) == nil
    assert {:ok, []} = AtMcp.AccountConfig.load(path)

    # Retried with --principal: the PDS answers the same active account, and
    # it still isn't saved as approved by anyone.
    assert {:error, {:plain_invite_made, "scout", @agent, _, _}} =
             AtMcp.AccountSetup.execute(setup_args(path, ["--code", @invite]),
               pairing: fakes(answer: answer),
               release_root: nil
             )

    assert AtMcp.Join.Pending.get(@agent) == nil

    # --cancel keeps the key of an account that exists.
    assert {:error, {:plain_invite_made, "scout", @agent, _, _}} =
             AtMcp.AccountSetup.execute(
               ["--file", path, "setup", "scout", "--cancel", "--service", @service],
               pairing: fakes(),
               release_root: nil
             )

    assert File.exists?(key_file)
  end

  test "setup --code with an agent invite alone needs no --principal and says who was asked",
       %{path: path} do
    status = {:ok, %{"status" => "pendingApproval", "principal" => @principal}}

    args = ["--file", path, "setup", "scout", "--service", @service, "--code", @invite]

    assert {:ok, result} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(status: status), release_root: nil)

    assert result.principal == @principal

    assert result.message =~
             "Asked @boss.example (#{@principal}) to let @scout.example in, with their code"

    assert result.message =~ "check that is who gave you the code"
    assert_received {:posted, _url, %{"code" => @invite} = body}
    refute Map.has_key?(body, "principal")

    assert %{"principal" => @principal, "principal_handle" => "boss.example"} =
             AtMcp.Join.Pending.get(@agent)
  end

  test "--code-stdin reads the code from one line of standard input, trimmed; never with --code too",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--service", @service, "--code-stdin"]
    status = {:ok, %{"status" => "pendingApproval", "principal" => @principal}}

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(args,
               pairing: fakes(status: status),
               code: fn -> "  #{@invite}\n" end,
               release_root: nil
             )

    assert_received {:posted, _url, %{"code" => @invite}}

    assert {:error, :code_given_twice} =
             AtMcp.AccountSetup.execute(args ++ ["--code", @invite],
               pairing: fakes(),
               code: fn -> @invite end,
               release_root: nil
             )

    assert {:error, :code_stdin_empty} =
             AtMcp.AccountSetup.execute(
               ["--file", path, "setup", "other", "--service", @service, "--code-stdin"],
               pairing: fakes(),
               code: fn -> "\n" end,
               release_root: nil
             )
  end

  test "a 12-character code alone is sent too (a PDS without Town invites mints them so); the PDS's refusal says --principal",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--service", @service, "--code", "ABCD-EFGH-JKMN"]
    refused = {:error, {:http, 400, %{"error" => "InviteRequired"}}}

    assert {:error, %Failure{detail: :invite_required, message: m}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(answer: refused), release_root: nil)

    assert m =~ "--principal HANDLE"
    assert {:posted, _, body} = Enum.find(drain(), &match?({:posted, _, _}, &1))
    refute Map.has_key?(body, "principal")
    assert body["code"] == "ABCDEFGHJKMN"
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
    AtMcp.Join.Pending.delete(@agent)
    File.rm(AtMcp.Spaces.key_path(@agent))
    drain()

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes(), release_root: nil)

    assert_received {:posted, _url, body}
    refute Map.has_key?(body, "note")

    # Over 300 characters: refused, no key made and nothing posted.
    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
    AtMcp.Join.Pending.delete(@agent)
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

  test "setup signs up, saves the account with its key and no password, and records it waiting",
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
    assert result.message =~ "Asked boss.example to let @scout.example in"
    assert result.message =~ "lapses at 2026-12-11T02:00:00Z"
    # The key code of the key it signed up with, in the words and field
    # repair uses: the principal types it on their approval card.
    code = AtMcp.Pairing.join_code(@agent, @did_key)
    refute code == AtMcp.Pairing.fingerprint(@did_key)
    assert code =~ ~r/^[A-Z2-7]{4}-[A-Z2-7]{4}$/
    assert result.fingerprint == code

    assert result.message =~
             "Key code: #{code}. Tell @boss.example this code by another channel than the request: they type it on their approval card, and Approve works only when it matches."

    assert result.next =~ "setup scout --resume"
    # Its grant is issued now: until it is approved, calls say it waits.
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

    assert AtMcp.Join.Pending.get(@agent) == %{
             "id" => "scout",
             "principal" => @principal,
             "principal_handle" => "boss.example",
             "expires_at" => "2026-12-11T02:00:00Z",
             "fingerprint" => code
           }

    # Asked again: it says it is waiting, and asks nothing twice.
    drain()

    assert {:error, {:join_waiting, "scout"} = reason} =
             AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes())

    assert AtMcp.AccountSetup.said(reason) =~ "setup scout --resume"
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
    assert AtMcp.Join.Pending.get(@agent)["fingerprint"] == code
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
      AtMcp.Join.Pending.delete(@agent)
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
      ~s({"ok":false,"accounts":[{"id":"scout","status":"unavailable","reason":"pending_approval","retried":false,"message":"This agent is waiting for @boss.example to approve it in the app."}],"unchanged":[],"dids":{"scout":"#{@agent}"}}\n)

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
    # The signup's own status, not the reload row's "unavailable" (staging
    # rd-20261204-0734-l7, check 1a).
    assert result.status == "pendingApproval"
    # Reloading changes nothing for an agent waiting: it isn't left to do.
    refute Map.has_key?(result, :left)
    assert result.next =~ "Waiting for boss.example"
    assert result.next =~ "setup scout --resume"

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

  # --- --resume and --cancel ---

  defp signed_up(path) do
    {:ok, _} =
      AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes(), release_root: nil)

    drain()
    :ok
  end

  test "--resume says it is still waiting, finishes once active, and says a lapse plainly", %{
    path: path
  } do
    signed_up(path)
    resume = ["--file", path, "setup", "scout", "--resume"]

    assert {:ok, %{status: "pendingApproval", message: "Still waiting: " <> m} = waiting} =
             AtMcp.AccountSetup.execute(resume,
               pairing:
                 fakes(
                   status:
                     {:ok,
                      %{"status" => "pendingApproval", "expiresAt" => "2026-12-11T02:00:00Z"}}
                 )
             )

    assert m =~ "@boss.example"
    assert m =~ "2026-12-11T02:00:00Z"
    assert waiting.fingerprint == AtMcp.Pairing.join_code(@agent, @did_key)
    assert m =~ "Key code: #{waiting.fingerprint}. Tell @boss.example this code"

    # A record with no key code (from before they were kept) says none.
    kept = AtMcp.Join.Pending.get(@agent)
    :ok = AtMcp.Join.Pending.put(@agent, Map.delete(kept, "fingerprint"))

    assert {:ok, %{status: "pendingApproval", message: uncoded} = old} =
             AtMcp.AccountSetup.execute(resume, pairing: fakes())

    refute Map.has_key?(old, :fingerprint)
    refute uncoded =~ "Key code"
    :ok = AtMcp.Join.Pending.put(@agent, kept)
    assert_received {:join_status, %{"did" => @agent}}
    assert AtMcp.Join.Pending.get(@agent)

    assert {:error, {:join_lapsed, "scout", _} = reason} =
             AtMcp.AccountSetup.execute(resume,
               pairing: fakes(status: {:ok, %{"status" => "lapsed"}})
             )

    assert AtMcp.AccountSetup.said(reason) =~ "lapsed"
    assert AtMcp.AccountSetup.said(reason) =~ "setup scout --cancel"
    assert AtMcp.Join.Pending.get(@agent)

    # Approved: the key must sign in before the waiting record goes.
    test = self()

    assert {:error, :key_refused} =
             AtMcp.AccountSetup.execute(resume,
               pairing: fakes(status: {:ok, %{"status" => "active"}}),
               key_login: fn _, _ ->
                 {:error, Failure.new(:auth_refused, detail: "key_refused", message: "no")}
               end
             )

    assert AtMcp.Join.Pending.get(@agent)

    assert {:ok, %{status: "active", message: message} = result} =
             AtMcp.AccountSetup.execute(resume,
               pairing: fakes(status: {:ok, %{"status" => "active"}}),
               key_login: fn did, key_file ->
                 send(test, {:key_login, did, key_file})
                 {:ok, %{did: did}}
               end,
               release_root: nil
             )

    assert message =~ "Approved"
    assert_received {:key_login, @agent, key_file}
    assert key_file == AtMcp.Spaces.key_path(@agent)
    assert AtMcp.Join.Pending.get(@agent) == nil
    refute result.applied

    # Done: nothing to resume or cancel any more.
    for flag <- ["--resume", "--cancel"] do
      assert {:error, {:not_joining, "scout"}} =
               AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", flag],
                 pairing: fakes()
               )
    end
  end

  test "--cancel forgets a waiting signup: its entry, key, grants and waiting record", %{
    path: path
  } do
    signed_up(path)
    key_file = AtMcp.Spaces.key_path(@agent)
    assert File.exists?(key_file)
    assert {:ok, [_]} = AtMcp.Grants.list(path: AtMcp.Grants.path_for(path))

    assert {:ok, %{status: "cancelled", message: m}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    assert m =~ "lapses"
    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    refute File.exists?(key_file)
    assert AtMcp.Join.Pending.get(@agent) == nil
    assert {:ok, []} = AtMcp.Grants.list(path: AtMcp.Grants.path_for(path))

    # A name never set up here is no join either.
    assert {:error, :not_found} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "nobody", "--cancel"],
               pairing: fakes()
             )
  end

  # --- the gate before an account starts ---

  test "held: an account not waiting starts with no request; a waiting one says its line" do
    test = self()

    get_json = fn reply ->
      fn url ->
        send(test, {:get, url})
        reply
      end
    end

    assert :ok = Join.held(@agent, @service, get_json.({:error, :unused}))
    refute_received {:get, _}

    :ok =
      AtMcp.Join.Pending.put(@agent, %{
        "id" => "scout",
        "principal" => @principal,
        "principal_handle" => "boss.example",
        "expires_at" => "2026-12-11T02:00:00Z"
      })

    assert {:error, %Failure{kind: :refused, detail: "pending_approval", message: line} = f} =
             Join.held(@agent, @service, get_json.({:ok, %{"status" => "pendingApproval"}}))

    assert_received {:get, url}

    assert url ==
             @service <>
               "/xrpc/town.delve.agent.getJoinStatus?did=" <> URI.encode_www_form(@agent)

    assert line =~ "waiting for @boss.example to approve it"
    assert line =~ "lapses at 2026-12-11T02:00:00Z"
    assert line =~ "setup scout --resume"
    # A waiting record with no key code says none.
    refute line =~ "Key code"

    # The same line is what reload and every call to it say, and it isn't
    # tried again by itself.
    said = AtMcp.Accounts.Unavailable.reason({:error, {:authentication_failed, f}})
    assert said.message == line
    assert said.reason == "pending_approval"
    assert said.retried == false

    assert :ok = Join.held(@agent, @service, get_json.({:ok, %{"status" => "active"}}))

    # Active drops the record (another test): put back for the rest.
    :ok =
      AtMcp.Join.Pending.put(@agent, %{
        "id" => "scout",
        "principal" => @principal,
        "principal_handle" => "boss.example",
        "fingerprint" => "ABCD-EFGH"
      })

    # One that signed up with this release says its key code on every call,
    # so the agent can tell its person what to type on their approval card.
    assert {:error, %Failure{detail: "pending_approval", message: coded}} =
             Join.held(@agent, @service, get_json.({:ok, %{"status" => "pendingApproval"}}))

    assert coded =~
             "approve it in the app. Key code: ABCD-EFGH. Tell @boss.example this code by another channel than the request: they type it on their approval card, and Approve works only when it matches. Nothing is signed in"

    assert {:error, %Failure{kind: :refused, detail: "join_lapsed", message: lapsed}} =
             Join.held(@agent, @service, get_json.({:ok, %{"status" => "lapsed"}}))

    assert lapsed =~ "lapsed"

    assert {:error, %Failure{kind: :indeterminate}} =
             Join.held(@agent, @service, get_json.({:error, :econnrefused}))

    assert {:error, %Failure{kind: :refused, detail: "join_account_gone", message: gone}} =
             Join.held(
               @agent,
               @service,
               get_json.({:error, {:http, 400, %{"error" => "AccountNotFound"}}})
             )

    assert gone =~ "lapses after 7 days"
  end

  # --- review fixes ---

  test "held: active drops the waiting record; a 429 or 408 from getJoinStatus is tried again" do
    entry = %{"id" => "scout", "principal" => @principal, "principal_handle" => "boss.example"}
    :ok = AtMcp.Join.Pending.put(@agent, entry)

    for status <- [429, 408] do
      assert {:error, %Failure{kind: :indeterminate}} =
               Join.held(@agent, @service, fn _ ->
                 {:error, {:http, status, %{"error" => "RateLimitExceeded"}}}
               end),
             "#{status}"

      assert {:error, %Failure{kind: :indeterminate}} =
               Join.held(@agent, @service, fn _ -> {:error, {:http, status}} end),
             "#{status}"

      assert AtMcp.Join.Pending.get(@agent) == entry
    end

    assert :ok = Join.held(@agent, @service, fn _ -> {:ok, %{"status" => "active"}} end)
    assert AtMcp.Join.Pending.get(@agent) == nil
  end

  test "--cancel never takes an approved agent's key; it still cancels one waiting or gone", %{
    path: path
  } do
    signed_up(path)
    key_file = AtMcp.Spaces.key_path(@agent)
    cancel = ["--file", path, "setup", "scout", "--cancel"]
    status = fn answer -> fn _service, _did, _deps -> answer end end

    assert {:error, {:join_already_active, "scout"} = reason} =
             AtMcp.AccountSetup.execute(cancel,
               pairing: fakes(),
               join_status: status.({:ok, %{status: "active", principal: @principal}})
             )

    assert is_binary(AtMcp.AccountSetup.said(reason))
    assert {:ok, [%{"id" => "scout"}]} = AtMcp.AccountConfig.load(path)
    assert File.exists?(key_file)
    assert {:ok, [_]} = AtMcp.Grants.list(path: AtMcp.Grants.path_for(path))
    # It joined: nothing waits any more.
    assert AtMcp.Join.Pending.get(@agent) == nil

    # Waiting: cancelled.
    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")
    File.rm(key_file)
    signed_up(path)

    assert {:ok, %{status: "cancelled"}} =
             AtMcp.AccountSetup.execute(cancel,
               pairing: fakes(),
               join_status: status.({:ok, %{status: "pendingApproval"}})
             )

    refute File.exists?(key_file)
    assert {:ok, []} = AtMcp.AccountConfig.load(path)

    # Gone at the PDS (lapsed and deleted): cancelled too.
    signed_up(path)

    assert {:ok, %{status: "cancelled"}} =
             AtMcp.AccountSetup.execute(cancel,
               pairing: fakes(),
               join_status: status.({:error, Failure.new(:refused, detail: :join_account_gone)})
             )

    assert AtMcp.Join.Pending.get(@agent) == nil
    assert {:ok, []} = AtMcp.AccountConfig.load(path)

    # Unknown now: nothing is taken.
    signed_up(path)

    assert {:error, %Failure{kind: :indeterminate}} =
             AtMcp.AccountSetup.execute(cancel,
               pairing: fakes(),
               join_status: status.({:error, Failure.new(:indeterminate, message: "down")})
             )

    assert File.exists?(key_file)
    assert AtMcp.Join.Pending.get(@agent)
  end

  test "--cancel of an account the PDS deleted reads its AccountNotFound and forgets it", %{
    path: path
  } do
    signed_up(path)

    # As the PDS answers getJoinStatus for an account it no longer hosts:
    # the refusal names itself in its body, through the real status read.
    assert {:ok, %{status: "cancelled"}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes(status: {:error, {:http, 400, %{"error" => "AccountNotFound"}}})
             )

    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    assert AtMcp.Join.Pending.get(@agent) == nil
  end

  test "--cancel of a signup whose outcome wasn't known discards its kept key", %{path: path} do
    assert {:error, %Failure{kind: :indeterminate}} =
             AtMcp.AccountSetup.execute(setup_args(path, []),
               pairing: fakes(answer: {:error, :timeout})
             )

    pending_key = Path.join(AtMcp.Spaces.keys_dir(), "join-scout.json")
    assert File.exists?(pending_key)

    assert {:ok, %{status: "discarded", message: m}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    assert is_binary(m)
    refute File.exists?(pending_key)

    # The next setup makes a new key.
    drain()

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(setup_args(path, []), pairing: fakes(), release_root: nil)

    assert {:generated, ^pending_key} = Enum.find(drain(), &match?({:generated, _}, &1))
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
end
