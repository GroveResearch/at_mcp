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
    AtMcp.Listen.subscribe(:events)

    {:ok,
     %{
       accounts: %{},
       interval_ms:
         Keyword.get_lazy(opts, :interval_ms, fn ->
           Keyword.get(Application.get_env(:at_mcp, :wake, []), :interval_ms, @interval_ms)
         end),
       # An account's hook, and how it runs: tests give their own.
       hook: Keyword.get(opts, :hook, &__MODULE__.hook_for/1),
       run: Keyword.get(opts, :run, &__MODULE__.run/2),
       # Where resource updates go: tests give one.
       notify: Keyword.get(opts, :notify, &__MODULE__.broadcast/1),
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
     }}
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

        Task.start(fn ->
          result =
            try do
              run.(hook, payload(did, batch, dropped))
            catch
              kind, reason -> {:error, {kind, reason}}
            end

          send(parent, {:fired, did, batch, dropped, result})
        end)

        state = put_in(state.accounts[did], account)
        {:noreply, if(rest != [], do: schedule(state, did), else: state)}
    end
  end

  def handle_info({:fired, did, batch, dropped, result}, state) do
    case result do
      :ok ->
        {:noreply, state}

      {:error, reason} ->
        # The secret never reaches here: only the hook's kind and outcome.
        Logger.warning(
          "AtMcp wake for #{did} failed (#{describe(reason)}); its #{length(batch)} notifications go into the next wake"
        )

        account = state.accounts[did]

        account =
          bounded(%{
            account
            | pending: Enum.uniq_by(batch ++ account.pending, & &1.uri),
              dropped: account.dropped + dropped
          })

        state = put_in(state.accounts[did], account)
        {:noreply, schedule(state, did)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp queue(state, did, item) do
    account =
      Map.get(state.accounts, did, %{pending: [], dropped: 0, timer: nil, last: nil})

    pending =
      if Enum.any?(account.pending, &(&1.uri == item.uri)),
        do: account.pending,
        else: account.pending ++ [item]

    state = put_in(state.accounts[did], bounded(%{account | pending: pending}))
    schedule(state, did)
  end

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

      delay =
        case account.last do
          nil -> 0
          last -> max(0, last + state.interval_ms - now)
        end

      timer = Process.send_after(self(), {:fire, did}, delay)
      put_in(state.accounts[did], %{account | timer: timer})
    end
  end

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
  def payload(did, batch, dropped \\ 0) do
    %{
      # Unique to this wake (a retry is a new wake): a receiver that sees an id
      # again within the timestamp window ignores the copy.
      id: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
      # Notifications that waited too long behind failed wakes and were
      # let go: the agent finds them with get_notifications.
      dropped: dropped,
      account: did,
      sent_at: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601(),
      count: length(batch),
      notifications: batch,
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
                {~c"AT_MCP_WAKE_ACCOUNT", to_charlist(payload.account)}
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
             headers: [
               {"content-type", "application/json"},
               {"x-at-mcp-timestamp", timestamp},
               {"x-at-mcp-signature", "sha256=" <> signature(secret, timestamp, body)}
             ],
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
