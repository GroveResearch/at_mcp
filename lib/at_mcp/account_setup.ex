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
    invite: :string,
    code_stdin: :boolean,
    note: :string,
    resume: :boolean,
    retire_password: :boolean,
    keep_app_passwords: :boolean,
    keep_password: :boolean
  ]

  # Asked for, the usage is an answer, not an error.
  def main(args) when args in [["--help"], ["-h"], ["help"]] do
    IO.puts(message(:usage))
  end

  def main(args) do
    # Backend diagnostics can contain credentials or response bodies. This
    # command reports bounded errors and never starts AtMcp's service tree.
    Logger.configure(level: :none)
    {:ok, _} = Application.ensure_all_started(:proto_rune)

    case execute(args) do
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

  # An agent joining by asking its principal (`AtMcp.Join`): a new login key
  # here, a signup at the PDS naming the principal (and the code they made,
  # if any), and the account saved as waiting for them. The handle is NAME
  # under the PDS's first handle domain, or --handle. `--resume` finishes it
  # once the principal approves it in the app; `--cancel` forgets it here.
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
        with {:ok, opts} <- code_from_stdin(opts, dependencies),
             do: sign_up(id, opts, dependencies)
    end
  end

  # A stopped agent's way back: a new login key here, a link for its
  # principal to enroll it with, and the account's key file replaced once
  # the new key signs in. On a machine with no entry for NAME, --did names
  # the agent: its PDS and handle come from its DID document, and the
  # account is saved once the new key signs in.
  defp dispatch(["repair", id], opts, dependencies), do: repair_paired(id, opts, dependencies)

  # A new login key for an agent whose key a principal replaced
  # (`AtMcp.KeyRequest`): filed with the principal's Replace key code;
  # --resume saves it once a principal approved it; --cancel forgets it.
  defp dispatch(["request-key", id], opts, dependencies) do
    filing = opts[:code] || opts[:principal]

    cond do
      # NAME names files in the key folder: checked before any path is made.
      name_valid(id, "given") != :ok ->
        {:error, :invalid_account}

      (opts[:resume] || opts[:cancel]) && filing ->
        {:error, :key_request_flags}

      opts[:resume] && opts[:cancel] ->
        {:error, :key_request_flags}

      # Every replacement starts with a principal's Replace key: there is
      # no key request from a session (#545, ReplaceKeyRequired).
      opts[:password_stdin] ->
        {:error, :key_request_flags}

      is_nil(opts[:resume] || opts[:cancel] || opts[:code]) ->
        {:error, {:key_request_code_required, id}}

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
         {:ok, current} <- find(accounts, id),
         {:ok, password} <-
           password(
             opts,
             dependencies,
             "The account's own password, not an app password (hidden; it isn't stored): ",
             # A real password may begin or end with spaces: only the
             # line's end goes.
             &String.trim_trailing(&1, "\n")
           ),
         {:ok, session} <- login(current["handle"], password, current["service"], dependencies),
         :ok <-
           if(ProtoRune.Session.did(session) == current["did"],
             do: :ok,
             else: {:error, :account_identity_changed}
           ),
         {:ok, enrolled} <-
           pairing(dependencies, fn deps ->
             enroll = Keyword.get(dependencies, :enroll_root_key, &AtMcp.Spaces.enroll_root_key/2)

             enroll.(session,
               helper: deps.helper,
               accounts_file: path(opts),
               retire_password: opts[:retire_password] == true,
               keep_app_passwords: opts[:keep_app_passwords] == true
             )
           end) do
      signs_in? = match?({:ok, _}, key_login(current["did"], enrolled.key_file, dependencies))
      saved? = is_list(enrolled.saved_as) and id in enrolled.saved_as
      old = current["key_file"]
      moved? = is_binary(old) and old != enrolled.key_file

      {:ok,
       %{
         account:
           public(if(saved?, do: Map.put(current, "key_file", enrolled.key_file), else: current)),
         key_file: enrolled.key_file,
         key_saved: saved?,
         fingerprint: enrolled.fingerprint,
         enrolled_at: enrolled.enrolled_at,
         signs_in_with_key: signs_in?,
         message:
           "The agent now owns itself: it holds its own root key, made on this machine and kept at key_file, enrolled at its PDS. The key is a root credential, as the account's password is: it signs the agent in and approves its sessions with no browser and no one else." <>
             if(is_binary(old),
               do:
                 " It replaced the key the account had before, the one its principal approved included; that key no longer works.",
               else: " It replaces any key the account had, one its principal approved included."
             ) <>
             if(opts[:retire_password],
               do:
                 " The account's password is retired: it no longer signs in, so the key is the account's only root." <>
                   if(opts[:keep_app_passwords],
                     do: " Every password session was signed out; the app passwords were kept.",
                     else:
                       " Retiring it also signed out every password and app-password session and deleted the app passwords (--keep-app-passwords keeps them), so an app password stored here no longer works: forget-password #{id} removes it."
                   ) <>
                   " The account's email can still reset the password; if it is reset, this key stops working. A principal the PDS records can still stop the agent.",
               else:
                 " The password stays a root credential too: whoever holds it can still replace this key, so keep it offline (it wasn't stored here); --retire-password retires it. If the password is changed or reset, this key stops working: run own-key #{id} again with the new password. A principal the PDS records can still stop the agent."
             ) <>
             if(saved?,
               do: "",
               else:
                 " The accounts file wasn't updated: save it with key #{id} --key-file #{enrolled.key_file}."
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
             ),
         next: reload_message()
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # A login key for any account, a person's included (the PDS's enrollKey,
  # open to any account's root session): own-key's enrollment from the
  # account's own password, said without the agent's framing. Once the key
  # signs the account in here, the stored app password is dropped from the
  # accounts file (as forget-password does), so signing in uses the key;
  # --keep-password keeps it. The password itself isn't retired: it stays
  # the account's other root credential.
  defp dispatch(["add-key", id], opts, dependencies) do
    with :ok <-
           if(opts[:retire_password] || opts[:keep_app_passwords],
             do: {:error, :add_key_retire},
             else: :ok
           ),
         {:ok, before} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find(before, id),
         {:ok, result} <- dispatch(["own-key", id], opts, dependencies) do
      forgot? =
        result.signs_in_with_key and result.key_saved and !opts[:keep_password] and
          Map.has_key?(current, "password") and
          match?({:ok, _}, forget_stored_password(path(opts), id))

      {:ok,
       result
       |> Map.put(:password_forgotten, forgot?)
       |> Map.put(:message, add_key_message(id, current, result, forgot?, opts))}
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
    with {:ok, removed} <- AccountConfig.remove(path(opts), id) do
      # A grant names an account. Leaving one behind for an account that no
      # longer exists leaves a credential that would start working again the
      # moment the name is reused.
      revoked =
        case AtMcp.Grants.revoke_account(id, path: grants_path(opts)) do
          {:ok, count} -> count
          _ -> 0
        end

      # Its OAuth session ends too, at its server where it answers: said as
      # it happened, never assumed.
      session_revoked = is_binary(removed["did"]) and logout(removed["did"], dependencies)

      {:ok,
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
       }}
    end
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

  # --- joining: setup --principal [--code], --resume, --cancel ---

  # --code-stdin: the code as one line of standard input, trimmed, as
  # --password-stdin reads a password, so a code that lets an agent in
  # under someone stays out of the process list and shell history.
  defp code_from_stdin(opts, dependencies) do
    cond do
      not Keyword.get(opts, :code_stdin, false) ->
        {:ok, opts}

      is_binary(opts[:code]) ->
        {:error, :code_given_twice}

      true ->
        read = Keyword.get(dependencies, :code, fn -> IO.read(:stdio, :line) end)

        case read.() do
          line when is_binary(line) or is_list(line) ->
            case line |> to_string() |> String.trim() do
              "" -> {:error, :code_stdin_empty}
              code -> {:ok, Keyword.put(opts, :code, code)}
            end

          _ ->
            {:error, :code_stdin_empty}
        end
    end
  end

  # The key a signup is made with, kept under NAME until the PDS has answered
  # an account for it: a retry with the same NAME asks with the same key, and
  # the PDS answers the same account (same key and handle).
  defp join_key_file(id), do: Path.join(AtMcp.Spaces.keys_dir(), "join-#{id}.json")

  # One signup per NAME at a time: two at once would each make a key at
  # `join-NAME.json`, and the account saved for one could hold the other's.
  defp sign_up(id, opts, dependencies) do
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

  # Who to ask and with which code. What the person gave is pasted as it
  # is: an agent invite alone names them (the PDS knows whose it is), so
  # `--code delve-town-abcde-fghij` needs no --principal, and the principal
  # is left out of the signup; `--code "ABCD-EFGH-JKLM for @mira.delve.town"`
  # names them too. An older inbox code alone needs --principal, which the
  # PDS says. A
  # handle in the string other than --principal's is refused before anything
  # is made.
  defp principal_and_code(id, opts) do
    given = opts[:principal]

    cond do
      # A plain Town invite: no one to ask, the account active at once.
      is_binary(opts[:invite]) and (is_binary(given) or is_binary(opts[:code])) ->
        {:error, :invite_with_principal}

      # A note is for a principal, and an invite has none to read it.
      is_binary(opts[:invite]) and is_binary(opts[:note]) ->
        {:error, :invite_with_note}

      is_binary(opts[:invite]) and String.trim(opts[:invite]) == "" ->
        {:error, :invite_blank}

      is_binary(opts[:invite]) ->
        {:ok, nil, String.trim(opts[:invite])}

      true ->
        principal_and_code_given(id, given, opts)
    end
  end

  defp principal_and_code_given(id, given, opts) do
    case AtMcp.Join.read_given(opts[:code]) do
      {nil, nil} when is_nil(given) ->
        {:error, {:principal_missing, id}}

      # Sent without a principal, whatever its shape: a PDS without Town
      # invites mints agent invites shaped as the older inbox codes, and
      # the PDS says (InviteRequired, InvalidCode) when one names nobody.
      {code, nil} when is_nil(given) ->
        {:ok, nil, code}

      {code, nil} ->
        {:ok, given, code}

      {code, named} ->
        if is_nil(given) or AtMcp.Join.same_principal?(named, given),
          do: {:ok, named, code},
          else: {:error, {:code_principal_mismatch, named, given}}
    end
  end

  defp sign_up_locked(id, opts, dependencies) do
    pending_key = join_key_file(id)
    # A key kept from an earlier try: this one is its retry.
    had_key = File.exists?(pending_key)
    first_invite = is_binary(opts[:invite]) and not had_key

    with :ok <- node_ready(dependencies, :always),
         :ok <- if(opts[:force], do: {:error, :force_without_cancel}, else: :ok),
         {:ok, principal, code} <- principal_and_code(id, opts),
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
         :ok <- invite_marked(id, opts),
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
                   handle: handle,
                   principal: principal,
                   code: code,
                   invite: is_binary(opts[:invite]),
                   # A key kept from an earlier try: its answer was lost.
                   retry: File.exists?(pending_key),
                   note: opts[:note],
                   key_file: pending_key
                 },
                 deps
               )
             end
           end),
         # An --invite's account is active by design (`joined_active/4`); a
         # join naming a principal answered active was approved while a lost
         # answer was retried (`joined_approved/6`). Only a code sent alone
         # and answered active is a plain invite here.
         :ok <-
           if(is_binary(opts[:invite]) or is_binary(principal),
             do: :ok,
             else: not_active_at_once(id, joined, service, pending_key)
           ),
         key_file = AtMcp.Spaces.key_path(joined.did),
         account = %{
           "id" => id,
           "handle" => joined.handle,
           "did" => joined.did,
           "service" => service,
           "key_file" => key_file
         },
         :ok <- AccountConfig.validate(account),
         # Only an invite's account is active with no one to ask (any other
         # active answer stopped at `not_active_at_once/4` above).
         :wait <-
           (cond do
              joined.status != "active" -> :wait
              is_binary(opts[:invite]) -> {:active, account}
              true -> {:approved, account, principal, joined, service}
            end),
         entry = %{
           "id" => id,
           "principal" => joined.principal,
           "principal_handle" => principal || joined[:principal_handle] || joined.principal,
           "expires_at" => joined.expires_at,
           # The key code the principal types on their approval card, said again
           # by --resume and by every call while it waits.
           "fingerprint" => joined.fingerprint
         },
         # Waiting is recorded before the account is saved, so a start never
         # finds the account without it and signs in.
         :ok <- join_recorded(AtMcp.Join.Pending.put(joined.did, entry), pending_key),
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
      # retry goes.
      File.rm(pending_key)
      line = AtMcp.Join.pending_line(entry, joined.expires_at)
      # Who was asked: as given, or the principal the invite named, by
      # handle where its PDS says it.
      principal =
        cond do
          principal -> principal
          joined[:principal_handle] -> "@#{joined.principal_handle} (#{joined.principal})"
          joined.principal -> joined.principal
          true -> "the person whose invite this is"
        end

      # With an invite alone, the invite names who approves: said, for the
      # operator to check it is the person who gave them the code.
      check =
        if (is_nil(opts[:principal]) and code) &&
             !match?({_, named} when is_binary(named), AtMcp.Join.read_given(opts[:code])),
           do:
             " The invite names #{principal} as this agent's principal: check that is who gave you the code before you send them the key code; whoever approves becomes its principal.",
           else: ""

      %{
        account: public(saved),
        status: joined.status,
        principal: joined.principal,
        expires_at: joined.expires_at,
        fingerprint: joined.fingerprint,
        invited: is_binary(opts[:code]),
        file: path(opts),
        key_file: key_file,
        message:
          "Asked #{principal} to let @#{joined.handle} in#{if code, do: ", with their code", else: ""}. The account exists, switched off until they approve it in the app (their Agents page, or approve_request if they are an agent)." <>
            check <> " " <> line
      }
      |> Map.merge(finish_setup(saved, opts, dependencies))
      # The reload's own word for the account ("unavailable", waiting) stays
      # in applied_note and reason; `status` is the signup's: pendingApproval.
      |> Map.put(:status, joined.status)
      |> then(fn result ->
        # What finish_setup says is left stays; otherwise what comes next is
        # the principal's approval.
        Map.put(
          result,
          :next,
          "Waiting for #{principal}. " <>
            if(Map.has_key?(result, :left),
              do: result.next <> " ",
              else:
                "Give the agent's MCP client its entry now (mcp_file holds it whole, grant included): until they approve, every call answers that it is waiting. "
            ) <>
            "Once they have approved it, run at_mcp-accounts setup #{id} --resume."
        )
      end)
      |> then(&{:ok, &1})
    else
      {:active, account} ->
        joined_active(account, pending_key, opts, dependencies)

      {:approved, account, principal, joined, service} ->
        joined_approved(
          id,
          account,
          principal,
          {joined, service},
          pending_key,
          opts,
          dependencies
        )

      # A first --invite try the PDS refused: nothing was made, so its key
      # and note go, and a corrected invite starts afresh (not as a retry).
      {:error, %AtMcp.Effects.Failure{kind: :refused}} = refused
      when first_invite ->
        File.rm(pending_key)
        File.rm(invite_file(pending_key))
        refused

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :usage}
    end
  end

  # A join naming a principal that the PDS answered active: approved while
  # an earlier answer was lost and this retry asked with the same key, if
  # the PDS names a principal for it (getJoinStatus). Then it is saved as
  # --resume saves an approved join (its key in place, the account with its
  # wake and connection), nothing recorded as waiting, and who approved it
  # is said. An account the PDS names no principal for, or one this NAME's
  # earlier try found active from a plain invite (its .active note), is a
  # plain invite's account: nobody approved it (`not_active_at_once/4`).
  defp joined_approved(id, account, principal, {joined, service}, pending_key, opts, dependencies) do
    named =
      if File.exists?(plain_made_file(id)) do
        :plain
      else
        case join_status(dependencies, account) do
          {:ok, %{principal: "did:" <> _ = p}} -> {:read, p}
          {:ok, %{status: "active"}} -> :plain
          _ -> :unread
        end
      end

    if named == :plain,
      do: not_active_at_once(id, joined, service, pending_key),
      else: save_approved(account, principal, named, pending_key, opts, dependencies)
  end

  defp save_approved(account, principal, named, pending_key, opts, dependencies) do
    with {:ok, saved} <- save_active(account, pending_key, opts) do
      checked =
        case named do
          {:read, p} when p == principal ->
            " The PDS names #{p} as its principal, as asked."

          {:read, p} ->
            if String.starts_with?(principal, "did:"),
              do:
                " The PDS names #{p} as its principal, not #{principal} as asked: check with them which account approved it.",
              else: " The PDS names #{p} as its principal (asked as #{principal})."

          :unread ->
            " Who the PDS names as its principal couldn't be read now: get_principals says it once the agent runs."
        end

      %{
        account: public(saved),
        status: "active",
        principal: with({:read, p} <- named, do: p, else: (_ -> principal)),
        invited: is_binary(opts[:code]),
        file: path(opts),
        key_file: account["key_file"],
        message:
          if(named == :unread,
            do:
              "The PDS answered @#{account["handle"]}'s account, active, to this try with the same key as an earlier one whose answer was lost: most likely #{principal} approved it meanwhile. Its key signs it in.",
            else:
              "Approved: #{principal} let @#{account["handle"]} in while the answer to an earlier try was lost; this try asked with the same key, and the PDS answered its account, active. Its key signs it in."
          ) <>
            checked
      }
      |> Map.merge(finish_setup(saved, opts, dependencies))
      |> Map.put(:status, "active")
      |> then(&{:ok, &1})
    end
  end

  # A plain invite's account (`setup --invite`): active at once, with no one
  # to approve it, so nothing is recorded as waiting; its key goes in its
  # place and the account is saved and started as any key account.
  defp joined_active(account, pending_key, opts, dependencies) do
    with {:ok, saved} <- save_active(account, pending_key, opts) do
      %{
        account: public(saved),
        status: "active",
        principal: nil,
        invited: true,
        file: path(opts),
        key_file: account["key_file"],
        message:
          "@#{account["handle"]} is on Delvetown: its account is active now, made with the invite, and signs in with its own login key (kept at key_file). It has no password and no email: the key is its only credential, so keep key_file safe and backed up. No one is its principal; it can ask someone later with request_principal."
      }
      |> Map.merge(finish_setup(saved, opts, dependencies))
      |> Map.put(:status, "active")
      |> then(&{:ok, &1})
    end
  end

  # An account the PDS made active at once (a plain Town invite, which at_mcp
  # can't tell from an agent invite before sending) isn't a join waiting for
  # anyone, and nobody approved it: it isn't saved as one. Its kept key is
  # its only login key, so a note beside it says the account exists, and
  # --cancel never discards it (`find_or_unsaved/2`).
  defp not_active_at_once(id, %{status: "active"} = joined, service, pending_key) do
    made = %{"did" => joined.did, "handle" => joined.handle, "service" => service}
    # No secret in it, and written under the signup's lock; kept private as
    # the key beside it is. Unwritten, --cancel couldn't tell the key is an
    # active account's: said, so the operator keeps it by hand.
    case File.write(plain_made_file(id), Jason.encode!(made)) do
      :ok ->
        _ = File.chmod(plain_made_file(id), 0o600)
        {:error, {:plain_invite_made, id, joined.did, joined.handle, pending_key}}

      {:error, _} ->
        {:error, {:plain_invite_made_unmarked, id, joined.did, joined.handle, pending_key}}
    end
  end

  defp not_active_at_once(_id, _joined, _service, _pending_key), do: :ok

  # An active account's key into its place and the account saved; the kept
  # key, and the notes beside it, go.
  defp save_active(account, pending_key, opts) do
    with {:ok, saved} <-
           install_key(
             pending_key,
             account["key_file"],
             account["did"],
             false,
             fn -> save_paired(path(opts), account) end,
             fn -> saved_with(path(opts), account["did"], account["key_file"]) end
           ) do
      File.rm(pending_key)
      File.rm(invite_file(pending_key))
      File.rm(plain_made_file_for(pending_key))
      {:ok, saved}
    end
  end

  defp plain_made_file(id), do: join_key_file(id) <> ".active"
  defp plain_made_file_for(pending_key), do: pending_key <> ".active"

  # An --invite signup under way: noted beside its key before anything is
  # sent, so while its outcome isn't known (a lost answer, a retry refused
  # InvalidCode) --cancel never discards the key, which may be an active
  # account's only one (`find_or_unsaved/2`). Removed once it is saved.
  defp invite_file(pending_key), do: pending_key <> ".invite"

  defp invite_marked(id, opts) do
    if is_binary(opts[:invite]) do
      marker = invite_file(join_key_file(id))

      with :ok <- File.mkdir_p(Path.dirname(marker)),
           :ok <- File.write(marker, "") do
        _ = File.chmod(marker, 0o600)
        :ok
      else
        _ -> {:error, {:join_not_recorded, :invite_marker, join_key_file(id)}}
      end
    else
      marker = invite_file(join_key_file(id))

      cond do
        # An --invite signup whose outcome isn't known keeps its key: it may
        # be an active account's only one, which another signup would
        # refuse (KeyInUse) or lead to discarding. Finished with --invite.
        File.exists?(marker) and File.exists?(join_key_file(id)) ->
          {:error, {:invite_key_kept, id, join_key_file(id)}}

        true ->
          _ = File.rm(marker)
          :ok
      end
    end
  end

  # NAME is free, or is this installation's own pending join (asked again:
  # say where it stands rather than ask twice).
  defp not_saved_yet(accounts, id) do
    case Enum.find(accounts, &(&1["id"] == id)) do
      nil ->
        :ok

      account ->
        if AtMcp.Join.Pending.get(account["did"]),
          do: {:error, {:join_waiting, id}},
          else: {:error, :duplicate_id}
    end
  end

  defp join_recorded(:ok, _pending_key), do: :ok

  defp join_recorded({:error, reason}, pending_key),
    do: {:error, {:join_not_recorded, reason, pending_key}}

  defp resume_join(id, opts, dependencies) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find(accounts, id),
         did = current["did"],
         entry when is_map(entry) <- AtMcp.Join.Pending.get(did) || {:error, {:not_joining, id}},
         {:ok, state} <- join_status(dependencies, current) do
      case state.status do
        "active" ->
          with :ok <- node_ready(dependencies, :always),
               {:ok, _verified} <- key_login(did, current["key_file"], dependencies),
               :ok <- AtMcp.Join.Pending.delete(did) do
            applied = finish_reload(dependencies, id, did)

            {:ok,
             %{
               account: public(current),
               status: "active",
               principal: state.principal || entry["principal"],
               message:
                 "Approved: #{entry["principal_handle"] || entry["principal"] || state.principal || "its principal"} let @#{current["handle"]} in. Its key signs it in, and its principal is on its identity (agent-of).",
               next:
                 case applied do
                   {:ok, _} -> "Done: the service runs it now."
                   _ -> reload_message()
                 end
             }
             |> Map.merge(applied_result(applied))}
          end

        "pendingApproval" ->
          {:ok,
           %{
             account: public(current),
             status: "pendingApproval",
             expires_at: state.expires_at || entry["expires_at"],
             fingerprint: entry["fingerprint"],
             message:
               "Still waiting: " <>
                 AtMcp.Join.pending_line(entry, state.expires_at || entry["expires_at"]),
             next: "Run the same command again once they have approved it."
           }
           # A waiting record from before key codes were kept has none.
           |> then(&if(&1.fingerprint, do: &1, else: Map.delete(&1, :fingerprint)))}

        "lapsed" ->
          {:error, {:join_lapsed, id, entry}}
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :usage}
    end
  end

  # Forgets a join that is still waiting (or lapsed): the entry, its key and
  # the waiting record. The PDS's account stays switched off and lapses on
  # its own after 7 days; if the principal approves it meanwhile, it has no
  # key anywhere, and they delete it.
  defp cancel_join(id, opts, dependencies) do
    with {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current} <- find_or_unsaved(accounts, id),
         did = current["did"],
         %{} <- AtMcp.Join.Pending.get(did) || {:error, {:not_joining, id}},
         # An agent its principal approved runs on this key: never taken.
         :ok <- not_approved(id, current, dependencies),
         {:ok, _} <- AccountConfig.remove(path(opts), id),
         :ok <- AtMcp.Join.Pending.delete(did) do
      if is_binary(current["key_file"]), do: File.rm(current["key_file"])
      AtMcp.Grants.revoke_account(id, path: grants_path(opts))

      _ = File.rm(join_key_file(id))

      {:ok,
       %{
         account: public(current),
         status: "cancelled",
         message:
           "Forgotten here: the account entry, its login key and its grants. The PDS keeps the switched-off account until the request lapses (7 days after it was made), then deletes it. If the principal approves it before then, it exists with no key anywhere: ask them to delete it.",
         next: reload_message()
       }}
    else
      {:error, {:join_key_discarded, _} = discarded} ->
        {:ok, %{status: "discarded", message: message(discarded)}}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :usage}
    end
  end

  # Where the account's join stands at its PDS (`AtMcp.Join.status/3`),
  # for --resume and --cancel alike. The PDS's refusal names itself
  # (AccountNotFound) in its body, which the pairing's plain GET drops, so
  # the GET that keeps it is used.
  defp join_status(dependencies, current) do
    status = Keyword.get(dependencies, :join_status, &AtMcp.Join.status/3)

    pairing(dependencies, fn deps ->
      deps =
        if Keyword.has_key?(dependencies, :pairing),
          do: deps,
          else: %{deps | get_json: &AtMcp.Join.get_json/1}

      status.(current["service"], current["did"], deps)
    end)
  end

  # A signup whose outcome wasn't known leaves only its kept key
  # (`join-NAME.json`) and no account: --cancel discards that key, so the
  # next setup starts with a new one (another principal or handle).
  defp find_or_unsaved(accounts, id) do
    case find(accounts, id) do
      {:ok, _} = found ->
        found

      error ->
        cond do
          # An account made active at once with this key: never discarded.
          File.exists?(plain_made_file(id)) ->
            case Jason.decode(File.read!(plain_made_file(id))) do
              {:ok, %{"did" => did, "handle" => handle}} ->
                {:error, {:plain_invite_made, id, did, handle, join_key_file(id)}}

              _ ->
                {:error, {:plain_invite_made, id, nil, nil, join_key_file(id)}}
            end

          # An --invite signup whose outcome isn't known: its key may be an
          # active account's only one.
          File.exists?(join_key_file(id)) and File.exists?(invite_file(join_key_file(id))) ->
            {:error, {:invite_key_kept, id, join_key_file(id)}}

          File.exists?(join_key_file(id)) ->
            discard_kept_key(id)

          true ->
            error
        end
    end
  end

  # Under the signup's lock, so a cancel never takes the key of a signup
  # running now.
  defp discard_kept_key(id) do
    lock = join_key_file(id) <> ".lock"

    case AtMcp.NativeLock.flock(lock, wait: false, monitor_owner: false) do
      {:ok, held} ->
        try do
          File.rm(join_key_file(id))
          {:error, {:join_key_discarded, id}}
        after
          AtMcp.NativeLock.unflock(held)
        end

      {:error, :eagain} ->
        {:error, :pairing_busy}

      _ ->
        {:error, :pairing_state_unreadable}
    end
  end

  # The PDS's own word: an agent already let in is never cancelled here, and
  # one whose state can't be read now isn't either.
  defp not_approved(id, current, dependencies) do
    case join_status(dependencies, current) do
      {:ok, %{status: "active"}} ->
        _ = AtMcp.Join.Pending.delete(current["did"])
        {:error, {:join_already_active, id}}

      {:ok, _} ->
        :ok

      # Gone at the PDS (lapsed and deleted): nothing there to keep.
      {:error, %AtMcp.Effects.Failure{detail: :join_account_gone}} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- a new login key asked of the principals: request-key NAME ---

  # The requested key, kept under NAME until a principal approves it and it
  # signs in: asking again asks with the same key (the PDS holds one per
  # agent, so the same key again replaces itself).
  defp key_request_file(id), do: Path.join(AtMcp.Spaces.keys_dir(), "request-key-#{id}.json")

  # The DID the requested key was filed for, beside it: --resume saves the
  # key only for that agent, since the PDS's AgentStopped and AgentPaused
  # say the key is enrolled on *some* account, found by the key itself.
  defp key_request_meta(id), do: key_request_file(id) <> ".did"

  defp key_request_for(id, did) do
    meta = key_request_meta(id)

    case File.read(meta) do
      {:ok, ^did} ->
        :ok

      {:ok, other} ->
        {:error, {:key_request_other_agent, id, String.trim(other), did}}

      {:error, :enoent} ->
        if File.exists?(key_request_file(id)),
          do: {:error, {:key_request_other_agent, id, "an unknown agent", did}},
          else: write_meta(meta, did)

      {:error, _} ->
        {:error, {:key_request_meta_unusable, meta}}
    end
  end

  # A DID record left by a run that made no key (it stopped, or was refused,
  # before the key existed) binds nothing: it goes, so a retry with a
  # corrected --did isn't refused for a key that never was.
  defp drop_stale_meta(id) do
    if not File.exists?(key_request_file(id)), do: _ = File.rm(key_request_meta(id))
    :ok
  end

  defp write_meta(meta, did) do
    with :ok <- File.mkdir_p(Path.dirname(meta)),
         :ok <- File.write(meta, did),
         :ok <- File.chmod(meta, 0o600) do
      :ok
    else
      _ -> {:error, {:key_request_meta_unusable, meta}}
    end
  end

  # One request-key run per NAME at a time: two at once would each make a
  # key at the same path, and --resume could save one the other just filed.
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
         {:ok, code, principal, for_agent} <- key_request_code(opts),
         {:ok, accounts} <- AccountConfig.load(path(opts)),
         {:ok, current, _new?} <- repair_target(accounts, id, opts, dependencies),
         # The line's `for` names this agent, or nothing is made or sent.
         :ok <-
           if(for_agent,
             do:
               pairing(dependencies, fn deps ->
                 AtMcp.KeyRequest.same_agent(current["service"], current["did"], for_agent, deps)
               end),
             else: :ok
           ),
         :ok <- drop_stale_meta(id),
         :ok <- key_request_for(id, current["did"]),
         {:ok, filed} <- file_key_with_code(current, pending, principal, code, dependencies) do
      who =
        if filed.principals != [],
          do: Enum.join(filed.principals, ", "),
          else: "its principals"

      {:ok,
       %{
         account: public(current),
         status: "pendingApproval",
         key_code: filed.key_code,
         login_key: filed.login_key,
         principals: filed.principals,
         pending_key_file: pending,
         message:
           "Asked #{who} for a new login key for @#{current["handle"]}. Key code: #{filed.key_code}. " <>
             "Tell them this code by another channel than the request (not as this agent): they type it on their approval card, and Approve works only when it matches. " <>
             "The new key stays at #{pending} on this machine and signs nothing in until a principal approves it; the PDS holds the request for 7 days. " <>
             "The agent stays stopped until then (Replace key stopped it); any principal's approval of this key lifts that stop, and no other.",
         next:
           "Send the key code #{filed.key_code}. Once a principal has approved it, run at_mcp-accounts request-key #{id} --resume#{did_flag(current, accounts)}."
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
        else: " --did #{current["did"]}"
      )

  # The replacement code, as the web's copy button gives it ("Code
  # ABCD-EFGH-JKLM for @agent from @principal", `AtMcp.KeyRequest.read_code/1`),
  # or bare with --principal. `for_agent` is the line's agent.
  defp key_request_code(opts) do
    given = opts[:principal]

    case AtMcp.KeyRequest.read_code(opts[:code]) do
      {:error, reason} ->
        {:error, reason}

      {:bare, _code} when is_nil(given) ->
        {:error, :key_request_principal_missing}

      {:bare, code} ->
        {:ok, code, given, nil}

      {:line, code, agent, named} ->
        if is_nil(given) or AtMcp.Join.same_principal?(named, given),
          do: {:ok, code, named, agent},
          else: {:error, {:code_principal_mismatch, named, given}}
    end
  end

  defp file_key_with_code(current, pending, principal, code, dependencies) do
    file = Keyword.get(dependencies, :file_key_request, &AtMcp.KeyRequest.file/5)

    pairing(dependencies, fn deps ->
      file.(
        current["service"],
        current["did"],
        %{principal: principal, code: code},
        pending,
        deps
      )
    end)
  end

  # The requested key signs in once a principal approved it: then it takes
  # the place of the account's key (as repair's does: over a key it had, in
  # one rename), or is saved as a new entry (--did) or as a keyless entry's
  # first key. Before approval it doesn't sign in, and the PDS says no more
  # than that to an agent.
  defp resume_key_request(id, opts, dependencies) do
    pending = key_request_file(id)

    with_key_request_lock(id, fn ->
      with :ok <- node_ready(dependencies, :always),
           :ok <- if(File.exists?(pending), do: :ok, else: {:error, {:no_key_request, id}}),
           {:ok, accounts} <- AccountConfig.load(path(opts)),
           {:ok, current, new?} <- repair_target(accounts, id, opts, dependencies),
           :ok <- key_request_for(id, current["did"]),
           {:ok, did_key} <- pairing(dependencies, &AtMcp.KeyRequest.did_key(pending, &1)) do
        did = current["did"]
        key_code = AtMcp.KeyRequest.key_code(did, did_key)
        check = Keyword.get(dependencies, :key_login, &check_key/2)

        case check.(did, pending) do
          {:ok, %{did: ^did}} ->
            finish_key_request(opts, current, new?, pending, key_code, :signed_in)

          {:ok, _other} ->
            {:error, :account_identity_changed}

          # Installed, and the agent is stopped by someone else's stop: the
          # PDS found the account by this key (`AgentStopped` is said only
          # for a key it holds for an account), so the key is the agent's
          # now and the old one is revoked. Saved, so it runs once started.
          # The helper keeps the PDS's error name in its message only.
          {:error, %AtMcp.Effects.Failure{detail: "key_refused", message: m}}
          when is_binary(m) ->
            if String.contains?(m, "(AgentStopped)"),
              do: finish_key_request(opts, current, new?, pending, key_code, :stopped),
              else: {:ok, key_request_waiting(id, current, accounts, key_code, pending)}

          {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} ->
            {:ok, key_request_waiting(id, current, accounts, key_code, pending)}

          # Installed, and the agent paused (its principal's account is
          # deactivated): said only for a key the PDS holds for an account,
          # as AgentStopped is. Saved; it runs once the pause lifts.
          {:error, %AtMcp.Effects.Failure{detail: "AgentPaused"}} ->
            finish_key_request(opts, current, new?, pending, key_code, :paused)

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

  defp key_request_waiting(id, current, accounts, key_code, pending),
    do: %{
      account: public(current),
      status: "pendingApproval",
      key_code: key_code,
      pending_key_file: pending,
      message:
        "Not approved yet: the requested key doesn't sign @#{current["handle"]} in. Key code: #{key_code}, which a principal types on their approval card. A request declined, or lapsed after 7 days, looks the same from here: the PDS doesn't tell the agent which.",
      next:
        "Run the same command again once a principal has approved it. To ask again with a new key, run at_mcp-accounts request-key #{id} --cancel first#{did_flag(current, accounts)}."
    }

  defp finish_key_request(opts, current, new?, pending, key_code, how) do
    did = current["did"]
    key_file = current["key_file"] || AtMcp.Spaces.key_path(did)

    # As repair's: under the DID's lock, over the account's own key when it
    # has one (the PDS revoked that one when it installed this), never over
    # another file otherwise, and taken back if the save fails.
    with {:ok, saved} <-
           install_key(
             pending,
             key_file,
             did,
             new? == false,
             fn -> save_repaired(path(opts), Map.put(current, "key_file", key_file), new?) end,
             fn -> saved_with(path(opts), did, key_file) end
           ) do
      File.rm(pending)
      File.rm(pending <> ".did")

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
               "Approved and saved as its key_file: the PDS holds this key for @#{current["handle"]} and the old one no longer works. The agent is paused (its principal's account is deactivated), so it signs in only once that account is reactivated; nothing else is needed then."

             :stopped ->
               "Approved and saved as its key_file: the PDS holds this key for @#{current["handle"]} and the old one no longer works. The agent is still stopped by another stop, so it signs in only once its principal starts it (Start in the app)."
           end,
         next: reload_message()
       }}
    end
  end

  # Forgets the requested key here. The PDS keeps the request until a
  # principal approves or declines it, or 7 days pass; approved after this,
  # the agent has a key no one holds, and needs another request.
  defp cancel_key_request(id) do
    pending = key_request_file(id)

    with_key_request_lock(id, fn ->
      case File.rm(pending) do
        :ok ->
          _ = File.rm(key_request_meta(id))

          {:ok,
           %{
             status: "cancelled",
             message:
               "The requested key is deleted here. The request may still stand at the PDS (for 7 days): ask your principals to decline it, since an approval now would leave the agent with a key no one holds. request-key #{id} asks again with a new key."
           }}

        {:error, :enoent} ->
          _ = File.rm(key_request_meta(id))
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
  defp finish_setup(account, opts, dependencies) do
    id = account["id"]
    wake = finish_wake(id, opts)
    applied = finish_reload(dependencies, id, account["did"])
    connection = finish_connection(account, opts, dependencies)

    left =
      [
        match?({:error, _}, wake) && wake_command(id, opts),
        match?({:error, {:other_file, _}}, applied) &&
          "restart the service with AT_MCP_ACCOUNTS_FILE=#{path(opts)}",
        # Not when at_mcp is trying the account again by itself, nor for an
        # agent waiting for its principal: a reload changes nothing for it.
        (match?({:error, _}, applied) and
           not match?({:error, {:not_started, %{"retried" => true}}}, applied) and
           not match?({:error, {:not_started, %{"reason" => "pending_approval"}}}, applied)) &&
          "at_mcp-accounts reload",
        match?({:error, _}, connection) && connection_command(id, opts)
      ]
      |> Enum.filter(&is_binary/1)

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
      Enum.any?(rows, &(&1["status"] == "ready")) -> :ready
      rows != [] -> {:not_started, hd(rows)}
      id in List.wrap(response["unchanged"]) -> :ready
      true -> :absent
    end
  end

  defp applied_result({:ok, _}), do: %{applied: true}

  defp applied_result({:error, {:not_started, row}}),
    do:
      %{
        applied: false,
        applied_note:
          "The running service reloaded this file, but the account didn't start: " <>
            (row["message"] || row["status"] || "unavailable"),
        status: row["status"]
      }
      |> Map.merge(
        row
        |> Map.take(["reason", "message"])
        |> Map.new(fn {k, v} -> {String.to_atom(k), v} end)
      )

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
    do: "at_mcp-accounts wake #{id} --command #{shell_quote(opts[:wake])}" <> file_flag(opts)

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
        " --" <> String.replace(Atom.to_string(k), "_", "-") <> " " <> shell_quote(to_string(v))
      end)

    "at_mcp-accounts connection #{id}" <> Enum.join(flags) <> file_flag(opts)
  end

  defp file_flag(opts),
    do: if(opts[:file], do: " --file " <> shell_quote(path(opts)), else: "")

  defp shell_quote(value) do
    if value =~ ~r/\A[A-Za-z0-9_@%+=:,.\/-]+\z/,
      do: value,
      else: "'" <> String.replace(value, "'", "'\\''") <> "'"
  end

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
          " Its key is kept until #{day_clock(until)}: its PDS refuses the key alike when no agent has it and when an agent made with it was stopped, so at_mcp can't tell here that none was made. Running the same command again before then takes the pairing up and finds such an agent; after that the key goes, and an agent made with it needs repair to get a key."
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
                 "Nothing to cancel: the agent's principal already enrolled this pairing's key, so it signs in with it. Run the same repair command again without --cancel to put it in place here."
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
  defp saved_with(file, did, key_file) do
    with {:ok, accounts} <- AccountConfig.load(file),
         %{} = account <-
           Enum.find(accounts, &(&1["did"] == did and &1["key_file"] == key_file)) do
      {:ok, account}
    else
      _ -> :none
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
    plc = Application.get_env(:at_mcp, :plc_url) || "https://plc.directory"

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

  defp password(opts, dependencies, prompt \\ "App password (hidden): ", trim \\ &String.trim/1) do
    read =
      Keyword.get(dependencies, :password, fn ->
        if opts[:password_stdin] do
          IO.read(:stdio, :line)
        else
          IO.write(:stderr, prompt)
          value = :io.get_password()
          IO.write(:stderr, "\n")
          value
        end
      end)

    case read.() do
      value when is_binary(value) or is_list(value) ->
        case value |> to_string() |> trim.() do
          "" -> {:error, :password_required}
          password -> {:ok, password}
        end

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

  defp forget_stored_password(file, id) do
    with {:ok, accounts} <- AccountConfig.load(file),
         {:ok, current} <- find(accounts, id),
         do: AccountConfig.update(file, id, Map.delete(current, "password"))
  end

  defp add_key_message(id, current, result, forgot?, opts) do
    old = current["key_file"]

    "@#{current["handle"]} now holds a login key of its own, made on this machine and kept at key_file, enrolled at its PDS. The key is a root credential, as the account's password is: keep key_file safe and backed up. The password still works and wasn't stored here; keep it offline." <>
      cond do
        forgot? ->
          " The account signs in with the key from now on: the stored app password is removed from the accounts file. Reload first (the running service still uses it until then), then revoke it at the host, if nothing else uses it."

        not result.signs_in_with_key ->
          " The key didn't sign in yet here, so the stored credentials are left as they are; the running service tries the key at its next sign-in, and forget-password #{id} drops the app password once it does."

        Map.has_key?(current, "password") and opts[:keep_password] ->
          " The stored app password is kept (--keep-password); forget-password #{id} drops it, so signing in uses the key."

        Map.has_key?(current, "password") and result.key_saved ->
          " The stored app password couldn't be removed from the accounts file; forget-password #{id} drops it, so signing in uses the key."

        true ->
          " It signs in with the key from now on."
      end <>
      if(result.key_saved,
        do: "",
        else:
          " The accounts file wasn't updated: save it with key #{id} --key-file #{result.key_file}."
      ) <>
      if(is_binary(old) and old != result.key_file,
        do:
          " The old key at #{old} no longer works (the PDS replaced it), and the running service still points at it until it reloads: reload now, then delete that file.",
        else: ""
      )
  end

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
      add-key NAME [--password-stdin] [--keep-password]
                 (gives any account, a person's included, a login key of its
                 own, from its password only; it then signs in with the key.
                 An account with a key already signs in with it; a lost key
                 is replaced through its principal's Replace key)
      own-key NAME [--password-stdin] [--retire-password [--keep-app-passwords]]
                             (the account's password holder gives the agent its
                              own root key, once: then the agent owns itself)
      forget-password NAME   (removes the stored app password, once the account's
                              login key signs it in)
      login NAME|HANDLE   (an OAuth sign-in in a browser, for groups and notes)
      login NAME|HANDLE --begin                  (the same, in two steps: prints
      login NAME|HANDLE --finish --address-stdin  the link; then reads the address
                                                 the browser ended on from stdin)
      setup NAME | --name NAME --invite CODE
                 (a Town invite: the account is active at once, with its own
                 key and no one to ask)
      setup NAME | --name NAME --code "<what your person gave you>"
                 (--code-stdin reads it from one line of standard input instead,
                 out of the process list and shell history;
                 an agent invite alone, such as delve-town-abcde-fghij: it
                 names its principal; or an older code as Create showed it,
                 "ABCD-EFGH-JKLM for @mira.delve.town")
      setup NAME | --name NAME --principal HANDLE [--code CODE]
                 [--note TEXT] [--handle HANDLE] [--service URL] [--wake CMD]
                 [--transport http|stdio] [--scope read|write|manage]
                 [--format text|json] [--tools default|full] [--expires-in DAYS]
                 [--show-secret]
                 (signs the agent up with its own key and asks its person to
                 let it in, with the code they made if any; saves it as waiting, with
                 its wake command and connection)
      setup NAME --resume    (finishes it once the principal has approved it)
      setup NAME --cancel    (forgets a signup still waiting)
      repair NAME [--did DID] [--principal HANDLE] [--wait-minutes N]
                  [--cancel [--force]]
      request-key NAME --code "Code XXXX-XXXX-XXXX for @agent from @principal"
                  [--did DID] (a new login key, after a principal's Replace
                  key: the line its copy button gives, or a bare code with
                  --principal HANDLE; no session needed; prints the key code
                  they type to approve it)
      request-key NAME --resume [--did DID]   (saves the key once approved)
      request-key NAME --cancel               (forgets the requested key here)
      rotation-key NAME --did-key did:key:...
      remove NAME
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
      "No account signed in with this key yet. The key is kept, since the principal may still act or may have acted already: run the same command again to keep waiting (it first checks whether the account exists), or add --cancel to give up (once it printed a link, the key is kept for the pairing's 7 days, then discarded)."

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
      "The account was removed from the accounts file while the pairing waited, so the new key wasn't saved. The pending pairing and its key are kept: run repair NAME --did <its DID> to save it under a name again; it signs in with the same key."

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
      "A pairing for this name is pending with other details (principal, handle, service or DID). Finish it with the same command, or cancel it with --cancel (once it printed a link, its key is kept for the pairing's 7 days, then discarded)."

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
      "The agent @#{handle} (#{did}) exists, but this pairing was stopped (--cancel --force), and nothing was saved. Its key is in #{key_file}: save it with at_mcp-accounts add-agent #{id} --did #{did} --key-file #{key_file} (under another name if #{id} is taken now)."

  defp message({:found_but_stopped, "repair", id, _handle, did, key_file}),
    do:
      "The new key for #{id} (#{did}) is enrolled, but this repair was stopped (--cancel --force), and nothing was changed: #{id} keeps its old key. The new key is in #{key_file}: give it to #{id} with at_mcp-accounts key #{id} --key-file #{key_file}, or remove it."

  defp message({:found_but_cancelled, "setup", _id, handle, did, until}) when is_integer(until),
    do:
      "The agent @#{handle} (#{did}) exists, but this pairing was cancelled: run the same command again before #{day_clock(until)} to save it; after that it needs repair."

  defp message({:found_but_cancelled, "setup", id, handle, did, _}),
    do:
      "The agent @#{handle} (#{did}) exists, but this pairing was cancelled and its key is gone: give it one with at_mcp-accounts repair #{id} --did #{did}."

  defp message({:found_but_cancelled, "repair", id, _handle, did, until})
       when is_integer(until),
       do:
         "The new key for #{id} (#{did}) is enrolled, but this repair was cancelled: run at_mcp-accounts repair #{id} again before #{day_clock(until)} to put it in place; until then #{id} keeps its old key."

  defp message({:found_but_cancelled, "repair", id, _handle, did, _}),
    do:
      "The new key for #{id} (#{did}) was enrolled, but this repair was cancelled and that key is gone: #{id} keeps its old key, and at_mcp-accounts repair #{id} makes a new one."

  defp message({:pairing_stopped, id, key_file}),
    do:
      "This pairing was stopped (--cancel --force) while this command waited. Its key stays in #{key_file}: if an agent was made from a link it printed, save it with at_mcp-accounts add-agent #{id} --did <its DID> --key-file #{key_file} (delve.town/agents lists its DID); otherwise remove the file."

  defp message({:pairing_cancelled, until}) when is_integer(until),
    do:
      "This pairing was cancelled (--cancel) while this command waited. Its key is kept until #{day_clock(until)}: if an agent was created from a link it printed, run the same command again before then and it finds and saves it. After that, such an agent has no key here: give it one with at_mcp-accounts repair NAME --did <its DID> --principal <the principal> (delve.town/agents lists its DID)."

  defp message({:pairing_cancelled, _}), do: message(:pairing_cancelled)

  defp message(:pairing_cancelled),
    do:
      "This pairing was cancelled (--cancel) while this command waited, and its key is gone. If the agent was created from a link after that, it has no key here: give it one with at_mcp-accounts repair NAME --did <its DID> --principal <the principal> (delve.town/agents lists its DID)."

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

  defp message(:unreadable_server),
    do: "The PDS did not say its DID (describeServer). Check --service."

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
      "setup #{id} needs a way in. With a Town invite, on its own: at_mcp-accounts setup #{id} --invite CODE (active at once). Or ask a person to let it in: paste what they gave you, at_mcp-accounts setup #{id} --code \"<what your person gave you>\" (an agent invite such as delve-town-abcde-fghij names them; an older 12-character code goes as \"ABCD-EFGH-JKLM for @mira.delve.town\"), or name them: at_mcp-accounts setup #{id} --principal HANDLE."

  defp message(:add_key_retire),
    do:
      "add-key keeps the account's password: it is a person's account too. To retire an agent's password, use own-key NAME --retire-password."

  defp message(:invite_with_note),
    do:
      "--note is a few words for a principal, and an account from an invite has none to read them: leave --note out, or ask a person with --code or --principal."

  defp message({:invite_key_kept, id, key_file}),
    do:
      "Not discarded: #{key_file} is the key of an --invite signup whose outcome isn't known, and if the PDS made the account it is that account's only credential. Run setup #{id} --invite with the same invite: the PDS answers this key's account if it was made, and it is saved here. If the PDS's operator confirms no account holds it, delete #{key_file} and #{key_file}.invite by hand."

  defp message(:invite_blank),
    do: "--invite needs the invite itself: setup NAME --invite CODE."

  defp message(:invite_with_principal),
    do:
      "--invite is a Town invite for an account of its own, with no one to ask: it goes without --code and --principal. To ask a person, use --code or --principal instead."

  defp message({:code_principal_mismatch, named, given}),
    do:
      "The code is for @#{named}, but --principal names #{given}. Paste what your person gave you as it is, without --principal, or ask them for a code of their own."

  defp message(:code_line_unreadable),
    do:
      "Nothing was made or sent: --code takes the line the app's copy button gives, exactly \"Code ABCD-EFGH-JKLM for @agent.handle from @principal.handle\", or a bare 12-character code with --principal. Paste it as it is."

  defp message(:key_request_principal_missing),
    do:
      "A replacement code goes with the principal who gave it: paste the line the app's copy button gives (\"Code ABCD-EFGH-JKLM for @agent from @them\"), or add --principal HANDLE. Nothing was made or sent."

  defp message({:key_request_code_required, id}),
    do:
      "Nothing was made or sent: a new key starts with a principal's Replace key in the app, which gives them a code. Run request-key #{id} --code with the line its copy button gives (\"Code ABCD-EFGH-JKLM for @agent from @principal\"). Once it is filed and approved: request-key #{id} --resume."

  defp message(:key_request_flags),
    do:
      "Nothing was made or sent: request-key takes --code (with --principal for a bare code, --did if needed), or --resume or --cancel alone (with --did if needed). A key is never asked for with a password: it starts with a principal's Replace key."

  defp message({:key_request_meta_unusable, meta}),
    do:
      "The record of which agent the requested key is for (#{meta}) couldn't be read or written, so nothing was sent or saved. Check the key folder's permissions, then run the same command again."

  defp message({:key_request_busy, id}),
    do:
      "Another request-key #{id} is running on this machine. Wait for it to finish, then run this one again. Nothing was changed."

  defp message({:key_request_lock_failed, lock}),
    do:
      "The request-key lock at #{lock} couldn't be taken. Check the key folder's permissions. Nothing was changed."

  defp message({:key_request_other_agent, id, filed_for, did}),
    do:
      "Nothing was changed: the key requested under #{id} was filed for #{filed_for}, not #{did}. Finish it under the account it was filed for, or forget it with request-key #{id} --cancel."

  defp message({:no_key_request, id}),
    do:
      "No key request is pending for #{id} on this machine (none was made here, or it was saved or cancelled). Ask for one: at_mcp-accounts request-key #{id}."

  defp message({:key_request_not_cancelled, pending}),
    do:
      "The requested key at #{pending} couldn't be deleted; nothing was changed. Check the key folder's permissions, then run the same command again."

  defp message({:join_waiting, id}),
    do:
      "#{id} has signed up already and is waiting for its principal. See where it stands: at_mcp-accounts setup #{id} --resume (or forget it: setup #{id} --cancel)."

  defp message({:join_already_active, id}),
    do:
      "#{id}'s principal has approved it, so it isn't cancelled: it runs on this key. Run at_mcp-accounts setup #{id} --resume (or reload) to start it; remove it with at_mcp-accounts remove #{id} if you mean to."

  defp message({:plain_invite_made, id, did, handle, key_file}),
    do:
      "The code was a plain Town invite, not an agent invite naming a principal: the PDS spent it and made " <>
        if(is_binary(handle), do: "@#{handle} (#{did})", else: "an account") <>
        " active at once, with no principal. Nobody approved it, so it isn't saved here as a join. Its only login key is #{key_file}: keep it (setup #{id} --cancel won't discard it). Finish it here with setup #{id} --invite and the same invite: the PDS answers this key's account, which is then saved and started. To join with a principal instead, use another NAME and an agent invite from them (Create an agent, or their make_code), or name them with --principal."

  defp message(:code_given_twice),
    do:
      "Nothing was made or sent: give the code either with --code or on standard input with --code-stdin, not both."

  defp message(:code_stdin_empty),
    do:
      "Nothing was made or sent: --code-stdin read no code. Pipe it in, for example: printf '%s\\n' \"$CODE\" | at_mcp-accounts setup NAME --code-stdin."

  defp message({:plain_invite_made_unmarked, id, did, handle, key_file}),
    do:
      message({:plain_invite_made, id, did, handle, key_file})
      |> String.replace(
        "(setup #{id} --cancel won't discard it)",
        "(at_mcp couldn't note beside it that its account exists, so don't run setup #{id} --cancel: it would discard the key)"
      )

  defp message({:join_key_discarded, id}),
    do:
      "#{id} was never saved here (its signup's outcome wasn't known), so only its kept key was there; it is discarded. The next setup #{id} makes a new key. If an account was made with the old one, it stays switched off and lapses after 7 days."

  defp message({:not_joining, id}),
    do:
      "#{id} isn't waiting for a principal on this installation: it has joined already, or was saved another way. Nothing was changed."

  defp message({:join_lapsed, id, _entry}),
    do:
      "The request lapsed: nobody approved it within 7 days, and the PDS deletes the account. Forget it here (at_mcp-accounts setup #{id} --cancel), then sign up again; ask the principal to look for it on their Agents page, or for a code."

  defp message({:join_not_recorded, reason, key_file}),
    do:
      "The account was made, but at_mcp couldn't record that it waits for its principal (#{message(reason)}), so nothing was saved. The key is kept at #{key_file}: once that's fixed, run the same setup command again; it asks with the same key and gets the same account."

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

  defp message(:key_refused),
    do:
      "The account's PDS refused this login key: it was never enrolled, or its principal revoked or replaced it. No account was changed."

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
