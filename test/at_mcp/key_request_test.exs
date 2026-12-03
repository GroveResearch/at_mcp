defmodule AtMcp.KeyRequestTest do
  @moduledoc """
  A first login key asked of the principal (`at_mcp-accounts repair NAME
  --request`, then `--resume`): the town PDS's `requestFirstKey` filed from
  the account's own session with the new key's proof, and `getKeyRequest`
  read once with no session. The helper, the PDS's reads and the filing are
  functions here.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.KeyRequest

  @me "did:plc:residentxxxxxxxxxxxxxxxx"
  @grove "did:plc:grovexxxxxxxxxxxxxxxxxxx"
  @pds "did:web:pds.delve.town"
  @did_key "did:key:zDnaeResidentKey"

  setup do
    saved = for k <- [:network, :keys_dir], do: {k, Application.fetch_env(:at_mcp, k)}
    dir = Path.join(System.tmp_dir!(), "key-request-#{System.unique_integer([:positive])}")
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

    accounts = Path.join(dir, "accounts.json")

    {:ok, _} =
      AtMcp.AccountConfig.add(accounts, %{
        "id" => "luna",
        "did" => @me,
        "handle" => "luna.delve.town",
        "password" => "app-password",
        "service" => "https://pds.delve.town"
      })

    %{
      accounts: accounts,
      session: %ProtoRune.Atproto.Session{
        did: @me,
        handle: "luna.delve.town",
        access_jwt: "app-password-jwt",
        refresh_jwt: "unused",
        service_url: "https://pds.delve.town/xrpc"
      }
    }
  end

  # The helper, the PDS's reads and the filing, each telling the test what
  # it was asked.
  defp deps(answer, statuses \\ %{}) do
    owner = self()

    %{
      helper: fn
        "key.generate", %{keyFile: f} = p ->
          send(owner, {:helper, "key.generate", p})
          File.mkdir_p!(Path.dirname(f))
          File.write!(f, "{}")
          {:ok, %{"didKey" => @did_key}}

        "key.public", p ->
          send(owner, {:helper, "key.public", p})
          {:ok, %{"didKey" => @did_key}}

        "key.prove", p ->
          send(owner, {:helper, "key.prove", p})
          {:ok, %{"proof" => "proof-jwt"}}
      end,
      get_json: fn url ->
        send(owner, {:get, url})

        cond do
          url =~ "describeServer" -> {:ok, %{"did" => @pds}}
          url =~ "resolveHandle" -> {:ok, %{"did" => @grove}}
          url =~ "getKeyRequest" -> Map.get(statuses, :answer, {:ok, %{"status" => "pending"}})
        end
      end,
      post: fn session, method, body ->
        send(owner, {:post, session, method, body})
        answer
      end
    }
  end

  defp pending,
    do:
      {:ok,
       %{
         "id" => "req-1",
         "status" => "pending",
         "principal" => @grove,
         "createdAt" => "2026-12-02T22:00:00.000Z",
         "expiresAt" => "2026-12-03T22:00:00.000Z"
       }}

  test "files the request with the new key's proof, from the account's own session", ctx do
    key_file = Path.join(AtMcp.Spaces.keys_dir(), "request-luna.json")

    assert {:ok, filed} = KeyRequest.file(ctx.session, key_file, "grove.example", deps(pending()))

    assert filed.login_key == @did_key
    assert filed.fingerprint == AtMcp.Pairing.fingerprint(@did_key)
    assert filed.status == "pending"
    assert filed.principal == @grove
    assert filed.expires_at == "2026-12-03T22:00:00.000Z"

    # The proof: iss the key itself, sub the account, for this PDS and method.
    assert_received {:helper, "key.generate", %{keyFile: ^key_file}}

    assert_received {:helper, "key.prove",
                     %{
                       keyFile: ^key_file,
                       iss: @did_key,
                       sub: @me,
                       aud: @pds,
                       lxm: "town.delve.agent.requestFirstKey"
                     }}

    # Filed through the account's own session, the principal resolved to a DID.
    session = ctx.session

    assert_received {:post, ^session, "town.delve.agent.requestFirstKey",
                     %{
                       "loginKey" => @did_key,
                       "loginKeyProof" => "proof-jwt",
                       "principal" => @grove
                     }}

    # Filed again: the same key, not a new one.
    assert {:ok, _} = KeyRequest.file(ctx.session, key_file, nil, deps(pending()))
    assert_received {:helper, "key.public", %{keyFile: ^key_file}}
    refute_received {:helper, "key.generate", _}
    assert_received {:post, _, _, body}
    refute Map.has_key?(body, "principal")
  end

  test "each refusal of the PDS is said with what would change it", ctx do
    key_file = Path.join(AtMcp.Spaces.keys_dir(), "request-luna.json")

    cases = [
      {400, :key_present, :key_present, "never had one"},
      {400, "RequestPending", :request_pending,
       "a request is already waiting for your principal; ask them to approve or decline it"},
      {400, "NoPrincipal", :no_principal, "names no principal"},
      {400, "PrincipalRequired", :principal_required, "--principal"},
      {403, "NotAllowlisted", :not_allowlisted, "isn't listed"},
      {400, "InvalidKeyProof", :invalid_key_proof, "didn't accept the key's proof"},
      {400, "KeyInUse", :key_refused, "didn't take this key"},
      {429, :rate_limited, :request_rate_limited, "limiting this account's filings"},
      {501, :method_not_implemented, :key_requests_not_served, "doesn't take first-key requests"}
    ]

    for {status, reason, code, said} <- cases do
      answer =
        {:error,
         %ProtoRune.XRPC.Error{http_status: status, reason: reason, message: "the PDS's words"}}

      assert {:error, %Failure{detail: ^code, message: message}} =
               KeyRequest.file(ctx.session, key_file, nil, deps(answer)),
             inspect(reason)

      assert message =~ said, inspect(reason)
    end

    # An outcome that isn't known stays unknown.
    lost =
      {:error, %ProtoRune.XRPC.Error{http_status: 502, reason: :bad_gateway, message: "upstream"}}

    assert {:error, %Failure{kind: :indeterminate, message: unknown}} =
             KeyRequest.file(ctx.session, key_file, nil, deps(lost))

    assert unknown =~
             "It isn't known whether the request was filed: run at_mcp-accounts repair NAME --resume"
  end

  test "reads where a request stands with no session; a PDS without the route is said as that" do
    d = deps(pending(), %{answer: {:ok, %{"status" => "approved", "principal" => @grove}}})

    assert {:ok, %{status: "approved", principal: @grove}} =
             KeyRequest.status("https://pds.delve.town/xrpc", @me, @did_key, d)

    assert_received {:get, url}
    assert url =~ "https://pds.delve.town/xrpc/town.delve.agent.getKeyRequest?"
    assert url =~ URI.encode_query(did: @me, loginKey: @did_key)

    # The PDS failing to answer isn't a no.
    down = deps(pending(), %{answer: {:error, {:http, 503}}})

    assert {:error, %Failure{kind: :indeterminate}} =
             KeyRequest.status("https://pds.delve.town", @me, @did_key, down)

    gone = deps(pending(), %{answer: {:error, {:http, 501}}})

    assert {:error, %Failure{detail: :key_requests_not_served}} =
             KeyRequest.status("https://pds.delve.town", @me, @did_key, gone)
  end

  describe "at_mcp-accounts repair --request / --resume" do
    defp cli(ctx, args, d, extra \\ []) do
      owner = self()

      AtMcp.AccountSetup.execute(
        ["--file", ctx.accounts, "repair", "luna" | args],
        [
          node_check: fn -> :ok end,
          login: fn handle, password, _ ->
            send(owner, {:login, handle, password})
            {:ok, ctx.session}
          end,
          pairing: d,
          key_login: fn did, key_file ->
            send(owner, {:key_login, did, key_file})
            {:ok, %{did: did}}
          end
        ] ++ extra
      )
    end

    test "--request files with the stored app password, prints the fingerprint to pass on, and exits",
         ctx do
      assert {:ok, result} = cli(ctx, ["--request", "--principal", @grove], deps(pending()))

      assert_received {:login, "luna.delve.town", "app-password"}
      fingerprint = AtMcp.Pairing.fingerprint(@did_key)
      assert result.fingerprint == fingerprint
      assert result.status == "pending"
      assert result.message =~ "Requested; your principal approves it in the app."

      assert result.message =~
               "Send this key code to your principal: they type it to approve: #{fingerprint}"

      assert result.next =~ "Send the key code #{fingerprint} to your principal"
      refute result.message =~ "fingerprint"

      assert result.next =~ "repair luna --resume"

      # What the command prints: JSON on stdout, the fingerprint a field of it.
      printed = Jason.decode!(Jason.encode!(result))
      assert printed["fingerprint"] == fingerprint
      assert printed["status"] == "pending"
      assert printed["account"]["id"] == "luna"

      # Nothing saved yet: the key waits under the name.
      assert File.exists?(Path.join(AtMcp.Spaces.keys_dir(), "request-luna.json"))
      {:ok, [entry]} = AtMcp.AccountConfig.load(ctx.accounts)
      refute Map.has_key?(entry, "key_file")
    end

    test "--resume: pending says so; approved signs in, places the key and saves it; the own-key line",
         ctx do
      {:ok, _} = cli(ctx, ["--request"], deps(pending()))
      pending_key = Path.join(AtMcp.Spaces.keys_dir(), "request-luna.json")

      assert {:ok, %{status: "pending", fingerprint: _, message: waiting}} =
               cli(ctx, ["--resume"], deps(pending(), %{answer: {:ok, %{"status" => "pending"}}}))

      assert waiting =~ "Still waiting"
      assert waiting =~ "(key code "
      refute_received {:key_login, _, _}

      approved = deps(pending(), %{answer: {:ok, %{"status" => "approved"}}})
      assert {:ok, done} = cli(ctx, ["--resume"], approved)

      final = AtMcp.Spaces.key_path(@me)
      assert_received {:key_login, @me, ^pending_key}
      assert done.key_file == final
      assert File.exists?(final)
      refute File.exists?(pending_key)
      assert done.message =~ "This key was approved by your principal."

      assert done.message =~
               "run at_mcp-accounts own-key luna to replace it with a key under your own root"

      {:ok, [entry]} = AtMcp.AccountConfig.load(ctx.accounts)
      assert entry["key_file"] == final
      assert entry["password"] == "app-password"
    end

    # The PDS's B2 release: a principal never replaces an agent's key,
    # but a resident on the approval list still gets its first key this way.
    # Pinned end to end: --request files, --resume places the approved key,
    # and only then is a principal pairing refused, before anything is sent.
    test "--request and --resume still give a first key; a keyed account's repair is refused up front",
         ctx do
      assert {:ok, %{status: "pending"}} = cli(ctx, ["--request"], deps(pending()))
      assert_received {:post, _, "town.delve.agent.requestFirstKey", _}

      approved = deps(pending(), %{answer: {:ok, %{"status" => "approved"}}})
      assert {:ok, %{key_file: final}} = cli(ctx, ["--resume"], approved)
      assert final == AtMcp.Spaces.key_path(@me)

      # What the first key's filing and approval sent, set aside.
      flush = fn flush ->
        receive do
          _ -> flush.(flush)
        after
          0 -> :ok
        end
      end

      flush.(flush)

      assert {:error, {:principal_rekey_retired, "luna"} = reason} =
               cli(ctx, [], deps(pending()))

      refute_received {:helper, _, _}
      refute_received {:post, _, _, _}
      assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*")) == []

      said = AtMcp.AccountSetup.said(reason)
      assert said =~ "Nothing was sent: luna already has a login key"
      assert said =~ "at_mcp-accounts own-key luna"
      assert said =~ "start_agent"

      {:ok, [entry]} = AtMcp.AccountConfig.load(ctx.accounts)
      assert entry["key_file"] == final
    end

    test "--resume: declined or lapsed discards the key; unknown says to file; none filed says so",
         ctx do
      assert {:error, :no_key_request} = cli(ctx, ["--resume"], deps(pending()))

      for {status, reason} <- [
            {"declined", :key_request_declined},
            {"expired", :key_request_expired}
          ] do
        {:ok, _} = cli(ctx, ["--request"], deps(pending()))

        assert {:error, ^reason} =
                 cli(ctx, ["--resume"], deps(pending(), %{answer: {:ok, %{"status" => status}}}))

        refute File.exists?(Path.join(AtMcp.Spaces.keys_dir(), "request-luna.json"))
        assert AtMcp.AccountSetup.said(reason) =~ "repair NAME --request"
      end

      {:ok, _} = cli(ctx, ["--request"], deps(pending()))

      assert {:error, :key_request_unknown} =
               cli(ctx, ["--resume"], deps(pending(), %{answer: {:ok, %{"status" => "none"}}}))
    end

    test "--resume never places the key over another, and stops if the account got a key meanwhile",
         ctx do
      {:ok, _} = cli(ctx, ["--request"], deps(pending()))
      pending_key = Path.join(AtMcp.Spaces.keys_dir(), "request-luna.json")
      approved = deps(pending(), %{answer: {:ok, %{"status" => "approved"}}})

      # Another key already at the account's key path: refused and left alone.
      final = AtMcp.Spaces.key_path(@me)
      File.write!(final, "another key")
      assert {:error, {:key_target_exists, _, _}} = cli(ctx, ["--resume"], approved)
      assert File.read!(final) == "another key"
      assert File.exists?(pending_key)
      {:ok, [entry]} = AtMcp.AccountConfig.load(ctx.accounts)
      refute Map.has_key?(entry, "key_file")
      File.rm!(final)

      # A key saved for the account meanwhile: nothing to resume.
      {:ok, _} =
        AtMcp.AccountConfig.update(
          ctx.accounts,
          "luna",
          Map.put(entry, "key_file", "/k/other.json")
        )

      assert {:error, :already_keyed} = cli(ctx, ["--resume"], approved)
      refute File.exists?(final)
      assert File.exists?(pending_key)
    end

    test "--request refuses an account with a key, or another account's sign-in", ctx do
      {:ok, [entry]} = AtMcp.AccountConfig.load(ctx.accounts)

      {:ok, _} =
        AtMcp.AccountConfig.update(
          ctx.accounts,
          "luna",
          Map.put(entry, "key_file", "/k/key.json")
        )

      assert {:error, :has_login_key} = cli(ctx, ["--request"], deps(pending()))

      {:ok, _} = AtMcp.AccountConfig.update(ctx.accounts, "luna", entry)
      other = %{ctx.session | did: "did:plc:someoneelsexxxxxxxxxxxx"}

      assert {:error, :account_identity_changed} =
               AtMcp.AccountSetup.execute(["--file", ctx.accounts, "repair", "luna", "--request"],
                 node_check: fn -> :ok end,
                 login: fn _, _, _ -> {:ok, other} end,
                 pairing: deps(pending())
               )

      refute_received {:post, _, _, _}
    end
  end
end
