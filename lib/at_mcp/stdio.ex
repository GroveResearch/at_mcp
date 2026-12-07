defmodule AtMcp.Stdio do
  @moduledoc "Client-launched MCP process for one account, using the standard streams."

  def run do
    # Release eval does not start AtMcp. Redirect diagnostics before starting any
    # dependency; stdout belongs exclusively to the MCP transport.
    {:ok, log_config} = :logger.get_handler_config(:default)
    :ok = :logger.remove_handler(:default)

    :ok =
      :logger.add_handler(
        :default,
        :logger_std_h,
        log_config |> Map.drop([:id, :module]) |> put_in([:config, :type], :standard_error)
      )

    Process.flag(:trap_exit, true)
    # Startup failures can contain backend responses or supervisor arguments.
    # Report the known failing stage ourselves, without exposing those terms.
    Logger.configure(level: :none)

    opts = account_options!()

    # Its one account's network, unless AT_MCP_NETWORK sets it, before the
    # state folder below (named with the network's default PDS) or anything
    # else reads it (AtMcp.Network.Detect).
    account = %{"handle" => opts[:handle], "service" => opts[:service]}

    case AtMcp.Network.Detect.ensure([account]) do
      :ok -> :ok
      {:error, message} -> fail(message <> " Nothing was started.")
    end

    # Without AT_MCP_SERVICE it signs in at its network's own PDS
    # (pds.delve.town, or bsky.social for Bluesky's hosts), not the sign-in
    # library's bsky.social for every network.
    opts = default_service(opts)

    Application.put_env(:at_mcp, :boot_from_env, false)
    Application.put_env(:at_mcp, :start_mcp, false)
    Application.put_env(:at_mcp, :jetstream_enabled, false)
    Application.put_env(:at_mcp, :notifications_enabled, false)
    Application.put_env(:at_mcp, :inbound_state_dir, state_dir(opts))

    # Its AppView (AtMcp.Network.AppView), once its own state folder, where
    # what its PDS was found to be is kept, is set.
    case AtMcp.Network.AppView.ensure([account]) do
      :ok -> :ok
      {:error, message} -> fail(message <> " Nothing was started.")
    end

    start_runtime!()
    start_account!(opts)

    case AtMcp.MCP.Server.start_link(
           transport: :stdio,
           effects: AtMcp.Identity.effects_name("stdio")
         ) do
      {:ok, server} ->
        # ExMCP suppresses logs for generic stdio launchers. This launcher has
        # already assigned diagnostics to stderr, so retain ordinary diagnostics.
        Logger.configure(level: :info)

        receive do
          {:EXIT, ^server, :normal} ->
            Application.stop(:at_mcp)
            :ok

          {:EXIT, ^server, _reason} ->
            fail("AtMcp MCP transport stopped unexpectedly.")
        end

      _ ->
        fail(
          "AtMcp could not start its MCP transport. Restart the client and check the installed release."
        )
    end
  end

  defp start_runtime! do
    case Application.ensure_all_started(:at_mcp) do
      {:ok, _} ->
        :ok

      {:error, {:at_mcp, {reason, {AtMcp.Application, :start, _}}}} ->
        runtime_failure(reason)

      {:error, {:at_mcp, reason}} ->
        runtime_failure(reason)

      {:error, {dependency, _}} when is_atom(dependency) ->
        fail(
          "AtMcp dependency #{dependency} could not start. Check the installed release and run AtMcp as an ordinary user."
        )

      _ ->
        fail("AtMcp could not start its runtime. Check the installed release.")
    end
  end

  defp runtime_failure(reason)
       when reason in [:state_directory_in_use, :state_runtime_already_running],
       do:
         fail(
           "at_mcp could not start because another at_mcp process is already running for this account and has locked its state directory. Close the MCP client that started the other process. To use the account from several clients at once, run at_mcp as a long-running service instead, as described in the README section \"Using an account from several clients\"."
         )

  defp runtime_failure(:state_directory_unavailable),
    do:
      fail(
        "AtMcp cannot access its state directory. Check AT_MCP_STATE_DIR, its parent directory, and your file permissions."
      )

  defp runtime_failure({:shutdown, {:failed_to_start_child, owner, reason}})
       when owner in [AtMcp.Inbound.Store, AtMcp.WriteQuota] do
    case reason do
      {%File.Error{}, _stack} ->
        fail(
          "AtMcp cannot read its saved state. Check the state directory and your file permissions; preserve the existing files."
        )

      _ ->
        fail(
          "AtMcp could not load its saved state. Preserve the files and restore a known-good backup; do not delete or reset state to bypass this failure."
        )
    end
  end

  defp runtime_failure(_),
    do:
      fail(
        "AtMcp could not start its account runtime. Check the installed release and state directory."
      )

  defp start_account!(opts) do
    case AtMcp.Identities.start_identity(opts) do
      {:ok, _} ->
        :ok

      # Waiting for its principal, lapsed, or a permission's lexicon the PDS
      # can't resolve: the account's own line says what changes it.
      {:error, {:authentication_failed, %AtMcp.Effects.Failure{detail: detail, message: m}}}
      when detail in [
             "pending_approval",
             "join_lapsed",
             "join_account_gone",
             :scope_lexicon_missing
           ] and
             is_binary(m) ->
        fail(m)

      {:error, {:authentication_failed, _}} ->
        fail(
          "AtMcp could not log into this account. Check AT_MCP_HANDLE, AT_MCP_APP_PASSWORD, and AT_MCP_SERVICE, then reconnect the client."
        )

      {:error, :account_disconnected} ->
        fail(
          "This AtMcp account is disconnected. Reconnect it through the host that manages the account."
        )

      _ ->
        fail(
          "AtMcp could not start this account. Check its configuration and restart the client."
        )
    end
  end

  # The account comes from the environment, which config/runtime.exs reads.
  defp account_options! do
    account = Application.get_env(:at_mcp, :env_accounts, [])[:default] || []

    [
      id: "stdio",
      handle: required!(account, :handle, "AT_MCP_HANDLE"),
      password: required!(account, :password, "AT_MCP_APP_PASSWORD"),
      service: account[:service],
      listen_enabled: false,
      notifications_enabled: false,
      write_quota: AtMcp.WriteQuota
    ]
  end

  @doc false
  def default_service(opts),
    do: Keyword.put(opts, :service, opts[:service] || AtMcp.Network.default_service())

  defp required!(account, key, name) do
    account[key] ||
      fail(
        "AtMcp requires #{name}. Set it in the MCP client's environment or AT_MCP_STDIO_ENV_FILE."
      )
  end

  defp state_dir(opts) do
    case Application.get_env(:at_mcp, :inbound_state_dir) do
      dir when is_binary(dir) ->
        Path.expand(dir)

      nil ->
        key =
          :crypto.hash(:sha256, [
            opts[:service] || AtMcp.Network.default_service(),
            "\n",
            opts[:handle]
          ])

        AtMcp.Inbound.Store.default_state_path(["stdio", Base.encode16(key, case: :lower)])
    end
  end

  defp fail(message) do
    IO.puts(:stderr, message)
    System.halt(1)
  end
end
