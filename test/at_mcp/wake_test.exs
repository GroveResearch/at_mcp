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

  defp eventually(fun, n \\ 40) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> Process.sleep(25) && eventually(fun, n - 1)
    end
  end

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
  # The wake is linked to the test process, so by the time on_exit runs it
  # may already be shutting down with it: stopping it then exits, which is
  # not a failure of the test.
  defp stop_quietly(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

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
        notify: fn did -> send(test, {:updated, did}) end,
        # Ready unless a test says otherwise: the store other tests run is
        # not this one's to wait on (the ready wait has tests of its own).
        ready: Keyword.get(ctx_opts, :ready, fn _did -> true end)
      )

    on_exit(fn -> stop_quietly(pid) end)
    pid
  end

  test "mentions, replies, quotes, group invites and approved joins wake an agent, and a group post the AppView answers; likes, reposts and others joining a group don't" do
    did = "did:plc:agent"

    # A group post in the notifications is one the AppView answered for a
    # group the account set to all (L40): it wakes, with the rest.
    for reason <-
          ~w(mention reply quote space-mention space-reply space-invite space-join-approved space-post),
        do: assert(Wake.wakes?(event(did, reason, 1)), reason)

    # Someone joining one of the account's groups asks nothing of it.
    for reason <- ~w(like repost follow space-group-join),
        do: refute(Wake.wakes?(event(did, reason, 1)), reason)

    refute Wake.wakes?(%{source: :other, matched_did: did, reason: "mention"})
  end

  test "what a wake holds is timed by the AppView or the stream, never by the author's client alone" do
    # Not ready, so what it holds stays held while the test reads it: a ready
    # account's first wake could deliver it first, leaving nothing to time.
    pid = start_wake(interval_ms: 60_000, ready: fn _did -> false end)
    did = "did:plc:agent"

    stream = %{
      source: :inbound,
      inbound?: true,
      matched_did: did,
      reasons: [:mention],
      author_did: "did:plc:friend",
      uri: "at://did:plc:friend/app.bsky.feed.post/timed",
      time_us: 1_795_900_000_000_000,
      created_at: "2020-01-01T00:00:00.000Z"
    }

    # The stream's time, a minute earlier, never the client's createdAt.
    send(pid, {:at_mcp_listen, stream})
    :sys.get_state(pid)
    {:ok, held} = Wake.oldest_undelivered(did, pid)
    refute held =~ "2020-01-01"

    # Only the client's time: update_seen can't tell, so it marks nothing.
    send(
      pid,
      {:at_mcp_listen,
       stream
       |> Map.delete(:time_us)
       |> Map.put(:uri, "at://did:plc:friend/app.bsky.feed.post/client-timed")}
    )

    :sys.get_state(pid)
    assert Wake.oldest_undelivered(did, pid) == :unknown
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

  # The AppView answers a group's posts only where the account set it to
  # all (L40): each one it answers wakes, beside mentions and invites; at
  # mentionsAndReplies or none it answers none, and nothing of them wakes.
  test "a group post the AppView answers wakes the agent, with the mentions and invites beside it" do
    pid = start_wake(interval_ms: 300)
    did = "did:plc:agent"

    post = fn n ->
      %{
        event(did, "space-post", n)
        | uri:
            "at:space/did:plc:loud/town.delve.space.feed/general/did:plc:a/town.delve.feed.post/#{n}"
      }
    end

    # At all: the post, with a mention and an invite.
    for e <- [post.(1), event(did, "mention", 2), event(did, "space-invite", 3)],
        do: send(pid, {:at_mcp_listen, e})

    woken = fn woken, acc ->
      receive do
        {:woke, %{notifications: n}} -> woken.(woken, acc ++ n)
      after
        800 -> acc
      end
    end

    assert Enum.sort(Enum.map(woken.(woken, []), & &1.reason)) ==
             ~w(mention space-invite space-post)

    # At mentionsAndReplies or none, the AppView answers no post: only what
    # it answers wakes.
    send(pid, {:at_mcp_listen, event(did, "reply", 4)})
    assert_receive {:woke, %{notifications: [%{reason: "reply"}]}}, 1_000
    refute_receive {:woke, _}, 400
  end

  # After a restart the account is still starting for a few seconds, and
  # its agent's tools would say so: a wake, a replayed one included, waits.
  test "a wake waits until the account is ready, a batch kept from before a restart included" do
    test = self()
    dir = Path.join(System.tmp_dir!(), "wake-ready-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    path = Path.join(dir, "wake-pending.json")
    ready = :atomics.new(1, [])

    start = fn ->
      {:ok, pid} =
        Wake.start_link(
          name: :"wake_#{System.unique_integer([:positive])}",
          interval_ms: 60_000,
          hook: fn did -> {:test, did} end,
          run: fn _hook, payload ->
            send(test, {:woke, payload})
            {:error, {:status, 503}}
          end,
          notify: fn _ -> :ok end,
          pending_path: path,
          ready: fn _did -> :atomics.get(ready, 1) == 1 end
        )

      pid
    end

    capture_log(fn ->
      first = start.()
      send(first, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
      refute_receive {:woke, _}, 300

      # Ready: it goes out; it fails, so it's kept for after a restart.
      :atomics.put(ready, 1, 1)
      assert_receive {:woke, %{attempt: 1}}, 3_000
      assert eventually(fn -> :sys.get_state(first).accounts["did:plc:agent"].inflight == [] end)
      GenServer.stop(first)

      # Restarted, the account starting: the kept batch waits for it.
      :atomics.put(ready, 1, 0)
      second = start.()
      refute_receive {:woke, _}, 2_500
      :atomics.put(ready, 1, 1)
      assert_receive {:woke, %{attempt: 2, notifications: [%{reason: "mention"}]}}, 3_000
      GenServer.stop(second)
    end)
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

  test "a wake that fails is logged without its secret, and its batch is tried again as it was" do
    pid = start_wake(interval_ms: 200, result: {:error, {:status, 503}})
    did = "did:plc:agent"

    log =
      capture_log(fn ->
        send(pid, {:at_mcp_listen, event(did, "mention", 1)})
        assert_receive {:woke, %{count: 1}}, 500
        send(pid, {:at_mcp_listen, event(did, "reply", 2)})
        # Retried an interval later as it was: the reply that came since
        # isn't in it.
        assert_receive {:woke, %{count: 1, attempt: 2, notifications: batch}}, 800
        assert Enum.map(batch, & &1.reason) == ["mention"]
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
        notify: fn _ -> :ok end,
        ready: fn _ -> true end
      )

    on_exit(fn -> stop_quietly(pid) end)

    capture_log(fn ->
      send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 0)})
      assert_receive {:woke, %{count: 1, dropped: 0}}, 500

      for n <- 1..200,
          do:
            send(
              pid,
              {:at_mcp_listen, %{event("did:plc:agent", "reply", 0) | uri: "at://x/p/#{n}"}}
            )

      # Let the next wake succeed: the failed one first, as it was; then
      # the newest 100 of what waited, saying how many were let go.
      :atomics.put(result, 1, 1)
      assert_receive {:woke, %{count: 1, attempt: retried, dropped: 0}}, 1_000
      assert retried >= 2
      assert_receive {:woke, %{dropped: dropped, notifications: batch}}, 1_000
      assert dropped == 100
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
    # Listed, but a credential's name, or at_mcp's own: never passed on.
    System.put_env("WAKE_TEST_TOKEN", "a-token")
    System.put_env("AT_MCP_WAKE_SECRET_FILE", "/a/secret")
    previous_wake = Application.get_env(:at_mcp, :wake, [])

    Application.put_env(
      :at_mcp,
      :wake,
      Keyword.put(previous_wake, :env, [
        "WAKE_TEST_LISTED",
        "WAKE_TEST_TOKEN",
        "AT_MCP_WAKE_SECRET_FILE"
      ])
    )

    assert Wake.allowed_env() == ["WAKE_TEST_LISTED"]

    on_exit(fn ->
      Enum.each(
        ~w(AT_MCP_APP_PASSWORD WAKE_TEST_LISTED WAKE_TEST_UNLISTED WAKE_TEST_TOKEN AT_MCP_WAKE_SECRET_FILE),
        &System.delete_env/1
      )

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
    refute "WAKE_TEST_TOKEN" in names
    refute "AT_MCP_WAKE_SECRET_FILE" in names

    assert :ok =
             Wake.run(
               {:command,
                ~s(cat > "#{out}"; printf '%s' "$AT_MCP_WAKE_ACCOUNT" "${AT_MCP_APP_PASSWORD:-}" >> "#{out}.who")},
               payload
             )

    on_exit(fn -> File.rm(out <> ".who") end)
    assert %{"account" => "did:plc:agent", "count" => 1} = Jason.decode!(File.read!(out))
    assert File.read!(out <> ".who") == "did:plc:agent"
    # Nothing of the batch is left behind, in the state folder's own
    # batch folder, which only this user reads.
    batches = Path.join(AtMcp.Inbound.Store.default_dir(), "wake-batches")
    assert File.ls!(batches) == []
    assert File.stat!(batches).mode |> Bitwise.band(0o777) == 0o700

    # A stop already asked for when the command would start: it is stopped
    # at once, with what it started.
    send(self(), :wake_stop)
    started = System.monotonic_time(:millisecond)
    assert {:error, :stopped} = Wake.run({:command, "sleep 30"}, payload)
    assert System.monotonic_time(:millisecond) - started < 2_000

    assert {:error, {:exit, 3}} = Wake.run({:command, "exit 3"}, payload)
  end

  test "a process's group is read from /proc, as ps gives it" do
    own = System.pid() |> String.to_integer()
    {out, 0} = System.cmd("ps", ["-o", "pgid=", "-p", "#{own}"])
    assert Wake.process_group(own) == String.to_integer(String.trim(out))
    assert Wake.process_group(999_999_999) == nil
    # A command's name with ") " in it: the fields follow the last one.
    assert Wake.stat_group("4242 (sh) -c ) x) S 1 4242 4242 0 -1") == 4242
    assert Wake.stat_group("not a stat line") == nil
  end

  test "a batch that keeps failing is let go into dropped after 5 tries, so new ones go out" do
    test = self()

    {:ok, pid} =
      Wake.start_link(
        name: :"wake_#{System.unique_integer([:positive])}",
        interval_ms: 10,
        hook: fn did -> {:test, did} end,
        run: fn _hook, payload ->
          send(test, {:woke, payload})
          if hd(payload.notifications).uri =~ "/1", do: {:error, {:status, 503}}, else: :ok
        end,
        notify: fn _ -> :ok end,
        ready: fn _ -> true end
      )

    on_exit(fn -> stop_quietly(pid) end)

    capture_log(fn ->
      send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
      for attempt <- 1..5, do: assert_receive({:woke, %{attempt: ^attempt}}, 2_000)
      send(pid, {:at_mcp_listen, event("did:plc:agent", "reply", 2)})
      # Let go after its fifth: the new one goes out, counting it.
      assert_receive {:woke, %{attempt: 1, dropped: 1, notifications: [%{uri: uri}]}}, 3_000
      assert uri =~ "/2"
    end)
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
      Wake.start_link(
        name: name,
        interval_ms: 60_000,
        hook: hook,
        notify: fn _ -> :ok end,
        ready: fn _ -> true end
      )

    on_exit(fn -> stop_quietly(pid) end)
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

    listed = fn ->
      {:ok, %{accounts: [account]}} = AtMcp.AccountSetup.execute(["--file", path, "list"])
      Map.get(account, "wake", :unset)
    end

    # None of its own: the installation's applies, and list says nothing.
    assert listed.() == :unset

    assert {:ok, %{wake: "command"}} = run.(["--command", "start-agent waker"])
    assert stored.() == %{"command" => "start-agent waker"}
    # list shows the account's own wake, as wake said it (never a secret's path).
    assert listed.() == "command"

    assert {:ok, %{wake: "https://wake.example/hook"}} =
             run.(["--url", "https://wake.example/hook", "--secret-file", "/etc/wake-secret"])

    assert stored.() == %{
             "url" => "https://wake.example/hook",
             "secret_file" => "/etc/wake-secret"
           }

    assert listed.() == "https://wake.example/hook"

    assert {:ok, %{wake: "disabled"}} = run.(["--disable"])
    assert stored.() == nil
    assert listed.() == "disabled"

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
          notify: fn _ -> :ok end,
          ready: fn _ -> true end
        )

      on_exit(fn -> stop_quietly(pid) end)
      pid
    end

    test "a sign-in's notice let go after 5 failed tries comes again, and is delivered once the hook answers",
         ctx do
      Agent.update(ctx.status, &%{&1 | status: "renew_soon"})
      # Five failures, then it answers.
      Agent.update(ctx.result, fn _ -> List.duplicate({:error, {:status, 503}}, 5) end)
      _pid = start_sign_in_wake(ctx)

      capture_log(fn ->
        for _ <- 1..5,
            do:
              assert_receive({:woke, %{notifications: [%{reason: "sign-in-renew-soon"}]}}, 5_000)

        # Let go, then queued again by the next look, and delivered.
        assert_receive {:woke, %{attempt: 1, notifications: [%{reason: "sign-in-renew-soon"}]}},
                       5_000
      end)

      assert eventually(fn -> File.exists?(ctx.sent) and File.read!(ctx.sent) =~ "renew_soon" end)
    end

    test "a sign-in's notice let go because the account had no wake comes again once it has one",
         ctx do
      Agent.update(ctx.status, &%{&1 | status: "renew_soon"})
      test = self()
      hooked = :atomics.new(1, [])

      {:ok, pid} =
        Wake.start_link(
          name: :"wake_#{System.unique_integer([:positive])}",
          # The wakes are fired by hand: no timer can run ahead of the test.
          interval_ms: 3_600_000,
          first_sign_in_check_ms: 60_000,
          sign_in_check_ms: 60_000,
          sign_in_sent_path: ctx.sent,
          sign_in_dids: fn -> ["did:plc:signer"] end,
          sign_in_status: fn _ -> Agent.get(ctx.status, & &1) end,
          sign_in_notice: fn _ -> "Sign-in for @signer.test ends soon." end,
          # A hook when the notice is queued, none when it would be sent.
          hook: fn did ->
            if :atomics.get(hooked, 1) in [0, 2], do: {:test, did}
          end,
          run: fn _hook, payload ->
            send(test, {:woke, payload})
            :ok
          end,
          notify: fn _ -> :ok end,
          ready: fn _ -> true end
        )

      on_exit(fn -> stop_quietly(pid) end)

      capture_log(fn ->
        # A first wake, so the notice waits an interval behind it.
        send(pid, {:at_mcp_listen, event("did:plc:signer", "mention", 1)})
        assert_receive {:woke, %{notifications: [%{reason: "mention"}]}}, 1_000
        # Its answer taken in: no batch on its way, so a fire isn't passed over.
        assert eventually(fn -> :sys.get_state(pid).accounts["did:plc:signer"].inflight == [] end)

        # Queued while the account has a wake: seen in the queue first.
        :sys.suspend(pid)
        send(pid, :check_sign_ins)
        :sys.resume(pid)
        assert MapSet.size(:sys.get_state(pid).sign_ins_queued) == 1

        # The account has none when it would be sent: let go, and released.
        :atomics.put(hooked, 1, 1)
        send(pid, {:fire, "did:plc:signer"})
        assert MapSet.size(:sys.get_state(pid).sign_ins_queued) == 0
        refute_receive {:woke, _}, 300

        # The wake is back: the next look queues it again, and it's delivered.
        :atomics.put(hooked, 1, 2)
        send(pid, :check_sign_ins)
        assert eventually(fn -> :sys.get_state(pid).accounts["did:plc:signer"].inflight == [] end)
        send(pid, {:fire, "did:plc:signer"})
        assert_receive {:woke, %{notifications: [%{reason: "sign-in-renew-soon"}]}}, 2_000
      end)
    end

    test "a sign-in's notice the 100-item limit lets go comes again, and is delivered",
         ctx do
      Agent.update(ctx.status, &%{&1 | status: "renew_soon"})
      test = self()

      {:ok, pid} =
        Wake.start_link(
          name: :"wake_#{System.unique_integer([:positive])}",
          interval_ms: 50,
          first_sign_in_check_ms: 60_000,
          sign_in_check_ms: 60_000,
          sign_in_sent_path: ctx.sent,
          sign_in_dids: fn -> ["did:plc:signer"] end,
          sign_in_status: fn _ -> Agent.get(ctx.status, & &1) end,
          sign_in_notice: fn _ -> "Sign-in for @signer.test ends soon." end,
          hook: fn did -> {:test, did} end,
          run: fn _hook, payload ->
            send(test, {:woke, payload, self()})

            receive do
              :answer -> :ok
            end
          end,
          notify: fn _ -> :ok end,
          ready: fn _ -> true end
        )

      on_exit(fn -> stop_quietly(pid) end)

      capture_log(fn ->
        # A wake on its way holds the rest back.
        send(pid, {:at_mcp_listen, event("did:plc:signer", "mention", 0)})
        assert_receive {:woke, _, task}, 1_000

        # The notice waits first; 100 more push it out.
        send(pid, :check_sign_ins)
        assert MapSet.size(:sys.get_state(pid).sign_ins_queued) == 1

        for n <- 1..100,
            do:
              send(
                pid,
                {:at_mcp_listen, %{event("did:plc:signer", "reply", 0) | uri: "at://x/p/#{n}"}}
              )

        # Let go by the limit: released, so the next look queues it again.
        assert MapSet.size(:sys.get_state(pid).sign_ins_queued) == 0
        send(pid, :check_sign_ins)
        assert MapSet.size(:sys.get_state(pid).sign_ins_queued) == 1

        # Delivered, in a batch of its own, once the wakes go through.
        send(task, :answer)

        woken = fn woken, acc ->
          receive do
            {:woke, payload, task} ->
              send(task, :answer)
              woken.(woken, acc ++ Enum.map(payload.notifications, & &1.reason))
          after
            1_000 -> acc
          end
        end

        assert "sign-in-renew-soon" in woken.(woken, [])
      end)
    end

    test "a sign-in's notice goes in a batch of its own, never with notifications that are kept",
         ctx do
      Agent.update(ctx.status, &%{&1 | status: "renew_soon"})
      pid = start_sign_in_wake(ctx)
      :sys.suspend(pid)
      send(pid, {:at_mcp_listen, event("did:plc:signer", "mention", 1)})
      send(pid, :check_sign_ins)
      :sys.resume(pid)

      assert_receive {:woke, first}, 1_000
      assert_receive {:woke, second}, 1_000
      batches = Enum.map([first, second], fn p -> Enum.map(p.notifications, & &1.reason) end)
      assert Enum.sort(batches) == [["mention"], ["sign-in-renew-soon"]]
      assert first.delivery_id != second.delivery_id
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
        notify: fn _ -> :ok end,
        ready: fn _ -> true end
      )

    on_exit(fn -> stop_quietly(pid) end)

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
        notify: fn _ -> :ok end,
        ready: fn _ -> true end
      )

    on_exit(fn -> stop_quietly(pid) end)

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

  # While a retry is on its way, the status says so, not a next try that
  # is already happening.
  test "while a retry runs, the account's status says a retry is running" do
    test = self()

    {:ok, pid} =
      Wake.start_link(
        name: :"wake_#{System.unique_integer([:positive])}",
        interval_ms: 50,
        hook: fn did -> {:test, did} end,
        run: fn _hook, payload ->
          if payload.attempt >= 3 do
            send(test, {:running, self()})

            receive do
              :finish -> :ok
            end
          else
            {:error, {:status, 503}}
          end
        end,
        notify: fn _ -> :ok end
      )

    on_exit(fn -> stop_quietly(pid) end)

    capture_log(fn ->
      send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
      assert_receive {:running, runner}, 3_000

      assert Wake.health("did:plc:agent", pid) ==
               "Wake handler failing (2 times in a row); a retry is running now."

      send(runner, :finish)
      Process.sleep(50)
      assert Wake.health("did:plc:agent", pid) == nil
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
        notify: fn _ -> :ok end,
        ready: fn _ -> true end
      )

    on_exit(fn -> stop_quietly(pid) end)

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
    # The service stopped while a handler was
    # still running, the handler went on orphaned, and the mention was
    # never woken again.
    setup do
      dir = Path.join(System.tmp_dir!(), "wake-restart-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      %{dir: dir, path: Path.join(dir, "wake-pending.json")}
    end

    # A kept entry as saved before at_mcp kept whose clock each time is.
    defp without_clock(%{} = map),
      do: map |> Map.delete("clock") |> Map.new(fn {k, v} -> {k, without_clock(v)} end)

    defp without_clock(list) when is_list(list), do: Enum.map(list, &without_clock/1)
    defp without_clock(other), do: other

    defp kept_soon(path, fun, n \\ 30) do
      accounts =
        case File.read(path) do
          {:ok, body} -> Jason.decode!(body)["accounts"]
          _ -> nil
        end

      cond do
        accounts != nil and fun.(accounts) ->
          true

        n == 0 ->
          false

        true ->
          Process.sleep(50)
          kept_soon(path, fun, n - 1)
      end
    end

    defp start_kept(path, run, opts \\ []) do
      {:ok, pid} =
        Wake.start_link(
          Keyword.merge(
            [
              name: :"wake_#{System.unique_integer([:positive])}",
              interval_ms: 60_000,
              hook: fn did -> {:test, did} end,
              run: run,
              notify: fn _ -> :ok end,
              ready: fn _ -> true end,
              pending_path: path
            ],
            opts
          )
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

    test "whose clock each kept time is survives a restart, and a time kept without it is unknown",
         %{path: path} do
      did = "did:plc:agent"
      down = fn _hook, _payload -> {:error, {:status, 503}} end

      base = %{inbound?: true, matched_did: did, author_did: "did:plc:friend"}

      appview =
        Map.merge(base, %{
          source: :notifications,
          kind: :inbound_notification,
          reason: "mention",
          uri: "at://did:plc:friend/app.bsky.feed.post/appview",
          indexed_at: "2026-11-28T10:05:00.000Z"
        })

      stream =
        Map.merge(base, %{
          source: :inbound,
          reasons: [:mention],
          uri: "at://did:plc:friend/app.bsky.feed.post/stream",
          time_us: DateTime.to_unix(~U[2026-11-28 10:04:00Z], :microsecond)
        })

      client =
        Map.merge(base, %{
          source: :inbound,
          reasons: [:mention],
          uri: "at://did:plc:friend/app.bsky.feed.post/client",
          created_at: "2026-11-28T10:00:00.000Z"
        })

      kept = fn events ->
        File.rm(path)
        first = start_kept(path, down)
        for e <- events, do: send(first, {:at_mcp_listen, e})
        :sys.get_state(first)

        # Kept, waiting or to be tried again.
        assert kept_soon(path, fn accounts ->
                 body = Jason.encode!(accounts[did] || %{})
                 Enum.all?(events, &(body =~ &1.uri))
               end)

        GenServer.stop(first)
      end

      # The AppView's time, kept and restored, is used as it is.
      kept.([appview])
      again = start_kept(path, down)
      assert Wake.oldest_undelivered(did, again) == {:ok, "2026-11-28T10:05:00.000Z"}
      GenServer.stop(again)

      # The AppView's time and the stream's, kept and restored: the stream's
      # a minute earlier, as before the restart.
      kept.([appview, stream])
      again = start_kept(path, down)
      assert Wake.oldest_undelivered(did, again) == {:ok, "2026-11-28T10:03:00.000Z"}
      GenServer.stop(again)

      # One timed only by its author's client is unknown after a restart too.
      kept.([appview, client])
      again = start_kept(path, down)
      assert Wake.oldest_undelivered(did, again) == :unknown
      GenServer.stop(again)

      # Kept before at_mcp saved whose clock it is: unknown, never trusted.
      kept.([appview])

      old =
        path
        |> File.read!()
        |> Jason.decode!()
        |> update_in(["accounts", did], &without_clock/1)

      File.write!(path, Jason.encode!(old))
      again = start_kept(path, down)
      assert Wake.oldest_undelivered(did, again) == :unknown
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

      # Delivered: nothing is left to send after another restart (written
      # within a few hundred milliseconds).
      assert kept_soon(path, &(&1 == %{}))
    end

    test "a hand-off is kept before it is answered; after a hard kill, the restart sends it",
         %{path: path} do
      test = self()

      first =
        start_kept(
          path,
          fn _hook, payload ->
            send(test, {:started, payload})
            Process.sleep(:infinity)
          end,
          hand_off: true
        )

      capture_log(fn ->
        assert :ok = Wake.hand_off([event("did:plc:agent", "mention", 1)], first)
        # Kept already, when the store goes on to record it as accepted.
        assert %{"accounts" => %{"did:plc:agent" => %{"pending" => [%{"uri" => uri}]}}} =
                 Jason.decode!(File.read!(path))

        # Heard of again (the collector's announcement), it isn't queued twice.
        send(first, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        assert_receive {:started, %{count: 1, delivery_id: delivery_id}}, 1_000

        # No terminate: killed outright.
        Process.unlink(first)
        Process.exit(first, :kill)

        _second =
          start_kept(path, fn _hook, payload -> send(test, {:woke, payload}) && :ok end,
            hand_off: true
          )

        assert_receive {:woke,
                        %{notifications: [%{uri: ^uri}], delivery_id: ^delivery_id, attempt: 2}},
                       1_000
      end)
    end

    test "a wake that answered 0 just before the stop isn't kept, so the restart doesn't send it again",
         %{path: path} do
      test = self()

      pid =
        start_kept(path, fn _hook, payload ->
          send(test, {:started, payload})
          :ok
        end)

      capture_log(fn ->
        # Its answer waits in the mailbox when the stop comes.
        :sys.suspend(pid)
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        :sys.resume(pid)
        assert_receive {:started, _}, 1_000
        :sys.suspend(pid)
        Process.sleep(100)
        ref = Process.monitor(pid)
        :sys.terminate(pid, :normal)
        assert_receive {:DOWN, ^ref, :process, _, _}, 5_000

        assert %{"accounts" => accounts} = Jason.decode!(File.read!(path))
        assert accounts == %{}
      end)
    end

    test "a hand-off that can't be kept is refused, so the store records nothing", %{dir: dir} do
      # The state folder's place for it is a file: nothing can be written.
      blocked = Path.join(dir, "blocked")
      File.write!(blocked, "")

      pid =
        start_kept(Path.join(blocked, "wake-pending.json"), fn _, _ -> :ok end, hand_off: true)

      capture_log(fn ->
        assert {:error, {:not_kept, _}} =
                 Wake.hand_off([event("did:plc:agent", "mention", 1)], pid)
      end)

      # Nothing that doesn't wake anyone needs keeping.
      assert :ok = Wake.hand_off([event("did:plc:agent", "like", 2)], pid)
    end

    test "one wake at a time for an account; what it carries isn't queued again; a retry keeps its delivery_id; a late answer changes nothing",
         %{path: path} do
      test = self()

      pid =
        start_kept(
          path,
          fn _hook, payload ->
            send(test, {:started, payload, self()})

            receive do
              {:answer, result} -> result
            end
          end,
          interval_ms: 50
        )

      did = "did:plc:agent"

      capture_log(fn ->
        send(pid, {:at_mcp_listen, event(did, "mention", 1)})
        assert_receive {:started, first, task}, 1_000
        assert first.count == 1

        # While it runs: nothing else starts, and the one it carries isn't
        # queued again.
        send(pid, {:at_mcp_listen, event(did, "mention", 1)})
        send(pid, {:at_mcp_listen, event(did, "reply", 2)})
        refute_receive {:started, _, _}, 300

        send(task, {:answer, {:error, {:status, 503}}})
        assert_receive {:started, second, task}, 1_000
        assert second.attempt == 2 and second.retry_of == first.id
        assert second.delivery_id == first.delivery_id and second.id != first.id

        # The retry is the same batch: the reply that came meanwhile isn't
        # added to an id the receiver may have acted on already.
        assert second.notifications == first.notifications

        # The first wake's answer, come late: it doesn't undo the failure.
        send(pid, {:fired, did, first.notifications, 0, :ok, first.id})
        assert :sys.get_state(pid).accounts[did].failures == 1

        send(task, {:answer, :ok})

        # Then what came meanwhile, as a new batch with a new delivery_id.
        assert_receive {:started, third, task}, 1_000
        assert Enum.map(third.notifications, & &1.uri) == [event(did, "r", 2).uri]
        assert third.delivery_id != first.delivery_id and third.attempt == 1
        send(task, {:answer, :ok})
        assert eventually(fn -> :sys.get_state(pid).accounts[did].failures == 0 end)
      end)
    end

    test "kept work is let go when its hook changed or is gone, or it is more than a day old; a file that isn't private or can't be read is passed over",
         %{path: path} do
      test = self()
      now = System.system_time(:second)

      hook_id = fn did ->
        :crypto.hash(:sha256, :erlang.term_to_binary({:test, did}))
        |> Base.url_encode64(padding: false)
      end

      item = fn n, at, hook ->
        %{
          "reason" => "mention",
          "uri" => "at://did:plc:friend/app.bsky.feed.post/#{n}",
          "author" => "did:plc:friend",
          "indexed_at" => "2026-11-28T10:00:00.000Z",
          "queued_at" => at,
          "hook" => hook
        }
      end

      # Kept for this hook, the old one let go into dropped.
      mine = hook_id.("did:plc:agent")

      kept = %{
        "version" => 1,
        "accounts" => %{
          "did:plc:agent" => %{
            "pending" => [item.(1, now - 2 * 86_400, mine), item.(2, now - 60, mine)],
            "failures" => 1,
            "failed_id" => "earlier",
            "dropped" => 0
          },
          # Queued for another hook than this account has now, pending and
          # as a retry.
          "did:plc:other" => %{
            "pending" => [item.(3, now, "another-hook")],
            "retry" => %{
              "batch" => [item.(4, now, "another-hook")],
              "delivery_id" => "d1",
              "dropped" => 0
            }
          }
        }
      }

      {:ok, :ok} =
        AtMcp.PrivateFile.mutate(path, fn _ -> {:ok, Jason.encode!(kept), :ok} end)

      capture_log(fn ->
        _pid = start_kept(path, fn _hook, payload -> send(test, {:woke, payload}) && :ok end)

        assert_receive {:woke, %{account: "did:plc:agent", dropped: 1, notifications: [only]}},
                       1_000

        assert only.uri =~ "/2"
        refute_receive {:woke, %{account: "did:plc:other"}}, 300
        assert kept_soon(path, &(&1 == %{}))
      end)

      # Not private (0644), or not JSON: started with nothing, the file left be.
      for {body, mode} <- [{Jason.encode!(kept), 0o644}, {"not json", 0o600}] do
        File.write!(path, body)
        File.chmod!(path, mode)

        capture_log(fn ->
          _pid = start_kept(path, fn _hook, payload -> send(test, {:woke, payload}) && :ok end)
          refute_receive {:woke, _}, 300
        end)
      end
    end

    test "what waited for a hook since removed is let go in the state folder too", %{path: path} do
      test = self()
      hooked = :atomics.new(1, [])
      :atomics.put(hooked, 1, 1)

      pid =
        start_kept(path, fn _hook, payload -> send(test, {:woke, payload}) && :ok end,
          interval_ms: 1_500,
          hook: fn did -> if :atomics.get(hooked, 1) == 1, do: {:test, did} end
        )

      capture_log(fn ->
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        assert_receive {:woke, _}, 1_000
        send(pid, {:at_mcp_listen, event("did:plc:agent", "reply", 2)})
        assert kept_soon(path, &match?(%{"did:plc:agent" => %{"pending" => [_]}}, &1))
        :atomics.put(hooked, 1, 0)
        refute_receive {:woke, _}, 1_800
        assert kept_soon(path, &(&1 == %{}))
      end)
    end

    test "a wake that can't be kept before it starts doesn't start, and is tried an interval later",
         %{dir: dir} do
      test = self()
      # The kept file's folder turns into a file after the hand-off: the
      # write before the wake starts fails.
      folder = Path.join(dir, "kept")
      path = Path.join(folder, "wake-pending.json")

      pid =
        start_kept(path, fn _hook, payload -> send(test, {:woke, payload}) && :ok end,
          interval_ms: 300
        )

      capture_log(fn ->
        :sys.suspend(pid)
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        File.rm_rf!(folder)
        File.write!(folder, "")
        :sys.resume(pid)
        refute_receive {:woke, _}, 500

        File.rm!(folder)
        assert_receive {:woke, %{count: 1, attempt: 1}}, 1_000
      end)
    end

    test "work queued for a hook that changed is let go into dropped, waiting or as a retry",
         %{path: path} do
      test = self()
      which = :atomics.new(1, [])

      pid =
        start_kept(
          path,
          fn _hook, payload ->
            send(test, {:woke, payload})
            if :atomics.get(which, 1) == 0, do: {:error, {:status, 503}}, else: :ok
          end,
          interval_ms: 150,
          hook: fn did -> {:test, did, :atomics.get(which, 1)} end
        )

      capture_log(fn ->
        # Fails, so it waits as a retry; another waits behind it.
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 1)})
        assert_receive {:woke, %{count: 1, attempt: 1}}, 1_000
        send(pid, {:at_mcp_listen, event("did:plc:agent", "reply", 2)})
        # Queued for the old hook before it changes.
        :sys.get_state(pid)

        # The hook changes: neither is the new hook's.
        :atomics.put(which, 1, 1)
        refute_receive {:woke, _}, 800
        assert :sys.get_state(pid).accounts["did:plc:agent"].dropped == 2

        # What comes now is the new hook's, and says what was let go.
        send(pid, {:at_mcp_listen, event("did:plc:agent", "mention", 3)})
        assert_receive {:woke, %{count: 1, dropped: 2, notifications: [%{uri: uri}]}}, 1_000
        assert uri =~ "/3"
      end)
    end

    test "what the store kept while the wake was down is let go when the hook changed meanwhile",
         %{path: path} do
      test = self()

      pid =
        start_kept(path, fn _hook, payload -> send(test, {:woke, payload}) && :ok end,
          hand_off: true,
          interval_ms: 100
        )

      capture_log(fn ->
        # Collected for the hook the account had then.
        old =
          Map.merge(event("did:plc:agent", "mention", 1), %{
            wake_hook: "an-earlier-hook",
            wake_queued_at: System.system_time(:second)
          })

        assert :ok = Wake.hand_off([old], pid)
        refute_receive {:woke, _}, 400

        # The next one says what was let go.
        assert :ok = Wake.hand_off([event("did:plc:agent", "reply", 2)], pid)
        assert_receive {:woke, %{dropped: 1, notifications: [%{reason: "reply"}]}}, 1_000
      end)
    end

    test "what the store kept with no hook to bind it to is never sent on its own", %{path: path} do
      test = self()

      pid =
        start_kept(path, fn _hook, payload -> send(test, {:woke, payload}) && :ok end,
          hand_off: true,
          interval_ms: 100
        )

      capture_log(fn ->
        unbound = Map.put(event("did:plc:agent", "mention", 1), :wake_hook, nil)
        assert :ok = Wake.hand_off([unbound], pid)
        refute_receive {:woke, _}, 400
        assert :ok = Wake.hand_off([event("did:plc:agent", "reply", 2)], pid)
        assert_receive {:woke, %{dropped: 1, notifications: [%{reason: "reply"}]}}, 1_000
      end)
    end

    test "a start clears only this installation's batch folder", %{path: path} do
      other = Path.join(System.tmp_dir!(), "at_mcp-wake")
      File.mkdir_p!(other)
      theirs = Path.join(other, "another-installations-batch")
      File.write!(theirs, "{}")
      on_exit(fn -> File.rm(theirs) end)

      ours = Path.join(AtMcp.Inbound.Store.default_dir(), "wake-batches")
      File.mkdir_p!(ours)
      File.write!(Path.join(ours, "left-behind"), "{}")

      _pid = start_kept(path, fn _, _ -> :ok end)
      assert File.exists?(theirs)
      refute File.exists?(Path.join(ours, "left-behind"))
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
          ready: fn _ -> true end,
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

      assert %{
               "accounts" => %{
                 "did:plc:agent" => %{"failures" => 1, "retry" => %{"batch" => [_]}}
               }
             } = Jason.decode!(File.read!(path))
    end
  end
end
