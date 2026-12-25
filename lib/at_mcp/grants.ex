defmodule AtMcp.Grants do
  @moduledoc """
  Credentials AtMcp issues and validates itself: which identity a client acts as,
  and how much of the tool surface it may reach.

  A grant names one account and one scope. A client presents it as
  `Authorization: Bearer <token>` and `AtMcp.MCP.HTTP` resolves it to that
  account, so an agent acts as the identity its credential names rather than as
  whichever account owns the address it connected to. Two agents in one party,
  trusted differently, are separated by holding different grants.

  There is no authorization server, no TLS requirement and no introspection
  endpoint: AtMcp runs on loopback on one person's machine. `Bearer` is the
  standard shape, so a grant that later becomes an issuer-signed token with a
  resource indicator changes no client.

  A grant is not a sandbox. It is a bearer token on loopback with no binding to
  the process holding it: it separates what each client was given, not what each
  process could obtain.

  ## Where grants live

  In `accounts.grants.json`, a private file beside the accounts file. It stores
  a SHA-256 digest of each token and never the token, and deleting it revokes
  every grant while leaving the installation's identities intact.

  The path follows the accounts file it belongs to (`Path.rootname/1` of the
  accounts path plus `.grants.json`), because a grant names an account: an
  installation pointed at a different accounts file must not resolve grants
  issued against another one. Nothing in the environment moves it, so the
  service and the command that issues its grants cannot disagree about where
  they are.

  ## Scope

  Three scopes, ordered, each derived from what AtMcp's own tools declare about
  themselves rather than from a list of verb names kept in step by hand:

    * `:read` — every tool whose `readOnlyHint` is true.
    * `:write` — those, plus tools that write without destroying anything
      (`post`, `like`, `follow`), and the destructive tools that only undo
      what the account itself did (`at_mcp/undoesOwn`: `unfollow`, `unlike`,
      `unrepost`, `delete_post`), since an agent that may post may take its
      own post back.
    * `:manage` — those, plus every other tool whose `destructiveHint` is
      true (`block`, `delete_agent`).

  Two tools also ask for `:manage` for a part of what they do, which only the
  call itself shows: `withdraw_principal_name` with `principal`
  (`at_mcp/managePart`), and `name_principal` for an account whose identity
  names someone already. They check it with the connection's scope
  (`manages?/1`).

  A tool AtMcp does not declare is permitted by no scope, so a renamed tool fails
  closed instead of inheriting the last classification it had.

  ## Tools

  A grant can store a tool set (`AtMcp.MCP.ToolSet`), `"default"` or `"full"`,
  and its client is offered that set. When a grant stores none, its client is
  offered the set `AT_MCP_TOOLS` configures, which is `"default"` if unset.

  ## Format

  A grant can also hold a default `format` for reads (`AtMcp.MCP.Output`). A
  program that parses results gets `"json"` here, so it does not have to pass
  `format` on every call. A grant without a format gets text.

  ## The account behind the name

  A name can be given to another account later, so a grant also keeps the DID
  of the account it was issued for (`did`), and `AtMcp.MCP.HTTP` serves it
  only while the account running under the name has that DID. A grant issued
  by a version before 0.8.0 has no `did` and names whichever account runs
  under its name; none outlives its account, since removing the account
  revokes its grants and saving an account under a free name removes what an
  older version may have left there (`forget_others/3`). Older versions
  read a file with DIDs in it as before, and keep them when they write it.

  Revocation is removing the grant, and takes effect on the next request: this
  module reads the file on each call rather than caching it, the way the
  accounts file already reloads without a restart.
  """

  @version 1
  @scopes [:read, :write, :manage]
  @rank %{read: 0, write: 1, manage: 2}
  @id_pattern ~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/

  @type scope :: :read | :write | :manage
  @type grant :: %{
          id: binary(),
          account: binary(),
          did: binary() | nil,
          scope: scope(),
          format: binary() | nil,
          tools: binary() | nil,
          issued_at: binary()
        }

  @doc "Path to the grants file for the accounts file in use."
  def path, do: path_for(AtMcp.AccountConfig.path())

  @doc """
  The grants file belonging to one accounts file.

  `at_mcp-accounts --file X` works on a configuration that is not the running
  installation's, and its grants belong with it. Deriving rather than reading the
  environment is what keeps `--file` from issuing a credential into somebody
  else's installation.
  """
  def path_for(accounts_path) when is_binary(accounts_path),
    do: Path.rootname(Path.expand(accounts_path)) <> ".grants.json"

  @doc """
  Issue a grant for one account.

  Returns the token once. Only its digest is stored, so a lost token is reissued
  rather than recovered — the same property that makes the file safe to read.

  The account need not be configured yet: whether it exists and is running is
  answered when a request arrives, not here, so an operator can issue a grant
  and add the account in either order.

  With `for: {accounts_file, entry}`, as `at_mcp-accounts connection` issues
  one, the entry must still be in that file, for the same DID: read while the
  grants file is locked, so an account being removed at that moment gets no
  grant that outlives it (`revoke_account/2`). The grant is for that entry's
  DID; without `for:`, for the DID given as `did:`, or for whichever account
  runs under the name when neither is given.
  """
  @spec issue(binary(), keyword()) :: {:ok, %{required(atom()) => term()}} | {:error, term()}
  def issue(account, opts \\ []) when is_binary(account) do
    scope = Keyword.get(opts, :scope, :manage)
    format = Keyword.get(opts, :format)
    tools = Keyword.get(opts, :tools)
    file = Keyword.get(opts, :path) || path()

    days =
      Keyword.get(opts, :expires_in_days) || Application.get_env(:at_mcp, :grant_lifetime_days)

    did = Keyword.get(opts, :did) || for_did(opts[:for])

    with :ok <- valid_account(account),
         :ok <- valid_did(did),
         :ok <- valid_lifetime(days),
         :ok <- valid_scope(scope),
         :ok <- valid_format(format),
         :ok <- valid_tools(tools) do
      # Only the digest is stored and looked up, so a token resolves whatever
      # its prefix, `kite-` included.
      token = "at_mcp-" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      row = %{
        "id" => new_id(),
        "account" => account,
        # Said also when it isn't known: a row without the key is an older
        # version's.
        "did" => did,
        "scope" => Atom.to_string(scope),
        "digest" => digest(token),
        "issued_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      }

      # A lifetime, when one is given or the installation sets one
      # (`AT_MCP_GRANT_LIFETIME_DAYS`): past it the grant names nothing.
      row =
        if is_integer(days),
          do:
            Map.put(
              row,
              "expires_at",
              DateTime.utc_now()
              |> DateTime.add(days * 86_400, :second)
              |> DateTime.truncate(:second)
              |> DateTime.to_iso8601()
            ),
          else: row

      row = if format, do: Map.put(row, "format", format), else: row
      row = if tools, do: Map.put(row, "tools", tools), else: row

      issued = fn grants ->
        with :ok <- still_saved(opts[:for]), do: {:ok, grants ++ [row], row}
      end

      case write(file, issued) do
        {:ok, saved} -> {:ok, saved |> public() |> Map.put(:token, token)}
        error -> error
      end
    end
  end

  @doc """
  The account a token names, or `{:error, :unknown_grant}`.

  An unreadable grants file is `{:error, :grants_unreadable}` and never an empty
  one: answering "no such grant" because the file could not be read would tell a
  client the opposite of what is true, and send an operator to reissue a
  credential that already works.
  """
  @spec resolve(binary(), keyword()) ::
          {:ok, binary()} | {:error, :unknown_grant | :grants_unreadable}
  def resolve(token, opts \\ []) do
    case find(token, Keyword.get(opts, :path) || path()) do
      {:ok, row} -> {:ok, row["account"]}
      error -> error
    end
  end

  @doc """
  The account and scope a token names, in one lookup.

  What a request needs, and `resolve/2` followed by `scope/2` is not it: that
  reads the file twice, so a grant revoked between the two reads answers with an
  account and no scope, and a file that becomes unreadable between them reports
  a tool out of scope rather than a store AtMcp could not read. One read cannot
  disagree with itself.
  """
  @spec authorize(binary(), keyword()) ::
          {:ok, binary(), scope()} | {:error, :unknown_grant | :grants_unreadable}
  def authorize(token, opts \\ []) do
    case request(token, opts) do
      {:ok, %{account: account, scope: scope}} -> {:ok, account, scope}
      error -> error
    end
  end

  @doc """
  `authorize/2` with the grant's read format and tool set (`nil` for none),
  in the same one read.
  """
  @spec request(binary(), keyword()) ::
          {:ok,
           %{
             account: binary(),
             did: binary() | nil,
             scope: scope(),
             format: binary() | nil,
             tools: binary() | nil
           }}
          | {:error, :unknown_grant | :expired_grant | :grants_unreadable}
  def request(token, opts \\ []) do
    case find(token, Keyword.get(opts, :path) || path()) do
      {:ok, row} ->
        {:ok,
         %{
           id: row["id"],
           account: row["account"],
           did: row["did"],
           scope: String.to_existing_atom(row["scope"]),
           format: row["format"],
           tools: row["tools"]
         }}

      error ->
        error
    end
  end

  @doc "The scope a token carries, or `nil` when it names nothing."
  @spec scope(binary(), keyword()) :: scope() | nil
  def scope(token, opts \\ []) do
    case find(token, Keyword.get(opts, :path) || path()) do
      {:ok, row} -> String.to_existing_atom(row["scope"])
      _ -> nil
    end
  end

  @doc """
  Whether a token's scope reaches one tool.

  The classification comes from the tool's own `readOnlyHint` and
  `destructiveHint`, so adding a tool classifies it without editing this module.
  """
  @spec permits?(binary(), binary(), keyword()) :: boolean()
  def permits?(token, tool, opts \\ [])

  def permits?(token, tool, opts) when is_binary(tool) do
    case scope(token, opts) do
      nil -> false
      scope -> permits_scope?(scope, tool)
    end
  end

  def permits?(_, _, _), do: false

  @doc "Whether a scope reaches one tool, without a token."
  @spec permits_scope?(scope(), binary()) :: boolean()
  def permits_scope?(scope, tool) when scope in @scopes and is_binary(tool) do
    case Map.fetch(tool_scopes(), tool) do
      {:ok, required} -> @rank[scope] >= @rank[required]
      :error -> false
    end
  end

  def permits_scope?(_, _), do: false

  @doc """
  Whether a connection reaches what `:manage` does, by the scope it was given:
  without one (stdio) there is no grant to bound it.
  """
  def manages?(scope), do: scope in [nil, :manage]

  @doc "`:ok` for a connection that `manages?/1`, else `needs_manage/2`."
  def manage(scope, what), do: if(manages?(scope), do: :ok, else: {:error, needs_manage(what)})

  @doc """
  The refusal of a call that reaches further than its grant, for a tool whose
  own scope (`tool_scopes/0`) the grant has, so the grant is write.
  `otherwise` is a way that works with it.
  """
  def needs_manage(what, otherwise \\ ""),
    do:
      AtMcp.Effects.Failure.new(:refused,
        detail: :out_of_scope,
        message:
          "Nothing was sent: #{what} needs a manage grant, and this connection's grant is write. The operator issues one with at_mcp-accounts connection NAME --scope manage --tools full." <>
            otherwise
      )

  @doc "Remove a grant. Already absent is `:ok`: the outcome asked for is the outcome."
  @spec revoke(binary()) :: :ok | {:error, term()}
  def revoke(token, opts \\ [])

  def revoke(token, opts) when is_binary(token) do
    wanted = digest(token)
    file = Keyword.get(opts, :path) || path()

    case write(file, fn grants -> {:ok, Enum.reject(grants, &(&1["digest"] == wanted)), :ok} end) do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  def revoke(_, _), do: {:error, :unknown_grant}

  @doc "Remove a grant by the id `issue/2` returned, for an operator who no longer holds the token."
  @spec revoke_id(binary(), keyword()) :: :ok | {:error, term()}
  def revoke_id(id, opts \\ []) when is_binary(id) do
    result =
      write(Keyword.get(opts, :path) || path(), fn grants ->
        case Enum.any?(grants, &(&1["id"] == id)) do
          true -> {:ok, Enum.reject(grants, &(&1["id"] == id)), :ok}
          false -> {:error, :unknown_grant}
        end
      end)

    case result do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  @doc "Every grant, without its digest. Nothing here reconstructs a token."
  @spec list(keyword()) :: {:ok, [grant()]} | {:error, term()}
  def list(opts \\ []) do
    case load(Keyword.get(opts, :path) || path()) do
      {:ok, grants} -> {:ok, Enum.map(grants, &public/1)}
      error -> error
    end
  end

  @doc """
  The one grant under an account's name, when it is `did`'s own and hasn't
  expired. `:none` when there is no grant or there are several, or when that
  one was issued for another DID, for none that is known (an older version's),
  or has expired: what the account's client may do can't be told from it.
  """
  @spec only_current(binary(), binary(), keyword()) :: {:ok, map()} | :none | {:error, term()}
  def only_current(account, did, opts \\ []) when is_binary(account) and is_binary(did) do
    with {:ok, grants} <- load(Keyword.get(opts, :path) || path()) do
      case Enum.filter(grants, &(&1["account"] == account)) do
        [%{"did" => ^did} = row] -> if expired?(row), do: :none, else: {:ok, public(row)}
        _ -> :none
      end
    end
  end

  @doc """
  Remove every grant naming one account, for an account being removed.

  `then:` removes the account's entry: called with the count once the grants
  are gone, while the grants file is still locked, so none is issued in
  between. Its answer is the result.
  """
  @spec revoke_account(binary(), keyword()) :: {:ok, term()} | {:error, term()}
  def revoke_account(account, opts \\ []) when is_binary(account) do
    write(
      Keyword.get(opts, :path) || path(),
      fn grants ->
        {keep, drop} = Enum.split_with(grants, &(&1["account"] != account))
        {:ok, keep, length(drop)}
      end,
      Keyword.get(opts, :then, & &1)
    )
  end

  @doc """
  Before `account` is saved as a new entry, for `did`: removes the grants
  under that name issued for another DID, or by an older version, which kept
  none. `save` then writes the entry, while the grants file is still locked;
  its answer is the result.

  With no grants file, or one that can't be read (no grant in it works),
  only `save` runs.
  """
  def forget_others(account, did, opts) when is_binary(account) and is_binary(did) do
    file = Keyword.get(opts, :path) || path()
    save = Keyword.fetch!(opts, :then)

    other? = fn row ->
      row["account"] == account and row["did"] != did and
        not (Map.has_key?(row, "did") and is_nil(row["did"]))
    end

    with {:ok, grants} <- load(file),
         true <- Enum.any?(grants, other?),
         {:ok, saved} <-
           write(file, &{:ok, Enum.reject(&1, other?), nil}, fn _ -> save.() end) do
      saved
    else
      {:error, :config_busy} = busy -> busy
      _ -> save.()
    end
  end

  # --- internals ---

  defp for_did({_file, %{"did" => did}}), do: did
  defp for_did(_), do: nil

  defp valid_did(nil), do: :ok
  defp valid_did("did:" <> _), do: :ok
  defp valid_did(_), do: {:error, :invalid_account}

  defp find(token, file) when is_binary(token) and token != "" do
    wanted = digest(token)

    case load(file) do
      {:ok, grants} ->
        case Enum.find(grants, &Plug.Crypto.secure_compare(&1["digest"], wanted)) do
          nil -> {:error, :unknown_grant}
          row -> if expired?(row), do: {:error, :expired_grant}, else: {:ok, row}
        end

      {:error, :config_missing} ->
        {:error, :unknown_grant}

      {:error, _} ->
        {:error, :grants_unreadable}
    end
  end

  defp find(_, _), do: {:error, :unknown_grant}

  defp expired?(%{"expires_at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> DateTime.compare(DateTime.utc_now(), at) != :lt
      _ -> true
    end
  end

  defp expired?(_row), do: false

  defp valid_lifetime(nil), do: :ok
  defp valid_lifetime(days) when is_integer(days) and days > 0, do: :ok
  defp valid_lifetime(_), do: {:error, :invalid_grant_lifetime}

  defp load(file) do
    with {:ok, contents} <- AtMcp.PrivateFile.read(file) do
      decode(contents)
    end
  end

  defp decode(contents) do
    with {:ok, %{"version" => @version, "grants" => grants}} when is_list(grants) <-
           Jason.decode(contents),
         true <- Enum.all?(grants, &row?/1) do
      {:ok, grants}
    else
      _ -> {:error, :config_corrupt}
    end
  end

  defp row?(%{"id" => id, "account" => account, "scope" => scope, "digest" => digest} = row)
       when is_binary(id) and is_binary(account) and is_binary(digest) do
    scope in Enum.map(@scopes, &Atom.to_string(&1)) and byte_size(digest) == 64 and
      valid_did(Map.get(row, "did")) == :ok and
      valid_format(Map.get(row, "format")) == :ok and valid_tools(Map.get(row, "tools")) == :ok
  end

  defp row?(_), do: false

  defp write(file, change, written \\ & &1) do
    AtMcp.PrivateFile.mutate(
      file,
      fn
        :missing -> apply_change(change, [])
        contents -> with {:ok, grants} <- decode(contents), do: apply_change(change, grants)
      end,
      written
    )
  end

  defp still_saved(nil), do: :ok

  defp still_saved({file, %{"id" => id} = entry}) do
    with {:ok, accounts} <- AtMcp.AccountConfig.load(file) do
      case Enum.find(accounts, &(&1["id"] == id)) do
        nil -> {:error, :not_found}
        saved -> if same_did?(saved, entry), do: :ok, else: {:error, :account_replaced}
      end
    end
  end

  # An entry read before its DID was known is still the same entry.
  defp same_did?(%{"did" => a}, %{"did" => b}) when is_binary(a) and is_binary(b), do: a == b
  defp same_did?(_saved, _entry), do: true

  defp apply_change(change, grants) do
    with {:ok, next, result} <- change.(grants) do
      {:ok, Jason.encode!(%{"version" => @version, "grants" => next}), result}
    end
  end

  defp public(row) do
    %{
      id: row["id"],
      account: row["account"],
      scope: String.to_existing_atom(row["scope"]),
      format: row["format"],
      tools: row["tools"],
      issued_at: row["issued_at"],
      expires_at: row["expires_at"]
    }
  end

  defp digest(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)

  defp valid_account(account) do
    if Regex.match?(@id_pattern, account), do: :ok, else: {:error, :invalid_account}
  end

  defp valid_scope(scope) do
    if scope in @scopes, do: :ok, else: {:error, :invalid_scope}
  end

  defp valid_tools(tools) do
    if is_nil(tools) or tools in AtMcp.MCP.ToolSet.sets(),
      do: :ok,
      else: {:error, :invalid_tools}
  end

  defp valid_format(format) do
    if is_nil(format) or format in AtMcp.MCP.Output.formats(),
      do: :ok,
      else: {:error, :invalid_format}
  end

  @doc """
  The scope each declared tool requires, read off the tool surface itself.

  Computed once per node from the tools declared by `AtMcp.MCP.Server`. It is read
  at runtime rather than at compile time so that this module does not have to be
  compiled after the tool surface it describes.
  """
  @spec tool_scopes() :: %{binary() => scope()}
  def tool_scopes do
    case :persistent_term.get({__MODULE__, :tool_scopes}, nil) do
      nil ->
        scopes = classify_tools()
        :persistent_term.put({__MODULE__, :tool_scopes}, scopes)
        scopes

      scopes ->
        scopes
    end
  end

  defp classify_tools do
    {:ok, tools, _cursor, _state} = AtMcp.MCP.Server.handle_list_tools(nil, :state)

    Map.new(tools, fn tool ->
      annotations = Map.get(tool, :annotations) || %{}

      required =
        cond do
          Map.get(annotations, :"at_mcp/undoesOwn") == true -> :write
          # Changing or deleting this agent's own notes, in its own notes
          # space: write, though destructive (a model without it published a
          # note with put_record instead).
          Map.get(annotations, :"at_mcp/ownNotes") == true -> :write
          # Its harmful call is refused by the tool itself, to a grant below
          # manage; the rest stays in reach of write (withdraw_principal_name).
          Map.get(annotations, :"at_mcp/managePart") == true -> :write
          Map.get(annotations, :destructiveHint) == true -> :manage
          Map.get(annotations, :readOnlyHint) == true -> :read
          true -> :write
        end

      {tool.name, required}
    end)
  end

  # A grant's id: base64url, never beginning with `-`, so no command line
  # reads it as a switch. Ids issued before are unchanged and still revoke.
  defp new_id do
    case Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false) do
      "-" <> _ -> new_id()
      id -> id
    end
  end
end
