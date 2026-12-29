defmodule AtMcp.MCP.Tools do
  @moduledoc """
  A tool's result, and its refusals, as text and structured content.

  The text of a refusal is built as `AtMcp.Reading`'s is, from
  `AtMcp.Reading.Text` pieces only: AtMcp's own words are `~L` constants, and
  every value that came from elsewhere goes through a renderer. What a
  service said (a refusal's message, which for a custom feed or a labeler is
  a third party's words passed on by the PDS) is one quoted literal, so it
  can never read as a line of AtMcp's own. `test/at_mcp/reading_text_test.exs`
  holds this module to that.
  """
  import AtMcp.Reading.Text

  # How an agent changes who answers for it, in an order that never leaves it
  # with nobody.
  @change_principal "(1) the agent names the new person (name_principal); (2) they accept, by endorsing it (endorse_agent, or in the app); (3) only then the old principal goes: the agent takes them off its identity (withdraw_principal_name with principal), or they end it themselves (withdraw_endorsement). In another order the agent has nobody in between who can stop it or approve a key for it. A stopped or paused agent can't name anyone, so start it first; but if its key leaked, start it only once a new key is approved, since starting it makes the leaked key work again."

  @doc "The refusal a retired tool answers, naming what replaced it."
  def retired(:create_agent),
    do:
      AtMcp.Effects.Failure.new(:refused,
        detail: :tool_retired,
        message:
          "create_agent is retired (removed after 2027-03-04): nothing was created. An agent joins by naming you: its operator runs at_mcp-accounts setup NAME --principal YOUR_HANDLE, and you endorse it with endorse_agent."
      )

  def retired(:adopt_agent),
    do:
      AtMcp.Effects.Failure.new(:refused,
        detail: :tool_retired,
        message:
          "adopt_agent is retired (removed after 2027-03-04): nothing changed. The agent names you itself (its name_principal), and you endorse it with endorse_agent."
      )

  def retired(:enroll_agent_key),
    do:
      retired_said(
        "enroll_agent_key is retired (removed after 2027-03-04): no key was enrolled. A principal no longer chooses an agent's key: its operator presents a new key (at_mcp-accounts request-key NAME), and a principal approves it with the key code the operator gives them (approve_key, or the app); replace_key revokes a leaked key first. To stop or start the agent, use stop_agent and start_agent."
      )

  def retired(:set_agent_status),
    do:
      retired_said(
        "set_agent_status is retired (removed after 2027-03-04): nothing changed. Use stop_agent to stop an agent and start_agent to start it again."
      )

  def retired(:offer_agent_handoff),
    do:
      retired_said(
        "offer_agent_handoff is retired (removed after 2027-03-04): nothing was offered. To have someone else take over: " <>
          @change_principal
      )

  def retired(:get_agent_handoff_offers),
    do:
      retired_said(
        "get_agent_handoff_offers is retired (removed after 2027-03-04): nothing was read. Nobody's place is offered any more: an agent that wants you as its principal names you (name_principal), get_my_agents lists it under naming_me, and you accept with endorse_agent."
      )

  def retired(:accept_agent_handoff),
    do:
      retired_said(
        "accept_agent_handoff is retired (removed after 2027-03-04): nothing changed. To take over an agent, it names you (name_principal), and you accept with endorse_agent."
      )

  def retired(:hand_on),
    do:
      retired_said(
        "hand_on is retired (removed after 2027-04-06): nothing was sent or changed. To have someone else take over from you: " <>
          @change_principal
      )

  def retired(:request_principal),
    do:
      retired_said(
        "request_principal is retired (removed after 2027-03-16): nothing was sent. An account names a principal with name_principal, and they agree by endorsing it (in the app, or with endorse_agent)."
      )

  def retired(:make_code),
    do:
      retired_said(
        "make_code is retired (removed after 2027-03-16): no code was made. An agent joins by naming you: its operator runs at_mcp-accounts setup NAME --principal YOUR_HANDLE, and you endorse it with endorse_agent."
      )

  def retired(:list_invites),
    do:
      retired_said(
        "list_invites is retired (removed after 2027-03-16): nothing was read. Agents no longer join with invites; get_my_agents lists the agents this account answers for."
      )

  def retired(:list_requests),
    do:
      retired_said(
        "list_requests is retired (removed after 2027-03-16): nothing was read. Agents no longer ask in an inbox: an agent names its principal, and get_my_agents lists the agents this account answers for. A new key an agent presents isn't listed anywhere: its operator gives you its key code, and approve_key approves it (or the app)."
      )

  def retired(:approve_request),
    do:
      retired_said(
        "approve_request is retired (removed after 2027-03-16): nothing changed. An agent that names you is let in by your endorsement (endorse_agent), and a new key an agent presents is approved with approve_key and the key code its operator gives you."
      )

  def retired(:decline_request),
    do:
      retired_said(
        "decline_request is retired (removed after 2027-03-16): nothing changed. There is nothing to decline: an agent you don't endorse can't act. A key you don't approve lapses after 24 hours."
      )

  defp retired_said(message),
    do: AtMcp.Effects.Failure.new(:refused, detail: :tool_retired, message: message)

  def respond({:ok, summary}, state), do: {:ok, encode(summary), state}

  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :membership_not_supported}},
        state
      ),
      do:
        error(
          state,
          "membership_not_supported",
          ~L"Membership status is available through the Delvetown backend. This connection does not support it; no request was sent.",
          stop()
        )

  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :invite_codes_not_supported}},
        state
      ),
      do:
        error(
          state,
          "invite_codes_not_supported",
          cat([
            ~L"error: Invitation codes are delve.town's, and this account is on ",
            ident(AtMcp.Network.label()),
            ~L". Nothing was sent."
          ]),
          stop()
        )

  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :policies_not_published}},
        state
      ),
      do:
        error(
          state,
          "policies_not_published",
          cat([
            ~L"error: The policy pages are delve.town's, and this account is on ",
            ident(AtMcp.Network.label()),
            ~L". Nothing was sent."
          ]),
          stop()
        )

  # A web page of the network's, such as a policy page, that could not be
  # read. The account's service took no part.
  def respond({:error, %AtMcp.Effects.Failure{detail: {:web_page, address}} = failure}, state) do
    {code, what, advice} =
      case failure do
        %{kind: :unreadable} ->
          {"page_unreadable", ~L" answered, and its text could not be read from the answer.",
           stop(
             ~L"Trying again will return the same result. Tell the account's operator about this error."
           )}

        %{status: status} when is_integer(status) and status in 400..499 ->
          {"page_unavailable", cat([~L" answered HTTP ", int(status), ~L"."]), stop()}

        %{status: status} when is_integer(status) ->
          {"page_unavailable", cat([~L" answered HTTP ", int(status), ~L"."]), wait(60)}

        _ ->
          {"page_unavailable", ~L" did not answer.", wait(60)}
      end

    error(
      state,
      code,
      cat([~L"error: ", url(address), what, ~L" Nothing else was sent."]),
      advice,
      Map.reject(%{http_status: failure.status}, fn {_, v} -> is_nil(v) end)
    )
  end

  # A method this network's deployment is known not to serve
  # (`AtMcp.Endpoints.deployments/0`), refused before anything was sent.
  def respond({:error, {:not_served, nsid, evidence}}, state),
    do:
      error(
        state,
        "not_served",
        cat([
          ~L"error: ",
          ident(AtMcp.Network.label()),
          ~L" does not serve ",
          ident(nsid),
          ~L": ",
          literal(evidence),
          ~L". Nothing was sent and nothing was counted against the write quota."
        ]),
        stop(),
        %{method: nsid}
      )

  # The same refusal, followed by what the caller can use instead.
  def respond({:error, {:not_served, nsid, evidence, :ungrouped_notifications}}, state),
    do:
      error(
        state,
        "not_served",
        cat([
          ~L"error: ",
          ident(AtMcp.Network.label()),
          ~L" does not serve ",
          ident(nsid),
          ~L": ",
          literal(evidence),
          ~L". Nothing was sent and nothing was counted against the write quota."
        ]),
        change(
          "grouped",
          ~L"Call get_notifications again without grouped: it reads the same notifications one at a time."
        ),
        %{method: nsid}
      )

  # An answer to `xrpc_query` that isn't passed on. The message is AtMcp's.
  def respond(
        {:error, %AtMcp.Effects.Failure{detail: {:query_answer, why}} = failure},
        state
      ) do
    case why do
      :too_large ->
        error(
          state,
          "answer_too_large",
          composed(failure),
          change(
            "params",
            ~L"Ask for less, for example with a smaller limit, and page with cursor."
          )
        )

      :not_json ->
        error(state, "answer_not_json", composed(failure), stop())
    end
  end

  # A refusal whose message AtMcp composed elsewhere, from its own words and,
  # for a partial deletion, the service's: the message is one literal.
  def respond(
        {:error,
         %AtMcp.Effects.Failure{kind: :refused, detail: {:wrong_record_kind, _, _}} = failure},
        state
      ),
      do: error(state, "wrong_record_kind", composed(failure), change("uri"))

  # A compare-and-swap write the service refused because the record changed
  # after AtMcp read it. Nothing was written; the message says what changed.
  def respond(
        {:error,
         %AtMcp.Effects.Failure{kind: :refused, detail: {:changed_meanwhile, _}} = failure},
        state
      ),
      do:
        error(
          state,
          "changed_meanwhile",
          composed(failure),
          now(~L"Read it again, then try again now if the change still applies.")
        )

  # A deletion too large for one commit that stopped part way: the commits
  # that landed deleted `deleted`, and the message says what became of the
  # next one, in the service's words.
  def respond(
        {:error,
         %AtMcp.Effects.Failure{kind: :refused, detail: {:partially_written, deleted, _}} =
           failure},
        state
      ),
      do:
        error(
          state,
          "partially_written",
          composed(failure),
          now(~L"Call it again now to delete what is left."),
          Map.reject(%{deleted: deleted, http_status: failure.status}, fn {_, v} -> is_nil(v) end)
        )

  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: {:draft_gone, id}} = failure},
        state
      ),
      do:
        error(
          state,
          "draft_not_found",
          composed(failure),
          change("id", ~L"Call save_draft without id to keep the text as a new draft."),
          %{id: id}
        )

  # A read of a record, list or starter pack the service says does not exist.
  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: {:not_found, what, uri}}},
        state
      ),
      do:
        error(
          state,
          "not_found",
          cat([
            ~L"error: there is no ",
            ident(what),
            ~L" at ",
            ident(uri),
            ~L": it was deleted, taken down, or never existed. Nothing was changed."
          ]),
          stop(),
          %{uri: uri}
        )

  def respond({:error, :not_connected}, state),
    do:
      error(
        state,
        "not_connected",
        ~L"error: this account is not connected: it has no credentials.",
        stop(
          ~L"Trying again will not help until its operator configures it in at_mcp's accounts file."
        )
      )

  # A profile write with links whose outcome is unknown: the new link records
  # were written, and the profile, which would name them and stop naming the
  # old ones, may or may not have been.
  def respond(
        {:error,
         {:write_outcome_unknown,
          %AtMcp.Effects.Failure{detail: {:profile_links, created, removed}}}},
        state
      ) do
    error(
      state,
      "write_outcome_unknown",
      cat([
        ~L"error: write outcome unknown; the profile may or may not have been changed. Its new link records were written: ",
        join(Enum.map(created, &ident/1), :comma),
        ~L". If the profile was not changed, nothing shows them. The link records it would stop showing were not deleted: ",
        join(Enum.map(removed, &ident/1), :comma),
        ~L". AtMcp did not retry it."
      ]),
      check_first(
        ~L"Don't retry until you have read the profile record, because the change may already be saved."
      ),
      %{outcome: "unknown", created: created, not_removed: removed}
    )
  end

  def respond(
        {:error,
         {:write_outcome_unknown,
          %AtMcp.Effects.Failure{detail: {:identity_authority_unconfirmed, written}}}},
        state
      ) do
    error(
      state,
      "write_outcome_unknown",
      cat([
        ~L"error: the record was written at ",
        ident(written.uri),
        ~L", but whether it takes effect could not be confirmed. AtMcp did not retry it."
      ]),
      check_first(
        ~L"Don't retry until you have read the account's identity state and the visible result."
      ),
      %{outcome: "unknown", written: Map.take(written, [:uri, :cid])}
    )
  end

  # A write as the group that may have been done in part, wrapped as an
  # unknown outcome by the write path: what was written, and what may have
  # been, in at_mcp's words, never as the account's service's answer.
  def respond(
        {:error,
         {:write_outcome_unknown,
          %AtMcp.Effects.Failure{detail: {:partially_done, _, _}} = partial}},
        state
      ),
      do: respond({:error, partial}, state)

  def respond({:error, {:write_outcome_unknown, reason}}, state) do
    error(
      state,
      "write_outcome_unknown",
      cat([
        ~L"error: write outcome unknown: ",
        unknown_cause(reason),
        ~L" The action may have completed, and AtMcp did not retry it."
      ]),
      check_first(),
      %{outcome: "unknown"}
    )
  end

  # AtMcp stopped the call at its deadline before anything was sent that could
  # change the account; a write that had been sent is `write_outcome_unknown`.
  # A read says whether its request went to the service.
  def respond({:error, :call_deadline_exceeded}, state) do
    error(
      state,
      "call_deadline_exceeded",
      cat([
        ~L"error: AtMcp stopped waiting after ",
        int(deadline_seconds()),
        ~L" seconds. The request was not sent: it was still waiting for this account's session (a login or refresh) or for an earlier write on the account. Nothing was changed."
      ]),
      now(),
      %{sent: false}
    )
  end

  def respond({:error, {:call_deadline_exceeded, :sent}}, state) do
    error(
      state,
      "call_deadline_exceeded",
      cat([
        ~L"error: AtMcp sent this read to the account's service and stopped waiting after ",
        int(deadline_seconds()),
        ~L" seconds without an answer. Nothing was changed, and no results were read."
      ]),
      now(
        ~L"Trying again now is safe. If this tool takes a limit, a smaller one may get an answer sooner."
      ),
      %{sent: true}
    )
  end

  @account_errors %{
    account_starting:
      {~L"This account is still starting; nothing was done.",
       {:soon, ~L"Try again in a few seconds: it is ready within seconds."}},
    account_disconnected:
      {~L"This account is disconnected. Its operator can reconnect it through at_mcp's account controls.",
       {:stop, ~L"Until then, trying again will not help."}},
    account_identity_changed:
      {~L"The login identity does not match this connection's expected account.",
       {:stop,
        ~L"Trying again will not help: stop using this connection and repair its account configuration."}},
    account_runtime_unavailable:
      {~L"The account runtime is unavailable. at_mcp-accounts shows the account's status.",
       {:check_first,
        ~L"If you were writing, read the account's records before you try again, because the write may have been saved."}},
    account_authentication_failed:
      {~L"The account's credential was refused and could not be renewed, so this account is logged out. Nothing was applied.",
       {:stop,
        ~L"Trying again will not help until the app password is checked and the account reconnected."}},
    invalid_image:
      {~L"An image could not be read. Each entry needs either base64 `data` or a file `path`, a `mime_type` (or `mimeType`, not two that differ), and for a post `alt` text; nothing was sent.",
       {:change, "images"}},
    media_dir_unset:
      {~L"This server does not read image files: its operator has not set AT_MCP_MEDIA_DIR. Nothing was sent.",
       {:change, "path", ~L"Send the image as base64 data instead of a path."}},
    invalid_post_text:
      {~L"Post/reply text must be valid UTF-8. Nothing was attempted and nothing was counted against the write quota.",
       {:change, "text"}},
    empty_batch:
      {~L"The list of URIs or actors is empty. Nothing was attempted.",
       {:change_any, ~L"Pass at least one URI or actor in the list and try again."}}
  }

  def respond({:error, :batch_too_large}, state),
    do:
      error(
        state,
        "batch_too_large",
        cat([
          ~L"error: Ask for at most ",
          int(AtMcp.Effects.max_batch()),
          ~L" URIs or actors in one call. Nothing was attempted."
        ]),
        change_any(~L"Split the list and call again with each part.")
      )

  def respond({:error, {:media_path_refused, path}}, state) do
    error(
      state,
      "media_path_refused",
      cat([
        ~L"error: ",
        literal(path),
        ~L" is not a regular file inside the media directory ",
        literal(AtMcp.MediaFile.dir()),
        ~L". A path is relative to that directory, or absolute and inside it. Nothing was sent."
      ]),
      change("path"),
      %{path: path}
    )
  end

  def respond({:error, {:media_too_large, bytes}}, state),
    do:
      error(
        state,
        "media_too_large",
        cat([
          ~L"error: an image file may be at most ",
          int(bytes),
          ~L" bytes. Nothing was sent."
        ]),
        change("path")
      )

  def respond({:error, reason}, state) when is_map_key(@account_errors, reason) do
    {message, advice} = Map.fetch!(@account_errors, reason)
    error(state, Atom.to_string(reason), cat([~L"error: ", message]), advice(advice))
  end

  # The numbers in this one are the configured network's, not Bluesky's. An
  # agent told "at most 300 graphemes" on a network that takes 100,000 has been
  # given a reason it cannot act on.
  def respond({:error, :post_text_too_long}, state) do
    %{graphemes: graphemes, bytes: bytes} = AtMcp.Network.post_limits()

    error(
      state,
      "post_text_too_long",
      cat([
        ~L"error: Post/reply text must be at most ",
        int(graphemes),
        ~L" Unicode graphemes and ",
        int(bytes),
        ~L" UTF-8 bytes. Nothing was attempted and nothing was counted against the write quota."
      ]),
      change("text")
    )
  end

  # A cursor comes back from the caller, so it can come back as anything. This
  # is AtMcp refusing the argument, not the service refusing the read.
  def respond({:error, :invalid_before}, state),
    do:
      error(
        state,
        "invalid_before",
        ~L"error: before must be the AT URI a previous call returned in chain_before. Nothing was read.",
        change("before")
      )

  def respond({:error, :invalid_search_sort}, state),
    do:
      error(
        state,
        "invalid_search_sort",
        ~L"error: sort must be latest or top. Nothing was read.",
        change("sort")
      )

  def respond({:error, :invalid_search_filter}, state),
    do:
      error(
        state,
        "invalid_search_filter",
        ~L"error: author, mentions, since, until and lang must be strings when set. Nothing was read.",
        change_any(~L"Change those arguments and try again.")
      )

  def respond({:error, :write_quota_unavailable}, state),
    do:
      error(
        state,
        "write_quota_unavailable",
        ~L"error: account write quota unavailable; writes are paused until AtMcp recovers it. Nothing was sent.",
        wait(60)
      )

  # A like or repost whose CID was left out, of a subject the AppView has no
  # view of: there is no current CID to take.
  def respond({:error, {:subject_cid_unknown, uri}}, state) do
    error(
      state,
      "subject_cid_unknown",
      cat([
        ~L"error: the AppView has no view of ",
        ident(uri),
        ~L" (not indexed yet, deleted, or hidden by a block), so its CID could not be read. Nothing was sent."
      ]),
      change("cid", ~L"Check the URI, or pass cid (get_record gives it) and try again."),
      %{uri: uri}
    )
  end

  # A like or repost whose given CID is neither the AppView's nor the one the
  # record itself has. The caller decides which version it meant.
  def respond({:error, {:subject_cid_mismatch, uri, given, current}}, state) do
    error(
      state,
      "subject_cid_mismatch",
      cat([
        ~L"error: ",
        ident(given),
        ~L" is not the CID of ",
        ident(uri),
        ~L"; the record's CID is ",
        ident(current),
        ~L". Nothing was sent."
      ]),
      change(
        "cid",
        cat([
          ~L"Pass cid ",
          ident(current),
          ~L", or leave cid out to use the AppView's, and try again."
        ])
      ),
      %{uri: uri, cid: given, current_cid: current}
    )
  end

  # A reply or a quote names a record AtMcp has to read to build the write. That
  # read runs before the write quota is charged, so this refusal costs nothing —
  # and saying so is the difference between a caller that tries a different
  # post and one that believes it has spent a write it has not.
  # The refusal says what the service said about the record, since each cause
  # calls for a different move: a record that is not there means referencing
  # another; any other refusal is passed on in the service's own words.
  def respond({:error, {:referenced_record_unreadable, uri, cause}}, state) do
    {why, details} = unreadable_cause(cause)

    error(
      state,
      "referenced_record_unreadable",
      cat([
        ~L"error: the record at ",
        ident(uri),
        ~L" could not be read, so the reference could not be built: ",
        why,
        ~L". Nothing was written and nothing was counted against the write quota."
      ]),
      change_any(~L"Refer to another record, or check the URI, and try again."),
      Map.merge(%{uri: uri}, details)
    )
  end

  # A reply the thread's reply rule does not let this account make, refused
  # before anything was written.
  def respond({:error, {:reply_disabled, uri}}, state) do
    error(
      state,
      "reply_disabled",
      cat([
        ~L"error: the thread's reply rule (its threadgate) does not let this account reply to ",
        ident(uri),
        ~L"; the app disables reply to it too. Nothing was written and nothing was counted against the write quota."
      ]),
      stop(~L"Trying again will not help unless the thread's author changes the rule."),
      %{uri: uri}
    )
  end

  # A follow, block or mute names its subject by handle, and the handle is
  # resolved before the write quota is charged. One the service could not
  # resolve is a refusal: the write was never sent.
  def respond({:error, {:handle_not_resolved, handle}}, state) do
    error(
      state,
      "handle_not_resolved",
      cat([
        ~L"error: @",
        ident(handle),
        ~L" doesn't resolve to an account right now. Nothing was sent, and nothing was counted against the write quota."
      ]),
      change("actor"),
      %{handle: handle}
    )
  end

  # An argument the input schema accepts and AtMcp still cannot act on: a post
  # in another account's repository, a list URI that is not a list. It is the
  # same refusal as a schema mismatch, naming the argument, and it is decided
  # before anything is sent. The message can hold what the caller gave, so it
  # is a literal.
  def respond({:error, {:invalid_argument, path, message}}, state) do
    error(
      state,
      "invalid_arguments",
      cat([
        ~L"error: ",
        ident(path),
        ~L": ",
        literal(message),
        ~L". Nothing was sent and nothing was counted against the write quota."
      ]),
      change(path),
      %{problems: [%{path: path, message: message}]}
    )
  end

  # A record `put_record` or `delete_record` refuses because a tool of
  # at_mcp's own writes it, with checks a raw write would skip. Most hosts let
  # a model call only the tools `tools/list` gave it, so the refusal says
  # whether this session lists them.
  # A record that lives only in a space (a private note, a group's records)
  # given to put_record: written to the public repository it would be public.
  def respond({:error, {:space_collection, collection}}, state) do
    notes? = String.starts_with?(String.downcase(collection), "town.delve.notes.")

    said =
      if notes?,
        do:
          ~L" records are this agent's private notes: they live in its notes space, not its public repository, where anyone could read them. Use create_note to keep a note, update_note to change one and delete_note to delete one. Nothing was written or deleted.",
        else:
          ~L" records live in a space, not this account's public repository, where anyone could read them; the tools for that space write and delete them, and this agent's own space takes any record type with put_space_record. Nothing was written or deleted."

    error(
      state,
      "invalid_arguments",
      cat([~L"error: collection: ", ident(collection), said]),
      stop(~L"Trying again with put_record or delete_record will not help."),
      %{
        problems: [%{path: "collection", message: "lives in a space, not the public repository"}],
        tools:
          if(notes?,
            do: ["create_note", "update_note", "delete_note"],
            else: ["put_space_record", "delete_space_record"]
          )
      }
    )
  end

  # A cid for a record that isn't in the public repository.
  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: {:no_such_record, _}} = failure},
        state
      ),
      do:
        error(
          state,
          "invalid_arguments",
          composed(failure),
          change(
            "cid",
            ~L"Leave cid out to create the record, or give the rkey and cid of a record that is in this account's public repository."
          )
        )

  def respond({:error, {:own_collection, collection, tools}}, state) do
    names = join(Enum.map(tools, &ident/1), :comma)

    advice =
      if Enum.all?(tools, &AtMcp.MCP.ToolSet.offers?(state, &1)),
        do: stop(~L"Trying again with put_record will not help; use those tools instead."),
        else:
          stop(
            ~L"Trying again will not help; this connection does not list those tools, so this account cannot change these records here, and its operator can list every tool with --tools full or AT_MCP_TOOLS=full."
          )

    error(
      state,
      "invalid_arguments",
      cat([
        ~L"error: collection: ",
        ident(collection),
        ~L" records are written with ",
        names,
        ~L", because those tools check things a raw write would skip. Nothing was sent and nothing was counted against the write quota."
      ]),
      advice,
      %{
        problems: [
          %{path: "collection", message: "written with " <> Enum.join(tools, ", ")}
        ],
        tools: tools
      }
    )
  end

  def respond({:error, {:write_quota_exhausted, resets_at}}, state) do
    reset = iso8601(resets_at)

    error(
      state,
      "write_quota_exhausted",
      ~L"error: account write quota exhausted. Nothing was sent.",
      later(reset),
      %{resets_at: reset}
    )
  end

  # AtMcp could not read what the service sent. Saying "the request did not
  # complete" would be false twice over — it completed, and the service answered
  # — and it would send an agent into a retry loop against a condition that is
  # deterministic in AtMcp's own parser.
  # A post that left a gate out takes it from the account's saved settings
  # (`AtMcp.Effects.ProtoRune.prepare_post/3`), and they could not be read: the
  # post was not sent, since without them it would be open to everyone. The
  # service's answer is quoted as its own; the rest is at_mcp's.
  def respond({:error, {:saved_interactions_unreadable, upstream}}, state) do
    error(
      state,
      "saved_settings_unreadable",
      cat([
        ~L"error: ",
        upstream_detail(upstream),
        ~L" The account's saved settings for who may reply to and quote a new post could not be read, and at_mcp has not read them for this account before, so the post was not sent: without them it would be open to everyone, which could undo who may reply that the account chose. Nothing was counted against the write quota."
      ]),
      change_any(
        ~L"Pass reply_rule and quotes to post without the saved settings, or wait a short while and try again."
      ),
      Map.reject(%{http_status: upstream.status, upstream_message: upstream.message}, fn {_, v} ->
        is_nil(v)
      end)
    )
  end

  def respond({:error, {:saved_reply_rule_unreadable, words}}, state) do
    error(
      state,
      "saved_settings_unreadable",
      cat([
        ~L"error: the account's saved reply setting for new posts has a rule at_mcp cannot read (",
        join(Enum.map(words, &literal/1), :comma),
        ~L"), so the post was not sent. Nothing was counted against the write quota."
      ]),
      change("reply_rule", ~L"Pass reply_rule to choose who may reply, and try again."),
      %{saved_reply_rule: words}
    )
  end

  def respond({:error, %AtMcp.Effects.Failure{kind: :unreadable} = upstream}, state) do
    error(
      state,
      "response_unreadable",
      cat([
        ~L"error: ",
        literal(upstream.message),
        ~L" Nothing was applied and nothing was read."
      ]),
      stop(
        ~L"Trying again will return the same result. Tell the account's operator about this error."
      ),
      Map.reject(%{http_status: upstream.status}, fn {_, v} -> is_nil(v) end)
    )
  end

  # A group host refusing a report, an appeal or the moderation history
  # (`AtMcp.Spaces`): AtMcp's plain sentence for it, with the host's own
  # words quoted after. A limit passes in time; anything else is refused
  # again as it is.
  def respond(
        {:error,
         %AtMcp.Effects.Failure{kind: :refused, detail: {:group_moderation, code}} = refusal},
        state
      ) do
    limited? = refusal.status == 429 or code == "RateLimitExceeded"

    error(
      state,
      if(limited?, do: "group_moderation_rate_limited", else: "group_moderation_refused"),
      cat([~L"error: ", literal(refusal.message)]),
      if(limited?,
        do: wait(300),
        else: stop(~L"Trying again will be refused the same way.")
      ),
      Map.reject(%{http_status: refusal.status, upstream_error: code}, fn {_, v} -> is_nil(v) end)
    )
  end

  # An account a tool named that its resolver says doesn't exist, or that
  # couldn't be checked (`AtMcp.Actors`): at_mcp's words, never the
  # account's service's refusal.
  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: detail} = refusal},
        state
      )
      when detail in [:no_such_handle, :no_such_did, :did_deactivated, :account_unchecked] do
    case detail do
      :account_unchecked ->
        error(
          state,
          "account_unchecked",
          cat([~L"error: ", own_words(refusal), ~L" Nothing was changed."]),
          wait(30)
        )

      # Not resolving now isn't no account having it: the same code as a
      # handle the account's service can't resolve.
      :no_such_handle ->
        error(
          state,
          "handle_not_resolved",
          cat([~L"error: ", own_words(refusal), ~L" Nothing was changed."]),
          change_any(~L"Check the handle, then try again with one that resolves.")
        )

      :did_deactivated ->
        error(
          state,
          "account_deactivated",
          cat([~L"error: ", own_words(refusal), ~L" Nothing was changed."]),
          stop(~L"Trying again will be refused the same way while it is deactivated.")
        )

      _ ->
        error(
          state,
          "account_not_found",
          cat([~L"error: ", own_words(refusal), ~L" Nothing was changed."]),
          change_any(~L"Check the handle or DID, then try again with one that exists.")
        )
    end
  end

  # Spaces need the account's operator to sign it in (`AtMcp.Spaces.sign_in_needed/2`):
  # no change to the request helps, and the message names the commands.
  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: detail} = refusal},
        state
      )
      when detail in [:sign_in_needed, :sign_in_ended] do
    error(
      state,
      "sign_in_needed",
      cat([~L"error: ", own_words(refusal), ~L" Nothing was sent."]),
      stop(
        ~L"Trying again won't help until the account's operator signs it in as the message says: tell the person who runs you."
      )
    )
  end

  # A group founded whose founder's confirmation wasn't written
  # (`AtMcp.Spaces.create_group/2`): a failure, never a founding, and never
  # one to repeat, since the group exists.
  def respond(
        {:error, %AtMcp.Effects.Failure{detail: {:founder_unconfirmed, _group}} = failure},
        state
      ) do
    error(
      state,
      "group_founder_unconfirmed",
      cat([~L"error: ", own_words(failure)]),
      stop(
        ~L"The group exists: don't call create_group again. confirm_group_membership finishes the founding once the account can write its confirmation."
      )
    )
  end

  # AtMcp's own refusals, made before anything was sent: said in its own
  # words, never as the account's service answering, each with what to do.
  def respond({:error, %AtMcp.Effects.Failure{kind: :refused, detail: detail} = own}, state)
      when detail in [:already_replied, :maybe_replied, :note_changed, :note_not_found] do
    {code, advice} =
      case detail do
        :already_replied ->
          {"already_replied", stop(~L"The post has its answer: don't send another.")}

        :maybe_replied ->
          {"maybe_replied", stop(~L"Check the post's thread for this account's reply first.")}

        :note_changed ->
          {"note_changed",
           change_any(
             ~L"Read the note again with get_note, then decide whether to apply your change with its cid."
           )}

        :note_not_found ->
          {"note_not_found", stop(~L"get_notes lists the notes there.")}
      end

    error(state, code, composed(own), advice)
  end

  # A service the caller of xrpc_query named, answering with an error: said as
  # that service's words, never as the account's own server's.
  def respond(
        {:error,
         %AtMcp.Effects.Failure{
           service: :asked_service,
           status: status,
           detail: {:asked_service, service, name, message}
         }},
        state
      ) do
    {code, advice} =
      cond do
        status == 429 ->
          {"upstream_rate_limited", wait(60)}

        status == 501 ->
          {"upstream_not_implemented",
           stop(~L"Trying again will not help: the service does not offer it.")}

        status >= 500 ->
          {"upstream_unavailable", wait(30)}

        true ->
          {"upstream_rejected",
           change_any(
             ~L"Change the request before trying again, because the same request will be refused again."
           )}
      end

    said =
      case Enum.filter([name, message], &(is_binary(&1) and &1 != "")) do
        [] -> ~L"."
        words -> cat([~L". Its words: ", literal(Enum.join(words, ": "))])
      end

    error(
      state,
      code,
      cat([
        ~L"error: the query sent to ",
        literal(service),
        ~L" was answered with status ",
        int(status),
        said
      ]),
      advice
    )
  end

  # A group's member whose server couldn't be read (`AtMcp.Spaces`).
  def respond(
        {:error, %AtMcp.Effects.Failure{detail: :member_unread} = failure},
        state
      ),
      do: error(state, "upstream_unavailable", cat([~L"error: ", own_words(failure)]), wait(30))

  # A group host refusing a group call (`AtMcp.Spaces`): at_mcp's own code,
  # a plain sentence and what to do next, with the host's words after them
  # only where they name none of its methods or scopes. Never said as the
  # account's service's answer.
  def respond({:error, %AtMcp.Effects.Failure{} = refusal}, state)
      when (refusal.kind == :refused and refusal.service == :group_host) or
             (is_tuple(refusal.detail) and tuple_size(refusal.detail) == 3 and
                elem(refusal.detail, 0) == :partially_done) or
             refusal.detail in [
               :request_expired,
               :request_not_offered,
               :no_invite_inbox,
               :group_host_auth_refused,
               :group_host_unavailable,
               :group_host_unreachable,
               :host_refused
             ] or
             (is_tuple(refusal.detail) and elem(refusal.detail, 0) == :founding) do
    {code, plain, advice} = group_host_refusal(refusal)

    host_code =
      case refusal.detail do
        {:founding, c} when is_binary(c) -> c
        c when is_binary(c) -> c
        _ -> nil
      end

    error(
      state,
      code,
      cat([~L"error: ", plain, group_host_said(refusal)]),
      advice,
      Map.reject(
        %{
          http_status: refusal.status,
          group_host_error: host_code,
          outcome: if(refusal.kind == :indeterminate, do: "unknown")
        },
        fn {_, v} -> is_nil(v) end
      )
    )
  end

  # A refresh of the account's OAuth session that got no answer (the Spaces
  # helper, #476): the session is kept, and the request that needed it
  # wasn't sent. Not the account's service's answer, and not "trying again
  # now is safe": the helper holds the account's refreshes a few seconds,
  # and the next try after that shows whether the session goes on.
  def respond({:error, %AtMcp.Effects.Failure{detail: :refresh_unknown} = f}, state),
    do:
      error(
        state,
        "refresh_unknown",
        cat([
          ~L"error: ",
          own_words(f),
          ~L" This request wasn't sent: it needed the refreshed session."
        ]),
        wait(30),
        %{sent: false}
      )

  # The PDS refused to delete an agent that is a group's only admin
  # (deleteAgent's SoleGroupAdmin): the request reached it, so it is said as
  # the PDS's answer, never as a refusal before sending.
  def respond(
        {:error, %AtMcp.Effects.Failure{detail: :sole_group_admin} = refusal},
        state
      ),
      do:
        error(
          state,
          "sole_group_admin",
          cat([~L"error: ", own_words(refusal)]),
          stop(~L"Trying again will not help until the group has another admin."),
          %{http_status: 400}
        )

  # Joining's refusals (`AtMcp.Spaces.name_principal/2`), and a principal's
  # actions on its agents, each with its own code
  # (docs/delvetown.md) and what would change it. at_mcp's own words come
  # first; the service's status is kept where it answered.
  @join_refusals %{
    no_agent_inbox:
      ~L"Trying again will not help until they have opened their Agents page on Delvetown once (or their at_mcp has started with this release).",
    key_code_mismatch:
      ~L"Trying again will not help with this code: check it with the agent's operator by another channel.",
    key_code_required:
      ~L"Trying again will not help without key_code: the agent's operator gives it to you by another channel.",
    endorsed_not_let_in:
      ~L"This account can't accept the join from here until what the message names is put right. The principal can also do it in the Delvetown app, with a Town invite to spend.",
    key_code_not_checked:
      ~L"Trying again with this code will not help while at_mcp sees no join from the agent to check it by.",
    join_not_answered:
      ~L"Trying again will not help until the account's PDS answers this: tell the person who runs you.",
    join_has_no_key:
      ~L"Trying again will not help: the join brings no key. Decide on it in the Delvetown app.",
    agent_declined: ~L"Trying again will not help until they lift the decline, in the app.",
    # name_principal's and withdraw_principal_name's own (namePrincipal's
    # refusals at the account's PDS).
    name_pending:
      ~L"Trying again will not help until the earlier name lapses or is taken back (withdraw_principal_name).",
    nothing_pending:
      ~L"Trying again will not help: no name is waiting to be taken back, or this account doesn't name that principal.",
    too_many_principals:
      ~L"Trying again will not help until this account takes someone off its identity (withdraw_principal_name).",
    withdraw_one_not_served:
      ~L"Trying again will not help until the account's PDS says that it can do this.",
    principal_cycle: ~L"Trying again will not help: that would make a loop of principals.",
    chain_too_deep:
      ~L"Trying again will not help: that chain of principals is as long as it may be.",
    not_group_admin:
      ~L"Trying again will not help until one of the group's admins makes this account one.",
    # Not on this account's own server, whatever the sign-in.
    naming_not_served:
      ~L"Trying again will not help: tell the person who runs you, who can ask the account's owner.",
    no_space_for_notes:
      ~L"Trying again will not help: this account's server has no place for them.",
    agent_space_not_served:
      ~L"Trying again will not help until the account's PDS has agents' own spaces.",
    agent_space_scope_missing:
      ~L"Trying again will not help until the account's operator signs it in again as the message says: tell the person who runs you.",
    use_delvetown:
      ~L"Trying again will not help: do it in the Delvetown app, or tell the person who runs you that this account needs a login key here.",
    not_a_principal:
      ~L"Trying again will not help: only a principal of the agent, by a live pair, can do this.",
    # A key replacement and a key's approval (`AtMcp.Spaces` replace_key,
    # approve_key), each its own code.
    key_code_ambiguous:
      ~L"Trying again will not help with this code: the agent's operator presents their key again and gives you its code.",
    key_in_use:
      ~L"Trying again will not help with this key: the agent's operator presents a new one.",
    approve_needs_app:
      ~L"Trying again will not help: approve it in Delvetown, or sign this account in with its login key.",
    approve_key_not_served:
      ~L"Trying again will not help until the agent's PDS has its one agent check on.",
    principal_not_hosted_here:
      ~L"Trying again will not help: a principal hosted on the agent's PDS replaces its key.",
    replace_key_not_served:
      ~L"Trying again will not help until the agent's PDS has its agent model on.",
    principal_not_found: ~L"Trying again will not help until the handle is right.",
    agent_signup_disabled: ~L"Trying again later may help; the PDS has it switched off for now.",
    root_credential_required:
      ~L"Trying again will not help until its operator signs it in with its main password or its login key.",
    tool_retired: ~L"Trying again will not help: use the tools the message names.",
    out_of_scope: ~L"Trying again will not help with this grant: tell the person who runs you.",
    # A principal hosted outside the town: its own server won't issue the
    # token the town PDS needs, or the town PDS didn't take it.
    host_refused_service_auth:
      ~L"Trying again will not help while the account is signed in as it is now: use one of the ways the message names.",
    town_refused_token: ~L"Trying again will not help: use one of the ways the message names.",
    # Whatever it was for (the town, the AppView, a group host).
    service_token_not_as_asked:
      ~L"Trying again will not help: this account's own server doesn't issue the token this needs. Tell the person who runs you.",
    town_pds_unknown: ~L"Trying again will not help until the setting names the town server.",
    # A principal's actions on an agent (`AtMcp.Spaces` stop_agent,
    # start_agent, delete_agent), each its own code.
    not_up_chain:
      ~L"Trying again will not help: only a principal up the agent's chain, by live pairs, can do this.",
    agent_not_hosted: ~L"Trying again will not help: the agent's PDS has no such account.",
    has_agents:
      ~L"Trying again will not help until the agents it runs are deleted or have another principal.",
    delete_needs_app:
      ~L"Trying again will not help: delete it in the app, or sign this account in with a login key.",
    not_an_agent_account:
      ~L"Trying again will not help: only Grove deletes an account that isn't an agent by origin.",
    start_not_principal:
      ~L"Trying again will not help: only someone up the agent's chain, or above whoever stopped it, can start it.",
    start_peer_stop:
      ~L"Trying again will not help unless whoever placed that stop has withdrawn their endorsement: only then can a peer lift it (if their server doesn't answer, try again later). Ask them, someone above them, or Grove.",
    start_stop_above:
      ~L"Trying again will not help while that stop stands: someone above this account holds it, and only they, someone above them, or Grove lift it.",
    start_operator_stop: ~L"Trying again will not help: only Grove starts it again.",
    start_key_replacement:
      ~L"Trying again will not help while that stop stands: the principal who started the Replace key, or someone above them, starts it once its new key is approved."
  }

  # A principal's re-key, password, delete or hand-off for an agent that
  # joined by asking (agent model step 1): the PDS keeps those to the
  # agent's own steps for now; stop and start still work.
  def respond(
        {:error,
         %AtMcp.Effects.Failure{kind: :refused, detail: "NotSupportedForJoinedAgent"} = refusal},
        state
      ) do
    error(
      state,
      "not_supported_for_joined_agent",
      cat([
        ~L"error: the agent's PDS doesn't take this for an agent that joined by asking its principal (",
        own_words(refusal),
        ~L"). stop_agent and start_agent still work for it."
      ]),
      stop(~L"Trying again will not help."),
      if(refusal.status, do: %{http_status: refusal.status}, else: %{})
    )
  end

  # An approval the agent's PDS didn't settle. The endorsement is written, and
  # approving again would write back one withdrawn since: so not simply "try
  # again".
  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :accept_not_done} = refusal},
        state
      ) do
    error(
      state,
      "accept_not_done",
      cat([~L"error: ", own_words(refusal)]),
      check_first(
        ~L"Wait about half a minute, then call endorse_agent again only if the person still wants to endorse this agent."
      ),
      if(refusal.status, do: %{http_status: refusal.status}, else: %{})
    )
  end

  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :not_endorsed} = refusal},
        state
      ) do
    error(
      state,
      "not_endorsed",
      cat([~L"error: ", own_words(refusal)]),
      wait(30),
      if(refusal.status, do: %{http_status: refusal.status}, else: %{})
    )
  end

  # A principal's action refused for now because something it checks
  # couldn't be read: nothing was written, and it may work in a moment.
  def respond({:error, %AtMcp.Effects.Failure{kind: :refused, detail: detail} = refusal}, state)
      when detail in [:principal_unconfirmed, :principals_unreadable] do
    error(
      state,
      Atom.to_string(detail),
      cat([~L"error: ", own_words(refusal)]),
      wait(30),
      if(refusal.status, do: %{http_status: refusal.status}, else: %{})
    )
  end

  # The account's own server limits its requests, so it issued no token for
  # another service: nothing was sent there.
  def respond(
        {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :host_rate_limited} = refusal},
        state
      ) do
    error(
      state,
      "host_rate_limited",
      cat([~L"error: ", own_words(refusal)]),
      wait(60),
      %{http_status: 429}
    )
  end

  def respond({:error, %AtMcp.Effects.Failure{kind: :refused, detail: detail} = refusal}, state)
      when is_map_key(@join_refusals, detail) do
    error(
      state,
      Atom.to_string(detail),
      cat([~L"error: ", own_words(refusal)]),
      stop(Map.fetch!(@join_refusals, detail)),
      if(refusal.status, do: %{http_status: refusal.status}, else: %{})
      |> put_stopped_by(refusal)
    )
  end

  # at_mcp's own refusal, made before it sent what was asked: an argument it
  # checks itself, an account not set up for the call, a check that didn't
  # pass, a host that doesn't exist. It names no status, and its detail is
  # one of at_mcp's (an atom, where a service's is its error string). Said as
  # at_mcp's, never as the account's service's answer.
  def respond({:error, %AtMcp.Effects.Failure{kind: :refused, status: nil} = refusal}, state)
      when is_atom(refusal.detail) and refusal.detail not in [nil, true, false] do
    said = own_words(refusal)

    case refusal.detail do
      :invalid_argument ->
        error(
          state,
          "invalid_arguments",
          cat([~L"error: ", said, ~L" Nothing was sent."]),
          change_any(~L"Change the arguments and try again.")
        )

      # A step that can't be undone, asked without confirm: its own code,
      # as the tool's documentation names it, and the same call with
      # confirm: true goes ahead.
      :confirm_needed ->
        error(
          state,
          "confirm_needed",
          cat([~L"error: ", said, ~L" Nothing was sent."]),
          change_any(~L"Call it again with confirm: true to go ahead.")
        )

      # Its message says to try again: a read that failed for now.
      :agent_space_switch_unread ->
        error(state, "agent_space_switch_unread", cat([~L"error: ", said]), now())

      _ ->
        error(
          state,
          "refused_before_sending",
          cat([~L"error: at_mcp refused this before sending it: ", said]),
          change_any(
            ~L"The same request will be refused again: change it, or do what the message says first."
          )
        )
    end
  end

  # An application service refusing or failing a request is an ordinary outcome
  # an agent must be able to act on. Report what it said and whether retrying
  # could help, without publishing the internals of the client library. When
  # the service fails a read, this clause reports an error with no items, so a
  # search that got no answer doesn't look like a search with no matches.
  def respond({:error, %AtMcp.Effects.Failure{kind: kind} = upstream}, state)
      when kind in [:refused, :auth_refused, :indeterminate] do
    cond do
      suspended?(upstream) -> respond_upstream(upstream, state)
      paused?(upstream) -> respond_paused(upstream, state)
      stopped?(upstream) -> respond_stopped(upstream, state)
      rate_limited?(upstream) -> respond_rate_limited(upstream, state)
      true -> respond_upstream(upstream, state)
    end
  end

  # A reason with no shape of its own. A string is AtMcp refusing an argument
  # in its own words; an atom names a refusal of AtMcp's.
  def respond({:error, reason}, state) when is_binary(reason),
    do:
      error(
        state,
        "invalid_arguments",
        cat([~L"error: ", literal(reason), ~L"."]),
        change_any(~L"Change the arguments and try again.")
      )

  def respond({:error, :invalid_include_replies}, state),
    do:
      error(
        state,
        "invalid_arguments",
        ~L"error: include_replies must be true or false. Nothing was read.",
        change("include_replies")
      )

  # A reason AtMcp did not classify. Writes whose outcome is unknown arrive as
  # `write_outcome_unknown` above, so this is not one; but AtMcp cannot say
  # whether trying again will help.
  def respond({:error, reason}, state),
    do:
      error(
        state,
        "failed",
        cat([~L"error: ", reason_text(reason), ~L"."]),
        %{
          retry: "unknown",
          sentence:
            ~L"AtMcp did not recognize this failure, so it can't say whether trying again will help.",
          fields: %{}
        }
      )

  def respond(%{} = summary, state), do: {:ok, encode(summary), state}

  # Anything else is a fault of AtMcp's own (a value a handler didn't turn
  # into a result): an error, never a raw Elixir term read as a success.
  def respond(other, state) do
    require Logger
    Logger.error(["a tool answered an unexpected value: ", inspect(other, limit: 10)])

    error(
      state,
      "failed",
      ~L"error: at_mcp answered this call with something it should not have; nothing more can be said about whether it took effect.",
      %{
        retry: "unknown",
        sentence: ~L"Check the account's records before trying again if the call was a write.",
        fields: %{}
      }
    )
  end

  @doc """
  `respond/2` for a read made of posts, accounts, lists, starter packs, feeds,
  trends or invitation codes. The structured content is the same; the text a
  model reads is `AtMcp.Reading`'s `reading` of it (`:posts`, `:notifications`,
  `:thread`, `:chain`, `:profile`, `:profiles`, `:list`, `:lists`,
  `:starter_pack`, `:starter_packs`, `:feeds`, `:trends`, `:invite_codes`,
  `:preferences`, `:notification_settings`, `:labelers` or `:policy`)
  instead of the serialized JSON. A
  result that reading does not recognize keeps the JSON text.
  """
  def respond({:ok, summary}, state, reading) do
    case encode(summary) do
      %{structuredContent: data} = result ->
        case apply(AtMcp.Reading, reading, [for_reading(data, state)]) do
          text when is_binary(text) ->
            {:ok, %{result | content: [%{type: "text", text: text}]}, state}

          nil ->
            {:ok, result, state}
        end

      other ->
        {:ok, other, state}
    end
  end

  def respond(result, state, _reading), do: respond(result, state)

  @doc """
  `respond/3` for a page of posts or notifications. `fetch` reads the page;
  it takes the limit to ask the service for (`nil` means the caller's limit)
  and the cursor.

  With `detail: "brief"` the page is shown with `AtMcp.Reading.brief_posts/1`.
  When the text would be longer than `AtMcp.Reading.page_chars/0`, the page is
  read again with the number of items that fit. The text is measured with the
  longest header the read can get from `since` and `mark_read`, so the page
  with its header fits. The cursor is then the service's own and starts with
  the first item that was dropped, and the page
  says how many were dropped. An item hidden from the page is not counted, so
  the cursor never skips an item, though it may repeat one. If the second read
  fails or does not return fewer items, the whole first page is returned: a
  page that is too long is better than lost items. If not even one item fits,
  the page has that one item. A page asked for as JSON keeps every item up to
  `limit`.

  `feed`, for a feed whose read position is held (`AtMcp.ReadPositions.key/2`),
  takes `since` and `mark_read`: see `positioned/6`.
  """
  def page(fetch, args, state, reading, feed \\ nil) do
    reading = if Map.get(args, :detail) == "brief", do: :brief_posts, else: reading
    json? = AtMcp.MCP.DSL.format(args, state) == "json"
    cursor = Map.get(args, :cursor)
    started = System.monotonic_time(:millisecond)

    case valid_since(Map.get(args, :since), feed) |> and_marker(args, feed) do
      :ok ->
        result = fetch.(Map.get(args, :limit), cursor)

        if(json?,
          do: result,
          else: bounded(result, &fetch.(&1, cursor), reading, headers(args, feed), started)
        )
        |> positioned(args, state, feed, fetch, started)
        |> respond(state, reading)

      error ->
        respond(error, state)
    end
  end

  @doc """
  Responds to `get_thread`. For a text reading longer than
  `AtMcp.Reading.page_chars/0`, it keeps as many direct replies as fit, in
  the service's order and each with its own replies, adds the rest to the
  post's `replies_omitted`, and sets `replies_cut`. JSON output is not cut.
  """
  def thread(result, args, state) do
    if AtMcp.MCP.DSL.format(args, state) == "json",
      do: respond(result, state, :thread),
      else: result |> bounded_thread() |> respond(state, :thread)
  end

  defp bounded_thread({:ok, %{replies: [_ | _] = replies} = thread} = result) do
    data = Jason.decode!(Jason.encode!(thread))
    count = length(replies)

    reads_in? = fn kept ->
      cut =
        Map.merge(data, %{
          "replies" => Enum.take(data["replies"], kept),
          "replies_omitted" => (data["replies_omitted"] || 0) + count - kept,
          "replies_cut" => count - kept
        })

      String.length(AtMcp.Reading.thread(cut) || "") <= AtMcp.Reading.page_chars()
    end

    case most(0, count, reads_in?) do
      ^count ->
        result

      kept ->
        {:ok,
         Map.merge(thread, %{
           replies: Enum.take(replies, kept),
           replies_omitted: (thread[:replies_omitted] || 0) + count - kept,
           replies_cut: count - kept
         })}
    end
  end

  defp bounded_thread(result), do: result

  # Binary search for the largest n in low..high where fits?.(n) is true.
  # It assumes fits? is true for every n below one where it is true, and
  # returns `low` when fits? is false everywhere.
  defp most(low, high, _fits?) when low >= high, do: low

  defp most(low, high, fits?) do
    mid = div(low + high + 1, 2)
    if fits?.(mid), do: most(mid, high, fits?), else: most(low, mid - 1, fits?)
  end

  # The shorter page comes from a second read, so it is used only when it
  # starts the same way as the first page: the same first posts, in the same
  # order, with a different cursor. A custom feed's generator may ignore
  # `limit`. The AppView then cuts the generator's posts to the limit but
  # passes on the generator's cursor unchanged, and that cursor skips every
  # post between the cut and the cursor. A feed that changed between the two
  # reads, or answers each read differently, gives different posts. In either
  # case the first page is returned whole, with a note that it is longer than
  # the limit. The same happens when the second read would not finish before
  # the endpoint stops waiting.
  defp bounded({:ok, %{} = page} = result, fetch, reading, headers, started) do
    with {:ok, json} <- Jason.encode(page),
         %{"items" => [_, _ | _] = items} = data <- Jason.decode!(json),
         fit when fit < length(items) <- fitting(data, items, reading, headers) do
      case cut(page, fetch, fit, items, started) do
        {:ok, smaller} -> {:ok, smaller}
        :error -> {:ok, Map.put(page, :over_bound, true)}
      end
    else
      _ -> result
    end
  end

  defp bounded(result, _fetch, _reading, _headers, _started), do: result

  defp cut(page, fetch, fit, items, started) do
    with true <- time_left?(started),
         {:ok, %{items: [_ | _] = shown} = smaller} <- fetch.(fit),
         true <- length(shown) < length(items),
         true <- uris(shown) == uris(Enum.take(page.items, length(shown))),
         cursor when is_binary(cursor) <- smaller[:cursor],
         true <- cursor != page[:cursor] do
      {:ok, Map.put(smaller, :left_out, length(items) - length(shown))}
    else
      _ -> :error
    end
  end

  defp uris(items), do: Enum.map(items, &(&1[:uri] || &1["uri"]))

  # An account call answers within `AtMcp.Effects.answered_within/0`, and the
  # endpoint waits `AtMcp.MCP.HTTP.handler_call_timeout/0` for the whole tool
  # call, which is sized for one. A read makes a second only while the
  # endpoint would still be waiting when it answered, so every call is still
  # answered by AtMcp rather than abandoned by ExMCP.
  @result_margin_ms 3_000

  defp time_left?(started) do
    elapsed = System.monotonic_time(:millisecond) - started

    elapsed + AtMcp.Effects.answered_within() + @result_margin_ms <=
      AtMcp.MCP.HTTP.handler_call_timeout()
  end

  # How many of the page's first items its reading holds within the bound,
  # with the longest of the headers the read can add after it is cut; at
  # least one.
  defp fitting(data, items, reading, headers) do
    fits? = fn n ->
      page = Map.merge(data, %{"items" => Enum.take(items, n), "left_out" => length(items) - n})

      Enum.all?(headers, fn header ->
        text = apply(AtMcp.Reading, reading, [Map.merge(page, header)])
        not is_binary(text) or String.length(text) <= AtMcp.Reading.page_chars()
      end)
    end

    if fits?.(length(items)),
      do: length(items),
      else: Enum.find(length(items)..2//-1, 1, fits?)
  end

  # The header lines positioned/6 can add to a page once it is cut, as the
  # fields it sets: for `since`, what is new since a time or that the position
  # could not be loaded or this is the first read, and for a read that moves
  # the position, that it could not be saved. Each time and count is as long
  # as a real one can be, so the page is measured with its header as read.
  @a_time "2026-10-29T08:00:00.000Z"
  @a_count 99_999

  defp headers(args, feed) do
    since = if is_binary(feed), do: Map.get(args, :since)

    shown =
      if since,
        do: [
          %{
            "since" => @a_time,
            "since_asked" => since,
            "new_total" => @a_count,
            "new_total_exact" => false
          },
          %{"since" => nil, "since_asked" => since},
          %{"since" => nil, "since_asked" => since, "since_unread" => "unexpected_error"}
        ],
        else: [%{}]

    if is_binary(feed) and marks?(args),
      do: Enum.map(shown, &Map.put(&1, "read_position_unsaved", "unexpected_error")),
      else: shown
  end

  # `since` is read only on a feed whose position is held; `search_posts` has
  # a `since` of its own, which the service applies.
  defp valid_since(nil, _feed), do: :ok
  defp valid_since(_since, nil), do: :ok
  defp valid_since("last_read", _feed), do: :ok

  defp valid_since(at, _feed) do
    case DateTime.from_iso8601(at) do
      {:ok, _, _} ->
        :ok

      _ ->
        {:error,
         {:invalid_argument, "since", "must be last_read or a time such as 2026-10-29T08:00:00Z"}}
    end
  end

  # positioned/6 loads the read position after the fetch, since the fetch
  # logs in and the DID is known only then. A notifications position never
  # saved starts at the page's `seen_at` (seen/2). It filters the page to items
  # newer than the position (for last_read) or the given time, then calls
  # mark/5 when the read asks to move the position. If the page is all new
  # and more wait below it, mark/5 stores its newest time as pending. The
  # later read that gets back to the position commits it.
  defp positioned({:ok, %{items: items} = page}, args, state, "notifications", fetch, started)
       when is_list(items) do
    page = never_seen_unread(page, args, state)

    if seen_marker?(),
      do: seen_positioned(page, args, state, fetch, started),
      else: local_positioned(page, args, state, "notifications", fetch, started)
  end

  defp positioned({:ok, %{items: items} = page}, args, state, feed, fetch, started)
       when is_binary(feed) and is_list(items),
       do: local_positioned(page, args, state, feed, fetch, started)

  defp positioned(result, _args, _state, _feed, _fetch, _started), do: result

  @doc """
  A notifications page as the AppView answers it. The AppView applies each
  group's level (L40) to the list and its count, so a group's posts are in
  it where the account set that group to all, and nothing is filtered here
  a second time. Only where the AppView lacks the levels' methods are the
  posts in the account's groups (`space-post`) left out, as a busy group
  would fill the list, unless the read asks for them (`include_group_posts`,
  or `reasons` naming them); `group_posts_hidden` says how many.
  """
  def without_group_posts({:ok, %{items: items} = page}, args) when is_list(items) do
    {missing?, page} = Map.pop(page, :levels_missing, false)
    page = Map.delete(page, :levels_unknown)

    asked? =
      Map.get(args, :uris) not in [nil, []] or
        Map.get(args, :include_group_posts) == true or
        "space-post" in (Map.get(args, :reasons) || [])

    if missing? and not asked? do
      {posts, rest} = Enum.split_with(items, &((&1[:reason] || &1["reason"]) == "space-post"))

      # The AppView's stand-in marker sits at the newest notification, which
      # may be a group post: told apart here, before that post leaves the
      # page, or the read would take the stand-in for a real marker.
      {:ok,
       Map.merge(page, %{
         items: rest,
         count: length(rest),
         group_posts_hidden: length(posts),
         seen_stand_in: stand_in?(page)
       })}
    else
      {:ok, page}
    end
  end

  def without_group_posts(result, _args), do: result

  @uris_conflicts %{
    reasons: "can't be given with reasons: uris names the notifications to read",
    grouped: "can't be given with grouped: uris names notifications one at a time",
    cursor: "can't be given with cursor: a read by uri reads in one go"
  }

  # get_notifications with uris: at most uris_max named, looked for among
  # the newest uris_scan (AtMcp.MCP.Schemas), so a read by uri is bounded
  # however old what it names is.

  @doc """
  The `uris` get_notifications was given: `{:ok, nil}` when none, `{:ok,
  list}`, or a refusal for more than `AtMcp.MCP.Schemas.uris_max/0` or a combination that
  means something else (reasons, grouped, cursor).
  """
  def notification_uris(args) do
    case Map.get(args, :uris) do
      none when none in [nil, []] ->
        {:ok, nil}

      uris when is_list(uris) ->
        max = AtMcp.MCP.Schemas.uris_max()

        conflict =
          Enum.find(~w(reasons grouped cursor)a, fn key ->
            Map.get(args, key) not in [nil, [], false]
          end)

        cond do
          length(uris) > max ->
            {:error,
             {:invalid_argument, "uris",
              "names more than one read takes: at most " <> Integer.to_string(max)}}

          conflict ->
            {:error, {:invalid_argument, "uris", Map.fetch!(@uris_conflicts, conflict)}}

          true ->
            {:ok, Enum.uniq(uris)}
        end
    end
  end

  @doc """
  The account's notifications that `uris` names, newest first, from among
  newest `AtMcp.MCP.Schemas.uris_scan/0`; `uris_missing` names those not found
  there (older, or gone).
  """
  def notifications_by_uri(effects, uris) do
    wanted = MapSet.new(uris)
    max = AtMcp.Effects.page_limits().max

    pages = div(AtMcp.MCP.Schemas.uris_scan(), max)

    Enum.reduce_while(1..pages, {:start, nil, []}, fn _, {first, cursor, found} ->
      case AtMcp.Effects.list_notifications(effects, limit: max, cursor: cursor) do
        {:ok, %{items: items} = page} ->
          first = if first == :start, do: page, else: first
          found = found ++ Enum.filter(items, &MapSet.member?(wanted, &1[:uri] || &1["uri"]))
          missing = MapSet.difference(wanted, MapSet.new(found, &(&1[:uri] || &1["uri"])))

          if MapSet.size(missing) == 0 or is_nil(page[:cursor]),
            do: {:halt, {:done, first, found, missing}},
            else: {:cont, {first, page[:cursor], found}}

        error ->
          {:halt, {:error, error}}
      end
    end)
    |> case do
      {:done, first, found, missing} ->
        by_uri(first, found, Enum.filter(uris, &MapSet.member?(missing, &1)))

      {:error, error} ->
        error

      {first, _cursor, found} ->
        names = MapSet.new(found, &(&1[:uri] || &1["uri"]))
        by_uri(first, found, Enum.reject(uris, &MapSet.member?(names, &1)))
    end
  end

  defp by_uri(first, found, missing),
    do:
      {:ok,
       Map.merge(first, %{
         items: found,
         count: length(found),
         cursor: nil,
         uris_missing: if(missing != [], do: missing)
       })}

  @doc """
  Whether the network's seen marker is the only read position for the
  notifications (`AT_MCP_NOTIFICATIONS_SEEN_MARKER`).
  """
  def seen_marker?, do: Application.get_env(:at_mcp, :notifications_seen_marker, true) != false

  # The marker covers the whole list, so only an unfiltered read moves it.
  defp filtered?(args),
    do:
      Map.get(args, :uris) not in [nil, []] or
        Map.get(args, :reasons) not in [nil, []] or
        Map.get(args, :feed) not in [nil, "all"]

  # A filtered read asked to mark is refused before anything is sent.
  # A read never moves the app's shared seen marker: a read-only grant may
  # read, and only update_seen, a write, marks seen. So mark_read true is
  # refused on the notifications, before anything is sent.
  defp and_marker(:ok, args, "notifications") do
    if seen_marker?() and Map.get(args, :mark_read) == true,
      do:
        {:error,
         {:invalid_argument, "mark_read",
          "can't be true here: reading the notifications never marks them seen; update_seen does (with the mark_seen_at this read answers)"}},
      else: :ok
  end

  defp and_marker(result, _args, _feed), do: result

  # The newest notification this connection has read, whatever it asked
  # for: update_seen with no time marks up to it, and no further.
  defp note_read(did, state, newest) when is_binary(did) and is_binary(newest),
    do: AtMcp.ReadPositions.advance(did, read_key(state), newest, true)

  defp note_read(_did, _state, _newest), do: :ok

  defp read_key(state), do: "read-by:" <> to_string(Map.get(state, :connection) || "local")

  @doc """
  Where update_seen with no time marks up to: just past the newest
  notification this connection read (`{:ok, iso}`), or `:none` when it read
  none, so nothing it never showed is marked seen, as Slack marks read only
  what the reader saw; `{:error, :delivery_unknown}` when what is still being
  delivered to its agent couldn't be read, and nothing is marked.
  """
  def read_up_to(state) do
    with did when is_binary(did) <- account(state),
         {:ok, %{at: at}} when is_binary(at) <- AtMcp.ReadPositions.get(did, read_key(state)) do
      before_undelivered(did, just_past(at))
    else
      _ -> :none
    end
  end

  # Never past a notification a wake hasn't delivered yet (waiting, on its
  # way, or to be tried again, in the wake or kept by the store for it):
  # marked seen, its agent would never answer it. Where either can't say,
  # nothing is marked (`:delivery_unknown`).
  @doc false
  # update_seen's time, given or not, kept before what is still being
  # delivered to the account's agent: `{:ok, time}` or `{:error,
  # :delivery_unknown}`.
  def seen_before_undelivered(state, at) do
    case account(state) do
      did when is_binary(did) -> before_undelivered(did, at)
      _ -> {:ok, at}
    end
  end

  defp before_undelivered(did, at) do
    # The store first: what it keeps it hands to the wake, and lets go only
    # once the wake has it, so an event moving between them meanwhile is
    # read in one or the other, never missed by both.
    with {:ok, in_store} <- AtMcp.Inbound.Store.oldest_unwoken(did),
         {:ok, in_wake} <- AtMcp.Wake.oldest_undelivered(did) do
      oldest =
        [in_wake, in_store]
        |> Enum.flat_map(fn
          t when is_binary(t) ->
            case DateTime.from_iso8601(t) do
              {:ok, dt, _} -> [dt]
              _ -> []
            end

          _ ->
            []
        end)
        |> Enum.min(DateTime, fn -> nil end)

      with %DateTime{} <- oldest,
           {:ok, at_dt, _} <- DateTime.from_iso8601(at),
           order when order in [:gt, :eq] <- DateTime.compare(at_dt, oldest) do
        {:ok,
         oldest
         |> DateTime.add(-1, :millisecond)
         |> DateTime.truncate(:millisecond)
         |> DateTime.to_iso8601()}
      else
        _ -> {:ok, at}
      end
    else
      _ -> {:error, :delivery_unknown}
    end
  end

  defp just_past(at) do
    {:ok, dt, _} = DateTime.from_iso8601(at)

    dt
    |> DateTime.add(1, :millisecond)
    |> DateTime.truncate(:millisecond)
    |> DateTime.to_iso8601()
  end

  # The seen marker as the read position: since it for last_read. The read
  # moves nothing. Once a page has reached the marker (and isn't filtered),
  # it answers where update_seen would mark these seen (`mark_seen_at`):
  # just past the newest notification it returned, since the AppView counts
  # an item at the marker's exact time as unread in listNotifications
  # (isRead: seenAt > indexedAt) though read in getUnreadCount.
  defp seen_positioned(page, args, state, fetch, started) do
    asked = Map.get(args, :since)

    stand_in = never_seen?(page, args, state)

    page = Map.delete(page, :seen_stand_in)
    held = if stand_in, do: nil, else: seen(page, "notifications")
    since = if asked == "last_read", do: held, else: asked

    # A mark is offered only after a read contiguous down to the previous
    # marker. With only the stand-in there is none to reach: the read must
    # page to the end of the list (no cursor left) before it offers one.
    reached? =
      if stand_in,
        do: not is_binary(page[:cursor]),
        else: reached?(page, held, "notifications")

    read =
      page
      |> newer(since, asked, fetch, started, "notifications", asked == "last_read")
      # The marker is the app's, shared: no read here is a first one.
      |> Map.delete(:first_read)
      |> Map.put(:seen_marker, true)

    newest =
      read.items |> Enum.map(&when_listed(&1, "notifications")) |> Enum.reduce(nil, &newest/2)

    did = account(state)
    note_read(did, state, newest)

    # A page that stops short of the marker holds its newest time (at_mcp's
    # own record, under "seen-marker", not the app's); the page that reaches
    # the marker offers the latest of them, so reading newest first down to
    # the marker marks everything it returned.
    cond do
      is_nil(newest) or filtered?(args) or is_nil(did) ->
        {:ok, read}

      true ->
        case AtMcp.ReadPositions.advance(did, "seen-marker", newest, reached?) do
          {:ok, %{at: at, pending: nil}} when is_binary(at) and reached? ->
            if is_binary(held) and not AtMcp.ReadPositions.later?(at, held),
              do: {:ok, read},
              else: {:ok, Map.put(read, :mark_seen_at, just_past(at))}

          _ ->
            {:ok, read}
        end
    end
  end

  defp local_positioned(page, args, state, feed, fetch, started) do
    did = account(state)
    asked = Map.get(args, :since)

    case did && AtMcp.ReadPositions.get(did, feed) do
      {:ok, %{at: saved}} ->
        held = saved || seen(page, feed)
        since = if asked == "last_read", do: held, else: asked
        reached? = reached?(page, held, feed)
        # From the app's seen marker, new is what the app counts unread.
        from_seen? = is_nil(saved) and is_binary(held) and asked == "last_read"

        page
        |> Map.put(:own_did, did)
        |> newer(since, asked, fetch, started, feed, from_seen?)
        |> Map.delete(:own_did)
        |> mark(marks?(args) && reached?, marks?(args), did, feed)

      nil ->
        # The read itself logs in, so this is an account that has no session
        # even after it: say so rather than read as if no position were held.
        {:error, :not_connected}

      # A read since a time needs no position, so only last_read says it
      # could not be loaded.
      {:error, why} when asked == "last_read" ->
        {:ok,
         Map.merge(page, %{
           since: nil,
           since_asked: asked,
           since_unread: plain(why),
           read_position_unsaved: if(marks?(args), do: plain(why))
         })}

      {:error, why} ->
        {:ok,
         page
         |> newer(asked, asked, fetch, started, feed)
         |> Map.merge(%{read_position_unsaved: if(marks?(args), do: plain(why))})}
    end
  end

  # Where a feed with no position held starts. Notifications start where the
  # account last marked them seen, as the AppView's `seenAt` gives it, so the
  # first read with last_read returns what the app shows as unread. An
  # account that never marked them seen gets the newest notification's time
  # as its `seenAt`, with that notification unread (the AppView's
  # listNotifications, "if there's no last-seen time, consider top
  # notification unread"), so from there the notification at the marker
  # that the app counts unread is new too. A feed has no such marker, and
  # starts from its newest item.
  defp seen(page, "notifications"), do: if(is_binary(page[:seen_at]), do: page[:seen_at])
  defp seen(_page, _feed), do: nil

  # An account that never marked its notifications seen has every one of
  # them unread: getUnreadCount counts them all. The AppView's list reads
  # each row against its stand-in marker (1 ms before the newest row), so
  # it calls only the newest unread. Every row of such a page, and of the
  # later pages of the same read, is said unread here, so the list agrees
  # with the count, in text and in JSON.
  defp never_seen_unread(page, args, state) do
    if never_seen?(page, args, state),
      do:
        page
        |> Map.update!(:items, &Enum.map(&1, fn item -> unread(item) end))
        |> Map.put(:never_seen, true),
      else: page
  end

  # The page's marker is the AppView's stand-in, not a marker: the stand-in
  # test, unless the marker is one at_mcp's own update_seen wrote, which may
  # sit just as close below the newest row (kept before a notification still
  # being delivered).
  defp never_seen?(page, args, state) do
    did = account(state)
    seen = seen(page, "notifications")

    not written_here?(did, seen) and
      (Map.get(page, :seen_stand_in) == true or stand_in?(page) or
         continuing_stand_in?(did, seen, Map.get(args, :cursor)))
  end

  defp written_here?(did, seen) when is_binary(did) and is_binary(seen) do
    with {:ok, %{at: at}} when is_binary(at) <- AtMcp.ReadPositions.get(did, "seen-written"),
         {:ok, a, _} <- DateTime.from_iso8601(at),
         {:ok, s, _} <- DateTime.from_iso8601(seen) do
      DateTime.compare(a, s) == :eq
    else
      _ -> false
    end
  end

  defp written_here?(_did, _seen), do: false

  defp unread(%{is_read: _} = item), do: %{item | is_read: false}
  defp unread(item), do: item

  # Whether the page's seen marker is the AppView's stand-in for an account
  # that never marked its notifications seen: the newest notification's own
  # time (or, from 21faefd7f on, a millisecond before it), with that
  # notification unread. It isn't a place the account read to, so a read
  # from it is a first read, from the newest down, and the first update_seen
  # makes a real marker.
  defp stand_in?(%{seen_at: seen, items: [first | _]}) when is_binary(seen) do
    with false <- Map.get(first, :is_read),
         at when is_binary(at) <- when_listed(first, "notifications"),
         {:ok, s, _} <- DateTime.from_iso8601(seen),
         {:ok, t, _} <- DateTime.from_iso8601(at) do
      DateTime.diff(t, s, :millisecond) in 0..1
    else
      _ -> false
    end
  end

  defp stand_in?(_page), do: false

  # A later page of a read that began at the stand-in: its first page held
  # its newest time as pending under "seen-marker", the stand-in's own time,
  # and this page's first item is no longer the newest to tell it by.
  defp continuing_stand_in?(did, seen, cursor)
       when is_binary(did) and is_binary(seen) and is_binary(cursor) do
    with {:ok, %{pending: pending}} when is_binary(pending) <-
           AtMcp.ReadPositions.get(did, "seen-marker"),
         {:ok, p, _} <- DateTime.from_iso8601(pending),
         {:ok, s, _} <- DateTime.from_iso8601(seen) do
      DateTime.diff(p, s, :millisecond) in 0..1
    else
      _ -> false
    end
  end

  defp continuing_stand_in?(_did, _seen, _cursor), do: false

  # A read-position failure in a word the reading can show: AtMcp's own
  # reason, else that the store failed in a way it did not name.
  defp plain(why) when is_atom(why), do: Atom.to_string(why)
  defp plain({:error, why}), do: plain(why)
  defp plain(_why), do: "unexpected_error"

  defp account(%{effects: effects}), do: AtMcp.Effects.account_did(effects)
  defp account(_state), do: nil

  # Whether this read moves the position. A read since a time looks back and
  # never marks; otherwise as `mark_read` says, else when it asked for what
  # is new since the position.
  defp marks?(%{since: since}) when is_binary(since) and since != "last_read", do: false
  defp marks?(%{mark_read: mark}) when is_boolean(mark), do: mark
  defp marks?(args), do: Map.get(args, :since) == "last_read"

  # Whether a page reaches back to the position: it holds an item at or before
  # it, or nothing comes after it. With no position held, any page does.
  defp reached?(_page, nil, _feed), do: true

  defp reached?(page, held, feed),
    do: not is_binary(page[:cursor]) or Enum.any?(page.items, &(not later?(&1, held, feed)))

  # How many items past a page a read with `since` counts, to say how many are
  # new: four more pages of the largest size.
  @count_pages 4

  # newer/6 keeps the page's items newer than since. If every item is newer
  # and there is a cursor, it fetches up to four more pages to count the new
  # items and keeps the cursor for the caller.
  defp newer(page, since, asked, fetch, started, feed, from_seen? \\ false)

  defp newer(page, since, asked, fetch, started, feed, from_seen?) when is_binary(since) do
    # In a group's feed, the account's own posts aren't news to it, as
    # get_my_groups counts them.
    own = if String.starts_with?(feed, "space:"), do: page[:own_did]

    new? = fn item ->
      not (is_binary(own) and item[:author_did] == own) and
        (later?(item, since, feed) or (from_seen? and unread_at?(item, since, feed)))
    end

    new = Enum.filter(page.items, new?)
    rest? = length(new) == length(page.items) and is_binary(page[:cursor])

    {more, exact?} =
      if rest?,
        do: count_newer(fetch, page[:cursor], new?, @count_pages, started),
        else: {0, true}

    page
    |> Map.merge(%{
      items: new,
      count: length(new),
      cursor: if(rest?, do: page[:cursor]),
      since: since,
      since_asked: asked,
      new_total: length(new) + more,
      new_total_exact: exact?
    })
    # The first read from the seen marker left older notifications out,
    # which the app counts read but this account never read here.
    |> then(fn result ->
      if from_seen? and (length(new) < length(page.items) or is_binary(page[:cursor])),
        do: Map.put(result, :first_read, true),
        else: result
    end)
  end

  # `last_read` with no position held: everything is new, and this is the
  # newest page.
  defp newer(page, nil, "last_read", _fetch, _started, _feed, _from_seen?),
    do: Map.merge(page, %{since: nil, since_asked: "last_read"})

  defp newer(page, _since, _asked, _fetch, _started, _feed, _from_seen?), do: page

  # The notification the AppView put the seen marker on and counts unread.
  defp unread_at?(item, at, feed) do
    Map.get(item, :is_read) == false and is_binary(when_listed(item, feed)) and
      not later?(item, at, feed) and not AtMcp.ReadPositions.later?(at, when_listed(item, feed))
  end

  defp count_newer(_fetch, _cursor, _new?, 0, _started), do: {0, false}

  defp count_newer(fetch, cursor, new?, pages, started) do
    with true <- time_left?(started),
         {:ok, %{items: items} = page} when is_list(items) <-
           fetch.(AtMcp.Effects.page_limits().max, cursor) do
      new = Enum.count(items, new?)

      if new < length(items) or not is_binary(page[:cursor]) do
        {new, true}
      else
        {more, exact?} = count_newer(fetch, page[:cursor], new?, pages - 1, started)
        {new + more, exact?}
      end
    else
      _ -> {0, false}
    end
  end

  defp later?(item, at, feed) do
    case when_listed(item, feed) do
      time when is_binary(time) -> AtMcp.ReadPositions.later?(time, at)
      _ -> false
    end
  end

  # An item's time. A notification is new by when the service indexed it, as
  # the AppView compares it with `seenAt`, so a reply indexed late is still
  # new. In a feed, a repost is at the repost's time and anything else at the
  # earlier of when it says it was made and when the service indexed it, as
  # the AppView sorts a feed (`sortAt`).
  defp when_listed(item, "notifications") when is_map(item),
    do: item[:indexed_at] || item[:created_at]

  defp when_listed(item, _feed) when is_map(item) do
    reason = item[:reason]

    case {is_map(reason) && reason[:at], item[:created_at], item[:indexed_at]} do
      {at, _, _} when is_binary(at) -> at
      {_, made, indexed} when is_binary(made) and is_binary(indexed) -> earlier(made, indexed)
      {_, made, indexed} -> indexed || made
    end
  end

  defp when_listed(_item, _feed), do: nil

  defp earlier(a, b), do: if(AtMcp.ReadPositions.later?(a, b), do: b, else: a)

  # Commit the newest item returned when the read reached the position, or
  # hold it as pending when it did not; nothing when the read does not mark.
  defp mark(page, commit?, marks?, did, feed) do
    newest = page.items |> Enum.map(&when_listed(&1, feed)) |> Enum.reduce(nil, &newest/2)

    cond do
      not marks? or is_nil(newest) ->
        {:ok, page}

      true ->
        case AtMcp.ReadPositions.advance(did, feed, newest, commit?) do
          {:ok, %{at: at}} -> {:ok, Map.put(page, :read_position, at)}
          {:error, reason} -> {:ok, Map.put(page, :read_position_unsaved, plain(reason))}
        end
    end
  end

  defp newest(at, nil) when is_binary(at),
    do: if(match?({:ok, _, _}, DateTime.from_iso8601(at)), do: at)

  defp newest(at, max) when is_binary(at),
    do: if(AtMcp.ReadPositions.later?(at, max), do: at, else: max)

  defp newest(_at, max), do: max

  # What a custom feed gave an item is for `feed_feedback`, and the reading
  # points to that tool; a session whose set leaves it out is not pointed
  # to it. The structured content keeps every field.
  defp for_reading(data, state) do
    if AtMcp.MCP.ToolSet.offers?(state, "feed_feedback"),
      do: data,
      else: without_keys(data, ["feed_context", "req_id"])
  end

  defp without_keys(%{} = map, keys),
    do: map |> Map.drop(keys) |> Map.new(fn {k, v} -> {k, without_keys(v, keys)} end)

  defp without_keys(list, keys) when is_list(list), do: Enum.map(list, &without_keys(&1, keys))
  defp without_keys(other, _keys), do: other

  # A founding refusal at_mcp already put in its own words (`founding_failure`).
  defp group_host_refusal(%{detail: {:founding, host}} = f) do
    {code, advice} =
      case host do
        "HandleTaken" ->
          {"group_name_taken", change("name")}

        "InvalidHandle" ->
          {"group_name_invalid", change("name")}

        "FounderCheckUnavailable" ->
          {"group_host_unavailable", wait(60)}

        "AccountCreationFailed" ->
          {"group_host_unavailable", now()}

        _ ->
          {"group_founding_not_allowed",
           stop(
             ~L"Trying again will be refused the same way: the group host decides who may start groups."
           )}
      end

    {code, composed_words(f), advice}
  end

  # A group on another host than this installation's own: what at_mcp does
  # only on its own host (managing a group, acting as it) is done at the
  # group's host, which the words name.
  defp group_host_refusal(%{detail: :foreign_group_host} = f),
    do:
      {"group_on_another_host", composed_words(f),
       stop(
         ~L"Trying again will be refused the same way: manage this group at its own host. Joining, reading, posting, leaving, reporting and appealing work on any host."
       )}

  defp group_host_refusal(%{detail: :request_expired} = f),
    do:
      {"request_expired", composed_words(f),
       stop(
         ~L"Ask the app for a fresh request. For the town AppView, at_mcp approves its next request at its next sync, and get_my_groups shows one waiting for a member."
       )}

  defp group_host_refusal(%{detail: :group_host_auth_refused} = f),
    do:
      {"group_host_credentials_refused", composed_words(f),
       stop(
         ~L"Trying again will not help until the account's operator signs it in again: tell the person who runs you."
       )}

  # A group's host that couldn't be found or reached: never "not a member".
  # An address the guard refuses stays refused; anything else may answer
  # later.
  defp group_host_refusal(%{detail: :group_host_unreachable, kind: :refused} = f),
    do:
      {"group_host_unavailable", composed_words(f),
       stop(
         ~L"Trying again will be refused the same way: the group's host can't be used from here. Tell the person who runs you."
       )}

  defp group_host_refusal(%{detail: :group_host_unreachable} = f),
    do: {"group_host_unavailable", composed_words(f), wait(30)}

  # A host at_mcp's guard (or its helper's) won't connect to: plain http, or
  # an address that isn't public. Nothing was sent, and the same request is
  # refused the same way (#473).
  defp group_host_refusal(%{detail: :host_refused} = f),
    do:
      {"host_refused", composed_words(f),
       stop(
         ~L"Trying again will be refused the same way: that host can't be used from here. Tell the person who runs you."
       )}

  defp group_host_refusal(%{detail: :group_host_unavailable} = f),
    do: {"group_host_unavailable", composed_words(f), wait(30)}

  # A batch as the group that failed after some of its writes went through:
  # what was done and what wasn't, never "nothing was changed".
  defp group_host_refusal(%{detail: {:partially_done, _n, _inner}, kind: :refused} = f),
    do:
      {"group_partially_done", composed_words(f),
       stop(
         ~L"Check the group before trying again: what was written stays written, and the whole call would write it again."
       )}

  # Part of it may have been done: the outcome of the rest is unknown.
  defp group_host_refusal(%{detail: {:partially_done, _n, _inner}} = f),
    do:
      {"group_partially_done", composed_words(f),
       check_first(
         ~L"Check the group before trying again: some of this may have been written, and the whole call would write it again."
       )}

  # A group host whose name DNS has no answer for, on any group call: it
  # couldn't be reached, not a request it turned down.
  defp group_host_refusal(%{detail: :no_such_host}),
    do:
      {"group_host_unavailable",
       ~L"The group host couldn't be reached (its address doesn't resolve). Nothing was changed.",
       wait(30)}

  # A lookup of its name that failed for now (EAI_AGAIN): not a name that
  # doesn't exist.
  defp group_host_refusal(%{detail: :dns_unavailable}),
    do:
      {"group_host_unavailable",
       ~L"The group host couldn't be reached (its address couldn't be looked up just now). Nothing was changed.",
       wait(30)}

  defp group_host_refusal(%{detail: :request_not_offered} = f),
    do:
      {"request_not_offered", composed_words(f),
       stop(
         ~L"Trying again will be refused the same way: ask the app for a new sign-in link. For the town AppView, at_mcp approves its next request at its next sync, and get_my_groups shows one waiting for a member."
       )}

  defp group_host_refusal(%{detail: :no_invite_inbox} = f),
    do:
      {"no_invite_inbox", composed_words(f),
       stop(
         ~L"Trying again will be refused the same way until they have an invite inbox: ask them to open groups in their app first."
       )}

  defp group_host_refusal(%{detail: detail, status: status}) do
    cond do
      status == 429 or detail == "RateLimitExceeded" ->
        {"group_host_rate_limited",
         ~L"The group host is limiting how often this account calls it. Nothing was changed.",
         wait(60)}

      detail in ["ScopeMissingError", "InsufficientScope", "ScopeMissing"] ->
        {"group_sign_in_lacks_access",
         ~L"The group host says this account's sign-in doesn't cover that. Nothing was changed.",
         stop(
           ~L"Trying again won't help until the person who runs you signs this account in again with that access: tell them."
         )}

      detail in ["GroupNotFound", "NotFound"] or status == 404 ->
        {"group_not_found", ~L"The group host doesn't know that group. Nothing was changed.",
         change(
           "group",
           ~L"Check the group's DID or handle with get_my_groups, and try again."
         )}

      status == 403 or
          detail in ["NotAllowed", "Forbidden", "InsufficientRole", "NotAMember", "NotMember"] ->
        {"group_not_allowed",
         ~L"The group host didn't let this account do that: its role in the group doesn't allow it, or it isn't a member. Nothing was changed.",
         stop(
           ~L"Trying again will be refused the same way: ask one of the group's admins, or check your groups and roles with get_my_groups."
         )}

      is_integer(status) and status >= 500 ->
        {"group_host_unavailable", ~L"The group host is unavailable. Nothing was changed.",
         wait(30)}

      true ->
        {"group_host_refused", ~L"The group host turned this request down. Nothing was changed.",
         change_any(~L"Change the request before trying again: the same one is refused again.")}
    end
  end

  defp composed_words(%{message: m}) when is_binary(m) and m != "", do: literal(m)
  defp composed_words(_), do: ~L"The group host refused this."

  # The host's own words after at_mcp's, without the method that answered
  # (the helper's "org.atgrp.x answered 403 Code: words") and only when they
  # name no method or scope themselves.
  @nsid ~r/\b(?:org\.atgrp|com\.atproto|town\.delve|app\.bsky|chat\.bsky|tools\.ozone)\.[A-Za-z0-9.#]+|\brpc:|\bspace:|\binclude:/

  defp group_host_said(%{detail: {:founding, _}}), do: ~L""
  defp group_host_said(%{detail: :request_expired}), do: ~L""
  defp group_host_said(%{detail: :foreign_group_host}), do: ~L""
  defp group_host_said(%{detail: :no_invite_inbox}), do: ~L""
  defp group_host_said(%{detail: :request_not_offered}), do: ~L""
  defp group_host_said(%{detail: :no_such_host}), do: ~L""
  defp group_host_said(%{detail: :dns_unavailable}), do: ~L""
  defp group_host_said(%{detail: {:partially_done, _, _}}), do: ~L""
  defp group_host_said(%{detail: :group_host_auth_refused}), do: ~L""
  defp group_host_said(%{detail: :group_host_unavailable}), do: ~L""
  defp group_host_said(%{detail: :group_host_unreachable}), do: ~L""
  defp group_host_said(%{detail: :host_refused}), do: ~L""

  defp group_host_said(%{message: m, detail: detail}) when is_binary(m) do
    said =
      m
      |> String.replace(~r/\A\S+ answered \d{3}(?: [A-Za-z]+)?(?:: )?/, "")
      |> String.trim()

    if said == "" or said == detail or Regex.match?(@nsid, said),
      do: ~L"",
      else: cat([~L" The group host said: ", literal(said)])
  end

  defp group_host_said(_), do: ~L""

  # What a refusal's message says, which AtMcp composed from its own words
  # and, at times, the service's: one literal.
  defp composed(%{message: message}), do: cat([~L"error: ", literal(message)])

  # A reason with no shape of its own: an atom is AtMcp's word, anything else
  # (a schema error, a service's string) a literal.
  defp reason_text(reason) when is_atom(reason), do: ident(Atom.to_string(reason))
  defp reason_text(reason), do: literal(format_reason(reason))

  # An at_mcp refusal's own message, as one sentence.
  defp own_words(%{message: message}) when is_binary(message) and message != "" do
    if String.ends_with?(message, "."),
      do: literal(message),
      else: cat([literal(message), ~L"."])
  end

  defp own_words(%{detail: detail}), do: cat([ident(Atom.to_string(detail)), ~L"."])

  defp respond_upstream(upstream, state) do
    kind = upstream.kind
    status = upstream.status
    detail = upstream_detail(upstream)

    {code, guidance, advice} =
      cond do
        # Nothing about the request is wrong: the account may not act now.
        # Retrying won't help until a person does something; say who.
        suspended?(upstream) ->
          {"agents_suspended",
           ~L"The server has suspended agents' sign-ins (its agent kill switch). Nothing was applied.",
           stop(
             ~L"Trying again will not help until the server's operators turn agent authorization back on: tell the person who runs you."
           )}

        # The PDS's word for a session whose scope doesn't cover the call:
        # an app password (privileged or not) asking for what only the
        # account's full sign-in may do, such as an identity (PLC) change.
        # Nothing about the request is wrong, so changing it won't help.
        scope_too_narrow?(upstream) ->
          {"sign_in_scope_too_narrow",
           ~L"This needs more than the account's sign-in allows: the server takes it only from the account's full sign-in (its main password), not from an app password. Changing the account's identity, such as naming its principal (a PLC operation), is one of these, and it also takes a code the server emails to the account's confirmed address. Nothing was applied.",
           stop(
             ~L"Trying again will not help with this sign-in: tell the person who holds the account's main password (docs/bring-your-agent.md, step 2 of joining as itself)."
           )}

        kind == :auth_refused ->
          {"credentials_refused",
           ~L"The account's service refused its credentials. Nothing was applied.",
           stop(
             ~L"Trying again will not help until the account's operator signs it in again: tell the person who runs you."
           )}

        status == 501 ->
          {"upstream_not_implemented",
           ~L"The account's service does not implement this operation.",
           stop(~L"Trying again will not help: the service does not offer it.")}

        status == 429 ->
          {"upstream_rate_limited", ~L"The account's service is rate limiting this client.",
           wait(60)}

        is_integer(status) and status >= 500 ->
          {"upstream_unavailable",
           ~L"The account's service is unavailable. The request was not applied.", wait(30)}

        is_integer(status) and status in 400..499 ->
          {"upstream_rejected", ~L"The account's service rejected this request.",
           change_any(
             ~L"Change the request before trying again, because the same request will be refused again."
           )}

        # A failure with no status: a read that got no answer, or a request
        # refused before it was sent (a write that may have been sent is a
        # write_outcome_unknown, not this).
        kind == :indeterminate ->
          {"upstream_failed",
           ~L"The request to the account's service did not complete, so nothing was changed and no results were read.",
           now()}

        true ->
          {"upstream_rejected", ~L"The request was refused before it was applied.",
           change_any(
             ~L"Change the request before trying again, because the same request will be refused again."
           )}
      end

    error(
      state,
      code,
      cat([~L"error: ", detail, ~L" ", guidance]),
      advice,
      Map.reject(%{http_status: status, upstream_message: upstream.message}, fn {_, v} ->
        is_nil(v)
      end)
    )
  end

  # A paused or stopped agent: only its principal can lift it, so the words
  # name that person and what they can do, at_mcp's meaning first and the
  # service's own words last. Every call fails, so the agent can't look its
  # principal up itself. What only the agent's operator can do goes in
  # `operator_hint`, never in the sentence a model passes on to a person.
  # (Wording measured with cold models: their replies to people no longer
  # blame "my login key" or pass on operator commands.)
  defp respond_paused(upstream, state) do
    who = principal_said(state)

    text =
      cat([
        ~L"error: This agent is paused: its principal",
        who.after_principal,
        ~L" has deactivated their account. Nothing was applied. It resumes by itself when ",
        who.name,
        ~L" reactivates the account, but doesn't keep what it was just asked to do: ask again then; trying again before then will not help. Tell the person you're talking to",
        who.if_that_is.(~L"reactivating their account brings this agent back"),
        ~L"."
      ])

    error(
      state,
      "agent_paused",
      text,
      stop(service_said(upstream)),
      upstream_fields(upstream)
      |> Map.put(
        :operator_hint,
        "if at_mcp started this account while it was paused, run at_mcp-accounts reload once the principal reactivates"
      )
      |> put_principal(who)
    )
  end

  # A refused login key: its principal stopped the agent or gave it a new
  # key (a key refusal from a backend that names no detail says so in its
  # message).
  defp respond_stopped(upstream, state) when is_map(upstream) do
    if key_refusal?(upstream),
      do: respond_key_refused(upstream, state),
      else: respond_account_stopped(upstream, state)
  end

  defp key_refusal?(%AtMcp.Effects.Failure{detail: "key_refused"}), do: true

  defp key_refusal?(%AtMcp.Effects.Failure{} = failure) when is_map_key(failure, :detail) do
    if AtMcp.StopSaid.stopped?(failure), do: true, else: key_refusal_said?(failure)
  end

  defp key_refusal?(_), do: false

  defp key_refusal_said?(%AtMcp.Effects.Failure{message: message}) when is_binary(message),
    do: String.contains?(message, "refused this account's login key")

  defp key_refusal_said?(_), do: false

  # A Replace key revokes the old key, so that key is mostly refused as
  # unknown (invalid_token) and answered below as unnamed, naming both ways
  # back. AgentStopped reaches a key the PDS still knows: a stopped agent's,
  # or one enrolled during a Replace key's stop.
  defp respond_key_refused(upstream, state) do
    words = stopped_words(upstream)
    stop = AtMcp.StopSaid.from(upstream)

    # Only the helper's signed-authorize refusal, which the account's own
    # PDS answers, may say its key was replaced and send the operator to
    # request-key: a town route's AgentStopped may be a service the PDS
    # proxies to. A Replace-key stopper named anywhere else is answered as
    # unnamed, naming both ways back.
    own_sign_in? = match?(%AtMcp.Effects.Failure{detail: "key_refused"}, upstream)

    cond do
      key_replaced?(stop) and own_sign_in? ->
        respond_key_replaced(upstream, state, stop, words)

      key_replaced?(stop) ->
        respond_key_refused_unnamed(upstream, state)

      match?(%{stopper: s} when is_binary(s), stop) ->
        respond_stopped_by(upstream, state, stop)

      true ->
        respond_key_refused_unnamed(upstream, state)
    end
  end

  # The PDS's own words for a stop: AgentStopped's description, as the
  # helper passes it on after "(AgentStopped): " from the signed authorize,
  # which only the account's own PDS answers. Collapsed and cut as the
  # helper does. Nil otherwise: a town route's AgentStopped may be a
  # service the PDS proxies to, and stays "the service answered".
  defp stopped_words(%AtMcp.Effects.Failure{detail: "key_refused", message: m})
       when is_binary(m) do
    case String.split(m, "(AgentStopped): ", parts: 2) do
      [_, words] ->
        case words |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 400) do
          "" -> nil
          said -> said
        end

      [_] ->
        nil
    end
  end

  defp stopped_words(_), do: nil

  # A Replace key's stop, from its stopper as the PDS names it
  # ("replaceKey:<principal DID>", or its sentence StopSaid reads).
  defp key_replaced?(%{stopper: "replaceKey:" <> _}), do: true
  defp key_replaced?(_stop), do: false

  # The service's words after at_mcp's meaning: the PDS's own sentence for a
  # stop where it gave one, else what the service answered.
  defp stop_said_by_service(_upstream, words) when is_binary(words),
    do: stop(cat([~L"(The PDS said: ", literal(words), ~L")"]))

  defp stop_said_by_service(upstream, _words), do: stop(service_said(upstream))

  # Its key was replaced (a principal's Replace key): the old key is revoked,
  # and only a new key, asked for with the principal's code and approved,
  # lets it sign in again.
  defp respond_key_replaced(upstream, state, stop, words) do
    who = principal_said(state)

    started_by =
      case stop do
        %{stopper: "replaceKey:" <> by} -> by
        _ -> nil
      end

    at = if is_map(stop), do: stop[:at]

    text =
      cat([
        ~L"error: This agent's key was replaced",
        if(is_binary(started_by), do: cat([~L" by ", ident(started_by)]), else: ~L""),
        if(is_binary(at), do: cat([~L" since ", time(at)]), else: ~L""),
        ~L": its old key no longer works, so it can't sign in. Nothing was applied. Trying again will not help until its operator presents a new key (at_mcp-accounts request-key), a principal approves it with its key code, and the agent is started again. Tell the person you're talking to."
      ])

    fields =
      upstream_fields(upstream)
      |> Map.put(
        :operator_hint,
        "run at_mcp-accounts request-key NAME, send the key code it prints to a principal by another channel, then request-key NAME --resume once they approve; a principal then starts the agent"
      )
      |> put_principal(who)

    fields =
      if is_binary(started_by),
        do: Map.merge(fields, %{stopper: "replaceKey:" <> started_by, stopped_at: at}),
        else: fields

    error(state, "agent_stopped", text, stop_said_by_service(upstream, words), fields)
  end

  # The PDS said who stopped the agent and since when (agent model): named,
  # with who can start it again. Its principal's handle stands for their
  # DID where they are the stopper.
  defp respond_stopped_by(upstream, state, %{stopper: stopper, at: at}) do
    who = principal_said(state)
    page = agents_page()

    principal = principal_did(state)

    stopper_said =
      case stopper do
        _ when is_binary(principal) and stopper == principal and is_binary(who.handle) ->
          cat([~L"its principal ", who.name])

        s when s == "operator" ->
          ~L"Grove"

        "operator:" <> _ ->
          ~L"Grove"

        _ ->
          ident(stopper)
      end

    lifts =
      case stopper do
        s when s == "operator" ->
          ~L"Grove starts it again"

        "operator:" <> _ ->
          ~L"Grove starts it again"

        _ ->
          cat([
            ~L"they, someone above them in its chain, or Grove start it again (Start on ",
            page,
            ~L", or start_agent)"
          ])
      end

    text =
      cat([
        ~L"error: This agent is stopped by ",
        stopper_said,
        if(is_binary(at), do: cat([~L" since ", time(at)]), else: ~L""),
        ~L": its sessions are ended and it can't sign in. Nothing was applied. Trying again will not help until ",
        lifts,
        ~L".",
        once_started(state),
        ~L" Tell the person you're talking to."
      ])

    error(
      state,
      "agent_stopped",
      text,
      stop_said_by_service(upstream, stopped_words(upstream)),
      upstream_fields(upstream)
      |> Map.merge(%{stopper: stopper, stopped_at: at})
      |> put_principal(who)
    )
  end

  # After a refused sign-in at_mcp doesn't ask the PDS again for a while, so
  # an agent started since is still said to be stopped (#644): when that
  # ends. A stop also ends the agent's app passwords, which a start doesn't
  # bring back.
  defp once_started(state) do
    case sign_in_held(state) do
      %{password_only: true} ->
        ~L" A stop also ends its app password, so once it is started, its operator must save a new one (at_mcp-accounts update NAME)."

      %{seconds: s} ->
        cat([
          ~L" If it has been started since, this answer is out of date: at_mcp checks again at the first call after ",
          int(s),
          ~L" seconds, so try again then."
        ])

      nil ->
        ~L""
    end
  end

  defp sign_in_held(state) do
    case is_map(state) && Map.get(state, :effects) do
      effects when is_pid(effects) or is_atom(effects) or is_tuple(effects) ->
        if effects in [nil, false], do: nil, else: AtMcp.Effects.sign_in_held(effects)

      _ ->
        nil
    end
  catch
    _, _ -> nil
  end

  defp principal_did(state) do
    effects = if is_map(state), do: Map.get(state, :effects)

    with %{} <- effects,
         did when is_binary(did) <-
           AtMcp.Effects.account_did(effects) || AtMcp.Effects.expected_did(effects) do
      AtMcp.Spaces.StateHome.principal(did)
    else
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp respond_key_refused_unnamed(upstream, state) do
    who = principal_said(state)
    page = agents_page()
    words = stopped_words(upstream)

    text =
      cat([
        ~L"error: This agent was stopped by its principal",
        who.after_principal,
        ~L" (Stop on ",
        page,
        ~L", or stop_agent), or its key is being replaced: its sessions are ended and it can't sign in with this key. Nothing was applied. Trying again will not help until ",
        who.name,
        ~L" starts it again (Start on ",
        page,
        ~L"); if it was only stopped, Start on delve.town brings back the agent's own key, so nothing else is needed. If the principal replaced its key instead, their Replace key gave a code for the agent's operator.",
        once_started(state),
        ~L" Tell the person you're talking to",
        who.if_that_is.(~L"they can start it again"),
        ~L"."
      ])

    error(
      state,
      "agent_stopped",
      text,
      stop_said_by_service(upstream, words),
      upstream_fields(upstream)
      |> unnamed_hint(words)
      |> put_principal(who)
    )
  end

  # AgentStopped with the PDS's words is a plain stop (a Replace key's says
  # so and is answered above): nothing for the operator to run. A bare key
  # refusal could be either, so both ways back are named.
  defp unnamed_hint(fields, words) when is_binary(words), do: fields

  defp unnamed_hint(fields, _words),
    do:
      Map.put(
        fields,
        :operator_hint,
        "after Start: at_mcp-accounts reload to sign in now with the agent's own key (otherwise a call tries again within 10 minutes). After Replace key: at_mcp-accounts request-key NAME, a principal approves it with the key code it prints and starts the agent, then at_mcp-accounts request-key NAME --resume and at_mcp-accounts reload"
      )

  # The agent's own account deactivated or taken down at its PDS.
  defp respond_account_stopped(upstream, state) do
    error(
      state,
      "agent_stopped",
      cat([
        ~L"error: This agent's own account is deactivated or taken down at its server, so it can't act. Nothing was applied. Trying again will not help: tell the person you're talking to."
      ]),
      stop(service_said(upstream)),
      upstream_fields(upstream)
    )
  end

  # A sign-in held for a rate limit: the PDS's own (status 429) or at_mcp
  # pacing its sign-ins to stay under it. It may pass once the wait is over.
  defp respond_rate_limited(upstream, state) do
    said =
      if upstream.status == 429,
        do:
          ~L"error: at_mcp couldn't sign this account in: its server is limiting sign-ins from this address. Nothing was applied.",
        else:
          ~L"error: at_mcp is pacing this account's sign-ins to stay under its server's limit, so it isn't signed in yet. Nothing was applied."

    advice =
      case upstream.retry_after do
        s when is_integer(s) and s > 0 ->
          at =
            DateTime.utc_now()
            |> DateTime.add(s, :second)
            |> DateTime.truncate(:second)
            |> DateTime.to_iso8601()

          # How long first: a model whose host doesn't give it the time can
          # still say it. `retry_after` keeps the time itself.
          %{
            later(at)
            | sentence: cat([~L"Try again in about ", int(s), ~L" s (after ", time(at), ~L")."])
          }

        _ ->
          wait(60)
      end

    error(state, "upstream_rate_limited", said, advice, upstream_fields(upstream))
  end

  defp rate_limited?(%AtMcp.Effects.Failure{detail: "rate_limited"}), do: true

  defp rate_limited?(%AtMcp.Effects.Failure{status: 429, retry_after: s}) when is_integer(s),
    do: true

  defp rate_limited?(_), do: false

  defp upstream_fields(upstream),
    do:
      Map.reject(%{http_status: upstream.status, upstream_message: upstream.message}, fn {_, v} ->
        is_nil(v)
      end)

  # The service's own words, last and in parentheses.
  defp service_said(%{message: message, status: status})
       when is_binary(message) and message != "" and is_integer(status),
       do: cat([~L"(The service answered ", int(status), ~L": ", literal(message), ~L".)"])

  defp service_said(%{message: message}) when is_binary(message) and message != "",
    do: cat([~L"(The service answered: ", literal(message), ~L".)"])

  defp service_said(%{status: status}) when is_integer(status),
    do: cat([~L"(The service answered ", int(status), ~L".)"])

  defp service_said(_), do: ~L""

  # The principal by handle when at_mcp knows it, else "its principal"
  # (and no "if that's them" clause).
  defp principal_said(state) do
    effects = if is_map(state), do: Map.get(state, :effects)

    case AtMcp.MCP.PrincipalName.handle(effects) do
      {:verified, handle} ->
        name = ident("@" <> handle)

        %{
          handle: handle,
          name: name,
          after_principal: cat([~L" ", name]),
          if_that_is: fn rest -> cat([~L"; if that's ", name, ~L", ", rest]) end
        }

      # Their handle doesn't resolve now (a deactivated account's doesn't):
      # the one at_mcp last verified, said as that.
      {:kept, handle, at} ->
        name = ident("@" <> handle)

        %{
          handle: handle,
          name: name,
          after_principal:
            cat([
              ~L" ",
              name,
              ~L" (its handle when at_mcp last verified it",
              if(is_binary(at), do: cat([~L", ", ident(at)]), else: ~L""),
              ~L"; it doesn't resolve now)"
            ]),
          if_that_is: fn rest -> cat([~L"; if that's ", name, ~L", ", rest]) end
        }

      _ ->
        %{
          handle: nil,
          name: ~L"its principal",
          after_principal: ~L"",
          if_that_is: fn _ -> ~L"" end
        }
    end
  end

  defp put_principal(fields, %{handle: handle}) when is_binary(handle),
    do: Map.put(fields, :principal, handle)

  defp put_principal(fields, _), do: fields

  # Where a principal stops and starts their agents: the town's agents page
  # on Delvetown, which has one; elsewhere said without a place.
  defp agents_page do
    case AtMcp.Network.name() do
      :delve ->
        host = URI.parse(AtMcp.Network.web_origin()).host || "delve.town"
        cat([ident(host), ~L"/agents"])

      _ ->
        ~L"its principal's agents page"
    end
  end

  defp scope_too_narrow?(%{message: message}) when is_binary(message),
    do: String.downcase(message) =~ "bad token scope"

  defp scope_too_narrow?(_), do: false

  defp upstream_detail(%{message: message, status: status})
       when is_binary(message) and message != "" and is_integer(status),
       do:
         cat([~L"the account's service answered ", int(status), ~L": ", literal(message), ~L"."])

  defp upstream_detail(%{message: message}) when is_binary(message) and message != "",
    do: cat([~L"the account's service answered: ", literal(message), ~L"."])

  defp upstream_detail(%{status: status}) when is_integer(status),
    do: cat([~L"the account's service answered ", int(status), ~L"."])

  defp upstream_detail(_), do: ~L"the account's service did not answer."

  @doc """
  A handle or DID as a tool argument names it. Models write handles the way
  people do, `@alice.example`, and neither a handle nor a DID starts with `@`,
  so one leading `@` is dropped; anything else is passed on as given.
  """
  def actor("@" <> actor), do: actor
  def actor(actor), do: actor

  @doc "An optional handle or DID: omit, empty, and whitespace are all absent."
  def optional_actor(actor) when is_binary(actor) do
    case String.trim(actor) do
      "" -> nil
      trimmed -> actor(trimmed)
    end
  end

  def optional_actor(_), do: nil

  @doc "An optional argument: omitted, empty and whitespace-only are all absent (nil)."
  def optional(value), do: if(absent?(value), do: nil, else: value)

  @doc "Several handles or DIDs, each read as `actor/1` reads one."
  def actors(actors), do: actors |> List.wrap() |> Enum.map(&actor/1)

  def get_profile(effects, given) do
    actor =
      case given do
        nil -> AtMcp.Effects.session_did(effects) || AtMcp.Effects.session_handle(effects)
        "" -> AtMcp.Effects.session_did(effects) || AtMcp.Effects.session_handle(effects)
        other -> other
      end

    cond do
      not is_binary(actor) or actor == "" ->
        {:error, "no actor and this identity is not connected"}

      # A DID the caller gave is checked for its form here, nothing sent.
      actor == given and String.starts_with?(actor, "did:") and
          AtMcp.Actors.well_formed(actor) != :ok ->
        AtMcp.Actors.well_formed(actor)

      true ->
        AtMcp.Effects.get_profile(effects, actor)
    end
  end

  @doc """
  The images on the post at `uri`, as `AtMcp.PostImages.result/2` builds them.
  The post is read through the account like any other read; its pictures are
  fetched from the URLs that read returned, outside the account's call.
  """
  def get_post_images(effects, uri, state) do
    case AtMcp.Effects.get_posts(effects, [uri], "uri") do
      {:ok, %{items: [post | _]}} ->
        {:ok, AtMcp.PostImages.result(uri, post), state}

      {:ok, _} ->
        error(
          state,
          "post_not_found",
          cat([
            ~L"error: no post at ",
            ident(uri),
            ~L" could be read. It may be deleted, not indexed yet, or not a post. No image was fetched."
          ]),
          change("uri"),
          %{uri: uri}
        )

      other ->
        respond(other, state)
    end
  end

  def update_profile(effects, args) when is_map(args) do
    updates =
      []
      |> maybe_kw(:display_name, Map.get(args, :display_name) || Map.get(args, "display_name"))
      |> maybe_kw(:description, Map.get(args, :description) || Map.get(args, "description"))

    # Pronouns and a website given empty are removed, so "" is kept for them.
    updates =
      Enum.reduce([:pronouns, :website], updates, fn key, updates ->
        case Map.get(args, key, Map.get(args, Atom.to_string(key))) do
          value when is_binary(value) -> Keyword.put(updates, key, String.trim(value))
          _ -> updates
        end
      end)

    updates =
      case Map.get(args, :links, Map.get(args, "links")) do
        links when is_list(links) ->
          Keyword.put(updates, :links, Enum.map(links, &profile_link/1))

        _ ->
          updates
      end

    updates =
      case Map.get(args, :labels, Map.get(args, "labels")) do
        labels when is_list(labels) -> Keyword.put(updates, :labels, labels)
        _ -> updates
      end

    with {:ok, updates} <- profile_image(updates, :avatar, args),
         {:ok, updates} <- profile_image(updates, :banner, args) do
      if updates == [] do
        {:error,
         "provide display_name, description, avatar, banner, pronouns, website, links and/or labels"}
      else
        AtMcp.Effects.update_profile(effects, updates)
      end
    end
  end

  # One profile link as `AtMcp.Effects.update_profile/2` takes it. Anything
  # that is not `{url, title}` is passed on for it to refuse by name.
  defp profile_link(%{} = link) do
    title = field(link, "title")

    %{
      url: field(link, "url"),
      title: if(is_binary(title) and String.trim(title) != "", do: String.trim(title))
    }
  end

  defp profile_link(other), do: other

  @doc """
  The fields of a list or starter pack write, from tool arguments: the given
  `keys`, leaving out any not given, and an `avatar` read into bytes here, as
  a post's images are, so a bad one refuses the call before anything is sent.
  """
  def list_fields(args, keys) when is_map(args) do
    fields =
      for key <- keys, key != :avatar, Map.has_key?(args, key), into: %{}, do: {key, args[key]}

    if :avatar in keys do
      case Map.get(args, :avatar) do
        image when image in [nil, %{}] ->
          {:ok, fields}

        image ->
          with {:ok, image} <- decode_image(image), do: {:ok, Map.put(fields, :avatar, image)}
      end
    else
      {:ok, fields}
    end
  end

  # An avatar or banner is read here, before anything is sent, like a post's
  # images: a bad one refuses the whole update.
  defp profile_image(updates, key, args) do
    case Map.get(args, key) || Map.get(args, Atom.to_string(key)) do
      image when image in [nil, %{}] ->
        {:ok, updates}

      image ->
        with {:ok, image} <- decode_image(image), do: {:ok, Keyword.put(updates, key, image)}
    end
  end

  def identity_status(effects) do
    starting? = AtMcp.Effects.starting?(effects)

    status = %{
      # Right after start-up, before the first sign-in ends, it says so,
      # with the DID it was set up with, rather than nulls and zeros.
      state: if(starting?, do: "starting", else: "running"),
      logged_in: AtMcp.Effects.logged_in?(effects),
      did:
        AtMcp.Effects.session_did(effects) ||
          if(starting?, do: AtMcp.Effects.expected_did(effects)),
      login_count: AtMcp.Effects.login_count(effects),
      handle: AtMcp.Effects.session_handle(effects),
      # Which network this account acts on, and what its post record allows.
      # Read here rather than written into a tool description, because a
      # description is frozen when the module compiles and this is not.
      network: %{
        name: Atom.to_string(AtMcp.Network.name()),
        label: AtMcp.Network.label(),
        namespace: AtMcp.Network.namespace(),
        post_limits: AtMcp.Network.post_limits()
      }
    }

    case AtMcp.Effects.quota_status(effects) do
      {:error, _} = error ->
        error

      quota ->
        {:ok,
         status
         |> Map.put(:write_quota, quota_view(quota))
         |> standing(effects)
         |> logged_out(effects)
         |> oauth_sign_in()
         |> wake_health()}
    end
  end

  @doc """
  The first view of the account, for `get_account_context`: who it is, who
  its principal is, its notes, its notifications and its groups. Read only:
  nothing is marked read or seen. Each part answers on its own; one that
  can't be read says so, never as nothing.
  """
  def account_context(effects, scope \\ nil) do
    identity =
      case identity_status(effects) do
        {:ok, s} ->
          Map.take(s, [:did, :handle, :logged_in, :can_act, :stopped, :oauth_sign_in, :wake])
          |> Map.put(:network, AtMcp.Network.label())
          # The account's own host, which may not be the network's.
          |> Map.put(:host, AtMcp.Spaces.Host.host(s[:did]))

        {:error, _} ->
          %{status: "unavailable"}
      end

    unread =
      case AtMcp.Effects.get_unread_count(effects) do
        {:ok, %{count: n}} when is_integer(n) -> %{unread: n}
        {:ok, %{"count" => n}} when is_integer(n) -> %{unread: n}
        _ -> %{status: "unavailable"}
      end

    spaces =
      cond do
        AtMcp.Network.spaces() == nil ->
          %{status: "not_here", why: "This network has no Spaces: no notes, groups or invites."}

        true ->
          case AtMcp.Effects.spaces(effects, :account_context, []) do
            {:ok, parts} -> parts
            {:error, f} -> %{status: "unavailable", why: Map.get(f, :message)}
          end
      end

    # A host without Spaces: said once, in place of parts that need one.
    no_host =
      if AtMcp.Spaces.Host.none?(identity[:did]),
        do: %{status: "no_spaces_host", why: AtMcp.Spaces.Host.none_sentence()}

    spaces =
      if no_host,
        do: Map.merge(spaces, %{notes: no_host, groups: no_host}),
        else: spaces

    # A host with Spaces but no OAuth session here (an app-password account
    # with no browser sign-in): said as a line of its own, so the agent sees
    # it, not only the operator's log. The ending sign-in's notice too.
    sign_in =
      cond do
        not is_nil(no_host) or AtMcp.Network.spaces() == nil or not is_binary(identity[:did]) ->
          nil

        is_binary(AtMcp.Spaces.SignIns.notice(identity[:did])) ->
          AtMcp.Spaces.SignIns.notice(identity[:did])

        is_binary(AtMcp.Spaces.Login.widen_notice(identity[:did])) ->
          AtMcp.Spaces.Login.widen_notice(identity[:did])

        AtMcp.Spaces.Login.key?(identity[:did]) ->
          nil

        match?(
          {:ok, %{"held" => false}},
          AtMcp.Spaces.Helper.call("oauth.status", %{did: identity[:did]})
        ) ->
          AtMcp.Spaces.SignIns.needed(identity[:did], identity[:handle])

        true ->
          nil
      end

    next = next_actions(unread, spaces, no_host, scope)
    agent = agent_part(effects)

    {:ok,
     %{
       next: next,
       sign_in: sign_in,
       wake: identity[:wake],
       spaces_host: if(no_host, do: "none"),
       # What this connection's grant lets it do, so the view offers only
       # those calls; a connection without a grant (stdio) may do all.
       can: to_string(scope || :manage),
       tool_header: AtMcp.ToolHeader.status(),
       identity: identity,
       agent: agent,
       notifications: unread,
       principal: principal_now(Map.get(spaces, :principal, spaces_part(spaces)), agent),
       notes: Map.get(spaces, :notes, spaces_part(spaces)),
       invites: Map.get(spaces, :invites, spaces_part(spaces)),
       groups: Map.get(spaces, :groups, spaces_part(spaces)),
       # What the account's servers said this session about routes going
       # away, each still in force (AtMcp.ServerNotices).
       server_notices: AtMcp.ServerNotices.listed(effects)
     }}
  catch
    :exit, _ -> {:error, :not_connected}
  end

  # Whether this agent may act, as its PDS says now (`AtMcp.AgentState`):
  # nil for an account that isn't asked about.
  defp agent_part(effects) do
    case AtMcp.Effects.agent_state(effects) do
      {:ok, answer} ->
        %{
          agent: answer["agent"],
          ok: answer["ok"],
          enforced: answer["enforced"],
          stopped: answer["stopped"],
          principals:
            for(
              %{"did" => did} = p <- List.wrap(answer["principals"]),
              do: %{did: did, pair: p["pair"], standing: p["standing"]}
            ),
          space: answer["space"],
          rotation_keys: answer["rotationKeys"],
          rotation_keys_said: AtMcp.AgentState.rotation_keys_line(answer, own_key(effects)),
          # Why a join its principal confirmed can't complete yet (#770).
          blocked: answer["blocked"],
          blocked_said: AtMcp.AgentState.blocked_line(answer),
          refusals:
            for(
              %{"message" => m} = r <- List.wrap(answer["refusals"]),
              is_binary(m),
              do: %{reason: r["reason"], message: m}
            )
        }

      {:error, %AtMcp.Effects.Failure{message: m}} ->
        %{status: "unavailable", why: m}

      # Any other failure (not signed in, its identity changed) is no
      # answer either: never said as an account that isn't asked about.
      {:error, _} ->
        %{status: "unavailable", why: nil}

      :skip ->
        nil
    end
  end

  # The principal as the PDS said it just now, where at_mcp's own read
  # (kept for a few minutes) still says the account has none: a pair
  # completed since is the PDS's to say.
  @doc false
  def principal_now(%{status: "self"} = held, %{principals: principals}) do
    case Enum.find(principals, &(&1.pair == "complete")) do
      %{did: did} -> %{status: "confirmed", did: did}
      nil -> held
    end
  end

  # And the other way (#600): a principal at_mcp's read still holds as
  # confirmed whose pair the PDS says isn't complete now (its endorsement
  # withdrawn, say) is named but not confirmed.
  def principal_now(%{status: "confirmed", did: did} = held, %{principals: principals})
      when is_list(principals) do
    case Enum.find(principals, &(&1.did == did)) do
      %{pair: pair} when is_binary(pair) and pair != "complete" ->
        Map.put(held, :status, "unconfirmed")

      _ ->
        held
    end
  end

  def principal_now(held, _agent), do: held

  # The account's own login key, as a did:key, for naming it among its PLC
  # rotation keys; nil when it can't be read.
  defp own_key(effects) do
    with file when is_binary(file) <- AtMcp.Effects.key_file(effects),
         {:ok, %{"didKey" => "did:key:" <> _ = k}} <-
           AtMcp.Spaces.Helper.call("key.public", %{keyFile: file}) do
      k
    else
      _ -> nil
    end
  end

  # The calls the first view offers, with their exact arguments, as data:
  # each one a tool this connection's grant reaches (L49), and none that
  # needs a host with Spaces where there is none.
  defp next_actions(unread, spaces, no_host, scope) do
    invites = get_in(spaces, [:invites, :items]) || []
    groups = get_in(spaces, [:groups, :items]) || []

    [
      if(match?(%{unread: n} when n > 0, unread),
        do: %{
          tool: "get_notifications",
          arguments: %{since: "last_read"},
          about: "unread notifications"
        }
      )
    ]
    |> Kernel.++(
      if no_host,
        do: [],
        else:
          for(
            %{did: did} = i <- invites,
            is_binary(did),
            # An invite from a host this account isn't a member on is a
            # request: listed, never offered as the next thing to do.
            i[:request] != true,
            do: %{tool: "accept_group_invite", arguments: %{group: did}, about: i[:handle] || did}
          )
    )
    |> Kernel.++(
      for %{feeds: [feed | _]} = g <- groups,
          is_binary(feed),
          (g[:new_posts] || 0) > 0,
          do: %{
            tool: "get_space_feed",
            arguments: %{space: feed, since: "last_read"},
            about: g[:handle] || g[:did]
          }
    )
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&(is_nil(scope) or AtMcp.Grants.permits_scope?(scope, &1.tool)))
  end

  defp spaces_part(%{status: _} = why), do: why
  defp spaces_part(_), do: %{status: "unavailable"}

  # Logged in here says nothing about whether the server lets the account
  # act: its principal may have stopped it, or the server suspended agents.
  # One cheap read asks the server (the unread count); only those two
  # answers change what is said, so a service that is merely down doesn't
  # read as a stopped account.
  defp standing(%{logged_in: true} = status, effects) do
    case AtMcp.Effects.get_unread_count(effects) do
      {:error, %AtMcp.Effects.Failure{} = f} ->
        cond do
          suspended?(f) ->
            %{status | logged_in: false}
            |> Map.merge(%{
              can_act: false,
              state: "suspended",
              stopped:
                "The server has suspended agents' sign-ins (its agent kill switch): this account can't act until its operators turn agent authorization back on."
            })

          paused?(f) ->
            Map.merge(status, %{
              can_act: false,
              state: "paused",
              stopped:
                "This agent is paused: its principal's account is deactivated. Running, it resumes by itself when that account is reactivated."
            })

          stopped?(f) ->
            %{status | logged_in: false}
            |> Map.merge(%{
              can_act: false,
              state: "stopped",
              stopped:
                "This agent's principal stopped it, revoked its sessions or replaced its key: it can't act until its principal starts it again."
            })

          true ->
            status
        end

      _ ->
        Map.put(status, :can_act, true)
    end
  catch
    :exit, _ -> status
  end

  # Logged out: no read can ask the server, but the account's own last
  # sign-in may have been refused for the account itself (Effects keeps why
  # until it next signs in), and that is said, as when logged in.
  defp standing(%{logged_in: false} = status, effects) do
    case AtMcp.Effects.stopped(effects) do
      detail when detail in ["key_refused", "AgentStopped", "agent_stopped", :agent_stopped] ->
        stop = AtMcp.Effects.stopped_by(effects)

        Map.merge(status, %{
          can_act: false,
          state: "stopped",
          stopped: AtMcp.StopSaid.sentence(stop)
        })
        |> then(fn s ->
          if stop, do: Map.merge(s, %{stopper: stop.stopper, stopped_at: stop.at}), else: s
        end)

      "AgentPaused" ->
        Map.merge(status, %{
          can_act: false,
          state: "paused",
          stopped:
            "This agent is paused: its principal's account is deactivated. Running, it resumes by itself when that account is reactivated."
        })

      detail
      when detail in ~w(AccountDeactivated AccountTakedown RepoDeactivated RepoTakendown) ->
        Map.merge(status, %{
          can_act: false,
          state: "stopped",
          stopped:
            "Its PDS refuses to sign it in (" <>
              detail <> "): the account is deactivated or taken down."
        })

      _ ->
        status
    end
  catch
    :exit, _ -> status
  end

  defp standing(status, _effects), do: status

  # Said plainly when the account is logged out, beside logged_in: false.
  defp logged_out(%{stopped: _} = status), do: status

  # Its first sign-in since at_mcp started is still running (a refresh can
  # take as long as the Spaces helper's call): not logged out, and not said
  # so, which an agent or a probe would read as a lost session.
  defp logged_out(%{state: "starting", logged_in: false} = status),
    do:
      Map.put(
        status,
        :starting,
        "This account is still signing in for the first time since at_mcp started. It isn't logged out: calls that need it work once that sign-in succeeds, and one made before then says the account is starting, with nothing done."
      )

  defp logged_out(%{logged_in: false} = status),
    do:
      Map.put(
        status,
        :logged_out,
        "This account is logged out. The next call that needs it logs it in again; if that fails, its operator checks it with at_mcp-accounts status."
      )

  defp logged_out(status), do: status

  defp logged_out(%{stopped: _} = status, _effects), do: status

  defp logged_out(%{logged_in: false} = status, effects) do
    case key_sign_in_blocked(effects) do
      nil ->
        logged_out(status)

      reason ->
        Map.put(status, :logged_out, AtMcp.Spaces.SignIns.helper_down(reason))
    end
  end

  defp logged_out(status, _effects), do: status

  # An account that signs in with its login key alone does so through the
  # Spaces helper; when the helper can't run, nothing else can use the key.
  defp key_sign_in_blocked(effects) do
    with true <- AtMcp.Effects.signs_in_with_key?(effects),
         {:error, reason} <- AtMcp.Spaces.Helper.can_sign_in() do
      AtMcp.Spaces.Helper.why(reason)
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  # When the account's browser sign-in (`at_mcp-accounts login`) ends, for
  # an account with no login key: shown so it never lapses unseen.
  defp oauth_sign_in(%{did: did} = status) when is_binary(did) do
    case AtMcp.Spaces.SignIns.status(did) do
      nil -> status
      sign_in -> Map.put(status, :oauth_sign_in, sign_in)
    end
  end

  defp oauth_sign_in(status), do: status

  # When the account's wake command keeps running past its window
  # (AtMcp.Wake.health/1): said where the agent and its operator look.
  defp wake_health(%{did: did} = status) when is_binary(did) do
    case AtMcp.Wake.health(did) do
      nil -> status
      sentence -> Map.put(status, :wake, sentence)
    end
  end

  defp wake_health(status), do: status

  # The tool surface reports one time format. `AtMcp.WriteQuota` keeps unix
  # seconds for embedding hosts and its own ledger.
  # The ledger keeps unix seconds; an agent reads a time.
  defp quota_view(quota) do
    {unix, quota} = Map.pop!(quota, :resets_at_unix)
    Map.put(quota, :resets_at, iso8601(unix))
  end

  defp iso8601(nil), do: nil

  defp iso8601(seconds) when is_integer(seconds),
    do: seconds |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp unreadable_cause(:not_found),
    do:
      {~L"the service has no record there (RecordNotFound); it was deleted, taken down, never existed, or is not indexed yet (records on another server are read through the AppView)",
       %{cause: "not_found"}}

  defp unreadable_cause(:unusable_answer),
    do: {~L"the service answered without the record's CID", %{cause: "unusable_answer"}}

  defp unreadable_cause({:refused, nil, nil}),
    do:
      {~L"the service refused to read it and said nothing more; it may be deleted, not indexed yet, or not what the URI names",
       %{cause: "refused"}}

  defp unreadable_cause({:refused, name, message}) do
    {cat([
       ~L"the service refused to read it (",
       join([ident(name), literal(message)], :colon),
       ~L")"
     ]), Map.reject(%{cause: "refused", service_error: name}, fn {_, v} -> is_nil(v) end)}
  end

  # Every error ends with one sentence saying what the agent can do about it,
  # and says the same in `retry` (with `retry_after` or `argument` where it
  # names one), so an agent reading either half of the result can act:
  #
  #   * `now`: trying again now is safe and may succeed;
  #   * `after`: try again later, after `retry_after` when the write quota gave
  #     a time, otherwise after the wait the sentence states;
  #   * `change_argument`: change the arguments and try again, the one named
  #     in `argument` when one caused the error;
  #   * `check_first`: a write's outcome is unknown, so read before retrying;
  #   * `no`: trying again will not help;
  #   * `unknown`: AtMcp did not recognize the failure.
  #
  # The structured result carries the whole text as `message` too: some hosts
  # give the model only the structured half.
  #
  # `message` is a piece; `to_text/1` takes nothing else.
  # The stops a refused start names, each with who placed it, when and
  # what kind of stopper it is (`AtMcp.Spaces.stop_views/3`).
  defp put_stopped_by(fields, %AtMcp.Effects.Failure{said: %{"stoppedBy" => [_ | _] = stops}}),
    do:
      Map.put(
        fields,
        :stopped_by,
        for(s <- stops, do: Map.new(s, fn {k, v} -> {to_string(k), v} end))
      )

  defp put_stopped_by(fields, _refusal), do: fields

  defp error(state, code, message, %{retry: _} = advice, details \\ %{}) do
    text = to_text(cat([message, ~L" ", advice.sentence]))

    structured =
      %{code: code, message: text, retry: advice.retry}
      |> Map.merge(advice.fields)
      |> Map.merge(details)

    {:ok, Map.put(ExMCP.Server.DSL.Result.error(text), :structuredContent, structured), state}
  end

  @doc false
  # The advice for a refusal made outside this module (`AtMcp.MCP.Input`), as
  # the sentence's text and the structured fields to merge.
  def advice_for({:change, argument}) do
    advice =
      if argument,
        do: change(argument),
        else: change_any(~L"Change the arguments and try again.")

    {to_text(advice.sentence), Map.put(advice.fields, :retry, advice.retry)}
  end

  def advice_for(:check_first) do
    advice = check_first()
    {to_text(advice.sentence), %{retry: advice.retry}}
  end

  defp advice({:soon, sentence}), do: %{retry: "after", sentence: sentence, fields: %{}}
  defp advice({:stop, sentence}), do: stop(sentence)
  defp advice({:check_first, sentence}), do: check_first(sentence)
  defp advice({:change, argument}), do: change(argument)
  defp advice({:change, argument, sentence}), do: change(argument, sentence)
  defp advice({:change_any, sentence}), do: change_any(sentence)

  defp now(sentence \\ ~L"Trying again now is safe and may succeed."),
    do: %{retry: "now", sentence: sentence, fields: %{}}

  # A wait AtMcp chose, with no time the service gave: the sentence says
  # roughly how long, and no `retry_after` is given, since none is known.
  defp wait(seconds) do
    how_long = if seconds >= 60, do: ~L"about a minute", else: ~L"about half a minute"
    %{retry: "after", sentence: cat([~L"Wait ", how_long, ~L", then try again."]), fields: %{}}
  end

  defp later(at),
    do: %{
      retry: "after",
      sentence: cat([~L"Try again after ", time(at), ~L"."]),
      fields: %{retry_after: at}
    }

  defp change(argument),
    do: change(argument, cat([~L"Change ", ident(argument), ~L" and try again."]))

  defp change(argument, sentence),
    do: %{retry: "change_argument", sentence: sentence, fields: %{argument: argument}}

  # An argument should change, and no one argument can be named.
  defp change_any(sentence), do: %{retry: "change_argument", sentence: sentence, fields: %{}}

  defp check_first(
         sentence \\ ~L"Don't retry until you have read the account's records: the write may have happened."
       ),
       do: %{retry: "check_first", sentence: sentence, fields: %{}}

  defp stop(sentence \\ ~L"Trying again will not help."),
    do: %{retry: "no", sentence: sentence, fields: %{}}

  defp deadline_seconds, do: div(AtMcp.Effects.call_deadline() + 999, 1000)

  # What left a write's outcome unknown, as far as AtMcp knows it.
  defp unknown_cause(:call_deadline_exceeded),
    do:
      cat([
        ~L"the write was sent and no answer came within ",
        int(deadline_seconds()),
        ~L" seconds."
      ])

  defp unknown_cause(:account_runtime_stopped),
    do: ~L"the account's runtime stopped after the write was sent."

  defp unknown_cause(%AtMcp.Effects.Failure{} = failure),
    do: cat([upstream_detail(failure), ~L" The answer doesn't say whether the write was saved."])

  defp unknown_cause(_reason), do: ~L"the answer to the write was lost."

  defp maybe_kw(kw, _key, nil), do: kw
  defp maybe_kw(kw, key, value), do: Keyword.put(kw, key, value)

  # Backends own page limits and summaries. Keep their complete values here:
  # slicing serialized JSON loses records, continuation cursors, and valid syntax.
  defp encode(value) when is_binary(value), do: value

  defp encode(value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, json} -> structured(json)
      _ -> inspect(value, pretty: false, limit: 30)
    end
  end

  defp encode(value), do: inspect(value, limit: 30)

  # `encode/1` puts the summary in both halves of a result: the JSON text, and
  # the structured content a client validates against the tool's output
  # schema. `respond/3` swaps the text for `AtMcp.Reading`'s text of the same
  # summary, and `AtMcp.MCP.Output.shape/3` then removes the structured content
  # from a read unless the caller asked for json. Only an object can be
  # structured content.
  defp structured(json) do
    case Jason.decode(json) do
      {:ok, data} when is_map(data) ->
        %{content: [%{type: "text", text: json}], structuredContent: data}

      _ ->
        json
    end
  end

  @doc """
  Read the optional halves of a post out of tool arguments.

  Image bytes arrive base64-encoded because JSON has no other way to carry
  them; this is where they stop being text. A string that is not base64 is
  refused here, before the write quota is charged and before anything is sent.
  """
  def post_options(args) when is_map(args) do
    with {:ok, images} <- decode_images(Map.get(args, :images)),
         {:ok, link} <- decode_link(Map.get(args, :link)) do
      {:ok,
       Enum.reject(
         [
           langs: Map.get(args, :langs),
           quote: Map.get(args, :quote),
           images: images,
           quotes: Map.get(args, :quotes),
           labels: Map.get(args, :labels),
           link: link
         ],
         fn {_key, value} -> absent?(value) end
       ) ++ reply_rule(Map.get(args, :reply_rule))}
    end
  end

  # `[]` is a rule: nobody may reply. Only an omitted rule is absent.
  defp reply_rule(nil), do: []
  defp reply_rule(rule), do: [reply_rule: rule]

  # A link card's fields as given, and its thumbnail's bytes. Whether the url
  # is one is `AtMcp.Interactions.link/1`'s to say.
  defp decode_link(link) when link in [nil, %{}], do: {:ok, nil}

  defp decode_link(link) when is_map(link) do
    thumb =
      case AtMcp.Response.fetch(link, "thumb") do
        {:ok, image} when image not in [nil, %{}] -> decode_image(image)
        _ -> {:ok, nil}
      end

    with {:ok, thumb} <- thumb do
      {:ok,
       %{
         url: field(link, "url"),
         title: field(link, "title"),
         description: field(link, "description"),
         thumb: thumb
       }}
    end
  end

  defp decode_link(other), do: {:ok, other}

  defp field(map, key) do
    case AtMcp.Response.fetch(map, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  # An optional field a caller filled in with nothing is a field it did not fill
  # in. Models routinely send `""` and `[]` for options they are not using, and
  # an empty string is not an AT URI: treating only `nil` as absent lets
  # `quote: ""` reach the record builder, and the service refuses the whole post.
  defp absent?(nil), do: true
  defp absent?(""), do: true
  defp absent?([]), do: true
  defp absent?(value) when is_binary(value), do: String.trim(value) == ""
  defp absent?(_), do: false

  defp decode_images(nil), do: {:ok, nil}
  defp decode_images([]), do: {:ok, nil}

  defp decode_images(images) when is_list(images) do
    Enum.reduce_while(images, {:ok, []}, fn image, {:ok, acc} ->
      with {:ok, alt} <- string_field(image, "alt"),
           {:ok, image} <- decode_image(image) do
        {:cont, {:ok, acc ++ [Map.put(image, :alt, alt)]}}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :invalid_image}}
      end
    end)
  end

  defp decode_images(_other), do: {:error, :invalid_image}

  # One image's bytes: base64 `data`, or a `path` the server reads itself
  # (`AtMcp.MediaFile`), never both. Either way they leave here as bytes.
  defp decode_image(image) do
    with {:ok, mime_type} <- mime_type(image),
         {:ok, data} <- image_bytes(string_field(image, "data"), string_field(image, "path")) do
      {:ok, %{data: data, mime_type: mime_type}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_image}
    end
  end

  # `mime_type`, or `mimeType` as the AT Protocol blob names it. Both is fine
  # when they agree; two different types is not a choice to make for the caller.
  defp mime_type(image) do
    case {string_field(image, "mime_type"), string_field(image, "mimeType")} do
      {{:ok, a}, {:ok, b}} when a != b -> :error
      {{:ok, a}, _} -> {:ok, a}
      {:error, other} -> other
    end
  end

  defp image_bytes({:ok, encoded}, :error), do: Base.decode64(encoded)
  defp image_bytes(:error, {:ok, path}), do: AtMcp.MediaFile.read(path)
  defp image_bytes(_data, _path), do: :error

  defp string_field(map, key) when is_map(map) do
    case AtMcp.Response.fetch(map, key) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp string_field(_map, _key), do: :error

  def format_reason(reason) when is_binary(reason), do: reason
  def format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)

  def format_reason([%{__struct__: Peri.Error} | _] = errors),
    do: Enum.map_join(errors, "; ", &format_reason/1)

  def format_reason(%{__struct__: Peri.Error, path: path, message: message}) when is_list(path),
    do: "invalid " <> Enum.map_join(path, ".", &to_string/1) <> ": " <> message

  def format_reason(%{__struct__: Peri.Error, message: message}), do: message
  def format_reason(reason), do: inspect(reason, limit: 20)

  # The PDS's agent kill switch (AgentAuthorizationOff, 401).
  defp suspended?(%AtMcp.Effects.Failure{detail: detail, message: message}) do
    detail == "AgentAuthorizationOff" or
      (is_binary(message) and String.contains?(message, "Agent authorization is off"))
  end

  # The PDS pauses a deactivated principal's agents (401 AgentPaused, from a
  # call or the key sign-in): nothing is revoked.
  defp paused?(%AtMcp.Effects.Failure{detail: detail, message: message}) do
    detail == "AgentPaused" or
      (is_binary(message) and String.contains?(message, "This agent is paused"))
  end

  # The account's own way in refused: its login key, or the account
  # deactivated or taken down.
  @stopped ~w(key_refused AgentStopped AccountDeactivated AccountTakedown RepoDeactivated RepoTakendown)

  # Only the account's own way in says it is stopped: a group host's answer
  # never does, whatever it names (its AgentStopped would put a stranger's
  # word for who stopped the agent in front of the model).
  defp stopped?(%AtMcp.Effects.Failure{service: :group_host}), do: false

  defp stopped?(%AtMcp.Effects.Failure{detail: detail, message: message} = failure) do
    detail in @stopped or AtMcp.StopSaid.stopped?(failure) or
      (is_binary(message) and String.contains?(message, "refused this account's login key"))
  end
end
