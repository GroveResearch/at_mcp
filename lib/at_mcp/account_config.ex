defmodule AtMcp.AccountConfig do
  @moduledoc """
  Private, versioned account configurations. Account verification belongs to the caller;
  this module validates and serializes configuration without contacting a PDS.

  An account carries no port: one MCP endpoint serves the whole installation and
  the grant a client presents decides which identity it acts as
  (`AtMcp.MCP.HTTP`). An `mcp_port` key found in a file is dropped when the
  file is read, and the next write leaves it out; a caller that passes one is
  refused.

  Two fields are optional. `delivery` is where the account's notifications go
  (`set_delivery/3`). `write_quota` is the account's own write limit
  (`set_write_quota/3`): an object holding `limit`, `window_seconds` or both,
  each a positive integer. An account without one, or a field it leaves out,
  uses the service's (`AT_MCP_WRITE_LIMIT`, `AT_MCP_WRITE_WINDOW_SECONDS`).

  `key_file` is the absolute path of the account's login key (a P-256
  private JWK, 0600), which logs it in to an OAuth session through the
  Spaces helper (`AtMcp.Spaces.Login`). An account with a key file and no
  `password` uses that OAuth session for everything, and so does one with
  both: the key comes first, since a stop by an agent's principal ends its
  app passwords and never its key (`AtMcp.Effects`).
  Only deterministic code reads the key: no tool takes or shows its path.

  `rotation_key` is a principal's public PLC rotation key, a `did:key`. With
  it, the account acts as a principal: its OAuth session asks for the agent
  routes (stop, start, a new key, delete) for the agents it answers for.
  Its private half is never given to AtMcp; it stays offline with whoever
  runs the principal.
  """

  @fields ~w(id handle did password service)
  @optional ~w(delivery write_quota key_file rotation_key wake)

  @doc "Configuration path: `:accounts_file` (`AT_MCP_ACCOUNTS_FILE`), or a per-user default."
  def path do
    (Application.get_env(:at_mcp, :accounts_file) ||
       default_path())
    |> Path.expand()
  end

  # With no HOME (a client may start at_mcp without one) there is no per-user
  # folder and so no accounts file: a path that holds none reads as empty.
  defp default_path do
    if System.get_env("HOME") || System.get_env("XDG_CONFIG_HOME"),
      do: Path.join(to_string(:filename.basedir(:user_config, ~c"at_mcp")), "accounts.json"),
      else: "/no-home/at_mcp/accounts.json"
  end

  @doc "Load validated account configurations. A missing file is an empty configuration."
  def load(path) when is_binary(path) do
    case AtMcp.PrivateFile.read(path) do
      {:ok, contents} -> decode(contents)
      {:error, :config_missing} -> {:ok, []}
      error -> error
    end
  end

  @doc """
  The fields of an account that may be shown to anyone who can already ask.

  Never the app password.
  """
  def public(account), do: Map.take(account, ["id", "handle", "did", "service"])

  @doc """
  How a host reaches one account, in the shape an MCP client already consumes.

  The descriptor carries the shared endpoint and a grant for this account. The
  grant is what makes the descriptor specific: the URL is the same for every
  identity, and the credential in the `Authorization` header is what the endpoint
  resolves to this one.

  Generating a descriptor therefore **issues a credential**. A grant's token is
  stored only as a digest and cannot be recovered, so a descriptor that carried
  an existing grant would have to carry a token nobody still has. Pass
  `grant: %{token: ...}` to use one you already hold, or `scope:` to narrow what
  the issued grant reaches; the default is `:manage`, because a descriptor
  regenerated to replace a per-port one must not silently do less than the
  endpoint it replaces. `path:` is the grants file to issue into, for a caller
  working on a configuration that is not the running installation's.

  `grant: :none` leaves the credential out. That is for a caller that must not
  mint one — `AtMcp.Control` serves discovery to any local process, and a
  discovery endpoint that handed out a `:manage` grant for any identity on
  request would undo the separation the grant exists to make. The result is
  everything a host would otherwise be told by hand, and nothing it could attach
  with.

  The `x-at-mcp-account-did` header names the account's DID, and only confirms
  it: a host is never made to type a DID, and a grant naming a different account
  than the header claims is refused rather than acted on.
  """
  def descriptor(account, transport, dependencies \\ [])

  def descriptor(account, "http", dependencies) do
    with {:ok, token} <- grant(account, dependencies) do
      credential =
        case token do
          :none -> []
          token -> [%{name: "authorization", value: "Bearer " <> token}]
        end

      {:ok,
       %{
         name: "at_mcp-#{account["id"]}",
         type: "http",
         url: endpoint(),
         headers: credential ++ [%{name: "x-at-mcp-account-did", value: account["did"]}]
       }}
    end
  end

  def descriptor(account, "stdio", dependencies) do
    release = Keyword.get(dependencies, :release_root) || System.get_env("RELEASE_ROOT")

    if is_binary(release) do
      with {:ok, token} <- grant(account, dependencies) do
        {:ok,
         %{
           name: "at_mcp-#{account["id"]}",
           command: command_path(release, "at_mcp-connect"),
           args: ["--url", endpoint(), "--did", account["did"]],
           # The grant travels in the environment, not in argv: every process on
           # the machine can read another's command line, and a credential that
           # `ps` discloses separates nothing.
           env: if(token == :none, do: %{}, else: %{"AT_MCP_GRANT" => token})
         }}
      end
    else
      {:error, :release_required}
    end
  end

  def descriptor(_account, _transport, _dependencies), do: {:error, :invalid_transport}

  # A host keeps the command it is given, and an old release's directory is
  # deleted sooner or later. A release unpacked as the README lays it out
  # (AT_MCP/releases/NAME, beside AT_MCP/current) is named through `current`, so
  # the command keeps working across upgrades. RELEASE_ROOT is a
  # physical path (`bin/at_mcp` resolves it with `pwd -P`), so it never already
  # goes through `current`.
  defp command_path(release, command) do
    releases = Path.dirname(release)
    current = Path.join(Path.dirname(releases), "current")

    root =
      if Path.basename(releases) == "releases" and File.dir?(current), do: current, else: release

    Path.join(root, "bin/" <> command)
  end

  defp grant(account, dependencies) do
    case Keyword.get(dependencies, :grant) do
      :none ->
        {:ok, :none}

      %{token: token} when is_binary(token) ->
        {:ok, token}

      nil ->
        scope = Keyword.get(dependencies, :scope, :manage)

        opts =
          [scope: scope, did: account["did"]] ++
            Keyword.take(dependencies, [:format, :tools, :path, :expires_in_days])

        case AtMcp.Grants.issue(account["id"], opts) do
          {:ok, %{token: token}} -> {:ok, token}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  The one loopback MCP endpoint this installation serves.

  The running listener's port, not the configured one: a descriptor has to carry
  the address the service is actually listening on. They differ whenever the
  configured port was 0, and they differ silently after a configuration change
  the service has not been restarted for.
  """
  def endpoint, do: "http://127.0.0.1:#{port()}/mcp"

  @doc false
  def port do
    :ranch.get_port(:at_mcp_http)
  rescue
    _ -> Application.get_env(:at_mcp, :mcp_port, 4400)
  catch
    _, _ -> Application.get_env(:at_mcp, :mcp_port, 4400)
  end

  @doc """
  Add one account configuration without replacing an existing account. A
  grant left under its name for another account goes first
  (`AtMcp.Grants.forget_others/3`).
  """
  def add(path, account) when is_binary(path) do
    save = fn -> mutate(path, fn accounts -> {:ok, accounts ++ [account], account} end) end

    with :ok <- validate(account),
         {:ok, accounts} <- load(path) do
      # A name in use is refused by `save`, and its grants are its own.
      if Enum.any?(accounts, &(&1["id"] == account["id"])),
        do: save.(),
        else:
          AtMcp.Grants.forget_others(account["id"], account["did"],
            path: AtMcp.Grants.path_for(path),
            then: save
          )
    end
  end

  @doc "Replace an account configuration while preserving its account name and verified DID."
  def update(path, id, account) when is_binary(path) and is_binary(id) do
    with :ok <- validate(account) do
      mutate(path, fn accounts ->
        case Enum.find(accounts, &(&1["id"] == id)) do
          nil ->
            {:error, :not_found}

          current ->
            if account["id"] == id and account["did"] == current["did"] do
              {:ok, Enum.map(accounts, fn row -> if row["id"] == id, do: account, else: row end),
               account}
            else
              {:error, :account_identity_changed}
            end
        end
      end)
    end
  end

  @doc """
  Change the account named `id` as it is in the file now, under the file's
  lock: `change` gets the current row and answers `{:ok, new_row}` or
  `{:error, reason}`. For a change decided long after the row was read (a
  pairing that waited), so nothing written meanwhile is lost. The name and
  DID can't change.
  """
  def change(path, id, change)
      when is_binary(path) and is_binary(id) and is_function(change, 1) do
    mutate(path, fn accounts ->
      with %{} = current <- Enum.find(accounts, &(&1["id"] == id)) || {:error, :not_found},
           {:ok, account} <- change.(current),
           :ok <- validate(account),
           true <-
             (account["id"] == id and account["did"] == current["did"]) ||
               {:error, :account_identity_changed} do
        {:ok, Enum.map(accounts, fn row -> if row["id"] == id, do: account, else: row end),
         account}
      end
    end)
  end

  @doc "Remove saved credentials only; whether the account is running or disconnected, and its history, are separate."
  def remove(path, id) when is_binary(path) and is_binary(id) do
    mutate(path, fn accounts ->
      case Enum.find(accounts, &(&1["id"] == id)) do
        nil -> {:error, :not_found}
        account -> {:ok, Enum.reject(accounts, &(&1["id"] == id)), account}
      end
    end)
  end

  @permitted_errors [
    :duplicate_id,
    :duplicate_did,
    :config_insecure,
    :config_symlink,
    :config_corrupt,
    :config_unavailable,
    :config_busy,
    :not_found,
    :account_identity_changed
  ]

  defp mutate(path, change) do
    result =
      AtMcp.PrivateFile.mutate(path, fn contents ->
        with {:ok, accounts} <- current(contents),
             {:ok, next, result} <- change.(accounts),
             :ok <- unique(next) do
          # Entering account routing gives every account explicit authority.
          # Disabled rows retain that mode when the last routed row is removed;
          # new accounts likewise start disabled instead of inheriting a sink.
          per_account? = Enum.any?(accounts ++ next, &Map.has_key?(&1, "delivery"))

          next =
            if per_account?, do: Enum.map(next, &Map.put_new(&1, "delivery", nil)), else: next

          {:ok, Jason.encode!(%{"version" => 1, "accounts" => next}), result}
        end
      end)

    case result do
      {:ok, value} -> {:ok, value}
      {:error, reason} when reason in @permitted_errors -> {:error, reason}
      _ -> {:error, :config_unavailable}
    end
  end

  defp current(:missing), do: {:ok, []}
  defp current(contents), do: decode(contents)

  defp decode(contents) do
    with {:ok, decoded} <- Jason.decode(contents),
         %{"version" => 1, "accounts" => accounts} when is_list(accounts) <-
           without_ports(decoded),
         true <- Enum.all?(accounts, &(validate(&1) == :ok)),
         :ok <- unique(accounts) do
      {:ok, accounts}
    else
      _ -> {:error, :config_corrupt}
    end
  end

  # One endpoint serves every account, so a per-account `mcp_port` left in a
  # file is dropped rather than refused as corrupt, which would lose an
  # operator their accounts.
  defp without_ports(%{"accounts" => accounts} = file) when is_list(accounts) do
    %{
      file
      | "accounts" =>
          Enum.map(accounts, &if(is_map(&1), do: Map.delete(&1, "mcp_port"), else: &1))
    }
  end

  defp without_ports(file), do: file

  @doc "Validate an account configuration without filesystem or network access."
  def validate(account) when is_map(account) do
    # An account with a login key may have no app password.
    required =
      if Map.has_key?(account, "key_file") and not Map.has_key?(account, "password"),
        do: @fields -- ["password"],
        else: @fields

    valid =
      Enum.sort(Map.keys(Map.drop(account, @optional))) == Enum.sort(required) and
        valid_key_file?(Map.get(account, "key_file", :none)) and
        valid_rotation_key?(Map.get(account, "rotation_key", :none)) and
        Enum.all?(
          required,
          &(is_binary(account[&1]) and String.valid?(account[&1]) and
              String.trim(account[&1]) != "")
        )

    if valid and Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/, account["id"]) and
         Regex.match?(~r/\Adid:[a-z0-9]+:[^\s]+\z/, account["did"]) and
         valid_service?(account["service"]) and valid_delivery?(Map.get(account, "delivery")) and
         valid_wake?(Map.get(account, "wake", :none)) and
         valid_write_quota?(Map.get(account, "write_quota", :default)),
       do: :ok,
       else: {:error, :invalid_account}
  end

  def validate(_), do: {:error, :invalid_account}

  defp valid_key_file?(:none), do: true

  defp valid_key_file?(path) when is_binary(path),
    do: String.valid?(path) and Path.type(path) == :absolute

  defp valid_key_file?(_), do: false

  # Only the public half: a did:key, never a key file.
  defp valid_rotation_key?(:none), do: true

  defp valid_rotation_key?("did:key:z" <> rest),
    do: Regex.match?(~r/\A[1-9A-HJ-NP-Za-km-z]{40,60}\z/, rest)

  defp valid_rotation_key?(_), do: false

  @doc "The account with `did` that has a login key, from the file at `path`."
  def with_key(did, path \\ path()) do
    with {:ok, accounts} <- load(path) do
      case Enum.find(accounts, &(&1["did"] == did and is_binary(&1["key_file"]))) do
        nil -> {:error, :not_found}
        account -> {:ok, account}
      end
    end
  end

  @doc """
  Point every saved account with `did` at `key_file`, the root key the
  account just enrolled (`AtMcp.Spaces.enroll_root_key/2`), which replaced
  any other. Answers the names it updated: none for an account not in the
  file (a stdio account from the environment), which finds the key at its
  default path anyway (`AtMcp.Spaces.key_path/1`).
  """
  def set_key_file(path, did, key_file) when is_binary(did) and is_binary(key_file) do
    if File.exists?(path) do
      mutate(path, fn accounts ->
        ids = for a <- accounts, a["did"] == did, do: a["id"]

        {:ok,
         Enum.map(accounts, fn a ->
           if a["id"] in ids, do: Map.put(a, "key_file", key_file), else: a
         end), ids}
      end)
    else
      {:ok, []}
    end
  end

  @doc "Save a notification destination without changing the account credentials."
  def set_delivery(path, id, delivery) do
    if valid_delivery?(delivery) do
      mutate(path, fn accounts ->
        case Enum.find(accounts, &(&1["id"] == id)) do
          nil ->
            {:error, :not_found}

          account ->
            updated = Map.put(account, "delivery", delivery)
            {:ok, Enum.map(accounts, &if(&1["id"] == id, do: updated, else: &1)), updated}
        end
      end)
    else
      {:error, :invalid_account}
    end
  end

  @doc """
  Save how the account's agent is woken (`AtMcp.Wake`): `%{"command" => …}`,
  `%{"url" => …, "secret_file" => …}`, or nil for never, whatever the
  installation's; without credentials changing.
  """
  def set_wake(path, id, wake) do
    if valid_wake?(wake) do
      mutate(path, fn accounts ->
        case Enum.find(accounts, &(&1["id"] == id)) do
          nil ->
            {:error, :not_found}

          account ->
            updated = Map.put(account, "wake", wake)
            {:ok, Enum.map(accounts, &if(&1["id"] == id, do: updated, else: &1)), updated}
        end
      end)
    else
      {:error, :invalid_account}
    end
  end

  @doc """
  Save an account's own write limit, or with `nil` remove it so the service's
  applies, without changing the account credentials.
  """
  def set_write_quota(path, id, write_quota) do
    if write_quota == nil or valid_write_quota?(write_quota) do
      mutate(path, fn accounts ->
        case Enum.find(accounts, &(&1["id"] == id)) do
          nil ->
            {:error, :not_found}

          account ->
            updated =
              if write_quota,
                do: Map.put(account, "write_quota", write_quota),
                else: Map.delete(account, "write_quota")

            {:ok, Enum.map(accounts, &if(&1["id"] == id, do: updated, else: &1)), updated}
        end
      end)
    else
      {:error, :invalid_account}
    end
  end

  # Absent is the service's limit. An empty object or null would be a second
  # spelling of absent, so neither is accepted.
  defp valid_write_quota?(:default), do: true

  defp valid_write_quota?(quota) when is_map(quota) and map_size(quota) > 0 do
    Enum.all?(quota, fn {key, value} ->
      key in ["limit", "window_seconds"] and is_integer(value) and value > 0
    end)
  end

  defp valid_write_quota?(_), do: false

  # Null deliberately disables delivery for this account; it does not inherit
  # installation credentials or a communal destination.
  defp valid_delivery?(nil), do: true

  defp valid_delivery?(%{"url" => url, "token_file" => path} = delivery) do
    map_size(delivery) == 2 and is_binary(url) and valid_service?(url) and
      is_binary(path) and String.valid?(path) and Path.type(path) == :absolute and
      not String.contains?(path, ["\0", "\n", "\r"])
  end

  defp valid_delivery?(_), do: false

  # Absent is the installation's wake; null is none for this account.
  defp valid_wake?(:none), do: true
  defp valid_wake?(nil), do: true

  defp valid_wake?(%{"command" => command} = wake) do
    map_size(wake) == 1 and is_binary(command) and String.valid?(command) and
      String.trim(command) != "" and not String.contains?(command, ["\0", "\n", "\r"])
  end

  defp valid_wake?(%{"url" => url, "secret_file" => path} = wake) do
    map_size(wake) == 2 and is_binary(url) and valid_service?(url) and
      is_binary(path) and String.valid?(path) and Path.type(path) == :absolute and
      not String.contains?(path, ["\0", "\n", "\r"])
  end

  defp valid_wake?(_), do: false

  defp valid_service?(service) do
    uri = URI.parse(service)

    is_binary(uri.host) and uri.host != "" and is_nil(uri.userinfo) and
      is_nil(uri.query) and is_nil(uri.fragment) and
      is_integer(uri.port) and uri.port in 1..65535 and
      not Regex.match?(~r/\s/, service) and
      (uri.scheme == "https" or
         (uri.scheme == "http" and uri.host in ["localhost", "127.0.0.1", "::1"]))
  rescue
    _ -> false
  end

  defp unique(accounts) do
    Enum.reduce_while([{"id", :duplicate_id}, {"did", :duplicate_did}], :ok, fn {field, error},
                                                                                :ok ->
      values = Enum.map(accounts, &Map.fetch!(&1, field))

      if length(Enum.uniq(values)) == length(values),
        do: {:cont, :ok},
        else: {:halt, {:error, error}}
    end)
  end
end
