defmodule AtMcp.Spaces.AgentSpace do
  @moduledoc """
  An agent's space: the open place where an agent keeps whatever records it
  likes, its notes among them (Delvetown's agent model, `docs/agent-model.md`,
  "Spaces and groups").

  - **Where:** `at:space/<agent DID>/town.delve.space.agent/self`
    (`uri/1`): the agent itself is the authority. It is a managed space
    (`com.atproto.managedspace.policy`) whose managing app is the town PDS
    (`<its service DID>#town_delve_agent_space`): the agent alone writes, and
    the agent and every principal up its chain by live pair read, as the PDS
    decides each time it issues a space credential. It keeps no member rows;
    who reads comes from the chain (`listAgents`). at_mcp makes it, with that
    policy, at the account's first write there, for every account, agent or
    not (`ensure/3`), or when it copies the account's earlier notes in
    (`migrate/2`). The PDS makes it only for a session whose scope allows
    it: a `space:` scope for the type with `manage=create`, which at_mcp's
    key sign-in asks for (`transition:generic` doesn't cover spaces). An agent
    paired before 0.6.2 may have one the town PDS made at approval; at_mcp
    writes there.
  - **What:** any record type (any valid NSID), each at most
    `max_record_bytes/0` as JSON. A change or a delete names the version it
    was read at (its `cid`), as the note tools do.
  - **Who reads it:** the agent, every principal up its chain, and the apps
    they grant (`AtMcp.Spaces.readable_by/0`); a principal reads with a space
    credential (a delegation token from its PDS, exchanged at the agent's),
    never with its session. It is **not encrypted**: the
    operators of the servers holding it can read it.
  - **Moving in:** until the agent model, an agent's state lived in a space
    under its principal (`at:space/<principal>/town.delve.space.agent/<agent>`),
    or, for an account with no principal, under its own DID with its DID as
    key. `migrate/1` copies the agent's own records from those into this
    space once, under the same keys, and leaves them where they were.

  A space's `putRecord` takes no `swapRecord`, so the `cid` check narrows the
  window between read and write without closing it.
  """

  require Logger

  alias AtMcp.Effects.Failure
  alias AtMcp.Spaces
  alias ProtoRune.Session

  # The service fragment of the town PDS as an agent space's managing app.
  @managing_fragment "#town_delve_agent_space"

  # The agent's space's key. Its authority is the agent, so one key is enough.
  @key "self"

  # A record's size as JSON, at most: the note lexicon's own cap on a note's
  # text (300000 bytes, `AtMcp.Spaces`), so a note copied in always fits.
  @max_record_bytes 300_000

  # Member rows, as a memberspace publishes them: an agent's managed space
  # keeps none, and one copied in from an old space is never shown as a
  # record. `com.atproto.*` is the same on every network.
  @member_collection "com.atproto.memberspace.member"

  @doc "The URI of `agent`'s space, with the agent as authority."
  def uri(agent) when is_binary(agent), do: "at:space/#{agent}/#{type()}/#{@key}"

  @doc """
  Said beside an empty list of this account's notes or records when its own
  space isn't made yet: what it has from before is still where 0.5.x keeps
  it, and `migrate/2` copies what it hasn't copied before once the space is
  made. Who makes the space is said as `not_made/2` says it.
  """
  def missing_notice(session) do
    did = Session.did(session)

    "This account's own space (#{uri(did)}) isn't made yet, so it has nothing to list. Notes and records written before it are still where 0.5.x keeps them (the agent's state space under its principal, or under itself with no principal); nothing there was deleted. at_mcp makes the space at this account's first note or record there, or when it copies its earlier notes in, and copies in any it hasn't copied before, keeping the originals."
  end

  @doc "The space's key."
  def key, do: @key

  @doc "A record's size cap, in bytes of JSON."
  def max_record_bytes, do: @max_record_bytes

  @doc """
  The URI of the space an agent's state lived in before the agent model:
  under its principal, keyed by the agent's DID (`principal` is the agent
  itself for an account that governs itself).
  """
  def old_uri(principal, agent), do: "at:space/#{principal}/#{type()}/#{agent}"

  defp type, do: (AtMcp.Network.spaces() || %{state: "town.delve.space.agent"}).state

  # --- the agent's own space, as the agent ---

  @doc """
  This account's own space, ready to write: its URI. A write makes it
  when it isn't there yet (`ensure/3`).
  """
  def space(session) do
    with :ok <- Spaces.helper_ready_for_agent_space(),
         {:ok, managed} <- managed?(session) do
      if managed,
        do: {:ok, uri(Session.did(session))},
        else: {:error, not_here(session)}
    end
  end

  # The record tools on a PDS without agents' own spaces: nothing is made
  # or written, and the notes stay where 0.5.x keeps them.
  defp not_here(session),
    do:
      Failure.new(:refused,
        detail: :agent_space_not_served,
        message:
          "This account's PDS doesn't have agents' own spaces yet (its describeServer doesn't say town.delve.agentFeatures.managedSpace), so #{uri(Session.did(session))} isn't there to write or read. Nothing was written. The note tools work as before; the space record tools work once the PDS has them."
      )

  # --- the switch: an agent's own space, or 0.5.x's place for its notes ---

  # A no is looked at again after 30 seconds, so notes move soon after the
  # PDS has agents' own spaces. A yes is for good (`cached_managed/1`).
  # Failures aren't kept.
  @managed_no_ms 30_000

  @doc """
  Whether this account's notes and records live in its own space
  (`{:ok, true}`) or where 0.5.x keeps them (`{:ok, false}`: its state
  space under its principal, or under itself with no principal).

  Its own PDS says so: `describeServer`'s
  `town.delve.agentFeatures.managedSpace`, true only where the PDS makes
  agents' own spaces (`PDS_AGENT_MANAGED_SPACE` on); only an explicit
  false is a no. A PDS whose describeServer doesn't say (no `town.delve`,
  or one from before that field) is asked instead whether this account's own space
  exists, managed by it (`com.atproto.managedspace.policy`, `managingApp`
  `<its DID>#town_delve_agent_space`): only a PDS with the switch on makes
  one. An account with no principal never makes its own on that guess: a
  managed space made where the PDS doesn't manage it would shut its later
  principals out. An answer that can't be read is an error, never a no, so
  a note is never written to the old place while its own space is in use.

  A yes is for good: once an account's notes are in its own space, they stay
  there, across restarts (`AtMcp.Spaces.StateHome.own_space?/1`), whatever
  the PDS says later. A no is asked again after 30 seconds.
  """
  def managed?(session) do
    case Application.get_env(:at_mcp, :agent_space_switch, :detect) do
      # Tests pin it; nothing in a release sets it.
      :own -> {:ok, true}
      :old -> {:ok, false}
      _ -> cached_managed(session)
    end
  end

  @doc false
  # Forgets what was found for `did`, as after a sign-in elsewhere (tests).
  def forget_managed(did), do: :persistent_term.erase({__MODULE__, :managed, did})

  defp cached_managed(session) do
    did = Session.did(session)
    key = {__MODULE__, :managed, did}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      {true, _at} ->
        {:ok, true}

      {false, at} when now - at < @managed_no_ms ->
        {:ok, false}

      _ ->
        # Once this account's notes are in its own space, they stay there,
        # whatever the PDS says later, kept across restarts
        # (`AtMcp.Spaces.StateHome.own_space!/1`): no note is written to an
        # old place after the move has read it.
        found =
          if AtMcp.Spaces.StateHome.own_space?(did),
            do: {:ok, true},
            else: read_managed(session)

        case found do
          {:ok, true} ->
            # Kept for good where the state folder takes it; if it can't be
            # written now, the next call asks the PDS again.
            if AtMcp.Spaces.StateHome.own_space!(did) == :ok,
              do: :persistent_term.put(key, {true, now})

            {:ok, true}

          {:ok, false} ->
            :persistent_term.put(key, {false, now})
            {:ok, false}

          # What is wrong is the account's server or its sign-in: said as that.
          {:error, %Failure{detail: detail}} = said
          when detail in [:no_space_for_notes, :sign_in_needed, :sign_in_ended] ->
            said

          # Nothing was written: said as a refusal to try again, not as a
          # write whose outcome is unknown.
          {:error, reason} ->
            {:error,
             Failure.new(:refused,
               detail: :agent_space_switch_unread,
               message:
                 "Couldn't read whether this account's PDS has agents' own spaces (#{Spaces.failure_text_for_agent_space(reason)}), so nothing was written or read. Try again."
             )}
        end
    end
  end

  defp read_managed(session) do
    with {:ok, town} <- Spaces.town_features_for_agent_space(session) do
      case town do
        # Only an explicit answer counts. Without one (no town.delve, or a
        # PDS release before the field), its own space is looked for.
        %{"agentFeatures" => %{"managedSpace" => managed}} when is_boolean(managed) ->
          {:ok, managed}

        # Another server than the town's, which says nothing of the town: it
        # makes no such space, and no sign-in asks it for one
        # (`AtMcp.Spaces.scope_for/2`).
        nil ->
          if Spaces.without_town_model?(session),
            do: {:error, no_space(session)},
            else: own_space_managed(session)

        _ ->
          own_space_managed(session)
      end
    end
  end

  defp no_space(session),
    do:
      Failure.new(:refused,
        detail: :no_space_for_notes,
        message:
          "This account's server (#{Spaces.own_server_name(session)}) has no space for notes or an agent's own records: only Delvetown's server does, and this account is hosted elsewhere. Nothing was written or read. Signing in another way doesn't change that. Keep notes somewhere else, or use an account hosted on Delvetown."
      )

  # No `managedSpace` in describeServer: whether this account's own space is
  # there, managed by its PDS. Only its authority reads its policy.
  defp own_space_managed(session) do
    with {:ok, pds} <- Spaces.pds_did_for_agent_space(session) do
      case Spaces.helper_for_agent_space(session, "space.get", %{
             space: uri(Session.did(session))
           }) do
        {:ok, %{} = got} ->
          policy = got["policy"] || get_in(got, ["body", "policy"])
          {:ok, managed_by?(policy, pds)}

        {:ok, _} ->
          {:ok, false}

        {:error, %Failure{detail: "SpaceNotFound"}} ->
          {:ok, false}

        {:error, _} = error ->
          error
      end
    end
  end

  defp managed_by?(%{"$type" => "com.atproto.managedspace.policy", "managingApp" => app}, pds),
    do: app == pds <> @managing_fragment

  defp managed_by?(_policy, _pds), do: false

  @doc """
  Whether `agent`'s own space is there and this account reads it, for a
  principal approving it: the town PDS makes it at approval where it has
  agents' own spaces. `:yes`; `:no` when the PDS says it isn't (missing,
  or refused to this account): then the principal makes 0.5.x's space for
  its notes, which costs nothing if the agent's own space turns up later;
  `{:error, _}` when it can't be read now, and nothing is made.
  """
  def readable(session, agent) do
    case Spaces.helper_for_agent_space(session, "space.records.list", %{
           space: uri(agent),
           repo: agent,
           limit: 1
         }) do
      {:ok, _} -> :yes
      # Not there, or not for this account: the PDS answered.
      {:error, %Failure{kind: kind}} when kind in [:refused, :auth_refused] -> :no
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Runs `write` (a write into this account's space). If the space isn't
  there, at_mcp makes it and writes again: for every account, agent or not.

  - Made only on the PDS's own word, read now (`managing_now/2`): never on a
    yes kept from before (`managed?/1`), since a managed space made where
    the PDS no longer manages them would shut its principals out.
  - `SpaceAlreadyExists` (made meanwhile, or by the town PDS at approval for
    an agent paired before 0.6.2) is written to as made.
  - The PDS makes it only for a session whose scope allows it: for an
    OAuth session, a `space:` scope for the type with `manage=create`
    (`transition:generic` doesn't cover spaces). Refused for want of it
    (403 `ScopeMissingError`), an account whose fresh sign-in would ask for
    it (`AtMcp.Spaces.scope_for/2`) signs in again once and makes it; else
    it is told so plainly (`:agent_space_scope_missing`). After that
    refusal, whatever the make answers next (another refusal, a 500), no
    other make is tried for this account for 10 minutes, so neither a note
    nor the move of earlier notes signs in or asks again each time.
  """
  def ensure(result, session, write) do
    case result do
      {:error, %Failure{detail: "SpaceNotFound"}} ->
        did = Session.did(session)

        with :ok <- scope_not_held(did),
             :ok <- managing_now(session, did),
             {:ok, pds} <- Spaces.pds_did_for_agent_space(session) do
          create = fn ->
            Spaces.helper_for_agent_space(session, "space.create", %{
              type: type(),
              skey: @key,
              # A managed space, as the town PDS makes an agent's: the
              # PDS decides who reads (the agent, and its chain) each
              # time it issues a credential. Any other policy is refused
              # (InvalidAgentSpacePolicy).
              policy: "managed",
              managingApp: "#{pds}#{@managing_fragment}"
            })
          end

          case create.() do
            {:ok, _} ->
              forget_scope_hold(did)
              write.()

            # Made meanwhile, by another session, or by the town PDS at
            # approval: write there.
            {:error, %Failure{detail: "SpaceAlreadyExists"}} ->
              forget_scope_hold(did)
              write.()

            {:error, %Failure{} = f} ->
              if scope_missing?(f),
                do: create_after_sign_in(did, create, write, f),
                else: {:error, f}

            error ->
              error
          end
        end

      {:error, %Failure{detail: "SpaceAlreadyExists"}} ->
        write.()

      other ->
        other
    end
  end

  # What a PDS answers a session whose scope doesn't allow the make: the
  # live PDS's ScopeMissingError (403), and the names the helper's own
  # scope refusals use.
  @scope_refusals ["ScopeMissingError", "ScopeMissing", "InsufficientScope"]

  @doc false
  def scope_missing?(%Failure{detail: d}), do: d in @scope_refusals
  def scope_missing?(_), do: false

  # A session from before the scope was asked for: a fresh sign-in asks for
  # it (where it would), once, and the make is tried again. Still refused,
  # or no fresh sign-in here (no login key), it is said and held.
  defp create_after_sign_in(did, create, write, refused) do
    retried =
      if Spaces.asks_for_space_for_agent_space?(did, uri(did)) do
        case AtMcp.Spaces.Login.fresh(did) do
          {:ok, _creds} -> create.()
          {:error, _} -> {:error, refused}
        end
      else
        {:error, refused}
      end

    case retried do
      {:ok, _} ->
        write.()

      {:error, %Failure{detail: "SpaceAlreadyExists"}} ->
        write.()

      {:error, %Failure{} = f} ->
        # Held on any failure here, not only the scope's: otherwise a make
        # that fails some other way after the fresh sign-in (a 500) would
        # sign in again at every later note (security review of
        # at_mcp#590).
        hold_scope(did, refused)

        if scope_missing?(f),
          do: {:error, scope_needed(did, f)},
          else: {:error, f}

      error ->
        hold_scope(did, refused)
        error
    end
  end

  # After a refusal for want of the scope, no other make is tried for this
  # account for a while: a pass of the notes move, or the agent's next note,
  # would only be refused again. A make that works, or finds the space made,
  # ends it.
  @scope_hold_ms 10 * 60_000

  defp scope_not_held(did) do
    case :persistent_term.get({__MODULE__, :scope_hold, did}, nil) do
      {until, failure} ->
        if System.monotonic_time(:millisecond) < until,
          do: {:error, failure},
          else: forget_scope_hold(did)

      nil ->
        :ok
    end
  end

  defp hold_scope(did, f) do
    :persistent_term.put(
      {__MODULE__, :scope_hold, did},
      {System.monotonic_time(:millisecond) + @scope_hold_ms, scope_needed(did, f)}
    )
  end

  @doc false
  def forget_scope_hold(did) do
    :persistent_term.erase({__MODULE__, :scope_hold, did})
    :ok
  end

  defp scope_needed(did, f) do
    Failure.new(:refused,
      detail: :agent_space_scope_missing,
      message:
        "This account's own space (#{uri(did)}) isn't made: its PDS makes it only for a sign-in whose scope allows it, and this account's sign-in here doesn't (its PDS said: #{Spaces.failure_text_for_agent_space(f)}). Nothing was written; earlier notes stay where they are. Sign the account in again so it grants that (one with a login key: at_mcp-accounts reload; one signed in through the browser: at_mcp-accounts login NAME, approving all it asks for), then try again. at_mcp doesn't try to make it again for #{div(@scope_hold_ms, 60_000)} minutes."
    )
  end

  # describeServer, read afresh, says managedSpace: true in so many words.
  defp managing_now(session, did) do
    case Spaces.town_features_for_agent_space(session) do
      {:ok, %{"agentFeatures" => %{"managedSpace" => true}}} ->
        :ok

      {:ok, _} ->
        {:error,
         Failure.new(:refused,
           detail: :agent_space_not_served,
           message:
             "This account's own space (#{uri(did)}) isn't made: its PDS doesn't say now that it has agents' own spaces (describeServer's town.delve.agentFeatures.managedSpace), and one made without it would shut this account's later principals out. Nothing was written. Try again once the PDS has them."
         )}

      {:error, reason} ->
        {:error,
         Failure.new(:refused,
           detail: :agent_space_switch_unread,
           message:
             "Couldn't read whether this account's PDS has agents' own spaces (#{Spaces.failure_text_for_agent_space(reason)}), so nothing was made or written. Try again."
         )}
    end
  end

  # The space as the helper names a record in it.
  defp record_uri(space, did, collection, rkey), do: "#{space}/#{did}/#{collection}/#{rkey}"

  @doc false
  def check(:put_space_record, [collection, record, rkey, cid]) do
    with :ok <- collection_arg(collection),
         :ok <- not_protocol(collection),
         :ok <- not_a_note(collection),
         :ok <- optional_rkey(rkey),
         :ok <- optional_cid(cid, rkey),
         {:ok, _} <- typed(record, collection),
         do: :ok
  end

  def check(:get_space_record, [collection, rkey]) do
    with :ok <- collection_arg(collection), do: rkey_arg(rkey)
  end

  def check(:list_space_records, [collection | _]) do
    if is_nil(collection), do: :ok, else: collection_arg(collection)
  end

  def check(:delete_space_record, [collection, rkey, cid]) do
    with :ok <- collection_arg(collection),
         :ok <- not_protocol(collection),
         :ok <- rkey_arg(rkey),
         do: cid_arg(cid, "delete")
  end

  def check(:get_agent_space, [_agent, collection | _]) do
    if is_nil(collection), do: :ok, else: collection_arg(collection)
  end

  def check(_op, _args), do: :ok

  @doc """
  Writes `record` in this account's space under `collection`. Without
  `rkey`, the server picks the key; with one, a record already there is
  replaced only when `cid` names its current version, and one that isn't
  there is made.
  """
  def put_space_record(session, collection, record, rkey \\ nil, cid \\ nil) do
    with :ok <- check(:put_space_record, [collection, record, rkey, cid]),
         {:ok, record} <- typed(record, collection),
         {:ok, space} <- space(session) do
      put(session, space, collection, record, rkey, cid)
    end
  end

  @doc false
  # The write itself, for the note tools too: `cid` nil makes a new record
  # (refused if one is at `rkey`); a cid replaces only that version.
  def put(session, space, collection, record, rkey, cid) do
    did = Session.did(session)

    current =
      case rkey do
        nil ->
          {:ok, nil}

        rkey ->
          case read(session, space, collection, rkey) do
            # No space yet holds no record: the write below makes it.
            {:error, %Failure{detail: "SpaceNotFound"}} -> {:ok, nil}
            other -> other
          end
      end

    with {:ok, current} <- current,
         :ok <- same_version(cid, current, collection, rkey) do
      write = fn ->
        if is_nil(current) do
          Spaces.helper_for_agent_space(
            session,
            "space.records.create",
            %{space: space, collection: collection, record: record}
            |> then(&if(rkey, do: Map.put(&1, :rkey, rkey), else: &1))
          )
        else
          Spaces.helper_for_agent_space(session, "space.records.put", %{
            space: space,
            collection: collection,
            rkey: rkey,
            record: record
          })
        end
      end

      case write.() |> ensure(session, write) do
        {:ok, %{} = written} ->
          uri = written["uri"] || (rkey && record_uri(space, did, collection, rkey))
          {:ok, summary(uri, collection, written["cid"], record, space)}

        {:ok, other} ->
          {:error,
           Failure.new(:indeterminate, detail: :unreadable_write, message: inspect(other))}

        error ->
          error
      end
    end
  end

  @doc "One record of this account's space, by collection and key."
  def get_space_record(session, collection, rkey) do
    with :ok <- check(:get_space_record, [collection, rkey]),
         {:ok, space} <- space(session) do
      case read(session, space, collection, rkey) do
        {:ok, nil} ->
          {:error,
           Failure.new(:refused,
             detail: :record_not_found,
             message:
               "There's no #{collection} record with rkey #{rkey} in this agent's space: it was deleted, or never written. list_space_records lists them."
           )}

        {:ok, got} ->
          {:ok,
           summary(
             got["uri"] || record_uri(space, Session.did(session), collection, rkey),
             collection,
             got["cid"],
             got["value"] || %{},
             space
           )}

        {:error, %Failure{detail: "SpaceNotFound"}} ->
          {:error, not_made(space)}

        error ->
          error
      end
    end
  end

  @doc false
  # A record of this account's space, `{:ok, nil}` when there is none.
  def read(session, space, collection, rkey) do
    case Spaces.helper_for_agent_space(session, "space.records.get", %{
           space: space,
           collection: collection,
           rkey: rkey
         }) do
      {:ok, got} ->
        {:ok, got}

      {:error, reason} = error ->
        if Spaces.not_found_for_agent_space?(reason), do: {:ok, nil}, else: error
    end
  end

  @doc """
  A page of this account's records in its space, newest first: of one
  collection, or of every collection.
  """
  def list_space_records(session, collection \\ nil, limit \\ nil, cursor \\ nil) do
    with :ok <- check(:list_space_records, [collection, limit, cursor]),
         {:ok, space} <- space(session) do
      case list(session, space, Session.did(session), collection, limit, cursor) do
        {:ok, page} ->
          {:ok, page}

        {:error, %Failure{detail: "SpaceNotFound"}} ->
          {:ok,
           %{
             records: [],
             cursor: nil,
             space: space,
             readable_by: Spaces.readable_by(),
             notice: missing_notice(session)
           }}

        error ->
          error
      end
    end
  end

  defp list(session, space, repo, collection, limit, cursor) do
    params =
      %{space: space, limit: limit || AtMcp.Effects.page_limits().default, cursor: cursor}
      |> then(&if(collection, do: Map.put(&1, :collection, collection), else: &1))
      |> then(&if(repo != Session.did(session), do: Map.put(&1, :repo, repo), else: &1))

    with {:ok, page} <- Spaces.helper_for_agent_space(session, "space.records.list", params) do
      {:ok,
       %{
         records:
           for r <- page["records"] || [],
               {c, k} = path(r, collection),
               # Never a member row as a record (a managed space keeps none).
               c != @member_collection do
             summary(
               r["uri"] || (c && k && record_uri(space, repo, c, k)),
               c,
               r["cid"],
               r["value"] || %{},
               space
             )
           end,
         cursor: page["cursor"],
         later_page: is_binary(cursor) and cursor != "",
         space: space,
         readable_by: Spaces.readable_by()
       }}
    end
  end

  @doc """
  Deletes one record of this account's space, only at the version `cid`
  names. One that isn't there is said so, with nothing sent.
  """
  def delete_space_record(session, collection, rkey, cid) do
    with :ok <- check(:delete_space_record, [collection, rkey, cid]),
         {:ok, space} <- space(session) do
      delete(session, space, collection, rkey, cid)
    end
  end

  @doc false
  def delete(session, space, collection, rkey, cid) do
    case read(session, space, collection, rkey) do
      {:ok, nil} ->
        {:error,
         Failure.new(:refused,
           detail: :record_not_found,
           message:
             "No #{collection} record with rkey #{rkey} in this agent's space; nothing was deleted."
         )}

      {:ok, got} ->
        with :ok <- same_version(cid, got, collection, rkey),
             {:ok, _} <-
               Spaces.helper_for_agent_space(session, "space.records.delete", %{
                 space: space,
                 collection: collection,
                 rkey: rkey
               }) do
          {:ok,
           %{deleted: true, collection: collection, rkey: rkey, readable_by: Spaces.readable_by()}}
        end

      {:error, %Failure{detail: "SpaceNotFound"}} ->
        {:error, not_made(space)}

      error ->
        error
    end
  end

  defp not_made(space) do
    Failure.new(:refused,
      detail: "SpaceNotFound",
      message:
        "This account's space (#{space}) isn't made yet, so it holds nothing. at_mcp makes it at this account's first write there."
    )
  end

  # --- an agent's space, as its principal ---

  @doc """
  `agent`'s space as a principal up its chain reads it: its members, and a
  page of the agent's records there, newest first (of one collection, or of
  all). The town PDS decides who may read it; one not up the chain is
  refused by it.
  """
  def get_agent_space(session, agent, collection \\ nil, limit \\ nil, cursor \\ nil) do
    with :ok <- check(:get_agent_space, [agent, collection, limit, cursor]),
         :ok <- Spaces.helper_ready_for_agent_space(),
         {:ok, agent} <- Spaces.resolve_for_agent_space(session, agent) do
      space = uri(agent)

      case list(session, space, agent, collection, limit, cursor) do
        {:ok, page} ->
          {:ok,
           page
           |> Map.put(:agent, agent)
           |> Map.put(:members, members(session, agent))}

        {:error, %Failure{detail: "SpaceNotFound"}} ->
          {:ok,
           %{
             agent: agent,
             space: space,
             exists: false,
             records: [],
             cursor: nil,
             members: nil,
             why:
               "#{agent}'s space isn't there for this account: either it isn't made yet (the agent's at_mcp makes it at the agent's first note), or this account isn't up the agent's chain. The PDS answers both the same way, so as not to say whether a space it may not show exists.",
             readable_by: Spaces.readable_by()
           }}

        # Not a member: said as what it is. Any other refusal passes as it is.
        {:error, %Failure{kind: :refused, detail: d} = f}
        when d in ["Forbidden", "NotAMember"] ->
          {:error,
           %{
             f
             | message:
                 "#{agent}'s space (#{space}) can't be read by this account: only the agent and the principals up its chain are its members. #{f.message}"
           }}

        error ->
          error
      end
    end
  end

  # Who reads the space. It is a managed space (`com.atproto.managedspace.policy`,
  # the town PDS its managing app): the agent writes, and the agent and
  # everyone up its chain by live pair read, as the PDS decides each time it
  # issues a space credential. It keeps no member rows, so who reads comes
  # from the chain: this account's place in it, from `listAgents` (`depth`,
  # `via`). Never said as nobody.
  defp members(session, agent) do
    base = %{
      authority: agent,
      writers: [agent],
      readers: "the agent, and every principal up its chain by live pair"
    }

    case Spaces.listed_agent_for_agent_space(session, agent) do
      {:ok, %{} = listed} ->
        Map.put(base, :this_account, %{
          depth: listed["depth"],
          via: listed["via"] || listed["principal"]
        })

      {:ok, nil} ->
        Map.put(
          base,
          :why,
          "#{agent} isn't on the list of the agents this account answers for.#{Spaces.list_may_be_short(session)}"
        )

      {:error, reason} ->
        Map.put(
          base,
          :why,
          "Where this account stands in the agent's chain couldn't be read: #{Spaces.failure_text_for_agent_space(reason)}"
        )
    end
  end

  # --- moving in, once ---

  @doc """
  Copies this account's own records from the spaces its state lived in
  before the agent model (`old_uri/2`: under each principal it was bound to
  or is now confirmed for, the current one first, and under itself) into its
  space (`uri/1`), under the same keys, once.

  - A record already there is never overwritten (create-only).
  - Each record copied, or found there already, is remembered by its source
    (`AtMcp.Spaces.StateHome.copied!/3`) and never copied again, so a record
    the agent deletes in its space stays deleted, after a pass cut short
    too. A source copied whole (`migrated/1`) is still read at each pass,
    for records written there since (another at_mcp of the same agent, or a
    PDS that turned agents' own spaces off and on); it logs only when it
    copies one.
  - A record the space record tools would refuse (`com.atproto.*`, past
    `max_record_bytes/0`), or one the server refuses, is skipped with a log
    line, never retried forever.
  - Each source is tried on its own: one that can't be read now doesn't keep
    the others from moving.
  - Nothing is deleted from the old spaces. A line is logged per account and
    source.

  Answers `{:ok, %{copied: n, sources: [...]}}` when every source is done,
  else the first failure (its sources tried again on the next pass).
  """
  def migrate(session, principals) do
    did = Session.did(session)
    to = uri(did)
    done = AtMcp.Spaces.StateHome.migrated(did)

    sources =
      (Enum.map(principals, &old_uri(&1, did)) ++ [old_uri(did, did)])
      |> Enum.uniq()
      |> Enum.reject(&(&1 == to))

    results =
      for from <- sources do
        case copy(session, from, to, from in done) do
          {:ok, n} ->
            :ok = AtMcp.Spaces.StateHome.migrated!(did, from)
            {:ok, from, n}

          {:error, reason} ->
            {:error, reason}
        end
      end

    case for({:error, reason} <- results, do: reason) do
      [] ->
        {:ok,
         %{
           copied: Enum.sum(for {:ok, _, n} <- results, do: n),
           sources: for({:ok, from, _} <- results, do: from)
         }}

      [first | _] ->
        {:error, first}
    end
  end

  # Pages read of one old space, at most: past it, the source isn't done.
  @max_pages 100

  # Refusals about the record itself (its shape, its size): the only ones a
  # record is skipped for, for good. Anything else (the session, the space,
  # the principal lookup, a rate limit) leaves the source for the next pass.
  @record_refusals [
    "InvalidRecord",
    "RecordTooLarge",
    "PayloadTooLarge",
    "LexiconValidationError",
    "InvalidType",
    :invalid_argument
  ]
  defp copy(session, from, to, again?) do
    did = Session.did(session)

    case own_records(session, from) do
      # Nothing there to bring: never made, or gone with its principal.
      {:error, %Failure{detail: "SpaceNotFound"}} ->
        unless again?,
          do:
            Logger.info(
              "notes migration for #{did}: nothing to copy from #{from} (no such space)"
            )

        {:ok, 0}

      {:error, reason} ->
        Logger.warning(
          "notes migration for #{did}: #{from} couldn't be read; tried again at the next pass: #{Spaces.failure_text_for_agent_space(reason)}"
        )

        {:error, reason}

      {:ok, []} ->
        unless again?, do: Logger.info("notes migration for #{did}: nothing to copy from #{from}")
        {:ok, 0}

      {:ok, mine} ->
        copied_before = AtMcp.Spaces.StateHome.copied(did, from)

        # Nothing new since a pass that copied it all: its own space isn't
        # read at all.
        fresh? =
          Enum.any?(mine, &(not MapSet.member?(copied_before, "#{&1.collection}/#{&1.rkey}")))

        with {:ok, there} <- if(fresh?, do: own_records_or_none(session, to), else: {:ok, []}) do
          present = MapSet.new(there, &"#{&1.collection}/#{&1.rkey}")

          result =
            Enum.reduce_while(mine, {:ok, 0, 0}, fn r, {:ok, n, skipped} ->
              key = "#{r.collection}/#{r.rkey}"

              cond do
                MapSet.member?(copied_before, key) ->
                  {:cont, {:ok, n, skipped}}

                # There already: remembered, so deleting it there later
                # doesn't bring it back from here.
                MapSet.member?(present, key) ->
                  :ok = AtMcp.Spaces.StateHome.copied!(did, from, key)
                  {:cont, {:ok, n, skipped}}

                not copyable?(r) ->
                  Logger.warning(
                    "notes migration for #{did}: skipped #{key} from #{from}: a record the space record tools refuse (com.atproto.*, or past #{@max_record_bytes} bytes)"
                  )

                  {:cont, {:ok, n, skipped + 1}}

                true ->
                  write = fn ->
                    Spaces.helper_for_agent_space(session, "space.records.create", %{
                      space: to,
                      collection: r.collection,
                      rkey: r.rkey,
                      record: r.value
                    })
                  end

                  case write.() |> ensure(session, write) do
                    {:ok, _} ->
                      :ok = AtMcp.Spaces.StateHome.copied!(did, from, key)
                      {:cont, {:ok, n + 1, skipped}}

                    # Made meanwhile, by an earlier pass: there already.
                    {:error, %Failure{detail: d}} when d in ["RecordAlreadyExists", "InvalidSwap"] ->
                      :ok = AtMcp.Spaces.StateHome.copied!(did, from, key)
                      {:cont, {:ok, n, skipped}}

                    # The space isn't there yet: the whole source waits.
                    {:error, %Failure{detail: "SpaceNotFound"} = f} ->
                      {:halt, {:error, f}}

                    # The server refuses this record for good (its shape, its
                    # size): skipped, said. A refusal of the session or the
                    # space (scope, auth, rate) isn't about the record, and
                    # the source waits for the next pass.
                    {:error, %Failure{kind: :refused, detail: d} = f}
                    when d in @record_refusals ->
                      Logger.warning(
                        "notes migration for #{did}: skipped #{key} from #{from}: refused (#{Spaces.failure_text_for_agent_space(f)})"
                      )

                      :ok = AtMcp.Spaces.StateHome.copied!(did, from, key)
                      {:cont, {:ok, n, skipped + 1}}

                    {:error, reason} ->
                      {:halt, {:error, reason}}
                  end
              end
            end)

          case result do
            {:ok, 0, 0} when again? ->
              {:ok, 0}

            {:ok, n, skipped} ->
              Logger.info(
                "notes migration for #{did}: copied #{n} of #{length(mine)} records from #{from} to #{to}#{if skipped > 0, do: " (#{skipped} skipped)", else: ""}; the old ones are kept"
              )

              {:ok, n}

            {:error, reason} ->
              Logger.warning(
                "notes migration for #{did}: copying from #{from} to #{to} didn't finish; tried again at the next pass: #{Spaces.failure_text_for_agent_space(reason)}"
              )

              {:error, reason}
          end
        end
    end
  end

  # What the space record tools would write: never the protocol's own
  # records, and none past the size cap.
  defp copyable?(%{collection: c, value: v}) do
    not String.starts_with?(String.downcase(c), "com.atproto.") and is_map(v) and
      case Jason.encode(v) do
        {:ok, json} -> byte_size(json) <= @max_record_bytes
        _ -> false
      end
  end

  # The new space not made yet holds nothing; a write there says why.
  defp own_records_or_none(session, space) do
    # Only which keys are there: never the records' contents.
    case own_records(session, space) do
      {:ok, records} -> {:ok, Enum.map(records, &Map.delete(&1, :value))}
      {:error, %Failure{detail: "SpaceNotFound"}} -> {:ok, []}
      other -> other
    end
  end

  # Every record this account has in `space`, a page at a time, at most
  # `@max_pages`; a cursor that repeats, or more pages, isn't a whole read.
  defp own_records(session, space, cursor \\ nil, acc \\ [], pages \\ 0) do
    case Spaces.helper_for_agent_space(session, "space.records.list", %{
           space: space,
           limit: 100,
           cursor: cursor
         }) do
      {:ok, %{"records" => records} = page} ->
        # Newest pages first in `acc`, each in its order: reversed once at the end.
        acc = [
          for(
            r <- records,
            {collection, rkey} = path(r, nil),
            is_binary(collection) and is_binary(rkey),
            do: %{collection: collection, rkey: rkey, value: r["value"]}
          )
          | acc
        ]

        case page["cursor"] do
          c when is_binary(c) and c != "" and records != [] ->
            if c == cursor or pages + 1 >= @max_pages,
              do:
                {:error,
                 Failure.new(:indeterminate,
                   detail: :read_cut_off,
                   message: "#{space} couldn't be read whole (its pages didn't end)"
                 )},
              else: own_records(session, space, c, acc, pages + 1)

          _ ->
            {:ok, acc |> Enum.reverse() |> Enum.concat()}
        end

      {:error, _} = error ->
        error
    end
  end

  # A listed record's collection and key: given, or from its URI
  # (`at:space/<authority>/<type>/<skey>/<repo>/<collection>/<rkey>`).
  defp path(r, collection) do
    case {r["collection"] || collection, r["rkey"]} do
      {c, k} when is_binary(c) and is_binary(k) ->
        {c, k}

      _ ->
        case String.split(r["uri"] || "", "/") |> Enum.take(-2) do
          [c, k] when c != "" and k != "" -> {c, k}
          _ -> {nil, nil}
        end
    end
  end

  # --- results and checks ---

  defp summary(uri, collection, cid, value, space) do
    value = if is_map(value), do: value, else: %{}

    %{
      uri: uri,
      collection: collection,
      rkey: uri && uri |> String.split("/") |> List.last(),
      cid: cid,
      created_at: value["createdAt"],
      updated_at: value["updatedAt"],
      record: value,
      space: space,
      readable_by: Spaces.readable_by()
    }
  end

  # With the cid it was read at, a record changed since is refused, not
  # overwritten; a new record names none.
  defp same_version(nil, nil, _collection, _rkey), do: :ok

  defp same_version(nil, %{"cid" => current}, collection, rkey),
    do:
      {:error,
       Failure.new(:refused,
         detail: :record_exists,
         message:
           "A #{collection} record with rkey #{rkey} is already in this agent's space (cid #{current}); nothing was written. To replace it, read it with get_space_record and pass its cid; to keep both, leave rkey out."
       )}

  defp same_version(cid, nil, collection, rkey) when is_binary(cid),
    do:
      {:error,
       Failure.new(:refused,
         detail: :record_not_found,
         message:
           "There's no #{collection} record with rkey #{rkey} in this agent's space to replace at cid #{cid}; nothing was written. Leave cid out to make it."
       )}

  defp same_version(cid, %{"cid" => cid}, _collection, _rkey) when is_binary(cid), do: :ok

  defp same_version(cid, %{"cid" => current} = got, collection, rkey)
       when is_binary(cid) and is_binary(current),
       do:
         {:error,
          Failure.new(:refused,
            detail: :record_changed,
            message:
              "The #{collection} record #{rkey} is now at cid #{got["cid"]}, not #{cid}: it changed since that cid was read, or the cid is wrong. Nothing was written. Read it again with get_space_record, and decide whether to apply your change with the new cid. (This check is best-effort: a space's putRecord has no swapRecord.)"
          )}

  # A record read back without its version can't be checked: nothing is
  # written over it.
  defp same_version(_cid, _got, collection, rkey),
    do:
      {:error,
       Failure.new(:indeterminate,
         detail: :record_version_unreadable,
         message:
           "The #{collection} record #{rkey} came back without its cid, so whether it changed can't be told; nothing was written. Try again."
       )}

  defp collection_arg(c) when is_binary(c) do
    if Spaces.nsid_for_agent_space?(c),
      do: :ok,
      else:
        invalid(
          "collection",
          "must be an NSID, such as com.example.thing: a reversed domain name and a name, separated by dots"
        )
  end

  defp collection_arg(_), do: invalid("collection", "is required")

  # The protocol's own records in a space (`com.atproto.*`: its published
  # policy and member records among them) are the space's machinery, kept by the server:
  # an agent writing them would change who the space says can read it.
  defp not_protocol(collection) do
    if String.starts_with?(String.downcase(collection), "com.atproto."),
      do:
        invalid(
          "collection",
          "#{collection} is the protocol's own: the space's server keeps those records (its member list among them), so no tool writes or deletes them"
        ),
      else: :ok
  end

  # A note keeps its own shape (text, title, tags, the lexicon's limits), so
  # notes are written with the note tools; reading and deleting them here is
  # fine.
  defp not_a_note(collection) do
    note = (AtMcp.Network.spaces() || %{})[:note]

    if is_binary(note) and String.downcase(collection) == String.downcase(note),
      do:
        invalid(
          "collection",
          "#{collection} is this agent's notes: write them with create_note and update_note, which keep a note's shape"
        ),
      else: :ok
  end

  defp rkey_arg(rkey) when is_binary(rkey) and rkey != "" do
    if Spaces.record_key_for_agent_space?(rkey),
      do: :ok,
      else:
        invalid(
          "rkey",
          ~s(must be a record key: 1 to 512 characters, each a letter, a digit, or one of . _ : ~ -, and not "." or "..")
        )
  end

  defp rkey_arg(_), do: invalid("rkey", "is required")

  defp optional_rkey(nil), do: :ok
  defp optional_rkey(rkey), do: rkey_arg(rkey)

  defp optional_cid(nil, _rkey), do: :ok

  defp optional_cid(cid, rkey) when is_binary(cid) and cid != "" do
    if is_nil(rkey),
      do: invalid("cid", "applies only to an existing record, so give rkey as well"),
      else: :ok
  end

  defp optional_cid(_cid, _rkey), do: invalid("cid", "must be the cid a read gave")

  defp cid_arg(cid, _verb) when is_binary(cid) and cid != "", do: :ok

  defp cid_arg(_cid, verb),
    do:
      invalid(
        "cid",
        "is required. Read the record first with get_space_record (or list_space_records), and pass the cid it gives: a #{verb} made from an old read would otherwise undo what another session changed since"
      )

  # The record as written: `$type` the collection (set when left out), and
  # at most `@max_record_bytes` as JSON.
  defp typed(record, collection) when is_map(record) do
    record = Map.new(record, fn {k, v} -> {to_string(k), v} end)

    case Map.get(record, "$type", collection) do
      ^collection ->
        record = Map.put(record, "$type", collection)

        case Jason.encode(record) do
          {:ok, json} when byte_size(json) <= @max_record_bytes ->
            {:ok, record}

          {:ok, json} ->
            invalid(
              "record",
              "may be at most #{@max_record_bytes} bytes as JSON (this one is #{byte_size(json)}); split it into several records"
            )

          {:error, _} ->
            invalid("record", "must be a JSON object")
        end

      other ->
        invalid(
          "record",
          "has $type #{inspect(other)}, which isn't the collection #{collection}; leave $type out or make it the collection"
        )
    end
  end

  defp typed(_record, _collection), do: invalid("record", "must be a JSON object")

  defp invalid(field, why),
    do: {:error, Failure.new(:refused, detail: :invalid_argument, message: "#{field} #{why}")}
end
