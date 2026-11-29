defmodule AtMcp.WakeTest do
  @moduledoc """
  Waking an account's agent (`AtMcp.Wake`): which notifications wake it, at
  most one wake an interval with what arrived meanwhile batched, a failed
  wake's batch carried into the next, the command given the batch on stdin,
  the POST signed with the account's secret, and the secret never logged.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias AtMcp.Wake

  defp event(did, reason, n),
    do: %{
      source: :notifications,
      matched_did: did,
      reason: reason,
      uri: "at://did:plc:friend/app.bsky.feed.post/#{n}",
      author: %{did: "did:plc:friend"},
      indexed_at: "2026-11-28T10:0#{n}:00.000Z"
    }

  # A wake process of the test's own, whose hook reports each batch here.
  defp start_wake(ctx_opts) do
    test = self()

    hook = fn did -> {:test, did} end

    run = fn {:test, _did}, payload ->
      send(test, {:woke, payload})
      Keyword.get(ctx_opts, :result, :ok)
    end

    name = :"wake_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Wake.start_link(
        name: name,
        interval_ms: Keyword.get(ctx_opts, :interval_ms, 300),
        hook: hook,
        run: run,
        notify: fn did -> send(test, {:updated, did}) end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  test "mentions, replies, quotes and group invites wake an agent; likes, reposts and group posts don't" do
    did = "did:plc:agent"

    for reason <- ~w(mention reply quote space-mention space-reply space-invite),
        do: assert(Wake.wakes?(event(did, reason, 1)), reason)

    for reason <- ~w(like repost follow space-post),
        do: refute(Wake.wakes?(event(did, reason, 1)), reason)

    refute Wake.wakes?(%{source: :other, matched_did: did, reason: "mention"})
  end

  test "the events the poller and the stream really send wake, with their author's DID" do
    pid = start_wake(interval_ms: 60_000)

    # As AtMcp.Notifications sends it: the author's handle as a string (here
    # one that didn't resolve), its DID beside it.
    send(
      pid,
      {:at_mcp_listen,
       %{
         source: :notifications,
         kind: :inbound_notification,
         inbound?: true,
         matched_did: "did:plc:agent",
         reason: "mention",
         uri: "at://did:plc:friend/app.bsky.feed.post/1",
         author: "handle.invalid",
         author_did: "did:plc:friend",
         indexed_at: "2026-11-28T10:00:00.000Z",
         raw_text: "@agent.test are you there?"
       }}
    )

    assert_receive {:woke, %{notifications: [item]}}, 500

    assert item == %{
             reason: "mention",
             uri: "at://did:plc:friend/app.bsky.feed.post/1",
             author: "did:plc:friend",
             indexed_at: "2026-11-28T10:00:00.000Z"
           }

    # As AtMcp.Inbound sends it from the stream: the reasons it matched.
    stream = %{
      source: :inbound,
      inbound?: true,
      matched_did: "did:plc:other",
      reasons: [:mention],
      author_did: "did:plc:friend",
      uri: "at://did:plc:friend/app.bsky.feed.post/2",
      time_us: 1_795_900_000_000_000
    }

    assert Wake.wakes?(stream)
    refute Wake.wakes?(%{stream | inbound?: false})
    refute Wake.wakes?(%{stream | reasons: [:like]})
    send(pid, {:at_mcp_listen, stream})
    assert_receive {:woke, %{account: "did:plc:other", notifications: [streamed]}}, 500
    assert streamed.reason == "mention" and streamed.author == "did:plc:friend"
    assert is_binary(streamed.indexed_at)

    # Whatever an event holds, the process stays up for the next.
    send(
      pid,
      {:at_mcp_listen,
       %{source: :notifications, matched_did: "did:plc:x", reason: "reply", uri: "u", author: 7}}
    )

    assert_receive {:woke, %{account: "did:plc:x"}}, 500
    assert Process.alive?(pid)
  end

  test "a delivered wake is said in the log, at info" do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    pid = start_wake(interval_ms: 60_000)

    log =
      capture_log([level: :info], fn ->
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        assert_receive {:woke, _}, 500
        Process.sleep(50)
      end)

    assert log =~ "AtMcp wake for did:plc:agent delivered 1 notifications"
  end

  test "one wake an interval: the first at once, what arrives meanwhile in the next, duplicates once" do
    pid = start_wake(interval_ms: 300)
    did = "did:plc:agent"

    send(pid, {:at_mcp_listen, event(did, "mention", 1)})
    assert_receive {:updated, ^did}, 500
    assert_receive {:woke, %{account: ^did, count: 1, notifications: [first]}}, 500
    assert first.reason == "mention" and first.uri =~ "/1"

    # Within the interval: held, then sent together, the repeat once.
    send(pid, {:at_mcp_listen, event(did, "reply", 2)})
    send(pid, {:at_mcp_listen, event(did, "reply", 2)})
    send(pid, {:at_mcp_listen, event(did, "space-invite", 3)})
    send(pid, {:at_mcp_listen, event(did, "like", 4)})
    refute_receive {:woke, _}, 150
    assert_receive {:woke, %{count: 2, notifications: batch}}, 600
    assert Enum.map(batch, & &1.reason) == ["reply", "space-invite"]
    refute_receive {:woke, _}, 400
  end

  test "a wake that fails is logged without its secret, and its batch goes into the next one" do
    pid = start_wake(interval_ms: 200, result: {:error, {:status, 503}})
    did = "did:plc:agent"

    log =
      capture_log(fn ->
        send(pid, {:at_mcp_listen, event(did, "mention", 1)})
        assert_receive {:woke, %{count: 1}}, 500
        send(pid, {:at_mcp_listen, event(did, "reply", 2)})
        # Retried a interval later, with both.
        assert_receive {:woke, %{count: 2, notifications: batch}}, 800
        assert Enum.map(batch, & &1.reason) == ["mention", "reply"]
      end)

    assert log =~ "wake for did:plc:agent failed (the address answered 503)"
  end

  test "behind wakes that keep failing, the newest 100 wait and the next batch counts the rest" do
    test = self()
    result = :atomics.new(1, [])

    {:ok, pid} =
      Wake.start_link(
        name: :"wake_#{System.unique_integer([:positive])}",
        interval_ms: 100,
        hook: fn did -> {:test, did} end,
        run: fn _hook, payload ->
          send(test, {:woke, payload})
          if :atomics.get(result, 1) == 0, do: {:error, {:status, 503}}, else: :ok
        end,
        notify: fn _ -> :ok end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    capture_log(fn ->
      send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 0)})
      assert_receive {:woke, %{count: 1, dropped: 0}}, 500

      for n <- 1..200,
          do:
            send(
              pid,
              {:at_mcp_listen, %{event("did:plc:agent", "reply", 0) | uri: "at://x/p/#{n}"}}
            )

      # Let the next wake succeed: it says how many were let go.
      :atomics.put(result, 1, 1)
      assert_receive {:woke, %{dropped: dropped, notifications: batch}}, 1_000
      assert dropped == 101
      assert hd(batch).uri == "at://x/p/101"
      assert_receive {:woke, %{dropped: 0}}, 1_000
    end)
  end

  describe "a command's time" do
    setup do
      previous = Application.get_env(:at_mcp, :wake, [])
      Application.put_env(:at_mcp, :wake, Keyword.put(previous, :timeout_ms, 600))
      on_exit(fn -> Application.put_env(:at_mcp, :wake, previous) end)
      dir = Path.join(System.tmp_dir!(), "wake-time-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      %{
        dir: dir,
        payload: Wake.payload("did:plc:agent", [%{reason: "mention", uri: "at://x/y/1"}])
      }
    end

    test "a handler that starts its long work detached and exits has delivered the batch, and its work goes on",
         %{dir: dir, payload: payload} do
      started = System.monotonic_time(:millisecond)

      assert :ok =
               Wake.run(
                 {:command,
                  ~s(batch=$(cat\); setsid sh -c 'sleep 1; printf %s "$0" > "$1"' "$batch" "#{dir}/session" &)},
                 payload
               )

      assert System.monotonic_time(:millisecond) - started < 500

      wait_for = fn wait_for, n ->
        if File.exists?("#{dir}/session") or n == 0,
          do: :ok,
          else:
            (
              Process.sleep(100)
              wait_for.(wait_for, n - 1)
            )
      end

      wait_for.(wait_for, 30)
      assert %{"account" => "did:plc:agent"} = Jason.decode!(File.read!("#{dir}/session"))
    end

    test "a handler still running at the timeout is stopped with everything it started, and the log says to detach",
         %{dir: dir, payload: payload} do
      command = ~s(sleep 30 & echo $! > "#{dir}/child"; sleep 30)
      assert {:error, :timeout} = Wake.run({:command, command}, payload)
      child = File.read!("#{dir}/child") |> String.trim()
      Process.sleep(100)
      assert {_, 1} = System.cmd("kill", ["-0", child], stderr_to_stdout: true)

      pid = start_wake_with(fn _ -> {:command, "sleep 30"} end)

      log =
        capture_log(fn ->
          send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
          Process.sleep(1_200)
        end)

      assert log =~ "it was stopped with what it started"
      assert log =~ "setsid"
    end
  end

  test "a command is given the batch as JSON on stdin, and the account in its environment" do
    out = Path.join(System.tmp_dir!(), "wake-out-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(out) end)
    payload = Wake.payload("did:plc:agent", [%{reason: "mention", uri: "at://x/y/1"}])

    # Nothing of the service's environment is passed on but PATH, HOME, LANG
    # and what AT_MCP_WAKE_ENV names.
    System.put_env("AT_MCP_APP_PASSWORD", "app-password-for-the-test")
    System.put_env("WAKE_TEST_LISTED", "listed")
    System.put_env("WAKE_TEST_UNLISTED", "unlisted")
    previous_wake = Application.get_env(:at_mcp, :wake, [])
    Application.put_env(:at_mcp, :wake, Keyword.put(previous_wake, :env, ["WAKE_TEST_LISTED"]))

    on_exit(fn ->
      Enum.each(~w(AT_MCP_APP_PASSWORD WAKE_TEST_LISTED WAKE_TEST_UNLISTED), &System.delete_env/1)
      Application.put_env(:at_mcp, :wake, previous_wake)
    end)

    env_out = out <> ".env"
    on_exit(fn -> File.rm(env_out) end)
    assert :ok = Wake.run({:command, ~s(env > "#{env_out}")}, payload)

    names =
      File.read!(env_out)
      |> String.split("\n", trim: true)
      |> Enum.map(&hd(String.split(&1, "=", parts: 2)))

    assert "WAKE_TEST_LISTED" in names and "PATH" in names
    refute "WAKE_TEST_UNLISTED" in names
    refute "AT_MCP_APP_PASSWORD" in names

    assert :ok =
             Wake.run(
               {:command,
                ~s(cat > "#{out}"; printf '%s' "$AT_MCP_WAKE_ACCOUNT" "${AT_MCP_APP_PASSWORD:-}" >> "#{out}.who")},
               payload
             )

    on_exit(fn -> File.rm(out <> ".who") end)
    assert %{"account" => "did:plc:agent", "count" => 1} = Jason.decode!(File.read!(out))
    assert File.read!(out <> ".who") == "did:plc:agent"
    # Nothing of the batch is left behind.
    assert File.ls!(Path.join(System.tmp_dir!(), "at_mcp-wake")) == []

    assert {:error, {:exit, 3}} = Wake.run({:command, "exit 3"}, payload)
  end

  defmodule Receiver do
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    post "/wake" do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        Application.fetch_env!(:at_mcp, :wake_test_owner),
        {:posted, body, Plug.Conn.get_req_header(conn, "x-at-mcp-timestamp"),
         Plug.Conn.get_req_header(conn, "x-at-mcp-signature")}
      )

      send(Application.fetch_env!(:at_mcp, :wake_test_owner), {:headers, conn.req_headers})

      send_resp(conn, Application.get_env(:at_mcp, :wake_test_status, 204), "")
    end
  end

  test "an address is sent a POST signed with the account's secret, with a timestamp, and the secret logged nowhere" do
    {:ok, _} = Plug.Cowboy.http(Receiver, [], port: 0, ref: :wake_receiver)
    on_exit(fn -> Plug.Cowboy.shutdown(:wake_receiver) end)
    Application.put_env(:at_mcp, :wake_test_owner, self())
    on_exit(fn -> Application.delete_env(:at_mcp, :wake_test_owner) end)
    url = "http://localhost:#{:ranch.get_port(:wake_receiver)}/wake"

    secret_file =
      Path.join(System.tmp_dir!(), "wake-secret-#{System.unique_integer([:positive])}")

    File.write!(secret_file, "s3cret-for-the-test\n")
    on_exit(fn -> File.rm(secret_file) end)

    payload = Wake.payload("did:plc:agent", [%{reason: "reply", uri: "at://x/y/2"}])
    assert :ok = Wake.run({:url, url, secret_file}, payload)
    assert_receive {:posted, body, [ts], ["sha256=" <> sig]}

    # The receiver's check: HMAC-SHA256 of "<timestamp>.<body>" under the secret.
    assert sig == Wake.signature("s3cret-for-the-test", ts, body)
    # Each wake carries its own id, signed with the rest.
    assert %{"id" => id} = Jason.decode!(body)
    assert byte_size(id) >= 16
    refute Wake.payload("did:plc:agent", []).id == Wake.payload("did:plc:agent", []).id
    assert abs(String.to_integer(ts) - System.system_time(:second)) < 5

    assert %{"account" => "did:plc:agent", "notifications" => [%{"reason" => "reply"}]} =
             Jason.decode!(body)

    refute body =~ "s3cret"

    # Refused by the address: an error naming the status, never the secret.
    Application.put_env(:at_mcp, :wake_test_status, 401)
    on_exit(fn -> Application.delete_env(:at_mcp, :wake_test_status) end)
    pid = start_wake_with(fn _ -> {:url, url, secret_file} end)

    log =
      capture_log(fn ->
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        assert_receive {:posted, _, _, _}, 1_000
        Process.sleep(100)
      end)

    assert log =~ "the address answered 401"
    refute log =~ "s3cret"

    # A wake address with no secret isn't sent anything unsigned.
    assert {:error, :no_secret} = Wake.run({:url, url, nil}, payload)
    # Nor anything over plain http off this machine.
    assert {:error, :insecure_address} =
             Wake.run({:url, "http://wake.example/hook", secret_file}, payload)

    refute_receive {:posted, _, _, _}, 100
  end

  defp start_wake_with(hook) do
    name = :"wake_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Wake.start_link(name: name, interval_ms: 60_000, hook: hook, notify: fn _ -> :ok end)

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  test "an account's own wake in the accounts file takes the installation's place, and null turns it off" do
    dir = Path.join(System.tmp_dir!(), "wake-accounts-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "accounts.json")
    previous = Application.get_env(:at_mcp, :accounts_file)
    Application.put_env(:at_mcp, :accounts_file, path)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :accounts_file, previous),
        else: Application.delete_env(:at_mcp, :accounts_file)

      File.rm_rf(dir)
    end)

    previous_wake = Application.get_env(:at_mcp, :wake)
    Application.put_env(:at_mcp, :wake, command: "echo installation")
    on_exit(fn -> Application.put_env(:at_mcp, :wake, previous_wake || []) end)

    base = %{
      "id" => "waker",
      "handle" => "waker.test",
      "did" => "did:plc:waker",
      "service" => "https://pds.example",
      "password" => "app-password"
    }

    {:ok, _} = AtMcp.AccountConfig.add(path, base)
    assert Wake.hook_for("did:plc:waker") == {:command, "echo installation"}

    {:ok, _} = AtMcp.AccountConfig.set_wake(path, "waker", %{"command" => "echo own"})
    assert Wake.hook_for("did:plc:waker") == {:command, "echo own"}

    {:ok, _} =
      AtMcp.AccountConfig.set_wake(path, "waker", %{
        "url" => "https://wake.example/hook",
        "secret_file" => "/etc/at_mcp/wake-secret"
      })

    assert Wake.hook_for("did:plc:waker") ==
             {:url, "https://wake.example/hook", "/etc/at_mcp/wake-secret"}

    {:ok, _} = AtMcp.AccountConfig.set_wake(path, "waker", nil)
    assert Wake.hook_for("did:plc:waker") == nil

    # A relative secret file, or an http address off this machine, is refused.
    assert {:error, :invalid_account} =
             AtMcp.AccountConfig.set_wake(path, "waker", %{
               "url" => "http://wake.example",
               "secret_file" => "/s"
             })

    assert {:error, :invalid_account} =
             AtMcp.AccountConfig.set_wake(path, "waker", %{
               "url" => "https://wake.example",
               "secret_file" => "s"
             })
  end

  test "at_mcp-accounts wake sets an account's own wake, and refuses what isn't one" do
    dir = Path.join(System.tmp_dir!(), "wake-setup-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    path = Path.join(dir, "accounts.json")

    {:ok, _} =
      AtMcp.AccountConfig.add(path, %{
        "id" => "waker",
        "handle" => "waker.test",
        "did" => "did:plc:waker",
        "service" => "https://pds.example",
        "password" => "app-password"
      })

    run = &AtMcp.AccountSetup.execute(["wake", "waker" | &1] ++ ["--file", path])

    stored = fn ->
      AtMcp.AccountConfig.load(path) |> elem(1) |> hd() |> Map.get("wake", :unset)
    end

    assert {:ok, %{wake: "command"}} = run.(["--command", "start-agent waker"])
    assert stored.() == %{"command" => "start-agent waker"}

    assert {:ok, %{wake: "https://wake.example/hook"}} =
             run.(["--url", "https://wake.example/hook", "--secret-file", "/etc/wake-secret"])

    assert stored.() == %{
             "url" => "https://wake.example/hook",
             "secret_file" => "/etc/wake-secret"
           }

    assert {:ok, %{wake: "disabled"}} = run.(["--disable"])
    assert stored.() == nil

    # Both, or a URL without its secret, is a usage error, and changes nothing.
    assert {:error, :usage} = run.(["--command", "x", "--url", "https://wake.example"])
    assert {:error, :usage} = run.(["--url", "https://wake.example"])
    assert stored.() == nil
  end

  describe "an account's browser sign-in" do
    setup do
      dir = Path.join(System.tmp_dir!(), "wake-sign-in-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      {:ok, status} =
        Agent.start_link(fn -> %{status: "active", until: "2026-12-12T10:00:00Z"} end)

      {:ok, result} = Agent.start_link(fn -> [] end)
      %{sent: Path.join(dir, "wake-sign-ins.json"), status: status, result: result}
    end

    defp start_sign_in_wake(%{sent: sent, status: status, result: result}) do
      test = self()

      {:ok, pid} =
        Wake.start_link(
          name: :"wake_#{System.unique_integer([:positive])}",
          interval_ms: 100,
          first_sign_in_check_ms: 0,
          sign_in_check_ms: 100,
          sign_in_sent_path: sent,
          sign_in_dids: fn -> ["did:plc:signer"] end,
          sign_in_status: fn _ -> Agent.get(status, & &1) end,
          sign_in_notice: fn _ ->
            "Sign-in for @signer.test ends 2026-12-12 10:00 UTC; run at_mcp-accounts login @signer.test."
          end,
          hook: fn did -> {:test, did} end,
          run: fn _hook, payload ->
            send(test, {:woke, payload})

            Agent.get_and_update(result, fn
              [next | rest] -> {next, rest}
              [] -> {:ok, []}
            end)
          end,
          notify: fn _ -> :ok end
        )

      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
      pid
    end

    test "wakes its operator once when it turns renew_soon and once when it has ended, a restart included",
         ctx do
      pid = start_sign_in_wake(ctx)
      refute_receive {:woke, _}, 300

      Agent.update(ctx.status, &%{&1 | status: "renew_soon"})
      assert_receive {:woke, %{account: "did:plc:signer", notifications: [notice]}}, 1_000

      assert notice == %{
               reason: "sign-in-renew-soon",
               uri: "at-mcp://sign-in/did:plc:signer/2026-12-12T10:00:00Z/renew_soon",
               author: nil,
               indexed_at: notice.indexed_at,
               text:
                 "Sign-in for @signer.test ends 2026-12-12 10:00 UTC; run at_mcp-accounts login @signer.test."
             }

      refute_receive {:woke, _}, 500

      # A restart doesn't send it again.
      GenServer.stop(pid)
      _pid = start_sign_in_wake(ctx)
      refute_receive {:woke, _}, 400

      Agent.update(ctx.status, &%{&1 | status: "ended"})
      assert_receive {:woke, %{notifications: [%{reason: "sign-in-ended"}]}}, 1_000
      refute_receive {:woke, _}, 500
    end

    test "a notice whose wake failed comes again until one is delivered, then never", ctx do
      Agent.update(ctx.result, fn _ -> [{:error, {:status, 503}}] end)
      Agent.update(ctx.status, &%{&1 | status: "renew_soon"})

      capture_log(fn ->
        _pid = start_sign_in_wake(ctx)
        assert_receive {:woke, %{notifications: [%{reason: "sign-in-renew-soon"}]}}, 2_000
        assert_receive {:woke, %{notifications: [%{reason: "sign-in-renew-soon"}]}}, 2_000
        refute_receive {:woke, _}, 500
      end)
    end

    test "a new sign-in is a new one: its own notices come when it nears its end", ctx do
      Agent.update(ctx.status, &%{&1 | status: "renew_soon"})
      _pid = start_sign_in_wake(ctx)
      assert_receive {:woke, _}, 1_000
      Agent.update(ctx.status, fn _ -> %{status: "renew_soon", until: "2026-12-26T10:00:00Z"} end)
      assert_receive {:woke, %{notifications: [%{uri: uri}]}}, 1_000
      assert uri =~ "2026-12-26T10:00:00Z"
    end
  end

  test "a command that times out 3 times in a row is said once in the log and in the account's status, until one answers" do
    test = self()
    {:ok, results} = Agent.start_link(fn -> List.duplicate({:error, :timeout}, 4) end)

    {:ok, pid} =
      Wake.start_link(
        name: :"wake_#{System.unique_integer([:positive])}",
        interval_ms: 100,
        hook: fn did -> {:test, did} end,
        run: fn _hook, payload ->
          send(test, {:woke, payload})

          Agent.get_and_update(results, fn
            [next | rest] -> {next, rest}
            [] -> {:ok, []}
          end)
        end,
        notify: fn _ -> :ok end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    log =
      capture_log(fn ->
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        for _ <- 1..2, do: assert_receive({:woke, _}, 2_500)
        Process.sleep(50)
        refute Wake.health("did:plc:agent", pid) =~ "timed out"
        assert_receive {:woke, _}, 2_500
        Process.sleep(50)

        assert Wake.health("did:plc:agent", pid) =~
                 "Wake handler timed out 3 times in a row; start long work detached (setsid … &) and exit 0."

        # The fourth isn't logged again; the fifth answers, and the line goes.
        assert_receive {:woke, _}, 2_500
        assert_receive {:woke, _}, 2_500
        Process.sleep(50)
        assert Wake.health("did:plc:agent", pid) == nil
      end)

    assert length(String.split(log, "timed out 3 times in a row")) == 2
  end

  test "wakes that fail in a row back off: each waits twice the last, and the account's status says when the next is" do
    test = self()

    {:ok, pid} =
      Wake.start_link(
        name: :"wake_#{System.unique_integer([:positive])}",
        interval_ms: 100,
        hook: fn did -> {:test, did} end,
        run: fn _hook, payload ->
          send(test, {:woke, System.monotonic_time(:millisecond), payload})
          {:error, {:status, 503}}
        end,
        notify: fn _ -> :ok end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    capture_log(fn ->
      send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})

      wakes =
        for _ <- 1..4 do
          assert_receive {:woke, at, payload}, 3_000
          {at, payload}
        end

      # Attempts count up, each naming the wake it retries.
      assert Enum.map(wakes, fn {_, p} -> p.attempt end) == [1, 2, 3, 4]
      [{_, first} | _] = wakes
      assert first.retry_of == nil

      for [{_, before}, {_, next}] <- Enum.chunk_every(wakes, 2, 1, :discard),
          do: assert(next.retry_of == before.id)

      # 1 interval after the first failure would be 100 ms; it is 200, then 400, then 800.
      gaps =
        wakes
        |> Enum.map(&elem(&1, 0))
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [a, b] -> b - a end)

      for {gap, least} <- Enum.zip(gaps, [200, 400, 800]),
          do: assert(gap >= least - 20, inspect(gaps))

      assert Wake.health("did:plc:agent", pid) =~
               ~r/^Wake handler failing \(4 times in a row\); next try in \d+ s\.$/
    end)
  end

  test "the wait after a failed wake runs from when it ended, not when it began" do
    test = self()

    {:ok, pid} =
      Wake.start_link(
        name: :"wake_#{System.unique_integer([:positive])}",
        interval_ms: 100,
        hook: fn did -> {:test, did} end,
        run: fn _hook, _payload ->
          send(test, {:began, System.monotonic_time(:millisecond)})
          # A handler that takes longer than the waits, as one stopped at 30 s does.
          Process.sleep(300)
          send(test, {:ended, System.monotonic_time(:millisecond)})
          {:error, :timeout}
        end,
        notify: fn _ -> :ok end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    capture_log(fn ->
      send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
      assert_receive {:began, _first}, 1_000

      waits =
        for _ <- 1..3 do
          assert_receive {:ended, ended}, 3_000
          assert_receive {:began, began}, 3_000
          began - ended
        end

      # 2, 4, then 8 intervals after each one ended.
      for {wait, least} <- Enum.zip(waits, [200, 400, 800]),
          do: assert(wait >= least - 20, inspect(waits))
    end)
  end

  test "a POST that retries says so in its headers too" do
    {:ok, _} = Plug.Cowboy.http(Receiver, [], port: 0, ref: :wake_retry_receiver)
    on_exit(fn -> Plug.Cowboy.shutdown(:wake_retry_receiver) end)
    Application.put_env(:at_mcp, :wake_test_owner, self())
    on_exit(fn -> Application.delete_env(:at_mcp, :wake_test_owner) end)
    url = "http://localhost:#{:ranch.get_port(:wake_retry_receiver)}/wake"

    secret_file =
      Path.join(System.tmp_dir!(), "wake-secret-#{System.unique_integer([:positive])}")

    File.write!(secret_file, "s3cret")
    on_exit(fn -> File.rm(secret_file) end)

    retry =
      Wake.payload("did:plc:agent", [%{reason: "reply", uri: "at://x/y/2"}], 0, %{
        attempt: 3,
        retry_of: "previous-id"
      })

    assert :ok = Wake.run({:url, url, secret_file}, retry)
    assert_receive {:posted, body, _ts, _sig}
    assert_receive {:headers, headers}
    assert %{"attempt" => 3, "retry_of" => "previous-id"} = Jason.decode!(body)
    assert {"x-at-mcp-attempt", "3"} in headers
    assert {"x-at-mcp-retry-of", "previous-id"} in headers
  end

  describe "a stop mid-wake (L50)" do
    # Story 3's acceptance run 1: the service stopped while a handler was
    # still running, the handler went on orphaned, and the mention was
    # never woken again.
    setup do
      dir = Path.join(System.tmp_dir!(), "wake-restart-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      %{dir: dir, path: Path.join(dir, "wake-pending.json")}
    end

    defp start_kept(path, run) do
      {:ok, pid} =
        Wake.start_link(
          name: :"wake_#{System.unique_integer([:positive])}",
          interval_ms: 60_000,
          hook: fn did -> {:test, did} end,
          run: run,
          notify: fn _ -> :ok end,
          pending_path: path
        )

      # It stops with the test (it traps exits, as the service's does).
      on_exit(fn ->
        try do
          if Process.alive?(pid), do: GenServer.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end)

      pid
    end

    test "a wake not answered when the service stops is sent again once after the restart, with the same URIs",
         %{path: path} do
      test = self()

      first =
        start_kept(path, fn _hook, payload ->
          send(test, {:started, payload})
          Process.sleep(:infinity)
        end)

      capture_log(fn ->
        send(first, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        assert_receive {:started, %{attempt: 1, id: id, notifications: [%{uri: uri}]}}, 1_000
        GenServer.stop(first)

        _second = start_kept(path, fn _hook, payload -> send(test, {:woke, payload}) && :ok end)

        assert_receive {:woke, %{attempt: 2, retry_of: ^id, notifications: [%{uri: ^uri}]}}, 1_000
        refute_receive {:woke, _}, 300
      end)

      # Delivered: nothing is left to send after another restart.
      assert %{"accounts" => accounts} = Jason.decode!(File.read!(path))
      assert accounts == %{}
    end

    test "a stop stops a command still running, with what it started", %{dir: dir, path: path} do
      previous = Application.get_env(:at_mcp, :wake, [])
      Application.put_env(:at_mcp, :wake, Keyword.put(previous, :timeout_ms, 20_000))
      on_exit(fn -> Application.put_env(:at_mcp, :wake, previous) end)

      command = ~s(sleep 30 & echo $! > "#{dir}/child"; sleep 30)

      {:ok, pid} =
        Wake.start_link(
          name: :"wake_#{System.unique_integer([:positive])}",
          interval_ms: 60_000,
          hook: fn _ -> {:command, command} end,
          notify: fn _ -> :ok end,
          pending_path: path
        )

      capture_log(fn ->
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})

        wait_for = fn wait_for, n ->
          if File.exists?("#{dir}/child") or n == 0,
            do: :ok,
            else:
              (
                Process.sleep(100)
                wait_for.(wait_for, n - 1)
              )
        end

        wait_for.(wait_for, 30)
        child = File.read!("#{dir}/child") |> String.trim()
        GenServer.stop(pid)
        Process.sleep(100)
        assert {_, 1} = System.cmd("kill", ["-0", child], stderr_to_stdout: true)
      end)

      assert %{"accounts" => %{"did:plc:agent" => %{"failures" => 1, "pending" => [_]}}} =
               Jason.decode!(File.read!(path))
    end
  end
end
