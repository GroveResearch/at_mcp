defmodule AtMcp.ToolHeader do
  @moduledoc """
  `At-Mcp-Tool: <tool name>` on the requests an MCP tool call makes to
  Delvetown's own services, so Delvetown's logs show which tools are used,
  where they otherwise show only XRPC methods, which many tools share.

  `AT_MCP_TOOL_HEADER` turns it on or off (`enabled?/0`); `default/0` is
  the one place its default is written. On, a request carries it only when
  all of these hold:

  - the network is delve (`AtMcp.Network.name/0`);
  - it is made during a tool call (`with_tool/2`, around each `tools/call`
    in `AtMcp.MCP.DSL`), by the process running the call, a task it started
    (`Task` records it in `$callers`), or the account's task running the call
    for it (`carry/1`, `AtMcp.Effects`);
  - its origin (scheme, host and port) is one of `origins/0`: Delvetown's
    own PDS and AppView, as `AtMcp.Network` writes them
    (`https://pds.delve.town`, `https://api.delve.town`). Nothing else
    adds one: not `AT_MCP_SERVICE` or an account's saved service (a member
    hosted elsewhere sets `AT_MCP_NETWORK=delve` too, and an OAuth
    account's service comes from its token), not `AT_MCP_APPVIEW` or the
    AppView a test copy's `/settings.json` names, and nothing a response,
    record or DID document says. A staging or test copy of Delvetown gets
    no header.

  It carries the tool's name and nothing else. Start-up, sign-in and session
  refresh, the notification and Jetstream loops, delivery and wake, and the
  `at_mcp-accounts` commands run outside any tool call, so carry none. A
  request `AtMcp.Spaces.Guard` pinned to an address it checked carries none
  either: it goes to a host someone else named.

  The Spaces helper's requests are decided the same way: `helper_params/1`
  adds the tool and these origins to a helper call made during a tool call,
  and the helper adds the header to its fetches to those origins alone
  (spaces_helper/src/toolheader.ts).
  """

  @tool :at_mcp_tool

  @doc """
  What `get_account_context` says of it: `"on"` when tool calls send it
  (switched on, on delve), else `"off"`.
  """
  def status,
    do: if(enabled?() and AtMcp.Network.name() == :delve, do: "on", else: "off")

  @doc "The header's name."
  def name, do: "at-mcp-tool"

  # On: the header carries a tool's name alone, only to Delvetown's own PDS
  # and AppView. AT_MCP_TOOL_HEADER=false turns it off.
  @default true

  @doc """
  Whether the header is sent when `AT_MCP_TOOL_HEADER` is unset: the one
  default, which config/runtime.exs and `enabled?/0` both read.
  """
  def default, do: @default

  @doc "Whether the header is sent at all: `AT_MCP_TOOL_HEADER` (`:tool_header`), else `default/0`."
  def enabled?, do: Application.get_env(:at_mcp, :tool_header, @default) == true

  @doc "Runs `fun` as the tool call `tool`, and restores what was there before."
  def with_tool(tool, fun) when is_binary(tool) and is_function(fun, 0) do
    previous = Process.get(@tool)
    Process.put(@tool, tool)

    try do
      fun.()
    after
      if previous, do: Process.put(@tool, previous), else: Process.delete(@tool)
    end
  end

  @doc """
  `fun`, made to run as the tool call this process is in, if any: for work a
  tool call hands to another process that `$callers` doesn't lead back from
  (the account's call tasks, which `AtMcp.Effects`'s owner starts).
  """
  def carry(fun) when is_function(fun, 0) do
    case current() do
      nil -> fun
      tool -> fn -> with_tool(tool, fun) end
    end
  end

  @doc """
  The tool call this process is part of, or nil: its own, or that of the
  nearest process in `$callers` that is in one.
  """
  def current do
    case Process.get(@tool) do
      nil -> from_callers(Process.get(:"$callers", []))
      tool -> tool
    end
  end

  # `handle_call_tool` runs in the MCP server's own long-lived process, so
  # a task that process started and never awaited would see whichever tool
  # it is running at the time; nothing starts one today. A fire-and-forget
  # task started from a call's own process sees its tool until that process
  # ends, and nothing after.
  defp from_callers([]), do: nil

  defp from_callers([pid | rest]) when is_pid(pid) do
    case Process.info(pid, {:dictionary, @tool}) do
      {{:dictionary, @tool}, tool} when is_binary(tool) -> tool
      _ -> from_callers(rest)
    end
  end

  defp from_callers([_ | rest]), do: from_callers(rest)

  @doc """
  The origins the header may go to: Delvetown's own PDS and AppView, on
  delve; none on any other network. `:tool_header_origins` replaces the two
  for a test's local servers: application configuration, not an operator
  setting (nothing in config/runtime.exs reads it).
  """
  def origins do
    if AtMcp.Network.name() == :delve do
      Application.get_env(:at_mcp, :tool_header_origins, [
        AtMcp.Network.default_service(),
        AtMcp.Network.own_appview_url()
      ])
      |> Enum.flat_map(&origin/1)
      |> Enum.uniq()
    else
      []
    end
  end

  @doc """
  The headers to add to a request for `url` (a `URI` or a string): the
  tool's, or none.
  """
  def headers(url) do
    with true <- enabled?(),
         tool when is_binary(tool) <- current(),
         [origin] <- origin(url),
         true <- origin in origins() do
      [{name(), tool}]
    else
      _ -> []
    end
  end

  @doc """
  `request` (a `Req.Request`) with the header as `headers/1` decides it for
  its URL, and without it otherwise: a redirect Req follows comes back
  through here with the header the first hop had, and goes on without it
  unless its own origin is one of `origins/0`. One pinned to a checked
  address (a `Host` header of its own, `AtMcp.Spaces.Guard`) never has it.
  """
  def put(%Req.Request{} = request) do
    request = Req.Request.delete_header(request, name())
    pinned? = Req.Request.get_header(request, "host") != []

    case if(pinned?, do: [], else: headers(request.url)) do
      [{header, tool}] -> Req.Request.put_header(request, header, tool)
      [] -> request
    end
  end

  @doc """
  `params` for the Spaces helper call `method`, with `atMcpTool` (the tool
  and the origins it may go to) added during a tool call while the header
  is on. Sign-in and keys (`oauth.*`, `key.*`) never carry it.
  """
  def helper_params(method, params) when is_map(params) do
    with true <- enabled?(),
         false <- String.starts_with?(to_string(method), ["oauth.", "key."]),
         tool when is_binary(tool) <- current(),
         [_ | _] = origins <- origins() do
      Map.put(params, :atMcpTool, %{name: tool, origins: origins})
    else
      _ -> params
    end
  end

  def helper_params(_method, params), do: params

  # "scheme://host:port", lower case, with the scheme's default port written
  # out, so https://pds.delve.town and https://pds.delve.town:443 match.
  defp origin(nil), do: []
  defp origin(url) when is_binary(url), do: url |> String.trim() |> URI.parse() |> origin()

  defp origin(%URI{scheme: scheme, host: host, port: port})
       when scheme in ["http", "https"] and is_binary(host) and host != "" do
    port = port || URI.default_port(scheme)
    ["#{scheme}://#{String.downcase(host)}:#{port}"]
  end

  defp origin(_), do: []
end
