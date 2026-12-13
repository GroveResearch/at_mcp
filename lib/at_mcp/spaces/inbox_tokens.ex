defmodule AtMcp.Spaces.InboxTokens do
  @moduledoc """
  Keeps the town AppView reading each running key-holding account's invite
  inbox, so group invites reach its notifications, with as few calls as that
  takes.

  First it makes the account's inbox if it has none (`prepare/1`), on its
  first pass after AtMcp starts: a group can invite only an account whose
  inbox exists, and only the account's own client can make it. A failed
  attempt is tried again after 5 seconds, then twice as long each time up to
  the 100-second pass, until the inbox exists. A session established anew
  for an account with no inbox yet (`renewed/1`), such as an agent's first
  sign-in after its principal approved it, makes it at once and starts that
  backoff again: a group can't invite an agent until it has one, and an
  invite sent to it before is lost (the group host doesn't send it again).

  Then, by how the AppView reads the inbox:

    * **The inbox lists the AppView as a reader** (`AT_MCP_TOWN_INBOX_READER`,
      on unless set to false): AtMcp registers the inbox (`registerSpace`
      without a token) when it makes or finds it, again when the account's
      session is established anew (`renewed/1`), and otherwise every 30
      minutes as a keep-alive. That the AppView recorded the inbox doesn't
      show it reads it, so AtMcp hands it tokens too, as below. A session
      established anew for an inbox a sign-in couldn't list the reader on
      makes another try at listing it.
    * **Either way, and where the reader is off or the account removed it:**
      AtMcp hands the AppView a delegation token for the inbox at most every
      8 minutes, as the web app does. The AppView holds a space credential for 600 seconds
      and takes a client's token only while it is under 50 seconds old, so
      invites read this way can reach the notifications up to about 8
      minutes late: the cost of opting out of the reader.

  The account's groups follow the same rule: a group the AppView is a member
  of (the default on groups.delve.town) has its members space registered
  once, at start and on a new session, with no tokens; a group without the
  AppView gets a token for its members space and each feed at most every 8
  minutes, so an agent hears from it as a person in it does through the web
  app. Whether the AppView is a member comes from the group host's member
  list, looked at again every 30 minutes, which also finds groups joined
  since.

  Each pass also moves an agent's notes from its spaces before the agent
  model into its own space, once (`AtMcp.Spaces.carry_agent_state/1`).

  Whatever the AppView answers, no space gets a token more often than every
  8 minutes, except one at once after the account's session is established
  anew. The pass runs every 100 seconds and checks each account; most passes
  send nothing.
  """

  use GenServer

  require Logger

  @every_ms 100_000
  @first_ms 5_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "How often the pass runs, in milliseconds: it checks each account, and most passes send nothing."
  def every_ms, do: @every_ms

  # A missing inbox that could not be made is tried again sooner than the
  # next pass: 5 s, then twice as long each time, up to the pass itself.
  @retry_first_ms 5_000
  # A new session's account, looked for this often and this many times
  # while it starts (`{:inbox_now, did, tries}`).
  @inbox_now_tries 5
  @inbox_now_again_ms 1_000
  # Where the AppView reads the inbox as a member: a keep-alive registration.
  @keepalive_ms 30 * 60_000
  # Where it doesn't: a delegation token at most this often, as the web app.
  @token_ms 8 * 60_000

  @doc "How often, at most, an inbox's delegation token is handed over."
  def token_ms, do: @token_ms

  @doc "How often an inbox the AppView reads as a member is registered again."
  def keepalive_ms, do: @keepalive_ms

  @doc """
  The account `did`'s session was established anew: register its inbox with
  the AppView again at the next pass, and make it at once if it has none
  yet. A no-op when this isn't running.
  """
  def renewed(did) when is_binary(did), do: GenServer.cast(__MODULE__, {:renewed, did})
  def renewed(_did), do: :ok

  @doc false
  # The state a pass starts from, for tests that drive passes themselves.
  def initial(opts \\ []) do
    {:ok, state} = init(Keyword.put(opts, :first_ms, :infinity))
    state
  end

  @impl true
  def init(opts) do
    every = Keyword.get(opts, :every_ms, @every_ms)
    first = Keyword.get(opts, :first_ms, @first_ms)
    if first != :infinity, do: Process.send_after(self(), :vouch, first)

    {:ok,
     %{
       every: every,
       keepalive: Keyword.get(opts, :keepalive_ms, @keepalive_ms),
       token_every: Keyword.get(opts, :token_ms, @token_ms),
       # How a group's AppView registration is checked again, and the time
       # in milliseconds: tests give their own.
       recheck: Keyword.get(opts, :recheck),
       clock: Keyword.get(opts, :clock),
       last: %{},
       # account id => %{mode: :reader | :tokens, at: when last registered}
       modes: %{},
       renewed: MapSet.new(),
       # account id => %{checked_at, groups: %{group DID => %{member?, spaces, token_at}}}
       groups: %{},
       retry_first: Keyword.get(opts, :retry_first_ms, @retry_first_ms),
       retries: %{},
       # The running accounts, `[{id, effects}]`: tests give their own.
       running: Keyword.get(opts, :running),
       # DID => when the operator was last told its browser sign-in ends soon
       # or ended, or that it has none
       told: %{},
       # DID => when its browser sign-in was last recorded (at_mcp-accounts
       # login, in another process): a newer one is a session established
       # anew.
       signed_in: %{}
     }}
  end

  @impl true
  def handle_cast({:renewed, did}, state) do
    send(self(), {:inbox_now, did, @inbox_now_tries})
    {:noreply, %{state | renewed: MapSet.put(state.renewed, did)}}
  end

  @impl true
  def handle_info(:vouch, state) do
    Process.send_after(self(), :vouch, state.every)

    safely(state, :vouch, fn ->
      {last, state} = vouch_all(state)
      {:noreply, %{state | last: last}}
    end)
  end

  # A session established anew for an account with no inbox yet (its first
  # sign-in after its principal approved it, or after a sign-in that failed
  # before): its inbox is made now, not at the next pass or at the end of a
  # backoff that may be 100 s long. The account may not be listed yet while
  # it starts (`renewed/1` is told from inside its sign-in), so it is looked
  # for again each second, a few times. Only accounts with no inbox yet are
  # asked their DID here; the list of running accounts is read each try.
  def handle_info({:inbox_now, did, tries}, state) do
    safely(state, :inbox_now, fn -> inbox_now(did, tries, state) end)
  end

  # One account's inbox, tried again after a failure, until it exists. Only
  # the retry still due counts: one whose timer was cancelled after it fired
  # (a new session tried at once) or that an attempt since replaced is
  # dropped, so no account ever has two retries running.
  def handle_info({:prepare, id, tag}, state) do
    safely(state, :prepare, fn -> prepare_due(id, tag, state) end)
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A step that raises (the state folder gone or unwritable, say) is
  # logged and dropped, and the state kept: the next pass, 100 s on, tries
  # again. Crashing instead would restart this process at once, retry the
  # same step, and crash again, until the application's supervisor gave up
  # and stopped every account with it.
  defp safely(state, step, fun) do
    fun.()
  rescue
    error -> skipped(state, step, Exception.message(error))
  catch
    :exit, reason -> skipped(state, step, inspect(reason, limit: 5))
  end

  defp skipped(state, step, why) do
    Logger.warning("AtMcp inbox tokens: #{step} skipped, tried again at the next pass: #{why}")
    {:noreply, state}
  end

  defp inbox_now(did, tries, state) do
    found =
      on?() &&
        Enum.find(accounts(state), fn {id, e} ->
          state.modes[id] == nil and account_did(e) == did
        end)

    case found do
      {id, effects} ->
        {:noreply, state |> cancel_retry(id) |> prepare_or_retry(id, effects)}

      _ ->
        if tries > 1,
          do: Process.send_after(self(), {:inbox_now, did, tries - 1}, @inbox_now_again_ms)

        {:noreply, state}
    end
  end

  defp prepare_due(id, tag, state) do
    case state.retries[id] do
      %{tag: ^tag} ->
        state = %{state | retries: Map.update!(state.retries, id, &%{&1 | timer: nil, tag: nil})}

        case on?() && List.keyfind(accounts(state), id, 0) do
          {^id, effects} -> {:noreply, prepare_or_retry(state, id, effects)}
          _ -> {:noreply, %{state | retries: Map.delete(state.retries, id)}}
        end

      _ ->
        {:noreply, state}
    end
  end

  @doc "Whether AtMcp keeps the AppView reading inboxes: town spaces and Spaces on."
  def on? do
    AtMcp.Network.spaces() != nil and AtMcp.Spaces.Helper.available() == :ok
  end

  @doc false
  # One pass over the running accounts that have a login key: each one's
  # inbox is made if it has none, then kept read as its mode says. Answers
  # what each account did, and the state after.
  def vouch_all(state, accounts \\ nil) do
    if on?() do
      now = now_ms(state)
      state = tell_sign_ins(state, now)

      # One account's pass that raises or exits is said (once per run of
      # failures) and skipped; the others' passes, before and after, keep
      # what they did.
      Enum.reduce(accounts || accounts(state), {%{}, state}, fn {id, effects}, {last, state} ->
        try do
          {did_now, state} = pass(state, id, effects, now)
          told(id, :pass, :ok, nil)
          {Map.put(last, id, did_now), state}
        rescue
          error ->
            told(id, :pass, {:error, Exception.message(error)}, "the inbox pass for #{id}")
            {last, state}
        catch
          :exit, reason ->
            told(id, :pass, {:error, reason}, "the inbox pass for #{id}")
            {last, state}
        end
      end)
    else
      {%{}, state}
    end
  end

  defp pass(state, id, effects, now) do
    did = did_of(effects)
    {signed_anew?, state} = signed_in_anew(state, did)
    renewed? = signed_anew? or MapSet.member?(state.renewed, did)
    state = %{state | renewed: MapSet.delete(state.renewed, did)}
    {status, state} = inbox_pass(state, id, effects, now, renewed?)
    state = groups_pass(state, id, effects, now, renewed?)
    carry(id, effects)
    {status, state}
  end

  # An agent handed to another principal carries its records into its new
  # state space (`AtMcp.Spaces.carry_agent_state/2`), so its notes move
  # while it runs, not only at its next note: the old space goes with the
  # old principal's account. Nothing is sent unless its principal changed,
  # which is looked at every 5 minutes.
  defp carry(id, effects) do
    case AtMcp.Effects.spaces(effects, :carry_agent_state, []) do
      {:ok, _} = ok -> told(id, :carry, ok, "carrying the agent's state")
      error -> told(id, :carry, error, "carrying the agent's state")
    end
  catch
    :exit, _ -> :ok
  end

  # The account's groups, as its inbox: the AppView reads a group it is a
  # member of (the default on groups.delve.town) without tokens, so each
  # group's members space is registered once, at start and on a new session;
  # a group without the AppView gets a token for its members space and feeds
  # at most every 8 minutes. Membership is looked at again every 30 minutes,
  # which also finds groups joined since.
  defp groups_pass(state, id, effects, now, renewed?) do
    entry = state.groups[id]

    entry =
      cond do
        is_nil(entry) or renewed? ->
          check_groups(id, effects, true, entry, now, state.keepalive)

        now - entry.checked_at >= state.keepalive ->
          check_groups(id, effects, :new, entry, now, state.keepalive)

        true ->
          entry
      end

    entry = entry && recheck_appview(effects, entry, now, state)

    case entry do
      nil ->
        state

      entry ->
        groups =
          Map.new(entry.groups, fn
            {g, %{member?: true} = info} ->
              {g, info}

            {g, info} ->
              if renewed? or is_nil(info.token_at) or now - info.token_at >= state.token_every do
                Enum.each(info.spaces, &vouch_space(effects, &1))
                {g, %{info | token_at: now}}
              else
                {g, info}
              end
          end)

        %{state | groups: Map.put(state.groups, id, %{entry | groups: groups})}
    end
  end

  defp check_groups(id, effects, register, previous, now, keepalive) do
    known = if previous, do: previous.groups, else: %{}

    register =
      if register == :new, do: {:except, Map.keys(known)}, else: register

    case AtMcp.Effects.spaces(effects, :group_spaces, [[register: register]]) do
      {:ok, found} ->
        # A group first seen here: this account's confirmation of its
        # membership is written if missing (joined elsewhere, or admitted
        # after asking).
        for %{group: g} <- found,
            not Map.has_key?(known, g),
            do: AtMcp.Effects.spaces(effects, :ensure_confirmed, [g])

        registered =
          for %{group: g} <- found, registers?(register, g), do: g

        # The groups registered together now are next checked spread across
        # the keepalive, the last at its end, so none waits longer than the
        # keepalive plus one pass, and they never all come due at once.
        spread =
          registered
          |> Enum.sort()
          |> Enum.with_index(1)
          |> Map.new(fn {g, i} -> {g, now + div(keepalive * i, max(length(registered), 1))} end)

        groups =
          Map.new(found, fn %{group: g} = info ->
            {g,
             %{
               member?: info.member?,
               spaces: info.spaces,
               token_at: get_in(known, [g, :token_at]),
               # When the town AppView's reading of it is next checked.
               hearing_due: spread[g] || get_in(known, [g, :hearing_due]) || now + keepalive
             }}
          end)

        told(id, :groups, {:ok, found}, nil)
        %{checked_at: now, groups: groups}

      {:error, _} = error ->
        told(id, :groups, error, "reading the account's groups failed")
        # Tried again at the next pass when nothing was known yet.
        previous && %{previous | checked_at: now}
    end
  catch
    :exit, _ -> previous
  end

  defp registers?({:except, skip}, g), do: g not in skip
  defp registers?(register, _g), do: register == true

  # Every known group's registration is checked again at the first pass
  # after it comes due: within the keepalive plus one pass of its last check,
  # as their first checks are spread across the keepalive. A check that fails,
  # or whose call exits, is tried again sooner, leaves the last check's
  # record (AtMcp.Spaces.Hearing) as it was, and never stops the others.
  @recheck_retry_ms 5 * 60_000

  defp recheck_appview(effects, entry, now, state) do
    due = for {g, info} <- entry.groups, now >= (info[:hearing_due] || now), do: {g, info}

    results =
      for {g, info} <- due do
        ok? =
          case info.spaces do
            [members | _] when is_binary(members) ->
              case recheck_one(state, effects, g, members) do
                {:ok, _} ->
                  true

                {:error, reason} ->
                  Logger.info(
                    "checking the AppView's reading of #{g} for #{did_of(effects) || "an account"}: #{inspect(reason, limit: 5)}"
                  )

                  false
              end

            _ ->
              false
          end

        {g, ok?}
      end

    # Failures are tried again spread over one more retry interval, so after
    # an outage they don't all come due at once and stay bunched.
    failed = for {g, false} <- results, do: g
    n = max(length(failed), 1)
    retry = min(@recheck_retry_ms, state.keepalive)

    retries =
      failed
      |> Enum.sort()
      |> Enum.with_index()
      |> Map.new(fn {g, i} -> {g, now + retry + div(retry * i, n)} end)

    Enum.reduce(results, entry, fn {g, ok?}, entry ->
      due_at = if ok?, do: now + state.keepalive, else: retries[g]
      put_in(entry, [:groups, g, :hearing_due], due_at)
    end)
  end

  defp recheck_one(state, effects, group, members) do
    case state[:recheck] do
      fun when is_function(fun, 3) -> fun.(effects, group, members)
      _ -> AtMcp.Effects.spaces(effects, :recheck_appview, [group, members])
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp vouch_space(effects, space) do
    AtMcp.Effects.spaces(effects, :vouch_space, [space])
  catch
    :exit, _ -> :failed
  end

  defp inbox_pass(state, id, effects, now, renewed?) do
    case state.modes[id] do
      nil ->
        # A new session doesn't wait out a backoff (`{:inbox_now, did, tries}`).
        if pending_retry?(state, id) and not renewed? do
          {:waiting, state}
        else
          state = if renewed?, do: cancel_retry(state, id), else: state
          state = prepare_or_retry(state, id, effects)
          {if(state.modes[id], do: state.modes[id].mode, else: :no_inbox), state}
        end

      # Registered as a listed reader, and handed tokens too: that the
      # AppView recorded the inbox doesn't yet show it reads it.
      %{mode: :reader, at: at} when not renewed? and now - at < state.keepalive ->
        {_status, state} = token(state, id, effects, now, false)
        {:reader, state}

      %{mode: :reader} ->
        keep_alive(state, id, effects, now, renewed?)

      %{mode: :tokens, listed: false} when renewed? ->
        # Signed in anew: an inbox a sign-in couldn't list the reader on
        # gets it now, if this one can; then tokens as before.
        # (prepare_or_retry hands its token.)
        state = prepare_or_retry(state, id, effects)
        {if(state.modes[id], do: state.modes[id].mode, else: :no_inbox), state}

      %{mode: :tokens, listed: false} ->
        # The inbox doesn't list the AppView: tokens are the only way.
        token(state, id, effects, now, renewed?)

      %{mode: :tokens, at: at} ->
        # Listed, but the AppView wouldn't read it as a member: now and
        # then, see whether it does again.
        if renewed? or now - at >= state.keepalive,
          do: keep_alive(state, id, effects, now, renewed?),
          else: token(state, id, effects, now, false)
    end
  end

  # Registers the inbox without a token where it lists the AppView; any
  # answer but `registered` falls back to tokens.
  defp keep_alive(state, id, effects, now, renewed?) do
    token_at = get_in(state.modes, [id, :token_at])

    case register(effects) do
      "registered" ->
        state = put_mode(state, id, :reader, now, token_at, true)
        {_status, state} = token(state, id, effects, now, renewed?)
        {"registered", state}

      _other ->
        state |> put_mode(id, :tokens, now, token_at, true) |> token(id, effects, now, renewed?)
    end
  end

  # A delegation token, at most every 8 minutes for the inbox, whatever the
  # AppView answers; once at once after the session is established anew.
  defp token(state, id, effects, now, renewed?) do
    token_at = get_in(state.modes, [id, :token_at])

    if renewed? or is_nil(token_at) or now - token_at >= state.token_every do
      status = vouch(effects)
      {status, put_in(state.modes[id][:token_at], now)}
    else
      {:tokens, state}
    end
  end

  defp put_mode(state, id, mode, now, token_at, listed),
    do: %{
      state
      | modes:
          Map.put(state.modes, id, %{mode: mode, at: now, token_at: token_at, listed: listed})
    }

  # Its backoff ends: the next failure waits 5 s again.
  defp cancel_retry(state, id) do
    case state.retries[id] do
      %{timer: timer} when timer != nil -> Process.cancel_timer(timer)
      _ -> :ok
    end

    %{state | retries: Map.delete(state.retries, id)}
  end

  defp pending_retry?(state, id), do: match?(%{timer: t} when t != nil, state.retries[id])

  # The time, in milliseconds: the clock a test gives, else the monotonic one.
  defp now_ms(%{clock: clock}) when is_function(clock, 0), do: clock.()
  defp now_ms(_state), do: System.monotonic_time(:millisecond)

  defp prepare_or_retry(state, id, effects) do
    case prepared(id, effects) do
      {:ok, notifications} ->
        # Once at start, beside the inbox: an agent with a confirmed
        # principal carries the Automation label (`automation_label_if_agent/1`).
        label(id, effects)
        # Beside it, the agent inbox, made and registered so agents' requests
        # and principals' notices reach the account as notifications
        # (`AtMcp.Spaces.prepare_agent_inbox/1`). The tools that write there
        # make it too, so a failure here costs only the notifications.
        agent_inbox(id, effects)

        # Registered as a listed reader when the inbox was made or found, or
        # not: tokens from this pass on, either way.
        mode = if notifications == "registered", do: :reader, else: :tokens
        # "off": the inbox doesn't list the AppView.
        listed = notifications != "off"
        now = now_ms(state)

        state = %{
          put_mode(state, id, mode, now, nil, listed)
          | retries: Map.delete(state.retries, id)
        }

        # Tokens either way: that the AppView recorded the inbox doesn't yet
        # show it reads it.
        state |> token(id, effects, now, false) |> elem(1)

      :failed ->
        delay = next_delay(state.retries[id], state.retry_first, state.every)

        # At the pass's own length the pass tries it; sooner, a timer does.
        tag = make_ref()

        timer =
          if delay < state.every, do: Process.send_after(self(), {:prepare, id, tag}, delay)

        retry = %{delay: delay, timer: timer, tag: if(timer, do: tag)}
        %{state | retries: Map.put(state.retries, id, retry)}
    end
  end

  @doc false
  # How long after a failed attempt to make an inbox the next one comes.
  def next_delay(%{delay: previous}, _first, every), do: min(previous * 2, every)
  def next_delay(_none, first, _every), do: first

  defp accounts(%{running: running}) when is_function(running, 0), do: running.()
  defp accounts(_state), do: running()

  defp running do
    for(
      id <- AtMcp.Identities.list_ids(),
      effects = AtMcp.Identity.effects_name(id),
      effects != nil,
      do: {id, effects}
    )
    |> with_key_or_sign_in()
  end

  @doc false
  # Of `accounts` (`[{id, effects}]`), those with a login key or a browser
  # sign-in: the ones a pass works for. Public for a test.
  def with_key_or_sign_in(accounts) do
    for {_id, effects} = account <- accounts,
        key?(effects) or signed_in?(effects),
        do: account
  end

  # An account with no login key, signed in in a browser
  # (`at_mcp-accounts login`) and not yet past its end.
  defp signed_in?(effects) do
    case did_of(effects) do
      did when is_binary(did) ->
        match?(%{status: s} when s in ["active", "renew_soon"], AtMcp.Spaces.SignIns.status(did))

      _ ->
        false
    end
  end

  @tell_every_ms 24 * 60 * 60 * 1000

  # A browser sign-in must never lapse silently: from two days before its
  # end, and once it has ended, the operator's log says so once a day; an
  # account with no login key and no sign-in is told once that groups and
  # notes need one, instead of failing in each pass.
  # A browser sign-in saved by at_mcp-accounts login (its own process) since
  # the last pass: the running service treats it as a session established
  # anew. The first look only notes it.
  defp signed_in_anew(state, did) when is_binary(did) do
    at =
      case AtMcp.Spaces.SignIns.get(did) do
        %{signed_in_at: at} -> DateTime.to_unix(at)
        _ -> nil
      end

    seen = Map.get(state.signed_in, did, :unseen)
    anew? = seen != :unseen and is_integer(at) and at != seen
    {anew?, %{state | signed_in: Map.put(state.signed_in, did, at)}}
  rescue
    _ -> {false, state}
  end

  defp signed_in_anew(state, _did), do: {false, state}

  defp tell_sign_ins(state, now) do
    for id <- AtMcp.Identities.list_ids(),
        effects = AtMcp.Identity.effects_name(id),
        effects != nil,
        did = did_of(effects),
        is_binary(did),
        key_state(effects) == false,
        reduce: state do
      state ->
        told = state.told[did]
        due? = is_nil(told) or now - told >= @tell_every_ms

        case {AtMcp.Spaces.SignIns.status(did), due?} do
          {_, false} ->
            state

          {%{status: "active"}, _} ->
            state

          {%{status: "renew_soon", until: until}, true} ->
            Logger.warning(
              "the OAuth sign-in for account #{id} (#{did}) ends at #{until}: run at_mcp-accounts login #{id} before then, or its groups, notes and invite inbox stop"
            )

            %{state | told: Map.put(state.told, did, now)}

          {%{status: "ended", until: until}, true} ->
            Logger.warning(
              "the OAuth sign-in for account #{id} (#{did}) ended at #{until}: its groups, notes and invite inbox are stopped until at_mcp-accounts login #{id}"
            )

            %{state | told: Map.put(state.told, did, now)}

          {nil, true} when is_nil(told) ->
            Logger.info(
              "account #{id} (#{did}) signs in with an app password: its groups, notes and invite inbox need an OAuth sign-in, at_mcp-accounts login #{id}"
            )

            %{state | told: Map.put(state.told, did, now)}

          _ ->
            state
        end
    end
  end

  defp key?(effects), do: key_state(effects) == true

  # Whether the account has a login key: true, false, or :unknown where the
  # keys folder can't be made or read (gone, or a file in its place). An
  # unknown key isn't used, and isn't taken for no key either (no "sign in
  # in a browser" for an account that has one). Said once, and again only
  # after a read has worked.
  defp key_state(effects) do
    case AtMcp.Effects.session_did(effects) do
      did when is_binary(did) -> key_state_for(did)
      _ -> false
    end
  catch
    # The session didn't answer: not known to have no key.
    :exit, _ -> :unknown
  end

  # Warned once per account while its key stays unreadable; said again only
  # after a look at it has worked.
  defp key_state_for(did) do
    known = AtMcp.Spaces.Login.key?(did)
    Process.delete({__MODULE__, :keys_unreadable, did})
    known
  rescue
    error ->
      unless Process.get({__MODULE__, :keys_unreadable, did}) do
        Process.put({__MODULE__, :keys_unreadable, did}, true)

        Logger.warning(
          "AtMcp inbox tokens: the login key of #{did} can't be read: #{Exception.message(error)} (said once; looked for again each pass, and said again only after it has worked)"
        )
      end

      :unknown
  catch
    :exit, _ -> :unknown
  end

  defp label(id, effects) do
    case AtMcp.Effects.spaces(effects, :automation_label_if_agent, []) do
      {:ok, _} = ok -> told(id, :label, ok, "the Automation label")
      error -> told(id, :label, error, "the Automation label")
    end
  catch
    :exit, _ -> :ok
  end

  defp agent_inbox(id, effects) do
    case AtMcp.Effects.spaces(effects, :prepare_agent_inbox, []) do
      {:ok, _} = ok -> told(id, :agent_inbox, ok, "the agent inbox")
      error -> told(id, :agent_inbox, error, "making the account's agent inbox")
    end
  catch
    :exit, _ -> :ok
  end

  @doc false
  # Makes the account's inbox, with the town AppView as its listed reader
  # where that is on, and registers it with the AppView.
  def prepare(effects) do
    # Called on its own, with no account id: keyed on its Effects server.
    case prepared({:effects, effects}, effects) do
      {:ok, _notifications} -> :ok
      :failed -> :failed
    end
  end

  # As prepare/1, with whether the AppView then reads the inbox as a member
  # (`"registered"`) or not.
  defp prepared(id, effects) do
    case AtMcp.Effects.spaces(effects, :prepare_inbox, []) do
      {:ok, %{notifications: notifications}} = ok ->
        told(id, :inbox, ok, nil)
        {:ok, notifications}

      {:error, _} = error ->
        told(id, :inbox, error, "making the account's invite inbox failed")
        :failed
    end
  catch
    :exit, _ -> :failed
  end

  # The keep-alive registration, without a token: the AppView's answer.
  defp register(effects) do
    case AtMcp.Effects.spaces(effects, :register_inbox_now, []) do
      {:ok, status} -> status
      {:error, _reason} -> :failed
    end
  catch
    :exit, _ -> :failed
  end

  defp did_of(effects) do
    AtMcp.Effects.session_did(effects)
  catch
    :exit, _ -> nil
  end

  # The account's DID before its session is stored too: the one it is bound
  # to, else its session's.
  defp account_did(effects) do
    AtMcp.Effects.expected_did(effects) || AtMcp.Effects.session_did(effects)
  catch
    :exit, _ -> nil
  end

  @doc false
  def vouch(effects) do
    case AtMcp.Effects.spaces(effects, :vouch_inbox, []) do
      {:ok, %{status: status}} ->
        status

      {:error, %AtMcp.Effects.Failure{detail: "SpaceNotFound"}} ->
        :no_inbox

      {:error, reason} ->
        Logger.info(
          "handing the town AppView an inbox token for #{did_of(effects) || "an account"} failed: #{inspect(reason, limit: 5)}"
        )

        :failed
    end
  catch
    :exit, _ -> :failed
  end

  # A pass that fails says so once, in words, and not again each pass until
  # the same step has worked again: a session that can't be refreshed
  # otherwise fills the log every pass with the same line.
  # Keyed on the account's id, which stays the same across its sessions.
  @doc false
  def told(id, what, result, words) do
    key = {__MODULE__, :failing, what, id}

    case result do
      {:error, reason} ->
        if Process.get(key) != true do
          Process.put(key, true)

          Logger.info(
            "#{words}: #{said(reason)} (said once; tried again each pass, and said again only after it has worked)"
          )
        end

        :ok

      _ ->
        Process.delete(key)
        :ok
    end
  end

  defp said(%AtMcp.Effects.Failure{message: m}) when is_binary(m) and m != "", do: m
  defp said(%AtMcp.Effects.Failure{detail: d}) when not is_nil(d), do: to_string(d)
  defp said(reason) when is_atom(reason), do: to_string(reason)
  defp said(reason) when is_binary(reason), do: reason
  defp said(reason), do: inspect(reason, limit: 5)
end
