defmodule AtMcp.Join do
  @moduledoc """
  A new agent joining Delvetown: the agent model's one join (delvetown-atproto
  `docs/agent-model.md`, "Joining is writing the two halves").
  `at_mcp-accounts setup NAME --principal HANDLE`.

  **Signing up.** The login key is made on this installation and never leaves
  it. The PDS's unauthenticated `town.delve.agent.requestAgent` takes the
  handle, the key's did:key, a `loginKeyProof` the key signed (`iss` the
  did:key, `sub` the lowercased handle, `aud` the PDS's DID, `lxm` the
  method, `principal` the principal's DID; at most 5 minutes old and good
  once), the key's signature over the exact bytes of the PDS's agent terms
  (`GET /tos`) and the principal. It makes the account at once, switched
  off until its principal agrees. The same key and handle again
  answer the same account, so a lost answer is retried with the key kept
  for it.

  **Waiting.** The principal agrees by writing their half of the pair, a
  `link.ident.endorsement` naming the agent, from Delvetown's web, their
  at_mcp's `endorse_agent` or any atproto software, and accepting the join
  with the agent's key code (`acceptRequest`; `endorse_agent`'s
  `key_code`). Nothing about the wait is kept here: the PDS is asked
  (`AtMcp.AgentState`), and the agent's next key sign-in, or its next ask,
  finds it let in. A wait nobody answers lapses after 7 days, and the PDS
  deletes the account.

  **With a Town invite.** `setup NAME --code CODE` names no principal: the
  same `requestAgent` takes the invite (`code`) and a proof bound to it
  (`codeHash`) in the principal's place. The PDS spends the invite and makes
  the account active at once, and it has no principal until it names one
  (`name_principal`). The invite is never kept, logged or said back.

  Everything outside (the helper, HTTP) comes in through `deps`, so the flow
  is tested without a network.
  """

  alias AtMcp.Effects.Failure

  @doc """
  Signs the agent up at `service`: `opts` has `:handle` (full, lowercased),
  `:principal` (handle or DID) or `:code` (a Town invite, with no
  principal), `:note` (or nil) and `:key_file` (made if
  it isn't there; kept if it is, so a retry asks with the same key).

  Answers `%{did, handle, principal, login_key, fingerprint, status,
  expires_at}` (`principal`: the DID, or nil; `fingerprint`: the key code over the
  DID the PDS answered and `login_key`, as `AtMcp.Pairing.join_code/2`), or
  a `Failure` whose `detail` names the refusal and whose message says what
  would change it.

  `deps`: `:helper` (the Spaces helper's call), `:get_json` (a GET answering
  decoded JSON or `{:error, {:http, status}}`) and `:post_json` (a POST
  answering decoded JSON or `{:error, {:http, status, body}}`).
  """
  def signup(service, opts, deps) do
    base = base(service)
    post = Map.get(deps, :post_json, &post_json/2)

    with {:ok, names} <- names(),
         :ok <- note_valid(opts[:note]),
         {:ok, pds_did} <- signup_did(base, deps),
         {:ok, principal} <- answers_for(opts, base, deps),
         {:ok, did_key} <- key(opts.key_file, deps),
         {:ok, tos} <- terms(opts.key_file, base, deps),
         method = names.agent <> ".requestAgent",
         {:ok, %{"proof" => proof}} when is_binary(proof) <-
           deps.helper.(
             "key.prove",
             %{
               keyFile: opts.key_file,
               iss: did_key,
               sub: String.downcase(opts.handle),
               aud: pds_did,
               lxm: method
             }
             |> put_present(:principal, principal)
             |> put_present(:codeHash, opts[:code] && code_hash(opts[:code]))
           ) do
      body =
        %{
          "handle" => String.downcase(opts.handle),
          "loginKey" => did_key,
          "loginKeyProof" => proof
        }
        |> put_present("principal", principal)
        |> put_present("code", opts[:code])
        |> put_present("tosSignature", tos && tos["tosSignature"])
        # A few words for the principal, which the PDS copies into the join
        # request it writes; not bound by the proof, as a request's note isn't.
        |> put_present("note", opts[:note])

      case post.(base <> "/xrpc/" <> method, body) do
        # The same key, handle and principal again, for an account whose
        # wait lapsed: the PDS is deleting it. A new key starts over.
        {:ok, %{"did" => "did:" <> _, "status" => "lapsed"}} ->
          {:error,
           Failure.new(:refused,
             detail: :join_lapsed,
             message:
               "Nothing was made: this key's earlier signup lapsed (its principal didn't endorse it within 7 days), and the PDS is deleting that account. Run at_mcp-accounts setup #{name(opts)} --cancel, which moves its key (#{opts.key_file}) aside, then setup again: a new key is made. The handle may stay taken until the old account is gone; choose another meanwhile."
           )}

        {:ok, %{"did" => "did:" <> _ = did} = answer} ->
          {:ok,
           %{
             did: did,
             handle: String.downcase(opts.handle),
             principal: principal,
             login_key: did_key,
             fingerprint: AtMcp.Pairing.join_code(did, did_key),
             status: answer["status"] || "pendingApproval",
             expires_at: answer["expiresAt"],
             tos_hash: tos && tos["tosHash"]
           }}

        {:ok, _} ->
          {:error,
           Failure.new(:indeterminate,
             detail: :unreadable_answer,
             message:
               "The PDS's answer named no account, so it isn't known whether one was made. Run the same setup command again: it asks with the same key, and the PDS answers the same account."
           )}

        {:error, reason} ->
          {:error, signup_refusal(reason, opts)}
      end
    else
      {:ok, _} ->
        {:error,
         Failure.new(:indeterminate,
           message: "The Spaces helper's answer wasn't a proof; nothing was sent."
         )}

      error ->
        error
    end
  end

  @doc """
  Whether the agent `did`, signed up at `service` with `key_file`, may act
  now, as its PDS says (`AtMcp.AgentState.ask/3`, by keyProof with no
  session): what `setup NAME --resume` asks. The ask itself
  lets in a waiting agent whose principal has endorsed it.
  """
  def state(service, did, key_file, deps) do
    base = base(service)
    AtMcp.AgentState.ask(%{did: did, base: base, key_file: key_file}, pds_did(base, deps), deps)
  end

  @doc """
  A key sign-in its PDS refused as a join still waiting
  (`pending_approval`), said as what it is: the agent's own getAgentState
  (by keyProof, which a pending account still answers) is asked once, and
  a join its principal has endorsed that can't complete says so and why
  (`blocked`, #601). Anything else, the result as it came.
  """
  def pending_said(result, opts, deps \\ nil)

  def pending_said(
        {:error, {:authentication_failed, %Failure{detail: "pending_approval"} = f}} = result,
        opts,
        deps
      ) do
    did = opts[:expected_did]
    service = opts[:service]
    key_file = opts[:key_file]

    with true <- is_binary(did) and is_binary(service) and is_binary(key_file),
         deps =
           deps ||
             %{helper: &AtMcp.Spaces.Helper.call/2, get_json: &get_json/1},
         {:ok, answer} <- state(service, did, key_file, deps),
         line when is_binary(line) <- AtMcp.AgentState.blocked_line(answer) do
      {:error, {:authentication_failed, %{f | message: line}}}
    else
      _ -> result
    end
  rescue
    _ -> result
  catch
    :exit, _ -> result
  end

  def pending_said(result, _opts, _deps), do: result

  @doc """
  Why a join its principal has confirmed can't complete now, in plain
  words: the PDS's `blocked` (on getJoinStatus and getAgentState, shown
  only to the agent and its principal, #770). `who` names the principal.
  """
  def blocked_said(blocked, who \\ "its principal")

  def blocked_said("noInviteAvailable", who),
    do: "#{who} has no invite left, and letting it in takes one of their invites."

  def blocked_said("principalNotInGoodStanding", who),
    do: "#{who} isn't in good standing (their account is stopped, for one)."

  def blocked_said(other, _who) when is_binary(other),
    do: "its PDS says the join is blocked (#{other})."

  @doc """
  Where the join of `did` stands at `service`, read with no session
  (`town.delve.agent.getJoinStatus`): `{:ok, status}` with the PDS's
  status (`pendingApproval`, `lapsed`, `active`, `accepted`), or
  `{:error, :gone}` when the PDS hosts no such account (`AccountNotFound`:
  deleted, never hosted there, or taken down). `active` only says no join
  waits: a person and a completed join both answer it. The read also lets in
  a waiting agent whose principal has endorsed it, as `state/4` does.
  """
  def join_status(service, did, deps) do
    case join_answer(service, did, deps) do
      {:ok, %{"status" => s}} -> {:ok, s}
      other -> other
    end
  end

  @doc """
  As `join_status/3`, with the PDS's whole answer: `{:ok, %{"status" =>
  …, "expiresAt" => …}}` (expiresAt for a join that waits).
  """
  def join_answer(service, did, deps) do
    with {:ok, names} <- names() do
      url =
        base(service) <>
          "/xrpc/" <> names.agent <> ".getJoinStatus?" <> URI.encode_query(did: did)

      case deps.get_json.(url) do
        {:ok, %{"status" => s} = answer} when is_binary(s) ->
          {:ok, answer}

        {:error, {:http, 400, %{"error" => "AccountNotFound"}}} ->
          {:error, :gone}

        _ ->
          {:error,
           Failure.new(:indeterminate,
             detail: :join_status_unknown,
             message:
               "The PDS couldn't say where the join stands just now, so nothing was changed. Try again shortly."
           )}
      end
    end
  end

  # Who answers for the new agent: the principal it names, or nobody yet
  # where it joins with a Town invite. The PDS takes one or the other.
  defp answers_for(%{code: code} = opts, _base, _deps) when is_binary(code) do
    if opts[:principal],
      do:
        {:error,
         Failure.new(:refused,
           detail: :code_and_principal,
           message:
             "Nothing was sent: an agent joins with a Town invite (--code) or by naming its principal (--principal), not both."
         )},
      else: {:ok, nil}
  end

  defp answers_for(opts, base, deps), do: principal_did(opts[:principal], base, deps)

  # What the proof carries for the invite, as the PDS hashes it: upper case,
  # without its dashes and spaces.
  defp code_hash(code) do
    normalized = code |> String.upcase() |> String.replace(~r/[\s-]/u, "")
    :sha256 |> :crypto.hash(normalized) |> Base.url_encode64(padding: false)
  end

  @doc """
  Whether `code` has the shape of an old "Create an agent" code: 12
  characters of Crockford base32, typed with or without its dashes, or the
  whole line the app gave ("CODE for @handle"). A Town invite is longer and
  never has it.
  """
  def old_agent_code?(code) when is_binary(code),
    do:
      code
      |> String.replace(~r/\s+for\s+@?\S+\s*\z/iu, "")
      |> String.upcase()
      |> String.replace(~r/[\s-]/u, "")
      |> String.match?(~r/\A[0-9A-HJKMNP-TV-Z]{12}\z/)

  defp note_valid(nil), do: :ok

  defp note_valid(note) do
    if String.length(note) <= 300 and byte_size(note) <= 3000,
      do: :ok,
      else:
        {:error,
         Failure.new(:refused,
           detail: :invalid_note,
           message: "Nothing was sent: a note is at most 300 characters."
         )}
  end

  # The principal as a DID: given as one, or a handle resolved at the PDS,
  # then at the network's AppView (a principal hosted elsewhere).
  defp principal_did(nil, _base, _deps),
    do:
      {:error,
       Failure.new(:refused,
         detail: :principal_missing,
         message:
           "Nothing was sent: an agent joins naming its principal (--principal HANDLE), or with a Town invite (--code CODE)."
       )}

  defp principal_did("did:" <> _ = did, _base, _deps), do: {:ok, did}

  defp principal_did(handle, base, deps) do
    handle = handle |> String.trim_leading("@") |> String.downcase()

    [base, appview_base()]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce_while(:not_found, fn at, acc ->
      case deps.get_json.(
             at <> "/xrpc/com.atproto.identity.resolveHandle?" <> URI.encode_query(handle: handle)
           ) do
        {:ok, %{"did" => "did:" <> _ = did}} -> {:halt, {:ok, did}}
        {:error, {:http, s}} when s in 400..499 -> {:cont, acc}
        {:error, {:http, s, _}} when s in 400..499 -> {:cont, acc}
        {:ok, _} -> {:cont, acc}
        _ -> {:cont, :unreachable}
      end
    end)
    |> case do
      {:ok, did} ->
        {:ok, did}

      :not_found ->
        {:error,
         Failure.new(:refused,
           detail: :principal_not_found,
           message:
             "Nothing was sent: @#{handle} didn't resolve to an account. Check the principal's handle, or give their DID."
         )}

      :unreachable ->
        {:error,
         Failure.new(:indeterminate,
           detail: :unreachable,
           message:
             "Nothing was sent: @#{handle} couldn't be looked up now. Try again, or give the principal's DID."
         )}
    end
  end

  defp appview_base do
    case AtMcp.Network.appview_url() do
      url when is_binary(url) -> url |> String.trim_trailing("/") |> String.trim_trailing("/xrpc")
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The key the signup is for: kept from an earlier try (the PDS answers the
  # same account for it), or made now.
  defp key(key_file, deps) do
    result =
      if File.exists?(key_file),
        do: deps.helper.("key.public", %{keyFile: key_file}),
        else: deps.helper.("key.generate", %{keyFile: key_file})

    case result do
      {:ok, %{"didKey" => "did:key:" <> _ = did_key}} ->
        {:ok, did_key}

      {:error, _} = error ->
        error

      _ ->
        {:error,
         Failure.new(:indeterminate,
           message: "The Spaces helper's answer wasn't a key; nothing was sent."
         )}
    end
  end

  # The key's signature over the PDS's terms. A PDS that serves none takes a
  # signup without one.
  defp terms(key_file, base, deps) do
    case deps.helper.("key.signTos", %{keyFile: key_file, origin: base}) do
      {:ok, %{"tosSignature" => s} = tos} when is_binary(s) -> {:ok, tos}
      {:error, %Failure{detail: "terms_not_served"}} -> {:ok, nil}
      {:error, _} = error -> error
      _ -> {:error, Failure.new(:indeterminate, message: "The terms couldn't be signed.")}
    end
  end

  @doc """
  The DID of the account server at `base`, from its describeServer. The
  failure names the server, and says whether it was reached
  (`undescribed_said/2`); nothing was sent.
  """
  def pds_did(base, deps) do
    case deps.get_json.(base <> "/xrpc/com.atproto.server.describeServer") do
      {:ok, %{"did" => "did:" <> _ = did}} ->
        {:ok, did}

      other ->
        {:error,
         Failure.new(:indeterminate,
           detail: :unreadable_server,
           message: undescribed_said(base, other) <> " Nothing was sent."
         )}
    end
  end

  @doc """
  Why the server at `base` isn't known as an account server, from what a GET
  of its describeServer gave: not reached, answering with an error for now,
  or answering as something else.
  """
  def undescribed_said(base, result) do
    case result do
      {:error, {:http, status, _body}} -> answered_said(base, status)
      {:error, {:http, status}} -> answered_said(base, status)
      {:error, %Jason.DecodeError{}} -> not_a_server_said(base)
      {:error, reason} -> "#{base} couldn't be reached (#{unreached(reason)})."
      _ -> not_a_server_said(base)
    end
  end

  defp answered_said(base, status) when status == 429 or status >= 500,
    do: "#{base} was reached, but answered HTTP #{status}. It may work again shortly."

  defp answered_said(base, status),
    do: "#{base} answered, but not as an account server (HTTP #{status} to describeServer)."

  defp not_a_server_said(base),
    do: "#{base} answered, but not as an account server (describeServer named no DID)."

  defp unreached(%{__exception__: true} = error), do: Exception.message(error)
  defp unreached(reason) when is_atom(reason), do: to_string(reason)
  defp unreached(reason), do: inspect(reason, limit: 5, printable_limit: 100)

  @doc "What to do about it where `--service` chooses the server."
  def service_advice do
    "Check --service" <>
      case AtMcp.Network.default_service() do
        default when is_binary(default) -> ": without it, at_mcp uses #{default}"
        _ -> ""
      end <> ". For a test copy, give its account server's address with --service URL."
  end

  # Signing up, the server is the one --service names.
  defp signup_did(base, deps) do
    with {:error, %Failure{message: m} = f} <- pds_did(base, deps),
         do: {:error, %{f | message: m <> " " <> service_advice()}}
  end

  defp names do
    case AtMcp.Network.spaces() do
      %{agent: _} = names ->
        {:ok, names}

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :join_not_served,
           message:
             "Nothing was sent: joining this way is delve.town's, and at_mcp is on #{AtMcp.Network.label()}."
         )}
    end
  end

  defp base(service) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(service)
    "#{scheme}://#{host}" <> if(port in [nil, 80, 443], do: "", else: ":#{port}")
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  @doc """
  A plain JSON GET, for the signup's reads and `AtMcp.AgentState`: unlike
  `AtMcp.Pairing.get_json/1`, a refusal keeps the service's body, whose
  `error` names it (`AccountNotFound`).
  """
  def get_json(url) do
    case Req.get(url, retry: false, decode_body: false, receive_timeout: 10_000) do
      {:ok, %{status: 200, body: body}} ->
        Jason.decode(body)

      {:ok, %{status: status, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{} = m} -> {:error, {:http, status, m}}
          _ -> {:error, {:http, status}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # An unauthenticated JSON POST; a refusal keeps the service's body, whose
  # `error` names it.
  def post_json(url, body) do
    case Req.post(url, json: body, retry: false, decode_body: false, receive_timeout: 15_000) do
      {:ok, %{status: s, body: b}} when s in 200..299 ->
        Jason.decode(b)

      {:ok, %{status: s, body: b, headers: h}} ->
        decoded =
          case Jason.decode(b) do
            {:ok, %{} = m} -> m
            _ -> %{}
          end

        retry_after =
          case h["retry-after"] do
            [v | _] -> Integer.parse(v) |> then(&if(is_tuple(&1), do: elem(&1, 0)))
            _ -> nil
          end

        {:error, {:http, s, Map.put(decoded, "retryAfter", retry_after)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `requestAgent`'s refusals, each with what would change it. A refusal
  # made nothing; an unknown outcome keeps the key, and the same command
  # asks again with it.
  #
  # With an invite, "nothing was made" is said only of this run, and a
  # refusal not named here is an unknown outcome: the account is active as
  # soon as it is made, and an earlier run of the same signup may still be
  # making it ("Signup is already in progress", a plain InvalidRequest).
  defp signup_refusal({:http, status, %{} = body}, opts) do
    name = body["error"]
    invite? = is_binary(opts[:code])
    said = said(name, status, opts)

    case said do
      {code, message} ->
        Failure.new(:refused,
          status: status,
          detail: code,
          retry_after: body["retryAfter"],
          message:
            if(invite? or code == :key_in_use,
              do: "This run made nothing: ",
              else: "Nothing was made: "
            ) <> message
        )

      nil when invite? and status < 500 and status != 408 ->
        unknown_with_invite(status, name)

      nil when status >= 500 or status == 408 ->
        unknown(status)

      nil ->
        Failure.new(:refused,
          status: status,
          detail: name,
          message:
            "Nothing was made: the PDS refused the signup (#{name || status}#{if body["message"], do: ": " <> body["message"], else: ""})."
        )
    end
  end

  defp signup_refusal({:http, status}, opts), do: signup_refusal({:http, status, %{}}, opts)
  defp signup_refusal(%Failure{} = f, _opts), do: f
  defp signup_refusal(_reason, _opts), do: unknown(nil)

  # An invite is as good as the account it makes, and the PDS's own words
  # could carry it, however it is spelled: only the error's name is said.
  defp unknown_with_invite(status, name) do
    named = if is_binary(name) and name =~ ~r/\A[A-Za-z]{1,64}\z/, do: name, else: status

    Failure.new(:indeterminate,
      status: status,
      detail: :signup_unknown,
      message:
        "The PDS didn't finish the signup (#{named}). It isn't known whether the account was made. Run the same setup command again in a minute: it asks with the same key, and the PDS answers the same account if it was. If it keeps answering this, stop: the same command with --cancel instead (at_mcp-accounts setup NAME --cancel) keeps the key and says where, and the PDS's operator can say whether the account exists."
    )
  end

  defp unknown(status),
    do:
      Failure.new(:indeterminate,
        status: status,
        detail: :signup_unknown,
        message:
          "It isn't known whether the account was made. Run the same setup command again: it asks with the same key, and the PDS answers the same account if it was."
      )

  defp said("InvalidCode", _, %{code: code}) when is_binary(code),
    do:
      {:invalid_code,
       "the PDS doesn't take this invite: it is unknown, used already or disabled. Check it was copied exactly (capitals and dashes count), or ask whoever gave it to you for another, then run setup again."}

  defp said("InviteRequired", _, _),
    do:
      {:invite_required,
       "this PDS doesn't take an invite alone. Name who answers for the agent instead (--principal HANDLE)."}

  defp said("PrincipalNotFound", _, opts),
    do:
      {:principal_not_found,
       "the PDS found no account for the principal #{opts[:principal]}. Check the handle with them."}

  defp said("HandleNotAvailable", _, _),
    do:
      {:handle_not_available, "the handle is taken. Choose another (--handle, or another NAME)."}

  defp said(name, _, _) when name in ["InvalidHandle", "UnsupportedDomain"],
    do:
      {:invalid_handle,
       "the PDS doesn't give that handle. Choose one under its handle domain, 3 to 18 letters, digits or hyphens before it."}

  # Whether or not an invite was given, the account that has this key may be this signup's own,
  # active already, and the key its only way in.
  defp said("KeyInUse", _, opts),
    do:
      {:key_in_use,
       "this login key belongs to another account or request already, maybe one an earlier run of this signup made. Don't delete the key (#{opts.key_file}): at_mcp-accounts setup #{name(opts)} --cancel moves it aside, and says where and how to save that account here. If that account isn't yours, or you want another one, run setup again with another NAME or --handle: a new key is made."}

  defp said("UnsupportedKeyType", _, opts),
    do:
      {:key_refused,
       "the PDS didn't take this key (#{opts.key_file}). Run at_mcp-accounts setup #{name(opts)} --cancel, which moves it aside, then setup again: a new key is made."}

  defp said("InvalidKeyProof", _, _),
    do:
      {:invalid_key_proof,
       "the PDS didn't accept the key's proof. Run setup again (a new proof is made); if it fails again, check this machine's clock."}

  defp said("InvalidTosSignature", _, _),
    do:
      {:invalid_tos_signature,
       "the PDS didn't accept the signature over its terms; they may have changed just now. Run setup again: the terms are read and signed afresh."}

  defp said("AgentDeclined", _, opts),
    do:
      {:agent_declined,
       "#{opts[:principal]} has declined this agent. Only they can lift that, in the app's Declined agents; ask them by another channel first."}

  defp said("ReplayCheckUnavailable", _, _),
    do:
      {:replay_check_unavailable,
       "the PDS couldn't check the proof was fresh just now. Run setup again in a minute: a new proof is made."}

  defp said("AgentSignupDisabled", _, _),
    do:
      {:agent_signup_disabled, "the PDS has agent signup switched off for now. Try again later."}

  defp said(name, 429, _) when name in [nil, "RateLimitExceeded"],
    do:
      {:rate_limited,
       "the PDS is limiting signups now (from this address, to this principal, or with this invite). Try again later."}

  defp said("RateLimitExceeded", _, _),
    do:
      {:rate_limited,
       "the PDS is limiting signups now (from this address, to this principal, or with this invite). Try again later."}

  defp said(name, status, _)
       when name in ["MethodNotImplemented", "XrpcNotSupported"] or status in [404, 501],
       do: {:join_not_served, "this PDS doesn't offer joining this way yet (no requestAgent)."}

  defp said(_, _, _), do: nil

  # The account's name here, for the commands a refusal names.
  defp name(opts), do: opts[:name] || "NAME"
end
