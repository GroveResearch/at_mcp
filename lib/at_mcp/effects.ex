defmodule AtMcp.Effects do
  @moduledoc """
  The owner of one account: its session, its write policy and the work done
  as it.

  Each configured account is one process. (Two configured accounts that log in
  to the same DID are two owners today, so their writes are not ordered with
  each other; `decisions.md` records the limit.) It holds the backend session (ProtoRune or a
  test double), the credentials, the login count and the write quota server,
  and it runs every call on the account in a task of its own. The tasks are
  linked to the owner, so the work stops when the owner stops. The owner itself
  never waits on a service; it starts tasks, keeps their deadlines and answers
  callers.

  ## What runs when

  - **Writes** run one at a time, in the order they reached the owner. Order is
    what the account's readers see (a reply before the reply to it, a like
    before its undo), and a write's quota reservation belongs with its dispatch.
    A write that does not count against the quota still takes this lane.
  - **Reads** start as soon as they arrive and do not wait behind a write. A
    read changes nothing on the account, so it neither needs the write order nor
    can disturb it. A notification sweep is one read per page, so it never holds
    the account between pages either.
  - **The session** has one lane of its own: at most one login or refresh at a
    time, and every call that needs it waits for that one and shares its result.
    On a refused credential (`AtMcp.Effects.Failure` kind `:auth_refused`) the
    call asks the owner to recover the session — refresh, or log in again with
    the app password — and retries once, so a long session does not end when
    its access token expires.

  ## Write quota

  Every embedding and configured identity uses the durable account-wide
  `AtMcp.WriteQuota`, shared by every client and alias of that DID, under
  this account's own limit (`:write_limit`, `:write_window_seconds`) or, where
  it sets none, the quota server's. The quota bounds what the account
  publishes, so only the verbs in `publishing/0` —
  post, reply, repost, put_record and delete_record — reserve before dispatch; every other write goes out
  without spending one. Failed and ambiguous backend attempts consume their
  reservation. Hosts own activity limits.

  ## Deadline

  Every account call answers within `call_deadline/0`, counted from the moment
  the caller asks. A service that stops answering holds its request for as long
  as the HTTP client allows, and a caller that gives up first — the MCP endpoint
  abandons a tool call after a fixed time — learns nothing about a write it
  abandoned. So the owner answers at the deadline with what it knows:

  - a call still waiting for the account changed nothing:
    `:call_deadline_exceeded`;
  - a running call is stopped; a write that reached the backend is
    `{:write_outcome_unknown, :call_deadline_exceeded}`, a read whose request
    went to the service is `{:call_deadline_exceeded, :sent}`, and anything
    else is `:call_deadline_exceeded`.

  The caller waits `@answer_grace_ms` past the deadline for that answer, which
  covers the owner's own scheduling and nothing else; the longest any caller
  waits is `answered_within/0`. If the owner stops before answering, a write
  its task had sent, or whose task is not seen to stop, is unknown, and any
  other call changed nothing (`:account_runtime_unavailable`). A task marks a
  write as sent before its last deadline check and never sends after the
  deadline, so a caller that stopped waiting without a mark cannot be followed
  by a late write; a write stopped at that check reads as unknown.
  """

  use GenServer
  require Logger

  @type t :: pid() | atom() | {:via, module(), term()} | {atom(), node()}

  # The scheduling delay a caller allows the owner, and bounds two waits: past
  # the deadline for the owner's answer, and, if the owner stops instead, for
  # the call's task to be seen to stop. A caller is therefore answered within
  # the deadline plus twice this (`answered_within/0`), which the MCP endpoint's
  # limit is derived from.
  @answer_grace_ms 1_000

  # Messages between a caller, the owner and the owner's tasks.
  @call :at_mcp_effects_call
  # How long a call doesn't sign in again with a login key the PDS refused
  # The first hold is short, so a takedown reversed or an agent started
  # again is seen within about half a minute; each refusal after doubles it,
  # up to 10 minutes, so a stopped agent can't spend the address's sign-ins.
  # (`:key_refused_hold_ms`, the first, only for tests.)
  @key_refused_first_ms 30_000
  @key_refused_cap_ms 10 * 60_000
  @doc false
  # The refused-key hold: the first, and the most any one grows to.
  def key_refused_backoff, do: {@key_refused_first_ms, @key_refused_cap_ms}

  defp key_refused_first_ms,
    do: Application.get_env(:at_mcp, :key_refused_hold_ms, @key_refused_first_ms)

  @doc """
  Start the owner of one account.

  Options:
  - `:backend` — module implementing `AtMcp.Effects.Backend` (default ProtoRune)
  - `:backend_state` — preloaded session/state (skips needing login for mocks)
  - `:write_quota` — durable account quota server (default AtMcp.WriteQuota); nil is refused
  - `:write_limit` / `:write_window_seconds` — this account's own write limit
    and window, positive integers; either left out is the quota server's
  - `:expected_did` — require this account DID on every session it accepts
  - `:name` — process name
  - `:logged_in` — mark already connected when `backend_state` is set
  - `:handle` / `:password` — optional identity credentials; without them
    the account logs in only when a caller supplies them
  """
  def start_link(opts \\ []) do
    backend = Keyword.get(opts, :backend, AtMcp.Effects.ProtoRune)

    quota = Keyword.get(opts, :write_quota, AtMcp.WriteQuota)

    if is_nil(quota),
      do: raise(ArgumentError, "write_quota must name a durable account quota server")

    write_limits = write_limits!(opts)

    if Enum.any?(
         [:max_writes_per_turn, :max_posts_per_turn, :require_turn],
         &Keyword.has_key?(opts, &1)
       ),
       do:
         raise(
           ArgumentError,
           "turn options were removed; configure AtMcp.WriteQuota and host activity limits"
         )

    backend_state = Keyword.get(opts, :backend_state)
    logged_in? = Keyword.get(opts, :logged_in, not is_nil(backend_state))

    credentials =
      case {Keyword.get(opts, :handle), Keyword.get(opts, :password),
            Keyword.get(opts, :key_file)} do
        # The account's own login key, when it has one, over any saved app
        # password: it logs in to an OAuth session through the Spaces helper
        # (`AtMcp.Spaces.Login`), which serves the public app too. A stop by
        # its principal ends every app password, never the key, so an agent
        # its principal starts again signs in with what still works.
        {h, _, k} when is_binary(h) and h != "" and is_binary(k) and k != "" ->
          %{handle: h, key_file: k, did: Keyword.get(opts, :expected_did)}

        # The DID rides along: a refused app password falls back to a key
        # found for it (`key_instead/3`).
        {h, p, _} when is_binary(h) and h != "" and is_binary(p) and p != "" ->
          %{handle: h, password: p}
          |> Map.merge(
            if(is_binary(Keyword.get(opts, :expected_did)),
              do: %{did: Keyword.get(opts, :expected_did)},
              else: %{}
            )
          )

        _ ->
          nil
      end

    credentials = retain_service(credentials, opts)

    state = %{
      identity_id: Keyword.get(opts, :identity_id),
      expected_did: Keyword.get(opts, :expected_did),
      identity_error: nil,
      # Why the account's own way in was last refused (its login key, or
      # the account deactivated), until it next signs in: `stopped/1`.
      stopped: nil,
      # The refusal that said it, for who stopped it and when (`stopped_by/1`).
      stopped_failure: nil,
      # The refusal of its login key and when (`key_refused`): a call doesn't
      # sign in again with that key for `@key_refused_hold_ms`.
      key_refused: nil,
      # A stop the PDS said to a sign-in (`AgentStopped`) or a
      # saved app password it refused, and when (`{failure, at, hold}`): no
      # sign-in for `hold` ms, doubling from 30 s to 10 min, so a stopped
      # agent isn't signed in every few seconds (#524). Cleared by a sign-in
      # that works, a start seen here (`started/1`), or a reload.
      sign_in_hold: nil,
      backend: backend,
      backend_state: backend_state,
      login_count: if(logged_in?, do: 1, else: 0),
      logged_in?: logged_in?,
      credentials: credentials,
      write_quota: quota,
      write_limits: write_limits,
      # Calls by id: %{from, caller, lane, fun, deadline_at, timer, task, dispatched}.
      calls: %{},
      # Task monitor ref => call id, for every running call.
      tasks: %{},
      # Caller monitor ref => call id, for every call not yet answered.
      callers: %{},
      # Write calls waiting for the one running write, oldest first.
      writes: :queue.new(),
      write: nil,
      # The one login or refresh in progress, with everyone waiting for it.
      session_task: nil,
      # The server notices heard this session, in memory only
      # (AtMcp.ServerNotices).
      server_notices: %AtMcp.ServerNotices{},
      # When the PDS was last asked whether a newer at_mcp is out, in
      # monotonic ms (AtMcp.UpgradeNotice).
      upgrade_read_at: nil,
      # The PDS's last answer that this agent may act, and when it came
      # (`{answer, monotonic ms}`), held for `AtMcp.AgentState.ttl_ms/0` in
      # memory only. nil when there is none or it was dropped.
      agent_state: nil,
      # Counts each drop of the held answer: an ask that began before a drop
      # (a refusal for an agent reason, a start) is not held after it.
      agent_state_gen: 0
    }

    state =
      if not is_nil(backend_state) and not identity_matches?(state, backend_state),
        do: reject_identity(state),
        else: state

    name_opts =
      case Keyword.get(opts, :name) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, state, name_opts)
  end

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent
    }
  end

  @doc "Login once. Subsequent calls reuse the session and do not bump login_count."
  def login(effects, opts \\ []),
    do: run(effects, :read, fn -> GenServer.call(owner(), {:login, opts}, :infinity) end)

  @doc false
  # Authentication prepares a runtime that is not yet ready. Only Accounts can
  # subsequently bind it and make it ready; this entry point cannot read or write account records.
  # `priority: true` only for a login the account's operator asked for
  # (starting, reconnecting or reloading it): neither the refused-key hold
  # nor at_mcp's own sign-in budget holds it back, only the PDS's own 429.
  # at_mcp's own retries of a failed start ask without it.
  def authenticate(effects, opts \\ []) do
    login = if Keyword.get(opts, :priority) == true, do: [priority: true], else: []

    run(effects, :read, fn -> GenServer.call(owner(), {:login, login}, :infinity) end,
      ready_check: false
    )
  end

  def quota_status(effects) do
    state = state(effects)
    AtMcp.WriteQuota.status(state.write_quota, did_of(state.backend_state), state.write_limits)
  end

  @doc false
  # The account's own limits, as `AtMcp.WriteQuota.reserve/3` takes them.
  # An option left out is the quota server's. An explicit nil is refused, as
  # `AtMcp.Identities.start_identity/1` says, not read as left out.
  def write_limits!(opts) do
    limits =
      for {option, key} <- [write_limit: :limit, write_window_seconds: :window_seconds],
          Keyword.has_key?(opts, option),
          do: {key, Keyword.get(opts, option)}

    if AtMcp.WriteQuota.valid_limits?(limits),
      do: limits,
      else: raise(ArgumentError, "write_limit and write_window_seconds must be positive integers")
  end

  def login_count(effects), do: state(effects).login_count

  @doc "DID of the logged-in session, or nil."
  def session_did(effects), do: did_of(state(effects).backend_state)

  @doc "The immutable account binding required by named shared connections."
  def expected_did(effects), do: state(effects).expected_did

  @doc "The DID of the account this session acts as, or nil before it has one."
  def account_did(effects), do: did_of(state(effects).backend_state)

  @doc """
  Why the account's last sign-in was refused for the account itself (the
  service's error, such as `key_refused`), or nil: kept until it next
  signs in.
  """
  def stopped(effects), do: Map.get(state(effects), :stopped)

  @doc """
  Who stopped the account and since when, as its PDS said it in the
  refusal kept with `stopped/1` (`AtMcp.StopSaid`), or nil.
  """
  def stopped_by(effects) do
    state = state(effects)

    kept =
      case Map.get(state, :key_refused) do
        {failure, _, _} -> AtMcp.StopSaid.from(failure)
        _ -> nil
      end

    # The newer refusal names it where the key's didn't.
    AtMcp.StopSaid.from(Map.get(state, :stopped_failure)) || kept
  end

  @doc """
  While a refused sign-in isn't tried again: in how many seconds the next
  call signs in (`:seconds`), and whether the account signs in with only an
  app password (`:password_only`). nil when nothing holds it.

  A start made elsewhere isn't seen before then, so a stop is said with it
  (#644).
  """
  def sign_in_held(effects), do: GenServer.call(effects, :sign_in_held)

  @doc """
  A new login key for `did` was just enrolled on this installation (its
  principal started it again, or enrolled a key): every running account
  bound to `did` drops its hold on the old key's refusal, so its next call
  or sweep signs in with the new key at once instead of waiting out the
  hold. Nothing is signed here; an account that isn't running, or a
  runtime without accounts, is left alone.
  """
  def key_enrolled(did) when is_binary(did) do
    if Process.whereis(AtMcp.Identity.Registry) do
      AtMcp.Identity.Registry
      |> Registry.select([{{{:effects, :_}, :"$1", :_}, [], [:"$1"]}])
      |> Enum.each(&key_enrolled(&1, did))
    end

    :ok
  end

  @doc false
  def key_enrolled(effects, did), do: GenServer.cast(effects, {:key_enrolled, did})

  @doc """
  The agent `did` was just seen started: an account running here bound to
  `did` drops a stop's sign-in hold, so its next call signs in at once.
  Nothing is signed here.

  `:start` (a principal's `start_agent` here, which restores the agent's
  own key) drops the refused key's hold too; `:listed` (`listAgents`
  showing it active) drops only the stop's, since an approved Replace key
  lifts the stop while the key this runtime holds stays revoked.
  """
  def started(did, how \\ :start)

  def started(did, how) when is_binary(did) and how in [:start, :listed] do
    if Process.whereis(AtMcp.Identity.Registry) do
      AtMcp.Identity.Registry
      |> Registry.select([{{{:effects, :_}, :"$1", :_}, [], [:"$1"]}])
      |> Enum.each(&GenServer.cast(&1, {:started, did, how}))
    end

    :ok
  end

  def started(_did, _how), do: :ok

  @doc "Whether the account's first sign-in is still under way: it has never had a session yet."
  def starting?(effects) do
    case state(effects) do
      %{login_count: 0, logged_in?: false, signing_in?: true} -> true
      _ -> false
    end
  end

  @doc "Whether Effects currently holds a live backend session."
  def logged_in?(effects), do: state(effects).logged_in?

  @doc "Whether the account signs in with its login key alone, through the Spaces helper."
  def signs_in_with_key?(effects) do
    case state(effects).credentials do
      %{key_file: k} = c when is_binary(k) -> not is_binary(Map.get(c, :password))
      _ -> false
    end
  end

  @doc """
  Whether this agent may act now, asked fresh of its PDS
  (`AtMcp.AgentState`): `{:ok, answer}`, `{:error, failure}`, or `:skip`
  for an account that isn't asked about (it doesn't sign in with a login
  key, or the network has no town agents). The answer replaces the one held.
  """
  def agent_state(effects) do
    run(effects, :read, fn ->
      with {:ok, backend, session} <- ready_session() do
        agent_state_now(backend, session, true)
      end
    end)
  end

  @doc "The account's login key file, or nil when it signs in another way."
  def key_file(effects) do
    case state(effects).credentials do
      %{key_file: k} when is_binary(k) -> k
      _ -> nil
    end
  end

  @doc "Whether Effects has identity credentials for eager login."
  def credentials?(effects), do: has_credentials?(state(effects))

  @doc "The durable write quota server this account reserves from."
  def write_quota(effects), do: state(effects).write_quota

  def session_handle(effects) do
    state = state(effects)
    session = state.backend_state || %{}

    Map.get(session, :handle) || Map.get(session, "handle") ||
      (state.credentials && state.credentials.handle)
  end

  # --- reads ---

  def get_membership(effects) do
    with_session(effects, fn backend, session ->
      if function_exported?(backend, :get_membership, 1),
        do: backend.get_membership(session),
        else:
          {:error,
           AtMcp.Effects.Failure.new(:refused,
             detail: :membership_not_supported
           )}
    end)
  end

  @doc """
  Recent notifications. With `grouped: true`, grouped as the app's
  Notifications screen shows them (`notification.getGroupedNotifications`),
  from one of its tabs (`feed`, `"all"` when nil); `reasons` is the ungrouped
  read's alone, and `feed` the grouped one's.
  """
  def list_notifications(effects, opts \\ []) do
    {grouped, opts} = Keyword.pop(opts, :grouped)
    {feed, opts} = Keyword.pop(opts, :feed)
    # The notification poller's window (`AtMcp.Notifications`), in
    # microseconds: a group post indexed before it isn't checked.
    {decide_since, opts} = Keyword.pop(opts, :decide_since)

    if grouped == true do
      with :ok <- served("notification.getGroupedNotifications"),
           :ok <-
             only_with(
               opts[:reasons],
               false,
               "reasons",
               "the grouped notifications filter by feed, not by reason"
             ),
           :ok <- grouped_feed(feed),
           {:ok, opts} <- page_options(Keyword.delete(opts, :reasons)) do
        with_session(effects, fn backend, session ->
          # No group posts come grouped, so `group_takedowns/4` has nothing to
          # decide here: the town's dataplane adds space notifications only
          # to listNotifications and getUnreadCount, and only when asked with
          # includeSpaces, which this read doesn't send.
          backend.get_grouped_notifications(session, Keyword.put(opts, :feed, feed || "all"))
        end)
      end
    else
      with :ok <-
             only_with(
               feed,
               false,
               "feed",
               "feed reads the grouped notifications; give grouped true"
             ),
           {:ok, opts} <- page_options(opts) do
        with_session(effects, fn backend, session ->
          with {:ok, page} <- backend.list_notifications(session, opts),
               do:
                 {:ok,
                  page
                  |> name_invite_groups(backend, session)
                  |> group_takedowns(backend, session, decide_since)
                  |> levels_served(backend, session)
                  |> inbox_notice(session)}
        end)
      end
    end
  end

  # Every group post the AppView answers was asked for by its group's level
  # (L40), and is passed on as it is. An AppView without the levels' methods
  # (not served) marks the page, for a busy group's posts to be left out as
  # before. Where whether it serves them is unknown, the page is marked so
  # too: its group posts are kept, but wake no one.
  defp levels_served(%{items: items} = page, backend, session) when is_list(items) do
    if AtMcp.Network.spaces() &&
         Enum.any?(items, &((&1[:reason] || &1["reason"]) == "space-post")) do
      case backend.spaces(session, :levels_state, []) do
        state when state in [:served, {:ok, :served}] ->
          page

        state when state in [:not_served, {:ok, :not_served}] ->
          Map.put(page, :levels_missing, true)

        _ ->
          Map.put(page, :levels_unknown, true)
      end
    else
      page
    end
  rescue
    _ -> Map.put(page, :levels_unknown, true)
  end

  defp levels_served(page, _backend, _session), do: page

  # A group's invite names the group as its author, from the AppView's view
  # of the group's account, which may have no name or handle: the group host
  # names it, as get_group_invites shows it. Without the group host the
  # notification stays as the AppView gave it.
  # The one-time notice about the account's inbox's reader, owed since
  # AtMcp made the inbox (`AtMcp.Spaces.prepare_inbox/1`): said by the first
  # get_notifications or get_group_invites after it.
  defp inbox_notice(%{} = page, session) do
    with %{} <- AtMcp.Network.spaces(),
         %{did: did} when is_binary(did) <- session,
         notice when is_binary(notice) <- AtMcp.Spaces.take_notice(did) do
      Map.put(page, :notice, notice)
    else
      _ -> page
    end
  end

  defp inbox_notice(page, _session), do: page

  defp name_invite_groups(%{items: items} = page, backend, session) when is_list(items) do
    dids =
      for %{reason: "space-invite"} = item <- items,
          did = invite_group_did(item),
          uniq: true,
          do: did

    with [_ | _] <- dids,
         %{} <- AtMcp.Network.spaces(),
         {:ok, %{} = named} <- backend.spaces(session, :invite_groups, [dids]) do
      %{
        page
        | items:
            Enum.map(items, fn item ->
              case {item[:reason], named[invite_group_did(item)]} do
                {"space-invite", %{} = group} ->
                  item
                  |> Map.put(:author, group.handle || item[:author])
                  |> Map.put(:display_name, group.display_name || item[:display_name])

                _ ->
                  item
              end
            end)
      }
    else
      _ -> page
    end
  end

  defp name_invite_groups(page, _backend, _session), do: page

  # A group post's notification carries the town AppView's preview of its
  # text and its author, kept from when the post was made. Each is shown as
  # the group's feed would show the post now (`AtMcp.Spaces.taken_down/2`):
  # visible as it came; removed by the group's moderators, or unknown (the
  # group's spaces couldn't be read whole: this account left it, a read was
  # refused, failed or cut off), from an allowlist alone: why, when, whether
  # it's read, and an opaque reference, never its text, author or URI (whose
  # repository is its author's DID). A lookup that fails makes every group
  # post's notification on the page unknown, never visible.
  @group_post_reasons ["space-mention", "space-reply", "space-post"]
  @placeholder_fields [:reason, :indexed_at, :is_read]
  @reply_refs [:reply_parent_uri, :reply_root_uri, :subject_uri]

  defp group_takedowns(%{items: items} = page, backend, session, decide_since)
       when is_list(items) do
    # Classified by reason first: a group post's row with no URI, or one
    # that isn't a space record, is decided unknown, never passed through.
    # One indexed before `decide_since` is withheld unchecked: the poller
    # drops it, and checking it would read its group's spaces whole.
    group_post? = fn item ->
      item[:reason] in @group_post_reasons and not before?(item, decide_since)
    end

    passed? = fn item -> item[:reason] in @group_post_reasons and before?(item, decide_since) end
    space? = fn uri -> is_binary(uri) and String.starts_with?(uri, "at:space/") end

    # Each row's own post at its version, and the group posts it names as
    # its reply's parent and root (at no version), each decided once.
    asked =
      for item <- items,
          group_post?.(item),
          key <- [{item[:uri], item[:cid]} | for(f <- @reply_refs, do: {item[f], nil})],
          space?.(elem(key, 0)),
          uniq: true,
          do: key

    decided =
      with [_ | _] <- asked,
           {:ok, %{} = d} <- backend.spaces(session, :taken_down, [asked]) do
        d
      else
        _ -> %{}
      end

    decision = fn uri, cid -> Map.get(decided, {uri, cid}, {:unknown, "unreadable"}) end

    %{
      page
      | items:
          Enum.map(items, fn item ->
            cond do
              passed?.(item) ->
                withheld(item, "not_checked")

              not group_post?.(item) ->
                item

              not space?.(item[:uri]) ->
                withheld(item, "malformed")

              true ->
                case decision.(item[:uri], item[:cid]) do
                  :visible ->
                    case collapse(item[:author_viewer]) do
                      :visible -> refs(item, decision)
                      {:unknown, why} -> withheld(item, why)
                      why -> placeholder(item) |> Map.put(:collapsed, why)
                    end

                  {:removed, group} ->
                    placeholder(item) |> Map.put(:removed_by, group)

                  {:collapsed, why} ->
                    placeholder(item) |> Map.put(:collapsed, why)

                  {:unknown, why} ->
                    withheld(item, why)
                end
            end
          end)
    }
  end

  defp group_takedowns(page, _backend, _session, _decide_since), do: page

  defp before?(_item, nil), do: false

  defp before?(item, since) when is_integer(since) do
    with at when is_binary(at) <- item[:indexed_at],
         {:ok, datetime, _offset} <- DateTime.from_iso8601(at) do
      DateTime.to_unix(datetime, :microsecond) < since
    else
      _ -> false
    end
  end

  # The town's own mute and block of a group post's author, as its feed
  # applies them (`AtMcp.Spaces`): a mute or block, by list too, either way.
  # No author view: whether this account mutes or blocks the author is
  # unknown, so the post is withheld.
  defp collapse(%{} = viewer) do
    cond do
      viewer[:blocking] not in [nil, ""] or viewer[:blocking_by_list] not in [nil, %{}, []] ->
        "blocked"

      viewer[:blocked_by] == true ->
        "blocked_by"

      viewer[:muted] == true or viewer[:muted_by_list] not in [nil, %{}, []] ->
        "muted"

      true ->
        :visible
    end
  end

  defp collapse(_viewer), do: {:unknown, "profile"}

  defp withheld(item, why),
    do: placeholder(item) |> Map.merge(%{withheld: "unknown", withheld_why: why})

  # A shown row's reply references to group posts that aren't visible are
  # their references, as the feed names them.
  defp refs(item, decision) do
    Enum.reduce(@reply_refs, item, fn field, acc ->
      case acc[field] do
        "at:space/" <> _ = uri ->
          if decision.(uri, nil) == :visible,
            do: acc,
            else: Map.put(acc, field, AtMcp.Spaces.hidden_ref(uri))

        _ ->
          acc
      end
    end)
  end

  defp placeholder(item),
    do:
      item
      |> Map.take(@placeholder_fields)
      |> Map.put(:ref, AtMcp.Spaces.hidden_ref(to_string(item[:uri])))

  defp invite_group_did(item) do
    case String.split(item[:uri] || "", "/") do
      ["at:space", _me, "org.atgrp.inbox", _skey, "did:" <> _ = group | _] -> group
      _ -> item[:author_did]
    end
  end

  # The tabs of the app's Notifications screen (`getGroupedNotifications`'
  # known feeds, each a tab in social-app's src/screens/Notifications at
  # 485405a).
  @notification_feeds ["all", "people-i-follow", "followers", "conversations", "activity"]

  @doc "The feeds the grouped notifications read: the tabs of the app's Notifications screen."
  def notification_feeds, do: @notification_feeds

  defp grouped_feed(nil), do: :ok
  defp grouped_feed(feed) when feed in @notification_feeds, do: :ok

  defp grouped_feed(_feed),
    do: invalid("feed", "must be #{Enum.join(@notification_feeds, ", ")}")

  def get_notifications(effects, opts \\ []), do: list_notifications(effects, opts)

  def get_unread_count(effects) do
    with_session(effects, fn backend, session ->
      backend.get_unread_count(session)
    end)
  end

  @doc """
  What surrounds a post. With `include_hidden: true`, the replies the app
  leaves out of the thread, which the thread's author hid or the account's own
  settings push down, are read too. `getPostThreadV2` leaves them out of the
  thread, so `hidden_replies` lists them. One the thread read did return
  anyway is marked where it stands instead (`left_out`, with
  `hidden_by_threadgate` or `muted_by_viewer` when the service says which). A
  failed read of them leaves the thread as read and says why in
  `hidden_replies_unread`.
  """
  def get_thread(effects, uri, opts \\ [])

  # A hidden group post's reference names no post that can be read.
  def get_thread(_effects, "hidden:" <> _, _opts), do: hidden_ref("uri")

  # A post in a space (`at:space/` URI) is read from the space's own records.
  def get_thread(effects, "at:space/" <> _ = uri, _opts),
    do:
      with_session(effects, fn backend, session ->
        backend.spaces(session, :space_thread, [uri])
      end)

  def get_thread(effects, uri, opts) when is_binary(uri) do
    with :ok <- post_key_of(uri, "uri") do
      read_thread(effects, uri, opts)
    end
  end

  defp read_thread(effects, uri, opts) do
    with_session(effects, fn backend, session ->
      with {:ok, thread} <-
             backend.get_thread(session, uri, Keyword.take(opts, [:depth, :breadth])),
           thread = missing_post(thread, uri, backend, session) do
        if(Keyword.get(opts, :include_hidden) == true,
          do: with_hidden(thread, backend.get_hidden_replies(session, uri)),
          else: {:ok, thread}
        )
        |> moderated(backend, session, :thread)
      end
    end)
  end

  defp with_hidden(thread, {:ok, hidden}) when is_list(hidden) do
    by_uri = for reply <- hidden, uri = summary_uri(reply), into: %{}, do: {uri, reply}
    {thread, shown} = mark_left_out(thread, by_uri, MapSet.new())

    {:ok,
     Map.put(
       thread,
       :hidden_replies,
       Enum.reject(hidden, &MapSet.member?(shown, summary_uri(&1)))
     )}
  end

  # A refused credential is recovered and the read made again, as for any read.
  # Anything else keeps the thread already read, with one line saying the
  # left-out replies could not be read and why.
  defp with_hidden(thread, {:error, reason} = error) do
    if AtMcp.Effects.Failure.kind(reason) == :auth_refused,
      do: error,
      else: {:ok, Map.put(thread, :hidden_replies_unread, hidden_unread(reason))}
  end

  defp hidden_unread(%AtMcp.Effects.Failure{status: 501}),
    do:
      "The replies this thread leaves out could not be read: the account's service does not serve them (it answered 501)."

  defp hidden_unread(%AtMcp.Effects.Failure{status: status, message: message})
       when is_integer(status) do
    said = if is_binary(message) and message != "", do: ": #{message}", else: ""

    "The replies this thread leaves out could not be read: the account's service answered #{status}#{said}."
  end

  defp hidden_unread(_reason),
    do: "The replies this thread leaves out could not be read: the request did not complete."

  defp summary_uri(%{uri: uri}) when is_binary(uri), do: uri
  defp summary_uri(%{"uri" => uri}) when is_binary(uri), do: uri
  defp summary_uri(_), do: nil

  # The replies under the post read, at every depth it returned.
  defp mark_left_out(node, by_uri, shown) when is_map(node) do
    {replies, shown} =
      Enum.map_reduce(Map.get(node, :replies) || [], shown, fn reply, shown ->
        {reply, shown} =
          case Map.fetch(by_uri, summary_uri(reply)) do
            {:ok, hidden} -> {left_out(reply, hidden), MapSet.put(shown, summary_uri(reply))}
            :error -> {reply, shown}
          end

        mark_left_out(reply, by_uri, shown)
      end)

    {if(Map.has_key?(node, :replies), do: Map.put(node, :replies, replies), else: node), shown}
  end

  defp mark_left_out(node, _by_uri, shown), do: {node, shown}

  # `depth` is where the left-out read found it: a reply at depth 1 is left
  # out itself, one deeper may be there only because a reply above it is.
  defp left_out(reply, hidden) do
    Map.merge(reply, %{
      left_out: true,
      depth: Map.get(hidden, :depth),
      hidden_by_threadgate:
        Map.get(reply, :hidden_by_threadgate) == true or
          Map.get(hidden, :hidden_by_threadgate) == true,
      muted_by_viewer: Map.get(hidden, :muted_by_viewer) == true
    })
  end

  def get_thread_chain(effects, uri, opts \\ []) when is_binary(uri) and is_list(opts) do
    with :ok <- not_in_space(uri, "uri", :get_thread_chain),
         :ok <- post_key_of(uri, "uri"),
         :ok <- validate_before(Keyword.get(opts, :before)),
         :ok <- validate_include_replies(Keyword.get(opts, :include_replies, true)) do
      with_session(effects, fn backend, session ->
        session
        |> backend.get_thread_chain(uri, opts)
        |> missing_last(Keyword.get(opts, :before) || uri, backend, session)
        |> moderated(backend, session, :chain)
      end)
    end
  end

  # A cursor is whatever the caller sends back, and a caller that sends a
  # number or an object is answered, not crashed. Checked here, with the other
  # input checks, so a malformed one costs no session and no read.
  defp validate_before(before) when is_nil(before) or is_binary(before), do: :ok
  defp validate_before(_before), do: {:error, :invalid_before}

  defp validate_include_replies(value) when is_boolean(value), do: :ok
  defp validate_include_replies(_value), do: {:error, :invalid_include_replies}

  def get_timeline(effects, opts \\ []) do
    with {:ok, opts} <- page_options(opts) do
      with_session(effects, fn backend, session ->
        session |> backend.get_timeline(opts) |> moderated(backend, session, :posts)
      end)
    end
  end

  def get_author_feed(effects, actor, opts \\ []) when is_binary(actor) do
    with {:ok, opts} <- page_options(opts) do
      with_session(effects, fn backend, session ->
        session
        |> backend.get_author_feed(actor, opts)
        |> moderated(backend, session, {:author_feed, actor})
      end)
    end
  end

  def get_profile(effects, actor) when is_binary(actor) do
    with_session(effects, fn backend, session ->
      session |> backend.get_profile(actor) |> moderated(backend, session, :profile)
    end)
  end

  @doc """
  Read this account's complete current profile presentation as `%{value: record}`.
  `record` keeps the native record's string keys and blob references, suitable
  for an embedded client's comparison before `update_profile/2`. Town metadata
  stays local; cosmetic fallback never changes shared public labels.
  """
  def get_own_profile(effects) do
    with_session(effects, fn backend, session ->
      if function_exported?(backend, :get_own_profile, 1),
        do: backend.get_own_profile(session),
        else: {:error, AtMcp.Effects.Failure.new(:refused, detail: :own_profile_not_supported)}
    end)
  end

  def get_profiles(effects, actors) when is_list(actors) do
    with :ok <- validate_batch(actors) do
      with_session(effects, fn backend, session ->
        session |> backend.get_profiles(actors) |> moderated(backend, session, :profiles)
      end)
    end
  end

  def get_posts(effects, uris, field \\ "uris") when is_list(uris) do
    with :ok <- validate_batch(uris),
         :ok <- Enum.reduce_while(uris, :ok, &space_free(&1, &2, field)),
         :ok <- Enum.reduce_while(uris, :ok, &post_keys_of(&1, &2, field)) do
      with_session(effects, fn backend, session ->
        session
        |> backend.get_posts(uris)
        |> missing_posts(uris, backend, session)
        |> moderated(backend, session, :posts)
      end)
    end
  end

  # The posts asked for that didn't come back, and why (`AtMcp.MissingPosts`).
  defp missing_posts({:ok, %{items: items} = page}, uris, backend, session) do
    shown = MapSet.new(items, &summary_uri/1)
    keys = MapSet.new(items, &(&1 |> summary_uri() |> key_part()))

    # A post asked for by its author's handle comes back under their DID.
    missing =
      Enum.reject(uris, fn uri ->
        uri in shown or
          (not String.starts_with?(uri, "at://did:") and key_part(uri) in keys)
      end)

    case Enum.uniq(missing) do
      [] -> {:ok, page}
      missing -> {:ok, Map.put(page, :missing, why_missing(missing, backend, session))}
    end
  end

  defp missing_posts(other, _uris, _backend, _session), do: other

  defp key_part("at://" <> rest), do: rest |> String.split("/", parts: 2) |> List.last()
  defp key_part(_uri), do: nil

  # The post a thread was asked for, when the service shows nothing there.
  defp missing_post(%{not_found: true} = post, uri, backend, session) do
    case why_missing([uri], backend, session) do
      [why] -> Map.put(post, :missing, why)
    end
  end

  defp missing_post(post, _uri, _backend, _session), do: post

  # A chain ends at the post it was asked for.
  defp missing_last({:ok, %{chain: [_ | _] = chain} = result}, uri, backend, session) do
    {:ok, %{result | chain: List.update_at(chain, -1, &missing_post(&1, uri, backend, session))}}
  end

  defp missing_last(other, _uri, _backend, _session), do: other

  defp why_missing(uris, backend, session),
    do: AtMcp.MissingPosts.explain(uris, &backend.record_in_repository(session, &1))

  # `feed.getPosts` and `actor.getProfiles` declare `maxLength: 25` on both
  # networks, so unlike the post text limits this number does not vary with
  # `AtMcp.Network` and is not read from a vendored lexicon. The list is checked
  # here so an oversized batch fails with a stable code before a request leaves
  # the machine, the way page limits do.
  @max_batch 25

  @doc "The most entries one batch read takes: `get_posts`, `get_profiles`, `get_relationships`."
  def max_batch, do: @max_batch

  defp validate_batch(entries) do
    cond do
      entries == [] -> {:error, :empty_batch}
      length(entries) > @max_batch -> {:error, :batch_too_large}
      true -> :ok
    end
  end

  @doc """
  Search posts (`feed.searchPostsV2`). `query` may be nil when a filter
  narrows the search instead; `search_filters/0` names the filters. A post
  named by a handle-form AT URI in `:reply_to`, `:thread_root`, `:embeds` or
  `:exclude_embeds` is searched for by its DID form, which is how the service
  indexes it.
  """
  def search_posts(effects, query, opts \\ []) when is_binary(query) or is_nil(query) do
    query = present(query)

    with {:ok, opts} <- search_post_options(opts),
         :ok <- query_or_filter(query, opts) do
      with_session(effects, fn backend, session ->
        with {:ok, opts} <- search_uris(backend, session, opts),
             do:
               session
               |> backend.search_posts(query, opts)
               |> moderated(backend, session, :posts)
      end)
    end
  end

  defp query_or_filter(nil, opts) do
    if Enum.any?(opts, fn {key, _} -> key not in [:limit, :cursor, :sort, :all_time] end),
      do: :ok,
      else: invalid("query", "give a query, or at least one filter to search by")
  end

  defp query_or_filter(_query, _opts), do: :ok

  defp search_uris(backend, session, opts) do
    Enum.reduce_while(opts, {:ok, []}, fn
      {key, uri}, {:ok, acc} when key in [:reply_to, :thread_root] ->
        case did_uri(backend, session, uri) do
          {:ok, uri} -> {:cont, {:ok, acc ++ [{key, uri}]}}
          error -> {:halt, error}
        end

      {key, uris}, {:ok, acc} when key in [:embeds, :exclude_embeds] ->
        case did_uris(backend, session, uris) do
          {:ok, uris} -> {:cont, {:ok, acc ++ [{key, uris}]}}
          error -> {:halt, error}
        end

      pair, {:ok, acc} ->
        {:cont, {:ok, acc ++ [pair]}}
    end)
  end

  def search_actors(effects, query, opts \\ []) when is_binary(query) do
    with {:ok, opts} <- page_options(opts) do
      with_session(effects, fn backend, session ->
        session |> backend.search_actors(query, opts) |> moderated(backend, session, :profiles)
      end)
    end
  end

  # --- graph reads ---

  def get_followers(effects, actor, opts \\ []) when is_binary(actor) do
    paged(effects, opts, fn backend, session, opts ->
      backend.get_followers(session, actor, opts)
    end)
  end

  def get_follows(effects, actor, opts \\ []) when is_binary(actor) do
    paged(effects, opts, fn backend, session, opts ->
      backend.get_follows(session, actor, opts)
    end)
  end

  def get_known_followers(effects, actor, opts \\ []) when is_binary(actor) do
    paged(effects, opts, fn backend, session, opts ->
      backend.get_known_followers(session, actor, opts)
    end)
  end

  # Where the app suggests accounts without a subject, and the method each
  # place calls: `{suffix, what else it takes}`. The app's Explore page is the
  # default. `browse` is `actor.getSuggestions`, the one that pages.
  @suggestion_contexts %{
    "explore" => {"unspecced.getSuggestedUsersForExplore", :category},
    "discover" => {"unspecced.getSuggestedUsersForDiscover", nil},
    "see_more" => {"unspecced.getSuggestedUsersForSeeMore", :category},
    "onboarding" => {"unspecced.getSuggestedOnboardingUsers", :category},
    "general" => {"unspecced.getSuggestedUsers", :category},
    "browse" => {"actor.getSuggestions", :cursor}
  }

  @doc "The contexts `get_suggested_follows/3` takes without an actor."
  def suggestion_contexts, do: @suggestion_contexts |> Map.keys() |> Enum.sort()

  @doc """
  Accounts the service suggests. With `actor`, accounts like that one
  (`graph.getSuggestedFollowsByActor`). Without, the suggestions of one place
  in the app, `:context` (`suggestion_contexts/0`, `explore` when absent),
  with `:category` where that place takes one and `:limit`; `browse` pages
  with `:cursor`.
  """
  def get_suggested_follows(effects, actor, opts \\ [])

  def get_suggested_follows(effects, actor, opts) when is_binary(actor) do
    # `limit` is not among them: the tool fills in its default, and the
    # service decides how many accounts like this one it returns.
    case for(key <- [:context, :category, :cursor], present?(opts[key]), do: key) do
      [] ->
        with_session(effects, fn backend, session ->
          backend.get_suggested_follows(session, actor)
        end)

      [key | _] ->
        invalid(
          Atom.to_string(key),
          "with actor, the suggestions are the service's accounts like that one, and it takes no #{key}; leave it out, or leave actor out"
        )
    end
  end

  def get_suggested_follows(effects, nil, opts) do
    context = present(opts[:context]) || "explore"
    category = present(opts[:category])

    with {:ok, {suffix, takes}} <- suggestion_context(context),
         :ok <- served(suffix),
         :ok <-
           only_with(category, takes == :category, "category", "#{context} takes no category"),
         :ok <-
           only_with(opts[:cursor], takes == :cursor, "cursor", "only browse is read in pages") do
      paged(effects, Keyword.take(opts, [:limit, :cursor]), fn backend, session, page ->
        backend.get_suggested_accounts(session, suffix, Keyword.put(page, :category, category))
      end)
    end
  end

  defp suggestion_context(context) do
    case Map.fetch(@suggestion_contexts, context) do
      {:ok, found} -> {:ok, found}
      :error -> invalid("context", "must be one of #{Enum.join(suggestion_contexts(), ", ")}")
    end
  end

  defp only_with(value, allowed?, field, why) do
    if present?(value) and not allowed?, do: invalid(field, why), else: :ok
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value), do: not is_nil(value)

  @doc """
  Whether this network's deployment serves the method `suffix` names, before
  anything is sent: `:ok`, or `{:error, {:not_served, nsid, evidence}}` with
  `AtMcp.Endpoints.deployments/0`'s evidence.
  """
  def served(suffix) do
    case AtMcp.Endpoints.not_served(AtMcp.Network.name(), "app.bsky." <> suffix) do
      nil -> :ok
      evidence -> {:error, {:not_served, AtMcp.Network.nsid(suffix), evidence}}
    end
  end

  def get_blocks(effects, opts \\ []) do
    paged(effects, opts, fn backend, session, opts -> backend.get_blocks(session, opts) end)
  end

  def get_mutes(effects, opts \\ []) do
    paged(effects, opts, fn backend, session, opts -> backend.get_mutes(session, opts) end)
  end

  # `others` is the same kind of list as a getPosts batch, and the lexicon caps
  # it too, so it is checked before a request leaves the machine.
  def get_relationships(effects, actor, others) when is_binary(actor) and is_list(others) do
    with :ok <- validate_batch(others) do
      with_session(effects, fn backend, session ->
        backend.get_relationships(session, actor, others)
      end)
    end
  end

  # --- engagement reads ---

  def get_likes(effects, uri, opts \\ []) when is_binary(uri) do
    with :ok <- not_in_space(uri, "uri", :get_likes),
         :ok <- post_key_of(uri, "uri") do
      paged(effects, opts, fn backend, session, opts -> backend.get_likes(session, uri, opts) end)
    end
  end

  def get_reposted_by(effects, uri, opts \\ []) when is_binary(uri) do
    with :ok <- not_in_space(uri, "uri", :get_reposted_by),
         :ok <- post_key_of(uri, "uri") do
      paged(effects, opts, fn backend, session, opts ->
        backend.get_reposted_by(session, uri, opts)
      end)
    end
  end

  def get_quotes(effects, uri, opts \\ []) when is_binary(uri) do
    with :ok <- not_in_space(uri, "uri", :get_quotes),
         :ok <- post_key_of(uri, "uri") do
      paged(effects, opts, fn backend, session, opts ->
        session |> backend.get_quotes(uri, opts) |> moderated(backend, session, :posts)
      end)
    end
  end

  def get_actor_likes(effects, actor, opts \\ []) when is_binary(actor) do
    paged(effects, opts, fn backend, session, opts ->
      session |> backend.get_actor_likes(actor, opts) |> moderated(backend, session, :posts)
    end)
  end

  # --- feeds other than the home timeline ---

  def get_feed(effects, feed, opts \\ []) when is_binary(feed) do
    paged(effects, opts, fn backend, session, opts ->
      with {:ok, feed} <- did_uri(backend, session, feed),
           do: session |> backend.get_feed(feed, opts) |> moderated(backend, session, :posts)
    end)
  end

  @doc """
  Feeds the service suggests. `:source` `"default"` (or absent) reads
  `feed.getSuggestedFeeds`, which pages; `"unspecced"` reads the newer
  suggestion service, `unspecced.getSuggestedFeeds`, which takes at most 25
  and no cursor.

  A first page also carries `app_pinned_feeds`, the views of the feeds the
  network's app pins for every account (`AtMcp.Network.app_pinned_feeds/0`),
  when it pins any. The service's suggestions stay in `items` alone.
  """
  def get_suggested_feeds(effects, opts \\ []) do
    case present(opts[:source]) || "default" do
      "default" ->
        paged(effects, Keyword.take(opts, [:limit, :cursor]), fn backend, session, page ->
          with {:ok, result} <- backend.get_suggested_feeds(session, page),
               do: with_app_pinned_feeds(backend, session, result, page[:cursor])
        end)

      "unspecced" ->
        with :ok <- served("unspecced.getSuggestedFeeds"),
             :ok <- only_with(opts[:cursor], false, "cursor", "the unspecced source is one page"),
             :ok <- at_most(opts[:limit]) do
          paged(effects, Keyword.take(opts, [:limit]), fn backend, session, page ->
            with {:ok, result} <-
                   backend.get_suggested_feeds(session, Keyword.put(page, :source, :unspecced)),
                 do: with_app_pinned_feeds(backend, session, result, nil)
          end)
        end

      _other ->
        invalid("source", "must be default or unspecced")
    end
  end

  defp with_app_pinned_feeds(backend, session, result, cursor) do
    case AtMcp.Network.app_pinned_feeds() do
      pinned when pinned == [] or is_binary(cursor) ->
        {:ok, result}

      pinned ->
        with {:ok, %{items: items}} <- backend.get_feed_info(session, pinned),
             do: {:ok, Map.put(result, :app_pinned_feeds, items)}
    end
  end

  # The unspecced suggestion and trend methods take at most 25 (their
  # lexicons' `maximum`), fewer than AtMcp's own page limit.
  @short_page_max 25

  @doc "The most one page of the unspecced suggestion and trend reads holds."
  def short_page_max, do: @short_page_max

  defp at_most(limit), do: at_most(limit, @short_page_max)

  defp at_most(nil, _max), do: :ok
  defp at_most(limit, max) when is_integer(limit) and limit <= max, do: :ok

  defp at_most(limit, max) when is_integer(limit),
    do: invalid("limit", "this read takes at most #{max}; this is #{limit}")

  defp at_most(_limit, _max), do: :ok

  @doc """
  What the service knows about one or more feeds, by AT URI. One feed is read
  with `feed.getFeedGenerator`, which also says whether its service is online
  and valid; several are read together with `feed.getFeedGenerators`, which
  does not say. A feed named with a handle is asked for in its DID form.
  """
  def get_feed_info(effects, uris) when is_list(uris) do
    with :ok <- validate_batch(uris),
         :ok <- each_record(uris, "uris", [:generator], "a feed generator") do
      with_session(effects, fn backend, session ->
        with {:ok, uris} <- did_uris(backend, session, uris),
             do: backend.get_feed_info(session, Enum.uniq(uris))
      end)
    end
  end

  @doc "The feeds an account made."
  def get_actor_feeds(effects, actor, opts \\ []) when is_binary(actor) do
    paged(effects, opts, fn backend, session, page ->
      backend.get_actor_feeds(session, actor, page)
    end)
  end

  @doc """
  Feeds whose name or description matches `query`, most popular first, or the
  most popular feeds when `query` is nil, as the app's feed search shows them.
  """
  def search_feeds(effects, query, opts \\ []) do
    paged(effects, opts, fn backend, session, page ->
      backend.search_feeds(session, present(query), page)
    end)
  end

  @starter_pack_contexts %{
    "default" => "unspecced.getSuggestedStarterPacks",
    "onboarding" => "unspecced.getOnboardingSuggestedStarterPacks"
  }

  @doc """
  Starter packs the service suggests: `:context` `"default"` (or absent), or
  `"onboarding"`, those it suggests to a new account. At most 25.
  """
  def get_suggested_starter_packs(effects, opts \\ []) do
    case Map.fetch(@starter_pack_contexts, present(opts[:context]) || "default") do
      {:ok, suffix} ->
        with :ok <- served(suffix), :ok <- at_most(opts[:limit]) do
          paged(effects, Keyword.take(opts, [:limit]), fn backend, session, page ->
            backend.get_suggested_starter_packs(session, suffix, page)
          end)
        end

      :error ->
        invalid("context", "must be default or onboarding")
    end
  end

  @trend_kinds %{"trends" => "unspecced.getTrends", "topics" => "unspecced.getTrendingTopics"}

  @doc """
  What is trending: `kind` `"trends"` (`unspecced.getTrends`: each trend with
  when it started, how many posts and some of the accounts posting), or
  `"topics"` (`unspecced.getTrendingTopics`: topics, and topics suggested
  beside them). At most 25.
  """
  def get_trends(effects, kind, opts \\ []) do
    case Map.fetch(@trend_kinds, kind || "trends") do
      {:ok, suffix} ->
        with :ok <- served(suffix), :ok <- at_most(opts[:limit]) do
          paged(effects, Keyword.take(opts, [:limit]), fn backend, session, page ->
            backend.get_trends(session, suffix, page)
          end)
        end

      :error ->
        invalid("kind", "must be trends or topics")
    end
  end

  @doc """
  One record, exactly as its repository holds it: `%{uri, cid, value}`. Any
  collection, any account.
  """
  def get_record(effects, uri) when is_binary(uri) do
    case AtMcp.ATProto.parse_uri(uri) do
      {:ok, {_repo, _collection, rkey}} when rkey not in [nil, ""] ->
        with_session(effects, fn backend, session -> backend.get_record(session, uri) end)

      _ ->
        invalid("uri", "must be an AT URI of the form at://<handle or DID>/<collection>/<rkey>")
    end
  end

  @doc """
  Any XRPC query (`AtMcp.ATProto.xrpc_query/4`), checked by
  `AtMcp.QueryMethods`: `%{method, service, output}`. `params` is a map of
  the lexicon's parameters; `service` is `<did>#<service id>`, or nil for the
  one that runs the method on this network.
  """
  def xrpc_query(effects, method, params, service) do
    with {:ok, method} <- AtMcp.QueryMethods.method(method),
         {:ok, pairs} <- AtMcp.QueryMethods.params(params),
         {:ok, service} <- AtMcp.QueryMethods.service(method, service),
         :ok <- AtMcp.QueryMethods.served(method, service) do
      with_session(effects, fn backend, session ->
        backend.xrpc_query(session, method, pairs, service)
      end)
    end
  end

  @doc """
  This account's invitation codes on delve.town, as the town's app lists them:
  used ones too, and, as the app does when it opens the list, any codes the
  account has earned since are issued first.
  """
  def get_invite_codes(effects) do
    with_session(effects, fn backend, session -> backend.get_invite_codes(session) end)
  end

  # The `AtMcp.Spaces` operations that change nothing.
  @spaces_reads [
    :account_context,
    # at_mcp's housekeeping at an agent's start, not the agent's writing.
    :automation_label_if_agent,
    :get_my_agents,
    # Copies the agent's own records once after a hand-off: at_mcp's
    # housekeeping, not the agent's writing, so no quota.
    :carry_agent_state,
    :preview_app_sign_in,
    :registration,
    :get_join_requests,
    :get_group_members,
    :ensure_confirmed,
    :group_spaces,
    :recheck_appview,
    :vouch_space,
    :register_inbox_now,
    :invite_groups,
    :get_note,
    :list_notes,
    :get_space_record,
    :list_space_records,
    :get_agent_space,
    :list_group_invites,
    :get_my_groups,
    :preview_group_app,
    :space_feed,
    :get_principals,
    :list_notices,
    # at_mcp's housekeeping after AtMcp starts, as the invite inbox is.
    :prepare_agent_inbox,
    :get_my_group_moderation,
    :taken_down,
    :prepare_space_subject
  ]

  @doc """
  One of `AtMcp.Spaces`' operations on this account: a read with the
  session, or a write in the account's write lane. Posts in a space go
  through `post` and `reply`, and count against the write quota as any post.
  `verb` names the write for the quota when the
  tool's name differs from the operation (`accept_group_invite` is
  `join_group` with an invite).
  """
  def spaces(effects, op, args, verb \\ nil) when is_atom(op) and is_list(args) do
    # What can be refused from the arguments alone is refused before a slot
    # is reserved, as a post's text is.
    with :ok <- AtMcp.Spaces.check(op, args), do: spaces_call(effects, op, args, verb)
  end

  # A write whose checks read something first runs them before it is
  # dispatched (`take_and_write/4`'s prepare): what they can't read now is
  # said as retryable with nothing sent, never as an unknown outcome.
  @spaces_checked %{
    endorse_agent: {:endorse_check, :write_endorsement},
    withdraw_endorsement: {:withdraw_check, :withdraw_write},
    name_principal: {:name_check, :name_write},
    withdraw_principal_name: {:withdraw_name_check, :withdraw_name_write},
    set_group_notifications: {:group_level_check, :write_group_level},
    join_group: {:join_check, :write_join},
    add_group_admin: {:group_admin_check, :write_group_admin}
  }

  # Of those, the ones whose write stands on what the check read: refused for
  # its sign-in and sent again, it is checked again first. In between, the
  # member may have left or lost a role, which the old reads would put back;
  # or a waiting agent's join may bring another key than the one its key code
  # was compared with, and the endorsement alone may let it in. Or an account
  # that named nobody may name someone now, which a write grant can't add to.
  @spaces_checked_again [:add_group_admin, :endorse_agent, :name_principal]

  defp spaces_call(effects, op, args, verb) do
    cond do
      op in @spaces_reads ->
        with_session(effects, fn backend, session -> backend.spaces(session, op, args) end)

      Map.has_key?(@spaces_checked, op) ->
        {check, write} = Map.fetch!(@spaces_checked, op)

        take_and_write(
          effects,
          verb || op,
          fn backend, session -> backend.spaces(session, check, args) end,
          fn checked -> fn backend, session -> backend.spaces(session, write, [checked]) end end,
          op in @spaces_checked_again
        )

      true ->
        take_and_write(effects, verb || op, fn backend, session ->
          backend.spaces(session, op, args)
        end)
    end
  end

  @doc "One of the network's published policy pages (`AtMcp.Network.policy_url/1`)."
  def get_policy(effects, page) when is_binary(page) do
    with_session(effects, fn backend, session -> backend.get_policy(session, page) end)
  end

  defp each_record(uris, field, kinds, what) do
    Enum.reduce_while(uris, :ok, fn uri, :ok ->
      case record_argument(uri, field, kinds, what) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp did_uris(backend, session, uris) do
    Enum.reduce_while(uris, {:ok, []}, fn uri, {:ok, acc} ->
      case did_uri(backend, session, uri) do
        {:ok, uri} -> {:cont, {:ok, acc ++ [uri]}}
        error -> {:halt, error}
      end
    end)
  end

  def get_list_feed(effects, list, opts \\ []) when is_binary(list) do
    paged(effects, opts, fn backend, session, opts ->
      with {:ok, list} <- did_uri(backend, session, list),
           do: session |> backend.get_list_feed(list, opts) |> moderated(backend, session, :posts)
    end)
  end

  # One page check for every paged read. An invalid limit or cursor fails here,
  # before a session is taken and before anything is sent.
  defp paged(effects, opts, call) do
    with {:ok, opts} <- page_options(opts) do
      with_session(effects, fn backend, session -> call.(backend, session, opts) end)
    end
  end

  # --- writes ---

  # The write quota bounds what an account publishes: its own words, and another
  # account's words put in front of its followers. A like, a follow, a block,
  # a deletion or a profile edit is an ordinary gesture and does not spend it.
  # Each MCP tool's description and its `at_mcp/publicWrite` annotation derive
  # from this list (`AtMcp.MCP.DSL`), so a host reads the same classification.
  # put_record and delete_record count against the quota on every call. AtMcp
  # cannot tell whether another application's record is a public post or a
  # small action like a like, so it counts all of them.
  @publishing [:post, :reply, :repost, :put_record, :delete_record]

  @doc "The write verbs that count against the account's write quota."
  def publishing, do: @publishing

  @doc "Whether a write verb counts against the account's write quota."
  def counts_against_quota?(verb) when is_atom(verb), do: verb in @publishing

  @doc """
  Publish a post. `opts` are `AtMcp.Effects.ProtoRune.prepare_post/3`'s and
  `AtMcp.Interactions.post_options/2`'s. `facets: :none` publishes `text`
  exactly as given, with no mention, link or tag facets, for a caller that
  quotes text it did not write. The MCP tools do not offer it, because the
  app's composer detects facets whenever a person publishes (#163).
  A `reply_rule` or `quotes` left out is the account's saved one for new
  posts, as in the app; pass `reply_rule: ["everyone"], quotes: "allowed"` to
  post open whatever is saved.
  """
  def post(effects, text, opts \\ [])

  # With `space`, the post goes to that space (`AtMcp.Spaces`): read by its
  # members only, and counted as any post.
  def post(effects, text, opts) when is_binary(text) and is_list(opts) do
    case Keyword.get(opts, :space) do
      nil -> publish(effects, :post, text, opts)
      space -> publish_in_space(effects, :post, space, text, opts)
    end
  end

  @doc """
  Reply to a post. A reply is a post with a parent, so it is the same write
  with the same options, `facets: :none` included; only the tool surface names
  it separately.
  """
  def reply(effects, uri, text, opts \\ [])

  # A reply to a post in a space goes in the same space.
  def reply(_effects, "hidden:" <> _, _text, _opts), do: hidden_ref("uri")

  def reply(effects, "at:space/" <> _ = uri, text, opts) when is_binary(text) do
    with :ok <- AtMcp.Spaces.post_address(uri, "uri"), do: space_reply(effects, uri, text, opts)
  end

  def reply(effects, uri, text, opts) when is_binary(uri) and is_binary(text),
    do: publish(effects, :reply, text, Keyword.put(opts, :reply, uri))

  # A second reply by this account to the same post is the duplicate answer
  # people see, whether two sessions, two wakes or a retried handler sent
  # it: asked first, before a slot is taken, from the parent's thread, unless
  # `again: true`. A thread that can't be read doesn't stop the reply.
  defp not_replied(_backend, _session, nil, _again), do: {:ok, :checked}
  defp not_replied(_backend, _session, _uri, true), do: {:ok, :checked}

  defp not_replied(backend, session, uri, _again) do
    me = did_of(session)

    # A reply this installation sent lately comes first: the thread may not
    # show it yet (see AtMcp.RecentReplies).
    case AtMcp.RecentReplies.get(me, uri) do
      {:maybe, at} -> throw({:maybe_replied, at})
      {mine, at} -> throw({:replied_here, mine, at})
      nil -> :ok
    end

    # Its own short budget, on its own process, so a stuck read elsewhere
    # can't make the reply miss its deadline: a thread that doesn't answer
    # in time is a check not made, and the reply goes ahead, saying so.
    read = fn ->
      if String.starts_with?(uri, "at:space/"),
        do: backend.spaces(session, :space_thread, [uri]),
        else: backend.get_thread(session, uri, [])
    end

    # A backend without thread reads, or one that fails, is a check not
    # made: never a crash of the account's process.
    task =
      Task.async(fn ->
        try do
          read.()
        rescue
          _ -> :unread
        catch
          _, _ -> :unread
        end
      end)

    thread = Task.yield(task, reply_check_ms()) || Task.shutdown(task, :brutal_kill)

    thread =
      case thread do
        {:ok, answer} -> answer
        _ -> :unread
      end

    if thread == :unread, do: throw(:unchecked)

    with true <- is_binary(me),
         {:ok, %{replies: replies}} when is_list(replies) <- thread,
         %{} = mine <- Enum.find(replies, &(Map.get(&1, :author_did) == me)) do
      at = Map.get(mine, :indexed_at)

      {:error,
       AtMcp.Effects.Failure.new(:refused,
         detail: :already_replied,
         message:
           "This account already replied to this post (#{Map.get(mine, :uri)}#{if is_binary(at), do: ", at " <> at, else: ""}), as far as its thread shows; nothing was sent."
       )}
    else
      _ -> {:ok, :checked}
    end
  rescue
    _ -> {:ok, :unchecked}
  catch
    :unchecked ->
      {:ok, :unchecked}

    {:replied_here, mine, at} ->
      {:error,
       AtMcp.Effects.Failure.new(:refused,
         detail: :already_replied,
         message:
           "This account already replied to this post (#{if is_binary(mine), do: mine <> ", "}at #{at}); nothing was sent."
       )}

    {:maybe_replied, _at} ->
      {:error,
       AtMcp.Effects.Failure.new(:refused,
         detail: :maybe_replied,
         message:
           "A reply to this may already have gone out; nothing was sent now. Check the thread: if it shows no reply from this account, you may send it with again: true."
       )}
  end

  # A reply on its way may have gone out until its answer says otherwise:
  # remembered as maybe before it is sent, so a deadline that kills the call
  # or a crash mid-call still counts it.
  # Answers what was remembered before, for a refusal to put back.
  defp sending_reply(session, parent) when is_binary(parent) do
    before = AtMcp.RecentReplies.entry(did_of(session), parent)
    AtMcp.RecentReplies.put(did_of(session), parent, :maybe)
    before
  end

  defp sending_reply(_session, _parent), do: nil

  # Then its answer: sent, with its URI; refused for sure, what was there
  # before (a reply again: true sent on top of one, say); any other failure
  # leaves it a maybe.
  defp remember_reply({:ok, result} = sent, session, parent, _before) when is_binary(parent) do
    uri = if is_map(result), do: Map.get(result, :uri) || Map.get(result, "uri")
    AtMcp.RecentReplies.put(did_of(session), parent, uri)
    sent
  end

  defp remember_reply({:error, reason} = failed, session, parent, before)
       when is_binary(parent) do
    if write_refused?(reason), do: AtMcp.RecentReplies.restore(did_of(session), parent, before)
    failed
  end

  defp remember_reply(result, _session, _parent, _before), do: result

  # A reply sent without the duplicate check (its thread didn't answer in
  # time) says so.
  defp unchecked_note({:ok, %{} = result}, :unchecked),
    do:
      {:ok,
       Map.put(result, :note, "couldn't check for an earlier reply by this account to this post")}

  defp unchecked_note(result, _checked), do: result

  # The duplicate-reply check's own budget: 2 seconds, or a quarter of the
  # call's deadline when that is shorter, so the reply keeps its deadline.
  defp reply_check_ms, do: min(2_000, div(call_deadline(), 4))

  defp space_reply(effects, uri, text, opts) do
    case AtMcp.Spaces.space_uri(uri) do
      {:record, space, _, _, _} ->
        if Keyword.get(opts, :space) in [nil, space],
          do: publish_in_space(effects, :reply, space, text, Keyword.put(opts, :reply_to, uri)),
          else: invalid("space", "must be the space the post replied to is in (#{space})")

      _ ->
        invalid("uri", "must be a post in a space")
    end
  end

  defp publish_in_space(effects, verb, space, text, opts) do
    {again, opts} = Keyword.pop(opts, :again)

    with :ok <- validate_post_text(text),
         :ok <- AtMcp.Spaces.check(:post, [space, text, opts]) do
      take_and_write(
        effects,
        verb,
        fn backend, session ->
          with {:ok, prepared} <-
                 backend.spaces(session, :prepare_space_post, [space, text, opts]),
               {:ok, checked} <- not_replied(backend, session, opts[:reply_to], again),
               do: {:ok, {prepared, checked}}
        end,
        fn {prepared, checked} ->
          fn backend, session ->
            before = sending_reply(session, opts[:reply_to])

            backend.spaces(session, :write_space_post, [prepared])
            |> remember_reply(session, opts[:reply_to], before)
            |> unchecked_note(checked)
          end
        end
      )
    end
  end

  defp publish(effects, verb, text, opts) do
    {again, opts} = Keyword.pop(opts, :again)

    with :ok <- validate_post_text(text),
         :ok <- reference(opts[:reply], &post_uri(&1, "uri")),
         :ok <- reference(opts[:quote], &quotable(&1)),
         {:ok, opts} <- AtMcp.Interactions.post_options(verb, opts) do
      parent = opts[:reply]
      # Resolve references and build the complete record before taking a slot
      # or marking dispatch. A deleted parent or a local rich-text/record
      # error must not claim a post may have landed or consume publishing
      # capacity. Sent writes are never refunded — see `take_and_write/4`.
      # The duplicate-reply check comes after the record is built, so what
      # the arguments alone refuse is refused before anything is read.
      take_and_write(
        effects,
        verb,
        fn backend, session ->
          with {:ok, prepared} <- backend.prepare_post(session, text, opts),
               {:ok, checked} <- not_replied(backend, session, opts[:reply], again),
               do: {:ok, {prepared, checked}}
        end,
        fn {opts, checked} ->
          fn backend, session ->
            before = sending_reply(session, parent)

            backend.post(session, text, opts)
            |> remember_reply(session, parent, before)
            |> unchecked_note(checked)
          end
        end
      )
    end
  end

  # A reply's parent is a post, and a quote is a post or a record the app
  # shows as a quoted card (`embed.record`): a feed, a list, a starter pack or
  # a labeler. The URI's collection says which before anything is read, so
  # another record is refused as such here rather than as a record the service
  # would not hand over.
  defp reference(nil, _check), do: :ok

  defp reference(uri, check) do
    with {:ok, _parts} <- check.(uri), do: :ok
  end

  defp quotable(uri),
    do:
      record_argument(
        uri,
        "quote",
        [:post, :generator, :list, :starter_pack, :labeler],
        "a post, a feed generator, a list, a starter pack or a labeler"
      )

  @doc """
  Check text against the configured network's post record limits.

  Runs before quota reservation and before the backend resolves rich-text
  mentions or performs any network request, so a refusal costs nothing. The
  limits come from the lexicon through `AtMcp.Network`: the two networks differ
  by more than two orders of magnitude here, and holding the Bluesky pair as
  literals is what made AtMcp refuse a 5,000-character post on a network that
  accepts 100,000. The lexicon specifies no minimum length; retain empty-text
  behavior.
  """
  def validate_post_text(text) do
    %{graphemes: graphemes, bytes: bytes} = AtMcp.Network.post_limits()

    cond do
      not String.valid?(text) -> {:error, :invalid_post_text}
      byte_size(text) > bytes or String.length(text) > graphemes -> {:error, :post_text_too_long}
      true -> :ok
    end
  end

  @doc """
  Like a post, a custom feed or a labeler: what the app shows a like count on.
  Any other record is refused before anything is sent, since nothing would
  count the like. A record named by a handle-form AT URI is liked by its DID
  form, which is how the AppView counts likes. One this account has liked
  already is not liked again: the like it has comes back, `unchanged: true`.

  `cid` may be nil: the subject's current CID is then taken from the same
  AppView read that finds an existing like. See `subject_cid/3`.
  """
  def like(effects, uri, cid \\ nil)

  # A like of a post in a space is written in that space.
  # Checked before a slot is taken (a member there; not already done), as a
  # public like or repost is.
  def like(_effects, "hidden:" <> _, _cid), do: hidden_ref("uri")

  def like(effects, "at:space/" <> _ = uri, cid) when is_binary(cid) or is_nil(cid) do
    with :ok <- AtMcp.Spaces.post_address(uri, "uri"), do: space_subject(effects, :like, uri, cid)
  end

  def like(effects, uri, cid) when is_binary(uri) and (is_binary(cid) or is_nil(cid)) do
    with {:ok, _} <-
           record_argument(
             uri,
             "uri",
             [:post, :generator, :labeler],
             "a post, a feed generator or a labeler"
           ) do
      take_and_write(
        effects,
        :like,
        fn backend, session -> once_with_cid(backend, session, :like, uri, cid) end,
        fn {uri, cid} -> fn backend, session -> backend.like(session, uri, cid) end end
      )
    end
  end

  # A like or repost of a post in a space is a record in that space
  # (`at:space/` URI, as like and repost answer it), deleted there.
  def unlike(effects, "at:space/" <> _ = like_uri), do: space_undo(effects, :unlike, like_uri)
  def unlike(effects, like_uri) when is_binary(like_uri), do: undo(effects, :unlike, like_uri)

  # A repost, like a like, names its subject by DID: the AppView counts a
  # repost whose subject is a handle-form AT URI nowhere.
  def repost(effects, uri, cid \\ nil)

  # A repost of a post in a space is written in that space: its members see it.
  def repost(_effects, "hidden:" <> _, _cid), do: hidden_ref("uri")

  def repost(effects, "at:space/" <> _ = uri, cid) when is_binary(cid) or is_nil(cid) do
    with :ok <- AtMcp.Spaces.post_address(uri, "uri"),
         do: space_subject(effects, :repost, uri, cid)
  end

  def repost(effects, uri, cid)
      when is_binary(uri) and (is_binary(cid) or is_nil(cid)) do
    with {:ok, _} <- at_uri_argument(uri, "uri"),
         :ok <- post_key_of(uri, "uri") do
      take_and_write(
        effects,
        :repost,
        fn backend, session -> once_with_cid(backend, session, :repost, uri, cid) end,
        fn {uri, cid} -> fn backend, session -> backend.repost(session, uri, cid) end end
      )
    end
  end

  # A like or repost reads the subject's view once, before anything is sent:
  # it names a record this account already has (see `once/5`) and carries the
  # subject's current CID.
  defp once_with_cid(backend, session, action, uri, cid) do
    cid = present(cid)

    with {:ok, uri} <- did_uri(backend, session, uri),
         {:ok, view} <- backend.subject_view(session, action, uri) do
      case view do
        %{record: existing} when is_binary(existing) ->
          {:ok,
           {:unchanged,
            %{
              subject_uri: uri,
              subject_cid: cid || view.cid,
              uri: existing,
              action: action,
              unchanged: true
            }}}

        _ ->
          with {:ok, cid} <- subject_cid(backend, session, uri, cid, view.cid),
               do: {:ok, {uri, cid}}
      end
    end
  end

  # The CID a like or repost records. A caller that leaves it out gets the
  # AppView's CID for the subject: a CID is a 59-character string that models
  # copy wrongly, and the URI already says which record is meant. One given is
  # checked against the AppView's, and when they differ, against the record
  # itself (`getRecord`), since the AppView can lag an update of a feed
  # generator or a labeler. A given CID the record still has is used; one it
  # does not have is refused, naming the record's. It is not replaced: a given
  # CID says which version the caller read, and AtMcp cannot tell a miscopy
  # from a record changed since it was read, so attaching the like to another
  # version without being asked would be a surprise. A subject the AppView has
  # no view of cannot be checked: a given CID is used as given, and an omitted
  # one cannot be filled in.
  defp subject_cid(_backend, _session, _uri, cid, cid) when is_binary(cid), do: {:ok, cid}

  defp subject_cid(_backend, _session, _uri, nil, current) when is_binary(current),
    do: {:ok, current}

  defp subject_cid(_backend, _session, _uri, cid, nil) when is_binary(cid), do: {:ok, cid}
  defp subject_cid(_backend, _session, uri, nil, nil), do: {:error, {:subject_cid_unknown, uri}}

  defp subject_cid(backend, session, uri, cid, _appview) do
    case backend.get_record(session, uri) do
      {:ok, %{cid: ^cid}} ->
        {:ok, cid}

      {:ok, %{cid: record}} when is_binary(record) ->
        {:error, {:subject_cid_mismatch, uri, cid, record}}

      {:ok, _no_cid} ->
        {:error,
         AtMcp.Effects.Failure.new(:refused,
           message:
             "#{cid} is not the AppView's CID for #{uri}, and the record read back carried no CID to check it against. Nothing was sent."
         )}

      error ->
        error
    end
  end

  defp space_subject(effects, kind, uri, cid) do
    take_and_write(
      effects,
      kind,
      fn backend, session ->
        backend.spaces(session, :prepare_space_subject, [kind, uri, cid])
      end,
      fn {kind, uri, cid} ->
        fn backend, session -> backend.spaces(session, :space_subject, [kind, uri, cid]) end
      end
    )
  end

  def unrepost(effects, "at:space/" <> _ = repost_uri),
    do: space_undo(effects, :unrepost, repost_uri)

  def unrepost(effects, repost_uri) when is_binary(repost_uri),
    do: undo(effects, :unrepost, repost_uri)

  defp space_undo(effects, action, uri) do
    take_and_write(effects, action, fn backend, session ->
      backend.spaces(session, :space_undo, [action, uri])
    end)
  end

  # A follow, block or mute names its subject by DID, so a handle is resolved
  # first, with a session, like a reply's parent. A handle that names no
  # account is an ordinary answer, and nothing was sent.
  def follow(effects, actor) when is_binary(actor) do
    take_and_write(
      effects,
      :follow,
      fn backend, session ->
        with {:ok, did} <- backend.resolve_actor(session, actor),
             do: once(backend, session, :follow, did, %{actor: did})
      end,
      fn did -> fn backend, session -> backend.follow(session, did) end end
    )
  end

  def unfollow(effects, follow_uri) when is_binary(follow_uri),
    do: undo(effects, :unfollow, follow_uri)

  def block(effects, actor) when is_binary(actor) do
    take_and_write(
      effects,
      :block,
      fn backend, session ->
        with {:ok, did} <- backend.resolve_actor(session, actor),
             do: once(backend, session, :block, did, %{actor: did})
      end,
      fn did -> fn backend, session -> backend.block(session, did) end end
    )
  end

  def unblock(effects, block_uri) when is_binary(block_uri),
    do: undo(effects, :unblock, block_uri)

  # The app makes one like, repost, follow or block of a subject: it reads the
  # account's own record from the AppView (`viewer.like`, `viewer.repost`,
  # `viewer.following`, `viewer.blocking`) and offers the undo instead. A
  # second one goes wrong either way: the reference PDS's createRecord deletes
  # the first, so the uri the first call returned names nothing and an undo of
  # it changes nothing; a service that keeps both has the AppView count one,
  # and an undo of either leaves the other. So the record the AppView names,
  # once the PDS confirms it still holds it with this subject, is returned as
  # `unchanged: true`, and nothing is sent or counted. A record written
  # moments ago that the AppView has not indexed yet is not seen.
  defp once(backend, session, action, subject, summary) do
    case backend.viewer_record(session, action, subject) do
      {:ok, nil} ->
        {:ok, subject}

      {:ok, existing} ->
        {:ok, {:unchanged, Map.merge(summary, %{uri: existing, action: action, unchanged: true})}}

      error ->
        error
    end
  end

  # Relationship removal inventories every shared and old Town record of the
  # named subject and keeps its repository root through execution. Likes and
  # reposts also remove the second record named by the AppView. The backend
  # prepares each removal before anything is sent.
  defp undo(effects, action, uri) do
    take_and_write(
      effects,
      action,
      fn backend, session -> backend.prepare_undo(session, action, uri) end,
      fn prepared -> fn backend, session -> backend.undo(session, prepared) end end
    )
  end

  def mute(effects, actor) when is_binary(actor) do
    take_and_write(
      effects,
      :mute,
      fn backend, session -> backend.resolve_actor(session, actor) end,
      fn did -> fn backend, session -> backend.mute(session, did) end end
    )
  end

  def unmute(effects, actor) when is_binary(actor) do
    take_and_write(
      effects,
      :unmute,
      fn backend, session -> backend.resolve_actor(session, actor) end,
      fn did -> fn backend, session -> backend.unmute(session, did) end end
    )
  end

  # A post in a space (`at:space/` URI) is deleted there.
  def delete_post(effects, "at:space/" <> _ = post_uri) do
    with :ok <- AtMcp.Spaces.post_address(post_uri, "uri") do
      take_and_write(effects, :delete_post, fn backend, session ->
        backend.spaces(session, :space_delete_post, [post_uri])
      end)
    end
  end

  def delete_post(effects, post_uri) when is_binary(post_uri) do
    take_and_write(effects, :delete_post, fn backend, session ->
      backend.delete_post(session, post_uri)
    end)
  end

  # Collections that at_mcp writes with its own tools, mapped to those tools.
  # The tools check things a raw write would not: a reply's gate, a like
  # made only once, a resolved handle, a profile merged with what was read.
  # put_record and delete_record refuse these collections and point to the tools.
  @own_tools [
    post: ~w(post reply delete_post),
    like: ~w(like unlike),
    repost: ~w(repost unrepost),
    follow: ~w(follow unfollow),
    block: ~w(block unblock),
    profile: ~w(update_profile),
    link: ~w(update_profile),
    list: ~w(create_list update_list delete_list),
    list_item: ~w(add_to_list remove_from_list),
    list_block: ~w(block_list unblock_list),
    starter_pack: ~w(create_starter_pack update_starter_pack delete_starter_pack),
    list_opt_out: ~w(set_list_opt_out),
    threadgate: ~w(set_post_interactions),
    postgate: ~w(set_post_interactions),
    status: ~w(set_status),
    content_visibility: ~w(set_preference),
    notification_declaration: ~w(set_preference),
    endorsement: ~w(endorse_agent withdraw_endorsement)
  ]

  @doc false
  # For the test that every collection a tool beyond a write grant writes is
  # refused here: put_record is a write tool and mustn't reach past it.
  def own_tools, do: @own_tools

  @doc """
  Creates or replaces a record in this account's own repository. Collections
  in `@own_tools` are refused.

  - Without `rkey`, the server picks a key and creates a new record.
  - With `rkey`, AtMcp reads the current record first and writes with
    `swapRecord` set to that record's CID, or to null when there is no
    record. If the record changes in between, the server refuses the write.
  - With `cid`, AtMcp also compares the current CID to `cid` and refuses
    before sending anything if they differ.

  A missing `$type` is set to the collection. The server validates the record
  when it knows the collection's lexicon, and stores it unchecked otherwise.
  """
  def put_record(effects, collection, rkey, record, cid \\ nil) do
    with :ok <- writable_collection(collection),
         :ok <- not_a_space_collection(collection),
         :ok <- record_key(rkey),
         :ok <- optional_text(cid, "cid"),
         :ok <-
           only_with(
             cid,
             rkey != nil,
             "cid",
             "applies only to an existing record, so give rkey as well"
           ),
         {:ok, record} <- typed_record(record, collection) do
      take_and_write(
        effects,
        :put_record,
        fn backend, session ->
          backend.prepare_record_write(session, {:put, collection, rkey, record, cid})
        end,
        fn prepared -> fn backend, session -> backend.write_record(session, prepared) end end
      )
    end
  end

  @doc """
  Deletes a record from this account's own repository by collection and key,
  with the same collection and `cid` checks as `put_record/5`. If there is no
  record at the key, AtMcp sends nothing and counts nothing.
  """
  def delete_record(effects, collection, rkey, cid \\ nil) do
    with :ok <- writable_collection(collection),
         :ok <- record_key(rkey || :missing),
         :ok <- optional_text(cid, "cid") do
      take_and_write(
        effects,
        :delete_record,
        fn backend, session ->
          backend.prepare_record_write(session, {:delete, collection, rkey, cid})
        end,
        fn prepared -> fn backend, session -> backend.write_record(session, prepared) end end
      )
    end
  end

  # An NSID as the protocol defines one: at least three dot-separated
  # segments, a reversed domain and a name.
  @nsid ~r/\A[a-zA-Z]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+\.[a-zA-Z][a-zA-Z0-9]{0,62}\z/

  defp writable_collection(collection) when is_binary(collection) do
    # An NSID's authority is case-insensitive: App.Bsky.feed.post is the
    # post collection.
    normal = nsid_normal(collection)
    own = Enum.find(@own_tools, fn {kind, _} -> AtMcp.Network.collection?(normal, kind) end)

    cond do
      String.length(collection) > 317 or not Regex.match?(@nsid, collection) ->
        invalid("collection", "must be an NSID, such as sh.tangled.repo.issue")

      # Which of those tools a model can call depends on the tools its
      # session lists, which `AtMcp.MCP.Tools` knows and words.
      own ->
        {_kind, tools} = own
        {:error, {:own_collection, collection, tools}}

      true ->
        :ok
    end
  end

  defp writable_collection(_collection), do: invalid("collection", "must be an NSID")

  # Records that live only in a space (an agent's private notes, a space's
  # own records, a group's): written to the public repository they'd be
  # public, readable by anyone, and not where the application looks. Refused
  # before anything is sent. Deleting one from the public repository stays
  # allowed, so a copy written there by mistake can be taken back.
  @space_collection_prefixes ~w(town.delve.notes. town.delve.space. org.atgrp.)

  @doc """
  Whether `collection` names records that live only in a space, whatever
  the case of its authority (case-insensitive in an NSID).
  """
  def space_collection?(collection) when is_binary(collection),
    do: String.starts_with?(String.downcase(collection), @space_collection_prefixes)

  def space_collection?(_collection), do: false

  @doc """
  `nsid` with its authority (every segment but the last) lower-cased, as
  NSIDs compare: the name segment keeps its case.
  """
  def nsid_normal(nsid) when is_binary(nsid) do
    case String.split(nsid, ".") do
      [_] ->
        nsid

      parts ->
        ((parts |> Enum.drop(-1) |> Enum.map(&String.downcase/1)) ++ [List.last(parts)])
        |> Enum.join(".")
    end
  end

  # put_record writes no town.delve collection at all: every town record
  # that belongs in a public repository has a tool of its own, and the
  # town's records that live in spaces (notes, a space's own) must never be
  # published, including ones made after this was written.
  defp not_a_space_collection(collection) do
    normal = String.downcase(collection)

    if space_collection?(collection) or String.starts_with?(normal, "town.delve."),
      do: {:error, {:space_collection, collection}},
      else: :ok
  end

  # A record key as the protocol defines one. Left out of a put, the service
  # picks one.
  defp record_key(nil), do: :ok

  defp record_key(rkey) when is_binary(rkey) do
    if rkey not in [".", ".."] and rkey =~ ~r/\A[A-Za-z0-9._:~-]{1,512}\z/,
      do: :ok,
      else:
        invalid(
          "rkey",
          ~s(must be a record key: 1 to 512 characters, each a letter, a digit, or one of . _ : ~ -, and not "." or "..")
        )
  end

  defp record_key(_rkey), do: invalid("rkey", "must be a record key")

  defp typed_record(record, collection) when is_map(record) do
    case Map.get(record, "$type", collection) do
      ^collection ->
        {:ok, Map.put(record, "$type", collection)}

      other ->
        invalid(
          "record",
          "$type must equal the collection, #{collection}, but it is #{inspect(other)}"
        )
    end
  end

  defp typed_record(_record, _collection), do: invalid("record", "must be a JSON object")

  @doc """
  Change this account's profile. `updates` holds only what changes:
  `:display_name`, `:description`, `:avatar`, `:banner`, `:pronouns` and
  `:website` (`""` removes either), and `:links`, the links the profile shows,
  in order, as `%{url, title}` (`[]` removes them all). The profile record is
  read first and every other field kept.
  """
  def update_profile(effects, updates) when is_list(updates) do
    with :ok <- validate_profile(updates) do
      take_and_write(effects, :update_profile, fn backend, session ->
        backend.update_profile(session, updates)
      end)
    end
  end

  # What `actor.profile` and `actor.link` allow, and what the AppView shows: a
  # profile view carries a website only when it starts with https:// and a
  # link only when it is https and not a URL shortener (`profileWebsite` in
  # packages/bsky/src/views/index.ts, and views/profile-link-rules.ts).
  # Text over its limit isn't cut: the record is invalid, and the AppView then
  # shows none of the profile (at_mcp#611).
  @profile_limits %{
    display_name: %{graphemes: 64, bytes: 640},
    description: %{graphemes: 256, bytes: 2_560},
    pronouns: %{graphemes: 20, bytes: 200},
    link_title: %{graphemes: 40, bytes: 320},
    links: 10
  }

  # `SHORTENER_DOMAINS` in the AppView's views/profile-link-rules.ts at
  # 9f66a7e: a profile link to one of these is never shown.
  @shortener_domains ~w(adf.ly bit.ly bitly.com bl.ink buff.ly clck.ru cutt.ly goo.gl is.gd
    lnkd.in ow.ly rb.gy rebrand.ly s.id short.gy shorturl.at t.co t.ly tiny.cc tinyurl.com v.gd
    x.gd)

  @doc "What `update_profile` refuses beyond: each text, a link's title, how many links."
  def profile_limits, do: @profile_limits

  @doc """
  The first of `texts` (`{field, text}`) over its limit in a profile, as
  `{field, what is wrong}`, or nil. For a saved profile, whose text another
  app may have written.
  """
  def profile_text_over_limit(texts) do
    Enum.find_value(texts, fn {field, text} ->
      case is_binary(text) && over_limit(text, Map.fetch!(@profile_limits, field)) do
        said when is_binary(said) -> {field, said}
        _ -> nil
      end
    end)
  end

  @doc false
  def shortener_domains, do: @shortener_domains

  defp validate_profile(updates) do
    with :ok <- bounded(updates[:display_name], "display_name", @profile_limits.display_name),
         :ok <- bounded(updates[:description], "description", @profile_limits.description),
         :ok <- bounded(updates[:pronouns], "pronouns", @profile_limits.pronouns),
         :ok <- website(updates[:website]),
         :ok <- profile_links(Keyword.fetch(updates, :links)),
         :ok <- profile_labels(Keyword.fetch(updates, :labels)) do
      :ok
    end
  end

  # `com.atproto.label.defs#selfLabels`: at most 10 values, each at most 128
  # bytes.
  defp profile_labels(:error), do: :ok

  defp profile_labels({:ok, labels}) when is_list(labels) and length(labels) > 10,
    do: invalid("labels", "a record carries at most 10 self-labels; this is #{length(labels)}")

  defp profile_labels({:ok, labels}) when is_list(labels) do
    labels
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {label, i} ->
      cond do
        not is_binary(label) or label == "" or not String.valid?(label) ->
          invalid("labels[#{i}]", "must be a non-empty string")

        byte_size(label) > 128 ->
          invalid("labels[#{i}]", "may be at most 128 bytes")

        label in Enum.take(labels, i) ->
          invalid("labels[#{i}]", "#{label} is already in labels")

        true ->
          nil
      end
    end)
  end

  defp profile_labels({:ok, _other}), do: invalid("labels", "must be a list of strings")

  defp bounded(nil, _field, _limits), do: :ok

  defp bounded(text, field, limits) when is_binary(text) do
    cond do
      not String.valid?(text) -> invalid(field, "must be valid UTF-8")
      said = over_limit(text, limits) -> invalid(field, said)
      true -> :ok
    end
  end

  defp bounded(_text, field, _limits), do: invalid(field, "must be a string")

  defp over_limit(text, %{graphemes: graphemes, bytes: bytes}) do
    length = String.length(text)

    cond do
      length > graphemes ->
        "may be at most #{graphemes} characters; this is #{length}"

      byte_size(text) > bytes ->
        "may be at most #{bytes} bytes; this is #{byte_size(text)}"

      true ->
        nil
    end
  end

  defp website(nil), do: :ok
  defp website(""), do: :ok

  defp website(url) do
    if https?(url),
      do: :ok,
      else: invalid("website", "must be an https:// URL; the app shows no other")
  end

  defp https?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host}} when is_binary(host) and host != "" -> true
      _ -> false
    end
  end

  defp https?(_url), do: false

  defp profile_links(:error), do: :ok

  defp profile_links({:ok, links}) when is_list(links) do
    max = @profile_limits.links

    with :ok <- served("actor.link"),
         :ok <-
           if(length(links) > max,
             do:
               invalid("links", "a profile shows at most #{max} links; this is #{length(links)}"),
             else: :ok
           ) do
      links
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, MapSet.new()}, fn {link, i}, {:ok, seen} ->
        case profile_link(link, "links[#{i}]", seen) do
          {:ok, seen} -> {:cont, {:ok, seen}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, _seen} -> :ok
        error -> error
      end
    end
  end

  defp profile_links({:ok, _other}), do: invalid("links", "must be a list of {url, title}")

  defp profile_link(%{url: url} = link, field, seen) do
    host =
      with {:ok, %URI{host: host}} when is_binary(host) <- URI.new(url), do: String.downcase(host)

    cond do
      not https?(url) ->
        invalid(field, "url must be an https:// URL; the app shows no other")

      Enum.any?(@shortener_domains, &(host == &1 or String.ends_with?(host, "." <> &1))) ->
        invalid(field, "#{host} is a URL shortener, and the app does not show a link to one")

      MapSet.member?(seen, url) ->
        invalid(field, "#{url} is already in links; the app shows each once")

      true ->
        with :ok <- bounded(Map.get(link, :title), field <> ".title", @profile_limits.link_title),
             do: {:ok, MapSet.put(seen, url)}
    end
  end

  defp profile_link(_link, field, _seen), do: invalid(field, "must be {url, title}")

  @doc """
  Mark notifications seen up to `seen_at`, now when it is nil. A `seen_at`
  that is not an ISO 8601 date-time is refused before anything is sent.

  A `seen_at` after now is sent as given, as the service accepts it and a
  caller may mean it, and the result's `note` says how far ahead it is:
  notifications that arrive before then will read as seen though nobody saw
  them.
  """
  def update_seen(effects, seen_at \\ nil) do
    # Now is kept to the millisecond: the AppView counts a notification unread
    # when it was indexed after the seen time, so a time cut to the second
    # would leave unread whatever arrived earlier in that second.
    seen =
      case seen_at do
        %DateTime{} = dt ->
          {:ok, dt}

        nil ->
          {:ok, DateTime.utc_now() |> DateTime.truncate(:millisecond)}

        iso when is_binary(iso) ->
          case DateTime.from_iso8601(iso) do
            {:ok, dt, _} ->
              {:ok, dt}

            {:error, _} ->
              invalid(
                "seen_at",
                "must be an ISO 8601 date-time with a time zone, e.g. 2026-01-01T12:00:00Z; got #{inspect(iso)}"
              )
          end
      end

    with {:ok, seen} <- seen,
         :ok <- not_far_ahead(seen, DateTime.utc_now()),
         {:ok, result} <-
           take_and_write(effects, :update_seen, fn backend, session ->
             backend.update_seen(session, seen)
           end) do
      {:ok, seen_ahead(result, seen, DateTime.utc_now())}
    end
  end

  # The app's marker never moves back, so a time far ahead can't be undone:
  # every notification until then would read as seen, for the app and for
  # since: last_read, with no way to undo it. A few minutes of clock
  # difference are allowed.
  @seen_ahead_max_s 300
  defp not_far_ahead(seen, now) do
    ahead = DateTime.diff(seen, now, :second)

    if ahead > @seen_ahead_max_s,
      do:
        invalid(
          "seen_at",
          "is #{span(ahead)} after now (#{DateTime.to_iso8601(DateTime.truncate(now, :second))}); the seen marker never moves back, so every notification until then would read as seen for good. Give a time no later than now"
        ),
      else: :ok
  end

  defp seen_ahead(result, seen, now) do
    case DateTime.diff(seen, now, :second) do
      ahead when ahead > 0 ->
        Map.put(
          result,
          :note,
          "seen_at is #{span(ahead)} after now (#{DateTime.to_iso8601(DateTime.truncate(now, :second))}): " <>
            "notifications that arrive before then will read as seen"
        )

      _ ->
        result
    end
  end

  # A span of seconds in its two largest units: `1 min 50 s`, `3 d 4 h`.
  defp span(seconds) do
    [{86_400, "d"}, {3_600, "h"}, {60, "min"}, {1, "s"}]
    |> Enum.map_reduce(seconds, fn {size, unit}, left ->
      {{div(left, size), unit}, rem(left, size)}
    end)
    |> elem(0)
    |> Enum.drop_while(fn {n, _} -> n == 0 end)
    |> Enum.take(2)
    |> Enum.reject(fn {n, _} -> n == 0 end)
    |> Enum.map_join(" ", fn {n, unit} -> "#{n} #{unit}" end)
  end

  # --- saved feeds, live status, feed feedback ---

  @doc """
  Save a custom feed or a list to this account's feeds, pinned (shown as a tab
  on the home screen) or not. A feed already saved is pinned or unpinned as
  asked, and one already as asked, or saved with `pinned` nil, is left alone;
  a new one saved with `pinned` nil is not pinned. Saved feeds are a preference
  (`savedFeedsPrefV2`); the preferences are read and written back whole, and
  `actor.putPreferences` has no compare-and-swap, so a change another client
  makes between the read and the write is lost.
  """
  def save_feed(effects, uri, pinned) when is_binary(uri),
    do: saved_feed(effects, :save_feed, uri, pinned)

  @doc "Remove a custom feed or a list from this account's saved feeds."
  def unsave_feed(effects, uri) when is_binary(uri),
    do: saved_feed(effects, :unsave_feed, uri, nil)

  defp saved_feed(effects, verb, uri, pinned) do
    with {:ok, _} <-
           record_argument(uri, "uri", [:generator, :list], "a feed generator or a list"),
         :ok <-
           if(verb == :unsave_feed or is_nil(pinned) or is_boolean(pinned),
             do: :ok,
             else: invalid("pinned", "must be true or false")
           ) do
      take_and_write(
        effects,
        verb,
        fn backend, session ->
          with {:ok, uri} <- did_uri(backend, session, uri),
               do: backend.prepare_saved_feed(session, {verb, uri, pinned})
        end,
        fn prepared -> fn backend, session -> backend.write_preferences(session, prepared) end end
      )
    end
  end

  # --- settings: preferences, notification settings, activity subscriptions ---

  @doc """
  The account's settings as the app shows them (`AtMcp.Preferences`): each
  preference kind, the saved feeds, whether to hide the account's posts from
  recommendations, and who may subscribe to its posts.
  """
  def get_preferences(effects),
    do: with_session(effects, fn backend, session -> backend.get_preferences(session) end)

  @doc """
  Change one kind of setting (`AtMcp.Preferences.kinds/0`): the fields given
  in `fields` (a map, `nil` for one not given) and nothing else. The request
  is read before a session is taken. The preferences, or the declaration
  record, are read first, so a setting already as asked is left alone
  (`unchanged`) and the result names the fields that changed with their
  values before and after. A list in `reply_rule` named by a handle is
  written in its DID form.
  """
  def set_preference(effects, kind, fields) when is_map(fields) do
    with {:ok, kind, changes} <- AtMcp.Preferences.request(kind, fields) do
      take_and_write(
        effects,
        :set_preference,
        fn backend, session -> backend.prepare_preference(session, {kind, changes}) end,
        fn prepared -> fn backend, session -> backend.write_preference(session, prepared) end end
      )
    end
  end

  @doc "The account's notification settings, one per reason (`AtMcp.Preferences`)."
  def get_notification_settings(effects),
    do:
      with_session(effects, fn backend, session -> backend.get_notification_settings(session) end)

  @doc """
  Change the notification setting of one reason: `include` (`all` or
  `follows`, for the reasons that take it), `list` and `push`, each left as it
  is when nil. The settings are read first, so one already as asked is left
  alone.
  """
  def set_notification_setting(effects, reason, opts) when is_list(opts) do
    with {:ok, reason, changes} <- AtMcp.Preferences.notification_request(reason, opts) do
      take_and_write(
        effects,
        :set_notification_setting,
        fn backend, session ->
          backend.prepare_notification_setting(session, {reason, changes})
        end,
        fn prepared ->
          fn backend, session -> backend.write_notification_setting(session, prepared) end
        end
      )
    end
  end

  @doc """
  Subscribe to an account's posts (`posts`), and to its replies too
  (`replies`), as the app's bell on a profile does; both false unsubscribes.
  The account is read first: one whose own setting does not let this account
  subscribe is refused, as the app offers no bell for it, and a subscription
  already as asked is left alone.
  """
  def subscribe_to_activity(effects, actor, posts, replies) when is_binary(actor) do
    with :ok <- boolean_argument(posts, "posts"),
         :ok <- boolean_argument(replies, "replies"),
         :ok <-
           if(replies and not posts,
             do:
               invalid(
                 "replies",
                 "the app subscribes to replies only with posts; give posts true as well"
               ),
             else: :ok
           ) do
      take_and_write(
        effects,
        :subscribe_to_activity,
        fn backend, session ->
          with :ok <-
                 if(own_actor?(session, actor),
                   do: invalid("actor", "an account cannot subscribe to its own posts"),
                   else: :ok
                 ),
               {:ok, did} <- backend.resolve_actor(session, actor),
               # A handle in another case, or another handle of this account,
               # resolves to its own DID.
               :ok <-
                 if(did == did_of(session),
                   do: invalid("actor", "an account cannot subscribe to its own posts"),
                   else: :ok
                 ),
               do:
                 backend.prepare_activity_subscription(session, did, %{
                   posts: posts,
                   replies: replies
                 })
        end,
        fn prepared ->
          fn backend, session -> backend.put_activity_subscription(session, prepared) end
        end
      )
    end
  end

  defp boolean_argument(value, _field) when is_boolean(value), do: :ok
  defp boolean_argument(_value, field), do: invalid(field, "must be true or false")

  @doc "The accounts this account is subscribed to, with what it gets of each."
  def get_activity_subscriptions(effects, opts \\ []) do
    paged(effects, opts, fn backend, session, page ->
      backend.get_activity_subscriptions(session, page)
    end)
  end

  # --- moderation: reports, muted words, moderation lists, labelers ---

  @doc """
  Report a post, list, feed, starter pack or account to a moderation service.
  `subject` is an AT URI, or a handle or DID for an account; `reason` one of
  `AtMcp.Moderation.reasons/0`; `opts` takes `:details` and `:labeler` (a
  handle or DID; the network's own moderation service when nil). Everything
  the report names is read before it is sent: the service must be one this
  account subscribes to, or the network's own, and must take reports on this
  kind of subject and for this reason, as the app's report dialog checks. A
  report reaches the people who moderate that service; it cannot be
  withdrawn.
  """
  def report(effects, subject, reason, opts \\ []) when is_binary(subject) do
    details = present(opts[:details])
    labeler = present(opts[:labeler])

    with :ok <- served_nsid("com.atproto.moderation.createReport"),
         {:ok, reason} <- AtMcp.Moderation.reason(reason),
         :ok <- report_details(details),
         {:ok, named} <- report_subject(subject) do
      take_and_write(
        effects,
        :report,
        fn backend, session ->
          with {:ok, subject} <- resolve_report_subject(backend, session, named),
               {:ok, service} <- report_service(backend, session, labeler) do
            backend.prepare_report(session, %{
              subject: subject,
              reason: reason,
              details: details,
              labeler: service
            })
          end
        end,
        fn prepared -> fn backend, session -> backend.send_report(session, prepared) end end
      )
    end
  end

  # `createReport.reason`: at most 20,000 bytes and 2,000 graphemes.
  defp report_details(nil), do: :ok

  defp report_details(details) when is_binary(details) do
    cond do
      not String.valid?(details) -> invalid("details", "must be valid UTF-8")
      byte_size(details) > 20_000 -> invalid("details", "may be at most 20000 bytes")
      String.length(details) > 2_000 -> invalid("details", "may be at most 2000 characters")
      true -> :ok
    end
  end

  defp report_details(_details), do: invalid("details", "must be a string")

  # What the app's report dialog reports (`parseReportSubject` in social-app's
  # ReportDialog/utils at 485405a): a post, list, feed or starter pack, or an
  # account. A live status and a profile link go only to Bluesky's own
  # service in the app, and are not offered here.
  # A post in a group's space goes to that group's own moderation queue, not
  # to a moderation service, which can't read it.
  defp report_subject("at:space/" <> _),
    do:
      invalid(
        "subject",
        "is a post in a group's space: report it to the group's own moderators with report_in_group"
      )

  defp report_subject("at://" <> _ = uri) do
    with {:ok, parts} <-
           record_argument(
             uri,
             "subject",
             [:post, :list, :generator, :starter_pack],
             "a post, list, feed or starter pack, or a handle or DID for an account"
           ),
         do: {:ok, {:record, parts}}
  end

  defp report_subject(actor) do
    case present(actor) do
      nil -> invalid("subject", "must be an AT URI, or a handle or DID for an account")
      actor -> {:ok, {:account, actor}}
    end
  end

  # The app offers no report of the account's own posts, lists or itself.
  defp resolve_report_subject(backend, session, {:record, {repo, collection, rkey}}) do
    with :ok <- not_own_report(session, repo),
         {:ok, did} <- backend.resolve_actor(session, repo),
         :ok <- not_own_report(session, did),
         do: {:ok, {:record, "at://#{did}/#{collection}/#{rkey}", collection}}
  end

  defp resolve_report_subject(backend, session, {:account, actor}) do
    with :ok <- not_own_report(session, actor),
         {:ok, did} <- backend.resolve_actor(session, actor),
         :ok <- not_own_report(session, did),
         do: {:ok, {:account, did}}
  end

  defp not_own_report(session, actor) do
    if own_actor?(session, actor),
      do:
        invalid(
          "subject",
          "this is this account or its own record; the app offers no report of either"
        ),
      else: :ok
  end

  defp report_service(_backend, _session, nil) do
    case AtMcp.Network.moderation_service() do
      nil ->
        invalid(
          "labeler",
          "#{AtMcp.Network.label()} names no moderation service of its own, so give the labeler to send the report to"
        )

      did ->
        {:ok, did}
    end
  end

  defp report_service(backend, session, labeler), do: backend.resolve_actor(session, labeler)

  defp served_nsid(nsid) do
    case AtMcp.Endpoints.not_served(AtMcp.Network.name(), nsid) do
      nil -> :ok
      evidence -> {:error, {:not_served, nsid, evidence}}
    end
  end

  @doc """
  Mute a word, tag or phrase (`AtMcp.Moderation.word_request/2`): `opts` takes
  `:tags_only`, `:duration` and `:only_non_followed`. A word muted already is
  changed to what is asked rather than muted twice; one already muted exactly
  so is left alone.
  """
  def mute_word(effects, value, opts \\ []) do
    with {:ok, word} <- AtMcp.Moderation.word_request(value, opts),
         do: moderation_preference(effects, :mute_word, {:mute_word, word})
  end

  @doc "Unmute every muted word with this value, ignoring case."
  def unmute_word(effects, value) do
    with {:ok, value} <- AtMcp.Moderation.unmute_request(value),
         do: moderation_preference(effects, :unmute_word, {:unmute_word, value})
  end

  @doc """
  Subscribe to a labeler (`subscribe?` true) or unsubscribe from one. The
  account is read first: one that runs no labeler is refused, and so is the
  network's own moderation service, which every account has.
  """
  def subscribe_labeler(effects, actor, subscribe?) when is_binary(actor) do
    verb = if subscribe?, do: :subscribe_labeler, else: :unsubscribe_labeler

    take_and_write(
      effects,
      verb,
      fn backend, session ->
        with {:ok, did} <- backend.resolve_actor(session, actor),
             do: backend.prepare_moderation_preference(session, {verb, did})
      end,
      fn prepared -> fn backend, session -> backend.write_preferences(session, prepared) end end
    )
  end

  @doc """
  What the app does with a label: `show`, `warn` or `hide`. Without
  `labeler`, one of the four labels of the app's moderation screen
  (`AtMcp.Moderation.global_labels/0`), whichever labeler applies it; with
  one, a label that labeler defines.
  """
  def set_label_visibility(effects, label, visibility, labeler \\ nil) do
    labeler = present(labeler)

    with {:ok, stored} <- label_visibility(visibility),
         :ok <- label_argument(label, labeler) do
      take_and_write(
        effects,
        :set_label_visibility,
        fn backend, session ->
          with {:ok, did} <-
                 if(labeler, do: backend.resolve_actor(session, labeler), else: {:ok, nil}),
               do:
                 backend.prepare_moderation_preference(
                   session,
                   {:set_label_visibility, label, stored, did}
                 )
        end,
        fn prepared -> fn backend, session -> backend.write_preferences(session, prepared) end end
      )
    end
  end

  defp label_visibility(visibility) do
    case AtMcp.Moderation.stored_visibility(visibility) do
      {:ok, stored} -> {:ok, stored}
      :error -> invalid("visibility", "must be show, warn or hide")
    end
  end

  defp label_argument(label, nil) do
    if label in AtMcp.Moderation.global_labels(),
      do: :ok,
      else:
        invalid(
          "label",
          "without labeler, must be one of the labels of the app's moderation screen: #{Enum.join(AtMcp.Moderation.global_labels(), ", ")}; a label a labeler defines takes that labeler"
        )
  end

  defp label_argument(label, _labeler) when is_binary(label) and label != "", do: :ok
  defp label_argument(_label, _labeler), do: invalid("label", "must be a label's identifier")

  defp moderation_preference(effects, verb, request) do
    take_and_write(
      effects,
      verb,
      fn backend, session -> backend.prepare_moderation_preference(session, request) end,
      fn prepared -> fn backend, session -> backend.write_preferences(session, prepared) end end
    )
  end

  @doc """
  Mute every account on a moderation list (`graph.muteActorList`), or unmute
  them. The list is read first, so a list that is gone, or one that is not a
  moderation list, is refused before anything is sent; the app offers muting
  for moderation lists alone. The service keeps the mute by the list's AT URI
  in DID form.
  """
  def mute_list(effects, uri) when is_binary(uri), do: list_mute(effects, :mute_list, uri)
  def unmute_list(effects, uri) when is_binary(uri), do: list_mute(effects, :unmute_list, uri)

  defp list_mute(effects, verb, uri) do
    with {:ok, _parts} <- record_argument(uri, "uri", [:list], "a list") do
      take_and_write(
        effects,
        verb,
        fn backend, session ->
          with {:ok, uri} <- did_uri(backend, session, uri),
               do: backend.prepare_list_mute(session, {verb, uri})
        end,
        fn prepared -> fn backend, session -> backend.mute_list(session, prepared) end end
      )
    end
  end

  @doc """
  Block every account on a moderation list: a `graph.listblock` record naming
  the list in DID form. The list is read first; the app offers blocking for
  moderation lists alone. A list this account blocks already is left as it
  is, and the result names that block.
  """
  def block_list(effects, uri) when is_binary(uri) do
    with {:ok, _parts} <- record_argument(uri, "uri", [:list], "a list") do
      list_write(effects, :block_list, fn backend, session ->
        with {:ok, uri} <- did_uri(backend, session, uri), do: {:ok, {:block_list, uri}}
      end)
    end
  end

  @doc """
  Stop blocking the accounts on a list: every `graph.listblock` record of
  this account's that names it is deleted. `uri` is the list, or one of those
  records.
  """
  def unblock_list(effects, uri) when is_binary(uri) do
    with {:ok, {_repo, collection, _rkey} = parts} <-
           record_argument(uri, "uri", [:list, :list_block], "a list or a list block") do
      list_write(effects, :unblock_list, fn backend, session ->
        if AtMcp.Network.collection?(collection, :list_block) do
          with {:ok, uri} <-
                 own_record(
                   session,
                   parts,
                   "uri",
                   "unblock_list deletes a list block this account made"
                 ),
               do: {:ok, {:unblock_list, uri}}
        else
          with {:ok, uri} <- did_uri(backend, session, uri), do: {:ok, {:unblock_list, uri}}
        end
      end)
    end
  end

  @doc "The moderation lists this account mutes (`muted`) or blocks (`blocked`), a page at a time."
  def get_moderation_lists(effects, kind, opts \\ []) do
    if kind in ["muted", "blocked"] do
      paged(effects, opts, fn backend, session, page ->
        backend.get_moderation_lists(session, kind, page)
      end)
    else
      invalid("kind", "must be muted or blocked")
    end
  end

  @doc """
  Labelers in detail: the labels each defines and its policies, what reports
  it takes, and this account's settings for it. `actors` are handles or DIDs;
  none reads the labelers this account takes labels from.
  """
  def get_labelers(effects, actors) when is_list(actors) do
    with :ok <- if(actors == [], do: :ok, else: validate_batch(actors)) do
      with_session(effects, fn backend, session ->
        with {:ok, dids} <- resolve_actors(backend, session, Enum.uniq(actors)),
             do: backend.get_labelers(session, if(dids == [], do: nil, else: Enum.uniq(dids)))
      end)
    end
  end

  # The AppView counts a live status as lasting at least 5 minutes and at
  # most 4 hours, whatever the record says (`status` in
  # packages/bsky/src/views/index.ts), so a duration outside that is refused
  # rather than written as one thing and shown as another.
  @status_minutes 5..240

  @doc "How long a live status may last, in minutes, as the AppView shows one."
  def status_minutes, do: @status_minutes

  @doc """
  Say this account is live: `kind` `"live"` with `:url` (where to watch),
  `:duration_minutes` and optionally the link card's `:title` and
  `:description`; or `"clear"` to end it. The status record is read first, so
  the result names what it replaced.
  """
  def set_status(effects, kind, opts \\ []) do
    with {:ok, request} <- status_request(kind, opts) do
      take_and_write(
        effects,
        :set_status,
        fn backend, session -> backend.prepare_status(session, request) end,
        fn prepared -> fn backend, session -> backend.write_status(session, prepared) end end
      )
    end
  end

  defp status_request("clear", _opts), do: {:ok, :clear}

  defp status_request("live", opts) do
    minutes = opts[:duration_minutes]
    first..last//_ = @status_minutes

    cond do
      not https_or_http?(opts[:url]) ->
        invalid("url", "must be an http or https URL: where to watch")

      not is_integer(minutes) or minutes not in @status_minutes ->
        invalid(
          "duration_minutes",
          "must be #{first} to #{last}: the AppView shows a live status for no less than #{first} minutes and no more than #{last}"
        )

      true ->
        with :ok <- optional_text(opts[:title], "title"),
             :ok <- optional_text(opts[:description], "description") do
          {:ok,
           {:live,
            %{
              url: opts[:url],
              minutes: minutes,
              title: opts[:title],
              description: opts[:description]
            }}}
        end
    end
  end

  defp status_request(_kind, _opts), do: invalid("kind", "must be live or clear")

  defp https_or_http?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  defp https_or_http?(_url), do: false

  defp optional_text(nil, _field), do: :ok
  defp optional_text(text, _field) when is_binary(text), do: :ok
  defp optional_text(_text, field), do: invalid(field, "must be a string")

  @feedback_events %{"show_more" => :request_more, "show_less" => :request_less}

  # The feeds the app always offers feedback on, whatever their generator
  # says: Bluesky's own Discover and video feeds, in production and staging
  # (`FEEDBACK_FEEDS` = `PROD_FEEDS` ++ `STAGING_FEEDS` in social-app's
  # src/lib/constants.ts, read by `isDiscoverFeed` in
  # src/state/feed-feedback.tsx at 485405a). Its rule is
  # `isDiscover || feed.acceptsInteractions` (lines 72-76). Feeds of the
  # trending account (`TRENDING_DID`) need `acceptsInteractions` like any
  # other: `isTrendingFeed` only widens which events those feeds get, and
  # show more and show less are allowed for every feed
  # (`THIRD_PARTY_ALLOWED_INTERACTIONS`).
  @feedback_feeds [
    "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/whats-hot",
    "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/thevids",
    "at://did:plc:yofh3kx63drvfljkibw5zuxo/app.bsky.feed.generator/whats-hot",
    "at://did:plc:yofh3kx63drvfljkibw5zuxo/app.bsky.feed.generator/thevids"
  ]

  @doc "The feeds the app offers feedback on whatever their generator says."
  def feedback_feeds, do: @feedback_feeds

  @doc """
  Whether the app offers feedback on the feed at `uri` (in DID form) whose
  generator says `accepts_interactions`: one of `feedback_feeds/0`, or one
  that accepts interactions.
  """
  def takes_feedback?(uri, accepts_interactions),
    do: uri in @feedback_feeds or accepts_interactions == true

  # `feed.defs#interaction` bounds what a feed generator gave its item.
  @feedback_limits %{feed_context: 2000, req_id: 100}

  @doc false
  def feedback_limits, do: @feedback_limits

  @doc """
  Tell a custom feed to show more, or less, like one of its posts, as the
  app's menu on a feed item does. The feed is read first: one whose generator
  does not take feedback is refused before anything is sent. `:feed_context`
  and `:req_id` are what the feed gave the item when it served it.
  """
  def feed_feedback(effects, feed, uri, kind, opts \\ [])
      when is_binary(feed) and is_binary(uri) do
    with :ok <- served("feed.sendInteractions"),
         {:ok, _} <- record_argument(feed, "feed", [:generator], "a feed generator"),
         {:ok, _} <- post_uri(uri, "uri"),
         {:ok, event} <- feedback_event(kind),
         :ok <- feedback_text(opts[:feed_context], "feed_context"),
         :ok <- feedback_text(opts[:req_id], "req_id") do
      take_and_write(
        effects,
        :feed_feedback,
        fn backend, session ->
          with {:ok, feed} <- did_uri(backend, session, feed),
               {:ok, uri} <- did_uri(backend, session, uri) do
            backend.prepare_feed_feedback(session, %{
              feed: feed,
              item: uri,
              event: event,
              kind: kind,
              feed_context: opts[:feed_context],
              req_id: opts[:req_id]
            })
          end
        end,
        fn prepared ->
          fn backend, session -> backend.send_feed_feedback(session, prepared) end
        end
      )
    end
  end

  defp feedback_event(kind) do
    case Map.fetch(@feedback_events, kind) do
      {:ok, event} -> {:ok, event}
      :error -> invalid("kind", "must be show_more or show_less")
    end
  end

  defp feedback_text(nil, _field), do: :ok

  defp feedback_text(text, field) when is_binary(text) do
    max = Map.fetch!(@feedback_limits, String.to_existing_atom(field))

    if byte_size(text) <= max,
      do: :ok,
      else: invalid(field, "may be at most #{max} bytes, as the feed gave it")
  end

  defp feedback_text(_text, field), do: invalid(field, "must be a string")

  # --- lists and starter packs ---

  # The words the list tools use for a list's purpose, and the tokens the
  # service takes. A starter pack's list (`reference`) is made with its pack,
  # and `graph.getLists` does not return one.
  @list_purposes %{"curate" => :curatelist, "moderation" => :modlist}

  @doc "The purposes `create_list` and `get_lists` take, and the record token each names."
  def list_purposes, do: @list_purposes

  def get_list(effects, uri, opts \\ []) when is_binary(uri) do
    paged(effects, opts, fn backend, session, opts ->
      with {:ok, uri} <- did_uri(backend, session, uri), do: backend.get_list(session, uri, opts)
    end)
  end

  @doc """
  The lists an account made (`:actor`, this account when it is absent), or,
  with `:contains`, this account's lists, each with the list item that puts
  that account on it. `:purpose` keeps one kind.
  """
  def get_lists(effects, opts \\ []) do
    actor = present(opts[:actor])
    contains = present(opts[:contains])

    with {:ok, purposes} <- list_purpose_filter(opts[:purpose]) do
      paged(effects, Keyword.take(opts, [:limit, :cursor]), fn backend, session, page ->
        page = Keyword.put(page, :purposes, purposes)

        cond do
          is_nil(contains) ->
            backend.get_lists(session, actor || did_of(session), page)

          is_nil(actor) or AtMcp.Interactions.own_repo?(session, actor) ->
            backend.get_lists_with_membership(session, contains, page)

          true ->
            invalid(
              "actor",
              "with contains, the lists read are this account's own, so leave actor out"
            )
        end
      end)
    end
  end

  def get_starter_pack(effects, uri) when is_binary(uri) do
    with_session(effects, fn backend, session ->
      with {:ok, uri} <- did_uri(backend, session, uri),
           do: backend.get_starter_pack(session, uri)
    end)
  end

  @doc """
  The DID of the account a handle or DID names: a DID as given, this
  account's own handle without a read, any other handle resolved. One that
  does not resolve is `{:handle_not_resolved, handle}`.
  """
  def actor_did(_effects, "did:" <> _ = did), do: {:ok, did}

  def actor_did(effects, handle) when is_binary(handle) do
    with_session(effects, fn backend, session ->
      if AtMcp.Interactions.own_repo?(session, handle),
        do: {:ok, did_of(session)},
        else: backend.resolve_actor(session, handle)
    end)
  end

  # A list or starter pack named by an AT URI whose repository is a handle, in
  # the DID form records and the AppView name it by. The AppView looks a list
  # up by the URI string it is given, so a handle-form URI of a real list is
  # "List not found". This account's handle is its DID without a read; any
  # other handle is resolved, and one that does not resolve is
  # `{:handle_not_resolved, handle}`. A string that is not an AT URI is left
  # for the service to refuse.
  @doc false
  def did_uri(backend, session, uri) do
    case AtMcp.ATProto.parse_uri(uri) do
      {:ok, {"did:" <> _, _collection, _rkey}} ->
        {:ok, uri}

      {:ok, {repo, collection, rkey}} ->
        did =
          if AtMcp.Interactions.own_repo?(session, repo),
            do: {:ok, did_of(session)},
            else: backend.resolve_actor(session, repo)

        with {:ok, did} <- did, do: {:ok, "at://#{did}/#{collection}/#{rkey}"}

      {:error, _} ->
        {:ok, uri}
    end
  end

  @doc """
  Starter packs by exactly one of `:actor` (the packs that account made),
  `:query` (a search) or `:contains` (this account's packs, each with the list
  item that puts that account in it).
  """
  def get_starter_packs(effects, opts \\ []) do
    given = for key <- [:actor, :query, :contains], value = present(opts[key]), do: {key, value}

    case given do
      [{key, value}] ->
        paged(effects, Keyword.take(opts, [:limit, :cursor]), fn backend, session, page ->
          case key do
            :actor -> backend.get_actor_starter_packs(session, value, page)
            :query -> backend.search_starter_packs(session, value, page)
            :contains -> backend.get_starter_packs_with_membership(session, value, page)
          end
        end)

      _ ->
        invalid(
          "query",
          "give exactly one of actor, query or contains; this call gave #{given_names(given)}"
        )
    end
  end

  defp given_names([]), do: "none"
  defp given_names(given), do: Enum.map_join(given, " and ", fn {key, _} -> key end)

  @doc """
  Make a list. `fields`: `:name`, `:purpose` (`"curate"` or `"moderation"`),
  and optionally `:description` and `:avatar` (`%{data, mime_type}`).
  """
  def create_list(effects, fields) when is_map(fields) do
    with {:ok, purpose} <- list_purpose(fields[:purpose]),
         :ok <- text_argument(fields[:name] || "", "name", :list_name),
         :ok <- text_argument(fields[:description], "description", :description),
         :ok <- list_avatar(fields[:avatar]) do
      request =
        {:create_list,
         Map.merge(Map.take(fields, [:name, :description, :avatar]), %{purpose: purpose})}

      list_write(effects, :create_list, fn _backend, _session -> {:ok, request} end)
    end
  end

  @doc """
  Change a list of this account's. `changes` holds only what changes: `:name`,
  `:description` (`""` removes it) and `:avatar`. The list record is read
  first and every other field kept.
  """
  def update_list(effects, uri, changes) when is_binary(uri) and is_map(changes) do
    with {:ok, parts} <- record_argument(uri, "uri", [:list], "a list"),
         :ok <- some_change(changes, "name, description or avatar"),
         :ok <- text_argument(changes[:name], "name", :list_name),
         :ok <- text_argument(changes[:description], "description", :description),
         :ok <- list_avatar(changes[:avatar]) do
      list_write(effects, :update_list, fn _backend, session ->
        with {:ok, uri} <-
               own_record(session, parts, "uri", "update_list changes a list this account made") do
          {:ok, {:update_list, uri, changes}}
        end
      end)
    end
  end

  @doc "Delete a list of this account's and every list item on it, in one commit."
  def delete_list(effects, uri) when is_binary(uri) do
    with {:ok, parts} <- record_argument(uri, "uri", [:list], "a list") do
      list_write(effects, :delete_list, fn _backend, session ->
        with {:ok, uri} <-
               own_record(session, parts, "uri", "delete_list deletes a list this account made") do
          {:ok, {:delete_list, uri}}
        end
      end)
    end
  end

  @doc """
  Put an account on a list of this account's. `list` is the list's AT URI or
  a starter pack's, whose list it then is. A handle is resolved first.
  """
  def add_to_list(effects, list, actor) when is_binary(list) and is_binary(actor),
    do: membership(effects, :add_to_list, list, actor)

  @doc """
  Take an account off a list of this account's: every list item that puts it
  there is deleted, found by reading the account's list items.
  """
  def remove_from_list(effects, list, actor) when is_binary(list) and is_binary(actor),
    do: membership(effects, :remove_from_list, list, actor)

  defp membership(effects, verb, list, actor) do
    with {:ok, parts} <-
           record_argument(list, "list", [:list, :starter_pack], "a list or a starter pack") do
      list_write(effects, verb, fn backend, session ->
        with {:ok, list} <-
               own_record(
                 session,
                 parts,
                 "list",
                 "#{verb} changes a list or starter pack this account made"
               ),
             {:ok, did} <- backend.resolve_actor(session, actor) do
          {:ok, {verb, list, did}}
        end
      end)
    end
  end

  @doc """
  Make a starter pack: its list of `:actors` (handles or DIDs, resolved
  first), the pack naming it and up to three `:feeds`, all in one commit.
  `fields` also takes `:name` and `:description`.
  """
  def create_starter_pack(effects, fields) when is_map(fields) do
    actors = Enum.uniq(List.wrap(fields[:actors]))
    max = max_pack_actors()

    with :ok <- text_argument(fields[:name] || "", "name", :pack_name),
         :ok <- text_argument(fields[:description], "description", :description),
         :ok <- pack_feeds(fields[:feeds]),
         :ok <-
           if(length(actors) > max,
             do:
               invalid(
                 "actors",
                 "a starter pack is made in one commit, which holds at most #{max} accounts; this call gave #{length(actors)}"
               ),
             else: :ok
           ) do
      list_write(effects, :create_starter_pack, fn backend, session ->
        with {:ok, dids} <- resolve_actors(backend, session, actors) do
          {:ok,
           {:create_starter_pack,
            fields |> Map.take([:name, :description, :feeds]) |> Map.put(:actors, Enum.uniq(dids))}}
        end
      end)
    end
  end

  @doc """
  Change a starter pack of this account's: `:name`, `:description` (`""`
  removes it) or `:feeds` (`[]` removes them). Its accounts change with
  `add_to_list` and `remove_from_list`.
  """
  def update_starter_pack(effects, uri, changes) when is_binary(uri) and is_map(changes) do
    with {:ok, parts} <- record_argument(uri, "uri", [:starter_pack], "a starter pack"),
         :ok <- some_change(changes, "name, description or feeds"),
         :ok <- text_argument(changes[:name], "name", :pack_name),
         :ok <- text_argument(changes[:description], "description", :description),
         :ok <- pack_feeds(changes[:feeds]) do
      list_write(effects, :update_starter_pack, fn _backend, session ->
        with {:ok, uri} <-
               own_record(
                 session,
                 parts,
                 "uri",
                 "update_starter_pack changes a starter pack this account made"
               ) do
          {:ok, {:update_starter_pack, uri, changes}}
        end
      end)
    end
  end

  @doc "Delete a starter pack of this account's, its list and the list's items."
  def delete_starter_pack(effects, uri) when is_binary(uri) do
    with {:ok, parts} <- record_argument(uri, "uri", [:starter_pack], "a starter pack") do
      list_write(effects, :delete_starter_pack, fn _backend, session ->
        with {:ok, uri} <-
               own_record(
                 session,
                 parts,
                 "uri",
                 "delete_starter_pack deletes a starter pack this account made"
               ) do
          {:ok, {:delete_starter_pack, uri}}
        end
      end)
    end
  end

  @doc """
  Ask to be left out of a starter pack's list, anyone's (`opted_out` true), or
  take that back (false). `list` is the pack's AT URI or its list's.
  """
  def set_list_opt_out(effects, list, opted_out) when is_binary(list) do
    with {:ok, _parts} <-
           record_argument(list, "list", [:list, :starter_pack], "a starter pack or its list"),
         :ok <-
           if(is_boolean(opted_out),
             do: :ok,
             else: invalid("opted_out", "must be true or false")
           ) do
      list_write(effects, :set_list_opt_out, fn backend, session ->
        with {:ok, list} <- did_uri(backend, session, list),
             do: {:ok, {:set_list_opt_out, list, opted_out}}
      end)
    end
  end

  # Every list and starter pack write. Its arguments were checked before this,
  # without a session. `request` then runs with one: a record in another
  # account's repository is refused and a handle is resolved, still before
  # anything is sent. The backend reads what the write keeps or removes and
  # builds every record, and one dispatch writes them.
  defp list_write(effects, verb, request) do
    take_and_write(
      effects,
      verb,
      fn backend, session ->
        with {:ok, request} <- request.(backend, session),
             do: backend.prepare_list_write(session, request)
      end,
      fn prepared -> fn backend, session -> backend.write_list(session, prepared) end end
    )
  end

  defp resolve_actors(backend, session, actors) do
    Enum.reduce_while(actors, {:ok, []}, fn actor, {:ok, dids} ->
      case backend.resolve_actor(session, actor) do
        {:ok, did} -> {:cont, {:ok, dids ++ [did]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  The most accounts `create_starter_pack` takes. A starter pack, its list and
  the list's items are made in one `applyWrites`, so this is that commit's
  writes less the two records that are not items.
  """
  def max_pack_actors, do: AtMcp.ATProto.max_writes() - 2

  defp list_purpose(purpose) do
    case Map.fetch(@list_purposes, purpose) do
      {:ok, token} -> {:ok, token}
      :error -> invalid("purpose", "must be curate or moderation")
    end
  end

  # `graph.getLists` takes the token's own name, which is the same on every
  # network.
  defp list_purpose_filter(nil), do: {:ok, []}

  defp list_purpose_filter(purpose) do
    with {:ok, token} <- list_purpose(purpose), do: {:ok, [Atom.to_string(token)]}
  end

  # What `graph.list` and `graph.starterpack` allow in their free text, as
  # `{fewest bytes, most bytes, most graphemes}`. The two networks' lexicons
  # declare the same numbers, so they are not read from vendored copies;
  # `test/at_mcp/lists_test.exs` checks them against the lexicon.
  @text_limits %{
    list_name: {1, 64, nil},
    pack_name: {1, 500, 50},
    description: {0, 3000, 300}
  }

  @doc false
  def text_limits, do: @text_limits

  defp text_argument(nil, _field, _kind), do: :ok

  defp text_argument(text, field, kind) when is_binary(text) do
    {min, bytes, graphemes} = Map.fetch!(@text_limits, kind)

    cond do
      not String.valid?(text) ->
        invalid(field, "must be valid UTF-8")

      byte_size(text) < min ->
        invalid(field, "must not be empty")

      byte_size(text) > bytes ->
        invalid(field, "may be at most #{bytes} bytes; this is #{byte_size(text)}")

      graphemes && String.length(text) > graphemes ->
        invalid(
          field,
          "may be at most #{graphemes} characters; this is #{String.length(text)}"
        )

      true ->
        :ok
    end
  end

  defp text_argument(_other, field, _kind), do: invalid(field, "must be a string")

  # `graph.list` takes a PNG or JPEG avatar of at most 1,000,000 bytes.
  @avatar_types ["image/png", "image/jpeg"]
  @avatar_bytes 1_000_000

  defp list_avatar(nil), do: :ok

  defp list_avatar(%{data: data, mime_type: type}) do
    cond do
      type not in @avatar_types ->
        invalid("avatar", "must be image/png or image/jpeg; this is #{type}")

      byte_size(data) > @avatar_bytes ->
        invalid(
          "avatar",
          "may be at most #{@avatar_bytes} bytes; this is #{byte_size(data)}"
        )

      true ->
        :ok
    end
  end

  # `graph.starterpack` recommends at most three feeds, each a feed generator.
  defp pack_feeds(nil), do: :ok

  defp pack_feeds(feeds) when is_list(feeds) do
    cond do
      length(feeds) > 3 ->
        invalid("feeds", "a starter pack recommends at most 3 feeds")

      true ->
        Enum.reduce_while(feeds, :ok, fn feed, :ok ->
          case record_argument(feed, "feeds", [:generator], "a feed generator") do
            {:ok, _} -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)
    end
  end

  defp some_change(changes, names) do
    if Enum.any?(changes, fn {_key, value} -> not is_nil(value) end),
      do: :ok,
      else: invalid("name", "give #{names} to change")
  end

  # A tool argument that names a record: an AT URI whose collection is one of
  # `kinds` on either network. Checked before a session is taken; what is wrong
  # is said about the argument by name, so a caller can fix the call.
  defp record_argument(uri, field, kinds, what) when is_binary(uri) do
    with {:ok, {_repo, collection, rkey} = parts} <- at_uri_argument(uri, field) do
      if Enum.any?(kinds, &AtMcp.Network.collection?(collection, &1)),
        do: with(:ok <- post_key(field, collection, rkey), do: {:ok, parts}),
        else:
          invalid(
            field,
            "must be the AT URI of #{what}; #{uri} is a #{collection} record"
          )
    end
  end

  defp record_argument(_uri, field, _kinds, what),
    do: invalid(field, "must be the AT URI of #{what}")

  # A post's record key is a TID, as the post lexicon declares. A URI whose key
  # is not one was most likely copied wrong, and a read of it comes back as the
  # service's RecordNotFound, which reads as a deleted post. So it is refused
  # here, before anything is read, naming the key. Any other collection's key is
  # left to the service. A service that skips lexicon checks can hold a post
  # under some other key; AtMcp refuses to name that record as a post.
  defp post_key(field, collection, rkey) do
    cond do
      AtMcp.Network.post_key(collection) != "tid" or AtMcp.ATProto.tid?(rkey) ->
        :ok

      String.length(rkey) != 13 ->
        invalid(
          field,
          "must be the AT URI of a post; its record key #{rkey} is #{String.length(rkey)} characters, and a post's record key is a TID of 13 characters"
        )

      true ->
        invalid(
          field,
          "must be the AT URI of a post; its record key #{rkey} is not a TID, and a post's record key is a TID: 13 characters of 2-7 and a-z, the first one 2-7 or a-j"
        )
    end
  end

  # A URI that names one record, checked before anything is sent or counted.
  defp at_uri_argument(uri, field) do
    case AtMcp.ATProto.parse_uri(uri) do
      {:ok, parts} ->
        {:ok, parts}

      {:error, _} ->
        invalid(
          field,
          "must be an AT URI of the form at://<handle or DID>/<collection>/<rkey>"
        )
    end
  end

  # A record this account edits: in its own repository, named by its DID or the
  # handle the session holds. Answered as the URI in DID form, which is how
  # other records name it. Checked with the session, before anything is sent.
  defp own_record(session, {repo, collection, rkey}, field, what) do
    if own_actor?(session, repo),
      do: {:ok, "at://#{did_of(session)}/#{collection}/#{rkey}"},
      else: invalid(field, "#{what}; #{repo} is another account")
  end

  defp own_actor?(session, actor) do
    handle = Map.get(session, :handle) || Map.get(session, "handle")
    actor == did_of(session) or (is_binary(handle) and actor == handle)
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      _ -> value
    end
  end

  defp present(_value), do: nil

  # --- pins, thread mutes and bookmarks ---

  @doc """
  Pin one of this account's posts to its profile, replacing any pin it had.
  The post is read for its CID and the profile for the fields the pin keeps,
  before anything is sent; a post in another account's repository is refused
  then too.
  """
  def pin_post(effects, uri) when is_binary(uri) do
    with {:ok, {repo, _rkey}} <- post_uri(uri, "uri") do
      take_and_write(
        effects,
        :pin_post,
        fn backend, session ->
          with :ok <- own_repo(session, repo, "uri", "pin_post pins a post this account wrote") do
            backend.prepare_pin(session, uri)
          end
        end,
        fn prepared -> fn backend, session -> backend.pin(session, prepared) end end
      )
    end
  end

  @doc "Remove the pin from this account's profile. A profile with no pin is left unwritten."
  def unpin_post(effects) do
    take_and_write(
      effects,
      :unpin_post,
      fn backend, session -> backend.prepare_pin(session, nil) end,
      fn prepared -> fn backend, session -> backend.pin(session, prepared) end end
    )
  end

  @doc """
  Mute the thread a post is in. Any post of the thread names it: the post is
  read for its thread's root before anything is sent, because the service
  mutes threads by their root.
  """
  def mute_thread(effects, uri) when is_binary(uri), do: thread_mute(effects, :mute_thread, uri)

  def unmute_thread(effects, uri) when is_binary(uri),
    do: thread_mute(effects, :unmute_thread, uri)

  defp thread_mute(effects, verb, uri) do
    with {:ok, _} <- post_uri(uri, "uri") do
      take_and_write(
        effects,
        verb,
        fn backend, session -> thread_root(backend, session, uri) end,
        fn %{root: root} -> fn backend, session -> apply(backend, verb, [session, root]) end end
      )
    end
  end

  # The root a thread is muted by, in the DID form the service files threads
  # under. The post names its root as its writer spelled it, and a client may
  # have spelled it with a handle; muting that string mutes nothing.
  defp thread_root(backend, session, uri) do
    with {:ok, %{root: root} = post} <- backend.resolve_post(session, uri),
         {:ok, root} <- did_uri(backend, session, root),
         do: {:ok, %{post | root: root}}
  end

  @doc "Bookmark a post, privately. The post is read for its CID first."
  def bookmark(effects, uri) when is_binary(uri) do
    with {:ok, _} <- post_uri(uri, "uri") do
      take_and_write(
        effects,
        :bookmark,
        fn backend, session -> backend.resolve_post(session, uri) end,
        fn ref -> fn backend, session -> backend.bookmark(session, ref) end end
      )
    end
  end

  @doc """
  Remove a bookmark. The service keeps a bookmark under the DID-form address
  of its post and deletes nothing for any other string, while answering as if
  it had, so a handle-form address is resolved to its DID first. The post
  itself is not read: a bookmark of a deleted post must still be removable.
  """
  def unbookmark(effects, uri) when is_binary(uri) do
    with {:ok, {repo, rkey}} <- post_uri(uri, "uri") do
      {:ok, {_, collection, _}} = AtMcp.ATProto.parse_uri(uri)

      take_and_write(
        effects,
        :unbookmark,
        fn backend, session ->
          with {:ok, did} <- backend.resolve_actor(session, repo),
               do: {:ok, "at://#{did}/#{collection}/#{rkey}"}
        end,
        fn uri -> fn backend, session -> backend.unbookmark(session, uri) end end
      )
    end
  end

  def get_bookmarks(effects, opts \\ []) do
    paged(effects, opts, fn backend, session, opts ->
      session |> backend.get_bookmarks(opts) |> moderated(backend, session, :posts)
    end)
  end

  # --- a post's gates ---

  @doc """
  Set who may reply to one of this account's posts and whether it may be
  quoted. The app's dialog starts from the post's current settings, so a rule
  not given (nil) is kept as it is. `reply_rule` `["everyone"]` is everyone,
  `[]` nobody, or a list of rules (`AtMcp.Interactions.reply_rule/1`);
  `quotes` `"allowed"` lets anyone quote it, `"disabled"` nobody. Replies
  hidden and quotes detached stay as they are.
  """
  def set_post_interactions(effects, uri, reply_rule, quotes) when is_binary(uri) do
    with {:ok, {repo, _rkey}} <- post_uri(uri, "uri"),
         {:ok, allow} <- keep_or(reply_rule, &AtMcp.Interactions.reply_rule/1),
         {:ok, quotes} <- keep_or(quotes, &AtMcp.Interactions.quotes/1) do
      edit_gates(effects, :set_post_interactions, {:interactions, uri, allow, quotes},
        own: {repo, "set_post_interactions sets the rules of a post this account wrote"}
      )
    end
  end

  @doc """
  Hide (`hide? = true`) or unhide a reply in a thread this account started.
  The reply is read for its thread's root, which must be this account's post.
  """
  def hide_reply(effects, uri, hide?) when is_binary(uri) and is_boolean(hide?) do
    with {:ok, _} <- post_uri(uri, "uri") do
      edit_gates(
        effects,
        if(hide?, do: :hide_reply, else: :unhide_reply),
        {:hide_reply, uri, hide?}
      )
    end
  end

  @doc """
  Detach (`detach? = true`) or reattach a post that quotes one of this
  account's posts. The quoting post is read for what it quotes.
  """
  def detach_quote(effects, uri, detach?) when is_binary(uri) and is_boolean(detach?) do
    with {:ok, _} <- post_uri(uri, "uri") do
      edit_gates(
        effects,
        if(detach?, do: :detach_quote, else: :reattach_quote),
        {:detach_quote, uri, detach?}
      )
    end
  end

  defp edit_gates(effects, verb, edit, opts \\ []) do
    take_and_write(
      effects,
      verb,
      fn backend, session ->
        with :ok <- own_post(session, Keyword.get(opts, :own)),
             do: backend.prepare_gates(session, edit)
      end,
      fn prepared -> fn backend, session -> backend.write_gates(session, prepared) end end
    )
  end

  defp keep_or(nil, _read), do: {:ok, :keep}
  defp keep_or(given, read), do: read.(given)

  defp own_post(_session, nil), do: :ok
  defp own_post(session, {repo, what}), do: own_repo(session, repo, "uri", what)

  # --- drafts ---

  # `app.bsky.draft.defs#draftPost` allows a draft's text more room than a
  # post's, so a long text can be drafted and later split into posts.
  @draft_text %{graphemes: 1_000, bytes: 10_000}

  @doc "What a draft's text may be: `app.bsky.draft.defs#draftPost`."
  def draft_text_limits, do: @draft_text

  def get_drafts(effects, opts \\ []) do
    paged(effects, opts, fn backend, session, opts -> backend.get_drafts(session, opts) end)
  end

  @doc """
  Save `text` as a new draft, or, given the id of one this account has, as the
  text of its first post, keeping the rest of it. The draft is read first, so
  an id the account does not have is refused rather than silently ignored.
  """
  def save_draft(effects, text, id \\ nil) when is_binary(text) do
    with :ok <- validate_draft_text(text) do
      case id do
        nil ->
          take_and_write(effects, :save_draft, fn backend, session ->
            backend.save_draft(session, nil, AtMcp.ATProto.draft(text))
          end)

        id ->
          take_and_write(
            effects,
            :save_draft,
            fn backend, session -> backend.find_draft(session, id) end,
            fn current ->
              fn backend, session ->
                backend.save_draft(session, id, AtMcp.ATProto.draft(text, current))
              end
            end
          )
      end
    end
  end

  @doc "Delete a draft. It is read first, so the result carries what was deleted."
  def delete_draft(effects, id) when is_binary(id) do
    take_and_write(
      effects,
      :delete_draft,
      fn backend, session -> backend.find_draft(session, id) end,
      fn current -> fn backend, session -> backend.delete_draft(session, id, current) end end
    )
  end

  defp validate_draft_text(text) do
    %{graphemes: graphemes, bytes: bytes} = @draft_text

    cond do
      not String.valid?(text) ->
        invalid("text", "must be valid UTF-8")

      byte_size(text) > bytes or String.length(text) > graphemes ->
        invalid("text", "a draft holds at most #{graphemes} graphemes and #{bytes} UTF-8 bytes")

      true ->
        :ok
    end
  end

  # A URI argument a read or a repost may take for more than a post (or in a
  # form `post_uri/2` refuses, which the tool leaves to the service). Where it
  # names a post, its key must be one a post can have (`post_key/3`), so a URI
  # copied wrong is refused as such, not read back as a deleted post.
  defp post_key_of(uri, field) do
    case AtMcp.ATProto.parse_uri(uri) do
      {:ok, {_repo, collection, rkey}} ->
        if AtMcp.Network.collection?(collection, :post),
          do: post_key(field, collection, rkey),
          else: :ok

      {:error, _} ->
        :ok
    end
  end

  # A post in a group's space (`at:space/`) is read from the space itself,
  # with its members' access: the public AppView can't read it, and would
  # only answer 400. Refused here, before anything is sent, naming the tool
  # that reads it.
  defp not_in_space("at:space/" <> _ = uri, field, tool) do
    how =
      case tool do
        :get_posts -> "read it with get_thread, or its group's feed with get_space_feed"
        :get_thread_chain -> "read its thread with get_thread"
        :get_quotes -> "a post in a space can't be quoted, so it has no quotes"
        _ -> "get_thread and get_space_feed show its likes, reposts and replies"
      end

    invalid(
      field,
      "#{uri} is a post in a group's space, which the public AppView can't read: #{how}"
    )
  end

  defp not_in_space(_uri, _field, _tool), do: :ok

  # A hidden group post's reference (`hidden:…`, as a removed, collapsed or
  # withheld post is shown) names no post that can be read or acted on.
  defp hidden_ref(field),
    do:
      invalid(
        field,
        "is a hidden group post's reference: the post was removed, collapsed or withheld, so it can't be read or acted on"
      )

  defp space_free("hidden:" <> _, :ok, field), do: {:halt, hidden_ref(field)}

  defp space_free(uri, :ok, field) when is_binary(uri) do
    case not_in_space(uri, field, :get_posts) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp space_free(_uri, :ok, _field), do: {:cont, :ok}

  defp post_keys_of(uri, :ok, field) when is_binary(uri) do
    case post_key_of(uri, field) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp post_keys_of(_uri, :ok, _field), do: {:cont, :ok}

  # A tool argument that names a post, checked before a session is taken: an
  # AT URI whose collection is a post on either network. What is wrong is said
  # about the argument by name, so a caller can fix the call.
  defp post_uri(uri, field) do
    case AtMcp.ATProto.parse_uri(uri) do
      {:ok, {repo, collection, rkey}} ->
        if AtMcp.Network.collection?(collection, :post),
          do: with(:ok <- post_key(field, collection, rkey), do: {:ok, {repo, rkey}}),
          else: invalid(field, "must be the AT URI of a post; #{uri} is a #{collection} record")

      {:error, _} ->
        invalid(field, "must be an AT URI of the form at://<handle or DID>/<collection>/<rkey>")
    end
  end

  # Whether a record's repository is this account's, by DID or by the handle
  # the session holds. Checked with the session, before anything is sent.
  defp own_repo(session, repo, field, what) do
    if AtMcp.Interactions.own_repo?(session, repo),
      do: :ok,
      else: invalid(field, "#{what}; #{repo} is another account")
  end

  defp invalid(field, message), do: {:error, {:invalid_argument, field, message}}

  @doc """
  How long one account call may take, in milliseconds, from the moment it asks
  for the account until it answers. `:call_deadline_ms` in the `:at_mcp`
  application environment; 20 seconds by default, which is longer than one
  slow request and shorter than the MCP endpoint's own limit
  (`AtMcp.MCP.HTTP.handler_call_timeout/0`).
  """
  def call_deadline, do: Application.get_env(:at_mcp, :call_deadline_ms, 20_000)

  @doc """
  How long a sign-in or refresh may run, in milliseconds: as long as the
  Spaces helper may take to answer one (its call timeout, and the grace
  around it), never less than a call's deadline. Each call waiting on it
  still gives up at its own deadline; the work goes on, so a refresh the
  helper finishes late is the account's session, not one its server
  took while at_mcp had stopped waiting (production write journey,
  2026-12-06 and 2026-12-07).
  """
  def session_deadline,
    do:
      Application.get_env(
        :at_mcp,
        :session_deadline_ms,
        max(call_deadline(), AtMcp.Spaces.Helper.call_timeout() + 5_000)
      )

  @doc """
  The longest a caller waits for an account call's answer, in milliseconds:
  the deadline, then the owner's grace for its answer, then, if the owner
  stopped, the same grace for the call's task to be seen to stop. Anything that
  waits on an account call waits longer than this, or it gives up before AtMcp
  has said what happened.
  """
  def answered_within, do: call_deadline() + 2 * @answer_grace_ms

  # --- the work, run in the owner's tasks ---

  defp take_and_write(effects, verb, fun),
    do: take_and_write(effects, verb, nil, fn nil -> fun end)

  # `prepare` runs on the session before any slot is reserved, and what it
  # returns builds the write. A write with nothing to read first passes no
  # prepare. Only a publishing verb reserves a slot. With `prepare_again?`,
  # a write refused for its sign-in is prepared anew before it is repeated.
  defp take_and_write(effects, verb, prepare, build, prepare_again? \\ false) do
    counted = if counts_against_quota?(verb), do: :counted, else: :uncounted

    run(effects, :write, fn ->
      with {:ok, backend, session} <- ready_session(),
           :ok <- may_act(backend, session, verb),
           {:ok, prepared} <- prepare(prepare, backend, session) do
        case prepared do
          # Already as asked: nothing is sent and no slot is taken.
          {:unchanged, summary} ->
            {:ok, summary}

          prepared ->
            # A failed/ambiguous write still consumes its slot. Retrying unknown
            # remote outcomes must not bypass the write quota.
            write = build.(prepared)
            again = if prepare_again?, do: prepared_again(prepare, build), else: write

            with {:ok, backend, session} <- reserve(counted, backend, session),
                 do: invoke_write(backend, session, write, again, counted)
        end
      end
    end)
  end

  # The repeat of a write whose first try was refused: whatever fails before
  # it is sent has written nothing.
  defp prepared_again(prepare, build) do
    fn backend, session ->
      with {:ok, prepared} <- prepare_unsent(prepare, backend, session) do
        case prepared do
          {:unchanged, summary} -> {:ok, summary}
          prepared -> build.(prepared).(backend, session)
        end
      end
    end
  end

  defp prepare_unsent(prepare, backend, session) do
    with {:ok, prepared} <- prepare.(backend, session),
         :ok <- before_deadline() do
      {:ok, prepared}
    else
      {:error, reason} -> {:error, not_written(reason)}
    end
  rescue
    error -> {:error, not_written(error)}
  catch
    kind, reason -> {:error, not_written({kind, reason})}
  end

  # Still what the service said, and marked as nothing written
  # (`Failure.unsent?/1`): the answer then says that trying again is safe.
  defp not_written(reason) do
    cond do
      write_refused?(reason) ->
        reason

      is_struct(reason, AtMcp.Effects.Failure) ->
        %{reason | kind: :indeterminate, detail: :check_failed_unwritten}

      true ->
        AtMcp.Effects.Failure.new(:indeterminate,
          detail: :check_failed_unwritten,
          message:
            if(reason == :call_deadline_exceeded,
              do: "time ran out before the change was sent",
              else: "what the change depends on couldn't be read again"
            )
        )
    end
  end

  defp reserve(:counted, _backend, _session), do: reserve_write()
  defp reserve(:uncounted, backend, session), do: {:ok, backend, session}

  # An agent writes only when its PDS says now that it may act
  # (`AtMcp.AgentState`): the answer held in memory if it is fresh, else a
  # new one. With `ok` false, or no answer, nothing is sent.
  # Naming a principal, and taking the name back, are how an agent comes to
  # be let act: they aren't held back by the answer they change.
  defp may_act(_backend, _session, verb) when verb in [:name_principal, :withdraw_principal_name],
    do: :ok

  defp may_act(backend, session, _verb) do
    case agent_state_now(backend, session, false) do
      :skip -> :ok
      {:ok, answer} -> AtMcp.AgentState.may_write(answer)
      {:error, _} = error -> error
    end
  end

  # `:skip` for an account that isn't asked about; `{:ok, answer}` or the
  # failure otherwise. `fresh?` asks even when an answer is held.
  defp agent_state_now(backend, session, fresh?) do
    case GenServer.call(owner(), {:agent_state_due, fresh?}, :infinity) do
      :skip ->
        :skip

      {:held, answer} ->
        {:ok, answer}

      {:ask, key_file, gen} ->
        result =
          if function_exported?(backend, :agent_state, 2),
            do: backend.agent_state(session, key_file),
            else: {:error, AtMcp.AgentState.not_asked()}

        case result do
          {:ok, answer} -> GenServer.cast(owner(), {:agent_state, answer, gen})
          _ -> GenServer.cast(owner(), :forget_agent_state)
        end

        result
    end
  end

  defp prepare(nil, _backend, _session), do: {:ok, nil}
  # Preparation may use authenticated reads or upload image blobs. An explicit
  # credential refusal is safe to recover before any post is submitted, and
  # neither the preparation nor its retry reserves publishing quota.
  defp prepare(prepare, backend, session),
    do: invoke_with_recovery(backend, session, prepare)

  defp with_session(effects, fun) do
    run(effects, :read, fn ->
      with {:ok, backend, session} <- ready_session() do
        mark_sent()
        invoke_with_recovery(backend, session, fun)
      end
    end)
  end

  # Just before a read goes to the service, it sends the owner
  # `{@call, :sent, id}`. If the deadline then stops the read, the owner
  # answers `{:call_deadline_exceeded, :sent}`. Without the mark, it answers
  # `:call_deadline_exceeded`, which means the read was still waiting for the
  # account's session or for an earlier write.
  defp mark_sent do
    case Process.get(@call) do
      %{owner: owner, id: id} -> send(owner, {@call, :sent, id})
      _ -> :ok
    end
  end

  # Every dispatch that reaches a backend takes its own slot, including the one
  # after session recovery: two dispatches are two attempted writes, and an
  # quota counting them as one lets a recovering account exceed it.
  defp reserve_retry(:counted), do: reserve_write()
  defp reserve_retry(:uncounted), do: {:ok, :uncounted, :uncounted}

  defp reserve_write do
    state = GenServer.call(owner(), :state, :infinity)

    with :ok <-
           AtMcp.WriteQuota.reserve(
             state.write_quota,
             did_of(state.backend_state),
             state.write_limits
           ) do
      {:ok, state.backend, state.backend_state}
    end
  end

  # The session, and the account's own permission to use it.
  defp ready_session do
    with {:ok, backend, session} <- GenServer.call(owner(), :session, :infinity),
         :ok <- authorize_session(session) do
      {:ok, backend, session}
    end
  end

  defp authorize_session(session) do
    case GenServer.call(owner(), :state, :infinity).identity_id do
      nil ->
        :ok

      id ->
        with :ok <- AtMcp.Inbound.Store.account({:bind, id, did_of(session)}),
             do: AtMcp.Inbound.Store.ready(id)
    end
  end

  # Once a write reaches a backend, a missing result is not evidence of refusal.
  # No uncertain write retries.
  # `again` is what is run, on the new session, if the first try is refused
  # for its sign-in: the same write, or one prepared anew.
  defp invoke_write(backend, session, fun, again, counted) do
    with :ok <- mark_dispatched() do
      attempt_write(backend, session, fun, again, counted)
    end
  end

  defp attempt_write(backend, session, fun, again, counted) do
    case write_once(backend, session, fun, again, counted) do
      {:error, reason} = error ->
        # Refused for one of the one check's reasons: the held answer may be
        # out of date, so the next write asks again.
        if AtMcp.AgentState.agent_refusal?(reason),
          do: GenServer.cast(owner(), :forget_agent_state)

        if write_refused?(reason), do: error, else: {:error, {:write_outcome_unknown, reason}}

      result ->
        result
    end
  rescue
    error -> {:error, {:write_outcome_unknown, error}}
  catch
    kind, reason -> {:error, {:write_outcome_unknown, {kind, reason}}}
  end

  # A credential the service refused means the request was not applied, so one
  # retry after recovery is safe. A counted write reserves again for that second
  # dispatch; if the quota is exhausted it is reported as refused, which it is.
  defp write_once(backend, session, fun, again, counted) do
    case fun.(backend, session) do
      {:error, reason} = err ->
        if auth_refused?(reason) and not paused?(reason),
          do: retry_after_recovery(session, again, counted, err),
          else: err

      other ->
        other
    end
  end

  # A write that does not count against the write quota takes no slot on its
  # recovery retry either — otherwise a like would spend an account's writes
  # and be refused once they ran out.
  defp retry_after_recovery(stale, fun, counted, refused_first) do
    with {:ok, backend, session} <- recover_session(stale),
         {:ok, _backend, _session} <- reserve_retry(counted),
         :ok <- before_deadline() do
      fun.(backend, session)
    else
      {:error, :account_identity_changed} = mismatch ->
        mismatch

      {:error, {:write_quota_exhausted, _}} = exhausted ->
        exhausted

      # Recovery did not finish in time. The refused attempt changed nothing,
      # and nothing else was sent.
      {:error, :call_deadline_exceeded} = late ->
        late

      # The account's login key itself was refused (a principal revoked the
      # agent or replaced its key): say so.
      {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} = refused ->
        refused

      # Its principal's account is deactivated, so the PDS pauses it: nothing
      # was revoked, and it resumes when that account is reactivated.
      {:error, %AtMcp.Effects.Failure{detail: "AgentPaused"}} = paused ->
        paused

      # Recovery was refused, so the account is now logged out. Reporting
      # the service's original complaint would send an agent to edit its
      # request when the request was never the problem.
      {:error, reason} ->
        if session_refused?(reason),
          do: {:error, :account_authentication_failed},
          # Recovery couldn't be finished now (no answer, the helper not
          # ready): the account keeps its session, so it isn't said to be
          # logged out. The write was refused and nothing else was sent,
          # which the first refusal says.
          else: refused_first
    end
  end

  # Only a backend's own declaration that the action did not happen, or AtMcp's
  # own refusal of an account that is not ready, makes a write safe to report as refused. Everything
  # else stays uncertain.
  defp write_refused?(:account_identity_changed), do: true
  defp write_refused?(:account_authentication_failed), do: true

  # AtMcp declined to dispatch, so nothing was attempted at the service.
  defp write_refused?({:write_quota_exhausted, _}), do: true

  # It failed before the request was sent (a sign-in or service token that
  # didn't complete): nothing was written, though trying again may work.
  defp write_refused?(%AtMcp.Effects.Failure{} = f) when f.kind == :indeterminate,
    do: AtMcp.Effects.Failure.unsent?(f)

  defp write_refused?(reason),
    do: AtMcp.Effects.Failure.kind(reason) in [:refused, :auth_refused]

  defp invoke_with_recovery(backend, session, fun) do
    case fun.(backend, session) do
      {:error, reason} = err ->
        if auth_refused?(reason) and not paused?(reason) do
          case recover_session(session) do
            {:ok, backend, session} -> fun.(backend, session)
            {:error, :account_identity_changed} = mismatch -> mismatch
            # The account's login key itself was refused: that, not the
            # request's complaint, is what the agent needs to know.
            {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} = refused -> refused
            {:error, %AtMcp.Effects.Failure{detail: "AgentPaused"}} = paused -> paused
            {:error, _} -> err
          end
        else
          err
        end

      other ->
        other
    end
  end

  # The backend says whether its service refused the credential; a reason it did
  # not classify is not one to guess about from a status code or error text.
  defp auth_refused?(reason), do: AtMcp.Effects.Failure.kind(reason) == :auth_refused

  # A paused agent (its principal's account deactivated) keeps its session:
  # the PDS revoked nothing, so signing in again can't help, and the same
  # session works once that account is reactivated.
  defp paused?(%AtMcp.Effects.Failure{detail: "AgentPaused"}), do: true

  defp paused?(%AtMcp.Effects.Failure{message: message}) when is_binary(message),
    do: String.contains?(message, "This agent is paused")

  defp paused?(_reason), do: false

  defp recover_session(stale), do: GenServer.call(owner(), {:recover, stale}, :infinity)

  # --- calls: the caller's side ---

  # Run `fun` as a call on the account. It runs in a task the owner starts and
  # owns, under the caller's deadline. A call made from inside such a task on
  # the same account runs inline: it is already under the outer call's
  # deadline, and a second call would queue behind the one making it.
  defp run(effects, lane, fun, opts \\ []) do
    ready_check? = Keyword.get(opts, :ready_check, true)
    fun = if ready_check?, do: fn -> with :ok <- account_ready(), do: fun.() end, else: fun

    # The server notices this call's requests get go to the processes that
    # asked for it (AtMcp.ServerNotices).
    listeners = [self() | Process.get(:"$callers", [])]
    noticed = fn -> AtMcp.ServerNotices.in_call(owner(), listeners, fun) end

    case Process.get(@call) do
      %{owner: owner} when is_pid(owner) ->
        if GenServer.whereis(effects) == owner, do: fun.(), else: call(effects, lane, noticed)

      _ ->
        call(effects, lane, noticed)
    end
  end

  defp call(effects, lane, fun) do
    id = make_ref()
    deadline = call_deadline()
    deadline_at = System.monotonic_time(:millisecond) + deadline
    wait = deadline + @answer_grace_ms
    # The tool call this is part of goes with it to the task that runs it
    # (`AtMcp.ToolHeader`).
    fun = AtMcp.ToolHeader.carry(fun)

    try do
      GenServer.call(effects, {:run, lane, fun, id, deadline_at}, wait)
    catch
      :exit, {:timeout, _} -> unanswered(id, :call_deadline_exceeded)
      :exit, _ -> owner_lost(id, lane)
    else
      {@call, :exit, reason} ->
        forget(id)
        exit(reason)

      result ->
        forget(id)
        result
    end
  end

  # The owner is alive but did not answer in time. A task never dispatches after
  # the deadline, so without a dispatch mark nothing was sent and nothing will be.
  defp unanswered(id, reason) do
    dispatched? = dispatched?(id)
    forget(id)
    if dispatched?, do: {:error, {:write_outcome_unknown, reason}}, else: {:error, reason}
  end

  # The owner stopped. The owner said which task runs the call before it could
  # stop, so that message is here ahead of the owner's DOWN; without it no task
  # ran. The task stops with the owner, and once its DOWN is here its dispatch
  # mark, if it sent one, is too. A write whose task is not seen to stop within
  # the grace may still be sent, so its outcome is unknown.
  defp owner_lost(id, lane) do
    receive do
      {@call, :started, ^id, task} ->
        ref = Process.monitor(task)

        stopped? =
          receive do
            {:DOWN, ^ref, :process, _, _} -> true
          after
            @answer_grace_ms ->
              Process.demonitor(ref, [:flush])
              false
          end

        cond do
          dispatched?(id) or (lane == :write and not stopped?) ->
            forget(id)
            {:error, {:write_outcome_unknown, :account_runtime_stopped}}

          true ->
            {:error, :account_runtime_unavailable}
        end
    after
      0 -> {:error, :account_runtime_unavailable}
    end
  end

  defp dispatched?(id) do
    receive do
      {@call, :dispatched, ^id} -> true
    after
      0 -> false
    end
  end

  defp forget(id) do
    receive do
      {@call, :started, ^id, _} -> :ok
    after
      0 -> :ok
    end

    _ = dispatched?(id)
    :ok
  end

  # --- calls: the task's side ---

  defp owner, do: Process.get(@call).owner

  defp account_ready do
    case GenServer.call(owner(), :state, :infinity).identity_id do
      nil -> :ok
      id -> AtMcp.Inbound.Store.ready(id)
    end
  end

  # The task says so before a write reaches the backend, to the owner and to the
  # caller, so either can tell a write that may have happened from one that did
  # not. The mark goes first and the deadline check after it: whatever happens
  # between the check and the send, a caller that has given up has already been
  # told a write may be on its way. Past the deadline it does not dispatch, so a
  # write refused right at the deadline reads as unknown, which is the safe
  # side.
  defp mark_dispatched do
    case Process.get(@call) do
      %{owner: owner, id: id, caller: caller} ->
        send(owner, {@call, :dispatched, id})
        send(caller, {@call, :dispatched, id})

      _ ->
        :ok
    end

    case before_deadline() do
      :ok -> paused_before_dispatch()
      {:error, reason} -> {:error, {:write_outcome_unknown, reason}}
    end
  end

  # Every dispatch checks the deadline itself, the retry after session recovery
  # included: the owner stops the task at the deadline only when it is on time,
  # and a write sent after the caller was answered could duplicate one the
  # agent sends again after inspecting the account.
  defp before_deadline do
    case Process.get(@call) do
      %{deadline_at: deadline_at} ->
        if System.monotonic_time(:millisecond) < deadline_at,
          do: :ok,
          else: {:error, :call_deadline_exceeded}

      _ ->
        :ok
    end
  end

  # A test holds a task here, between its last deadline check and the write,
  # to stand for the scheduler descheduling it there. Unset, it does nothing.
  defp paused_before_dispatch do
    case Application.get_env(:at_mcp, :effects_pause_before_dispatch) do
      pause when is_function(pause, 0) -> pause.()
      _ -> :ok
    end
  end

  # --- the owner ---

  # The owner does not trap exits. Its tasks are linked to it, so any exit of
  # the owner — killed, shut down by its supervisor, crashed — stops them, and
  # the owner itself goes as soon as the signal arrives: its name is free for
  # the replacement its supervisor starts. A task never exits abnormally on its
  # own (`guarded/1`), and the owner unlinks a task before stopping it.
  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_cast({:upgrade_notice, notice}, state) do
    if notice && not AtMcp.ServerNotices.known?(state.server_notices, notice),
      do:
        Logger.info(
          "#{AtMcp.UpgradeNotice.log_line(notice)} (account #{did_of(state.backend_state)})"
        )

    {:noreply,
     %{state | server_notices: AtMcp.ServerNotices.said(state.server_notices, :upgrade, notice)}}
  end

  def handle_cast({:key_enrolled, did}, state) do
    bound = state.expected_did || did_of(state.backend_state)

    if bound == did and not is_nil(state.key_refused),
      do:
        {:noreply,
         %{
           state
           | key_refused: nil,
             stopped: if(state.stopped == "key_refused", do: nil, else: state.stopped)
         }},
      else: {:noreply, state}
  end

  def handle_cast({:started, did, how}, state) do
    bound = state.expected_did || did_of(state.backend_state)
    # A start makes a held answer that said it was stopped out of date.
    state = if bound == did, do: forget_agent_state(state), else: state
    key_refused = if how == :start, do: nil, else: state.key_refused
    ended = if how == :start, do: ["key_refused", "AgentStopped"], else: ["AgentStopped"]

    # Only a stop's hold: a start doesn't bring a refused app password back.
    # Ended, not forgotten: its length stays, so a sign-in refused again
    # soon after still doubles it (a listing that disagrees with the
    # sign-in can't keep it at 30 s).
    now = System.monotonic_time(:millisecond)

    sign_in_hold =
      case state.sign_in_hold do
        {failure, _, hold} = held ->
          if AtMcp.StopSaid.stopped?(failure), do: {failure, now - hold, hold}, else: held

        nil ->
          nil
      end

    if bound == did and
         not (key_refused == state.key_refused and sign_in_hold == state.sign_in_hold and
                state.stopped not in ended),
       do:
         {:noreply,
          %{
            state
            | key_refused: key_refused,
              sign_in_hold: sign_in_hold,
              stopped: if(state.stopped in ended, do: nil, else: state.stopped),
              stopped_failure: if(state.stopped in ended, do: nil, else: state.stopped_failure)
          }},
       else: {:noreply, state}
  end

  # Held only when it lets writes through (`ok`, or not an agent), and only
  # when nothing dropped the held
  # answer since this ask began (`agent_state_gen`): an `ok` that was on its
  # way when a write was refused for an agent reason doesn't open writes
  # again. A refusal is never held: the next write asks again.
  def handle_cast({:agent_state, answer, gen}, state) do
    if gen == state.agent_state_gen and AtMcp.AgentState.lets_write?(answer),
      do: {:noreply, %{state | agent_state: {answer, System.monotonic_time(:millisecond)}}},
      else: {:noreply, state}
  end

  def handle_cast(:forget_agent_state, state), do: {:noreply, forget_agent_state(state)}

  @impl true
  def handle_call({:agent_state_due, fresh?}, _from, state) do
    now = System.monotonic_time(:millisecond)

    reply =
      cond do
        not AtMcp.AgentState.checked?(state.credentials) ->
          :skip

        not fresh? and held_fresh?(state.agent_state, now) ->
          {:held, elem(state.agent_state, 0)}

        true ->
          {:ask, state.credentials.key_file, state.agent_state_gen}
      end

    {:reply, reply, state}
  end

  def handle_call(:state, _from, state),
    do:
      {:reply, Map.put(public_state(state), :signing_in?, not is_nil(state.session_task)), state}

  def handle_call(:sign_in_held, _from, state) do
    now = System.monotonic_time(:millisecond)
    credentials = state.credentials || %{}

    # Every hold must end before a call signs in (`holding/1`).
    left =
      for {_, at, hold} <- [state.key_refused, state.sign_in_hold],
          now - at < hold,
          do: at + hold - now

    held =
      if left != [],
        do: %{
          seconds: ceil(Enum.max(left) / 1000),
          password_only:
            is_binary(Map.get(credentials, :password)) and
              not is_binary(Map.get(credentials, :key_file))
        }

    {:reply, held, state}
  end

  def handle_call({:server_notice, listeners, notice}, _from, state) do
    if AtMcp.ServerNotices.own_server?(notice, state.backend_state),
      do:
        {:reply, :ok,
         %{
           state
           | server_notices: AtMcp.ServerNotices.note(state.server_notices, listeners, notice)
         }},
      else: {:reply, :ok, state}
  end

  def handle_call({:take_server_notices, pid}, _from, state) do
    {sentences, notices} = AtMcp.ServerNotices.show(state.server_notices, pid)
    {:reply, sentences, %{state | server_notices: notices}}
  end

  def handle_call({:drop_server_notices, pid}, _from, state),
    do:
      {:reply, :ok,
       %{state | server_notices: AtMcp.ServerNotices.forget(state.server_notices, pid)}}

  def handle_call(:server_notices, _from, state),
    do: {:reply, AtMcp.ServerNotices.in_force(state.server_notices), state}

  def handle_call({:run, lane, fun, id, deadline_at}, {caller, _} = from, state) do
    timer = Process.send_after(self(), {@call, :deadline, id}, deadline_at, abs: true)
    watch = Process.monitor(caller)

    call = %{
      from: from,
      caller: caller,
      watch: watch,
      lane: lane,
      fun: fun,
      deadline_at: deadline_at,
      timer: timer,
      task: nil,
      dispatched: false,
      sent: false
    }

    state = %{
      state
      | calls: Map.put(state.calls, id, call),
        callers: Map.put(state.callers, watch, id)
    }

    state =
      cond do
        lane == :read -> start_call(state, id)
        is_nil(state.write) -> start_call(%{state | write: id}, id)
        true -> %{state | writes: :queue.in(id, state.writes)}
      end

    {:noreply, state}
  end

  def handle_call(:session, from, state) do
    case state do
      %{identity_error: :account_identity_changed} ->
        {:reply, {:error, :account_identity_changed}, state}

      %{logged_in?: true, backend_state: session, backend: backend} when not is_nil(session) ->
        cond do
          not identity_matches?(state, session) ->
            {:reply, {:error, :account_identity_changed}, reject_identity(state)}

          # An OAuth access token is never used past the expiry the helper
          # gave it: the call waits for a fresh one.
          AtMcp.Spaces.Login.expiring?(session) ->
            {:noreply, session_work(state, {:recover, session}, {from, :session})}

          true ->
            {:reply, {:ok, backend, session}, state}
        end

      state ->
        if has_credentials?(state),
          do: {:noreply, session_work(state, {:login, []}, {from, :session})},
          else: {:reply, {:error, :not_connected}, state}
    end
  end

  def handle_call({:login, opts}, from, state) do
    cond do
      state.logged_in? and not is_nil(state.backend_state) ->
        if identity_matches?(state, state.backend_state),
          do:
            {:reply, {:ok, %{status: :already_connected, login_count: state.login_count}}, state},
          else: {:reply, {:error, :account_identity_changed}, reject_identity(state)}

      requires_credentials?(state.backend) and is_nil(state.credentials) and
          not (Keyword.has_key?(opts, :handle) and Keyword.has_key?(opts, :password)) ->
        {:reply, {:error, :not_connected}, state}

      true ->
        {:noreply, session_work(state, {:login, opts}, {from, :login})}
    end
  end

  # Another call may already have renewed the session this caller holds.
  # A session that was already given up is not refreshed again: the account
  # logs in anew.
  def handle_call({:recover, stale}, from, state) do
    cond do
      # Never one kept after a recovery that couldn't finish and now
      # expiring: that one is recovered too.
      state.logged_in? and not is_nil(state.backend_state) and state.backend_state != stale and
          not AtMcp.Spaces.Login.expiring?(state.backend_state) ->
        {:reply, {:ok, state.backend, state.backend_state}, state}

      is_nil(state.backend_state) ->
        {:noreply, session_work(state, {:recover, nil}, {from, :session})}

      true ->
        {:noreply, session_work(state, {:recover, stale}, {from, :session})}
    end
  end

  @impl true
  def handle_info({ref, result}, %{tasks: tasks} = state) when is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> note_stopped_by_call(result) |> finish_call(ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{tasks: tasks} = state)
      when is_map_key(tasks, ref) do
    {:noreply, finish_call(state, ref, {@call, :exit, reason})}
  end

  def handle_info({:DOWN, watch, :process, _pid, _reason}, %{callers: callers} = state)
      when is_map_key(callers, watch) do
    {:noreply, abandoned(state, Map.fetch!(callers, watch))}
  end

  def handle_info({@call, :dispatched, id}, %{calls: calls} = state) when is_map_key(calls, id),
    do: {:noreply, put_in(state.calls[id].dispatched, true)}

  def handle_info({@call, :sent, id}, %{calls: calls} = state) when is_map_key(calls, id),
    do: {:noreply, put_in(state.calls[id].sent, true)}

  def handle_info({@call, :deadline, id}, state) do
    {:noreply, deadline(state, id, Map.get(state.calls, id))}
  end

  def handle_info({ref, result}, %{session_task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_session(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{session_task: %{ref: ref}} = state) do
    {:noreply, finish_session(state, {:error, {:login_failed, {:exit, reason}}})}
  end

  def handle_info({@call, :session_deadline, ref}, %{session_task: %{ref: ref} = task} = state) do
    stop_task(task.pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end

    result =
      receive do
        {^ref, result} -> result
      after
        0 -> {:error, :call_deadline_exceeded}
      end

    {:noreply, finish_session(state, result)}
  end

  # Dispatch marks of finished calls, and timers that outlived their call.
  def handle_info(_message, state), do: {:noreply, state}

  # A task does not stop on a normal exit signal, so an owner that stops
  # normally stops its tasks here.
  @impl true
  def terminate(_reason, state) do
    for {_ref, id} <- state.tasks, do: Process.exit(state.calls[id].task, :kill)
    if state.session_task, do: Process.exit(state.session_task.pid, :kill)
    :ok
  end

  # A task's failure is its answer, not the owner's exit.
  defp guarded(fun) do
    fun.()
  catch
    :exit, reason ->
      {@call, :exit, reason}

    kind, reason ->
      {@call, :exit, {Exception.normalize(kind, reason, __STACKTRACE__), __STACKTRACE__}}
  end

  defp stop_task(pid) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
  end

  defp start_call(state, id) do
    owner = self()
    call = state.calls[id]

    %Task{pid: pid, ref: ref} =
      Task.async(fn ->
        Process.put(@call, %{
          owner: owner,
          id: id,
          caller: call.caller,
          deadline_at: call.deadline_at
        })

        guarded(call.fun)
      end)

    # Sent by the owner, so a caller that sees the owner's DOWN has seen this first.
    send(call.caller, {@call, :started, id, pid})

    %{
      state
      | calls: Map.put(state.calls, id, %{call | task: pid}),
        tasks: Map.put(state.tasks, ref, id)
    }
  end

  defp finish_call(state, ref, result) do
    id = Map.fetch!(state.tasks, ref)
    call = state.calls[id]
    GenServer.reply(call.from, answer(result, call.dispatched or dispatched?(id)))
    forget_call(state, id)
  end

  defp deadline(state, _id, nil), do: state

  # Still waiting for the account: nothing was attempted.
  defp deadline(state, id, %{task: nil} = call) do
    GenServer.reply(call.from, {:error, :call_deadline_exceeded})
    forget_call(state, id)
  end

  # Running: stop the task, then answer with what it did.
  defp deadline(state, id, call) do
    {result, dispatched?} = stop_call(state, id)

    result =
      cond do
        result -> answer(result, dispatched?)
        dispatched? -> {:error, {:write_outcome_unknown, :call_deadline_exceeded}}
        call.sent -> {:error, {:call_deadline_exceeded, :sent}}
        true -> {:error, :call_deadline_exceeded}
      end

    GenServer.reply(call.from, result)
    forget_call(state, id)
  end

  # The caller is gone, so nobody reads the answer. A call still waiting for
  # the account is dropped, and a running call that has sent nothing is
  # stopped. A write already sent runs to its end, because stopping it would not
  # unsend it; its answer goes nowhere.
  defp abandoned(state, id) do
    call = Map.fetch!(state.calls, id)

    cond do
      is_nil(call.task) ->
        forget_call(state, id)

      call.dispatched or dispatched?(id) ->
        put_in(state.calls[id].dispatched, true)

      true ->
        _ = stop_call(state, id)
        forget_call(state, id)
    end
  end

  # Stop a running call's task and say what it did before it stopped: its
  # result, if it had one, and whether it sent a write. Both are already in the
  # mailbox once its DOWN is.
  defp stop_call(state, id) do
    call = state.calls[id]
    {ref, ^id} = Enum.find(state.tasks, fn {_ref, task_id} -> task_id == id end)
    stop_task(call.task)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end

    result =
      receive do
        {^ref, result} -> result
      after
        0 -> nil
      end

    {result, call.dispatched or dispatched?(id)}
  end

  # A task that ended without an answer after sending a write leaves its
  # outcome unknown; one that ended before sending changed nothing.
  defp answer({@call, :exit, reason}, true),
    do: {:error, {:write_outcome_unknown, {:exit, reason}}}

  defp answer(result, _dispatched?), do: result

  defp forget_call(state, id) do
    call = Map.fetch!(state.calls, id)
    Process.cancel_timer(call.timer)
    Process.demonitor(call.watch, [:flush])
    _ = dispatched?(id)

    tasks =
      case Enum.find(state.tasks, fn {_ref, task_id} -> task_id == id end) do
        {ref, _} ->
          Process.demonitor(ref, [:flush])
          Map.delete(state.tasks, ref)

        nil ->
          state.tasks
      end

    release(
      %{
        state
        | calls: Map.delete(state.calls, id),
          callers: Map.delete(state.callers, call.watch),
          tasks: tasks,
          writes: :queue.delete(id, state.writes)
      },
      id
    )
  end

  # When the running write ends, the oldest waiting write starts.
  defp release(%{write: id} = state, id) do
    case :queue.out(state.writes) do
      {{:value, next}, writes} -> start_call(%{state | write: next, writes: writes}, next)
      {:empty, _} -> %{state | write: nil}
    end
  end

  defp release(state, _id), do: state

  # --- the session lane ---

  # One login or refresh at a time. A caller that arrives while one runs waits
  # for it and gets its result.
  defp session_work(%{session_task: %{} = task} = state, _work, waiter),
    do: %{state | session_task: %{task | waiters: [waiter | task.waiters]}}

  # A call's sign-in with a login key the PDS refused (its principal stopped
  # the agent, or replaced its key) isn't tried again for a while: each try
  # is a signed authorize the PDS counts against the address, and the key
  # stays refused until the principal starts the agent (Start restores its
  # own key) or `request-key` saves a replacement; `reload` then gives the
  # account a new runtime, without this hold. An explicit login (the
  # account owner starting or reconnecting it) still tries.
  # Every sign-in but one its operator asked for (`priority`, from
  # `authenticate/1`) is held: a call's, a recovery's, an eager login's.
  # A stop the PDS said, or a refused app password, holds them the same way
  # (`sign_in_hold`): the call gets the refusal it would have got.
  defp session_work(state, work, {from, style} = waiter) do
    case not priority?(work) && holding(state) do
      %AtMcp.Effects.Failure{} = failure ->
        GenServer.reply(from, session_answer(state, {:error, said_held(state, failure)}, style))
        state

      _ ->
        start_session_work(state, work, waiter)
    end
  end

  # A password the PDS refused because the agent is stopped (its stop ends
  # app passwords, and createSession says only "Invalid identifier or
  # password"): held calls say the stop a call saw, with who and when.
  defp said_held(
         %{stopped: "AgentStopped", stopped_failure: %AtMcp.Effects.Failure{} = stop},
         held
       ) do
    if AtMcp.StopSaid.stopped?(held), do: held, else: stop
  end

  defp said_held(_state, held), do: held

  defp holding(state) do
    now = System.monotonic_time(:millisecond)

    Enum.find_value([state.key_refused, state.sign_in_hold], fn
      {failure, at, hold} when now - at < hold -> failure
      _ -> nil
    end)
  end

  defp priority?({:login, opts}), do: Keyword.get(opts, :priority) == true
  defp priority?(_work), do: false

  defp start_session_work(state, work, waiter) do
    # A login its operator asked for (starting, reconnecting or reloading
    # the account) isn't held by at_mcp's own sign-in budget, only by the
    # PDS's own 429 (`SignInBudget`).
    backend = state.backend
    credentials = state.credentials
    can_login? = can_login?(state)

    %Task{pid: pid, ref: ref} =
      Task.async(fn ->
        guarded(fn -> session_result(work, backend, credentials, can_login?) end)
      end)

    Process.send_after(self(), {@call, :session_deadline, ref}, session_deadline())
    %{state | session_task: %{pid: pid, ref: ref, work: work, waiters: [waiter]}}
  end

  defp session_result({:login, opts}, backend, credentials, _can_login?),
    do: {:login, login(backend, credentials, opts)}

  defp session_result({:recover, nil}, backend, credentials, can_login?),
    do: {:relogin, relogin(backend, credentials, can_login?)}

  defp session_result({:recover, stale}, backend, credentials, can_login?) do
    case backend.refresh(stale) do
      {:ok, fresh} ->
        {:refreshed, fresh}

      # Paused (its principal's account deactivated): signing in again would
      # be refused the same way, and says nothing more. The session is kept:
      # a pause revokes nothing, so it works again once that account is
      # reactivated, and no signed authorize is spent meanwhile.
      {:error, %AtMcp.Effects.Failure{detail: "AgentPaused"}} = paused ->
        {:paused, paused}

      # What the refresh said rides along: a refresh no one refused (no
      # answer in time, a helper that timed out) doesn't end the session
      # even when signing in again fails too (`finish_session`).
      {:error, refresh_error} ->
        case relogin(backend, credentials, can_login?) do
          {:error, _} = failed -> {:relogin, failed, refresh_error}
          {:keyed_error, _, _} = failed -> {:relogin, failed, refresh_error}
          signed_in -> {:relogin, signed_in}
        end
    end
  end

  defp relogin(_backend, _credentials, false), do: {:error, :not_connected}
  defp relogin(backend, credentials, true), do: login(backend, credentials, [])

  defp login(backend, credentials, opts) do
    ensure_http_apps!()
    login_opts = merge_credentials(opts, credentials)

    case backend.login(login_opts) do
      {:ok, session} ->
        credentials =
          case {Keyword.get(login_opts, :handle), Keyword.get(login_opts, :password)} do
            {h, p} when is_binary(h) and h != "" and is_binary(p) and p != "" ->
              Map.merge(%{handle: h, password: p}, Map.take(credentials || %{}, [:did]))

            _ ->
              credentials
          end

        {:ok, session, retain_service(credentials, login_opts)}

      {:error, reason} = refused ->
        case key_instead(credentials, opts, reason) do
          nil ->
            refused

          keyed ->
            Logger.info(
              "at_mcp: #{keyed.did}'s saved app password was refused; it is dropped, and the account signs in with its login key"
            )

            # The password is dropped whatever the key's sign-in answers:
            # signing in with a password the PDS refused only spends its
            # sign-in budget (`finish_session/2` keeps `keyed`).
            case login(backend, keyed, Keyword.drop(opts, [:handle, :password])) do
              {:error, reason} -> {:keyed_error, keyed, reason}
              signed_in -> signed_in
            end
        end
    end
  rescue
    error -> {:error, {:login_failed, error.__struct__}}
  catch
    kind, reason -> {:error, {:login_failed, {kind, reason}}}
  end

  # A saved app password the PDS refused, with the key's sign-in failing
  # too: the password stays dropped (`login/3`), and the failure is the key's.
  defp finish_session(state, {tag, {:keyed_error, keyed, reason}}),
    do: finish_session(%{state | credentials: keyed}, {tag, {:error, reason}})

  defp finish_session(state, {tag, {:keyed_error, keyed, reason}, refresh_error}),
    do: finish_session(%{state | credentials: keyed}, {tag, {:error, reason}, refresh_error})

  defp finish_session(state, result) do
    %{work: work, waiters: waiters} = state.session_task
    state = %{state | session_task: nil}

    {state, answer} =
      case result do
        {:refreshed, fresh} ->
          accept_session(state, fresh, state.credentials, false)

        {_, {:ok, session, credentials}} ->
          accept_session(state, session, credentials, true)

        # A recovery of a session nobody refused (its refresh got no
        # answer or failed for now, and signing in again couldn't be done
        # either) keeps it: the account is still signed in, the call gets
        # what went wrong, and the next call tries again. Only a refusal
        # of the session or of the sign-in ends it (production write
        # journey, 2026-12-06 and 2026-12-07: "not logged in" while the
        # session worked).
        {:relogin, {:error, reason}, refresh_error} ->
          if session_refused?(refresh_error) or session_refused?(reason),
            do: {%{state | logged_in?: false, backend_state: nil}, {:error, reason}},
            else: {state, {:error, reason}}

        {:relogin, {:error, reason}} ->
          {%{state | logged_in?: false, backend_state: nil}, {:error, reason}}

        # Paused: the session stays as it was (`session_result/4`).
        {:paused, {:error, reason}} ->
          {state, {:error, reason}}

        {:login, {:error, reason}} ->
          {state, {:error, reason}}

        # No answer from the work at all (its deadline passed, or it
        # crashed): nothing refused the session, so a recovery keeps it.
        # The helper may well finish the refresh after the deadline; the
        # next call's recovery picks that up.
        {:error, reason} ->
          {forget_session_on_recover(state, work, reason), {:error, reason}}

        {@call, :exit, reason} ->
          {forget_session_on_recover(state, work, reason),
           {:error, {:login_failed, {:exit, reason}}}}
      end

    state = state |> note_stopped(answer) |> note_sign_in_hold(answer, work)
    for {from, style} <- waiters, do: GenServer.reply(from, session_answer(state, answer, style))
    state
  end

  # A sign-in refused for the account itself (its principal stopped it or
  # replaced its key, or the account is deactivated) is kept until the
  # next one succeeds, for `at_mcp-accounts status`.
  @stopped_details ~w(key_refused AgentStopped AgentPaused AccountDeactivated AccountTakedown RepoDeactivated RepoTakendown)

  defp note_stopped(state, {:error, %AtMcp.Effects.Failure{detail: "key_refused"} = failure}) do
    hold =
      case state.key_refused do
        {_, _, previous} -> min(previous * 2, @key_refused_cap_ms)
        _ -> key_refused_first_ms()
      end

    %{
      state
      | stopped: "key_refused",
        key_refused: {failure, System.monotonic_time(:millisecond), hold}
    }
  end

  defp note_stopped(state, {:error, %AtMcp.Effects.Failure{detail: d} = failure})
       when d in ["agent_stopped", :agent_stopped],
       do: note_stopped(state, {:error, %{failure | detail: "AgentStopped"}})

  defp note_stopped(state, {:error, %AtMcp.Effects.Failure{detail: detail} = failure})
       when detail in @stopped_details,
       do: %{state | stopped: detail, stopped_failure: failure}

  defp note_stopped(state, _answer), do: state

  # A sign-in the PDS answered with the account's stop, or a saved app
  # password it refused: no sign-in again for a while (`sign_in_hold`), the
  # hold doubling each time it is refused again.
  # Not a password its operator typed for this login (`login/2` with
  # `:password`): their typo holds off nothing.
  defp note_sign_in_hold(state, {:error, %AtMcp.Effects.Failure{} = failure}, work) do
    cond do
      AtMcp.StopSaid.stopped?(failure) -> hold_sign_in(state, failure)
      typed_password?(work) -> state
      password_refused_here?(state, failure) -> hold_sign_in(state, failure)
      true -> state
    end
  end

  defp note_sign_in_hold(state, _answer, _work), do: state

  defp typed_password?({:login, opts}), do: Keyword.has_key?(opts, :password)
  defp typed_password?(_work), do: false

  defp password_refused_here?(%{credentials: %{password: p} = c}, failure) when is_binary(p),
    do: not is_binary(Map.get(c, :key_file)) and password_refused?(failure)

  defp password_refused_here?(_state, _failure), do: false

  defp hold_sign_in(state, failure) do
    now = System.monotonic_time(:millisecond)

    # Doubled when refused again within a hold's length of the last one
    # ending; after longer, it starts over (as `AtMcp.Spaces.RouteHold`).
    hold =
      case state.sign_in_hold do
        {_, at, previous} when now - (at + previous) < previous ->
          min(previous * 2, @key_refused_cap_ms)

        _ ->
          key_refused_first_ms()
      end

    %{state | sign_in_hold: {failure, now, hold}}
  end

  # A call's own result: it says why the account is stopped, but starts no
  # hold. A hold starts only when a sign-in is refused (`finish_session`),
  # so a call answered from the hold, which carries the same refusal, never
  # moves the next try later.
  defp note_stopped_by_call(
         state,
         {:error, %AtMcp.Effects.Failure{detail: d, service: service} = failure}
       )
       when d in ["agent_stopped", :agent_stopped] and service != :group_host,
       do: note_stopped_by_call(state, {:error, %{failure | detail: "AgentStopped"}})

  defp note_stopped_by_call(
         state,
         {:error, %AtMcp.Effects.Failure{detail: detail, service: service} = failure}
       )
       when detail in @stopped_details and service != :group_host,
       do: %{state | stopped: detail, stopped_failure: failure}

  # A call that worked: whatever stopped the account is over (a paused
  # agent's kept session acts again once its principal reactivates).
  defp note_stopped_by_call(state, {:ok, _}), do: %{state | stopped: nil, stopped_failure: nil}
  defp note_stopped_by_call(state, :ok), do: %{state | stopped: nil, stopped_failure: nil}

  defp note_stopped_by_call(state, _answer), do: state

  # A recovery that ended in a refusal has given up the old session; one
  # that ended with no answer keeps it.
  defp forget_session_on_recover(state, {:recover, _}, reason) do
    if session_refused?(reason),
      do: %{state | logged_in?: false, backend_state: nil},
      else: state
  end

  defp forget_session_on_recover(state, _work, _reason), do: state

  # The service turned the session or the sign-in down: it answered, and
  # said no. Anything else (no answer, a deadline, a helper that timed out,
  # a reason no backend classified) says nothing about the session.
  # A Spaces helper that isn't running or ready (it refuses with
  # `spaces_unavailable`, at start-up among other times) and a 429 (come
  # back later) refuse nothing about the session.
  defp session_refused?(%AtMcp.Effects.Failure{detail: :spaces_unavailable}), do: false
  defp session_refused?(%AtMcp.Effects.Failure{status: 429}), do: false

  defp session_refused?(%AtMcp.Effects.Failure{detail: detail})
       when detail in ["rate_limited", :rate_limited], do: false

  defp session_refused?(reason),
    do: AtMcp.Effects.Failure.kind(reason) in [:refused, :auth_refused]

  defp accept_session(state, session, credentials, new_login?) do
    if identity_matches?(state, session) do
      state = %{
        state
        | backend_state: session,
          credentials: credentials,
          logged_in?: true,
          identity_error: nil,
          stopped: nil,
          stopped_failure: nil,
          key_refused: nil,
          sign_in_hold: nil,
          login_count: if(new_login?, do: state.login_count + 1, else: state.login_count)
      }

      {look_for_upgrade(state), {:ok, if(new_login?, do: :connected, else: :refreshed)}}
    else
      {reject_identity(state), {:error, :account_identity_changed}}
    end
  end

  # In the background, so no sign-in waits for it or fails by it.
  defp look_for_upgrade(state) do
    now = System.monotonic_time(:millisecond)

    if AtMcp.UpgradeNotice.due?(state.upgrade_read_at, now) and
         is_pid(Process.whereis(AtMcp.Accounts.TaskSupervisor)) do
      owner = self()
      session = state.backend_state

      Task.Supervisor.start_child(AtMcp.Accounts.TaskSupervisor, fn ->
        with {:ok, notice} <- AtMcp.UpgradeNotice.read(session),
             do: GenServer.cast(owner, {:upgrade_notice, notice})
      end)

      %{state | upgrade_read_at: now}
    else
      state
    end
  end

  defp session_answer(_state, {:error, _} = error, _style), do: error

  defp session_answer(state, {:ok, _}, :session), do: {:ok, state.backend, state.backend_state}

  defp session_answer(state, {:ok, status}, :login),
    do: {:ok, %{status: login_status(status), login_count: state.login_count}}

  defp login_status(:refreshed), do: :already_connected
  defp login_status(status), do: status

  # --- state ---

  defp state(effects), do: GenServer.call(effects, :state)

  defp forget_agent_state(state),
    do: %{state | agent_state: nil, agent_state_gen: state.agent_state_gen + 1}

  defp held_fresh?({_answer, at}, now), do: now - at < AtMcp.AgentState.ttl_ms()
  defp held_fresh?(_held, _now), do: false

  defp public_state(state),
    do:
      Map.take(state, [
        :identity_id,
        :expected_did,
        :backend,
        :backend_state,
        :login_count,
        :logged_in?,
        :stopped,
        :credentials,
        :write_quota,
        :write_limits
      ])

  # What the app would hide, cover or flag in what a read returns, marked on
  # it (`AtMcp.ModerationMarks`).
  defp moderated(result, backend, session, kind),
    do: AtMcp.ModerationMarks.mark(backend, session, did_of(session), result, kind)

  defp did_of(%{did: did}) when is_binary(did), do: did
  defp did_of(%{"did" => did}) when is_binary(did), do: did
  defp did_of(_session), do: nil

  defp can_login?(state),
    do: not (requires_credentials?(state.backend) and is_nil(state.credentials))

  # A backend that does not declare the answer is assumed not to need them: a
  # test double with a preloaded session is the common case.
  defp requires_credentials?(backend) do
    # function_exported?/3 answers for loaded modules only, and a release may
    # not have loaded the backend yet the first time an account logs in.
    Code.ensure_loaded?(backend) and
      function_exported?(backend, :requires_credentials?, 0) and
      backend.requires_credentials?()
  end

  defp ensure_http_apps! do
    Enum.each([:inets, :ssl, :finch, :req, :proto_rune], fn app ->
      _ = Application.ensure_all_started(app)
    end)

    :ok
  end

  # Every paged read takes the same page size, so each tool's schema can state
  # it. These are AtMcp's bounds, not the service's: the services accept larger
  # pages. They set how much an agent reads per call, and they are the one
  # place to change that.
  @page_limits %{min: 1, max: 50, default: 20}

  @doc "The page size every paged read accepts, and the one it uses when none is given."
  def page_limits, do: @page_limits

  defp page_options(opts) do
    %{min: min, max: max, default: default} = @page_limits
    limit = Keyword.get(opts, :limit) || default
    cursor = Keyword.get(opts, :cursor)

    cond do
      not is_integer(limit) or limit < min or limit > max ->
        {:error, "limit must be an integer between #{min} and #{max}"}

      not is_nil(cursor) and not is_binary(cursor) ->
        {:error, "cursor must be a string returned by the previous page"}

      true ->
        {:ok,
         opts
         |> Keyword.put(:limit, limit)
         |> Enum.reject(fn {key, value} -> key == :cursor and is_nil(value) end)}
    end
  end

  # Optional search_posts filters. `sort` is latest or top, and the other
  # strings are what the service takes. Empty strings and lists are treated as
  # omitted, so a model that sends `author: ""` does not send `authors=` on
  # the wire, and a boolean filter that is false is one not asked for. Checked
  # here, so a bad filter costs no session.
  @search_sorts ["latest", "top"]
  @search_filters [:author, :mentions, :sort, :since, :until, :lang]
  @search_strings [:reply_to, :thread_root, :query_language]
  @search_lists [
    :exclude_authors,
    :exclude_mentions,
    :domains,
    :exclude_domains,
    :urls,
    :exclude_urls,
    :embeds,
    :exclude_embeds,
    :hashtags,
    :exclude_hashtags,
    :exclude_langs
  ]
  @search_booleans [:all_time, :has_media, :has_video, :following]

  # A hashtag filter entry, as `feed.searchPostsV2` bounds it.
  @hashtag_limits %{graphemes: 64, bytes: 640}

  @doc "Every search_posts filter `search_posts/3` takes, beside `query`, `limit` and `cursor`."
  def search_filters,
    do: @search_filters ++ @search_strings ++ @search_lists ++ @search_booleans ++ [:replies]

  @doc false
  def hashtag_limits, do: @hashtag_limits

  # `all_time: false` is kept: unlike the other booleans, false asks for
  # something, the service's recent window instead of every post, which is
  # what a call that leaves it out gets (see `AtMcp.Effects.ProtoRune`).
  defp search_post_options(opts) do
    opts =
      opts
      |> Keyword.take([:limit, :cursor | search_filters()])
      |> Enum.map(fn
        {key, tags} when key in [:hashtags, :exclude_hashtags] and is_list(tags) ->
          # The `#` is not part of the tag, so it is gone before the tag's
          # length is counted.
          {key,
           tags
           |> Enum.reject(&blank_search?/1)
           |> Enum.map(fn
             tag when is_binary(tag) -> String.replace_prefix(String.trim(tag), "#", "")
             other -> other
           end)
           |> Enum.reject(&blank_search?/1)}

        {key, list} when key in @search_lists and is_list(list) ->
          {key, Enum.reject(list, &blank_search?/1)}

        pair ->
          pair
      end)
      |> Enum.reject(fn {key, value} ->
        key in search_filters() and
          (blank_search?(value) or value == [] or (value == false and key != :all_time))
      end)

    with :ok <- validate_search_sort(Keyword.get(opts, :sort)),
         :ok <- validate_search_strings(opts),
         :ok <- validate_search_lists(opts),
         :ok <- validate_search_booleans(opts),
         :ok <- validate_replies(Keyword.get(opts, :replies)) do
      page_options(opts)
    end
  end

  defp blank_search?(nil), do: true
  defp blank_search?(""), do: true
  defp blank_search?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_search?(_), do: false

  defp validate_search_sort(nil), do: :ok
  defp validate_search_sort(sort) when sort in @search_sorts, do: :ok
  defp validate_search_sort(_), do: {:error, :invalid_search_sort}

  defp validate_search_strings(opts) do
    with :ok <- strings(opts, @search_filters -- [:sort], {:error, :invalid_search_filter}) do
      Enum.reduce_while(@search_strings, :ok, fn key, :ok ->
        case Keyword.get(opts, key) do
          nil -> {:cont, :ok}
          value when is_binary(value) -> {:cont, :ok}
          _ -> {:halt, invalid(Atom.to_string(key), "must be a string")}
        end
      end)
    end
  end

  defp strings(opts, keys, error) do
    if Enum.all?(keys, &(is_nil(Keyword.get(opts, &1)) or is_binary(Keyword.get(opts, &1)))),
      do: :ok,
      else: error
  end

  defp validate_search_lists(opts) do
    Enum.reduce_while(@search_lists, :ok, fn key, :ok ->
      case Keyword.get(opts, key) do
        nil ->
          {:cont, :ok}

        list when is_list(list) ->
          cond do
            not Enum.all?(list, &is_binary/1) ->
              {:halt, invalid(Atom.to_string(key), "must be a list of strings")}

            key in [:hashtags, :exclude_hashtags] ->
              case validate_hashtags(Atom.to_string(key), list) do
                :ok -> {:cont, :ok}
                error -> {:halt, error}
              end

            true ->
              {:cont, :ok}
          end

        _ ->
          {:halt, invalid(Atom.to_string(key), "must be a list of strings")}
      end
    end)
  end

  defp validate_hashtags(field, tags) do
    %{graphemes: graphemes, bytes: bytes} = @hashtag_limits

    case Enum.find(tags, &(String.length(&1) > graphemes or byte_size(&1) > bytes)) do
      nil -> :ok
      tag -> invalid(field, "a hashtag may be at most #{graphemes} characters; #{tag} is longer")
    end
  end

  defp validate_search_booleans(opts) do
    case Enum.find(@search_booleans, &(Keyword.get(opts, &1) not in [nil, true, false])) do
      nil -> :ok
      key -> invalid(Atom.to_string(key), "must be true or false")
    end
  end

  defp validate_replies(nil), do: :ok
  defp validate_replies(replies) when replies in ["exclude", "only"], do: :ok
  defp validate_replies(_), do: invalid("replies", "must be exclude or only")

  defp identity_matches?(%{expected_did: nil}, _session), do: true

  defp identity_matches?(%{expected_did: expected}, session), do: did_of(session) == expected

  defp reject_identity(state) do
    %{state | backend_state: nil, logged_in?: false, identity_error: :account_identity_changed}
  end

  # A saved app password the PDS refused, on an account with a login key
  # here: the credentials to sign in with the key instead, the password
  # dropped (a stop by its principal ends every app password, and a retry
  # of it is refused the same way). Nil when the password was the caller's
  # own (`login/2` with `:password`), when the refusal wasn't of the
  # password, or when there's no key.
  defp key_instead(%{handle: h, password: p, did: did} = credentials, opts, reason)
       when is_binary(p) and is_binary(did) do
    with false <- Keyword.has_key?(opts, :password),
         true <- password_refused?(reason),
         key when is_binary(key) <- AtMcp.Spaces.Login.key_file(did) do
      credentials
      |> Map.take([:service])
      |> Map.merge(%{handle: h, key_file: key, did: did})
    else
      _ -> nil
    end
  end

  defp key_instead(_credentials, _opts, _reason), do: nil

  defp password_refused?(%AtMcp.Effects.Failure{kind: :auth_refused}), do: true
  defp password_refused?(%AtMcp.Effects.Failure{status: 401}), do: true
  defp password_refused?(_reason), do: false

  defp has_credentials?(%{credentials: %{handle: h, password: p}})
       when is_binary(h) and h != "" and is_binary(p) and p != "",
       do: true

  defp has_credentials?(%{credentials: %{handle: h, key_file: k}})
       when is_binary(h) and h != "" and is_binary(k) and k != "",
       do: true

  defp has_credentials?(_state), do: false

  defp merge_credentials(opts, nil), do: opts

  defp merge_credentials(opts, credentials), do: Keyword.merge(Map.to_list(credentials), opts)

  defp retain_service(nil, _opts), do: nil

  defp retain_service(credentials, opts) do
    case Keyword.get(opts, :service) do
      nil -> credentials
      service -> Map.put(credentials, :service, service)
    end
  end
end
