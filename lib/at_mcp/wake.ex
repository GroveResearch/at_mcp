defmodule AtMcp.Wake do
  @moduledoc """
  Wakes an account's agent when something needs it.

  An agent learns of a mention, a reply or a group invite only when it next
  reads its notifications. This process listens for the notifications
  `AtMcp.Notifications` (and the inbound stream, where it runs) accepts for
  each account, keeps the ones that ask something of the agent
  (`wakes?/1`: mentions, replies, quotes and group invites, not likes,
  reposts or every post in its groups), and tells the agent two ways:

    * **MCP:** a client that subscribed to the account's notifications
      resource (`uri/1`, `resources/subscribe`) gets
      `notifications/resources/updated` at once.
    * **A wake hook,** for at_mcp running as a long-lived service: a command
      (`AT_MCP_WAKE_COMMAND`, given the batch as JSON on stdin) or an HTTPS
      address (`AT_MCP_WAKE_URL`, a POST signed with the account's secret,
      `AT_MCP_WAKE_SECRET_FILE`). An account's own `wake` in the accounts
      file takes the place of the installation's (`at_mcp-accounts wake`).

  A hook fires at most once a minute for an account
  (`AT_MCP_WAKE_INTERVAL_SECONDS`), with everything that arrived meanwhile
  in one batch. A wake that fails is logged and its batch goes into the
  next one, a minute later; delivery and the outbox never wait for it. While
  wakes keep failing, the newest 100 wait and the next batch counts the rest
  as `dropped`. A command inherits only `PATH`, `HOME`, `LANG` and the names
  in `AT_MCP_WAKE_ENV` from the service, never its credentials. Each wake has
  its own `id`, signed with the rest, for a receiver to deduplicate by. The
  batch names the account and each notification's reason, URI, author and
  time: never a credential, nor what the posts say. The secret is never
  logged.

  A wake is delivered only when the command exits 0, or the address answers
  2xx, within 30 seconds. What hasn't been delivered (the batch of a wake
  still running, and what waits for the next) is kept in the state folder
  (`wake-pending.json`), so a restart doesn't lose it: when the service
  stops, a command still running is stopped with every process it started
  that didn't detach, as at the timeout, and after the restart its batch is
  sent again at once, as a retry (`attempt`, `retry_of`) with the same
  notification URIs. A handler with longer work (a model session of 90
  seconds, say) is still stopped at 30 seconds and retried: it starts that
  work detached (`setsid … &`) and exits 0, which delivers the batch, and the
  detached work is its own, left alone by a stop.

  An agent that runs only in sessions needs none of this: what arrived while
  it was away is in its first `get_notifications`.
  """

  use GenServer
  require Logger

  # What asks something of the agent: the default `get_notifications`
  # keeps these, and so does a wake. Likes, reposts and every new post in
  # its groups (`space-post`) don't wake anyone.
  @reasons ~w(mention reply quote space-mention space-reply space-invite)

  @interval_ms 60_000
  # At most this many notifications in one batch; the rest stay for the next.
  @batch_max 50
  # At most this many wait for an account whose hook keeps failing: the
  # newest are kept, and the next batch counts the rest (`dropped`).
  @pending_max 100
  # A hook that hasn't answered by then has failed: a command that hasn't
  # exited is stopped, with every process it started that hasn't detached,
  # and its batch goes in the next wake. A handler with longer work (a model
  # session) starts it detached and exits, which delivers the batch.
  @hook_timeout_ms 30_000
  # After this many timeouts in a row, the account's own status says its
  # handler should detach (`health/1`), and the log says so once.
  @timeouts_noticed 3
  # After wakes that failed in a row, the next waits the interval times 2,
  # 4, 8, then 16 at most, so a handler that can never finish isn't started
  # again every interval for as long as its notifications wait. A delivered
  # wake goes back to the interval.
  @backoff_max 16
  # How often each account's browser sign-in is looked at.
  @sign_in_check_ms 300_000

  @doc "The reasons that wake an agent."
  def reasons, do: @reasons

  @doc "The account's notifications resource: `at-mcp://notifications/<did>`."
  def uri(did) when is_binary(did), do: "at-mcp://notifications/" <> did

  @doc "The account a notifications resource URI names, or nil."
  def did_of("at-mcp://notifications/" <> did) when did != "", do: did
  def did_of(_uri), do: nil

  @doc "Whether an accepted event asks something of its account's agent."
  def wakes?(event), do: is_binary(reason_of(event))

  # The reason an event wakes for, or nil. A notification names one
  # (`reason`); an event from the inbound stream lists what it matched
  # (`reasons`), and the account's own posts (`inbound?: false`) wake no one.
  defp reason_of(%{source: :notifications, matched_did: did} = event) when is_binary(did) do
    reason = to_string(event[:reason])
    if reason in @reasons, do: reason
  end

  defp reason_of(%{source: :inbound, matched_did: did} = event) when is_binary(did) do
    if event[:inbound?] != false do
      event
      |> Map.get(:reasons, List.wrap(event[:reason]))
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.find(&(&1 in @reasons))
    end
  end

  defp reason_of(_event), do: nil

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    # So a stop reaches terminate/2, which stops the commands still running:
    # the service's own wake keeps what hasn't been delivered (a path), and
    # stops them.
    if Keyword.get(opts, :pending_path) do
      Process.flag(:trap_exit, true)
      # A batch file a stopped service left behind (a command still reading
      # it when the service stopped) is kept in wake-pending.json instead.
      clear_batch_files()
    end

    running_table()
    AtMcp.Listen.subscribe(:events)
    check_ms = Keyword.get(opts, :sign_in_check_ms, @sign_in_check_ms)
    Process.send_after(self(), :check_sign_ins, Keyword.get(opts, :first_sign_in_check_ms, 5_000))

    {:ok,
     %{
       accounts: %{},
       # Consecutive timeouts of each account's command, by DID.
       timeouts: %{},
       # Sign-in notices queued or on their way, not yet delivered: a look
       # meanwhile doesn't queue them again.
       sign_ins_queued: MapSet.new(),
       sign_in_check_ms: check_ms,
       # The accounts whose sign-ins are looked at: tests give their own.
       sign_in_dids: Keyword.get(opts, :sign_in_dids, &__MODULE__.configured_dids/0),
       sign_in_status: Keyword.get(opts, :sign_in_status, &AtMcp.Spaces.SignIns.status/1),
       sign_in_notice: Keyword.get(opts, :sign_in_notice, &AtMcp.Spaces.SignIns.notice/1),
       sent_path: Keyword.get_lazy(opts, :sign_in_sent_path, &sent_path/0),
       interval_ms:
         Keyword.get_lazy(opts, :interval_ms, fn ->
           Keyword.get(Application.get_env(:at_mcp, :wake, []), :interval_ms, @interval_ms)
         end),
       # An account's hook, and how it runs: tests give their own.
       hook: Keyword.get(opts, :hook, &__MODULE__.hook_for/1),
       run: Keyword.get(opts, :run, &__MODULE__.run/2),
       # Where resource updates go: tests give one.
       notify: Keyword.get(opts, :notify, &__MODULE__.broadcast/1),
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
       # Where what hasn't been delivered is kept across restarts; nil keeps
       # it in memory only (tests that don't ask for it).
       pending_path: pending_path(Keyword.get(opts, :pending_path))
     }
     |> restore()}
  end

  # A stop (the service's, or a supervisor's) stops the commands still
  # running, as the timeout does: their batches were kept when they started
  # (`keep/1`), so they are sent again after the restart, and nothing is left
  # answering a wake that will come again.
  @impl true
  def terminate(_reason, state) do
    keep(state)
    stop_running()
    :ok
  end

  @impl true
  def handle_info({:at_mcp_listen, event}, state) do
    if wakes?(event) do
      did = event.matched_did

      # One event this can't read is logged and passed over; it never
      # takes the other accounts' wakes down with it.
      try do
        state.notify.(did)

        case state.hook.(did) do
          nil -> {:noreply, state}
          _hook -> {:noreply, queue(state, did, item(event))}
        end
      rescue
        error ->
          Logger.warning(
            "AtMcp wake for #{did} passed over an event it couldn't read (#{Exception.format_banner(:error, error) |> String.slice(0, 200)})"
          )

          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({:fire, did}, state) do
    account = Map.fetch!(state.accounts, did)
    {batch, rest} = Enum.split(account.pending, @batch_max)
    dropped = account.dropped
    # A wake after failed ones says so: which it follows, and how many.
    retry = %{attempt: account.failures + 1, retry_of: account.failed_id}
    now = state.clock.()
    account = %{account | pending: rest, dropped: 0, timer: nil, last: now}

    case state.hook.(did) do
      nil ->
        {:noreply, put_in(state.accounts[did], account)}

      hook ->
        parent = self()

        # Run apart, so a slow hook holds up nothing: not delivery, not
        # another account's wake.
        run = state.run

        sent = payload(did, batch, dropped, retry)

        account = %{
          account
          | inflight: [%{batch: batch, id: sent.id, dropped: dropped} | account.inflight]
        }

        Task.start(fn ->
          result =
            try do
              run.(hook, sent)
            catch
              kind, reason -> {:error, {kind, reason}}
            end

          send(parent, {:fired, did, batch, dropped, result, sent.id})
        end)

        state = put_in(state.accounts[did], account)
        keep(state)
        {:noreply, if(rest != [], do: schedule(state, did), else: state)}
    end
  end

  def handle_info({:fired, did, batch, dropped, result}, state),
    do: handle_info({:fired, did, batch, dropped, result, nil}, state)

  def handle_info({:fired, did, batch, dropped, result, id}, state) do
    state = count_timeouts(state, did, result)
    account = Map.get(state.accounts, did, new_account())
    account = %{account | inflight: Enum.reject(account.inflight, &(&1.id == id))}

    state =
      put_in(
        state.accounts[did],
        case result do
          :ok -> %{account | failures: 0, failed_id: nil}
          # The wait before the next try runs from when this one ended:
          # a wake stopped at 30 s isn't tried again at once.
          _ -> %{account | failures: account.failures + 1, failed_id: id, last: state.clock.()}
        end
      )

    case result do
      :ok ->
        Logger.info("AtMcp wake for #{did} delivered #{length(batch)} notifications")
        # A sign-in's notice is sent once: delivered, it isn't again.
        keys = for %{sign_in: key} <- batch, do: key
        Enum.each(keys, &mark_sent(state.sent_path, &1))

        state = %{
          state
          | sign_ins_queued: Enum.reduce(keys, state.sign_ins_queued, &MapSet.delete(&2, &1))
        }

        keep(state)
        {:noreply, state}

      {:error, reason} ->
        # The secret never reaches here: only the hook's kind and outcome.
        Logger.warning(
          "AtMcp wake for #{did} failed (#{describe(reason)}); its #{length(batch)} notifications go into the next wake"
        )

        account = Map.get(state.accounts, did, new_account())

        account =
          bounded(%{
            account
            | pending: Enum.uniq_by(batch ++ account.pending, & &1.uri),
              dropped: account.dropped + dropped
          })

        state = put_in(state.accounts[did], account)
        keep(state)
        {:noreply, schedule(state, did)}
    end
  end

  # Each account's browser sign-in (`at_mcp-accounts login`): when it turns
  # renew_soon, and when it has ended, its operator is woken once with the
  # notice every Spaces result carries then (AtMcp.Spaces.SignIns.notice/1).
  def handle_info(:check_sign_ins, state) do
    Process.send_after(self(), :check_sign_ins, state.sign_in_check_ms)
    sent = read_sent(state.sent_path)

    state =
      Enum.reduce(state.sign_in_dids.(), state, fn did, state ->
        with %{status: status, until: until} when status in ["renew_soon", "ended"] <-
               state.sign_in_status.(did),
             key = Enum.join([did, until, status], " "),
             false <- key in sent or MapSet.member?(state.sign_ins_queued, key),
             hook when not is_nil(hook) <- state.hook.(did),
             text when is_binary(text) <- state.sign_in_notice.(did) do
          state = %{state | sign_ins_queued: MapSet.put(state.sign_ins_queued, key)}

          queue(state, did, %{
            reason: "sign-in-" <> String.replace(status, "_", "-"),
            # The same in every wake that carries it, for a handler to act once.
            uri: "at-mcp://sign-in/#{did}/#{until}/#{status}",
            author: nil,
            indexed_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
            text: text,
            sign_in: key
          })
        else
          _ -> state
        end
      end)

    {:noreply, state}
  rescue
    error ->
      Logger.warning(
        "AtMcp wake couldn't look at sign-ins (#{Exception.format_banner(:error, error) |> String.slice(0, 200)})"
      )

      {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:health, did}, _from, state) do
    timeouts = Map.get(state.timeouts, did, 0)
    account = Map.get(state.accounts, did, new_account())

    timed_out =
      if timeouts >= @timeouts_noticed,
        do:
          "Wake handler timed out #{timeouts} times in a row; start long work detached (setsid … &) and exit 0."

    # Backing off (wakes failed twice or more in a row): when the next try is.
    failing =
      if account.failures >= 2 do
        left =
          case account.timer && Process.read_timer(account.timer) do
            ms when is_integer(ms) ->
              ms

            _ ->
              max(
                0,
                (account.last || 0) + state.interval_ms * backoff(account.failures) -
                  state.clock.()
              )
          end

        "Wake handler failing (#{account.failures} times in a row); next try in #{until_next(left)}."
      end

    {:reply,
     case Enum.reject([timed_out, failing], &is_nil/1) do
       [] -> nil
       parts -> Enum.join(parts, " ")
     end, state}
  end

  @doc """
  What `identity_status` and `get_account_context` say about the account's
  wake: after #{@timeouts_noticed} timeouts of its command in a row, that its
  handler should start long work detached; otherwise nil. Wakes go on being
  retried either way.
  """
  def health(did, server \\ __MODULE__) when is_binary(did) do
    GenServer.call(server, {:health, did}, 1_000)
  catch
    :exit, _ -> nil
  end

  defp count_timeouts(state, did, {:error, :timeout}) do
    n = Map.get(state.timeouts, did, 0) + 1

    if n == @timeouts_noticed,
      do:
        Logger.warning(
          "AtMcp wake handler for #{did} timed out #{n} times in a row: it is stopped each time, and tried again after a wait that doubles each time, up to #{@backoff_max} intervals. Start long work detached (setsid … &) and exit 0; docs/operations.md shows how."
        )

    put_in(state.timeouts[did], n)
  end

  defp count_timeouts(state, did, _result),
    do: %{state | timeouts: Map.delete(state.timeouts, did)}

  @doc false
  # The DIDs in the accounts file.
  def configured_dids do
    case accounts() do
      {:ok, accounts} -> for %{"did" => did} when is_binary(did) <- accounts, do: did
      _ -> []
    end
  end

  # Which sign-in notices were delivered: "<did> <until> <status>" lines'
  # worth, in the state folder, so a restart doesn't send one again.
  defp sent_path,
    do:
      Application.get_env(:at_mcp, :wake_sign_ins_path) ||
        Path.join(AtMcp.Inbound.Store.default_dir(), "wake-sign-ins.json")

  defp read_sent(path) do
    with {:ok, contents} <- AtMcp.PrivateFile.read(path),
         {:ok, %{"sent" => sent}} when is_list(sent) <- Jason.decode(contents) do
      sent
    else
      _ -> []
    end
  end

  defp mark_sent(path, key) do
    AtMcp.PrivateFile.mutate(path, fn current ->
      sent =
        with true <- is_binary(current),
             {:ok, %{"sent" => sent}} when is_list(sent) <- Jason.decode(current) do
          sent
        else
          _ -> []
        end

      {:ok,
       Jason.encode!(%{"version" => 1, "sent" => Enum.uniq([key | sent]) |> Enum.take(1000)}),
       :ok}
    end)
  catch
    _, _ -> :error
  end

  defp queue(state, did, item) do
    account =
      Map.get(state.accounts, did, new_account())

    pending =
      if Enum.any?(account.pending, &(&1.uri == item.uri)),
        do: account.pending,
        else: account.pending ++ [item]

    state = put_in(state.accounts[did], bounded(%{account | pending: pending}))
    keep(state)
    schedule(state, did)
  end

  defp new_account,
    do: %{
      pending: [],
      dropped: 0,
      timer: nil,
      last: nil,
      failures: 0,
      failed_id: nil,
      # Wakes started and not yet answered: each batch, its id and what it
      # counted as dropped.
      inflight: []
    }

  # --- What hasn't been delivered, across restarts ---------------------------

  defp pending_path(nil),
    do: Keyword.get(Application.get_env(:at_mcp, :wake, []), :pending_path)

  defp pending_path(:default),
    do:
      Keyword.get(Application.get_env(:at_mcp, :wake, []), :pending_path) ||
        Path.join(AtMcp.Inbound.Store.default_dir(), "wake-pending.json")

  defp pending_path(path) when is_binary(path), do: path

  @item_keys ~w(reason uri author indexed_at)

  # What a restart would have to send: a wake still running counts as not
  # delivered (its batch first, as a failed try: attempt and retry_of follow
  # it), then what waits. Sign-in notices aren't kept: the next look at
  # sign-ins queues them again until one is delivered.
  defp keep(%{pending_path: nil}), do: :ok

  defp keep(%{pending_path: path, accounts: accounts}) do
    kept =
      for {did, account} <- accounts,
          entry = kept_account(account),
          entry["pending"] != [],
          into: %{},
          do: {did, entry}

    body = Jason.encode!(%{"version" => 1, "accounts" => kept})
    AtMcp.PrivateFile.mutate(path, fn _current -> {:ok, body, :ok} end)
    :ok
  catch
    kind, reason ->
      Logger.warning(
        "AtMcp wake couldn't keep what hasn't been delivered (#{Exception.format_banner(kind, reason) |> String.slice(0, 200)})"
      )

      :ok
  end

  defp kept_account(account) do
    {batch, failures, failed_id, dropped} =
      case account.inflight do
        [] ->
          {[], account.failures, account.failed_id, account.dropped}

        [newest | _] = inflight ->
          {Enum.flat_map(Enum.reverse(inflight), & &1.batch), account.failures + 1, newest.id,
           account.dropped + Enum.sum(Enum.map(inflight, & &1.dropped))}
      end

    items =
      (batch ++ account.pending)
      |> Enum.reject(&Map.has_key?(&1, :sign_in))
      |> Enum.uniq_by(& &1.uri)
      |> Enum.map(fn item -> Map.new(@item_keys, &{&1, Map.get(item, String.to_atom(&1))}) end)

    %{"pending" => items, "failures" => failures, "failed_id" => failed_id, "dropped" => dropped}
  end

  # After a restart: each account with something not delivered is woken at
  # once, as a retry of the wake that didn't finish.
  defp restore(%{pending_path: nil} = state), do: state

  defp restore(%{pending_path: path} = state) do
    with {:ok, contents} <- AtMcp.PrivateFile.read(path),
         {:ok, %{"accounts" => %{} = kept}} <- Jason.decode(contents) do
      Enum.reduce(kept, state, fn
        {did, %{"pending" => [_ | _] = items} = entry}, state ->
          account = %{
            new_account()
            | pending: Enum.map(items, &restored_item/1),
              failures: integer(entry["failures"]),
              failed_id: if(is_binary(entry["failed_id"]), do: entry["failed_id"]),
              dropped: integer(entry["dropped"])
          }

          Logger.info(
            "AtMcp wake for #{did} sends again #{length(items)} notifications not delivered before the restart"
          )

          state |> put_in([:accounts, did], bounded(account)) |> schedule(did)

        _, state ->
          state
      end)
    else
      _ -> state
    end
  rescue
    _ -> state
  end

  defp restored_item(item) when is_map(item),
    do: Map.new(@item_keys, &{String.to_atom(&1), item[&1]})

  defp integer(n) when is_integer(n) and n >= 0, do: n
  defp integer(_), do: 0

  # --- Commands still running ---------------------------------------------------

  @running :at_mcp_wake_running

  defp running_table do
    if :ets.whereis(@running) == :undefined,
      do: :ets.new(@running, [:named_table, :public, :set])

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp running(port, fun) do
    pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    if pid && :ets.whereis(@running) != :undefined, do: :ets.insert(@running, {pid})

    try do
      fun.()
    after
      if pid && :ets.whereis(@running) != :undefined, do: :ets.delete(@running, pid)
    end
  end

  defp stop_running do
    if :ets.whereis(@running) != :undefined do
      pids = for {pid} <- :ets.tab2list(@running), do: pid
      Enum.each(pids, &kill_group(&1, "-TERM"))
      if pids != [], do: Process.sleep(200)
      Enum.each(pids, &kill_group(&1, "-KILL"))
    end

    :ok
  end

  defp clear_batch_files do
    dir = Path.join(System.tmp_dir!(), "at_mcp-wake")

    case File.ls(dir) do
      {:ok, names} -> Enum.each(names, &File.rm(Path.join(dir, &1)))
      _ -> :ok
    end
  end

  defp kill_group(pid, signal),
    do: System.cmd("kill", [signal, "--", "-#{pid}"], stderr_to_stdout: true)

  # The newest @pending_max, oldest first; the rest counted as dropped.
  defp bounded(%{pending: pending} = account) when length(pending) > @pending_max do
    over = length(pending) - @pending_max
    %{account | pending: Enum.drop(pending, over), dropped: account.dropped + over}
  end

  defp bounded(account), do: account

  # Once a minute at most: at once when the last wake is that old, else
  # when it will be. One timer per account; a batch fills while it waits.
  defp schedule(state, did) do
    account = state.accounts[did]

    if account.timer do
      state
    else
      now = state.clock.()

      wait = state.interval_ms * backoff(account.failures)

      delay =
        case account.last do
          nil -> 0
          last -> max(0, last + wait - now)
        end

      timer = Process.send_after(self(), {:fire, did}, delay)
      put_in(state.accounts[did], %{account | timer: timer})
    end
  end

  # Exact under two minutes (a wait of 80 s isn't "1 min"), in minutes past it.
  defp until_next(ms) do
    seconds = max(1, ceil(ms / 1000))
    if seconds < 120, do: "#{seconds} s", else: "#{ceil(seconds / 60)} min"
  end

  defp backoff(0), do: 1
  defp backoff(failures), do: min(Integer.pow(2, min(failures, 4)), @backoff_max)

  # A notification names its author by DID (`author_did`) and by handle
  # (`author`, a string); a stream event by DID alone. Older shapes carry an
  # author map.
  defp item(event) do
    %{
      reason: reason_of(event),
      uri: event[:uri],
      author: author_of(event),
      indexed_at: event[:indexed_at] || event[:created_at] || time_of(event[:time_us])
    }
  end

  defp author_of(%{author_did: did}) when is_binary(did), do: did
  defp author_of(%{author: %{did: did}}) when is_binary(did), do: did
  defp author_of(%{did: did}) when is_binary(did), do: did
  defp author_of(_event), do: nil

  defp time_of(us) when is_integer(us),
    do:
      us
      |> DateTime.from_unix!(:microsecond)
      |> DateTime.truncate(:millisecond)
      |> DateTime.to_iso8601()

  defp time_of(_), do: nil

  @doc false
  # What a wake sends: the account and what asks something of it. No
  # credential, and nothing of what the posts say.
  def payload(did, batch, dropped \\ 0, retry \\ %{attempt: 1, retry_of: nil}) do
    %{
      # 1 for a first try; after wakes that failed in a row, how many plus
      # one, and the id of the last of them (retry_of). A retry carries the
      # failed wake's notifications, and any that came since.
      attempt: retry.attempt,
      retry_of: retry.retry_of,
      # Unique to this wake (a retry is a new wake): a receiver that sees an id
      # again within the timestamp window ignores the copy.
      id: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
      # Notifications that waited too long behind failed wakes and were
      # let go: the agent finds them with get_notifications.
      dropped: dropped,
      account: did,
      sent_at: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601(),
      count: length(batch),
      notifications: Enum.map(batch, &Map.delete(&1, :sign_in)),
      resource: uri(did)
    }
  end

  @doc """
  The hook for `did`: its own `wake` in the accounts file, else the
  installation's (`AT_MCP_WAKE_COMMAND` or `AT_MCP_WAKE_URL`), else nil.
  """
  def hook_for(did) do
    own =
      with {:ok, accounts} <- accounts(),
           %{} = account <- Enum.find(accounts, &(&1["did"] == did)),
           true <- Map.has_key?(account, "wake") do
        {:own, account["wake"]}
      else
        _ -> :none
      end

    case own do
      {:own, nil} -> nil
      {:own, %{"command" => command}} -> {:command, command}
      {:own, %{"url" => url, "secret_file" => file}} -> {:url, url, file}
      _ -> installation_hook()
    end
  end

  # The accounts file, read again only when it has changed: every save
  # renames a new file into place (AtMcp.PrivateFile), so its inode, size and
  # time say whether it has. A waking event costs a stat, not a read.
  defp accounts do
    path = AtMcp.AccountConfig.path()

    case File.stat(path, time: :posix) do
      {:ok, stat} ->
        key = {path, stat.inode, stat.size, stat.mtime}

        case Process.get(:at_mcp_wake_accounts) do
          {^key, accounts} ->
            {:ok, accounts}

          _ ->
            with {:ok, accounts} <- AtMcp.AccountConfig.load(path) do
              Process.put(:at_mcp_wake_accounts, {key, accounts})
              {:ok, accounts}
            end
        end

      error ->
        error
    end
  end

  defp installation_hook do
    config = Application.get_env(:at_mcp, :wake, [])

    cond do
      is_binary(config[:command]) -> {:command, config[:command]}
      is_binary(config[:url]) -> {:url, config[:url], config[:secret_file]}
      true -> nil
    end
  end

  @doc false
  def run({:command, command}, payload) do
    body = Jason.encode!(payload)
    dir = Path.join(System.tmp_dir!(), "at_mcp-wake")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    file = Path.join(dir, Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false))
    File.write!(file, body)
    File.chmod!(file, 0o600)

    try do
      # The batch on stdin, from a file only this user reads.
      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          # Its output goes nowhere, so work it leaves running in the
          # background holds nothing open here: its exit is its answer.
          args: [
            "-c",
            ~S(exec /bin/sh -c "$AT_MCP_WAKE_RUN" < "$AT_MCP_WAKE_BATCH" > /dev/null 2>&1)
          ],
          env:
            withheld_env() ++
              [
                {~c"AT_MCP_WAKE_RUN", to_charlist(command)},
                {~c"AT_MCP_WAKE_BATCH", to_charlist(file)},
                {~c"AT_MCP_WAKE_ACCOUNT", to_charlist(payload.account)},
                {~c"AT_MCP_WAKE_ATTEMPT",
                 to_charlist(Integer.to_string(Map.get(payload, :attempt, 1)))}
              ]
        ])

      running(port, fn ->
        await_exit(port, System.monotonic_time(:millisecond) + hook_timeout_ms())
      end)
    after
      File.rm(file)
    end
  end

  def run({:url, _url, nil}, _payload), do: {:error, :no_secret}

  def run({:url, url, secret_file}, payload) do
    with :ok <- private_address(url),
         {:ok, secret} <- secret(secret_file) do
      body = Jason.encode!(payload)
      timestamp = Integer.to_string(System.system_time(:second))

      case Req.post(url,
             body: body,
             headers:
               [
                 {"content-type", "application/json"},
                 {"x-at-mcp-timestamp", timestamp},
                 {"x-at-mcp-signature", "sha256=" <> signature(secret, timestamp, body)},
                 # Also in the signed body; here so a receiver can log or
                 # route a retry before it parses anything.
                 {"x-at-mcp-attempt", Integer.to_string(Map.get(payload, :attempt, 1))}
               ] ++
                 if(payload[:retry_of], do: [{"x-at-mcp-retry-of", payload.retry_of}], else: []),
             retry: false,
             redirect: false,
             receive_timeout: @hook_timeout_ms
           ) do
        {:ok, %{status: status}} when status in 200..299 -> :ok
        {:ok, %{status: status}} -> {:error, {:status, status}}
        {:error, error} -> {:error, {:transport, Exception.message(error)}}
      end
    end
  end

  @doc """
  The signature a wake POST carries: HMAC-SHA256, under the account's
  secret, of `<timestamp>.<body>`, in lowercase hex. A receiver checks it
  and that the timestamp (`X-At-Mcp-Timestamp`, Unix seconds) is recent.
  """
  def signature(secret, timestamp, body),
    do:
      :crypto.mac(:hmac, :sha256, secret, timestamp <> "." <> body) |> Base.encode16(case: :lower)

  # What the command inherits: these, and the names the operator lists in
  # AT_MCP_WAKE_ENV, alone. Nothing else of the service's environment, where
  # its app passwords live under every name at_mcp reads, the delivery token
  # and the release cookie.
  @inherited ~w(PATH HOME LANG)

  defp withheld_env do
    inherited = @inherited ++ Keyword.get(Application.get_env(:at_mcp, :wake, []), :env, [])

    for {name, _value} <- System.get_env(),
        name not in inherited and not String.starts_with?(name, "AT_MCP_WAKE_"),
        do: {to_charlist(name), false}
  end

  # The batch goes over https, or over http only to this machine.
  defp private_address(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when host not in [nil, ""] -> :ok
      %URI{scheme: "http", host: host} when host in ["localhost", "127.0.0.1", "::1"] -> :ok
      _ -> {:error, :insecure_address}
    end
  end

  defp secret(file) do
    case File.read(file) do
      {:ok, text} when byte_size(text) > 0 -> {:ok, String.trim(text)}
      _ -> {:error, :secret_unreadable}
    end
  end

  defp await_exit(port, deadline) do
    receive do
      {^port, {:data, _}} ->
        await_exit(port, deadline)

      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, status}} ->
        {:error, {:exit, status}}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        stop_group(port)
        {:error, :timeout}
    end
  end

  # Each port's process leads its own process group (and session), so the
  # command and everything it started that didn't detach (`setsid`) stop
  # together: a timed-out handler can't go on answering a wake that will
  # come again. Closing the port alone would leave them running.
  defp stop_group(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        _ = System.cmd("kill", ["-TERM", "--", "-#{pid}"], stderr_to_stdout: true)
        Process.sleep(200)
        _ = System.cmd("kill", ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)

      nil ->
        :ok
    end

    Port.close(port)
  catch
    _, _ -> :ok
  end

  # Tests set a shorter one.
  defp hook_timeout_ms,
    do: Keyword.get(Application.get_env(:at_mcp, :wake, []), :timeout_ms, @hook_timeout_ms)

  # How a failure is said in the log: its kind, never a secret or a body.
  defp describe({:status, status}), do: "the address answered #{status}"
  defp describe({:transport, message}), do: "the address couldn't be reached: #{message}"
  defp describe({:exit, status}), do: "the command exited #{status}"

  defp describe(:timeout),
    do:
      "no answer within #{div(hook_timeout_ms(), 1000)} s, so it was stopped with what it started; a handler with longer work should start it detached (setsid … &) and exit 0"

  defp describe(:insecure_address), do: "a wake address must be https, or http on this machine"
  defp describe(:no_secret), do: "a wake address needs a secret file"
  defp describe(:secret_unreadable), do: "its secret file couldn't be read"
  defp describe(other), do: inspect(other, limit: 3)

  @doc false
  # A `subscriptions/listen` filter, cut to what the connection's account may
  # hear of: its own notifications resource and the list changes, nothing of
  # another account's.
  def authorize_filter(filter, %{principal_id: did}) when is_binary(did) do
    own = uri(did)

    case Map.get(filter, "resourceSubscriptions") do
      nil ->
        {:ok, filter}

      uris ->
        case Enum.filter(uris, &(&1 == own)) do
          [] -> {:ok, Map.delete(filter, "resourceSubscriptions")}
          kept -> {:ok, Map.put(filter, "resourceSubscriptions", kept)}
        end
    end
  end

  def authorize_filter(_filter, _context), do: false

  @doc false
  # And each publication: a resource update reaches only its own account's
  # listeners; the listener's filter decides the rest.
  def authorize_publication("notifications/resources/updated", %{"uri" => uri}, context),
    do: is_binary(context[:principal_id]) and did_of(uri) == context.principal_id

  def authorize_publication(_method, _params, %{principal_id: did}) when is_binary(did), do: true
  def authorize_publication(_method, _params, _context), do: false

  @doc false
  # Tells the account's subscribed MCP clients its notifications changed.
  def broadcast(did) do
    # Sessions that subscribed with `resources/subscribe`, and modern
    # `subscriptions/listen` streams naming the resource.
    ExMCP.HttpPlug.broadcast_resource_update(uri(did))

    ExMCP.Server.Subscriptions.publish_async("notifications/resources/updated", %{
      "uri" => uri(did)
    })
  catch
    _, _ -> :ok
  end
end
