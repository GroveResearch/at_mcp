defmodule AtMcp.AgentState do
  @moduledoc """
  Whether this agent may act now, as its own PDS computes it: the agent
  model's one check (delvetown-atproto `docs/agent-model.md`), read with
  `town.delve.agent.getAgentState`.

  The truth is PLC and repos, and the PDS reads them when the agent acts.
  AtMcp keeps no copy of it. It asks before it writes and holds the answer
  in memory only, for `ttl_ms/0` (45 seconds by default), so a burst of
  writes asks once. Only an answer that says `ok` is held: a refusal is
  asked again at the next write, so an endorsement shows as soon as the
  PDS sees it. A write the PDS then refuses for an agent reason drops the
  answer (`agent_refusal?/1`), so the next write asks again.

  **Who is asked about.** An account that signs in with its login key on a
  network with town agents. Only such an account can sign the `keyProof`.
  A person signs in with a login key too: the PDS answers `agent: false`
  for an account the one check isn't about, and its writes go through as
  anyone's. An account signed in some other way (a person's browser
  sign-in, an app password) is not checked here. The PDS still enforces
  the check on it.

  **The proof.** Each ask carries a fresh `keyProof`: a JWT the login key
  signs (`typ` `agent-key-proof+jwt`, ES256), with `iss` and `sub` the
  account, `aud` the PDS's DID, `lxm` the method, `iat` and a unique `jti`.
  The PDS takes it once, within 5 minutes.

  **What is gated.** Every write tool (`AtMcp.Effects`' `take_and_write`).
  The housekeeping at_mcp does for an agent by itself (its profile's
  Automation label, its inbox's reader set, carrying its records into its
  own space) isn't asked about here: the PDS refuses it as it refuses any
  write of an agent that may not act. Nor is an account that can't sign in
  (a stopped agent's sessions are refused): it gets its sign-in's refusal,
  and writes nothing either way.

  **Never a guess, never early.** `may_write/1` lets a write through when
  the answer says `ok`, or `agent: false`. With `ok` false it refuses and
  says the PDS's own `refusals[].message`, once the PDS enforces the one
  check (its describeServer's `town.delve.agentPolicy.enforced: true`,
  kept in the answer as `"enforced"`). Until then the PDS only reports the
  conditions (observe mode), and so does at_mcp: only a stop, which is real
  today, refuses the write. When the PDS can't be asked, or its answer can't be
  read, the write is refused as well (`ask/3`), with nothing sent.
  """

  alias AtMcp.Effects.Failure

  @ttl_ms 45_000

  # The refusals the one check names (getAgentState's `refusal.reason`).
  # A write refused with one of these says the held answer is out of date.
  @reasons ~w(AgentStopped AgentIdentityUnreadable AgentNoPrincipal AgentPairIncomplete
              AgentPrincipalNotInGoodStanding AgentForeignRotationKey AgentSpaceUnavailable)

  @doc "How long an answer is held, in milliseconds (`:agent_state_ttl_ms`)."
  def ttl_ms, do: Application.get_env(:at_mcp, :agent_state_ttl_ms, @ttl_ms)

  @doc """
  The method's NSID on this network, or nil where the network has no town
  agents (nothing is asked there).
  """
  def method do
    case AtMcp.Network.spaces() do
      %{agent: agent} when is_binary(agent) -> agent <> ".getAgentState"
      _ -> nil
    end
  end

  @doc """
  Whether an account with these credentials is asked about before it writes:
  it signs in with a login key, on a network with town agents.
  """
  def checked?(%{key_file: key_file}) when is_binary(key_file) and key_file != "",
    do: method() != nil

  def checked?(_credentials), do: false

  @doc """
  Asks the PDS at `base` for the agent `did`'s state, with a proof signed by
  `key_file`. Answers `{:ok, answer}` (the decoded body, `ok` true or false)
  or `{:error, failure}`; either way nothing was written.

  `deps`: `:helper` (the Spaces helper's call, which signs the proof),
  `:get_json` (a GET answering decoded JSON or `{:error, {:http, status,
  body}}`), and `:pds_did` (the PDS's DID, or an error).
  """
  def ask(%{did: did, base: base, key_file: key_file}, pds_did, deps \\ %{}) do
    helper = Map.get(deps, :helper, &AtMcp.Spaces.Helper.call/2)
    get_json = Map.get(deps, :get_json, &AtMcp.Join.get_json/1)
    method = method()

    with {:ok, aud} <- pds_did_of(pds_did),
         {:ok, proof} <- prove(helper, key_file, did, aud, method) do
      query = URI.encode_query(%{"did" => did, "keyProof" => proof})
      # The account's service URL may end in /xrpc already.
      root = base |> String.trim_trailing("/") |> String.trim_trailing("/xrpc")
      url = root <> "/xrpc/" <> method <> "?" <> query

      case get_json.(url) do
        {:ok, %{"ok" => ok, "did" => ^did} = answer} when is_boolean(ok) ->
          {:ok, with_policy(answer, root, get_json)}

        {:ok, _other} ->
          {:error, unreadable()}

        # A 200 whose body isn't JSON (an HTML page): unreadable, and none of
        # the body is said.
        {:error, %Jason.DecodeError{}} ->
          {:error, unreadable()}

        {:error, {:http, status, %{} = body}} ->
          {:error, refused(status, body)}

        {:error, {:http, status}} ->
          {:error, refused(status, %{})}

        {:error, reason} ->
          {:error, unasked(inspect(reason, limit: 5, printable_limit: 100))}
      end
    end
  end

  # Whether the PDS refuses on the one check's conditions yet, or only
  # reports them (observe mode): its describeServer's
  # `town.delve.agentPolicy.enforced`, read only for an agent it says may
  # not act. Kept in the answer as `"enforced"`. Anything but an explicit
  # true (no policy published, an older release, describeServer unread) is
  # not enforced: at_mcp doesn't refuse before its PDS does.
  defp with_policy(%{"ok" => false, "agent" => true} = answer, root, get_json) do
    enforced =
      case get_json.(root <> "/xrpc/com.atproto.server.describeServer") do
        {:ok, %{"town.delve" => %{"agentPolicy" => %{"enforced" => true}}}} -> true
        _ -> false
      end

    Map.put(answer, "enforced", enforced)
  end

  defp with_policy(answer, _root, _get_json), do: answer

  defp unreadable,
    do:
      Failure.new(:unreadable,
        detail: :agent_state_unreadable,
        message:
          "Nothing was written: the PDS's answer to whether this account may act couldn't be read. Report this; trying again won't change it."
      )

  defp pds_did_of({:ok, "did:" <> _ = did}), do: {:ok, did}
  defp pds_did_of({:error, %Failure{} = f}), do: {:error, unasked(f.message || "its DID")}
  defp pds_did_of(_), do: {:error, unasked("the PDS did not say its DID")}

  defp prove(helper, key_file, did, aud, method) do
    case helper.("key.prove", %{keyFile: key_file, iss: did, sub: did, aud: aud, lxm: method}) do
      {:ok, %{"proof" => proof}} when is_binary(proof) ->
        {:ok, proof}

      {:error, %Failure{message: m}} ->
        {:error, unasked("the login key didn't sign the proof: #{m}")}

      other ->
        {:error, unasked("the login key didn't sign the proof: #{inspect(other, limit: 5)}")}
    end
  end

  # The PDS answered, but not with a state: it refused the proof, or doesn't
  # serve the method. Nothing was asked that could let a write through.
  defp refused(_status, %{"error" => "MethodNotImplemented"}) do
    Failure.new(:refused,
      detail: :agent_state_not_served,
      message:
        "Nothing was written: this account's PDS doesn't answer whether it may act (town.delve.agent.getAgentState), and at_mcp writes nothing for an account that signs in with a login key without that answer."
    )
  end

  defp refused(status, %{"error" => error} = body) when is_binary(error) do
    Failure.new(if(status == 429, do: :indeterminate, else: :refused),
      status: status,
      detail: error,
      message:
        "Nothing was written: the PDS refused to say whether this account may act (#{error}#{said(body)})."
    )
  end

  defp refused(status, _body),
    do: unasked("the PDS answered HTTP #{status}") |> Map.put(:status, status)

  defp said(%{"message" => m}) when is_binary(m) and m != "", do: ": " <> m
  defp said(_), do: ""

  @doc "The failure for a backend that can't ask: nothing is written."
  def not_asked, do: unasked("this backend can't ask it")

  defp unasked(why) do
    Failure.new(:indeterminate,
      detail: :agent_state_unavailable,
      message:
        "Nothing was written: at_mcp couldn't ask the PDS whether this account may act (#{why}). An account that signs in with a login key writes nothing without that answer, whether it is an agent or a person; try again shortly."
    )
  end

  @doc """
  `:ok` when `answer` says the agent may act; otherwise a refusal that says
  the PDS's own reasons (`refusals[].message`), first one first.
  """
  def may_write(answer) when is_map(answer) do
    # A stop is real today, whatever else the answer says (a stopped account
    # the PDS marks `agent: false`, say, as it does before reading the
    # identity): it always refuses.
    if stopped?(answer), do: refuse(answer), else: may_write_unstopped(answer)
  end

  defp may_write_unstopped(%{"ok" => true}), do: :ok

  # Not an agent (a person, a principal, who signs in with a login key too):
  # the one check isn't this account's, and its PDS decides as for anyone.
  defp may_write_unstopped(%{"agent" => false}), do: :ok

  # An agent its PDS reports may not act, while the PDS only reports the one
  # check (observe mode: `"enforced"` isn't true): a stop is real today and
  # blocks; the other conditions are said (get_account_context) but left to
  # the PDS, which doesn't refuse on them yet.
  defp may_write_unstopped(%{"agent" => true} = answer),
    do: if(enforced?(answer), do: refuse(answer), else: :ok)

  defp may_write_unstopped(answer), do: refuse(answer)

  @doc "Whether the PDS enforces the one check's conditions (`\"enforced\"` in the answer)."
  def enforced?(answer), do: answer["enforced"] == true

  @doc "Whether the answer says the agent is stopped."
  def stopped?(answer),
    do:
      answer["stopped"] == true or
        Enum.any?(List.wrap(answer["refusals"]), &match?(%{"reason" => "AgentStopped"}, &1))

  defp refuse(answer) do
    refusals = for %{"message" => m} = r <- List.wrap(answer["refusals"]), is_binary(m), do: r

    {reason, text} =
      case refusals do
        [] ->
          {"AgentNotOk", "Its host says it may not act now, and gave no reason."}

        [first | _] ->
          {first["reason"],
           "Its host says: " <> Enum.map_join(refusals, " ", &sentence(&1["message"]))}
      end

    {:error,
     Failure.new(:refused,
       detail: reason,
       said: Map.take(answer, ["stop"]) |> Map.get("stop"),
       message: "Nothing was written. " <> text
     )}
  end

  @doc "`m` trimmed, ending with a full stop unless it ends a sentence already."
  def sentence(m) do
    m = String.trim(m)
    if String.ends_with?(m, [".", "!", "?"]), do: m, else: m <> "."
  end

  @doc "Whether the answer lets writes through, so it may be held (`may_write/1`)."
  def lets_write?(answer), do: may_write(answer) == :ok

  @doc """
  Whether a refused write's reason is one of the one check's, so the held
  answer may be out of date.
  """
  def agent_refusal?(%Failure{detail: d}) when is_binary(d),
    do: d in @reasons or d == "key_refused"

  def agent_refusal?(_), do: false

  @doc """
  Why a join its principal has confirmed can't complete yet, in plain
  words, from the answer's `blocked` (shown only to the agent itself and
  its principal, #770); nil without one.
  """
  def blocked_line(%{"blocked" => blocked}) when is_binary(blocked),
    do:
      "Its principal has endorsed it, but its join can't complete yet: " <>
        AtMcp.Join.blocked_said(blocked) <>
        " Its PDS lets it in by itself once that changes, before the wait lapses."

  def blocked_line(_answer), do: nil

  @doc """
  What `get_account_context` says of the account's PLC rotation keys, from
  an answer and the account's own login key (its did:key, or nil): nil
  unless they keep it from being a complete agent.
  """
  def rotation_keys_line(answer, own_key \\ nil)

  def rotation_keys_line(%{"rotationKeys" => "foreign"} = answer, own_key) do
    foreign = for k <- List.wrap(answer["foreignRotationKeys"]), is_binary(k), do: k

    if is_binary(own_key) and own_key in foreign do
      "This account isn't a complete agent yet: its own login key (#{own_key}) is one of its PLC rotation keys, so it could change its identity without its host. It becomes a complete agent once that key is removed from its PLC rotation keys."
    else
      named = if foreign == [], do: "", else: " (#{Enum.join(foreign, ", ")})"

      "This account isn't a complete agent yet: its PLC rotation keys include keys its host doesn't hold#{named}, so its identity could change without its host. It becomes a complete agent once they are removed from its PLC rotation keys."
    end
  end

  def rotation_keys_line(%{"rotationKeys" => "unknown"}, _own_key),
    do:
      "Whether this account's PLC rotation keys are only its host's couldn't be read just now; until they can, it can't act."

  def rotation_keys_line(_answer, _own_key), do: nil
end
