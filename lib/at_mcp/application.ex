defmodule AtMcp.Application do
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    with :ok <- network() do
      start_runtime_tree()
    end
  end

  @doc false
  # The network, before anything reads it (AtMcp.Network.Detect): from the
  # accounts file, or the AT_MCP_HANDLE accounts it will be migrated from,
  # unless AT_MCP_NETWORK sets it. A process that isn't running the
  # configured accounts (at_mcp-stdio decides its own) skips this.
  def network(resolve \\ &AtMcp.Network.Detect.resolve_pds/1) do
    if AtMcp.Identities.boot_from_env?() do
      accounts = configured_accounts()

      # Then the AppView, which a test copy of the PDS needs its own of
      # (AtMcp.Network.AppView): never production's by default.
      with :ok <- AtMcp.Network.Detect.ensure(accounts, resolve),
           :ok <- AtMcp.Network.AppView.ensure(accounts) do
        :ok
      end
      |> case do
        :ok ->
          if how = AtMcp.Network.Detect.detected(),
            do: Logger.info(["network ", to_string(AtMcp.Network.name()), " (", said(how), ")"])

          if AtMcp.Network.name() == :delve,
            do: Logger.info(["AppView ", AtMcp.Network.appview_service()])

          :ok

        {:error, message} ->
          message = message <> " Nothing was started."
          Logger.error(message)
          IO.puts(:stderr, message)
          {:error, {:network_undetermined, message}}
      end
    else
      :ok
    end
  end

  defp said(:no_accounts), do: "no account yet; AT_MCP_NETWORK sets another"
  defp said({:accounts, n}), do: "detected from #{n} account(s)' PDS; AT_MCP_NETWORK overrides"

  # The accounts file's accounts; with no file, the AT_MCP_HANDLE accounts
  # boot would migrate into it, which name no PDS unless AT_MCP_SERVICE does.
  defp configured_accounts do
    path = AtMcp.AccountConfig.path()

    case AtMcp.AccountConfig.load(path) do
      {:ok, []} ->
        if File.lstat(path) == {:error, :enoent},
          do: AtMcp.AccountSetup.env_account_list(),
          else: []

      {:ok, accounts} ->
        accounts

      _ ->
        # An unreadable file is reported where it is read, with its own words.
        []
    end
  end

  defp start_runtime_tree do
    :ok = AtMcp.MCP.Input.load_validator()
    :ok = AtMcp.UserAgent.install()
    # The key a group feed's cursors are sealed with, made before any read.
    _ = AtMcp.Spaces.init_cursor_key()
    # Every outbound request to AT_MCP_REQUEST_LOG, when it is set.
    :ok = AtMcp.RequestLog.attach()
    # An installation configured only by AT_MCP_HANDLE / AT_MCP_APP_PASSWORD
    # writes itself the accounts file it is missing, then runs the one
    # configured path like any other.
    :ok = AtMcp.Identities.bootstrap_configuration!()

    # Validate the configuration before any listener can bind or login.
    _ = AtMcp.Identities.env_identity_specs()

    quota_dir =
      Application.get_env(:at_mcp, :write_quota, [])
      |> Keyword.get_lazy(:state_dir, &AtMcp.Inbound.Store.default_dir/0)

    with {:ok, dirs} <-
           AtMcp.StateLock.acquire_all([AtMcp.Inbound.Store.default_dir(), quota_dir]) do
      # No agent's password is kept any more: an earlier file of them goes.
      :ok = AtMcp.Spaces.AgentPasswords.remove_kept()

      case with(:ok <- spaces_node(), do: start_runtime()) do
        {:ok, pid} ->
          {:ok, pid, dirs}

        error ->
          Enum.each(dirs, &AtMcp.StateLock.release/1)
          error
      end
    end
  end

  @doc false
  # On a network with Spaces, with the helper on and built, a node to run it
  # on is checked before anything starts: without it, groups, notes, the
  # inbox and every account with a login key would fail one by one later
  # (#429). A build without the helper, or AT_MCP_SPACES=false, runs with
  # Spaces off, as before.
  def spaces_node(
        check \\ &AtMcp.Spaces.Helper.node_check/0,
        built? \\ &AtMcp.Spaces.Helper.script?/0
      ) do
    with true <- Application.get_env(:at_mcp, :node_preflight, true),
         true <- AtMcp.Network.spaces() != nil,
         true <- Application.get_env(:at_mcp, :spaces_enabled, true),
         true <- built?.(),
         {:error, reason} <- check.() do
      said = AtMcp.Spaces.Helper.needs_node(reason, true, "Nothing was started.")
      Logger.error(said)
      IO.puts(:stderr, said)
      {:error, {:spaces_needs_node, said}}
    else
      _ -> :ok
    end
  end

  @impl true
  def stop(dirs) do
    Enum.each(dirs, &AtMcp.StateLock.release/1)
    :ok
  end

  # Operator HTTP is opt-in: an installation that was never told a port does not
  # open one. Loopback only, as the MCP endpoints are.
  defp control_children(nil), do: []

  defp control_children(port) when is_integer(port) do
    [
      Plug.Cowboy.child_spec(
        scheme: :http,
        plug: AtMcp.Control,
        options: [port: port, ip: {127, 0, 0, 1}, ref: :at_mcp_control_http]
      )
    ]
  end

  # One MCP endpoint for every identity. Which identity a request reaches is
  # decided by the grant it presents, so there is nothing per-account to bind
  # and nothing to start per account. Opt out with `start_mcp: false`, which is
  # what the single-account stdio launcher does.
  defp mcp_children do
    if Application.get_env(:at_mcp, :start_mcp, true) do
      port = Application.get_env(:at_mcp, :mcp_port, 4400)

      [
        Plug.Cowboy.child_spec(
          scheme: :http,
          plug: {AtMcp.MCP.HTTP, port: port},
          options: [
            port: port,
            ip: {127, 0, 0, 1},
            ref: :at_mcp_http,
            protocol_options: AtMcp.MCP.HTTP.protocol_options()
          ]
        )
      ]
    else
      []
    end
  end

  defp start_runtime do
    children =
      [
        # Owns the table proto_rune counts requests in: before anything asks.
        AtMcp.RequestCounts,
        {Registry, keys: :unique, name: AtMcp.Identity.Registry},
        {Registry, keys: :duplicate, name: AtMcp.Listen.Registry},
        # Which account call a server notice reaches (AtMcp.ServerNotices).
        AtMcp.ServerNotices,
        # What wakes an agent is handed to AtMcp.Wake, and kept there, before
        # the store records it as accepted.
        {AtMcp.Inbound.Store, [hand_off: &AtMcp.Wake.hand_off/1, bind: &AtMcp.Wake.binding/1]},
        # Wakes an account's agent when a notification needs it: before the
        # identities whose notifications it hears.
        {AtMcp.Wake, [pending_path: :default, hand_off: true]},
        # The Spaces helper, before the identities whose OAuth sessions it holds.
        {AtMcp.Spaces.Helper, []},
        {AtMcp.WriteQuota, Application.get_env(:at_mcp, :write_quota, [])},
        # Each server's last DPoP nonce, for the next proof to it.
        AtMcp.DPoPNonces,
        # Which labelers each account's reads ask the AppView for.
        AtMcp.AcceptLabelers,
        # Each account's saved settings for a new post's gates, kept briefly.
        AtMcp.PostDefaults,
        AtMcp.RecentReplies,
        AtMcp.MCP.GrantAttempts,
        # Agent routes a fresh sign-in wasn't granted, held off for a while.
        AtMcp.Spaces.RouteHold,
        AtMcp.Spaces.Previews,
        AtMcp.Spaces.Hearing,
        # What each account's own host showed of Spaces (marks, not a hint).
        AtMcp.Spaces.Host,
        # Each group's host, from its DID document, cached by the group's DID.
        AtMcp.Spaces.GroupHosts,
        # Why each account last failed to start, for reload and account_unavailable.
        AtMcp.Accounts.Unavailable,
        # Shared Jetstream inbound ears — N identities track DIDs onto this one WS.
        {AtMcp.Inbound, name: AtMcp.Inbound, receivers: :deliver},
        # N identities (Effects + Listen + optional MCP) — never communal login.
        {AtMcp.Identities, []},
        {Task.Supervisor, name: AtMcp.Accounts.TaskSupervisor},
        {AtMcp.Accounts, []},
        # The town AppView's inbox tokens, while the accounts run.
        {AtMcp.Spaces.InboxTokens, []}
      ] ++
        mcp_children() ++ control_children(Application.get_env(:at_mcp, :control_port))

    opts = [strategy: :one_for_one, name: AtMcp.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        result =
          with :ok <- AtMcp.Identities.boot_from_env!(),
               :ok <- AtMcp.Accounts.await_initialization() do
            if AtMcp.Identities.boot_from_env?(),
              do: AtMcp.Deliver.HTTPBridge.maybe_attach_from_env!(),
              else: :ok
          end

        case result do
          :ok ->
            {:ok, pid}

          :skipped ->
            {:ok, pid}

          {:error, reason} ->
            Logger.error("AtMcp startup failed: #{inspect(reason)}")

            # Fail-closed: tear down half-boot (e.g. eaddrinuse MCP + empty Identities).
            _ = Supervisor.stop(pid, :normal, 5_000)
            {:error, reason}
        end

      other ->
        other
    end
  end
end
