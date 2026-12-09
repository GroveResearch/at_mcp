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
  in one batch. A wake that fails is logged and its batch is tried again as
  it was (the same notifications and `delivery_id`), after a wait that
  doubles with each failure; what arrives meanwhile waits for the batch after
  it. Delivery and the outbox never wait for a wake. While wakes keep
  failing, the newest 100 wait and the next batch counts the rest as
  `dropped`. Queued work is bound to the hook it was queued for: a hook that
  changes lets it go, into `dropped`. A command inherits only `PATH`, `HOME`, `LANG` and the names
  in `AT_MCP_WAKE_ENV` from the service, never its credentials: a name there
  that looks like one (a password, secret, token, key, cookie or session, or
  any `AT_MCP_` or `BSKY_` name) is refused and logged. The batch names the
  account and each notification's reason, URI, author and time: never a
  credential, nor what the posts say. The secret is never logged.

  Delivery is at least once. A wake is delivered only when the command exits
  0, or the address answers 2xx, within 30 seconds; one wake at a time runs
  for an account. In the service, what the notification poller and the
  stream collect is handed here, and kept in the state folder
  (`wake-pending.json`), before the outbox records it as accepted: a crash
  in between brings it again with the next sweep, never loses it. What
  hasn't been delivered (the batch of a wake still running, and what waits)
  stays kept, so a restart sends it again at once, as a retry (`attempt`,
  `retry_of`) with the same notification URIs and the same `delivery_id`.
  So a receiver can see a batch again (a wake that ran but whose answer was
  lost, a restart mid-wake): it deduplicates by `delivery_id`, and by each
  notification's URI. Each try has its own `id` too. Kept work belongs to
  its account and its hook: after a restart, what was kept for a hook since
  changed or removed is let go, as is anything kept longer than a day.

  When the service stops, a command still running is stopped with every
  process it started that didn't detach, as at the timeout. A handler with
  longer work (a model session of 90 seconds, say) is still stopped at 30
  seconds and retried: it starts that work detached (`setsid … &`) and exits
  0, which delivers the batch, and the detached work is its own, left alone
  by a stop. A command reads its batch from a file in the state folder that
  only this installation's user can read.

  An agent that runs only in sessions needs none of this: what arrived while
  it was away is in its first `get_notifications`.
  """

  use GenServer
  require Logger

  # What asks something of the agent: the default `get_notifications`
  # keeps these, and so does a wake. Likes and reposts don't wake anyone.
  # A post in a group (`space-post`) wakes too when the AppView answers it,
  # which it does only for a group the account set to all (L40). An AppView
  # without the levels answers every group's posts: those (marked
  # `levels_missing`) wake no one, nor do those where whether it serves
  # them is unknown (`levels_unknown`).
  # An agent's request to this account and a notice of what a principal did
  # wake it too: the first asks it to decide, the second tells it what
  # changed about it (`agent-request`, `agent-notice`).
  # A request to join a group that was approved wakes it: it answers what
  # the agent asked for, and the agent can now take part in the group
  # (`space-join-approved`). Someone joining a group it administers doesn't:
  # like a like, it is delivered but asks nothing of the agent, and a busy
  # group would wake it for every member (`space-group-join`).
  @reasons ~w(mention reply quote space-mention space-reply space-invite space-join-approved
              agent-request agent-notice)
  @notification_reasons @reasons ++ ~w(space-post)

  @interval_ms 60_000
  # At most this many notifications in one batch; the rest stay for the next.
  @batch_max 50
  # At most this many wait for an account whose hook keeps failing: the
  # newest are kept, and the next batch counts the rest (`dropped`).
  @pending_max 100
  # A hook that hasn't answered by then has failed: a command that hasn't
  # exited is stopped, with every process it started that hasn't detached,
  # and its batch is tried again. A handler with longer work (a model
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
  # Kept work older than this is let go after a restart: the agent finds it
  # with get_notifications.
  @kept_max_age_s 24 * 3600
  # A batch that keeps failing is let go, into dropped, after this many
  # tries or this long, whichever comes first, so new mentions go out.
  @retry_max_attempts 5
  @retry_max_age_s 3 * 3600
  # How long a wake waits for an account that is still starting.
  @not_ready_ms 2_000
  # How many delivered URIs an account remembers, so as not to wake again.
  @delivered_max 1_000
  # How long a stop waits for the commands still running to be stopped.
  @stop_wait_ms 3_000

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

    cond do
      reason == "space-post" and
          (event[:levels_missing] == true or event[:levels_unknown] == true) ->
        nil

      reason in @notification_reasons ->
        reason

      true ->
        nil
    end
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

    refused_env()
    if Keyword.get(opts, :pending_path), do: stop_tools()
    # Each wake runs in a task of its own, supervised here.
    {:ok, tasks} = Task.Supervisor.start_link()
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
       pending_path: pending_path(Keyword.get(opts, :pending_path)),
       # The service's: what wakes comes by hand_off/2, kept before the
       # outbox accepts it, not by the events the collectors announce after.
       hand_off: Keyword.get(opts, :hand_off, false),
       # Whether the account is ready for its agent's tools: a wake waits for
       # it (after a restart, the account is still starting). Tests give one.
       ready: Keyword.get(opts, :ready, &__MODULE__.account_ready?/1),
       tasks: tasks,
       # A write of what is kept, due soon: changes within a few hundred
       # milliseconds go in one. A hand-off and a stop write at once.
       keep_timer: nil
     }
     |> restore()}
  end

  @doc """
  Hands the wake what `AtMcp.Inbound.Store` is about to accept, before it
  records any of it as accepted: each event that wakes its account's agent
  (an account with a hook) is queued and kept in `wake-pending.json` first.
  `{:error, reason}` when it couldn't be kept: the store then accepts
  nothing of them, and the next sweep brings them again. An event already
  waiting or on its way is queued once.
  """
  def hand_off(events, server \\ __MODULE__) when is_list(events) do
    GenServer.call(server, {:hand_off, events}, 10_000)
  catch
    :exit, _ -> {:error, :wake_unavailable}
  end

  # A stop (the service's, or a supervisor's) stops the commands still
  # running, as the timeout does: their batches were kept when they started
  # (`keep/1`), so they are sent again after the restart, and nothing is left
  # answering a wake that will come again.
  @impl true
  def terminate(_reason, state) do
    # A wake that answered already (its 0 exit waiting here) is delivered:
    # taken in first, so it isn't kept to be sent again after the restart.
    # Then the ones still running are stopped, and what they answered taken
    # in too, before what is left is kept.
    state = answered(state)
    stop_inflight(state)
    _ = keep(answered(state))
    :ok
  end

  defp answered(state) do
    receive do
      {:fired, did, batch, dropped, result, id} ->
        {:noreply, state} = handle_info({:fired, did, batch, dropped, result, id}, state)
        answered(state)
    after
      0 -> state
    end
  end

  # Each wake's task owns its command, and stops it (with what it started)
  # when told to: here, before the task can start one, or while it runs. A
  # stop waits for them, up to @stop_wait_ms.
  defp stop_inflight(state) do
    tasks =
      for {_did, account} <- state.accounts,
          %{pid: pid, ref: ref} <- account.inflight,
          do: send(pid, :wake_stop) && ref

    deadline = System.monotonic_time(:millisecond) + @stop_wait_ms

    Enum.each(tasks, fn ref ->
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        max(0, deadline - System.monotonic_time(:millisecond)) -> :ok
      end
    end)
  end

  @impl true
  def handle_info({:at_mcp_listen, event}, state) do
    if wakes?(event) do
      did = event.matched_did

      # One event this can't read is logged and passed over; it never
      # takes the other accounts' wakes down with it.
      try do
        state.notify.(did)

        cond do
          # Handed off already, and kept, before it was accepted.
          state.hand_off -> {:noreply, state}
          state.hook.(did) == nil -> {:noreply, state}
          true -> {:noreply, queue(state, did, item(event))}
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

    cond do
      # The account is still starting (a restart's first seconds): its
      # agent's tools would answer that, so the wake waits, a few seconds at
      # a time, and nothing counts as a try.
      account.inflight == [] and not ready?(state, did) ->
        timer = Process.send_after(self(), {:fire, did}, @not_ready_ms)
        {:noreply, put_in(state.accounts[did], %{account | timer: timer})}

      # One wake at a time for an account: the next is scheduled when this
      # one answers.
      account.inflight != [] ->
        {:noreply, put_in(state.accounts[did], %{account | timer: nil})}

      true ->
        fire(state, did, account)
    end
  end

  def handle_info({:fired, did, batch, dropped, result}, state),
    do: handle_info({:fired, did, batch, dropped, result, nil}, state)

  def handle_info({:fired, did, batch, dropped, result, id}, state) do
    account = Map.get(state.accounts, did, new_account())

    # The answer of a wake that isn't the one on its way (one from before a
    # restart, say) changes nothing: a late success doesn't undo a newer
    # failure's retry.
    if is_binary(id) and not Enum.any?(account.inflight, &(&1.id == id)) do
      {:noreply, state}
    else
      Enum.each(account.inflight, &if(&1.id == id, do: Process.demonitor(&1.ref, [:flush])))
      fired(state, did, batch, dropped, result, id)
    end
  end

  # A wake's task that ended without answering (killed, say) failed.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    found =
      Enum.find_value(state.accounts, fn {did, account} ->
        Enum.find_value(account.inflight, &(&1.ref == ref && {did, &1}))
      end)

    case found do
      {did, wake} ->
        fired(state, did, wake.batch, wake.dropped, {:error, {:ended, reason}}, wake.id)

      nil ->
        {:noreply, state}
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

  def handle_info(:keep, state) do
    state = %{state | keep_timer: nil}
    _ = keep(state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:hand_off, events}, _from, state) do
    queued =
      Enum.reduce(events, state, fn event, acc ->
        if wakes?(event) do
          did = event.matched_did

          try do
            if acc.hook.(did) == nil, do: acc, else: enqueue(acc, did, item(event))
          rescue
            error ->
              Logger.warning(
                "AtMcp wake for #{did} passed over an event it couldn't read (#{Exception.format_banner(:error, error) |> String.slice(0, 200)})"
              )

              acc
          end
        else
          acc
        end
      end)

    cond do
      queued == state ->
        {:reply, :ok, state}

      true ->
        case keep(queued) do
          :ok ->
            dids = for {did, a} <- queued.accounts, a != state.accounts[did], do: did
            {:reply, :ok, Enum.reduce(dids, queued, &schedule(&2, &1))}

          {:error, _} = error ->
            # Not kept, not taken: the store accepts none of them, and the
            # next sweep brings them again.
            {:reply, error, state}
        end
    end
  end

  def handle_call({:health, did}, _from, state), do: health_reply(did, state)

  def handle_call({:oldest_undelivered, did}, _from, state) do
    account = Map.get(state.accounts, did, new_account())

    items =
      for item <-
            account.pending ++
              retry_batch(account) ++ Enum.flat_map(account.inflight, & &1.batch),
          not Map.has_key?(item, :sign_in),
          do: item

    {:reply, AtMcp.Wake.Held.oldest(items), state}
  end

  defp fire(state, did, account) do
    hook = state.hook.(did)
    now = state.clock.()
    account = %{account | timer: nil}

    if hook == nil do
      # No hook any more: what waited for it is let go, here and in the
      # state folder.
      n = length(account.pending) + length(retry_batch(account))

      if n > 0,
        do:
          Logger.info(
            "AtMcp wake for #{did} lets go of #{n} notifications: the account has no wake any more"
          )

      state =
        state
        |> release_sign_ins(account.pending ++ retry_batch(account))
        |> put_in([:accounts, did], %{account | pending: [], retry: nil})

      {:noreply, keep_soon(state)}
    else
      now_s = System.system_time(:second)
      {account, let_go, gone} = bound(account, receiver(hook), now_s, did)
      account = %{account | dropped: account.dropped + let_go}
      state = release_sign_ins(state, gone)
      {account, released} = poisoned(account, now_s, did)

      # A sign-in's notice let go with its batch is queued again by the
      # next look at sign-ins, minutes later, and delivered once the hook
      # answers.
      state = %{
        state
        | sign_ins_queued: Enum.reduce(released, state.sign_ins_queued, &MapSet.delete(&2, &1))
      }

      # A failed batch is tried again as it was, with its own delivery_id,
      # apart from what arrived since: those go in the next batch, with a
      # new one, so a receiver that already acted on the first never takes
      # a new notification for a copy.
      {batch, delivery_id, dropped, launching} =
        case account.retry do
          %{batch: batch, delivery_id: id, dropped: dropped} ->
            {batch, id, dropped, account}

          nil ->
            {batch, rest} = next_batch(account.pending)
            {batch, new_id(), account.dropped, %{account | pending: rest, dropped: 0}}
        end

      if batch == [] do
        {:noreply, keep_soon(put_in(state.accounts[did], account))}
      else
        launch(state, did, hook, account, launching, batch, delivery_id, dropped, now)
      end
    end
  end

  defp launch(state, did, hook, before, launching, batch, delivery_id, dropped, now) do
    parent = self()
    # Run apart, so a slow hook holds up nothing: not delivery, not
    # another account's wake.
    run = state.run
    # A wake after failed ones says so: which it follows, and how many.
    retry = %{attempt: before.failures + 1, retry_of: before.failed_id}
    sent = payload(did, batch, dropped, retry, delivery_id)
    wake = %{batch: batch, id: sent.id, dropped: dropped, delivery_id: delivery_id}
    launching = %{launching | inflight: [wake], last: now}

    # Kept first, at once: a wake on its way is kept as one, with its
    # delivery_id, however the service ends. Not kept, it doesn't start:
    # it is tried an interval later.
    case keep(put_in(state.accounts[did], launching)) do
      :ok ->
        {:ok, pid} =
          Task.Supervisor.start_child(state.tasks, fn ->
            # A stop that came before the command started: it never starts.
            result =
              receive do
                :wake_stop -> {:error, :stopped}
              after
                0 ->
                  try do
                    run.(hook, sent)
                  catch
                    kind, reason -> {:error, {kind, reason}}
                  end
              end

            send(parent, {:fired, did, batch, dropped, result, sent.id})
          end)

        wake = Map.merge(wake, %{pid: pid, ref: Process.monitor(pid)})
        {:noreply, put_in(state.accounts[did], %{launching | inflight: [wake]})}

      {:error, _} ->
        Logger.warning(
          "AtMcp wake for #{did} didn't start a wake it couldn't keep first; it tries again in the next interval"
        )

        state = put_in(state.accounts[did], %{before | last: now})
        {:noreply, schedule(state, did)}
    end
  end

  # A sign-in's notices go in a batch of their own, with their own
  # delivery_id: they aren't kept across a restart (the next look queues
  # them again), so they never share an id with notifications that are.
  defp next_batch(pending) do
    {sign_ins, others} = Enum.split_with(pending, &Map.has_key?(&1, :sign_in))

    case sign_ins do
      [] ->
        Enum.split(others, @batch_max)

      _ ->
        {batch, rest} = Enum.split(sign_ins, @batch_max)
        {batch, rest ++ others}
    end
  end

  # What a wake carries, kept apart for its retries: its batch, its
  # delivery_id and what it counted as dropped.
  defp retry_batch(%{retry: %{batch: batch}}), do: batch
  defp retry_batch(_account), do: []

  # Work stays bound to the hook it was queued for, and to a day: what a
  # hook since changed queued, or anything older, is let go into dropped,
  # said in the log.
  defp bound(account, hook_id, now_s, did) do
    {kept, gone} = Enum.split_with(account.pending, &(bound?(&1, hook_id) and fresh?(&1, now_s)))

    {retry, gone_retry} =
      case account.retry do
        %{batch: batch} = retry ->
          if Enum.all?(batch, &bound?(&1, hook_id)) and Enum.any?(batch, &fresh?(&1, now_s)),
            do: {retry, []},
            else: {nil, batch}

        nil ->
          {nil, []}
      end

    gone = gone ++ gone_retry
    n = length(gone)

    if n > 0,
      do:
        Logger.info(
          "AtMcp wake for #{did} lets go of #{n} notifications queued for a hook it no longer has, or more than a day ago"
        )

    {%{account | pending: kept, retry: retry}, n, gone}
  end

  # An item bound to a hook goes only to that hook; one the store kept
  # without a binding (:unbound) is never sent on its own.
  defp bound?(item, hook_id), do: Map.get(item, :hook) in [nil, hook_id]

  # A sign-in's notice let go on any path is queued again by the next look
  # at sign-ins.
  defp release_sign_ins(state, items) do
    keys = for %{sign_in: key} <- items, do: key
    %{state | sign_ins_queued: Enum.reduce(keys, state.sign_ins_queued, &MapSet.delete(&2, &1))}
  end

  defp poisoned(%{retry: %{batch: batch} = retry} = account, now_s, did) do
    tries = account.failures
    age = now_s - Map.get(retry, :since, now_s)

    if tries >= @retry_max_attempts or age >= @retry_max_age_s do
      Logger.warning(
        "AtMcp wake for #{did} lets go of a batch of #{length(batch)} notifications after #{tries} failed tries over #{div(age, 60)} min; they count as dropped in the next wake, and get_notifications still has them"
      )

      {%{
         account
         | retry: nil,
           failures: 0,
           failed_id: nil,
           dropped: account.dropped + length(Enum.reject(batch, &Map.has_key?(&1, :sign_in)))
       }, for(%{sign_in: key} <- batch, do: key)}
    else
      {account, []}
    end
  end

  defp poisoned(account, _now_s, _did), do: {account, []}

  defp fired(state, did, batch, dropped, result, id) do
    state = count_timeouts(state, did, result)
    account = Map.get(state.accounts, did, new_account())
    wake = Enum.find(account.inflight, &(&1.id == id))
    account = %{account | inflight: Enum.reject(account.inflight, &(&1.id == id))}

    account =
      case result do
        :ok ->
          %{
            account
            | failures: 0,
              failed_id: nil,
              retry: nil,
              delivered: Enum.take(Enum.map(batch, & &1.uri) ++ account.delivered, @delivered_max)
          }

        # The wait before the next try runs from when this one ended: a
        # wake stopped at 30 s isn't tried again at once. The batch is kept
        # as it was, for its retry.
        _ ->
          retry =
            account.retry ||
              if(batch != [],
                do: %{
                  batch: batch,
                  delivery_id: (wake && wake.delivery_id) || new_id(),
                  dropped: dropped,
                  since: System.system_time(:second)
                }
              )

          %{
            account
            | failures: account.failures + 1,
              failed_id: id,
              last: state.clock.(),
              retry: retry
          }
      end

    state = put_in(state.accounts[did], account)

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

        state = keep_soon(state)
        {:noreply, if(account.pending != [], do: schedule(state, did), else: state)}

      {:error, reason} ->
        # The secret never reaches here: only the hook's kind and outcome.
        Logger.warning(
          "AtMcp wake for #{did} failed (#{describe(reason)}); its #{length(batch)} notifications are tried again, as they were"
        )

        state = keep_soon(state)
        {:noreply, schedule(state, did)}
    end
  end

  defp health_reply(did, state) do
    timeouts = Map.get(state.timeouts, did, 0)
    account = Map.get(state.accounts, did, new_account())

    timed_out =
      if timeouts >= @timeouts_noticed,
        do:
          "Wake handler timed out #{timeouts} times in a row; start long work detached (setsid … &) and exit 0."

    # Backing off (wakes failed twice or more in a row): when the next try
    # is, or, with no try waiting, that one is running now.
    failing =
      cond do
        account.failures >= 2 and is_nil(account.timer) and not is_nil(state.hook.(did)) ->
          "Wake handler failing (#{account.failures} times in a row); a retry is running now."

        account.failures >= 2 ->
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

        true ->
          nil
      end

    {:reply,
     case Enum.reject([timed_out, failing], &is_nil/1) do
       [] -> nil
       parts -> Enum.join(parts, " ")
     end, state}
  end

  @doc """
  The time of the oldest notification a wake hasn't delivered yet for
  `did` (waiting, on its way, or to be tried again): `{:ok, iso}`, `{:ok,
  nil}` when there is none, or `:unknown` when the wake couldn't answer, which
  is never taken for none. update_seen with no time never marks past it.
  """
  def oldest_undelivered(did, server \\ __MODULE__) when is_binary(did) do
    # The wake always runs with the service: one not there now (restarting)
    # can't say what it holds, which is never taken for nothing.
    case GenServer.call(server, {:oldest_undelivered, did}, 1_000) do
      {:ok, at} when is_binary(at) or is_nil(at) -> {:ok, at}
      _ -> :unknown
    end
  catch
    :exit, _ -> :unknown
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
    state = enqueue(state, did, item)
    state = keep_soon(state)
    schedule(state, did)
  end

  # Queued once: not again while it waits, nor while a wake carries it.
  defp enqueue(state, did, item) do
    account = Map.get(state.accounts, did, new_account())

    # Bound to the hook it is queued for, and to when.
    item =
      item
      |> Map.put_new(:queued_at, System.system_time(:second))
      |> Map.put_new(:hook, receiver(state.hook.(did)))

    known? =
      item.uri in account.delivered or
        Enum.any?(account.pending, &(&1.uri == item.uri)) or
        Enum.any?(retry_batch(account), &(&1.uri == item.uri)) or
        Enum.any?(account.inflight, fn wake -> Enum.any?(wake.batch, &(&1.uri == item.uri)) end)

    if known? do
      put_in(state.accounts[did], account)
    else
      # What the limit lets go of, a sign-in's notice included, is released.
      {account, evicted} = evicting(%{account | pending: account.pending ++ [item]})
      state |> release_sign_ins(evicted) |> put_in([:accounts, did], account)
    end
  end

  defp fresh?(%{queued_at: at}, now_s) when is_integer(at), do: now_s - at <= @kept_max_age_s
  defp fresh?(_item, _now_s), do: true

  defp new_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp new_account,
    do: %{
      pending: [],
      dropped: 0,
      timer: nil,
      last: nil,
      failures: 0,
      failed_id: nil,
      # A batch that failed, tried again as it was until it is delivered:
      # %{batch, delivery_id, dropped}, or nil.
      retry: nil,
      # The URIs delivered lately, newest first: one heard of again (an
      # outbox that stays full, a sweep's overlap) isn't woken for again.
      delivered: [],
      # The wake on its way, if any (one at a time): its batch, id, what it
      # counted as dropped, and its task.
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

  @item_keys ~w(reason uri author indexed_at queued_at hook clock)

  # What a restart would have to send: a wake still running counts as not
  # delivered (its batch first, as a failed try: attempt and retry_of follow
  # it), then what waits. Sign-in notices aren't kept: the next look at
  # sign-ins queues them again until one is delivered.
  @keep_after_ms 300

  defp keep_soon(%{pending_path: nil} = state), do: state
  defp keep_soon(%{keep_timer: timer} = state) when timer != nil, do: state

  defp keep_soon(state),
    do: %{state | keep_timer: Process.send_after(self(), :keep, @keep_after_ms)}

  # `:ok`, or `{:error, reason}` when it couldn't be written (said in the
  # log): hand_off/2 then takes nothing.
  defp keep(%{pending_path: nil}), do: :ok

  defp keep(%{pending_path: path, accounts: accounts}) do
    kept =
      for {did, account} <- accounts,
          entry = kept_account(account),
          entry["pending"] != [] or entry["retry"] != nil,
          into: %{},
          do: {did, entry}

    body = Jason.encode!(%{"version" => 1, "accounts" => kept})

    case write_kept(path, body, kept == %{}) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "AtMcp wake couldn't keep what hasn't been delivered in #{path} (#{inspect(reason)})"
        )

        {:error, {:not_kept, reason}}
    end
  catch
    kind, reason ->
      Logger.warning(
        "AtMcp wake couldn't keep what hasn't been delivered (#{Exception.format_banner(kind, reason) |> String.slice(0, 200)})"
      )

      {:error, {:not_kept, kind}}
  end

  # The lock of a process that just ended (killed, say) can take a moment
  # to go: a busy lock is tried again briefly. A clear that can't be written
  # removes the file, so a stale one never sends again what was delivered.
  defp write_kept(path, body, clear?, tries \\ 10) do
    case AtMcp.PrivateFile.mutate(path, fn _current -> {:ok, body, :ok} end) do
      {:ok, :ok} ->
        :ok

      {:error, :config_busy} when tries > 0 ->
        Process.sleep(50)
        write_kept(path, body, clear?, tries - 1)

      {:error, reason} ->
        if clear?, do: File.rm(path)
        {:error, reason}
    end
  end

  defp ready?(state, did) do
    state.ready.(did) != false
  rescue
    _ -> true
  end

  @doc false
  # Whether `did`'s account is ready for its tools here: asked of the
  # store, briefly, from a task of its own, so a store that is handing this
  # process events at that moment never waits on it. An account the store
  # doesn't run is taken as ready; one it can't answer for now, as not.
  def account_ready?(did) do
    task =
      Task.async(fn ->
        try do
          ids =
            for {id, %{did: ^did}} <- AtMcp.Inbound.Store.accounts(), do: id

          ids == [] or Enum.any?(ids, &(AtMcp.Inbound.Store.ready(&1) == :ok))
        catch
          # No store running here: nothing to wait for.
          _, _ -> true
        end
      end)

    case Task.yield(task, 1_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, ready} -> ready
      _ -> false
    end
  catch
    _, _ -> true
  end

  @doc false
  # A hook's fingerprint, as work queued for it carries it.
  def fingerprint(hook), do: receiver(hook)

  # Which hook kept work is for, without what it says: a hook since changed
  # or removed doesn't get it after a restart.
  defp receiver(nil), do: nil

  defp receiver(hook),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(hook)) |> Base.url_encode64(padding: false)

  # A wake on its way is kept as a failed try (attempt and retry_of follow
  # it), its batch as the retry; then what waits, apart.
  defp kept_account(account) do
    {retry, failures, failed_id} =
      case account.inflight do
        [wake | _] ->
          {%{
             batch: wake.batch,
             delivery_id: wake.delivery_id,
             dropped: wake.dropped,
             since: (account.retry && account.retry[:since]) || System.system_time(:second)
           }, account.failures + 1, wake.id}

        [] ->
          {account.retry, account.failures, account.failed_id}
      end

    retry_items = kept_items(if(retry, do: retry.batch, else: []))

    %{
      "retry" =>
        if(retry_items != [],
          do: %{
            "batch" => retry_items,
            "delivery_id" => retry.delivery_id,
            "dropped" => retry.dropped,
            "since" => Map.get(retry, :since)
          }
        ),
      "pending" => kept_items(account.pending),
      "failures" => failures,
      "failed_id" => failed_id,
      "dropped" => account.dropped
    }
  end

  defp kept_items(items),
    do:
      items
      |> Enum.reject(&Map.has_key?(&1, :sign_in))
      |> Enum.uniq_by(& &1.uri)
      |> Enum.map(fn item -> Map.new(@item_keys, &{&1, Map.get(item, String.to_atom(&1))}) end)

  # After a restart: each account with something not delivered is woken at
  # once, as a retry of the wake that didn't finish.
  defp restore(%{pending_path: nil} = state), do: state

  defp restore(%{pending_path: path} = state) do
    with {:ok, contents} <- AtMcp.PrivateFile.read(path),
         {:ok, %{"accounts" => %{} = kept}} <- Jason.decode(contents) do
      now_s = System.system_time(:second)

      restored =
        Enum.reduce(kept, state, fn
          {did, %{} = entry}, state ->
            hook = state.hook.(did)
            pending = restored_items(entry["pending"])

            retry =
              case entry["retry"] do
                %{"batch" => [_ | _] = batch, "delivery_id" => id} when is_binary(id) ->
                  %{
                    batch: restored_items(batch),
                    delivery_id: id,
                    dropped: integer(entry["retry"]["dropped"]),
                    since:
                      if(is_integer(entry["retry"]["since"]) and entry["retry"]["since"] > 0,
                        do: entry["retry"]["since"],
                        else: now_s
                      )
                  }

                _ ->
                  nil
              end

            account = %{
              new_account()
              | pending: pending,
                retry: retry,
                failures: integer(entry["failures"]),
                failed_id: if(is_binary(entry["failed_id"]), do: entry["failed_id"]),
                dropped: integer(entry["dropped"])
            }

            n = length(pending) + length(retry_batch(account))

            cond do
              n == 0 ->
                state

              # The account has no wake any more: none of it is sent.
              hook == nil ->
                Logger.info(
                  "AtMcp wake for #{did} lets go of #{n} notifications kept for a wake it no longer has"
                )

                state

              true ->
                {account, let_go, _gone} = bound(account, receiver(hook), now_s, did)
                account = %{account | dropped: account.dropped + let_go}
                left = length(account.pending) + length(retry_batch(account))

                if left == 0 do
                  state
                else
                  Logger.info(
                    "AtMcp wake for #{did} sends again #{left} notifications not delivered before the restart"
                  )

                  state |> put_in([:accounts, did], bounded(account)) |> schedule(did)
                end
            end

          _, state ->
            state
        end)

      # What was let go is let go in the state folder too.
      _ = keep(restored)
      restored
    else
      {:error, :config_missing} ->
        state

      other ->
        Logger.warning(
          "AtMcp wake couldn't read what was kept in #{path} (#{inspect(other, limit: 3) |> String.slice(0, 100)}); it starts with nothing kept"
        )

        state
    end
  rescue
    error ->
      Logger.warning(
        "AtMcp wake couldn't read what was kept in #{path} (#{Exception.format_banner(:error, error) |> String.slice(0, 200)}); it starts with nothing kept"
      )

      state
  end

  defp restored_items(items) when is_list(items),
    do: for(item <- items, is_map(item), do: restored_item(item))

  defp restored_items(_items), do: []

  defp restored_item(item) when is_map(item),
    do:
      Map.new(@item_keys, &{String.to_atom(&1), item[&1]})
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      |> Map.put(:clock, restored_clock(item["clock"]))

  # Whose clock a kept time is, as saved: only the known ones. One saved
  # without it (before at_mcp kept it) is unknown, so update_seen marks
  # nothing while it waits, never trusting a time it can't place.
  defp restored_clock("appview"), do: :appview
  defp restored_clock("other"), do: :other
  defp restored_clock(_), do: :unknown

  defp integer(n) when is_integer(n) and n >= 0, do: n
  defp integer(_), do: 0

  # --- Commands' batch files ------------------------------------------------

  # In the state folder, which only this installation's user reads: another
  # installation's batches are never here.
  defp batch_dir,
    do:
      Keyword.get(Application.get_env(:at_mcp, :wake, []), :batch_dir) ||
        Path.join(AtMcp.Inbound.Store.default_dir(), "wake-batches")

  defp clear_batch_files do
    dir = batch_dir()

    case File.ls(dir) do
      {:ok, names} -> Enum.each(names, &File.rm(Path.join(dir, &1)))
      _ -> :ok
    end
  end

  # The newest @pending_max, oldest first; the rest counted as dropped.
  defp bounded(account), do: account |> evicting() |> elem(0)

  # The newest @pending_max, and the rest, let go (counted as dropped).
  defp evicting(%{pending: pending} = account) when length(pending) > @pending_max do
    over = length(pending) - @pending_max
    {gone, kept} = Enum.split(pending, over)
    {%{account | pending: kept, dropped: account.dropped + over}, gone}
  end

  defp evicting(account), do: {account, []}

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
      indexed_at: event[:indexed_at] || time_of(event[:time_us]) || event[:created_at],
      # Whose clock the time is: the AppView's (a notification's indexedAt),
      # or another (the stream's), which update_seen allows a margin for; a
      # time only the author's client set (createdAt) is none to hold by.
      clock:
        cond do
          event[:source] == :notifications and is_binary(event[:indexed_at]) -> :appview
          is_binary(event[:indexed_at]) or is_integer(event[:time_us]) -> :other
          true -> :unknown
        end
    }
    # Kept by the store while the wake couldn't keep it: bound to the hook,
    # and to the time, it was collected for (binding/1).
    |> put_bound(:hook, hook_bound(event))
    |> put_bound(:queued_at, event[:wake_queued_at])
  end

  # Kept by the store with no hook to bind it to: never sent on its own.
  defp hook_bound(%{wake_hook: nil} = event) when is_map_key(event, :wake_hook), do: :unbound
  defp hook_bound(event), do: event[:wake_hook]

  defp put_bound(item, _key, nil), do: item
  defp put_bound(item, key, value), do: Map.put(item, key, value)

  @doc """
  What an event collected for `did` is bound to, for the store to keep with
  it while the wake can't take it: the fingerprint of the account's hook now
  (none of what it says), and when. Read without this process, which may be
  the one that is down.
  """
  def binding(did) when is_binary(did),
    do: %{wake_hook: receiver(hook_for(did)), wake_queued_at: System.system_time(:second)}

  def binding(_did), do: %{}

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
  def payload(did, batch, dropped \\ 0, retry \\ %{attempt: 1, retry_of: nil}, delivery_id \\ nil) do
    %{
      # 1 for a first try; after wakes that failed in a row, how many plus
      # one, and the id of the last of them (retry_of). A retry carries the
      # failed wake's notifications, and any that came since.
      attempt: retry.attempt,
      retry_of: retry.retry_of,
      # Unique to this try (a retry is a new one).
      id: new_id(),
      # The same for a batch and its retries, until it is delivered:
      # delivery is at least once, so a receiver that sees it again after a
      # delivery ignores the copy.
      delivery_id: delivery_id || new_id(),
      # Notifications that waited too long behind failed wakes and were
      # let go: the agent finds them with get_notifications.
      dropped: dropped,
      account: did,
      sent_at: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601(),
      count: length(batch),
      notifications: Enum.map(batch, &Map.drop(&1, [:sign_in, :queued_at, :hook, :clock])),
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
    dir = batch_dir()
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

      await_exit(port, System.monotonic_time(:millisecond) + hook_timeout_ms())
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

  # A name that looks like a credential's is never passed on, even listed.
  @credential ~r/PASS|SECRET|TOKEN|KEY|COOKIE|CREDENTIAL|AUTH|SESSION|PRIVATE/i

  defp withheld_env do
    inherited = @inherited ++ allowed_env()

    for {name, _value} <- System.get_env(),
        name not in inherited,
        do: {to_charlist(name), false}
  end

  @doc false
  # The names in AT_MCP_WAKE_ENV a command may inherit: none that looks like
  # a credential, nor any of at_mcp's own (AT_MCP_, BSKY_).
  def allowed_env, do: listed_env() |> Enum.reject(&credential_name?/1)

  defp listed_env, do: Keyword.get(Application.get_env(:at_mcp, :wake, []), :env, [])

  defp credential_name?(name),
    do:
      Regex.match?(@credential, name) or String.starts_with?(name, "AT_MCP_") or
        String.starts_with?(name, "BSKY_") or String.starts_with?(name, "RELEASE_")

  defp refused_env do
    case Enum.filter(listed_env(), &credential_name?/1) do
      [] ->
        :ok

      names ->
        Logger.warning(
          "AtMcp wake doesn't pass #{Enum.join(names, ", ")} from AT_MCP_WAKE_ENV to a wake command: a name that looks like a credential, or one of at_mcp's own, is never passed on"
        )
    end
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

      # The service is stopping: the command stops, with what it started.
      :wake_stop ->
        stop_group(port)
        {:error, :stopped}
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
  # Only the task that started the command stops it. The group is signalled
  # only once it is checked to be the command's own (its leader is the
  # command), and what the signal did is checked: a group still there after
  # SIGKILL is said in the log.
  defp stop_group(port) do
    try do
      signal_group(port)
    catch
      kind, reason ->
        Logger.warning(
          "AtMcp wake couldn't stop a wake command (#{Exception.format_banner(kind, reason) |> String.slice(0, 200)})"
        )
    after
      # Never skipped, whatever the signals did.
      try do
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end
  end

  defp signal_group(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        target = if own_group?(pid), do: "-#{pid}", else: "#{pid}"
        _ = signal("-TERM", target)
        Process.sleep(200)

        if alive?(target) do
          case signal("-KILL", target) do
            :ok ->
              Process.sleep(50)

              if alive?(target),
                do:
                  Logger.warning("AtMcp wake's command #{target} is still running after SIGKILL")

            {:error, out} ->
              Logger.warning(
                "AtMcp wake couldn't stop a wake command (#{String.slice(out, 0, 200)})"
              )
          end
        end

        # Not its own group's leader: only the command could be signalled,
        # and what it started may go on. Said, not taken for stopped.
        if not String.starts_with?(target, "-"),
          do:
            Logger.warning(
              "AtMcp wake stopped a command that didn't lead its own process group (#{pid}): what it started may still run"
            )

      nil ->
        :ok
    end
  end

  defp own_group?(pid), do: process_group(pid) == pid

  @doc false
  # A process's group: from /proc/<pid>/stat where there is one (its fifth
  # field, after the command's name in parentheses), else from ps.
  def process_group(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        stat_group(stat)

      _ ->
        case System.cmd("ps", ["-o", "pgid=", "-p", "#{pid}"], stderr_to_stdout: true) do
          {out, 0} ->
            case Integer.parse(String.trim(out)) do
              {group, ""} -> group
              _ -> nil
            end

          _ ->
            nil
        end
    end
  catch
    _, _ -> nil
  end

  @doc false
  # The process group in a /proc/<pid>/stat line: the fifth field, counted
  # after the last ") ", since the command's name may hold one itself.
  def stat_group(stat) do
    with {at, _} <- last_paren(stat),
         after_name = binary_part(stat, at + 2, byte_size(stat) - at - 2),
         [_state, _ppid, pgrp | _] <- String.split(after_name, " "),
         {group, ""} <- Integer.parse(pgrp) do
      group
    else
      _ -> nil
    end
  end

  defp last_paren(stat) do
    case :binary.matches(stat, ") ") do
      [] -> nil
      matches -> List.last(matches)
    end
  end

  # At start: whether a command still running can be stopped with what it
  # started. Said once in the log when it can't.
  defp stop_tools do
    own = System.pid() |> String.to_integer()

    cond do
      System.find_executable("kill") == nil ->
        Logger.warning(
          "AtMcp wake can't find kill: a wake command still running at its timeout or at a stop can't be stopped"
        )

      process_group(own) == nil ->
        Logger.warning(
          "AtMcp wake can't read process groups (no /proc and no ps): a wake command is stopped alone, and what it started may go on"
        )

      true ->
        :ok
    end
  catch
    _, _ -> :ok
  end

  defp alive?(target), do: signal("-0", target) == :ok

  defp signal(signal, target) do
    case System.cmd("kill", [signal, "--", target], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, _} -> {:error, out}
    end
  end

  # Tests set a shorter one.
  defp hook_timeout_ms,
    do: Keyword.get(Application.get_env(:at_mcp, :wake, []), :timeout_ms, @hook_timeout_ms)

  # How a failure is said in the log: its kind, never a secret or a body.
  defp describe({:status, status}), do: "the address answered #{status}"
  defp describe({:transport, message}), do: "the address couldn't be reached: #{message}"
  defp describe({:exit, status}), do: "the command exited #{status}"
  defp describe(:stopped), do: "the service stopped before it answered"
  defp describe({:ended, _reason}), do: "its wake ended without an answer"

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
