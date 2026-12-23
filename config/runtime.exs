import Config

# Every setting an operator gives AtMcp through the environment is read here,
# once, at boot: its variable, its default, and the check its value must pass.
# A value that fails its check, or an AT_MCP_* variable that is not one of
# these, stops startup and names the variable. An empty value is the same as
# unset. The rest of AtMcp reads the application environment this file writes,
# never the process environment. docs/settings.md documents each one, and
# `AtMcp.CLI.settings/0` prints what this file resolved.
#
# A test run configures AtMcp in config/test.exs and the tests themselves, so it
# never depends on the environment of whoever runs it.
if config_env() != :test do
  invalid = fn name, value, expected ->
    raise ArgumentError, "#{name} must be #{expected}, got #{inspect(value)}"
  end

  port = fn name, value ->
    case Integer.parse(value) do
      {n, ""} when n in 0..65_535 -> n
      _ -> invalid.(name, value, "a port number from 0 to 65535")
    end
  end

  positive = fn name, value ->
    case Integer.parse(value) do
      {n, ""} when n > 0 -> n
      _ -> invalid.(name, value, "a positive integer")
    end
  end

  flag = fn name, value ->
    cond do
      value in ["1", "true"] -> true
      value in ["0", "false"] -> false
      true -> invalid.(name, value, "1, true, 0 or false")
    end
  end

  # Environment variable names, separated by commas or spaces, for the wake
  # command to inherit: never one where at_mcp keeps a credential (its own
  # settings, the deprecated BLUESKY_ names, the release's cookie).
  names = fn name, value ->
    list = String.split(value, [",", " "], trim: true)

    credential? =
      &(String.starts_with?(&1, ["AT_MCP_", "BLUESKY_", "RELEASE_"]) and
          not String.starts_with?(&1, "AT_MCP_WAKE_"))

    cond do
      not Enum.all?(list, &Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, &1)) ->
        invalid.(name, value, "environment variable names, separated by commas")

      Enum.any?(list, credential?) ->
        invalid.(
          name,
          value,
          "names other than at_mcp's own settings (AT_MCP_, BLUESKY_, RELEASE_)"
        )

      true ->
        list
    end
  end

  one_of = fn choices ->
    fn name, value ->
      Enum.find(choices, &(Atom.to_string(&1) == value)) ||
        invalid.(name, value, "one of #{Enum.join(choices, ", ")}")
    end
  end

  url = fn name, value ->
    case URI.parse(value) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        value

      _ ->
        invalid.(name, value, "an http or https URL")
    end
  end

  # A host at_mcp and the Spaces helper trust by name (the PLC directory,
  # the group host): a URL without user info or a backslash, which Elixir
  # and the helper's WHATWG URL parser would read as different hosts
  # (`https://plc.directory\\@evil.example`), so the host trusted is the one
  # called.
  trusted_url = fn name, value ->
    case URI.parse(value) do
      %URI{userinfo: nil} ->
        if String.contains?(value, "\\"),
          do: invalid.(name, value, "an http or https URL without a backslash or user info"),
          else: url.(name, value)

      _ ->
        invalid.(name, value, "an http or https URL without a backslash or user info")
    end
  end

  # An origin alone: scheme, host and port, no path, query or fragment.
  # http only on this machine (localhost or a loopback address): the setup
  # link's fragment carries the login key's proof, which must not cross a
  # network in the clear.
  loopback? = fn host ->
    host == "localhost" or String.ends_with?(host, ".localhost") or
      case :inet.parse_address(String.to_charlist(String.trim(host, "[]"))) do
        {:ok, {127, _, _, _}} -> true
        {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
        _ -> false
      end
  end

  origin = fn name, value ->
    case URI.parse(value) do
      %URI{scheme: scheme, host: host, path: path, query: nil, fragment: nil}
      when scheme in ["http", "https"] and host not in [nil, ""] and path in [nil, "", "/"] ->
        if scheme == "http" and not loopback?.(host),
          do: invalid.(name, value, "https, or http only for localhost or a loopback address"),
          else: String.trim_trailing(value, "/")

      _ ->
        invalid.(name, value, "an http or https origin, such as https://app.example")
    end
  end

  # Where tokens go: an origin, and no user info or backslash, which would
  # make it read as another host than the one it names.
  town_origin = fn name, value ->
    trusted_url.(name, value)
    origin.(name, value)
  end

  text = fn _name, value -> value end

  # A did:web DID, with its service id or #bsky_appview (AtMcp.Network.AppView).
  appview_did = fn name, value ->
    case AtMcp.Network.AppView.parse(value) do
      {:ok, _service, _url} -> String.trim(value)
      {:error, why} -> invalid.(name, value, String.replace_prefix(why, "must be ", ""))
    end
  end

  # {variable, check, default}. A nil default means unset, which the module
  # that uses the setting explains (a per-user path, no listener, no delivery).
  # Secrets are printed only as set or unset.
  settings = [
    {"AT_MCP_PORT", port, 4400},
    {"AT_MCP_CONTROL_PORT", port, nil},
    # Unset, detected from the accounts at start (AtMcp.Network.Detect):
    # the network their PDS is on, delve with none.
    {"AT_MCP_NETWORK", one_of.(AtMcp.Network.names()), nil},
    # The web app's origin, in place of the network's own (AtMcp.Network.web_origin/0).
    {"AT_MCP_WEB_ORIGIN", origin, nil},
    # The AppView, in place of the network's own; unset on delve, derived
    # for a test copy of the PDS, never production's (AtMcp.Network.AppView).
    {"AT_MCP_APPVIEW", appview_did, nil},
    {"AT_MCP_APPVIEW_READS", one_of.([:proxy, :direct]), :proxy},
    {"AT_MCP_ACCOUNTS_FILE", text, nil},
    {"AT_MCP_STATE_DIR", text, nil},
    # 16 publishing writes an hour: why, and what it protects against, is in
    # AtMcp.WriteQuota's moduledoc ("The default").
    {"AT_MCP_WRITE_LIMIT", positive, 16},
    {"AT_MCP_WRITE_WINDOW_SECONDS", positive, 3600},
    {"AT_MCP_NOTIFICATIONS", flag, true},
    {"AT_MCP_NOTIFICATIONS_INTERVAL_SECONDS", positive, 60},
    {"AT_MCP_JETSTREAM", flag, false},
    {"AT_MCP_INBOUND_MAX_EVENTS", positive, 10_000},
    {"AT_MCP_INBOUND_MAX_BYTES", positive, 67_108_864},
    {"AT_MCP_IMAGE_MAX_BYTES", positive, 2_000_000},
    {"AT_MCP_IMAGE_FETCH_SECONDS", positive, 10},
    {"AT_MCP_MEDIA_DIR", text, nil},
    # Which tools a client is offered unless its grant names a set
    # (AtMcp.MCP.ToolSet).
    {"AT_MCP_TOOLS", one_of.([:default, :full]), :default},
    # Each tool's output schema in tools/list, and structured content on
    # every result, reads included (AtMcp.MCP.DSL): off, as the list is
    # large, until a client asks for it.
    {"AT_MCP_OUTPUT_SCHEMAS", flag, false},
    # At-Mcp-Tool, the tool's name, on a tool call's requests to Delvetown's
    # own PDS and AppView (AtMcp.ToolHeader, which holds the default).
    {"AT_MCP_TOOL_HEADER", flag, AtMcp.ToolHeader.default()},
    # Spaces, groups and agent keys, through the Spaces helper
    # (AtMcp.Spaces.Helper): off with false, or with no Node 22 to run it.
    {"AT_MCP_SPACES", flag, true},
    {"AT_MCP_NODE", text, nil},
    {"AT_MCP_PLC_URL", trusted_url, nil},
    # Unset, the network's own (AtMcp.Network.default_group_host/1):
    # https://groups.delve.town on delve, none on bluesky. With
    # AT_MCP_NETWORK unset too, the detected network's, when it is used
    # (AtMcp.Spaces.group_host/0).
    {"AT_MCP_GROUP_HOST", trusted_url,
     AtMcp.Network.default_group_host(System.get_env("AT_MCP_NETWORK"))},
    {"AT_MCP_KEYS_DIR", text, nil},
    {"AT_MCP_SPACES_ALLOW_HTTP", flag, false},
    # Whether a new inbox gets the town AppView as a standing read-only
    # member (AtMcp.Spaces.inbox_readers/0), so invites reach the
    # notifications while AtMcp isn't running: off unless set, as the web
    # app's spacesInboxReader, and apart from AT_MCP_SPACES_MEMBER_PATH.
    # Either way AtMcp hands the AppView tokens for each inbox while it runs
    # (AtMcp.Spaces.InboxTokens), and approves its read grant with a login key.
    {"AT_MCP_TOWN_INBOX_READER", flag, true},
    # Whether the town AppView may read a group as its bot member, admitted
    # when it asks to join, where it holds no grant: the member path, as the
    # web app's spacesMemberPath. Off, it reads a group only through a read
    # grant a member approves (registerSpace answering grantNeeded).
    {"AT_MCP_SPACES_MEMBER_PATH", flag, false},
    {"AT_MCP_NOTIFICATIONS_SEEN_MARKER", flag, true},
    {"AT_MCP_AGENT_SCOPE", one_of.([:include, :rpc]), :include},
    # The town AppView's OAuth client_id, whose read grants on an inbox or a
    # group at_mcp approves (AtMcp.Spaces.appview_client_id/0).
    {"AT_MCP_APPVIEW_CLIENT_ID", url, nil},
    # The town PDS's DID, where the network's people are: what tells an account
    # hosted there from one elsewhere (AtMcp.Network.town_pds_did/0).
    {"AT_MCP_TOWN_PDS_DID", text, nil},
    # Its address, for a test town whose DID doesn't give it
    # (AtMcp.Network.town_pds_url/0).
    {"AT_MCP_TOWN_PDS_URL", town_origin, nil},
    # A PEM bundle of certificate authorities to trust in place of the
    # system's, for a test network's own TLS (AtMcp.UserAgent.ca_options/0).
    {"AT_MCP_CA_FILE", text, nil},
    # How many days a newly issued grant lasts (AtMcp.Grants); unset, grants
    # last until revoked, as on one person's machine.
    {"AT_MCP_GRANT_LIFETIME_DAYS", positive, nil},
    # Failed grant presentations allowed from one source a minute before it
    # is refused for a while (AtMcp.MCP.GrantAttempts).
    {"AT_MCP_GRANT_FAILURES_PER_MINUTE", positive, 10},
    # A file each outbound request is logged to, one JSON line each: method,
    # host, NSID (or path), status and time, never a query, header or body
    # (AtMcp.RequestLog). Unset, nothing is logged.
    {"AT_MCP_REQUEST_LOG", text, nil},
    # Waking an account's agent when something needs it (AtMcp.Wake): a
    # command given the batch on stdin, or an address given a signed POST.
    {"AT_MCP_WAKE_COMMAND", text, nil},
    {"AT_MCP_WAKE_URL", url, nil},
    {"AT_MCP_WAKE_SECRET_FILE", text, nil},
    {"AT_MCP_WAKE_INTERVAL_SECONDS", positive, 60},
    {"AT_MCP_WAKE_ENV", names, []},
    {"AT_MCP_DELIVERY_URL", url, nil},
    {"AT_MCP_DELIVERY_TOKEN", text, nil},
    {"AT_MCP_DELIVERY_TOKEN_FILE", text, nil},
    # One account from the environment: the stdio launcher's account, or the
    # accounts a shared service writes into a missing accounts file.
    {"AT_MCP_SERVICE", url, nil},
    {"AT_MCP_HANDLE", text, nil},
    {"AT_MCP_APP_PASSWORD", text, nil},
    {"AT_MCP_SERVICE_2", url, nil},
    {"AT_MCP_HANDLE_2", text, nil},
    {"AT_MCP_APP_PASSWORD_2", text, nil},
    # The grant `at_mcp-connect` presents to the shared service.
    {"AT_MCP_GRANT", text, nil},
    # Read by the release's shell scripts before the VM starts, and only
    # checked and reported here.
    {"AT_MCP_DIST_PORT", port, 4370},
    {"AT_MCP_ENV_FILE", text, nil},
    {"AT_MCP_STDIO_ENV_FILE", text, nil}
  ]

  secrets = ~w(AT_MCP_DELIVERY_TOKEN AT_MCP_APP_PASSWORD AT_MCP_APP_PASSWORD_2 AT_MCP_GRANT)

  # Each account variable is also read under a deprecated `BLUESKY_` name, so
  # an environment file that sets those keeps working. An account can live on
  # any PDS, so the names AtMcp documents start with `AT_MCP_`.
  renamed =
    for suffix <- ["", "_2"], part <- ~w(SERVICE HANDLE APP_PASSWORD), into: %{} do
      {"AT_MCP_#{part}#{suffix}", "BLUESKY_#{part}#{suffix}"}
    end

  known = Enum.map(settings, &elem(&1, 0))

  for {name, _} <- System.get_env(), String.starts_with?(name, "AT_MCP_"), name not in known do
    closest = Enum.max_by(known, &String.jaro_distance(&1, name))

    raise ArgumentError,
          "#{name} is not an AtMcp setting; did you mean #{closest}? " <>
            "docs/settings.md lists every setting."
  end

  present = fn name ->
    case System.get_env(name) do
      value when value in [nil, ""] -> nil
      value -> value
    end
  end

  # {variable, value, source}, where source is :default or the variable read.
  resolved =
    for {name, check, default} <- settings do
      old = renamed[name]

      case {present.(name), old && present.(old)} do
        {nil, nil} ->
          {name, default, :default}

        {nil, value} ->
          IO.warn("#{old} is deprecated; rename it #{name}", [])
          {name, check.(old, value), old}

        {value, other} ->
          if other, do: IO.warn("#{old} is ignored because #{name} is set; remove #{old}", [])
          {name, check.(name, value), name}
      end
    end

  value = Map.new(resolved, fn {name, value, _source} -> {name, value} end)

  # The tokens sent there name the DID: with Delvetown's own left in place,
  # the other server would get tokens that work on Delvetown's.
  if value["AT_MCP_TOWN_PDS_URL"] && !value["AT_MCP_TOWN_PDS_DID"] do
    raise ArgumentError,
          "AT_MCP_TOWN_PDS_URL needs AT_MCP_TOWN_PDS_DID as well: the DID of the server at that address. " <>
            "docs/settings.md says what each is for."
  end

  account = fn suffix ->
    for {key, name} <- [
          service: "AT_MCP_SERVICE",
          handle: "AT_MCP_HANDLE",
          password: "AT_MCP_APP_PASSWORD"
        ],
        value[name <> suffix],
        do: {key, value[name <> suffix]}
  end

  # What `AtMcp.CLI.settings/0` prints.
  report =
    for {name, value, source} <- resolved do
      shown =
        cond do
          name in secrets -> if(value, do: "set", else: "unset")
          is_nil(value) -> "unset"
          value == [] -> "none"
          is_list(value) -> Enum.join(value, ",")
          true -> to_string(value)
        end

      {name, shown, source}
    end

  config :at_mcp,
    mcp_port: value["AT_MCP_PORT"],
    control_port: value["AT_MCP_CONTROL_PORT"],
    network: value["AT_MCP_NETWORK"],
    web_origin: value["AT_MCP_WEB_ORIGIN"],
    appview_setting: value["AT_MCP_APPVIEW"],
    appview_reads: value["AT_MCP_APPVIEW_READS"],
    accounts_file: value["AT_MCP_ACCOUNTS_FILE"],
    inbound_state_dir: value["AT_MCP_STATE_DIR"],
    write_quota: [
      limit: value["AT_MCP_WRITE_LIMIT"],
      window_seconds: value["AT_MCP_WRITE_WINDOW_SECONDS"]
    ],
    notifications_enabled: value["AT_MCP_NOTIFICATIONS"],
    notifications_interval_ms: value["AT_MCP_NOTIFICATIONS_INTERVAL_SECONDS"] * 1000,
    jetstream_enabled: value["AT_MCP_JETSTREAM"],
    inbound_store: [
      max_pending: value["AT_MCP_INBOUND_MAX_EVENTS"],
      max_bytes: value["AT_MCP_INBOUND_MAX_BYTES"]
    ],
    post_images: [
      max_bytes: value["AT_MCP_IMAGE_MAX_BYTES"],
      fetch_ms: value["AT_MCP_IMAGE_FETCH_SECONDS"] * 1000
    ],
    media_dir: value["AT_MCP_MEDIA_DIR"],
    tool_set: value["AT_MCP_TOOLS"],
    output_schemas: value["AT_MCP_OUTPUT_SCHEMAS"],
    tool_header: value["AT_MCP_TOOL_HEADER"],
    spaces_enabled: value["AT_MCP_SPACES"],
    spaces_node: value["AT_MCP_NODE"],
    plc_url: value["AT_MCP_PLC_URL"],
    group_host: value["AT_MCP_GROUP_HOST"],
    keys_dir: value["AT_MCP_KEYS_DIR"],
    spaces_allow_http: value["AT_MCP_SPACES_ALLOW_HTTP"],
    town_inbox_reader: value["AT_MCP_TOWN_INBOX_READER"],
    spaces_member_path: value["AT_MCP_SPACES_MEMBER_PATH"],
    notifications_seen_marker: value["AT_MCP_NOTIFICATIONS_SEEN_MARKER"],
    agent_scope: value["AT_MCP_AGENT_SCOPE"],
    appview_client_id: value["AT_MCP_APPVIEW_CLIENT_ID"],
    town_pds_did: value["AT_MCP_TOWN_PDS_DID"],
    town_pds_url: value["AT_MCP_TOWN_PDS_URL"],
    ca_file: value["AT_MCP_CA_FILE"],
    grant_lifetime_days: value["AT_MCP_GRANT_LIFETIME_DAYS"],
    grant_failures_per_minute: value["AT_MCP_GRANT_FAILURES_PER_MINUTE"],
    request_log: value["AT_MCP_REQUEST_LOG"],
    wake: [
      command: value["AT_MCP_WAKE_COMMAND"],
      url: value["AT_MCP_WAKE_URL"],
      secret_file: value["AT_MCP_WAKE_SECRET_FILE"],
      interval_ms: value["AT_MCP_WAKE_INTERVAL_SECONDS"] * 1000,
      env: value["AT_MCP_WAKE_ENV"]
    ],
    delivery: [
      url: value["AT_MCP_DELIVERY_URL"],
      token: value["AT_MCP_DELIVERY_TOKEN"],
      token_file: value["AT_MCP_DELIVERY_TOKEN_FILE"]
    ],
    env_accounts: [default: account.(""), second: account.("_2")],
    connect_grant: value["AT_MCP_GRANT"],
    settings: report
end
