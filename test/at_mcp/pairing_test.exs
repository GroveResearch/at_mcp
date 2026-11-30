defmodule AtMcp.PairingTest do
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure

  @service "https://pds.example"
  @pds_did "did:web:pds.example"
  @principal "did:plc:principal"
  @agent "did:plc:agent"
  @plc "https://plc.example"

  setup do
    dir = Path.join(System.tmp_dir!(), "at_mcp-pairing-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    previous = Application.get_env(:at_mcp, :keys_dir)
    previous_plc = Application.get_env(:at_mcp, :plc_url)
    Application.put_env(:at_mcp, :keys_dir, Path.join(dir, "keys"))
    Application.put_env(:at_mcp, :plc_url, @plc)

    on_exit(fn ->
      restore(:keys_dir, previous)
      restore(:plc_url, previous_plc)
      File.rm_rf!(dir)
    end)

    %{path: Path.join(dir, "accounts.json")}
  end

  defp restore(key, nil), do: Application.delete_env(:at_mcp, key)
  defp restore(key, value), do: Application.put_env(:at_mcp, key, value)

  # A clock that moves only when the flow sleeps, a helper whose key is
  # unknown until `known_after` sign-in attempts, and a directory with the
  # ident.link pair.
  defp fakes(opts \\ []) do
    test = self()
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    {:ok, tries} = Agent.start_link(fn -> 0 end)
    known_after = Keyword.get(opts, :known_after, 2)
    endorsed = Keyword.get(opts, :endorsed, true)
    login_error = Keyword.get(opts, :login_error, "key_refused")
    limited = Keyword.get(opts, :limited, 0)

    helper = fn
      "key.generate", %{keyFile: file} ->
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, ~s({"kty":"EC"}))
        File.chmod!(file, 0o600)
        {:ok, %{"didKey" => "did:key:zDnaeNew", "jkt" => "jkt"}}

      "key.public", %{keyFile: file} ->
        send(test, {:public, file})
        {:ok, %{"didKey" => "did:key:zDnaeNew", "jkt" => "jkt"}}

      "key.prove", params ->
        n = System.unique_integer([:positive])
        send(test, {:proved, params})
        {:ok, %{"proof" => "proof-#{n}"}}

      "oauth.login", params ->
        send(test, {:login, params})
        n = Agent.get_and_update(tries, &{&1 + 1, &1 + 1})

        cond do
          n <= limited -> {:error, Failure.new(:refused, detail: "rate_limited", message: "429")}
          n > known_after -> {:ok, %{"did" => @agent}}
          true -> {:error, Failure.new(:refused, detail: login_error, message: "refused")}
        end

      "oauth.logout", _ ->
        {:ok, %{}}
    end

    get_json = fn
      @service <> "/xrpc/com.atproto.server.describeServer" ->
        {:ok, %{"did" => @pds_did, "availableUserDomains" => [".example"]}}

      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=boss.example" ->
        {:ok, %{"did" => @principal}}

      @plc <> "/" <> @agent ->
        {:ok,
         %{"alsoKnownAs" => ["at://scout.example", "https://ident.link/agent-of/" <> @principal]}}

      @plc <> "/" <> @principal ->
        {:ok, %{"service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => @service}]}}

      @service <> "/xrpc/com.atproto.repo.getRecord?" <> _ ->
        if endorsed,
          do: {:ok, %{"value" => %{"agent" => @agent}}},
          else: {:error, {:http, 400}}

      _ ->
        {:error, :not_found}
    end

    %{
      helper: helper,
      get_json: get_json,
      say: &send(test, {:said, &1}),
      sleep: fn ms -> Agent.update(clock, &(&1 + ms)) end,
      now_ms: fn -> Agent.get(clock, & &1) end
    }
  end

  test "setup prints a link bound to the principal and the handle, signs in by key alone, and saves the agent",
       %{path: path} do
    assert {:ok, result} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 "boss.example",
                 "--service",
                 @service
               ],
               pairing: fakes()
             )

    assert_received {:proved, proof}

    assert %{
             iss: @principal,
             sub: "scout.example",
             aud: @pds_did,
             lxm: "town.delve.agent.createAgent"
           } =
             Map.take(proof, [:iss, :sub, :aud, :lxm])

    assert_received {:said, "Open this link" <> _}
    assert_received {:said, "https://" <> _ = link}
    %URI{path: "/agents/new", fragment: fragment} = URI.parse(link)

    assert %{
             "v" => "1",
             "key" => "did:key:zDnaeNew",
             "handle" => "scout.example",
             "principal" => @principal,
             "proof" => "proof-" <> _
           } = URI.decode_query(fragment)

    # The sign-in names no account: the PDS finds it by the key.
    assert_received {:login, %{account: @service}}

    assert result.account["did"] == @agent
    assert result.account["handle"] == "scout.example"
    assert result.principal_confirmed
    key_file = AtMcp.Spaces.key_path(@agent)
    assert result.key_file == key_file
    assert File.stat!(key_file).mode |> Bitwise.band(0o777) == 0o600
    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["key_file"] == key_file
    refute Map.has_key?(saved, "password")
    # No pending key is left behind.
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*")) == []
  end

  test "a link is replaced every 4 minutes while setup waits" do
    deps = fakes(known_after: 25)

    assert {:ok, _} =
             AtMcp.Pairing.setup(
               %{
                 principal: @principal,
                 name: "scout",
                 handle: nil,
                 service: @service,
                 key_file: Path.join(AtMcp.Spaces.keys_dir(), "k.json"),
                 scope: "atproto",
                 web_origin: "https://web.example",
                 wait_ms: 30 * 60_000
               },
               deps
             )

    # 25 refusals at 20 s each is 500 s: links at 0, 240 and 480 s.
    msgs = drain()
    proofs = for {:proved, p} <- msgs, do: p
    assert length(proofs) == 3
    # Within the PDS's limit of 30 signed authorizes per 5 minutes per address.
    logins = for {:login, _} <- msgs, do: 1
    assert length(logins) == 26
  end

  test "a setup that runs out of time keeps its key; the same command resumes with it and first looks for the account",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    assert [pending_key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    drain()

    # The principal created the agent after at_mcp stopped waiting (or the
    # answer was lost): the resumed run signs in with the kept key at once,
    # before printing any link.
    assert {:ok, %{account: %{"did" => @agent}}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(known_after: 0))

    msgs = drain()
    assert {:public, ^pending_key} = Enum.find(msgs, &match?({:public, _}, &1))
    refute Enum.any?(msgs, &match?({:proved, _}, &1))
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*")) == []
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*")) == []
  end

  test "a setup whose account can't be saved keeps the pending pairing; the same command saves it",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    # The agent's DID already saved under another name: the save fails.
    {:ok, _} =
      AtMcp.AccountConfig.add(path, %{
        "id" => "other",
        "did" => @agent,
        "handle" => "other.example",
        "password" => "fixture-password",
        "service" => @service
      })

    assert {:error, {:not_saved, :duplicate_did}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(known_after: 0))

    assert [pending_key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*"))
    refute File.exists?(AtMcp.Spaces.key_path(@agent))
    drain()

    {:ok, _} = AtMcp.AccountConfig.remove(path, "other")

    assert {:ok, %{account: %{"did" => @agent}, key_file: key_file}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(known_after: 0))

    assert {:public, ^pending_key} = Enum.find(drain(), &match?({:public, _}, &1))
    assert File.exists?(key_file)
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*")) == []
  end

  # --cancel from another terminal while this one waits: it stops at its
  # next look, saying until when the last link works.
  test "a setup that sees its pairing cancelled stops and says until when a link works", %{
    path: path
  } do
    base = fakes(known_after: 1_000)
    tries = :counters.new(1, [])

    helper = fn
      "oauth.login", params ->
        :counters.add(tries, 1, 1)

        if :counters.get(tries, 1) == 2,
          do: {:ok, _} = AtMcp.Pairing.Pending.cancel("scout")

        base.helper.("oauth.login", params)

      method, params ->
        base.helper.(method, params)
    end

    assert {:error, {:pairing_cancelled, until} = reason} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 @principal,
                 "--service",
                 @service
               ],
               pairing: %{base | helper: helper}
             )

    assert is_integer(until)
    # Its key stays for that link.
    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    assert :counters.get(tries, 1) == 2
    _ = reason
  end

  # Cancelled from another terminal while this one waits: the key is gone,
  # and the waiting setup says what that means, never the missing file.
  test "a setup cancelled while it waits says so and points to repair", %{path: path} do
    base = fakes(known_after: 1_000)
    tries = :counters.new(1, [])

    helper = fn
      "oauth.login", %{keyFile: file} = params ->
        :counters.add(tries, 1, 1)

        # After the first tries, as --cancel does elsewhere.
        if :counters.get(tries, 1) >= 3 do
          File.rm(file)

          {:error,
           Failure.new(:refused, detail: "file_missing", message: "#{file} does not exist")}
        else
          base.helper.("oauth.login", params)
        end

      method, params ->
        base.helper.(method, params)
    end

    assert {:error, {:pairing_cancelled, _}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 @principal,
                 "--service",
                 @service
               ],
               pairing: %{base | helper: helper}
             )

    assert {:ok, []} = AtMcp.AccountConfig.load(path)
  end

  test "a pending pairing for other details is refused, and --cancel discards it", %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    assert {:error, :pairing_pending} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 "did:plc:other",
                 "--service",
                 @service
               ],
               pairing: fakes()
             )

    cancel = fn ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
        pairing: fakes()
      )
    end

    # A link it printed can still be used for 5 minutes: the key stays, and
    # the answer says until when.
    assert {:ok, %{cancelled: "scout", key_kept_until: until, next: next}} = cancel.()
    assert next =~ "still works until" and next =~ "run the same command again"
    assert {:ok, at, 0} = DateTime.from_iso8601(until)
    assert_in_delta DateTime.diff(at, DateTime.utc_now()), 300, 5
    assert [pending_key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    assert {:error, :no_pending_pairing} = cancel.()

    # The agent made from that link meanwhile: the same command again takes
    # the pairing up with the same key, finds it and saves it.
    drain()

    assert {:ok, %{account: %{"did" => @agent}}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(known_after: 0))

    assert {:public, ^pending_key} = Enum.find(drain(), &match?({:public, _}, &1))

    # Cancelled again, and past its time: the next look discards the key.
    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    assert {:ok, _} = cancel.()
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    File.write!(
      record,
      File.read!(record) |> Jason.decode!() |> Map.put("cancelled_until", 1) |> Jason.encode!()
    )

    assert {:error, :no_pending_pairing} = cancel.()
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*")) == []
  end

  test "--cancel keeps the key only while the newest link it printed works, then discards it at once",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")
    keys = fn -> Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*")) end

    linked_at = fn at ->
      File.write!(
        record,
        File.read!(record) |> Jason.decode!() |> Map.put("link_at", at) |> Jason.encode!()
      )
    end

    cancel = fn ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
        pairing: fakes(known_after: 1_000)
      )
    end

    # The newest link printed 100 s ago works 200 s more: kept that long.
    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    now = System.os_time(:second)
    linked_at.(now - 100)
    assert {:ok, %{key_kept_until: until, next: next}} = cancel.()
    {:ok, at, 0} = DateTime.from_iso8601(until)
    assert DateTime.to_unix(at) == now + 200
    assert next =~ "still works until"
    assert [_] = keys.()

    # The newest link stopped working 10 minutes ago: nothing printed still
    # works, so the key goes now, and the answer says so.
    {:ok, _} =
      AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
        pairing: fakes(known_after: 1_000)
      )
      |> then(fn {:error, :pairing_unsettled} -> {:ok, nil} end)

    linked_at.(now - 600)
    assert {:ok, %{key_discarded: true, next: next} = said} = cancel.()
    refute Map.has_key?(said, :key_kept_until)
    assert next =~ "No link it printed still works"
    assert next =~ "discarded now"
    refute next =~ "still works until"
    assert keys.() == []
    refute File.exists?(record)
  end

  # The agent is already made: setup worked, and a cancel says so, with how
  # to remove it, rather than "Cancelled" or "No pairing is pending".
  test "--cancel once the agent exists says it is set up and how to remove it", %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    cancel = fn deps ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"], pairing: deps)
    end

    # Made from a link while no setup was waiting: the pending key signs in.
    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    assert {:ok, %{nothing_to_cancel: "scout", did: @agent, next: next} = said} =
             cancel.(fakes(known_after: 0))

    refute Map.has_key?(said, :cancelled)
    assert next =~ "already exists"
    assert next =~ "without --cancel to save it"
    assert next =~ "at_mcp-accounts remove scout"
    # Nothing was cancelled: the same command saves it.
    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    assert AtMcp.Pairing.Pending.cancelled_until("scout") == nil

    assert {:ok, %{account: %{"did" => @agent}}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(known_after: 0))

    # Saved: setup is done, so there is nothing to cancel either.
    assert {:ok, %{nothing_to_cancel: "scout", did: @agent, next: next}} =
             cancel.(fakes(known_after: 0))

    assert next =~ "saved on this installation as scout"
    assert next =~ "at_mcp-accounts remove scout"
  end

  test "setup refuses a name the PDS would refuse before any key or link is made", %{path: path} do
    base = fakes()

    get_json = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=taken.example" ->
        {:ok, %{"did" => "did:plc:someone"}}

      url ->
        base.get_json.(url)
    end

    setup = fn args ->
      AtMcp.AccountSetup.execute(
        ["--file", path, "setup" | args] ++ ["--principal", @principal, "--service", @service],
        pairing: %{base | get_json: get_json}
      )
    end

    for {args, said} <- [
          {["ab"], "Handle too short: at least 3 characters before .example"},
          {["abcdefghijklmnopqrs"], "Handle too long: at most 18 characters before .example"},
          {["taken"], "Handle already taken: @taken.example belongs to another account"},
          {["scout", "--handle", "scout.elsewhere.net"],
           "Unsupported handle domain: this server gives handles under .example"},
          {["scout", "--handle", "a.b.example"],
           "Invalid characters in handle: only letters, digits and hyphens before .example"}
        ] do
      assert {:error, {:handle_refused, ^said}} = setup.(args)
    end

    msgs = drain()
    refute Enum.any?(msgs, &match?({:proved, _}, &1))
    refute Enum.any?(msgs, &match?({:said, "Key fingerprint" <> _}, &1))
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "*")) == []
  end

  # --cancel from another terminal: the waiting setup stops within a second,
  # not at its next sign-in 20 s later, and saves nothing after it.
  test "a setup waiting in real time stops within a second of --cancel and saves nothing", %{
    path: path
  } do
    test = self()
    base = fakes(known_after: 1_000)

    deps = %{
      base
      | sleep: &Process.sleep/1,
        now_ms: fn -> System.monotonic_time(:millisecond) end,
        say: fn line ->
          if String.starts_with?(line, "https://"), do: send(test, :linked)
        end
    }

    task =
      Task.async(fn ->
        AtMcp.AccountSetup.execute(
          ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service],
          pairing: deps
        )
      end)

    assert_receive :linked, 5_000
    # Into its 20 s pause between sign-ins.
    Process.sleep(500)

    assert {:ok, %{cancelled: "scout"}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: base
             )

    cancelled_at = System.monotonic_time(:millisecond)
    assert {:error, {:pairing_cancelled, _}} = Task.await(task, 5_000)
    assert System.monotonic_time(:millisecond) - cancelled_at < 1_000
    assert {:ok, []} = AtMcp.AccountConfig.load(path)
  end

  # Found just as it was cancelled: nothing is saved after the cancel.
  test "an agent found after --cancel isn't saved", %{path: path} do
    base = fakes(known_after: 1)
    tries = :counters.new(1, [])

    helper = fn
      "oauth.login", params ->
        :counters.add(tries, 1, 1)

        if :counters.get(tries, 1) == 2,
          do: {:ok, _} = AtMcp.Pairing.Pending.cancel("scout")

        base.helper.("oauth.login", params)

      method, params ->
        base.helper.(method, params)
    end

    assert {:error, {:pairing_cancelled, until}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 @principal,
                 "--service",
                 @service
               ],
               pairing: %{base | helper: helper}
             )

    assert is_integer(until)
    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
  end

  test "repair works on a machine that has only the agent's DID, and saves the account", %{
    path: path
  } do
    base = fakes()

    get_json = fn
      @plc <> "/" <> @agent ->
        {:ok,
         %{
           "alsoKnownAs" => ["at://scout.example", "https://ident.link/agent-of/" <> @principal],
           "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => @service}]
         }}

      url ->
        base.get_json.(url)
    end

    assert {:ok, %{account: account, key_file: key_file, fingerprint: fp}} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout", "--did", @agent],
               pairing: %{base | get_json: get_json}
             )

    assert account == %{
             "id" => "scout",
             "did" => @agent,
             "handle" => "scout.example",
             "service" => @service
           }

    assert key_file == AtMcp.Spaces.key_path(@agent)
    assert fp =~ ~r/\A[A-Z2-7]{4}-[A-Z2-7]{4}\z/
    assert_received {:proved, %{lxm: "town.delve.agent.enrollKey", sub: @agent, iss: @principal}}
    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["key_file"] == key_file
  end

  # The DID's directory unreachable is said as that, not as a document
  # naming no PDS, and doesn't send the operator to --service.
  test "repair --did with the directory unreachable says so", %{path: path} do
    base = fakes()

    get_json = fn
      @plc <> "/" <> @agent -> {:error, :econnrefused}
      url -> base.get_json.(url)
    end

    assert {:error, {:did_unreadable, _where, :econnrefused} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout", "--did", @agent],
               pairing: %{base | get_json: get_json}
             )

    refute reason == :unresolvable_did
  end

  # Waiting, a refused key is the wait itself; any other failure of the new
  # key's sign-in is said, once, as it keeps waiting.
  test "a waiting setup says a sign-in failure that isn't the wait, once", %{path: path} do
    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 @principal,
                 "--service",
                 @service,
                 "--wait-minutes",
                 "1"
               ],
               pairing: fakes(known_after: 1_000, login_error: "authorize_failed")
             )

    told =
      for {:said, "The new key's sign-in failed: " <> rest} <- drain(), do: rest

    assert [said] = told
    assert said =~ "Still waiting"

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 @principal,
                 "--service",
                 @service,
                 "--wait-minutes",
                 "1"
               ],
               pairing: fakes(known_after: 1_000)
             )

    assert for({:said, "The new key's sign-in failed" <> _} <- drain(), do: 1) == []
  end

  test "the key fingerprint is the one the web page computes from the link's key" do
    # SHA-256 of the did:key's UTF-8, base32 (RFC 4648, no padding), first 8, as XXXX-XXXX.
    key = "did:key:zDnaeVRuQyji7mCyNohpPwZ5TK54U1"

    <<a::binary-size(4), b::binary-size(4), _::binary>> =
      Base.encode32(:crypto.hash(:sha256, key))

    assert AtMcp.Pairing.fingerprint(key) == a <> "-" <> b
    # The same value JavaScript gets (WebCrypto SHA-256, then base32): pinned.
    assert AtMcp.Pairing.fingerprint(key) == "JLHC-WPLV"
  end

  test "a PDS that doesn't offer sign-in by key is refused before any link, and the key goes", %{
    path: path
  } do
    assert {:error, %Failure{detail: "signed_authorize_unsupported"}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 @principal,
                 "--service",
                 @service
               ],
               pairing: fakes(login_error: "signed_authorize_unsupported")
             )

    refute Enum.any?(drain(), &match?({:proved, _}, &1))
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*")) == []
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*")) == []
  end

  test "a preview that names an account stops setup at once" do
    assert {:error, {:before_link, %Failure{detail: "preview_mismatch"}}} =
             AtMcp.Pairing.setup(
               %{
                 principal: @principal,
                 name: "scout",
                 handle: nil,
                 service: @service,
                 key_file: Path.join(AtMcp.Spaces.keys_dir(), "k2.json"),
                 scope: "atproto",
                 web_origin: "https://web.example"
               },
               fakes(login_error: "preview_mismatch")
             )

    assert length(for({:login, _} <- drain(), do: 1)) == 1
  end

  test "an agent the principal hasn't endorsed is saved, and says so", %{path: path} do
    assert {:ok, %{principal_confirmed: false, next: next}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "scout",
                 "--principal",
                 @principal,
                 "--service",
                 @service
               ],
               pairing: fakes(endorsed: false)
             )

    assert next =~ "endorsement"
  end

  test "a name that can't start a handle is refused before any key is made", %{path: path} do
    assert {:error, :invalid_agent_name} =
             AtMcp.AccountSetup.execute(
               ["--file", path, "setup", "my_agent", "--principal", @principal],
               pairing: fakes()
             )

    refute_received {:proved, _}
  end

  test "repair binds the proof to the agent's DID and the confirmed principal, then replaces the key",
       %{path: path} do
    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service],
        pairing: fakes()
      )

    key_file = AtMcp.Spaces.key_path(@agent)
    File.write!(key_file, "old")
    drain()

    assert {:ok, %{key_file: ^key_file}} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout"], pairing: fakes())

    assert_received {:proved, proof}
    assert %{iss: @principal, sub: @agent, lxm: "town.delve.agent.enrollKey"} = proof
    assert_received {:said, "https://" <> _ = link}
    assert URI.parse(link).path == "/agents/#{@agent}/start"
    # The sign-in is as the agent, with the new key.
    assert_received {:login, %{account: @agent, keyFile: "/" <> _ = new_key}}
    assert new_key != key_file
    refute File.read!(key_file) == "old"
  end

  test "setup says the server before contacting it and asks for the code on the page; repair names the given principal",
       %{path: path} do
    test = self()
    base = fakes()

    get_json = fn url ->
      send(test, {:get, url})
      base.get_json.(url)
    end

    args = [
      "--file",
      path,
      "setup",
      "scout",
      "--principal",
      "boss.example",
      "--service",
      @service
    ]

    {:ok, _} = AtMcp.AccountSetup.execute(args, pairing: %{base | get_json: get_json})

    [first | _] = msgs = Enum.filter(drain(), &match?({tag, _} when tag in [:said, :get], &1))
    assert {:said, "Contacting " <> contacting} = first
    assert contacting =~ @service

    assert {:said, "Key fingerprint: " <> code} =
             Enum.find(msgs, &match?({:said, "Key" <> _}, &1))

    assert code =~ "Enter this code on the page: it tells the principal the link is for this key."

    File.write!(AtMcp.Spaces.key_path(@agent), "old")

    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "repair", "scout", "--principal", "boss.example"],
        pairing: fakes()
      )

    assert Enum.any?(
             drain(),
             &match?(
               {:said,
                "Open this link signed in as the agent's principal (boss.example, did:plc:principal)" <>
                  _},
               &1
             )
           )
  end

  test "a principal's handle the PDS can't resolve is looked up at the AppView" do
    base = fakes()
    appview = AtMcp.Network.appview_url() |> String.trim_trailing("/xrpc")

    get_json = fn
      ^appview <> "/xrpc/com.atproto.identity.resolveHandle?handle=far.elsewhere" ->
        {:ok, %{"did" => @principal}}

      url ->
        base.get_json.(url)
    end

    assert {:ok, %{principal: @principal}} =
             AtMcp.Pairing.setup(
               %{
                 principal: "far.elsewhere",
                 name: "scout",
                 handle: nil,
                 service: @service,
                 key_file: Path.join(AtMcp.Spaces.keys_dir(), "k3.json"),
                 scope: "atproto",
                 web_origin: "https://web.example"
               },
               %{base | get_json: get_json}
             )
  end

  test "setup takes the name as --name too, as the storybook shows it", %{path: path} do
    assert {:ok, %{account: %{"id" => "wren", "handle" => "wren.example"}}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "--principal",
                 @principal,
                 "--name",
                 "wren",
                 "--service",
                 @service
               ],
               pairing: fakes()
             )
  end

  test "a 429 from the PDS backs off, 60 s doubling to 5 minutes, then polling goes on every 20 s" do
    test = self()
    deps = fakes(limited: 4, known_after: 5)

    deps = %{
      deps
      | sleep: fn ms ->
          send(test, {:slept, ms})
          deps.sleep.(ms)
        end
    }

    assert {:ok, %{did: @agent}} =
             AtMcp.Pairing.repair(
               %{
                 did: @agent,
                 principal: @principal,
                 service: @service,
                 key_file: Path.join(AtMcp.Spaces.keys_dir(), "k4.json"),
                 scope: "atproto",
                 web_origin: "https://web.example"
               },
               deps
             )

    msgs = drain()
    sleeps = for {:slept, ms} <- msgs, do: ms
    assert sleeps == [60_000, 120_000, 240_000, 300_000, 20_000]
    assert Enum.any?(msgs, &match?({:said, "Delvetown is limiting sign-ins" <> _}, &1))
  end

  defp drain(acc \\ []) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
