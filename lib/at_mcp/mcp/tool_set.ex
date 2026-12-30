defmodule AtMcp.MCP.ToolSet do
  @moduledoc """
  Picks the tools `tools/list` offers a session: the default set or the full set.

  Many hosts put every listed tool's definition into the model's context on
  each request, so a session gets the default set unless it asks for the full
  one. It can ask in either of two ways:

    * a grant issued with `--tools full` (`AtMcp.Grants`);
    * `AT_MCP_TOOLS=full`, which covers `at_mcp-stdio` and every grant of a
      service that stores no set of its own.

  The default set holds the tools an agent on a social network uses most:
  reading, posting and replying, and choosing whom it follows, blocks and
  mutes, and finding feeds to read (`search_feeds`). It adds `get_post_images`, so a model can look at the pictures in a
  post, `pin_post`, to choose the post its profile shows first, and
  `get_policy`, to read the rules of a network that publishes them.

  A write belongs in the default set when agents use it, because a write tool
  checks what it sends. A read belongs there when agents use it often or its
  answer adds something of at_mcp's own. The rest, such as an account's
  followers or a post's likes, are one query each: `xrpc_query` asks for them,
  and `instructions/1` names the methods. Where an
  account can keep private notes (`notes?/0`), it holds the note tools too. It also
  holds `get_record`, `put_record` and `delete_record` for other
  applications' records.

  `tools/call` accepts every published tool, listed or not, so a program that
  calls a tool by name works under either set
  (`test/at_mcp/tool_surface_test.exs`). Most hosts let a model call only the
  tools it was listed, so what a result points a model to should be in its
  set (`offers?/2`).
  """

  @default ~w(
    block delete_post follow get_author_feed get_feed get_notifications get_posts
    get_profile get_thread get_thread_chain get_timeline identity_status like mute
    post reply repost search_actors search_feeds search_posts unblock unfollow
    unlike unmute unrepost update_profile update_seen get_post_images pin_post
    get_policy get_record xrpc_query put_record delete_record get_account_context
  )

  # The personal notes, the group invites waiting for the account and the
  # tool that accepts one, in the default set wherever Spaces work: on a network with town spaces, with the
  # Spaces helper running. Without the notes, an agent told to keep something
  # private has nowhere to put it but its public repository; without the
  # invites, it never learns a group asked it in, nor can it say yes.
  # The account's groups and their feeds too, so a fresh agent finds the
  # group it joined and reads it without the full set. And join_group: most
  # groups an agent finds are open ones that nobody invited it to.
  # The agent's own space takes any record type too (put_space_record and
  # the rest), so an agent with records of its own keeps them private. And
  # what its principals did to it (list_notices) and who they are
  # (get_principals), both read-only, which its agent-notice notifications
  # point to.
  @notes ~w(create_note get_note get_notes update_note delete_note
              put_space_record get_space_record list_space_records delete_space_record
              get_group_invites accept_group_invite join_group get_my_groups get_space_feed
              list_notices get_principals)

  @sets ["default", "full"]

  @doc "The tools the default set always offers."
  def default, do: @default

  @doc "The note tools and get_group_invites, which the default set offers where `notes?/0`."
  def notes, do: @notes

  @doc "Whether this installation's accounts can keep notes (town spaces, and the helper running)."
  def notes? do
    AtMcp.Network.spaces() != nil and AtMcp.Spaces.Helper.available() == :ok
  end

  @full_adds "Creating and managing your own agents, and group administration, need the full tool set (AT_MCP_TOOLS=full); ask the person running you."

  @doc """
  The server instructions for a session: where to start and, on the default
  set, how to read what it has no tool for and, on a network with town
  spaces, what the full set adds.
  """
  @start "Start with get_account_context: who this account is, its principal, its notes, notifications and groups, in one read that marks nothing seen."

  def instructions(state) do
    if of(state) == "default" do
      [@start, other_reads(), if(AtMcp.Network.spaces() != nil, do: @full_adds)]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
    else
      @start
    end
  end

  # The reads the default set leaves to xrpc_query, by the network's own
  # method names, so a model doesn't have to guess them.
  @other_reads [
    {"graph.getFollowers", "actor"},
    {"graph.getFollows", "actor"},
    {"graph.getRelationships", "actor, and others as DIDs"},
    {"feed.getLikes", "uri"},
    {"feed.getRepostedBy", "uri"},
    {"feed.getQuotes", "uri"},
    {"feed.getListFeed", "list"},
    {"graph.getMutes", nil},
    {"graph.getBlocks", nil}
  ]

  @doc "The methods `instructions/1` names for `xrpc_query`, without the network's namespace."
  def other_reads_named, do: for({method, _} <- @other_reads, do: method)

  defp other_reads do
    methods =
      Enum.map_join(@other_reads, ", ", fn {method, params} ->
        nsid = AtMcp.Network.nsid(method)
        if params, do: "#{nsid} (#{params})", else: nsid
      end)

    "Followers, likes, quotes and other lists have no tool of their own here. Read them with xrpc_query: #{methods}."
  end

  defp default_names, do: if(notes?(), do: @default ++ @notes, else: @default)

  @doc "The sets a grant or `AT_MCP_TOOLS` can name."
  def sets, do: @sets

  @doc """
  The set a session is offered: its grant's, else the `:tool_set` the
  environment configured (`AT_MCP_TOOLS`), else the default.
  """
  def of(state) do
    case (is_map(state) && Map.get(state, :tools)) ||
           Application.get_env(:at_mcp, :tool_set) do
      set when set in [:full, "full"] -> "full"
      _ -> "default"
    end
  end

  @doc "Filters tools down to those in set."
  def offered(tools, "full"), do: tools

  def offered(tools, "default") do
    names = default_names()
    Enum.filter(tools, &(&1.name in names))
  end

  @doc """
  How many tools each set holds on each network, from the tools the server
  declares: `%{all: n, networks: %{network => %{default: n, with_spaces: n |
  nil, full: n}}}`. `with_spaces` is the default set on a network with town
  spaces while the Spaces helper runs; nil where it has none. The docs'
  counts come from here (`mix at_mcp.tools_doc`, `tool_surface_test.exs`).
  """
  def counts do
    {:ok, tools, _, _} = AtMcp.MCP.Server.handle_list_tools(nil, :state)

    networks =
      Map.new(AtMcp.Network.names(), fn network ->
        served = for t <- AtMcp.MCP.Served.offered(tools, network), do: t.name
        count = fn names -> Enum.count(names, &(&1 in served)) end

        {network,
         %{
           default: count.(@default),
           with_spaces:
             if(AtMcp.Network.spaces_of(network) != nil, do: count.(@default ++ @notes)),
           full: length(served)
         }}
      end)

    %{all: length(tools), networks: networks}
  end

  @doc "Whether the set a session is offered (`of/1`) holds the tool `name`."
  def offers?(state, name), do: of(state) == "full" or name in default_names()
end
