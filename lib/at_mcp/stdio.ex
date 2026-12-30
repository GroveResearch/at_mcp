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
    {key_service, opts} = Keyword.pop(opts, :key_service)
    opts = Keyword.put(opts, :service, opts[:service] || key_service)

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

  # With its login key when it has one. An app password the client's
  # configuration still holds is the way back: a key this machine can't use
  # (no Spaces helper, or replaced elsewhere since) doesn't cost an account
  # the sign-in it had.
  defp start_account!(opts) do
    # The password's sign-in is held to the saved account too: the handle
    # named it a moment ago (`saved_key/4`).
    {key, without_key} = Keyword.split(opts, [:key_file])

    cond do
      key == [] ->
        started!(AtMcp.Identities.start_identity(opts))

      opts[:password] == nil ->
        started!(AtMcp.Identities.start_identity(opts))

      true ->
        case AtMcp.Identities.start_identity(Keyword.delete(opts, :password)) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            why = why_not(reason)

            if key_unusable?(reason) do
              IO.puts(
                :stderr,
                "AtMcp couldn't sign this account in with its saved login key (#{why}), so it uses AT_MCP_APP_PASSWORD. Groups and notes don't work with an app password. #{replaced_key()}"
              )

              started!(AtMcp.Identities.start_identity(without_key))
            else
              fail(
                "AtMcp couldn't sign this account in with its saved login key now (#{why}). The key may be fine, so AT_MCP_APP_PASSWORD wasn't used instead. Restart the client in a few minutes."
              )
            end
        end
    end
  end

  # Another installation's own-key may be what replaced it, and doing the same
  # here would only cut that one off.
  defp replaced_key,
    do:
      "If its key was replaced, the new one is on the machine that replaced it, and an account has one key at a time. If nothing uses that key any more, run at_mcp-accounts own-key NAME --replace-key here."

  @doc false
  # Whether a failed key sign-in says the key can't be used here: its server
  # refused it, or the Spaces helper it signs in through can't run. A server
  # that didn't answer says nothing about the key, and the helper calls that
  # `authorize_failed` with no 4xx (its oauth.ts). Nor does an agent that may
  # not act now: its app password may not either.
  def key_unusable?({:authentication_failed, %AtMcp.Effects.Failure{} = failure}) do
    detail = failure.detail

    case if(is_atom(detail) or is_binary(detail), do: to_string(detail)) do
      "authorize_failed" -> failure.status in 400..499
      "spaces_helper_timeout" -> false
      "AgentAuthorizationOff" -> false
      "spaces_helper" <> _ -> true
      _ -> failure.kind in [:refused, :auth_refused]
    end
  end

  def key_unusable?(_reason), do: false

  defp why_not({:authentication_failed, %AtMcp.Effects.Failure{message: m}})
       when is_binary(m) and m != "",
       do: String.trim_trailing(m, ".")

  defp why_not({:authentication_failed, %AtMcp.Effects.Failure{detail: detail}})
       when is_atom(detail) and not is_nil(detail),
       do: Atom.to_string(detail)

  defp why_not(_reason), do: "its server gave no clear answer"

  defp started!(result) do
    case result do
      {:ok, _} ->
        :ok

      # Waiting for its principal's endorsement (AccountPendingApproval), or
      # a permission's lexicon the PDS can't resolve: the account's own line
      # says what changes it.
      {:error, {:authentication_failed, %AtMcp.Effects.Failure{detail: detail, message: m}}}
      when detail in [
             "pending_approval",
             :scope_lexicon_missing
           ] and
             is_binary(m) ->
        fail(m)

      {:error, {:authentication_failed, _}} ->
        fail(
          "AtMcp could not log into this account. Check AT_MCP_HANDLE, AT_MCP_APP_PASSWORD, and AT_MCP_SERVICE, then reconnect the client. An account that signs in with a login key needs no AT_MCP_APP_PASSWORD. #{replaced_key()}"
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
  # Its login key, when `at_mcp-accounts own-key` gave it one, comes from the
  # accounts file, found by the account's handle, so the client's
  # configuration needs no secret and no change.
  defp account_options! do
    account = Application.get_env(:at_mcp, :env_accounts, [])[:default] || []
    handle = required!(account, :handle, "AT_MCP_HANDLE")
    key = saved_key(handle, account[:service])

    unless account[:password] || match?({:ok, _}, key), do: no_credential(key)

    [
      id: "stdio",
      handle: handle,
      password: account[:password],
      service: account[:service],
      listen_enabled: false,
      notifications_enabled: false,
      write_quota: AtMcp.WriteQuota
    ] ++ key_options(key)
  end

  defp key_options({:ok, saved}),
    do: [key_file: saved["key_file"], expected_did: saved["did"], key_service: saved["service"]]

  # Only with an app password too: without one, `no_credential/1` says it.
  defp key_options({:error, {:handle_moved, id}}) do
    IO.puts(
      :stderr,
      "AT_MCP_HANDLE now names another account than the one saved here as #{id}, so that one's login key wasn't used."
    )

    []
  end

  defp key_options(_none), do: []

  @doc false
  # The saved account with this handle and a login key, on the service the
  # client named, if it named one. A handle can pass to another account after
  # it was saved here, so one that now names another DID isn't this key's. A
  # handle that can't be looked up now leaves the saved account standing.
  def saved_key(
        handle,
        service,
        path \\ AtMcp.AccountConfig.path(),
        resolve \\ &AtMcp.Network.Detect.resolve_did/1
      ) do
    with {:ok, accounts} <- AtMcp.AccountConfig.load(path) do
      case Enum.find(accounts, fn saved ->
             is_binary(saved["key_file"]) and same_handle?(saved["handle"], handle) and
               (service == nil or same_service?(saved["service"], service))
           end) do
        nil ->
          {:error, :no_key}

        %{"did" => did} = saved ->
          case resolve.(plain(handle)) do
            {:ok, other} when other != did -> {:error, {:handle_moved, saved["id"]}}
            _ -> {:ok, saved}
          end
      end
    end
  end

  defp same_handle?(a, b), do: plain(a) == plain(b)
  defp plain(handle), do: handle |> to_string() |> String.trim_leading("@") |> String.downcase()

  defp same_service?(a, b),
    do: String.trim_trailing(to_string(a), "/") == String.trim_trailing(to_string(b), "/")

  defp no_credential({:error, :no_key}) do
    fail(
      "AtMcp requires AT_MCP_APP_PASSWORD, or a login key saved here for AT_MCP_HANDLE. For a Delvetown account, make the key once with at_mcp-accounts own-key NAME --handle HANDLE. Otherwise set AT_MCP_APP_PASSWORD in the MCP client's environment or AT_MCP_STDIO_ENV_FILE."
    )
  end

  defp no_credential({:error, {:handle_moved, id}}) do
    fail(
      "AT_MCP_HANDLE now names another account than the one saved here as #{id}, so its login key wasn't used. If the account changed its handle, put the new one in AT_MCP_HANDLE and save it with at_mcp-accounts update #{id} --handle HANDLE. For the other account, make its own key with at_mcp-accounts own-key NAME --handle HANDLE."
    )
  end

  defp no_credential({:error, _unreadable}) do
    fail(
      "AtMcp has no AT_MCP_APP_PASSWORD, and couldn't read the accounts file (#{AtMcp.AccountConfig.path()}) to look for this account's login key. Check that your user owns the file and that it is readable by you alone."
    )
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
