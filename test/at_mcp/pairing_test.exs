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
         %{
           "alsoKnownAs" => ["at://scout.example", "https://ident.link/agent-of/" <> @principal],
           "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => @service}]
         }}

      @plc <> "/did:plc:other" ->
        {:ok, %{"service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => @service}]}}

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

  defp repair_opts,
    do: %{
      did: @agent,
      principal: @principal,
      service: @service,
      key_file: Path.join(AtMcp.Spaces.keys_dir(), "k.json"),
      scope: "atproto",
      web_origin: "https://web.example",
      wait_ms: 30 * 60_000
    }

  # A wait no PDS would mean (a reset time read as seconds) can't hold a
  # setup past its deadline: each wait is at most the PDS's 5-minute window.
  test "a limited sign-in with an absurd wait still ends at the repair's deadline" do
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

    opts = %{repair_opts() | wait_ms: 20 * 60_000}

    assert {:error, :pairing_timeout} =
             AtMcp.Pairing.repair(opts, %{base | helper: helper})

    assert base.now_ms.() <= 20 * 60_000 + 60_000

    assert_received {:said,
                     "The PDS is limiting sign-ins from this address: retry after 86400 s. Still waiting."}
  end

  # The day's 300 used up: the PDS's wait is hours. setup says that wait,
  # not its own next look (at most 5 minutes), and keeps waiting.
  test "a held sign-in says the PDS's own wait, not repair's next look" do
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

    opts = %{repair_opts() | wait_ms: 10 * 60_000}
    assert {:error, :pairing_timeout} = AtMcp.Pairing.repair(opts, %{base | helper: helper})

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
             AtMcp.Pairing.repair(%{repair_opts() | wait_ms: 11 * 60_000}, deps)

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
             AtMcp.Pairing.repair(repair_opts(), %{base | helper: helper, get_json: get_json})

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
             AtMcp.Pairing.repair(repair_opts(), %{base | helper: helper, get_json: get_json})

    assert_received {:said,
                     "at_mcp has sent as many key sign-ins today as it allows itself, to stay under the PDS's daily limit: retry after 112 s. Still waiting."}

    assert base.now_ms.() - started >= 112_000
  end

  test "a link is replaced every 4 minutes while repair waits" do
    deps = fakes(known_after: 25)

    assert {:ok, _} =
             AtMcp.Pairing.repair(
               %{
                 did: @agent,
                 principal: @principal,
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

  # Discarded only when the record says, under the lock, that it is this
  # pairing's and never printed a link.
  test "discard keeps a pairing that printed a link, or isn't its own" do
    {:ok, pending} =
      AtMcp.Pairing.Pending.start("scout", %{"kind" => "repair", "service" => @service})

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

  # Past its time the pairing is forgotten; its key goes only when the record
  # shows that no link was printed, since an agent may have been made from one.
  test "an expired pairing's key stays once a link was printed, or when that isn't on record" do
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")
    old = System.os_time(:second) - 8 * 86_400

    for {change, stays?} <- [
          {&Map.merge(&1, %{"started_at" => old, "link_at" => old}), true},
          {&(&1 |> Map.put("started_at", old) |> Map.delete("link_at")), true},
          {&Map.merge(&1, %{"link_at" => old, "cancelled_until" => old + 300}), true},
          {&Map.put(&1, "started_at", old), false}
        ] do
      {:ok, pending} =
        AtMcp.Pairing.Pending.start("scout", %{"kind" => "repair", "service" => @service})

      key = pending["key_file"]
      File.write!(key, ~s({"kty":"EC"}))
      File.write!(record, pending |> change.() |> Jason.encode!())

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert AtMcp.Pairing.Pending.load("scout") == :none
        end)

      refute File.exists?(record)
      assert File.exists?(key) == stays?
      assert log =~ key == stays?
    end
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
      AtMcp.Pairing.Pending.start("scout", %{"kind" => "repair", "service" => @service})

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

  # An unpublished pairing with its key: a cancel is "discarded" only once
  # both unlinks worked; one that fails is said, with what is left where.
  test "--cancel of an unpublished pairing whose unlink fails says what is left", %{path: path} do
    record = Path.join(AtMcp.Spaces.keys_dir(), "pairing-scout.json")

    cancel = fn ->
      AtMcp.AccountSetup.execute(["--file", path, "repair", "scout", "--cancel"],
        pairing: fakes()
      )
    end

    start = fn ->
      {:ok, pending} =
        AtMcp.Pairing.Pending.start("scout", %{
          "kind" => "repair",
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

  test "the key fingerprint is the one the web page computes from the link's key" do
    # SHA-256 of the did:key's UTF-8, base32 (RFC 4648, no padding), first 8, as XXXX-XXXX.
    key = "did:key:zDnaeVRuQyji7mCyNohpPwZ5TK54U1"

    <<a::binary-size(4), b::binary-size(4), _::binary>> =
      Base.encode32(:crypto.hash(:sha256, key))

    assert AtMcp.Pairing.fingerprint(key) == a <> "-" <> b
    # The same value JavaScript gets (WebCrypto SHA-256, then base32): pinned.
    assert AtMcp.Pairing.fingerprint(key) == "JLHC-WPLV"
  end

  test "a preview that names an account stops repair at once" do
    assert {:error, {:before_link, %Failure{detail: "preview_mismatch"}}} =
             AtMcp.Pairing.repair(
               %{
                 did: @agent,
                 principal: @principal,
                 service: @service,
                 key_file: Path.join(AtMcp.Spaces.keys_dir(), "k2.json"),
                 scope: "atproto",
                 web_origin: "https://web.example"
               },
               fakes(login_error: "preview_mismatch")
             )

    assert length(for({:login, _} <- drain(), do: 1)) == 1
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
             AtMcp.Pairing.repair(
               %{
                 did: @agent,
                 principal: "far.elsewhere",
                 service: @service,
                 key_file: Path.join(AtMcp.Spaces.keys_dir(), "k3.json"),
                 scope: "atproto",
                 web_origin: "https://web.example"
               },
               %{base | get_json: get_json}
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

  defp drain(acc \\ []) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Retired with the agent model: a principal no longer enrolls a key for
  # its agent (enrollKey), so `repair` makes and sends nothing and says what
  # replaced it; `--cancel` still forgets a pairing an earlier release left.
  test "repair is retired: it makes nothing, and names start_agent and request-key", %{path: path} do
    assert {:error, {:repair_retired, "scout"} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "repair", "scout"],
               pairing: %{
                 helper: fn _, _ -> flunk("no helper call") end,
                 get_json: fn _ -> flunk("no lookup") end
               }
             )

    said = AtMcp.AccountSetup.message_for(reason)
    assert said =~ "repair is retired"
    assert said =~ "start_agent"
    assert said =~ "request-key scout"
    refute said =~ "--code"
    refute File.exists?(Path.join(Path.dirname(path), "pairing-scout.json"))
  end
end
