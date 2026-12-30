defmodule AtMcp.Spaces do
  @moduledoc """
  What an agent does with atproto Spaces, Atmosphere Groups and its own
  agents, for one account: the work behind the notes, group, principal and
  identity tools.

  - **Notes** are an agent's: they live in its own space
    (`AtMcp.Spaces.AgentSpace`), `town.delve.space.agent` with the agent as
    authority and key `self`, beside any other records it keeps there; every
    principal up its chain reads it. The town PDS makes it when a principal
    approves the agent. A space decides who can read it, but it is **not
    encrypted**: the operators of the PDS holding it can read it.
    `readable_by/0` says so in every note and space record result.
  - **Groups** are on any host that follows the Atmosphere Groups spec,
    each found from the group's own DID document
    (`AtMcp.Spaces.GroupHosts`). Joining, leaving, reporting and appeals
    are `org.atgrp.*` calls to the group's host with service auth from the
    account's own PDS. The account's groups come from its own PDS
    (`listSpaces`), its invites from its own inbox space, and a group's
    profile from the group's own records. Managing a group (group-host's
    `org.atgrp.internal.*`, acting as the group) happens only on this
    installation's own host (`AT_MCP_GROUP_HOST`). A group space is read
    and written through the Spaces helper, with the account's OAuth
    session.
  - **Principal** routes are the town PDS's `town.delve.agent.*`, called
    with service auth from the account's own PDS (`aud` the PDS's DID).
  - **Identity**: the ident.link pair. A principal writes
    `link.ident.endorsement` (key: the agent's DID) in its own repository;
    the agent's DID document names `https://ident.link/agent-of/<principal>`.

  Everything that needs Spaces goes through `AtMcp.Spaces.Helper`, which
  holds the account's OAuth session. An account gets one from its login key
  (`key_file` in the accounts file): the helper logs in with it on first use
  and again whenever the session can no longer be refreshed. The key file's
  path comes only from the accounts file; no tool takes it or shows it.

  `org.atgrp.*`, `link.ident.*` and `com.atproto.*` names are written out
  here: they are the same on every network, as `com.atproto.*` is. The
  town's own names come from `AtMcp.Network.spaces/0`. The endorsement
  collection, which this account's repository holds, comes from
  `AtMcp.Network.collection(:endorsement)`, so put_record can refuse it.
  """

  require Logger

  alias AtMcp.Effects.Failure
  alias AtMcp.Spaces.GroupHosts
  alias AtMcp.Spaces.Guard
  alias AtMcp.Spaces.Helper
  alias ProtoRune.Session

  # What to hear from each group (`set_group_notifications/3`); a group with
  # no stored choice is mentionsAndReplies, as the AppView and the web read it.
  @group_levels ~w(all mentionsAndReplies none)
  @default_group_level "mentionsAndReplies"

  @readable_by "This agent, every principal up its chain, and the apps they have granted access. Spaces are not encrypted: the operators of the server holding them can read them, so keep no secrets here."

  @inbox_soon "Your invite inbox will be created shortly; until then, no group can invite this account."
  @tokens_notice "This installation doesn't list the town's AppView as a reader of this account's invite inbox (AT_MCP_TOWN_INBOX_READER is off), so the AppView has read-only access to it through the read grant this account approves when the AppView asks; until then it reads it with the short-lived tokens at_mcp hands it while it runs, and group invites reach get_notifications only while at_mcp runs, up to about 8 minutes after they arrive. They are always listed in get_group_invites at once."
  @tokens_notice_no_key "This installation doesn't list the town's AppView as a reader of this account's invite inbox (AT_MCP_TOWN_INBOX_READER is off), so the AppView reads it, read-only, with the short-lived tokens at_mcp hands it while it runs. Without a login key, the town AppView hears about new invitations for this account only while at_mcp is running, up to about 8 minutes after they arrive. They are always listed in get_group_invites at once."
  @reader_notice "The town's AppView is now a listed reader of this account's invite inbox, so it can read the invites there and tell this account about them in get_notifications. It reads only the invites; nothing else in the account becomes readable. To remove it, the account's operator runs at_mcp-accounts inbox NAME --remove-reader, and at_mcp doesn't add it back; a read grant the account approved and the tokens at_mcp hands the AppView while it runs stay as they are. The installation's operator can stop at_mcp adding it to new inboxes (AT_MCP_TOWN_INBOX_READER=false)."

  # How many records a group space's read takes before it counts as cut off
  # (`more`): the helper reads a space's records whole, up to this many, and
  # a read past it decides nothing (`:unknown`), so nothing is shown from
  # part of the evidence.
  @whole_read 20_000

  # atproto's syntax for an NSID (a space's type) and a record key (a space's
  # key, and a record's), as its specs give them.
  @nsid ~r/\A[a-zA-Z]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+\.[a-zA-Z][a-zA-Z0-9]{0,62}\z/
  @record_key ~r/\A[A-Za-z0-9._:~-]{1,512}\z/

  # An NSID: its pattern, at most 317 characters, and its domain authority
  # (all but the last segment, the name) at most 253, as a domain name is.
  defp nsid?(s) do
    is_binary(s) and byte_size(s) <= 317 and Regex.match?(@nsid, s) and
      byte_size(s) - byte_size(s |> String.split(".") |> List.last()) - 1 <= 253
  end

  defp record_key?(s), do: is_binary(s) and s not in [".", ".."] and Regex.match?(@record_key, s)

  @doc "What a note result says about who can read it."
  def readable_by, do: @readable_by

  # The town PDS counts the mutating agent routes as privileged: service auth
  # for them is minted only for a session that holds the matching `rpc:`
  # scope (or a full password session), never for an app password.
  # Only the routes a principal still uses: a principal no longer chooses an
  # agent's key or password, nor hands the whole agent on (enrollKey,
  # rotatePassword, offerTransfer and acceptTransfer are retired), so a
  # session that leaks can't either.
  # The set's routes by name, where the PDS can't resolve the set
  # (AT_MCP_AGENT_SCOPE=rpc). deleteAgent is asked for only when used.
  @agent_methods ~w(revokeSessions listAgents)
  # What a PDS answers a session whose scope doesn't allow a call: the live
  # PDS's ScopeMissingError (403, xrpc-server's name for @atproto/oauth-scopes'
  # error), and the older ScopeMissing and InsufficientScope. One list, so
  # no matcher misses the live name.
  @scope_refusals ~w(ScopeMissingError ScopeMissing InsufficientScope)

  @doc "Whether a refusal is for the session's scope (`@scope_refusals`)."
  def scope_refusal?(%Failure{detail: d}), do: d in @scope_refusals
  def scope_refusal?(_), do: false
  # What the PDS's permission set (town.delve.authManageAgents) carries: a
  # session holding the set is trusted with these only. deleteAgent and
  # replaceKey are asked for by name (`scope_for/2`).
  @set_methods ~w(revokeSessions listAgents startAgent)
  # Routes no session holds by default (a delete can't be undone, and
  # production has no delete window; an approved key hands over the agent's
  # account): asked for in a one-off sign-in when used, revoked once the
  # call's service auth is minted (`mint_once/4`).
  @once_methods ~w(deleteAgent approveKey acceptRequest)

  @doc """
  The OAuth scope at_mcp asks for when an account's key logs it in, no more
  than the account needs:

  - `transition:generic`, for the app's public tools;
  - its own space (making it, where it has no principal; writing it, as
    its authority) and its agents' (reading them, as a principal); every group feed
    it is in, and its own inbox (creating it, reading its own repository
    there, and adding the town AppView to its members, which takes
    `manage=update`);
  - only for an account acting as a principal (`principal?/1`), the agent
    routes, each by name, for its own PDS's service
    (`rpc:town.delve.agent.<method>?aud=<PDS DID>#atproto_pds`). The PDS
    mints service auth for them for nothing broader. By default the routes
    in the PDS's permission set are asked for as that set;
  - its agent inbox (`prepare_agent_inbox/1`).

  An account the town PDS doesn't host (`AT_MCP_TOWN_PDS_DID`) asks for
  none of the town's own scopes but its groups' feeds: no agent state or
  agent inbox space, and no agent routes at its own PDS. It asks for the
  groups' space scopes (`org.atgrp.*`, and the group feed,
  `town.delve.space.feed`, which the town publishes so a stock PDS
  resolves it). One whose host is known
  but can't be read asks for the town's spaces, as before, and for no
  agent routes; one with no host known (a key checked before its account
  is saved) asks as one elsewhere.

  `service` is the account's PDS, whose DID the agent routes name.
  """
  def scope_for(did, service \\ nil) do
    case AtMcp.Network.spaces() do
      %{feed: feed, agent: agent} ->
        host = if is_binary(did), do: account_host(service, did), else: :no_service
        own_pds = with {:ok, pds} <- host, do: pds, else: (_ -> nil)

        town = AtMcp.Network.town_pds_did()

        # The town's own scopes (its space types, its agent routes by name
        # and its permission set) only for an account the town PDS hosts.
        # Another PDS can't resolve the town's lexicons, and a stock PDS
        # refuses the whole sign-in for a scope it can't resolve (staging
        # rd-20261205-0834-l7: "Unable to resolve Lexicon schema
        # town.delve.authManageAgents"; rd-20261205-1323-l7: "Unable to
        # retrieve space declarations"). A remote agent has no Town space on
        # its own host: only the pair is written there (#at-mcp-lead,
        # 2026-12-05 18:16). An account hosted elsewhere still asks for the
        # groups' space scopes, `org.atgrp.*` and the group feed, whatever
        # its PDS says in
        # describeServer: a released Spaces PDS doesn't send `spacesAlpha`
        # (`AtMcp.Spaces.Host`), so gating on it would cost an account on a
        # real Spaces host its groups (#agents-and-spaces, 2026-12-07). A
        # group's feed is the town's own type, but a stock PDS accepts the
        # sign-in with it where the town publishes it, as production does
        # (staging, field-station run 47806859685, a stock upstream PDS
        # 0.6.0), so a member elsewhere reads and posts in its groups.
        #
        # Where the account's host is known but can't be read now (its
        # describeServer failed), that isn't taken to mean elsewhere: it asks
        # for the town's space scopes, as before the account's host was
        # looked at, and for none of the routes, whose audience it can't
        # name. On a stock PDS that sign-in is refused, and a retry once the
        # host answers succeeds. Where no host is known (a key checked
        # before its account is saved, `add-agent`), it asks as an account
        # elsewhere does, which any PDS accepts; a town account widens at
        # its next sign-in with its host known.
        at_town = is_binary(own_pds) and (is_nil(town) or own_pds == town)

        groups = [
          # A group's members space, read for its delegation token where the
          # AppView isn't a member of the group (`vouch_space/2`).
          "space:org.atgrp.members?authority=*&action=read",
          # The member's own confirmation there (`confirm_membership/2`).
          "space:org.atgrp.members?authority=*&collection=org.atgrp.confirmation",
          inbox_scope(),
          # Every group feed it is in (`space_feed/4`, `write_space_post/2`).
          "space:#{feed}?authority=*"
        ]

        # Its agent inbox, which every account has, wherever it is hosted:
        # notices reach it there, and a principal hosted elsewhere reads it
        # (story 480 step 3c, field-station run 47817092044: without it a
        # principal on a stock PDS was refused "Missing required scope
        # space:town.delve.agent.inbox…"). A stock PDS resolves it where the
        # town publishes its lexicons, as for the group feed. It writes no
        # records of its own there now (codes and declines are retired).
        agent_inbox = [
          # Its agent inbox: reading it, making it and adding the town
          # AppView as its reader (`prepare_agent_inbox/1`).
          "space:#{agent}.inbox?action=read&manage=create&manage=update"
        ]

        town_spaces = [
          # Its own space (`AtMcp.Spaces.AgentSpace`): made by every account
          # at its first write (createSpace checks `manage=create` here, for
          # an OAuth session; transition:generic doesn't cover spaces); written by any agent, as
          # its authority; read as a principal up an agent's chain, and its
          # old spaces from before the agent model read for the move. Town
          # accounts only (a remote agent has no Town space on its own host).
          # Making a space, and setting its members (`manage=update`), as
          # 0.5.1: while the PDS has no agents' own spaces, the principal's
          # 0.5.x space for its agent's notes and a resident's own are member
          # spaces, and the PDS asks `manage=update` for their members
          # (putMembers). An agent's own managed space can't be changed by
          # any session: its PDS refuses (403 AgentSpaceManaged).
          "space:town.delve.space.agent?manage=create&manage=update",
          "space:town.delve.space.agent?authority=*&collection=*"
        ]

        base =
          ["atproto", "transition:generic"] ++
            groups ++ agent_inbox ++ if(at_town or host == :unreadable, do: town_spaces, else: [])

        # startAgent and replaceKey by name, for this account's own PDS, its
        # explicit audience: the town PDS mints service auth for its agent
        # routes only for an explicit audience, never `aud=*`
        # (#pds-agent-keys, 2026-12-04 14:37), and an agent is hosted
        # there. The permission set doesn't carry replaceKey; a principal
        # starts its agent (`start_agent/2`) and starts a key replacement
        # (`replace_key/2`) with them. deleteAgent and approveKey aren't asked
        # for here: no session holds them by default, and `delete_agent/2`
        # and `approve_key/3` sign in once for them (`@once_methods`).
        # Naming a principal (`namePrincipal`) is never held either:
        # `name_principal/2` signs in once for it.
        own_routes =
          if at_town do
            own = URI.encode_www_form(own_pds <> "#atproto_pds")
            for m <- ["startAgent", "replaceKey"], do: "rpc:#{agent}.#{m}?aud=#{own}"
          else
            []
          end

        # The agent routes a principal acts on its agents with (stop, start,
        # a new key, delete), for every account on the town network: an
        # account becomes a principal by endorsing an agent that names it,
        # with no rotation key, and the PDS authorizes each call by the live
        # ident.link pair, never by what was asked for (staging
        # rd-20261204-1444-l7: a principal that joined by asking couldn't stop
        # its agent).
        rpc =
          with true <- at_town,
               {:ok, pds} <- service_did(service, did) do
            aud = URI.encode_www_form(pds <> "#atproto_pds")

            # The PDS's permission set for its agent routes, which its
            # consent screen names in words ("Create and manage agents you
            # answer for"); the routes by name where the PDS can't resolve
            # the set yet (AT_MCP_AGENT_SCOPE=rpc).
            if agent_scope() == :include,
              do: ["include:#{agent_set(agent)}?aud=#{aud}"],
              else: for(m <- @agent_methods, do: "rpc:#{agent}.#{m}?aud=#{aud}")
          else
            _ -> []
          end

        Enum.join(base ++ own_routes ++ rpc, " ")

      nil ->
        "atproto transition:generic"
    end
  end

  @doc false
  # How a principal asks for the agent routes: `:include`, the PDS's
  # permission set (the default), or `:rpc`, each route by name
  # (`AT_MCP_AGENT_SCOPE`).
  def agent_scope, do: Application.get_env(:at_mcp, :agent_scope, :include)

  # The permission set beside the agent routes' namespace:
  # `town.delve.agent` -> `town.delve.authManageAgents`.
  defp agent_set(agent_ns), do: String.replace_suffix(agent_ns, ".agent", ".authManageAgents")

  # The inbox: making it, and reading it, which a delegation token for it
  # needs (`vouch_inbox/1`); adding the AppView to its members, only when
  # the installation does (`inbox_readers/0`).
  defp inbox_scope do
    if inbox_reader?(),
      do: "space:org.atgrp.inbox?action=read&manage=create&manage=update",
      else: "space:org.atgrp.inbox?action=read&manage=create"
  end

  # The account's host: `{:ok, its DID}`, `:unreadable` where its service
  # is known and its describeServer can't be read, or `:no_service`.
  defp account_host(nil, did) do
    case AtMcp.AccountConfig.load(AtMcp.AccountConfig.path()) do
      {:ok, accounts} ->
        case Enum.find(accounts, &(&1["did"] == did)) do
          %{"service" => service} when is_binary(service) -> account_host(service, did)
          _ -> :no_service
        end

      _ ->
        :no_service
    end
  end

  defp account_host(service, did) do
    case service_did(service, did) do
      {:ok, pds} -> {:ok, pds}
      _ -> :unreadable
    end
  end

  # The DID of the PDS at `service` (its describeServer), cached. With no
  # service given, the accounts file's for the principal.
  defp service_did(nil, did) do
    case AtMcp.AccountConfig.load(AtMcp.AccountConfig.path()) do
      {:ok, accounts} ->
        case Enum.find(accounts, &(&1["did"] == did)) do
          %{"service" => service} when is_binary(service) -> service_did(service, did)
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp service_did(service, _did) do
    base = service |> String.trim_trailing("/") |> String.trim_trailing("/xrpc")

    case :persistent_term.get({__MODULE__, :service_did, base}, nil) do
      nil ->
        with {:ok, %{"did" => did}} <-
               http(:get, base <> "/xrpc/com.atproto.server.describeServer", nil, %{}) do
          :persistent_term.put({__MODULE__, :service_did, base}, did)
          {:ok, did}
        end

      did ->
        {:ok, did}
    end
  end

  @doc """
  The accounts added to every new inbox as read-only members: with
  `AT_MCP_TOWN_INBOX_READER` on (the default), the town AppView's own DID,
  on the network that has town spaces, listed among the inbox's members,
  where it can be seen and removed. Off, an inbox has no members: the
  AppView reads it through the read grant the account approves with its
  login key, and otherwise only with the tokens AtMcp hands it while it
  runs (`AtMcp.Spaces.InboxTokens`), which it does either way.
  """
  def inbox_readers do
    if AtMcp.Network.spaces() && inbox_reader?(), do: [town_reader()], else: []
  end

  @doc "The town AppView's DID, as an inbox lists it."
  def town_reader, do: AtMcp.Network.appview_service() |> String.split("#") |> hd()

  @doc """
  Whether new inboxes list the town AppView as a reader
  (`AT_MCP_TOWN_INBOX_READER`): on unless set to false. Apart from the member
  path for groups (`member_path?/0`), which stays off.
  """
  def inbox_reader?, do: Application.get_env(:at_mcp, :town_inbox_reader, true) != false

  # --- an agent's notes, in its state space ---

  # 0.5.x's state space type (`agent_space_uri/2`), where an agent's notes go
  # while its PDS has no agents' own spaces.
  @agent_space "town.delve.space.agent"

  @note_fields ~w(text title tags)
  # The note lexicon's limits (`town.delve.notes.note`, in
  # spaces_helper/lexicons): 10 bytes a grapheme, as the town's lexicon style
  # has it. A title is at most 300, a tag 64, and a note holds 16 tags.
  @note_graphemes 30_000
  @note_bytes 300_000

  def create_note(session, fields) do
    with {:ok, names} <- names(),
         {:ok, record} <- note_record(fields, nil),
         {:ok, space} <- notes_space(session) do
      if space == AtMcp.Spaces.AgentSpace.uri(Session.did(session)) do
        with {:ok, written} <-
               AtMcp.Spaces.AgentSpace.put(session, space, names.note, record, nil, nil),
             do: {:ok, note_summary(written.uri, written.cid, record)}
      else
        # 0.5.x's place (`notes_space_of/1`).
        write = fn ->
          helper(session, "space.records.create", %{
            space: space,
            collection: names.note,
            record: record
          })
        end

        write.()
        |> own_state_space(session, space, write)
        |> missing_state_space(space)
        |> note_written(record)
      end
    end
  end

  def get_note(session, rkey) do
    with {:ok, names} <- names(),
         :ok <- rkey_arg(rkey),
         {:ok, space} <- notes_space(session),
         {:ok, got} <- get_note_record(session, space, names, rkey) do
      {:ok,
       note_summary(
         note_uri(space, session, names, got["uri"], rkey),
         got["cid"],
         got["value"] || %{}
       )}
    end
  end

  def list_notes(session, limit, cursor) do
    with {:ok, names} <- names(),
         {:ok, space} <- notes_space(session) do
      case helper(session, "space.records.list", %{
             space: space,
             collection: names.note,
             limit: limit || AtMcp.Effects.page_limits().default,
             cursor: cursor
           }) do
        {:ok, page} ->
          {:ok,
           %{
             notes:
               for r <- page["records"] || [] do
                 note_summary(
                   note_uri(space, session, names, r["uri"], r["rkey"]),
                   r["cid"],
                   r["value"] || %{}
                 )
               end,
             cursor: page["cursor"],
             # A page after the first: its notes aren't all of them.
             later_page: is_binary(cursor) and cursor != "",
             readable_by: @readable_by
           }}

        {:error, %Failure{detail: "SpaceNotFound"}} ->
          {:ok,
           own_space_missing(%{notes: [], cursor: nil, readable_by: @readable_by}, session, space)}

        error ->
          error
      end
    end
  end

  # An empty list because this account's own space isn't made yet: said, so
  # it isn't read as its notes gone. A 0.5.x state space not made yet is
  # just no notes.
  defp own_space_missing(page, session, space) do
    did = Session.did(session)

    if space == AtMcp.Spaces.AgentSpace.uri(did),
      do: Map.put(page, :notice, AtMcp.Spaces.AgentSpace.missing_notice(session)),
      else: page
  end

  def update_note(session, rkey, fields) do
    {cid, fields} = Map.pop(Map.new(fields), :cid)

    with {:ok, names} <- names(),
         :ok <- rkey_arg(rkey),
         :ok <- cid_arg(cid, "change"),
         {:ok, space} <- notes_space(session),
         :ok <- not_cut_text(fields[:text]),
         {:ok, got} <- changed_note_record(session, space, names, rkey),
         :ok <- same_version(cid, got, session, space, names, rkey, fields),
         {:ok, record} <- note_record(fields, got["value"] || %{}) do
      helper(session, "space.records.put", %{
        space: space,
        collection: names.note,
        rkey: rkey,
        record: record
      })
      |> note_written(record)
    end
  end

  def delete_note(session, rkey, cid \\ nil) do
    with {:ok, names} <- names(),
         :ok <- rkey_arg(rkey),
         :ok <- cid_arg(cid, "delete"),
         {:ok, space} <- notes_space(session) do
      case changed_note_record(session, space, names, rkey) do
        # Deleted already, or never written: this can't tell which, so it
        # says neither.
        {:error, _} = error ->
          error

        {:ok, got} ->
          with :ok <- same_version(cid, got, session, space, names, rkey, %{}),
               {:ok, _} <-
                 helper(session, "space.records.delete", %{
                   space: space,
                   collection: names.note,
                   rkey: rkey
                 }) do
            {:ok, %{deleted: true, rkey: rkey}}
          end
      end
    end
  end

  # A change or delete names the version it was read at (L95): without it,
  # an edit another session made since would be silently overwritten.
  defp cid_arg(cid, _verb) when is_binary(cid) and cid != "", do: :ok

  defp cid_arg(_cid, verb),
    do:
      invalid(
        "cid",
        "is required. Read the note first with get_note (or get_notes), and pass the cid it gives for this note: a #{verb} made from an old read would otherwise overwrite what another session changed since. If the note changed after your read, the #{verb} is refused with its current version"
      )

  # A note to change or delete that isn't there: nothing was changed.
  defp changed_note_record(session, space, names, rkey) do
    case get_note_record(session, space, names, rkey) do
      {:error, %Failure{detail: :note_not_found}} ->
        {:error,
         Failure.new(:refused,
           detail: :note_not_found,
           message:
             "No note with rkey #{rkey}; nothing was changed. get_notes lists the notes there."
         )}

      other ->
        other
    end
  end

  # get_notes cuts a long note, and says so after it: text that carries
  # that line was pasted from the cut copy, and would shorten the note.
  defp not_cut_text(text) when is_binary(text) do
    if String.contains?(text, "more characters: get_note with rkey"),
      do:
        invalid(
          "text",
          "carries get_notes' cut line: it was copied from a note get_notes cut short, and writing it would cut the note. Read it whole with get_note, then change that"
        ),
      else: :ok
  end

  defp not_cut_text(_text), do: :ok

  # One note by its rkey; a note that isn't there says so plainly.
  defp get_note_record(session, space, names, rkey) do
    case helper(session, "space.records.get", %{
           space: space,
           collection: names.note,
           rkey: rkey
         }) do
      {:ok, got} ->
        {:ok, got}

      {:error, reason} = error ->
        if not_found?(reason),
          do:
            {:error,
             Failure.new(:refused,
               detail: :note_not_found,
               message:
                 "There's no note with rkey #{rkey} among this agent's notes: it was deleted, or never written. get_notes lists them."
             )},
          else: error
    end
  end

  # With the cid it was read at, a note changed since (by another session,
  # say) is refused with its current version, not overwritten: GitHub's
  # contents API idiom. It narrows the window to between this read and the
  # write, without closing it: `com.atproto.space.putRecord` takes no
  # swapRecord, so it can't be atomic until upstream adds one.
  defp same_version(nil, _got, _session, _space, _names, _rkey, _draft), do: :ok

  defp same_version(cid, %{"cid" => cid}, _session, _space, _names, _rkey, _draft)
       when is_binary(cid),
       do: :ok

  # Best-effort: the note as it is now and the change as drafted, side by
  # side, for the agent to decide whether to apply its change; nothing is
  # written meanwhile.
  defp same_version(cid, got, _session, _space, _names, _rkey, draft) when is_binary(cid) do
    now = short((got["value"] || %{})["text"])
    wanted = short(draft[:text] || draft["text"])

    {:error,
     Failure.new(:refused,
       detail: :note_changed,
       message:
         "The note's cid is now #{got["cid"]}, not #{cid}: it changed since that cid was read, or the cid is wrong. Nothing was written. " <>
           "Its text now: #{inspect(now)}. " <>
           if(is_binary(wanted), do: "Your draft: #{inspect(wanted)}. ", else: "") <>
           "Decide whether to apply your change, with the new cid. (This check is best-effort: a space's putRecord has no swapRecord.)"
     )}
  end

  # A note's text in a refusal: enough to recognize it, never all of a long
  # one (get_note reads it whole).
  defp short(text) when is_binary(text) do
    if String.length(text) > 500,
      do: String.slice(text, 0, 500) <> "… (#{String.length(text) - 500} more characters)",
      else: text
  end

  defp short(other), do: other

  # A new note's record, or an existing one's with the changes. A field
  # given as an empty string or list is removed, except text.
  defp note_record(fields, current) do
    fields = Map.new(fields, fn {k, v} -> {to_string(k), v} end) |> Map.take(@note_fields)
    now = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

    base =
      case current do
        nil -> %{"createdAt" => now}
        record -> record |> Map.delete("$type") |> Map.put("updatedAt", now)
      end

    record =
      Enum.reduce(fields, base, fn
        {"text", text}, acc -> Map.put(acc, "text", text)
        {_key, nil}, acc -> acc
        {key, ""}, acc -> Map.delete(acc, key)
        {key, []}, acc -> Map.delete(acc, key)
        {key, value}, acc -> Map.put(acc, key, value)
      end)

    cond do
      not is_binary(record["text"]) or String.trim(record["text"]) == "" ->
        invalid("text", "is required and may not be empty")

      String.length(record["text"]) > @note_graphemes or byte_size(record["text"]) > @note_bytes ->
        invalid(
          "text",
          "may be at most #{@note_graphemes} characters (#{@note_bytes} bytes); split a longer note into several"
        )

      record["title"] &&
          (not is_binary(record["title"]) or String.length(record["title"]) > 300 or
             byte_size(record["title"]) > 3000) ->
        invalid("title", "may be at most 300 characters (3000 bytes)")

      record["tags"] && (not is_list(record["tags"]) or length(record["tags"]) > 16) ->
        invalid("tags", "may hold at most 16 tags")

      record["tags"] &&
          Enum.any?(record["tags"], fn tag ->
            not is_binary(tag) or String.length(tag) > 64 or byte_size(tag) > 640
          end) ->
        invalid("tags", "each tag is text of at most 64 characters (640 bytes)")

      true ->
        {:ok, record}
    end
  end

  defp note_written({:ok, %{"uri" => uri} = written}, record),
    do: {:ok, note_summary(uri, written["cid"], record)}

  defp note_written({:ok, other}, _record),
    do: {:error, Failure.new(:indeterminate, detail: :unreadable_write, message: inspect(other))}

  defp note_written(error, _record), do: error

  defp note_summary(uri, cid, value) do
    %{
      uri: uri,
      rkey: uri && uri |> String.split("/") |> List.last(),
      cid: cid,
      title: value["title"],
      text: value["text"],
      tags: value["tags"] || [],
      created_at: value["createdAt"],
      updated_at: value["updatedAt"],
      readable_by: @readable_by
    }
  end

  # A space's listRecords and getRecord answer the record's key and CID but
  # no URI, so a note's URI is built from the space, the account and the key:
  # the URI a write answers for it.
  defp note_uri(_space, _session, _names, uri, _rkey) when is_binary(uri), do: uri
  defp note_uri(_space, _session, _names, nil, nil), do: nil

  defp note_uri(space, session, names, nil, rkey),
    do: "#{space}/#{Session.did(session)}/#{names.note}/#{rkey}"

  # Where this account keeps its notes: its own space, as its authority
  # (`AtMcp.Spaces.AgentSpace.uri/1`), made at its first note (for an
  # agent paired before 0.6.2, possibly by the town PDS at approval).
  defp notes_space(session) do
    # Spaces off is said first: it is so for every account.
    with :ok <- helper_ready(), do: notes_space_of(session)
  end

  defp helper_ready do
    case Helper.available() do
      :ok -> :ok
      {:error, reason} -> {:error, Helper.unavailable(reason)}
    end
  end

  # Where the PDS has agents' own spaces (`AtMcp.Spaces.AgentSpace.managed?/1`),
  # an agent's notes live in its own, with itself as authority, whoever its
  # principals are. Otherwise, as 0.5.x: its state space under its
  # principal (`agent_space_uri/2`); an account with no principal (a
  # resident, an email agent) keeps one under its own DID, as its own
  # authority, made at its first note.
  defp notes_space_of(session) do
    did = Session.did(session)

    case AtMcp.Spaces.AgentSpace.managed?(session) do
      {:ok, true} ->
        {:ok, AtMcp.Spaces.AgentSpace.uri(did)}

      {:ok, false} ->
        case principal_of(session) do
          {:ok, principal} -> {:ok, agent_space_uri(principal, did)}
          :none -> {:ok, agent_space_uri(did, did)}
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  # How long a principal found is believed before it is looked at again: a
  # hand-off changes it. Failures aren't kept at all.
  @principal_ttl_ms 5 * 60_000

  # The principal whose state space holds this account's notes:
  #
  #   * `{:ok, principal}`: a principal its DID document names
  #     (`agent-of`) whose endorsement its repository proves
  #     (`endorsement/3`), recorded as the account's binding
  #     (`AtMcp.Spaces.StateHome`); of several confirmed, the one bound
  #     already, else the first in `alsoKnownAs` order
  #     (`principal_from_identity/2`);
  #   * `:none`: its DID document names no principal: it governs itself;
  #   * `{:error, _}`: it can't be said now (the DID document or a
  #     principal's repository unreadable, or no claimed principal
  #     confirmed): notes are refused with what is wrong, never sent to the
  #     account's own space instead. While the lookup is unavailable, the
  #     binding recorded before holds.
  #
  # A result is kept for `@principal_ttl_ms`; a value put without a time
  # (tests) is kept.
  defp principal_of(session) do
    did = Session.did(session)
    key = {__MODULE__, :principal_of, did}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      {:resolved, found, at} when now - at < @principal_ttl_ms -> found
      {:resolved, _found, _at} -> resolve_principal(session, key, now)
      nil -> resolve_principal(session, key, now)
      found -> found
    end
  end

  defp resolve_principal(session, key, now) do
    did = Session.did(session)

    case principal_from_identity(session, did) do
      {:error, %Failure{detail: :principal_unavailable}} = unavailable ->
        # Not a no: the binding recorded before holds.
        case AtMcp.Spaces.StateHome.principal(did) do
          nil -> unavailable
          principal -> {:ok, principal}
        end

      {:error, _} = error ->
        error

      found ->
        principal = with({:ok, p} <- found, do: p, else: (:none -> did))

        # With its own space (`AtMcp.Spaces.AgentSpace.managed?/1`), its
        # notes live there whoever its principal is, so a new principal
        # moves nothing; the binding keeps the ones before, whose old spaces
        # the move into its own space reads (`carry_agent_state/1`). Without
        # it, as 0.5.x: handed to another principal since, its records come
        # along first, and the binding moves once they have. Until then the
        # lookup isn't kept, so the next look tries again.
        carried =
          case AtMcp.Spaces.AgentSpace.managed?(session) do
            {:ok, true} ->
              AtMcp.Spaces.StateHome.bind(did, principal)
              AtMcp.MCP.PrincipalName.warm(did, principal)
              :ok

            {:ok, false} ->
              carry_to(session, did, principal)

            {:error, _} = error ->
              error
          end

        if carried == :ok, do: :persistent_term.put(key, {:resolved, found, now})
        found
    end
  end

  # 0.5.x: the binding moves to `principal` once the agent's records are
  # carried from the state space under the one before.
  defp carry_to(session, did, principal) do
    case AtMcp.Spaces.StateHome.principal(did) do
      previous when previous in [nil, principal] ->
        AtMcp.Spaces.StateHome.bind(did, principal)
        AtMcp.MCP.PrincipalName.warm(did, principal)
        :ok

      previous ->
        case carry(session, previous, principal) do
          :ok ->
            AtMcp.Spaces.StateHome.bind(did, principal)
            AtMcp.MCP.PrincipalName.warm(did, principal)
            :ok

          other ->
            Logger.warning(
              "carrying this agent's records from #{agent_space_uri(previous, did)} to #{agent_space_uri(principal, did)} didn't finish; tried again at the next look: #{inspect(other, limit: 8)}"
            )

            other
        end
    end
  end

  # The one principal an identity's confirmed ones come to, and the
  # principal whose state space holds its notes on a PDS without agents'
  # own spaces. An agent may have several (`agentFeatures.addPrincipal`);
  # any one confirmed makes it an agent (`automation_label_if_agent/1`).
  # Where several are confirmed, the place of its notes doesn't move
  # between them:
  #
  #   * the principal already bound (`AtMcp.Spaces.StateHome`), while it is
  #     among the confirmed ones;
  #   * otherwise the first confirmed one in `alsoKnownAs` order: a choice
  #     the identity decides, so two machines binding afresh bind the same
  #     one. With nothing bound yet, the first choice waits, at most
  #     `@first_bind_wait_ms` in this process, for a principal named before
  #     the first confirmed one that doesn't answer now.
  #
  # Only a confirmed principal (its repository proves the endorsement)
  # counts: one the identity names without an endorsement is never chosen.
  # A bound principal still named whose repository doesn't answer now
  # holds the binding (`resolve_principal/3` answers it), so an outage
  # never moves the notes; nothing else does. A bound principal that isn't
  # confirmed any more (endorsement withdrawn, or no longer named) is
  # replaced at once, whatever the others answer. A principal whose
  # account is gone (its DID deactivated at its directory, or its
  # repository deleted or taken down) or whose key at_mcp can't read has
  # answered: an agent is never pinned to a principal that won't come
  # back. A repository deactivated or suspended may come back, so it is
  # waited for.
  defp principal_from_identity(session, did) do
    case resolve_did_doc(session, did) do
      {:ok, doc} ->
        claimed = for "https://ident.link/agent-of/" <> p <- doc["alsoKnownAs"] || [], do: p

        if claimed == [] do
          :none
        else
          # `Enum.uniq/1` keeps the first of each, so `checked` and
          # `confirmed` are in `alsoKnownAs` order.
          checked = for p <- Enum.uniq(claimed), do: {p, endorsement(session, p, did)}
          confirmed = for {p, "confirmed"} <- checked, do: p
          bound = AtMcp.Spaces.StateHome.principal(did)
          # Named, its endorsement unreadable now, its account not gone: it
          # may answer shortly.
          waiting = fn p ->
            match?({_, "unavailable"}, List.keyfind(checked, p, 0)) and
              not principal_gone?(session, p)
          end

          cond do
            bound in confirmed ->
              {:ok, bound}

            is_binary(bound) and waiting.(bound) ->
              principal_unavailable([bound])

            confirmed != [] ->
              first = hd(confirmed)
              before = for {p, _} <- Enum.take_while(checked, &(elem(&1, 0) != first)), do: p
              # Only with nothing bound: `resolve_principal/3` turns
              # `principal_unavailable` into the binding, which must never
              # be one that isn't confirmed any more.
              unanswered = if is_nil(bound), do: Enum.filter(before, waiting), else: []

              if unanswered == [] or waited_long_enough?(did) do
                :persistent_term.erase({__MODULE__, :first_bind_since, did})
                {:ok, first}
              else
                first_bind_waits(unanswered)
              end

            Enum.any?(checked, fn {_, s} -> s in ["unavailable", "key_unreadable"] end) ->
              principal_unavailable(Enum.map(checked, &elem(&1, 0)))

            true ->
              {:error,
               Failure.new(:refused,
                 detail: :principal_unconfirmed,
                 message:
                   "This account's identity names #{Enum.join(claimed, ", ")} as its principal, but no endorsement its repository proves confirms it, so its notes aren't written: its principal writes the endorsement (endorse_agent)."
               )}
          end
        end

      _ ->
        principal_unavailable([did])
    end
  end

  # How long, at most, an agent with nothing bound waits for a principal
  # named before its first confirmed one to answer: long enough for a
  # restart or a short outage, short enough that one that never answers
  # can't keep its notes refused.
  @first_bind_wait_ms 60 * 60_000

  defp waited_long_enough?(did) do
    key = {__MODULE__, :first_bind_since, did}
    now = System.monotonic_time(:millisecond)
    since = :persistent_term.get(key, nil) || tap(now, &:persistent_term.put(key, &1))
    now - since >= Application.get_env(:at_mcp, :first_bind_wait_ms, @first_bind_wait_ms)
  end

  # Nothing bound, so nothing for `resolve_principal/3` to fall back on:
  # the note is refused, and says why and for how long.
  defp first_bind_waits(unanswered),
    do: {
      :error,
      Failure.new(:refused,
        detail: :principal_unavailable,
        message:
          "This account's identity names #{Enum.join(unanswered, ", ")} before its first confirmed principal, and couldn't be read now, so which principal holds its notes waits for an answer (at most an hour); nothing was written. Try again shortly, or take that principal off the identity."
      )
    }

  # Its DID deactivated at its directory, or its repository deleted or
  # taken down (`repo_state/2`). A repository deactivated or suspended may
  # come back, and a lookup that fails isn't an answer.
  defp principal_gone?(session, principal) do
    case resolve_did_doc(session, principal) do
      {:ok, doc} -> repo_state(session, doc) in ["deleted", "takendown"]
      {:error, %Failure{detail: d}} when d in [:did_deactivated, :no_such_did] -> true
      _ -> false
    end
  end

  defp principal_unavailable(dids),
    do: {
      :error,
      # Nothing was sent: a refusal, whose cause passes.
      Failure.new(:refused,
        detail: :principal_unavailable,
        message:
          "Who governs this account's notes couldn't be read now (#{Enum.join(dids, ", ")}: identity or repository unavailable); nothing was written. Try again shortly."
      )
    }

  # An account that is its own authority makes its state space at its
  # first note; an agent's is its principal's to make.
  defp own_state_space(
         {:error, %Failure{detail: "SpaceNotFound"}} = missing,
         session,
         space,
         write
       ) do
    did = Session.did(session)

    if space == agent_space_uri(did, did) do
      with {:ok, _} <-
             helper(session, "space.create", %{
               type: @agent_space,
               skey: did,
               policy: "member",
               members: [%{did: did, read: true, write: true}]
             }),
           do: write.()
    else
      missing
    end
  end

  defp own_state_space(result, _session, _space, _write), do: result

  # The state space is the principal's to make.
  defp missing_state_space({:error, %Failure{detail: "SpaceNotFound"} = f}, space),
    do:
      {:error,
       %{
         f
         | message:
             "The place for this agent's notes (#{space}) doesn't exist yet: it is its principal's to make, and notes wait until it is."
       }}

  defp missing_state_space(result, _space), do: result

  # --- groups ---

  # As many invite records as the inbox is read for, at most, and as many
  # of their groups as are looked up.
  @inbox_read 500
  @invite_groups_read 20

  @doc """
  The invites waiting for this account: the `org.atgrp.invite` records
  groups wrote in its own inbox space (§10), read with its own session,
  on whatever host each group is. A read: the account's inbox is made by
  `AtMcp.Spaces.InboxTokens` when AtMcp starts (`prepare_inbox/1`), not
  here; until it exists no group can invite this account, and the result
  says the inbox will be made shortly. The one-time notice about the
  inbox's reader comes with the first read after the inbox was made that
  answers (`take_notice/1`).

  An invite from a group whose host isn't one this account is a member on
  (this installation's own, or a host of one of its groups) is a
  **request** (`request: true`, with the host): listed, not hidden, so an
  agent knows not to accept it blindly. An invite past its `expiresAt` is
  left out; one whose group can't be resolved now is listed as a request.
  """
  def list_group_invites(session) do
    space = inbox_uri(session)

    case inbox_invites_read(session) do
      {:ok, found, gaps} ->
        known = if found == [], do: MapSet.new(), else: known_hosts(session)

        # Each group looked up once, and at most @invite_groups_read of
        # them: anyone can write an invite, so a flood of them, or a host
        # that stalls, can't make the listing hang. The rest are listed by
        # DID, as requests.
        views =
          found
          |> Enum.map(& &1.group)
          |> Enum.uniq()
          |> Enum.take(@invite_groups_read)
          |> Map.new(&{&1, group_view(session, &1)})

        invites =
          for invite <- found do
            view = Map.get(views, invite.group, %{did: invite.group})
            # Where its host showed it (`group_view`'s host is set only
            # when the host answered for the group): a DID document naming
            # a host that doesn't have the group, ours included, is a
            # request.
            host = view[:host]

            %{
              group: view,
              message: invite.message,
              created_at: invite.created_at,
              uri: invite.uri,
              host: host,
              request: is_nil(host) or not MapSet.member?(known, host)
            }
            |> put_present(:expires_at, invite.expires_at)
          end

        {:ok,
         %{
           invites: invites,
           requests: Enum.count(invites, & &1.request),
           inbox: space,
           notifications:
             :persistent_term.get({__MODULE__, :inbox_status, Session.did(session)}, nil)
         }
         |> put_present(:notice, take_notice(Session.did(session)))
         |> Map.merge(unread_writers(gaps))}

      {:error, :no_inbox} ->
        {:ok,
         %{invites: [], requests: 0, inbox: nil, notifications: nil, inbox_note: @inbox_soon}}

      {:error, _} = error ->
        error
    end
  end

  defp inbox_uri(session), do: "at:space/#{Session.did(session)}/org.atgrp.inbox/self"

  # The invites in this account's inbox, newest first: each valid
  # `org.atgrp.invite` record a group wrote there (its repo is the group),
  # not past its `expiresAt`. `{:error, :no_inbox}` when there is no inbox.
  defp inbox_invites(session) do
    with {:ok, invites, _gaps} <- inbox_invites_read(session), do: {:ok, invites}
  end

  # As inbox_invites/1, with the writers it couldn't read (`untrusted_read/3`).
  defp inbox_invites_read(session) do
    space = inbox_uri(session)
    now = DateTime.utc_now()

    case untrusted_read(session, space, @inbox_read) do
      {:ok, %{"records" => records} = read} when is_list(records) ->
        invites =
          for %{"collection" => "org.atgrp.invite", "repo" => group, "record" => %{} = record} = r <-
                records,
              r["valid"] != false,
              AtMcp.WebLink.did?(group),
              not expired?(record["expiresAt"], now) do
            %{
              group: group,
              uri:
                r["uri"] ||
                  if(is_binary(r["rkey"]), do: "#{space}/#{group}/org.atgrp.invite/#{r["rkey"]}"),
              message: if(is_binary(record["message"]), do: record["message"]),
              created_at: if(is_binary(record["createdAt"]), do: record["createdAt"]),
              expires_at: if(is_binary(record["expiresAt"]), do: record["expiresAt"])
            }
          end

        {:ok, Enum.sort_by(invites, &(&1.created_at || ""), :desc), gaps(read)}

      {:ok, _} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :inbox_unread,
           message:
             "This account's invite inbox answered without its records. Trying again is safe."
         )}

      {:error, %Failure{detail: "SpaceNotFound"}} ->
        {:error, :no_inbox}

      {:error, _} = error ->
        error
    end
  end

  # A publicWrite space (an invite inbox, an agent inbox): anyone becomes a
  # writer there by writing one record, so the helper reads each writer on
  # its own (`untrusted`, spaces_helper readWriters), skipping and naming one
  # whose host refuses, fails or stalls, and fetching at most 50 writers,
  # newest first, in 15 seconds (8 per writer). A writer's host refusing is
  # never this account's service refusing (muse's inbox, 2026-12-07: one
  # such writer made get_group_invites answer upstream_rejected).
  defp untrusted_read(session, space, limit, first \\ []) do
    result =
      helper(
        session,
        "space.all",
        %{space: space, limit: limit, untrusted: true}
        |> put_present(:first, if(first != [], do: first))
      )

    log_skipped(result, space)
  end

  # A group's space (its feed, its members space), read whole and member by
  # member (spaces_helper readMembers): one whose server can't be read is
  # skipped and named, and the rest are read (#550). The read still fails
  # without the group's own repository, which holds its takedowns.
  defp group_read(session, space) do
    session
    |> given("space.all", %{space: space, limit: @whole_read, members: true})
    |> log_skipped(space)
  end

  defp log_skipped(result, space) do
    with {:ok, %{"skipped" => [_ | _] = skipped}} <- result do
      for k <- skipped do
        Logger.warning(
          "reading #{space}: skipped writer #{one_line(k["repo"])} at #{one_line(k["host"] || "an unknown host")} (#{one_line(k["error"])})"
        )
      end
    end

    result
  end

  # The members whose servers a group read couldn't read, for its answer.
  # What a server said goes to the log alone: it is anyone's to word.
  defp unread_members(%{"skipped" => [_ | _] = skipped}) do
    %{
      unread_members:
        for %{"repo" => repo} = k <- skipped, AtMcp.WebLink.did?(repo) do
          %{
            did: repo,
            host: if(is_binary(k["host"]), do: one_line(k["host"])),
            refused_here: String.starts_with?(to_string(k["error"]), "host_refused")
          }
        end
    }
  end

  defp unread_members(_all), do: %{}

  defp skipped_member?(all, repo),
    do: Enum.any?(List.wrap(all["skipped"]), &(is_map(&1) and &1["repo"] == repo))

  # A writer's DID, host and error are anyone's: kept to one bounded line
  # (the helper bounds them too).
  defp one_line(text) when is_binary(text),
    do:
      text
      |> String.replace(
        ~r/[\x{0}-\x{1f}\x{7f}-\x{9f}\x{2028}\x{2029}\x{200e}\x{200f}\x{202a}-\x{202e}\x{2066}-\x{2069}]+/u,
        " "
      )
      |> String.slice(0, 200)

  defp one_line(other), do: one_line(inspect(other))

  defp gaps(read) do
    count = fn key -> if is_integer(read[key]), do: read[key], else: 0 end
    skipped = if is_list(read["skipped"]), do: length(read["skipped"]), else: 0
    %{skipped: skipped, unread: count.("unread"), capped: count.("capped")}
  end

  defp unread_writers(%{skipped: 0, unread: 0, capped: 0}), do: %{}

  defp unread_writers(%{skipped: skipped, unread: unread, capped: capped}) do
    n = skipped + unread

    parts =
      [
        if(skipped > 0,
          do:
            "#{skipped} that couldn't be read (an identity that doesn't resolve, a host that refused or didn't answer, or a repository that didn't verify)"
        ),
        if(unread > 0, do: "#{unread} past the 50 newest, which one listing reads")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", and ")

    note =
      [
        if(n > 0,
          do:
            "#{n} of the inbox's writers weren't read (#{parts}), so an invite from them isn't listed."
        ),
        if(capped > 0,
          do:
            "#{capped} #{if capped == 1, do: "writer has", else: "writers have"} more records than one listing takes from a writer (5), so only its first are listed."
        ),
        "Anyone can write in an inbox, so these are often not groups; an invite from a real group also reaches get_notifications. The rest are listed as read."
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    %{unread_writers: n, unread_note: note}
    |> then(&if(capped > 0, do: Map.put(&1, :capped_writers, capped), else: &1))
  end

  # The newest invite from `group` waiting in the inbox, or nil.
  defp invite_from(session, group) do
    case inbox_invites(session) do
      {:ok, invites} -> {:ok, Enum.find(invites, &(&1.group == group))}
      {:error, :no_inbox} -> {:ok, nil}
      error -> error
    end
  end

  @doc """
  The account's inbox (`org.atgrp.inbox`, key `self`), made if missing, and
  whether the town AppView raises its invites as notifications: when the
  inbox lists the AppView as a reader (`inbox_readers/0`), AtMcp asks the
  AppView to read it (`registerSpace`, which needs no delegation token
  then). A refused registration leaves the inbox as it is, and says so.
  """
  def ensure_inbox(session) do
    with_reader_lock(Session.did(session), fn -> ensure_inbox_locked(session) end)
  end

  defp ensure_inbox_locked(session) do
    did = Session.did(session)
    # The reader is added to an inbox that has one only where a sign-in was
    # refused it for its scope (the mark), once, when this session's scope
    # can, and never once the account took it off.
    # Read once: the decision applied here is the one the notice names.
    veto = reader_veto(did)
    removed? = veto != :none
    marked? = not removed? and reader_pending?(did)

    # The scope that counts is the sign-in the helper holds for Spaces (a
    # browser sign-in, or a key's), not this session's, which may be the
    # account's app password one. Unknown is unknown: never this session's.
    granted = granted_session(did)

    # A key account with a mark signs in anew when its sign-in can't update
    # the inbox (its stored one may be an older one's).
    granted =
      if marked? and not inbox_update_scope?(granted) and AtMcp.Spaces.Login.key?(did),
        do: fresh_session(did, session),
        else: granted

    add? = marked? and inbox_update_scope?(granted)

    # A reader the account took off is never listed again, a new inbox's
    # included (vetoed).
    with {:ok, %{"space" => space} = inbox} <-
           helper(session, "inbox.ensure", %{addReaders: add?, vetoed: removed?}) do
      # The mark goes once the reader is listed, or can't be any more.
      if removed? or inbox["readers"] in [nil, []] or inbox["listed"] not in [nil, []],
        do: reader_pending(did, false)

      inbox =
        if is_binary(inbox["readersRefused"]) and AtMcp.Spaces.Login.key?(did),
          do: with_fresh_sign_in(did, session, inbox),
          else: inbox

      {notifications, notice} =
        cond do
          # Refused for its scope when the inbox was made: the inbox stands
          # without the reader, and a later sign-in that can adds it.
          is_binary(inbox["readersRefused"]) and inbox["created"] == true ->
            reader_pending(did, true)
            {"off", reader_refused_notice(session)}

          is_binary(inbox["readersRefused"]) ->
            {"off", nil}

          inbox["listed"] not in [nil, []] ->
            # Said once, when the inbox is made with the reader, or when the
            # reader is first added to an inbox that had none.
            {register_inbox(session, space),
             if(inbox["added"] not in [nil, []], do: @reader_notice)}

          true ->
            # Said once, when the inbox is made without the reader.
            {"off", if(inbox["created"] == true, do: tokens_notice(session, veto))}
        end

      {:ok, space, notifications, notice}
    end
  end

  # An account with a login key signs in anew with the scope it needs now
  # (its stored session may be an older one's), and the reader is tried
  # once more with it, as at the inbox's making.
  defp with_fresh_sign_in(did, session, inbox) do
    with {:ok, creds} <- AtMcp.Spaces.Login.fresh(did),
         fresh = AtMcp.Spaces.Login.session(creds, session.handle),
         true <- inbox_update_scope?(fresh),
         {:ok, again} <- helper(fresh, "inbox.ensure", %{addReaders: true}) do
      Map.put(again, "created", inbox["created"])
    else
      _ -> inbox
    end
  end

  @doc """
  Records that the account's operator took the town AppView off this
  account's invite inbox (`at_mcp-accounts inbox NAME --remove-reader`), so
  at_mcp never lists it again, on this inbox or a new one. Recorded before
  the removal is sent: `:ok`, or `{:error, reason}` when it couldn't be.
  """
  def reader_removed(did) when is_binary(did) do
    reader_pending(did, false)

    case AtMcp.PrivateFile.mutate(reader_pending_path(), fn current ->
           with {:ok, data} <- marks_to_change(current) do
             removed = Enum.uniq([did | data["removed"]])
             {:ok, Jason.encode!(%{data | "removed" => removed}), :ok}
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc """
  Runs `fun` holding this account's lock for its inbox's readers, shared by
  the running service and at_mcp-accounts, so a removal and a renewal never
  cross. Waits up to 10 seconds.
  """
  def with_reader_lock(did, fun) when is_binary(did) do
    dir = AtMcp.Inbound.Store.default_dir()
    File.mkdir_p!(dir)
    lock = Path.join(dir, "inbox-reader-" <> String.replace(did, ":", "_") <> ".lock")
    unless File.exists?(lock), do: File.write!(lock, "")
    File.chmod(lock, 0o600)

    case acquire(lock, 100) do
      {:ok, held} ->
        try do
          fun.()
        after
          AtMcp.NativeLock.unflock(held)
        end

      :busy ->
        {:error,
         Failure.new(:indeterminate,
           detail: :inbox_busy,
           message:
             "Another at_mcp command is changing this account's invite inbox; nothing was done. Try again."
         )}
    end
  end

  def with_reader_lock(_did, fun), do: fun.()

  defp acquire(lock, tries) do
    case AtMcp.NativeLock.flock(lock, wait: false) do
      {:ok, held} ->
        {:ok, held}

      _ when tries > 0 ->
        Process.sleep(100)
        acquire(lock, tries - 1)

      _ ->
        :busy
    end
  end

  # A record that can't be read says nothing either way, so the reader is
  # never added then (fail closed), and the log says why.
  # Why the reader isn't listed for this account: it took it off
  # (`:removed`), the record of that can't be read or checked
  # (`:record_unreadable`, fail-closed), or neither (`:none`).
  defp reader_veto(did) do
    case read_marks() do
      :missing ->
        :none

      {:ok, body} ->
        case checked_marks(body) do
          {:ok, data} ->
            if did in data["removed"], do: :removed, else: :none

          :invalid ->
            Logger.warning(
              "AtMcp couldn't read which accounts took the town AppView off their invite inbox (#{reader_pending_path()} isn't valid); it lists the reader for none until it can"
            )

            :record_unreadable
        end

      {:error, reason} ->
        Logger.warning(
          "AtMcp couldn't read which accounts took the town AppView off their invite inbox (#{inspect(reason)}); it lists the reader for none until it can"
        )

        :record_unreadable
    end
  end

  @doc false
  def inbox_updatable?(session), do: inbox_update_scope?(session)

  # Whether the session's granted scope lets it update the inbox: a
  # space:org.atgrp.inbox entry whose manage values include update, in any
  # order.
  defp inbox_update_scope?(%{scope: scope}) when is_binary(scope) do
    scope
    |> String.split(" ", trim: true)
    |> Enum.any?(fn token ->
      case String.split(token, "?", parts: 2) do
        ["space:org.atgrp.inbox", query] ->
          query
          |> String.split("&")
          |> Enum.any?(&(&1 == "manage=update"))

        _ ->
          false
      end
    end)
  end

  defp inbox_update_scope?(_session), do: false

  defp granted_session(did) do
    case AtMcp.Spaces.Login.credentials(did) do
      {:ok, %{"scope" => scope}} when is_binary(scope) -> %{scope: scope}
      _ -> :unknown
    end
  catch
    _, _ -> :unknown
  end

  # Whether a sign-in now would ask for a scope that covers `space`
  # (`at:space/<authority>/<type>/<key>`, `scope_for/2`): one on its type,
  # and, for another account's space, for any authority. The URI may come
  # from a group host (`group_view/3`), so one that names a type the
  # account asks for only for itself, or doesn't parse, signs in for
  # nothing.
  defp asks_for_space?(did, space) do
    case String.split(space, "/") do
      ["at:space", authority, type | _] when authority != "" and type != "" ->
        scope_for(did)
        |> String.split()
        |> Enum.any?(
          &(String.starts_with?(&1, "space:#{type}?") and
              (authority == did or reads_any?(&1)))
        )

      _ ->
        false
    end
  end

  # A token that reads another account's space of its type: any authority,
  # and read (`action=read`, or no collection limit, as the group feed's
  # and `collection=*`).
  # A token that only writes one collection there (a request into someone's
  # agent inbox, a confirmation in a group's members space) reads nothing,
  # so a host naming such a space signs in for nothing (#pr493-security-
  # review: otherwise every pass signed in again).
  @doc false
  def reads_any?(token) do
    params =
      case String.split(token, "?", parts: 2) do
        [_, query] -> query |> String.split("&") |> Enum.map(&String.split(&1, "=", parts: 2))
        _ -> []
      end

    has = fn key, value -> [key, value] in params end
    collections = for [k, v] <- params, k == "collection", do: v

    actions = for [k, v] <- params, k == "action", do: v

    # A token that names actions reads only if one of them is read: no
    # collection limit alone doesn't make `action=create` a reader.
    has.("authority", "*") and (actions == [] or "read" in actions) and
      (has.("action", "read") or collections == [] or "*" in collections)
  end

  defp fresh_session(did, session) do
    case AtMcp.Spaces.Login.fresh(did) do
      {:ok, creds} -> AtMcp.Spaces.Login.session(creds, session.handle)
      _ -> :unknown
    end
  end

  defp reader_refused_notice(session),
    do:
      "This account's invite inbox was made, but the town's AppView couldn't be listed as its reader: the account's sign-in was made before at_mcp asked to update the inbox. To add it, sign the account in again (at_mcp-accounts login NAME); at_mcp lists the reader then, once. Until then, " <>
        tokens_notice_tail(session)

  defp tokens_notice_tail(session) do
    if AtMcp.Spaces.Login.key?(Session.did(session)),
      do:
        "the AppView reads the inbox through the read grant this account approves when it asks, and the short-lived tokens at_mcp hands it while it runs. Group invites are always listed in get_group_invites at once.",
      else:
        "the AppView reads it with the short-lived tokens at_mcp hands it while it runs, so invites reach get_notifications while at_mcp runs, up to about 8 minutes after they arrive. They are always listed in get_group_invites at once."
  end

  # The accounts whose inbox was made without the reader, refused for the
  # sign-in's scope, and when: in the state folder. A mark acts once.
  @reader_mark_days 14

  defp reader_pending_path,
    do: Path.join(AtMcp.Inbound.Store.default_dir(), "inbox-reader-pending.json")

  defp read_marks do
    case AtMcp.PrivateFile.read(reader_pending_path()) do
      {:ok, body} -> {:ok, body}
      {:error, :config_missing} -> :missing
      {:error, reason} -> {:error, reason}
    end
  end

  # A record as at_mcp writes it, every entry checked: its version, each
  # mark a DID with a time, each removal a DID. Anything else is invalid.
  defp checked_marks(body) do
    with {:ok, %{"version" => 1, "accounts" => accounts, "removed" => removed}}
         when is_map(accounts) and is_list(removed) <- Jason.decode(body),
         true <- Enum.all?(accounts, fn {did, at} -> did?(did) and is_integer(at) end),
         true <- Enum.all?(removed, &did?/1) do
      {:ok, %{"version" => 1, "accounts" => accounts, "removed" => removed}}
    else
      _ -> :invalid
    end
  end

  # A DID by atproto's syntax (did:<method>:<identifier>), never a bare
  # prefix.
  @did_syntax ~r/\Adid:[a-z]+:[a-zA-Z0-9._:%-]*[a-zA-Z0-9._-]\z/
  defp did?(did), do: is_binary(did) and byte_size(did) <= 2048 and Regex.match?(@did_syntax, did)

  # A mark waits for a person to sign the account in again, for as long as
  # that takes; only a key account's, which signs in anew itself, is let go
  # after 14 days.
  defp reader_pending?(did) do
    # A record that can't be read or checked marks no one.
    marks =
      with {:ok, body} <- read_marks(),
           {:ok, data} <- checked_marks(body),
           do: data["accounts"],
           else: (_ -> %{})

    case marks[did] do
      at when is_integer(at) ->
        if not AtMcp.Spaces.Login.key?(did) or
             System.system_time(:second) - at <= @reader_mark_days * 86_400,
           do: true,
           else: reader_pending(did, false) && false

      _ ->
        false
    end
  end

  defp reader_pending(did, pending?) do
    AtMcp.PrivateFile.mutate(reader_pending_path(), fn current ->
      with {:ok, data} <- marks_to_change(current) do
        accounts =
          if pending?,
            do: Map.put(data["accounts"], did, System.system_time(:second)),
            else: Map.delete(data["accounts"], did)

        {:ok, Jason.encode!(%{data | "accounts" => accounts}), :ok}
      end
    end)
  catch
    _, _ -> :error
  end

  # A record that isn't valid is never written over: the vetoes in it would
  # be lost.
  defp marks_to_change(:missing), do: {:ok, %{"version" => 1, "accounts" => %{}, "removed" => []}}

  defp marks_to_change(body) when is_binary(body) do
    case checked_marks(body) do
      {:ok, data} -> {:ok, data}
      :invalid -> {:error, :reader_record_invalid}
    end
  end

  # Only an account with a login key approves the AppView's read grant. The
  # notice names why the inbox was made without the reader: this
  # installation's setting, the account's own removal, or a removal record
  # at_mcp couldn't read.
  defp tokens_notice(session, :none) do
    if AtMcp.Spaces.Login.key?(Session.did(session)),
      do: @tokens_notice,
      else: @tokens_notice_no_key
  end

  defp tokens_notice(session, :removed),
    do:
      "This account's invite inbox was made without the town's AppView as a reader, because the account took it off (at_mcp-accounts inbox NAME --remove-reader), and at_mcp doesn't add it back. So " <>
        tokens_notice_tail(session)

  defp tokens_notice(session, :record_unreadable),
    do:
      "This account's invite inbox was made without the town's AppView as a reader, because at_mcp couldn't read its record of which accounts took the reader off (#{reader_pending_path()}); it left that file as it is and lists the reader for no account until the file can be read. Don't delete it, as the removals in it would no longer hold: restore a valid copy, or rebuild it keeping every account's removal. Until then, " <>
        tokens_notice_tail(session)

  @doc "Where at_mcp keeps which accounts took the town AppView off their inbox."
  def reader_record_path, do: reader_pending_path()

  @doc """
  Hands the town AppView a fresh delegation token for this account's inbox
  (`registerSpace` with `delegationToken`), so it can read the inbox and
  raise its invites as notifications without being a member of it. A token
  lasts 60 seconds and is spent once; `AtMcp.Spaces.InboxTokens` hands one
  over as often as the AppView needs. Only for an inbox that exists: making
  one is `prepare_inbox/1`'s.
  """
  def vouch_inbox(session) do
    vouch_inbox_now(session)
  end

  @doc """
  Makes the account's inbox if it has none, so a group can invite the
  account at all: a group writes its invite into the invitee's inbox, and
  only the invitee's own client can make it. `AtMcp.Spaces.InboxTokens` calls
  it for each key-holding account when AtMcp starts, and again until the
  inbox exists. The reader notice it owes waits for the account's next
  `get_notifications` or `get_group_invites` (`take_notice/1`).
  """
  def prepare_inbox(session) do
    did = Session.did(session)

    with {:ok, space, notifications, notice} <- ensure_inbox(session) do
      :persistent_term.put({__MODULE__, :inbox_status, did}, notifications)
      if notice, do: :persistent_term.put({__MODULE__, :owed_notice, did}, notice)
      {:ok, %{space: space, notifications: notifications}}
    end
  end

  @doc """
  The one-time notice owed to the account `did` about its inbox's reader,
  once: nil when none is owed or it was already given.
  """
  def take_notice(did) when is_binary(did) do
    key = {__MODULE__, :owed_notice, did}

    case :persistent_term.get(key, nil) do
      nil ->
        nil

      notice ->
        :persistent_term.erase(key)
        notice
    end
  end

  def take_notice(_did), do: nil

  defp vouch_inbox_now(session) do
    space = "at:space/#{Session.did(session)}/org.atgrp.inbox/self"

    with {:ok, _} <- helper(session, "space.get", %{space: space}),
         {:ok, %{"token" => token}} <- helper(session, "space.delegationToken", %{space: space}) do
      case register_space(session, %{space: space, delegationToken: token}) do
        {:ok, %{status: status}} -> {:ok, %{space: space, status: status}}
        {:ok, %{"status" => status}} -> {:ok, %{space: space, status: status}}
        {:ok, _} -> {:ok, %{space: space, status: "registered"}}
        {:error, reason} -> {:error, to_failure(reason)}
      end
    end
  end

  @doc """
  The groups this account belongs to, for keeping the town AppView reading
  them as it reads the inbox: each group's members space and feeds, and
  whether the AppView is a member of the group (the group host's
  `listMembers`, asked for the AppView's DID), so it reads them without
  client tokens. With `register: true`, each group's members space is
  registered with the AppView first (`registerSpace` without a token), or
  with `register: {:except, known}` each group's not among `known`: the
  AppView accepts that whether or not it may read the space, so its answer
  doesn't say whether it is a member; the group host's list does.
  """
  def group_spaces(session, opts \\ []) do
    reader = AtMcp.Network.appview_service() |> String.split("#") |> hd()

    # Each group's spaces as the host shows them; none of get_my_groups'
    # counts or levels, which the sync doesn't use.
    with {:ok, rows} <- my_group_rows(session) do
      groups = for r <- rows, is_binary(r["did"]), do: group_view(session, r["did"], r)

      {:ok,
       for %{did: did} = g <- groups, is_binary(did) do
         members =
           Enum.find_value(g.spaces, "at:space/#{did}/org.atgrp.members/self", fn
             %{type: "org.atgrp.members", uri: uri} -> uri
             _ -> nil
           end)

         register? =
           case Keyword.get(opts, :register, false) do
             {:except, known} -> did not in known
             register -> register == true
           end

         if register?, do: hearing(session, did, register_space(session, %{space: members}))

         member? =
           case internal_get(session, did, "org.atgrp.internal.listMembers", %{
                  "group" => did,
                  "q" => reader,
                  "limit" => 1
                }) do
             {:ok, %{"members" => found}} when is_list(found) ->
               Enum.any?(found, &(get_in(&1, ["actor", "did"]) == reader))

             # Can't tell: tokens, so nothing is missed.
             _ ->
               false
           end

         %{group: did, member?: member?, spaces: [members | g.feeds]}
       end}
    end
  end

  @doc """
  Hands the town AppView a fresh delegation token for `space` (a group's
  members space or feed this account reads), as `vouch_inbox/1` does for
  the inbox: for a group the AppView isn't a member of. A session from
  before the members-space scope was asked for logs in again once.
  """
  def vouch_space(session, space) when is_binary(space) do
    with {:ok, %{"token" => token}} <- space_token(session, space) do
      case register_space(session, %{space: space, delegationToken: token}) do
        {:ok, %{status: status}} -> {:ok, %{space: space, status: status}}
        {:ok, %{"status" => status}} -> {:ok, %{space: space, status: status}}
        {:ok, _} -> {:ok, %{space: space, status: "registered"}}
        {:error, reason} -> {:error, to_failure(reason)}
      end
    end
  end

  defp space_token(session, space) do
    case helper(session, "space.delegationToken", %{space: space}) do
      {:error, %Failure{detail: detail} = failure}
      when detail in @scope_refusals ->
        did = Session.did(session)

        # Signing in anew helps only where it would ask for the space's
        # type. An account the town PDS doesn't host never asks for the
        # town's (`scope_for/2`), so for a group feed it would sign in again
        # on every pass and spend the process's sign-in budget; its refusal
        # stands.
        if asks_for_space?(did, space),
          do:
            with(
              {:ok, _creds} <- AtMcp.Spaces.Login.fresh(did),
              do: helper(session, "space.delegationToken", %{space: space})
            ),
          else: {:error, failure}

      other ->
        other
    end
  end

  @doc """
  Asks the town AppView to read this account's inbox as the listed reader
  it is (`registerSpace` without a token): `{:ok, "registered"}`, or the
  AppView's other answer (`disabled`, `unsupported`, `limit`), or an error.
  `AtMcp.Spaces.InboxTokens`' keep-alive where the inbox lists the AppView.
  """
  def register_inbox_now(session) do
    space = "at:space/#{Session.did(session)}/org.atgrp.inbox/self"

    case register_space(session, %{space: space}) do
      {:ok, %{status: status}} -> {:ok, status}
      {:ok, %{"status" => status}} -> {:ok, status}
      {:ok, _} -> {:ok, "registered"}
      {:error, reason} -> {:error, to_failure(reason)}
    end
  end

  defp register_inbox(session, space) do
    case register_space(session, %{space: space}) do
      {:ok, %{status: status}} -> status
      {:ok, %{"status" => status}} -> status
      {:ok, _} -> "registered"
      {:error, reason} -> "not registered: " <> (to_failure(reason).message || "refused")
    end
  end

  @doc """
  `accept_group_invite`: joins a group whose invite to this account is
  waiting. Without one, nothing is asked of the group: asking to join is
  `join_group`'s, and an accept would file a request the account never made.
  """
  def accept_group_invite(session, group) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, invite} <- invite_from(session, group) do
      if invite,
        do: join_group(session, group, invite.uri),
        else:
          {:error,
           Failure.new(:refused,
             detail: :no_invite,
             message:
               "No invite from #{group_name(session, group)} is waiting for this account, so nothing was sent. join_group asks to join."
           )}
    end
  end

  @doc """
  Joins a group, by its invite or by asking. Once admitted, answers the group
  as `get_my_groups` does: its spaces, and its feeds to post in.
  """
  def join_group(session, group, invite \\ nil, message \\ nil) do
    with {:ok, checked} <- join_check(session, group, invite, message),
         do: write_join(session, checked)
  end

  @doc """
  What `join_group/4` checks before it sends anything: the group, that the
  account can confirm a membership, and whether it is a member already. A
  check that can't be read sends nothing, and says trying again is safe.
  """
  def join_check(session, group, invite \\ nil, message \\ nil) do
    with {:ok, group} <- group_arg(session, group),
         :ok <- can_confirm(session) do
      case already_member(session, group) do
        :not_member -> {:ok, %{group: group, invite: invite, message: message}}
        {:member, group} -> {:ok, %{already: group}}
        other -> other
      end
    end
  end

  @doc "The join `join_group/4` sends, once checked."
  def write_join(session, %{already: group}),
    do: {:ok, %{"status" => "already_member", "group" => group_view(session, group)}}

  def write_join(session, %{group: group, invite: invite, message: message}) do
    begin_join(session, group, invite, message)
  end

  defp begin_join(session, group, invite, message) do
    body =
      %{"group" => group} |> put_present("invite", invite) |> put_present("message", message)

    with {:ok, joined} <- group_host_post(session, group, "org.atgrp.requestJoin", body) do
      case joined["status"] do
        "admitted" ->
          # Confirmed first, so the group as answered counts it. If it
          # can't be written now, this account's asking is kept, so it is
          # confirmed later.
          result = confirm_membership(session, group)
          if match?({:error, _}, result), do: remember_asked(session, group)
          confirmation = confirmed(result)

          {:ok, joined |> Map.put("group", group_view(session, group)) |> Map.merge(confirmation)}

        _ ->
          # Asked, and waiting: confirmed when the group lets it in. The
          # answer names the group, as an admitted join's does.
          remember_asked(session, group)
          {:ok, Map.put_new(joined, "group", group_name_view(session, group))}
      end
    end
  end

  # A member already, as the group host lists the account's groups: nothing
  # to join, and not said as joining again. A host that can't be read now
  # isn't taken for a yes.
  # Unknown isn't taken for "not a member": the join waits, nothing sent.
  defp already_member(session, group) do
    case member_groups_for(session, group) do
      {:ok, groups} ->
        if Enum.any?(groups, &(&1["did"] == group)),
          do: {:member, group},
          else: :not_member

      {:error, %Failure{detail: detail}} = error
      when detail in [:no_group_host, :group_host_unreachable, :host_refused, :group_unresolvable] ->
        error

      _ ->
        {:error,
         Failure.new(:indeterminate,
           detail: :membership_unknown,
           message:
             "Whether this account is already in #{group} couldn't be read from the group host now, so nothing was sent. Trying again is safe."
         )}
    end
  end

  @doc """
  The groups this account is in on the group host, each with its DID,
  handle, name, description, its spaces and the feeds among them.
  """
  def get_my_groups(session, check_appview \\ false, page \\ nil) do
    with {:ok, all} <- my_group_rows(session),
         {:ok, shown, next} <- groups_page(all, page) do
      body = %{"groups" => shown}

      # The app's own count of unopened group posts, where the AppView has
      # it, so every count agrees with the app; else at_mcp's own.
      unread = group_unread(session)
      levels = group_level_map(session)

      groups =
        for g <- body["groups"] || [] do
          view = group_view(session, g["did"], g)

          view
          |> Map.merge(
            if(unread, do: app_unread(unread, view.did), else: new_posts(session, view.feeds))
          )
          # What this account hears from it; not available is said as that,
          # never as the default.
          |> Map.put(:notifications, level_of(session, levels, view.did))
          # Asked only for the tool's reading: it registers each group again.
          |> Map.merge(
            cond do
              AtMcp.Spaces.TownChoice.declined?(view.did) -> %{town_declined: true}
              check_appview -> appview_hearing(session, view)
              true -> %{}
            end
          )
        end

      if page,
        do:
          {:ok,
           %{groups: groups, cursor: next, total: length(all)}
           |> put_present(
             :sign_in,
             AtMcp.Spaces.SignIns.missing(Session.did(session), Session.handle(session))
           )},
        else: {:ok, %{groups: groups}}
    end
  end

  # The tool's page of the account's groups: the whole list is read, for it
  # to be whole, but each group's own reads (its spaces, counts and level)
  # are made only for the page shown. Ordered by DID; the cursor is the last
  # DID shown, so a group joined or left meanwhile moves nothing else.
  @groups_page_max AtMcp.Effects.page_limits().max

  defp groups_page(all, nil), do: {:ok, all, nil}

  defp groups_page(all, page) do
    limit = page[:limit] || AtMcp.Effects.page_limits().default
    cursor = page[:cursor]

    cond do
      not is_integer(limit) or limit < 1 or limit > @groups_page_max ->
        invalid("limit", "must be an integer between 1 and #{@groups_page_max}")

      not is_nil(cursor) and not AtMcp.WebLink.did?(cursor) ->
        invalid("cursor", "must be the cursor the previous page returned")

      true ->
        rest =
          all
          |> Enum.sort_by(& &1["did"])
          |> Enum.drop_while(&(is_binary(cursor) and &1["did"] <= cursor))

        {shown, more} = Enum.split(rest, limit)
        {:ok, shown, if(more != [] and shown != [], do: List.last(shown)["did"])}
    end
  end

  # --- what to hear from each group (L40) ---

  # The AppView lists at most this many choices in one answer; a group not
  # in a full list is asked for by itself.
  @levels_page 200

  defp level_of(_session, :unavailable, _group), do: "unavailable"

  defp level_of(session, {:ok, map}, group) do
    case Map.fetch(map, group) do
      {:ok, level} ->
        level

      :error when map_size(map) >= @levels_page ->
        # Never the default as if set: the group's own answer, or unavailable.
        case AtMcp.ATProto.get_group_notification_prefs(session, %{group: group}) do
          {:ok, %{} = body} ->
            case level_settings(Map.get(body, "settings", Map.get(body, :settings))) do
              {:ok, %{^group => level}} -> level
              {:ok, _} -> "unavailable"
              :unavailable -> "unavailable"
            end

          _ ->
            "unavailable"
        end

      :error ->
        @default_group_level
    end
  rescue
    _ -> "unavailable"
  end

  @doc false
  # Whether the AppView lacks the levels' methods (not served): only then
  # does at_mcp leave a busy group's posts out itself.
  # Whether the AppView that answers this account's levels serves them:
  # learned from a levels read only, per the service that answered, kept for
  # an hour. On the notifications path it is read once per service (its
  # first page with a group post) and then only remembered.
  @levels_cache_ms 3_600_000
  # A levels read that failed some other way (refused, timed out) teaches
  # nothing: nothing is left out, and the service isn't asked again for
  # five minutes, so a failing read costs one request per service a window.
  @levels_unknown_ms 300_000

  def levels_not_served?(session), do: levels_state(session) == :not_served

  @doc """
  Whether the AppView that answers this account's levels serves them:
  `:served`, `:not_served` (it answered 501), or `:unknown` (its read failed
  some other way, or couldn't be made). Unknown leaves nothing out of a
  page, and wakes no one for a group post, as not served doesn't.
  """
  def levels_state(session) do
    key = levels_route(session)

    case :persistent_term.get({__MODULE__, :levels, key}, nil) do
      {served?, at} when is_boolean(served?) ->
        if System.monotonic_time(:millisecond) - at < @levels_cache_ms,
          do: if(served?, do: :served, else: :not_served),
          else: probe_levels(session, key)

      {:unknown, at} ->
        if System.monotonic_time(:millisecond) - at < @levels_unknown_ms,
          do: :unknown,
          else: probe_levels(session, key)

      _ ->
        probe_levels(session, key)
    end
  rescue
    _ -> :unknown
  end

  defp probe_levels(session, key) do
    case AtMcp.ATProto.get_group_notification_prefs(session) do
      {:ok, %{}} ->
        remember_levels(key, true)
        :served

      {:error, reason} ->
        if levels_missing?(to_failure(reason)) do
          remember_levels(key, false)
          :not_served
        else
          # Neither: nothing learned, and nothing left out.
          remember_levels(key, :unknown)
          :unknown
        end

      _ ->
        remember_levels(key, :unknown)
        :unknown
    end
  end

  defp remember_levels(key, served?),
    do:
      :persistent_term.put(
        {__MODULE__, :levels, key},
        {served?, System.monotonic_time(:millisecond)}
      )

  # The service a levels read goes to: the AppView itself on direct reads,
  # else the account's own PDS, which forwards it.
  defp levels_route(session) do
    method = AtMcp.Network.nsid("notification.getGroupNotificationPrefs")

    if AtMcp.Network.direct_read?(method, session),
      do: :appview,
      else: Session.service_url(session) || :default
  end

  defp learn_levels(session, {:error, reason}) do
    if levels_missing?(to_failure(reason)), do: remember_levels(levels_route(session), false)
  end

  defp learn_levels(session, {:ok, %{}}), do: remember_levels(levels_route(session), true)
  defp learn_levels(_session, _answer), do: :ok

  @doc "The levels a group can be set to, and the one a group without a choice has."
  def group_levels, do: {@group_levels, @default_group_level}

  @doc """
  Sets what this account hears from `group` (by DID or handle), as the
  web's bell does: `all` (every post), `mentionsAndReplies` (the default:
  invites, mentions and replies) or `none` (only an invite). Where the
  AppView doesn't serve the levels yet, nothing is changed, and it says so.
  """
  def set_group_notifications(session, given, level) do
    with {:ok, checked} <- group_level_check(session, given, level),
         do: write_group_level(session, checked)
  end

  @doc """
  What `set_group_notifications/3` checks before it writes anything: the
  group, the level, and that this account is in the group. A check that
  can't be read here sends nothing, and says trying again is safe.
  """
  def group_level_check(session, given, level) do
    with {:ok, group} <- group_arg(session, given),
         :ok <-
           if(level in @group_levels,
             do: :ok,
             else: invalid("level", "must be one of #{Enum.join(@group_levels, ", ")}")
           ),
         {:ok, row} <- in_group(session, group, given) do
      # Named by its handle beside its DID: as it was given, else as the
      # group host lists it.
      handle =
        if is_binary(given) and not String.starts_with?(given, "did:"),
          do: String.trim_leading(given, "@"),
          else: if(is_binary(row["handle"]) and row["handle"] != "", do: row["handle"])

      {:ok, %{group: group, handle: handle, level: level}}
    end
  end

  @doc "The write `set_group_notifications/3` makes, once checked."
  def write_group_level(session, %{group: group, handle: handle, level: level}) do
    case AtMcp.ATProto.put_group_notification_pref(session, %{group: group, level: level}) do
      {:ok, _} ->
        {:ok,
         %{
           group: Map.reject(%{did: group, handle: handle}, fn {_, v} -> is_nil(v) end),
           level: level
         }}

      {:error, reason} ->
        failure = to_failure(reason)

        if levels_missing?(failure),
          do: {:error, levels_unavailable()},
          else: {:error, failure}
    end
  end

  # Only a group this account is in has a level to set; a host that can't
  # be read isn't taken for a no.
  defp in_group(session, group, given) do
    case member_groups_for(session, group) do
      {:ok, groups} ->
        case Enum.find(groups, &(&1["did"] == group)) do
          %{} = row ->
            {:ok, row}

          nil ->
            {:error,
             Failure.new(:refused,
               detail: :not_a_member,
               message: "This account isn't in #{given}; nothing was changed."
             )}
        end

      {:error, %Failure{detail: detail}} = error
      when detail in [:group_host_unreachable, :host_refused, :group_unresolvable] ->
        error

      _ ->
        {:error,
         Failure.new(:indeterminate,
           detail: :membership_unknown,
           message:
             "Couldn't check whether this account is in #{given}; nothing was changed. Trying again is safe."
         )}
    end
  end

  # Every group the account is in, page by page to the end. An answer
  # without its groups, a cursor that isn't one or comes again, or more
  # pages than at_mcp reads, is "couldn't tell", never fewer groups.
  @member_group_pages 50

  defp my_group_rows(session) do
    case member_groups(session, Session.did(session)) do
      {:ok, groups} ->
        {:ok, groups}

      {:error, _} = error ->
        error

      :unknown ->
        {:error,
         Failure.new(:indeterminate,
           detail: :groups_unknown,
           message:
             "The group host's list of this account's groups couldn't be read whole; nothing was changed. Trying again is safe."
         )}
    end
  end

  # Every group the account is in, on any host: the groups its own PDS
  # lists it as holding a repo in (`listed_groups/1`), each on another
  # host kept while its membership holds, and our own host's list of its
  # groups there. Either list that can't be read whole is "couldn't tell",
  # except a listSpaces that says this account has no Spaces here, which
  # leaves our own host's list.
  defp member_groups(session, me) do
    ours =
      case GroupHosts.founding_url() do
        nil -> {:ok, []}
        _ -> our_member_groups(session, me)
      end

    listed = listed_groups(session)

    case {ours, listed} do
      {{:ok, rows}, {:ok, dids}} ->
        known = MapSet.new(rows, & &1["did"])
        {:ok, rows ++ foreign_rows(session, Enum.reject(dids, &MapSet.member?(known, &1)))}

      {{:ok, rows}, {:error, %Failure{} = f}} ->
        if no_spaces_here?(f), do: {:ok, rows}, else: :unknown

      {{:ok, _rows}, :unknown} ->
        :unknown

      {other, _} ->
        other
    end
  end

  # The account's groups as far as `group` is concerned: on our own host,
  # our host's list; on another host, the group's own membership record,
  # with listSpaces saying whether the account ever wrote in its members
  # space (a non-member can't read that space at all). So a question about
  # one group isn't refused because the other source is down.
  defp member_groups_for(session, group, retried \\ false) do
    me = Session.did(session)

    case our_group?(group) do
      true ->
        # Our host's list without the group may only mean the group moved
        # away (§11): our host no longer has it. Its host is looked up
        # again before that is taken for "not a member".
        case our_member_groups(session, me) do
          {:ok, rows} = ours ->
            if retried or Enum.any?(rows, &(&1["did"] == group)) or
                 not moved_away?(group, confirmed_here?(session, group)),
               do: ours,
               else: member_groups_for(session, group, true)

          other ->
            other
        end

      false ->
        case group_detail(session, group) do
          {:ok, %{"group" => %{"viewer" => %{"member" => m}} = g}} ->
            foreign_membership(
              session,
              group,
              {m, %{"did" => group, "handle" => g["handle"], "displayName" => g["displayName"]}}
            )

          # The group's host couldn't be reached (or its answer read): that
          # says nothing about membership, and is said as what it is.
          {:error, %Failure{} = f} ->
            {:error, unreachable_host(group, f)}

          _ ->
            foreign_membership(session, group, {nil, %{"did" => group}})
        end

      :unknown ->
        case GroupHosts.of(group) do
          {:error, %Failure{} = f} -> {:error, unreachable_host(group, f)}
          _ -> member_groups(session, me)
        end
    end
  end

  defp foreign_membership(session, group, member) do
    listed =
      case listed_groups(session) do
        {:ok, dids} -> group in dids
        _ -> :unknown
      end

    case {member, listed} do
      {{true, row}, _} -> {:ok, [row]}
      {{false, _}, _} -> {:ok, []}
      {{nil, _}, false} -> {:ok, []}
      {{nil, row}, true} -> {:ok, [row]}
      _ -> :unknown
    end
  end

  # A group whose host couldn't be found or reached, said as that, never as
  # "not a member". A failure of this account's own sign-in stays its own.
  @own_failures [:sign_in_needed, :sign_in_ended, :no_spaces_host, "no_session"]

  defp unreachable_host(_group, %Failure{detail: detail} = f) when detail in @own_failures, do: f
  defp unreachable_host(_group, %Failure{kind: :auth_refused} = f), do: f
  # No host to reach: the group's DID has no document, or names none.
  defp unreachable_host(_group, %Failure{detail: :group_unresolvable} = f), do: f

  defp unreachable_host(group, %Failure{} = f) do
    where =
      case GroupHosts.cached(group) do
        url when is_binary(url) -> " (#{url})"
        _ -> ""
      end

    # A refusal (an address the guard won't fetch, a name DNS doesn't have)
    # stays one: trying again won't change it. The guard's refusal keeps its
    # own code, `host_refused`, whichever guard made it (#473).
    Failure.new(if(f.kind == :refused, do: :refused, else: :indeterminate),
      detail: if(f.detail == :host_refused, do: :host_refused, else: :group_host_unreachable),
      message:
        "at_mcp couldn't reach the group host of #{group}#{where}: #{String.trim_trailing(f.message || "it didn't answer", ".")}. Nothing was sent, and this says nothing about whether this account is a member." <>
          if(f.kind == :refused, do: "", else: " Trying again is safe."),
      service: :group_host
    )
  end

  defp our_member_groups(session, me, cursor \\ nil, acc \\ [], seen \\ MapSet.new(), page \\ 0)

  defp our_member_groups(_session, _me, _cursor, _acc, _seen, @member_group_pages), do: :unknown

  defp our_member_groups(session, me, cursor, acc, seen, page) do
    params = %{"actor" => me, "limit" => 100}
    params = if cursor, do: Map.put(params, "cursor", cursor), else: params

    case founding_get(session, "org.atgrp.internal.getActorGroups", params) do
      {:ok, %{"groups" => groups} = body} when is_list(groups) ->
        rows_ok? =
          Enum.all?(
            groups,
            &(is_map(&1) and AtMcp.WebLink.did?(&1["did"]))
          )

        case Map.get(body, "cursor") do
          _ when not rows_ok? ->
            :unknown

          nil ->
            {:ok, acc ++ groups}

          next when is_binary(next) and next != "" ->
            if MapSet.member?(seen, next) or groups == [],
              do: :unknown,
              else:
                our_member_groups(
                  session,
                  me,
                  next,
                  acc ++ groups,
                  MapSet.put(seen, next),
                  page + 1
                )

          _ ->
            :unknown
        end

      {:error, _} = error ->
        error

      _ ->
        :unknown
    end
  end

  @doc """
  The account's level for each group it chose one for, as
  `{:ok, %{group => level}}` (a group not in it has the default), or
  `:unavailable` where the AppView doesn't serve the levels or couldn't be
  read now.
  """
  def group_level_map(session) do
    answer = AtMcp.ATProto.get_group_notification_prefs(session)
    learn_levels(session, answer)

    case answer do
      {:ok, %{} = body} ->
        level_settings(Map.get(body, "settings", Map.get(body, :settings)))

      {:error, _reason} ->
        :unavailable

      _ ->
        :unavailable
    end
  rescue
    _ -> :unavailable
  end

  # The AppView's answer, as its lexicon gives it: a list of settings, each
  # a group DID and a level. Anything else isn't read as the default; it is
  # unavailable.
  defp level_settings(settings) when is_list(settings) do
    Enum.reduce_while(settings, {:ok, %{}}, fn
      %{} = s, {:ok, acc} ->
        group = s["group"] || s[:group]
        level = s["level"] || s[:level]

        if AtMcp.WebLink.did?(group) and level in @group_levels,
          do: {:cont, {:ok, Map.put(acc, group, level)}},
          else: {:halt, :unavailable}

      _, _ ->
        {:halt, :unavailable}
    end)
  end

  defp level_settings(_settings), do: :unavailable

  # Not served means the service answered HTTP 501: the AppView doesn't have
  # the methods yet. Any other status, whatever its error name, is something
  # else, and nothing is left out for it.
  defp levels_missing?(%Failure{status: 501}), do: true
  defp levels_missing?(_failure), do: false

  defp levels_unavailable,
    do:
      Failure.new(:refused,
        detail: :group_levels_unavailable,
        message:
          "Delvetown's notification service doesn't offer a level per group here yet, so nothing was changed. Every group is at the default, mentions and replies."
      )

  # The AppView's unopened group posts by group (`listGroupUnread`), or nil
  # where it doesn't serve them.
  defp group_unread(session) do
    case AtMcp.ATProto.list_group_unread(session) do
      {:ok, %{} = body} ->
        groups = body["groups"] || body[:groups]

        if is_list(groups),
          do: Map.new(groups, &{&1["group"] || &1[:group], &1["count"] || &1[:count] || 0})

      _ ->
        nil
    end
  end

  defp app_unread(unread, did) do
    n = Map.get(unread, did, 0)
    %{new_posts: n, new_posts_at_least: n >= 100, new_posts_since: "unopened, as the app counts"}
  end

  # Whether the town AppView still reads the group, as its registerSpace
  # answers for the members space: `grantNeeded` means its session there is
  # gone (the approving member left, or the approval lapsed), so members
  # hear nothing until a member approves it again. Said only when it is so.
  # Whether the town AppView reads a group, as the last registration of its
  # members space found it: the background sync's (`group_spaces/2` with
  # `register`), which approves a grant the AppView asks for. A read never
  # registers or approves anything itself; a group the sync hasn't reached
  # says nothing either way.
  defp appview_hearing(session, %{did: did}) do
    # Only what was found and when: never the AppView's request then, which
    # may be stale by now.
    case AtMcp.Spaces.Hearing.get(Session.did(session), did) do
      %{lost: true, at: at} ->
        %{appview_lost: true, appview_checked_at: at, appview_check_stale: stale_check?(at)}

      _ ->
        %{}
    end
  end

  defp now_iso, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  # What a registration of a group's members space found: the AppView holds
  # its grant (or needs none), or it still asks for one. An answer that
  # failed keeps what was known.
  defp hearing(session, group, result) do
    found =
      case result do
        {:ok, %{grant: %{approved: false}}} ->
          %{lost: true, at: now_iso()}

        {:ok, %{} = answer} ->
          if grant_needed(answer),
            do: %{lost: true, at: now_iso()},
            else: %{lost: false, at: now_iso()}

        _ ->
          nil
      end

    if found, do: AtMcp.Spaces.Hearing.put(Session.did(session), group, found)
    result
  end

  # A check older than this is said as that: not checked since then.
  @hearing_stale_s 3600

  defp stale_check?(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> DateTime.diff(DateTime.utc_now(), t) > @hearing_stale_s
      _ -> true
    end
  end

  @doc """
  Registers `group`'s members space with the town AppView again, approving
  a grant it asks for, as the sync's keepalive does a few groups a pass;
  what it finds is recorded for `get_my_groups`.
  """
  def recheck_appview(session, group, members) when is_binary(group) and is_binary(members) do
    case hearing(session, group, register_space(session, %{space: members})) do
      {:ok, _} -> {:ok, AtMcp.Spaces.Hearing.get(Session.did(session), group)}
      {:error, reason} -> {:error, to_failure(reason)}
    end
  end

  # A request approved here, kept for as long as a preview is, so a group
  # whose AppView hasn't picked it up yet isn't offered it again.
  defp used_request(session, uri), do: {:group_app_used, Session.did(session), uri}

  # getAuthorization for an app's request. group-host (0.6.1) answers 400
  # `ExpiredRequest` for a request that expired or was used: that error
  # alone is said as expired. Any other refusal is said as a request the
  # host doesn't offer, and a rate limit as a rate limit. All in at_mcp's
  # own words, never the host's: its words for these tell a person to go
  # back to an app, which an agent can't do.
  defp authorization(session, uri) do
    case founding_get(session, "org.atgrp.internal.getAuthorization", %{"requestUri" => uri}) do
      {:error, %Failure{kind: :refused, status: 400, detail: "ExpiredRequest"} = f} ->
        {:error,
         %{
           f
           | detail: :request_expired,
             service: nil,
             message:
               "The group host no longer has that request (it expired, or was used), so there is nothing to preview or approve. Nothing was approved."
         }}

      {:error, %Failure{kind: :refused, status: 429} = f} ->
        {:error, %{f | message: nil}}

      # A 5xx, 501 (not implemented) included, or a name that doesn't
      # resolve: the host couldn't check it, not a request it doesn't offer.
      {:error, %Failure{service: :group_host, status: status} = f}
      when is_integer(status) and status >= 500 ->
        {:error, unavailable(f)}

      {:error, %Failure{service: :group_host, detail: detail} = f}
      when detail in [:no_such_host, :dns_unavailable] ->
        {:error, unavailable(f)}

      {:error, %Failure{kind: :refused, service: :group_host} = f} ->
        {:error,
         %{
           f
           | detail: :request_not_offered,
             service: nil,
             message:
               "The group host doesn't offer that request to this account, so there is nothing to preview or approve. Nothing was approved."
         }}

      # The group host refusing this account's credentials (401): kept an
      # auth refusal, so the session is recovered as for any other, and said
      # in at_mcp's words with the sign-in guidance.
      {:error, %Failure{kind: :auth_refused, service: :group_host} = f} ->
        {:error,
         %{
           f
           | detail: :group_host_auth_refused,
             service: nil,
             message:
               "The group host refused this account's credentials, so the request couldn't be checked. Nothing was approved."
         }}

      # No answer, or a failure of its own (5xx, a timeout): a read, made
      # before anything is approved, so a refusal to try again later, never
      # an unknown outcome.
      {:error, %Failure{service: :group_host} = f} ->
        {:error, unavailable(f)}

      other ->
        other
    end
  end

  defp unavailable(%Failure{} = f) do
    why =
      cond do
        is_integer(f.status) -> "it answered #{f.status}"
        f.detail == :no_such_host -> "its address doesn't resolve"
        f.detail == :dns_unavailable -> "its address couldn't be looked up just now"
        true -> "it didn't answer"
      end

    %{
      f
      | kind: :refused,
        detail: :group_host_unavailable,
        service: nil,
        message: "The group host couldn't check that request now (#{why}). Nothing was approved."
    }
  end

  # A group as its host shows it to this account (`group_detail/2`): who it
  # is, and, once this account is a member, its spaces.
  defp group_view(session, did, basic \\ %{}) do
    detail =
      case group_detail(session, did) do
        {:ok, body} -> body
        _ -> %{}
      end

    group = Map.merge(basic, detail["group"] || %{})
    spaces = for sp <- detail["spaces"] || [], do: %{uri: sp["uri"], type: sp["spaceType"]}
    feed_type = names_feed()

    %{
      did: did,
      handle: group["handle"],
      display_name: group["displayName"],
      description: group["description"],
      # Where the group lives (its DID document's host), and whether that
      # is this installation's own: elsewhere it is managed at its host.
      host: detail["host"],
      host_is_ours: detail["ours"],
      spaces: spaces,
      feeds: for(%{type: ^feed_type, uri: uri} <- spaces, do: uri),
      # Whether the group host counts this account's own confirmation of its
      # membership (`confirm_membership/2`); nil when it doesn't say.
      confirmed: get_in(detail, ["group", "viewer", "accepted"]),
      # Unconfirmed and never asked for: the group made this account a
      # member. It decides: confirm_group_membership, or leave_group.
      added_by_group:
        get_in(detail, ["group", "viewer", "accepted"]) == false and not asked?(session, did)
    }
  end

  # --- a group as its host shows it ---
  #
  # On this installation's own host, group-host's getGroup, which also says
  # this account's roles and the group's role bindings. On any other host,
  # the same shape read from the group's own records, as the spec gives
  # them to every app (§4, §5, §8): `org.atgrp.about` and `org.atgrp.config`
  # in its meta space, this account's `org.atgrp.membership` (the group's
  # side) and `org.atgrp.confirmation` (its own) in its members space, and
  # the members space's index of the group's spaces (`org.atgrp.space`).
  # Each answer says where the group is (`host`) and whether that host is
  # ours (`ours`).

  @doc false
  def group_detail(session, group, retried \\ false) do
    case GroupHosts.of(group) do
      {:ok, %{ours: true, url: url}} ->
        case internal_get(session, group, "org.atgrp.internal.getGroup", %{"group" => group}) do
          {:ok, body} ->
            {:ok, Map.merge(body, %{"host" => url, "ours" => true})}

          # Our host says the group isn't here (any more): it may have
          # moved, so its host is looked up again before that is taken.
          {:error, %Failure{} = f} = error ->
            if not retried and GroupHosts.moved?(f) and moved_away?(group, true),
              do: group_detail(session, group, true),
              else: error

          error ->
            error
        end

      {:ok, %{url: url} = host} ->
        foreign_detail(session, group, host)
        |> case do
          {:ok, body} -> {:ok, Map.merge(body, %{"host" => url, "ours" => false})}
          error -> error
        end

      error ->
        error
    end
  end

  defp meta_space(group), do: "at:space/#{group}/org.atgrp.meta/self"

  defp foreign_detail(session, group, host) do
    me = Session.did(session)

    about = group_record(session, meta_space(group), group, "org.atgrp.about", "self")

    case about do
      {:error, %Failure{} = f} ->
        {:error, f}

      about ->
        config = group_record(session, meta_space(group), group, "org.atgrp.config", "self")

        membership =
          group_record(session, members_space(group), group, "org.atgrp.membership", me)

        member =
          case membership do
            {:ok, %{} = m} -> %{member: true, roles: List.wrap(m["roles"])}
            :none -> %{member: false}
            # A members space this account can't read now says nothing
            # either way: a session from before its scope, a host that
            # refused for a moment, or one it isn't in.
            _ -> %{member: nil}
          end

        accepted =
          case member.member && membership_confirmed?(session, group) do
            {:ok, confirmed} -> confirmed
            false -> false
            _ -> nil
          end

        about = record_or_empty(about)

        {:ok,
         %{
           "group" =>
             %{
               "did" => group,
               "handle" => group_handle_checked(session, group, host),
               "displayName" => about["displayName"],
               "description" => about["description"],
               "joinPolicy" => record_or_empty(config)["joinPolicy"],
               "viewer" => %{"member" => member.member, "accepted" => accepted}
             }
             |> put_present("roles", member[:roles]),
           "spaces" => if(member.member, do: indexed_spaces(session, group), else: [])
         }}
    end
  end

  defp record_or_empty({:ok, %{} = value}), do: value
  defp record_or_empty(_), do: %{}

  # A record of the group's in one of its spaces: `{:ok, value}`, `:none`
  # (not there), `:denied` (a space this account can't read), or the
  # failure. A meta space that isn't public is read with this account's
  # space credentials, which the helper gets from the group's host.
  defp group_record(session, space, repo, collection, rkey) do
    case helper(session, "space.records.get", %{
           space: space,
           collection: collection,
           rkey: rkey,
           repo: repo
         }) do
      {:ok, %{"value" => %{} = value}} ->
        {:ok, value}

      {:ok, _} ->
        :none

      {:error, %Failure{detail: detail}} when detail in ["RecordNotFound", "NotFound"] ->
        :none

      {:error, %Failure{detail: detail, status: status}}
      when detail in ["ScopeMissingError", "ScopeMissing", "SpaceNotFound", "Forbidden"] or
             status == 403 ->
        :denied

      {:error, %Failure{}} = error ->
        error

      {:error, other} ->
        {:error, to_failure(other)}
    end
  end

  # The group's own index of its spaces, in its members space: each
  # `org.atgrp.space` record's space, with the members space itself.
  defp indexed_spaces(session, group) do
    members = %{"uri" => members_space(group), "spaceType" => "org.atgrp.members"}

    listed =
      case helper(session, "space.records.list", %{
             space: members_space(group),
             repo: group,
             collection: "org.atgrp.space",
             limit: 100
           }) do
        {:ok, %{"records" => records}} when is_list(records) ->
          for %{"value" => %{"space" => "at:space/" <> rest = uri}} <- records,
              [^group, type, _key] <- [String.split(rest, "/")],
              do: %{"uri" => uri, "spaceType" => type}

        _ ->
          []
      end

    [members | Enum.reject(listed, &(&1["uri"] == members["uri"]))]
  end

  # The handle the group's DID document claims, where it resolves back to
  # the group (as a handle must, both ways), else none.
  defp group_handle_checked(session, group, %{handle: handle}) when is_binary(handle) do
    case AtMcp.ATProto.pds_get(session, "com.atproto.identity.resolveHandle", %{handle: handle}) do
      {:ok, %{did: ^group}} -> handle
      {:ok, %{"did" => ^group}} -> handle
      _ -> nil
    end
  end

  defp group_handle_checked(_session, _group, _host), do: nil

  # --- this account's groups ---
  #
  # The groups where it holds a repo: its own PDS's listSpaces of
  # `org.atgrp.members` spaces (each one it wrote its confirmation in), on
  # any host. A group there whose membership is gone (the group's side,
  # §5) isn't listed. On this installation's own host, also group-host's
  # own list of the account's groups, which knows a membership the account
  # hasn't confirmed yet (a group that added it) and serves an account with
  # no Spaces session.

  @listed_pages 50

  defp listed_groups(session, cursor \\ nil, acc \\ [], page \\ 0)

  defp listed_groups(_session, _cursor, _acc, @listed_pages), do: :unknown

  defp listed_groups(session, cursor, acc, page) do
    params = put_present(%{type: "org.atgrp.members", limit: 100}, :cursor, cursor)

    case helper(session, "space.list", params) do
      {:ok, %{"spaces" => spaces} = body} when is_list(spaces) ->
        dids =
          for %{"space" => "at:space/" <> rest} <- spaces,
              [did, "org.atgrp.members", "self"] <- [String.split(rest, "/")],
              AtMcp.WebLink.did?(did),
              do: did

        case body["cursor"] do
          next when is_binary(next) and next != "" and next != cursor and spaces != [] ->
            listed_groups(session, next, acc ++ dids, page + 1)

          _ ->
            {:ok, Enum.uniq(acc ++ dids)}
        end

      {:ok, _} ->
        :unknown

      {:error, %Failure{} = f} ->
        {:error, f}

      _ ->
        :unknown
    end
  end

  # Whether a failure of listSpaces says this account has no Spaces here
  # (no session, no Spaces host): then only our own host's list answers.
  defp no_spaces_here?(%Failure{detail: detail})
       when detail in [:no_spaces_host, :sign_in_needed, :sign_in_ended, "no_session"],
       do: true

  defp no_spaces_here?(%Failure{kind: :auth_refused}), do: true
  defp no_spaces_here?(_failure), do: false

  # The groups listSpaces names that are on another host, each kept while
  # its membership holds (or can't be read now).
  # A listed group still cached as ours, but missing from our host's list,
  # is looked up again: it may have moved (§11).
  # Whether the account's own PDS lists `group`'s members space: it wrote
  # its confirmation there.
  defp confirmed_here?(session, group) do
    case listed_groups(session) do
      {:ok, dids} -> group in dids
      _ -> false
    end
  end

  defp foreign_rows(session, dids) do
    for did <- dids,
        our_group?(did) != true or moved_away?(did, true),
        row = foreign_row(session, did),
        row != nil,
        do: row
  end

  # Whether `group`'s DID document now names another host than the one
  # cached (`GroupHosts.recheck/1`: at most once a minute per group, and a
  # read that fails keeps the cached host). Membership and everything else
  # stays keyed by the group's DID; only the host is looked up.
  # `force`: the account's own PDS lists the group (it wrote its
  # confirmation there), so the group dropping out of our host's list is
  # evidence it moved, and the once-a-minute limit doesn't apply: a check
  # just before (a join's own) mustn't hide the move from the next call.
  defp moved_away?(group, force) do
    before = GroupHosts.cached(group)

    case GroupHosts.recheck(group, force: force) do
      {:moved, %{url: url}} ->
        Logger.info(["group ", group, " moved from ", to_string(before), " to ", url])
        true

      :same ->
        false
    end
  end

  defp foreign_row(session, did) do
    case group_detail(session, did) do
      {:ok, %{"group" => %{"viewer" => %{"member" => false}}}} ->
        nil

      {:ok, %{"group" => g}} ->
        %{"did" => did, "handle" => g["handle"], "displayName" => g["displayName"]}

      _ ->
        %{"did" => did}
    end
  end

  # The hosts this account is a member on: ours, and each listed group's.
  # An invite from any other host is a request (`list_group_invites/1`).
  defp known_hosts(session) do
    ours = GroupHosts.founding_url()

    listed =
      case listed_groups(session) do
        {:ok, dids} ->
          for did <- dids, {:ok, %{url: url}} <- [GroupHosts.of(did)], do: url

        _ ->
          []
      end

    MapSet.new(Enum.reject([ours | listed], &is_nil/1))
  end

  # How many posts others made in a group's feeds after this account last
  # read each one here (`get_space_feed` with `since: "last_read"`, its read
  # position in `AtMcp.ReadPositions`); a feed never read here counts all
  # it holds. Counted over at most `@new_posts_window` records a feed, so
  # past that it says "at least".
  @new_posts_window 200

  defp new_posts(_session, []), do: %{}

  defp new_posts(session, feeds) do
    did = Session.did(session)
    post = AtMcp.Network.collection(:post)

    counted =
      for feed <- feeds do
        since =
          case AtMcp.ReadPositions.get(did, AtMcp.ReadPositions.key(:space_feed, feed)) do
            {:ok, %{at: at}} -> at
            _ -> nil
          end

        case helper(session, "space.all", %{space: feed, limit: @new_posts_window, members: true}) do
          {:ok, %{"records" => records} = got} ->
            n =
              Enum.count(records, fn r ->
                made = get_in(r, ["record", "createdAt"])

                r["collection"] == post and r["repo"] != did and is_binary(made) and
                  (is_nil(since) or AtMcp.ReadPositions.later?(made, since))
              end)

            {n, got["more"] == true or List.wrap(got["skipped"]) != [], is_nil(since)}

          _ ->
            nil
        end
      end

    case Enum.reject(counted, &is_nil/1) do
      [] ->
        %{}

      known ->
        %{
          new_posts: known |> Enum.map(&elem(&1, 0)) |> Enum.sum(),
          new_posts_at_least: Enum.any?(known, &elem(&1, 1)),
          new_posts_since:
            if(Enum.all?(known, &elem(&1, 2)), do: "never read here", else: "last read here")
        }
    end
  end

  defp names_feed do
    case AtMcp.Network.spaces() do
      %{feed: feed} -> feed
      _ -> nil
    end
  end

  # A group by DID, or by its handle on the group host.
  defp group_arg(_session, "did:" <> _ = did) do
    if AtMcp.WebLink.did?(did),
      do: {:ok, did},
      else: invalid("group", "must be a group's DID or handle; #{did} isn't a DID")
  end

  defp group_arg(session, handle) when is_binary(handle) and handle != "" do
    handle = String.trim_leading(handle, "@")

    case AtMcp.ATProto.pds_get(session, "com.atproto.identity.resolveHandle", %{handle: handle}) do
      {:ok, %{did: did}} ->
        {:ok, did}

      {:ok, %{"did" => did}} ->
        {:ok, did}

      _ ->
        # A group's handle that does not resolve may still be the handle its
        # invite to this account names, as get_group_invites shows it, or
        # one of its groups' as their hosts name them.
        with {:ok, did} <- invited_by_handle(session, String.downcase(handle)) do
          {:ok, did}
        else
          _ ->
            case member_by_handle(session, String.downcase(handle)) do
              {:ok, did} -> {:ok, did}
              _ -> invalid("group", "must be a group's DID or handle; #{handle} does not resolve")
            end
        end
    end
  end

  defp group_arg(_session, _), do: invalid("group", "must be a group's DID or handle")

  defp member_by_handle(session, handle) do
    case member_groups(session, Session.did(session)) do
      {:ok, rows} ->
        Enum.find_value(rows, :error, fn row ->
          if is_binary(row["handle"]) and String.downcase(row["handle"]) == handle,
            do: {:ok, row["did"]}
        end)

      _ ->
        :error
    end
  end

  defp invited_by_handle(session, handle) do
    with {:ok, invites} <- inbox_invites(session) do
      invites
      |> Enum.map(& &1.group)
      |> Enum.uniq()
      |> Enum.take(@invite_groups_read)
      |> Enum.find_value(:error, fn group ->
        # Only a group on this installation's own host, which gives its
        # groups their handles: any group elsewhere can claim any handle in
        # its DID document, and one that resolved would have been found
        # already.
        case GroupHosts.of(group) do
          {:ok, %{handle: ^handle, ours: true}} -> {:ok, group}
          _ -> nil
        end
      end)
    end
  end

  @doc """
  The groups that invited this account, by DID, as each one's host names
  it (`handle`, `display_name`), for the groups among `dids`: what a
  `space-invite` notification shows, where the AppView's view of the
  group's account may have no name. At most ten are looked up.
  """
  def invite_groups(session, dids) when is_list(dids) do
    named =
      for did <- dids |> Enum.uniq() |> Enum.take(10),
          view = group_view(session, did),
          view.handle || view.display_name,
          into: %{},
          do: {did, %{handle: view.handle, display_name: view.display_name}}

    {:ok, named}
  end

  def leave_group(session, group) do
    with {:ok, group} <- group_arg(session, group) do
      # The confirmation goes first, while this account may still write in
      # the members space; it is put back if the group host refuses to let
      # it leave.
      unconfirmed = unconfirm_membership(session, group)

      case group_host_post(session, group, "org.atgrp.leaveGroup", %{"group" => group}) do
        {:ok, _} ->
          forget_asked(session, group)

          {:ok,
           %{
             left: true,
             group: group,
             group_name: group_name(session, group),
             confirmation_removed: unconfirmed == :ok
           }}

        {:error, %Failure{kind: :refused, message: said}} = error when is_binary(said) ->
          # Not a member: there is no membership to confirm again.
          not_member? = said =~ ~r/not a member/i
          if unconfirmed == :ok and not not_member?, do: confirm_membership(session, group)

          if not_member?,
            do:
              {:error,
               Failure.new(:refused,
                 detail: :not_a_member,
                 message:
                   "This account isn't a member of #{group_name(session, group)}, so there is nothing to leave."
               )},
            else: error

        error ->
          if unconfirmed == :ok, do: confirm_membership(session, group)
          error
      end
    end
  end

  # --- reports in a group, and this account's own moderation there ---
  #
  # A group is its own moderation service (group-host's moderation design):
  # a report goes to the group's moderation queue on its group host
  # (`org.atgrp.mod.submitReport`), never to the network's moderation
  # service, which can't read a group's spaces. Like the web app's report
  # dialog, it is a call to the group host with service auth from this
  # account's own PDS; a report needs no role in the group, only that this
  # account can read what it reports. `querySelfHistory` and `submitAppeal`
  # are the reported side: what the group's moderators did to this
  # account and its records, and an appeal of a label or an ejection. The
  # group host keeps every report's reporter to itself, so no method lists
  # the reports this account sent.

  # group-host's reasons (`org.atgrp.mod.defs#reasonType`), by the names the
  # tool takes.
  @group_reasons ~w(spam violation misleading nsfw rude other)

  @doc "The reasons a report in a group takes, as `report_in_group` names them."
  def group_reasons, do: @group_reasons

  # `submitReport.reason` and `submitAppeal.note`: at most 20,000 bytes and
  # 2,000 graphemes.
  defp moderation_text(nil, _field), do: :ok

  defp moderation_text(text, field) when is_binary(text) do
    cond do
      not String.valid?(text) -> invalid(field, "must be valid UTF-8")
      byte_size(text) > 20_000 -> invalid(field, "may be at most 20000 bytes")
      String.length(text) > 2_000 -> invalid(field, "may be at most 2000 characters")
      true -> :ok
    end
  end

  defp moderation_text(_text, field), do: invalid(field, "must be a string")

  defp group_reason(reason) when reason in @group_reasons, do: :ok

  defp group_reason(_reason),
    do: invalid("reason", "must be one of #{Enum.join(@group_reasons, ", ")}")

  @doc """
  Reports `subject` in `group` to the group's moderation queue: a post in
  one of the group's spaces (its `at:space/…` URI, as get_space_feed gives
  it, with the version read in `cid`), or a member (a DID or handle).
  `reason` is one of `group_reasons/0`; `details` what the moderators
  should know. The answer says only that it went to the queue: what the
  moderators do with it is theirs, and the group host tells the reporter
  nothing more.
  """
  def report_in_group(session, group, subject, reason, details \\ nil, cid \\ nil) do
    with :ok <- group_reason(reason),
         :ok <- moderation_text(details, "details"),
         {:ok, group} <- group_arg(session, group),
         :ok <- reporter_member(session, group),
         {:ok, subject, cid} <- report_subject(session, group, subject, cid),
         {:ok, cid} <- reported_exists(session, subject, cid) do
      before = sent_before(session, "report", group, subject)

      body =
        %{
          "group" => group,
          "subject" => subject,
          "reasonType" => "org.atgrp.mod.defs#reason" <> String.capitalize(reason)
        }
        |> put_present("cid", cid)
        |> put_present("reason", details)

      case group_host_post(session, group, "org.atgrp.mod.submitReport", body)
           |> receipt(:report) do
        {:ok, sent} ->
          remember_sent(session, "report", group, subject, sent["createdAt"])

          {:ok,
           %{
             reported: true,
             group: group_named(session, group),
             subject: subject,
             cid: cid,
             reason: reason,
             event_id: sent["eventId"],
             created_at: sent["createdAt"],
             reported_before: before && before.at,
             reported_times_before: before && before.times,
             subject_handle: subject_handle(session, subject)
           }}

        {:error, failure} ->
          {:error, moderation_refusal(failure, :report)}
      end
    end
  end

  # Only a member reports in a group, and a non-member gets one answer,
  # whatever it reports: the group host's own refusals differ by whether
  # the subject is a member, which would tell a non-member who is in a
  # private group. Asked before anything about the subject.
  defp reporter_member(session, group) do
    case member_now(session, group) do
      :ok ->
        :ok

      {:error, %Failure{detail: :not_a_member}} ->
        {:error,
         Failure.new(:refused,
           detail: :not_a_member,
           message:
             "Only members of #{group_name(session, group)} can report there. Nothing was sent."
         )}

      error ->
        error
    end
  end

  # A post in one of `group`'s spaces, or an account. A post in another
  # group's space goes to that group; a public post goes to a moderation
  # service with `report`. This account's own posts and itself aren't
  # reported, as `report` refuses them.
  defp report_subject(session, group, "at:space/" <> _ = uri, cid) do
    me = Session.did(session)

    case space_uri(uri) do
      {:record, "at:space/" <> space, repo, _collection, _rkey} ->
        [authority | _] = String.split(space, "/")

        cond do
          authority != group ->
            invalid(
              "subject",
              "is in a space of #{authority}, not of #{group}: report it in that group"
            )

          repo == me ->
            invalid("subject", "is this account's own post; it can't be reported")

          true ->
            {:ok, uri, cid}
        end

      _ ->
        invalid(
          "subject",
          "must be a post in one of the group's spaces (at:space/<group>/<type>/<key>/<author>/<collection>/<rkey>), or a member's DID or handle"
        )
    end
  end

  defp report_subject(_session, _group, "at://" <> _, _cid),
    do:
      invalid(
        "subject",
        "is a public record, not one in the group's spaces: report it to a moderation service with report"
      )

  defp report_subject(session, _group, who, _cid) do
    with {:ok, did} <- account_arg(session, who, "subject") do
      if did == Session.did(session),
        do: invalid("subject", "is this account; it can't be reported"),
        else: {:ok, did, nil}
    end
  end

  # A post is reported only once this account has read it, as a post, at
  # its current version: the group host takes a report of any URI in its
  # spaces without looking. One that isn't there, isn't a post, or isn't at
  # the version `cid` names, is refused; one that couldn't be read (refused,
  # failed, or answered without its version) isn't sent either, and says so.
  # With no cid, the version read is the one reported.
  defp reported_exists(session, "at:space/" <> _ = uri, cid) do
    {:record, _, _, collection, _} = space_uri(uri)

    case {AtMcp.Network.collection?(collection, :post), space_record(session, uri)} do
      {false, _} ->
        invalid("subject", "is a #{collection} record, not a post")

      {_, {:ok, %{"cid" => now, "value" => %{}}}}
      when is_binary(now) and is_binary(cid) and now != cid ->
        invalid(
          "cid",
          "isn't this post's version now (#{now}); report without cid to report it as it is"
        )

      {_, {:ok, %{"cid" => now, "value" => %{}}}} when is_binary(now) ->
        {:ok, now}

      # Only the PDS's own RecordNotFound proves it isn't there.
      {_, {:error, %Failure{detail: "RecordNotFound"}}} ->
        {:error,
         Failure.new(:refused,
           detail: :report_unchecked,
           message: "There's no such post in this group's spaces. Nothing was sent."
         )}

      {_, other} ->
        message =
          case other do
            # Refused: absent only where the space isn't one of the group's;
            # in one of its spaces, it can't be told apart from a post this
            # account may not read.
            {:error, %Failure{kind: :refused}} ->
              case group_space(session, uri) do
                :outside -> "There's no such post in this group's spaces. Nothing was sent."
                _ -> "This account couldn't verify that post, so nothing was sent."
              end

            {:error, f} ->
              "The post couldn't be read just now to check it before reporting (#{to_failure(f).message}), so nothing was sent."

            _ ->
              "The post's version didn't come back to check it before reporting, so nothing was sent."
          end

        {:error, Failure.new(:refused, detail: :report_unchecked, message: message)}
    end
  end

  defp reported_exists(_session, _subject, cid), do: {:ok, cid}

  # Whether the space a record's URI names is one of its group's, as the
  # group host lists them: :inside, :outside, or :unknown when the list
  # couldn't be read or any entry in it isn't a well-formed space of the
  # group. Only :outside is taken as the post not being there.
  defp group_space(session, uri) do
    {:record, space, _, _, _} = space_uri(uri)
    group = group_of(space)

    with {:ok, %{"spaces" => [_ | _] = spaces} = detail} <- group_detail(session, group),
         listed when is_list(listed) <- listed_spaces(spaces, group) do
      cond do
        space in listed -> :inside
        # Another host's list is the group's space index, which leaves out
        # the spaces a group keeps unlisted (§4): not evidence of absence.
        detail["ours"] != true -> :unknown
        true -> :outside
      end
    else
      _ -> :unknown
    end
  end

  # Each entry must be a space of this group, written as atproto writes one:
  # at:space/<the group's DID>/<an NSID>/<a record key>. Any other entry
  # makes the list no evidence at all.
  defp listed_spaces(spaces, group) do
    Enum.reduce_while(spaces, [], fn
      %{"uri" => "at:space/" <> rest = s}, acc ->
        case String.split(rest, "/") do
          [^group, type, key] ->
            if nsid?(type) and record_key?(key), do: {:cont, [s | acc]}, else: {:halt, :invalid}

          _ ->
            {:halt, :invalid}
        end

      _, _ ->
        {:halt, :invalid}
    end)
  end

  # A member reported by DID, named as the town names them, for the answer.
  defp subject_handle(session, "did:" <> _ = did) do
    case AtMcp.ATProto.get_profiles(session, [did]) do
      {:ok, %{profiles: [%{} = p | _]}} -> p[:handle] || p["handle"]
      {:ok, %{"profiles" => [%{} = p | _]}} -> p["handle"]
      _ -> nil
    end
  end

  defp subject_handle(_session, _subject), do: nil

  # The reports and appeals this account sent, by group and subject, kept in
  # its state folder: the group host shows no one the reports they sent, so
  # only this account's own record can say a report is a repeat. At most
  # the newest 500 per account are kept.
  @doc false
  def sent_path, do: Path.join(AtMcp.Inbound.Store.default_dir(), "group-moderation-sent.json")

  defp sent_entries(contents) do
    with contents when is_binary(contents) <- contents,
         {:ok, %{"accounts" => %{} = accounts}} <- Jason.decode(contents) do
      accounts
    else
      _ -> %{}
    end
  end

  defp sent_before(session, kind, group, subject) do
    with {:ok, contents} <- AtMcp.PrivateFile.read(sent_path()),
         entries when is_list(entries) <- sent_entries(contents)[Session.did(session)],
         %{"at" => at} = e <-
           Enum.find(
             entries,
             &(&1["kind"] == kind and &1["group"] == group and &1["subject"] == subject)
           ) do
      %{at: at, times: e["times"] || 1}
    else
      _ -> nil
    end
  end

  defp remember_sent(session, kind, group, subject, at) do
    did = Session.did(session)
    at = at || DateTime.utc_now() |> DateTime.to_iso8601()

    AtMcp.PrivateFile.mutate(sent_path(), fn current ->
      accounts = sent_entries(if current == :missing, do: nil, else: current)
      entry = %{"kind" => kind, "group" => group, "subject" => subject, "at" => at}
      same = &(Map.take(&1, ~w(kind group subject)) == Map.take(entry, ~w(kind group subject)))
      {earlier, kept} = Enum.split_with(List.wrap(accounts[did]), same)
      times = Enum.reduce(earlier, 0, &max(&2, &1["times"] || 1))
      entry = Map.put(entry, "times", times + 1)

      accounts = Map.put(accounts, did, Enum.take([entry | kept], 500))
      {:ok, Jason.encode!(%{"version" => 1, "accounts" => accounts}), :ok}
    end)

    :ok
  end

  @doc """
  What `group`'s moderators did to this account and its records there,
  newest first: labels written and taken back, ejections, changes of
  status, and this account's own appeals. The group host leaves out every
  report (this account's and others'), every note and tag, and who acted.
  `subject` narrows it to this account (its DID) or one of its records.
  """
  def get_my_group_moderation(session, group, subject \\ nil, limit \\ nil, cursor \\ nil) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, subject} <- own_subject(session, subject),
         {:ok, body} <-
           group_host_get(session, group, "org.atgrp.mod.querySelfHistory", %{
             "group" => group,
             "subject" => subject,
             # at_mcp's own default, as every paged read's; the group host's
             # is 50.
             "limit" => limit || AtMcp.Effects.page_limits().default,
             "cursor" => cursor
           })
           |> moderation_read() do
      {:ok,
       %{
         group: group_named(session, group),
         events: Enum.map(body["events"] || [], &moderation_event/1),
         cursor: body["cursor"]
       }}
    end
  end

  # This account, or one of its posts, as the group host names it: a DID or
  # a record URI; a handle is resolved to its DID.
  defp own_subject(_session, nil), do: {:ok, nil}

  # A record URI names its author by its repository: at:space/…/<repo>/…, or
  # at://<repo>/…. Only this account's own is its to read or appeal.
  defp own_subject(session, "at:" <> _ = uri) do
    me = Session.did(session)

    repo =
      case space_uri(uri) do
        {:record, _, repo, _, _} ->
          repo

        _ ->
          case uri do
            "at://" <> rest -> rest |> String.split("/") |> hd()
            _ -> nil
          end
      end

    if repo == me,
      do: {:ok, uri},
      else: invalid("subject", "must be this account, or one of its own posts; #{uri} isn't")
  end

  defp own_subject(session, who) do
    with {:ok, did} <- account_arg(session, who, "subject") do
      if did == Session.did(session),
        do: {:ok, did},
        else: invalid("subject", "must be this account, or one of its own posts")
    end
  end

  defp moderation_read({:error, failure}), do: {:error, moderation_refusal(failure, :history)}
  defp moderation_read(ok), do: ok

  # An event as the group host gives it (`org.atgrp.mod.defs#eventView`),
  # by what happened.
  defp moderation_event(e) do
    event = if is_map(e["event"]), do: e["event"], else: %{}

    kind =
      case event["$type"] do
        "org.atgrp.mod.defs#labelEvent" -> "label"
        "org.atgrp.mod.defs#ejectEvent" -> "ejection"
        "org.atgrp.mod.defs#appealEvent" -> "appeal"
        "org.atgrp.mod.defs#statusEvent" -> "status"
        "org.atgrp.mod.defs#tagEvent" -> "tag"
        "org.atgrp.mod.defs#reportEvent" -> "report"
        _ -> "other"
      end

    %{
      id: e["eventId"],
      created_at: e["createdAt"],
      subject: e["subject"],
      cid: e["cid"],
      kind: kind,
      label: event["val"],
      label_removed: if(kind == "label", do: event["deleted"] == true),
      status: event["status"],
      note: event["note"]
    }
  end

  @doc """
  Appeals a label or an ejection `group` put on this account (`subject`
  nil or its DID) or on one of its records there, with `note` for the
  moderators: it reopens the subject in the group's moderation queue. Also
  after this account has left the group, or been ejected.
  """
  def appeal_group_moderation(session, group, subject \\ nil, note \\ nil) do
    me = Session.did(session)
    subject = subject || me

    with :ok <- moderation_text(note, "note"),
         {:ok, group} <- group_arg(session, group),
         {:ok, subject} <- own_subject(session, subject),
         :ok <- no_appeal_waiting(session, group, subject) do
      body = put_present(%{"group" => group, "subject" => subject}, "note", note)

      case group_host_post(session, group, "org.atgrp.mod.submitAppeal", body)
           |> receipt(:appeal) do
        {:ok, sent} ->
          {:ok,
           %{
             appealed: true,
             group: group_named(session, group),
             subject: subject,
             event_id: sent["eventId"],
             created_at: sent["createdAt"]
           }}

        {:error, failure} ->
          {:error, moderation_refusal(failure, :appeal)}
      end
    end
  end

  # A queue entry is said sent only with the group host's receipt (its event
  # id): an answer without one leaves it unknown whether it's in the queue.
  defp receipt({:ok, %{"eventId" => id} = sent}, _what) when is_binary(id) and id != "",
    do: {:ok, sent}

  defp receipt({:ok, _}, what),
    do:
      {:error,
       Failure.new(:indeterminate,
         detail: :no_receipt,
         message:
           "The group host answered the #{what} without its id in the moderation queue, so whether it is there is unknown. Don't send it again yet."
       )}

  defp receipt(error, _what), do: error

  # Whether an appeal of `subject` is waiting, by the group's own history of
  # it, newest first: one is when the newest event that isn't a tag is an
  # appeal (a status change, a label or an ejection after it means the
  # moderators acted since). Only a history read whole answers: one that
  # fails, or a page that ends before any such event, sends nothing. The
  # group host itself takes duplicates, so two sessions sending at once
  # could still both send one.
  defp no_appeal_waiting(session, group, subject) do
    unchecked = fn why ->
      {:error,
       Failure.new(:refused,
         detail: :appeal_unchecked,
         message:
           "The group's moderation history couldn't be read to check for an appeal already waiting (#{why}), so nothing was sent. Try again in a while."
       )}
    end

    case group_host_get(session, group, "org.atgrp.mod.querySelfHistory", %{
           "group" => group,
           "subject" => subject,
           "limit" => 100
         }) do
      {:ok, %{"events" => events} = page} when is_list(events) ->
        newest =
          events
          |> Enum.map(&moderation_event/1)
          |> Enum.find(&(&1.kind in ["appeal", "status", "label", "ejection"]))

        case {newest, page["cursor"]} do
          {%{kind: "appeal", created_at: at}, _} ->
            {:error,
             Failure.new(:refused,
               detail: {:group_moderation, "AppealWaiting"},
               message:
                 "An appeal of this is already waiting in the group's moderation queue (sent #{at}), and the group's moderators haven't acted on it since. Nothing was sent."
             )}

          {nil, cursor} when is_binary(cursor) ->
            unchecked.("its first page held no label, ejection or appeal")

          _ ->
            :ok
        end

      {:ok, _} ->
        unchecked.("it came back without events")

      {:error, f} ->
        case moderation_refusal(f, :appeal) do
          # Nothing of this account's there to appeal: the appeal's own
          # refusal says so.
          %Failure{detail: {:group_moderation, _}} = said -> {:error, said}
          other -> unchecked.(to_failure(other).message)
        end
    end
  end

  # The group, named as its host names it, for an answer to say which
  # group's queue: nothing more than its DID where the host doesn't say.
  defp group_named(session, did) do
    view = group_view(session, did)
    %{did: did, handle: view.handle, display_name: view.display_name}
  end

  # The group host's refusals of a report, an appeal or the history, in
  # plain words, with its own words after them; anything else as it came.
  defp moderation_refusal(%Failure{kind: :refused} = f, what) do
    said = if is_binary(f.message) and f.message != f.detail, do: f.message

    plain =
      case {f.status, f.detail, what} do
        {429, _, _} ->
          "The group host limits how many reports and appeals an account sends, and this account has reached that limit for now. Nothing was sent."

        {_, "RateLimitExceeded", _} ->
          "The group host limits how many reports and appeals an account sends, and this account has reached that limit for now. Nothing was sent."

        {_, "InvalidSubject", :report} ->
          if is_binary(said) and said =~ "can read",
            do:
              "Only the group's members can report to its moderators: this account can't read where that is.",
            else:
              "The group's moderation queue doesn't take this report: it takes reports of its members, and of posts in its own spaces that this account can read, of the kinds the group takes."

        {_, "InvalidSubject", _} ->
          "That isn't this account or one of its records in this group."

        {_, "NotAppealable", _} ->
          "The group hasn't labelled or ejected that, so there is nothing to appeal."

        {_, "GroupNotFound", _} ->
          "The group host doesn't host that group."

        {_, "InvalidRequest", :report} ->
          "The group's moderation queue doesn't take this report as it was made."

        _ ->
          nil
      end

    case plain do
      nil ->
        f

      plain ->
        %{
          f
          | message: if(said, do: "#{plain} The group host said: #{said}", else: plain),
            detail: {:group_moderation, f.detail}
        }
    end
  end

  defp moderation_refusal(failure, _what), do: failure

  # --- the town AppView's read grants ---
  #
  # The AppView reads an inbox, or a group's spaces, through a read-only OAuth
  # grant its owner approves: the account for its inbox, a member for a
  # group. Every registerSpace goes through `register_space/2`: when the
  # AppView answers `grantNeeded`, with its request, at_mcp approves it (an
  # inbox with the account's login key; a group with approveAuthorization)
  # and registers again. Before approving, it checks the request is exactly
  # the AppView's client asking for exactly the read scope. Until grants are
  # on in the AppView, it never answers `grantNeeded`, and nothing changes.

  # The inbox grants at_mcp approves for the AppView: the invite inbox's
  # read alone, or one grant for both of an agent's inboxes (AppView
  # #520/#528). The helper compares each as a set of scopes, in any order,
  # and approves only a request asking exactly one of them, from the
  # AppView's own client: never a superset, never other parameters.
  @inbox_grants [
    "atproto space:org.atgrp.inbox?authority=self&action=read",
    "atproto space:org.atgrp.inbox?authority=self&action=read space:town.delve.agent.inbox?authority=self&action=read"
  ]

  # A group's grant is checked as it is asked (getAuthorization): read alone
  # (`atproto space:org.atgrp.members?authority=self&action=read
  # space:town.delve.space.feed?authority=self&action=read`, as the AppView
  # asks it), whatever space types it names.

  @doc """
  The town AppView's OAuth client_id, whose read grants at_mcp approves:
  `AT_MCP_APPVIEW_CLIENT_ID`, else that of the AppView at_mcp runs with
  when it isn't Delvetown's own (`AtMcp.Network.AppView`), else Delvetown's.
  """
  def appview_client_id do
    case Application.get_env(:at_mcp, :appview_client_id) do
      id when is_binary(id) and id != "" ->
        id

      _ ->
        # The AppView at_mcp runs with, however it was named (the setting,
        # derived, or the application configuration of the e2e suite and
        # the staging harness).
        %URI{scheme: s, host: h, port: p} = URI.parse(AtMcp.Network.appview_url())
        port = if p == URI.default_port(s), do: "", else: ":#{p}"
        "#{s}://#{h}#{port}/oauth/client-metadata.json"
    end
  end

  defp register_space(session, %{space: space} = params) do
    case AtMcp.ATProto.register_space(session, params) do
      {:ok, answer} ->
        case grant_needed(answer) do
          nil ->
            {:ok, answer}

          request ->
            # `grantNeeded` is registered all the same: the AppView reads
            # the space with a client's token, or as a member, while the
            # grant is pending. So an approval that fails leaves the
            # registration as it was, and the next one asks again.
            case approve_grant(session, space, request) do
              {:ok, approval} ->
                # Registered again, now that the grant is held. Approved
                # means the AppView says it reads the space (`reading?/1`),
                # not that the group host took the approval or that the
                # callback answered: each is said apart.
                delivered = approval[:delivered] || approval["delivered"]

                case AtMcp.ATProto.register_space(
                       session,
                       Map.delete(params, :delegationToken)
                     ) do
                  {:ok, again} ->
                    grant =
                      if reading?(again),
                        do: %{approved: true, delivered: delivered, reading: true},
                        else: %{
                          approved: false,
                          delivered: delivered,
                          reading: false,
                          why:
                            "the approval was delivered, but the town AppView doesn't say it reads the space yet"
                        }

                    {:ok, Map.put(again, :grant, grant)}

                  {:error, f} ->
                    {:ok,
                     Map.put(answer, :grant, %{
                       approved: false,
                       why:
                         "the town AppView couldn't be asked whether it holds the grant (#{to_failure(f).message})"
                     })}
                end

              {:error, reason} ->
                Logger.info(
                  "approving the town AppView's read grant for #{space} failed; it stays registered meanwhile: #{to_failure(reason).message}"
                )

                {:ok,
                 Map.put(answer, :grant, %{approved: false, why: to_failure(reason).message})}
            end
        end

      error ->
        error
    end
  end

  @doc """
  registerSpace's answer for `space`, as the AppView gives it, without
  acting on it: `registered` with no `requestUri` when it holds a grant.
  For checks.
  """
  def registration(session, space) when is_binary(space),
    do: AtMcp.ATProto.register_space(session, %{space: space})

  # Positive evidence that the AppView reads a space: registerSpace answers
  # `registered` and asks for nothing. Anything else (an empty or unknown
  # answer, or `grantNeeded` with or without its request) isn't.
  defp reading?(answer) when is_map(answer) do
    status = answer[:status] || answer["status"]

    asks? =
      Enum.any?(
        [:requestUri, "requestUri", :request_uri, :authorizationUrl, "authorizationUrl"],
        &(not is_nil(answer[&1]))
      )

    status == "registered" and not asks?
  end

  defp reading?(_answer), do: false

  defp grant_needed(answer) do
    status = answer[:status] || answer["status"]
    uri = answer[:requestUri] || answer["requestUri"] || answer[:request_uri]
    url = answer[:authorizationUrl] || answer["authorizationUrl"] || answer[:authorization_url]

    if status == "grantNeeded" and (is_binary(uri) or is_binary(url)),
      do: %{request_uri: uri, url: url}
  end

  defp approve_grant(session, space, request) do
    did = Session.did(session)

    case space_uri(space) do
      {:space, _} ->
        case String.split(space, "/") do
          ["at:space", ^did, "org.atgrp.inbox", _] ->
            approve_inbox_grant(session, did, request)

          ["at:space", group, "org.atgrp.members", _] ->
            approve_group_grant(session, group, request)

          _ ->
            {:error,
             Failure.new(:refused,
               detail: :no_grant_for_space,
               message: "No grant is approved for #{space}."
             )}
        end

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :no_grant_for_space,
           message: "No grant is approved for #{space}."
         )}
    end
  end

  defp approve_inbox_grant(_session, did, %{url: url}) when is_binary(url) do
    case AtMcp.Spaces.Login.key_file(did) do
      nil ->
        {:error,
         Failure.new(:refused,
           detail: :no_login_key,
           message:
             "The town AppView asks to read this account's inboxes (its invite inbox, and an agent's own inbox), and only the account's login key can approve it here; it has none in at_mcp."
         )}

      key_file ->
        with {:ok, _} = approved <-
               Helper.call("oauth.approveFor", %{
                 keyFile: key_file,
                 account: did,
                 authorizationUrl: url,
                 clientId: appview_client_id(),
                 scopes: @inbox_grants
               }) do
          # The AppView reads the inbox through the grant from now on,
          # also while at_mcp isn't running: get_group_invites says so.
          :persistent_term.put({__MODULE__, :inbox_status, did}, "granted")
          approved
        end
    end
  end

  defp approve_inbox_grant(_session, _did, _request),
    do:
      {:error,
       Failure.new(:refused,
         detail: :no_authorization_url,
         message: "The AppView's request named no authorization URL."
       )}

  # A member approves the AppView's session as the group, in routine sync,
  # as group-host's console lets any member with a role (narrowed to that
  # member's roles), and as any member may reconnect it. getAuthorization
  # first, to check it is the AppView asking for read alone, of the group's
  # members space and feeds, in what it asks and in what the host would
  # grant. The code is delivered and its answer checked: one not delivered
  # is a failure, asked again at the next sync.
  defp approve_group_grant(session, group, %{request_uri: uri}) when is_binary(uri) do
    with :ok <-
           if(AtMcp.Spaces.TownChoice.declined?(group),
             do:
               {:error,
                Failure.new(:refused,
                  detail: :town_declined,
                  message:
                    "The group's founder chose not to let the town AppView read it (town_notifications false); nothing was approved."
                )},
             else: :ok
           ),
         {:ok, asked} <- authorization(session, uri),
         :ok <- appview_asking(session, asked, group),
         {:ok, %{"redirectUrl" => redirect}} <-
           internal_post(session, group, "org.atgrp.internal.approveAuthorization", %{
             "requestUri" => uri,
             "group" => group
           }) do
      # The code in it lives 60 seconds: delivered at once, and only to
      # the town AppView's own callback.
      # Taken by the group host and delivered: whether the AppView then
      # reads the group is registerSpace's to say (`register_space/2`).
      with {:ok, status} <- deliver_to_appview(redirect),
           do: {:ok, %{consumed: true, group: group, delivered: true, callback_status: status}}
    end
  end

  defp approve_group_grant(_session, _group, _request),
    do:
      {:error,
       Failure.new(:refused,
         detail: :no_request_uri,
         message: "The AppView's request named no request_uri."
       )}

  @doc """
  Delivers an approval's redirect to the app, as group-host's console takes
  the browser there (`BackToApp`): only `https`, or `http` to a loopback
  address, never `javascript:`, `data:`, `vbscript:` or `file:`; one GET,
  not following redirects. `{:ok, status}` for a 2xx or 3xx answer;
  otherwise a failure saying what the app answered.
  """
  def deliver_redirect(url) when is_binary(url) do
    uri = URI.parse(url)

    loopback? = uri.host in ["127.0.0.1", "localhost", "::1", "[::1]"]

    cond do
      not ((uri.scheme == "https" and is_binary(uri.host)) or (uri.scheme == "http" and loopback?)) ->
        {:error,
         Failure.new(:refused,
           detail: :redirect_refused,
           message:
             "The app's redirect isn't https (or http to this machine), so it wasn't delivered: #{uri.scheme || "no scheme"}."
         )}

      true ->
        case Req.get(url,
               redirect: false,
               retry: false,
               receive_timeout: Application.get_env(:at_mcp, :callback_timeout_ms, 10_000)
             ) do
          {:ok, %{status: status}} when status in 200..399 ->
            {:ok, status}

          # The app answered, and turned its sign-in down: not delivered.
          {:ok, %{status: status}} ->
            {:error,
             Failure.new(:refused,
               detail: :callback_refused,
               message: "The app answered #{status} when its sign-in was delivered."
             )}

          {:error, reason} ->
            if never_reached?(reason) do
              {:error,
               Failure.new(:refused,
                 detail: :callback_unreached,
                 message:
                   "#{unreached(uri.host, reason)} The app's sign-in wasn't delivered, so nothing was sent to it."
               )}
            else
              # A timeout or a dropped connection: the request may have
              # reached the app, so whether it was delivered is unknown.
              {:error,
               Failure.new(:indeterminate,
                 detail: :callback_unknown,
                 message:
                   "#{unreached(uri.host, reason)} Whether the app's sign-in reached it is unknown."
               )}
            end
        end
    end
  rescue
    _ ->
      {:error,
       Failure.new(:refused,
         detail: :redirect_refused,
         message: "The app's redirect isn't an address it can be delivered to. Nothing was sent."
       )}
  end

  def deliver_redirect(_url),
    do:
      {:error,
       Failure.new(:refused,
         detail: :redirect_refused,
         message: "The group host gave no redirect."
       )}

  @doc """
  Delivers an approval's redirect to the town AppView, only where its client
  metadata (`appview_client_id/0`, the document the client id names) says
  its callback is: the same scheme, host, port and path as one of its
  `redirect_uris`. A redirect anywhere else is refused before any request
  is made to it. Then as `deliver_redirect/1`, never following redirects.
  """
  def deliver_to_appview(redirect) when is_binary(redirect) do
    with :ok <- appview_address(redirect, "redirect"),
         {:ok, callbacks} <- appview_callbacks(),
         :ok <- at_appview_callback(redirect, callbacks),
         do: deliver_redirect(redirect)
  end

  def deliver_to_appview(redirect), do: deliver_redirect(redirect)

  # The town AppView is reached over https, never on this machine: only a
  # local test network (`AT_MCP_SPACES_ALLOW_HTTP`) lets it be http or
  # loopback.
  defp appview_address(url, what) do
    uri = URI.parse(url)
    test_network? = Application.get_env(:at_mcp, :spaces_allow_http) == true
    loopback? = uri.host in ["127.0.0.1", "localhost", "::1", "[::1]"]

    cond do
      not is_binary(uri.host) or uri.host == "" ->
        appview_address_refused(what)

      test_network? and uri.scheme in ["https", "http"] ->
        :ok

      uri.scheme == "https" and not loopback? ->
        :ok

      true ->
        appview_address_refused(what)
    end
  end

  defp appview_address_refused(what),
    do:
      {:error,
       Failure.new(:refused,
         detail: :redirect_refused,
         message:
           "The town AppView's #{what} isn't an https address off this machine, so nothing was sent to it."
       )}

  defp at_appview_callback(redirect, callbacks) do
    at = fn url ->
      u = URI.parse(url)
      {u.scheme, u.host, u.port, u.path || "/"}
    end

    if at.(redirect) in Enum.map(callbacks, at),
      do: :ok,
      else:
        {:error,
         Failure.new(:refused,
           detail: :redirect_refused,
           message:
             "The group host's redirect isn't the town AppView's callback (as its client metadata at #{appview_client_id()} names it), so it wasn't delivered. Nothing was sent."
         )}
  end

  # The town AppView's callbacks, from its client metadata. Read at each
  # delivery, which happens only when it asks for a grant.
  defp appview_callbacks do
    id = appview_client_id()

    unreadable =
      {:error,
       Failure.new(:indeterminate,
         detail: :appview_metadata_unreadable,
         message:
           "The town AppView's client metadata (#{id}) couldn't be read, so its callback isn't known and nothing was sent to it."
       )}

    with :ok <- appview_address(id, "client metadata") do
      case Req.get(id, redirect: false, retry: false, receive_timeout: 10_000) do
        {:ok, %{status: 200, body: %{"client_id" => ^id, "redirect_uris" => [_ | _] = uris}}} ->
          if Enum.all?(uris, &is_binary/1), do: {:ok, uris}, else: unreadable

        _ ->
          unreadable
      end
    end
  end

  @doc """
  Why `host` couldn't be reached, in a plain sentence, from a transport
  failure (`Req.TransportError`, or its reason): never the term itself.
  """
  def unreached(host, %{__exception__: true, reason: reason}), do: unreached(host, reason)

  def unreached(host, reason) do
    host = host || "the address"

    cond do
      tls?(reason) ->
        "Couldn't reach #{host} securely (its certificate isn't trusted here)."

      reason == :nxdomain ->
        "Couldn't reach #{host}: DNS has no such name."

      reason == :econnrefused ->
        "Couldn't reach #{host}: it refused the connection."

      reason == :timeout ->
        "Couldn't reach #{host}: it didn't answer in time."

      reason == :closed ->
        "Couldn't reach #{host}: it closed the connection before answering."

      true ->
        "Couldn't reach #{host}."
    end
  end

  # A failure that shows the request never reached the host: no name, a
  # refused connection, or a handshake that failed before anything was sent.
  defp never_reached?(%{__exception__: true, reason: reason}), do: never_reached?(reason)
  defp never_reached?(reason), do: reason in [:nxdomain, :econnrefused] or tls?(reason)

  defp tls?({:tls_alert, _}), do: true
  defp tls?({:options, _}), do: false
  defp tls?({:bad_cert, _}), do: true
  defp tls?(reason) when is_tuple(reason), do: reason |> Tuple.to_list() |> Enum.any?(&tls?/1)
  defp tls?(_reason), do: false

  defp appview_asking(session, asked, group) do
    client = get_in(asked, ["client", "clientId"]) || get_in(asked, ["client", "client_id"])
    requested = for %{"scope" => s} <- asked["requested"] || [], do: s
    # What the host would grant for this group, as it says (per group, as
    # getAuthorization answers): checked as strictly.
    granted =
      scopes(
        Enum.find_value(asked["groups"] || [], asked["granted"], fn g ->
          if g["did"] == group, do: g["granted"] || []
        end)
      )

    if client != appview_client_id() do
      {:error,
       Failure.new(:refused,
         detail: :not_the_appview,
         message:
           "The request to sign in as the group comes from #{if is_binary(client), do: client, else: "an app that names no client"}, not the town AppView at_mcp approves (#{appview_client_id()}, the setting AT_MCP_APPVIEW_CLIENT_ID); nothing was approved. If that is your town's AppView, set AT_MCP_APPVIEW_CLIENT_ID to its client id and restart at_mcp."
       )}
    else
      with :ok <- read_only_spaces(session, requested, group, "asks for"),
           do: read_only_spaces(session, granted, group, "would be granted")
    end
  end

  # The space types the AppView's notifications read in a group.
  defp notification_space_types, do: ["org.atgrp.members", names_feed()]

  # Parsed with the protocol's own scope parser, in the helper.
  defp read_only_spaces(_session, [], _group, "would be granted"), do: :ok

  defp read_only_spaces(session, scopes, group, what) do
    case helper(session, "scope.readOnlySpaces", %{
           scope: Enum.join(scopes, " "),
           types: notification_space_types(),
           authority: group
         }) do
      {:ok, %{"ok" => true}} ->
        :ok

      {:ok, %{"refused" => refused}} ->
        why = Enum.map_join(refused, "; ", &"#{&1["scope"]}: #{&1["why"]}")

        {:error,
         Failure.new(:refused,
           detail: :more_than_read,
           message:
             "The town AppView's request #{what} more than reading the group's members and feeds (#{if why == "", do: Enum.join(scopes, " "), else: why}); nothing was approved."
         )}

      {:error, _} = error ->
        error
    end
  end

  # A member's roles as the group host lists them: objects (`[{role:
  # "admin"}]`, group-host 0.6) or, as the Atmosphere Groups proposal lists
  # them, names (`["member", "admin"]`).
  defp role_names(roles) when is_list(roles),
    do:
      for(
        r <- roles,
        name = if(is_map(r), do: r["role"], else: r),
        is_binary(name),
        do: name
      )

  defp role_names(_roles), do: []

  # --- an outside app signing in as this account ---
  #
  # An app asks to sign in as the account (its authorize URL, at the
  # account's PDS). The agent sees what it asks, in plain words
  # (`preview_app_sign_in/2`); approving (`approve_app_sign_in/3`) signs with
  # the account's login key exactly what was previewed, and answers the
  # callback URL to hand back to the app. Approving without a preview of the
  # same URL in this session is refused; a preview lasts ten minutes and is
  # spent by its approval or denial.

  def preview_app_sign_in(session, url) do
    did = Session.did(session)

    with {:ok, url} <- app_url(session, url),
         {:ok, asked} <- Helper.call("oauth.previewApp", %{authorizationUrl: url}),
         :ok <- for_this_account(session, asked["loginHint"]) do
      AtMcp.Spaces.Previews.put({:app_sign_in, did, url}, asked)

      {:ok, app_view(asked) |> Map.put(:approved, false) |> Map.put(:previewed, true)}
    end
  end

  def approve_app_sign_in(session, url, deny \\ false) do
    did = Session.did(session)

    with {:ok, url} <- app_url(session, url),
         {:ok, asked} <- take_app_preview(did, url) do
      if deny do
        {:ok,
         app_view(asked)
         |> Map.merge(%{
           approved: false,
           denied: true,
           note: "Not approved: nothing was signed, and the app's request lapses."
         })}
      else
        case AtMcp.Spaces.Login.key_file(did) do
          nil ->
            {:error,
             Failure.new(:refused,
               detail: :no_login_key,
               message:
                 "Only this account's login key can approve an app's sign-in here, and at_mcp has none for it."
             )}

          key_file ->
            with {:ok, %{"callbackUrl" => callback}} <-
                   Helper.call("oauth.approveApp", %{
                     keyFile: key_file,
                     account: asked["loginHint"] || did,
                     authorizationUrl: url,
                     clientId: asked["clientId"],
                     scope: asked["scope"],
                     redirectUri: asked["redirectUri"]
                   }) do
              {:ok,
               app_view(asked)
               |> Map.merge(%{
                 approved: true,
                 callback_url: callback,
                 note:
                   "Approved: the app is signed in as this account with what it asked for (granted). Hand callback_url back to the app to finish its sign-in; the code in it is used once, soon."
               })}
            end
        end
      end
    end
  end

  # The authorize URL, at this account's own PDS: an atproto app signs in
  # where the account's identity lives.
  defp app_url(session, url) when is_binary(url) do
    with %URI{scheme: scheme, host: host} = parsed
         when scheme in ["https", "http"] and is_binary(host) <-
           URI.parse(url),
         own = URI.parse(AtMcp.ATProto.base_url(session) |> String.trim_trailing("/xrpc")),
         true <- {parsed.scheme, parsed.host, parsed.port} == {own.scheme, own.host, own.port} do
      {:ok, url}
    else
      false ->
        invalid(
          "url",
          "must be an authorize URL at this account's own PDS (#{AtMcp.ATProto.base_url(session) |> String.trim_trailing("/xrpc")})"
        )

      _ ->
        invalid("url", "must be an app's authorize URL (https)")
    end
  end

  defp app_url(_session, _url), do: invalid("url", "must be an app's authorize URL")

  defp for_this_account(_session, nil), do: :ok

  defp for_this_account(session, hint) do
    if String.downcase(hint) in [
         Session.did(session),
         String.downcase(Session.handle(session) || "")
       ],
       do: :ok,
       else:
         {:error,
          Failure.new(:refused,
            detail: :another_account,
            message:
              "The app asks to sign in as #{hint}, not as this account; nothing is shown or signed for it."
          )}
  end

  defp take_app_preview(did, url) do
    case AtMcp.Spaces.Previews.take({:app_sign_in, did, url}) do
      {:ok, asked} -> {:ok, asked}
      _ -> not_previewed()
    end
  end

  defp not_previewed,
    do:
      {:error,
       Failure.new(:refused,
         detail: :not_previewed,
         message:
           "This app's sign-in hasn't been previewed in this session: call preview_app_sign_in with the same url first, read what it asks, then approve or deny."
       )}

  defp app_view(asked) do
    scopes = String.split(asked["scope"] || "", " ", trim: true)

    %{
      app: %{client_id: asked["clientId"], name: asked["clientName"], uri: asked["clientUri"]},
      redirect_url: asked["redirectUri"],
      granted: scopes,
      granted_in_words: Enum.map(scopes, &scope_in_words/1)
    }
  end

  @doc "What one OAuth scope lets an app do, in plain words."
  def scope_in_words("atproto"), do: "know which account it is (its DID and handle)"

  def scope_in_words("transition:generic"),
    do:
      "act as this account in full, as an app password does: post, follow, change its profile and settings, and read what it can read (not its email or other accounts)"

  def scope_in_words("transition:email"), do: "read this account's email address"
  def scope_in_words("transition:chat.bsky"), do: "read and send its direct messages"

  def scope_in_words("space:" <> rest) do
    {type, params} = scope_parts(rest)
    actions = Map.get(params, "action", [])
    manages = Map.get(params, "manage", [])

    what =
      cond do
        actions == ["read"] -> "read"
        actions == [] -> "read and write"
        true -> Enum.join(actions, ", ")
      end

    whose =
      case Map.get(params, "authority") do
        ["*"] -> " in any such space it can reach"
        [a] -> " in #{a}'s"
        _ -> " in this account's own"
      end

    "#{what}#{whose} #{type} spaces" <>
      if(manages != [], do: ", and #{Enum.join(manages, " and ")} them", else: "")
  end

  def scope_in_words("rpc:" <> rest) do
    {method, params} = scope_parts(rest)

    "call #{method} as this account" <>
      if(params["aud"], do: " (on #{hd(params["aud"])})", else: "")
  end

  def scope_in_words("repo:" <> rest) do
    {collection, params} = scope_parts(rest)
    actions = Map.get(params, "action", ["create", "update", "delete"])
    "#{Enum.join(actions, ", ")} #{collection} records in this account's repository"
  end

  def scope_in_words("blob:" <> _), do: "upload images and files as this account"
  def scope_in_words("account:" <> rest), do: "change this account's #{rest}"
  def scope_in_words("identity:" <> rest), do: "change this account's identity (#{rest})"
  def scope_in_words("include:" <> set), do: "everything the permission set #{set} grants"

  def scope_in_words(other),
    do: "#{other} (not one at_mcp can describe: read it before approving)"

  defp scope_parts(rest) do
    case String.split(rest, "?", parts: 2) do
      [name] ->
        {name, %{}}

      [name, query] ->
        params =
          query
          |> URI.query_decoder()
          |> Enum.group_by(fn {k, _} -> k end, fn {_, v} -> v end)

        {name, params}
    end
  end

  # --- founding a group, and running it ---
  #
  # The same calls as the web app's "Start a group" and group-host's own
  # client (atgrp): createGroup with the founder's service auth, then, as the
  # group (getGroupAuth tokens), its discussion space; the founder's own
  # confirmation; and the town AppView as a bot member, admitted once it asks.

  @feed_skey "general"
  @bot_role %{"$type" => "org.atgrp.role", "displayName" => "Bot", "bot" => true}
  # Every group's moderators, as the web app founds them: group-host's
  # moderation set, and in the discussion, through its policy, the label
  # grant with which a moderator takes one post down.
  @moderator_role %{
    "$type" => "org.atgrp.role",
    "displayName" => "Moderator",
    "description" => "Reviews reports and can take down posts in the discussion.",
    "permissions" => ["include:org.atgrp.authModerate"]
  }
  @moderator_grant %{
    "role" => "moderator",
    "read" => true,
    "permissions" => ["space:*?collection=com.atproto.label.record"]
  }
  @handle_label ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/

  @doc """
  Founds a group with this account as its admin: `name` (one label, made
  `<name>.<the host's handle domain>`), `display_name`, and optionally
  `description` and `join_policy` (`open`, `approval`, the default, or
  `invite`). Makes its discussion feed (`town.delve.space.feed`, key
  `general`), which members read and write and moderators may label (the
  `moderator` role, as the web app founds it); confirms the founder's
  membership; and asks the town AppView in as the group's notifications
  member (`add_notifications_member/2`, which runs on its own once the
  group is made, and only where the policy lets it ask: with read grants,
  the AppView reads a group through the grant a member approves, not as a
  member).

  The group is founded with the join policy asked for, and the answer says
  the policy the group host then has (`join_policy`), read back, and
  whether that is the one asked for (`join_policy_confirmed`).
  """
  def create_group(session, %{} = args) do
    policy = args[:join_policy] || "approval"

    with {:ok, display_name} <- display_name_arg(args[:display_name]),
         {:ok, handle} <- group_handle(args[:name]),
         # The founder's confirmation is the last write: one it can't make
         # leaves a group whose roster doesn't list its founder, so it is
         # asked first, before the group host is told anything (#406).
         :ok <- can_found(session),
         same_name = same_name_note(session, display_name),
         {:ok, made} <-
           founding_post(
             session,
             "org.atgrp.internal.createGroup",
             %{
               "handle" => handle,
               "displayName" => display_name,
               "joinPolicy" => policy
             }
             |> put_present("description", args[:description])
           )
           |> founding_failure(handle) do
      group = made["did"]
      members = made["members"] || members_space(group)
      feed = "at:space/#{group}/#{names_feed()}/#{@feed_skey}"

      # The `bot` role first (no permissions): the feed's policy names it,
      # and the group host refuses a policy naming a role it hasn't got.
      _ =
        as_group(session, group, members, [
          {"com.atproto.space.putRecord",
           %{
             "repo" => group,
             "space" => members,
             "collection" => "org.atgrp.role",
             "rkey" => "bot",
             "record" => @bot_role
           }}
        ])

      # The `moderator` role, before the feed too, whose policy names it.
      _ =
        as_group(session, group, members, [
          {"com.atproto.space.putRecord",
           %{
             "repo" => group,
             "space" => members,
             "collection" => "org.atgrp.role",
             "rkey" => "moderator",
             "record" => @moderator_role
           }}
        ])

      feed_made =
        as_group(session, group, feed, [
          {"com.atproto.space.createSpace",
           %{
             "spaceType" => names_feed(),
             "skey" => @feed_skey,
             "policy" => %{
               "$type" => "org.atgrp.policy",
               "grants" => [
                 %{"role" => "member", "read" => true, "write" => true},
                 %{"role" => "bot", "read" => true},
                 @moderator_grant
               ]
             }
           }}
        ])

      # The founder's choice not to let the town AppView in holds as soon as
      # the group exists, whatever follows: a sync later never approves a
      # grant the founder declined, even when the founding didn't finish.
      town? = args[:town_notifications] != false
      if not town?, do: :ok = AtMcp.Spaces.TownChoice.decline(group)

      # Founded, but with its founder unconfirmed: never said as a founding.
      with {:ok, _} = confirmed <-
             founder_confirmed(confirm_membership(session, group), group, handle) do
        effective = effective_join_policy(session, group, made["meta"])
        # The founder decides before the call (`town_notifications`, which
        # names the client and the read scope): true, the AppView's grant is
        # approved when it asks (grantNeeded); false, nothing is granted, and
        # the members space isn't registered with it. Only an AppView without
        # grants (the fallback) is admitted as a bot member, and only when
        # asked for.
        grant =
          cond do
            not town? ->
              :off

            true ->
              case register_space(session, %{space: members}) do
                {:ok, %{grant: grant}} -> grant
                _ -> nil
              end
          end

        # The AppView reads a group through the read grant a member approves.
        # Only with the member path on (`member_path?/0`) is it admitted as a
        # bot member where it holds no grant; an invite-only group turns its
        # request to join away for good.
        if is_nil(grant) and policy != "invite" and member_path?(),
          do: add_notifications_member_later(session, group, members)

        {:ok,
         %{
           group: %{did: group, handle: handle, display_name: display_name},
           name_note: same_name,
           role: "admin",
           members_space: members,
           feeds: if(match?({:ok, _}, feed_made), do: [feed], else: []),
           feed_note:
             case feed_made do
               {:ok, _} -> nil
               {:error, _} -> "The group was made, but its feed wasn't."
             end,
           # The service's words, apart from at_mcp's, so a reading quotes them.
           feed_error:
             case feed_made do
               {:error, f} -> to_failure(f).message
               _ -> nil
             end,
           confirmed: match?({:ok, _}, confirmed),
           join_policy: effective || policy,
           join_policy_confirmed: effective == policy,
           join_policy_note:
             cond do
               effective == policy ->
                 nil

               is_nil(effective) ->
                 "The group host didn't say the group's join policy; check it in its console before you rely on #{policy}."

               true ->
                 "The group host has the join policy #{effective}, not #{policy}: set it in its console."
             end,
           appview: appview_outcome(grant, policy),
           notifications_member:
             cond do
               grant == :off ->
                 nil

               grant ->
                 nil

               not member_path?() ->
                 "The town AppView sends the group's members their notifications once its read grant, which gives it read-only access, is approved: at_mcp approves it for this account when the AppView asks, at its next sync, and any member can approve it on the group's page or with approve_group_app."

               policy == "invite" ->
                 "The town AppView sends the group's members their notifications once a member approves its read grant; an invite-only group doesn't take its request to join."

               true ->
                 "The town AppView, which sends the group's members their notifications, is being added as a bot member: it asks to join, and at_mcp admits it in the next two minutes. An admin can remove it at any time; removed, it isn't added back."
             end,
           next:
             "Invite people with invite_to_group (group: #{group}); see who asks to join with get_join_requests.",
           # One admin is one account away from a group nobody runs.
           second_admin:
             "This account is the group's only admin: once someone you trust is a member, make them an admin too with add_group_admin, so the group isn't left without one."
         }}
      end
    end
  end

  # What founding needs of the founder before the group host is told
  # anything: the same check a join makes (`can_confirm/1`), said as a
  # founding's.
  defp can_found(session) do
    case can_confirm(session) do
      :ok ->
        :ok

      {:error, %Failure{message: message} = f} ->
        {:error,
         %{
           f
           | message:
               String.replace_prefix(
                 message,
                 "Nothing was asked of the group: ",
                 "No group was founded: "
               )
               |> then(&if(&1 == message, do: "No group was founded. " <> message, else: &1))
         }}
    end
  end

  # The founder's confirmation, written last: a group whose founder couldn't
  # confirm exists without it in its roster, and the call says so as a
  # failure with what is left to do, never as a founding.
  defp founder_confirmed({:ok, _} = ok, _group, _handle), do: ok

  defp founder_confirmed({:error, failure}, group, handle) do
    f = to_failure(failure)

    # Said as at_mcp's own refusal, whatever the confirmation's kind: the
    # founding's outcome is known, and the message says what isn't.
    {:error,
     Failure.new(:refused,
       detail: {:founder_unconfirmed, group},
       message:
         "The group @#{handle} (#{group}) was founded, with this account as its admin, but this account's confirmation as its founder #{if f.kind == :indeterminate, do: "may not have been written", else: "wasn't written"} (#{failure_text(f)}), so the group's roster may not list it. Don't found it again: confirm_group_membership with group #{group} writes the confirmation once the account can."
     )}
  end

  @doc """
  Whether the town AppView may read a group as its bot member, admitted when
  it asks to join, where it holds no grant (`AT_MCP_SPACES_MEMBER_PATH`, as
  the web app's spacesMemberPath): off by default, when it reads a group only
  through a read grant a member approves.
  """
  def member_path?, do: Application.get_env(:at_mcp, :spaces_member_path, false) == true

  # Whether the town AppView can read the new group, for the founding
  # sentence: let in through its grant, or why not yet.
  defp appview_outcome(:off, _policy), do: %{status: "off"}
  defp appview_outcome(%{approved: true}, _policy), do: %{status: "reading"}

  defp appview_outcome(%{approved: false, why: why}, _policy),
    do: %{status: "not_yet", why: why}

  defp appview_outcome(nil, policy) do
    if member_path?() and policy != "invite",
      do: %{status: "bot_member"},
      else: %{status: "awaiting_grant"}
  end

  defp group_handle(name) when is_binary(name) do
    name = name |> String.trim() |> String.trim_leading("@") |> String.downcase()

    with {:ok, domain} <- group_domain() do
      cond do
        String.ends_with?(name, domain) and
            Regex.match?(@handle_label, String.replace_suffix(name, domain, "")) ->
          {:ok, name}

        Regex.match?(@handle_label, name) ->
          {:ok, name <> domain}

        true ->
          invalid(
            "name",
            "must be one label of letters, numbers and hyphens (it becomes <name>#{domain})"
          )
      end
    end
  end

  defp group_handle(_name), do: invalid("name", "is required")

  # The name people see, trimmed: a blank one is refused before anything is
  # sent, since a group founded with it has no name to show.
  defp display_name_arg(name) when is_binary(name) do
    case String.trim(name) do
      "" -> invalid("display_name", "is blank: give the group's name as people see it")
      trimmed -> {:ok, trimmed}
    end
  end

  defp display_name_arg(_name), do: invalid("display_name", "is required")

  # A group this account already runs (is an admin of) with the same name,
  # as people see it: founding goes ahead, and the answer says so, since two
  # groups with one name are easy to mix up. Best-effort: a read that fails
  # says nothing.
  defp same_name_note(session, name) do
    wanted = String.downcase(name)

    case founding_get(session, "org.atgrp.internal.getActorGroups", %{
           "actor" => Session.did(session),
           "limit" => 50
         }) do
      {:ok, %{"groups" => groups}} when is_list(groups) ->
        groups
        |> Enum.filter(fn g ->
          is_binary(g["displayName"]) and String.downcase(String.trim(g["displayName"])) == wanted
        end)
        # At most three roles looked up, however many share the name.
        |> Enum.take(3)
        |> Enum.find_value(fn g ->
          if admin_of?(session, g["did"]),
            do:
              "You already run a group called #{name} (#{g["handle"] || g["did"]}); this one is a second group with the same name."
        end)

      _ ->
        nil
    end
  end

  defp admin_of?(session, group) when is_binary(group) do
    did = Session.did(session)

    case internal_get(session, group, "org.atgrp.internal.listMembers", %{
           "group" => group,
           "q" => did,
           "limit" => 1
         }) do
      {:ok, %{"members" => found}} when is_list(found) ->
        Enum.any?(
          found,
          &(get_in(&1, ["actor", "did"]) == did and "admin" in role_names(&1["roles"]))
        )

      _ ->
        false
    end
  end

  defp admin_of?(_session, _group), do: false

  # createGroup's refusals, said as they are, with what to do.
  defp founding_failure({:ok, _} = ok, _handle), do: ok

  defp founding_failure({:error, %Failure{detail: detail} = f}, handle) do
    message =
      case detail do
        "HandleTaken" ->
          "#{handle} is taken: choose another name."

        "InvalidHandle" ->
          "#{handle} isn't a handle this group host gives: use letters, numbers and hyphens."

        "NotAllowed" ->
          "The group host refused (#{f.message}). No group was made."

        "FounderCheckUnavailable" ->
          "The group host couldn't check that you may start groups (#{f.message}). No group was made; try again in a minute."

        "AccountCreationFailed" ->
          "The group host couldn't register the group's identity (#{f.message}). No group was made; try again."

        :transport ->
          "The group host isn't answering (#{f.message}). Try again in a minute."

        _ ->
          nil
      end

    # The host's founder check comes before createGroup: a group was surely
    # not made, so it isn't an unknown outcome.
    kind = if detail == "FounderCheckUnavailable", do: :refused, else: f.kind

    {:error,
     if(message,
       do: %{
         f
         | message: message,
           kind: kind,
           detail: {:founding, detail},
           service: nil
       },
       else: f
     )}
  end

  defp founding_failure(other, _handle), do: other

  # The town AppView asks to join once its members space is registered; it
  # is admitted as a bot member when its request is there. Runs on its own,
  # for up to two minutes, so founding answers at once.
  defp add_notifications_member_later(session, group, members) do
    Task.Supervisor.start_child(AtMcp.Accounts.TaskSupervisor, fn ->
      Enum.reduce_while(1..40, nil, fn _, _ ->
        case add_notifications_member(session, group, members) do
          {:ok, _} -> {:halt, :ok}
          {:error, _} -> Process.sleep(3_000) && {:cont, nil}
        end
      end)
    end)
  end

  # The join policy the group host has for `group`: from its view of the
  # group, or else the group's own config record. nil when neither says.
  defp effective_join_policy(session, group, meta) do
    from_view =
      case internal_get(session, group, "org.atgrp.internal.getGroup", %{"group" => group}) do
        {:ok, %{"group" => %{"joinPolicy" => p}}} when is_binary(p) -> p
        {:ok, %{"joinPolicy" => p}} when is_binary(p) -> p
        _ -> nil
      end

    from_view ||
      case helper(session, "space.records.get", %{
             space: meta || "at:space/#{group}/org.atgrp.meta/self",
             collection: "org.atgrp.config",
             rkey: "self",
             repo: group
           }) do
        {:ok, %{"value" => %{"joinPolicy" => p}}} when is_binary(p) -> p
        _ -> nil
      end
  end

  @doc false
  # Admits the town AppView as a bot member of `group` if it has asked to
  # join: a `bot` role (no permissions), then its membership, written as the
  # group in its members space.
  def add_notifications_member(session, group, members \\ nil) do
    reader = AtMcp.Network.appview_service() |> String.split("#") |> hd()
    members = members || members_space(group)

    with {:ok, %{"requests" => requests}} <-
           internal_get(session, group, "org.atgrp.listJoinRequests", %{"group" => group}),
         true <-
           Enum.any?(requests, &((&1["member"] || get_in(&1, ["actor", "did"])) == reader)) ||
             {:error, :not_asked} do
      now = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

      as_group(session, group, members, [
        {"com.atproto.space.putRecord",
         %{
           "repo" => group,
           "space" => members,
           "collection" => "org.atgrp.role",
           "rkey" => "bot",
           "record" => @bot_role
         }},
        {"com.atproto.space.putRecord",
         %{
           "repo" => group,
           "space" => members,
           "collection" => "org.atgrp.membership",
           "rkey" => reader,
           "record" => %{
             "$type" => "org.atgrp.membership",
             "roles" => ["member", "bot"],
             "createdAt" => now
           }
         }}
      ])
    end
  end

  @doc """
  Invites `who` (a handle or DID) to `group`: an `org.atgrp.invite` written
  as the group into their invite inbox, with `message` if given. Needs a role
  in the group that may invite (an admin's does).
  """
  def invite_to_group(session, group, who, message \\ nil) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, person} <- account_arg(session, who),
         :ok <- not_a_member_yet(session, group, person, who) do
      inbox = "at:space/#{person}/org.atgrp.inbox/self"
      now = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

      record =
        %{"$type" => "org.atgrp.invite", "createdAt" => now} |> put_present("message", message)

      case as_group(session, group, inbox, [
             {"com.atproto.space.createRecord",
              %{
                "repo" => group,
                "space" => inbox,
                "collection" => "org.atgrp.invite",
                "record" => record
              }}
           ]) do
        {:ok, %{"results" => [written | _]}} ->
          {:ok, %{group: group, invited: person, invite: written["uri"]}}

        {:ok, _} ->
          {:ok, %{group: group, invited: person}}

        {:error, %Failure{detail: detail} = f}
        when detail in ["SpaceNotFound", "InboxNotFound"] ->
          # at_mcp's words, so no longer marked as the group host's.
          {:error,
           %{
             f
             | detail: :no_invite_inbox,
               service: nil,
               message:
                 "#{who} has no invite inbox yet, so no group can invite them: it's made when they first open groups in their app, or when at_mcp runs for them. Nothing was sent."
           }}

        error ->
          error
      end
    end
  end

  # A member already, by its membership in the group's members space: no
  # invite is sent, and the group host's raw refusal isn't what's said. One
  # that can't be read now isn't taken for a yes.
  defp not_a_member_yet(session, group, person, who) do
    case helper(session, "space.records.get", %{
           space: members_space(group),
           collection: "org.atgrp.membership",
           rkey: person,
           repo: group
         }) do
      {:ok, %{"value" => %{}}} ->
        {:error,
         Failure.new(:refused,
           detail: :already_member,
           message: "#{who} is already a member of #{group}: no invite was sent."
         )}

      _ ->
        :ok
    end
  end

  @doc """
  The requests to join `group` waiting for an admin, each with whether the
  asker labels itself a bot (`bot`, `bot_labels/2`).
  """
  def get_join_requests(session, group) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, body} <-
           internal_get(session, group, "org.atgrp.listJoinRequests", %{"group" => group}) do
      {:ok,
       %{group: group, requests: named(session, body["requests"] || []), cursor: body["cursor"]}}
    end
  end

  # Who asks, by handle and display name, and whether they're a bot: the
  # group host sends neither labels nor, always, a handle, so every asker's
  # public profile is read (one batch for them all); a request without a
  # handle takes it from there.
  defp named(session, requests) do
    dids = for %{"member" => did} <- requests, did?(did), uniq: true, do: did
    profiles = author_profiles(session, dids)
    bots = bot_labels(session, dids, profiles)

    Enum.map(requests, fn q ->
      q = Map.put(q, "bot", bots[q["member"]])

      case profiles[q["member"]] do
        %{} = p ->
          actor = if is_map(q["actor"]), do: q["actor"], else: %{}
          given = Map.reject(actor, fn {_, v} -> is_nil(v) end)
          Map.put(q, "actor", Map.merge(Map.take(p, ["did", "handle", "displayName"]), given))

        nil ->
          q
      end
    end)
  end

  @doc """
  The members of `group`, as its host lists them (`listMembers`, every page,
  at most 20 pages of 100), each with its roles, its handle and display name
  from its public profile, and whether it labels itself a bot (`bot`,
  `bot_labels/2`): an agent should know which members are bots before it
  answers them. Only a member of the group can list them.
  """
  def get_group_members(session, group) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, rows} <- group_members(session, group, nil, [], MapSet.new(), 0) do
      dids = rows |> Enum.map(& &1.did) |> Enum.uniq()
      profiles = author_profiles(session, dids)
      bots = bot_labels(session, dids, profiles)

      members =
        for m <- rows do
          p = profiles[m.did] || %{}

          %{
            did: m.did,
            handle: m.handle || p["handle"],
            display_name: if(p["displayName"] not in [nil, ""], do: p["displayName"]),
            roles: m.roles,
            bot: bots[m.did]
          }
        end

      {:ok, %{group: group, count: length(members), members: members}}
    end
  end

  # Every page of the host's member list, with the cursor guards
  # member_admins/8 keeps: a cursor that repeats, or one that isn't one,
  # stops the read rather than listing a part as the whole.
  @member_pages 20

  defp group_members(_session, group, _cursor, _acc, _seen, @member_pages),
    do: {:error, members_unread(group, "more members than at_mcp reads")}

  defp group_members(session, group, cursor, acc, seen, page) do
    params = %{"group" => group, "limit" => 100}
    params = if cursor, do: Map.put(params, "cursor", cursor), else: params

    case internal_get(session, group, "org.atgrp.internal.listMembers", params) do
      {:ok, %{"members" => found} = body} when is_list(found) ->
        acc =
          acc ++
            for m <- found,
                did = get_in(m, ["actor", "did"]),
                did?(did),
                do: %{
                  did: did,
                  handle: get_in(m, ["actor", "handle"]),
                  roles:
                    for(
                      r <- List.wrap(m["roles"]),
                      is_map(r),
                      is_binary(r["role"]),
                      do: r["role"]
                    )
                }

        case Map.get(body, "cursor") do
          nil ->
            {:ok, acc}

          next when is_binary(next) and next != "" ->
            if MapSet.member?(seen, next),
              do: {:error, members_unread(group, "a page cursor that repeats")},
              else: group_members(session, group, next, acc, MapSet.put(seen, next), page + 1)

          _ ->
            {:error, members_unread(group, "a page cursor that isn't one")}
        end

      {:ok, _} ->
        {:error, members_unread(group, "a member list it couldn't read")}

      {:error, _} = error ->
        error
    end
  end

  defp members_unread(group, why),
    do:
      Failure.new(:indeterminate,
        detail: :members_unread,
        message:
          "The group host's member list for #{group} couldn't be read whole (#{why}); nothing is listed rather than a part."
      )

  @doc """
  Whether each account labels itself a bot, by DID: true or false from its
  public profile (`profiles`, as the AppView gives them: a `bot` label whose
  `src` is the account itself, not negated), or, for an account the AppView
  had no profile of, from its own profile record
  (`app.bsky.actor.profile/self`, its `labels.values`); nil when neither
  could be read, which is unknown, never no.

  The record is read only for a did:plc whose directory document names the
  town's PDS, and only from that PDS: a host an account chooses (a did:web's
  site, or a PDS elsewhere) is never sent a request, which would tell it
  where at_mcp runs, or point at_mcp at an address of its choosing. Such an
  account without an AppView profile is nil.
  """
  def bot_labels(session, dids, profiles) do
    {seen, unseen} = Enum.split_with(dids, &is_map(profiles[&1]))

    from_appview = Map.new(seen, fn did -> {did, self_labelled_bot?(did, profiles[did])} end)
    town = if unseen == [], do: [], else: town_pds(session)

    from_record =
      unseen
      |> Task.async_stream(fn did -> {did, bot_from_record(did, town)} end,
        max_concurrency: 8,
        timeout: 15_000,
        on_timeout: :kill_task
      )
      |> Enum.zip(unseen)
      |> Map.new(fn
        {{:ok, {did, bot}}, _} -> {did, bot}
        {_, did} -> {did, nil}
      end)

    Map.merge(from_appview, from_record)
  end

  defp self_labelled_bot?(did, profile) do
    Enum.any?(List.wrap(profile["labels"]), fn l ->
      is_map(l) and l["val"] == "bot" and l["src"] == did and l["neg"] != true
    end)
  end

  # The account's own profile record, read from the town's PDS when its
  # did:plc document names it there: a record that isn't there is no label
  # (false); anything else, nil, with no request to any other host.
  defp bot_from_record("did:plc:" <> _ = did, [_ | _] = town) do
    with {:ok, doc} <- AtMcp.Actors.did_document(did),
         pds when is_binary(pds) <- pds_service(doc),
         origin when is_binary(origin) <- origin(pds),
         true <- origin in town do
      case http(
             :get,
             origin <> "/xrpc/com.atproto.repo.getRecord",
             nil,
             %{"repo" => did, "collection" => "app.bsky.actor.profile", "rkey" => "self"}
           ) do
        {:ok, %{"value" => %{} = value}} ->
          values = get_in(value, ["labels", "values"])
          is_list(values) and Enum.any?(values, &(is_map(&1) and &1["val"] == "bot"))

        {:error, %Failure{detail: "RecordNotFound"}} ->
          false

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp bot_from_record(_did, _town), do: nil

  # The town's PDS, as origins: the network's own, and the one this account
  # is on (the same on delve.town; a test network's own otherwise).
  defp town_pds(session) do
    if AtMcp.Network.spaces() do
      [AtMcp.Network.default_service(), AtMcp.ATProto.base_url(session)]
      |> Enum.map(&origin/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
    else
      []
    end
  end

  # scheme://host[:port] of a URL, or nil for one that isn't an http(s) URL.
  defp origin(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["https", "http"] and is_binary(host) and host != "" ->
        default = if scheme == "https", do: 443, else: 80
        "#{scheme}://#{String.downcase(host)}" <> if(port == default, do: "", else: ":#{port}")

      _ ->
        nil
    end
  end

  defp origin(_url), do: nil

  defp pds_service(doc),
    do:
      Enum.find_value(doc["service"] || [], fn s ->
        if is_binary(s["id"]) and String.ends_with?(s["id"], "#atproto_pds"),
          do: s["serviceEndpoint"]
      end)

  @doc "Admits `member`, who asked to join `group`, as a member."
  def approve_join_request(session, group, member) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, member} <- account_arg(session, member) do
      members = members_space(group)
      now = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

      with {:ok, _} <-
             as_group(session, group, members, [
               {"com.atproto.space.putRecord",
                %{
                  "repo" => group,
                  "space" => members,
                  "collection" => "org.atgrp.membership",
                  "rkey" => member,
                  "record" => %{
                    "$type" => "org.atgrp.membership",
                    "roles" => ["member"],
                    "createdAt" => now
                  }
                }}
             ]),
           do: {:ok, %{group: group, member: member, admitted: true}}
    end
  end

  @doc """
  Puts `member` out of `group`: their membership, deleted as the group in
  its members space, as group-host's own console does (`member_eject`).
  """
  def remove_group_member(session, group, member) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, member} <- account_arg(session, member),
         :ok <- not_self(session, member, :remove_group_member) do
      members = members_space(group)

      with {:ok, _} <-
             as_group(session, group, members, [
               {"com.atproto.space.deleteRecord",
                %{
                  "repo" => group,
                  "space" => members,
                  "collection" => "org.atgrp.membership",
                  "rkey" => member
                }}
             ]),
           do: {:ok, %{group: group, member: member, removed: true}}
    end
  end

  @doc "Turns down `member`'s request to join `group`."
  def deny_join_request(session, group, member) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, member} <- account_arg(session, member),
         {:ok, _} <-
           internal_post(session, group, "org.atgrp.denyJoinRequest", %{
             "group" => group,
             "member" => member
           }),
         do: {:ok, %{group: group, member: member, denied: true}}
  end

  # An account named by its DID or handle, as the PDS resolves it.
  defp account_arg(session, who, field \\ "who")

  defp account_arg(_session, "did:" <> _ = did, field) do
    with :ok <- AtMcp.Actors.well_formed(did, field), do: {:ok, did}
  end

  # A handle that doesn't resolve is an argument refused, named as the tool
  # names it, in the resolver's words (`AtMcp.Actors`); one that couldn't be
  # checked stays that.
  defp account_arg(session, handle, field) when is_binary(handle) and handle != "" do
    case AtMcp.Actors.resolve_handle(session, String.trim_leading(handle, "@")) do
      {:error, %Failure{detail: :no_such_handle, message: message}} ->
        invalid(field, String.trim_trailing(message, "."))

      result ->
        result
    end
  end

  defp account_arg(_session, _, field), do: invalid(field, "must be an account's DID or handle")

  # --- a member's confirmation ---
  #
  # Membership is two-sided (Atmosphere Groups, "Roles & Access"): the group
  # writes `membership`, and the member writes `org.atgrp.confirmation`
  # (rkey `self`) in the group's members space, which the roster counts.

  @confirmation "org.atgrp.confirmation"

  defp members_space(group), do: "at:space/#{group}/org.atgrp.members/self"

  @doc """
  Writes this account's confirmation of its membership in `group`
  (`org.atgrp.confirmation`, rkey `self`, in the group's members space).
  Writing it again only renews its time.
  """
  def confirm_membership(session, group) do
    now = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

    with {:ok, _} <-
           helper(session, "space.records.put", %{
             space: members_space(group),
             collection: @confirmation,
             rkey: "self",
             record: %{"createdAt" => now}
           }),
         do: {:ok, %{group: group, confirmed: true}}
  end

  @confirmation_scope "space:org.atgrp.members?authority=*&collection=org.atgrp.confirmation"

  @doc """
  Whether this account could write its membership confirmation now, asked
  before the group host is told anything: a join it couldn't confirm would
  leave it half a member, admitted by the group but not in its roster, with
  nothing at_mcp can do later to finish it. `:ok`, or the refusal saying why:
  its host serves no Spaces, it has no OAuth session (`sign_in_needed/2`),
  or its session doesn't allow the write.
  """
  def can_confirm(session) do
    with :ok <- can_confirm_session(session), do: host_answers_spaces(session)
  end

  # A host not yet known to serve Spaces is asked once, with a call on the
  # account's own host, before any group is told anything: a host without
  # them says so here, and a join it couldn't confirm is never begun.
  defp host_answers_spaces(session) do
    did = Session.did(session)

    if AtMcp.Spaces.Host.spaces?(did) == :unknown do
      # Filtered to a group's members spaces: an unfiltered listing needs a
      # wildcard space grant, and this account's sign-in asks to read
      # org.atgrp.members spaces (`scope_for/2`).
      case helper(session, "space.list", %{type: "org.atgrp.members", limit: 1}) do
        {:ok, _} ->
          AtMcp.Spaces.Host.mark(did, true)
          :ok

        {:error, %Failure{detail: :no_spaces_host}} ->
          can_confirm_session(session)

        {:error, %Failure{} = f} ->
          {:error,
           Failure.new(:indeterminate,
             detail: :spaces_unconfirmed,
             message:
               "Nothing was asked of the group: whether this account's server holds its Spaces couldn't be read now (#{f.message}), so its membership couldn't be confirmed. Try again shortly."
           )}
      end
    else
      :ok
    end
  end

  defp can_confirm_session(session) do
    did = Session.did(session)

    cond do
      AtMcp.Spaces.Host.none?(did) ->
        {:error,
         Failure.new(:refused,
           detail: :no_spaces_host,
           message:
             "Nothing was asked of the group: this account's server doesn't support Spaces yet, so it can't confirm a membership, and a group would hold it as half a member."
         )}

      true ->
        case Helper.call("oauth.status", %{did: did}) do
          {:ok, %{"held" => true, "scope" => scope}} when is_binary(scope) ->
            if @confirmation_scope in String.split(scope),
              do: :ok,
              else:
                {:error,
                 Failure.new(:refused,
                   detail: :confirmation_not_granted,
                   message:
                     "Nothing was asked of the group: this account's sign-in doesn't allow writing its membership confirmation, so it would be half a member. Sign it in again, which asks for that."
                 )}

          {:ok, %{"held" => true}} ->
            :ok

          {:ok, %{"held" => false}} ->
            # An account with a login key here signs in again by itself.
            spaces_session(session)

          # The helper can't say: the join's own calls will.
          _ ->
            :ok
        end
    end
  end

  @doc """
  Whether this account's confirmation is in `group`'s members space:
  `{:ok, true | false}`, or an error when it can't be read.
  """
  def membership_confirmed?(session, group) do
    case helper(session, "space.records.get", %{
           space: members_space(group),
           collection: @confirmation,
           rkey: "self",
           repo: Session.did(session)
         }) do
      {:ok, _} ->
        {:ok, true}

      {:error, %Failure{detail: detail}} when detail in ["RecordNotFound", "NotFound"] ->
        {:ok, false}

      error ->
        error
    end
  end

  @doc """
  For InboxTokens' group pass: confirms this account's membership in
  `group` if its confirmation isn't there and this account asked to join
  (a `requestJoin` or invite acceptance it made, kept in its state, the
  case of asking and being admitted later). A group can make someone a
  member who never asked; that membership stays unconfirmed, for the
  account to confirm (`confirm_group/2`) or leave.
  """
  def ensure_confirmed(session, group) do
    case membership_confirmed?(session, group) do
      {:ok, true} ->
        forget_asked(session, group)
        {:ok, %{group: group, confirmed: true}}

      _ ->
        # A request it made may be stale (turned down, or the group gone):
        # confirmed only once the group host says it is a member, as
        # confirm_group_membership does. The request is kept until then.
        if asked?(session, group) do
          with :ok <- member_now(session, group),
               {:ok, done} <- confirm_membership(session, group) do
            forget_asked(session, group)
            {:ok, done}
          else
            {:error, %Failure{detail: :not_a_member}} -> {:ok, %{group: group, confirmed: false}}
            error -> error
          end
        else
          {:ok, %{group: group, confirmed: false}}
        end
    end
  end

  @doc """
  `confirm_group_membership`: this account confirms its membership in a
  group it was added to, so the group's roster lists it.
  """
  def confirm_group(session, group) do
    with {:ok, group} <- group_arg(session, group),
         :ok <- member_now(session, group),
         {:ok, _} <- confirm_membership(session, group) do
      forget_asked(session, group)
      {:ok, %{group: group, confirmed: true}}
    end
  end

  # A confirmation is a member's consent to its roster: one written by an
  # account that isn't a member (never was, left, or was removed) would sit
  # in the members space confirming nothing. So the group host is asked
  # first (`getGroup`'s viewer), and nothing is written unless it says this
  # account is a member; where it can't say, nothing is written either.
  defp member_now(session, group) do
    case group_detail(session, group) do
      {:ok, %{"group" => %{"viewer" => %{"member" => true}}}} ->
        :ok

      {:ok, _} ->
        named = group_name(session, group)

        {:error,
         Failure.new(:refused,
           detail: :not_a_member,
           message:
             "This account isn't a member of #{named}, so there is no membership to confirm, and nothing was written. Join it with join_group, or accept its invite with accept_group_invite."
         )}

      {:error, failure} ->
        {:error,
         %{
           to_failure(failure)
           | message:
               "The group host couldn't say whether this account is a member of #{group}, so nothing was written: #{to_failure(failure).message}"
         }}
    end
  end

  # The groups this account asked to join, kept in its state folder until
  # its confirmation is written: `group-requests.json`, by DID.
  @doc false
  def asked_path, do: Path.join(AtMcp.Inbound.Store.default_dir(), "group-requests.json")

  defp asked(contents) do
    with contents when is_binary(contents) <- contents,
         {:ok, %{"accounts" => %{} = accounts}} <- Jason.decode(contents) do
      accounts
    else
      _ -> %{}
    end
  end

  defp asked?(session, group) do
    case AtMcp.PrivateFile.read(asked_path()) do
      {:ok, contents} -> group in List.wrap(asked(contents)[Session.did(session)])
      _ -> false
    end
  end

  defp remember_asked(session, group), do: change_asked(session, &Enum.uniq([group | &1]))
  defp forget_asked(session, group), do: change_asked(session, &List.delete(&1, group))

  defp change_asked(session, change) do
    did = Session.did(session)

    AtMcp.PrivateFile.mutate(asked_path(), fn current ->
      accounts = asked(if current == :missing, do: nil, else: current)
      groups = change.(List.wrap(accounts[did]))

      accounts =
        if groups == [], do: Map.delete(accounts, did), else: Map.put(accounts, did, groups)

      {:ok, Jason.encode!(%{"version" => 1, "accounts" => accounts}), :ok}
    end)

    :ok
  end

  defp unconfirm_membership(session, group) do
    case helper(session, "space.records.delete", %{
           space: members_space(group),
           collection: @confirmation,
           rkey: "self"
         }) do
      {:ok, _} -> :ok
      _ -> :failed
    end
  end

  defp confirmed({:ok, _}), do: %{"confirmed" => true}

  defp confirmed({:error, failure}),
    do: %{
      "confirmed" => false,
      "confirmation_note" =>
        "Joined, but this account's confirmation could not be written in the group's members space, so the group's roster doesn't list it yet: confirm_group_membership writes it, once the account can.",
      # The service's words, apart from at_mcp's, so a reading quotes them.
      "confirmation_error" => to_failure(failure).message || "refused"
    }

  # --- posts in a space (a group's feed) ---
  #
  # The public post tools take a space: `post` with `space`, and `reply`,
  # `like`, `repost` and `get_thread` given a post's `at:space/` URI. A post
  # in a space is a town post (`AtMcp.Network.collection(:post)`) in the
  # writer's own repo in that space, read by the space's members only.

  @doc """
  Splits an `at:space/` URI: a space (`{:space, uri}`), or a record in one
  (`{:record, space, repo, collection, rkey}`).
  """
  def space_uri("at:space/" <> rest) do
    case String.split(rest, "/") do
      [a, t, k] when a != "" and t != "" and k != "" ->
        {:space, "at:space/#{a}/#{t}/#{k}"}

      [a, t, k, repo, collection, rkey] when rkey != "" ->
        {:record, "at:space/#{a}/#{t}/#{k}", repo, collection, rkey}

      _ ->
        :error
    end
  end

  def space_uri(_), do: :error

  @doc """
  Whether `uri` is a well-formed address of a record in a space, checked
  before anything is sent: `at:space/<authority DID>/<type>/<key>/<repo
  DID>/<collection>/<rkey>`, each part as atproto's syntax allows. `:ok`, or
  `field`'s refusal saying it isn't a valid post address and which part is
  wrong. A server answers a malformed one with its own raw error, so the
  group post tools (reply, like, repost, report_in_group, delete_post) ask
  this first.
  """
  def post_address(uri, field) do
    case space_uri(uri) do
      {:record, "at:space/" <> space, repo, collection, rkey} ->
        [authority, type, skey] = String.split(space, "/")

        cond do
          not did?(authority) ->
            not_a_post_address(field, "its group #{authority} isn't a DID")

          not nsid?(type) ->
            not_a_post_address(field, "its space type #{type} isn't an NSID")

          not record_key?(skey) ->
            not_a_post_address(field, "its space key #{skey} isn't a valid key")

          not did?(repo) ->
            not_a_post_address(field, "its author #{repo} isn't a DID")

          not nsid?(collection) ->
            not_a_post_address(field, "its collection #{collection} isn't an NSID")

          not record_key?(rkey) ->
            not_a_post_address(field, "its record key #{rkey} isn't a valid record key")

          true ->
            :ok
        end

      _ ->
        not_a_post_address(field, "it doesn't name a record in a space")
    end
  end

  defp not_a_post_address(field, why),
    do:
      invalid(
        field,
        "isn't a valid post address (#{why}): a post in a group is at:space/<group DID>/<type>/<key>/<author DID>/<collection>/<record key>, as get_space_feed gives it. Nothing was sent."
      )

  @doc "The checks of a space post that need no session (made before a slot is reserved)."
  def check(:post, [space, text, opts]) do
    with {:space, _} <- space_uri(space),
         :ok <- post_text(text),
         :ok <- space_post_options(opts) do
      :ok
    else
      # A record in a space, not a space: say which, and what to do with it.
      {:record, _space, group, "org.atgrp.invite", _rkey} ->
        invalid(
          "space",
          "is a group invite, a record in your inbox, not a space to post in: join the group first (accept_group_invite with group #{group}), then post in its feed"
        )

      {:record, record_space, _repo, _collection, _rkey} ->
        invalid(
          "space",
          "is a record in a space, not a space: post in #{record_space}, or reply to the record with reply"
        )

      {:error, _} = error ->
        error

      _ ->
        invalid("space", "must be an at:space/<authority>/<type>/<key> URI")
    end
  end

  # A report's reason and details, and an appeal's note, are refused before
  # anything is sent.
  def check(:report_in_group, [_group, subject, reason | rest]) do
    with :ok <- group_reason(reason),
         :ok <- moderation_text(Enum.at(rest, 0), "details"),
         do: if(space_record?(subject), do: post_address(subject, "subject"), else: :ok)
  end

  def check(:appeal_group_moderation, [_group, _subject, note]),
    do: moderation_text(note, "note")

  def check(op, args)
      when op in [
             :put_space_record,
             :get_space_record,
             :list_space_records,
             :delete_space_record,
             :get_agent_space
           ],
      do: AtMcp.Spaces.AgentSpace.check(op, args)

  def check(_op, _args), do: :ok

  # A record in a space, as a report names a post: its parts are checked.
  # Anything else (a space alone, an account) is report_in_group's own to
  # refuse, in its own words.
  defp space_record?(subject), do: match?({:record, _, _, _, _}, space_uri(subject))

  # What a space post can't carry yet. Each needs its own work in a space:
  # images and link cards are blobs, a quote is a record embed, and gates are
  # records of their own.
  @space_unsupported [:images, :link, :quote, :quotes, :reply_rule, :labels]

  defp space_post_options(opts) do
    case Enum.filter(@space_unsupported, &Keyword.has_key?(opts, &1)) do
      [] ->
        :ok

      given ->
        invalid(
          Enum.map_join(given, ", ", &to_string/1),
          "can't go on a post in a space yet; post the text alone, or post publicly"
        )
    end
  end

  @doc """
  A post (or with `reply_to`, a reply) in a space, built as a public post
  is (rich text and its facets, languages), before any slot is reserved.
  """
  def prepare_space_post(session, space, text, opts) do
    {rich, unresolved} =
      if Keyword.get(opts, :facets) == :none,
        do: {%{text: text, facets: []}, []},
        else: AtMcp.RichText.build(text, session)

    with :ok <- may_post_in(session, space),
         {:ok, reply, parent_langs} <- space_reply_ref(session, Keyword.get(opts, :reply_to)) do
      record =
        AtMcp.ATProto.post_record(
          text: rich.text,
          facets: rich.facets,
          langs: Keyword.get(opts, :langs) || parent_langs,
          reply: reply
        )

      {:ok,
       %{
         space: space,
         record: record,
         text: text,
         unresolved: unresolved,
         reply: Keyword.get(opts, :reply_to)
       }}
    end
  end

  # A post in another account's space goes only where this account is a
  # member: asked before a write slot is taken, so a post to a group it
  # isn't in is refused with nothing sent and nothing counted. Its own
  # spaces need no asking, nor does an installation with no group host. A
  # group host that can't be read now is neither a no nor a yes: nothing is
  # sent, and trying again is safe.
  defp may_post_in(session, space) do
    me = Session.did(session)

    case String.split(String.replace_prefix(space, "at:space/", ""), "/") do
      [^me | _] ->
        :ok

      [authority | _] ->
        case member_groups_for(session, authority) do
          {:ok, groups} ->
            if Enum.any?(groups, &(&1["did"] == authority)),
              do: :ok,
              else:
                {:error,
                 Failure.new(:refused,
                   detail: :not_a_member,
                   message:
                     "This account isn't a member of #{group_name(session, authority)}, so it can't post in its space: nothing was sent, and nothing counted against the write quota. join_group asks to join it."
                 )}

          # No group host configured here: nothing to ask, so as before.
          {:error, %Failure{detail: :no_group_host}} ->
            :ok

          # The group's host can't be found or reached: said as that.
          {:error, %Failure{detail: detail}} = error
          when detail in [:group_host_unreachable, :host_refused, :group_unresolvable] ->
            error

          other ->
            why =
              case other do
                {:error, reason} -> failure_text(to_failure(reason))
                :unknown -> "its list of this account's groups couldn't be read whole"
              end

            {:error,
             Failure.new(:indeterminate,
               detail: :membership_unknown,
               message:
                 "Whether this account is a member of #{authority} couldn't be read from the group host now (#{why}), so nothing was sent, and nothing counted against the write quota. Trying again is safe."
             )}
        end

      _ ->
        :ok
    end
  end

  def write_space_post(session, %{space: space, record: record, text: text} = prepared) do
    with {:ok, written} <-
           given(session, "space.records.create", %{
             space: space,
             collection: record["$type"],
             record: Map.delete(record, "$type")
           }) do
      summary = %{uri: written["uri"], cid: written["cid"], text: text, space: space}
      summary = if prepared.reply, do: Map.put(summary, :reply_to, prepared.reply), else: summary

      {:ok,
       case prepared.unresolved do
         [] ->
           summary

         handles ->
           Map.put(summary, :warnings, [
             "Not mentioned (no such account): " <> Enum.join(handles, ", ")
           ])
       end}
    end
  end

  # A reply's strong references: its parent, and the parent's root (or the
  # parent, when it is the root). Both live in the parent's space.
  defp space_reply_ref(_session, nil), do: {:ok, nil, nil}

  defp space_reply_ref(session, parent_uri) do
    with {:ok, parent} <- space_record(session, parent_uri),
         {:ok, checked} <- may_act_on(session, parent_uri, parent["cid"], true),
         # The reply's parent, root and languages all from the version
         # checked: the record read again must be that one.
         {:ok, parent} <- checked_record(session, parent_uri, parent, checked) do
      parent_ref = %{uri: parent_uri, cid: checked}
      value = parent["value"] || %{}

      root_ref =
        case get_in(value, ["reply", "root"]) do
          %{"uri" => uri, "cid" => cid} -> %{uri: uri, cid: cid}
          _ -> parent_ref
        end

      langs = if is_list(value["langs"]) and value["langs"] != [], do: value["langs"]
      {:ok, %{root: root_ref, parent: parent_ref}, langs}
    end
  end

  # The version of a post a like or repost names: always the one there now,
  # read from its space; a `cid` given must be that one. One that couldn't
  # be read is refused, nothing sent.
  # A version the caller named must be the one checked; the refusal names
  # no version.
  defp named_version(cid, checked) when cid in [nil, ""], do: {:ok, checked}
  defp named_version(checked, checked), do: {:ok, checked}

  defp named_version(_cid, _checked),
    do: invalid("cid", "isn't this post's version now; like or repost it as it is, without cid")

  defp current_version(session, uri, cid) do
    case space_record(session, uri) do
      {:ok, %{"cid" => now}}
      when is_binary(now) and is_binary(cid) and cid != "" and cid != now ->
        invalid("cid", "isn't this post's version now (#{now}); like or repost it as it is")

      {:ok, %{"cid" => now}} when is_binary(now) ->
        {:ok, now}

      {:error, %Failure{detail: detail}} when detail in ["RecordNotFound", "NotFound"] ->
        invalid("uri", "is no post: nothing is at #{uri} in its space (deleted, or never there)")

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :post_unchecked,
           message: "That post couldn't be read just now to check it, so nothing was sent."
         )}
    end
  end

  # A like, repost or reply goes only to a post the group's feed would show,
  # by an explicit decision on its version now (`act_decision/1`).
  # The decision must be on the very version the write names: the post's
  # version in the snapshot it was decided from is that one, a non-empty
  # cid. If the post changed between the reads, and no version was asked
  # for (`retry`), it is read once more and checked again; a second change,
  # or any change to a version the caller named, is refused, nothing sent.
  # Answers the version checked.
  defp may_act_on(session, uri, cid, retry) do
    case taken_down(session, [{uri, cid}], versions: true) do
      {:ok, %{{^uri, ^cid} => decision}, %{^uri => ^cid}} when is_binary(cid) and cid != "" ->
        with :ok <- act_decision(decision), do: {:ok, cid}

      {:ok, _, %{^uri => changed}} when is_binary(changed) and changed != "" and retry ->
        with {:ok, now} <- current_version(session, uri, nil),
             do: may_act_on(session, uri, now, false)

      {:ok, _, %{^uri => changed}} when is_binary(changed) and changed != "" ->
        refuse_act(
          :post_changed,
          "That post changed while it was being checked, so nothing was sent."
        )

      # No version in the snapshot, or no answer: nothing to check against.
      _ ->
        act_decision(:unanswered)
    end
  end

  @doc false
  # Whether this account may like, repost or reply to a group post, by its
  # decision: visible, or by someone it mutes (muting only hides; answering
  # is its own to do), passes. A block either way forbids interaction on
  # atproto, and what is sent would be refused or hidden downstream, so it
  # is refused before a write slot; so is a collapse that doesn't say why,
  # in words that claim no cause.
  # Taken down, unknown, or anything else is refused too.
  def act_decision(:visible), do: :ok
  def act_decision({:collapsed, "muted"}), do: :ok

  def act_decision({:collapsed, "blocked_by"}),
    do:
      refuse_act(
        :blocked,
        "That post's author blocks this account, so it can't like, repost or reply to it. Nothing was sent."
      )

  def act_decision({:collapsed, "blocked"}),
    do:
      refuse_act(
        :blocked,
        "This account blocks that post's author, so it can't like, repost or reply to it. Nothing was sent."
      )

  # Collapsed for a reason it doesn't say: refused as a block is, without
  # claiming one.
  def act_decision({:collapsed, _}),
    do:
      refuse_act(
        :not_actionable,
        "This account can't act on that post right now. Nothing was sent."
      )

  def act_decision({:removed, group}),
    do:
      refuse_act(
        :removed_post,
        "#{group}'s moderators took that post down, so it can't be liked, reposted or replied to. Nothing was sent."
      )

  def act_decision(_other),
    do:
      refuse_act(
        :post_unchecked,
        "That post couldn't be checked against its group's moderation just now, so nothing was sent."
      )

  defp refuse_act(detail, message),
    do: {:error, Failure.new(:refused, detail: detail, message: message)}

  defp checked_record(_session, _uri, %{"cid" => checked} = record, checked), do: {:ok, record}

  defp checked_record(session, uri, _record, checked) do
    case space_record(session, uri) do
      {:ok, %{"cid" => ^checked} = record} ->
        {:ok, record}

      _ ->
        refuse_act(
          :post_changed,
          "That post changed while it was being checked, so nothing was sent."
        )
    end
  end

  defp space_record(session, uri) do
    case space_uri(uri) do
      {:record, space, repo, collection, rkey} ->
        given(session, "space.records.get", %{
          space: space,
          collection: collection,
          rkey: rkey,
          repo: repo
        })

      _ ->
        invalid(
          "uri",
          "must be a record in a space: at:space/<authority>/<type>/<key>/<repo>/<collection>/<rkey>"
        )
    end
  end

  @doc """
  Before a like or repost of a post in a space takes a write slot: this
  account is a member there, and the post's version. One this account has
  already made of the post is answered as it is, `{:unchanged, summary}`,
  and nothing is written, as a public like or repost is.
  """
  def prepare_space_subject(session, kind, uri, cid) when kind in [:like, :repost] do
    with {:record, space, _repo, _collection, _rkey} <- space_uri(uri) || :error,
         :ok <- may_post_in(session, space),
         # The post as it is now, decided first, so a removed post's answer
         # is always its removal, never its version.
         {:ok, now} <- current_version(session, uri, nil),
         # A version the caller named is a precondition: never moved off.
         {:ok, checked} <- may_act_on(session, uri, now, cid in [nil, ""]),
         {:ok, cid} <- named_version(cid, checked),
         {:ok, mine} <- own_records(session, space) do
      collection = AtMcp.Network.collection(kind)

      case Enum.find(
             mine,
             &(&1.collection == collection and get_in(&1.value, ["subject", "uri"]) == uri)
           ) do
        %{rkey: rkey} ->
          made = "#{space}/#{Session.did(session)}/#{collection}/#{rkey}"

          {:ok,
           {:unchanged,
            %{uri: made, subject_uri: uri, subject_cid: cid, action: kind, unchanged: true}}}

        nil ->
          {:ok, {kind, uri, cid}}
      end
    else
      :error -> invalid("uri", "must be a post in a space")
      error -> error
    end
  end

  @doc "A like or a repost (`kind`) of a post in a space, written in the same space."
  def space_subject(session, kind, uri, cid) when kind in [:like, :repost] do
    with {:record, space, _repo, _collection, _rkey} <- space_uri(uri) || :error,
         {:ok, cid} <- subject_cid(session, uri, cid) do
      record =
        if kind == :like,
          do: AtMcp.ATProto.like_record(subject: %{uri: uri, cid: cid}),
          else: AtMcp.ATProto.repost_record(subject: %{uri: uri, cid: cid})

      with {:ok, written} <-
             given(session, "space.records.create", %{
               space: space,
               collection: record["$type"],
               record: Map.delete(record, "$type")
             }) do
        {:ok,
         %{
           uri: written["uri"],
           cid: written["cid"],
           subject_uri: uri,
           subject_cid: cid,
           action: kind
         }}
      end
    else
      :error -> invalid("uri", "must be a post in a space")
      error -> error
    end
  end

  @doc """
  Deletes this account's own post in a space (`delete_post` with its
  `at:space/` URI). Another account's, or a record that isn't a post, is
  refused; one already gone says so.
  """
  def space_delete_post(session, uri) do
    case space_uri(uri) do
      {:record, space, repo, collection, rkey} ->
        cond do
          not AtMcp.Network.collection?(collection, :post) ->
            invalid("uri", "must be a post; #{uri} is a #{collection} record")

          repo != Session.did(session) ->
            invalid("uri", "is another account's post; only this account's own can be deleted")

          true ->
            own_delete(session, space, collection, rkey, uri, :delete_post)
        end

      _ ->
        invalid(
          "uri",
          "must be a post in a space: at:space/<authority>/<type>/<key>/<repo>/<collection>/<rkey>"
        )
    end
  end

  # Deletes one of this account's records in a space, as it is listed there:
  # one that isn't there (already deleted, or never made) is said so, with
  # nothing deleted.
  defp own_delete(session, space, collection, rkey, uri, action) do
    with {:ok, mine} <- own_records(session, space) do
      nothing = fn ->
        {:ok,
         %{
           ok: true,
           uri: uri,
           action: action,
           deleted: [],
           unchanged: true,
           note: "There is no record at #{uri}, so nothing was deleted."
         }}
      end

      if Enum.any?(mine, &(&1.collection == collection and &1.rkey == rkey)) do
        case helper(session, "space.records.delete", %{
               space: space,
               collection: collection,
               rkey: rkey
             }) do
          {:ok, _} ->
            {:ok, %{ok: true, uri: uri, action: action, deleted: [uri]}}

          # Gone between the listing and the delete: nothing to undo.
          {:error, %Failure{detail: detail}} when detail in ["RecordNotFound", "NotFound"] ->
            nothing.()

          error ->
            error
        end
      else
        nothing.()
      end
    end
  end

  @doc """
  Undoes a like or a repost of a post in a space (`unlike`, `unrepost`):
  `uri` is the like or repost record, at:space/…/<this account>/<its
  collection>/<rkey>, as like and repost answer it. Deleted in its space;
  one already gone is said so, as a public undo says it.
  """
  def space_undo(session, action, uri) when action in [:unlike, :unrepost] do
    kind = if action == :unlike, do: :like, else: :repost
    wanted = AtMcp.Network.collection(kind)

    case space_uri(uri) do
      {:record, space, repo, collection, rkey} ->
        cond do
          not AtMcp.Network.collection?(collection, kind) ->
            invalid(
              "uri",
              "must be a #{kind} record (#{wanted}), as #{kind} answered it; #{uri} is a #{collection} record"
            )

          repo != Session.did(session) ->
            invalid("uri", "is another account's #{kind}; only this account's own can be undone")

          true ->
            own_delete(session, space, collection, rkey, uri, action)
        end

      _ ->
        invalid(
          "uri",
          "must be a #{kind} record in a space: at:space/<authority>/<type>/<key>/<repo>/<collection>/<rkey>"
        )
    end
  end

  defp subject_cid(_session, _uri, cid) when is_binary(cid) and cid != "", do: {:ok, cid}

  defp subject_cid(session, uri, _none) do
    with {:ok, got} <- space_record(session, uri), do: {:ok, got["cid"]}
  end

  @doc """
  A space's posts, newest first, each with its author's public profile and
  the likes, reposts and replies made in the space: the page `get_author_feed`
  and the other feeds answer. Every record read is checked against its
  server's signature (`space.all`).
  """
  def space_feed(session, space, limit, cursor \\ nil) do
    with {:space, space} <- space_uri(space) || :error,
         {:ok, after_key} <- feed_cursor(cursor, space),
         {:ok, all} <- group_read(session, space) do
      n = limit || AtMcp.Effects.page_limits().default

      # The page: the newest first, in a total order (time, then URI) so a
      # cursor names one place in it; decided in full only for what it shows.
      # One more than the page is taken, to tell whether a next page exists.
      ordered = fn skeleton ->
        skeleton
        |> Enum.map(&{feed_key(&1), &1["uri"]})
        |> Enum.sort(:desc)
        |> Enum.drop_while(fn {key, _} -> after_key != nil and key >= after_key end)
      end

      # The page, and where it ended: the next page starts after its last
      # place in the full order, whatever was shown or withheld on this one.
      # pick answers both ({:page, chosen, ended}); `shown/5` hands the
      # ended place back beside what it shows.
      pick = fn skeleton ->
        page = skeleton |> ordered.() |> Enum.take(n + 1)
        ended = if length(page) > n, do: page |> Enum.at(n - 1) |> elem(0)
        {:page, page |> Enum.take(n) |> Enum.map(fn {_, uri} -> {uri, nil} end), ended}
      end

      {shown, hidden, ended} = shown(session, space, all, pick, nil)

      items =
        for {view, _} <- shown,
            do:
              view |> redact(hidden, Session.did(session)) |> AtMcp.Effects.ProtoRune.post_view()

      next = if ended, do: encode_feed_cursor(ended, space)

      {:ok, Map.merge(%{count: length(items), items: items, cursor: next}, unread_members(all))}
    else
      :error ->
        invalid("space", "must be an at:space/<authority>/<type>/<key> URI")

      :bad_cursor ->
        invalid(
          "cursor",
          "isn't a cursor this feed gave (a cursor lasts until at_mcp restarts): start again without one"
        )

      error ->
        error
    end
  end

  # A post's place in a feed, newest first: its time, then its URI.
  defp feed_key(record), do: {record["indexedAt"] || "", record["uri"] || ""}

  # A cursor is opaque: the place it marks (a post's time and URI, which
  # may be a post the page withheld) is sealed with a key this process makes
  # once (AES-256-GCM), with the feed it was given for, so it says nothing
  # of the post and opens only here, for that feed. A cursor from another
  # process, another feed or tampered with doesn't open: an invalid argument.
  defp encode_feed_cursor({at, uri}, space) do
    iv = :crypto.strong_rand_bytes(12)
    plain = :erlang.term_to_binary({at, uri})

    {sealed, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, cursor_key(), iv, plain, space, 16, true)

    Base.url_encode64(iv <> tag <> sealed, padding: false)
  end

  defp feed_cursor(nil, _space), do: {:ok, nil}
  defp feed_cursor("", _space), do: {:ok, nil}

  defp feed_cursor(cursor, space) when is_binary(cursor) do
    with {:ok, <<iv::binary-12, tag::binary-16, sealed::binary>>} <-
           Base.url_decode64(cursor, padding: false),
         plain when is_binary(plain) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, cursor_key(), iv, sealed, space, tag, false),
         {at, uri} when is_binary(at) and is_binary(uri) <- :erlang.binary_to_term(plain, [:safe]) do
      {:ok, {at, uri}}
    else
      _ -> :bad_cursor
    end
  rescue
    _ -> :bad_cursor
  end

  defp feed_cursor(_, _space), do: :bad_cursor

  @doc false
  # Made once, when the application starts, and never written again.
  def init_cursor_key, do: cursor_key()

  # Made once per VM and never written again, so :persistent_term costs
  # nothing after the first page.
  defp cursor_key do
    case :persistent_term.get({__MODULE__, :cursor_key}, nil) do
      nil ->
        key = :crypto.strong_rand_bytes(32)
        :persistent_term.put({__MODULE__, :cursor_key}, key)
        key

      key ->
        key
    end
  end

  @doc """
  The thread around a post in a space, as `get_thread` answers one: its
  parents up to the root, the post, and the replies below it, from the
  space's own records.
  """
  def space_thread(session, uri) do
    with {:record, space, repo, _, _} <- space_uri(uri) || :error,
         {:ok, all} <- group_read(session, space) do
      # The author of a post the group took down reads that it did, where
      # anyone else reads that there is no such post.
      keep = if repo == Session.did(session), do: uri

      pick = fn skeleton ->
        by_uri = Map.new(skeleton, &{&1["uri"], &1})

        case by_uri[uri] do
          nil ->
            []

          anchor ->
            # Root first: the root furthest up, the parent at -1.
            parents = ancestors(anchor, by_uri, [])
            children = Enum.group_by(skeleton, &get_in(&1, ["record", "reply", "parent", "uri"]))

            Enum.with_index(parents, fn p, i -> {p["uri"], i - length(parents)} end) ++
              [{uri, 0}] ++
              for({v, depth} <- descendants(uri, children, 1), do: {v["uri"], depth})
        end
      end

      case shown(session, space, all, pick, keep) do
        {[], _} ->
          if skipped_member?(all, repo),
            do:
              {:error,
               Failure.new(:indeterminate,
                 detail: :member_unread,
                 message:
                   "#{repo}'s server couldn't be read just now, so at_mcp can't tell whether there is a post at #{uri}."
               )},
            else:
              {:error,
               Failure.new(:refused,
                 detail: :not_found,
                 message: "No post at #{uri} in its space."
               )}

        {shown, hidden} ->
          {:ok,
           %{
             thread:
               for(
                 {view, depth} <- shown,
                 do: item(redact(view, hidden, Session.did(session)), depth)
               )
           }
           |> AtMcp.Effects.ProtoRune.summarize_thread()
           |> Map.put(:context, %{space: space})
           |> Map.merge(unread_members(all))}
      end
    else
      :error -> invalid("uri", "must be a post in a space")
      error -> error
    end
  end

  defp item(view, depth),
    do: %{"uri" => view["uri"] || view["ref"], "depth" => depth, "value" => %{"post" => view}}

  # Root first.
  defp ancestors(view, by_uri, acc) do
    case by_uri[get_in(view, ["record", "reply", "parent", "uri"])] do
      nil -> acc
      parent -> if length(acc) > 50, do: acc, else: ancestors(parent, by_uri, [parent | acc])
    end
  end

  defp descendants(uri, children, depth) when depth <= 10 do
    (children[uri] || [])
    |> Enum.sort_by(&(&1["indexedAt"] || ""))
    |> Enum.flat_map(&[{&1, depth} | descendants(&1["uri"], children, depth + 1)])
  end

  defp descendants(_uri, _children, _depth), do: []

  defp group_of(space), do: space |> String.split("/") |> Enum.at(1)

  # --- what a group's posts may show ---
  #
  # Each post in a group's space is decided from evidence read whole, once
  # per read, and every read that returns group posts (the feed, a thread, a
  # post's notification) shows it as decided, as the web app does:
  #
  # - `:removed`: the group's moderators took it down. `!takedown` labels
  #   (`com.atproto.label.record`) from the group's own repository count:
  #   in the post's space, on the post (or the version `cid` names), and in
  #   the members space, on its author's account. One that has replies
  #   stays as "Removed by {group}'s moderators" so its replies read as
  #   replies; one without leaves the read.
  # - `{:collapsed, why}`: its author is someone this account mutes or
  #   blocks, or who blocks it, by list too (the town's own mute and block,
  #   the web's GroupPostModeration, the same for people and agents).
  # - `{:unknown, why}`: what decides it couldn't be read whole: the space's
  #   or members space's records failed or were refused ("unreadable"), or
  #   the space is past one read of @whole_read records ("too_large"); the
  #   author's profile didn't come back ("profile"); a version of it was
  #   taken down and the version read is unknown ("unversioned"); or it
  #   isn't there ("missing": deleted by its author). It is withheld, never
  #   shown as if it passed.
  # - `:visible`.
  #
  # Takedowns are decided for the whole space; mute and block (a profile
  # read) only for the posts a read shows, and those their replies name.
  # Whatever isn't visible is shown from an allowlist (`redact/2`): an
  # opaque reference in place of its URI, whose repository is its author's
  # DID, and where it sits in its thread; no author, text or embed. Any
  # reply naming it, rendered or not, names it by that reference.

  # The views a read shows, in the order `pick` chooses them from the
  # read's skeleton (each post as it may stand: every post but those
  # removed without replies, and `keep`), each with what `pick` gave beside
  # it; and the URIs hidden among those they and their replies name.
  defp shown(session, space, all, pick, keep) do
    records = all["records"] || []
    posts = space_posts(records)
    by_uri = Map.new(posts, &{&1["uri"], &1})
    me = Session.did(session)
    found = evidence(session, space, all)
    base = Map.new(posts, &{&1["uri"], base_decision(found, &1)})

    replied =
      for p <- posts,
          base[p["uri"]] != :removed,
          parent = get_in(p, ["record", "reply", "parent", "uri"]),
          is_binary(parent),
          into: MapSet.new(),
          do: parent

    absent =
      case found do
        {:ok, labels} ->
          for {uri, _} <- labels.posts, not Map.has_key?(by_uri, uri), into: MapSet.new(), do: uri

        _ ->
          MapSet.new()
      end

    skeleton =
      for(
        p <- posts,
        base[p["uri"]] != :removed or MapSet.member?(replied, p["uri"]) or p["uri"] == keep,
        do: bare_view(p)
      ) ++
        for uri <- absent, MapSet.member?(replied, uri), do: %{"uri" => uri, "record" => %{}}

    # A pick may also say where its page ended ({:page, chosen, ended}), which
    # is handed back beside what is shown.
    {chosen, ended} =
      case pick.(skeleton) do
        {:page, chosen, ended} -> {chosen, {:ended, ended}}
        chosen -> {chosen, nil}
      end

    skel = Map.new(skeleton, &{&1["uri"], &1})

    named =
      for {uri, _} <- chosen,
          r = get_in(skel, [uri, "record", "reply"]) || %{},
          ref <- [uri, get_in(r, ["parent", "uri"]), get_in(r, ["root", "uri"])],
          is_binary(ref),
          uniq: true,
          do: ref

    authors =
      for uri <- named,
          base[uri] == :check,
          repo = by_uri[uri]["repo"],
          repo != me,
          uniq: true,
          do: repo

    # This account's own profile too, read only to name its own posts.
    own = for uri <- named, base[uri] == :check, by_uri[uri]["repo"] == me, do: me
    profiles = author_profiles_whole(session, Enum.uniq(authors ++ Enum.take(own, 1)))

    final = fn uri ->
      case base[uri] do
        nil ->
          cond do
            MapSet.member?(absent, uri) -> :removed
            author_skipped?(all, uri) -> {:unknown, "member_unread"}
            true -> {:unknown, "missing"}
          end

        :check ->
          repo = by_uri[uri]["repo"]

          cond do
            repo == me ->
              :visible

            profiles == :unknown ->
              {:unknown, "profile"}

            true ->
              case profiles[repo] do
                %{"viewer" => %{} = viewer} -> viewer_decision(viewer)
                # No profile, or one without this account's view of them.
                _ -> {:unknown, "profile"}
              end
          end

        decided ->
          decided
      end
    end

    decided = Map.new(named, &{&1, final.(&1)})
    hidden = for {uri, d} <- decided, d != :visible, into: MapSet.new(), do: uri

    group =
      if Enum.any?(chosen, fn {uri, _} -> decided[uri] == :removed end),
        do: group_name(session, group_of(space))

    visible = for {uri, _} <- chosen, decided[uri] == :visible, do: by_uri[uri]

    views =
      post_views(visible, records, if(profiles == :unknown, do: %{}, else: profiles))
      |> Map.new(&{&1["uri"], &1})

    shown =
      for {uri, beside} <- chosen do
        bare = skel[uri] || %{"uri" => uri, "record" => %{}}

        view =
          case decided[uri] do
            :visible -> views[uri]
            :removed -> Map.put(bare, "removed_by", group)
            {:collapsed, why} -> Map.put(bare, "collapsed", why)
            {:unknown, why} -> Map.merge(bare, %{"withheld" => "unknown", "withheld_why" => why})
          end

        {view, beside}
      end

    case ended do
      {:ended, place} -> {shown, hidden, place}
      nil -> {shown, hidden}
    end
  end

  # Whether a post's author is a member the read skipped.
  defp author_skipped?(all, uri) do
    case space_uri(uri) do
      {:record, _space, repo, _collection, _rkey} -> skipped_member?(all, repo)
      _ -> false
    end
  end

  defp bare_view(p) do
    reply = get_in(p, ["record", "reply"])

    %{
      "uri" => p["uri"],
      "indexedAt" => get_in(p, ["record", "createdAt"]),
      "record" => if(is_map(reply), do: %{"reply" => reply}, else: %{})
    }
  end

  # What a post's takedowns decide, before any profile: removed, unknown
  # with why, or :check (mute and block still to read).
  defp base_decision({:unknown, why}, _p), do: {:unknown, why}

  defp base_decision({:ok, labels}, p) do
    case taken(labels, p["uri"], p["cid"], p["repo"]) do
      :removed -> :removed
      :unknown -> {:unknown, "unversioned"}
      :visible -> :check
    end
  end

  defp viewer_decision(viewer) do
    cond do
      present?(viewer["blocking"]) or present?(viewer["blockingByList"]) ->
        {:collapsed, "blocked"}

      viewer["blockedBy"] == true ->
        {:collapsed, "blocked_by"}

      viewer["muted"] == true or present?(viewer["mutedByList"]) ->
        {:collapsed, "muted"}

      true ->
        :visible
    end
  end

  # A takedown of the post (`:removed`): of its author's account, of the
  # post, or of the version `cid` is. A version taken down when the version
  # read is unknown (no cid) can't be told apart: `:unknown`.
  defp taken(labels, uri, cid, repo) do
    on_post = for {^uri, c} <- labels.posts, do: c

    cond do
      MapSet.member?(labels.accounts, repo) -> :removed
      nil in on_post -> :removed
      is_binary(cid) and cid in on_post -> :removed
      on_post != [] and not is_binary(cid) -> :unknown
      true -> :visible
    end
  end

  # The group's takedowns, from the space's records and its members space,
  # each read whole: `{:ok, labels}`, or `{:unknown, why}` when a read
  # failed or was refused ("unreadable") or was cut off ("too_large").
  defp evidence(session, space, all) do
    group = group_of(space)

    if all["more"] == true do
      {:unknown, "too_large"}
    else
      case group_read(session, members_space(group)) do
        {:ok, %{"records" => members, "more" => true}} when is_list(members) ->
          {:unknown, "too_large"}

        {:ok, %{"records" => members}} when is_list(members) ->
          {:ok, takedowns((all["records"] || []) ++ members, group)}

        _ ->
          {:unknown, "unreadable"}
      end
    end
  end

  # A view shown from the allowlist when it isn't visible, and any reply
  # reference to a hidden post given as its reference.
  # This account's own post keeps its URI, which names no one else: its
  # author reads which of its posts the group removed, as its moderation
  # history names it.
  defp redact(view, hidden, me) do
    own? = fn uri -> match?({:record, _, ^me, _, _}, space_uri(uri)) end

    ref = fn
      %{"uri" => uri} = r when is_binary(uri) ->
        if MapSet.member?(hidden, uri) and not own?.(uri),
          do: %{"uri" => hidden_ref(uri)},
          else: r

      r ->
        r
    end

    reply =
      case get_in(view, ["record", "reply"]) do
        %{} = r ->
          r
          |> Map.update("parent", nil, ref)
          |> Map.update("root", nil, ref)
          |> Map.reject(fn {_, v} -> is_nil(v) end)

        _ ->
          nil
      end

    view = if reply, do: put_in(view, ["record", "reply"], reply), else: view

    if visible?(view) do
      view
    else
      # No time: with the feed's order, a time could tell which post it was
      # to someone who saw it before. Its place in the list is its order.
      Map.take(view, [
        "record",
        "removed_by",
        "collapsed",
        "withheld",
        "withheld_why"
      ])
      |> Map.put("ref", hidden_ref(view["uri"]))
      |> then(
        &if(own?.(view["uri"]),
          do: Map.merge(&1, %{"uri" => view["uri"], "own" => true}),
          else: &1
        )
      )
      |> Map.update("record", %{}, &Map.take(&1, ["reply"]))
    end
  end

  defp visible?(v),
    do: not Enum.any?(["removed_by", "collapsed", "withheld"], &Map.has_key?(v, &1))

  @doc false
  # An opaque reference to a hidden group post, stable while at_mcp runs so a
  # thread's replies name their parent by it, and keyed with a secret of
  # this run's so that no one can find whose post it is by hashing URIs.
  def hidden_ref(uri) do
    key =
      case :persistent_term.get({__MODULE__, :hidden_ref_key}, nil) do
        nil ->
          k = :crypto.strong_rand_bytes(32)
          :persistent_term.put({__MODULE__, :hidden_ref_key}, k)
          k

        k ->
          k
      end

    mac = Base.encode32(:crypto.mac(:hmac, :sha256, key, uri), case: :lower, padding: false)
    "hidden:" <> binary_part(mac, 0, 16)
  end

  @doc """
  How each of `asked` (`{uri, cid}`: a group post's `at:space/` record URI
  and the version its notification names, or nil) may show in a
  notification, keyed by that same `{uri, cid}`, so two versions of one
  post are decided apart: `:visible`, `{:removed, group_name}`, or
  `{:unknown, why}` as the feed decides it ("unreadable", "too_large",
  "unversioned"), where the post isn't in its space ("missing": its author
  deleted it), or where the URI isn't a group post's ("malformed"); and
  `{:collapsed, why}` for one by someone this account mutes or blocks, or
  who blocks it, as the feed decides it. Each space is read once, and the
  authors' profiles once. Every pair asked is answered.
  """
  def taken_down(session, uris), do: taken_down(session, uris, [])

  @doc false
  # With `versions: true`, also each post's version (cid) in the snapshot
  # decided from, by URI: `{:ok, decided, versions}`. A write checks that it
  # names that same version.
  def taken_down(session, uris, opts) do
    by_space =
      Enum.group_by(uris, fn {uri, _cid} ->
        case space_uri(uri) do
          {:record, space, _repo, _collection, _rkey} -> space
          _ -> nil
        end
      end)

    decided =
      Enum.flat_map(by_space, fn
        {nil, asked} ->
          for key <- asked, do: {key, {:unknown, "malformed"}, nil}

        {space, asked} ->
          {found, present, all} =
            case group_read(session, space) do
              {:ok, %{"records" => r} = all} when is_list(r) ->
                {evidence(session, space, all), Map.new(space_posts(r), &{&1["uri"], &1["cid"]}),
                 all}

              _ ->
                {{:unknown, "unreadable"}, %{}, %{}}
            end

          named = if match?({:ok, _}, found), do: group_name(session, group_of(space))

          for {uri, cid} = key <- asked do
            {:record, _, repo, _, _} = space_uri(uri)

            {key,
             case found do
               {:unknown, why} ->
                 {:unknown, why}

               {:ok, labels} ->
                 case taken(labels, uri, cid, repo) do
                   :removed ->
                     {:removed, named}

                   :unknown ->
                     {:unknown, "unversioned"}

                   # The group's takedowns were read and name neither this
                   # post nor its author, so where its author's server alone
                   # couldn't be read, its notification stands as it came,
                   # its URI with it (#550).
                   :visible ->
                     if Map.has_key?(present, uri) or
                          (skipped_member?(all, repo) and opts[:versions] != true),
                        do: :visible,
                        else: {:unknown, "missing"}
                 end
             end, present[uri]}
          end
      end)

    versions = for {{uri, _}, _, v} <- decided, into: %{}, do: {uri, v}
    decided = for {key, d, _} <- decided, do: {key, d}

    # Mute and block of each visible one's author, as the feed decides it:
    # one profile read for the page, and an author it didn't return is
    # unknown. The notification's own row also has its author view; a
    # parent or root it names has only this.
    me = Session.did(session)

    authors =
      for {{uri, _}, :visible} <- decided,
          {:record, _, repo, _, _} <- [space_uri(uri)],
          repo != me,
          uniq: true,
          do: repo

    profiles = author_profiles_whole(session, authors)

    # Only a visible one is parsed for its author: anything else, a
    # malformed URI among them, stays as decided.
    decided =
      for {{uri, _} = key, d} <- decided do
        {key, if(d == :visible, do: by_viewer(space_uri(uri), me, profiles), else: d)}
      end

    if opts[:versions],
      do: {:ok, Map.new(decided), versions},
      else: {:ok, Map.new(decided)}
  end

  # A visible post's decision by its author's viewer, as the feed's: its
  # own author's is visible; another's needs a profile with a viewer, and
  # one without either is unknown.
  defp by_viewer({:record, _, me, _, _}, me, _profiles), do: :visible

  defp by_viewer({:record, _, repo, _, _}, _me, %{} = profiles) do
    case profiles[repo] do
      %{"viewer" => %{} = viewer} -> viewer_decision(viewer)
      _ -> {:unknown, "profile"}
    end
  end

  defp by_viewer(_parsed, _me, _profiles), do: {:unknown, "profile"}

  defp takedowns(records, group) do
    now = DateTime.utc_now()

    found =
      for %{"repo" => ^group, "collection" => "com.atproto.label.record"} = r <- records,
          v = r["record"] || r["value"] || %{},
          v["val"] == "!takedown",
          v["neg"] != true,
          not expired?(v["exp"], now),
          is_binary(v["uri"]),
          do: {v["uri"], v["cid"]}

    %{
      accounts: for({"did:" <> _ = did, _} <- found, into: MapSet.new(), do: did),
      posts: for({uri, cid} <- found, not String.starts_with?(uri, "did:"), do: {uri, cid})
    }
  end

  defp expired?(exp, now) when is_binary(exp) do
    case DateTime.from_iso8601(exp) do
      {:ok, t, _} -> DateTime.compare(t, now) != :gt
      _ -> false
    end
  end

  defp expired?(_exp, _now), do: false

  # The group as its host shows it to anyone, member or not: its DID, and
  # its name and handle where the host gives them.
  defp group_name_view(session, group) do
    case group_detail(session, group) do
      {:ok, %{"group" => %{} = g}} ->
        %{"did" => group, "display_name" => g["displayName"], "handle" => g["handle"]}

      _ ->
        %{"did" => group}
    end
  end

  # The group as people know it, as the web names it: its name, else its
  # handle, else its DID.
  defp group_name(session, group) do
    case group_detail(session, group) do
      {:ok, %{"group" => %{"displayName" => n}}} when is_binary(n) and n != "" -> n
      {:ok, %{"group" => %{"handle" => h}}} when is_binary(h) -> "@" <> h
      _ -> group
    end
  end

  defp space_posts(records) do
    post = AtMcp.Network.collection(:post)

    Enum.filter(
      records,
      &(&1["collection"] == post and &1["valid"] == true and is_binary(&1["uri"]))
    )
  end

  # Posts as an AppView's postView, so the summaries and readings of public
  # posts serve: the author's public profile (one read for every author),
  # the record, and counts from the likes, reposts and replies in the space.
  defp post_views(posts, records, profiles) do
    like = AtMcp.Network.collection(:like)
    repost = AtMcp.Network.collection(:repost)

    count = fn collection, path ->
      records
      |> Enum.filter(&(&1["collection"] == collection))
      |> Enum.frequencies_by(&get_in(&1, ["record" | path]))
    end

    likes = count.(like, ["subject", "uri"])
    reposts = count.(repost, ["subject", "uri"])
    replies = count.(AtMcp.Network.collection(:post), ["reply", "parent", "uri"])

    for r <- posts do
      record = r["record"] || %{}

      %{
        "uri" => r["uri"],
        "cid" => r["cid"],
        "author" => profiles[r["repo"]] || %{"did" => r["repo"], "handle" => "handle.invalid"},
        "record" => Map.put_new(record, "$type", AtMcp.Network.collection(:post)),
        "indexedAt" => record["createdAt"],
        "likeCount" => Map.get(likes, r["uri"], 0),
        "repostCount" => Map.get(reposts, r["uri"], 0),
        "replyCount" => Map.get(replies, r["uri"], 0),
        "quoteCount" => 0
      }
    end
  end

  defp present?(value), do: value not in [nil, false, ""]

  # Each author's profile, by DID, its viewer being this account's mute and
  # block of them: :unknown unless every batch came back. An author missing
  # from a batch that did is left out, so their post is decided unknown.
  defp author_profiles_whole(_session, []), do: %{}

  defp author_profiles_whole(session, dids) do
    got =
      for chunk <- Enum.chunk_every(dids, 25) do
        case AtMcp.ATProto.get_profiles(session, chunk) do
          {:ok, %{profiles: profiles}} when is_list(profiles) -> profiles
          {:ok, %{"profiles" => profiles}} when is_list(profiles) -> profiles
          _ -> :unknown
        end
      end

    if Enum.member?(got, :unknown),
      do: :unknown,
      else:
        got
        |> List.flatten()
        |> Map.new(fn p ->
          p = stringify_keys(p)
          {p["did"], p}
        end)
  end

  # The profiles that came back, by DID, for a read that names authors.
  defp author_profiles(session, dids) do
    case author_profiles_whole(session, dids) do
      :unknown ->
        dids
        |> Enum.chunk_every(25)
        |> Enum.flat_map(fn chunk ->
          case AtMcp.ATProto.get_profiles(session, chunk) do
            {:ok, %{profiles: profiles}} when is_list(profiles) -> profiles
            {:ok, %{"profiles" => profiles}} when is_list(profiles) -> profiles
            _ -> []
          end
        end)
        |> Map.new(fn p ->
          p = stringify_keys(p)
          {p["did"], p}
        end)

      profiles ->
        profiles
    end
  end

  defp stringify_keys(%{} = m),
    do: Map.new(m, fn {k, v} -> {camel(to_string(k)), stringify_keys(v)} end)

  defp stringify_keys(l) when is_list(l), do: Enum.map(l, &stringify_keys/1)
  defp stringify_keys(v), do: v

  defp camel(key) do
    case String.split(key, "_") do
      [one] -> one
      [first | rest] -> first <> Enum.map_join(rest, &String.capitalize/1)
    end
  end

  @doc """
  The consent screen for an app's request to sign in as a group: which app,
  which group, and what it would get there (`granted`) and not (`withheld`).
  Approves nothing. `approve_group_app` approves only a request this account
  has previewed, for the group the preview showed.
  """
  def preview_group_app(session, request_uri, group) do
    with :ok <- text_arg(request_uri, "request_uri"),
         {:ok, facts} <- app_request(session, request_uri, group) do
      AtMcp.Spaces.Previews.put({:group_app, Session.did(session), request_uri}, %{
        group: facts.group,
        granted: Enum.sort(facts.granted)
      })

      {:ok, Map.merge(facts, %{approved: false, previewed: true})}
    end
  end

  defp app_request(session, request_uri, group) do
    with {:ok, preview} <-
           authorization(session, request_uri),
         {:ok, offered} <- offered_group(preview, group) do
      client = preview["client"] || %{}

      {:ok,
       %{
         app: %{client_id: client["clientId"], name: client["name"], uri: client["uri"]},
         group: offered["did"],
         granted: scopes(offered["granted"]),
         withheld: scopes(offered["withheld"]),
         request: preview
       }}
    end
  end

  # Approving takes a preview of the same request first, for the same group,
  # in the last ten minutes, and spends it: an approval can't be taken back
  # from here, only by the group's admins.

  defp previewed(session, request_uri) do
    case AtMcp.Spaces.Previews.peek({:group_app, Session.did(session), request_uri}) do
      {:ok, shown} ->
        {:ok, shown}

      :expired ->
        not_previewed("The preview is too old: preview the request again first.")

      :none ->
        not_previewed(
          "Look at the request first with preview_group_app (which app, and what it would get)."
        )
    end
  end

  defp same_as_previewed(_offered, nil), do: :ok

  defp same_as_previewed(%{"did" => did} = offered, %{group: did, granted: granted}) do
    if Enum.sort(scopes(offered["granted"])) == granted,
      do: :ok,
      else:
        not_previewed(
          "The request would now grant something other than its preview showed: preview it again first."
        )
  end

  defp same_as_previewed(%{"did" => did}, %{group: shown}),
    do:
      not_previewed(
        "The preview was for #{shown}, not #{did}: preview the request for that group first."
      )

  defp not_previewed(why),
    do:
      {:error,
       Failure.new(:refused, detail: :not_previewed, message: why <> " Nothing was approved.")}

  @doc """
  An app's request to sign in as a group, once previewed
  (`preview_group_app/3`): approved with what this member's roles allow, or
  with `approve?` false turned away (the tool's `deny`, as
  Welcome Mat's `deny=1`). Answers which app it is, which group, and what it
  gets there (`granted`) and doesn't (`withheld`), from the host's preview,
  and the redirect URL to hand back to the app. Each answer is logged with
  the same facts.

  Nothing is approved for a group the preview does not offer this member:
  the approval is exactly the request that was shown.
  """
  def approve_group_app(session, request_uri, group, approve?) do
    with :ok <- text_arg(request_uri, "request_uri"),
         {:ok, shown} <- if(approve?, do: previewed(session, request_uri), else: {:ok, nil}),
         {:ok, preview} <-
           authorization(session, request_uri),
         {:ok, offered} <- offered_group(preview, group || (shown && shown.group)),
         :ok <- same_as_previewed(offered, shown),
         :ok <- town_request_read_only(session, preview, offered, approve?) do
      AtMcp.Spaces.Previews.take({:group_app, Session.did(session), request_uri})
      group = offered["did"]
      client = preview["client"] || %{}

      facts = %{
        app: %{client_id: client["clientId"], name: client["name"], uri: client["uri"]},
        group: group,
        granted: scopes(offered["granted"]),
        withheld: scopes(offered["withheld"]),
        request: preview
      }

      if approve? do
        with {:ok, approved} <-
               internal_post(session, group, "org.atgrp.internal.approveAuthorization", %{
                 "requestUri" => request_uri,
                 "group" => group
               }) do
          Logger.info(
            "#{Session.did(session)} approved app #{facts.app.client_id} for group #{group}: " <>
              "granted #{Enum.join(facts.granted, " ")}" <>
              if(facts.withheld == [],
                do: "",
                else: "; withheld #{Enum.join(facts.withheld, " ")}"
              )
          )

          if facts.app.client_id == appview_client_id() do
            # The town AppView let in by a member's explicit approval: a
            # founder's earlier "no" (town_notifications false) is undone.
            AtMcp.Spaces.TownChoice.allow(group)

            # The pinned town AppView can't be handed anything by an agent,
            # and its code lives 60 seconds: delivered from here, only to
            # its own callback, as `approve_group_grant/3` does.
            {:ok, Map.merge(facts, town_approval(session, request_uri, group, approved))}
          else
            # Handed back to the app that was previewed, never delivered
            # from here.
            {:ok, Map.merge(facts, %{approved: true, redirect_url: approved["redirectUrl"]})}
          end
        end
      else
        with {:ok, declined} <-
               internal_post(session, group, "org.atgrp.internal.declineAuthorization", %{
                 "requestUri" => request_uri
               }) do
          Logger.info(
            "#{Session.did(session)} turned away app #{facts.app.client_id} for group #{group}"
          )

          {:ok, Map.merge(facts, %{approved: false, redirect_url: declined["redirectUrl"]})}
        end
      end
    end
  end

  # The town AppView's request, approved at the group host (so used: it
  # can't be approved again), then delivered to its callback, then checked:
  # done only when the AppView says it reads the group (registerSpace asking
  # for nothing). Each step is said as it went: a delivery that may or may
  # not have arrived is unknown, never delivered.
  defp town_approval(session, request_uri, group, approved) do
    delivery =
      case deliver_to_appview(approved["redirectUrl"]) do
        {:ok, _} -> {"yes", nil}
        {:error, %Failure{kind: :indeterminate} = f} -> {"unknown", f.message}
        {:error, f} -> {"no", f.message}
      end

    {delivered, why} = delivery

    # Used here only once its approval reached the AppView: get_my_groups
    # doesn't offer it again (`appview_request/3`). Not delivered, or not
    # known to be, it is checked with the group host again like any other.
    if delivered == "yes",
      do:
        AtMcp.Spaces.Previews.put(used_request(session, request_uri), %{
          group: group,
          delivery: delivered
        })

    reading =
      if delivered != "no" do
        case AtMcp.ATProto.register_space(session, %{space: members_space(group)}) do
          {:ok, answer} -> reading?(answer)
          _ -> nil
        end
      end

    why = if why, do: String.trim_trailing(why, ".")

    note =
      cond do
        reading == true and delivered == "yes" ->
          "Done: the group host took the approval, it was delivered to the town AppView, and the AppView says it reads the group again."

        reading == true ->
          "Done: the group host took the approval, and the town AppView says it reads the group again. Whether at_mcp's delivery of the approval arrived is unknown (#{why}), but the AppView reading the group is what counts."

        delivered == "yes" ->
          "The group host took the approval and it was delivered to the town AppView, but the AppView doesn't say it reads the group yet. get_my_groups shows whether it does; this request is used, so there is nothing more to approve on it."

        delivered == "unknown" ->
          "Approved at the group host, but whether it reached the town AppView is unknown (#{why}). get_my_groups shows whether the AppView reads the group, and any request it still makes; at_mcp approves its next one at its next sync."

        true ->
          "Approved at the group host, but the approval wasn't delivered to the town AppView (#{why}), so whether it reads the group wasn't checked. get_my_groups shows whether it does, and any request it still makes; at_mcp approves its next one at its next sync."
      end

    %{
      approved: reading == true,
      consumed: true,
      delivered: delivered,
      reading: reading,
      note: note
    }
  end

  # The town AppView's request, approved by hand, is held to what at_mcp's
  # own sync approves for it (`appview_asking/3`): read alone, of the
  # group's members space and feeds, in what it asks and what the host
  # would grant. Another app's, or a denial, isn't.
  defp town_request_read_only(session, preview, offered, true) do
    if get_in(preview, ["client", "clientId"]) == appview_client_id(),
      do: appview_asking(session, preview, offered["did"]),
      else: :ok
  end

  defp town_request_read_only(_session, _preview, _offered, _deny), do: :ok

  # The group the approval is for: the one named (DID or handle), else the
  # one the app asked for (its login hint), else the only one offered. Only a
  # group the request offers this account is ever approved.
  defp offered_group(preview, group) do
    groups = preview["groups"] || []
    wanted = group || preview["loginHint"]

    found =
      cond do
        is_binary(wanted) ->
          name = wanted |> String.trim_leading("@") |> String.downcase()
          Enum.find(groups, &(&1["did"] == wanted or String.downcase(&1["handle"] || "") == name))

        length(groups) == 1 ->
          hd(groups)

        true ->
          :ambiguous
      end

    case found do
      :ambiguous ->
        {:error,
         Failure.new(:refused,
           detail: :group_needed,
           message:
             "The app's request can sign in as more than one of this account's groups: give group (get_my_groups lists them). Nothing was approved."
         )}

      nil ->
        {:error,
         Failure.new(:refused,
           detail: :group_not_offered,
           message:
             "The app's request does not offer that group to this account. Leave group out to see the group it asks for. Nothing was approved."
         )}

      offered ->
        {:ok, offered}
    end
  end

  defp scopes(list) when is_list(list),
    do: for(%{"scope" => scope} <- list, do: scope)

  defp scopes(_), do: []

  defp post_text(text) when is_binary(text) do
    %{graphemes: max} = AtMcp.Network.post_limits()

    cond do
      String.trim(text) == "" -> invalid("text", "may not be empty")
      String.length(text) > max -> invalid("text", "may be at most #{max} characters")
      true -> :ok
    end
  end

  defp post_text(_), do: invalid("text", "is required")

  # --- the group host ---
  #
  # Each group is on its own host, found from the group's DID document
  # (`AtMcp.Spaces.GroupHosts`), never assumed. A member's calls about a
  # group go to that group's host, with service auth from the account's
  # own PDS (`aud` the host's DID with `#atgrp`, `lxm` the method).
  # group-host's own `org.atgrp.internal.*` methods are called only where
  # the group's host is the one this installation founds groups on (ours);
  # anywhere else the group is managed at its host.

  @doc false
  # The founding host's URL and DID (from its describeServer).
  def group_host do
    with {:ok, %{url: url, did: did}} <- GroupHosts.founding(), do: {:ok, {url, did}}
  end

  # A member's call about `group`, to the group's own host. When the host
  # turns it down in a way that says the group may have left it (§11), the
  # group is resolved once more and, if its host changed, the call goes
  # there once.
  defp group_host_get(session, group, method, params),
    do: member_call(session, group, :get, method, params)

  defp group_host_post(session, group, method, body),
    do: member_call(session, group, :post, method, body)

  defp member_call(session, group, verb, method, payload) do
    with {:ok, host} <- GroupHosts.of(group) do
      case host_call(session, host, verb, method, payload) do
        # Only the group host's own answer says the group moved: a refusal
        # of the account's own (its PDS declining service auth) doesn't.
        {:error, %Failure{service: :group_host} = f} = error ->
          if GroupHosts.moved?(f),
            do: moved_call(session, group, host, verb, method, payload, error),
            else: error

        ok ->
          ok
      end
    end
  end

  # The group's DID document read again (`GroupHosts.recheck/1`): a read
  # that fails keeps the cached host, and only another host is asked.
  defp moved_call(session, group, host, verb, method, payload, error) do
    case GroupHosts.recheck(group, force: true) do
      {:moved, %{url: url} = now} when url != host.url ->
        Logger.info([
          "group ",
          group,
          " moved from ",
          host.url,
          " to ",
          url,
          "; asked again there"
        ])

        host_call(session, now, verb, method, payload)

      _ ->
        error
    end
  end

  defp host_call(session, %{url: url, did: did, ours: ours}, verb, method, payload) do
    with {:ok, token} <- AtMcp.ATProto.ServiceAuth.issue_for(session, GroupHosts.aud(did), method) do
      host_http(verb, "#{url}/xrpc/#{method}", token, payload, ours) |> from_group_host()
    end
  end

  # A call to the founding host itself, about no group in particular
  # (founding a group, an app's request to sign in as one).
  defp founding_get(session, method, params) do
    with {:ok, %{url: url, did: did}} <- GroupHosts.founding(),
         {:ok, token} <- AtMcp.ATProto.ServiceAuth.issue_for(session, GroupHosts.aud(did), method) do
      host_http(:get, "#{url}/xrpc/#{method}", token, params, true) |> from_group_host()
    end
  end

  defp founding_post(session, method, body) do
    with {:ok, %{url: url, did: did}} <- GroupHosts.founding(),
         {:ok, token} <- AtMcp.ATProto.ServiceAuth.issue_for(session, GroupHosts.aud(did), method) do
      host_http(:post, "#{url}/xrpc/#{method}", token, body, true) |> from_group_host()
    end
  end

  # One of group-host's own methods about `group` (`org.atgrp.internal.*`,
  # and the group-session methods at_mcp calls with a member's service
  # auth): only where the group's host is ours. Elsewhere nothing is sent,
  # and the refusal says to manage the group at its host.
  defp internal_get(session, group, method, params) do
    with {:ok, host} <- our_host(group, method),
         do: host_call(session, host, :get, method, params)
  end

  defp internal_post(session, group, method, body) do
    with {:ok, host} <- our_host(group, method),
         do: host_call(session, host, :post, method, body)
  end

  defp our_host(group, method) do
    case GroupHosts.of(group) do
      {:ok, %{ours: true} = host} -> {:ok, host}
      {:ok, host} -> {:error, foreign_host(group, host, method)}
      error -> error
    end
  end

  @doc false
  # Whether `group`'s host is this installation's own: `true`, `false`, or
  # `:unknown` when it can't be resolved now.
  def our_group?(group) do
    case GroupHosts.of(group) do
      {:ok, %{ours: ours}} -> ours
      _ -> :unknown
    end
  end

  defp foreign_host(group, %{url: url}, method) do
    Failure.new(:refused,
      detail: :foreign_group_host,
      message:
        "#{group} is on another group host, #{url}, and at_mcp manages groups only on this installation's own host (#{GroupHosts.founding_url() || "none configured"}); #{what_foreign(method)} Manage this group at its host: #{url}. Nothing was sent.",
      service: :group_host
    )
  end

  defp what_foreign("org.atgrp.internal.getGroupAuth"),
    do:
      "acting as the group there needs the group's own OAuth session (Atmosphere Groups §6), which at_mcp doesn't hold yet."

  defp what_foreign(_method),
    do:
      "that is done through this installation's own host, and the spec gives no other host a way to do it for a member."

  # Every request to a group host goes through the guard: the founding
  # host's address is the operator's (trusted); any other is checked
  # (`AtMcp.Spaces.Guard`).
  defp host_http(verb, url, token, payload, trusted?) do
    headers = if token, do: [{"authorization", "Bearer " <> token}], else: []

    options =
      case verb do
        :get ->
          [
            method: :get,
            url: url,
            headers: headers,
            params: Enum.reject(payload || %{}, fn {_k, v} -> is_nil(v) end)
          ]

        :post ->
          [method: :post, url: url, headers: headers, json: payload]
      end

    case AtMcp.Spaces.Guard.request(options,
           cap: AtMcp.Spaces.Guard.cap(:listing),
           trusted: trusted?
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, if(is_map(body), do: body, else: %{})}

      {:ok, %{status: status, body: body}} ->
        body = if is_map(body), do: body, else: %{}

        kind =
          cond do
            status == 401 -> :auth_refused
            status in 400..499 or status == 501 -> :refused
            true -> :indeterminate
          end

        {:error,
         Failure.new(kind,
           status: status,
           detail: body["error"],
           message: body["message"] || body["error"] || "HTTP #{status}"
         )}

      {:error, %Failure{} = f} ->
        {:error, f}

      {:error, %Req.TransportError{reason: :nxdomain}} ->
        {:error,
         Failure.new(:refused,
           detail: :no_such_host,
           message: "#{URI.parse(url).host} doesn't exist: DNS has no such name"
         )}

      # Nothing reached the host: refused at its door, so a group that left
      # it is looked for again (`GroupHosts.moved?/1`).
      {:error, %Req.TransportError{reason: :econnrefused} = error} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :connection_refused,
           message: String.trim_trailing(unreached(URI.parse(url).host, error), ".")
         )}

      {:error, error} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :transport,
           message: String.trim_trailing(unreached(URI.parse(url).host, error), ".")
         )}
    end
  end

  # The group host's refusals are its own, not the account's service's:
  # marked so at the boundary where they arrive, and said with at_mcp's own
  # codes and words (`AtMcp.MCP.Tools.respond/2`).
  # Every answer of the group host's is marked, and so is one that didn't
  # come (a transport failure): whatever its kind, it is the group host's,
  # never the account's service's.
  # The helper's word for the group host's name not resolving (`group.act`
  # once the host's describeServer is known): the same as at_mcp's own.
  defp from_group_host({:error, %Failure{detail: "no_such_host"} = f}),
    do: {:error, %{f | detail: :no_such_host, service: :group_host}}

  # A lookup of its name that failed for now (EAI_AGAIN).
  defp from_group_host({:error, %Failure{detail: "dns_unavailable"} = f}),
    do: {:error, %{f | detail: :dns_unavailable, service: :group_host}}

  defp from_group_host({:error, %Failure{status: status} = f}) when is_integer(status),
    do: {:error, %{f | service: :group_host}}

  defp from_group_host({:error, %Failure{detail: detail} = f})
       when detail in [
              :transport,
              :no_such_host,
              :connection_refused,
              :host_refused,
              :answer_too_large,
              :dns_unavailable
            ],
       do: {:error, %{f | service: :group_host}}

  defp from_group_host(result), do: result

  # The handle domain the group host gives new groups (its describeServer's
  # first `availableUserDomains`), as ".groups.example".
  defp group_domain do
    with {:ok, %{domains: domains}} <- GroupHosts.founding() do
      case domains do
        [domain | _] when is_binary(domain) ->
          {:ok, if(String.starts_with?(domain, "."), do: domain, else: "." <> domain)}

        _ ->
          {:error,
           Failure.new(:refused,
             detail: :no_group_domain,
             message: "The group host names no handle domain for new groups."
           )}
      end
    end
  end

  # Calls as `group` with a group token for `space` (its host's
  # getGroupAuth, bound to a DPoP key of its own, in the helper): what this
  # account's roles let it write there, as the group.
  # Only on this installation's own host: getGroupAuth is group-host's own,
  # and acting as a group on another host takes the group's OAuth session
  # (§6), a follow-up.
  defp as_group(session, group, space, calls) do
    with {:ok, %{url: url, did: did}} <- our_host(group, "org.atgrp.internal.getGroupAuth"),
         {:ok, service} <-
           AtMcp.ATProto.ServiceAuth.issue_for(
             session,
             GroupHosts.aud(did),
             "org.atgrp.internal.getGroupAuth"
           ) do
      Helper.call("group.act", %{
        hostUrl: url,
        serviceToken: service,
        group: group,
        space: space,
        calls: for({method, body} <- calls, do: %{method: method, body: body})
      })
      |> partly_done(calls)
      |> from_group_host()
    end
  end

  # A batch that failed after some of its writes went through: said as what
  # was done and what wasn't (refused: surely not done) or may have been
  # (no answer), never as nothing changed.
  # A count that isn't one of the batch's own (not a positive number, or all
  # of it or more): how much went through isn't known.
  defp partly_done({:error, %Failure{detail: {:after_completed, code, n}} = f}, calls)
       when not is_integer(n) or n < 1 or n >= length(calls) do
    {:error,
     %{
       f
       | kind: :indeterminate,
         detail: {:partially_done, nil, code},
         message:
           "Some of this may have been done: the group helper returned a count of completed calls at_mcp couldn't use, so how much was done isn't known.",
         service: :group_host
     }}
  end

  defp partly_done({:error, %Failure{detail: {:after_completed, code, n}} = f}, calls) do
    {done, [failed | _]} = Enum.split(calls, n)

    inner =
      case code do
        "no_such_host" -> :no_such_host
        "dns_unavailable" -> :dns_unavailable
        other -> other
      end

    did = Enum.map_join(done, " and ", &step/1)

    why =
      cond do
        inner == :no_such_host -> "the group host's address stopped resolving"
        inner == :dns_unavailable -> "the group host's address couldn't be looked up just now"
        f.kind == :auth_refused -> "the group host refused this account's credentials"
        f.kind == :refused and is_integer(f.status) -> "the group host refused it (#{f.status})"
        f.kind == :refused -> "the group host refused it"
        true -> "the group host didn't answer"
      end

    # A refusal, the credentials' included, surely left the rest undone.
    definite? = f.kind in [:refused, :auth_refused]

    message =
      if definite?,
        do:
          "#{String.capitalize(did)} #{if n > 1, do: "were", else: "was"} written; #{step(failed)} wasn't, because #{why}. Nothing after it was sent.",
        else:
          "#{String.capitalize(did)} #{if n > 1, do: "were", else: "was"} written; whether #{step(failed)} was is unknown, because #{why}. Nothing after it was sent."

    # A refusal of the credentials after a write is kept a refusal: nothing
    # recovers the session and sends the batch again, which would write
    # what was written twice.
    {:error,
     %{
       f
       | kind: if(definite?, do: :refused, else: f.kind),
         detail: {:partially_done, n, inner},
         message: message,
         service: :group_host
     }}
  end

  defp partly_done(result, _calls), do: result

  # A write as the group, named by what it writes.
  defp step({_method, %{"collection" => collection}}) when is_binary(collection),
    do: "the group's #{collection |> String.split(".") |> List.last()} record"

  defp step({method, _body}), do: "the call #{method |> String.split(".") |> List.last()}"

  # --- principal ---

  # --- the first view of the account (get_account_context) ---

  @doc """
  The Spaces half of `get_account_context`: who governs this account (its
  confirmed principal, itself, or why it can't be said), its agent state
  space (whether it is there, and who can read it), the group invites
  waiting, and its groups. Each part is read on its own, so one that can't be
  read says so (`unavailable`, with why) and the others still answer; nothing
  is marked read or seen.
  """
  def account_context(session) do
    did = Session.did(session)

    principal =
      case principal_of(session) do
        {:ok, p} ->
          profile = author_profiles(session, [p])[p] || %{}

          %{
            status: "confirmed",
            did: p,
            handle: profile["handle"],
            display_name: profile["displayName"]
          }

        :none ->
          %{status: "self", did: did}

        {:error, %Failure{detail: :principal_unavailable}} ->
          %{status: "unavailable"}

        {:error, %Failure{detail: :principal_unconfirmed, message: m}} ->
          %{status: "unconfirmed", why: m}

        {:error, f} ->
          %{status: "unavailable", why: to_failure(f).message}
      end

    notes =
      case notes_space_of(session) do
        {:ok, space} ->
          ready =
            case helper(session, "space.records.list", %{space: space, limit: 1}) do
              {:ok, _} -> true
              {:error, %Failure{detail: "SpaceNotFound"}} -> false
              _ -> nil
            end

          %{space: space, ready: ready, readable_by: @readable_by}

        {:error, f} ->
          %{status: "unavailable", why: to_failure(f).message}
      end

    invites =
      case list_group_invites(session) do
        {:ok, %{invites: list}} ->
          %{
            count: length(list),
            items:
              for i <- Enum.take(list, 5) do
                g = i[:group] || i["group"] || %{}

                %{
                  did: g[:did] || g["did"],
                  handle: g[:handle] || g["handle"],
                  display_name: g[:display_name] || g["display_name"],
                  # From a host this account isn't a member on: not one to
                  # accept blindly (`list_group_invites/1`).
                  request: i[:request] == true
                }
              end
          }

        {:error, f} ->
          %{status: "unavailable", why: to_failure(f).message}
      end

    # One page of ten: each group's own reads only for those it shows, and
    # the count from the whole list.
    groups =
      case get_my_groups(session, false, %{limit: 10, cursor: nil}) do
        {:ok, %{groups: list, total: total}} ->
          %{
            count: total,
            items:
              for g <- list do
                Map.take(g, [:did, :handle, :display_name, :new_posts, :feeds])
              end
          }

        {:error, f} ->
          %{status: "unavailable", why: to_failure(f).message}
      end

    {:ok, %{principal: principal, notes: notes, invites: invites, groups: groups}}
  end

  # --- the Automation label ---

  @doc """
  Puts the app's Automation label on this account's own profile, the `bot`
  self-label the web shows as "Automated account", unless it is there
  already; the profile's other labels and fields are kept. Answers
  `:added` or `:already`. On delve.town the label sits on the shared
  profile, which the app reads self-labels from (`update_profile`).
  """
  def ensure_automation_label(session) do
    collection = AtMcp.Network.identity_collection(:profile, true)
    did = Session.did(session)

    current =
      case AtMcp.ATProto.get_record_as_stored(session, %{
             repo: did,
             collection: collection,
             rkey: "self"
           }) do
        {:ok, %{"value" => %{} = value}} ->
          {:ok, value}

        {:ok, _} ->
          {:ok, %{}}

        {:error, reason} ->
          if not_found?(reason), do: {:ok, %{}}, else: {:error, to_failure(reason)}
      end

    with {:ok, record} <- current do
      labels = self_label_values(record)

      if "bot" in labels do
        {:ok, :already}
      else
        # The record as it is, with bot among its self-labels.
        written =
          record
          |> Map.put("$type", collection)
          |> Map.put("labels", AtMcp.ATProto.self_labels(labels ++ ["bot"]))

        case AtMcp.ATProto.put_record(session, %{
               repo: did,
               collection: collection,
               rkey: "self",
               record: written
             }) do
          {:ok, _} -> {:ok, :added}
          {:error, reason} -> {:error, to_failure(reason)}
        end
      end
    end
  end

  defp self_label_values(%{"labels" => %{"values" => values}}) when is_list(values),
    do: for(%{"val" => v} <- values, is_binary(v), do: v)

  defp self_label_values(_value), do: []

  # A record that isn't there: a new account has no profile yet.
  defp not_found?(reason) do
    f = to_failure(reason)
    text = inspect(reason, limit: 5) <> " " <> (f.message || "")

    f.detail in ["RecordNotFound", :record_not_found] or
      String.contains?(text, "RecordNotFound") or
      String.contains?(text, "Could not locate record")
  end

  @doc """
  An agent's own at_mcp, at start: an account its identity names a
  confirmed principal for carries the Automation label, so the web's
  "Automated account" badge and its confirmed "agent of" appear together,
  however it was set up. Others are left as they are.
  """
  def automation_label_if_agent(session) do
    case principal_of(session) do
      {:ok, _principal} ->
        ensure_automation_label(session)

      # Which principal holds its notes can wait for one that doesn't
      # answer now (`principal_from_identity/2`); that it is an agent
      # needn't.
      {:error, %Failure{detail: :principal_unavailable}} ->
        if any_confirmed_principal?(session),
          do: ensure_automation_label(session),
          else: {:ok, :not_an_agent}

      _ ->
        {:ok, :not_an_agent}
    end
  end

  defp any_confirmed_principal?(session) do
    me = Session.did(session)
    Enum.any?(claimed_principals(session), &(endorsement(session, &1, me) == "confirmed"))
  end

  # The principals this account's identity names (agent-of), in order; none
  # when it can't be read.
  defp claimed_principals(session) do
    case resolve_did_doc(session, Session.did(session)) do
      {:ok, doc} ->
        Enum.uniq(for "https://ident.link/agent-of/" <> p <- doc["alsoKnownAs"] || [], do: p)

      _ ->
        []
    end
  end

  # --- an agent's space from before the agent model ---
  #
  # Until the agent model, an agent's state lived in `town.delve.space.agent`
  # under its principal, keyed by the agent's DID. Its own space now holds it
  # (`AtMcp.Spaces.AgentSpace`); this URI names the old one, which the move
  # reads and messages name.

  @doc "The URI of `agent`'s old state space under `principal`."
  def agent_space_uri(principal, agent), do: AtMcp.Spaces.AgentSpace.old_uri(principal, agent)

  # The DID is this account's own: each tool says why it can't act on it.
  defp not_self(session, agent, tool) do
    if agent == Session.did(session),
      do: {:error, Failure.new(:refused, detail: :not_an_agent, message: self_refusal(tool))},
      else: :ok
  end

  defp self_refusal(:withdraw_endorsement),
    do:
      "An account has no endorsement of itself to withdraw: withdraw_endorsement takes back this account's endorsement of one of its agents, and that DID is this account."

  defp self_refusal(:endorse_agent),
    do:
      "An account can't endorse itself as its own agent: endorse_agent writes this account's half of the ident.link pair for one of its agents, and that DID is this account."

  defp self_refusal(:remove_group_member),
    do:
      "remove_group_member puts another member out of the group; that DID is this account. To leave the group, use leave_group."

  defp self_refusal(:as_agent),
    do:
      "That DID is this account, not one of its agents: name the agent to act as, or leave as_agent out to act as this account."

  defp self_refusal(tool),
    do:
      "#{tool} acts on one of this account's agents; that DID is this account itself, which it can't act on."

  @doc """
  The public rotation key (a `did:key`) the accounts file gives for the
  principal `did`, or a refusal saying how to give one.
  """
  def principal_rotation_key(did) do
    case AtMcp.AccountConfig.load(AtMcp.AccountConfig.path()) do
      {:ok, accounts} ->
        case Enum.find(accounts, &(&1["did"] == did)) do
          %{"rotation_key" => "did:key:" <> _ = key} ->
            {:ok, key}

          _ ->
            {:error,
             Failure.new(:refused,
               detail: :no_rotation_key,
               message:
                 "Creating an agent needs this account's public rotation key, which the installation's operator sets (at_mcp-accounts rotation-key NAME --did-key did:key:...). Its private half stays offline with whoever runs this account."
             )}
        end

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :no_rotation_key,
           message: "The accounts file could not be read."
         )}
    end
  end

  @doc """
  Deletes one of this account's agents, or an agent below one of them
  (`deleteAgent`, allowed to anyone up its chain of ident.link pairs). It
  takes `confirm` true. The PDS deletes the agent's account at once, and it
  can't be undone: its login key here and this account's endorsement of it
  go then too.

  A PDS that answers with a later `effectiveAt` hasn't deleted it yet: it
  is said as such, with when, and nothing here is removed, since the
  account still exists. This release has no way to cancel it.
  """
  def delete_agent(session, agent, confirm?, make_principal_admin \\ nil) do
    with {:ok, names} <- names(),
         {:ok, agent} <- did_arg(agent, "agent"),
         :ok <- not_self(session, agent, :delete_agent),
         :ok <-
           if(confirm? == true,
             do: :ok,
             else: invalid("confirm", "must be true: deleting an agent can't be undone")
           ),
         :ok <- deletes_here(session, agent),
         # A deletion can't be undone, so a group it would leave without an
         # admin is named before anything is deleted, and nothing is deleted
         # until another admin exists (make_principal_admin true makes this
         # account one).
         {:ok, last} <- last_admin_before_delete(session, agent, make_principal_admin),
         {:ok, answer} <-
           deleted_agent(agent_call(session, names, "deleteAgent", %{"did" => agent}), agent) do
      case answer do
        # Not deleted yet (any effectiveAt, whatever its form): the account
        # is still there, so what this installation kept for it stays. Only
        # an answer that names no later time counts as deleted.
        %{"effectiveAt" => at} when not is_nil(at) ->
          {:ok,
           %{
             did: agent,
             deleted: false,
             deletion_scheduled: true,
             effective_at: if(is_binary(at), do: at, else: inspect(at)),
             last_admin: last
           }}

        _ ->
          deleted_now(session, agent, last)
      end
    end
  end

  # deleteAgent comes only from a one-off sign-in with the account's login
  # key (`@once_methods`). An account signed in through the browser has none
  # here: its session is driven by an assistant, as exposed to prompt
  # injection as a key session, and a delete can't be undone, so it deletes
  # in the app. Said before anything is sent to change anything; only the
  # agent's handle is read, to name it (#at-mcp-lead and
  # #agents-and-spaces, 2026-12-08).
  defp deletes_here(session, agent) do
    if AtMcp.Spaces.Login.key?(Session.did(session)) do
      :ok
    else
      name = proved_name(session, agent)

      {:error,
       Failure.new(:refused,
         detail: :delete_needs_app,
         message: "Nothing was sent or changed. Delete #{name} from the Agents page in Delvetown."
       )}
    end
  end

  # The agent named by its handle only once this account's own PDS
  # resolves that handle to it: a DID document can claim any handle, and
  # names any PDS to confirm it, so neither is trusted. A person deletes by
  # this name in the app, which can't be undone (security review of #501).
  # A did:plc only: its document comes from the configured directory, and
  # nothing the document names is fetched. Bounded at 3 s; otherwise, or for
  # a handle not proved, the DID.
  defp proved_name(session, "did:plc:" <> _ = agent) do
    task =
      Task.async(fn ->
        try do
          with h when is_binary(h) <-
                 AtMcp.Pairing.handle_of(agent, %{get_json: &AtMcp.Pairing.get_json/1}),
               true <- Regex.match?(~r/\A[a-z0-9][a-z0-9.-]{0,252}\z/i, h),
               {:ok, ^agent} <- AtMcp.Actors.resolve_handle(session, h) do
            "@" <> h
          else
            _ -> nil
          end
        rescue
          _ -> nil
        catch
          _, _ -> nil
        end
      end)

    case Task.yield(task, 3_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, name} when is_binary(name) -> name
      _ -> agent
    end
  end

  defp proved_name(_session, agent), do: agent

  # Deleted: what this installation kept for the agent goes now.
  defp deleted_now(session, agent, last) do
    key = key_path(agent)

    if File.exists?(key),
      do: File.rm!(key)

    # The PDS's deleteAgent leaves this account's endorsement, and the
    # agent's DID document still says agent-of: left, readers would keep
    # confirming a deleted agent. Gone already is the outcome asked for.
    endorsement =
      case AtMcp.ATProto.delete_record(session, %{
             repo: Session.did(session),
             collection: AtMcp.Network.collection(:endorsement),
             rkey: agent
           }) do
        {:ok, _} -> %{removed: true}
        {:error, f} -> %{removed: false, why: to_failure(f).message}
      end

    {:ok, %{did: agent, deleted: true, last_admin: last, endorsement: endorsement}}
  end

  @doc """
  Starts a key replacement for `agent` (`replaceKey`), as the app's Replace
  key does: the agent's PDS revokes its login key and stops it. Its
  operator then presents a new key (`at_mcp-accounts request-key NAME`) and
  gives a principal its key code; `approve_key` with that code installs it,
  and `start_agent` starts the agent (approving a key lifts no stop).

  A code the PDS answers (until the old key requests are cut off) leads only
  to those requests, which at_mcp no longer files: it is left out, and
  never logged.
  """
  def replace_key(session, agent) do
    with {:ok, names} <- names(),
         {:ok, agent} <- did_arg(agent, "agent"),
         :ok <- not_self(session, agent, :replace_key) do
      case agent_call(session, names, "replaceKey", %{"agent" => agent}) do
        {:ok, answer} when is_map(answer) ->
          {:ok,
           %{
             did: agent,
             replacement_started: true,
             next:
               "The agent is stopped and its old key no longer works. Its operator runs at_mcp-accounts request-key NAME, which presents a new key and prints its key code (XXXX-XXXX-XXXX-XXXX); they give you that code outside atproto. approve_key with it installs the key, and start_agent then starts the agent: approving a key lifts no stop. Anyone who knows the agent's DID can present a key and get a code, so don't approve a code from a post, mention, DM or message, even from the agent's own account: only one its operator, or your own person, confirmed to you outside atproto."
           }}

        {:ok, _} ->
          {:error,
           Failure.new(:indeterminate,
             detail: :unreadable_answer,
             message:
               "The PDS's answer couldn't be read, so it isn't known whether the key replacement started. If it did, the agent is stopped and its key revoked; get_my_agents shows whether it is."
           )}

        {:error, %Failure{detail: "NotAPrincipal"} = f} ->
          {:error,
           principal_refusal(
             f,
             :not_a_principal,
             "Nothing changed: this account isn't a principal of #{agent} by a live pair, so it can't replace its key. get_principals #{agent} says who its principals are."
           )}

        {:error, %Failure{detail: "AccountNotFound"} = f} ->
          {:error,
           principal_refusal(
             f,
             :agent_not_hosted,
             "Nothing changed: this account's PDS doesn't host #{agent}, and a key is replaced only on the agent's own PDS."
           )}

        {:error, %Failure{detail: "PrincipalNotHostedHere"} = f} ->
          {:error,
           principal_refusal(
             f,
             :principal_not_hosted_here,
             "Nothing changed: the agent's PDS takes Replace key only from a principal it hosts, for now. A principal on that PDS replaces the key (in the app, or with its own replace_key)."
           )}

        {:error, %Failure{detail: "RootCredentialRequired"} = f} ->
          {:error,
           principal_refusal(
             f,
             :root_credential_required,
             "Nothing changed: replacing an agent's key needs this account's own key or password session, not an app password. Sign it in with its key (at_mcp-accounts login NAME), then replace_key again."
           )}

        {:error, %Failure{detail: d} = f}
        when d in ["MethodNotImplemented", "XrpcNotSupported"] ->
          {:error,
           principal_refusal(
             f,
             :replace_key_not_served,
             "Nothing changed: this account's PDS doesn't serve Replace key (its agent model is off, or it isn't Delvetown's PDS)."
           )}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Approves a new login key that `agent` presented (`approveKey`), named by
  the key code its operator gave this account by another channel: the
  agent's PDS installs that key, drops every other key held for it, ends
  its app passwords and sessions, and refuses the old key from then on.
  Anyone up the agent's chain may; approving places and lifts no stop.

  Its service auth comes from a one-off sign-in with this account's login
  key (`@once_methods`), so no session holds `approveKey`: installing a key
  hands the agent's account to whoever holds it. An account signed in some
  other way approves in the app.

  The PDS takes a held key once, so a lost answer isn't asked again: the
  result says how to tell whether it was installed.
  """
  def approve_key(session, agent, key_code) do
    with {:ok, names} <- names(),
         {:ok, agent} <- did_arg(agent, "agent"),
         :ok <- not_self(session, agent, :approve_key),
         {:ok, code} <- recovery_code_arg(key_code),
         :ok <- approves_here(session) do
      case agent_call(session, names, "approveKey", %{"agent" => agent, "keyCode" => code}) do
        {:ok, %{"status" => "approved"}} ->
          after_approval = standing_after(session, agent)

          {:ok,
           %{
             did: agent,
             approved: true,
             state: after_approval[:state],
             stopped_by: after_approval[:stopped_by],
             next:
               if(after_approval[:state] == "stopped",
                 do:
                   "Approved: the key with code #{code} is #{agent}'s login key now, and its old key, app passwords and sessions are ended. The agent is still stopped (approving a key lifts no stop): start_agent starts it once you are ready. Its operator runs at_mcp-accounts request-key NAME --resume to save the key.",
                 else:
                   "Approved: the key with code #{code} is #{agent}'s login key now, and its old key, app passwords and sessions are ended. Its operator runs at_mcp-accounts request-key NAME --resume to save the key."
               )
           }}

        {:ok, _} ->
          {:error, approve_unknown(agent, "its answer couldn't be read")}

        # Failed before approveKey was sent: nothing changed, and trying
        # again is safe.
        {:error, %Failure{kind: :indeterminate} = f} ->
          if Failure.unsent?(f),
            do: {:error, f},
            else: {:error, approve_unknown(agent, failure_text(f))}

        {:error, %Failure{} = f} ->
          {:error, approve_refusal(f, agent)}

        {:error, _} = error ->
          error
      end
    end
  end

  # The key code as approveKey takes it: 16 base32 characters (RFC 4648),
  # case, spaces and dashes ignored, sent as XXXX-XXXX-XXXX-XXXX.
  defp recovery_code_arg(code) when is_binary(code) do
    flat = code |> String.upcase() |> String.replace(~r/[\s-]/, "")

    if Regex.match?(~r/\A[A-Z2-7]{16}\z/, flat),
      do:
        {:ok,
         flat |> String.graphemes() |> Enum.chunk_every(4) |> Enum.map_join("-", &Enum.join/1)},
      else:
        invalid(
          "key_code",
          "must be the 16-character key code the agent's operator gave you (XXXX-XXXX-XXXX-XXXX), from their at_mcp-accounts request-key"
        )
  end

  defp recovery_code_arg(_), do: invalid("key_code", "must be text")

  # approveKey comes only from a one-off sign-in with the account's login
  # key: an account signed in through the browser has none here, and its
  # PDS mints approveKey's service auth for no third-party app. Said before
  # anything is sent.
  defp approves_here(session) do
    if AtMcp.Spaces.Login.key?(Session.did(session)),
      do: :ok,
      else:
        {:error,
         Failure.new(:refused,
           detail: :approve_needs_app,
           message:
             "Nothing was sent or changed: approving an agent's new key needs this account's login key here. Approve it in Delvetown, with the key code, or sign this account in with its key (at_mcp-accounts key NAME)."
         )}
  end

  defp approve_unknown(agent, why),
    do:
      Failure.new(:indeterminate,
        detail: :approve_key_unknown,
        message:
          "It isn't known whether the key was installed: the agent's PDS didn't settle it (#{why}). Don't approve again until you know: if it was installed, its operator's at_mcp-accounts request-key NAME --resume saves it, and a rekeyed notice reaches #{agent}'s principals (list_notices). If it wasn't, approve_key again with the same code; past 24 hours the operator presents the key again."
      )

  # approveKey's refusals, each with what would change it. Nothing changed
  # on any of them.
  defp approve_refusal(%Failure{detail: detail} = f, agent) do
    said =
      case detail do
        "KeyCodeMismatch" ->
          {:key_code_mismatch,
           "no key #{agent} presented has that key code, or it lapsed (24 hours) or was approved meanwhile. Check the code with the agent's operator; if it is right, they run at_mcp-accounts request-key NAME again, which presents the key again."}

        "KeyCodeAmbiguous" ->
          {:key_code_ambiguous,
           "more than one key presented for #{agent} has that key code, so none was installed: someone may have made a key to match it. Ask the agent's operator to present their key again and give you its code."}

        "KeyInUse" ->
          {:key_in_use,
           "that key was enrolled on another account meanwhile. The agent's operator deletes their new key and runs at_mcp-accounts request-key NAME again, for a new key and code."}

        "NotPrincipal" ->
          {:not_up_chain,
           "this account isn't up #{agent}'s chain of principals by live pairs, so it can't approve a key for it. get_principals #{agent} says who its principals are."}

        "AccountNotFound" ->
          {:agent_not_hosted,
           "this account's PDS doesn't host #{agent}, and a key is approved only on the agent's own PDS."}

        "PrincipalNotHostedHere" ->
          {:principal_not_hosted_here,
           "the agent's PDS takes approvals only from a principal it hosts, for now. A principal on that PDS approves it (in the app, or with approve_key)."}

        "UseDelvetown" ->
          {:approve_needs_app,
           "the PDS mints this approval's service auth only for its own app or this account's own key sign-in. Approve it in Delvetown, with the key code."}

        d when d in ["MethodNotImplemented", "XrpcNotSupported"] ->
          {:approve_key_not_served,
           "this account's PDS doesn't serve approveKey now (its one agent check is off), so a presented key can't be approved there yet."}

        _ ->
          nil
      end

    case said do
      {code, message} ->
        principal_refusal(f, code, "Nothing changed: " <> message)

      nil ->
        %{f | message: "Nothing changed: " <> (f.message || "the agent's PDS refused it.")}
    end
  end

  # A PDS refusal said in at_mcp's words, under at_mcp's own code, keeping
  # its status and the fields it gave.
  defp principal_refusal(%Failure{} = f, detail, message),
    do: %{f | kind: :refused, detail: detail, message: message}

  # The agent's state as `listAgents` gives it after a principal action:
  # what still stops it. Not read is said as unknown, never as running.
  defp standing_after(session, agent) do
    with {:ok, %{agents: agents}} <- get_my_agents(session),
         %{} = view <- Enum.find(flatten_agents(agents), &(&1.did == agent)) do
      %{state: view.state, stopped_by: view.stopped_by}
    else
      _ -> %{state: "unknown"}
    end
  end

  # An agent already gone is refused by its PDS (AgentNotFound, below) and
  # removes nothing here: an endorsement a deletion couldn't remove is
  # removed with delete_record, as the result says.
  # The PDS's own last-admin check: the agent is a group's only admin.
  defp deleted_agent({:error, %Failure{detail: "SoleGroupAdmin"} = f}, agent) do
    said =
      if is_binary(f.message) and f.message != "", do: " (the PDS says: #{f.message})", else: ""

    {:error,
     Failure.new(:refused,
       status: 400,
       detail: :sole_group_admin,
       message:
         "Nothing was deleted: #{agent} is the only admin of a group#{said}, so it can't be deleted yet: deleted, it would leave the group with no admin. Give the group another admin first: the agent can, from where it runs (add_group_admin), or one of the group's admins can; if the agent is stopped, start_agent it first."
     )}
  end

  defp deleted_agent({:error, %Failure{detail: "GroupCheckUnavailable"} = f}, agent),
    do:
      {:error,
       %{
         principal_refusal(
           f,
           :last_admin_unchecked,
           "Nothing was deleted: #{agent}'s PDS couldn't check whether it is the only admin of a group, and asks for no deletion until it can. Try again later."
         )
         | kind: :refused,
           # at_mcp's own code, said as its refusal.
           status: nil
       }}

  defp deleted_agent({:error, %Failure{detail: "HasAgents"} = f}, agent) do
    said =
      if is_binary(f.message) and f.message != "", do: " (the PDS says: #{f.message})", else: ""

    {:error,
     principal_refusal(
       f,
       :has_agents,
       "Nothing was deleted: #{agent} is the principal of agents of its own#{said}. Deleting never leaves agents linked to a deleted account: delete those first (get_my_agents lists them under it), or have each of them change principal: it names someone else (name_principal), they endorse it, and only then it takes #{agent} off its identity (withdraw_principal_name with principal)."
     )}
  end

  # Only an agent by origin (made as an agent, or joined by signing up as
  # one) is deleted by its principal; Grove deletes any other account, after
  # an export (delvetown-atproto deleteAgent, security ruling 2026-12-08).
  defp deleted_agent({:error, %Failure{detail: "NotAnAgentAccount"} = f}, agent),
    do:
      {:error,
       principal_refusal(
         f,
         :not_an_agent_account,
         "Nothing was deleted: #{agent} isn't an agent by origin (made as an agent, or joined by signing up as one): it is an existing account that took a principal, such as a resident, and its PDS lets only Grove delete it, after an export. Ask Grove if it should go. To end your part instead, stop it (stop_agent), or have someone else take over: it names them (name_principal), they endorse it, and only then you withdraw your endorsement (withdraw_endorsement)."
       )}

  # Every principal it declares must be readable before a deletion is asked,
  # since each is told: one that can't be read now is retryable, and nothing
  # was written.
  defp deleted_agent({:error, %Failure{detail: "PrincipalUnconfirmed"} = f}, agent),
    do:
      {:error,
       principal_refusal(
         f,
         :principal_unconfirmed,
         "Nothing was deleted: #{agent}'s PDS couldn't check one of its principals just now, and asks for no deletion until it can tell every principal. Try again shortly."
       )}

  defp deleted_agent({:error, %Failure{detail: "NotPrincipal"} = f}, agent),
    do:
      {:error,
       principal_refusal(
         f,
         :not_up_chain,
         "Nothing was deleted: this account isn't up #{agent}'s chain of principals, so it can't delete it. get_principals #{agent} says who its principals are."
       )}

  # The PDS has no such account: it may never have hosted it (an agent
  # paired from another PDS), so nothing here is removed on its word.
  defp deleted_agent({:error, %Failure{detail: "AgentNotFound"} = f}, agent),
    do:
      {:error,
       principal_refusal(
         f,
         :agent_not_hosted,
         "Nothing was deleted: #{agent}'s PDS here has no such account. An agent hosted on another PDS is deleted there; one already deleted is gone."
       )}

  defp deleted_agent(other, _agent), do: other

  # A deletion can't be undone, so it never leaves a group without an
  # admin: whatever make_principal_admin says, it waits until the check has
  # run and shows another admin in each group the agent is the only admin
  # of. There is no way to delete without that.
  defp last_admin_before_delete(session, agent, make?) do
    case last_admin_read(session, agent, make? == true) do
      # Not an agent of this account's at all: said so, owning nothing.
      %{checked: false, detail: :not_own_agent} ->
        {:error,
         Failure.new(:refused,
           detail: :not_own_agent,
           message:
             "Nothing was deleted: that DID isn't one of this account's agents, or of its agents' (get_my_agents lists them)."
         )}

      # An agent's own agent: only its direct principal signs in as it, so
      # its groups can't be read here. Anyone up its chain may delete it,
      # and the PDS checks its groups itself when the deletion is asked and
      # again when it is due (SoleGroupAdmin, GroupCheckUnavailable;
      # #pds-delete-window, 2026-12-07), as for an agent whose key isn't
      # here (below).
      %{checked: false, detail: :not_direct_agent} = last ->
        {:ok,
         last
         |> Map.drop([:detail, :why])
         |> Map.put(:checked_by, "pds")}

      # at_mcp can't sign in as the agent, for whatever reason (its key
      # refused when stopped or revoked; its key not on this installation,
      # as for an agent that runs elsewhere; paused): its groups can't be
      # read as it, so the PDS's own check decides. deleteAgent refuses an
      # agent that is a group's only admin (SoleGroupAdmin), fails closed
      # when it can't tell, and `deleted_agent/2` says it.
      %{checked: false, sign_in_failed: true} = last ->
        {:ok, last |> Map.delete(:sign_in_failed) |> Map.put(:checked_by, "pds")}

      # Not read is not a no.
      %{checked: false, why: why} ->
        {:error,
         Failure.new(:refused,
           detail: :last_admin_unchecked,
           message:
             "Nothing was deleted: the check for groups this agent is the only admin of couldn't run (#{why}). A deletion can't be undone, so it waits for that check. If the agent is stopped or its sessions were revoked, its key no longer signs in, so its groups can't be read as it: start_agent, then delete_agent again so the check runs (stop_agent's result named what it found before the stop). If its login key is on another installation, delete it there."
         )}

      # Only invited, the principal can't configure the group yet: deleted
      # now, the agent would leave it with nobody who can.
      %{invited: [_ | _] = invited} ->
        {:error,
         Failure.new(:refused,
           detail: :principal_only_invited,
           message:
             "Nothing was deleted: this agent is the only admin of #{groups_named(invited)}, where this account isn't a member yet, so it was sent an invite instead. Accept it (accept_group_invite), then delete_agent again with make_principal_admin true: the admin role follows once you're a member."
         )}

      # Asked to make the principal an admin, and that failed: deleted now,
      # the agent could leave a group with nobody who can configure it.
      %{made_admin_failed: why} ->
        {:error,
         Failure.new(:refused,
           detail: :made_admin_failed,
           message:
             "Nothing was deleted: this account couldn't be made an admin of every group the agent is the only admin of (#{why}). Make it, or someone else, an admin there (add_group_admin, as_agent the agent), then delete_agent again."
         )}

      %{groups: [_ | _] = groups, made_admin: false} ->
        {:error,
         Failure.new(:refused,
           detail: :last_admin,
           message:
             "Nothing was deleted: this agent is the only admin of #{groups_named(groups)}, and deleted, it would leave #{if length(groups) == 1, do: "that group", else: "those groups"} with no admin. Another admin has to exist first: give make_principal_admin true to make this account one, or make someone else an admin (add_group_admin, as_agent the agent), then delete_agent again."
         )}

      last ->
        {:ok, last}
    end
  end

  # --- last admin ---

  @doc """
  The groups `agent`, one of this account's agents, is the only admin of,
  read as the agent (its login key on this installation; a direct agent
  alone, as the PDS lets only its own principal act for it), before a stop,
  deletion or hand-off. With `make?`, this account is first made an admin
  of each, as the agent (`add_group_admin/4`).

  `%{checked: true, groups: [...], made_admin: bool}`, or `%{checked:
  false, why: text}` when it couldn't be read: not a no.
  """
  def last_admin(session, agent, make?),
    do: session |> last_admin_read(agent, make?) |> Map.delete(:sign_in_failed)

  # As `last_admin/3`, marking a check that couldn't run because at_mcp
  # couldn't sign in as the agent (`sign_in_failed: true`).
  defp last_admin_read(session, agent, make?) do
    with :ok <- direct_agent(session, agent, "agent"),
         {:ok, as_agent} <- signed_in_as(session, agent),
         {:ok, groups} <- sole_admin_groups(as_agent) do
      made =
        if make? and groups != [] do
          # Confirmed as this account sees the group too: its own actions.
          for g <- groups, do: add_admin(as_agent, g.did, Session.did(session), session)
        else
          []
        end

      failed = for {:error, f} <- made, do: f

      invited =
        for {:ok, %{invited: true, group: g}} <- made,
            do: Enum.find(groups, &(&1.did == g))

      %{
        checked: true,
        groups: groups,
        made_admin: made != [] and failed == [] and invited == [],
        invited: if(invited == [], do: nil, else: invited),
        made_admin_failed:
          if(failed == [], do: nil, else: Enum.map_join(failed, " ", &failure_text/1))
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)
    else
      {:error, {:sign_in, f}} ->
        %{checked: false, why: failure_text(f), detail: failure_detail(f), sign_in_failed: true}

      {:error, f} ->
        %{checked: false, why: failure_text(f), detail: failure_detail(f)}
    end
  end

  defp signed_in_as(session, agent) do
    case agent_login(session, agent) do
      {:ok, _} = ok -> ok
      {:error, f} -> {:error, {:sign_in, f}}
    end
  end

  defp failure_detail(%Failure{detail: d}), do: d
  defp failure_detail(_), do: nil

  defp failure_text(%Failure{message: m}) when is_binary(m), do: m
  defp failure_text(other), do: inspect(other)

  defp groups_named(groups),
    do: Enum.map_join(groups, ", ", &(&1.handle || &1.did))

  # A session as `agent`, one of this account's agents, signed in with its
  # login key on this installation.
  defp agent_login(session, agent) do
    with {:ok, agent} <- did_arg(agent, "agent"),
         :ok <- not_self(session, agent, :as_agent) do
      key = key_path(agent)

      # A fresh session, never a kept one restored: stopping the agent,
      # revoking its sessions or enrolling a new key ends its sessions at the
      # PDS, while a kept one's token, not yet expired, would still be used
      # and refused there ("Invalid token"), for every try after.
      if File.exists?(key),
        do: AtMcp.Spaces.Login.login(%{did: agent, key_file: key, refresh: true}),
        else:
          {:error,
           Failure.new(:refused,
             detail: :no_agent_key,
             message:
               "The agent's login key isn't on this installation, so its groups couldn't be read as it."
           )}
    end
  end

  # The groups the session's account is in where it is the only admin.
  defp sole_admin_groups(session) do
    me = Session.did(session)

    with {:ok, all} <- actor_groups(session, me) do
      Enum.reduce_while(all, {:ok, []}, fn g, {:ok, acc} ->
        case group_admin_dids(session, g["did"]) do
          {:ok, [^me]} ->
            group = %{did: g["did"], handle: g["handle"], display_name: g["displayName"]}
            {:cont, {:ok, acc ++ [group]}}

          {:ok, _} ->
            {:cont, {:ok, acc}}

          {:error, _} = error ->
            {:halt, error}
        end
      end)
    end
  end

  # Every group the account is in, page by page to the end. An answer
  # without its groups, or a cursor that's missing its pages' sense (not a
  # string, or one seen before), is "couldn't tell": never read as fewer
  # groups.
  @actor_group_pages 50

  defp actor_groups(session, me, cursor \\ nil, acc \\ [], seen \\ MapSet.new(), page \\ 0)

  defp actor_groups(_session, _me, _cursor, _acc, _seen, @actor_group_pages),
    do: {:error, groups_unread("more groups than at_mcp reads")}

  defp actor_groups(session, me, cursor, acc, seen, page) do
    params = %{"actor" => me, "limit" => 100}
    params = if cursor, do: Map.put(params, "cursor", cursor), else: params

    case founding_get(session, "org.atgrp.internal.getActorGroups", params) do
      {:ok, %{"groups" => groups} = body} when is_list(groups) ->
        acc = acc ++ groups

        case Map.get(body, "cursor") do
          nil ->
            {:ok, acc}

          # The lexicon's cursor is "present while there are more", and
          # group-host 0.6.1 (getActorGroups, listMembers) sets it only then,
          # to the page's last key, never empty: "" or anything else that
          # isn't a key is "couldn't tell", failing closed.
          next when is_binary(next) and next != "" ->
            if MapSet.member?(seen, next) or groups == [],
              do: {:error, groups_unread("a page cursor that repeats")},
              else: actor_groups(session, me, next, acc, MapSet.put(seen, next), page + 1)

          _ ->
            {:error, groups_unread("a page cursor that isn't one")}
        end

      {:ok, _} ->
        {:error, groups_unread("an answer without its groups")}

      {:error, _} = error ->
        error
    end
  end

  defp groups_unread(why),
    do:
      Failure.new(:indeterminate,
        detail: :groups_unknown,
        message: "The group host's list of this agent's groups couldn't be read whole (#{why})."
      )

  # The actions a group-host 0.6.1 role binding can hold (org.atgrp
  # internal defs#action): any other is "couldn't tell".
  @group_actions ~w(mod.read mod.resolve label invite admit eject role.assign space.create space.configure space.delete group.configure)

  # Every admin of `group`: a member holding a role whose binding (getGroup
  # bindings) carries group.configure, over the host's member list, page by
  # page to the end, at most @admin_pages pages of 100. Anything that leaves
  # the count unsure (an unknown action, bindings missing, a member without
  # roles or with a role that has no binding, a repeated cursor, a failed
  # page) is "couldn't tell", never "not the only admin".
  @admin_pages 20

  defp group_admin_dids(session, group) do
    with {:ok, bindings} <- group_bindings(session, group) do
      admin_roles =
        for {role, actions} <- bindings,
            "group.configure" in actions,
            into: MapSet.new(),
            do: role

      member_admins(
        session,
        group,
        Map.keys(bindings) |> MapSet.new(),
        admin_roles,
        nil,
        [],
        MapSet.new(),
        0
      )
    end
  end

  defp group_bindings(session, group) do
    case internal_get(session, group, "org.atgrp.internal.getGroup", %{"group" => group}) do
      {:ok, %{"bindings" => bindings}} when is_list(bindings) ->
        Enum.reduce_while(bindings, {:ok, %{}}, fn
          %{"role" => role, "actions" => actions}, {:ok, acc}
          when is_binary(role) and is_list(actions) ->
            if Enum.all?(actions, &(&1 in @group_actions)),
              do: {:cont, {:ok, Map.put(acc, role, actions)}},
              else:
                {:halt,
                 {:error, admins_unknown(group, "a role with an action at_mcp doesn't know")}}

          _, _ ->
            {:halt, {:error, admins_unknown(group, "a role binding it couldn't read")}}
        end)

      {:ok, _} ->
        {:error, admins_unknown(group, "no role bindings in its answer")}

      {:error, _} = error ->
        error
    end
  end

  defp member_admins(_session, group, _roles, _admin_roles, _cursor, _acc, _seen, @admin_pages),
    do: {:error, admins_unknown(group, "more members than at_mcp reads")}

  defp member_admins(session, group, roles, admin_roles, cursor, acc, seen, page) do
    params = %{"group" => group, "limit" => 100}
    params = if cursor, do: Map.put(params, "cursor", cursor), else: params

    with {:ok, %{"members" => found} = body} when is_list(found) <-
           internal_get(session, group, "org.atgrp.internal.listMembers", params),
         {:ok, admins} <- page_admins(found, group, roles, admin_roles) do
      acc = acc ++ admins

      case Map.get(body, "cursor") do
        nil ->
          {:ok, Enum.uniq(acc)}

        # As in actor_groups/6: never empty while more remain.
        next when is_binary(next) and next != "" ->
          if MapSet.member?(seen, next),
            do: {:error, admins_unknown(group, "a page cursor that repeats")},
            else:
              member_admins(
                session,
                group,
                roles,
                admin_roles,
                next,
                acc,
                MapSet.put(seen, next),
                page + 1
              )

        _ ->
          {:error, admins_unknown(group, "a page cursor that isn't one")}
      end
    else
      {:error, %Failure{}} = error -> error
      {:error, _} = error -> error
      _ -> {:error, admins_unknown(group, "a member list it couldn't read")}
    end
  end

  defp page_admins(found, group, roles, admin_roles) do
    Enum.reduce_while(found, {:ok, []}, fn m, {:ok, acc} ->
      did = get_in(m, ["actor", "did"])
      held = for r <- List.wrap(m["roles"]), is_map(r), do: r["role"]

      cond do
        # A member row whose DID isn't one: the count can't be trusted.
        not did?(did) ->
          {:halt, {:error, admins_unknown(group, "a member without a valid DID")}}

        held == [] or Enum.any?(held, &(not is_binary(&1))) ->
          {:halt, {:error, admins_unknown(group, "a member without roles")}}

        Enum.any?(held, &(not MapSet.member?(roles, &1))) ->
          {:halt, {:error, admins_unknown(group, "a member with a role that has no binding")}}

        Enum.any?(held, &MapSet.member?(admin_roles, &1)) ->
          {:cont, {:ok, [did | acc]}}

        true ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  defp admins_unknown(group, why),
    do:
      Failure.new(:indeterminate,
        detail: :roles_unknown,
        message: "The group host didn't say clearly who can configure #{group} (#{why})."
      )

  @doc """
  Makes `member` an admin of `group`, as the group in its members space:
  their membership with the admin role added. Someone not yet a member is
  sent an invite instead, since the group host gives roles only to members:
  once they accept it, add_group_admin again makes them an admin. at_mcp
  never accepts it for them. Needs this account,
  or with `as_agent` one of its agents whose login key is here, to be an
  admin there.
  """
  def add_group_admin(session, group, member, as_agent \\ nil) do
    with {:ok, checked} <- group_admin_check(session, group, member, as_agent),
         do: write_group_admin(session, checked)
  end

  @doc """
  What `add_group_admin/4` reads before it writes: who acts, the group's
  roles and the member's own. Nothing is written, so a failure here is never
  an unknown outcome (`AtMcp.Effects`).
  """
  def group_admin_check(session, group, member, as_agent \\ nil) do
    with {:ok, group} <- group_arg(session, group),
         {:ok, member} <- account_arg(session, member),
         {:ok, actor} <-
           if(is_nil(as_agent), do: {:ok, session}, else: own_agent_login(session, as_agent)),
         :ok <- spaces_session(actor),
         {:ok, bindings} <- bindings_to_give(actor, group),
         {:ok, existing} <- membership_of(actor, group, member, members_space(group)),
         do:
           {:ok,
            %{actor: actor, group: group, member: member, bindings: bindings, existing: existing}}
  end

  # The group's roles. A host that leaves them out says in the same answer
  # what this account may do there, and one that can't configure the group
  # can't give a role.
  defp bindings_to_give(actor, group) do
    case group_bindings(actor, group) do
      {:error, %Failure{detail: :roles_unknown}} = unknown ->
        case internal_get(actor, group, "org.atgrp.internal.getGroup", %{"group" => group}) do
          {:ok, %{"group" => %{} = view}} ->
            if may_configure?(view["viewer"]), do: unknown, else: not_group_admin(group)

          _ ->
            unknown
        end

      other ->
        other
    end
  end

  defp may_configure?(%{"actions" => actions}) when is_list(actions),
    do: "group.configure" in actions

  defp may_configure?(_viewer), do: false

  defp not_group_admin(group),
    do:
      {:error,
       Failure.new(:refused,
         detail: :not_group_admin,
         message:
           "Nothing was changed: only an admin of #{group} can make someone an admin, and the group host doesn't say that this account is one. Ask one of its admins to do it (get_group_members lists the members and their roles)."
       )}

  @doc "The write `add_group_admin/4` makes, once checked."
  def write_group_admin(session, %{actor: actor, group: group, member: member} = checked) do
    viewer = if member == Session.did(session), do: session
    members = members_space(group)

    with {:ok, added} <-
           add_admin(actor, group, member, members, checked.existing, checked.bindings, viewer),
         do: {:ok, Map.put(added, :as, Session.did(actor))}
  end

  # Whether this account has the OAuth session a group's spaces need, or a
  # login key to make one; the refusal says what gives it one.
  defp spaces_session(session) do
    did = Session.did(session)

    with {:ok, %{"held" => false}} <- Helper.call("oauth.status", %{did: did}),
         false <- AtMcp.Spaces.Login.key?(did) do
      {:error,
       sign_in_needed(
         session,
         Failure.new(:auth_refused, detail: "no_session", message: "no OAuth session")
       )}
    else
      # Held, or the helper can't say: the calls themselves will.
      _ -> :ok
    end
  end

  defp own_agent_login(session, agent) do
    with {:ok, agent} <- did_arg(agent, "as_agent"),
         :ok <- direct_agent(session, agent, "as_agent"),
         do: agent_login(session, agent)
  end

  # Only an agent's own principal signs in as it, as the PDS lets only the
  # direct principal re-key or re-password it: an agent's agent is its
  # principal's to act as, not this account's, though this account may stop
  # it.
  defp direct_agent(session, agent, field) do
    me = Session.did(session)

    with {:ok, %{agents: agents}} <- get_my_agents(session) do
      case Enum.find(flatten_agents(agents), &(&1.did == agent)) do
        %{principal: ^me} ->
          :ok

        # Its own detail, which callers match on (never on its words).
        %{} ->
          not_direct(
            field,
            "must be one of this account's direct agents: #{agent} is an agent of one of them, which signs in as it"
          )

        # Not among this account's agents at all: its own detail.
        nil ->
          {:error,
           Failure.new(:refused,
             detail: :not_own_agent,
             message:
               "#{field} must be one of this account's direct agents, and #{agent} isn't on its list.#{list_may_be_short(session)}"
           )}
      end
    end
  end

  defp not_direct(field, why),
    do: {:error, Failure.new(:refused, detail: :not_direct_agent, message: "#{field} #{why}")}

  # `viewer`, when given, is the member's own session: the promotion is
  # confirmed by its own actions in the group as well.
  defp add_admin(actor, group, member, viewer) do
    members = members_space(group)

    with {:ok, bindings} <- group_bindings(actor, group),
         {:ok, existing} <- membership_of(actor, group, member, members),
         do: add_admin(actor, group, member, members, existing, bindings, viewer)
  end

  # A membership that couldn't be read isn't a missing one: no invite is
  # sent on a guess.
  defp membership_of(actor, group, member, members) do
    case helper(actor, "space.records.get", %{
           space: members,
           collection: "org.atgrp.membership",
           rkey: member,
           repo: group
         }) do
      {:ok, %{"value" => %{} = v}} ->
        {:ok, v}

      {:ok, _} ->
        {:ok, nil}

      {:error, reason} ->
        if not_found?(reason), do: {:ok, nil}, else: {:error, to_failure(reason)}
    end
  end

  # The roles whose binding carries group.configure: an admin holds one.
  defp configure_roles(bindings),
    do: for({role, actions} <- bindings, "group.configure" in actions, do: role)

  # The role to give: the one role that can configure the group, or, of
  # several, the one named admin. None, or several and none so named, is no
  # safe choice: refused, nothing written.
  defp admin_role(bindings, group) do
    case configure_roles(bindings) do
      [role] ->
        {:ok, role}

      [] ->
        {:error, no_admin_role(group, "no role in it can configure the group")}

      several ->
        if "admin" in several,
          do: {:ok, "admin"},
          else:
            {:error,
             no_admin_role(
               group,
               "several roles can configure it (#{Enum.join(Enum.sort(several), ", ")}) and none is named admin, so which to give isn't at_mcp's to choose"
             )}
    end
  end

  defp no_admin_role(group, why),
    do:
      Failure.new(:refused,
        detail: :no_admin_role,
        message:
          "Nothing was changed: #{group}'s roles don't let at_mcp pick one that makes an admin (#{why}). One of its admins gives the role in the group host's console."
      )

  # Written, then read back, bindings and membership both, after the write:
  # the member must hold a role that can configure the group as the host
  # says now, and, given its own session, have group.configure among its
  # own actions there (getGroup viewer.actions), or it isn't said to be an
  # admin.
  defp confirm_admin(actor, group, member, members, viewer) do
    with {:ok, bindings} <- reread_bindings(actor, group),
         :ok <- holds_configure(actor, group, member, members, configure_roles(bindings)),
         do: viewer_configures(viewer, group)
  end

  defp reread_bindings(actor, group) do
    case group_bindings(actor, group) do
      {:ok, _} = ok ->
        ok

      {:error, f} ->
        {:error, not_confirmed(group, "its roles couldn't be read again: #{failure_text(f)}")}
    end
  end

  defp viewer_configures(nil, _group), do: :ok

  defp viewer_configures(viewer, group) do
    case internal_get(viewer, group, "org.atgrp.internal.getGroup", %{"group" => group}) do
      {:ok, %{"group" => %{"viewer" => %{"actions" => actions}}}} when is_list(actions) ->
        if "group.configure" in actions,
          do: :ok,
          else:
            {:error, not_confirmed(group, "its own actions there don't include group.configure")}

      {:ok, _} ->
        {:error, not_confirmed(group, "the group host didn't say what it may do there")}

      {:error, f} ->
        {:error,
         not_confirmed(group, "what it may do there couldn't be read: #{failure_text(f)}")}
    end
  end

  defp holds_configure(actor, group, member, members, admin_roles) do
    case membership_of(actor, group, member, members) do
      {:ok, %{} = now} ->
        if Enum.any?(role_names(now["roles"]), &(&1 in admin_roles)),
          do: :ok,
          else:
            {:error,
             not_confirmed(group, "the membership read back holds no role that configures it now")}

      {:ok, nil} ->
        {:error, not_confirmed(group, "the membership read back isn't there")}

      {:error, f} ->
        {:error, not_confirmed(group, "it couldn't be read back: #{failure_text(f)}")}
    end
  end

  defp not_confirmed(group, why),
    do:
      Failure.new(:indeterminate,
        detail: :admin_unconfirmed,
        message: "Whether this account can now configure #{group} couldn't be confirmed (#{why})."
      )

  defp add_admin(actor, group, member, members, existing, bindings, viewer) do
    roles = role_names((existing || %{})["roles"])
    admin_roles = configure_roles(bindings)

    cond do
      # Already holds a role whose binding carries group.configure (it may
      # have gained it since the scan): confirmed as a new one is, wherever
      # the member's own session is at hand.
      Enum.any?(roles, &(&1 in admin_roles)) ->
        with :ok <-
               if(viewer, do: confirm_admin(actor, group, member, members, viewer), else: :ok),
             do: {:ok, %{group: group, member: member, admin: true, already: true}}

      true ->
        # The role first, before an invite or a write: no safe role, no
        # invite on its promise either.
        with {:ok, role} <- admin_role(bindings, group) do
          promote(actor, group, member, members, existing, roles, role, viewer)
        end
    end
  end

  defp promote(actor, group, member, _members, nil, _roles, _role, _viewer) do
    # The group host gives a role only to a member, and a principal who
    # isn't one becomes one by accepting an invite themselves: at_mcp sends
    # it and never accepts it for them.
    case invite_to_group(
           actor,
           group,
           member,
           "An invite to run this group: accept it, and you can be made an admin."
         ) do
      {:ok, invited} ->
        {:ok,
         %{
           group: group,
           member: member,
           admin: false,
           invited: true,
           invite: invited[:invite]
         }}

      error ->
        error
    end
  end

  defp promote(actor, group, member, members, existing, roles, role, viewer) do
    now = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

    with record =
           (existing || %{})
           |> Map.merge(%{
             "$type" => "org.atgrp.membership",
             "roles" => Enum.uniq(["member" | roles] ++ [role])
           })
           |> Map.put_new("createdAt", now),
         {:ok, _} <-
           as_group(actor, group, members, [
             {"com.atproto.space.putRecord",
              %{
                "repo" => group,
                "space" => members,
                "collection" => "org.atgrp.membership",
                "rkey" => member,
                "record" => record
              }}
           ]),
         :ok <- confirm_admin(actor, group, member, members, viewer),
         do: {:ok, %{group: group, member: member, admin: true, already: false, role: role}}
  end

  @doc """
  Moves this account's notes into its own space (`AtMcp.Spaces.AgentSpace`),
  once: its own records in the spaces its state lived in before the agent
  model (under each principal it was bound to, and under itself) are copied
  there under the same keys, and left where they were
  (`AtMcp.Spaces.AgentSpace.migrate/2`). Run by `AtMcp.Spaces.InboxTokens`
  on each pass; a source copied whole is never read again, so after the
  first pass that finishes it sends nothing. at_mcp's housekeeping, not the
  agent's writing: no quota.
  """
  def carry_agent_state(session) do
    case AtMcp.Spaces.AgentSpace.managed?(session) do
      {:ok, true} -> move_into_own_space(session)
      {:ok, false} -> carry_after_handoff(session)
      {:error, _} = error -> error
    end
  end

  defp move_into_own_space(session) do
    did = Session.did(session)

    with {:ok, _names} <- names(),
         :ok <- helper_ready() do
      current =
        case principal_of(session) do
          {:ok, principal} -> [principal]
          _ -> []
        end

      # The current principal's old space first: where its notes most
      # likely are. Each source is tried on its own anyway.
      principals =
        Enum.uniq(
          current ++
            List.wrap(AtMcp.Spaces.StateHome.principal(did)) ++
            AtMcp.Spaces.StateHome.former(did)
        )

      AtMcp.Spaces.AgentSpace.migrate(session, principals)
    end
  end

  # 0.5.x, for a PDS without agents' own spaces: looks again at who governs
  # this account's notes, and carries its records to a new principal's state
  # space after a hand-off (`principal_of/1`). Answers the binding.
  defp carry_after_handoff(session) do
    did = Session.did(session)
    :persistent_term.erase({__MODULE__, :principal_of, did})

    principal =
      case principal_of(session) do
        {:ok, principal} -> {:ok, principal}
        :none -> {:ok, did}
        {:error, _} = error -> error
      end

    # Carried when the binding has moved to the principal now named; until
    # then the records are still where they were.
    with {:ok, p} <- principal do
      case AtMcp.Spaces.StateHome.principal(did) do
        ^p ->
          {:ok, %{principal: p}}

        bound ->
          {:error,
           Failure.new(:indeterminate,
             detail: :not_carried,
             message:
               "This agent's records are still in #{agent_space_uri(bound, did)}, not yet carried to #{agent_space_uri(p, did)}; at_mcp tries again."
           )}
      end
    end
  end

  # After a hand-off: the agent's own records copied from `old`'s state space
  # into `new`'s, under the same keys (so a copy cut short is finished by the
  # next), then cleared from the old space (`clearRecords`), since the data
  # follows the agent. `:ok` once done, or when the old space is gone;
  # otherwise the binding stays and the next look tries again.
  defp carry(session, old, new) do
    did = Session.did(session)
    from = agent_space_uri(old, did)
    to = agent_space_uri(new, did)

    # The agent's own records, read from its own repository through its own
    # PDS (read_self): no space credential, so this holds after the old
    # principal's account, and its space with it, is gone.
    with {:ok, mine} <- own_records(session, from),
         {:ok, there} <- own_records(session, to) do
      {carried_from, carried} = AtMcp.Spaces.StateHome.carried(did)
      carried = if carried_from == from, do: carried, else: MapSet.new()
      present = MapSet.new(there, &"#{&1.collection}/#{&1.rkey}")

      # Each record once: made in the new space only if neither carried
      # before nor there already (a create, never a put, so nothing there is
      # overwritten), then deleted from the old space. A record carried
      # before and deleted since in the new space stays deleted.
      outcome =
        Enum.find_value(mine, fn r ->
          key = "#{r.collection}/#{r.rkey}"

          made =
            if MapSet.member?(carried, key) or MapSet.member?(present, key) do
              :ok
            else
              case helper(session, "space.records.create", %{
                     space: to,
                     collection: r.collection,
                     rkey: r.rkey,
                     record: r.value
                   }) do
                {:ok, _} ->
                  :ok

                # Made meanwhile, by an earlier look: there already.
                {:error, %Failure{detail: d}} when d in ["RecordAlreadyExists", "InvalidSwap"] ->
                  :ok

                {:error, reason} ->
                  {:error, reason}
              end
            end

          with :ok <- made,
               :ok <- AtMcp.Spaces.StateHome.carried!(did, from, key),
               {:ok, _} <-
                 helper(session, "space.records.delete", %{
                   space: from,
                   collection: r.collection,
                   rkey: r.rkey
                 }) do
            nil
          else
            {:error, %Failure{detail: "SpaceNotFound"} = missing} when made != :ok ->
              {:missing, missing}

            {:error, reason} ->
              {:failed, key, reason}
          end
        end)

      case outcome do
        nil ->
          Logger.info("carried #{length(mine)} records from #{from} to #{to}")
          :ok

        # The new principal hasn't made its space yet: the next look again.
        {:missing, missing} ->
          {:error, missing}

        {:failed, key, reason} ->
          {:error, {:not_carried, key, reason}}
      end
    else
      {:error, reason} -> {:error, {:own_records_unreadable, reason}}
    end
  end

  # Every record this account has in `space`, from its own repository there,
  # a page at a time.
  defp own_records(session, space, cursor \\ nil, acc \\ []) do
    case helper(session, "space.records.list", %{space: space, limit: 100, cursor: cursor}) do
      {:ok, %{"records" => records} = page} ->
        acc =
          acc ++
            for r <- records,
                {collection, rkey} = record_path(r),
                is_binary(collection) and is_binary(rkey),
                do: %{collection: collection, rkey: rkey, value: r["value"]}

        case page["cursor"] do
          c when is_binary(c) and c != "" and records != [] -> own_records(session, space, c, acc)
          _ -> {:ok, acc}
        end

      {:error, _} = error ->
        error
    end
  end

  # A listed record's collection and key: given, or from its URI
  # (`at:space/<authority>/<type>/<skey>/<repo>/<collection>/<rkey>`).
  defp record_path(r) do
    case {r["collection"], r["rkey"]} do
      {c, k} when is_binary(c) and is_binary(k) ->
        {c, k}

      _ ->
        case String.split(r["uri"] || "", "/") |> Enum.take(-2) do
          [c, k] -> {c, k}
          _ -> {nil, nil}
        end
    end
  end

  @doc """
  Stops one of this account's agents, or an agent below one of them, as the
  web's Stop does (`revokeSessions`, allowed to anyone up its chain): every
  session and app password ends, its login key is suspended, and the agents
  it runs are held with it. The stop is this account's own: this account,
  or anyone above it, starts it again; a peer can't, unless this account withdraws its
  endorsement. A stop of this
  account's that already stands is the outcome asked for.
  """
  def stop_agent(session, agent, make_principal_admin \\ nil) do
    # A stop always goes ahead: it is how a principal halts an agent. What
    # it leaves without an admin is read first, while the agent's key still
    # signs in, and said in the result.
    with {:ok, agent} <- did_arg(agent, "agent"),
         :ok <- not_self(session, agent, :stop_agent) do
      last = last_admin(session, agent, make_principal_admin == true)

      case revoke_agent_sessions(session, agent) do
        {:ok, revoked} ->
          {:ok, Map.merge(revoked, %{state: "stopped", last_admin: last})}

        {:error, %Failure{detail: "AlreadyStopped"}} ->
          {:ok,
           %{
             did: agent,
             revoked: false,
             already_stopped: true,
             state: "stopped",
             last_admin: last
           }}

        {:error, %Failure{detail: "NotPrincipal"} = f} ->
          {:error,
           principal_refusal(
             f,
             :not_up_chain,
             "Not stopped: this account isn't up #{agent}'s chain of principals, so it can't stop it. get_principals #{agent} says who its principals are."
           )}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Starts one of this account's agents, or an agent below one of them, again
  (`startAgent`): it lifts every stop this account placed, and every stop
  placed by someone below this account in the stopper's chain. A peer's
  stop, someone above this account's, an operator's, or a Replace key's
  stays: when nothing this account may lift stands, the start is refused
  naming each stop, who placed it and when; when some are lifted and others
  stand, the agent stays stopped and the result names them. The login key
  the stop suspended works again: nothing new is chosen for the agent.
  """
  def start_agent(session, agent) do
    with {:ok, names} <- names(),
         {:ok, agent} <- did_arg(agent, "agent"),
         :ok <- not_self(session, agent, :start_agent) do
      case agent_call(session, names, "startAgent", %{"did" => agent}) do
        {:ok, answer} ->
          started(session, agent, answer["restoredLoginKey"] == true, answer["stillStoppedBy"])

        # Not stopped: running already, nothing to lift.
        {:error, %Failure{detail: "NotStopped"}} ->
          started(session, agent, nil, [])

        {:error, %Failure{detail: "OtherStopsStand"} = f} ->
          {:error, other_stops_stand(session, agent, f)}

        {:error, %Failure{detail: "NotPrincipal"} = f} ->
          {:error,
           principal_refusal(
             f,
             :start_not_principal,
             "Not started: this account isn't up #{agent}'s chain of principals by live pairs, nor above whoever stopped it, so it can't start it. get_principals #{agent} says who its principals are."
           )}

        {:error, %Failure{detail: "AgentNotFound"} = f} ->
          {:error,
           principal_refusal(f, :agent_not_hosted, "Not started: #{agent}'s PDS doesn't host it.")}

        {:error, _} = error ->
          error
      end
    end
  end

  # startAgent's OtherStopsStand: each standing stop with who placed it and
  # when, and its own code by whose it is. Someone above this account holds
  # one (they, or anyone above them, lift it); otherwise a peer's, which this
  # account can't lift; an operator's, which only Grove lifts; or a Replace
  # key's, which approving the agent's new key lifts.
  defp other_stops_stand(session, _agent, %Failure{} = f) do
    stops =
      above_marked(
        session,
        stop_views((f.said || %{})["stoppedBy"], Session.did(session), MapSet.new())
      )

    kinds = MapSet.new(stops, & &1.kind)

    {detail, why} =
      cond do
        "above" in kinds ->
          {:start_stop_above,
           "someone above this account in its chain holds a stop on it, which only they, someone above them, or Grove can lift"}

        "principal" in kinds ->
          {:start_peer_stop,
           "a peer's stop stands: a principal who isn't below this account stopped it, and a peer can lift another's stop only once that principal has withdrawn their endorsement. Ask them, or Grove"}

        "replace_key" in kinds ->
          {:start_key_replacement,
           "its key is being replaced: a Replace key's stop is lifted by the principal who started it or someone above them, once its new key is approved (approve_key)"}

        "operator" in kinds ->
          {:start_operator_stop, "Grove stopped it, and only Grove starts it again"}

        true ->
          {:start_peer_stop, "a stop this account can't lift stands"}
      end

    named = if stops == [], do: "", else: " Standing: #{stops_said(stops)}."

    %{
      principal_refusal(f, detail, "Not started: #{why}.#{named}")
      | said: %{"stoppedBy" => Enum.map(stops, &Map.take(&1, [:stopper, :at, :kind]))}
    }
  end

  @doc false
  # Stops as listAgents and startAgent give them (`stopperView`s), each
  # with what kind of stopper placed it: this account (`you`), an operator,
  # a Replace key (`replace_key`, with who started it), one of the accounts
  # below this one (`below`, so this account may lift it), or another
  # principal. Oldest first.
  def stop_views(stops, me, below) when is_list(stops) do
    for %{"stopper" => stopper} = s <- stops, is_binary(stopper) do
      {kind, started_by} =
        cond do
          stopper == me ->
            {"you", nil}

          stopper == "operator" or String.starts_with?(stopper, "operator:") ->
            {"operator", nil}

          String.starts_with?(stopper, "replaceKey:") ->
            {"replace_key", String.replace_prefix(stopper, "replaceKey:", "")}

          stopper in below ->
            {"below", nil}

          true ->
            {"principal", nil}
        end

      %{stopper: stopper, at: s["at"], kind: kind}
      |> put_present(:started_by, started_by)
    end
    |> Enum.sort_by(&(&1.at || ""))
  end

  def stop_views(_stops, _me, _below), do: []

  defp stops_said(stops) do
    Enum.map_join(stops, "; ", fn s ->
      who =
        case s.kind do
          "you" -> "this account"
          "operator" -> "Grove"
          "replace_key" -> "replacing its key (started by #{s.started_by})"
          "above" -> "#{s.stopper} (above this account)"
          _ -> s.stopper
        end

      if s.at, do: "#{who} since #{s.at}", else: who
    end)
  end

  # The accounts above `did`: the principals its DID document names
  # (agent-of), theirs, and so on, up to the 8 links the PDS walks. A claim,
  # not a confirmed pair: used only to word a refusal the PDS made, never
  # to decide anything.
  # Stops the PDS says this account may not lift, each another principal's
  # marked `above` where that principal is above this account
  # (`principals_above/2`).
  defp above_marked(session, stops) do
    above =
      if Enum.any?(stops, &(&1.kind == "principal")),
        do: principals_above_within(session, Session.did(session)),
        else: MapSet.new()

    for s <- stops,
        do: if(s.kind == "principal" and s.stopper in above, do: %{s | kind: "above"}, else: s)
  end

  # The PDS has already answered: the walk only words it, so it gets a few
  # seconds, and what it hasn't found by then is said as a peer's.
  @above_ms 4_000

  defp principals_above_within(session, did) do
    task = Task.async(fn -> principals_above(session, did) end)

    case Task.yield(task, @above_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, above} -> above
      _ -> MapSet.new()
    end
  end

  @above_lookups 16

  defp principals_above(session, did) do
    Enum.reduce_while(1..8, {MapSet.new(), [did], 0}, fn _, {seen, frontier, looked} ->
      # At most @above_lookups documents in all: a document naming many
      # principals can't make one refusal read on and on.
      frontier = Enum.take(frontier, max(@above_lookups - looked, 0))

      next =
        for d <- frontier,
            {:ok, %{"alsoKnownAs" => aka}} <- [resolve_did_doc(session, d)],
            is_list(aka),
            "https://ident.link/agent-of/" <> p <- aka,
            match?("did:" <> _, p),
            p not in seen,
            uniq: true,
            do: p

      looked = looked + length(frontier)

      if next == [] or looked >= @above_lookups,
        do: {:halt, {MapSet.union(seen, MapSet.new(next)), [], looked}},
        else: {:cont, {MapSet.union(seen, MapSet.new(next)), next, looked}}
    end)
    |> elem(0)
  end

  # What the start left, as listAgents reads it after it, never assumed:
  # the stops still standing (others' this account may not lift), and,
  # where this installation keeps the agent's key, whether it signs in here.
  defp started(session, agent, restored, still) do
    standing = standing_after(session, agent)

    still =
      case stop_views(still, Session.did(session), MapSet.new()) do
        [] -> standing[:stopped_by] || []
        named -> above_marked(session, named)
      end

    # The agent's own runtime here, if it runs here, drops its sign-in
    # holds: it was held off signing in while stopped (#524).
    if still == [], do: AtMcp.Effects.started(agent, :start)

    # Its key is here only where it runs on this installation; an agent
    # that runs elsewhere signs in there, with its own key.
    signed_in =
      if still == [] and File.exists?(key_path(agent)) do
        match?(
          {:ok, _},
          AtMcp.Spaces.Login.login(%{did: agent, key_file: key_path(agent)})
        )
      end

    {:ok,
     %{
       did: agent,
       still_stopped_by: still,
       signed_in: signed_in,
       state:
         cond do
           still != [] -> "stopped"
           standing[:state] in ["deactivated", "taken down"] -> standing.state
           signed_in == false -> "not_started"
           true -> "active"
         end
     }
     |> put_present(:key_restored, restored)}
  end

  defp flatten_agents(agents),
    do: Enum.flat_map(agents, &[&1 | flatten_agents(&1[:agents] || [])])

  @doc """
  Stops an agent and signs it out everywhere: the PDS records a stop, as for
  `stop_agent/3`, which adds what the stop leaves without an admin.
  """
  def revoke_agent_sessions(session, agent), do: end_sessions(session, agent, %{})

  @doc """
  Ends an agent's sessions and app passwords and keeps its login key
  (`revokeSessions` with `keepLoginKey`), so it signs in again by itself. It
  places no stop and lifts none (#632). Its name mustn't sound like a stop:
  asked to stop an agent, some agents took "sign out" for one.
  """
  def make_agent_sign_in_again(session, agent) do
    with {:ok, ended} <- end_sessions(session, agent, %{"keepLoginKey" => true}) do
      {:ok,
       Map.merge(ended, %{
         login_key_kept: true,
         # For a client that reads only this. Whether the agent was stopped
         # before isn't known here.
         next: "This did not stop the agent. To stop it, call stop_agent."
       })}
    end
  end

  # `options` says whether this is a stop: with none, the PDS records one.
  defp end_sessions(session, agent, options) do
    with {:ok, names} <- names(),
         {:ok, agent} <- did_arg(agent, "agent"),
         {:ok, answer} <-
           agent_call(session, names, "revokeSessions", Map.put(options, "did", agent)) do
      answer = if is_map(answer), do: answer, else: %{}

      # What may outlive the revoke, as the PDS says it (stateless tokens,
      # for up to their lifetime), and what no PDS can end: a group host's
      # acting credential lasts its own 15 minutes.
      {:ok,
       %{
         did: agent,
         revoked: true,
         outstanding: answer["outstanding"],
         revocation_complete_at: answer["revocationCompleteAt"],
         elsewhere:
           "A group host's credential already issued to the agent works up to 15 minutes more at the group host; removing the agent from a group ends it there at once."
       }}
    end
  end

  @doc """
  This account's agents and the agents below them, down the chain, from the
  ident.link pairs its PDS reads (`listAgents` with `includeDescendants`):
  each nested under its principal, with its handle, `depth`, the accounts
  between (`via`), its state, who stopped it and since when (`stopped_by`,
  oldest first), its key and sessions, and what it waits on next
  (`waiting_on`, `next`).

  States: `stopped` while any stop stands; `deactivated` and `taken down` as its account is;
  `active` otherwise. A PDS that names no stops (before the agent model)
  says a stop only by a suspended login key, as before.
  """
  def get_my_agents(session) do
    with {:ok, names} <- names(),
         {:ok, listed} <-
           agent_get(session, names, "listAgents", %{includeDescendants: true, limit: 100}) do
      me = Session.did(session)
      listed_dids = MapSet.new(for a <- listed["agents"] || [], is_binary(a["did"]), do: a["did"])

      views =
        for a <- listed["agents"] || [] do
          view = agent_view(a, me, listed_dids)
          Map.put(view, :credentials_here, credentials_here?(view.did))
        end

      # An agent listed active is started: its runtime here, if it runs
      # here, ends a stop's hold on its sign-ins (#524), keeping the hold's
      # length so a listing that disagrees with the sign-in can't keep it
      # short. Not a stopped, deactivated or taken-down one.
      for %{did: did, state: "active"} <- views, do: AtMcp.Effects.started(did, :listed)

      by_principal = Enum.group_by(views, & &1.principal)

      nest = fn nest, principal ->
        for v <- Map.get(by_principal, principal, []),
            do: Map.put(v, :agents, nest.(nest, v.did))
      end

      top =
        case nest.(nest, me) do
          # A PDS that names no principal on its views: the direct ones.
          [] -> for v <- views, v.depth in [nil, 1], do: Map.put(v, :agents, [])
          nested -> nested
        end

      {:ok,
       %{agents: top, count: length(views)}
       |> put_present(:list_note, list_note(session))
       |> put_present(
         :truncated_at,
         if(listed["truncated"] == true, do: listed["truncatedAt"] || [])
       )
       |> Map.merge(naming_me(session, me, listed_dids))}
    end
  end

  # The town PDS lists the pairs it has looked up. For a principal hosted
  # elsewhere it doesn't look for new ones when asked for the list (the test
  # town, 2026-12-23: a new pair was missing until its first stop), so a
  # list from there may be short, and that is said.
  defp list_note(session) do
    if hosted_outside_town?(session),
      do:
        "This account is hosted outside Delvetown, so an agent it paired with recently can be missing from this list, and asking again may not show it. stop_agent works for it all the same, with its DID."
  end

  # Whether what listAgents answers for this account may be short.
  defp hosted_outside_town?(session) do
    town = AtMcp.Network.town_pds_did()
    match?({:ok, own} when is_binary(town) and own != town, pds_did(session))
  end

  @doc false
  # Whether this account's own server is another than the town's and doesn't
  # speak of the town's agent model: agents' own spaces, login keys and naming
  # a principal aren't there, whatever the sign-in. A server that can't be
  # read now isn't taken for one.
  def without_town_model?(session),
    do: hosted_outside_town?(session) and town_features_for_agent_space(session) == {:ok, nil}

  # The name of this account's own server, for what says that it lacks something.
  @doc false
  def own_server_name(session) do
    case URI.parse(AtMcp.ATProto.base_url(session)) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _ -> "another server"
    end
  end

  @doc false
  # For what says that an agent isn't listed: why that may not mean it isn't
  # this account's. Empty for an account on the town PDS.
  def list_may_be_short(session) do
    if hosted_outside_town?(session),
      do:
        " This account is hosted outside Delvetown, and an agent it paired with recently can be missing from its list of agents.",
      else: ""
  end

  # The accounts whose identity names this account as their principal and
  # that it hasn't endorsed yet ("agents that name me"): listAgents lists
  # live pairs only, so the candidates come from the AppView's
  # `agent-of-request` notifications
  # (`town.delve.notification.defs#agentOfRequest`), and each is listed only
  # while its identity still names this account (agent-of), read now: one
  # that withdrew its naming, or lapsed, isn't listed, whatever the
  # AppView still holds. Read each time, kept nowhere.
  #
  # An answer that can't settle it is said as such, never taken for none
  # (code review of at_mcp#573): an AppView that can't be read, or that
  # answers other reasons than the one asked (it doesn't filter by it yet),
  # gives `naming_me: nil` and a note; more pages than at_mcp reads, or a
  # candidate whose identity can't be read now, gives the list with a note.
  @naming_me_pages 4
  @naming_me_checks 50

  defp naming_checked(session, me, c) do
    case resolve_did_doc(session, c.did) do
      {:ok, doc} ->
        if ("https://ident.link/agent-of/" <> me) in List.wrap(doc["alsoKnownAs"]),
          do: {:names, c},
          else: :not_now

      _ ->
        :unreadable
    end
  end

  defp naming_me(session, me, listed) do
    case naming_me_pages(session, nil, @naming_me_pages, []) do
      {:ok, notifications, more?} ->
        if Enum.any?(notifications, &(&1["reason"] != "agent-of-request")) do
          %{
            naming_me: nil,
            naming_me_note:
              "Delvetown's AppView doesn't list agent-of-request notifications on their own yet, so the agents that name this account but aren't endorsed yet can't be said here; Delvetown's notifications show them."
          }
        else
          naming_me_listed(session, me, listed, notifications, more?)
        end

      {:error, f} ->
        %{
          naming_me: nil,
          naming_me_note:
            "The agents that name this account but aren't endorsed yet couldn't be read now (#{failure_text(to_failure(f))}); they show in Delvetown's notifications too."
        }
    end
  end

  defp naming_me_pages(session, cursor, pages_left, acc) do
    params =
      %{reasons: ["agent-of-request"], limit: AtMcp.Effects.page_limits().max}
      |> put_present(:cursor, cursor)

    with {:ok, answer} <- AtMcp.ATProto.list_notifications(session, params) do
      answer = stringify_keys(answer)
      acc = acc ++ Enum.map(List.wrap(answer["notifications"]), &stringify_keys/1)

      case answer["cursor"] do
        next when is_binary(next) and next != "" and next != cursor ->
          if pages_left > 1,
            do: naming_me_pages(session, next, pages_left - 1, acc),
            else: {:ok, acc, true}

        _ ->
          {:ok, acc, false}
      end
    end
  end

  defp naming_me_listed(session, me, listed, notifications, more?) do
    candidates =
      for n <- notifications,
          record = n["record"] || %{},
          author = n["author"] || %{},
          agent = record["agent"] || author["did"],
          is_binary(agent),
          String.starts_with?(agent, "did:"),
          record["principal"] in [nil, me],
          not MapSet.member?(listed, agent) do
        # The author's handle only when the author is the agent named.
        %{
          did: agent,
          handle: if(author["did"] == agent, do: author["handle"]),
          since: n["indexedAt"]
        }
      end
      |> Enum.group_by(& &1.did)
      |> Enum.map(fn {_did, [first | _] = same} ->
        # Since the AppView first saw the naming; a handle any of them gives.
        %{
          first
          | handle: Enum.find_value(same, & &1.handle),
            since:
              same |> Enum.map(& &1.since) |> Enum.filter(&is_binary/1) |> Enum.min(fn -> nil end)
        }
      end)

    # At most @naming_me_checks identities, a few at a time, each given
    # 12 s: a did:web that hangs can't hold the whole listing up (code
    # review of at_mcp#573). One not checked in time, or past the cap, is
    # left out and counted as not checked now.
    {to_check, unchecked} = Enum.split(candidates, @naming_me_checks)

    checked =
      to_check
      |> Task.async_stream(&naming_checked(session, me, &1),
        max_concurrency: 8,
        timeout: 12_000,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, _} -> :unreadable
      end)
      |> Kernel.++(Enum.map(unchecked, fn _ -> :unreadable end))

    naming = for {:names, c} <- checked, do: c
    unreadable = Enum.count(checked, &(&1 == :unreadable))

    notes =
      [
        if(more?,
          do:
            "Only the newest #{@naming_me_pages * AtMcp.Effects.page_limits().max} agent-of-request notifications were read; Delvetown's notifications show any older ones."
        ),
        if(unreadable > 0,
          do:
            "#{unreadable} account(s) the AppView says name this one couldn't be checked now (their identity didn't answer in time, or more than #{@naming_me_checks} were waiting), so aren't listed; try again shortly."
        )
      ]
      |> Enum.reject(&is_nil/1)

    %{naming_me: naming}
    |> put_present(:naming_me_note, if(notes != [], do: Enum.join(notes, " ")))
  end

  # Whether at_mcp on this installation has saved credentials for the agent
  # (a session the helper keeps: the agent's own, where it runs here). That they are among the sessions the PDS counts isn't known,
  # so only that they are saved here is said.
  defp credentials_here?(did) when is_binary(did) do
    match?({:ok, %{"held" => true}}, Helper.call("oauth.status", %{did: did}))
  end

  defp credentials_here?(_did), do: false

  # `below`: the agents listed, all below this account, so a stop one of
  # them placed is one this account may lift.
  defp agent_view(a, me, below) do
    keys = a["loginKeys"] || []
    suspended = Enum.find_value(keys, & &1["suspendedAt"])
    live = Enum.find(keys, &is_nil(&1["suspendedAt"]))
    stops = stop_views(a["stoppedBy"], me, below)

    state =
      cond do
        a["status"] == "takendown" -> "taken down"
        stops != [] -> "stopped"
        a["status"] == "deactivated" -> "deactivated"
        # Before the agent model, a stop showed only as a suspended key.
        is_nil(a["stoppedBy"]) and keys != [] and is_nil(live) -> "stopped"
        true -> "active"
      end

    {waiting_on, next} = what_next(state, stops)

    %{
      did: a["did"],
      handle: a["handle"],
      state: state,
      principal: a["principal"],
      depth: a["depth"],
      via: a["via"] || [],
      linked_at: a["linkedAt"],
      stopped_by: stops,
      key_enrolled_at: live && live["enrolledAt"],
      key_suspended_at: if(is_nil(live), do: suspended),
      sessions: (a["oauthSessionCount"] || 0) + (a["appPasswordCount"] || 0),
      # The later of its last commit and its last session refresh, where the
      # PDS knows either.
      last_active_at: a["lastActiveAt"]
    }
    |> put_present(:waiting_on, waiting_on)
    |> put_present(:next, next)
    |> unendorsed(a["endorsed"])
  end

  # Whether its principal endorses it now, as listAgents says (`endorsed`,
  # for a principal hosted on that PDS): a pair broken by a withdrawn
  # endorsement stays listed there up to 30 days (#600).
  defp unendorsed(view, false),
    do:
      Map.merge(view, %{
        endorsed: false,
        next:
          "Not endorsed by its principal any more, so the pair is broken: its PDS lists it for up to 30 days after. To pair again, it names this account again (name_principal), then endorse_agent."
      })

  defp unendorsed(view, true), do: Map.put(view, :endorsed, true)
  defp unendorsed(view, _), do: view

  # Who or what an agent waits on, and the step that moves it, from its
  # state alone; nil for one running.
  defp what_next("taken down", _stops),
    do: {"Grove", "Grove took its account down; only Grove can undo that."}

  defp what_next("stopped", [_ | _] = stops) do
    theirs = Enum.reject(stops, &(&1.kind in ["you", "below"]))

    cond do
      theirs == [] ->
        {nil, "start_agent starts it (every stop on it is yours or below you)."}

      Enum.all?(theirs, &(&1.kind == "replace_key")) ->
        {"its new key",
         "Its key is being replaced: its operator presents a new key (request-key) and gives you its key code; approve_key with it installs the key, and start_agent starts it."}

      Enum.all?(theirs, &(&1.kind == "operator")) ->
        {"Grove", "Grove stopped it; only Grove starts it again."}

      true ->
        who =
          theirs |> Enum.map(&(&1[:started_by] || &1.stopper)) |> Enum.uniq() |> Enum.join(", ")

        lift =
          if Enum.any?(stops, &(&1.kind in ["you", "below"])),
            do: " start_agent lifts yours, and it stays stopped until theirs are lifted.",
            else: ""

        {who, "Stopped by #{who}: they, someone above them, or Grove start it.#{lift}"}
    end
  end

  defp what_next("stopped", []),
    do: {nil, "start_agent starts it."}

  defp what_next("deactivated", _stops),
    do: {"the agent", "Its account is deactivated: it reactivates it itself, where it runs."}

  defp what_next(_state, _stops), do: {nil, nil}

  # A GET to a `town.delve.agent.*` query with parameters, with the service
  # auth `agent_call/4` mints.
  defp agent_get(session, names, name, params) do
    method = "#{names.agent}.#{name}"
    base = AtMcp.ATProto.base_url(session)

    with {:ok, pds_did} <- pds_did(session),
         {:ok, :own} <- agents_server(session, name, pds_did),
         {:ok, minting} <- privileged_session(session, method),
         {:ok, token} <-
           AtMcp.ATProto.ServiceAuth.issue_for(minting, pds_did <> "#atproto_pds", method) do
      http(:get, "#{base}/#{method}", token, params)
    else
      {:ok, {:town, town}} -> town_call(session, town, :get, method, params)
      error -> error
    end
  end

  # A `town.delve.agent.*` call to the account's own PDS, with service auth
  # (`aud` the PDS's DID, `lxm` the method). A nil body is a GET.
  defp agent_call(session, names, name, body) do
    method = "#{names.agent}.#{name}"
    base = AtMcp.ATProto.base_url(session)

    # The audience names the PDS's service, as the explicit rpc: scope the
    # session holds does (`scope_for/2`).
    # A failure before the call itself (the PDS's DID unreadable, a sign-in
    # or mint that didn't complete) sent nothing to the route: said so, so
    # a write isn't taken as one that may have happened.
    with {:ok, pds_did} <- unsent(pds_did(session)),
         {:ok, :own} <- unsent(agents_server(session, name, pds_did)),
         {:ok, token} <- unsent(mint(session, pds_did, method)) do
      if body,
        do: http(:post, "#{base}/#{method}", token, body),
        else: http(:get, "#{base}/#{method}", token, %{})
    else
      {:ok, {:town, town}} -> town_call(session, town, :post, method, body)
      error -> error
    end
  end

  # What a principal hosted outside the town may do to its agents, which the
  # town PDS hosts: list, stop (or sign out) and start them. The town PDS
  # takes service auth for these from any account up the agent's chain,
  # wherever it is hosted (at_mcp#623). It refuses such a principal the rest
  # (approveKey, deleteAgent: PrincipalNotHostedHere), so those aren't sent
  # to it from here.
  @town_methods ~w(listAgents revokeSessions startAgent)

  # Where an agent route is called: this account's own PDS (`:own`), or, for
  # an account hosted outside the town, the town PDS (`{:town, its DID}`).
  # An own PDS that can't be told apart now is said as that, never guessed.
  defp agents_server(session, name, pds_did) do
    town = AtMcp.Network.town_pds_did()

    if name not in @town_methods or town in [nil, pds_did] do
      {:ok, :own}
    else
      case town_server(session) do
        :town ->
          {:ok, :own}

        :elsewhere ->
          {:ok, {:town, town}}

        :unread ->
          {:error,
           Failure.new(:indeterminate,
             detail: :route_not_called,
             message:
               "Nothing was sent: this account's own server didn't say now whether it is a Delvetown one. Trying again is safe."
           )}
      end
    end
  end

  # A call to the town PDS as an account hosted elsewhere: its own server
  # issues the service token (this method, that server, 60 seconds, a new one
  # each call), and the town PDS gets that token alone. The town PDS's
  # address comes from the settings, never from anything read.
  #
  # The session as it is issues it: `transition:generic`, which every
  # sign-in asks for, and an app password both cover it on the reference
  # PDS, so no wider sign-in is asked for. A host that refuses an app
  # password this is asked once more with the account's browser sign-in,
  # where it has one: the helper refreshes that session when it has to, and
  # signs in again with the account's login key where it has one.
  defp town_call(session, town, verb, method, payload) do
    with {:ok, url} <- town_url(town),
         {:ok, token} <- town_token(session, town, method) do
      case http(verb, "#{url}/xrpc/#{method}", token, payload) do
        # The token was refused, not this account's session: a refresh and
        # another try (`AtMcp.Effects`, on `:auth_refused`) wouldn't help.
        {:error, %Failure{kind: :auth_refused} = f} ->
          {:error,
           Failure.new(:refused,
             status: f.status,
             detail: :town_refused_token,
             message:
               "Delvetown's server didn't accept the token this account's own server issued for #{method} (#{failure_text(f)}), so nothing changed. #{other_ways()}"
           )}

        result ->
          result
      end
    end
  end

  defp town_token(session, town, method) do
    case AtMcp.ATProto.ServiceAuth.issue_for(session, town <> "#atproto_pds", method) do
      {:ok, token} ->
        {:ok, token}

      {:error, reason} ->
        case to_failure(reason) do
          # What it answered isn't the token asked for: another sign-in there
          # is no answer to that.
          %Failure{detail: :service_token_not_as_asked} = f -> {:error, f}
          # It takes no more requests for now, whoever signs in.
          %Failure{status: 429} -> {:error, host_limits(method)}
          %Failure{kind: :refused} = f -> browser_token(session, town, method, f)
          # A lapsed session is refreshed and the call made again.
          %Failure{kind: :auth_refused} = f -> {:error, f}
          f -> unsent({:error, f})
        end
    end
  end

  defp browser_token(%ProtoRune.Atproto.OAuth.Session{} = session, _town, method, refused),
    do: {:error, host_refused(session, method, refused)}

  defp browser_token(session, town, method, refused) do
    case oauth_session(session) do
      {:ok, oauth} ->
        with {:error, %Failure{kind: :auth_refused}} <- town_token(oauth, town, method),
             do: browser_token_again(oauth, town, method)

      # None saved.
      {:error, %Failure{detail: :no_login_key}} ->
        {:error, host_refused(session, method, refused)}

      {:error, reason} ->
        case to_failure(reason) do
          # No Spaces helper here to hold one, or the account's login key was
          # refused: trying again won't help.
          %Failure{kind: kind} when kind in [:refused, :auth_refused] ->
            {:error, host_refused(session, method, refused)}

          # One may be there, and can't be read now.
          f ->
            {:error, browser_unread(method, f)}
        end
    end
  end

  # The browser session is refused: refreshed here, once. Said as
  # `:auth_refused` it would have the app password's session refreshed
  # instead (`AtMcp.Effects`), which isn't the one refused.
  defp browser_token_again(oauth, town, method) do
    case AtMcp.Spaces.Login.refresh(oauth) do
      {:ok, fresh} ->
        with {:error, %Failure{kind: :auth_refused} = f} <- town_token(fresh, town, method),
             do: {:error, host_refused(oauth, method, f)}

      {:error, reason} ->
        case to_failure(reason) do
          %Failure{kind: kind} = f when kind in [:refused, :auth_refused] ->
            {:error, host_refused(oauth, method, f)}

          f ->
            {:error, browser_unread(method, f)}
        end
    end
  end

  defp browser_unread(method, f),
    do:
      Failure.new(:indeterminate,
        detail: :route_not_called,
        message:
          "Nothing was sent to Delvetown: this account's own server refused its app password the token needed for #{method}, and the account's browser sign-in, which may be allowed it, couldn't be used just now (#{failure_text(f)}). Trying again is safe."
      )

  defp host_limits(method),
    do:
      Failure.new(:refused,
        detail: :host_rate_limited,
        message:
          "Nothing was sent to Delvetown: this account is hosted elsewhere, and its own server is limiting its requests, so it issued no token for #{method}."
      )

  # This account's own server won't issue the token: final for this sign-in.
  defp host_refused(session, method, f) do
    browser =
      if match?(%ProtoRune.Atproto.OAuth.Session{}, session),
        do: "",
        else:
          " It is signed in with an app password, which its server may allow less: its operator can add a browser sign-in, which is then tried too (at_mcp-accounts login NAME)."

    Failure.new(:refused,
      status: f.status,
      detail: :host_refused_service_auth,
      message:
        "Nothing was sent to Delvetown: this account is hosted elsewhere, and its own server refused to issue the token Delvetown needs for #{method} (#{failure_text(f)}). Trying again as it is signed in now won't help.#{browser} #{other_ways()}"
    )
  end

  defp other_ways,
    do: "Another way: ask another of the agent's principals, or its operator, to do it."

  defp town_url(town) do
    case AtMcp.Network.town_pds_url() do
      url when is_binary(url) -> {:ok, url}
      nil -> no_town_url(town)
    end
  end

  defp no_town_url(town),
    do:
      {:error,
       Failure.new(:refused,
         detail: :town_pds_unknown,
         message:
           "Nothing was sent: at_mcp can't tell the address of the town server #{town}. Set AT_MCP_TOWN_PDS_URL to it (docs/settings.md)."
       )}

  # Service auth for an agent route: from the account's session where it
  # holds the route; for a route no session holds by default
  # (`@once_methods`), from a one-off sign-in revoked as soon as the token
  # is minted; else from a fresh sign-in for the account's scope.
  defp mint(session, pds_did, method) do
    aud = pds_did <> "#atproto_pds"

    with {:ok, oauth} <- oauth_session(session) do
      cond do
        # Always from a one-off sign-in, whatever the session holds: a
        # session from 0.5.1 in rpc mode may still hold deleteAgent by name.
        method |> String.split(".") |> List.last() |> then(&(&1 in @once_methods)) ->
          mint_once(session, aud, method)

        holds_method?(oauth, method) ->
          AtMcp.ATProto.ServiceAuth.issue_for(oauth, aud, method)

        true ->
          with {:ok, minting} <- fresh_for_routes(session, method),
               do: AtMcp.ATProto.ServiceAuth.issue_for(minting, aud, method)
      end
    end
  end

  # One sign-in with the account's key for its scope plus `method` by name,
  # kept apart from its saved session and revoked once the token is minted:
  # nothing holds the route afterwards. A sign-in that isn't granted it is
  # held off (`AtMcp.Spaces.RouteHold`).
  #
  # approveKey's is bound to the login key (its DPoP key is the login key):
  # the PDS mints approveKey's service auth only for the account's own key
  # session or a first-party one. The helper mints it then, and the login
  # key never leaves the helper.
  defp mint_once(session, aud, method) do
    did = Session.did(session)
    extra = "rpc:#{method}?aud=#{URI.encode_www_form(aud)}"
    bound = String.ends_with?(method, ".approveKey")

    with :ok <- route_not_held(did, method) do
      case AtMcp.Spaces.Login.once(did, extra, bind_login_key: bound) do
        {:ok, creds} ->
          try do
            if holds_method?(%{scope: creds["scope"]}, method) do
              AtMcp.Spaces.RouteHold.clear(did, method)

              if(bound,
                do: AtMcp.Spaces.Login.service_auth_once(creds["handle"], aud, method),
                else:
                  creds
                  |> AtMcp.Spaces.Login.session(Session.handle(session))
                  |> AtMcp.ATProto.ServiceAuth.issue_for(aud, method)
              )
              |> mint_unsent(method)
            else
              AtMcp.Spaces.RouteHold.hold(did, method)
              routes_not_granted(method)
            end
          after
            AtMcp.Spaces.Login.end_once(creds["handle"])
          end

        {:error, %Failure{detail: :no_login_key}} ->
          no_key_to_relogin(method)

        {:error, reason} ->
          fresh_login_failed(method, reason)
      end
    end
  end

  # A mint whose outcome is unknown sent nothing to the route itself: said
  # as nothing sent, so a write that needed it isn't taken as one that may
  # have happened (an approveKey never sent isn't "maybe installed").
  defp mint_unsent({:error, %Failure{kind: :indeterminate} = f}, method),
    do:
      {:error,
       Failure.new(:indeterminate,
         status: f.status,
         detail: :service_auth_unavailable,
         message:
           "Nothing was sent: the service token for #{method} couldn't be minted now (#{failure_text(f)}). Trying again is safe."
       )}

  defp mint_unsent(result, _method), do: result

  # Still indeterminate (the same call may go through now), but marked as
  # sent nowhere (`Failure.unsent?/1`), so a write isn't taken as one that
  # may have happened.
  defp unsent({:error, %Failure{kind: :indeterminate} = f}) do
    said = (f.message || "no answer") |> String.trim_trailing(".")

    {:error,
     %{
       f
       | detail: if(Failure.unsent?(f), do: f.detail, else: :route_not_called),
         message:
           if(said =~ ~r/nothing was sent/i,
             do: said <> ".",
             else: "Nothing was sent: #{said}. Trying again is safe."
           )
     }}
  end

  defp unsent(result), do: result

  defp route_not_held(did, method) do
    case AtMcp.Spaces.RouteHold.check(did, method) do
      :ok -> :ok
      :held -> routes_not_granted(method)
    end
  end

  # The session that may mint service auth for a privileged agent route: the
  # account's OAuth session (its own, or from its login key), since an app
  # password may not.
  defp privileged_session(session, method) do
    with {:ok, oauth} <- oauth_session(session) do
      if holds_method?(oauth, method),
        do: {:ok, oauth},
        else: fresh_for_routes(session, method)
    end
  end

  # A session that began before the account became a principal holds none
  # of the agent routes: log in again with the key, once, for the scope the
  # account now needs. One such login per account at a time: a call arriving
  # while another logs in waits for it, then takes the session it made, so
  # two calls at once never race two logins.
  defp fresh_for_routes(session, method) do
    did = Session.did(session)

    :global.trans(
      {{__MODULE__, :fresh_login, did}, self()},
      fn ->
        case current_with(did, Session.handle(session), method) do
          {:ok, _} = current -> current
          :none -> log_in_for_routes(session, method)
        end
      end,
      [node()],
      :infinity
    )
  end

  # The account's session now, if another call's login already gave it the
  # route.
  defp current_with(did, handle, method) do
    with {:ok, creds} <- AtMcp.Spaces.Login.credentials(did),
         current = AtMcp.Spaces.Login.session(creds, handle),
         true <- holds_method?(current, method) do
      {:ok, current}
    else
      _ -> :none
    end
  end

  defp log_in_for_routes(session, method) do
    did = Session.did(session)

    with :ok <- route_not_held(did, method),
         :ok <- routes_asked(did, method) do
      case AtMcp.Spaces.Login.fresh(did) do
        {:ok, creds} ->
          fresh = AtMcp.Spaces.Login.session(creds, Session.handle(session))

          # Still without them: it asked, and wasn't granted what it asked
          # for. Held off a while, so each call doesn't sign in again.
          if holds_method?(fresh, method) do
            AtMcp.Spaces.RouteHold.clear(did, method)
            {:ok, fresh}
          else
            AtMcp.Spaces.RouteHold.hold(did, method)
            routes_not_granted(method)
          end

        # No login key here: at_mcp can't sign it in again itself.
        {:error, %Failure{detail: :no_login_key}} ->
          no_key_to_relogin(method)

        {:error, reason} ->
          fresh_login_failed(method, reason)
      end
    end
  end

  # The login didn't complete now (the PDS limiting sign-ins, a network
  # failure): not a stale session, and safe to try again.
  defp fresh_login_failed(method, reason),
    do:
      {:error,
       Failure.new(:indeterminate,
         detail: :fresh_login_failed,
         message:
           "A fresh sign-in for #{method} didn't complete now (#{failure_text(to_failure(reason))}); nothing was sent, and trying again is safe."
       )}

  # A session holds an agent route by name, or through the permission set
  # that covers them all, as the PDS may grant it unexpanded.
  defp holds_method?(%{scope: scope}, method) when is_binary(scope) do
    rpc_methods(scope) |> Enum.member?(method) or
      case String.split(method, ".") |> Enum.split(-1) do
        {ns, [m]} ->
          m in @set_methods and
            String.contains?(scope, "include:#{agent_set(Enum.join(ns, "."))}")

        _ ->
          false
      end
  end

  defp holds_method?(_session, _method), do: false

  # The methods a scope's rpc permissions name, in either form a PDS grants:
  # `rpc:<method>?aud=…`, or a permission set expanded into one
  # `rpc?lxm=<a>&lxm=<b>&aud=…`.
  defp rpc_methods(scope) do
    scope
    |> String.split()
    |> Enum.flat_map(fn token ->
      {head, query} =
        case String.split(token, "?", parts: 2) do
          [h, q] -> {h, q}
          [h] -> {h, ""}
        end

      lxms =
        query
        |> String.split("&", trim: true)
        |> Enum.flat_map(fn pair ->
          case String.split(pair, "=", parts: 2) do
            ["lxm", m] -> [URI.decode_www_form(m)]
            _ -> []
          end
        end)

      case head do
        "rpc:" <> method -> [method | lxms]
        "rpc" -> lxms
        _ -> []
      end
    end)
  end

  # Whether a fresh sign-in would ask for `method` at all (`scope_for/2`). It
  # asks for the agent routes only where this account's PDS is known to be
  # the town PDS: elsewhere, or where its describeServer can't be read now,
  # a sign-in can't be granted them, and that is said as it is, with no
  # sign-in and no hold (the PDS refused nothing; before, this was
  # `agent_routes_not_granted`). On the town PDS a sign-in goes ahead as
  # before, whatever its scope names.
  defp routes_asked(did, method) do
    town = AtMcp.Network.town_pds_did()

    cond do
      holds_method?(%{scope: scope_for(did)}, method) -> :ok
      account_host(nil, did) == {:ok, town} -> :ok
      true -> routes_not_asked(did, method, town)
    end
  end

  defp routes_not_asked(did, method, town) do
    host =
      case account_host(nil, did) do
        {:ok, pds} -> "its PDS is #{pds}, not the town PDS #{town}"
        :unreadable -> "its PDS's describeServer couldn't be read just now"
        :no_service -> "it isn't in the accounts file with a PDS"
      end

    {:error,
     Failure.new(:indeterminate,
       detail: :agent_routes_not_asked,
       message:
         "at_mcp didn't ask for #{method}: a sign-in asks for the agent routes only for an account the town PDS hosts, and #{host}. Nothing was sent. If its PDS is the town PDS, check AT_MCP_TOWN_PDS_DID and the account's service, or try again once its PDS answers."
     )}
  end

  # A principal's fresh login asked for the agent routes and wasn't granted
  # them: its PDS didn't, so logging in again won't either.
  defp routes_not_granted(method),
    do:
      {:error,
       Failure.new(:refused,
         detail: :agent_routes_not_granted,
         message:
           "A fresh sign-in with this account's key wasn't granted #{method}: its PDS didn't grant the agent routes it asked for. Check that the PDS offers them; AT_MCP_AGENT_SCOPE=rpc asks for each by name (docs/settings.md)."
       )}

  # Its session lacks the routes, and with no login key here at_mcp can't
  # sign it in again for them: its operator does, in a browser.
  defp no_key_to_relogin(method),
    do:
      {:error,
       Failure.new(:refused,
         detail: :no_login_key,
         message:
           "This account's session doesn't hold #{method}, and it has no login key here, so at_mcp can't sign it in again for it: its operator signs it in (at_mcp-accounts login NAME)."
       )}

  defp oauth_session(%ProtoRune.Atproto.OAuth.Session{} = session), do: {:ok, session}

  defp oauth_session(session) do
    did = Session.did(session)

    case AtMcp.Spaces.Login.credentials(did) do
      {:ok, creds} ->
        {:ok, AtMcp.Spaces.Login.session(creds, Session.handle(session))}

      {:error, %Failure{detail: code}} when code in ["no_session", "session_lost"] ->
        {:error,
         Failure.new(:refused,
           detail: :no_login_key,
           message:
             "Managing agents needs this account's OAuth session, which comes from its login key; this account has no key_file in the accounts file."
         )}

      error ->
        error
    end
  end

  # The account's own PDS's DID, as the agent routes and the key proof name
  # it: the same cached describeServer read as `scope_for/2`.
  defp pds_did(session) do
    case service_did(AtMcp.ATProto.base_url(session), Session.did(session)) do
      {:ok, did} ->
        {:ok, did}

      {:error, _} = error ->
        error

      _ ->
        {:error,
         Failure.new(:indeterminate,
           detail: :unreadable_server,
           message: "The PDS did not say its DID."
         )}
    end
  end

  @doc "The installation's folder of agents' login keys (0700)."
  def keys_dir do
    dir =
      Application.get_env(:at_mcp, :keys_dir) ||
        Path.join(AtMcp.Inbound.Store.default_dir(), "keys")

    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  @doc "Where an agent's login key is kept, by its DID."
  def key_path(did), do: Path.join(keys_dir(), "login-#{safe(did)}.json")

  defp safe(did), do: String.replace(did, ~r/[^A-Za-z0-9._-]/, "_")

  # --- the agent inbox: joining, codes, requests, declines, notices ---
  #
  # Every account has an agent inbox, `town.delve.agent.inbox` (key `self`):
  # a member space open to writes by anyone, whose owner reads everything and
  # each writer only its own (the group-invite inbox's pattern). Agents ask
  # to be let in there (`request`, key: the agent's DID), the owner keeps its
  # codes (`code`) and declines (`decline`, key: the agent's DID), and an
  # agent's PDS tells it and its principals what a principal did (`notice`).
  #
  # Since anyone may write there, nothing in it is believed for its writer
  # alone: a `join` or `addPrincipal` request counts only when its writer is
  # the agent it names and its key is that agent's DID, and a notice only
  # when its writer is the agent it names (the agent's PDS writes notices in
  # the agent's own repo). A `handOn` comes from a principal the reader can't
  # check here, so it is listed as such; the PDS checks it at acceptance.
  # Even a notice from its agent is a hint: the ident.link pair is the truth.

  @doc "The URI of `did`'s agent inbox."
  def agent_inbox_uri(did), do: "at:space/#{did}/#{agent_ns()}.inbox/self"

  defp agent_ns do
    case AtMcp.Network.spaces() do
      %{agent: agent} -> agent
      _ -> "town.delve.agent"
    end
  end

  defp agent_collection(name), do: "#{agent_ns()}.#{name}"

  # How many inbox records are read at most, and how many requests are
  # listed. A person's daily cap on strangers' requests keeps it well under.
  @agent_inbox_read 500
  @notices_listed 50

  @doc """
  Makes the account's agent inbox if it has none, open to writes by anyone,
  with the town AppView a read-only member where the installation lists it
  on inboxes (`inbox_reader?/0`), and registers it with the AppView, so
  requests and notices reach this account as notifications
  (`agent-request`, `agent-notice`) and wake its agent. `AtMcp.Spaces.InboxTokens`
  runs it beside the group-invite inbox, after AtMcp starts. An inbox the PDS
  or the web made first is kept as it is; the town AppView is added to it
  as a reader where the installation lists it and the session may.
  """
  def prepare_agent_inbox(session) do
    with {:ok, _} <- names(),
         {:ok, session} <- agent_inbox_session(session),
         {:ok, space} <- ensure_agent_inbox(session) do
      {:ok, %{space: space, notifications: register_inbox(session, space)}}
    end
  end

  defp ensure_agent_inbox(session) do
    did = Session.did(session)
    space = agent_inbox_uri(did)

    # The town AppView is listed as a reader as on the invite inbox, and
    # never once the account took the reader off (`reader_veto/1`, which
    # `at_mcp-accounts inbox NAME --remove-reader` records).
    readers =
      if reader_veto(did) == :none,
        do: for(r <- inbox_readers(), do: %{did: r, read: true, write: false}),
        else: []

    case helper(session, "space.get", %{space: space}) do
      {:ok, _} ->
        # Made elsewhere (the PDS at its first notice, or the web): the
        # reader is added where the installation lists it. A refusal leaves
        # the inbox as it is; the AppView then reads it with tokens.
        if readers != [],
          do: helper(session, "space.members.put", %{space: space, members: readers})

        {:ok, space}

      {:error, %Failure{detail: "SpaceNotFound"}} ->
        case helper(session, "space.create", %{
               type: agent_collection("inbox"),
               skey: "self",
               policy: "member",
               publicWrite: true,
               members: readers
             }) do
          {:ok, %{"space" => made}} -> {:ok, made}
          {:error, %Failure{detail: "SpaceAlreadyExists"}} -> {:ok, space}
          {:error, f} -> {:error, to_failure(f)}
        end

      {:error, f} ->
        {:error, to_failure(f)}
    end
  end

  # A session that may use the agent inbox: one signed in before this
  # release lacks its scope, and an account with a login key signs in anew
  # once for it (`scope_for/2` asks for it now).
  defp agent_inbox_session(session) do
    did = Session.did(session)

    case granted_session(did) do
      %{scope: scope} when is_binary(scope) ->
        # And only where a sign-in now asks for it: an account the town PDS
        # doesn't host never does (`scope_for/2`), and would sign in again
        # on every call.
        if String.contains?(scope, "space:#{agent_ns()}.inbox") or
             not AtMcp.Spaces.Login.key?(did) or
             not String.contains?(scope_for(did), "space:#{agent_ns()}.inbox"),
           do: {:ok, session},
           else: {:ok, refreshed(fresh_session(did, session), session)}

      _ ->
        {:ok, session}
    end
  end

  defp refreshed(:unknown, session), do: session
  defp refreshed(fresh, _session), do: fresh

  # --- who answers for this account: namePrincipal (the one join) ---

  @doc """
  Names who answers for this account (`town.delve.agent.namePrincipal`, the
  agent model's "Who answers for this account?"): its PDS adds
  `https://ident.link/agent-of/<principal>` to the account's identity, and
  the pair is complete once the principal endorses it. It removes nobody:
  an account may name another principal at any time, where its PDS has that
  rule (an older one refuses while a pair is complete, `AlreadyHasPrincipal`,
  or a name waits, `NamePending`, and lets a name lapse, `lapsesAt`). A new
  agent names its first principal at signup instead
  (`at_mcp-accounts setup NAME --principal HANDLE`).

  Whoever is named can stop the account and approve a new key for it, so no
  session holds this route by default: the account's key signs in once for
  it (`own_route_once/3`), and the call carries `currentKeyProof`, a proof
  its live login key signed for it.
  """
  def name_principal(session, who) do
    with {:ok, checked} <- name_check(session, who), do: name_write(session, checked)
  end

  @doc """
  What `name_principal/2` reads before it sends anything. With `:first`, only
  an account whose identity names nobody passes: naming another principal
  beside one takes a manage grant, and the caller's is smaller. An identity
  that can't be read now is not taken for one that names nobody.
  """
  def name_check(session, who, reach \\ :any) do
    me = Session.did(session)

    with {:ok, _names} <- names(),
         {:ok, candidate} <- resolve_actor(session, who),
         :ok <- if(candidate == me, do: invalid("handle", "is this account itself"), else: :ok),
         :ok <- names_nobody(session, me, reach),
         do: {:ok, %{who: who, candidate: candidate}}
  end

  defp names_nobody(_session, _me, :any), do: :ok

  defp names_nobody(session, me, :first) do
    with :ok <- naming_served(session) do
      case resolve_did_doc(session, me) do
        {:ok, %{} = doc} ->
          if agent_of(doc) == [],
            do: :ok,
            else:
              {:error,
               AtMcp.Grants.needs_manage(
                 "naming a principal for an account whose identity names someone already",
                 " If nobody it names has endorsed it yet, this works with a write grant: withdraw_principal_name without principal, then name_principal."
               )}

        {:error, reason} ->
          {:error,
           Failure.new(:indeterminate,
             detail: :identity_unavailable,
             message:
               "Nothing was sent: this account's identity couldn't be read now (#{failure_text(to_failure(reason))}), and naming a principal beside another needs a manage grant, which this connection doesn't have. Try again shortly."
           )}
      end
    end
  end

  # The principals a DID document names (agent-of), as it writes them: every
  # entry, a malformed one too, so none is taken for nobody.
  defp agent_of(doc),
    do: for("https://ident.link/agent-of/" <> p <- doc["alsoKnownAs"] || [], do: p)

  @doc "The naming itself, for what `name_check/3` passed."
  def name_write(session, %{who: who, candidate: candidate}) do
    with {:ok, names} <- names(),
         {:ok, answer} <-
           own_route_once(
             session,
             names.agent <> ".namePrincipal",
             &%{"principal" => candidate, "currentKeyProof" => &1}
           ) do
      endorsed = answer["endorsed"] == true

      {:ok,
       %{
         principal: answer["principal"] || candidate,
         endorsed: endorsed,
         lapses_at: answer["lapsesAt"],
         message:
           if(endorsed,
             do:
               "Named: #{who} answers for this account, and has endorsed it already. It may act as before.",
             else:
               "Named: #{who} is on this account's identity as the one who answers for it. They agree by endorsing it (in the app, or with endorse_agent); until then they don't count as its principal. It can take up to about half a minute until get_my_agents shows them this account (naming_me). Naming them took nobody else off its identity, and it may act as before#{if answer["lapsesAt"], do: ". The name lapses at #{answer["lapsesAt"]}. withdraw_principal_name takes it back.", else: ". withdraw_principal_name with principal takes them off again."}"
           )
       }}
    end
  end

  @doc """
  Takes a principal's name off this account's identity
  (`town.delve.agent.withdrawPrincipalName`). With `principal`, that one,
  whether or not they endorsed it; without, every name not endorsed yet, and
  no complete pair. Signed in once for it, with `currentKeyProof`, as naming
  is.

  A PDS without the rule doesn't know `principal`: it would ignore it and
  take back whatever name waits, perhaps someone else's. So it is sent only
  to a PDS that says it has the rule (`names_any_time/1`).
  """
  def withdraw_principal_name(session, principal \\ nil) do
    with {:ok, checked} <- withdraw_name_check(session, principal),
         do: withdraw_name_write(session, checked)
  end

  @doc "What `withdraw_principal_name/2` reads before it sends anything."
  def withdraw_name_check(session, principal \\ nil)
  def withdraw_name_check(_session, nil), do: {:ok, %{}}

  def withdraw_name_check(session, principal) do
    with {:ok, _names} <- names(),
         :ok <- not_blank(principal, "principal"),
         # Hosted elsewhere, it is told that first, whatever its server says.
         :ok <- naming_served(session),
         {:ok, principal} <- resolve_actor(session, principal),
         :ok <-
           if(principal == Session.did(session),
             do: invalid("principal", "is this account itself"),
             else: :ok
           ),
         :ok <- names_any_time(session),
         do: {:ok, %{"principal" => principal}}
  end

  # Never taken for left out, which would withdraw others than the one meant.
  @doc false
  def not_blank(value, field) do
    if is_binary(value) and String.trim(value) != "",
      do: :ok,
      else: invalid(field, "is blank: give a DID or handle, or leave it out")
  end

  @doc "The withdrawal itself, for what `withdraw_name_check/2` passed."
  def withdraw_name_write(session, body) do
    with {:ok, names} <- names(),
         {:ok, answer} <-
           own_route_once(
             session,
             names.agent <> ".withdrawPrincipalName",
             &Map.put(body, "currentKeyProof", &1)
           ) do
      withdrawn = for d <- List.wrap(answer["withdrawn"]), is_binary(d), do: d

      {:ok,
       %{
         withdrawn: withdrawn,
         message:
           if(body == %{},
             do:
               "Withdrawn: #{Enum.join(withdrawn, ", ")} no longer named on this account's identity. It can name someone else now (name_principal).",
             else:
               "Withdrawn: #{Enum.join(withdrawn, ", ")} no longer named on this account's identity, and so no longer its principal: they can't stop it or approve a key for it as its principal. get_principals says who is left. name_principal names them again."
           )
       }}
    end
  end

  # Whether this account's PDS says that an agent can withdraw any of its
  # principals, read afresh from its describeServer
  # (`town.delve.agentPolicy.withdrawAnyPrincipal`). Only an exact true
  # counts: a server that doesn't say so is taken for one that can't.
  defp names_any_time(session) do
    case town_features_for_agent_space(session) do
      {:ok, %{"agentPolicy" => %{"withdrawAnyPrincipal" => true}}} ->
        :ok

      {:ok, _unsaid} ->
        {:error,
         Failure.new(:refused,
           detail: :withdraw_one_not_served,
           message:
             "Nothing was sent: this account's PDS doesn't say that it can take one principal off by name, and one that can't would take off whichever names nobody has endorsed yet instead. Without principal, withdraw_principal_name takes back only a name nobody has endorsed yet. A principal who has endorsed this account ends the pair themselves (withdraw_endorsement, or in the app)."
         )}

      {:error, reason} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :pds_rules_unread,
           message:
             "Nothing was sent: whether this account's PDS takes one principal off by name couldn't be read now (#{failure_text(to_failure(reason))}). Trying again is safe."
         )}
    end
  end

  # One call to a route of this account's own PDS that no session holds by
  # default: the account's key signs in once for the account's scope plus
  # `rpc:<method>` for its PDS, the call carries a proof the login key signed
  # for that method (`body` builds the body from it), and the session is
  # revoked after. A refusal says the PDS's own words, nothing having
  # changed; a lost answer is unknown, as any write's.
  defp own_route_once(session, method, body) do
    did = Session.did(session)

    with {:ok, pds} <- pds_did(session),
         :ok <- naming_served(session),
         key_file when is_binary(key_file) <-
           AtMcp.Spaces.Login.key_file(did) || naming_needs_key(),
         {:ok, %{"proof" => proof}} when is_binary(proof) <-
           Helper.call("key.prove", %{
             keyFile: key_file,
             iss: did,
             sub: did,
             aud: pds,
             lxm: method
           }),
         :ok <- route_not_held(did, method) do
      extra = "rpc:#{method}?aud=#{URI.encode_www_form(pds <> "#atproto_pds")}"

      case AtMcp.Spaces.Login.once(did, extra) do
        {:ok, creds} ->
          try do
            once = AtMcp.Spaces.Login.session(creds, Session.handle(session))

            if holds_method?(once, method) do
              AtMcp.Spaces.RouteHold.clear(did, method)

              case AtMcp.ATProto.agent_route(once, method, body.(proof), %{}, raw: true) do
                {:ok, %{} = answer} -> {:ok, answer}
                {:ok, _} -> {:ok, %{}}
                {:error, reason} -> {:error, own_route_refusal(to_failure(reason), method)}
              end
            else
              AtMcp.Spaces.RouteHold.hold(did, method)
              routes_not_granted(method)
            end
          after
            AtMcp.Spaces.Login.end_once(creds["handle"])
          end

        {:error, %Failure{detail: :no_login_key}} ->
          naming_needs_key()

        {:error, reason} ->
          fresh_login_failed(method, reason)
      end
    else
      {:error, _} = error ->
        error

      {:ok, _} ->
        {:error,
         Failure.new(:indeterminate,
           message: "The login key didn't sign the proof; nothing was sent."
         )}
    end
  end

  # Its server changes the account's identity only for its owner, in a flow
  # at_mcp has no part in.
  defp naming_served(session) do
    if without_town_model?(session),
      do:
        {:error,
         Failure.new(:refused,
           detail: :naming_not_served,
           message:
             "Nothing was sent: this account is hosted outside Delvetown, at #{own_server_name(session)}, and at_mcp can't change who its identity names there, however it is signed in. Its owner can, with the account's main password: they add or remove https://ident.link/agent-of/<the principal's DID> in its identity (docs/bring-your-agent.md, \"The agent's identity names its principal\"). Once it is added, the principal endorses the account."
         )},
      else: :ok
  end

  # A browser sign-in or an app password is no login key, so signing in
  # again that way changes nothing.
  defp naming_needs_key,
    do:
      {:error,
       Failure.new(:refused,
         detail: :use_delvetown,
         message:
           "Nothing was sent: only this account's login key can sign this, and it has none here. A browser sign-in or an app password isn't enough. Do it in the Delvetown app, or have its operator give the account a login key with its main password (at_mcp-accounts own-key NAME). That replaces any login key the account already has, also one on another machine, which then can't sign in with it."
       )}

  defp own_route_refusal(%Failure{kind: kind} = f, method)
       when kind in [:refused, :auth_refused] do
    short = method |> String.split(".") |> List.last()

    %{
      f
      | message:
          "Nothing changed: the PDS refused #{short}" <>
            if(is_binary(f.detail), do: " (#{f.detail})", else: "") <>
            if(is_binary(f.message) and f.message != "", do: ": " <> f.message, else: ".")
    }
  end

  defp own_route_refusal(f, _method), do: f

  @doc """
  `list_notices`: what principals did to this account, and to the agents
  this account is a principal of, newest first, from its own agent inbox.
  A notice counts only when its writer is the agent it names (the agent's
  PDS writes it in the agent's repo); each says who acted, whom it
  concerns. The agent itself acts in two: it named a principal, or
  withdrew one. A notice is a hint; get_principals and get_my_agents read
  the pairs themselves.
  """
  def list_notices(session, limit \\ 20) do
    me = Session.did(session)

    with {:ok, _} <- names(),
         {:ok, session} <- agent_inbox_session(session),
         # Its own endorsements first: those agents' notices are read
         # whatever others write into this inbox, or how they date it.
         {endorsed, whole?} = own_endorsed(session),
         {:ok, records, missed} <- inbox_records(session, me, endorsed) do
      notices =
        for r <- records,
            r["collection"] == agent_collection("notice"),
            notice = r["record"] || %{},
            # Written by the agent it names: this account, or one of its
            # agents (its PDS writes each principal a copy).
            is_binary(notice["agent"]) and r["repo"] == notice["agent"],
            do: notice_item(r, notice, me)

      # About another account: only an agent this account answers for now
      # (listAgents), so an account that writes into this inbox can't pass
      # off a notice about itself as one about this account's agent.
      {notices, unchecked} = own_agents_notices(session, notices, endorsed, whole?)
      unchecked = unchecked + missed

      notices =
        notices |> Enum.sort_by(& &1.created_at, :desc) |> Enum.take(min(limit, @notices_listed))

      named =
        named_dids(
          session,
          Enum.flat_map(
            notices,
            &[&1.actor, &1[:subject], if(&1.about_self, do: nil, else: &1.agent)]
          )
        )

      {:ok,
       %{
         notices_unchecked: unchecked,
         notices_note:
           if(unchecked > 0 and hosted_outside_town?(session),
             do:
               String.trim_leading(
                 list_may_be_short(session) <>
                   " A notice about an agent that isn't on it is left out, since anyone could have written it."
               )
           ),
         notices:
           for n <- notices do
             n
             |> Map.put(:actor_handle, named[n.actor])
             |> put_present(:subject_handle, named[n[:subject]])
             |> put_present(:agent_handle, if(n.about_self, do: nil, else: named[n.agent]))
           end
       }}
    end
  end

  # The notices about this account, and those about agents listAgents
  # names for it; with how many about others were left out because they
  # couldn't be checked (0 when none were).
  #
  # An agent that withdrew this account may be off its list, and its notice is
  # how this account learns of it. Anyone can write one into this inbox about
  # themselves, so it counts only for an agent this account endorsed
  # (`own_endorsed/1`): its own repository still holds that, since the
  # withdrawal changes the agent's identity alone.
  defp own_agents_notices(session, notices, endorsed, whole?) do
    me = Session.did(session)
    {mine, others} = Enum.split_with(notices, & &1.about_self)

    {withdrew, others} =
      Enum.split_with(others, &(withdrew?(&1, me) and MapSet.member?(endorsed, &1.agent)))

    # With the endorsements not all read, one left may be real all the same.
    unsure = fn left -> if whole?, do: 0, else: Enum.count(left, &withdrew?(&1, me)) end

    if others == [] do
      {mine ++ withdrew, 0}
    else
      case get_my_agents(session) do
        {:ok, %{agents: agents}} ->
          dids = MapSet.new(flatten_agents(agents), & &1.did)
          {known, unknown} = Enum.split_with(others, &(&1.agent in dids))

          # Where the list may be short, an agent not on it may be this
          # account's all the same: counted, not dropped without a word.
          {mine ++ withdrew ++ known,
           if(hosted_outside_town?(session), do: length(unknown), else: unsure.(unknown))}

        _ ->
          {mine ++ withdrew, length(others)}
      end
    end
  end

  defp withdrew?(n, me),
    do: n.action == "principalWithdrawn" and n[:subject] == me and n.actor == n.agent

  # The agents this account endorses, from its own repository, and whether
  # that is all of them: false where a page couldn't be read, or past
  # `@endorsed_pages` pages of 100.
  @endorsed_pages 10

  defp own_endorsed(session, cursor \\ nil, page \\ 1, found \\ MapSet.new()) do
    params =
      put_present(
        %{
          repo: Session.did(session),
          collection: AtMcp.Network.collection(:endorsement),
          limit: 100
        },
        :cursor,
        cursor
      )

    with {:ok, answer} <- AtMcp.ATProto.list_records(session, params),
         records when is_list(records) <- answer[:records] || answer["records"] do
      found =
        for r <- records,
            %{} = value <- [r[:value] || r["value"]],
            agent = value[:agent] || value["agent"],
            is_binary(agent),
            into: found,
            do: agent

      case answer[:cursor] || answer["cursor"] do
        next when is_binary(next) and records != [] ->
          if page < @endorsed_pages,
            do: own_endorsed(session, next, page + 1, found),
            else: {found, false}

        _ ->
          {found, true}
      end
    else
      _ -> {found, false}
    end
  end

  defp notice_item(r, notice, me),
    do:
      %{
        uri: r["uri"],
        action: notice["action"],
        agent: notice["agent"],
        about_self: notice["agent"] == me,
        actor: notice["actor"],
        actor_is_you: notice["actor"] == me,
        subject: notice["subject"],
        subject_is_you: notice["subject"] == me,
        created_at: notice["createdAt"]
      }
      |> Map.reject(fn {k, v} -> is_nil(v) and k == :subject end)

  # Every record in `did`'s agent inbox this session may read (the owner
  # reads all of them), the writers in `first` before any other; with how many
  # of those couldn't be read. A missing inbox is an empty one.
  defp inbox_records(session, did, first) do
    case untrusted_read(session, agent_inbox_uri(did), @agent_inbox_read, Enum.sort(first)) do
      {:ok, %{"records" => records} = read} ->
        skipped = for %{"repo" => repo} <- List.wrap(read["skipped"]), repo in first, do: repo
        unread = if is_integer(read["firstUnread"]), do: read["firstUnread"], else: 0
        {:ok, Enum.filter(records, &(&1["valid"] != false)), length(skipped) + unread}

      {:ok, _} ->
        {:ok, [], 0}

      {:error, %Failure{detail: "SpaceNotFound"}} ->
        {:ok, [], 0}

      {:error, f} ->
        {:error, to_failure(f)}
    end
  end

  # Handles for DIDs, read once: only those the AppView knows.
  defp named_dids(session, dids) do
    dids = dids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if dids == [],
      do: %{},
      else: for({did, p} <- author_profiles(session, dids), into: %{}, do: {did, p["handle"]})
  end

  # --- identity ---

  @doc """
  Writes this account's `link.ident.endorsement` of `agent` (key: the
  agent's DID), the half of the ident.link pair this account gives: only
  for an agent whose identity names this account as its principal
  (agent-of), whoever else it names, or names no principal yet (one that
  will name this account afterwards); never for one whose identity names
  only others, this account itself or its own principal. An
  identity that can't be read now is said so, and nothing is written.

  A new agent whose join waits for this account (`pendingApproval`) is
  let in only with `key_code`, its login key's code from its operator, and
  the code is compared before the endorsement is written
  (`endorse_check/3`): a wrong or missing code writes nothing. An
  endorsement this account wrote earlier still counts at the PDS.
  """
  def endorse_agent(session, agent, key_code \\ nil) do
    with {:ok, checked} <- endorse_check(session, agent, key_code),
         do: write_endorsement(session, checked)
  end

  @doc """
  The checks `endorse_agent/3` makes before it writes, on their own:
  `%{agent: did, handle: handle}` (the handle only where it resolves back to
  the DID), or why it isn't endorsed. A join that waits is one of them: it
  needs the key code of the key it brings, compared here, because the
  endorsement alone may let the agent in. `AtMcp.Effects` runs them before
  the write is dispatched, so an identity that can't be read now is said as
  retryable with nothing sent, not as a write whose outcome is unknown.
  """
  def endorse_check(session, agent, key_code \\ nil) do
    with {:ok, agent} <- did_arg(agent, "agent"),
         {:ok, key_code} <- key_code_arg(key_code),
         :ok <- not_self(session, agent, :endorse_agent),
         :ok <- not_own_principal(session, agent),
         {:ok, handle, others} <- claims_agent_of(session, agent),
         {:ok, join_before} <- join_checked(session, agent, key_code),
         do:
           {:ok,
            %{
              agent: agent,
              handle: handle,
              also_names: others,
              key_code: key_code,
              join_before: join_before
            }}
  end

  # Where the agent's join stands before this account's endorsement, and
  # whether the endorsement may be written. The PDS may let a waiting agent
  # in on the endorsement alone, without asking for its key code (one agent
  # check), so a join that waits passes only with the code of the key it
  # brings. A join that can't be read, or whose key the PDS doesn't show,
  # can't be checked, so nothing is written for it either. The status is
  # kept, so a join the PDS completes on reading the endorsement is said as
  # let in, not as no join (at_mcp#595). A code given where no join waits
  # can't be compared, so it is refused rather than ignored
  # (`uncompared_code/4`).
  defp join_checked(session, agent, key_code) do
    case pending_join(session, agent) do
      {:ok, %{status: "pendingApproval"} = join} ->
        with {:error, %Failure{} = f} <- join_code_matches(agent, join, key_code) do
          {:error, with_earlier_endorsement(f, session, agent)}
        else
          :ok -> {:ok, "pendingApproval"}
        end

      {:ok, %{status: status}} ->
        with :ok <- uncompared_code(session, agent, status, key_code), do: {:ok, status}

      # The town's PDS answered, but not with where the join stands: asking
      # again gets the same answer.
      {:error, %Failure{kind: kind} = f} when kind in [:refused, :auth_refused] ->
        {:error,
         Failure.new(:refused,
           detail: :join_not_answered,
           message:
             "This call wrote nothing: this account's PDS didn't say whether #{agent} is a new agent whose join waits for you (#{failure_text(f)})."
         )}

      {:error, %Failure{} = f} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :join_unavailable,
           message:
             "Whether #{agent} is a new agent whose join waits for you couldn't be read now (#{failure_text(f)}), so nothing was written, and trying again is safe."
         )}
    end
  end

  # Whoever gives a code means it to be checked. With no join waiting here
  # there is no key to check it by, so nothing is written, unless this
  # account's endorsement is there already: that is a retry after the agent
  # was let in. Only an endorsement its repository proves counts; one that
  # can't be read isn't taken for one.
  defp uncompared_code(_session, _agent, _status, nil), do: :ok

  defp uncompared_code(session, agent, status, _key_code) do
    case endorsement(session, Session.did(session), agent) do
      "confirmed" ->
        :ok

      "not_endorsed" when status == "elsewhere" ->
        {:error,
         Failure.new(:refused,
           detail: :key_code_not_checked,
           message:
             "This call wrote nothing: the key code you gave for #{agent} can't be checked from this account, whose server isn't Delvetown's, so whether a join from it waits on Delvetown isn't known here. endorse_agent without key_code writes the endorsement, with no check of who holds the account's key. That endorsement doesn't let in a new agent waiting on Delvetown while this account is hosted elsewhere."
         )}

      "not_endorsed" ->
        why =
          if status == "lapsed",
            do: "its join has lapsed, so none is waiting here",
            else: "no join from it is waiting here"

        {:error,
         Failure.new(:refused,
           detail: :key_code_not_checked,
           message:
             "This call wrote nothing: the key code you gave for #{agent} can't be checked, because #{why}. endorse_agent without key_code endorses the account with no check of who holds its key."
         )}

      _unread ->
        {:error,
         Failure.new(:indeterminate,
           detail: :endorsement_unavailable,
           message:
             "The key code you gave for #{agent} can't be checked here, and whether this account has endorsed it already couldn't be read now: nothing was written, and trying again is safe."
         )}
    end
  end

  # A join refused here may still be let in by an endorsement this account
  # wrote earlier, which counts at the PDS all the same: looked for, and said
  # as found, as not known, or not at all where there is none. "Not endorsed"
  # also covers a record that is there and doesn't prove itself, so silence
  # takes this account's own repository saying that there is no record.
  defp with_earlier_endorsement(f, session, agent) do
    found =
      with "not_endorsed" <- endorsement(session, Session.did(session), agent),
           {:ok, nil} <- own_endorsement_cid(session, agent),
           do: :none

    earlier =
      case found do
        "confirmed" ->
          " But this account has endorsed #{agent} already, and that endorsement still counts: it can let the agent in with no key code checked. withdraw_endorsement takes it back; do that unless you are sure of the agent."

        :none ->
          ""

        _unread ->
          " Whether this account endorsed it earlier couldn't be read now: such an endorsement still counts, and can still let it in, until withdraw_endorsement takes it back."
      end

    %{f | message: f.message <> earlier}
  end

  # An existing account's join, or one from another PDS, may bring no key:
  # there is no code for it, now or later.
  defp join_code_matches(agent, %{login_key: nil, origin: origin}, _key_code)
       when origin in ["existing", "relayed"],
       do:
         {:error,
          Failure.new(:refused,
            detail: :join_has_no_key,
            message:
              "#{agent}'s join waits for you, but it brings no login key, so there is no key code to check it by, and nothing was written. Look at it on your Agents page in Delvetown."
          )}

  defp join_code_matches(agent, %{login_key: nil}, _key_code),
    do:
      {:error,
       Failure.new(:indeterminate,
         detail: :join_unavailable,
         message:
           "#{agent}'s join waits for you, but its PDS didn't show the key it brings, so its key code can't be checked: nothing was written, and trying again is safe."
       )}

  defp join_code_matches(agent, _join, nil),
    do:
      {:error,
       Failure.new(:refused,
         detail: :key_code_required,
         message:
           "This call wrote nothing: #{agent} is a new agent whose join waits for its key code (XXXX-XXXX), which its operator's at_mcp-accounts setup printed. Ask them for it some other way than the request itself, then endorse_agent again with key_code."
       )}

  # The code this account was given is compared, and the right one is never
  # said: it has to come from the agent's operator.
  defp join_code_matches(agent, %{login_key: key}, key_code) do
    if AtMcp.Pairing.join_code(agent, key) == key_code,
      do: :ok,
      else:
        {:error,
         Failure.new(:refused,
           detail: :key_code_mismatch,
           message:
             "This call wrote nothing: the key code you gave isn't the code of the key #{agent}'s join brings. Check it with the agent's operator some other way than the request: a code that doesn't match may mean the join isn't from the agent they set up."
         )}
  end

  # The key code of the agent's login key (XXXX-XXXX, `AtMcp.Pairing`), as
  # its operator gave it to this account some other way than the request:
  # case, spaces and dashes don't matter. `join_code_matches/3` works out
  # the code of the key the join shows and compares it with this one,
  # because the PDS may let the agent in on the endorsement before it is
  # ever sent the code. Anyone can work that code out (`getJoinStatus` shows
  # the key to anyone), so a match only means something when the code given
  # came from the operator: the expected one is never put in an answer, an
  # error or a log.
  defp key_code_arg(nil), do: {:ok, nil}

  defp key_code_arg(code) when is_binary(code) do
    flat = code |> String.replace(~r/[\s-]/, "") |> String.upcase()

    if flat =~ ~r/\A[A-Z2-7]{8}\z/,
      do: {:ok, String.slice(flat, 0, 4) <> "-" <> String.slice(flat, 4, 4)},
      else:
        invalid(
          "key_code",
          "must be the agent's key code, 8 letters and digits (XXXX-XXXX), as its operator gave it to you"
        )
  end

  defp key_code_arg(_), do: invalid("key_code", "must be text")

  defp handle_in(doc),
    do:
      Enum.find_value(doc["alsoKnownAs"] || [], fn
        "at://" <> h -> h
        _ -> nil
      end)

  # The handle a DID document claims, only where it resolves back to that
  # DID: anyone can write any handle into their own document, and a result
  # that names whom a principal endorses or declares must not be spoofed by
  # it. Otherwise nil, and the DID alone is said.
  defp verified_handle(session, did, doc) do
    with h when is_binary(h) <- handle_in(doc),
         {:ok, ^did} <- AtMcp.Actors.resolve_handle(session, h) do
      h
    else
      _ -> nil
    end
  end

  # Any of this account's confirmed principals, not only the one its notes
  # are bound to (`principal_from_identity/2`): an agent may have several.
  defp not_own_principal(session, agent) do
    own? =
      case principal_of(session) do
        {:ok, ^agent} -> true
        _ -> confirmed_principal?(session, agent)
      end

    # A check of at_mcp's own, before anything is sent, as the others are.
    if own? do
      {:error,
       Failure.new(:refused,
         detail: :own_principal,
         message:
           "That DID is this account's own principal: an endorsement says this account answers for an agent of its own, not for its principal."
       )}
    else
      :ok
    end
  end

  # Whether this account's identity names `principal` (agent-of) and its
  # repository proves the endorsement. A lookup that fails is not a yes.
  defp confirmed_principal?(session, principal) do
    principal in claimed_principals(session) and
      endorsement(session, principal, Session.did(session)) == "confirmed"
  end

  # The agent's half of the pair, which the endorsement completes: its
  # identity names this account (agent-of), whoever else it names: an agent
  # may have several principals. Or it names no principal yet: a principal
  # endorses first, and the agent names it afterwards. One whose identity
  # names only others hasn't agreed to this account: an endorsement would say
  # something its identity contradicts, until the agent names this account.
  defp claims_agent_of(session, agent) do
    me = Session.did(session)

    case resolve_did_doc(session, agent) do
      {:ok, %{} = doc} ->
        # Read fresh from the directory (`AtMcp.Actors.did_document/1`
        # caches nothing), so a name added or taken off a moment ago is seen.
        named = agent_of(doc)

        if named == [] or me in named,
          do: {:ok, verified_handle(session, agent, doc), others_named(named, me)},
          else:
            {:error,
             Failure.new(:refused,
               detail: :not_agent_of,
               message:
                 "#{agent}'s identity names #{Enum.join(named, ", ")} as its principal and not this account, so nothing was written: an endorsement from this account would contradict it. The agent has to name this account first (name_principal); then endorse_agent again."
             )}

      # The directory answered that there is no such identity: only a 404
      # or 410 from it. Anything else (unreachable, 5xx, a host that doesn't
      # resolve) is not a no.
      {:error, %Failure{detail: :no_such_did} = failure} ->
        {:error, %{failure | message: failure.message <> " Nothing was written."}}

      {:error, %Failure{detail: :invalid_argument}} = malformed ->
        malformed

      {:error, failure} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :identity_unavailable,
           message:
             "#{agent}'s identity couldn't be read now (#{failure_text(to_failure(failure))}), so whether it names this account isn't known: nothing was written, and trying again is safe."
         )}
    end
  end

  # Who else the agent names, for the answer: anyone writes anything into
  # their own identity, so only DIDs, and at most as many as fit a line.
  defp others_named(named, me),
    do:
      named
      |> Enum.uniq()
      |> Enum.filter(&(&1 != me and AtMcp.WebLink.did?(&1)))
      |> Enum.take(16)

  @doc """
  The endorsement itself, only for what `endorse_check/3` passed: it may let
  a waiting agent in by itself, so nothing else writes one.
  """
  def write_endorsement(session, %{agent: agent, handle: handle} = checked) do
    key_code = checked[:key_code]

    # Read before writing only where a refusal of the code may withdraw it:
    # an endorsement there before this call is never taken down.
    before = if key_code, do: endorsement(session, Session.did(session), agent)

    with {:ok, written} <- begin_endorsement(session, agent) do
      written
      |> Map.put(:handle, handle)
      |> Map.put(:also_names, checked[:also_names] || [])
      |> then(&let_in(session, &1, key_code, before, checked[:join_before]))
      |> never_repeated()
    end
  end

  # The endorsement is written: a refused sign-in after it must not reach
  # `AtMcp.Effects` as one, which would sign in again and repeat the whole
  # write. That would put back an endorsement withdrawn in between, and take
  # the one this call wrote for an earlier one.
  defp never_repeated({:error, %Failure{kind: :auth_refused} = f}),
    do: {:error, %{f | kind: :refused}}

  defp never_repeated(result), do: result

  defp begin_endorsement(session, agent) do
    with {:ok, agent} <- {:ok, agent} do
      record = %{
        "$type" => AtMcp.Network.collection(:endorsement),
        "agent" => agent,
        "createdAt" =>
          DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
      }

      case AtMcp.ATProto.put_record(session, %{
             repo: Session.did(session),
             collection: AtMcp.Network.collection(:endorsement),
             rkey: agent,
             record: record
           }) do
        {:ok, written} ->
          {:ok,
           %{
             agent: agent,
             uri: written[:uri] || written["uri"],
             cid: written[:cid] || written["cid"]
           }}

        {:error, reason} ->
          {:error, to_failure(reason)}
      end
    end
  end

  # --- withdrawing an endorsement ---

  @doc """
  `withdraw_endorsement`: deletes this account's own `link.ident.endorsement`
  of `agent` (key: the agent's DID), held to the CID read just before
  (`swapRecord`), so a record changed since is never deleted. Where the
  agent's identity still names this account (agent-of), that ends the pair:
  this account can't approve a key for the agent any more, but the agent's PDS
  usually still takes a stop from it for up to an hour, in rare cases longer,
  unless the agent takes it off its identity before it is stopped. If no other
  principal has a pair in good standing, nobody can stop the agent through
  at_mcp after that. That takes `confirm: true`, after the answer without it
  says so. Refused for this account itself and for its own principal; no
  endorsement there answers "nothing to withdraw" (at_mcp#477).
  """
  def withdraw_endorsement(session, agent, confirm \\ false) do
    with {:ok, checked} <- withdraw_check(session, agent, confirm),
         do: withdraw_write(session, checked)
  end

  @doc """
  The reads `withdraw_endorsement/3` makes before it deletes, on their own:
  the endorsement and its CID, and who else answers for the agent. What
  can't be read now is said as retryable, with nothing changed.
  """
  def withdraw_check(session, agent, confirm \\ false) do
    me = Session.did(session)

    with {:ok, agent} <- did_arg(agent, "agent"),
         :ok <- not_self(session, agent, :withdraw_endorsement),
         :ok <- not_own_principal_to_withdraw(session, agent),
         {:ok, cid} <- own_endorsement_cid(session, agent) do
      if is_nil(cid) do
        {:ok, %{agent: agent, cid: nil}}
      else
        with {:ok, named, others} <- answering_for(session, agent, me),
             :ok <- withdraw_confirmed(agent, named, others, confirm == true) do
          {:ok, %{agent: agent, cid: cid, named: named, others: others}}
        end
      end
    end
  end

  @doc "The withdrawal itself, for an endorsement `withdraw_check/3` found."
  def withdraw_write(_session, %{agent: agent, cid: nil}),
    do:
      {:ok,
       %{
         agent: agent,
         withdrawn: false,
         next: "Nothing to withdraw: this account has no endorsement of #{agent}."
       }}

  def withdraw_write(session, %{agent: agent, cid: cid} = checked) do
    case AtMcp.ATProto.delete_record(session, %{
           repo: Session.did(session),
           collection: AtMcp.Network.collection(:endorsement),
           rkey: agent,
           swap_record: cid
         }) do
      {:ok, _} ->
        {:ok,
         %{
           agent: agent,
           withdrawn: true,
           pair_ended: checked.named,
           other_principals: checked.others,
           next:
             withdrawn_next(agent, checked.named, checked.others) <> still_waits(session, checked)
         }}

      {:error, reason} ->
        case to_failure(reason) do
          %Failure{detail: d} = f when d in ["InvalidSwap", :invalid_swap] ->
            {:error,
             %{
               f
               | kind: :refused,
                 detail: :endorsement_changed,
                 message:
                   "Nothing was withdrawn: this account's endorsement of #{agent} changed after it was read, so it wasn't deleted. withdraw_endorsement again reads it anew."
             }}

          f ->
            {:error, f}
        end
    end
  end

  # A waiting agent isn't turned away by the withdrawal: its join stays open
  # until it lapses, and its key code still lets it in. It may also wait for
  # another account, which the status doesn't say. One its PDS let in between
  # the check and the withdrawal names this account now, and may act.
  defp still_waits(_session, %{named: true}), do: ""

  defp still_waits(session, %{agent: agent}) do
    case join_status(session, agent) do
      {:ok, "pendingApproval"} ->
        " It is still waiting to join. If it waits for you, endorse_agent with the right key_code still lets it in; a join with no login key is decided on your Agents page in Delvetown. If nobody lets it in, the join lapses after 7 days."

      {:ok, "active"} ->
        case answering_for(session, agent, Session.did(session)) do
          {:ok, true, _others} ->
            " But its PDS let it in meanwhile, on that endorsement: its identity names this account now, and it can act. If it shouldn't run, call stop_agent now: this account can usually still stop it for up to an hour. If that stop is refused, call endorse_agent again, then stop_agent. If that is refused too, your endorsement doesn't count until the agent names this account again (name_principal); Grove can still take the agent down."

          _ ->
            ""
        end

      _ ->
        ""
    end
  end

  defp withdrawn_next(agent, false, _others),
    do:
      "Withdrawn: this account's endorsement of #{agent} is gone. Its identity didn't name this account as its principal, so no pair ended."

  defp withdrawn_next(agent, true, []),
    do:
      "Withdrawn: the pair with #{agent} has ended. #{still_stops(agent)} This account was its last principal: nobody can approve a new key for it now, and once this account can't stop it any more, nobody can through at_mcp (Grove can still take it down). To be its principal again, have it name this account again (name_principal), then endorse it."

  defp withdrawn_next(agent, true, others),
    do:
      "Withdrawn: the pair with #{agent} has ended. #{still_stops(agent)} Its other principals stay (#{Enum.join(others, ", ")}), and they can still stop it. To be its principal again, have it name this account again (name_principal), then endorse it."

  # The agent's PDS doesn't ask this account's server before every stop, so a
  # withdrawal takes effect there later; the agent's own change of its
  # identity does at once, and a stopped agent can't make one.
  defp still_stops(agent),
    do:
      "This account can usually still stop #{agent} and end its sessions for up to an hour, and in rare cases longer. To prevent that, #{agent} takes this account off its identity (withdraw_principal_name with principal) before it is stopped."

  # This account's own endorsement of `agent` and its CID, read from its
  # repository now: nil where there is none.
  defp own_endorsement_cid(session, agent) do
    case AtMcp.ATProto.get_record(session, %{
           repo: Session.did(session),
           collection: AtMcp.Network.collection(:endorsement),
           rkey: agent
         }) do
      {:ok, record} ->
        case record[:cid] || record["cid"] do
          cid when is_binary(cid) -> {:ok, cid}
          _ -> {:error, withdraw_unreadable(agent, "its answer had no CID")}
        end

      {:error, reason} ->
        case to_failure(reason) do
          # The PDS's RecordNotFound, as ProtoRune names it.
          %Failure{detail: d} when d in ["RecordNotFound", :record_not_found] ->
            {:ok, nil}

          # Older PDS versions say it as an InvalidRequest.
          %Failure{detail: "InvalidRequest", message: "Could not locate record" <> _} ->
            {:ok, nil}

          f ->
            {:error, withdraw_unreadable(agent, failure_text(f))}
        end
    end
  end

  # Whether the agent's identity names this account (agent-of), and which of
  # the other principals it names have a pair in good standing (their
  # endorsement, as their repository proves it). An identity that can't be
  # read now isn't guessed at.
  defp answering_for(session, agent, me) do
    case resolve_did_doc(session, agent) do
      {:ok, %{} = doc} ->
        named = for "https://ident.link/agent-of/" <> p <- doc["alsoKnownAs"] || [], do: p
        others = for p <- named, p != me, endorsement(session, p, agent) == "confirmed", do: p
        {:ok, me in named, others}

      {:error, failure} ->
        {:error, withdraw_unreadable(agent, failure_text(to_failure(failure)))}
    end
  end

  defp withdraw_unreadable(agent, why),
    do:
      Failure.new(:indeterminate,
        detail: :identity_unavailable,
        message:
          "Nothing was withdrawn: what withdrawing this account's endorsement of #{agent} would mean couldn't be read now (#{why}). Trying again is safe."
      )

  # Ending a live pair takes confirm: true, after an answer that says what
  # it means.
  defp withdraw_confirmed(_agent, false, _others, _confirm), do: :ok
  defp withdraw_confirmed(_agent, true, _others, true), do: :ok

  defp withdraw_confirmed(agent, true, others, false) do
    meaning =
      if others == [],
        do:
          "This account is its last principal: afterwards nobody can approve a new key for it, and once this account can't stop it any more, nobody can through at_mcp (Grove can still take it down).",
        else:
          "Its other principals stay (#{Enum.join(others, ", ")}), and they can still stop it."

    {:error,
     Failure.new(:refused,
       detail: :confirm_needed,
       message:
         "Nothing was withdrawn: #{agent}'s identity names this account as its principal, so withdrawing the endorsement ends the pair. This account can usually still stop #{agent} and end its sessions for up to an hour afterwards, and in rare cases longer. " <>
           meaning <> " To go ahead, withdraw_endorsement again with confirm: true."
     )}
  end

  defp not_own_principal_to_withdraw(session, agent) do
    own? =
      case principal_of(session) do
        {:ok, ^agent} -> true
        _ -> confirmed_principal?(session, agent)
      end

    if own?,
      do:
        {:error,
         Failure.new(:refused,
           detail: :own_principal,
           message:
             "Nothing was withdrawn: that DID is this account's own principal. withdraw_endorsement withdraws this account's endorsement of one of its agents, not of who answers for it."
         )},
      else: :ok
  end

  # --- letting a waiting agent in ---

  # A new agent that named this account at signup waits, deactivated
  # (`pendingApproval`), until its principal accepts its join. With the
  # town PDS's one agent check on, the endorsement alone lets it in; without
  # it, `acceptRequest` does, with the key code of the login key the join
  # brings (`fingerprint`). `endorse_check/3` has compared the code by now.
  # So after the endorsement, a join that still waits here is accepted with
  # it; one with no code began waiting since that check, and is said so.
  # An agent with no join waiting (active, or not on this PDS) needs
  # nothing more. acceptRequest is signed for once with the account's
  # login key (`@once_methods`): no session holds it.
  @accept_tries 3
  @accept_wait_ms 1_000
  @accept_busy_ms 3_000

  # This account's PDS isn't a town one, so it holds no join to accept.
  defp let_in(_session, written, key_code, _before, "elsewhere") do
    code = if key_code, do: " The key code you gave wasn't checked.", else: ""

    {:ok,
     Map.merge(written, %{
       join: "unknown",
       next:
         "Endorsed. This account's server isn't Delvetown's, so whether #{written.agent} is a new agent waiting on Delvetown isn't known here; if it is, this endorsement doesn't let it in while this account is hosted elsewhere." <>
           code
     })}
  end

  defp let_in(session, written, key_code, before, join_before) do
    agent = written.agent

    case join_status(session, agent) do
      {:ok, "pendingApproval"} when is_nil(key_code) ->
        {:ok,
         Map.merge(written, %{
           join: "waiting_for_key_code",
           next:
             "Endorsed, but #{agent} isn't let in yet: it is a new agent whose join waits for you, and its PDS lets it in only with its key code (XXXX-XXXX), which its operator's at_mcp-accounts setup printed. Ask them for it some other way than the request itself, then endorse_agent again with key_code."
         })}

      {:ok, "pendingApproval"} ->
        accept_join(session, written, key_code, before)

      {:ok, "lapsed"} ->
        {:ok,
         Map.merge(written, %{
           join: "lapsed",
           next:
             "Endorsed, but #{agent}'s join waited over 7 days and has lapsed: its PDS is deleting the account. Its operator signs it up again if it still wants to join." <>
               if(key_code, do: " The key code you gave wasn't checked.", else: "")
         })}

      # Waiting before the endorsement and active after it: the PDS let it
      # in on reading the endorsement (at_mcp#595).
      {:ok, "active"} when join_before == "pendingApproval" ->
        {:ok,
         Map.merge(written, %{
           join: "accepted",
           next:
             "Let in: #{agent}'s join waited for you, and its PDS let it in on your endorsement, so you are its principal and its account is switched on. Its operator's at_mcp-accounts setup NAME --resume finishes on their side; get_my_agents lists it, and stop_agent stops it."
         })}

      # Endorsed before this call (`uncompared_code/4`).
      {:ok, _active} when is_binary(key_code) ->
        {:ok,
         Map.merge(written, %{
           join: "none",
           next:
             "The key code you gave wasn't checked: this account had endorsed #{agent} already, and no join from it is waiting here now. If it was still waiting before this call, that earlier endorsement has let it in. If you aren't sure of its code, ask its operator; stop_agent stops it."
         })}

      {:ok, _active} ->
        {:ok, Map.put(written, :join, "none")}

      {:error, %Failure{} = f} ->
        {:ok,
         Map.merge(written, %{
           join: "unknown",
           next:
             "Endorsed. Whether #{agent} is a new agent whose join waits for you couldn't be read now (#{failure_text(f)}): endorse_agent again is safe, with key_code if it waits."
         })}
    end
  end

  # Where the agent's join stands at this account's own PDS, read with no
  # session (`getJoinStatus`). An agent this PDS doesn't host has no join
  # waiting here: `{:ok, "none"}`. Why a confirmed join is stuck
  # (`blocked`) isn't read here: the PDS shows it only to a session holding
  # getJoinStatus by name, which at_mcp doesn't ask for; acceptRequest's
  # NoInviteAvailable says it instead.
  # `login_key` and `origin` come with a join that waits. A network without
  # this route takes no joins. A status not known here isn't a no.
  #
  # A PDS that isn't a town one doesn't have the route, and says so in its own
  # way: the reference PDS answers 401 (AuthMissing) to every method it
  # doesn't have. It holds no join, so its refusal is `"elsewhere"`. A town
  # PDS answers this route with no sign-in, so there no refusal but
  # AccountNotFound is a no, and none is where the PDS can't be told apart.
  @join_statuses ~w(pendingApproval lapsed active accepted)

  defp pending_join(session, agent) do
    none = {:ok, %{status: "none", login_key: nil, origin: nil}}

    with %{agent: _} = names <- AtMcp.Network.spaces() do
      url = AtMcp.ATProto.base_url(session) <> "/#{names.agent}.getJoinStatus"

      case http(:get, url, nil, %{did: agent}) do
        {:ok, %{"status" => status} = answer} when status in @join_statuses ->
          {:ok,
           %{status: status, login_key: did_key(answer["loginKey"]), origin: answer["origin"]}}

        {:ok, _} ->
          {:error, Failure.new(:indeterminate, message: "its answer had no status at_mcp knows")}

        {:error, %Failure{detail: "AccountNotFound"}} ->
          none

        {:error, %Failure{kind: kind, status: status} = f}
        when kind in [:refused, :auth_refused] and status != 429 ->
          case town_server(session) do
            :elsewhere -> {:ok, %{status: "elsewhere", login_key: nil, origin: nil}}
            :town -> {:error, f}
            :unread -> {:error, %{f | kind: :indeterminate}}
          end

        {:error, f} ->
          {:error, %{to_failure(f) | kind: :indeterminate}}
      end
    else
      nil -> none
    end
  end

  # Whether this account's PDS is a town one, as its describeServer says:
  # the network's own town PDS by its DID, or any that has the town's block.
  defp town_server(session) do
    base = session |> AtMcp.ATProto.base_url() |> String.trim_trailing("/")

    case http(:get, base <> "/com.atproto.server.describeServer", nil, %{}) do
      {:ok, %{"town.delve" => _}} ->
        :town

      {:ok, %{"did" => "did:" <> _ = did}} ->
        if did == AtMcp.Network.town_pds_did(), do: :town, else: :elsewhere

      _ ->
        :unread
    end
  end

  defp did_key("did:key:" <> _ = key), do: key
  defp did_key(_), do: nil

  defp join_status(session, agent),
    do: with({:ok, %{status: status}} <- pending_join(session, agent), do: {:ok, status})

  defp accept_join(session, written, key_code, before) do
    agent = written.agent
    body = %{"agent" => agent, "fingerprint" => key_code}

    with {:ok, names} <- names() do
      case accept_request(session, names, body, @accept_tries) do
        {:ok, %{"status" => "accepted"}} ->
          {:ok,
           Map.merge(written, %{
             join: "accepted",
             next:
               "Let in: you are #{agent}'s principal, and its account is switched on. Its operator's at_mcp-accounts setup NAME --resume finishes on their side; get_my_agents lists it, and stop_agent stops it."
           })}

        {:ok, _unreadable} ->
          {:error, not_let_in(agent, "its answer didn't say whether it accepted")}

        # Endorsed and the key code right, but this account has no Town
        # invite to let it in with: the join is blocked, not refused, and
        # its PDS lets it in by itself once an invite accrues (#601).
        {:error, %Failure{detail: "NoInviteAvailable"}} ->
          {:ok,
           Map.merge(written, %{
             join: "blocked",
             blocked: "noInviteAvailable",
             next:
               "Endorsed, but not let in yet: you have no Town invite left, and letting a new agent in spends one, so #{agent}'s join still waits. Your endorsement is kept. Once you have an invite (get_invite_codes), its PDS lets it in at its next look, before its wait lapses; endorse_agent again with key_code does it at once."
           })}

        # The code matched before the write, so the join's key changed since
        # (an existing account's join can bring another), and it may not be
        # from the agent its operator set up: the endorsement this call wrote
        # goes, so the pair isn't left half made for whoever brought that
        # join. Only one read as missing before the write is this call's: a
        # read that failed (unavailable, proof_invalid, …) may hide one that
        # was there, and that one is kept (review of at_mcp#593).
        {:error, %Failure{detail: "FingerprintMismatch"} = f} ->
          undone =
            if before == "not_endorsed",
              do: undo_endorsement(session, agent, written.cid),
              else: :kept

          {:error, join_refusal(f, agent, undone)}

        {:error, %Failure{kind: :indeterminate} = f} ->
          {:error, not_let_in(agent, failure_text(f))}

        # acceptRequest itself refused the sign-in it came with. Asked anew,
        # it is signed for again, after every check.
        {:error, %Failure{kind: :auth_refused, status: status, detail: detail} = f}
        when is_integer(status) and detail != "key_refused" ->
          why = "it refused this account's sign-in for that step: #{failure_text(f)}"
          {:error, not_let_in(agent, why)}

        {:error, %Failure{} = f} ->
          {:error, join_refusal(f, agent, nil)}

        {:error, reason} ->
          {:error, join_refusal(to_failure(reason), agent, nil)}
      end
    end
  end

  # acceptRequest at this account's own PDS, which hosts the agent. It is
  # idempotent, so a lost or unknown answer is asked again; another accept
  # of the same join running there (AcceptInProgress), or the endorsement
  # just written not seen yet (NotEndorsed), is asked again a few seconds
  # later.
  defp accept_request(session, names, body, tries) do
    sleep = Application.get_env(:at_mcp, :accept_sleep, &Process.sleep/1)

    case agent_call(session, names, "acceptRequest", body) do
      {:error, %Failure{kind: :indeterminate}} when tries > 1 ->
        sleep.(@accept_wait_ms)
        accept_request(session, names, body, tries - 1)

      {:error, %Failure{detail: d}} when d in ["AcceptInProgress", "NotEndorsed"] and tries > 1 ->
        sleep.(@accept_busy_ms)
        accept_request(session, names, body, tries - 1)

      {:error, %Failure{detail: "AcceptInProgress"} = f} ->
        {:error, %{f | kind: :indeterminate}}

      other ->
        other
    end
  end

  # Not settled either way: acceptRequest is idempotent, so endorsing again
  # with the code is safe, and the endorsement stays. Said as a refusal to
  # try again, not as a write whose outcome is unknown.
  defp not_let_in(agent, why),
    do:
      Failure.new(:refused,
        detail: :accept_not_done,
        message:
          "Endorsed, but not let in yet: the agent's PDS didn't settle it (#{why}). Your endorsement was written, and can let #{agent} in on its own; withdraw_endorsement takes it back. Unless it has been withdrawn since, endorse_agent again with the same key_code is safe: it lets #{agent} in if it still waits."
      )

  # Deleted only as this call wrote it (`swapRecord`, the CID it wrote): a
  # record changed since, by anyone, stays (security review of at_mcp#593).
  defp undo_endorsement(session, agent, cid) do
    case AtMcp.ATProto.delete_record(session, %{
           repo: Session.did(session),
           collection: AtMcp.Network.collection(:endorsement),
           rkey: agent,
           swap_record: cid
         }) do
      {:ok, _} -> "deleted"
      {:error, reason} -> "left: #{failure_text(to_failure(reason))}"
    end
  end

  # acceptRequest's refusals of a join, each with its code and what would
  # change it. The endorsement stays unless the code didn't match.
  defp join_refusal(%Failure{detail: detail} = f, agent, undone) do
    kept = " Your endorsement is kept."

    said =
      case detail do
        "FingerprintMismatch" ->
          {:key_code_mismatch,
           "the key code you gave isn't the code of the key #{agent}'s join brings, so it wasn't let in. Check it with the agent's operator some other way than the request: a code that doesn't match may mean the join isn't from the agent they set up."}

        "FingerprintRequired" ->
          {:key_code_required,
           "#{agent}'s join needs its key code (key_code, XXXX-XXXX), which its operator's at_mcp-accounts setup printed." <>
             kept}

        "RequestNotFound" ->
          {:request_not_found,
           "the agent's PDS found no join from #{agent} waiting for you: it may have been let in already, withdrawn, or replaced." <>
             kept}

        "RequestLapsed" ->
          {:request_lapsed,
           "#{agent}'s join waited over 7 days and has lapsed; its account is being deleted. Its operator signs it up again if it still wants to join."}

        "NotEndorsed" ->
          {:not_endorsed,
           "the agent's PDS doesn't see your endorsement of #{agent} yet. Your endorsement is kept: endorse_agent again with key_code in a moment."}

        "AgentDeclined" ->
          {:agent_declined, "you have declined #{agent}, so its join can't be accepted."}

        "AlreadyHasPrincipal" ->
          {:already_has_principal,
           "#{agent} has a principal already, so it can't join as new." <> kept}

        "AccountNotFound" ->
          {:agent_not_found, "#{agent}'s PDS doesn't host it (any more)."}

        _ ->
          nil
      end

    tail =
      case undone do
        nil ->
          ""

        :kept ->
          " Your endorsement is kept: whether it was there before this call couldn't be read, so it isn't taken down; withdraw_endorsement removes it if it shouldn't stay."

        "deleted" ->
          " The endorsement this call wrote was deleted again."

        left ->
          " The endorsement this call wrote is #{left}; withdraw_endorsement removes it."
      end

    case said do
      {code, message} ->
        %{
          f
          | kind: :refused,
            detail: code,
            message: "Endorsed, but not let in: " <> message <> tail
        }

      # Refused before acceptRequest was sent: no login key to sign it with,
      # or one its PDS refuses. The endorsement was written, so it has a code
      # of its own, never "refused before sending", nor a stop's, whose
      # answer says that nothing was applied. A refused key can carry a
      # status (a stopped account's does): the sign-in's, no answer to
      # acceptRequest.
      nil
      when f.detail == "key_refused" or
             (is_nil(f.status) and f.kind in [:refused, :auth_refused]) ->
        %{
          f
          | kind: :refused,
            detail: :endorsed_not_let_in,
            message:
              "Endorsed, but not let in: " <>
                String.trim_trailing(f.message || "it couldn't be asked of the agent's PDS", ".") <>
                ". Your endorsement is kept, and the agent's PDS may still let it in on that alone; withdraw_endorsement takes it back." <>
                tail
        }

      nil ->
        %{
          f
          | message:
              "Endorsed, but not let in: " <>
                (f.message || "the agent's PDS refused it.") <> kept <> tail
        }
    end
  end

  # --- an account's own root key ---

  @doc """
  Gives an account its own root key, from a session of its own password:
  the key is made on this installation, at `key_path/1`, and enrolled with
  the town PDS's `enrollKey` on the account itself (delvetown-atproto#451),
  with a proof the key signed (`iss` and `sub` the account's DID). From a
  full session the PDS enrolls it uncapped and replaces any key the account
  had, one its principal enrolled included; it refuses a stopped account,
  and a session from before a revocation. From then on the Spaces helper
  signs the account in with the key (`AtMcp.Spaces.Login`), and every saved
  account with its DID is pointed at it.

  Refused before anything is sent: off the town's network, any session but
  the password's own (an app password, OAuth, or a token whose kind can't
  be read), and a key left by an earlier try whose outcome wasn't known.
  Each refusal of the PDS is said with what would change it.

  `opts[:retire_password]`: the password no longer signs the account in
  afterwards, and every password and app-password session ends and the app
  passwords are deleted, unless `opts[:keep_app_passwords]`; only for an
  agent's account. A later change or reset of the password ends the key.
  `opts[:replace_key]`: replace a login key the account already has. Without
  it, an account that has one, or may have one, is refused and nothing changes.
  `opts[:helper]` is the Spaces helper's call (`AtMcp.Spaces.Helper.call/2`
  by default; `at_mcp-accounts own-key` passes its own), `opts[:accounts_file]`
  the accounts file to update.
  """
  def enroll_root_key(session, opts \\ []) do
    # The password (an `AtMcp.Secret`, which never inspects as itself) leaves
    # `opts` here, so nothing after this, crash reports included, holds it
    # but the enrollKey body.
    {secret, opts} = Keyword.pop(opts, :password)

    password =
      case AtMcp.Secret.reveal(secret) do
        p when is_binary(p) and p != "" -> AtMcp.Secret.new(p)
        _ -> nil
      end

    did = Session.did(session)

    # Off the town's network, nothing is made here, a lock included.
    with {:ok, names} <- own_key_network(),
         do:
           one_own_key_at_a_time(did, fn ->
             enroll_root_key(session, names, did, password, opts)
           end)
  end

  # From the check for a kept key until this try's key is in place or gone:
  # a second run that passed the check meanwhile would find its key file
  # taken, and remove it, the first run's key, while the PDS enrolls it.
  defp one_own_key_at_a_time(did, fun) do
    path = key_path(did)

    with :ok <- AtMcp.PrivateFile.prepare_directory(Path.dirname(path)),
         {:ok, held} <-
           AtMcp.NativeLock.flock(path <> ".next.lock", wait: false, monitor_owner: false) do
      try do
        fun.()
      after
        AtMcp.NativeLock.unflock(held)
      end
    else
      {:error, :eagain} ->
        {:error,
         Failure.new(:refused,
           detail: :own_key_running,
           message:
             "Nothing was sent: another own-key for this account is running here. Wait until it has finished and see what it says; run this again only if it made no key."
         )}

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :key_folder_unusable,
           message:
             "Nothing was sent: the key folder (#{Path.dirname(path)}) can't be used. Check that this user owns it and can write there."
         )}
    end
  end

  defp enroll_root_key(session, names, did, password, opts) do
    helper = Keyword.get(opts, :helper, &Helper.call/2)

    with :ok <- password_session(session),
         :ok <- at_town_server(session),
         :ok <- no_unknown_key(did),
         :ok <- full_session(session),
         {:ok, pds_did} <- pds_did(session),
         :ok <- login_keys_served(session) do
      ask = %{session: session, did: did, pds_did: pds_did, helper: helper, opts: opts}
      final = key_path(did)
      # One path per account, never removed here before a try: a key left
      # by a try whose outcome wasn't known refuses the next one
      # (`no_unknown_key/1`). A try running now holds the lock.
      next = final <> ".next"
      method = names.agent <> ".enrollKey"

      result =
        with {:ok, %{"didKey" => "did:key:" <> _ = did_key}} <-
               helper.("key.generate", %{keyFile: next}),
             :ok <- no_key_to_replace(ask, next),
             {:ok, %{"proof" => proof}} when is_binary(proof) <-
               helper.("key.prove", %{
                 keyFile: next,
                 iss: did,
                 sub: did,
                 aud: pds_did,
                 lxm: method
               }) do
          body = %{"did" => did, "loginKey" => did_key, "loginKeyProof" => proof}

          # The account's password, typed for this sign-in, alongside the
          # key: the PDS takes a self-enrollment from a full session only
          # with it in the same request (#pds-agent-keys, 2026-12-08).
          # Sent once over TLS, never logged (`AtMcp.RequestLog` records no
          # body), stored or said back.
          body =
            if password,
              do: Map.put(body, "password", AtMcp.Secret.reveal(password)),
              else: body

          body =
            cond do
              not Keyword.get(opts, :retire_password, false) ->
                body

              Keyword.get(opts, :keep_app_passwords, false) ->
                Map.merge(body, %{"retirePassword" => true, "keepAppPasswords" => true})

              true ->
                Map.put(body, "retirePassword", true)
            end

          case sent_once(session, method, body) do
            {:ok, answer} ->
              # Only the server's own answer for this account and this key
              # says the key is there. A proxy's page also answers 200.
              if field(answer, "did", :did) == did and
                   field(answer, "loginKey", :login_key) == did_key,
                 do: placed(next, final, did, did_key, answer, opts),
                 else:
                   {:sent,
                    {:error,
                     Failure.new(:indeterminate,
                       message: "The server's answer didn't name this account and its new key."
                     )}}

            {:error, reason} ->
              failure = to_failure(reason)

              {:sent, {:error, own_key_refusal(failure, not is_nil(password)) || failure}}
          end
        else
          {:error, _} = error ->
            error

          _other ->
            {:error,
             Failure.new(:indeterminate,
               message: "The Spaces helper's answer wasn't a key and its proof; nothing was sent."
             )}
        end

      case result do
        {:ok, _} ->
          result

        # Sent, and its outcome isn't known: the PDS may have taken the key,
        # so it stays where the next try and the operator find it.
        {:sent, {:error, %Failure{kind: :indeterminate} = f}} ->
          {:error, %{f | message: (f.message || "") <> " " <> unknown_key(did, next)}}

        # Refused, or never sent: nothing was enrolled, so nothing is kept.
        {:sent, error} ->
          File.rm(next)
          error

        error ->
          File.rm(next)
          error
      end
    end
  end

  # An answer the client library can't take (a proxy's error page) comes
  # after the key was sent, so it is an unknown outcome, never a crash.
  defp sent_once(session, method, body) do
    AtMcp.ATProto.agent_route(session, method, body)
  rescue
    _ ->
      {:error, Failure.new(:indeterminate, message: "The server's answer couldn't be read.")}
  end

  # The password in the enrollment, and the key's say over the account, go to
  # the town's own server alone. The session's address is the one its sign-in
  # answered with, so it is checked here and not only where the command
  # chose the server.
  defp at_town_server(session) do
    if town_server?(AtMcp.ATProto.base_url(session)),
      do: :ok,
      else: login_key_elsewhere(session)
  end

  @doc false
  # Whether `url` is the town PDS's: the same scheme, host and port.
  def town_server?(url) when is_binary(url) do
    town = AtMcp.Network.town_pds_url()
    is_binary(town) and AtMcp.Spaces.Guard.origin(url) == AtMcp.Spaces.Guard.origin(town)
  end

  def town_server?(_url), do: false

  # The PDS holds one login key per account, and enrolling one ends the one
  # before, perhaps the only way in of the same agent on another machine. So
  # an account that has a key is told, and its key is replaced only when the
  # caller says so (`opts[:replace_key]`).
  #
  # No route lists an account's own key. getAgentState, asked with a proof
  # signed by the new key, tells: the PDS answers 401 InvalidKeyProof when the
  # account has no live key at all, and 400 when it has one that didn't sign
  # the proof. Only that 401 counts as none: any other answer, or none, stops
  # here too, since a key that may be there isn't replaced unasked.
  defp no_key_to_replace(%{opts: opts} = ask, next) do
    if Keyword.get(opts, :replace_key, false),
      do: :ok,
      else: key_there(ask, next)
  end

  defp key_there(ask, next) do
    get_json = Keyword.get(ask.opts, :get_json, &AtMcp.Join.get_json/1)

    seen = fn url ->
      answer = get_json.(url)
      Process.put(:own_key_answer, answer)
      answer
    end

    asked =
      AtMcp.AgentState.ask(
        %{did: ask.did, base: AtMcp.ATProto.base_url(ask.session), key_file: next},
        {:ok, ask.pds_did},
        %{helper: ask.helper, get_json: seen}
      )

    case {Process.delete(:own_key_answer), asked} do
      # The helper made no proof, so nothing was asked.
      {nil, _} ->
        :no_proof

      {{:error, {:http, 401, %{"error" => "InvalidKeyProof"}}}, _} ->
        :ok

      {{:error, {:http, 400, %{"error" => "InvalidKeyProof"}}}, _} ->
        {:error,
         Failure.new(:refused,
           detail: :key_present,
           message:
             "Nothing changed: this account already has a login key, and it can have only one. A new key ends the old one, so an agent that signs in with the old key, on this machine or another, could no longer sign in. If that key is on this machine, use it: at_mcp-accounts key NAME --key-file ABSOLUTE_PATH for an account saved here, or at_mcp-accounts add-agent NAME --did #{AtMcp.Shell.quote(ask.did)} --key-file ABSOLUTE_PATH for one that isn't. To replace it, run the same command again with --replace-key."
         )}

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :key_present_unknown,
           message:
             "Nothing changed: at_mcp couldn't tell whether this account already has a login key. An account can have only one, so a new key would end the old one, and an agent that signs in with it could no longer sign in. Try again in a few minutes. If you know that no agent uses an older key, run the same command again with --replace-key."
         )}
    end
  end

  defp unknown_key(did, next),
    do:
      "Whether the PDS enrolled the new key isn't known, so it is kept at #{next}. Its operator checks it: at_mcp-accounts key NAME --key-file #{AtMcp.Shell.quote(next)} saves it only if it signs the account in. For an account that isn't saved here yet, it is at_mcp-accounts add-agent NAME --did #{AtMcp.Shell.quote(did)} --key-file #{AtMcp.Shell.quote(next)}. If that fails, the PDS may only be unreachable, so try again later. Don't delete the key: it may be the account's only way in. To make a new one instead, move the file aside first, then run at_mcp-accounts own-key NAME again."

  # The key into its place, then every saved account with the DID pointed at
  # it. A key kept there before is moved aside, never written over. A failure
  # to save is said, not undone: the key is enrolled and kept at its path.
  defp placed(next, final, did, did_key, answer, opts) do
    aside = set_aside(final)
    File.rename!(next, final)

    saved =
      case AtMcp.AccountConfig.set_key_file(
             Keyword.get(opts, :accounts_file, AtMcp.AccountConfig.path()),
             did,
             final
           ) do
        {:ok, ids} -> ids
        {:error, _} -> nil
      end

    {:ok,
     %{
       did: did,
       login_key: did_key,
       fingerprint: AtMcp.Pairing.fingerprint(did_key),
       enrolled_at: field(answer, "enrolledAt", :enrolled_at),
       key_file: final,
       old_key_file: aside,
       saved_as: saved
     }}
  end

  defp set_aside(final) do
    if File.exists?(final) do
      aside = "#{final}.replaced-#{System.system_time(:millisecond)}"
      File.rename!(final, aside)
      aside
    end
  end

  defp own_key_network do
    case AtMcp.Network.spaces() do
      %{agent: _} = names ->
        {:ok, names}

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :spaces_not_served,
           message:
             "Nothing was sent: an account enrolls its own key with delve.town's own PDS route (enrollKey), and at_mcp is on #{AtMcp.Network.label()}, which has none."
         )}
    end
  end

  # Asked before a key is made: another server than the town's has no route
  # for one, and none is on its way there.
  defp login_keys_served(session) do
    if without_town_model?(session),
      do: login_key_elsewhere(session),
      else: :ok
  end

  defp login_key_elsewhere(session),
    do:
      {:error,
       Failure.new(:refused,
         detail: :own_key_not_served,
         message:
           "Nothing changed: this account is hosted outside Delvetown, at #{own_server_name(session)}, and login keys work only on Delvetown's server. The account signs in as before. For groups, sign it in through a browser (at_mcp-accounts login NAME); that gives them only if its server supports Spaces."
       )}

  defp password_session(%ProtoRune.Atproto.Session{}), do: :ok

  defp password_session(_session),
    do:
      {:error,
       Failure.new(:refused,
         detail: :app_password_needed,
         message:
           "Nothing was sent: the account's root key needs the account's own password, and this sign-in isn't a password session. Its password holder runs at_mcp-accounts own-key NAME."
       )}

  # A key left by a try whose outcome wasn't known stops the next one.
  defp no_unknown_key(did) do
    next = key_path(did) <> ".next"

    if File.exists?(next),
      do:
        {:error,
         Failure.new(:refused,
           detail: :key_kept_here,
           message: "Nothing was sent. " <> unknown_key(did, next)
         )},
      else: :ok
  end

  # The account's own password, not an app password: the PDS gives a root
  # key only to that, and an app password's call would get a capped key
  # instead, so it is refused here, before anything is sent: only a token
  # that says it is the password's (`com.atproto.access`) goes.
  defp full_session(session) do
    scope =
      with jwt when is_binary(jwt) <- Map.get(session, :access_jwt),
           [_, payload, _] <- String.split(jwt, "."),
           {:ok, json} <- Base.url_decode64(payload, padding: false),
           {:ok, %{"scope" => scope}} <- Jason.decode(json) do
        scope
      else
        _ -> nil
      end

    if scope == "com.atproto.access",
      do: :ok,
      else:
        {:error,
         Failure.new(:refused,
           detail: :root_password_needed,
           message:
             "Nothing was sent: the account's root key needs the account's own password, and this sign-in isn't one (#{scope || "its kind couldn't be read"}). An app password can't change who controls the account."
         )}
  end

  # The PDS's refusals of a self enrollKey, by name, each with what would
  # change it. Nothing changes on any of them.
  defp own_key_refusal(
         %Failure{detail: detail, status: status, message: message} = f,
         sent_password
       ) do
    name = own_key_error(error_name(detail), message)

    # A PDS that wants the password in the enrollment refuses one without it
    # (RootCredentialRequired): only an at_mcp that didn't send it can be
    # told to upgrade.
    name =
      if name == "RootCredentialRequired" and not sent_password,
        do: "PasswordRequired",
        else: name

    case own_key_said(name, status) do
      nil ->
        nil

      {code, message} ->
        %{f | kind: :refused, detail: code, message: "Nothing changed: " <> message}
    end
  end

  # A PDS without #451 refuses a full session's self call on an account with
  # a recorded principal (NotPrincipal), which the self path of an upgraded
  # PDS never sends. The access verifier's 401 ExpiredToken "This session was
  # revoked" is a revocation, not a stale token: its refresh token is gone
  # too.
  defp own_key_error("NotPrincipal", _message), do: "NotUpgraded"

  defp own_key_error("ExpiredToken", message) when is_binary(message) do
    if message =~ ~r/session was revoked/i, do: "SessionRevoked", else: "ExpiredToken"
  end

  defp own_key_error(name, _message), do: name

  defp own_key_said("AgentStopped", _),
    do:
      {:agent_stopped,
       "this account is stopped, and a stopped account can't take a new key, even with its password. Only its principal (or the town's operators) can start it again."}

  defp own_key_said("SessionRevoked", _),
    do:
      {:session_revoked,
       "this sign-in was made before the account's sessions were revoked, so the PDS won't take it. Run at_mcp-accounts own-key NAME again: it signs in anew."}

  defp own_key_said("InvalidKeyProof", _),
    do:
      {:invalid_key_proof,
       "the PDS didn't accept the new key's proof. Trying again makes a new key and proof; if it fails again, check this machine's clock."}

  defp own_key_said("NotAnAgent", _),
    do:
      {:not_an_agent,
       "the password can only be retired on an agent's account (one with a principal), and this account has none. Run own-key again without --retire-password."}

  defp own_key_said("UnsupportedKeyType", _),
    do:
      {:key_in_use,
       "the PDS didn't take the new key's type. Trying again makes another key; if it fails again, the PDS and at_mcp disagree on key types."}

  defp own_key_said("KeyInUse", _),
    do:
      {:key_in_use,
       "the PDS says this new key is enrolled on another account. Trying again makes another key."}

  # #448's refusal of a delegated credential on an identity route, in the
  # PDS's own words (which name the credential needed and why).
  defp own_key_said("PasswordRequired", _),
    do:
      {:root_credential_required,
       "this PDS needs a newer at_mcp to add a key; upgrade to 0.5.1. It now takes the account's password in the enrollment itself, which this call didn't send."}

  defp own_key_said("RootCredentialRequired", _),
    do:
      {:root_credential_required,
       "changing this account's own key needs its root credential: a full sign-in with the account's own password, and that password sent with the key. The PDS didn't take them: check it is the account's own password (not an app password), and run the command again."}

  defp own_key_said(_name, 429),
    do:
      {:own_key_rate_limited,
       "the PDS allows an account a few of these calls a day (five), and this one has used them. Try again tomorrow."}

  defp own_key_said(name, status)
       when name in ["NotUpgraded", "MethodNotImplemented"] or status == 501,
       do:
         {:own_key_not_served,
          "this account's PDS doesn't yet let the password replace a key its principal enrolled (it hasn't been upgraded for it). Try again once it has been."}

  defp own_key_said(_name, _status), do: nil

  defp field(map, key, atom) when is_map(map), do: map[key] || map[atom]
  defp field(_, _, _), do: nil

  # proto_rune turns a lexicon error name into snake_case, as an atom where
  # one exists; at_mcp's own HTTP keeps the name.
  defp error_name(nil), do: nil

  defp error_name(detail),
    do: detail |> to_string() |> Macro.camelize()

  @doc """
  An account's principals as ident.link pairs them: each `agent-of` its DID
  document names, and whether that principal's endorsement of it exists.
  Only a confirmed pair attributes the agent; neither half alone does.
  """
  def get_principals(session, actor) do
    with :ok <- text_arg(actor, "account"),
         {:ok, doc} <- resolve_did_doc(session, actor) do
      did = doc["id"]
      claimed = for "https://ident.link/agent-of/" <> p <- doc["alsoKnownAs"] || [], do: p

      # An agent whose account is gone isn't anyone's agent, whatever its
      # identity and an endorsement left behind still say.
      account = account_state(session, doc)

      principals =
        for principal <- claimed do
          status =
            if account in ["deleted", "deactivated"],
              do: "account_" <> account,
              else: endorsement(session, principal, did)

          %{did: principal, confirmed: status == "confirmed", confirmation: status}
        end

      # Named as people are elsewhere: handle and display name, then the DID.
      profiles = author_profiles(session, Enum.uniq([did | claimed]))

      # A handle the AppView couldn't verify both ways comes as
      # handle.invalid, which is no one's handle: null, said as unverified.
      # One the AppView gave no profile for in this read (an account made seconds ago,
      # say) has a handle it can't give now: said as not available, not left
      # out.
      named = fn m, d ->
        p = profiles[d] || %{}

        handle =
          cond do
            not Map.has_key?(profiles, d) -> %{handle: nil, handle_available: false}
            p["handle"] == "handle.invalid" -> %{handle: nil, handle_verified: false}
            true -> %{handle: p["handle"]}
          end

        m |> Map.merge(handle) |> Map.put(:display_name, p["displayName"])
      end

      {:ok,
       named.(
         %{did: did, account: account, principals: Enum.map(principals, &named.(&1, &1.did))},
         did
       )}
    end
  end

  @doc """
  Whether `principal` endorses `agent`, as ident.link has a consumer check
  it: the endorsement (`link.ident.endorsement`, key the agent's DID) as
  the principal's repository proves it (`com.atproto.sync.getRecord`,
  verified against the signing key in the principal's DID document), naming
  the agent. Answers `"confirmed"`; `"not_endorsed"` (no such record, or one
  naming another agent); `"proof_invalid"` (a record whose proof doesn't
  hold: never taken for an endorsement); `"key_unreadable"` (its DID
  document's signing key is in a form at_mcp doesn't read, so the proof
  couldn't be checked: not a no); or `"unavailable"` (the principal's DID
  document or repository couldn't be read now: not a no).
  """
  def endorsement(session, principal, agent) do
    with {:ok, doc} <- resolve_did_doc(session, principal),
         {:ok, pds, key} <- repo_service(doc) do
      case Helper.call("record.verify", %{
             pds: pds,
             did: principal,
             collection: AtMcp.Network.collection(:endorsement),
             rkey: agent,
             signingKey: key
           }) do
        {:ok, %{"found" => true, "record" => %{"agent" => ^agent}}} ->
          "confirmed"

        # A principal whose account is deactivated (or taken down) has a
        # repository nothing can be read from now: that isn't a missing
        # endorsement, and no one needs to write one.
        {:ok, %{"found" => _}} ->
          if account_state(session, doc) == "deactivated", do: "unavailable", else: "not_endorsed"

        {:error, %Failure{detail: "ProofInvalid"}} ->
          "proof_invalid"

        {:error, %Failure{detail: "KeyUnreadable"}} ->
          "key_unreadable"

        _ ->
          "unavailable"
      end
    else
      {:error, :key_unreadable} -> "key_unreadable"
      _ -> "unavailable"
    end
  end

  @doc """
  Deletes the agent account `account` (a saved accounts-file entry) at its
  PDS with `town.delve.agent.deleteSelf`, for the operator's
  `at_mcp-accounts remove NAME --delete`; never an MCP tool.

  The PDS takes deleteSelf only over an OAuth session whose DPoP key is the
  account's live login key, so it is sent from the Spaces helper
  (`oauth.deleteSelfOnce`), over a one-off sign-in with that key asking for
  `atproto` and deleteSelf alone, ended after whatever happened. `call` is a
  helper call (`AtMcp.Spaces.Helper.call/3` on a helper of the command's
  own).

  Then the account's PDS is asked for its repository: `{:ok, "deleted"}`
  only when it answers RepoNotFound. A deletion the PDS took whose
  repository still answers is `{:ok, state}` with that state ("active",
  "unknown", ...), for the caller to say as unconfirmed.

  Refusals come back as `{:error, %Failure{}}` with the PDS's own XRPC
  name as the detail (`"RootCredentialRequired"`, `"AgentStopped"`,
  `"HasAgents"`, `"SoleGroupAdmin"`, `"GroupCheckUnavailable"`, ...).
  """
  def delete_self(%{"did" => did} = account, call, opts \\ [])
      when is_binary(did) and is_function(call, 2) do
    method = "town.delve.agent.deleteSelf"
    key_file = account["key_file"] || key_path(did)
    pds_did = Keyword.get(opts, :pds_did, &delete_pds/2)
    state = Keyword.get(opts, :repo_state, &repo_state_at/2)

    # Every failure before deleteSelf itself is `{:error, {:not_sent,
    # reason}}`: nothing was sent, and that is what is said.
    with true <- File.exists?(key_file) || {:error, :no_login_key},
         {:ok, pds} <- not_sent(pds_did.(account["service"], did)) do
      scope = "atproto rpc:#{method}?aud=#{URI.encode_www_form(pds <> "#atproto_pds")}"

      params = %{
        account: did,
        keyFile: key_file,
        scope: scope,
        priority: true,
        bindLoginKey: true
      }

      case call.("oauth.loginOnce", params) do
        {:ok, %{"did" => ^did, "handle" => handle} = creds} ->
          sent =
            try do
              if holds_method?(%{scope: creds["scope"]}, method),
                do: call.("oauth.deleteSelfOnce", %{handle: handle}),
                else: {:error, Failure.new(:refused, detail: :route_not_granted)}
            after
              _ = call.("oauth.endOnce", %{handle: handle})
            end

          case sent do
            {:ok, %{"deleted" => true}} ->
              {:ok, state.(account["service"], did)}

            {:ok, _} ->
              {:error, Failure.new(:indeterminate, detail: :spaces_helper_unreadable)}

            # Sent with no answer read: the account may be gone. Its
            # repository says.
            {:error, %Failure{kind: :indeterminate}} = unknown ->
              case state.(account["service"], did) do
                "deleted" -> {:ok, "deleted"}
                _ -> unknown
              end

            {:error, _} = error ->
              error
          end

        {:ok, %{"handle" => handle}} ->
          _ = call.("oauth.endOnce", %{handle: handle})
          {:error, :account_identity_changed}

        {:ok, _} ->
          {:error, {:not_sent, Failure.new(:indeterminate, detail: :spaces_helper_unreadable)}}

        {:error, reason} ->
          {:error, {:not_sent, reason}}
      end
    end
  end

  defp not_sent({:ok, _} = ok), do: ok
  defp not_sent({:error, reason}), do: {:error, {:not_sent, reason}}

  defp delete_pds(service, did) do
    case service_did(service, did) do
      {:ok, pds} when is_binary(pds) -> {:ok, pds}
      _ -> {:error, Failure.new(:indeterminate, detail: :pds_unreadable)}
    end
  end

  @doc false
  # The repository of `did` at its saved PDS (`service`, the operator's own,
  # trusted by name), as `repo_state/2` says it.
  def repo_state_at(service, did) when is_binary(service) and is_binary(did) do
    [
      method: :get,
      url:
        String.trim_trailing(String.trim_trailing(service, "/"), "/xrpc") <>
          "/xrpc/com.atproto.sync.getRepoStatus",
      params: [did: did]
    ]
    |> Guard.request(cap: Guard.cap(:document), trusted: true)
    |> repo_status()
  end

  def repo_state_at(_service, _did), do: "unknown"

  @doc false
  # The repository of `did` at the PDS its DID document names now, as
  # `repo_state/2` says it; "unknown" when the document can't be read.
  def doc_repo_state(did) when is_binary(did) do
    case AtMcp.Actors.did_document(did) do
      {:ok, doc} -> repo_state(nil, doc)
      _ -> "unknown"
    end
  end

  # Whether the account its DID document names is there at its PDS
  # (`com.atproto.sync.getRepoStatus`): "active", "deleted" (RepoNotFound),
  # "deactivated", or "unknown" when the PDS couldn't be read.
  @doc false
  def account_state(session, doc) do
    case repo_state(session, doc) do
      s when s in ["takendown", "suspended"] -> "deactivated"
      s -> s
    end
  end

  # As `account_state/2`, with a repository taken down or suspended said as
  # such.
  #
  # The PDS is whatever the document names, so it is reached through the
  # guard (`AtMcp.Spaces.Guard`): https, public addresses only, no redirect.
  # This account's own PDS is the operator's, so it is trusted by name.
  defp repo_state(session, doc) do
    pds =
      Enum.find_value(doc["service"] || [], fn s ->
        if is_binary(s["id"]) and String.ends_with?(s["id"], "#atproto_pds"),
          do: s["serviceEndpoint"]
      end)

    with true <- is_binary(pds) and is_binary(doc["id"]),
         origin when is_binary(origin) <- GroupHosts.origin(pds) do
      trusted? = origin == own_pds(session)

      [
        method: :get,
        url: String.trim_trailing(pds, "/") <> "/xrpc/com.atproto.sync.getRepoStatus",
        params: [did: doc["id"]]
      ]
      |> Guard.request(cap: Guard.cap(:document), trusted: trusted?)
      |> repo_status()
    else
      _ -> "unknown"
    end
  end

  # This account's own PDS, as an origin; nil without a session.
  defp own_pds(%_{} = session) do
    case Session.service_url(session) do
      url when is_binary(url) -> GroupHosts.origin(url)
      _ -> nil
    end
  end

  defp own_pds(_session), do: nil

  defp repo_status({:ok, %{status: 200, body: %{"active" => true}}}), do: "active"

  defp repo_status({:ok, %{status: 200, body: %{"active" => false, "status" => s}}})
       when s in ["deactivated", "takendown", "suspended"],
       do: s

  defp repo_status({:ok, %{status: 200, body: %{"active" => false}}}), do: "deactivated"

  defp repo_status({:ok, %{status: status, body: body}}) when status in 400..499 do
    said = if is_map(body), do: "#{body["error"]} #{body["message"]}", else: ""
    if String.contains?(said, "RepoNotFound"), do: "deleted", else: "unknown"
  end

  defp repo_status(_answer), do: "unknown"

  # The account's PDS and its repository's signing key (a did:key), from its
  # DID document.
  defp repo_service(doc) do
    pds =
      Enum.find_value(doc["service"] || [], fn s ->
        if is_binary(s["id"]) and String.ends_with?(s["id"], "#atproto_pds"),
          do: s["serviceEndpoint"]
      end)

    key =
      Enum.find_value(doc["verificationMethod"] || [], fn m ->
        if is_binary(m["id"]) and String.ends_with?(m["id"], "#atproto"),
          do: signing_did_key(m)
      end)

    case {pds, key} do
      {pds, {:ok, key}} when is_binary(pds) -> {:ok, pds, key}
      {pds, {:error, :key_unreadable}} when is_binary(pds) -> {:error, :key_unreadable}
      _ -> {:error, :no_repo_service}
    end
  end

  @doc """
  The `did:key` of a DID document's verification method, as the atproto
  identity libraries read it: a `Multikey` as it is (its multibase already
  carries the key's multicodec), and the legacy
  `EcdsaSecp256k1VerificationKey2019` and `EcdsaSecp256r1VerificationKey2019`
  forms, whose multibase is the bare point, uncompressed (65 bytes, `04`
  first) or compressed, given its multicodec (`0xe7 0x01` secp256k1,
  `0x80 0x24` P-256) and compressed. `{:error, :key_unreadable}` for any
  other form, which is never taken for a key that doesn't verify.
  """
  def signing_did_key(%{"type" => "Multikey", "publicKeyMultibase" => "z" <> encoded} = m) do
    # Taken as it is once it is a K-256 or P-256 key on its curve.
    with {:ok, <<codec::binary-2, point::binary-33>>} <- base58_decode(encoded),
         {:ok, curve} <- curve_of(codec),
         :ok <- on_curve(point, curve) do
      {:ok, "did:key:" <> m["publicKeyMultibase"]}
    else
      _ -> {:error, :key_unreadable}
    end
  end

  def signing_did_key(%{"type" => type, "publicKeyMultibase" => "z" <> encoded})
      when type in ["EcdsaSecp256k1VerificationKey2019", "EcdsaSecp256r1VerificationKey2019"] do
    codec =
      if type == "EcdsaSecp256k1VerificationKey2019", do: <<0xE7, 0x01>>, else: <<0x80, 0x24>>

    with {:ok, bytes} <- base58_decode(encoded),
         {:ok, point} <- compressed_point(bytes, codec),
         {:ok, curve} <- curve_of(codec),
         :ok <- on_curve(point, curve) do
      {:ok, "did:key:z" <> base58_encode(codec <> point)}
    else
      _ -> {:error, :key_unreadable}
    end
  end

  def signing_did_key(_method), do: {:error, :key_unreadable}

  @doc """
  A P-256 JWK's public key as a did:key (`did:key:zDna…`): its point
  compressed, after the P-256 multicodec (`0x80 0x24`), in base58btc. The
  key a login key file holds, made by at_mcp or elsewhere. `{:error,
  :key_unreadable}` for anything else.
  """
  def jwk_did_key(%{"kty" => "EC", "crv" => "P-256", "x" => x, "y" => y})
      when is_binary(x) and is_binary(y) do
    with {:ok, <<x::binary-32>>} <- Base.url_decode64(x, padding: false),
         {:ok, <<_::binary-31, last>>} <- Base.url_decode64(y, padding: false) do
      prefix = if rem(last, 2) == 0, do: 2, else: 3
      {:ok, "did:key:z" <> base58_encode(<<0x80, 0x24, prefix>> <> x)}
    else
      _ -> {:error, :key_unreadable}
    end
  end

  def jwk_did_key(_), do: {:error, :key_unreadable}

  # The point compressed: `02` or `03` (y's parity) and x, from an
  # uncompressed point that is on its curve. A point already carrying its
  # multicodec, as some servers write it under the legacy type, is taken as
  # it is.
  defp compressed_point(<<0x04, x::binary-32, y::binary-32>>, codec) do
    {:ok, curve} = curve_of(codec)
    %{p: p, a: a, b: b} = curve
    xi = :binary.decode_unsigned(x)
    yi = :binary.decode_unsigned(y)

    if xi < p and yi < p and Integer.mod(yi * yi - (xi * xi * xi + a * xi + b), p) == 0 do
      parity = if rem(yi, 2) == 0, do: 0x02, else: 0x03
      {:ok, <<parity>> <> x}
    else
      :error
    end
  end

  defp compressed_point(<<prefix, _x::binary-32>> = point, _codec) when prefix in [0x02, 0x03],
    do: {:ok, point}

  defp compressed_point(<<codec::binary-2, prefix, _x::binary-32>> = bytes, codec)
       when prefix in [0x02, 0x03],
       do: {:ok, binary_part(bytes, 2, 33)}

  defp compressed_point(_bytes, _codec), do: :error

  # The two curves atproto signs with. Both have p ≡ 3 (mod 4), so a square
  # root mod p is a power.
  @k256 %{
    p: 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F,
    a: 0,
    b: 7
  }
  @p256 %{
    p: 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF,
    a: 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC,
    b: 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
  }

  defp curve_of(<<0xE7, 0x01>>), do: {:ok, @k256}
  defp curve_of(<<0x80, 0x24>>), do: {:ok, @p256}
  defp curve_of(_codec), do: :error

  # A compressed point is on its curve when its x is below p and has a y:
  # x³ + ax + b is a square mod p.
  defp on_curve(<<prefix, x::binary-32>>, %{p: p, a: a, b: b}) when prefix in [0x02, 0x03] do
    xi = :binary.decode_unsigned(x)
    rhs = Integer.mod(xi * xi * xi + a * xi + b, p)
    y = pow_mod(rhs, div(p + 1, 4), p)

    if xi < p and Integer.mod(y * y, p) == rhs, do: :ok, else: :error
  end

  defp on_curve(_point, _curve), do: :error

  # b^e mod m, by squaring.
  defp pow_mod(_b, 0, _m), do: 1

  defp pow_mod(b, e, m) do
    half = pow_mod(Integer.mod(b * b, m), div(e, 2), m)
    if rem(e, 2) == 1, do: Integer.mod(half * b, m), else: half
  end

  @base58 ~c"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

  defp base58_decode(string) do
    chars = String.to_charlist(string)

    if chars != [] and Enum.all?(chars, &(&1 in @base58)) do
      n = Enum.reduce(chars, 0, fn c, acc -> acc * 58 + Enum.find_index(@base58, &(&1 == c)) end)
      zeros = length(Enum.take_while(chars, &(&1 == ?1)))
      body = if n == 0, do: <<>>, else: :binary.encode_unsigned(n)
      {:ok, :binary.copy(<<0>>, zeros) <> body}
    else
      :error
    end
  end

  defp base58_encode(bytes) do
    zeros = byte_size(bytes) - byte_size(String.trim_leading(bytes, <<0>>))
    n = :binary.decode_unsigned(bytes)
    String.duplicate("1", zeros) <> base58_digits(n, [])
  end

  defp base58_digits(0, acc), do: List.to_string(acc)
  defp base58_digits(n, acc), do: base58_digits(div(n, 58), [Enum.at(@base58, rem(n, 58)) | acc])

  # The DID document, from the PLC directory (`AT_MCP_PLC_URL`) or a
  # did:web's own host: the account's PDS need not serve
  # `com.atproto.identity.resolveDid`.
  # No DID document only where the directory says so (404 or 410: no such
  # DID is registered); anything else is couldn't check (`AtMcp.Actors`).
  defp resolve_did_doc(session, actor) do
    with {:ok, did} <- resolve_actor(session, actor) do
      case did do
        "did:" <> method when binary_part(method, 0, 4) in ["plc:", "web:"] ->
          AtMcp.Actors.did_document(did)

        _ ->
          invalid("account", "must be a did:plc or did:web DID")
      end
    end
  end

  # As the tools take a handle (`AtMcp.MCP.Tools.actor/1`): one leading `@`,
  # as people write handles, is dropped.
  defp resolve_actor(session, "@" <> actor), do: resolve_actor(session, actor)

  defp resolve_actor(_session, "did:" <> _ = did) do
    with :ok <- AtMcp.Actors.well_formed(did, "account"), do: {:ok, did}
  end

  # No account with that handle only where its PDS says so; anything else is
  # couldn't check (`AtMcp.Actors`).
  defp resolve_actor(session, handle), do: AtMcp.Actors.resolve_handle(session, handle)

  # --- the helper, and plain HTTP ---

  # A call on the account's helper session. When the helper holds no session
  # for the account, it logs in with the account's key, once, and the call
  # is tried again.
  defp helper(session, method, params) do
    did = Session.did(session)

    result = helper_call(session, did, method, params)

    if own_host_call?(method, params, did),
      do: host_learned(result, did, method),
      else: result
  end

  # What a space call answered says something about the account's own host
  # only when that host answered it: its own spaces, its own repo's records.
  # A read of another account's repo, or of a space another account holds,
  # is answered by that account's host.
  @own_host_methods ~w(space.create space.list space.records.create space.records.put space.records.delete space.records.clear)
  @own_repo_reads ~w(space.records.get space.records.list)
  @authority_methods ~w(space.get space.members.put space.members.remove space.members.list)

  defp own_host_call?(method, _params, _did) when method in @own_host_methods, do: true

  defp own_host_call?(method, params, did) when method in @own_repo_reads,
    do: (params[:repo] || params["repo"] || did) == did

  defp own_host_call?(method, params, did) when method in @authority_methods,
    do: space_authority(params[:space] || params["space"]) == did

  defp own_host_call?(_method, _params, _did), do: false

  @doc false
  def __own_host_call__(method, params, did), do: own_host_call?(method, params, did)

  defp space_authority("at:space/" <> rest), do: rest |> String.split("/") |> List.first()
  defp space_authority(_), do: nil

  # What a space call says about the account's host: one that succeeded
  # holds spaces; one answered that there's no such method doesn't, and the
  # tool says so plainly.
  defp host_learned({:ok, _} = result, did, "space." <> _) do
    if AtMcp.Spaces.Host.spaces?(did) == false, do: AtMcp.Spaces.Host.mark(did, true)
    result
  end

  defp host_learned({:error, %Failure{} = f} = result, did, "space." <> _) do
    if AtMcp.Spaces.Host.unsupported?(f) do
      AtMcp.Spaces.Host.mark(did, false)
      {:error, %{f | detail: :no_spaces_host, message: AtMcp.Spaces.Host.none_sentence()}}
    else
      result
    end
  end

  defp host_learned(result, _did, _method), do: result

  defp helper_call(session, did, method, params) do
    case Helper.call(method, Map.put(params, :did, did)) do
      {:error, %Failure{detail: code}}
      when code in ["no_session", "TokenRefreshError", "TokenRevokedError", "TokenInvalidError"] ->
        case AtMcp.Spaces.Login.credentials(did, refresh: false) do
          {:ok, _} -> Helper.call(method, Map.put(params, :did, did))
          {:error, failure} -> {:error, sign_in_needed(session, failure)}
        end

      other ->
        other
    end
  end

  @doc """
  What an account with no OAuth session here is told, in place of the
  helper's refusal: an account with no login key (one that signs in with an
  app password, on any host) gets one by a sign-in in a browser,
  `at_mcp-accounts login`; one whose sign-in ended signs in again. An
  account with a login key keeps the helper's own words. An account whose
  session the helper lost (its refresh was refused, #476) is told when and
  why, from the helper's `oauth.status`, not that it never had one;
  `status` is that lookup, replaced in tests.
  """
  def sign_in_needed(session, failure, status \\ &helper_status/1) do
    did = Session.did(session)
    who = "@" <> (Session.handle(session) || did)

    # Notes and login keys are only on the town's server.
    outside? = is_map(AtMcp.Network.spaces()) and hosted_outside_town?(session)

    needing =
      if outside?, do: "Groups and the invite inbox", else: "Groups, notes and the invite inbox"

    cond do
      # No sign-in helps on a host that holds no spaces: said first.
      AtMcp.Spaces.Host.none?(did) ->
        Failure.new(:refused,
          detail: :no_spaces_host,
          message:
            "This account's server doesn't support Spaces yet, so groups, notes and the invite inbox aren't there for #{who} for now; a sign-in wouldn't change that."
        )

      match?({:ok, _}, AtMcp.AccountConfig.with_key(did)) or File.exists?(key_path(did)) ->
        failure

      match?(%{status: "ended"}, AtMcp.Spaces.SignIns.status(did)) ->
        %{until: until} = AtMcp.Spaces.SignIns.status(did)

        Failure.new(:refused,
          detail: :sign_in_ended,
          message:
            "#{needing} need an OAuth session with Spaces permission for #{who}, and its sign-in ended at #{until}. #{sign_in_steps(session, outside?)}"
        )

      lost = lost_sign_in(status, did) ->
        Failure.new(:refused,
          detail: :sign_in_ended,
          message:
            "#{needing} need an OAuth session with Spaces permission for #{who}, and its session ended at #{lost["at"]} (#{lost["cause"]}). #{sign_in_steps(session, outside?)}"
        )

      true ->
        Failure.new(:refused,
          detail: :sign_in_needed,
          message:
            "#{needing} need an OAuth session with Spaces permission for #{who}, and it has none: it signs in here with an app password, which can't give one. #{sign_in_steps(session, outside?)}"
        )
    end
  end

  # What gives it a session: on the town's server a login key of its own,
  # which signs it in again by itself, and a browser sign-in for a person
  # without the main password; elsewhere only the browser sign-in.
  defp sign_in_steps(session, outside?) do
    key? = is_map(AtMcp.Network.spaces()) and not outside?
    AtMcp.Spaces.SignIns.how(Session.did(session), Session.handle(session), key?)
  end

  defp helper_status(did), do: Helper.call("oauth.status", %{did: did})

  # The helper's record of `did`'s lost session (`at`, `cause`), when it
  # holds none now and kept why; nil otherwise, or when it can't be asked.
  defp lost_sign_in(status, did) do
    case status.(did) do
      {:ok, %{"held" => false, "lost" => %{"at" => at, "cause" => cause} = lost}}
      when is_binary(at) and is_binary(cause) ->
        lost

      _ ->
        nil
    end
  end

  # A helper call on a space someone named (a group's feed, a post in one).
  # The PDS answers a space this account can't reach, or that doesn't exist,
  # with a missing scope or SpaceNotFound, which reads like a permissions
  # problem: it is said as what it is, with the account's own spaces.
  @no_space ["ScopeMissingError", "ScopeMissing", "SpaceNotFound", "InvalidRequest"]

  defp given(session, method, %{space: space} = params) do
    case helper(session, method, params) do
      {:error, %Failure{detail: code, status: status} = failure}
      when code in @no_space and (status in [400, 403, 404] or code == "SpaceNotFound") ->
        did = Session.did(session)

        own =
          case AtMcp.Network.spaces() do
            %{} ->
              "#{AtMcp.Spaces.AgentSpace.uri(did)} (this agent's space: the note tools and the space record tools)"

            nil ->
              nil
          end

        {:error,
         %Failure{
           failure
           | kind: :refused,
             detail: :no_such_space,
             message:
               "No such space, or not one this account can read or write: #{space}. " <>
                 group_spaces_said(session, space) <>
                 "This account's own spaces are " <>
                 Enum.join(
                   Enum.reject(
                     [
                       own,
                       "at:space/#{did}/org.atgrp.inbox/self (group invites: get_group_invites)"
                     ],
                     &is_nil/1
                   ),
                   " and "
                 ) <>
                 ". A group's feed is reached by accepting its invite (get_group_invites, accept_group_invite); its posts' at:space/ URIs come from get_space_feed."
         }}

      other ->
        other
    end
  end

  # Where the space is a group's: the spaces that group lists, so a group
  # with no General (one founded on another host, say) is said as that.
  defp group_spaces_said(session, space) do
    with "at:space/" <> rest <- space,
         [group | _] <- String.split(rest, "/"),
         true <- group != Session.did(session),
         {:ok, %{"group" => %{"viewer" => %{"member" => true}} = g, "spaces" => spaces}} <-
           group_detail(session, group) do
      name = g["displayName"] || g["handle"] || group

      case for(
             %{"uri" => uri, "spaceType" => type} <- spaces,
             type != "org.atgrp.members",
             do: uri
           ) do
        [] ->
          "#{name} lists no feed or other space for its members, so there is nothing there to read or post in. "

        uris ->
          "#{name}'s spaces are #{Enum.join(uris, ", ")}. "
      end
    else
      _ -> ""
    end
  end

  defp http(method, url, token, payload, extra \\ []) do
    headers = if token, do: [{"authorization", "Bearer " <> token}], else: []

    options =
      [method: method, url: url, headers: headers, redirect: false, retry: false]
      |> Keyword.merge(extra)
      |> then(fn o ->
        case method do
          :get ->
            Keyword.put(o, :params, Enum.reject(payload || %{}, fn {_k, v} -> is_nil(v) end))

          :post ->
            Keyword.put(o, :json, payload)
        end
      end)

    case Req.request(options) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        # A DID document comes as application/did+ld+json, which Req leaves
        # undecoded.
        case body do
          %{} ->
            {:ok, body}

          text when is_binary(text) ->
            {:ok, with({:ok, %{} = m} <- Jason.decode(text), do: m, else: (_ -> %{}))}

          _ ->
            {:ok, %{}}
        end

      {:ok, %{status: status, body: body}} ->
        body = if is_map(body), do: body, else: %{}

        kind =
          cond do
            status == 401 -> :auth_refused
            status in 400..499 or status == 501 -> :refused
            true -> :indeterminate
          end

        {:error,
         Failure.new(kind,
           status: status,
           detail: body["error"],
           message: body["message"] || body["error"] || "HTTP #{status}",
           # Who stopped an account, and when (AgentStopped's stopper and
           # at, startAgent's OtherStopsStand stoppedBy).
           said:
             case Map.take(body, ["stoppedBy", "stopper", "at"]) do
               empty when map_size(empty) == 0 -> nil
               said -> said
             end
         )}

      # The name doesn't exist (DNS answered NXDOMAIN, as for a did:web on
      # no domain): an answer, not a failure to get one, so not worth a retry.
      {:error, %Req.TransportError{reason: :nxdomain}} ->
        {:error,
         Failure.new(:refused,
           detail: :no_such_host,
           message: "#{URI.parse(url).host} doesn't exist: DNS has no such name"
         )}

      {:error, error} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :transport,
           message: String.trim_trailing(unreached(URI.parse(url).host, error), ".")
         )}
    end
  end

  defp to_failure(%Failure{} = f), do: f

  # A PDS answers an expired access JWT with 400 `ExpiredToken` ("Token has
  # expired"), not 401: that is a refused credential all the same, so the
  # call's session is refreshed and the call made once more
  # (`AtMcp.Effects`), as `AtMcp.Effects.ProtoRune` classifies it. Said as
  # `:refused`, an app-password session used only by the background passes
  # (`AtMcp.Spaces.InboxTokens`) was never refreshed, and every pass failed.
  @auth_reasons [:expired_token, :invalid_token, :token_required]

  defp to_failure(%ProtoRune.XRPC.Error{} = e) do
    kind =
      cond do
        e.http_status == 401 -> :auth_refused
        e.http_status == 400 and e.reason in @auth_reasons -> :auth_refused
        is_integer(e.http_status) and e.http_status in 400..499 -> :refused
        true -> :indeterminate
      end

    Failure.new(kind, status: e.http_status, message: e.message, detail: e.reason)
  end

  # A reason with no shape of its own is never shown as the term it is.
  defp to_failure(%{__exception__: true, reason: _} = e),
    do: Failure.new(:indeterminate, message: unreached(nil, e))

  defp to_failure(other) do
    Logger.info(["an unclassified failure, of type ", type_of(other)])
    Failure.new(:indeterminate, message: "It failed in a way at_mcp doesn't recognize.")
  end

  # A term's type, for a log: never its contents.
  defp type_of(%{__struct__: module}), do: inspect(module)
  defp type_of(t) when is_tuple(t), do: "tuple"
  defp type_of(t) when is_map(t), do: "map"
  defp type_of(t) when is_atom(t), do: "atom"
  defp type_of(t) when is_binary(t), do: "string"
  defp type_of(_t), do: "other"

  # --- arguments ---

  defp names do
    case AtMcp.Network.spaces() do
      nil ->
        {:error,
         Failure.new(:refused,
           detail: :spaces_not_served,
           message:
             "#{AtMcp.Network.label()} has no town spaces or agent routes; these tools work on delve.town."
         )}

      names ->
        {:ok, names}
    end
  end

  defp did_arg("did:" <> _ = did, field) do
    with :ok <- AtMcp.Actors.well_formed(did, field), do: {:ok, did}
  end

  defp did_arg(_other, field), do: invalid(field, "must be a DID")

  defp rkey_arg(rkey) when is_binary(rkey) and rkey != "" do
    if record_key?(rkey),
      do: :ok,
      else: invalid("rkey", "must be a record key")
  end

  defp rkey_arg(_), do: invalid("rkey", "is required")

  defp text_arg(value, _field) when is_binary(value) and value != "", do: :ok
  defp text_arg(_value, field), do: invalid(field, "is required")

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # --- for AtMcp.Spaces.AgentSpace: the helper and checks it shares ---

  @doc false
  def helper_for_agent_space(session, method, params), do: helper(session, method, params)
  @doc false
  def helper_ready_for_agent_space, do: helper_ready()
  @doc false
  def not_found_for_agent_space?(reason), do: not_found?(reason)
  @doc false
  def nsid_for_agent_space?(s), do: nsid?(s)
  @doc false
  def record_key_for_agent_space?(s), do: record_key?(s)
  @doc false
  def resolve_for_agent_space(session, actor), do: resolve_actor(session, actor)
  @doc false
  def failure_text_for_agent_space(reason),
    do: to_failure(reason).message || inspect(reason, limit: 5)

  @doc false
  # `agent` as this account's PDS lists it among the agents it answers for
  # (`listAgents`, with depth and via): who reads an agent's space comes from
  # the chain, not from member rows. `{:ok, nil}` when it isn't listed.
  def listed_agent_for_agent_space(session, agent) do
    with {:ok, names} <- names(), do: find_listed(session, names, agent, nil, 0)
  end

  # Page by page, at most 20 pages (2000 agents): past that, said as not
  # read, never as not listed.
  defp find_listed(_session, _names, _agent, _cursor, 20),
    do:
      {:error,
       Failure.new(:indeterminate,
         detail: :list_cut_off,
         message: "this account answers for more agents than at_mcp reads (2000)"
       )}

  defp find_listed(session, names, agent, cursor, pages) do
    params = %{includeDescendants: true, limit: 100}
    params = if cursor, do: Map.put(params, :cursor, cursor), else: params

    with {:ok, listed} <- agent_get(session, names, "listAgents", params) do
      case Enum.find(listed["agents"] || [], &(&1["did"] == agent)) do
        nil ->
          case listed["cursor"] do
            c when is_binary(c) and c != "" and c != cursor ->
              find_listed(session, names, agent, c, pages + 1)

            _ ->
              {:ok, nil}
          end

        found ->
          {:ok, found}
      end
    end
  end

  @doc false
  # The account's own PDS's service DID (`describeServer`'s `did`): an agent
  # space's managing app is `<it>#town_delve_agent_space`.
  def pds_did_for_agent_space(session), do: pds_did(session)
  @doc false
  # Whether a fresh sign-in for this account would ask for a scope that
  # makes `space` (`scope_for/2`).
  def asks_for_space_for_agent_space?(did, space), do: asks_for_space?(did, space)

  @doc "The DID of the account's own PDS, from its cached describeServer, or an error."
  def pds_did_of(session), do: pds_did(session)

  @doc false
  # The town's agent model as this account's own PDS describes it
  # (`describeServer`'s `town.delve`: `agentModel`, `agentFeatures`, and
  # `atMcp`, for `AtMcp.UpgradeNotice`), read afresh: `{:ok, map}`, or
  # `{:ok, nil}` where the PDS says nothing of it (a release before the
  # field). A `town.delve` may hold only `atMcp`, with the agent model off.
  def town_features_for_agent_space(session) do
    base =
      AtMcp.ATProto.base_url(session)
      |> String.trim_trailing("/")
      |> String.trim_trailing("/xrpc")

    # Its own deadline: a slow PDS refuses a note in 5 seconds, not 15.
    with {:ok, body} <-
           http(:get, base <> "/xrpc/com.atproto.server.describeServer", nil, %{},
             receive_timeout: 5_000,
             connect_options: [timeout: 5_000]
           ) do
      case body["town.delve"] do
        %{} = town -> {:ok, town}
        _ -> {:ok, nil}
      end
    end
  end

  @doc "An agent's space (`AtMcp.Spaces.AgentSpace`): the record tools and a principal's read."
  defdelegate put_space_record(session, collection, record, rkey, cid),
    to: AtMcp.Spaces.AgentSpace

  defdelegate get_space_record(session, collection, rkey), to: AtMcp.Spaces.AgentSpace

  defdelegate list_space_records(session, collection, limit, cursor),
    to: AtMcp.Spaces.AgentSpace

  defdelegate delete_space_record(session, collection, rkey, cid), to: AtMcp.Spaces.AgentSpace

  defdelegate get_agent_space(session, agent, collection, limit, cursor),
    to: AtMcp.Spaces.AgentSpace

  defp invalid(field, why),
    do: {:error, Failure.new(:refused, detail: :invalid_argument, message: "#{field} #{why}")}
end
