defmodule AtMcp.AccountSetup do
  @moduledoc "Named account setup for a release, without starting a second account runtime."

  alias AtMcp.AccountConfig

  @switches [
    file: :string,
    handle: :string,
    service: :string,
    scope: :string,
    format: :string,
    tools: :string,
    expires_in: :integer,
    password_stdin: :boolean,
    did: :string,
    key_file: :string,
    did_key: :string,
    principal: :string,
    cancel: :boolean,
    force: :boolean,
    name: :string,
    wait_minutes: :integer,
    transport: :string,
    url: :string,
    token_file: :string,
    secret_file: :string,
    command: :string,
    disable: :boolean,
    limit: :integer,
    window_seconds: :integer,
    default: :boolean,
    remove_reader: :boolean,
    wake: :string,
    show_secret: :boolean,
    begin: :boolean,
    finish: :boolean,
    address_stdin: :boolean,
    code: :string,
    code_stdin: :boolean,
    note: :string,
    resume: :boolean,
    retire_password: :boolean,
    replace_key: :boolean,
    keep_app_passwords: :boolean,
    delete: :boolean,
    yes: :boolean
  ]

  # Asked for, the usage is an answer, not an error.
  def main(args) when args in [["--help"], ["-h"], ["help"]] do
    IO.puts(message(:usage))
  end

  def main(args), do: main(args, :no_terminal)

  # The status that tells `bin/at_mcp-accounts` that the command got as far as
  # its password, which the script then asks for at the terminal.
  @needs_password 75

  @doc false
  # `:terminal` when `bin/at_mcp-accounts` can ask for a password: a command
  # that needs one ends with `@needs_password`, having changed nothing, and the
  # script runs it again with the password on standard input.
  def main(args, asks) do
    # Backend diagnostics can contain credentials or response bodies. This
    # command reports bounded errors and never starts AtMcp's service tree.
    Logger.configure(level: :none)
    {:ok, _} = Application.ensure_all_started(:proto_rune)

    case execute(args) do
      {:error, :no_hidden_prompt} when asks == :terminal ->
        System.halt(@needs_password)

      {:ok, result} ->
        IO.puts(Jason.encode!(result, pretty: true))

      {:error, reason} ->
        IO.puts(:stderr, "AtMcp account setup: #{message(reason)}")
        System.halt(1)
    end
  end

  # `revoke`'s argument is a grant id, taken as it is even when it begins
  # with `-` (as an id may: it is base64url), so OptionParser never reads it
  # as a switch. `revoke -- ID` is accepted too. The word `revoke` counts as
  # the command only where it isn't another switch's value.
  defp revoke_argument(args) do
    valued =
      for {name, type} <- @switches,
          type != :boolean,
          do: "--" <> String.replace(Atom.to_string(name), "_", "-")

    index =
      args
      |> Enum.with_index()
      |> Enum.find_value(fn {arg, i} ->
        if arg == "revoke" and (i == 0 or Enum.at(args, i - 1) not in valued), do: i
      end)

    case index && Enum.drop(args, index + 1) do
      ["--", id | rest] -> {Enum.take(args, index + 1) ++ rest, id}
      [id | rest] when id != "--" -> {Enum.take(args, index + 1) ++ rest, id}
      _ -> {args, nil}
    end
  end

  @doc false
  def execute(args, dependencies \\ []) do
    # `revoke ID` with the id taken as it is, only when that is exactly what
    # the rest parses to; anything else is parsed as it always was.
    {rest, grant_id} = revoke_argument(args)

    case grant_id && OptionParser.parse(rest, strict: @switches) do
      {opts, ["revoke"], []} -> dispatch(["revoke", grant_id], opts, dependencies)
      _ -> execute_parsed(args, dependencies)
    end
  rescue
    _ -> {:error, :setup_failed}
  catch
    :exit, _ -> {:error, :setup_failed}
  end

  defp execute_parsed(args, dependencies) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, command, []} ->
        with :ok <- cli_network(command, opts, dependencies),
             do: dispatch(command, opts, dependencies)

      _ ->
        {:error, :usage}
    end
  end

  defp dispatch(["list"], opts, _) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)) do
      {:ok, %{accounts: Enum.map(accounts, &listed/1)}}
    end
  end

  # A grant's token exists only at the moment it is issued, so generating a
  # connection issues a new credential every time it is run. `revoke` removes
  # the ones nobody holds.
  defp dispatch(["connection", id], opts, dependencies) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, account} <- find(accounts, id) do
      connection(account, opts, dependencies)
    end
  end

  defp dispatch(["grants"], opts, _) do
    with {:ok, grants} <- AtMcp.Grants.list(path: grants_path(opts)) do
      {:ok, %{grants: grants, file: grants_path(opts)}}
    end
  end

  defp dispatch(["revoke", grant_id], opts, _) do
    with :ok <- AtMcp.Grants.revoke_id(grant_id, path: grants_path(opts)) do
      {:ok,
       %{
         grant: grant_id,
         revoked: true,
         next: "Takes effect on the next request; the service is not restarted."
       }}
    end
  end

  defp dispatch(["delivery", id], opts, _) do
    delivery =
      case {opts[:disable], opts[:url], opts[:token_file]} do
        {true, nil, nil} ->
          {:ok, nil}

        {disabled, url, token_file}
        when disabled in [nil, false] and is_binary(url) and is_binary(token_file) ->
          {:ok, %{"url" => url, "token_file" => token_file}}

        _ ->
          {:error, :usage}
      end

    with {:ok, destination} <- delivery,
         {:ok, account} <- AccountConfig.set_delivery(path(opts), id, destination) do
      {:ok, %{account: public(account), next: reload_message()}}
    end
  end

  # How the account's agent is woken: a command, a signed POST, or not at all
  # (--disable, whatever the installation's).
  defp dispatch(["wake", id], opts, _) do
    wake =
      case {opts[:disable], opts[:command], opts[:url], opts[:secret_file]} do
        {true, nil, nil, nil} ->
          {:ok, nil}

        {disabled, command, nil, nil} when disabled in [nil, false] and is_binary(command) ->
          {:ok, %{"command" => command}}

        {disabled, nil, url, file}
        when disabled in [nil, false] and is_binary(url) and is_binary(file) ->
          {:ok, %{"url" => url, "secret_file" => Path.expand(file)}}

        _ ->
          {:error, :usage}
      end

    with {:ok, wake} <- wake,
         {:ok, account} <- AccountConfig.set_wake(path(opts), id, wake) do
      # Read at each wake: nothing to reload.
      {:ok,
       %{
         account: public(account),
         wake: wake_said(wake),
         next: "Takes effect at the account's next wake."
       }}
    end
  end

  # Saving replaces the account's whole write limit: a field not given is the
  # service's again, so the file says everything the command was told.
  defp dispatch(["write-quota", id], opts, _) do
    quota =
      case {opts[:default], opts[:limit], opts[:window_seconds]} do
        {true, nil, nil} ->
          {:ok, nil}

        {default, limit, seconds}
        when default in [nil, false] and (is_integer(limit) or is_integer(seconds)) ->
          {:ok,
           %{"limit" => limit, "window_seconds" => seconds}
           |> Map.reject(fn {_, value} -> is_nil(value) end)}

        _ ->
          {:error, :usage}
      end

    with {:ok, quota} <- quota,
         {:ok, account} <- AccountConfig.set_write_quota(path(opts), id, quota) do
      {:ok,
       %{
         account: public(account),
         write_quota: Map.get(account, "write_quota"),
         next:
           reload_message() <>
             " Where write_quota is null or leaves a field out, the service's AT_MCP_WRITE_LIMIT and AT_MCP_WRITE_WINDOW_SECONDS apply."
       }}
    end
  end

  defp dispatch(["add", id], opts, dependencies) do
    with handle when is_binary(handle) and handle != "" <- opts[:handle],
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         false <- Enum.any?(accounts, &(&1["id"] == id)),
         {:ok, service} <- add_service(id, opts, handle, accounts, dependencies),
         :ok <- node_ready(dependencies, {:spaces, AtMcp.Network.hosted_on(service)}),
         {:ok, password} <- password(opts, dependencies) do
      case save_verified(path(opts), id, handle, password, service, dependencies) do
        {:ok, saved} ->
          {:ok,
           %{
             account: public(saved),
             file: path(opts),
             next:
               reload_message() <>
                 " If no service runs on this file yet, start it with AT_MCP_ACCOUNTS_FILE set to it. Then use the connection command."
           }}

        {:error, reason} ->
          {:error, reason}
      end
    else
      true -> {:error, :duplicate_id}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # An account with a login key and no app password: an agent this
  # installation keeps a key for in the key folder, under its DID, or one
  # whose key file the operator gives.
  defp dispatch(["add-agent", id], opts, dependencies) do
    with :ok <- node_ready(dependencies, :always),
         "did:" <> _ = did <- opts[:did] || :usage,
         key_file = Path.expand(opts[:key_file] || AtMcp.Spaces.key_path(did)),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         false <- Enum.any?(accounts, &(&1["id"] == id)),
         :ok <-
           unless(Enum.any?(accounts, &(&1["did"] == did)),
             do: :ok,
             else: {:error, :duplicate_did}
           ),
         :ok <- key_file_present(key_file),
         {:ok, verified} <- key_login(did, key_file, dependencies),
         account = %{
           "id" => id,
           "handle" => opts[:handle] || verified.handle || did,
           "did" => did,
           "service" => opts[:service] || verified.service,
           "key_file" => key_file
         },
         :ok <- AccountConfig.validate(account),
         {:ok, saved} <- AccountConfig.add(path(opts), account) do
      {:ok,
       %{account: public(saved), file: path(opts), key_file: key_file, next: reload_message()}
       |> Map.merge(join_key_code(did, key_file))}
    else
      true -> {:error, :duplicate_id}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # An OAuth sign-in a person approves in a browser, for an account with no
  # login key here (one on any host): groups, notes and the invite inbox
  # need one. The link is printed; the person approves at their own PDS and
  # pastes back the address the browser ended on.
  #
  # Split across two processes, for a script that can't hold a prompt open:
  # --begin prints the link and keeps the sign-in's state (its PKCE verifier
  # and DPoP key) 0600 in the state folder for at most 10 minutes; --finish
  # --address-stdin reads the address the browser ended on from standard
  # input, a secret it never prints or keeps, and finishes it.
  defp dispatch(["login", who], opts, dependencies) do
    with :ok <- node_ready(dependencies, :always),
         :ok <- login_mode(opts),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find_account(accounts, who),
         :ok <-
           if(is_binary(current["key_file"]),
             do: {:error, :signs_in_with_key},
             else: :ok
           ) do
      cond do
        opts[:begin] -> begin_login(current, dependencies)
        opts[:finish] -> finish_login(current, opts, dependencies)
        true -> login(current, dependencies)
      end
    end
  end

  # A new agent naming its principal (`AtMcp.Join`): a new login key here, a
  # signup at the PDS naming the principal, and the account saved. The
  # handle is NAME under the PDS's first handle domain, or --handle.
  # `--resume` starts it once the principal has endorsed it, as its PDS says
  # (getAgentState); `--cancel` forgets one whose join still waits.
  # `setup --name NAME` is the same as `setup NAME`.
  defp dispatch(["setup"], opts, dependencies) do
    case opts[:name] do
      name when is_binary(name) -> dispatch(["setup", name], opts, dependencies)
      _ -> {:error, :usage}
    end
  end

  defp dispatch(["setup", id], opts, dependencies) do
    cond do
      opts[:resume] ->
        resume_join(id, opts, dependencies)

      opts[:cancel] ->
        cancel_join(id, opts, dependencies)

      true ->
        sign_up(id, opts, dependencies)
    end
  end

  # Retired with the agent model: a principal no longer enrolls a key it
  # chose for its agent (enrollKey), so the pairing link `repair` printed
  # enrolls nothing. A stopped agent is started with its own key
  # (start_agent); a lost one is replaced with `request-key` and a
  # principal's approval. `repair NAME --cancel` still forgets a pairing an
  # earlier release left waiting here.
  defp dispatch(["repair", id], opts, dependencies) do
    if opts[:cancel],
      do: repair_paired(id, opts, dependencies),
      else: {:error, {:repair_retired, id}}
  end

  # A new login key for an agent that lost its own (`AtMcp.KeyRequest`):
  # presented with no session, approved by someone up its chain with the
  # key code printed here; --resume saves it once it signs in; --cancel
  # forgets it. The Replace key code and its flags are refused.
  defp dispatch(["request-key", id], opts, dependencies) do
    cond do
      # NAME names files in the key folder: checked before any path is made.
      name_valid(id, "given") != :ok ->
        {:error, :invalid_account}

      opts[:code] || opts[:code_stdin] || opts[:principal] ->
        {:error, {:key_request_code_retired, id}}

      opts[:resume] && opts[:cancel] ->
        {:error, :key_request_flags}

      # A key is never asked for with a password: the new key's own proof
      # is the request.
      opts[:password_stdin] ->
        {:error, :key_request_flags}

      opts[:resume] ->
        resume_key_request(id, opts, dependencies)

      opts[:cancel] ->
        cancel_key_request(id)

      true ->
        with_key_request_lock(id, fn -> request_key(id, opts, dependencies) end)
    end
  end

  # Gives an existing account a login key, beside its app password.
  defp dispatch(["key", id], opts, dependencies) do
    with :ok <- node_ready(dependencies, :always),
         key when is_binary(key) <- opts[:key_file] || :usage,
         key_file = Path.expand(key),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find(accounts, id),
         :ok <- key_file_present(key_file),
         {:ok, _verified} <- key_login(current["did"], key_file, dependencies),
         {:ok, saved} <-
           AccountConfig.update(path(opts), id, Map.put(current, "key_file", key_file)) do
      {:ok,
       %{account: public(saved), file: path(opts), key_file: key_file, next: reload_message()}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # The account's root key, for an agent whose account a person made with a
  # password: whoever holds that password gives the agent its own key, once,
  # and from then on the agent owns itself. The password is read here, used
  # for one full sign-in, and never stored. The key is made here, enrolled
  # uncapped (`AtMcp.Spaces.enroll_root_key/2`), replaces
  # any key the account had (its principal's included), and is saved as the
  # key_file of every saved account with its DID.
  defp dispatch(["own-key", id], opts, dependencies) do
    with :ok <- node_ready(dependencies, :always),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- own_key_account(accounts, id, opts, dependencies),
         :ok <- town_server(current["service"]),
         {:ok, password} <-
           password(
             opts,
             dependencies,
             # A real password may begin or end with spaces: only the
             # line's end goes.
             &String.trim_trailing(&1, "\n")
           ),
         {:ok, session} <- own_key_login(current, password, dependencies),
         {:ok, current, new?} <- own_key_identity(current, session, accounts),
         {:ok, enrolled} <-
           pairing(dependencies, fn deps ->
             enroll = Keyword.get(dependencies, :enroll_root_key, &AtMcp.Spaces.enroll_root_key/2)

             enroll.(session,
               helper: deps.helper,
               get_json: Map.get(deps, :state_json, &AtMcp.Join.get_json/1),
               replace_key: opts[:replace_key] == true,
               # The password just typed, in the enrollment itself: the PDS
               # takes a self-enrollment only with it (the production
               # hotfix of 2026-12-08). In memory only, never stored or said.
               password: AtMcp.Secret.new(password),
               accounts_file: path(opts),
               retire_password: opts[:retire_password] == true,
               keep_app_passwords: opts[:keep_app_passwords] == true
             )
           end) do
      signs_in? = match?({:ok, _}, key_login(current["did"], enrolled.key_file, dependencies))

      saved? =
        if new?,
          do:
            match?(
              {:ok, _},
              AccountConfig.add(path(opts), Map.put(current, "key_file", enrolled.key_file))
            ),
          else: is_list(enrolled.saved_as) and id in enrolled.saved_as

      old = current["key_file"]
      moved? = is_binary(old) and old != enrolled.key_file

      # The stored app password removed once the key is saved and signs the
      # account in (as forget-password does): the account signs in with the
      # key, and a stop by its principal ends every app password anyway.
      forgot? =
        saved? and signs_in? and Map.has_key?(current, "password") and
          match?(
            {:ok, _},
            # Only the password: enrollment saved key_file already, and
            # anything else written to the entry meanwhile stays.
            AccountConfig.change(path(opts), id, &{:ok, Map.delete(&1, "password")})
          )

      shown =
        current
        |> then(&if(saved?, do: Map.put(&1, "key_file", enrolled.key_file), else: &1))
        |> then(&if(forgot?, do: Map.delete(&1, "password"), else: &1))

      {:ok,
       %{
         account: public(shown),
         password_forgotten: forgot?,
         key_file: enrolled.key_file,
         key_saved: saved?,
         fingerprint: enrolled.fingerprint,
         enrolled_at: enrolled.enrolled_at,
         signs_in_with_key: signs_in?,
         message:
           "The agent now owns itself: it holds its own root key, made on this machine and kept at key_file, enrolled at its PDS. The key is a root credential, as the account's password is: it signs the agent in and approves its sessions with no browser and no one else." <>
             if(is_binary(old),
               do: " It replaced the key the account had before; that key no longer works.",
               else:
                 if(opts[:replace_key],
                   do: " Any key the account had before no longer works.",
                   else: ""
                 )
             ) <>
             if(opts[:retire_password],
               do:
                 " The account's password is retired: it no longer signs in, so the key is the account's only root." <>
                   if(opts[:keep_app_passwords],
                     do: " Every password session was signed out; the app passwords were kept.",
                     else:
                       " Retiring it also signed out every password and app-password session and deleted the app passwords (--keep-app-passwords keeps them)."
                   ) <>
                   " The account's email can still reset the password; if it is reset, this key stops working. A principal the PDS records can still stop the agent.",
               else:
                 " The password stays a root credential too: whoever holds it can still replace this key, so keep it offline (it wasn't stored here); --retire-password retires it. If the password is changed or reset, this key stops working: run own-key #{id} again with the new password. A principal the PDS records can still stop the agent."
             ) <>
             if(saved?,
               do: "",
               else:
                 " The accounts file wasn't updated: " <>
                   if(new?,
                     do:
                       "at_mcp-accounts add-agent #{id} --did #{AtMcp.Shell.quote(current["did"])} --handle #{AtMcp.Shell.quote(current["handle"])} --key-file #{AtMcp.Shell.quote(enrolled.key_file)} saves it.",
                     else:
                       "at_mcp-accounts key #{id} --key-file #{AtMcp.Shell.quote(enrolled.key_file)} saves it."
                   )
             ) <>
             if(forgot?,
               do:
                 " The app password stored here is removed: the account signs in with its key. Revoke it at its host too, if nothing else uses it.",
               else:
                 if(Map.has_key?(current, "password"),
                   do:
                     " The app password stored here is kept until the key signs in: forget-password #{id} removes it then.",
                   else: ""
                 )
             ) <>
             if(signs_in?,
               do: "",
               else:
                 " It didn't sign in yet here; the running service tries it at its next sign-in."
             ) <>
             if(moved?,
               do:
                 " The old key at #{old} no longer works (the PDS replaced it), and the running service still points at it until it reloads: reload now, then delete that file.",
               else: ""
             ) <>
             if(aside = enrolled[:old_key_file],
               do:
                 " The key file kept here before is now #{aside}. Its key no longer works; delete the file once the account signs in.",
               else: ""
             ),
         next:
           "If your MCP client starts at_mcp itself (at_mcp-stdio), restart the client: at_mcp finds the key by the account's handle, and you can take AT_MCP_APP_PASSWORD out of the client's configuration. If at_mcp runs as a service: #{reload_message()}" <>
             if(opts[:retire_password] && !opts[:keep_app_passwords],
               do: "",
               else:
                 " An app password the account had still works until you delete it in the app's settings; do that once nothing else uses it."
             )
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # The account's stored app password removed, once its login key signs it
  # in now: from then on it signs in with the key alone, its public calls
  # through the key's OAuth session as its Spaces calls already are. Without
  # a key that signs in, removing the password would leave nothing to sign
  # in with, so nothing is changed.
  defp dispatch(["forget-password", id], opts, dependencies) do
    with :ok <- node_ready(dependencies, :always),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find(accounts, id),
         key_file when is_binary(key_file) <- current["key_file"] || {:error, :no_key_to_keep},
         :ok <- key_file_present(key_file),
         {:ok, _verified} <- key_login(current["did"], key_file, dependencies) do
      if Map.has_key?(current, "password") do
        with {:ok, saved} <-
               AccountConfig.update(path(opts), id, Map.delete(current, "password")) do
          {:ok,
           %{
             account: public(saved),
             file: path(opts),
             password_forgotten: true,
             message:
               "The stored app password is removed; the account signs in with its login key alone. Revoke the app password at its host too, if nothing else uses it.",
             next: reload_message()
           }}
        end
      else
        {:ok,
         %{
           account: public(current),
           file: path(opts),
           password_forgotten: false,
           message: "No app password was stored for this account. Nothing was changed."
         }}
      end
    end
  end

  defp dispatch(["update", id], opts, dependencies) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find(accounts, id),
         {:ok, password} <- password(opts, dependencies) do
      candidate = %{
        current
        | "handle" => opts[:handle] || current["handle"],
          "service" => opts[:service] || current["service"],
          "password" => password
      }

      with :ok <- AccountConfig.validate(candidate),
           {:ok, session} <-
             login(candidate["handle"], password, candidate["service"], dependencies),
           :ok <- same_identity(session, current["did"]),
           {:ok, saved} <-
             AccountConfig.update(path(opts), id, %{
               candidate
               | "handle" => Map.get(session, :handle) || candidate["handle"]
             }) do
        {:ok, %{account: public(saved), file: path(opts), next: reload_message()}}
      end
    end
  end

  defp dispatch(["remove", id], opts, dependencies) do
    if opts[:delete] == true,
      do: delete_account(id, opts, dependencies),
      else: remove_saved(id, opts, dependencies, %{})
  end

  # Makes an account a principal: its public PLC rotation key. The private
  # half is never given here.
  # The account's invite inbox: its members, and the town AppView taken off
  # them (`--remove-reader`). Removing it leaves a read grant the account
  # approved, and the tokens at_mcp hands the AppView while it runs.
  defp dispatch(["inbox", id], opts, dependencies) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, account} <- find(accounts, id),
         did when is_binary(did) <- account["did"] || {:error, :not_found} do
      space = "at:space/#{did}/org.atgrp.inbox/self"
      reader = AtMcp.Spaces.town_reader()

      call =
        Keyword.get(dependencies, :inbox_helper, fn method, params ->
          {:ok, helper} = AtMcp.Spaces.Helper.start_link(name: nil)

          try do
            AtMcp.Spaces.Helper.call(method, params, server: helper)
          after
            GenServer.stop(helper)
          end
        end)

      result =
        if opts[:remove_reader] == true,
          do: remove_reader(did, space, reader, call),
          else: call.("space.members.list", %{did: did, space: space})

      case result do
        {:ok, %{"members" => members}} ->
          dids = for m <- members, is_map(m), is_binary(m["did"]), do: m["did"]
          listed? = reader in dids

          {:ok,
           %{
             account: public(account),
             inbox: space,
             members: dids,
             town_reader: reader,
             reader_listed: listed?,
             next:
               cond do
                 opts[:remove_reader] ->
                   "The town AppView is no longer a member of this inbox, and at_mcp doesn't add it back. A read grant the account approved, and the short-lived tokens at_mcp hands the AppView while it runs, are left as they are."

                 listed? ->
                   "The town AppView is listed as a read-only member. To take it off: at_mcp-accounts inbox #{id} --remove-reader"

                 true ->
                   "The town AppView isn't a member of this inbox."
               end
           }}

        {:error, reason} ->
          {:error, {:inbox_unreadable, reason}}
      end
    end
  end

  defp dispatch(["rotation-key", id], opts, _dependencies) do
    with key when is_binary(key) <- opts[:did_key] || :usage,
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find(accounts, id),
         candidate = Map.put(current, "rotation_key", key),
         :ok <- AccountConfig.validate(candidate) |> rotation_key_valid(),
         {:ok, saved} <- AccountConfig.update(path(opts), id, candidate) do
      {:ok,
       %{
         account: public(saved),
         rotation_key: key,
         # at_mcp reads the key from this file each time it creates or takes
         # on an agent (AtMcp.Spaces.principal_rotation_key/1), so there is
         # nothing to reload; a reload would say the account is unchanged.
         next:
           "Saved. It takes effect the next time this account creates or takes on an agent; the running service needs no reload." <>
             " Keep the private half of this key offline: it is what takes an agent's identity back. at_mcp never holds it."
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  defp dispatch(_, _, _), do: {:error, :usage}

  # --- joining: setup --principal or --code, --resume, --cancel ---

  # The key a signup is made with, kept under NAME until the PDS has answered
  # an account for it: a retry with the same NAME asks with the same key, and
  # the PDS answers the same account (same key and handle).
  defp join_key_file(id), do: Path.join(AtMcp.Spaces.keys_dir(), "join-#{id}.json")

  # What the kept key was asked for (principal or an invite, and handle),
  # beside it: a retry asks with the same key, so it must ask the same; one
  # that differs is refused until --cancel moves the key aside.
  defp join_meta_file(id), do: join_key_file(id) <> ".for"

  defp same_signup(id, opts) do
    asked = %{"principal" => opts[:principal], "handle" => opts[:handle]}
    # That it joined with an invite, never the invite: another one may be
    # given where the first was refused.
    asked = if opts[:code], do: Map.put(asked, "invite", true), else: asked
    meta = join_meta_file(id)

    if File.exists?(join_key_file(id)) do
      case File.read(meta) do
        {:ok, body} ->
          case Jason.decode(body) do
            {:ok, ^asked} -> :ok
            {:ok, %{} = was} -> {:error, {:join_retry_differs, id, was}}
            _ -> {:error, {:join_retry_differs, id, %{}}}
          end

        # A key kept by an earlier release, with no record: taken as asked.
        {:error, :enoent} ->
          write_join_meta(meta, asked)

        {:error, _} ->
          {:error, :pairing_state_unreadable}
      end
    else
      write_join_meta(meta, asked)
    end
  end

  defp write_join_meta(meta, asked) do
    with :ok <- File.mkdir_p(Path.dirname(meta)),
         :ok <- File.write(meta, Jason.encode!(asked)),
         :ok <- File.chmod(meta, 0o600) do
      :ok
    else
      _ -> {:error, :pairing_state_unreadable}
    end
  end

  # One signup per NAME at a time: two at once would each make a key at
  # `join-NAME.json`, and the account saved for one could hold the other's.
  defp sign_up(id, opts, dependencies) do
    with {:ok, opts} <- code_from_stdin(opts, dependencies),
         :ok <- joins_with(id, opts),
         do: sign_up_alone(id, opts, dependencies)
  end

  # --code-stdin: the invite as one line of standard input, as
  # --password-stdin reads a password, so it stays out of the process list
  # and the shell's history.
  defp code_from_stdin(opts, dependencies) do
    code = if is_binary(opts[:code]), do: String.trim(opts[:code])

    cond do
      opts[:code_stdin] && code ->
        {:error, :code_given_twice}

      opts[:code_stdin] ->
        read = Keyword.get(dependencies, :code, &read_code/0)

        case read.() do
          line when is_binary(line) ->
            if String.trim(line) == "",
              do: {:error, :code_empty},
              else: {:ok, Keyword.put(opts, :code, String.trim(line))}

          _ ->
            {:error, :code_empty}
        end

      code == "" ->
        {:error, :code_empty}

      code ->
        {:ok, Keyword.put(opts, :code, code)}

      true ->
        {:ok, opts}
    end
  end

  # At a terminal the invite is asked for, so the command doesn't look hung.
  # It shows as it is typed: a command run this way can't hide it.
  defp read_code do
    case :io.getopts() do
      opts when is_list(opts) ->
        if opts[:stdin] == true,
          do: IO.write(:stderr, "Town invite, then Enter (it shows as you type): ")

      _ ->
        :ok
    end

    IO.read(:stdio, :line)
  end

  # An agent joins naming its principal, or with a Town invite and no
  # principal: the PDS takes a plain invite only alone. Checked before
  # anything is made or sent.
  defp joins_with(id, opts) do
    case {opts[:code], opts[:principal]} do
      {nil, nil} ->
        {:error, {:principal_missing, id}}

      {nil, _} ->
        :ok

      {code, principal} ->
        cond do
          AtMcp.Join.old_agent_code?(code) -> {:error, {:old_agent_code, id}}
          principal -> {:error, {:code_and_principal, id}}
          opts[:note] -> {:error, :note_without_principal}
          true -> :ok
        end
    end
  end

  defp sign_up_alone(id, opts, dependencies) do
    lock = join_key_file(id) <> ".lock"

    case AtMcp.NativeLock.flock(lock, wait: false, monitor_owner: false) do
      {:ok, held} ->
        try do
          File.chmod(lock, 0o600)
          sign_up_locked(id, opts, dependencies)
        after
          AtMcp.NativeLock.unflock(held)
        end

      {:error, :eagain} ->
        {:error, :pairing_busy}

      _ ->
        {:error, :pairing_state_unreadable}
    end
  end

  defp sign_up_locked(id, opts, dependencies) do
    pending_key = join_key_file(id)

    with :ok <- node_ready(dependencies, :always),
         :ok <- if(opts[:force], do: {:error, :force_without_cancel}, else: :ok),
         principal = opts[:principal],
         # The connection it ends with, checked before anything is sent.
         {:ok, _} <- scope(opts),
         {:ok, _} <- format(opts),
         {:ok, _} <- tool_set(opts),
         :ok <- setup_wake_valid(opts),
         :ok <-
           if(opts[:transport] in [nil, "http", "stdio"],
             do: :ok,
             else: {:error, :invalid_transport}
           ),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         :ok <- not_saved_yet(accounts, id),
         :ok <- name_valid(id, opts[:handle]),
         service = opts[:service] || AtMcp.Network.default_service(),
         :ok <- same_signup(id, opts),
         {:ok, joined} <-
           pairing(dependencies, fn deps ->
             with {:ok, handle} <-
                    AtMcp.Pairing.signup_handle(
                      %{
                        name: id,
                        handle: opts[:handle],
                        service: service,
                        # A retry: its own account may hold the handle now.
                        resume: File.exists?(pending_key)
                      },
                      deps
                    ) do
               signup = Keyword.get(dependencies, :join_signup, &AtMcp.Join.signup/3)

               signup.(
                 service,
                 %{
                   name: id,
                   handle: handle,
                   principal: principal,
                   code: opts[:code],
                   note: opts[:note],
                   key_file: pending_key
                 },
                 deps
               )
             end
           end),
         key_file = AtMcp.Spaces.key_path(joined.did),
         account = %{
           "id" => id,
           "handle" => joined.handle,
           "did" => joined.did,
           "service" => service,
           "key_file" => key_file
         },
         :ok <- AccountConfig.validate(account),
         {:ok, saved} <-
           install_key(
             pending_key,
             key_file,
             joined.did,
             false,
             fn -> save_paired(path(opts), account) end,
             fn -> saved_with(path(opts), joined.did, key_file) end
           ) do
      # The key is in its place and the account saved: the copy kept for a
      # retry goes, with what it was asked for.
      File.rm(pending_key)
      File.rm(join_meta_file(id))

      # An invite someone made for an agent of theirs still waits for them.
      who = principal || "whoever made the invite"
      waits_for = if(joined.status != "active", do: who)
      finished = finish_setup(saved, opts, dependencies, waits_for)

      %{
        account: public(saved),
        status: joined.status,
        principal: joined.principal,
        expires_at: joined.expires_at,
        fingerprint: joined.fingerprint,
        file: path(opts),
        key_file: key_file,
        message:
          cond do
            joined.status == "active" and is_nil(principal) ->
              no_principal_line(joined.handle, key_file)

            joined.status == "active" ->
              "@#{joined.handle} is in: #{principal} has endorsed it already."

            true ->
              "Asked #{who} to answer for @#{joined.handle}. The account exists, switched off until they endorse it: in the app (their Agents page), or with endorse_agent if they use at_mcp. " <>
                hosted_outside_line() <>
                " " <>
                waiting_line(id, joined.expires_at, joined.fingerprint, used_name?(finished))
          end
      }
      |> Map.merge(finished)
      |> Map.put(:status, joined.status)
      |> then(fn result ->
        # What finish_setup says is left stays; otherwise what comes next is
        # the principal's endorsement.
        cond do
          joined.status == "active" ->
            result

          # Its steps start with the endorsement, and --resume wouldn't
          # start it under this name.
          used_name?(finished) ->
            Map.update!(result, :next, &("Waiting for #{who}. " <> &1))

          true ->
            Map.put(
              result,
              :next,
              "Waiting for #{who}. " <>
                if(Map.has_key?(result, :left),
                  do: AtMcp.AgentState.sentence(result.next) <> " ",
                  else:
                    "Give the agent's MCP client its entry now (mcp_file holds it whole, grant included): until they endorse it, every call says it is waiting. "
                ) <>
                "Once they have, run at_mcp-accounts setup #{id} --resume."
            )
        end
      end)
      |> then(&{:ok, &1})
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # An agent that joined with a Town invite: in, and nobody answers for it.
  # Its key is its only way in until someone does, since only a principal
  # hosted on Delvetown approves a new one.
  defp no_principal_line(handle, key_file),
    do:
      "@#{handle} is in, and may act now. It has no principal: nobody answers for it. To name one later, the agent calls name_principal with their handle, and they endorse it (in the app, or with endorse_agent). Only a principal hosted on Delvetown can approve a new login key for it, so keep a copy of #{key_file} somewhere safe: if that key is lost, so is the account."

  # An endorsement from an account hosted outside Delvetown doesn't let in an
  # agent that is waiting. An agent already in can be endorsed from there, so
  # it joins first. Its first handle stays taken while that join waits.
  defp hosted_outside_line,
    do:
      "If their account is hosted outside Delvetown, their endorsement doesn't let in an agent that is waiting. The way that works then: join with a Town invite and no principal, under another name (setup OTHER_NAME --code-stdin), call name_principal with their handle, and they endorse it with endorse_agent. They can stop the agent, but they can't approve a new login key for it: only a principal hosted on Delvetown can. Keep a copy of its key file even after they endorse it."

  # What is said while a new agent waits: until when, and the key code of
  # the login key it signed up with, which the app may ask its principal for.
  # `used_name?`: the service refuses to run it under this name.
  defp waiting_line(id, expires_at, fingerprint, used_name?) do
    if(is_binary(expires_at), do: "The wait lapses at #{expires_at}. ", else: "") <>
      if(is_binary(fingerprint),
        do:
          "Key code: #{fingerprint}; tell them by another channel: they give it when they endorse it (the app asks for it, and so does endorse_agent's key_code). ",
        else: ""
      ) <>
      "Nothing is signed in or written until then. " <>
      if(used_name?,
        do:
          "Once they endorse it, save it under another name, as `left` says: it can't run as #{id}.",
        else:
          "Once they endorse it, run at_mcp-accounts setup #{id} --resume (or reload), and it starts."
      )
  end

  # The service refused the account for its name, which belonged to another
  # account there (`AtMcp.Accounts.reload/0`): neither a reload nor a restart
  # starts it, so what is left is to save it under another name.
  defp used_name?({:error, {:not_started, %{"reason" => "account_identity_changed"}}}), do: true
  defp used_name?(%{reason: "account_identity_changed"}), do: true
  defp used_name?(_), do: false

  # `waits_for`: who hasn't endorsed the agent yet. Until they have, its key
  # signs nothing in, and add-agent has to sign it in. `connect`: the command
  # that gives its client the access it had.
  defp other_name_steps(account, opts, waits_for, connect) do
    id = account["id"]

    account =
      if(opts[:wake], do: Map.put(account, "wake", %{"command" => opts[:wake]}), else: account)

    [
      waits_for &&
        "wait until #{waits_for} has endorsed @#{AtMcp.Shell.quote(account["handle"])} (at_mcp-accounts setup #{id} --resume#{file_flag(opts)} says whether they have)",
      "at_mcp-accounts remove #{id}#{file_flag(opts)}",
      "at_mcp-accounts add-agent OTHER_NAME --did #{AtMcp.Shell.quote(account["did"])} --handle #{AtMcp.Shell.quote(account["handle"])} --key-file #{AtMcp.Shell.quote(account["key_file"])}#{file_flag(opts)}",
      setting_command("write-quota", account["write_quota"], opts),
      Map.has_key?(account, "delivery") &&
        setting_command("delivery", account["delivery"] || :disable, opts),
      Map.has_key?(account, "wake") &&
        setting_command("wake", account["wake"] || :disable, opts),
      "at_mcp-accounts reload",
      connect
    ]
    |> Enum.filter(&is_binary/1)
  end

  # A setting of the account's own that `remove` drops, as the command that
  # gives it to the new entry.
  defp setting_command(_command, nil, _opts), do: nil

  defp setting_command(command, setting, opts) do
    flags =
      case setting do
        :disable ->
          " --disable"

        %{} ->
          Enum.map_join(Enum.sort(setting), fn {k, v} ->
            " --#{String.replace(k, "_", "-")} #{AtMcp.Shell.quote(to_string(v))}"
          end)
      end

    "at_mcp-accounts #{command} OTHER_NAME#{flags}#{file_flag(opts)}"
  end

  # `connection` for the new name with what the one grant under the old name
  # gives, since a scope left out is `write`. With none, several, one that
  # isn't this account's or has expired, or no way to tell, the operator says
  # it: `--scope SCOPE` as printed is refused.
  defp same_connection_command(%{"id" => id, "did" => did}, opts) do
    with {:ok, grant} <- AtMcp.Grants.only_current(id, did, path: grants_path(opts)),
         {:ok, days} <- grant_days(grant),
         {:ok, transport} <- saved_transport(id, opts) do
      connection_command(
        "OTHER_NAME",
        Keyword.take(opts, [:file]) ++
          [
            transport: transport,
            scope: grant.scope,
            format: grant.format,
            tools: grant.tools,
            expires_in: days
          ]
      )
    else
      _ ->
        connection_command("OTHER_NAME", Keyword.take(opts, [:file]) ++ [scope: "SCOPE"]) <>
          " (use the same scope, tools, format, transport and expiry as before)"
    end
  end

  # How many days the grant was issued for. One that never expires can't be
  # asked for again.
  defp grant_days(%{issued_at: from, expires_at: until})
       when is_binary(from) and is_binary(until) do
    with {:ok, from, _} <- DateTime.from_iso8601(from),
         {:ok, until, _} <- DateTime.from_iso8601(until),
         days when days > 0 <- round(DateTime.diff(until, from) / 86_400),
         do: {:ok, days}
  end

  defp grant_days(_), do: :unknown

  # The transport of the client's entry, as `connection` last wrote it.
  defp saved_transport(id, opts) do
    with {:ok, body} <- File.read(connection_file(%{"id" => id}, opts)),
         {:ok, %{"mcpServers" => servers}} when is_map(servers) <- Jason.decode(body),
         [entry] when is_map(entry) <- Map.values(servers) do
      {:ok, if(Map.has_key?(entry, "command"), do: "stdio")}
    else
      _ -> :unknown
    end
  end

  defp other_name_line(id, steps),
    do:
      "it can't run under the name #{id}, which belonged to another account here. What is left, in order: " <>
        Enum.join(steps, " ; ")

  defp not_saved_yet(accounts, id) do
    if Enum.any?(accounts, &(&1["id"] == id)), do: {:error, :duplicate_id}, else: :ok
  end

  # Whether the agent may act now, as its PDS says it (`AtMcp.Join.state/4`,
  # by keyProof): asked again each time, nothing kept here.
  defp join_state(dependencies, current) do
    state = Keyword.get(dependencies, :join_state, &AtMcp.Join.state/4)

    pairing(dependencies, fn deps ->
      deps =
        if Keyword.has_key?(dependencies, :pairing),
          do: deps,
          else: %{deps | get_json: &AtMcp.Join.get_json/1}

      state.(current["service"], current["did"], current["key_file"], deps)
    end)
  end

  defp resume_join(id, opts, dependencies) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find(accounts, id),
         did = current["did"],
         true <- is_binary(current["key_file"]) || {:error, {:not_joining, id}},
         :ok <- node_ready(dependencies, :always),
         {:ok, answer} <-
           join_state(dependencies, current) |> gone_said(id, current, dependencies) do
      standing = standing(answer, current, dependencies)

      if standing == :in do
        with {:ok, _verified} <- key_login(did, current["key_file"], dependencies) do
          applied = finish_reload(dependencies, id, did)

          steps =
            if(used_name?(applied),
              do: other_name_steps(current, opts, nil, same_connection_command(current, opts))
            )

          {:ok,
           %{
             account: public(current),
             status: "active",
             principals: for(%{"did" => p} <- List.wrap(answer["principals"]), do: p),
             message: in_message(current["handle"], answer, current["key_file"]),
             next:
               case applied do
                 {:ok, _} ->
                   "Done: the service runs it now."

                 {:error, {:not_started, %{"status" => "disconnected"}}} ->
                   "It may act, but the service doesn't run it: it is disconnected there. Start it with #{reconnect_command(id)}."

                 {:error, {:not_started, %{"retried" => true}}} ->
                   "It may act, but the service hasn't started it yet; at_mcp tries it again by itself (see applied_note). at_mcp-accounts status says when it is ready."

                 _ when is_list(steps) ->
                   "It may act, but " <> other_name_line(id, steps)

                 _ ->
                   reload_message()
               end
           }
           |> Map.merge(applied_result(applied))
           |> Map.merge(if(steps, do: %{left: steps}, else: %{}))}
        end
      else
        not_started(standing, id, current, answer)
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  defp not_started(:gone, id, _current, _answer), do: {:error, {:join_gone, id}}

  defp not_started(:lapsed, id, current, answer),
    do:
      {:ok,
       %{
         account: public(current),
         status: "lapsed",
         blocked: nil,
         refusals: List.wrap(answer["refusals"]),
         message:
           "Its wait lapsed: its principal didn't endorse it within 7 days, and the PDS is deleting the account. Forget it here (at_mcp-accounts setup #{id} --cancel), then sign up again.",
         next: "Run at_mcp-accounts setup #{id} --cancel, then sign up again."
       }}

  defp not_started(:unknown, _id, current, answer),
    do:
      {:ok,
       %{
         account: public(current),
         status: "unknown",
         blocked: nil,
         refusals: List.wrap(answer["refusals"]),
         message:
           "Its PDS couldn't say just now whether it is in, so nothing was started. Run the same command again shortly.",
         next: "Run the same command again shortly."
       }}

  defp not_started(:waiting, _id, current, answer) do
    blocked = if is_binary(answer["blocked"]), do: answer["blocked"]

    {:ok,
     %{
       account: public(current),
       status: "waiting",
       blocked: blocked,
       refusals: List.wrap(answer["refusals"]),
       message: AtMcp.AgentState.blocked_line(answer) || not_yet(answer),
       next:
         if(blocked,
           do:
             "Nothing to do here: run the same command again later, and it starts once its PDS has let it in.",
           else:
             if(AtMcp.AgentState.stopped?(answer),
               do: "Run the same command again once the stop is lifted.",
               else: "Run the same command again once its principal has endorsed it."
             )
         )
     }}
  end

  # Where the agent stands, from getAgentState's answer: in, or why not.
  defp standing(answer, current, dependencies) do
    cond do
      resumable?(answer) -> :in
      uncounted?(answer) -> join_standing(join_status(dependencies, current))
      true -> :waiting
    end
  end

  # Whether a waiting agent starts, by the same rule as 0.6.0's check before
  # writes (`AtMcp.AgentState.may_write/1`) while its PDS only observes: an
  # endorsed agent (`agent: true`, so it names a principal) starts unless it
  # is stopped, even where its PDS reports another refusal it doesn't enforce
  # yet (a rotation key that isn't only its host's, or a principal's
  # identity unreadable just after the endorsement). The wait itself,
  # AgentNoPrincipal, never starts it, nor does a refusal its PDS enforces
  # (`town.delve.agentPolicy.enforced`, as `AtMcp.AgentState` reads it).
  # A join that is stuck (`blocked`), or an account its PDS doesn't count as
  # an agent yet (a pending signup answers `agent: false` with `ok: true`):
  # still waiting, and no key login is tried, which the pending account
  # would refuse (#601).
  defp resumable?(%{"blocked" => blocked}) when is_binary(blocked), do: false
  defp resumable?(%{"agent" => false}), do: false
  defp resumable?(%{"ok" => true}), do: true

  defp resumable?(answer) do
    answer["agent"] == true and
      not AtMcp.AgentState.stopped?(answer) and
      not AtMcp.AgentState.enforced?(answer) and
      not Enum.any?(List.wrap(answer["refusals"]), &match?(%{"reason" => "AgentNoPrincipal"}, &1))
  end

  # An agent that joined with a Town invite and names no principal: its PDS
  # doesn't count it as an agent (`agent: false`, `ok: true`), as it doesn't
  # one whose join waits, so where the join stands is asked. Only "active"
  # is in, and only "pendingApproval" waits for a principal; an answer that
  # can't be read, or isn't known here, is said as not known.
  defp uncounted?(%{"agent" => false, "ok" => true} = answer),
    do: not is_binary(answer["blocked"]) and not AtMcp.AgentState.stopped?(answer)

  defp uncounted?(_answer), do: false

  defp join_standing({:ok, "active"}), do: :in
  defp join_standing({:ok, "pendingApproval"}), do: :waiting
  defp join_standing({:ok, "lapsed"}), do: :lapsed
  defp join_standing({:error, :gone}), do: :gone
  defp join_standing(_unread), do: :unknown

  defp in_message(handle, %{"agent" => false}, key_file),
    do:
      "In: @#{handle} may act, and its key signs it in. #{keep_the_key(key_file)} It has no principal; it can name one with name_principal."

  # A principal is optional: an account whose identity names someone who
  # hasn't endorsed it acts all the same, so who has is read from the pairs.
  defp in_message(handle, %{"ok" => true} = answer, key_file) do
    pairs = for %{"pair" => pair} <- List.wrap(answer["principals"]), do: pair

    cond do
      "complete" in pairs ->
        "In: its principal has endorsed @#{handle}, and its PDS says it may act. Its key signs it in."

      "noEndorsement" in pairs ->
        "In: @#{handle} may act, and its key signs it in. #{keep_the_key(key_file)} Its PDS sees no endorsement from the principal it names, so it has no confirmed principal; they agree by endorsing it (in the app, or with endorse_agent). If they just did, it can take up to a minute to show: run this again then."

      true ->
        "In: @#{handle} may act, and its key signs it in. #{keep_the_key(key_file)} Whether its principal has endorsed it couldn't be read now."
    end
  end

  defp in_message(handle, answer, _key_file),
    do:
      "In: its principal has endorsed @#{handle}, and its key signs it in. Its PDS reports what it would refuse it for once it enforces this (" <>
        Enum.map_join(List.wrap(answer["refusals"]), " ", &(&1["message"] || &1["reason"] || "")) <>
        "), but doesn't refuse on that yet, so at_mcp starts it; get_account_context says the same."

  # For an agent with no confirmed principal, as far as is known here. Said
  # again on --resume, since whoever finishes an interrupted setup may not
  # have seen it (#619).
  defp keep_the_key(key_file),
    do:
      "Keep a copy of its key file, #{key_file}, somewhere safe and private: only a principal hosted on Delvetown can approve a new key, so without one, if that key is lost, so is the account. Anyone who has the copy can act as the agent."

  # Why a new agent may not act yet. While its join waits, its PDS names no
  # principal for it (agent-of goes into its identity when the join
  # completes), so AgentNoPrincipal alone is the wait, said as such; any
  # other refusal is the PDS's own sentence.
  defp not_yet(answer) do
    case {List.wrap(answer["refusals"]), answer["agent"]} do
      {[%{"reason" => "AgentNoPrincipal"}], _} ->
        "Not yet: its principal hasn't endorsed it. Until they do, its PDS names no principal for it and it can't act." <>
          " " <> hosted_outside_line()

      {[], false} ->
        "Not yet: its join still waits for its principal's endorsement. Until the join completes, its PDS doesn't count it as an agent, and it can't act." <>
          " " <> hosted_outside_line()

      {refusals, _} ->
        "Not yet: its PDS says it may not act. " <>
          Enum.map_join(refusals, " ", &(&1["message"] || ""))
    end
  end

  # An account the PDS no longer has (a wait that lapsed, and was deleted)
  # can't sign a proof, and its PDS answers InvalidKeyProof, as it does for
  # an account that is there with no live login key. Only getJoinStatus's
  # AccountNotFound says it is gone; anything else is said as not known.
  defp gone_said(
         {:error, %AtMcp.Effects.Failure{detail: "InvalidKeyProof"}} = e,
         id,
         current,
         deps
       ) do
    case join_status(deps, current) do
      {:error, :gone} -> {:error, {:join_gone, id}}
      _ -> e
    end
  end

  defp gone_said(result, _id, _current, _deps), do: result

  # Where the join stands, as the PDS says it (`AtMcp.Join.join_status/3`).
  defp join_status(dependencies, current) do
    status = Keyword.get(dependencies, :join_status, &AtMcp.Join.join_status/3)

    pairing(dependencies, fn deps ->
      deps =
        if Keyword.has_key?(dependencies, :pairing),
          do: deps,
          else: %{deps | get_json: &AtMcp.Join.get_json/1}

      status.(current["service"], current["did"], deps)
    end)
  end

  # Forgets a new agent that hasn't been let in: the entry and its grants.
  # Its key is moved aside, never deleted: the principal may endorse it yet,
  # or has already and has no invite to spend (its PDS then still says that
  # it waits), and an account gone at its PDS may be taken down, which can be
  # lifted. The key is then its only way in.
  defp cancel_join(id, opts, dependencies) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find_or_unsaved(accounts, id),
         true <- is_binary(current["key_file"]) || {:error, {:not_joining, id}},
         # An agent its PDS lets act runs on this key: never taken.
         {:ok, stands} <- not_approved(id, current, dependencies),
         {:ok, _, _} <- take_out(id, opts, false) do
      {key, at} =
        if File.exists?(current["key_file"]) do
          case set_aside(current["key_file"]) do
            {:ok, kept, _record} ->
              {"Its login key was moved to #{kept}.", kept}

            _ ->
              {"Its login key was left at #{current["key_file"]}, since it couldn't be moved.",
               current["key_file"]}
          end
        else
          {"Its login key wasn't found at #{current["key_file"]}, so there was none to move.",
           nil}
        end

      # A key kept for a signup under this NAME that never finished: maybe
      # another agent's than the one saved as NAME.
      other = other_signup_said(take_kept_key(id))

      # Its saved MCP entry holds a grant just revoked: it goes too. The lock
      # files stay: unlinking one another run holds would let a third lock a
      # new file beside it.
      _ = File.rm(connection_file(current, opts))

      {:ok,
       %{
         account: public(current),
         status: "cancelled",
         message:
           "Forgotten here: the account entry, its grants and its saved MCP entry. #{key} " <>
             cancelled_key_said(stands, current, at) <> other,
         next: reload_message()
       }}
    else
      {:error, {:join_key_kept, _, kept, _} = said} ->
        {:ok, %{status: "set_aside", key_file: kept, message: message(said)}}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :usage}
    end
  end

  # What the key of a cancelled join may still be for, and how to use it: `at`
  # is where it is now, nil where there was no file.
  defp cancelled_key_said(:gone, _current, nil),
    do:
      "Its PDS has no such account now: its wait lapsed, or it was deleted or taken down. A takedown can be lifted, and then that key may be its only way in, so keep any copy you have."

  defp cancelled_key_said(_waiting, _current, nil),
    do:
      "If the principal has endorsed the agent, or still does, that key is its only way in, so keep any copy you have. Otherwise the PDS deletes the account when its wait lapses (7 days after it was made)."

  defp cancelled_key_said(:gone, current, at),
    do:
      "Its PDS has no such account now: its wait lapsed, or it was deleted or taken down. A takedown can be lifted, and then this key may be its only way in: #{save_again(current, at)} Delete it only if you're sure the account is gone for good."

  defp cancelled_key_said(_waiting, current, at),
    do:
      "If the principal has endorsed the agent, or still does, this key is its only way in: once it is active, #{save_again(current, at)} Otherwise the PDS deletes the account when its wait lapses (7 days after it was made). Delete the key only once you're sure the account is gone."

  defp save_again(current, at),
    do:
      "at_mcp-accounts add-agent #{current["id"]} --did #{AtMcp.Shell.quote(current["did"])} --key-file #{AtMcp.Shell.quote(at)} saves it here again."

  # A signup whose outcome wasn't known leaves only its kept key
  # (`join-NAME.json`) and no account: --cancel moves that key aside, so the
  # next setup starts with a new one (another principal or handle).
  defp find_or_unsaved(accounts, id) do
    case find(accounts, id) do
      {:ok, _} = found ->
        found

      error ->
        if File.exists?(join_key_file(id)) do
          case take_kept_key(id) do
            {:ok, :none} -> error
            {:ok, {:kept, kept, record?}} -> {:error, {:join_key_kept, id, kept, record?}}
            refused -> refused
          end
        else
          error
        end
    end
  end

  # What the kept key's removal, beside a saved account's, is said as.
  defp other_signup_said({:ok, :none}), do: ""

  defp other_signup_said({:ok, {:kept, kept, _record?}}),
    do:
      " Another key was kept here, for a signup under this name that never finished. It may be an agent's only way in, so it was moved to #{kept}, not deleted."

  defp other_signup_said({:error, _}),
    do:
      " Another key is kept here, for a signup under this name that never finished. It couldn't be moved now (that signup may be running), so it stays where it is; run the same command again to move it."

  # The key kept for a signup whose outcome wasn't known is moved aside,
  # whatever its record says: an account made with an invite is active at
  # once, and one that named a principal is once they endorse it, with this
  # key as its only way in. Under the signup's lock, so a cancel never takes
  # the key of a signup running now.
  defp take_kept_key(id) do
    lock = join_key_file(id) <> ".lock"

    case AtMcp.NativeLock.flock(lock, wait: false, monitor_owner: false) do
      {:ok, held} ->
        try do
          if File.exists?(join_key_file(id)) do
            with {:ok, kept, record?} <- set_aside(join_key_file(id)),
                 do: {:ok, {:kept, kept, record?}}
          else
            # A record alone: the run stopped before its key was made.
            _ = File.rm(join_meta_file(id))
            {:ok, :none}
          end
        after
          AtMcp.NativeLock.unflock(held)
        end

      {:error, :eagain} ->
        {:error, :pairing_busy}

      _ ->
        {:error, :pairing_state_unreadable}
    end
  end

  # Moves a key, and the record beside it if there is one, to a name nothing
  # else uses: `<file>.kept-<time>` and `<file>.kept-<time>.for`. Both or
  # neither. Answers whether there was a record.
  defp set_aside(key_file) do
    stamp = DateTime.utc_now() |> DateTime.to_iso8601(:basic) |> String.replace(".", "-")
    kept = "#{key_file}.kept-#{stamp}"

    with false <- File.exists?(kept),
         :ok <- File.rename(key_file, kept) do
      case File.rename(key_file <> ".for", kept <> ".for") do
        :ok ->
          {:ok, kept, true}

        {:error, :enoent} ->
          {:ok, kept, false}

        _ ->
          _ = File.rename(kept, key_file)
          {:error, {:key_not_set_aside, key_file}}
      end
    else
      _ -> {:error, {:key_not_set_aside, key_file}}
    end
  end

  # The PDS's own word: only a join it says still waits (pendingApproval)
  # or has lapsed is cancelled here, or an account it no longer has
  # (AccountNotFound). Anything else (an agent let in, a stopped one, a
  # person's account given a key, an answer not known now) keeps its key.
  defp not_approved(id, current, dependencies) do
    case join_status(dependencies, current) do
      {:ok, s} when s in ["pendingApproval", "lapsed"] -> {:ok, :waiting}
      {:error, :gone} -> {:ok, :gone}
      {:ok, _} -> {:error, {:join_already_active, id}}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- a new login key presented for approval: request-key NAME ---

  # The new key, kept under NAME until it signs in: the only thing kept.
  # Presenting again presents the same key (the PDS refreshes its 24 hours),
  # as `join-NAME.json` keeps a signup's key for a retry.
  defp key_request_file(id), do: Path.join(AtMcp.Spaces.keys_dir(), "request-key-#{id}.json")

  # A key an earlier release filed (`request-key-NAME.json.did` names the
  # agent it was for): presented or saved only for that agent, and its
  # record then goes, as this release keeps none. For another agent it is
  # refused until --cancel moves it aside.
  #
  # A record with no key beside it (that run made none) binds nothing, and
  # goes.
  defp earlier_key_request(id, did) do
    meta = key_request_file(id) <> ".did"

    cond do
      not File.exists?(meta) ->
        :ok

      not File.exists?(key_request_file(id)) ->
        _ = File.rm(meta)
        :ok

      true ->
        case File.read(meta) do
          {:ok, body} ->
            case String.trim(body) do
              ^did ->
                _ = File.rm(meta)
                :ok

              other ->
                {:error, {:key_request_earlier_for, id, other, did}}
            end

          {:error, _} ->
            {:error, {:key_request_earlier_for, id, "an unknown agent", did}}
        end
    end
  end

  # One request-key run per NAME at a time: two at once would each make a
  # key at the same path, and --resume could save one the other just
  # presented. The lock file stays after a resume or cancel (empty, 0600),
  # as join's does: a run that opened it before an unlink would lock the
  # old file while the next run locked a new one at the same path, and
  # both would go ahead.
  defp with_key_request_lock(id, fun) do
    lock = key_request_file(id) <> ".lock"
    File.mkdir_p(Path.dirname(lock))

    case AtMcp.NativeLock.flock(lock, wait: false, monitor_owner: false) do
      {:ok, held} ->
        try do
          File.chmod(lock, 0o600)
          fun.()
        after
          AtMcp.NativeLock.unflock(held)
        end

      {:error, :eagain} ->
        {:error, {:key_request_busy, id}}

      _ ->
        {:error, {:key_request_lock_failed, lock}}
    end
  end

  defp request_key(id, opts, dependencies) do
    pending = key_request_file(id)

    with :ok <- node_ready(dependencies, :always),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current, _new?} <- repair_target(accounts, id, opts, dependencies),
         :ok <- earlier_key_request(id, current["did"]),
         {:ok, presented} <- present_key(current, pending, dependencies) do
      {:ok,
       %{
         account: public(current),
         status: "pendingApproval",
         key_code: presented.key_code,
         login_key: presented.login_key,
         pending_key_file: pending,
         message:
           "Presented a new login key for @#{current["handle"]}. Key code: #{presented.key_code}. " <>
             "Give it to one of the agent's principals by another channel than this agent: they approve the key with it (in the app, or approve_key), and an approval works only with this code. " <>
             "The new key stays at #{pending} on this machine and signs nothing in until it is approved; the PDS holds it for 24 hours, and running this command again presents the same key for another 24 hours. " <>
             "Approval places and lifts no stop: a stopped agent stays stopped until a principal starts it.",
         next:
           "Send the key code #{presented.key_code}. Once a principal has approved it, run at_mcp-accounts request-key #{id} --resume#{did_flag(current, accounts)}."
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # --did again on --resume only for an agent with no entry here.
  defp did_flag(current, accounts),
    do:
      if(Enum.any?(accounts, &(&1["id"] == current["id"])),
        do: "",
        else: " --did #{AtMcp.Shell.quote(current["did"])}"
      )

  defp present_key(current, pending, dependencies) do
    present = Keyword.get(dependencies, :present_key, &AtMcp.KeyRequest.present/4)

    # With the account's name here, for the command a refusal names.
    pairing(
      dependencies,
      &present.(current["service"], current["did"], pending, Map.put(&1, :name, current["id"]))
    )
  end

  # The new key signs in once approved: then it takes the place of the
  # account's key (as repair's did: over a key it had, in one rename), or is
  # saved as a new entry (--did) or as a keyless entry's first key. Before
  # approval it doesn't sign in, and the PDS says no more than that to an
  # agent.
  defp resume_key_request(id, opts, dependencies) do
    pending = key_request_file(id)

    with_key_request_lock(id, fn ->
      with :ok <- node_ready(dependencies, :always),
           :ok <- if(File.exists?(pending), do: :ok, else: {:error, {:no_key_request, id}}),
           {:ok, accounts} <- AccountConfig.load(path(opts)),
           {:ok, current, new?} <- repair_target(accounts, id, opts, dependencies),
           :ok <- earlier_key_request(id, current["did"]),
           {:ok, did_key} <- pairing(dependencies, &AtMcp.KeyRequest.did_key(pending, &1)) do
        did = current["did"]
        key_code = AtMcp.KeyRequest.key_code(did, did_key)
        check = Keyword.get(dependencies, :key_login, &check_key/2)

        # Stopped or paused, the PDS refuses the sign-in by the key's
        # account: the key is installed, but on which account is asked
        # (getAgentState by a proof as this agent, which only its own key
        # can sign) before it is saved for this one.
        held = fn how ->
          case installed_for?(current, pending, dependencies) do
            :ok -> finish_key_request(opts, current, new?, pending, key_code, how)
            :no -> {:ok, key_request_waiting(id, current, accounts, key_code, pending)}
            {:error, _} = error -> error
          end
        end

        case check.(did, pending) do
          {:ok, %{did: ^did}} ->
            finish_key_request(opts, current, new?, pending, key_code, :signed_in)

          {:ok, _other} ->
            {:error, :account_identity_changed}

          # The helper keeps the PDS's error name in its message only.
          {:error, %AtMcp.Effects.Failure{detail: "key_refused", message: m}}
          when is_binary(m) ->
            if String.contains?(m, "(AgentStopped)"),
              do: held.(:stopped),
              else: {:ok, key_request_waiting(id, current, accounts, key_code, pending)}

          {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} ->
            {:ok, key_request_waiting(id, current, accounts, key_code, pending)}

          # Paused: its principal's account is deactivated.
          {:error, %AtMcp.Effects.Failure{detail: "AgentPaused"}} ->
            held.(:paused)

          {:error, %AtMcp.Effects.Failure{detail: :spaces_unavailable}} ->
            {:error, :spaces_unavailable}

          {:error, %AtMcp.Effects.Failure{} = f} ->
            {:error, f}

          _ ->
            {:error, :key_login_failed}
        end
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :usage}
      end
    end)
  end

  # Whether the key at `pending` is this agent's own login key now: the PDS
  # answers getAgentState for a proof with iss and sub the agent only when
  # the key that signed it is installed on that account.
  defp installed_for?(current, pending, dependencies) do
    state = Keyword.get(dependencies, :agent_state, &AtMcp.Join.state/4)

    did = current["did"]

    case pairing(dependencies, &state.(current["service"], did, pending, &1)) do
      {:ok, %{"did" => ^did}} -> :ok
      {:error, %AtMcp.Effects.Failure{kind: :refused}} -> :no
      {:error, _} = error -> error
      _ -> {:error, :key_login_failed}
    end
  end

  defp key_request_waiting(id, current, accounts, key_code, pending),
    do: %{
      account: public(current),
      status: "pendingApproval",
      key_code: key_code,
      pending_key_file: pending,
      message:
        "Not approved yet: the new key doesn't sign @#{current["handle"]} in. Key code: #{key_code}, which a principal approves it with. The PDS holds a presented key for 24 hours; past that it lapses, and nothing tells the agent so.",
      next:
        "Run the same command again once a principal has approved it. If 24 hours have passed, present it again first: at_mcp-accounts request-key #{id}#{did_flag(current, accounts)} (the same key and key code)."
    }

  defp finish_key_request(opts, current, new?, pending, key_code, how) do
    did = current["did"]
    key_file = current["key_file"] || AtMcp.Spaces.key_path(did)
    # Whether the entry holds an app password now (read again, since one may
    # have been saved while the request waited): the save below removes it.
    had_password? = is_binary(current["password"]) or password_saved?(path(opts), current["id"])

    # As repair's: under the DID's lock, over the account's own key when it
    # has one (the PDS revoked that one when it installed this), never over
    # another file otherwise, and taken back if the save fails.
    with {:ok, saved} <-
           install_key(
             pending,
             key_file,
             did,
             new? == false,
             fn ->
               save_requested_key(path(opts), Map.put(current, "key_file", key_file), new?)
             end,
             # A save refused is that of an earlier run only if the entry
             # already holds this key and no app password.
             fn -> saved_with(path(opts), did, key_file, :no_password) end
           ) do
      File.rm(pending)
      # Saved (or found saved) with no app password: one it held is gone.
      dropped? = had_password?

      {:ok,
       %{
         account: public(saved),
         status: "approved",
         key_file: key_file,
         key_code: key_code,
         message:
           case how do
             :signed_in ->
               "Approved: the new key signs @#{current["handle"]} in, and it is saved as its key_file. The old key no longer works."

             :paused ->
               "Approved and saved as its key_file: this key is @#{current["handle"]}'s and the old one no longer works. The agent is paused (its principal's account is deactivated), so it signs in only once that account is reactivated; nothing else is needed then."

             :stopped ->
               "Approved and saved as its key_file: this key is @#{current["handle"]}'s and the old one no longer works. The agent is stopped (approving a key lifts no stop), so it signs in only once a principal starts it (Start in the app, or start_agent)."
           end <> if(dropped?, do: app_password_dropped(current["handle"]), else: ""),
         app_password_removed: dropped?,
         next: reload_message()
       }}
    end
  end

  # A principal-approved key is the account's way in from now on. A saved
  # app password would outrank it (an account with one signs in with it
  # first), so it leaves the entry in the same write that saves the key.
  defp save_requested_key(file, account, true),
    do: save_repaired(file, Map.delete(account, "password"), true)

  defp save_requested_key(file, account, mode) when mode in [:keyless, false] do
    case AccountConfig.change(file, account["id"], fn
           %{"key_file" => k} when mode == :keyless and is_binary(k) ->
             {:error, :key_added_meanwhile}

           row ->
             {:ok, row |> Map.put("key_file", account["key_file"]) |> Map.delete("password")}
         end) do
      {:ok, _} = saved -> saved
      {:error, reason} -> {:error, {:not_saved_repair, reason}}
    end
  end

  defp app_password_dropped(handle),
    do:
      " The app password saved here for @#{handle} is removed from this installation, which now signs in with the key alone. The PDS ended it already: approving a new key ends every app password of the agent."

  # Forgets the new key here. The PDS may still hold it for up to 24 hours;
  # approved after this, the agent has a key no one holds, and needs
  # another.
  defp cancel_key_request(id) do
    pending = key_request_file(id)

    with_key_request_lock(id, fn ->
      # Moved, not deleted: a principal may have approved it already, and
      # then it is the agent's login key and the old one is gone.
      case File.exists?(pending) && set_aside(pending) do
        {:ok, kept, _record} ->
          # An earlier release's record of the agent it was for stays with it.
          _ = File.rename(pending <> ".did", kept <> ".did")

          {:ok,
           %{
             status: "cancelled",
             key_file: kept,
             message:
               "The new key is set aside, at #{kept}. If a principal has approved it already, it is the agent's login key now: to save it, move it back to #{pending} and run request-key #{id} --resume. Otherwise, don't let anyone approve its key code: the PDS may hold the key for up to 24 hours. Delete it once you're sure it wasn't approved. request-key #{id} presents a new key."
           }}

        false ->
          _ = File.rm(pending <> ".did")
          {:error, {:no_key_request, id}}

        {:error, _} ->
          {:error, {:key_request_not_cancelled, pending}}
      end
    end)
  end

  defp repair_paired(id, opts, dependencies) do
    with :ok <- node_ready(dependencies, :always),
         :ok <- if(opts[:force] && !opts[:cancel], do: {:error, :force_without_cancel}, else: :ok),
         :ok <- if(opts[:cancel], do: :cancel, else: :ok),
         :ok <- wait_valid(opts),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current, new?} <- repair_target(accounts, id, opts, dependencies),
         service = current["service"],
         wanted = %{"kind" => "repair", "did" => current["did"], "service" => service},
         {:ok, pending, resume} <- pending_pairing(id, wanted, dependencies),
         {:ok, paired} <-
           pairing(dependencies, fn deps ->
             AtMcp.Pairing.repair(
               %{
                 did: current["did"],
                 principal: opts[:principal],
                 service: service,
                 key_file: pending["key_file"],
                 resume: resume,
                 scope: AtMcp.Spaces.scope_for(current["did"], service),
                 web_origin: AtMcp.Network.web_origin(),
                 wait_ms: wait_ms(opts),
                 # Cancelled from another terminal while this waits.
                 cancelled?: fn -> AtMcp.Pairing.Pending.cancelled?(id, pending["key_file"]) end,
                 # Each link made under the pairing's lock, and recorded
                 # before it is shown (`AtMcp.Pairing.Pending.link/2`).
                 linking: &AtMcp.Pairing.Pending.link(id, pending["key_file"], &1, &2)
               },
               deps
             )
           end)
           |> unsettled(id, pending["key_file"]),
         key_file = current["key_file"] || AtMcp.Spaces.key_path(current["did"]),
         # As setup's: under the pairing's lock and the DID's, not after a
         # cancel; the new key placed and the account saved before the
         # pairing is forgotten (`install_key/5`).
         {:ok, saved} <-
           AtMcp.Pairing.Pending.commit(id, pending["key_file"], fn ->
             install_key(
               pending["key_file"],
               key_file,
               current["did"],
               new? == false,
               fn -> save_repaired(path(opts), Map.put(current, "key_file", key_file), new?) end,
               fn -> saved_with(path(opts), current["did"], key_file) end
             )
           end)
           |> found_but_cancelled("repair", id, nil, paired.did, pending["key_file"]) do
      {:ok,
       %{
         account: public(saved),
         key_file: key_file,
         fingerprint: paired.fingerprint,
         next:
           "Done; this command exits now. The agent signs in with its new key when the service runs it. " <>
             reload_message() <>
             if(new? == :keyless,
               do:
                 " This key was approved by your principal. If you hold this account's password, run at_mcp-accounts own-key #{id} to replace it with a key under your own root.",
               else: ""
             )
       }}
    else
      :cancel -> cancel_pairing(id, "repair", opts, dependencies)
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # What `connection` prints for an account, and what `setup` ends with.
  # The grant is issued here, so its id is said beside it: a script that
  # connects for one run revokes exactly that grant after
  # (at_mcp-accounts revoke ID), never a guess at the newest.
  defp connection(account, opts, dependencies) do
    with {:ok, scope} <- scope(opts),
         {:ok, format} <- format(opts),
         {:ok, tools} <- tool_set(opts),
         {:ok, issued} <-
           issue_grant(account, dependencies,
             scope: scope,
             format: format,
             tools: tools,
             for: {path(opts), account},
             path: grants_path(opts),
             expires_in_days: lifetime(opts)
           ),
         {:ok, descriptor} <-
           descriptor(account, opts[:transport] || "http", [grant: issued] ++ dependencies)
           |> unless_described(issued, opts) do
      {mcp, kept} = keep_secret(account, descriptor, opts)

      {:ok,
       %{
         account: public(account),
         mcp: mcp,
         grant:
           Map.reject(
             %{
               id: grant_id(issued),
               scope: scope,
               format: format,
               tools: tools,
               expires_in_days: lifetime(opts),
               expires_at: is_map(issued) && issued[:expires_at]
             },
             fn {_, v} -> v in [nil, false] end
           ),
         service_configuration: %{AT_MCP_ACCOUNTS_FILE: path(opts)}
       }
       |> Map.merge(kept)}
    end
  end

  # A grant given by the caller (a test's, or none) is used as it is.
  defp issue_grant(account, dependencies, opts) do
    case Keyword.fetch(dependencies, :grant) do
      {:ok, given} -> {:ok, given}
      :error -> AtMcp.Grants.issue(account["id"], Enum.reject(opts, fn {_, v} -> is_nil(v) end))
    end
  end

  defp grant_id(%{id: id}) when is_binary(id), do: id
  defp grant_id(_), do: nil

  # A connection that couldn't be described (a stdio one outside a release)
  # leaves no grant behind: the one just issued for it is revoked.
  defp unless_described({:ok, _} = described, _issued, _opts), do: described

  defp unless_described(error, issued, opts) do
    with id when is_binary(id) <- grant_id(issued),
         do: AtMcp.Grants.revoke_id(id, path: grants_path(opts))

    error
  end

  # The grant is a credential: it isn't printed (scrollback, CI logs and
  # screenshots keep what a terminal shows). The whole MCP entry, grant and
  # all, goes to a file only this user reads (0600, beside the accounts file,
  # replaced whole), and what is printed carries the file's path in the
  # grant's place. --show-secret prints the grant itself, as asked.
  defp keep_secret(account, descriptor, opts) do
    if opts[:show_secret] == true,
      do: {descriptor, %{}},
      else: keep_in_file(account, descriptor, opts)
  end

  defp keep_in_file(account, descriptor, opts) do
    file = connection_file(account, opts)

    entry =
      Jason.encode!(%{mcpServers: %{descriptor.name => mcp_json(descriptor)}}, pretty: true)

    case AtMcp.PrivateFile.mutate(file, fn _ -> {:ok, entry <> "\n", :ok} end) do
      {:ok, :ok} ->
        {redact_grant(descriptor, "<in #{file}>"),
         %{
           mcp_file: file,
           secret_note:
             "The grant isn't printed: the full MCP entry is in #{file}, readable by this user only. at_mcp-accounts connection #{account["id"]} --show-secret prints it."
         }}

      {:error, _} ->
        # Nowhere private to keep it: still not printed.
        {redact_grant(descriptor, "<not shown>"),
         %{
           secret_note:
             "The grant isn't printed, and couldn't be saved to #{file}: run at_mcp-accounts connection #{account["id"]} --show-secret where its output stays private."
         }}
    end
  end

  # The entry as an MCP host's configuration file takes it (Claude Code's
  # --mcp-config, for one): headers as an object.
  defp mcp_json(%{headers: headers} = d),
    do: d |> Map.delete(:name) |> Map.put(:headers, Map.new(headers, &{&1.name, &1.value}))

  defp mcp_json(d), do: Map.delete(d, :name)

  defp connection_file(account, opts),
    do: Path.join([Path.dirname(path(opts)), "connections", "#{account["id"]}.json"])

  defp redact_grant(%{headers: headers} = d, said),
    do: %{
      d
      | headers:
          Enum.map(headers, fn
            %{name: "authorization"} = h -> %{h | value: "Bearer " <> said}
            h -> h
          end)
    }

  defp redact_grant(%{env: %{"AT_MCP_GRANT" => _} = env} = d, said),
    do: %{d | env: %{env | "AT_MCP_GRANT" => said}}

  defp redact_grant(d, _said), do: d

  defp rotation_key_valid(:ok), do: :ok
  defp rotation_key_valid(_), do: {:error, :invalid_rotation_key}

  @doc """
  Write an accounts file for an installation that has only account variables set.

  AtMcp reads its accounts from the accounts file. When there is no file,
  this writes one from `AT_MCP_HANDLE` / `AT_MCP_APP_PASSWORD` (or the
  deprecated `BLUESKY_HANDLE` / `BLUESKY_APP_PASSWORD`) and the `_2` pair, as
  the accounts `default` and `second`. With a file already present, even an
  empty one, it reads none of them, so it cannot silently change which
  accounts exist. `AT_MCP_PORT` sets the installation's one endpoint, so it
  gives no account a port of its own.

  Each account's DID comes from logging in with its own credentials, as
  `add` does; a login that fails leaves no file to half-migrate from.
  """
  def bootstrap_from_env(path, dependencies \\ []) when is_binary(path) do
    if File.lstat(path) == {:error, :enoent} do
      Enum.reduce_while(env_accounts(), :ok, fn account, :ok ->
        case save_verified(
               path,
               account.id,
               account.handle,
               account.password,
               account.service,
               dependencies
             ) do
          {:ok, _saved} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    else
      :ok
    end
  end

  @doc false
  def bootstrap_from_env!(path, dependencies \\ []) do
    case bootstrap_from_env(path, dependencies) do
      :ok ->
        :ok

      {:error, reason} ->
        raise ArgumentError,
              "AtMcp account configuration: AT_MCP_HANDLE / AT_MCP_APP_PASSWORD could not be migrated into " <>
                path <> ": #{message(reason)}"
    end
  end

  defp env_accounts do
    for account <- env_account_list() do
      Map.update!(account, :service, &(&1 || AtMcp.Network.default_service()))
    end
  end

  @doc false
  # The AT_MCP_HANDLE accounts, with the PDS AT_MCP_SERVICE names or nil:
  # what network detection reads before a first boot migrates them.
  def env_account_list do
    for {id, account} <- Application.get_env(:at_mcp, :env_accounts, []),
        is_binary(account[:handle]) and is_binary(account[:password]) do
      %{
        id: to_string(id),
        handle: String.trim(account[:handle]),
        password: String.trim(account[:password]),
        service: account[:service]
      }
    end
  end

  # An account's DID is what a host is never made to type, so it is never
  # guessed here either: it comes from the login this same credential performs.
  defp save_verified(path, id, handle, password, service, dependencies) do
    candidate = %{
      "id" => id,
      "handle" => handle,
      "did" => "did:plc:pending",
      "password" => password,
      "service" => service
    }

    with :ok <- AccountConfig.validate(candidate),
         {:ok, session} <- login(handle, password, service, dependencies),
         did when is_binary(did) and did != "" <- Map.get(session, :did),
         {:ok, saved} <-
           AccountConfig.add(path, %{
             candidate
             | "did" => did,
               "handle" => Map.get(session, :handle) || handle
           }) do
      {:ok, saved}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_account_identity}
    end
  end

  defp same_identity(%{did: did}, did), do: :ok
  defp same_identity(_, _), do: {:error, :account_identity_changed}

  # What `setup` does once the account is saved, so one command leaves it
  # running: the wake command (--wake) saved, the file applied to the running
  # service (as `reload`), and the connection printed (as `connection`). The
  # account is saved by then, so a step that fails doesn't undo it: the
  # result says what is left, as commands with the account's name in them.
  defp finish_setup(account, opts, dependencies, waits_for) do
    id = account["id"]
    wake = finish_wake(id, opts)
    applied = finish_reload(dependencies, id, account["did"])
    connection = finish_connection(account, opts, dependencies)

    left =
      if used_name?(applied),
        do: other_name_steps(account, opts, waits_for, connection_command("OTHER_NAME", opts)),
        else: [
          match?({:error, _}, wake) && wake_command(id, opts),
          match?({:error, {:other_file, _}}, applied) &&
            "restart the service with AT_MCP_ACCOUNTS_FILE=#{AtMcp.Shell.quote(path(opts))}",
          # Not when at_mcp is trying the account again by itself, nor for an
          # agent waiting for its principal: a reload changes nothing for it.
          match?({:error, {:not_started, %{"status" => "disconnected"}}}, applied) &&
            reconnect_command(id),
          (match?({:error, _}, applied) and
             not match?({:error, {:not_started, %{"status" => "disconnected"}}}, applied) and
             not match?({:error, {:not_started, %{"retried" => true}}}, applied) and
             not match?({:error, {:not_started, %{"reason" => "pending_approval"}}}, applied)) &&
            "at_mcp-accounts reload",
          match?({:error, _}, connection) && connection_command(id, opts)
        ]

    left = Enum.filter(left, &is_binary/1)

    %{wake: wake_result(wake)}
    |> Map.merge(applied_result(applied))
    |> Map.merge(
      case connection do
        {:ok, c} -> Map.take(c, [:mcp, :mcp_file, :secret_note, :grant, :service_configuration])
        {:error, reason} -> %{connection: %{error: message(reason)}}
      end
    )
    |> Map.put(
      :next,
      case {left, applied} do
        {[], {:error, {:not_started, _}}} ->
          "Saved, and the service has it, but it hasn't started yet; at_mcp tries it again by itself (see applied_note). Give the agent's MCP client its entry (mcp_file holds it whole, grant included)."

        {[], _} ->
          "Set up. Give the agent's MCP client its entry: mcp_file holds it whole, grant included."

        {steps, {:error, {:not_started, %{"reason" => "account_identity_changed"}}}} ->
          "Saved, but " <> other_name_line(id, steps)

        {commands, _} ->
          "Saved, but not all of it took effect. What is left, in order: " <>
            Enum.join(commands, " ; ")
      end
    )
    |> then(&if(left == [], do: &1, else: Map.put(&1, :left, left)))
  end

  defp finish_wake(id, opts) do
    case opts[:wake] do
      nil -> :unchanged
      command -> AccountConfig.set_wake(path(opts), id, %{"command" => command})
    end
  end

  defp wake_result(:unchanged), do: "unchanged (the installation's, if any)"
  defp wake_result({:ok, _}), do: "command"
  defp wake_result({:error, reason}), do: %{error: message(reason)}

  # The running service reads the accounts file again, as `at_mcp-accounts
  # reload` has it do (`AtMcp.AccountControl`). Applied only when its answer
  # names the account just saved, started or unchanged: a service that reads
  # another accounts file reloads that one, and this account isn't in it.
  defp finish_reload(dependencies, id, did) do
    case AtMcp.AccountControl.execute(
           ["reload"],
           Keyword.take(dependencies, [:release_root, :rpc])
         ) do
      {:ok, response} ->
        case reload_row(response, id, did) do
          # Started, or unchanged and running.
          :ready ->
            {:ok, response}

          # In this file, but it didn't start: why, as the reload says it.
          {:not_started, row} ->
            {:error, {:not_started, row}}

          # Named nowhere in a reload that succeeded: the service reads
          # another file. One that failed says so as it is.
          :absent ->
            if response["ok"] == true,
              do: {:error, {:other_file, response}},
              else: {:error, response}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # What the reload says of this account: started (or unchanged), in the
  # file but not started (its row says why), or not in the file at all. The
  # service's file must name this account by its name and the DID setup
  # saved: a namesake with another DID in another file is not it.
  defp reload_row(response, id, did) do
    rows = for %{"id" => ^id} = row <- List.wrap(response["accounts"]), do: row
    named = Map.get(response["dids"] || %{}, id)
    reload_row(response, id, rows, is_binary(did) and named == did)
  end

  defp reload_row(_response, _id, _rows, false), do: :absent

  defp reload_row(response, id, rows, true) do
    cond do
      Enum.any?(rows, &(&1["status"] == "ready")) ->
        :ready

      rows != [] ->
        {:not_started, hd(rows)}

      # Nothing of it changed, but it doesn't run: paused, or not started yet.
      idle = Enum.find(List.wrap(response["not_running"]), &(&1["id"] == id)) ->
        {:not_started, idle}

      id in List.wrap(response["unchanged"]) ->
        :ready

      true ->
        :absent
    end
  end

  defp applied_result({:ok, _}), do: %{applied: true}

  # Only `disconnect`, or removing an account that has run, does this, and
  # neither a reload nor a restart undoes it.
  defp applied_result({:error, {:not_started, %{"status" => "disconnected", "id" => id}}}),
    do: %{
      applied: false,
      applied_note:
        "The running service has this account, but it is disconnected, so it doesn't run. A reload or a restart doesn't start it: #{reconnect_command(id)} does.",
      status: "disconnected"
    }

  # The row's own words go in `applied_note` only: `message` is setup's, with
  # what the agent's principal needs (its key code, what they do and by when).
  defp applied_result({:error, {:not_started, row}}),
    do:
      %{
        applied: false,
        applied_note:
          "The running service reloaded this file, but the account didn't start: " <>
            (row["message"] || row["status"] || "unavailable"),
        status: row["status"]
      }
      |> Map.merge(if(row["reason"], do: %{reason: row["reason"]}, else: %{}))

  defp applied_result({:error, {:other_file, _response}}),
    do: %{
      applied: false,
      applied_note:
        "The running service reloaded, but this account isn't among its accounts: it reads another accounts file. Start it with AT_MCP_ACCOUNTS_FILE set to this file, then run at_mcp-accounts reload."
    }

  defp applied_result({:error, %{} = response}),
    do: %{applied: false, applied_note: "The service refused the reload.", service: response}

  defp applied_result({:error, :release_required}),
    do: %{
      applied: false,
      applied_note: "Not run from a release: start or restart the service on this file."
    }

  defp applied_result({:error, _}),
    do: %{
      applied: false,
      applied_note:
        "No running service answered: start it on this file (AT_MCP_ACCOUNTS_FILE), or run at_mcp-accounts reload once it runs."
    }

  defp finish_connection(account, opts, dependencies) do
    connection(account, opts, dependencies)
  rescue
    _ -> {:error, :setup_failed}
  end

  defp setup_wake_valid(opts) do
    case opts[:wake] do
      nil -> :ok
      command when is_binary(command) and command != "" -> :ok
      _ -> {:error, :usage}
    end
  end

  defp wake_command(id, opts),
    do:
      "at_mcp-accounts wake #{id} --command #{AtMcp.Shell.quote(opts[:wake])}" <> file_flag(opts)

  # The same connection flags `setup` was given.
  defp connection_command(id, opts) do
    flags =
      [
        transport: opts[:transport],
        scope: opts[:scope],
        format: opts[:format],
        tools: opts[:tools],
        expires_in: opts[:expires_in]
      ]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} ->
        " --" <>
          String.replace(Atom.to_string(k), "_", "-") <> " " <> AtMcp.Shell.quote(to_string(v))
      end)

    "at_mcp-accounts connection #{id}" <> Enum.join(flags) <> file_flag(opts)
  end

  defp file_flag(opts),
    do: if(opts[:file], do: " --file " <> AtMcp.Shell.quote(path(opts)), else: "")

  defp reconnect_command(id), do: "at_mcp-accounts reconnect #{id}"

  defp reload_message do
    "Saved configuration changed. The running service is unchanged; apply this file with at_mcp-accounts reload, or restart it."
  end

  # Account verification logs in through the same backend the account runtime
  # uses, so setup and running an account cannot diverge in what a login means.
  defp login(handle, password, service, dependencies) do
    backend = Keyword.get(dependencies, :backend, AtMcp.Effects.ProtoRune)

    login =
      Keyword.get(dependencies, :login, fn h, p, opts ->
        backend.login([handle: h, password: p] ++ opts)
      end)

    case login.(handle, password, service: service) do
      {:ok, session} when is_map(session) -> {:ok, session}
      _ -> {:error, :authentication_failed}
    end
  end

  defp key_file_present(path),
    do: if(File.regular?(path), do: :ok, else: {:error, :key_file_missing})

  # A key is saved only once it has logged its account in. The check runs on
  # a helper of its own, with a state folder of its own, so it never touches
  # the running service's sessions, and it signs its session out after.
  # A key made outside at_mcp for a join request (`requestAgent` naming a
  # principal): the key code its person types to approve it, in the join
  # form (`AtMcp.Pairing.join_code/2`, over the DID and the key), as
  # the web computes it. Nothing when the file isn't a P-256 JWK.
  defp join_key_code(did, key_file) do
    with {:ok, body} <- File.read(key_file),
         {:ok, jwk} <- Jason.decode(body),
         {:ok, did_key} <- AtMcp.Spaces.jwk_did_key(jwk) do
      code = AtMcp.Pairing.join_code(did, did_key)

      %{
        login_key: did_key,
        join_key_code: code,
        key_code:
          "Key code for a join request: #{code}. If your person hasn't approved this agent's join request yet, give them this code by another channel: they type it to approve."
      }
    else
      _ -> %{}
    end
  end

  defp key_login(did, key_file, dependencies) do
    check = Keyword.get(dependencies, :key_login, &check_key/2)

    case check.(did, key_file) do
      {:ok, %{did: ^did} = verified} ->
        {:ok, verified}

      {:ok, _other} ->
        {:error, :account_identity_changed}

      {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} ->
        {:error, :key_refused}

      # Nothing is wrong with the key: its principal hasn't endorsed it yet.
      {:error, %AtMcp.Effects.Failure{detail: "pending_approval"}} ->
        {:error, :key_login_waits}

      {:error, %AtMcp.Effects.Failure{detail: :spaces_unavailable}} ->
        {:error, :spaces_unavailable}

      # The PDS can't resolve a permission's lexicon: its own words, which
      # say what fixes it (`AtMcp.Spaces.Login.lexicon_missing/1`).
      {:error, %AtMcp.Effects.Failure{}} = refused ->
        case AtMcp.Spaces.Login.lexicon_missing(refused) do
          {:error, %{detail: :scope_lexicon_missing}} = said -> said
          _ -> {:error, :key_login_failed}
        end

      _ ->
        {:error, :key_login_failed}
    end
  end

  defp check_key(did, key_file) do
    # Random, not unique_integer/1: two fresh nodes would pick the same one.
    dir =
      Path.join(
        System.tmp_dir!(),
        "at_mcp-key-check-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    {:ok, helper} = AtMcp.Spaces.Helper.start_link(name: nil, state_dir: dir)
    call = &AtMcp.Spaces.Helper.call(&1, &2, server: helper)

    try do
      with {:ok, %{"did" => ^did}} <-
             call.("oauth.login", %{
               account: did,
               keyFile: key_file,
               scope: AtMcp.Spaces.scope_for(did)
             }),
           {:ok, creds} <- call.("oauth.credentials", %{did: did}) do
        _ = call.("oauth.logout", %{did: did})
        {:ok, %{did: did, service: creds["serviceUrl"], handle: handle_of(did)}}
      else
        {:ok, %{"did" => other}} -> {:ok, %{did: other}}
        error -> error
      end
    after
      GenServer.stop(helper)
      File.rm_rf(dir)
    end
  end

  # Pairing runs on a helper of its own, with a state folder of its own, as
  # the key check does, so it never touches the running service's sessions.
  defp pairing(dependencies, fun) do
    case Keyword.fetch(dependencies, :pairing) do
      {:ok, deps} ->
        fun.(deps)

      :error ->
        dir =
          Path.join(
            System.tmp_dir!(),
            "at_mcp-pairing-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
          )

        {:ok, helper} = AtMcp.Spaces.Helper.start_link(name: nil, state_dir: dir)

        try do
          fun.(%{
            helper: &AtMcp.Spaces.Helper.call(&1, &2, server: helper),
            get_json: &AtMcp.Pairing.get_json/1
          })
        after
          GenServer.stop(helper)
          File.rm_rf(dir)
        end
    end
  end

  # The pending pairing for NAME: resumed (same key) when it was for the
  # same thing, started otherwise. One for something else is refused, so a
  # typo can't silently drop a key whose agent may exist.
  defp pending_pairing(id, wanted, dependencies) do
    case AtMcp.Pairing.Pending.load(id) do
      # An earlier setup stopped before its key was made: nothing can exist
      # for it, so it is forgotten, said, and this one starts over.
      {:unfinished, %{"key_file" => key_file}} ->
        with :ok <- AtMcp.Pairing.Pending.forget_unfinished(id, key_file) do
          say(
            dependencies,
            "The earlier setup for this name never finished (it stopped before making a key, and printed no link); starting over."
          )

          pending_pairing(id, wanted, dependencies)
        end

      {:ok, pending} ->
        cond do
          # Cancelled, its key kept, and asked for with other details: the
          # same answer --cancel gives, with the way out (--force).
          Map.take(pending, Map.keys(wanted)) != wanted and
              is_integer(pending["cancelled_until"]) ->
            {:error, {:cancelled_kept, pending["cancelled_until"], pending["key_file"]}}

          Map.take(pending, Map.keys(wanted)) != wanted ->
            {:error, :pairing_pending}

          # Cancelled, its key kept for the pairing's time: the same command
          # again takes it up, so an agent made from a link is found and saved.
          Map.has_key?(pending, "cancelled_until") ->
            with :ok <- AtMcp.Pairing.Pending.resume(id, pending["key_file"]),
                 do: {:ok, Map.delete(pending, "cancelled_until"), true}

          true ->
            {:ok, pending, true}
        end

      :none ->
        with {:ok, pending} <- AtMcp.Pairing.Pending.start(id, wanted),
             do: {:ok, pending, false}

      error ->
        error
    end
  end

  # A line for the operator, where the pairing's own lines go.
  defp say(dependencies, line) do
    case dependencies[:pairing] do
      %{say: say} when is_function(say, 1) -> say.(line)
      _ -> IO.puts(:stderr, line)
    end
  end

  # Waiting ran out, or something failed after the key was made: whether the
  # principal acted is unknown, so the key stays for a resume or a cancel.
  defp unsettled(result, id, key_file) do
    case result do
      {:ok, _} = ok ->
        ok

      {:error, :pairing_timeout} ->
        {:error, :pairing_unsettled}

      # Refused before any link was shown: nothing can exist for this key.
      # Only this pairing's: never another the name holds by now.
      {:error, {:before_link, failure}} ->
        _ = AtMcp.Pairing.Pending.discard(id, key_file)
        {:error, failure}

      # Cancelled from another terminal while this waited.
      {:error, :pairing_cancelled} ->
        case AtMcp.Pairing.Pending.outcome(id, key_file) do
          {:cancelled, until} -> {:error, {:pairing_cancelled, until}}
          {:stopped, key_file} -> {:error, {:pairing_stopped, id, key_file}}
          :gone -> {:error, {:pairing_cancelled, nil}}
        end

      error ->
        error
    end
  end

  # The account was found, and the pairing cancelled before it was saved:
  # the key is kept for the pairing's 7 days (or its newest link's 5 minutes,
  # if later), so the same command saves it.
  defp found_but_cancelled({:error, :pairing_cancelled}, kind, id, handle, did, key_file) do
    case AtMcp.Pairing.Pending.outcome(id, key_file) do
      {:cancelled, until} -> {:error, {:found_but_cancelled, kind, id, handle, did, until}}
      {:stopped, key_file} -> {:error, {:found_but_stopped, kind, id, handle, did, key_file}}
      :gone -> {:error, {:found_but_cancelled, kind, id, handle, did, nil}}
    end
  end

  defp found_but_cancelled(result, _kind, _id, _handle, _did, _key_file), do: result

  # Once it printed a link, a cancel keeps the key for the pairing's 7 days
  # (or its newest link's 5 minutes, if later), and the same command again
  # within that time takes it up; with no link printed, the key goes now.
  # First, an agent already made from this pairing is no pairing to cancel:
  # said, with how to remove it.
  # --force, for when whether the agent exists can't be told: the pairing
  # stops, and its key file stays, for the operator to remove.
  defp cancel_pairing(id, kind, opts, dependencies) do
    if opts[:force],
      do: stop_pairing(id, kind, opts),
      else: cancel_checked(id, kind, opts, dependencies)
  end

  defp stop_pairing(id, kind, opts) do
    with :ok <- not_set_up(id, kind, opts),
         {:ok, key_file} <- AtMcp.Pairing.Pending.stop(id) do
      {:ok,
       %{
         stopped: id,
         key_file: key_file,
         next:
           "The pairing is stopped. Its key is kept in #{key_file} in case the agent was created; remove it yourself once you're sure."
       }}
    else
      {:done, said} -> {:ok, said}
      error -> error
    end
  end

  defp cancel_checked(id, kind, opts, dependencies) do
    with :ok <- not_set_up(id, kind, opts),
         :ok <- no_agent_yet(id, kind, dependencies),
         {:ok, outcome} <- AtMcp.Pairing.Pending.cancel(id) do
      {:ok, cancelled(id, outcome)}
    else
      {:done, said} -> {:ok, said}
      error -> error
    end
  end

  defp cancelled(id, {:kept, until, link_until}) do
    now = System.os_time(:second)

    links =
      cond do
        is_integer(link_until) and link_until > now ->
          "The newest link it printed still works until #{day_clock(link_until)}: if the agent is created from it, run the same command again (without --cancel) and it finds and saves it."

        is_integer(link_until) ->
          "No link it printed still works (the newest stopped working at #{day_clock(link_until)})."

        true ->
          "A link it printed may still work for up to 5 minutes."
      end

    %{
      cancelled: id,
      key_kept_until: DateTime.to_iso8601(DateTime.from_unix!(until)),
      link_works_until:
        if(is_integer(link_until) and link_until > now,
          do: DateTime.to_iso8601(DateTime.from_unix!(link_until))
        ),
      next:
        "Cancelled. " <>
          links <>
          " Its key is kept until #{day_clock(until)}: its PDS refuses the key alike when no agent has it and when an agent made with it was stopped, so at_mcp can't tell here that none was made. Running the same command again before then takes the pairing up and finds such an agent; after that the pairing is forgotten, and its key file stays in the key folder, since it may be an agent's only key."
    }
  end

  defp cancelled(id, {:key_gone, key_file}) do
    %{
      cancelled: id,
      # at_mcp discarded nothing: the key file was missing before.
      key_file_missing: key_file,
      next:
        "Cancelled. Its key file (#{key_file}) was already missing before this cancel; at_mcp removed only the pairing's record. An agent made from a link it printed has no key here and needs repair."
    }
  end

  defp cancelled(id, {:discarded, nil}) do
    %{
      cancelled: id,
      key_discarded: true,
      next:
        "Cancelled. It printed no link, so nothing can have been made with its key: discarded now."
    }
  end

  # setup NAME --cancel once NAME is saved: the agent is set up.
  defp not_set_up(id, "setup", opts) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, account} <- find(accounts, id) do
      {:done, set_up(id, account["handle"], account["did"], true)}
    else
      _ -> :ok
    end
  end

  defp not_set_up(_id, _kind, _opts), do: :ok

  # The pending key already signs in: the principal acted on a link.
  defp no_agent_yet(id, kind, dependencies) do
    case AtMcp.Pairing.Pending.load(id) do
      {:ok, %{"key_file" => key_file, "service" => service} = pending} ->
        account = if kind == "repair", do: pending["did"], else: service

        case pairing(dependencies, fn deps ->
               with {:ok, did} <-
                      AtMcp.Pairing.signs_in(
                        account,
                        key_file,
                        AtMcp.Spaces.scope_for(pending["did"], service),
                        deps
                      ) do
                 # Its handle, for the answer: the one asked for, else its
                 # identity's.
                 {:ok, did, pending["handle"] || AtMcp.Pairing.handle_of(did, deps)}
               end
             end) do
          {:ok, did, handle} when kind == "repair" ->
            {:done,
             %{
               nothing_to_cancel: id,
               did: did,
               handle: handle,
               next:
                 "Nothing to cancel: the agent's principal already enrolled this pairing's key, so it signs in with it. repair is retired, so it isn't put in place here: its key stays in the key folder's pending pairing. If this agent should run here with a key, run at_mcp-accounts request-key instead, and a principal approves the new key with the key code it prints; to forget this one, run repair NAME --cancel --force."
             }}

          {:ok, did, handle} ->
            {:done, set_up(id, handle, did, false)}

          # Refused: no agent, or one made and stopped. The cancel goes
          # ahead, and keeps the key (`AtMcp.Pairing.Pending.cancel/1`).
          :refused ->
            :ok

          # Whether the agent exists couldn't be told: nothing is cancelled
          # or discarded on a guess.
          _ ->
            {:error, :agent_unknown}
        end

      _ ->
        :ok
    end
  end

  # One shape whether the agent is saved here or only made: its name here,
  # DID and handle (nil only when its identity doesn't say).
  defp set_up(id, handle, did, saved?) do
    %{
      nothing_to_cancel: id,
      did: did,
      handle: handle,
      next:
        "Nothing to cancel: the agent #{if handle, do: "@" <> handle <> " ", else: ""}(#{did}) already exists, so setup worked." <>
          if(saved?,
            do: " It is saved on this installation as #{id}.",
            else:
              " Run the same command again without --cancel to save it here (a setup still waiting saves it at its next look)."
          ) <>
          " To remove it: at_mcp-accounts remove #{id} takes it off this installation, and its principal can delete its account (delete_agent, or Delete on the agents page)."
    }
  end

  defp reason_said(%AtMcp.Effects.Failure{message: m}) when is_binary(m), do: m
  defp reason_said(reason) when is_atom(reason), do: to_string(reason)
  defp reason_said(reason), do: inspect(reason)

  # Every time a command says, the same way: the date and the minute, in
  # UTC, the minute it falls in (a link that stops at 02:42:10 stopped at
  # 02:42).
  defp day_clock(unix), do: Calendar.strftime(DateTime.from_unix!(unix), "%Y-%m-%d %H:%M UTC")

  defp repair_target(accounts, id, opts, dependencies) do
    case find(accounts, id) do
      {:ok, %{"key_file" => k} = current} when is_binary(k) ->
        if opts[:did] in [nil, current["did"]],
          do: {:ok, current, false},
          else: {:error, :account_identity_changed}

      # A saved account with no login key yet (an app password's, say): the
      # pairing gives it its first key, saved as its key_file.
      {:ok, current} ->
        if opts[:did] in [nil, current["did"]],
          do: {:ok, current, :keyless},
          else: {:error, :account_identity_changed}

      _ ->
        with "did:" <> _ = did <- opts[:did] || {:error, :not_found},
             :ok <- name_valid(id, "given"),
             :ok <-
               (case Enum.find(accounts, &(&1["did"] == did)) do
                  nil -> :ok
                  saved -> {:error, {:saved_as, saved["id"]}}
                end),
             {:ok, %{service: service, handle: handle}} <-
               pairing(dependencies, &AtMcp.Pairing.service_of(did, &1)),
             :ok <- did_service(opts[:service], service) do
          {:ok,
           %{
             "id" => id,
             "did" => did,
             "handle" => handle || did,
             "service" => service
           }, true}
        end
    end
  end

  # With --did, the PDS is the one the DID document names, never another:
  # a --service pointing elsewhere would hand that host the account's codes
  # and its new key before the real PDS holds anything (#cutover-security-
  # review). It must be https (http only on this machine).
  defp did_service(given, service) do
    same? = fn a, b ->
      norm = fn u -> u |> String.trim() |> String.trim_trailing("/") |> String.downcase() end
      norm.(a) == norm.(b)
    end

    cond do
      is_binary(given) and given != "" and not same?.(given, service) ->
        {:error, {:service_not_did, given, service}}

      not secure_service?(service) ->
        {:error, {:service_not_https, service}}

      true ->
        :ok
    end
  end

  defp secure_service?(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} when is_binary(h) and h != "" -> true
      %URI{scheme: "http", host: h} when h in ["localhost", "127.0.0.1", "::1"] -> true
      _ -> false
    end
  end

  # The account's OAuth session, revoked with the helper on this
  # installation's state folder, where the running service's helper keeps it.
  # Recorded first, so a renewal meanwhile can't list it again; sent under
  # the account's lock for its inbox's readers; and said done only once the
  # members, read back, don't hold it.
  defp remove_reader(did, space, reader, call) do
    AtMcp.Spaces.with_reader_lock(did, fn ->
      with :ok <- AtMcp.Spaces.reader_removed(did),
           {:ok, _} <-
             (case call.("space.members.remove", %{
                     did: did,
                     space: space,
                     members: [%{did: reader}]
                   }) do
                {:ok, _} = removed -> removed
                {:error, _} -> {:error, :reader_removal_failed}
              end),
           {:ok, %{"members" => members}} = read <-
             call.("space.members.list", %{did: did, space: space}) do
        if Enum.any?(members, &(is_map(&1) and &1["did"] == reader)),
          do: {:error, :reader_still_listed},
          else: read
      end
    end)
  end

  defp logout(did, dependencies) do
    result =
      case Keyword.fetch(dependencies, :logout) do
        {:ok, logout} ->
          logout.(did)

        :error ->
          {:ok, helper} = AtMcp.Spaces.Helper.start_link(name: nil)

          try do
            AtMcp.Spaces.Helper.call("oauth.logout", %{did: did}, server: helper)
          after
            GenServer.stop(helper)
          end
      end

    # true only when the helper checked the session no longer refreshes;
    # "unknown" when it couldn't check.
    case result do
      {:ok, %{"revoked" => true}} -> true
      {:ok, %{"revoked" => "unknown"}} -> "unknown"
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # The agent saved already with its key at `key_file`.
  defp saved_with(file, did, key_file, password \\ :any) do
    with {:ok, accounts} <- AccountConfig.load(file),
         %{} = account <-
           Enum.find(
             accounts,
             &(&1["did"] == did and &1["key_file"] == key_file and
                 (password == :any or not Map.has_key?(&1, "password")))
           ) do
      {:ok, account}
    else
      _ -> :none
    end
  end

  defp password_saved?(file, id) do
    case AccountConfig.load(file) do
      {:ok, accounts} -> Enum.any?(accounts, &(&1["id"] == id and is_binary(&1["password"])))
      _ -> false
    end
  end

  defp save_paired(file, account) do
    case AccountConfig.add(file, account) do
      {:ok, _} = saved -> saved
      {:error, reason} -> {:error, {:not_saved, reason}}
    end
  end

  # An agent with no entry on this machine (--did) is saved as a new
  # account; one already saved keeps its entry and gets the new key in place.
  defp save_repaired(file, account, true) do
    with :ok <- AccountConfig.validate(account),
         {:ok, _} = saved <- AccountConfig.add(file, account) do
      saved
    else
      {:error, reason} -> {:error, {:not_saved_repair, reason}}
    end
  end

  # Only the key is added, to the entry as it is now: anything changed while
  # the pairing waited (its password, say) stays. An entry that gained a key
  # meanwhile keeps it, and this one isn't saved.
  defp save_repaired(file, account, :keyless) do
    case AccountConfig.change(file, account["id"], fn
           %{"key_file" => k} when is_binary(k) -> {:error, :key_added_meanwhile}
           row -> {:ok, Map.put(row, "key_file", account["key_file"])}
         end) do
      {:ok, _} = saved -> saved
      {:error, reason} -> {:error, {:not_saved_repair, reason}}
    end
  end

  defp save_repaired(_file, account, false), do: {:ok, account}

  # Puts a pairing's new key at `target` and saves the account (`save`),
  # under a lock for `did`, so two commands for one agent take turns. The
  # pending key stays where the pairing records it until all of it has
  # worked: a crash or a failure anywhere leaves a key the same command
  # resumes with. The key is staged as a copy of its own (0600) and placed
  # from there:
  #
  #   * `replace?` (repair of a saved account): over its old key, in one
  #     rename, which is what repair is for;
  #   * otherwise as a new file, never over one: a target that holds
  #     another key is refused before anything changes (it may be the only
  #     key of an account), one that holds this key already (a run that
  #     stopped after placing it) is taken as placed.
  #
  # A save that fails takes back a key placed as new; if that fails too,
  # the answer says where the key is.
  @doc false
  #
  # `saved_already` answers `{:ok, account}` when the accounts file already
  # holds this agent with its key at `target` (a run that saved it and then
  # stopped): a save refused then is that run's success, reconciled as one.
  def install_key(pending_key, target, did, replace?, save, saved_already \\ fn -> :none end) do
    AtMcp.Pairing.Pending.with_did(did, fn ->
      staging = staging_dir(target)

      staged =
        Path.join(
          staging,
          Path.basename(target) <>
            ".new-" <> Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
        )

      result =
        with :ok <- private_dir(staging, pending_key),
             :ok <- copy_private(pending_key, staged),
             {:ok, placed} <- place(staged, target, pending_key, replace?) do
          case save.() do
            {:ok, _} = saved ->
              saved

            {:error, reason} ->
              case saved_already.() do
                {:ok, _} = reconciled -> reconciled
                _ -> {:error, taken_back(reason, placed, target, pending_key)}
              end
          end
        end

      _ = File.rm(staged)
      # The pending key itself goes in Pending.commit/3, after the record.
      result
    end)
  end

  @doc false
  # Where a key is staged: a directory of its own beside the target, so on
  # the same filesystem (a hard link places it) and reachable by no one but
  # its owner, since a file can't be given its mode as it is opened here.
  def staging_dir(target), do: Path.join(Path.dirname(target), ".at_mcp-staging")

  # Made 0700 if missing; one already there must be a directory no one else
  # can enter, or nothing is staged in it.
  defp private_dir(dir, pending_key) do
    _ = File.mkdir(dir)

    with {:ok, %{type: :directory}} <- File.lstat(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, %{mode: mode}} <- File.lstat(dir),
         0 <- Bitwise.band(mode, 0o077) do
      :ok
    else
      _ -> {:error, {:key_not_placed, dir, pending_key}}
    end
  end

  # Made 0600 before any of the key is written into it, in a directory only
  # its owner can enter.
  defp copy_private(from, to) do
    with {:ok, body} <- File.read(from),
         {:ok, file} <- :file.open(String.to_charlist(to), [:write, :binary, :exclusive, :raw]) do
      result =
        try do
          with :ok <- File.chmod(to, 0o600),
               :ok <- :file.write(file, body),
               do: :file.sync(file)
        after
          :file.close(file)
        end

      case result do
        :ok ->
          :ok

        _ ->
          _ = File.rm(to)
          {:error, {:key_not_placed, to, from}}
      end
    else
      _ -> {:error, {:key_not_placed, to, from}}
    end
  end

  # What it did: :replaced, :created (only a target this run made is taken
  # back), or :existing (the same key already there, left alone).
  defp place(staged, target, _pending_key, true) do
    case File.rename(staged, target) do
      :ok -> {:ok, :replaced}
      _ -> {:error, {:key_not_placed, target, staged}}
    end
  end

  # A hard link is created only where nothing is: never over a file.
  defp place(staged, target, pending_key, false) do
    case File.ln(staged, target) do
      :ok ->
        {:ok, :created}

      {:error, :eexist} ->
        if File.read(target) == File.read(pending_key),
          do: {:ok, :existing},
          else: {:error, {:key_target_exists, target, pending_key}}

      _ ->
        {:error, {:key_not_placed, target, pending_key}}
    end
  end

  defp taken_back(reason, placed, _target, _pending_key) when placed != :created, do: reason

  defp taken_back(reason, :created, target, pending_key) do
    case File.rm(target) do
      :ok -> reason
      {:error, :enoent} -> reason
      _ -> {:key_left, reason, target, pending_key}
    end
  end

  defp wait_valid(opts) do
    case opts[:wait_minutes] do
      nil -> :ok
      n when is_integer(n) and n > 0 and n <= 24 * 60 -> :ok
      _ -> {:error, :invalid_wait}
    end
  end

  defp wait_ms(opts), do: (opts[:wait_minutes] || 30) * 60_000

  # NAME is the account's name here, and, without --handle, the first label
  # of the agent's handle, so it must be both.
  defp name_valid(id, handle) do
    cond do
      not Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/, id) ->
        {:error, :invalid_account}

      is_nil(handle) and not Regex.match?(~r/\A[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\z/, id) ->
        {:error, :invalid_agent_name}

      true ->
        :ok
    end
  end

  # The handle the DID document names, if the directory answers.
  defp handle_of("did:plc:" <> _ = did) do
    plc = AtMcp.Network.plc_url()

    with {:ok, %{status: 200, body: body}} <-
           Req.get(String.trim_trailing(plc, "/") <> "/" <> did, retry: false, decode_body: false),
         {:ok, %{"alsoKnownAs" => aka}} <- Jason.decode(body),
         "at://" <> handle <- Enum.find(aka, &String.starts_with?(&1, "at://")) do
      handle
    else
      _ -> nil
    end
  end

  defp handle_of(_did), do: nil

  # From standard input alone: a password typed at a terminal is asked for by
  # `bin/at_mcp-accounts`, with echo off (`main/2`). This runtime can't hide
  # what is typed where a release command runs it.
  defp password(opts, dependencies, trim \\ &String.trim/1) do
    read =
      Keyword.get(dependencies, :password, fn ->
        if opts[:password_stdin],
          do: IO.read(:stdio, :line),
          else: {:error, :no_hidden_prompt}
      end)

    case read.() do
      value when is_binary(value) or is_list(value) ->
        case value |> to_string() |> trim.() do
          "" -> {:error, :password_required}
          password -> {:ok, password}
        end

      {:error, :no_hidden_prompt} = refused ->
        refused

      _ ->
        {:error, :password_required}
    end
  end

  # A connection's grant ends after 90 days unless the command or the
  # installation (`AT_MCP_GRANT_LIFETIME_DAYS`) says otherwise: a grant that
  # leaks, or outlives the client it was for, stops working by itself.
  @connection_days 90

  defp lifetime(opts),
    do:
      opts[:expires_in] || Application.get_env(:at_mcp, :grant_lifetime_days) ||
        @connection_days

  # `write` unless asked: `manage` reaches agent control, app sign-ins and
  # deletions, which a client gets only when its operator chooses it.
  defp scope(opts) do
    case opts[:scope] do
      nil -> {:ok, :write}
      "read" -> {:ok, :read}
      "write" -> {:ok, :write}
      "manage" -> {:ok, :manage}
      _ -> {:error, :invalid_scope}
    end
  end

  defp format(opts) do
    case opts[:format] do
      nil ->
        {:ok, nil}

      format ->
        if format in AtMcp.MCP.Output.formats(),
          do: {:ok, format},
          else: {:error, :invalid_format}
    end
  end

  defp tool_set(opts) do
    case opts[:tools] do
      nil ->
        {:ok, nil}

      tools ->
        if tools in AtMcp.MCP.ToolSet.sets(),
          do: {:ok, tools},
          else: {:error, :invalid_tools}
    end
  end

  # The helper keeps a sign-in as another account than the one named
  # nowhere (`oauth.finish`); checked here again all the same.
  defp same_account(did, current, _dependencies) do
    if did == current["did"], do: :ok, else: {:error, :account_identity_changed}
  end

  # By name, or by handle (with or without @).
  defp find_account(accounts, who) do
    handle = String.trim_leading(who, "@")

    case Enum.find(accounts, &(&1["id"] == who)) ||
           Enum.find(accounts, &(&1["handle"] == handle)) do
      nil -> {:error, :not_found}
      account -> {:ok, account}
    end
  end

  defp login(current, dependencies) do
    with sign_in = Keyword.get(dependencies, :browser_sign_in, &browser_sign_in/1),
         {:ok, %{"did" => did}} <- sign_in.(current),
         :ok <- same_account(did, current, dependencies) do
      until = AtMcp.Spaces.SignIns.record(did, current["handle"])
      date = Calendar.strftime(until, "%Y-%m-%d %H:%M UTC")

      {:ok,
       %{
         account: public(current),
         signed_in: true,
         until: DateTime.to_iso8601(until),
         message:
           "Signed in. This sign-in lasts until #{date}; run the same command again before then.",
         next: reload_message()
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # The network a command runs on, unless AT_MCP_NETWORK sets it: the one
  # the accounts file's accounts are on (AtMcp.Network.Detect), delve with
  # none. Accounts on different networks stop every command but those that
  # list, fix or remove them.
  @network_free [["list"], ["grants"]]
  @network_free_verbs ["remove", "revoke", "update"]
  @appview_free_verbs ["remove", "revoke", "update", "connection"]

  defp cli_network(command, opts, dependencies) do
    resolve = Keyword.get(dependencies, :resolve_pds, &AtMcp.Network.Detect.resolve_pds/1)

    accounts =
      case AccountConfig.load(path(opts)) do
        {:ok, accounts} -> accounts
        _ -> []
      end

    # The AppView is decided for the accounts the command will run with: the
    # file's, and the one `add`, `setup` or `add-agent` is about to save on
    # the PDS `--service` names (AtMcp.Network.AppView).
    with_new =
      if is_binary(opts[:service]),
        do: accounts ++ [%{"service" => opts[:service]}],
        else: accounts

    fetch = Keyword.get_lazy(dependencies, :fetch_json, &AtMcp.Network.AppView.default_fetch/0)

    case AtMcp.Network.Detect.ensure(accounts, resolve) do
      :ok ->
        case AtMcp.Network.AppView.ensure(with_new, fetch) do
          :ok ->
            :ok

          # A command that never calls the AppView (a grant for the running
          # service, the file's own edits) doesn't depend on the web.
          {:error, message} ->
            if command in @network_free or
                 match?([verb | _] when verb in @appview_free_verbs, command),
               do: :ok,
               else: {:error, {:network, message <> " Nothing was changed."}}
        end

      {:error, message} ->
        if command in @network_free or match?([verb, _] when verb in @network_free_verbs, command),
          do: :ok,
          else: {:error, {:network, message <> " Nothing was changed."}}
    end
  end

  # An account's PDS: --service; the network's own, when AT_MCP_NETWORK
  # names it; else where its handle says it is hosted, so the network
  # follows the account. One on another network than the file's accounts is
  # refused: one at_mcp runs one network.
  defp add_service(id, opts, handle, accounts, dependencies) do
    resolve = Keyword.get(dependencies, :resolve_pds, &AtMcp.Network.Detect.resolve_pds/1)

    service =
      cond do
        is_binary(opts[:service]) ->
          {:ok, opts[:service]}

        AtMcp.Network.Detect.explicit?() ->
          {:ok, AtMcp.Network.default_service()}

        true ->
          case resolve.(handle) do
            {:ok, pds} ->
              {:ok, pds}

            {:error, why} ->
              {:error,
               {:network,
                "at_mcp couldn't find where @#{String.trim_leading(handle, "@")} is hosted: #{why}. Give its PDS with --service URL, or set AT_MCP_NETWORK. Nothing was saved."}}
          end
      end

    with {:ok, url} <- service do
      new = %{"id" => id, "handle" => handle, "service" => url}

      cond do
        AtMcp.Network.Detect.explicit?() or accounts == [] ->
          {:ok, url}

        match?({:ok, _, _}, AtMcp.Network.Detect.decide(accounts ++ [new], resolve)) ->
          {:ok, url}

        true ->
          {:error, network} = AtMcp.Network.Detect.decide(accounts ++ [new], resolve)
          {:error, {:network, network <> " Nothing was saved."}}
      end
    end
  end

  # The Spaces helper's node, asked before anything else (#429): the
  # commands that run the helper (sign-ins, keys, pairing) always, and add
  # where the network has Spaces and the helper is on and built, since the
  # account it saves will need it. AT_MCP_SPACES=false turns the second off.
  defp node_ready(dependencies, applies) do
    check = Keyword.get(dependencies, :node_check, &AtMcp.Spaces.Helper.node_check/0)
    built? = Keyword.get(dependencies, :helper_built?, &AtMcp.Spaces.Helper.script?/0)

    asked =
      Keyword.has_key?(dependencies, :node_check) or
        Application.get_env(:at_mcp, :node_preflight, true)

    needed =
      case applies do
        :always ->
          true

        # The network of the account being added (#433), not only the
        # process's.
        {:spaces, network} ->
          AtMcp.Network.spaces_of(network) != nil and
            Application.get_env(:at_mcp, :spaces_enabled, true) and built?.()
      end

    with true <- asked and needed,
         {:error, reason} <- check.() do
      {:error, {:needs_node, reason, match?({:spaces, _}, applies)}}
    else
      _ -> :ok
    end
  end

  # --begin and --finish are two halves of one sign-in: not both, and
  # --address-stdin only with --finish.
  defp login_mode(opts) do
    cond do
      opts[:begin] && opts[:finish] -> {:error, :usage}
      opts[:address_stdin] && !opts[:finish] -> {:error, :usage}
      opts[:finish] && !opts[:address_stdin] -> {:error, :address_stdin_required}
      true -> :ok
    end
  end

  defp begin_login(current, dependencies) do
    begin = Keyword.get(dependencies, :begin_sign_in, &begin_sign_in(&1, dependencies))

    with {:ok, %{"url" => url} = begun} <- begin.(current) do
      minutes = div(begun["expiresInSeconds"] || 600, 60)

      {:ok,
       %{
         account: public(current),
         url: url,
         expires_at:
           DateTime.utc_now()
           |> DateTime.add(minutes * 60, :second)
           |> DateTime.truncate(:second)
           |> DateTime.to_iso8601(),
         next:
           "Open url in a browser and approve the sign-in as @#{current["handle"]}. The browser then goes to an address starting http://127.0.0.1/callback, which may not load: within #{minutes} minutes, give that whole address to at_mcp-accounts login #{current["id"]} --finish --address-stdin on its standard input. The address is a secret until then: don't log it."
       }}
    end
  end

  defp finish_login(current, opts, dependencies) do
    finish = Keyword.get(dependencies, :finish_sign_in, &finish_sign_in(&1, dependencies))

    with {:ok, address} <- address(opts, dependencies),
         {:ok, %{"did" => did}} <- finish.(address),
         :ok <- same_account(did, current, dependencies) do
      until = AtMcp.Spaces.SignIns.record(did, current["handle"])
      date = Calendar.strftime(until, "%Y-%m-%d %H:%M UTC")

      {:ok,
       %{
         account: public(current),
         signed_in: true,
         until: DateTime.to_iso8601(until),
         message:
           "Signed in. This sign-in lasts until #{date}; sign in again before then (login, or login --begin and --finish).",
         next: reload_message()
       }}
    end
  end

  # The address the browser ended on, one line of standard input. It holds
  # the authorization code: it is never printed, logged or kept.
  defp address(_opts, dependencies) do
    read = Keyword.get(dependencies, :address, fn -> IO.read(:stdio, :line) end)

    case read.() do
      line when is_binary(line) ->
        case String.trim(line) do
          "" -> {:error, :no_address}
          address -> {:ok, address}
        end

      _ ->
        {:error, :no_address}
    end
  end

  # The sign-in itself, with the helper on this installation's state folder,
  # where the running service's helper finds the session it makes. The
  # pending sign-in lives only in this process.
  # The first half of a split sign-in: the link, with the sign-in's state
  # kept by the helper for the second half, in another process.
  defp begin_sign_in(account, dependencies) do
    with_helper(dependencies, fn call ->
      call.("oauth.begin", %{
        account: account["did"] || account["handle"],
        did: account["did"],
        scope: AtMcp.Spaces.scope_for(account["did"], account["service"]),
        persist: true
      })
    end)
  end

  # The second half: the helper takes the kept state out, once, and saves the
  # session where the running service's helper finds it.
  defp finish_sign_in(address, dependencies) do
    with_helper(dependencies, fn call -> call.("oauth.finish", %{url: address}) end)
  end

  # The helper on this installation's state folder (a test's own helper
  # options aside).
  defp with_helper(dependencies, fun) do
    opts = [name: nil] ++ Keyword.get(dependencies, :helper_opts, [])
    {:ok, helper} = AtMcp.Spaces.Helper.start_link(opts)

    try do
      fun.(&AtMcp.Spaces.Helper.call(&1, &2, server: helper))
    after
      GenServer.stop(helper)
    end
  end

  defp browser_sign_in(account) do
    {:ok, helper} = AtMcp.Spaces.Helper.start_link(name: nil)
    call = &AtMcp.Spaces.Helper.call(&1, &2, server: helper)

    try do
      with {:ok, %{"url" => url}} <-
             call.("oauth.begin", %{
               account: account["did"] || account["handle"],
               did: account["did"],
               scope: AtMcp.Spaces.scope_for(account["did"], account["service"])
             }) do
        IO.puts(:stderr, """
        Open this link in a browser and approve the sign-in as @#{account["handle"]}:

          #{url}

        The browser then goes to an address starting http://127.0.0.1/callback,
        which may not load. Copy that whole address and paste it here within
        10 minutes.
        """)

        IO.write(:stderr, "Address: ")

        case IO.read(:stdio, :line) do
          line when is_binary(line) -> call.("oauth.finish", %{url: String.trim(line)})
          _ -> {:error, :no_address}
        end
      end
    after
      GenServer.stop(helper)
    end
  end

  # The account's grants revoked, then its entry removed: a grant names an
  # account, so one left behind is a credential that works again the moment
  # the name is reused. The entry goes while the grants file is still locked,
  # and `connection` issues only for an entry it reads under that lock, so no
  # grant is issued in between. When the grants can't be revoked, the entry
  # and the key stay, and the command can be run again.
  defp take_out(id, opts, deleted?) do
    remove = fn count -> {count, AccountConfig.remove(path(opts), id)} end

    case AtMcp.Grants.revoke_account(id, path: grants_path(opts), then: remove) do
      {:ok, {count, {:ok, removed}}} -> {:ok, removed, count}
      {:ok, {_count, {:error, reason}}} -> {:error, {:entry_not_removed, id, reason, deleted?}}
      {:error, reason} -> {:error, {:grants_not_revoked, id, grants_path(opts), reason, deleted?}}
    end
  end

  # The account taken out of this installation: its entry, its grants and
  # its sign-in session. Its key file stays where it is.
  defp remove_saved(id, opts, dependencies, deleted) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, _} <- find(accounts, id),
         {:ok, removed, revoked} <- take_out(id, opts, deleted[:deleted] == true) do
      # Its OAuth session ends too, at its server where it answers: said as
      # it happened, never assumed.
      session_revoked = is_binary(removed["did"]) and logout(removed["did"], dependencies)

      {:ok,
       Map.merge(
         %{
           account: public(removed),
           file: path(opts),
           removed: true,
           grants_revoked: revoked,
           session_revoked: session_revoked,
           next:
             reload_message() <>
               " This removes saved credentials; it does not revoke the app password at the PDS." <>
               case session_revoked do
                 true ->
                   " Its sign-in session was revoked at its server, checked: its refresh token no longer works."

                 "unknown" ->
                   " Its sign-in session was asked to end at its server, but whether it did couldn't be checked: if it didn't, it ends when it expires."

                 _ ->
                   " Its sign-in session, if this installation held one, was not revoked at its server: it ends when it expires."
               end
         },
         deleted
       )}
    end
  end

  # `remove NAME --delete`: the agent account deleted at its PDS for good
  # (`AtMcp.Spaces.delete_self/3`, deleteSelf over a one-off sign-in with
  # its own login key), and only once its PDS answers RepoNotFound, taken
  # out of this installation as `remove` does. Its key file is kept: until
  # the deletion is confirmed it is the only way to try again.
  defp delete_account(id, opts, dependencies) do
    with :ok <- node_ready(dependencies, :always),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, account} <- find(accounts, id),
         did when is_binary(did) <- account["did"] || {:error, :invalid_account} do
      repo_state =
        Keyword.get(dependencies, :repo_state, &AtMcp.Spaces.repo_state_at/2)

      # No repository at its saved PDS (a deletion that answered nothing,
      # one done elsewhere, or an account that moved or an entry naming the
      # wrong PDS): nothing to send, only this installation's copy to
      # remove. Said as deleted only when the PDS its DID document names
      # has no repository for it either.
      if repo_state.(account["service"], did) == "deleted" do
        doc_state =
          Keyword.get(dependencies, :doc_repo_state, &AtMcp.Spaces.doc_repo_state/1).(did)

        remove_saved(id, opts, dependencies, gone_here_result(account, doc_state))
      else
        with :ok <- confirm_delete(id, account, opts, dependencies) do
          sent =
            pairing(dependencies, fn deps ->
              AtMcp.Spaces.delete_self(
                account,
                deps.helper,
                [repo_state: repo_state] ++ Keyword.take(dependencies, [:pds_did])
              )
            end)

          case sent do
            {:ok, "deleted"} ->
              remove_saved(id, opts, dependencies, deleted_result(account))

            {:ok, state} ->
              {:error, {:delete_unconfirmed, id, state}}

            {:error, reason} ->
              {:error, delete_refusal(id, reason) |> pending_lapse(account, dependencies)}
          end
        end
      end
    end
  end

  # What `remove --delete` adds to `remove`'s answer: said as deleted at the
  # PDS, which `remove`'s own words (about the app password and the session)
  # no longer fit.
  defp deleted_result(account) do
    %{
      deleted: true,
      already_deleted: false,
      key_file: key_file_of(account),
      next:
        "Deleted at its PDS: its repository answers RepoNotFound. It is removed here too. " <>
          reload_message() <> key_kept()
    }
  end

  # Its saved PDS has no repository for it, and nothing was sent. Deleted
  # only when the PDS its DID document names says so too.
  defp gone_here_result(account, doc_state) do
    deleted? = doc_state == "deleted"

    %{
      deleted: deleted?,
      already_deleted: deleted?,
      sent: false,
      key_file: key_file_of(account),
      next:
        "Its saved PDS has no repository for it; nothing was sent; it is removed here. " <>
          if(deleted?,
            do:
              "The PDS its DID document names has no repository for it either: the account was already deleted. ",
            else:
              "Whether the account was deleted isn't said: the PDS its DID document names " <>
                case doc_state do
                  "unknown" -> "couldn't be asked. "
                  state -> "answers #{state} for it. "
                end <>
                "It may have moved, or its entry here named the wrong PDS. "
          ) <> reload_message() <> key_kept()
    }
  end

  defp key_file_of(account), do: account["key_file"] || AtMcp.Spaces.key_path(account["did"])

  defp key_kept, do: " Its key file is kept here; you can delete it once you no longer need it."

  # The handle and DID said, and the account's name typed back, before a
  # deletion that can't be undone; --yes for scripts.
  defp confirm_delete(id, account, opts, dependencies) do
    if opts[:yes] == true do
      :ok
    else
      ask =
        Keyword.get(dependencies, :confirm, fn prompt ->
          IO.write(:stderr, prompt)
          IO.gets(:stdio, "")
        end)

      prompt =
        "This deletes the agent account #{account["handle"] || "(no handle saved)"} " <>
          "(#{account["did"]}) at its PDS, for good: its repository, its records and " <>
          "its key at the PDS. It can't be undone.\nType the account's name (#{id}) to delete it: "

      case ask.(prompt) do
        typed when is_binary(typed) ->
          if String.trim(typed) == id, do: :ok, else: {:error, {:delete_not_confirmed, id}}

        _ ->
          {:error, {:delete_not_confirmed, id}}
      end
    end
  end

  defp delete_refusal(id, %AtMcp.Effects.Failure{detail: detail} = failure) do
    case detail do
      d when d in ~w(RootCredentialRequired AgentStopped HasAgents SoleGroupAdmin
                     GroupCheckUnavailable MethodNotImplemented) ->
        {:delete_refused, id, d}

      :no_login_key ->
        {:delete_refused, id, "no_login_key"}

      # A stopped agent's sign-in is refused before deleteSelf is sent: the
      # helper keeps the PDS's error name in its message only.
      "key_refused" when is_binary(failure.message) ->
        if String.contains?(failure.message, "(AgentStopped)"),
          do: {:delete_refused, id, "AgentStopped"},
          else: {:delete_failed, id, failure}

      :route_not_granted ->
        {:delete_refused, id, "route_not_granted"}

      _ ->
        case failure.kind do
          :indeterminate -> {:delete_unknown, id, failure}
          _ -> {:delete_failed, id, failure}
        end
    end
  end

  # Failed before deleteSelf was sent: nothing was.
  defp delete_refusal(id, {:not_sent, %AtMcp.Effects.Failure{} = failure}) do
    case delete_refusal(id, failure) do
      {:delete_unknown, id, failure} -> {:delete_not_sent, id, failure}
      {:delete_failed, id, failure} -> {:delete_not_sent, id, failure}
      said -> said
    end
  end

  defp delete_refusal(id, {:not_sent, reason}), do: delete_refusal(id, reason)
  defp delete_refusal(id, :no_login_key), do: {:delete_refused, id, "no_login_key"}
  defp delete_refusal(_id, reason), do: reason

  # A join still waiting can't sign in, so deleteSelf is never sent; its
  # PDS deletes the account itself when the wait lapses, said with when.
  defp pending_lapse(
         {:delete_not_sent, id, %AtMcp.Effects.Failure{detail: "pending_approval"}},
         account,
         dependencies
       ) do
    get_json = Keyword.get(dependencies, :join_get_json, &AtMcp.Join.get_json/1)

    lapses =
      case AtMcp.Join.join_answer(account["service"], account["did"], %{get_json: get_json}) do
        {:ok, %{"status" => "pendingApproval", "expiresAt" => at}} when is_binary(at) -> at
        _ -> nil
      end

    {:delete_pending, id, lapses}
  rescue
    _ -> {:delete_pending, id, nil}
  end

  defp pending_lapse(reason, _account, _dependencies), do: reason

  defp delete_why("RootCredentialRequired"),
    do:
      "deleteSelf takes only the account's own live login key, and the key saved here isn't it (it may have been replaced)."

  defp delete_why("AgentStopped"),
    do:
      "the agent is stopped by its principal, and a stopped agent can't delete itself. Its principal can start it again, or delete it."

  defp delete_why("HasAgents"),
    do: "the account answers for agents of its own; delete or unpair them first."

  defp delete_why("SoleGroupAdmin"),
    do: "the account is the only admin of a group; give the group another admin first."

  defp delete_why("GroupCheckUnavailable"),
    do: "the PDS couldn't check the account's groups just now; try again shortly."

  defp delete_why("MethodNotImplemented"),
    do: "this PDS doesn't offer deleteSelf."

  defp delete_why("no_login_key"),
    do:
      "no login key is saved for it here, and deleteSelf takes only the account's own login key."

  defp delete_why("route_not_granted"),
    do: "the one-off sign-in wasn't granted deleteSelf."

  defp delete_why(_), do: ""

  # A server's address as a person reads it: its host, or what was given.
  defp own_key_host(url) do
    case URI.parse(to_string(url)) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _ -> inspect(url)
    end
  end

  defp failure_said(%AtMcp.Effects.Failure{message: m}) when is_binary(m), do: m
  defp failure_said(%AtMcp.Effects.Failure{detail: d}), do: inspect(d)

  # The account own-key is about: the one saved under NAME, or with --handle
  # one that isn't saved yet (at_mcp-stdio runs its account from the client's
  # environment, never from the accounts file), saved once it has its key.
  defp own_key_account(accounts, id, opts, dependencies) do
    handle = opts[:handle] && opts[:handle] |> String.trim_leading("@") |> String.downcase()

    case {find(accounts, id), handle} do
      {{:ok, current}, nil} ->
        {:ok, current}

      {{:ok, %{"handle" => saved} = current}, handle} ->
        if String.downcase(saved) == handle,
          do: {:ok, current},
          else: {:error, :duplicate_id}

      {{:error, _}, nil} ->
        {:error, {:own_key_unsaved, id}}

      {{:error, _}, handle} ->
        candidate = %{"id" => id, "handle" => handle, "did" => "did:plc:pending"}

        # Where the handle says it is hosted, whatever --service or
        # AT_MCP_NETWORK say: a mistyped handle that is someone else's stops
        # here, before a password is typed for it.
        with {:ok, hosted} <- own_key_hosted(handle, dependencies),
             :ok <- town_server(hosted),
             {:ok, service} <- add_service(id, opts, handle, accounts, dependencies),
             current = Map.put(candidate, "service", service),
             # Checked before anything is sent, with a stand-in for the key.
             :ok <- AccountConfig.validate(Map.put(current, "key_file", "/pending")),
             do: {:ok, Map.delete(current, "did")}
    end
  end

  defp own_key_hosted(handle, dependencies) do
    resolve = Keyword.get(dependencies, :resolve_pds, &AtMcp.Network.Detect.resolve_pds/1)

    with {:error, why} <- resolve.(handle), do: {:error, {:own_key_unresolved, handle, why}}
  end

  defp own_key_login(current, password, dependencies) do
    with {:error, :authentication_failed} <-
           login(current["handle"], password, current["service"], dependencies),
         do: {:error, {:own_key_login_failed, current["handle"]}}
  end

  # Asked before the password is: it goes to the town's own server or
  # nowhere. The address can come from the handle's own DNS and DID document,
  # which whoever holds the domain now writes, or from a pasted --service.
  defp town_server(service) do
    if AtMcp.Spaces.town_server?(service),
      do: :ok,
      else: {:error, {:own_key_elsewhere, service}}
  end

  # The sign-in is the saved account's own; or a new one's, which no other
  # name here has yet (one DID, one entry), as its server names it.
  defp own_key_identity(%{"did" => did} = current, session, _accounts) do
    if ProtoRune.Session.did(session) == did,
      do: {:ok, current, false},
      else: {:error, :account_identity_changed}
  end

  defp own_key_identity(current, session, accounts) do
    did = ProtoRune.Session.did(session)

    case Enum.find(accounts, &(&1["did"] == did)) do
      nil when is_binary(did) ->
        {:ok, Map.put(current, "did", did), true}

      %{"id" => other} ->
        {:error, {:own_key_saved_as, other}}

      _ ->
        {:error, :invalid_account_identity}
    end
  end

  defp find(accounts, id) do
    case Enum.find(accounts, &(&1["id"] == id)) do
      nil -> {:error, :not_found}
      account -> {:ok, account}
    end
  end

  defp public(account), do: AccountConfig.public(account)

  # The operator reading the list is the one who set the limit, and the
  # account's own wake (`wake NAME`), where it has one; without it, the
  # installation's applies.
  defp listed(account) do
    listed = Map.merge(public(account), Map.take(account, ["write_quota"]))

    if Map.has_key?(account, "wake"),
      do: Map.put(listed, "wake", wake_said(account["wake"])),
      else: listed
  end

  defp descriptor(account, transport, deps),
    do: AccountConfig.descriptor(account, transport, deps)

  # What the account's wake is now, without the secret's path.
  defp wake_said(nil), do: "disabled"
  defp wake_said(%{"command" => _}), do: "command"
  defp wake_said(%{"url" => url}), do: url

  defp path(opts), do: Path.expand(opts[:file] || AccountConfig.path())

  # Grants belong to the accounts file they name accounts in, so `--file` moves
  # both together.
  defp grants_path(opts), do: AtMcp.Grants.path_for(path(opts))

  @doc false
  # What the command prints for a failure, for tests.
  def message_for(reason), do: message(reason)

  # What main/1 prints for a refusal, for tests.
  @doc false
  def said(reason), do: message(reason)

  defp message(:usage),
    do: """
    Usage: at_mcp-accounts [--file PATH] COMMAND

      add NAME --handle HANDLE [--service URL]
                                [--password-stdin]
      update NAME [--handle HANDLE] [--service URL]
                  [--password-stdin]
      add-agent NAME --did DID [--key-file ABSOLUTE_PATH] [--handle HANDLE]
                     [--service URL]
      key NAME --key-file ABSOLUTE_PATH
      own-key NAME [--handle HANDLE [--service URL]] [--replace-key]
                   [--password-stdin] [--retire-password [--keep-app-passwords]]
                             (the account's password holder gives the agent its
                              own login key, once: then it signs in by itself,
                              groups and notes included; --handle for an account
                              not saved here yet)
      forget-password NAME   (removes the stored app password, once the account's
                              login key signs it in)
      login NAME|HANDLE   (an OAuth sign-in in a browser, for groups and notes)
      login NAME|HANDLE --begin                  (the same, in two steps: prints
      login NAME|HANDLE --finish --address-stdin  the link; then reads the address
                                                 the browser ended on from stdin)
      setup NAME | --name NAME --principal HANDLE
                 [--note TEXT] [--handle HANDLE] [--service URL] [--wake CMD]
                 [--transport http|stdio] [--scope read|write|manage]
                 [--format text|json] [--tools default|full] [--expires-in DAYS]
                 [--show-secret]
                 (signs the agent up with its own key, naming who answers for
                 it; saved with its wake command and connection, switched off
                 until they endorse it)
      setup NAME (--code CODE | --code-stdin) [the same options, no --note]
                 (signs the agent up with a Town invite and no principal: it
                 may act at once, and can name one later; --code-stdin reads
                 the invite from one line of standard input, so it isn't in
                 the process list)
      setup NAME --resume    (asks its PDS whether it may act yet, and starts it)
      setup NAME --cancel    (forgets a new agent its principal hasn't endorsed;
                 its login key is moved aside, not deleted)
      repair NAME --cancel [--force]   (repair is retired: this only forgets
                  a pairing an earlier release left waiting; see request-key)
      request-key NAME [--did DID]  (a new login key for an agent that lost
                  its own: presents it to its PDS with no session and prints
                  its key code, which a principal approves it with; the PDS
                  holds it 24 hours, and running it again presents the same
                  key)
      request-key NAME --resume [--did DID]   (saves the key once approved)
      request-key NAME --cancel   (forgets the request here; the new key is
                  moved aside, not deleted)
      rotation-key NAME --did-key did:key:...
      remove NAME [--delete [--yes]]   (--delete: deletes the agent account
                  at its PDS for good, with its own login key, then removes it
                  here; asks for NAME typed back unless --yes)
      delivery NAME --url URL --token-file ABSOLUTE_PATH
      wake NAME --command CMD | --url URL --secret-file PATH | --disable
      delivery NAME --disable
      write-quota NAME [--limit N] [--window-seconds SECONDS]
      write-quota NAME --default
      list
      connection NAME [--show-secret] [--transport http|stdio]
                      [--scope read|write|manage] [--format text|json]
                      [--tools default|full] [--expires-in DAYS]
                      (write and 90 days unless given)
      grants
      revoke GRANT_ID
      inbox NAME [--remove-reader]   (the invite inbox's members; take the town AppView off)

    Running service: status | reload | disconnect NAME | reconnect NAME
    """

  defp message(:signs_in_with_key),
    do:
      "This account signs in with its login key, which approves its OAuth sessions itself. Nothing was changed."

  defp message(:address_stdin_required),
    do:
      "--finish reads the address the browser ended on from standard input: add --address-stdin. Nothing was saved."

  defp message({:network, message}), do: message

  defp message({:needs_node, reason, off}),
    do: AtMcp.Spaces.Helper.needs_node(reason, off)

  defp message(:no_address),
    do: "No address was pasted. Nothing was saved; run the command again to sign in."

  defp message(:pairing_unsettled),
    do:
      "No account signed in with this key yet. The key is kept, since the principal may still act or may have acted already: run the same command again to keep waiting (it first checks whether the account exists), or add --cancel to give up (once it printed a link, the key is kept: for the pairing's 7 days the same command takes it up again, and after that its file stays in the key folder)."

  defp message({:key_target_exists, target, pending_key}),
    do:
      "A different key is already at #{target}, where this agent's key goes, so nothing was changed: it may be the only key of an account. The new key is kept with the pending pairing (#{pending_key}). Move that file aside once you know what it is, then run the same command again."

  defp message({:key_not_placed, target, pending_key}),
    do:
      "The new key couldn't be put at #{target}, so nothing was saved. It is kept with the pending pairing (#{pending_key}): check the key folder's permissions and free space, then run the same command again."

  defp message({:key_left, reason, target, pending_key}),
    do:
      "#{message(reason)} Its key is in two places: #{pending_key}, which the pending pairing keeps, and a copy at #{target}, which couldn't be taken back. Run the same command again once that is fixed; it uses the same key."

  defp message({:not_saved_repair, :not_found}),
    do:
      "The account was removed from the accounts file while the pairing waited, so the new key wasn't saved. The pending pairing and its key are kept; repair is retired, so for a new key, run at_mcp-accounts request-key NAME --did <its DID>, and a principal approves it with the key code it prints."

  defp message({:not_saved_repair, :key_added_meanwhile}),
    do:
      "The account gained another login key while the pairing waited (key NAME --key-file, say), so this one wasn't saved over it. The pending pairing and its key are kept; nothing was changed."

  defp message({:not_saved_repair, reason}),
    do:
      "#{message(reason)} The agent's new key signs in, but the account wasn't saved to the accounts file. The pending pairing and its key are kept: once that is fixed, run the same repair command again; it signs in with the same key and saves the account."

  defp message({:not_saved, reason}),
    do:
      "#{message(reason)} The agent's account exists and its key signs in, but it wasn't saved to the accounts file. The pending pairing and its key are kept: once that is fixed, run the same setup command again; it signs in with the same key and saves the account."

  defp message(:pairing_pending),
    do:
      "A pairing for this name is pending with other details (principal, handle, service or DID). Finish it with the same command, or cancel it with --cancel (once it printed a link, its key is kept: for the pairing's 7 days the same command takes it up again, and after that its file stays in the key folder)."

  defp message(:agent_unknown),
    do:
      "Couldn't check whether the agent exists: try again. Nothing was cancelled, and the key is kept. If it can't be checked from here, --cancel --force stops the pairing and leaves its key file for you to remove."

  defp message(:pairing_state_unwritable),
    do:
      "The pending pairing's record in the key folder couldn't be written, so no link was shown. Check that the disk has free space, then run the same command again."

  defp message({:cancelled_kept, until, key_file}),
    do:
      "This name's earlier pairing was cancelled; its key is kept until #{day_clock(until)} in case an agent was made from its link. Use another name, or --cancel --force to stop keeping it (the key file stays at #{key_file})."

  defp message(:force_without_cancel),
    do:
      "--force goes with --cancel: setup NAME --cancel --force (or repair NAME --cancel --force)."

  defp message(:pairing_busy),
    do: "Another at_mcp-accounts command is working on this pairing. Try again."

  defp message({:found_but_stopped, "setup", id, handle, did, key_file}),
    do:
      "The agent @#{handle} (#{did}) exists, but this pairing was stopped (--cancel --force), and nothing was saved. Its key is in #{key_file}: save it with at_mcp-accounts add-agent #{id} --did #{AtMcp.Shell.quote(did)} --key-file #{AtMcp.Shell.quote(key_file)} (under another name if #{id} is taken now)."

  defp message({:found_but_stopped, "repair", id, _handle, did, key_file}),
    do:
      "The new key for #{id} (#{did}) is enrolled, but this repair was stopped (--cancel --force), and nothing was changed: #{id} keeps its old key. The new key is in #{key_file}: at_mcp-accounts key #{id} --key-file #{AtMcp.Shell.quote(key_file)} gives it to #{id}, or remove it."

  defp message({:found_but_cancelled, "setup", _id, handle, did, until}) when is_integer(until),
    do:
      "The agent @#{handle} (#{did}) exists, but this pairing was cancelled: run the same command again before #{day_clock(until)} to save it; after that it needs a new key (run at_mcp-accounts request-key, and a principal approves it with the key code it prints)."

  defp message({:found_but_cancelled, "setup", id, handle, did, _}),
    do:
      "The agent @#{handle} (#{did}) exists, but this pairing was cancelled and its key is gone: for a new one, run at_mcp-accounts request-key #{id} --did #{AtMcp.Shell.quote(did)}, and a principal approves it with the key code it prints."

  defp message({:found_but_cancelled, "repair", id, _handle, did, until})
       when is_integer(until),
       do:
         "The new key for #{id} (#{did}) is enrolled, but this repair was cancelled, and repair is retired, so it isn't put in place: #{id} keeps its old key. For a new one, run at_mcp-accounts request-key #{id}, and a principal approves it with the key code it prints."

  defp message({:found_but_cancelled, "repair", id, _handle, did, _}),
    do:
      "The new key for #{id} (#{did}) was enrolled, but this repair was cancelled and that key is gone: #{id} keeps its old key. For a new one, run at_mcp-accounts request-key #{id}, and a principal approves it with the key code it prints."

  defp message({:pairing_stopped, id, key_file}),
    do:
      "This pairing was stopped (--cancel --force) while this command waited. Its key stays in #{key_file}: if an agent was made from a link it printed, save it with at_mcp-accounts add-agent #{id} --did <its DID> --key-file #{AtMcp.Shell.quote(key_file)} (delve.town/agents lists its DID); otherwise remove the file."

  defp message({:pairing_cancelled, until}) when is_integer(until),
    do:
      "This pairing was cancelled (--cancel) while this command waited. Its key is kept until #{day_clock(until)}: if an agent was created from a link it printed, run the same command again before then and it finds and saves it. After that, such an agent has no key here: for a new key, run at_mcp-accounts request-key NAME --did <its DID>, and a principal approves it with the key code it prints."

  defp message({:pairing_cancelled, _}), do: message(:pairing_cancelled)

  defp message(:pairing_cancelled),
    do:
      "This pairing was cancelled (--cancel) while this command waited, and its key is gone. If the agent was created from a link after that, it has no key here: for a new key, run at_mcp-accounts request-key NAME --did <its DID>, and a principal approves it with the key code it prints."

  defp message(:no_pending_pairing), do: "No pairing is pending for this name."

  defp message({:pairing_key_missing, key_file}),
    do:
      "The earlier pairing for this name printed a link, but its key file (#{key_file}) is missing, so an agent made from that link couldn't sign in from here. Put the file back if you have it (from a backup of the key folder), then run the same command again; if no agent was created from the link, cancel it with --cancel, then run setup again."

  defp message({:pairing_key_unusable, key_file, why}),
    do:
      "The pending pairing's key file #{key_file} can't be used (#{why}). Nothing was changed: the record and the key stay as they are. Fix or move what is at that path, then run the same command again."

  defp message({:pairing_key_left, key_file, why}),
    do:
      "The pairing's record was removed, but its key file #{key_file} couldn't be (#{why}), so it is still in place and this isn't a finished cancel. No link was ever printed for it, so nothing can sign in with it: remove the file yourself."

  defp message({:pairing_record_left, path, why}),
    do:
      "The pending pairing's record #{path} couldn't be removed (#{why}), so it is still in place and nothing was cancelled or started over. Remove it yourself once you've looked at it (it names the pairing's key file), then run the same command again."

  defp message({:pairing_state_denied, path}),
    do:
      "The pending pairing's file #{path} can't be read or written: permission denied. Check that the key folder and its files belong to the user running at_mcp-accounts."

  defp message({:pairing_state_corrupt, path}),
    do:
      "The pending pairing's record #{path} isn't one at_mcp can read. Move it aside (keep it: it names the pairing's key file), then run the same command again."

  defp message(:pairing_state_unreadable),
    do:
      "The pending pairing's record in the key folder couldn't be used just now. Run the same command again."

  defp message({:did_unreadable, where, reason}),
    do:
      "That DID's document couldn't be read from #{where} (#{reason_said(reason)}). Check that this machine reaches it (AT_MCP_PLC_URL names the PLC directory), and that the DID is right; --service doesn't help here."

  defp message(:unresolvable_did),
    do: "That DID's document names no PDS. Check the DID, or give --service."

  defp message(:principal_not_found),
    do: "That principal's handle does not resolve. Check it, or give its DID."

  defp message({:unreadable_server, said}), do: said <> " " <> AtMcp.Join.service_advice()

  defp message({:handle_refused, said}),
    do:
      "#{said}. The PDS would refuse it, so no link was printed and no key was made: choose another NAME (or --handle) and run setup again."

  defp message(:no_handle_domain),
    do: "The PDS lists no handle domain. Give the agent's full handle with --handle."

  defp message(:no_confirmed_principal),
    do: "ident.link confirms no principal for this agent. Give the principal with --principal."

  defp message(:invalid_agent_name),
    do:
      "Without --handle, NAME is the start of the agent's handle: letters, digits and inner hyphens, at most 63."

  defp message(:invalid_wait), do: "--wait-minutes is a whole number from 1 to 1440."

  defp message(%AtMcp.Effects.Failure{message: m}) when is_binary(m), do: m

  defp message(:authentication_failed),
    do: "Login failed. Check the handle, app password and PDS URL. No account was saved."

  defp message(:account_identity_changed),
    do: "The new login does not match the saved account DID. No account was changed."

  defp message(:password_required),
    do: "An app password is required; enter it privately or use --password-stdin."

  defp message(:no_hidden_prompt),
    do:
      "Nothing was asked for and nothing changed: this command needs a password, and typing can't be hidden here (it has no terminal, runs in the background, or can't turn the terminal's echo off). Don't type the password now: it would show. Give it from a file only you can read, or through a pipe, not typed: at_mcp-accounts ... --password-stdin < FILE."

  defp message({:own_key_elsewhere, service}),
    do:
      "Nothing was sent, and your password wasn't asked for: this account is on #{own_key_host(service)}, and login keys work only for accounts on #{own_key_host(AtMcp.Network.town_pds_url() || "https://pds.delve.town")}. If you expected Delvetown, check that the handle is spelled right. An account hosted elsewhere keeps its app password. For groups, sign it in through a browser (at_mcp-accounts login NAME), if its server supports them. For a staging or test copy, set AT_MCP_TOWN_PDS_DID to its server's DID."

  defp message({:own_key_unresolved, handle, why}),
    do:
      "Nothing was sent, and your password wasn't asked for: at_mcp couldn't find where @#{handle} is hosted (#{why}). " <>
        if(why =~ "couldn't be reached",
          do: "Try again when it can be reached.",
          else: "Check that the handle is spelled right, then try again."
        )

  defp message({:own_key_login_failed, handle}),
    do:
      "Nothing changed: the sign-in as @#{handle} failed. This command needs the account's main password, the one you sign in to the app with, not an app password. Check the password and the handle, then run it again."

  defp message({:own_key_unsaved, id}),
    do:
      "No account is saved here as #{id}. Nothing was changed. To give an account that isn't saved yet its own login key, add its handle: at_mcp-accounts own-key #{id} --handle HANDLE. at_mcp-accounts list shows the saved ones."

  defp message({:own_key_saved_as, name}),
    do:
      "This account is already saved here as #{name}. Nothing was changed. Run at_mcp-accounts own-key #{name}."

  defp message(:duplicate_id),
    do: "That account name already exists. Use list to inspect saved accounts."

  defp message({:service_not_did, given, service}),
    do:
      "Nothing was done: --service #{given} isn't the PDS this DID's document names (#{service}). With --did, the account's PDS comes from its DID document; leave --service out."

  defp message({:service_not_https, service}),
    do:
      "Nothing was done: the PDS this DID's document names (#{service}) isn't https, so no code or key is sent to it."

  defp message({:saved_as, other}),
    do:
      "This network account is already saved here as #{other}. Run repair #{other} (without --did): an account saved without a login key gets its first one that way."

  defp message({:principal_missing, id}),
    do:
      "setup #{id} needs who answers for the agent: at_mcp-accounts setup #{id} --principal HANDLE. With a Town invite it joins without a principal: --code CODE, or --code-stdin. Nothing was made."

  defp message({:old_agent_code, id}),
    do:
      "Nothing was made or sent: this is an old \"Create an agent\" code, and those no longer work. Name the person who gave it to you instead, and they agree by endorsing the agent: at_mcp-accounts setup #{id} --principal HANDLE. Or join with a Town invite, which is longer: --code CODE."

  defp message({:code_and_principal, id}),
    do:
      "Nothing was made or sent: an agent joins with a Town invite or by naming its principal, not both. To name who answers for it: at_mcp-accounts setup #{id} --principal HANDLE, without the invite. To join with the invite and no principal, leave --principal out; the agent can name one later (name_principal)."

  defp message(:note_without_principal),
    do:
      "Nothing was made or sent: --note is a few words for the principal, and an agent that joins with an invite has none. Leave it out."

  defp message(:code_given_twice),
    do: "Nothing was made or sent: give the invite with --code or --code-stdin, not both."

  defp message(:code_empty),
    do:
      "Nothing was made or sent: no invite was given. Give it after --code, or as one line of standard input with --code-stdin."

  defp message({:join_retry_differs, id, was}),
    do:
      "Nothing was sent: the key kept for #{id}'s unfinished signup was asked for " <>
        "#{if was["invite"], do: "an invite and no principal", else: "principal #{was["principal"] || "unknown"}"}, handle #{was["handle"] || "from NAME"}, and this run asks differently. " <>
        "Run it again as it was first asked: the account may exist already, and this key is its only way in. To sign up anew instead, set that key aside first (at_mcp-accounts setup #{id} --cancel)."

  defp message({:join_gone, id}),
    do:
      "The PDS no longer has this account: its wait lapsed (its principal didn't endorse it within 7 days), and the account was deleted. Forget it here (at_mcp-accounts setup #{id} --cancel), then sign up again."

  defp message({:key_request_code_retired, id}),
    do:
      "Nothing was made or sent: request-key takes no code or principal now. It presents a new key and prints its key code, which a principal approves it with: at_mcp-accounts request-key #{id} (--did if needed). Once approved: request-key #{id} --resume."

  defp message(:key_request_flags),
    do:
      "Nothing was made or sent: request-key takes --resume or --cancel, not both (with --did if needed). A key is never asked for with a password: the new key's own proof is the request."

  defp message({:key_request_earlier_for, id, other, did}),
    do:
      "Nothing was presented or saved: the key kept as request-key-#{id}.json was made by an earlier at_mcp for #{other}, not #{did}. Run at_mcp-accounts request-key #{id} --cancel to move it aside, then request-key #{id} again for a new key."

  defp message({:key_request_busy, id}),
    do:
      "Another request-key #{id} is running on this machine. Wait for it to finish, then run this one again. Nothing was changed."

  defp message({:key_request_lock_failed, lock}),
    do:
      "The request-key lock at #{lock} couldn't be taken. Check the key folder's permissions. Nothing was changed."

  defp message({:no_key_request, id}),
    do:
      "No new key is waiting for #{id} on this machine (none was presented here, or it was saved or cancelled). Present one: at_mcp-accounts request-key #{id}."

  defp message({:key_request_not_cancelled, pending}),
    do:
      "The new key at #{pending} couldn't be deleted; nothing was changed. Check the key folder's permissions, then run the same command again."

  defp message({:join_already_active, id}),
    do:
      "#{id}'s PDS says no join of it waits (its principal endorsed it, or it was never a waiting signup), so it isn't cancelled: the account runs on this key. Run at_mcp-accounts setup #{id} --resume (or reload) to start it; remove it with at_mcp-accounts remove #{id} if you mean to."

  defp message({:join_key_kept, id, kept, record?}) do
    {beside, back, them} =
      if record?,
        do:
          {" (what it was asked for is beside it, in #{kept}.for)",
           "put both files back (as #{join_key_file(id)} and #{join_meta_file(id)}, if no file is there now)",
           "them"},
        else: {"", "put it back (as #{join_key_file(id)}, if no file is there now)", "it"}

    "#{id} was never saved here. If its signup did go through, the account may be active, or become so once its principal endorses it, with this key as its only way in. So the key was moved to #{kept}, not deleted#{beside}. If the agent is active, save it here with at_mcp-accounts add-agent #{id} --did <its DID> --key-file #{AtMcp.Shell.quote(kept)} (the principal sees its DID on delve.town/agents). If you don't know whether it was made, #{back} and run the same setup command again. Delete #{them} only once you're sure no account was made, or that it is gone."
  end

  defp message({:key_not_set_aside, key_file}),
    do:
      "Nothing was cancelled or deleted: the login key at #{key_file} couldn't be moved aside. Check the key folder's permissions, then run the same command again."

  defp message({:not_joining, id}),
    do:
      "#{id} has no login key on this installation, so it isn't a new agent waiting here. Nothing was changed."

  defp message(:duplicate_did),
    do:
      "This network account is already saved under another name. Use list, then connection NAME to share it."

  defp message(:invalid_account),
    do:
      "Use a simple account name and a valid PDS URL; a write limit and window are positive integers."

  defp message(:invalid_scope), do: "Choose --scope read, write or manage."

  defp message(:invalid_rotation_key),
    do:
      "Give the public rotation key as a did:key (did:key:z...). Only the public half: its private half stays offline."

  defp message(:no_key_to_keep),
    do:
      "This account has no login key here, so without its app password it couldn't sign in. Give it one first (at_mcp-accounts key NAME --key-file ABSOLUTE_PATH). Nothing was changed."

  defp message(:key_file_missing),
    do:
      "No login key at that path. For an agent this installation created, leave --key-file out: its key is in the key folder under its DID."

  defp message({:repair_retired, id}),
    do:
      "repair is retired: a principal no longer enrolls a key for its agent, so nothing was made or sent. A stopped agent keeps its own key: a principal starts it (Start on its profile, or start_agent), and this installation signs it in again (at_mcp-accounts reload). For a lost key, run at_mcp-accounts request-key #{id}, and a principal approves the new key with the key code it prints (for a leaked one, a principal also presses Replace key first). A pairing an earlier release left waiting is forgotten with repair #{id} --cancel."

  defp message({:delete_not_confirmed, id}),
    do:
      "The name typed back wasn't #{id}: nothing was deleted. Run it again and type the name, or add --yes in a script."

  defp message({:delete_refused, id, code}) when code in ["no_login_key", "route_not_granted"],
    do: "Nothing was sent, and #{id} is still saved here: " <> delete_why(code)

  defp message({:delete_refused, id, code}),
    do:
      "Nothing was deleted, and #{id} is still saved here: the PDS refused (#{code}). " <>
        delete_why(code)

  defp message({:delete_pending, id, lapses}),
    do:
      "Nothing was sent, and #{id} is still saved here: its join still waits for its principal, and a waiting account can't sign in to delete itself. " <>
        if(is_binary(lapses),
          do: "Its PDS deletes it when the wait lapses, at #{lapses}. ",
          else: "Its PDS deletes it when the wait lapses (7 days after it signed up). "
        ) <>
        "To stop waiting for it here, run at_mcp-accounts setup #{id} --cancel."

  defp message({:delete_not_sent, id, failure}),
    do:
      "Nothing was sent, and #{id} is still saved here: the deletion couldn't be prepared (#{failure_said(failure)}). Try again shortly."

  defp message({:delete_unconfirmed, id, state}),
    do:
      "The PDS took the deletion of #{id}, but its repository still answers (#{state}), so #{id} is still saved here, with its key. " <>
        "Check again shortly with: at_mcp-accounts remove #{id} --delete (once its saved PDS answers RepoNotFound, it removes #{id} here without sending anything)."

  defp message({:delete_unknown, id, failure}),
    do:
      "Whether #{id} was deleted is unknown (#{failure_said(failure)}), and its repository didn't say it was gone, so #{id} is still saved here, with its key. " <>
        "Run at_mcp-accounts remove #{id} --delete again: once its saved PDS has no repository for it, it removes #{id} here without sending anything."

  defp message({:delete_failed, id, failure}),
    do: "Nothing was deleted, and #{id} is still saved here: #{failure_said(failure)}"

  defp message(:key_refused),
    do:
      "The account's PDS refused this login key: it was never enrolled, or its principal revoked or replaced it. No account was changed."

  defp message(:key_login_waits),
    do:
      "This agent still waits for its principal to endorse it, and its login key signs nothing in until then. Run the same command again once they have. No account was changed."

  defp message(:key_login_failed),
    do:
      "The login key did not log the account in (the PDS may not offer agent authorization by key). No account was changed."

  defp message(:spaces_unavailable),
    do:
      "Logging in with a key needs the Spaces helper and Node 22 or later (docs/settings.md). No account was changed."

  defp message(:invalid_tools),
    do:
      "Choose --tools default (#{length(AtMcp.MCP.ToolSet.default())} tools, used when --tools is left out) or --tools full (every tool)."

  defp message(:invalid_format),
    do: "Choose --format text (the default) or json."

  defp message(:unknown_grant),
    do: "No grant has that id. Use grants to list the ones this installation holds."

  defp message(:account_replaced),
    do:
      "The account saved under this name was replaced while this command ran, so no grant was issued. Run it again for the account saved now."

  defp message({:entry_not_removed, id, reason, deleted?}) do
    if(deleted?, do: "#{id} is deleted at its PDS, but not yet removed here. ", else: "") <>
      "#{id}'s grants are revoked, but its entry couldn't be removed, so the account is still saved: #{message(reason)} Then run the same command again."
  end

  defp message({:grants_not_revoked, id, file, reason, deleted?}) do
    why =
      case reason do
        :config_busy -> "another at_mcp command is using #{file}"
        :config_corrupt -> "#{file} can't be read as a grants file"
        :config_insecure -> "#{file} must have private permissions (0600)"
        _ -> "#{file} couldn't be read or written"
      end

    if(deleted?, do: "#{id} is deleted at its PDS, but not yet removed here. ", else: "") <>
      "#{id}'s grants couldn't be revoked: #{why}. A client that holds one could use the next account saved as #{id}, so nothing was removed here: its entry, its grants and its key are as they were. " <>
      if(reason == :config_busy,
        do: "Run the same command again.",
        else: "Fix that file, then run the same command again."
      )
  end

  defp message(:config_busy),
    do: "Another account setup command is saving this file. Retry after it finishes."

  defp message(:config_insecure), do: "The account file must have private permissions (0600)."

  defp message(:config_symlink),
    do: "Select the actual private account file, not a symbolic link."

  defp message(:config_corrupt),
    do: "The account file is invalid. Preserve it and restore a valid configuration."

  defp message(:config_unavailable),
    do: "Cannot access the account file. Check --file and its directory permissions."

  defp message(:not_found), do: "No account has that name. Use list to see saved accounts."

  defp message({:inbox_unreadable, :reader_removal_failed}),
    do:
      "Your choice is recorded, so at_mcp won't add the reader again. Removing it failed; run the same command again to take it off."

  defp message({:inbox_unreadable, :reader_still_listed}),
    do:
      "The town AppView is still listed among this inbox's members after the removal. It is recorded as removed, so at_mcp won't list it again; run the same command again to take it off."

  defp message({:inbox_unreadable, :reader_record_invalid}),
    do:
      "Nothing was removed: at_mcp's record of which accounts took the town AppView off their invite inbox (#{AtMcp.Spaces.reader_record_path()}) isn't valid, and at_mcp left it untouched. Don't delete it: without it, no account's removal holds, and the reader comes back on the next inbox. Restore a valid copy that keeps the removals, or rebuild it as {\"version\":1,\"accounts\":{},\"removed\":[...]} with the DID of every account that took the reader off, then run the same command again."

  defp message({:inbox_unreadable, :config_busy}),
    do:
      "Nothing was removed: another at_mcp process is writing its record of which accounts took the town AppView off their invite inbox (#{AtMcp.Spaces.reader_record_path()}). Try again in a moment."

  defp message({:inbox_unreadable, reason}),
    do:
      "Couldn't read this account's invite inbox (#{reason_said(reason)}). It needs the account's sign-in for groups and notes: at_mcp-accounts login NAME, or a login key."

  defp message(:release_required),
    do: "Run connection through the built release's at_mcp-accounts command."

  defp message(:invalid_transport), do: "Choose --transport http or --transport stdio."

  defp message(reason) when is_atom(reason), do: Atom.to_string(reason)
end
