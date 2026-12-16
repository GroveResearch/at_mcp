defmodule AtMcp.Spaces.Helper do
  @moduledoc """
  The one process responsible for the Spaces helper, `at_mcp-spaces`: a Node
  program shipped in the release (`priv/spaces_helper/at_mcp-spaces.mjs`,
  built from `spaces_helper/`) that wraps Bluesky's `@atproto/oauth-client`
  and `@atproto/lex-space`.

  The helper holds every account's OAuth session (its refresh token stays
  there) and does everything Spaces needs: the pass exchange, request
  signing, MAC checks and sync. This process starts it as a port, speaks
  JSON-RPC 2.0 to it, one JSON object per line, and stops it by closing its
  input when it stops itself. A helper that exits fails the calls waiting on
  it as indeterminate, and the next call starts a new one.

  Spaces are optional. With `AT_MCP_SPACES=false`, or with no `node` (22 or
  later) on the path or at `AT_MCP_NODE`, or no built helper in the release,
  `available/0` answers why, and every Spaces call is refused with
  `spaces_unavailable` before anything is sent. Everything else AtMcp does
  works the same without it. Signing in is not a Spaces feature: an account
  that signs in with its login key does so through the helper, so with
  `AT_MCP_SPACES=false` the helper still runs for sign-in alone (the
  `oauth.*` and `key.*` methods), where node and the built helper are there.

  The helper's own state (sessions, sync copies) is under `spaces/` in the
  state directory, 0600, like AtMcp's other private files.
  """

  use GenServer

  require Logger

  alias AtMcp.Effects.Failure

  @protocol 1
  @call_timeout 60_000
  # A JSON-RPC line may carry a whole page of records.
  @max_line 64 * 1024 * 1024

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "`:ok`, or `{:error, reason}` saying why Spaces are switched off."
  def available(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> {:error, :not_started}
      _pid -> GenServer.call(server, :available)
    end
  end

  @doc """
  `:ok` when the helper can serve sign-in (it can run, whether or not
  Spaces are on), or `{:error, reason}`, and the sentence for it.
  """
  def can_sign_in(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> {:error, :not_started}
      _pid -> GenServer.call(server, :runnable)
    end
  end

  @doc "How long a call waits for the helper's answer, in milliseconds."
  def call_timeout, do: @call_timeout

  @doc "Why the helper can't run, in words."
  def why(reason), do: describe(reason)

  # Sign-in, which isn't a Spaces feature: served with Spaces switched off.
  @sign_in ~w(oauth.login oauth.loginOnce oauth.endOnce oauth.credentials oauth.status oauth.logout oauth.begin oauth.finish
              key.generate key.public key.prove)

  # The helper's methods that change nothing at any server.
  @reads ~w(key.public oauth.status space.get space.list space.authorize space.records.get
            space.records.list space.writers space.all space.members.list)

  @doc """
  Calls `method` with `params` (a map with string or atom keys). Answers
  `{:ok, result}` with the result's keys as strings, or `{:error,
  %AtMcp.Effects.Failure{}}` in AtMcp's three kinds, with the helper's code
  as `detail`.
  """
  def call(method, params, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, @call_timeout)
    # During a tool call, its name and the origins it may go to
    # (`AtMcp.ToolHeader`); the helper decides nothing more.
    params = AtMcp.ToolHeader.helper_params(method, params)

    case GenServer.whereis(server) do
      nil ->
        {:error, unavailable(:not_started)}

      _pid ->
        case send_call(server, method, params, timeout) do
          # A read that met the helper as it stopped is asked once more, of
          # the helper started in its place: a read changes nothing. A write
          # is not, since it may have happened.
          {:error, %Failure{detail: :spaces_helper_exited}} when method in @reads ->
            send_call(server, method, params, timeout)

          result ->
            result
        end
    end
  end

  defp send_call(server, method, params, timeout) do
    case GenServer.call(server, {:call, method, params, timeout}, timeout + 5_000) do
      # Heard here, in the caller's process, so the notice reaches the tool
      # call that asked (AtMcp.ServerNotices).
      {:server_notices, notices, answer} ->
        Enum.each(notices, &heard/1)
        answer

      answer ->
        answer
    end
  catch
    :exit, {:timeout, _} ->
      {:error, Failure.new(:indeterminate, detail: :spaces_helper_timeout)}

    # The helper's process stopped, or was not there, as the call was made
    # (a restart): what the call did is unknown, as when the helper exits.
    :exit, _ ->
      {:error, Failure.new(:indeterminate, detail: :spaces_helper_exited)}
  end

  @doc "Where the helper script is in this release."
  def script, do: Application.app_dir(:at_mcp, ["priv", "spaces_helper", "at_mcp-spaces.mjs"])

  @doc """
  Whether the node the helper would run on is there and new enough, asked
  up front by what can't work without it (`at_mcp-accounts` setup, add,
  login, and the server's start on a network with Spaces): `:ok`, or
  `{:error, :no_node | {:old_node, version}}`.
  """
  def node_check(opts \\ []) do
    case node_path(opts) do
      nil -> {:error, :no_node}
      node -> node_version(node)
    end
  end

  @doc "Whether this build has the Spaces helper (a release always has)."
  def script?(opts \\ []), do: File.regular?(Keyword.get(opts, :script, script()))

  @doc """
  What to tell an operator whose node `node_check/1` refused, before
  anything else is done; `off` adds the way to run without the helper.
  """
  def needs_node(reason, off \\ false, nothing \\ "Nothing was changed.") do
    what =
      case reason do
        {:old_node, v} -> "the node found is #{v}, too old"
        _ -> "no node executable was found"
      end

    "at_mcp's Spaces helper (groups, notes, the invite inbox, login keys and the browser sign-in) needs Node.js 22 or later, and #{what}. Install Node.js 22 or later and put it on the PATH, or set AT_MCP_NODE to its node executable (docs/settings.md)" <>
      if(off,
        do: "; or set AT_MCP_SPACES=false to run without the helper. #{nothing}",
        else: ". #{nothing}"
      )
  end

  @doc false
  def unavailable(reason),
    do:
      Failure.new(:refused,
        detail: :spaces_unavailable,
        message: "Spaces are not available in this installation: #{describe(reason)}"
      )

  defp describe(:disabled), do: "AT_MCP_SPACES is false"

  defp describe(:no_node),
    do:
      "no node executable was found: the Spaces helper needs Node.js 22 or later, which a release bundles; for a build from source, install Node 22+ or set AT_MCP_NODE to its node"

  defp describe({:old_node, v}), do: "node #{v} is too old; the helper needs Node 22 or later"
  defp describe(:no_script), do: "the release has no built Spaces helper"
  defp describe(:not_started), do: "the Spaces helper is not running"
  defp describe({:init_failed, why}), do: "the Spaces helper did not start (#{inspect(why)})"
  defp describe(other), do: inspect(other)

  # --- server ---

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      opts: opts,
      # Whether the helper can run at all (node, the built script), apart
      # from whether Spaces are on: sign-in needs only this.
      runnable: :starting,
      port: nil,
      buffer: [],
      next_id: 1,
      pending: %{},
      status: :starting
    }

    {:ok, state, {:continue, :check}}
  end

  @impl true
  def handle_continue(:check, state) do
    status = check(state.opts)
    runnable = check(Keyword.put(state.opts, :enabled, true))

    case status do
      :ok ->
        :ok

      {:error, :disabled} when runnable == :ok ->
        Logger.info("Spaces are off: #{describe(:disabled)}; the helper runs for sign-in alone")

      {:error, reason} ->
        Logger.info("Spaces are off: #{describe(reason)}")
    end

    {:noreply, %{state | status: status, runnable: runnable}}
  end

  @doc false
  # The helper's OS process, for tests that stop it (nil when none runs).
  def os_pid(server \\ __MODULE__), do: GenServer.call(server, :os_pid)

  @impl true
  def handle_call(:available, _from, state), do: {:reply, state.status, state}
  def handle_call(:runnable, _from, state), do: {:reply, state.runnable, state}

  def handle_call(:os_pid, _from, %{port: port} = state) when is_port(port),
    do: {:reply, port |> Port.info(:os_pid) |> elem(1), state}

  def handle_call(:os_pid, _from, state), do: {:reply, nil, state}

  def handle_call(
        {:call, method, _params, _timeout},
        _from,
        %{status: {:error, reason}} = state
      )
      when not (method in @sign_in and reason == :disabled),
      do: {:reply, {:error, unavailable(reason)}, state}

  def handle_call(
        {:call, _method, _params, _timeout},
        _from,
        %{runnable: {:error, reason}} = state
      ),
      do: {:reply, {:error, unavailable(reason)}, state}

  def handle_call({:call, method, params, timeout}, from, state) do
    with {:ok, state} <- ensure_port(gone(state)),
         {:ok, state} <- send_call(state, method, params, from, timeout) do
      {:noreply, state}
    else
      # The port closed between the check and the send: nothing was sent,
      # so the call goes to a helper started in its place.
      {:closed, state} ->
        case ensure_port(state) do
          {:ok, state} ->
            case send_call(state, method, params, from, timeout) do
              {:ok, state} -> {:noreply, state}
              {:closed, state} -> {:reply, {:error, exited()}, state}
            end

          {:error, reason, state} ->
            {:reply, {:error, unavailable({:init_failed, reason})}, state}
        end

      {:error, reason, state} ->
        {:reply, {:error, unavailable({:init_failed, reason})}, state}
    end
  end

  # A helper that died while this call waited in the mailbox has a closed
  # port before its exit_status is read: the calls it was sent fail as if it
  # had exited (their outcome is unknown), and the next call starts another.
  # The old port's exit_status, read later, matches no port and is ignored.
  defp gone(%{port: port} = state) when is_port(port) do
    if Port.info(port) == nil,
      do: fail_pending(%{state | port: nil, buffer: []}, :spaces_helper_exited),
      else: state
  end

  defp gone(state), do: state

  defp exited, do: Failure.new(:indeterminate, detail: :spaces_helper_exited)

  @impl true
  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    line = IO.iodata_to_binary(Enum.reverse([chunk | state.buffer]))
    {:noreply, handle_line(%{state | buffer: []}, line)}
  end

  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state),
    do: {:noreply, %{state | buffer: [chunk | state.buffer]}}

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("the Spaces helper exited with status #{status}")
    {:noreply, fail_pending(%{state | port: nil, buffer: []}, :spaces_helper_exited)}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state),
    do: {:noreply, fail_pending(%{state | port: nil, buffer: []}, :spaces_helper_exited)}

  def handle_info({:timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        {:noreply, state}

      {{from, _timer}, pending} ->
        GenServer.reply(
          from,
          {:error, Failure.new(:indeterminate, detail: :spaces_helper_timeout)}
        )

        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: port}) when is_port(port) do
    # Closing its input ends the helper.
    Port.close(port)
  catch
    _, _ -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # --- the port ---

  defp check(opts) do
    cond do
      not Keyword.get(opts, :enabled, Application.get_env(:at_mcp, :spaces_enabled, true)) ->
        {:error, :disabled}

      is_nil(node_path(opts)) ->
        {:error, :no_node}

      not File.regular?(Keyword.get(opts, :script, script())) ->
        {:error, :no_script}

      true ->
        node_version(node_path(opts))
    end
  end

  # AT_MCP_NODE when set; else the Node.js the release bundles
  # (rel/node.exs puts it in priv/node/bin/node); else the node on the PATH.
  defp node_path(opts) do
    case Keyword.get(opts, :node, Application.get_env(:at_mcp, :spaces_node)) do
      nil -> bundled_node(opts) || System.find_executable("node")
      path -> if File.regular?(path), do: path, else: System.find_executable(path)
    end
  end

  @doc "The node the helper runs on: AT_MCP_NODE, the bundled one, or the PATH's; nil if none."
  def node(opts \\ []), do: node_path(opts)

  @doc "The Node.js this release bundles, or nil (a build from source)."
  def bundled_node(opts \\ []) do
    path =
      Keyword.get_lazy(opts, :bundled_node, fn ->
        Application.app_dir(:at_mcp, ["priv", "node", "bin", "node"])
      end)

    if is_binary(path) and File.regular?(path), do: path
  end

  defp node_version(node) do
    case System.cmd(node, ["--version"], stderr_to_stdout: true) do
      {"v" <> version, 0} ->
        version = String.trim(version)

        case Integer.parse(version) do
          {major, _} when major >= 22 -> :ok
          _ -> {:error, {:old_node, version}}
        end

      _ ->
        {:error, :no_node}
    end
  rescue
    _ -> {:error, :no_node}
  end

  defp ensure_port(%{port: port} = state) when is_port(port), do: {:ok, state}

  defp ensure_port(state) do
    node = node_path(state.opts)
    script = Keyword.get(state.opts, :script, script())

    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        {:line, @max_line},
        {:args, [script]}
      ])

    state = %{state | port: port}
    config = init_config(state.opts)

    # `init` is answered before any other call is sent, so a call never runs
    # on a helper that has not been configured.
    case sync_call(state, "init", config) do
      {:ok, %{"protocol" => @protocol}, state} ->
        {:ok, state}

      {:ok, other, state} ->
        {:error, {:protocol, other}, close(state)}

      {:error, reason, state} ->
        {:error, reason, close(state)}
    end
  end

  defp close(%{port: port} = state) do
    if is_port(port), do: Port.close(port)
    %{state | port: nil}
  catch
    _, _ -> %{state | port: nil}
  end

  @doc false
  # The helper's `init` parameters; public for a test.
  def init_config(opts) do
    state_dir =
      Keyword.get(opts, :state_dir, Path.join(AtMcp.Inbound.Store.default_dir(), "spaces"))

    File.mkdir_p!(state_dir)
    File.chmod!(state_dir, 0o700)
    # Always given, the default included, so the directory the helper
    # resolves with is the one its guard trusts (#473).
    plc =
      case Keyword.get(opts, :plc_url) do
        url when is_binary(url) and url != "" -> url
        _ -> AtMcp.Network.plc_url()
      end

    handle_resolver =
      Keyword.get(opts, :handle_resolver, Application.get_env(:at_mcp, :handle_resolver))

    %{
      stateDir: state_dir,
      userAgent: AtMcp.UserAgent.value(),
      # The headers a server's notice comes in (AtMcp.ServerNotice): the
      # helper hands back their values with the answer of the call whose
      # request got them, and at_mcp reads them as it reads its own.
      noticeHeaders: AtMcp.ServerNotice.header_names(),
      inboxReaders: Keyword.get(opts, :inbox_readers, AtMcp.Spaces.inbox_readers()),
      allowHttp:
        Keyword.get(opts, :allow_http, Application.get_env(:at_mcp, :spaces_allow_http, false))
    }
    |> Map.put(:plcDirectoryUrl, plc)
    # This installation's own group host and PLC directory are the
    # operator's addresses, not ones a DID document named: the helper's
    # guard trusts them by name (no address check, so a transparent proxy's
    # 198.18.0.0/15 answers reach them), over https unless
    # AT_MCP_SPACES_ALLOW_HTTP. The helper trusts each signed-in account's
    # own PDS the same way, from its session (spaces_helper/src/guard.ts).
    |> Map.put(
      :trustedOrigins,
      Enum.reject(
        [
          AtMcp.Spaces.GroupHosts.founding_url(),
          AtMcp.Spaces.GroupHosts.origin(plc)
        ],
        &is_nil/1
      )
    )
    |> put_present(:handleResolver, handle_resolver)
    |> put_present(:signInBudget, Application.get_env(:at_mcp, :spaces_sign_in_budget))
    # The helper logs its own requests to the same file (AtMcp.RequestLog).
    |> put_present(:requestLog, AtMcp.RequestLog.path())
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp sync_call(state, method, params) do
    id = state.next_id
    state = %{state | next_id: id + 1}
    Port.command(state.port, encode(id, method, params))
    await_reply(state, id, [])
  end

  defp await_reply(%{port: port} = state, id, buffer) do
    receive do
      {^port, {:data, {:noeol, chunk}}} ->
        await_reply(state, id, [chunk | buffer])

      {^port, {:data, {:eol, chunk}}} ->
        line = IO.iodata_to_binary(Enum.reverse([chunk | buffer]))

        case Jason.decode(line) do
          {:ok, %{"id" => ^id, "result" => result}} -> {:ok, result, state}
          {:ok, %{"id" => ^id, "error" => error}} -> {:error, {:helper, error}, state}
          {:ok, %{"method" => "log", "params" => p}} -> log(p) && await_reply(state, id, [])
          _other -> await_reply(state, id, [])
        end

      {^port, {:exit_status, status}} ->
        {:error, {:exit_status, status}, %{state | port: nil}}
    after
      15_000 -> {:error, :init_timeout, state}
    end
  end

  defp send_call(state, method, params, from, timeout) do
    id = state.next_id
    Port.command(state.port, encode(id, method, params))
    timer = Process.send_after(self(), {:timeout, id}, timeout)
    {:ok, %{state | next_id: id + 1, pending: Map.put(state.pending, id, {from, timer})}}
  rescue
    # A closed port refuses the command: nothing reached the helper.
    ArgumentError -> {:closed, gone(state) |> Map.merge(%{port: nil, buffer: []})}
  end

  defp encode(id, method, params),
    do: [Jason.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params}), "\n"]

  defp handle_line(state, line) do
    case Jason.decode(line) do
      {:ok, %{"method" => "log", "params" => params}} ->
        log(params)
        state

      {:ok, %{"id" => id} = message} when is_map_key(state.pending, id) ->
        {{from, timer}, pending} = Map.pop(state.pending, id)
        Process.cancel_timer(timer)
        GenServer.reply(from, with_notices(answer(message), message["notices"]))
        %{state | pending: pending}

      _other ->
        Logger.warning("the Spaces helper wrote a line AtMcp could not read")
        state
    end
  end

  # The notices the helper's requests for this call got: each the URL asked
  # and the values of the headers it was handed at init.
  defp with_notices(answer, [_ | _] = notices), do: {:server_notices, notices, answer}
  defp with_notices(answer, _), do: answer

  defp heard(%{"url" => url, "headers" => headers}) when is_binary(url) and is_map(headers),
    do: url |> AtMcp.ServerNotice.from_headers(headers) |> AtMcp.ServerNotices.heard()

  defp heard(_), do: :ok

  defp answer(%{"result" => result}), do: {:ok, result}
  defp answer(%{"error" => error}), do: {:error, failure(error)}
  defp answer(_), do: {:error, Failure.new(:indeterminate, detail: :spaces_helper_unreadable)}

  @doc false
  # The helper names its failures in AtMcp's own kinds; anything else, a
  # protocol error included, is indeterminate.
  def failure(%{"data" => %{"class" => class} = data} = error)
      when class in ["refused", "auth_refused", "indeterminate"] do
    Failure.new(String.to_existing_atom(class),
      # A batch that failed after some of its calls went through
      # (`group.act`): how many did, with the failure's own code.
      # A count that is there but isn't one (negative, zero, not a number)
      # is kept as it came: how much went through is then unknown. No count
      # at all is an ordinary failure.
      detail:
        cond do
          Map.has_key?(data, "completed") -> {:after_completed, data["code"], data["completed"]}
          # The helper's guard refused a host before sending anything
          # (#473): at_mcp's own refusal, the same as its own guard's.
          data["code"] == "host_refused" -> :host_refused
          # A refresh of the account's session that got no answer (#476):
          # the session is kept, and the request that needed it wasn't sent.
          data["code"] == "refresh_unknown" -> :refresh_unknown
          true -> data["code"]
        end,
      status: data["status"],
      message: error["message"],
      service: if(data["code"] == "host_refused", do: :group_host),
      # A sign-in that was limited: the seconds to wait before the next.
      retry_after:
        if(is_integer(data["retryAfter"]) and data["retryAfter"] > 0, do: data["retryAfter"])
    )
  end

  def failure(error),
    do: Failure.new(:indeterminate, detail: :spaces_helper_error, message: error["message"])

  defp fail_pending(state, why) do
    for {_id, {from, timer}} <- state.pending do
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, Failure.new(:indeterminate, detail: why)})
    end

    %{state | pending: %{}}
  end

  defp log(%{"level" => level, "message" => message} = params) do
    meta =
      params |> Map.drop(["level", "message"]) |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{v}" end)

    text = "Spaces helper: #{message}" <> if(meta == "", do: "", else: " (#{meta})")

    case level do
      "error" -> Logger.error(text)
      "warning" -> Logger.warning(text)
      "debug" -> Logger.debug(text)
      _ -> Logger.info(text)
    end

    true
  end

  defp log(_), do: true
end
