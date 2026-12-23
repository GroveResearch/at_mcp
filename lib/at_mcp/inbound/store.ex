defmodule AtMcp.Inbound.Store do
  @moduledoc """
  Disk-backed, at-least-once host delivery and collection checkpoints.

  A single atomically replaced, fsynced snapshot commits matched events before
  their stream cursor. Successful deliveries retain a bounded receipt window
  (default 10,000 records); hosts must also deduplicate because a crash after
  host acceptance but before the receipt reaches disk can repeat delivery.
  Pending events are never evicted. Capacity exhaustion returns `:full` so the
  collector can pause instead of acknowledging data it has not retained.

  ## Delivery order

  Every accepted event gets an acceptance sequence number, persisted with it.
  Events are delivered in lanes: one lane per recipient account (the event's
  `matched_did`), and one more for events that name no account. A lane
  delivers its events in acceptance order, one at a time: the next event waits
  while the one before it is in flight or waiting out a retry backoff, so a
  consumer sees an account's activity in the order AtMcp collected it. Lanes run
  in parallel, each with its own worker, so one account's slow, failing or
  disconnected consumer never delays another account's events.

  Each delivery runs in a process this store spawns, links and monitors, and
  is killed when it outlives `AtMcp.Deliver.timeout_ms/0`. A failure or timeout
  keeps the event at the head of its lane and retries it with capped
  exponential backoff. The time a retry is due is read from the `:clock`
  option (Unix milliseconds, `System.system_time/1` by default) and persisted
  with the event, so a restarted store waits out the backoff its predecessor
  set. Disconnecting an account kills that account's in-flight
  delivery and keeps its event; stopping the store kills every in-flight
  delivery. Store files contain event text, never credentials; keep the state
  directory private and on persistent storage.

  ## Capacity

  Capacity is held per lane, because a lane whose consumer never
  accepts its first event keeps every event behind it: a store-wide limit would
  let one stuck account refuse every other account's events. A batch is
  refused, whole and with its cursor, only when a lane it adds to would exceed
  `max_pending` events (default 10,000) or `max_lane_bytes` of event data
  (default a quarter of `max_bytes`, 16 MiB). `max_bytes` (default 64 MiB)
  bounds the whole file, events, receipts and checkpoints together; one full
  lane cannot reach it, so it refuses everything only when several lanes are
  full at once. An operator sets `max_pending` and `max_bytes` with
  `AT_MCP_INBOUND_MAX_EVENTS` and `AT_MCP_INBOUND_MAX_BYTES`
  (`config/runtime.exs`).

  What a refusal holds depends on the collector. A notification sweep covers
  one account, so only that account's collection pauses. The Jetstream
  collector has one cursor for every account, so a refused batch pauses the
  stream for all of them until the full lane drains; the notification poll
  keeps collecting for the others meanwhile.
  """
  use GenServer

  # The seen sets (what had no receiver, what the wake heard of while the
  # outbox was full, what it couldn't keep) have their own budget, apart
  # from max_bytes, which bounds the outbox: each is cut to @max_seen.
  @max_seen 50_000
  @seen_keys [:unreceived, :woken, :unwoken]
  # At most this many of the wake's copies are kept while it can't keep them.
  @max_unwoken 1_000
  @rewake_ms 30_000
  require Logger

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def accept(server \\ __MODULE__, events, cursor \\ nil),
    do: GenServer.call(server, {:accept, events, cursor}, :infinity)

  @doc """
  Accept `events`, keeping for delivery only those `receivers` says have a
  receiver (a map of matched DID to boolean, worked out by the collector,
  so this process never waits on AtMcp.Accounts). The rest are recorded as
  seen, for the wake, and never fill the outbox.
  """
  def accept_routed(server \\ __MODULE__, events, cursor, receivers) when is_map(receivers),
    do: GenServer.call(server, {:accept, events, cursor, receivers}, :infinity)

  @doc "Whether each matched DID among `events` has a receiver (AtMcp.Deliver.receiver?/1)."
  def receivers(events) do
    events
    |> Enum.map(&(&1[:matched_did] || &1["matched_did"]))
    |> Enum.uniq()
    |> Map.new(&{&1, AtMcp.Deliver.receiver?(%{matched_did: &1})})
  end

  def checkpoint(server \\ __MODULE__, cursor),
    do: GenServer.call(server, {:checkpoint, cursor}, :infinity)

  @doc "Notification collection boundary for this DID, in Unix microseconds."
  def notification_checkpoint(server \\ __MODULE__, did),
    do: GenServer.call(server, {:notification_checkpoint, did})

  @doc """
  Initialize the collection boundary, or advance it after accepting a
  complete sweep; with `holds`, the notifications the sweep read that it
  holds to read again (group posts not checked yet, by reference, with when
  each was indexed), committed with the boundary so a restart keeps them.
  """
  def checkpoint_notifications(server \\ __MODULE__, did, watermark, holds \\ nil)
      when is_binary(did) and byte_size(did) > 0 and is_integer(watermark) and watermark > 0 and
             (is_nil(holds) or is_map(holds)),
      do: GenServer.call(server, {:checkpoint_notifications, did, watermark, holds}, :infinity)

  @doc "The notifications held to read again for `did`, as the last sweep committed them."
  def notification_holds(server \\ __MODULE__, did),
    do: GenServer.call(server, {:notification_holds, did})

  # Account policy shares the outbox commit boundary; credentials never enter it.
  def accounts, do: GenServer.call(__MODULE__, :accounts)

  @doc """
  The time of the oldest event kept here for `did`'s wake because the wake
  couldn't take it yet (handed to it again on `:rewake`): `{:ok, iso}`,
  `{:ok, nil}`, or `:unknown` when the store couldn't answer.
  """
  def oldest_unwoken(did, server \\ __MODULE__) when is_binary(did) do
    # The store always runs with the service: one not there now can't say
    # what it keeps, which is never taken for nothing.
    case GenServer.call(server, {:oldest_unwoken, did}, 1_000) do
      {:ok, at} when is_binary(at) or is_nil(at) -> {:ok, at}
      _ -> :unknown
    end
  catch
    :exit, _ -> :unknown
  end

  def account(action), do: GenServer.call(__MODULE__, {:account, action}, :infinity)

  def ready(id) do
    if Process.whereis(AtMcp.Accounts),
      do: account({:ready, id}),
      else: {:error, :account_control_unavailable}
  catch
    :exit, _ -> {:error, :account_control_unavailable}
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @doc """
  The lanes whose delivery is stalled: their oldest event has failed and waits
  to be tried again, holding the lane's later events behind it. Keyed by
  account DID (`:no_account` for events without one), each with the shape of
  the consumer's last answer as text (its strings left out), when the event
  first failed (Unix seconds), how many times it has failed (counted up to 20,
  where the backoff stops growing), and how many events the lane holds.
  """
  def stalls(server \\ __MODULE__), do: GenServer.call(server, :stalls)

  def default_dir do
    Application.get_env(:at_mcp, :inbound_state_dir) || default_state_path()
  end

  @doc "The per-user state folder, under the platform's user data directory, with `suffix` joined on."
  def default_state_path(suffix \\ []),
    do: Path.join([to_string(:filename.basedir(:user_data, ~c"at_mcp")), "inbound" | suffix])

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    dir = Keyword.get_lazy(opts, :state_dir, &default_dir/0)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "inbound.term")
    data = load!(path)
    # The operator's capacity settings (`config/runtime.exs`); options override them.
    opts = Keyword.merge(Application.get_env(:at_mcp, :inbound_store, []), opts)
    max_bytes = Keyword.get(opts, :max_bytes, 64 * 1024 * 1024)

    state = %{
      account_control: Keyword.get(opts, :name, __MODULE__) == __MODULE__,
      path: path,
      data: data,
      # lane => %{pid, ref, key, timer}; at most one in-flight delivery per lane.
      workers: %{},
      starting: MapSet.new(),
      ready: %{},
      drain_timer: nil,
      max_pending: Keyword.get(opts, :max_pending, 10_000),
      max_lane_bytes: Keyword.get(opts, :max_lane_bytes, div(max_bytes, 4)),
      max_bytes: max_bytes,
      max_receipts: Keyword.get(opts, :max_receipts, 10_000),
      # What has no receiver is remembered as seen apart, per account and
      # bounded for each, so it never pushes delivered events' receipts out.
      max_unreceived: Keyword.get(opts, :max_unreceived, 10_000),
      retry_ms: Keyword.get(opts, :retry_ms, 1_000),
      max_retry_ms: Keyword.get(opts, :max_retry_ms, 60_000),
      timeout_ms: Keyword.get(opts, :timeout_ms, AtMcp.Deliver.timeout_ms()),
      clock: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end),
      # The service's: what the wake must hear of is handed to it, and kept
      # there, before any of it is recorded here as accepted (AtMcp.Wake.hand_off/1).
      hand_off: Keyword.get(opts, :hand_off),
      rewake_ms: Keyword.get(opts, :rewake_ms, @rewake_ms),
      bind: Keyword.get(opts, :bind),
      rewake_timer: nil
    }

    send(self(), :announce_runtime)
    send(self(), :drain)
    # Copies the wake couldn't keep before a restart: handed over again.
    state = if Map.get(data, :unwoken, []) != [], do: schedule_rewake(state), else: state
    {:ok, state}
  end

  @impl true
  def handle_call(:accounts, _from, state), do: {:reply, state.data.accounts, state}

  def handle_call({:oldest_unwoken, did}, _from, state) do
    held =
      for event <- Map.get(state.data, :unwoken, []),
          event[:matched_did] == did,
          AtMcp.Wake.wakes?(event),
          do: %{
            indexed_at:
              event[:indexed_at] ||
                (is_integer(event[:time_us]) &&
                   event.time_us |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()),
            clock:
              if(event[:source] == :notifications and is_binary(event[:indexed_at]),
                do: :appview,
                else: :other
              )
          }

    {:reply, AtMcp.Wake.Held.oldest(held), state}
  end

  def handle_call({:account, action}, _from, state) do
    {reply, state} = account_action(action, state)
    {:reply, reply, state}
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       cursor: state.data.cursor,
       pending: map_size(state.data.pending),
       receipts: length(state.data.receipts),
       unreceived:
         Map.get(state.data, :unreceived, %{})
         |> Map.values()
         |> Enum.map(&length/1)
         |> Enum.sum()
     }, state}
  end

  def handle_call(:stalls, _from, state) do
    stalls =
      state.data.pending
      |> Enum.group_by(fn {_key, entry} -> lane(entry.event) end, fn {_key, entry} -> entry end)
      |> Enum.flat_map(fn {lane, entries} ->
        head = Enum.min_by(entries, & &1.seq)

        case head do
          %{failing_since: since, last_error: reason} ->
            [
              {lane,
               %{
                 reason: reason,
                 since_unix: div(since, 1000),
                 attempts: head.attempts,
                 pending: length(entries)
               }}
            ]

          _ ->
            []
        end
      end)
      |> Map.new()

    {:reply, stalls, state}
  end

  def handle_call({:checkpoint, cursor}, _from, state) do
    data = %{state.data | cursor: latest(state.data.cursor, cursor)}
    {:reply, :ok, commit(state, data)}
  end

  def handle_call({:notification_checkpoint, did}, _from, state) do
    {:reply, Map.get(state.data.notifications, did), state}
  end

  def handle_call({:notification_holds, did}, _from, state) do
    {:reply, Map.get(Map.get(state.data, :notification_holds, %{}), did, %{}), state}
  end

  def handle_call({:checkpoint_notifications, did, watermark, holds}, _from, state) do
    notifications =
      Map.update(state.data.notifications, did, watermark, &max(&1, watermark))

    data = %{state.data | notifications: notifications}

    # Additive, as `next_seq`: a build that predates it ignores it.
    data =
      case holds do
        nil ->
          data

        holds ->
          all = Map.get(data, :notification_holds, %{})

          Map.put(
            data,
            :notification_holds,
            if(holds == %{}, do: Map.delete(all, did), else: Map.put(all, did, holds))
          )
      end

    if byte_size(:erlang.term_to_binary(data)) > state.max_bytes do
      {:reply, {:error, :full}, state}
    else
      {:reply, :ok, commit(state, data)}
    end
  end

  def handle_call({:accept, events, cursor}, from, state),
    do: handle_call({:accept, events, cursor, %{}}, from, state)

  def handle_call({:accept, events, cursor, receivers}, _from, state) do
    # What the collector found has no receiver; anything else is kept.
    receiver = fn event -> Map.get(receivers, lane(event), true) end
    unreceived_seen = Map.get(state.data, :unreceived, %{})

    receipts =
      MapSet.new(state.data.receipts ++ Enum.flat_map(Map.values(unreceived_seen), & &1))

    woken = MapSet.new(Map.get(state.data, :woken, []))

    {pending, added, unreceived, next_seq} =
      Enum.reduce(
        events,
        {state.data.pending, [], [], state.data.next_seq},
        &stage(&1, &2, receipts, receiver)
      )

    added = Enum.reverse(added)
    unreceived = Enum.reverse(unreceived)
    # What the wake hears of: every event new here, queued or not, except
    # one it already heard of while the outbox was full.
    listen = Enum.reject(added ++ unreceived, &MapSet.member?(woken, event_key(&1)))
    # Seen, with no receiver: kept apart from the delivered receipts, the
    # newest max_unreceived of each account.
    unreceived_after =
      unreceived
      |> Enum.group_by(&lane/1, &event_key/1)
      |> Enum.reduce(unreceived_seen, fn {lane, keys}, seen ->
        Map.put(seen, lane, Enum.take(keys ++ Map.get(seen, lane, []), state.max_unreceived))
      end)

    receipts_after = state.data.receipts

    # What the wake couldn't keep before (kept here, whole) goes with what is
    # new, so it is handed over as soon as the wake can keep it.
    # Bound to the hook and time it is collected for before it is handed
    # over, so a hook that changes meanwhile never gets it; a copy kept
    # earlier, already bound, comes before a new one of the same event.
    stored = Map.get(state.data, :unwoken, [])
    kept = MapSet.new(stored, &event_key/1)

    to_wake =
      stored ++
        Enum.map(Enum.reject(listen, &MapSet.member?(kept, event_key(&1))), &bound_now(state, &1))

    state =
      case hand_off(state, to_wake) do
        :ok ->
          %{state | data: Map.put(state.data, :unwoken, [])}

        # The wake couldn't keep them. Nothing stalls for it: what a receiver
        # waits for is queued, the cursor moves on, and the wake's copies are
        # kept here, whole, and handed over again (:rewake) until it can.
        {:error, reason} ->
          Logger.warning(
            "AtMcp inbound store: the wake couldn't keep #{length(to_wake)} events (#{inspect(reason, limit: 3) |> String.slice(0, 120)}); they're kept here and handed to it again"
          )

          unwoken =
            to_wake
            |> Enum.uniq_by(&event_key/1)
            |> Enum.take(@max_unwoken)

          schedule_rewake(%{state | data: Map.put(state.data, :unwoken, unwoken)})
      end

    accept_handed_off(
      state,
      pending,
      added,
      listen,
      cursor,
      next_seq,
      receipts_after,
      configured(state, unreceived_after)
    )
  end

  # Kept for the wake, bound to the hook and the time it was collected for
  # (AtMcp.Wake.binding/1): a hook that changes meanwhile doesn't get it.
  # A binding that can't be read is kept as none (wake_hook nil): the wake
  # never sends such an event on its own.
  defp bound_now(%{bind: bind}, event) when is_function(bind, 1) do
    if Map.has_key?(event, :wake_hook),
      do: event,
      else: Map.merge(%{wake_hook: nil}, Map.merge(event, bind.(lane(event))))
  rescue
    _ -> Map.put(event, :wake_hook, nil)
  end

  defp bound_now(_state, event), do: event

  defp schedule_rewake(%{rewake_timer: nil} = state),
    do: %{state | rewake_timer: Process.send_after(self(), :rewake, state.rewake_ms)}

  defp schedule_rewake(state), do: state

  defp budget_size(data), do: byte_size(:erlang.term_to_binary(Map.drop(data, @seen_keys)))

  # An account no longer configured keeps no seen set: with the accounts
  # known (account control), only theirs, and events naming no account.
  defp configured(%{account_control: true, data: %{accounts: accounts}}, seen)
       when map_size(accounts) > 0 do
    dids =
      for {_id, %{did: did, disabled: false}} <- accounts,
          is_binary(did),
          into: MapSet.new(),
          do: did

    Map.filter(seen, fn {lane, _} -> lane == :no_account or MapSet.member?(dids, lane) end)
  end

  defp configured(_state, seen), do: seen

  defp hand_off(%{hand_off: nil}, _events), do: :ok
  defp hand_off(_state, []), do: :ok

  defp hand_off(%{hand_off: fun}, events) do
    case fun.(events) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp accept_handed_off(
         state,
         pending,
         added,
         listen,
         cursor,
         next_seq,
         receipts_after,
         unreceived_after
       ) do
    data = %{
      state.data
      | pending: pending,
        cursor: latest(state.data.cursor, cursor),
        next_seq: next_seq,
        receipts: receipts_after
    }

    data = Map.put(data, :unreceived, unreceived_after)

    data =
      Map.put(
        data,
        :woken,
        Enum.reject(Map.get(state.data, :woken, []), &Map.has_key?(pending, &1))
      )

    if lane_full?(state, pending, added) or budget_size(data) > state.max_bytes do
      # The outbox has no room for what a receiver waits for: those stay
      # out, to come again on the next sweep. The wake hears of them now,
      # once (woken), and of what has no receiver, which is recorded as seen.
      woken_keys = Enum.map(added, &event_key/1)

      full =
        state.data
        |> Map.put(:receipts, receipts_after)
        |> Map.put(:unreceived, unreceived_after)
        |> Map.put(
          :woken,
          # Each comes again with every sweep while the outbox is full, so it
          # stays until it is queued, within the seen sets' own budget; the
          # wake also remembers what it delivered.
          Enum.take(Enum.uniq(woken_keys ++ Map.get(state.data, :woken, [])), @max_seen)
        )

      state =
        if budget_size(full) > state.max_bytes,
          do: state,
          else: commit(state, full)

      {:reply, {:error, :full, listen}, state}
    else
      state = commit(state, data)
      send(self(), :drain)
      {:reply, {:ok, listen}, state}
    end
  end

  @impl true
  def handle_info(:announce_runtime, state) do
    if state.account_control and Process.whereis(AtMcp.Accounts),
      do: send(AtMcp.Accounts, :store_ready)

    {:noreply, state}
  end

  # The wake's copies it couldn't keep, handed over again.
  def handle_info(:rewake, state) do
    state = %{state | rewake_timer: nil}

    case Map.get(state.data, :unwoken, []) do
      [] ->
        {:noreply, state}

      events ->
        case hand_off(state, events) do
          :ok -> {:noreply, commit(state, Map.put(state.data, :unwoken, []))}
          {:error, _} -> {:noreply, schedule_rewake(state)}
        end
    end
  end

  def handle_info(:drain, state) do
    if state.drain_timer, do: Process.cancel_timer(state.drain_timer)
    now = state.clock.()

    {state, waiting} =
      state
      |> idle_lane_heads()
      |> Enum.reduce({state, []}, fn {lane, {key, entry}}, {state, waiting} ->
        cond do
          not eligible?(state, entry.event) -> {state, waiting}
          entry.due <= now -> {start_delivery(state, lane, key, entry), waiting}
          true -> {state, [entry.due | waiting]}
        end
      end)

    timer =
      case waiting do
        [] -> nil
        dues -> Process.send_after(self(), :drain, max(Enum.min(dues) - now, 1))
      end

    {:noreply, %{state | drain_timer: timer}}
  end

  def handle_info({:delivered, pid, result}, state) do
    case Enum.find(state.workers, fn {_lane, worker} -> worker.pid == pid end) do
      {lane, worker} ->
        Process.cancel_timer(worker.timer)
        Process.demonitor(worker.ref, [:flush])
        {:noreply, finish(state, lane, result)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case worker_by_ref(state, ref) do
      {lane, worker} ->
        Process.cancel_timer(worker.timer)
        {:noreply, finish(state, lane, {:error, {:worker_exit, reason}})}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:delivery_timeout, ref}, state) do
    case worker_by_ref(state, ref) do
      {lane, worker} ->
        Process.exit(worker.pid, :kill)
        Process.demonitor(ref, [:flush])
        {:noreply, finish(state, lane, {:error, :timeout})}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state),
    do: Enum.each(state.workers, fn {_lane, worker} -> Process.exit(worker.pid, :kill) end)

  defp account_action(:suspend_runtime, state),
    do: {:ok, %{state | starting: MapSet.new(), ready: %{}}}

  # Never call the identity supervisor from Store: its child init calls back
  # into Store to ask whether it may start. Existing readiness is already validated.
  defp account_action(:reset_runtime, state),
    do: {:ok, %{state | starting: MapSet.new()}}

  defp account_action({:register, id}, state) do
    accounts = Map.put_new(state.data.accounts, id, %{did: nil, disabled: false})
    {:ok, commit(state, %{state.data | accounts: accounts})}
  end

  # Not disconnected, and not ready: it may be started again.
  defp account_action({:unpause, id}, state) when is_map_key(state.data.accounts, id) do
    accounts = Map.update!(state.data.accounts, id, &%{&1 | disabled: false})
    {:ok, commit(state, %{state.data | accounts: accounts})}
  end

  defp account_action({:unpause, _id}, state), do: {:ok, state}

  # Without a record an account can't start, as when disconnected; a new
  # registration of its name begins anew. Looked at again here: an account
  # that signed in since the reload chose it has run, and stays as it is,
  # disconnected. It is disabled either way: the reload that removes an
  # account disconnects it first.
  defp account_action({:forget, id}, state) do
    case state.data.accounts[id] do
      %{did: nil} ->
        state = commit(state, %{state.data | accounts: Map.delete(state.data.accounts, id)})

        {:ok,
         %{
           state
           | ready: Map.delete(state.ready, id),
             starting: MapSet.delete(state.starting, id)
         }}

      _ ->
        {:ok, state}
    end
  end

  defp account_action({:starting, id, value}, state) do
    starting =
      if value, do: MapSet.put(state.starting, id), else: MapSet.delete(state.starting, id)

    ready = if value, do: Map.delete(state.ready, id), else: state.ready
    {:ok, %{state | starting: starting, ready: ready}}
  end

  defp account_action({:can_start, id}, state) do
    allowed =
      MapSet.member?(state.starting, id) or
        (Map.has_key?(state.data.accounts, id) and not disabled?(state.data, id))

    {allowed, state}
  end

  # Ready, disconnected (its operator stopped it), or still starting: an
  # account the operator didn't stop is never said to be disconnected.
  defp account_action({:ready, id}, state) do
    result =
      cond do
        disabled?(state.data, id) or alias_disabled?(state.data, id) ->
          {:error, :account_disconnected}

        ready_runtime?(state, id) ->
          :ok

        # Its runtime is on its way (being started, up and not yet ready, or
        # its start to be tried again): starting.
        MapSet.member?(state.starting, id) or AtMcp.Identity.whereis(id) != nil ->
          {:error, :account_starting}

        true ->
          {:error, :account_disconnected}
      end

    {result, state}
  end

  # A late sign-in of an account forgotten meanwhile: refused, as for one
  # disconnected.
  defp account_action({:bind, id, _did}, state)
       when not is_map_key(state.data.accounts, id),
       do: {{:error, :account_disconnected}, state}

  defp account_action({:bind, id, did}, state) do
    record = Map.fetch!(state.data.accounts, id)
    did = did || record.did

    disabled =
      record.disabled or
        (is_binary(did) and
           Enum.any?(state.data.accounts, fn {_, r} -> r.did == did and r.disabled end))

    accounts = Map.put(state.data.accounts, id, %{record | did: did, disabled: disabled})
    {:ok, commit(state, %{state.data | accounts: accounts})}
  end

  defp account_action({:enable, ids, ready}, state) do
    if Enum.all?(ready, fn {id, pid} ->
         is_pid(pid) and Process.alive?(pid) and AtMcp.Identity.whereis(id) == pid
       end) do
      accounts =
        Map.new(state.data.accounts, fn {id, record} ->
          {id, if(id in ids, do: %{record | disabled: false}, else: record)}
        end)

      state = commit(state, %{state.data | accounts: accounts})
      send(self(), :drain)

      {:ok,
       %{
         state
         | ready: Map.merge(state.ready, Map.new(ready)),
           starting: Enum.reduce(ids, state.starting, &MapSet.delete(&2, &1))
       }}
    else
      {{:error, :stale_identity_runtime}, state}
    end
  end

  defp account_action({:disconnect, id}, state) do
    record = Map.fetch!(state.data.accounts, id)

    ids =
      for {other, r} <- state.data.accounts,
          other == id or (is_binary(record.did) and r.did == record.did),
          do: other

    accounts =
      Map.new(state.data.accounts, fn {other, r} ->
        {other, if(other in ids, do: %{r | disabled: true}, else: r)}
      end)

    state = commit(state, %{state.data | accounts: accounts})

    # A killed delivery may have crossed the consumer's acceptance boundary, so
    # its event stays pending. The call answers only after each one is dead.
    {stopped, running} =
      Map.split_with(state.workers, fn {_lane, worker} ->
        disconnected_event?(state.data, Map.fetch!(state.data.pending, worker.key).event)
      end)

    Enum.each(stopped, fn {_lane, worker} -> Process.exit(worker.pid, :kill) end)

    Enum.each(stopped, fn {_lane, worker} ->
      receive do
        {:DOWN, ref, :process, _, _} when ref == worker.ref -> :ok
      end

      Process.cancel_timer(worker.timer)
    end)

    state = %{state | workers: running}

    send(self(), :drain)

    {{:ok, ids},
     %{
       state
       | ready: Map.drop(state.ready, ids),
         starting: Enum.reduce(ids, state.starting, &MapSet.delete(&2, &1))
     }}
  end

  defp ready_runtime?(state, id) do
    pid = state.ready[id]
    is_pid(pid) and Process.alive?(pid) and AtMcp.Identity.whereis(id) == pid
  end

  # Another name for the same account (its DID) that its operator stopped.
  defp alias_disabled?(data, id) do
    case data.accounts[id] do
      %{did: did} when is_binary(did) ->
        Enum.any?(data.accounts, fn {other, r} -> other != id and r.did == did and r.disabled end)

      _ ->
        false
    end
  end

  defp disabled?(data, id) do
    case data.accounts[id] do
      nil ->
        true

      r ->
        r.disabled or
          (is_binary(r.did) and
             Enum.any?(data.accounts, fn {_, a} -> a.did == r.did and a.disabled end))
    end
  end

  defp eligible?(state, event) do
    (not state.account_control or not is_nil(Process.whereis(AtMcp.Accounts))) and
      not disconnected_event?(state.data, event) and runtime_ready?(state, event)
  end

  defp runtime_ready?(%{account_control: false}, _event), do: true

  defp runtime_ready?(state, event) do
    did = event[:matched_did] || event["matched_did"]
    ids = for {id, record} <- state.data.accounts, is_binary(did) and record.did == did, do: id

    ids == [] or
      Enum.any?(ids, fn id ->
        ready_runtime?(state, id)
      end)
  end

  defp disconnected_event?(data, event) do
    did = event[:matched_did] || event["matched_did"]
    is_binary(did) and Enum.any?(data.accounts, fn {_, r} -> r.did == did and r.disabled end)
  end

  # Whether any lane this batch adds to is over its limits once it is added.
  defp lane_full?(_state, _pending, []), do: false

  defp lane_full?(state, pending, added) do
    lanes = MapSet.new(added, &lane/1)

    pending
    |> Enum.reduce(%{}, fn {_key, entry}, usage ->
      lane = lane(entry.event)

      if MapSet.member?(lanes, lane) do
        size = :erlang.external_size(entry.event)
        Map.update(usage, lane, {1, size}, fn {n, bytes} -> {n + 1, bytes + size} end)
      else
        usage
      end
    end)
    |> Enum.any?(fn {_lane, {n, bytes}} ->
      n > state.max_pending or bytes > state.max_lane_bytes
    end)
  end

  # Numbers each new event in the order this call received it. One with no
  # receiver isn't queued: it's recorded as seen, for the wake.
  defp stage(event, {pending, added, unreceived, seq}, receipts, receiver) do
    key = event_key(event)

    cond do
      Map.has_key?(pending, key) or MapSet.member?(receipts, key) ->
        {pending, added, unreceived, seq}

      not receiver.(event) ->
        {pending, added, [event | unreceived], seq}

      true ->
        entry = %{event: event, attempts: 0, due: 0, seq: seq}
        {Map.put(pending, key, entry), [event | added], unreceived, seq + 1}
    end
  end

  # Events that name no account come from no collector (both set matched_did);
  # a host or test can still hand one to the store. They share one lane of
  # their own: ordered among themselves, and never queued behind or ahead of
  # an account's events.
  defp lane(event) do
    case event[:matched_did] || event["matched_did"] do
      did when is_binary(did) -> did
      _ -> :no_account
    end
  end

  # The earliest-accepted pending event of each lane with nothing in flight.
  defp idle_lane_heads(state) do
    Enum.reduce(state.data.pending, %{}, fn {key, %{seq: seq} = entry}, heads ->
      lane = lane(entry.event)

      case heads do
        _ when is_map_key(state.workers, lane) -> heads
        %{^lane => {_, %{seq: earlier}}} when earlier < seq -> heads
        _ -> Map.put(heads, lane, {key, entry})
      end
    end)
  end

  defp start_delivery(state, lane, key, entry) do
    parent = self()

    {pid, ref} =
      :erlang.spawn_opt(
        fn -> send(parent, {:delivered, self(), AtMcp.Deliver.deliver(entry.event)}) end,
        [:link, :monitor]
      )

    timer = Process.send_after(self(), {:delivery_timeout, ref}, state.timeout_ms)
    worker = %{pid: pid, ref: ref, key: key, timer: timer}
    %{state | workers: Map.put(state.workers, lane, worker)}
  end

  defp worker_by_ref(state, ref),
    do: Enum.find(state.workers, fn {_lane, worker} -> worker.ref == ref end)

  defp finish(state, lane, :ok) do
    {%{key: key}, workers} = Map.pop!(state.workers, lane)

    data = %{
      state.data
      | pending: Map.delete(state.data.pending, key),
        receipts: Enum.take([key | state.data.receipts], state.max_receipts)
    }

    state = commit(%{state | workers: workers}, data)
    send(self(), :drain)
    state
  end

  # The failed event keeps its sequence number, so it stays at the head of its
  # lane and the events behind it wait out its backoff.
  defp finish(state, lane, {:error, reason}) do
    {%{key: key}, workers} = Map.pop!(state.workers, lane)
    entry = Map.fetch!(state.data.pending, key)
    attempts = min(entry.attempts + 1, 20)
    delay = min(state.retry_ms * Integer.pow(2, attempts - 1), state.max_retry_ms)
    now = state.clock.()

    # When the event first failed and what the consumer said last, kept with the
    # event so an operator sees a stalled lane, and since when, across restarts.
    entry =
      entry
      |> Map.merge(%{attempts: attempts, due: now + delay, last_error: describe(reason)})
      |> Map.put_new(:failing_since, now)

    # Said once per run of failures, naming the account, not at every try.
    if attempts == 1,
      do:
        Logger.warning(
          "AtMcp inbound delivery for #{inspect(lane)} retained for retry (#{describe(reason)}); said once until it is delivered"
        )

    state =
      commit(%{state | workers: workers}, %{
        state.data
        | pending: Map.put(state.data.pending, key, entry)
      })

    send(self(), :drain)
    state
  end

  # What the operator reads for a failed delivery: the shape of the consumer's
  # answer, short. Its text is left out, because a consumer's answer can carry
  # the event it was sent or its own credentials; the log line keeps it whole.
  defp describe(reason), do: reason |> redact() |> inspect(limit: 10, charlists: :as_lists)

  defp redact(text) when is_binary(text), do: :redacted
  defp redact([_ | _] = list) when is_list(list), do: redact_list(list)

  defp redact(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> redact_list() |> List.to_tuple()

  defp redact(%module{} = struct) when is_atom(module),
    do: Map.merge(struct, struct |> Map.from_struct() |> redact())

  defp redact(map) when is_map(map), do: Map.new(map, fn {k, v} -> {redact(k), redact(v)} end)
  defp redact(other), do: other

  # A list of character codes is text too.
  defp redact_list(list) do
    if :io_lib.printable_unicode_list(list), do: :redacted, else: redact_items(list)
  end

  defp redact_items([head | tail]) when is_list(tail), do: [redact(head) | redact_items(tail)]
  defp redact_items([head | tail]), do: [redact(head) | redact(tail)]
  defp redact_items([]), do: []

  # URI + recipient deduplicates stream and notification collection for the same
  # record. Record updates deliberately do not trigger an extra host wake.
  defp event_key(event) do
    did = event[:matched_did] || event["matched_did"]
    uri = event[:uri] || event["uri"]
    :crypto.hash(:sha256, :erlang.term_to_binary(if uri, do: {did, uri}, else: event))
  end

  defp latest(old, new) when is_integer(new) and new > 0, do: max(old || 0, new)
  defp latest(old, _), do: old

  defp load!(path) do
    case File.read(path) do
      {:ok, binary} ->
        # Decoded without [:safe] on purpose. The checkpoint is a file this
        # module wrote itself, mode 0600 inside its own 0700 state directory;
        # it is not untrusted input. [:safe] guards against atom table
        # exhaustion from a hostile peer, and here it would refuse to start: an
        # event key like :thread_root_uri exists only in the collector module
        # that produced it, and on a fresh VM that module has not been loaded,
        # so a [:safe] decode raises and takes the application down with every
        # pending event still on disk. Preloading the producing modules cannot
        # hold: moving one field between modules would break cold start. Trust
        # in the bytes is not trust in their shape: the structural checks below
        # still reject a damaged checkpoint rather than resetting it.
        %{version: 1, cursor: _, pending: pending, receipts: receipts} =
          data =
          :erlang.binary_to_term(binary)

        true = is_map(pending) and is_list(receipts)
        accounts = Map.get(data, :accounts, %{})

        true =
          is_map(accounts) and
            Enum.all?(accounts, fn {id, r} ->
              is_binary(id) and is_map(r) and is_boolean(r.disabled) and
                (is_nil(r.did) or is_binary(r.did))
            end)

        notifications = Map.get(data, :notifications, %{})

        true =
          is_map(notifications) and
            Enum.all?(notifications, fn {did, watermark} ->
              is_binary(did) and byte_size(did) > 0 and is_integer(watermark) and watermark > 0
            end)

        holds = Map.get(data, :notification_holds, %{})

        true =
          is_map(holds) and
            Enum.all?(holds, fn {did, held} ->
              is_binary(did) and is_map(held) and
                Enum.all?(held, fn {ref, at} -> is_binary(ref) and is_integer(at) end)
            end)

        {pending, next_seq} = sequence!(pending, Map.get(data, :next_seq, 0))

        data
        |> Map.put(:accounts, accounts)
        |> Map.put(:notifications, notifications)
        |> Map.put(:pending, pending)
        |> Map.put(:next_seq, next_seq)

      {:error, :enoent} ->
        %{
          version: 1,
          cursor: nil,
          pending: %{},
          receipts: [],
          accounts: %{},
          notifications: %{},
          next_seq: 0
        }

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: path
    end
  end

  # Checks each pending entry and gives every one an acceptance sequence number.
  #
  # A file written before sequence numbers existed has entries without one. It
  # recorded no acceptance order, so there is none to recover; those entries
  # are numbered in the term order of their keys, after any entry that already
  # has a number. Key order is the same on every load and every VM, so an
  # unnumbered queue restarts in the same order until the next commit writes
  # the numbers down. The format stays version 1 because the fields are
  # additive: a build that predates them ignores them and keeps its queue.
  defp sequence!(pending, next_seq) do
    true = is_integer(next_seq) and next_seq >= 0

    true =
      Enum.all?(pending, fn {_key, entry} ->
        is_map(entry) and is_map(entry.event) and is_integer(entry.attempts) and
          is_integer(entry.due) and
          (not is_map_key(entry, :seq) or (is_integer(entry.seq) and entry.seq >= 0))
      end)

    {numbered, unnumbered} =
      Enum.split_with(pending, fn {_, entry} -> is_map_key(entry, :seq) end)

    seqs = Enum.map(numbered, fn {_, entry} -> entry.seq end)
    true = length(Enum.uniq(seqs)) == length(seqs)
    first = Enum.max([next_seq | Enum.map(seqs, &(&1 + 1))])

    renumbered =
      unnumbered
      |> Enum.sort()
      |> Enum.with_index(first)
      |> Map.new(fn {{key, entry}, seq} -> {key, Map.put(entry, :seq, seq)} end)

    {Map.merge(Map.new(numbered), renumbered), first + map_size(renumbered)}
  end

  defp commit(%{data: data} = state, data), do: state

  defp commit(state, data) do
    tmp = state.path <> ".tmp"
    {:ok, file} = :file.open(String.to_charlist(tmp), [:write, :binary, :raw])

    try do
      File.chmod!(tmp, 0o600)
      :ok = :file.write(file, :erlang.term_to_binary(data))
      :ok = :file.sync(file)
    after
      :file.close(file)
    end

    File.rename!(tmp, state.path)
    %{state | data: data}
  end
end
