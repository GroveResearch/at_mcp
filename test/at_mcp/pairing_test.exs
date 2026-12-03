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
  # The saved account as an app password's that never had a key: its entry
  # without a key_file, and no key where its key would go.
  defp keyless(path, id, key_file) do
    {:ok, _} =
      AtMcp.AccountConfig.change(path, id, fn row ->
        {:ok, row |> Map.delete("key_file") |> Map.put("password", "fixture-password")}
      end)

    File.rm(key_file)
  end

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
          n <= limited ->
            {:error, Failure.new(:refused, status: 429, detail: "rate_limited", message: "429")}

          n > known_after ->
            {:ok, %{"did" => @agent}}

          true ->
            {:error, Failure.new(:refused, detail: login_error, message: "refused")}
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
      jitter: & &1,
      now_ms: fn -> Agent.get(clock, & &1) end
    }
  end

  defp setup_opts,
    do: %{
      principal: @principal,
      name: "scout",
      handle: nil,
      service: @service,
      key_file: Path.join(AtMcp.Spaces.keys_dir(), "k.json"),
      scope: "atproto",
      web_origin: "https://web.example",
      wait_ms: 30 * 60_000
    }

  # The PDS counts every signed sign-in against the address (30 per 5
  # minutes): a setup waits by looking for its handle, which costs none.
  test "a setup waiting 5 minutes for the principal signs in twice: once before the link, once when the handle exists" do
    base = fakes(known_after: 1)

    get_json = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.example" = url ->
        if base.now_ms.() >= 5 * 60_000,
          do: {:ok, %{"did" => @agent}},
          else:
            (
              send(self(), {:looked, url})
              {:error, {:http, 400}}
            )

      url ->
        base.get_json.(url)
    end

    assert {:ok, %{did: @agent}} = AtMcp.Pairing.setup(setup_opts(), %{base | get_json: get_json})
    msgs = drain()
    assert length(for {:login, _} <- msgs, do: 1) == 2
    assert length(for {:looked, _} <- msgs, do: 1) >= 50
  end

  # A 400 from resolveHandle may not mean "no such handle": a setup still
  # signs in every 5 minutes, so it finds the account all the same.
  test "a setup whose handle lookup always answers 400 still finds the account, signing in every 5 minutes" do
    base = fakes(known_after: 1)

    get_json = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.example" ->
        {:error, {:http, 400}}

      url ->
        base.get_json.(url)
    end

    assert {:ok, %{did: @agent}} = AtMcp.Pairing.setup(setup_opts(), %{base | get_json: get_json})
    assert length(for {:login, _} <- drain(), do: 1) == 2
    assert base.now_ms.() >= 5 * 60_000 and base.now_ms.() < 6 * 60_000
  end

  # A wait no PDS would mean (a reset time read as seconds) can't hold a
  # setup past its deadline: each wait is at most the PDS's 5-minute window.
  test "a limited sign-in with an absurd wait still ends at the setup's deadline" do
    test = self()
    base = fakes()

    helper = fn
      "oauth.login", params ->
        send(test, {:login, params})

        {:error,
         Failure.new(:indeterminate,
           status: 429,
           detail: "rate_limited",
           message: "429",
           retry_after: 1_764_560_000
         )}

      method, params ->
        base.helper.(method, params)
    end

    opts = %{setup_opts() | wait_ms: 20 * 60_000}

    assert {:error, :pairing_timeout} =
             AtMcp.Pairing.setup(opts, %{base | helper: helper})

    assert base.now_ms.() <= 20 * 60_000 + 60_000

    assert_received {:said,
                     "The PDS is limiting sign-ins from this address: retry after 86400 s. Still waiting."}
  end

  # The day's 300 used up: the PDS's wait is hours. setup says that wait,
  # not its own next look (at most 5 minutes), and keeps waiting.
  test "a held sign-in says the PDS's own wait, not setup's next look" do
    base = fakes()

    helper = fn
      "oauth.login", _ ->
        {:error,
         Failure.new(:indeterminate,
           status: 429,
           detail: "rate_limited",
           message: "429",
           retry_after: 3_600
         )}

      method, params ->
        base.helper.(method, params)
    end

    opts = %{setup_opts() | wait_ms: 10 * 60_000}
    assert {:error, :pairing_timeout} = AtMcp.Pairing.setup(opts, %{base | helper: helper})

    assert_received {:said,
                     "The PDS is limiting sign-ins from this address: retry after 3600 s. Still waiting."}

    refute_received {:said,
                     "The PDS is limiting sign-ins from this address: retry after 300 s." <> _}
  end

  # Jitter is added before the caps: no pause after a limit passes the
  # PDS's 5-minute window, nor the deadline counted after the sign-in.
  test "jitter never takes a limited pause past 5 minutes or the deadline" do
    test = self()
    base = fakes()

    helper = fn
      "oauth.login", _ ->
        # The sign-in itself takes 2 minutes of the clock.
        base.sleep.(120_000)

        {:error,
         Failure.new(:indeterminate,
           status: 429,
           detail: "rate_limited",
           message: "429",
           retry_after: 300
         )}

      method, params ->
        base.helper.(method, params)
    end

    deps = %{
      base
      | helper: helper,
        jitter: &(&1 * 2),
        sleep: fn ms ->
          send(test, {:slept, ms})
          base.sleep.(ms)
        end
    }

    assert {:error, :pairing_timeout} =
             AtMcp.Pairing.setup(%{setup_opts() | wait_ms: 11 * 60_000}, deps)

    sleeps = for {:slept, ms} <- drain(), ms > 250, do: ms
    assert Enum.all?(sleeps, &(&1 <= 300_000)), inspect(sleeps)
    assert base.now_ms.() <= 11 * 60_000 + 120_000
  end

  test "a sign-in the PDS limits waits for its Retry-After" do
    test = self()
    {:ok, tries} = Agent.start_link(fn -> 0 end)
    base = fakes()

    helper = fn
      "oauth.login", params ->
        send(test, {:login, params})

        case Agent.get_and_update(tries, &{&1 + 1, &1 + 1}) do
          1 ->
            {:error, Failure.new(:refused, detail: "key_refused", message: "refused")}

          2 ->
            {:error,
             Failure.new(:indeterminate,
               detail: "rate_limited",
               message: "budget",
               retry_after: 112
             )}

          _ ->
            {:ok, %{"did" => @agent}}
        end

      method, params ->
        base.helper.(method, params)
    end

    get_json = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.example" ->
        if Agent.get(tries, & &1) >= 1,
          do: {:ok, %{"did" => @agent}},
          else: {:error, {:http, 400}}

      url ->
        base.get_json.(url)
    end

    started = base.now_ms.()

    assert {:ok, _} =
             AtMcp.Pairing.setup(setup_opts(), %{base | helper: helper, get_json: get_json})

    assert_received {:said,
                     "at_mcp is pacing its key sign-ins to stay under the PDS's limit: retry after 112 s. Still waiting."}

    assert base.now_ms.() - started >= 112_000
  end

  test "a sign-in held by at_mcp's daily cap says so, not the 5-minute pacing" do
    test = self()
    {:ok, tries} = Agent.start_link(fn -> 0 end)
    base = fakes()

    helper = fn
      "oauth.login", params ->
        send(test, {:login, params})

        case Agent.get_and_update(tries, &{&1 + 1, &1 + 1}) do
          1 ->
            {:error, Failure.new(:refused, detail: "key_refused", message: "refused")}

          2 ->
            {:error,
             Failure.new(:indeterminate,
               detail: "rate_limited",
               message:
                 "Sign-in not sent: at_mcp sends at most 250 key sign-ins a day, to stay under the PDS's daily limit; retry after 112 s",
               retry_after: 112
             )}

          _ ->
            {:ok, %{"did" => @agent}}
        end

      method, params ->
        base.helper.(method, params)
    end

    get_json = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.example" ->
        if Agent.get(tries, & &1) >= 1,
          do: {:ok, %{"did" => @agent}},
          else: {:error, {:http, 400}}

      url ->
        base.get_json.(url)
    end

    started = base.now_ms.()

    assert {:ok, _} =
             AtMcp.Pairing.setup(setup_opts(), %{base | helper: helper, get_json: get_json})

    assert_received {:said,
                     "at_mcp has sent as many key sign-ins today as it allows itself, to stay under the PDS's daily limit: retry after 112 s. Still waiting."}

    assert base.now_ms.() - started >= 112_000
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

    # 25 refusals a minute apart is 1500 s: links at 0, 240, 480, ... 1440 s.
    msgs = drain()
    proofs = for {:proved, p} <- msgs, do: p
    assert length(proofs) == 7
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

  test "a repair whose account can't be saved keeps the pending pairing; the same command saves it",
       %{path: path} do
    args = ["--file", path, "repair", "scout", "--did", @agent]
    base = fakes(known_after: 0)

    # The agent's DID gets saved under another name while repair looks up
    # its host: the save at the end fails.
    {:ok, once} = Agent.start_link(fn -> true end)

    get_json = fn
      @plc <> "/" <> @agent ->
        if Agent.get_and_update(once, &{&1, false}) do
          {:ok, _} =
            AtMcp.AccountConfig.add(path, %{
              "id" => "other",
              "did" => @agent,
              "handle" => "other.example",
              "password" => "fixture-password",
              "service" => @service
            })
        end

        {:ok,
         %{
           "alsoKnownAs" => ["at://scout.example", "https://ident.link/agent-of/" <> @principal],
           "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => @service}]
         }}

      url ->
        base.get_json.(url)
    end

    assert {:error, {:not_saved_repair, :duplicate_did}} =
             AtMcp.AccountSetup.execute(args, pairing: %{base | get_json: get_json})

    assert [_pending_key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*"))
    refute File.exists?(AtMcp.Spaces.key_path(@agent))
    drain()

    {:ok, _} = AtMcp.AccountConfig.remove(path, "other")

    assert {:ok, %{account: %{"did" => @agent}, key_file: key_file, next: next}} =
             AtMcp.AccountSetup.execute(args, pairing: %{base | get_json: get_json})

    assert next =~ "Done; this command exits now."
    # Worded as setup words the reload step, with no backticks.
    assert next =~ "apply this file with at_mcp-accounts reload, or restart it"
    refute next =~ "`"
    assert File.exists?(key_file)
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*")) == []
    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["key_file"] == key_file
  end

  # repair --did places a new key where the agent's key goes, and never
  # over another: a populated target is refused before anything changes,
  # with the accounts file colliding too; a target holding this same key (a
  # run that stopped after placing it) is taken as placed.
  test "a repair never puts its key over a populated target, and resumes over its own", %{
    path: path
  } do
    args = ["--file", path, "repair", "scout", "--did", @agent]
    base = fakes(known_after: 0)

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

    deps = %{base | get_json: get_json}
    target = AtMcp.Spaces.key_path(@agent)
    File.mkdir_p!(Path.dirname(target))
    File.write!(target, ~s({"kty":"EC","d":"someone-elses"}))

    # The accounts file collides as well: another name for another DID,
    # and the target already holds a key.
    {:ok, _} =
      AtMcp.AccountConfig.add(path, %{
        "id" => "other",
        "did" => "did:plc:other",
        "handle" => "other.example",
        "password" => "fixture-password",
        "service" => @service
      })

    assert {:error, {:key_target_exists, ^target, pending_key} = reason} =
             AtMcp.AccountSetup.execute(args, pairing: deps)

    assert File.read!(target) == ~s({"kty":"EC","d":"someone-elses"})
    assert File.exists?(pending_key)
    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*"))
    assert {:ok, [%{"id" => "other"}]} = AtMcp.AccountConfig.load(path)
    assert AtMcp.AccountSetup.said(reason) =~ "A different key is already at #{target}"

    # Moved aside; then a run stopped just after placing the key: the
    # target holds this very key, and the same command saves the account.
    File.rename!(target, target <> ".aside")
    File.cp!(pending_key, target)

    assert {:ok, %{account: %{"did" => @agent}, key_file: ^target}} =
             AtMcp.AccountSetup.execute(args, pairing: deps)

    refute File.exists?(pending_key)
    assert File.read!(target <> ".aside") == ~s({"kty":"EC","d":"someone-elses"})
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*")) == []

    assert Path.wildcard(
             Path.join(AtMcp.AccountSetup.staging_dir(target), Path.basename(target) <> ".new-*")
           ) == []
  end

  # After --cancel --force the name can hold a new pairing B: pairing A's
  # late result must touch nothing of B's, and says where A's key is.
  test "a late result of a stopped pairing leaves the name's new pairing alone", %{path: path} do
    base = fakes(known_after: 1)
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")
    tries = :counters.new(1, [])
    test = self()

    helper = fn
      "oauth.login", params ->
        :counters.add(tries, 1, 1)

        if :counters.get(tries, 1) == 2 do
          # A is stopped, and the name taken up by B, before A's next look.
          {:ok, %{stopped: "scout"}} =
            AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel", "--force"],
              pairing: base
            )

          {:ok, b} =
            AtMcp.Pairing.Pending.start("scout", %{
              "kind" => "setup",
              "principal" => "did:plc:other",
              "handle" => nil,
              "service" => @service
            })

          File.write!(b["key_file"], ~s({"kty":"EC","d":"b"}))
          send(test, {:b, b})
        end

        base.helper.("oauth.login", params)

      method, params ->
        base.helper.(method, params)
    end

    assert {:error,
            {:found_but_stopped, "setup", "scout", "scout.example", @agent, a_key} = reason} =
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

    assert_received {:b, b}
    # B's record and key, untouched; A's key still where it was; nothing saved.
    assert File.read!(record) |> Jason.decode!() == b
    assert File.read!(b["key_file"]) == ~s({"kty":"EC","d":"b"})
    assert a_key != b["key_file"] and File.exists?(a_key)
    refute File.exists?(AtMcp.Spaces.key_path(@agent))
    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    assert AtMcp.AccountSetup.said(reason) =~ "--key-file #{a_key}"

    # Nor may A show a link or commit under the name now.
    assert {:error, :pairing_cancelled} =
             AtMcp.Pairing.Pending.link("scout", a_key, fn -> {:ok, "proof"} end)

    assert {:error, :pairing_cancelled} =
             AtMcp.Pairing.Pending.commit("scout", a_key, fn -> {:ok, :saved} end)

    assert File.exists?(a_key)

    assert AtMcp.Pairing.Pending.cancelled?("scout", a_key)
    refute AtMcp.Pairing.Pending.cancelled?("scout", b["key_file"])
  end

  # A late refusal from the stopped pairing A (the PDS saying, before any
  # link, it can't host an agent signing in by key) discards nothing that
  # isn't affirmatively A's and unpublished: B's record and key stay, and
  # A's key, whose record is gone, stays where --force said it would.
  test "a late refusal of a stopped pairing discards nothing of another's", %{path: path} do
    base = fakes(login_error: "signed_authorize_unsupported")
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")
    test = self()

    helper = fn
      "oauth.login", %{keyFile: a_key} = params ->
        {:ok, %{stopped: "scout"}} =
          AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel", "--force"],
            pairing: fakes()
          )

        {:ok, b} =
          AtMcp.Pairing.Pending.start("scout", %{
            "kind" => "setup",
            "principal" => "did:plc:other",
            "handle" => nil,
            "service" => @service
          })

        File.write!(b["key_file"], ~s({"kty":"EC","d":"b"}))
        send(test, {:b, b, a_key})
        base.helper.("oauth.login", params)

      method, params ->
        base.helper.(method, params)
    end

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
               pairing: %{base | helper: helper}
             )

    assert_received {:b, b, a_key}
    assert File.read!(record) |> Jason.decode!() == b
    assert File.read!(b["key_file"]) == ~s({"kty":"EC","d":"b"})
    assert File.exists?(a_key)
  end

  # Resumed after the principal created the agent: its handle now resolves
  # to the agent, which must read as found, never as "taken" and a reason to
  # discard the live key.
  test "a pairing resumed after the agent was created finds it, and keeps its key", %{
    path: path
  } do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    [pending_key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    key = File.read!(pending_key)
    base = fakes(known_after: 0)

    get_json = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.example" ->
        {:ok, %{"did" => @agent}}

      url ->
        base.get_json.(url)
    end

    drain()

    assert {:ok, %{account: %{"did" => @agent}, key_file: key_file}} =
             AtMcp.AccountSetup.execute(args, pairing: %{base | get_json: get_json})

    assert File.read!(key_file) == key
    # Found at its first look: no code asked for, no link shown.
    msgs = drain()
    refute Enum.any?(msgs, &match?({:said, "Key code" <> _}, &1))
    refute Enum.any?(msgs, &match?({:said, "https://" <> _}, &1))
  end

  # Discarded only when the record says, under the lock, that it is this
  # pairing's and never printed a link.
  test "discard keeps a pairing that printed a link, or isn't its own" do
    {:ok, pending} =
      AtMcp.Pairing.Pending.start("scout", %{"kind" => "setup", "service" => @service})

    File.write!(pending["key_file"], ~s({"kty":"EC"}))
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    # Another pairing's key: nothing goes.
    assert :kept = AtMcp.Pairing.Pending.discard("scout", "/elsewhere/key.json")
    assert File.exists?(record)

    # A link printed: nothing goes.
    assert {:ok, "proof"} =
             AtMcp.Pairing.Pending.link("scout", pending["key_file"], fn -> {:ok, "proof"} end)

    assert :kept = AtMcp.Pairing.Pending.discard("scout", pending["key_file"])
    assert File.exists?(record) and File.exists?(pending["key_file"])

    # Never published: record and key go.
    File.write!(
      record,
      File.read!(record) |> Jason.decode!() |> Map.put("link_at", nil) |> Jason.encode!()
    )

    assert :none = AtMcp.Pairing.Pending.discard("scout", pending["key_file"])
    refute File.exists?(record) or File.exists?(pending["key_file"])
  end

  # The same key already at the target was placed by an earlier run, not
  # this one: a refused save never removes it, and when that run saved the
  # account with it, the refusal is reconciled as success.
  test "a target already holding this key is never taken back, and an account saved with it is success" do
    dir = AtMcp.Spaces.keys_dir()
    File.mkdir_p!(dir)
    pending = Path.join(dir, "login-pending-y.json")
    File.write!(pending, ~s({"kty":"EC","d":"same"}))
    target = Path.join(dir, "saved-target.json")
    File.write!(target, ~s({"kty":"EC","d":"same"}))
    refused = fn -> {:error, {:not_saved, :duplicate_did}} end

    assert {:error, {:not_saved, :duplicate_did}} =
             AtMcp.AccountSetup.install_key(pending, target, @agent, false, refused)

    assert File.read!(target) == ~s({"kty":"EC","d":"same"})
    assert File.exists?(pending)

    saved = %{"id" => "scout", "did" => @agent, "key_file" => target}

    assert {:ok, ^saved} =
             AtMcp.AccountSetup.install_key(pending, target, @agent, false, refused, fn ->
               {:ok, saved}
             end)

    assert File.read!(target) == ~s({"kty":"EC","d":"same"})
    # The pending key is the pairing's to remove, after its record.
    assert File.exists?(pending)

    assert Path.wildcard(
             Path.join(AtMcp.AccountSetup.staging_dir(target), Path.basename(target) <> ".new-*")
           ) == []
  end

  # The record goes before its key: never a record whose key is missing.
  test "a committed pairing's record goes before its key" do
    {:ok, pending} =
      AtMcp.Pairing.Pending.start("scout", %{"kind" => "setup", "service" => @service})

    File.write!(pending["key_file"], ~s({"kty":"EC"}))
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    assert {:ok, :saved} =
             AtMcp.Pairing.Pending.commit("scout", pending["key_file"], fn ->
               {:ok, :saved}
             end)

    refute File.exists?(record)
    refute File.exists?(pending["key_file"])

    # A stop between the two leaves a key nothing points to, which reads as
    # no pairing, not an unreadable one.
    File.write!(pending["key_file"], ~s({"kty":"EC"}))
    assert AtMcp.Pairing.Pending.load("scout") == :none
  end

  # The staged copy is private from its first byte.
  test "the staged key file is 0600 before any key is written to it" do
    dir = AtMcp.Spaces.keys_dir()
    File.mkdir_p!(dir)
    pending = Path.join(dir, "login-pending-z.json")
    File.write!(pending, ~s({"kty":"EC","d":"z"}))
    target = Path.join(dir, "z-target.json")
    test = self()

    assert {:ok, :saved} =
             AtMcp.AccountSetup.install_key(pending, target, "did:plc:z", false, fn ->
               [staged] =
                 Path.wildcard(
                   Path.join(
                     AtMcp.AccountSetup.staging_dir(target),
                     Path.basename(target) <> ".new-*"
                   )
                 )

               send(test, {:mode, File.stat!(staged).mode |> Bitwise.band(0o777)})
               {:ok, :saved}
             end)

    assert_received {:mode, 0o600}
    assert File.stat!(target).mode |> Bitwise.band(0o777) == 0o600

    # Staged in a directory only its owner can enter, made so if it was
    # left open.
    staging = AtMcp.AccountSetup.staging_dir(target)
    assert File.stat!(staging).mode |> Bitwise.band(0o777) == 0o700
    File.chmod!(staging, 0o755)
    File.rm!(target)

    assert {:ok, :saved} =
             AtMcp.AccountSetup.install_key(pending, target, "did:plc:z", false, fn ->
               send(test, {:dir_mode, File.stat!(staging).mode |> Bitwise.band(0o777)})
               {:ok, :saved}
             end)

    assert_received {:dir_mode, 0o700}

    # Something not a directory there: nothing is staged, and nothing placed.
    File.rm_rf!(staging)
    File.write!(staging, "")
    File.rm!(target)

    assert {:error, {:key_not_placed, ^staging, ^pending}} =
             AtMcp.AccountSetup.install_key(pending, target, "did:plc:z", false, fn ->
               {:ok, :saved}
             end)

    refute File.exists?(target)
  end

  # A save that fails takes back the key it placed; when that fails too,
  # the answer says where the key is, and the pending copy is still there.
  test "a key that can't be taken back after a failed save is said where it is" do
    dir = AtMcp.Spaces.keys_dir()
    File.mkdir_p!(dir)
    pending = Path.join(dir, "login-pending-x.json")
    File.write!(pending, ~s({"kty":"EC"}))
    target = Path.join(dir, "target.json")

    assert {:error, {:key_left, {:not_saved, :duplicate_did}, ^target, ^pending} = reason} =
             AtMcp.AccountSetup.install_key(pending, target, @agent, false, fn ->
               # Something put a directory in the key's place meanwhile.
               File.rm!(target)
               File.mkdir_p!(Path.join(target, "x"))
               {:error, {:not_saved, :duplicate_did}}
             end)

    assert File.exists?(pending)
    said = AtMcp.AccountSetup.said(reason)
    assert said =~ pending and said =~ target

    # Taken back when it can be: nothing left at the target.
    File.rm_rf!(target)

    assert {:error, {:not_saved, :duplicate_did}} =
             AtMcp.AccountSetup.install_key(pending, target, @agent, false, fn ->
               {:error, {:not_saved, :duplicate_did}}
             end)

    refute File.exists?(target)
    assert File.exists?(pending)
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

    # A link it printed can still be used for 5 minutes, and the answer says
    # until when; the key stays the pairing's whole time.
    assert {:ok,
            %{cancelled: "scout", key_kept_until: until, link_works_until: works, next: next}} =
             cancel.()

    assert next =~ "still works until" and next =~ "run the same command again"
    assert {:ok, works, 0} = DateTime.from_iso8601(works)
    assert_in_delta DateTime.diff(works, DateTime.utc_now()), 300, 5
    assert {:ok, at, 0} = DateTime.from_iso8601(until)
    assert_in_delta DateTime.diff(at, DateTime.utc_now()), 7 * 86_400, 5
    assert [pending_key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    assert {:error, {:cancelled_kept, _, ^pending_key}} = cancel.()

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

  # A refused key is no proof that nothing was made: the PDS refuses it
  # alike for an agent created from a link and then stopped. So once a link
  # was shown, --cancel keeps the key for the pairing's 7 days, saying when
  # the newest link stops or stopped working; only a pairing that printed no
  # link has its key discarded at once.
  test "--cancel of an expired pairing whose agent was made and then stopped keeps the key",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")
    keys = fn -> Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*")) end

    put = fn field, value ->
      File.write!(
        record,
        File.read!(record) |> Jason.decode!() |> Map.put(field, value) |> Jason.encode!()
      )
    end

    # The agent made from a link, then stopped by its principal: its key is
    # refused (key_refused), as an unknown key is.
    stopped = fakes(known_after: 1_000, login_error: "key_refused")

    cancel = fn ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"], pairing: stopped)
    end

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    now = System.os_time(:second)
    started = File.read!(record) |> Jason.decode!() |> Map.fetch!("started_at")

    # Its newest link long expired.
    put.("link_at", now - 600)
    assert {:ok, %{key_kept_until: until, link_works_until: nil, next: next} = said} = cancel.()
    refute Map.has_key?(said, :key_discarded)
    {:ok, at, 0} = DateTime.from_iso8601(until)
    assert DateTime.to_unix(at) == started + 7 * 86_400
    assert next =~ "No link it printed still works (the newest stopped working at"
    # Every time to the minute, with its date, in UTC.
    assert next =~ ~r/stopped working at \d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC\)/
    assert next =~ ~r/kept until \d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC:/
    assert next =~ "Its key is kept until"
    assert next =~ "can't tell here that none was made"
    assert [_] = keys.()
    assert AtMcp.Pairing.Pending.cancelled_until("scout") == started + 7 * 86_400

    # The same command again takes it up, and finds the agent once its
    # principal starts it.
    assert {:ok, %{account: %{"did" => @agent}}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(known_after: 0))

    # A newest link that still works: said with until when.
    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    now = System.os_time(:second)
    put.("link_at", now - 100)
    assert {:ok, %{link_works_until: works, next: next}} = cancel.()
    {:ok, works, 0} = DateTime.from_iso8601(works)
    assert DateTime.to_unix(works) == now + 200
    assert next =~ "The newest link it printed still works until"
    assert [_] = keys.()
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

    assert {:ok,
            %{nothing_to_cancel: "scout", did: @agent, handle: "scout.example", next: next} = said} =
             cancel.(fakes(known_after: 0))

    # Its handle named, from its identity, when setup was given none.
    assert next =~ "@scout.example (#{@agent})"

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
    assert {:ok,
            %{nothing_to_cancel: "scout", did: @agent, handle: "scout.example", next: next2} =
              saved} =
             cancel.(fakes(known_after: 0))

    # One shape both ways.
    assert Map.keys(saved) |> Enum.sort() == Map.keys(said) |> Enum.sort()
    assert next2 =~ "@scout.example (#{@agent})"
    next = next2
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

    msgs = drain()
    refute Enum.any?(msgs, &match?({:proved, _}, &1))
    refute Enum.any?(msgs, &match?({:said, "Key code" <> _}, &1))
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "*")) == []
  end

  test "setup takes names the PDS takes: 3 and 18 characters, a hyphen, upper case; the longest domain",
       %{path: path} do
    base = fakes()

    get_json = fn
      @service <> "/xrpc/com.atproto.server.describeServer" ->
        {:ok, %{"did" => @pds_did, "availableUserDomains" => [".example", ".town.example"]}}

      url ->
        base.get_json.(url)
    end

    for {name, handle} <- [
          {"abc", "abc.example"},
          {"abcdefghijklmnopqr", "abcdefghijklmnopqr.example"},
          {"my-agent", "my-agent.example"},
          {"Wren", "wren.example"}
        ] do
      File.rm(path)

      assert {:ok, %{account: %{"handle" => ^handle}}} =
               AtMcp.AccountSetup.execute(
                 [
                   "--file",
                   path,
                   "setup",
                   name,
                   "--principal",
                   @principal,
                   "--service",
                   @service
                 ],
                 pairing: %{base | get_json: get_json}
               ),
             name
    end

    # Under ".town.example", the longer of the two domains it ends with:
    # "ab" before it is too short, though "ab.town" before ".example" isn't.
    assert {:error,
            {:handle_refused, "Handle too short: at least 3 characters before .town.example"}} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "short",
                 "--handle",
                 "ab.town.example",
                 "--principal",
                 @principal,
                 "--service",
                 @service
               ],
               pairing: %{base | get_json: get_json}
             )
  end

  # A resolveHandle that errors can't say: neither taken nor silently free.
  test "a resolveHandle that fails is said, and the PDS decides when the agent is created", %{
    path: path
  } do
    base = fakes()

    get_json = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=scout.example" ->
        {:error, {:http, 502}}

      url ->
        base.get_json.(url)
    end

    assert {:ok, _} =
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
               pairing: %{base | get_json: get_json}
             )

    assert Enum.any?(
             drain(),
             &match?(
               {:said,
                "Couldn't check whether @scout.example is free (the PDS answered 502)" <> _},
               &1
             )
           )

    # A 400, the reference PDS's "Unable to resolve handle", is free: nothing said.
    get_json = fn
      @service <> "/xrpc/com.atproto.identity.resolveHandle?handle=wren.example" ->
        {:error, {:http, 400}}

      url ->
        base.get_json.(url)
    end

    File.rm!(path)

    assert {:ok, _} =
             AtMcp.AccountSetup.execute(
               [
                 "--file",
                 path,
                 "setup",
                 "wren",
                 "--principal",
                 @principal,
                 "--service",
                 @service
               ],
               pairing: %{base | get_json: get_json}
             )

    refute Enum.any?(drain(), &match?({:said, "Couldn't check" <> _}, &1))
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

    assert {:error,
            {:found_but_cancelled, "setup", "scout", "scout.example", @agent, until} = reason} =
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

    assert AtMcp.AccountSetup.said(reason) ==
             "The agent @scout.example (#{@agent}) exists, but this pairing was cancelled: run the same command again before #{Calendar.strftime(DateTime.from_unix!(until), "%Y-%m-%d %H:%M UTC")} to save it; after that its key is gone here, and whoever holds its password saves it with at_mcp-accounts add NAME --handle HANDLE (with an app password of the agent's) and gives it a new key with own-key NAME."

    assert {:ok, []} = AtMcp.AccountConfig.load(path)
    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
  end

  # Repair makes the same last check: a key enrolled after a cancel doesn't
  # replace the account's key.
  test "a repair whose key is found after --cancel doesn't replace the key", %{path: path} do
    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service],
        pairing: fakes()
      )

    key_file = AtMcp.Spaces.key_path(@agent)
    keyless(path, "scout", key_file)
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

    assert {:error, {:found_but_cancelled, "repair", "scout", _, @agent, until} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout"],
               pairing: %{base | helper: helper}
             )

    assert is_integer(until)
    refute File.exists?(key_file)

    # Repair's own words, with the account's name: no "@did:", no "NAME",
    # and no repair for a repair.
    said = AtMcp.AccountSetup.said(reason)

    assert said ==
             "The new key for scout (#{@agent}) is enrolled, but this repair was cancelled: run at_mcp-accounts repair scout again before #{Calendar.strftime(DateTime.from_unix!(until), "%Y-%m-%d %H:%M UTC")} to put it in place; until then nothing changes here."

    refute said =~ "@did:"
    refute said =~ "NAME"
    refute said =~ "needs repair"
  end

  # Whether the agent exists couldn't be told: nothing is cancelled, and
  # the key stays, rather than "no agent" on a guess.
  test "--cancel whose look for the agent fails refuses, and keeps the key", %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")
    # Its newest link long expired: a cancel that took the failure for "no
    # agent" would discard the key at once.
    File.write!(
      record,
      File.read!(record) |> Jason.decode!() |> Map.put("link_at", 1) |> Jason.encode!()
    )

    assert {:error, :agent_unknown = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes(known_after: 1_000, login_error: "server_error")
             )

    assert AtMcp.AccountSetup.said(reason) =~
             "Couldn't check whether the agent exists: try again."

    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    assert AtMcp.Pairing.Pending.cancelled_until("scout") == nil
  end

  # Resumed in its last minutes, a pairing shows a link that outlives its 7
  # days: the key stays until that link stops working, not to the day.
  test "a pairing resumed near its end keeps its key while its newest link works", %{
    path: path
  } do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    # Started 7 days less a minute ago; the same command resumes it and
    # prints a new link now.
    now = System.os_time(:second)
    started = now - 7 * 86_400 + 60

    File.write!(
      record,
      File.read!(record) |> Jason.decode!() |> Map.put("started_at", started) |> Jason.encode!()
    )

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    %{"link_at" => link_at} = File.read!(record) |> Jason.decode!()
    assert link_at >= now
    assert link_at + 300 > started + 7 * 86_400

    # A cancel keeps it until that link stops, past the pairing's 7 days.
    assert {:ok, %{key_kept_until: until}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes(known_after: 1_000)
             )

    {:ok, at, 0} = DateTime.from_iso8601(until)
    assert DateTime.to_unix(at) == link_at + 300

    # And a look after the 7 days, while that link works, keeps it.
    File.write!(
      record,
      File.read!(record)
      |> Jason.decode!()
      |> Map.merge(%{"started_at" => now - 7 * 86_400 - 10})
      |> Jason.encode!()
    )

    assert {:ok, _} = AtMcp.Pairing.Pending.load("scout")
    assert [_] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
  end

  # After --cancel the name isn't stuck in silence: setup with other details
  # and --cancel again both say the key is kept, until when and where, and
  # that --cancel --force stops keeping it; --force then frees the name.
  test "a cancelled name says how to free it, and --cancel --force frees it", %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    other = [
      "--file",
      path,
      "setup",
      "scout",
      "--principal",
      "did:plc:other",
      "--service",
      @service
    ]

    cancel =
      &AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel" | &1],
        pairing: fakes(known_after: 1_000)
      )

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    assert {:ok, %{key_kept_until: kept}} = cancel.([])
    {:ok, kept, 0} = DateTime.from_iso8601(kept)
    [key_file] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))

    expected =
      "This name's earlier pairing was cancelled; its key is kept until #{Calendar.strftime(kept, "%Y-%m-%d %H:%M UTC")} in case an agent was made from its link. Use another name, or --cancel --force to stop keeping it (the key file stays at #{key_file})."

    # setup NAME with other details, then --cancel again: the same words.
    assert {:error, {:cancelled_kept, _, ^key_file} = reason} =
             AtMcp.AccountSetup.execute(other, pairing: fakes())

    assert AtMcp.AccountSetup.said(reason) == expected
    refute AtMcp.AccountSetup.said(reason) =~ "`"

    assert {:error, {:cancelled_kept, _, ^key_file} = reason} = cancel.([])
    assert AtMcp.AccountSetup.said(reason) == expected

    # --force stops keeping it there; the key file stays, and the name is free.
    assert {:ok, %{stopped: "scout", key_file: ^key_file}} = cancel.(["--force"])
    assert File.exists?(key_file)

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(other ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    # --force alone is a mistake, said so.
    assert {:error, :force_without_cancel = reason} =
             AtMcp.AccountSetup.execute(args ++ ["--force"], pairing: fakes())

    assert AtMcp.AccountSetup.said(reason) =~ "--force goes with --cancel"
  end

  # A setup run while the PDS can't be reached stops before making a key:
  # the record it just wrote goes with it, so the next run, the PDS back,
  # starts cleanly. An older pairing under the name stays untouched.
  test "a setup refused before its key is made leaves no record; the rerun starts cleanly", %{
    path: path
  } do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    keys = AtMcp.Spaces.keys_dir()
    base = fakes()

    unreachable = %{
      base
      | get_json: fn
          @service <> "/xrpc/com.atproto.server.describeServer" -> {:error, :econnrefused}
          url -> base.get_json.(url)
        end
    }

    assert {:error, :unreadable_server} = AtMcp.AccountSetup.execute(args, pairing: unreachable)
    assert Path.wildcard(Path.join(keys, "pairing-*")) == []
    assert Path.wildcard(Path.join(keys, "login-pending-*")) == []

    # The PDS back: the same command runs through, with no word of a record.
    assert {:ok, %{account: %{"did" => @agent}}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes())

    # An older pairing, resumed while the PDS can't be reached: kept whole.
    {:ok, _} = AtMcp.AccountConfig.remove(path, "scout")

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    [record] = Path.wildcard(Path.join(keys, "pairing-*"))
    [key] = Path.wildcard(Path.join(keys, "login-pending-*"))
    before = File.read!(record)

    assert {:error, :unreadable_server} = AtMcp.AccountSetup.execute(args, pairing: unreachable)
    assert File.read!(record) == before
    assert File.exists?(key)
  end

  # A record left by a setup that stopped before its key was made (no key
  # file, no link printed): forgotten, said, and started over; never read
  # as a permissions problem.
  test "a record whose key was never made reads as a setup that never finished", %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    {:ok, pending} =
      AtMcp.Pairing.Pending.start("scout", %{
        "kind" => "setup",
        "principal" => @principal,
        "handle" => nil,
        "service" => @service
      })

    refute File.exists?(pending["key_file"])
    drain()

    assert {:ok, %{account: %{"did" => @agent}}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes())

    assert Enum.any?(
             drain(),
             &match?({:said, "The earlier setup for this name never finished" <> _}, &1)
           )

    refute AtMcp.AccountSetup.said(:pairing_state_unreadable) =~ "permission"
  end

  # A record whose key file is missing though a link was printed: an agent
  # may exist with that key, so nothing starts over. It says the path and
  # what to do; --cancel then clears it.
  test "a record whose key went missing after a link says so, with its path, and doesn't start over",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    [key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    File.rm!(key)

    assert {:error, {:pairing_key_missing, ^key} = reason} =
             AtMcp.AccountSetup.execute(args, pairing: fakes(known_after: 0))

    said = AtMcp.AccountSetup.said(reason)
    assert said =~ key
    assert said =~ "Put the file back"
    assert said =~ "--cancel"
    refute said =~ "permission"
    assert File.exists?(record)
    assert {:ok, []} = AtMcp.AccountConfig.load(path)

    assert {:ok, %{cancelled: "scout", key_file_missing: ^key, next: next} = cancelled} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes(known_after: 1_000)
             )

    # Nothing was discarded by at_mcp: the key was missing already.
    refute Map.has_key?(cancelled, :key_discarded)
    assert next =~ "was already missing before this cancel"
    refute File.exists?(record)

    assert {:ok, %{account: %{"did" => @agent}}} =
             AtMcp.AccountSetup.execute(args, pairing: fakes())
  end

  # Only a key file that is certainly not there (ENOENT) counts as missing.
  # Something else at its path, or an error reading it, decides nothing:
  # record and key stay, and the answer names the path and what it is.
  test "a key path that holds a directory, or can't be read, fails closed", %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    cancel = fn ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"], pairing: fakes())
    end

    # Never published (no link): a directory where the key goes isn't "a
    # setup that never finished", and nothing starts over.
    {:ok, pending} =
      AtMcp.Pairing.Pending.start("scout", %{
        "kind" => "setup",
        "principal" => @principal,
        "handle" => nil,
        "service" => @service
      })

    key = pending["key_file"]
    File.mkdir_p!(key)

    for run <- [fn -> AtMcp.AccountSetup.execute(args, pairing: fakes()) end, cancel] do
      assert {:error, {:pairing_key_unusable, ^key, why} = reason} = run.()
      assert why =~ "directory"
      assert AtMcp.AccountSetup.said(reason) =~ key
      assert File.exists?(record) and File.dir?(key)
    end

    # An I/O error reading the key: the same, by its type.
    File.rm_rf!(key)
    File.write!(key, ~s({"kty":"EC"}))

    Application.put_env(:at_mcp, :pairing_file_stat, fn
      ^key -> {:error, :eio}
      other -> File.stat(other)
    end)

    on_exit(fn -> Application.delete_env(:at_mcp, :pairing_file_stat) end)

    for run <- [fn -> AtMcp.AccountSetup.execute(args, pairing: fakes()) end, cancel] do
      assert {:error, {:pairing_key_unusable, ^key, why}} = run.()
      assert why =~ "eio"
      assert File.exists?(record) and File.exists?(key)
    end
  end

  # A printed link and a key folder that can't be read: --cancel keeps the
  # record and the key, and says why by its type; never "discarded".
  test "--cancel of a published pairing whose key can't be read keeps everything", %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    [key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))

    Application.put_env(:at_mcp, :pairing_file_stat, fn
      ^key -> {:error, :eacces}
      other -> File.stat(other)
    end)

    on_exit(fn -> Application.delete_env(:at_mcp, :pairing_file_stat) end)

    assert {:error, {:pairing_state_denied, ^key} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    assert AtMcp.AccountSetup.said(reason) =~ "permission denied"
    assert File.exists?(record) and File.exists?(key)
  end

  # An unpublished pairing with its key: a cancel is "discarded" only once
  # both unlinks worked; one that fails is said, with what is left where.
  test "--cancel of an unpublished pairing whose unlink fails says what is left", %{path: path} do
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    cancel = fn ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"], pairing: fakes())
    end

    start = fn ->
      {:ok, pending} =
        AtMcp.Pairing.Pending.start("scout", %{
          "kind" => "setup",
          "principal" => @principal,
          "handle" => nil,
          "service" => @service
        })

      File.write!(pending["key_file"], ~s({"kty":"EC"}))
      pending["key_file"]
    end

    on_exit(fn -> Application.delete_env(:at_mcp, :pairing_file_rm) end)

    # The record won't go: nothing is removed, not even the key.
    key = start.()

    Application.put_env(:at_mcp, :pairing_file_rm, fn
      ^record -> {:error, :ebusy}
      other -> File.rm(other)
    end)

    assert {:error, {:pairing_record_left, ^record, _}} = cancel.()
    assert File.exists?(record) and File.exists?(key)

    # The key won't go: said, with its path, and not a finished cancel.
    Application.put_env(:at_mcp, :pairing_file_rm, fn
      ^key -> {:error, :ebusy}
      other -> File.rm(other)
    end)

    assert {:error, {:pairing_key_left, ^key, why} = reason} = cancel.()
    assert why =~ "ebusy"
    assert AtMcp.AccountSetup.said(reason) =~ key
    refute File.exists?(record)
    assert File.exists?(key)

    # Both go: discarded.
    Application.delete_env(:at_mcp, :pairing_file_rm)
    File.rm!(key)
    key = start.()
    assert {:ok, %{key_discarded: true}} = cancel.()
    refute File.exists?(record) or File.exists?(key)
  end

  # A published pairing (a link printed) whose key path is a directory or
  # gives an I/O error: --cancel keeps everything and says why.
  test "--cancel of a published pairing whose key path is a directory or gives EIO keeps everything",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    cancel = fn ->
      AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"], pairing: fakes())
    end

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    [key] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    before = File.read!(record)
    assert %{"link_at" => at} = Jason.decode!(before)
    assert is_integer(at)

    # A directory where the key was.
    body = File.read!(key)
    File.rm!(key)
    File.mkdir_p!(key)

    assert {:error, {:pairing_key_unusable, ^key, why}} = cancel.()
    assert why =~ "directory"
    assert File.read!(record) == before and File.dir?(key)

    # The key back, and an I/O error reading it.
    File.rm_rf!(key)
    File.write!(key, body)

    Application.put_env(:at_mcp, :pairing_file_stat, fn
      ^key -> {:error, :eio}
      other -> File.stat(other)
    end)

    on_exit(fn -> Application.delete_env(:at_mcp, :pairing_file_stat) end)

    assert {:error, {:pairing_key_unusable, ^key, why}} = cancel.()
    assert why =~ "eio"
    assert File.read!(record) == before and File.read!(key) == body
  end

  # A record that couldn't be removed is said so, with its path: never a
  # cancel that didn't happen, nor a start-over that would come round again.
  test "a record that can't be removed is said, in the start-over and the cancel paths", %{
    path: path
  } do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    {:ok, _} =
      AtMcp.Pairing.Pending.start("scout", %{
        "kind" => "setup",
        "principal" => @principal,
        "handle" => nil,
        "service" => @service
      })

    Application.put_env(:at_mcp, :pairing_file_rm, fn
      ^record -> {:error, :ebusy}
      other -> File.rm(other)
    end)

    on_exit(fn -> Application.delete_env(:at_mcp, :pairing_file_rm) end)

    # Start over: refused, once, with the path.
    assert {:error, {:pairing_record_left, ^record, why} = reason} =
             AtMcp.AccountSetup.execute(args, pairing: fakes())

    assert why =~ "ebusy"
    assert AtMcp.AccountSetup.said(reason) =~ record
    assert File.exists?(record)

    # Cancel: not said cancelled.
    assert {:error, {:pairing_record_left, ^record, _}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    assert File.exists?(record)

    # A key gone after a link, cancelled: the same.
    File.write!(
      record,
      File.read!(record) |> Jason.decode!() |> Map.put("link_at", 1) |> Jason.encode!()
    )

    assert {:error, {:pairing_record_left, ^record, _}} =
             AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel"],
               pairing: fakes()
             )

    assert File.exists?(record)
  end

  # Can't be checked from here: --force stops the pairing and leaves the key
  # file where it is, never discarded, saying where.
  test "--cancel --force stops a pairing whose agent can't be checked, and keeps its key file",
       %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    [key_file] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    unreachable = fakes(known_after: 1_000, login_error: "server_error")

    cancel =
      &AtMcp.AccountSetup.execute(["--file", path, "setup", "scout", "--cancel" | &1],
        pairing: unreachable
      )

    assert {:error, :agent_unknown} = cancel.([])

    assert {:ok, %{stopped: "scout", key_file: ^key_file, next: next}} = cancel.(["--force"])

    assert next ==
             "The pairing is stopped. Its key is kept in #{key_file} in case the agent was created; remove it yourself once you're sure."

    assert File.exists?(key_file)
    refute File.exists?(Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json"))
    assert AtMcp.Pairing.Pending.cancelled?("scout", key_file)
    assert {:error, :no_pending_pairing} = cancel.(["--force"])
    # Nothing that looks later discards it either.
    assert AtMcp.Pairing.Pending.load("scout") == :none
    assert File.exists?(key_file)
  end

  # A pairing another command holds: said as that, not as a folder problem.
  test "a pairing another command holds is said as busy", %{path: path} do
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    assert {:error, :pairing_unsettled} =
             AtMcp.AccountSetup.execute(args ++ ["--wait-minutes", "1"],
               pairing: fakes(known_after: 1_000)
             )

    [key_file] = Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "login-pending-*"))
    Application.put_env(:at_mcp, :pairing_lock_wait_ms, 100)
    on_exit(fn -> Application.delete_env(:at_mcp, :pairing_lock_wait_ms) end)
    test = self()

    holder =
      spawn(fn ->
        AtMcp.Pairing.Pending.commit("scout", key_file, fn ->
          send(test, :holding)

          receive do
            :release -> {:error, :released}
          end
        end)
      end)

    assert_receive :holding

    assert {:error, :pairing_busy = reason} = AtMcp.Pairing.Pending.cancel("scout")

    assert AtMcp.AccountSetup.said(reason) ==
             "Another at_mcp-accounts command is working on this pairing. Try again."

    send(holder, :release)
  end

  # A link is made under the pairing's lock and recorded before it is shown.
  # A cancel while its proof is being made waits for it, and keeps the key
  # for that link; a pairing cancelled first, or whose record can't be
  # written, shows no link at all.
  test "a cancel during a link's proof waits for it; a cancelled or unwritable pairing shows no link",
       %{path: path} do
    test = self()
    base = fakes(known_after: 1_000)
    args = ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service]

    slow_prove = fn
      "key.prove", params ->
        # The cancel starts while this proof is in flight.
        canceller =
          Task.async(fn ->
            cancelled = AtMcp.Pairing.Pending.cancel("scout")
            send(test, :cancel_answered)
            cancelled
          end)

        send(test, {:canceller, canceller})
        Process.sleep(300)
        refute Task.yield(canceller, 0)
        base.helper.("key.prove", params)

      method, params ->
        base.helper.(method, params)
    end

    assert {:error, {:pairing_cancelled, until}} =
             AtMcp.AccountSetup.execute(args, pairing: %{base | helper: slow_prove})

    assert_received {:canceller, canceller}
    assert {:ok, {:kept, ^until, link_until}} = Task.await(canceller)
    # That link was recorded before the cancel, which says when it stops.
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")
    %{"link_at" => link_at} = File.read!(record) |> Jason.decode!()
    assert link_until == link_at + 300

    # Shown under the lock: the link came out before the cancel answered,
    # and none after.
    msgs = drain()
    shown = Enum.find_index(msgs, &match?({:said, "https://" <> _}, &1))
    answered = Enum.find_index(msgs, &(&1 == :cancel_answered))
    assert is_integer(shown) and is_integer(answered) and shown < answered
    assert Enum.count(msgs, &match?({:said, "https://" <> _}, &1)) == 1

    # Cancelled before any link: none is made or shown.
    AtMcp.Pairing.Pending.discard("scout")

    assert {:ok, pending} =
             AtMcp.Pairing.Pending.start("scout", %{"kind" => "setup", "service" => @service})

    File.write!(pending["key_file"], ~s({"kty":"EC"}))

    assert {:ok, {:discarded, nil}} = AtMcp.Pairing.Pending.cancel("scout")
    minted = :counters.new(1, [])

    assert {:error, :pairing_cancelled} =
             AtMcp.Pairing.Pending.link("scout", pending["key_file"], fn ->
               :counters.add(minted, 1, 1)
               {:ok, "proof"}
             end)

    assert :counters.get(minted, 1) == 0

    # A record that can't be written: no link.
    deps = %{
      base
      | helper: fn
          "key.prove", params ->
            # The record's place taken by a directory: its write fails.
            File.rm!(record)
            File.mkdir_p!(Path.join(record, "x"))
            base.helper.("key.prove", params)

          method, params ->
            base.helper.(method, params)
        end
    }

    drain()

    assert {:error, :pairing_state_unwritable} = AtMcp.AccountSetup.execute(args, pairing: deps)
    File.rm_rf!(record)
    refute Enum.any?(drain(), &match?({:said, "https://" <> _}, &1))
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

    assert {:ok, %{account: account, key_file: key_file, fingerprint: fp, next: next}} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout", "--did", @agent],
               pairing: %{base | get_json: get_json}
             )

    # Only a saved account that had no key is pointed at own-key.
    refute next =~ "approved by your principal"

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

  # A saved account with no login key (an app password's): repair pairs its
  # first key and saves it as the account's key_file, keeping the rest.
  test "repair gives a saved account with no login key its first one", %{path: path} do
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

    {:ok, _} =
      AtMcp.AccountConfig.add(path, %{
        "id" => "scout",
        "did" => @agent,
        "handle" => "scout.example",
        "password" => "fixture-password",
        "service" => @service
      })

    # Its DID under a new name points at the saved one.
    assert {:error, {:saved_as, "scout"} = saved_as} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "other", "--did", @agent],
               pairing: %{base | get_json: get_json}
             )

    assert AtMcp.AccountSetup.said(saved_as) =~ "Run repair scout"

    assert {:ok, %{account: account, key_file: key_file, next: next}} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout"],
               pairing: %{base | get_json: get_json}
             )

    # A key its principal approved: how the account's own root replaces it.
    assert next =~ "This key was approved by your principal."

    assert next =~
             "run at_mcp-accounts own-key scout to replace it with a key under your own root"

    assert account["did"] == @agent
    assert key_file == AtMcp.Spaces.key_path(@agent)
    assert File.exists?(key_file)
    assert_received {:proved, %{lxm: "town.delve.agent.enrollKey", sub: @agent}}

    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["key_file"] == key_file
    assert saved["password"] == "fixture-password"
    assert saved["id"] == "scout"
  end

  # A keyless entry's first key is placed as a new file, never over another
  # key already at its path; and only the key is added to the entry as it is
  # when the pairing ends, so a change made while it waited stays.
  test "a keyless repair never places its key over another, and keeps what changed while it waited",
       %{path: path} do
    base = fakes()

    plc_doc = %{
      "alsoKnownAs" => ["at://scout.example", "https://ident.link/agent-of/" <> @principal],
      "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => @service}]
    }

    entry = %{
      "id" => "scout",
      "did" => @agent,
      "handle" => "scout.example",
      "password" => "old-password",
      "service" => @service
    }

    {:ok, _} = AtMcp.AccountConfig.add(path, entry)

    # Another key at the agent's key path: refused, left alone, nothing saved.
    target = AtMcp.Spaces.key_path(@agent)
    File.write!(target, "another key")

    get_json = fn
      @plc <> "/" <> @agent -> {:ok, plc_doc}
      url -> base.get_json.(url)
    end

    assert {:error, {:key_target_exists, _, _}} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout"],
               pairing: %{base | get_json: get_json}
             )

    assert File.read!(target) == "another key"
    {:ok, [unchanged]} = AtMcp.AccountConfig.load(path)
    refute Map.has_key?(unchanged, "key_file")

    # The pending pairing is resumed below; the stray key moves aside.
    File.rm!(target)

    # The password changes while the pairing waits: the new one stays.
    get_json = fn
      @plc <> "/" <> @agent ->
        {:ok, [current]} = AtMcp.AccountConfig.load(path)

        {:ok, _} =
          AtMcp.AccountConfig.update(path, "scout", Map.put(current, "password", "new-password"))

        {:ok, plc_doc}

      url ->
        base.get_json.(url)
    end

    assert {:ok, %{key_file: ^target}} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout"],
               pairing: %{base | get_json: get_json}
             )

    {:ok, [saved]} = AtMcp.AccountConfig.load(path)
    assert saved["key_file"] == target
    assert saved["password"] == "new-password"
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

  test "repair binds the proof to the agent's DID and the confirmed principal, then places the first key",
       %{path: path} do
    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service],
        pairing: fakes()
      )

    key_file = AtMcp.Spaces.key_path(@agent)
    keyless(path, "scout", key_file)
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
    assert File.exists?(key_file)
  end

  # The PDS's B2 release: a principal never replaces an agent's
  # key; the PDS answers MethodNotImplemented. So an account saved with a key
  # is refused before a key is made or a link shown, and pointed at own-key.
  # A repair begun before the upgrade (or cancelled with its key kept) for
  # an account with a key is still taken up: a key its principal enrolled
  # then is put in place, as the cancel's own words promise.
  test "a repair already pending for a keyed account is taken up, not refused", %{path: path} do
    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service],
        pairing: fakes()
      )

    {:ok, [%{"key_file" => key_file}]} = AtMcp.AccountConfig.load(path)
    before = File.read!(key_file)

    {:ok, pending} =
      AtMcp.Pairing.Pending.start("scout", %{
        "kind" => "repair",
        "did" => @agent,
        "service" => @service
      })

    # Its key made and a link shown, as a repair that waited had.
    File.write!(pending["key_file"], "pending-key")
    drain()

    assert {:ok, %{key_file: ^key_file}} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout"], pairing: fakes())

    refute File.read!(key_file) == before
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*")) == []
  end

  test "repair of an account saved with a key is refused up front, and says own-key",
       %{path: path} do
    {:ok, _} =
      AtMcp.AccountSetup.execute(
        ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service],
        pairing: fakes()
      )

    {:ok, [%{"key_file" => key_file}]} = AtMcp.AccountConfig.load(path)
    before = File.read!(key_file)
    drain()

    assert {:error, {:principal_rekey_retired, "scout"} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout"], pairing: fakes())

    assert drain() == []
    assert File.read!(key_file) == before
    assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "pairing-*")) == []

    said = AtMcp.AccountSetup.said(reason)
    assert said =~ "Nothing was sent: scout already has a login key"
    assert said =~ "a principal no longer replaces its agent's key"
    assert said =~ "at_mcp-accounts own-key scout"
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

    assert {:said, "Key code: " <> code} =
             Enum.find(msgs, &match?({:said, "Key" <> _}, &1))

    assert code =~ "Enter this code on the page: it tells the principal the link is for this key."

    keyless(path, "scout", AtMcp.Spaces.key_path(@agent))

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

  test "a 429 from the PDS backs off, 60 s doubling to 5 minutes, then polling goes on every minute" do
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
    assert sleeps == [60_000, 120_000, 240_000, 300_000, 60_000]

    assert Enum.any?(
             msgs,
             &match?(
               {:said, "The PDS is limiting sign-ins from this address: retry after " <> _},
               &1
             )
           )
  end

  describe "setup in one command" do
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

    defp setup_args(path, extra),
      do:
        ["--file", path, "setup", "scout", "--principal", @principal, "--service", @service] ++
          extra

    test "--wake saves the wake command, applies the file to the running service, and prints the connection",
         %{path: path} do
      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 setup_args(path, ["--wake", "run-agent --inbox scout", "--scope", "manage"]),
                 [pairing: fakes()] ++
                   service(
                     {~s({"ok":true,"accounts":[{"id":"scout","status":"ready"}],"unchanged":[],"dids":{"scout":"#{@agent}"}}\n),
                      0}
                   )
               )

      assert_received {:rpc, "/opt/at_mcp/bin/at_mcp", "AtMcp.CLI.account(\"reload\"" <> _}
      assert result.applied
      assert result.wake == "command"
      {:ok, [saved]} = AtMcp.AccountConfig.load(path)
      assert saved["wake"] == %{"command" => "run-agent --inbox scout"}

      # What `connection scout --scope manage` prints.
      assert %{type: "http", url: "http://127.0.0.1:" <> _, headers: headers} = result.mcp
      assert Enum.any?(headers, &match?(%{name: "authorization", value: "Bearer " <> _}, &1))

      # The grant isn't printed: the full entry is in a 0600 file.
      %{
        "mcpServers" => %{
          "at_mcp-scout" => %{"headers" => %{"authorization" => "Bearer " <> token}}
        }
      } =
        Jason.decode!(File.read!(result.mcp_file))

      refute Jason.encode!(result) =~ token
      assert Bitwise.band(File.stat!(result.mcp_file).mode, 0o777) == 0o600

      assert %{scope: :manage, expires_in_days: 90, id: setup_grant} = result.grant
      assert is_binary(setup_grant)
      assert result.service_configuration == %{AT_MCP_ACCOUNTS_FILE: path}

      assert {:ok, [%{scope: :manage, account: "scout"}]} =
               AtMcp.Grants.list(path: AtMcp.Grants.path_for(path))

      refute Map.has_key?(result, :left)
      assert result.next =~ "Set up."

      # The agent, now set up, is told its principal's backup key.
      assert result.note_for_agent ==
               "Your principal holds a backup key over this account's identity record, ranked above this server's key and below this server's operators' key. While it's your principal, it can change anything in that record (handle, 'agent of', even where the account is hosted) and undo identity changes made here within 72 hours. Only this server's operators can reverse its changes. When it stops being your principal its key is removed, though for 72 hours after that it could still undo the removal. If you hold your password, `own-key` gives you your own key."
    end

    test "a service that reloads another accounts file isn't said to have applied this one",
         %{path: path} do
      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 setup_args(path, []),
                 [pairing: fakes()] ++
                   service({~s({"ok":true,"accounts":[],"unchanged":["other"]}\n), 0})
               )

      refute result.applied
      assert result.applied_note =~ "reads another accounts file"

      assert result.left == [
               "restart the service with AT_MCP_ACCOUNTS_FILE=#{path}",
               "at_mcp-accounts reload"
             ]
    end

    test "a namesake in another file, with another DID, isn't this account", %{path: path} do
      answer =
        ~s({"ok":true,"accounts":[],"unchanged":["scout"],"dids":{"scout":"did:plc:someoneelsexxxxxxxxxxxx"}}\n)

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 setup_args(path, []),
                 [pairing: fakes()] ++ service({answer, 0})
               )

      refute result.applied
      assert result.applied_note =~ "reads another accounts file"
      assert "restart the service with AT_MCP_ACCOUNTS_FILE=#{path}" in result.left
    end

    test "a reload of this file whose account didn't start says why, not that it's another file",
         %{path: path} do
      answer =
        ~s({"ok":false,"accounts":[{"id":"scout","status":"unavailable","reason":"rate_limited","retry_after_s":30,"retried":true,"message":"The PDS is limiting sign-ins from this address: retry after 30 s. at_mcp tries it again by itself."}],"unchanged":[],"dids":{"scout":"#{@agent}"}}\n)

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 setup_args(path, []),
                 [pairing: fakes()] ++ service({answer, 0})
               )

      refute result.applied
      assert result.status == "unavailable"
      assert result.reason == "rate_limited"
      assert result.applied_note =~ "didn't start: The PDS is limiting sign-ins"
      assert result.applied_note =~ "tries it again by itself"
      refute inspect(result) =~ "another accounts file"
      # at_mcp tries it again by itself: nothing for the operator to run.
      refute Map.has_key?(result, :left)
      assert result.next =~ "hasn't started yet"
      refute result.next =~ "Set up."
    end

    test "a step that doesn't take effect keeps the account and says exactly what is left",
         %{path: path} do
      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 setup_args(path, ["--wake", "run-agent 'scout'", "--transport", "stdio"]),
                 [pairing: fakes()] ++ service({"nodedown", 1})
               )

      {:ok, [saved]} = AtMcp.AccountConfig.load(path)
      assert saved["did"] == @agent
      assert saved["wake"] == %{"command" => "run-agent 'scout'"}
      refute result.applied
      assert result.applied_note =~ "No running service answered"
      assert result.left == ["at_mcp-accounts reload"]
      assert result.next =~ "What is left, in order: at_mcp-accounts reload"
      # The stdio connection, as `connection scout --transport stdio` prints it.
      assert result.mcp.command == "/opt/at_mcp/bin/at_mcp-connect"
    end

    test "without --wake the wake is left as it is; without a release, reload is what is left",
         %{path: path} do
      assert {:ok, result} =
               AtMcp.AccountSetup.execute(setup_args(path, []),
                 pairing: fakes(),
                 release_root: nil
               )

      {:ok, [saved]} = AtMcp.AccountConfig.load(path)
      refute Map.has_key?(saved, "wake")
      assert result.wake =~ "unchanged"
      refute result.applied
      assert result.left == ["at_mcp-accounts reload"]
      assert is_map(result.mcp)
    end

    test "connection flags are checked before any key or link is made", %{path: path} do
      for extra <- [
            ["--scope", "admin"],
            ["--format", "xml"],
            ["--transport", "ftp"],
            ["--wake", ""]
          ] do
        assert {:error, _} =
                 AtMcp.AccountSetup.execute(setup_args(path, extra), pairing: fakes())

        refute_received {:said, _}
      end

      assert Path.wildcard(Path.join(AtMcp.Spaces.keys_dir(), "*")) == []
    end

    test "the commands left name the account, its file and the flags given, quoted for a shell",
         %{path: path} do
      # A grants file that can't be written: the connection is what is left.
      File.mkdir_p!(AtMcp.Grants.path_for(path))

      assert {:ok, result} =
               AtMcp.AccountSetup.execute(
                 setup_args(path, ["--scope", "manage"]),
                 [pairing: fakes()] ++
                   service(
                     {~s({"ok":true,"accounts":[],"unchanged":["scout"],"dids":{"scout":"#{@agent}"}}\n),
                      0}
                   )
               )

      assert result.applied
      assert %{error: _} = result.connection
      assert result.left == ["at_mcp-accounts connection scout --scope manage --file #{path}"]
    end
  end

  test "the link is on the configured web origin (AT_MCP_WEB_ORIGIN)", %{path: path} do
    previous = Application.get_env(:at_mcp, :web_origin)
    Application.put_env(:at_mcp, :web_origin, "https://staging.web.example/")
    on_exit(fn -> restore(:web_origin, previous) end)

    assert {:ok, _} =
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
               pairing: fakes()
             )

    links = for {:said, "https://" <> _ = link} <- drain(), do: link
    assert [_ | _] = links
    assert Enum.all?(links, &String.starts_with?(&1, "https://staging.web.example/agents/new#"))
  end

  defp drain(acc \\ []) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
