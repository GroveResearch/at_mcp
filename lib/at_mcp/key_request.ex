defmodule AtMcp.KeyRequest do
  @moduledoc """
  A new login key an agent asks its principals for (`at_mcp-accounts
  request-key NAME`, then `--resume`): the town PDS's
  `town.delve.agent.sendRequest` with `kind: "key"`.

  **The key** is a new P-256 key made on this installation, in the keys
  folder, and never leaves it. The request carries its did:key (`loginKey`)
  and a proof it signed (`loginKeyProof`, typ `agent-key-proof+jwt`): `iss`
  the did:key, `sub` the agent's DID, `aud` the PDS's DID, `lxm`
  `sendRequest`, at most 5 minutes old and good once. The PDS holds the key
  (one per agent; asking again replaces it) until a principal's
  `acceptRequest` installs it, revokes the old one and ends its sessions.

  **Two ways to file it:**

    * `file/4`, from the agent's own **root session**: its current key's
      OAuth session, or a full password session. An app password is
      refused (`RootCredentialRequired`). `principal` (optional) names one
      principal; without it the request goes to all of them.
    * `file_with_code/5`, with **no session**, for an agent whose key is
      lost or revoked: a principal's `town.delve.agent.replaceKey` revoked
      it, stopped the agent and gave the principal a code (12 Crockford
      base32 characters, 24 hours, single use), which the agent sends with
      `agent` and `principal`. The request goes to every principal.

  **The key code** printed for the principal is
  `AtMcp.Pairing.join_code/2` over the agent's DID and the new did:key:
  the `XXXX-XXXX` the approval card asks them to type, so they approve the
  key this machine made and no other. They get it by another channel than
  the request.

  **Approval** is learned by signing in with the new key: the PDS has no
  status query for a key request (`getKeyRequest` is for the retired
  first-key requests, `getJoinStatus` for joins), and an agent that lost its
  key can't read its inbox's `rekeyed` notice. Until a principal approves
  it, the key doesn't sign in; declined, or lapsed after 7 days, it never
  will, and nothing tells the agent which.

  Everything outside (the helper, HTTP) comes in through `deps`, so it is
  tested without a network.
  """

  alias AtMcp.Effects.Failure

  @doc """
  Files the request for the key at `key_file` (made first if it isn't
  there; kept from an earlier try if it is) from `session`, the agent's own
  root session. `principal`: a handle or DID, or nil for every principal.

  Answers `%{did, login_key, key_code, principal, principals}`, or a
  `Failure` whose `detail` names the refusal and whose message says what
  would change it.

  `deps`: `:helper` (the Spaces helper's call), `:get_json` (a GET answering
  decoded JSON), and `:post` (the call to the agent's own PDS:
  `AtMcp.ATProto.agent_route/3` by default).
  """
  def file(session, key_file, principal, deps) do
    did = ProtoRune.Session.did(session)
    service = AtMcp.ATProto.base_url(session)
    post = Map.get(deps, :post, &AtMcp.ATProto.agent_route/3)

    with {:ok, names} <- names(),
         method = names.agent <> ".sendRequest",
         {:ok, did_key, proof} <- prepared(service, did, key_file, method, deps) do
      body =
        %{"kind" => "key", "loginKey" => did_key, "loginKeyProof" => proof}
        |> put_present("principal", principal && principal_arg(principal))

      case post.(session, method, body) do
        {:ok, answer} -> {:ok, filed(did, did_key, answer)}
        {:error, reason} -> {:error, refusal(reason, key_file, :session)}
      end
    end
  end

  @doc """
  Files the request with no session: the agent `did` at `service`, the
  principal who started the replacement (handle or DID) and the code
  `replaceKey` gave them. Answers as `file/4`.

  `deps`: `:helper`, `:get_json`, and `:post_json` (an unauthenticated POST
  answering decoded JSON or `{:error, {:http, status, body}}`).
  """
  def file_with_code(service, did, %{principal: principal, code: code}, key_file, deps) do
    base = base(service)
    post = Map.get(deps, :post_json, &AtMcp.Join.post_json/2)

    with {:ok, names} <- names(),
         :ok <- code_valid(code),
         method = names.agent <> ".sendRequest",
         {:ok, did_key, proof} <- prepared(base, did, key_file, method, deps) do
      body = %{
        "kind" => "key",
        "agent" => did,
        "principal" => principal_arg(principal),
        "code" => AtMcp.Join.normalize_code(code),
        "loginKey" => did_key,
        "loginKeyProof" => proof
      }

      case post.(base <> "/xrpc/" <> method, body) do
        {:ok, answer} -> {:ok, filed(did, did_key, answer)}
        {:error, reason} -> {:error, refusal(reason, key_file, :code)}
      end
    end
  end

  @doc """
  What `--code` was given, read strictly: the web's pasteable line, exactly
  `Code ABCD-EFGH-JKLM for @agent.handle from @principal.handle` (the words
  `Code`, `for` and `from` in any case; each name a handle or a DID, its
  `@` optional), or a bare code. In the code, case, spaces and dashes are
  ignored, as the PDS does.

  Answers `{:line, code, agent, principal}` (names without `@`, handles
  lowercased), `{:bare, code}`, or `{:error, :code_line_unreadable}` for
  anything else, so a line in another shape is never half-read.
  """
  def read_code(text) when is_binary(text) do
    flat = text |> String.split() |> Enum.join(" ")
    name = "@?((?:did:[a-z0-9]+:[A-Za-z0-9._:%-]+)|(?:[A-Za-z0-9][A-Za-z0-9.-]*))"

    cond do
      m = Regex.run(~r/\Acode ([0-9A-Za-z -]+?) for #{name} from #{name}\z/i, flat) ->
        [_, code, agent, principal] = m

        if AtMcp.Join.code?(code),
          do: {:line, code, name_arg(agent), name_arg(principal)},
          else: {:error, :code_line_unreadable}

      AtMcp.Join.code?(flat) ->
        {:bare, flat}

      true ->
        {:error, :code_line_unreadable}
    end
  end

  def read_code(_), do: {:error, :code_line_unreadable}

  defp name_arg("did:" <> _ = did), do: did
  defp name_arg(handle), do: String.downcase(handle)

  @doc """
  Whether `named` (the line's `for`: a DID, or a handle) is the agent
  `did`: the same DID, or a handle that resolves to it at the agent's PDS.
  Checked before anything is made or sent.
  """
  def same_agent(_service, did, did, _deps), do: :ok

  def same_agent(_service, did, "did:" <> _ = other, _deps),
    do: {:error, other_agent(other, did)}

  def same_agent(service, did, handle, deps) do
    url =
      base(service) <>
        "/xrpc/com.atproto.identity.resolveHandle?" <> URI.encode_query(handle: handle)

    case deps.get_json.(url) do
      {:ok, %{"did" => ^did}} ->
        :ok

      {:ok, %{"did" => "did:" <> _}} ->
        {:error, other_agent("@" <> handle, did)}

      {:error, {:http, s}} when s in 400..499 ->
        {:error, other_agent("@" <> handle, did)}

      {:error, {:http, s, _}} when s in 400..499 ->
        {:error, other_agent("@" <> handle, did)}

      _ ->
        {:error,
         Failure.new(:indeterminate,
           detail: :unreachable,
           message:
             "Nothing was made or sent: @#{handle}, the agent the code is for, couldn't be looked up now. Try again shortly."
         )}
    end
  end

  defp other_agent(named, did),
    do:
      Failure.new(:refused,
        detail: :code_for_other_agent,
        message:
          "Nothing was made or sent: the code is for #{named}, not this agent (#{did}). Check NAME, or ask the principal for the code they made for this agent."
      )

  @doc """
  The key code of a request for `did_key` by `did`: `AtMcp.Pairing.join_code/2`,
  the one form the approval card checks.
  """
  def key_code(did, did_key), do: AtMcp.Pairing.join_code(did, did_key)

  @doc "The did:key of the key at `key_file`, read with the helper."
  def did_key(key_file, deps) do
    case deps.helper.("key.public", %{keyFile: key_file}) do
      {:ok, %{"didKey" => "did:key:" <> _ = did_key}} ->
        {:ok, did_key}

      {:error, _} = error ->
        error

      _ ->
        {:error,
         Failure.new(:indeterminate,
           message: "The Spaces helper's answer about the pending key wasn't a key."
         )}
    end
  end

  # The PDS's DID, the key (made or kept) and its proof for `method`, with
  # sub the agent. Nothing is sent before all three are in hand.
  defp prepared(service, did, key_file, method, deps) do
    with {:ok, pds_did} <- pds_did(service, deps),
         {:ok, did_key} <- key(key_file, deps) do
      case deps.helper.("key.prove", %{
             keyFile: key_file,
             iss: did_key,
             sub: did,
             aud: pds_did,
             lxm: method
           }) do
        {:ok, %{"proof" => proof}} when is_binary(proof) ->
          {:ok, did_key, proof}

        {:error, _} = error ->
          error

        _ ->
          {:error,
           Failure.new(:indeterminate,
             message: "The Spaces helper's answer wasn't a proof; nothing was sent."
           )}
      end
    end
  end

  defp filed(did, did_key, answer) do
    %{
      did: did,
      login_key: did_key,
      key_code: key_code(did, did_key),
      principal: get(answer, "principal"),
      principals: get(answer, "principals") || []
    }
  end

  # A handle as the PDS resolves it (no `@`, lower case), or a DID as given.
  defp principal_arg("did:" <> _ = did), do: did

  defp principal_arg(handle),
    do: handle |> String.trim() |> String.trim_leading("@") |> String.downcase()

  defp code_valid(code) do
    if AtMcp.Join.code?(code),
      do: :ok,
      else:
        {:error,
         Failure.new(:refused,
           detail: :invalid_code,
           message:
             "Nothing was sent: a replacement code is 12 letters and digits, as XXXX-XXXX-XXXX, from the principal's Replace key. Check it with them."
         )}
  end

  # The key the request is for: kept from an earlier try (asking again with
  # it replaces the held key with itself), or made now.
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

  defp pds_did(service, deps) do
    case deps.get_json.(base(service) <> "/xrpc/com.atproto.server.describeServer") do
      {:ok, %{"did" => "did:" <> _ = did}} ->
        {:ok, did}

      _ ->
        {:error,
         Failure.new(:indeterminate,
           detail: :unreadable_server,
           message: "The PDS didn't say its DID; nothing was sent."
         )}
    end
  end

  defp names do
    case AtMcp.Network.spaces() do
      %{agent: _} = names ->
        {:ok, names}

      _ ->
        {:error,
         Failure.new(:refused,
           detail: :key_requests_not_served,
           message:
             "Nothing was sent: a key request goes to delve.town's own PDS, and at_mcp is on #{AtMcp.Network.label()}."
         )}
    end
  end

  defp base(service) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(service)
    "#{scheme}://#{host}" <> if(port in [nil, 80, 443], do: "", else: ":#{port}")
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # proto_rune renames an answer's keys to snake_case atoms; a plain POST
  # keeps them as the PDS sent them.
  defp get(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, String.to_atom(Macro.underscore(key)))

  defp get(_, _), do: nil

  # sendRequest's refusals of a key request, each with what would change
  # it. Nothing is filed on any of them. `via` is :session or :code.
  defp refusal(reason, key_file, via) do
    f = to_failure(reason)
    name = if f.detail, do: f.detail |> to_string() |> Macro.camelize()

    case said(name, f.status, key_file, via) do
      nil when f.kind == :indeterminate ->
        %{
          f
          | detail: f.detail || :key_request_unknown,
            message:
              "It isn't known whether the request was filed (#{f.message || "no answer"}). Run the same command again: it asks with the same key, and if the PDS then says a key request is already waiting, this one was filed: once a principal approves it, run request-key NAME --resume." <>
                if(via == :code,
                  do:
                    " If it was filed, the code is spent and the PDS answers InvalidCode: then wait for the approval and run request-key NAME --resume. If no principal sees the request, the code may have been spent with nothing filed: ask them to Replace key again for a new code.",
                  else: ""
                )
        }

      nil ->
        f

      {kind, code, message} ->
        %{f | kind: kind, detail: code, message: message}

      {code, message} ->
        %{f | kind: :refused, detail: code, message: "Nothing was filed: " <> message}
    end
  end

  defp to_failure(%Failure{} = f), do: f

  defp to_failure(%ProtoRune.XRPC.Error{} = e),
    do:
      Failure.new(
        if(e.http_status in 400..499 or e.http_status == 501, do: :refused, else: :indeterminate),
        status: e.http_status,
        detail: e.reason,
        message: e.message
      )

  defp to_failure({:http, status, %{} = body}),
    do:
      Failure.new(
        if(status in 400..499 and status not in [408], do: :refused, else: :indeterminate),
        status: status,
        detail: body["error"],
        message: body["message"]
      )

  defp to_failure({:http, status}), do: to_failure({:http, status, %{}})
  defp to_failure(_), do: Failure.new(:indeterminate, message: nil)

  defp said("RootCredentialRequired", _, _, _),
    do:
      {:root_credential_required,
       "the PDS takes a key request only from the agent's root credential: its current key, or its main password, never an app password. Run request-key NAME --password-stdin with the account's main password, or ask a principal to Replace key in the app and run request-key NAME --code CODE --principal THEM."}

  defp said("InvalidKeyProof", _, _, _),
    do:
      {:invalid_key_proof,
       "the PDS didn't accept the new key's proof. Run the same command again (a new proof is made); if it fails again, check this machine's clock."}

  defp said("ReplayCheckUnavailable", _, _, _),
    do:
      {:indeterminate, :replay_check_unavailable,
       "Nothing was filed: the PDS couldn't check the proof was used only once just now. Run the same command again shortly."}

  defp said("KeyInUse", _, key_file, _),
    do:
      {:key_in_use,
       "the new key is enrolled on, or asked for by, another account. Delete the pending key (#{key_file}) and run the same command again: a new one is made."}

  defp said("UnsupportedKeyType", _, key_file, _),
    do:
      {:unsupported_key_type,
       "the PDS takes only a P-256 key, and this isn't one. Delete the pending key (#{key_file}) and run the same command again: a new one is made."}

  defp said("KeyRequestPending", _, _, _),
    do:
      {:key_request_pending,
       "a key request is already waiting; if it isn't yours, have a principal replace the key. If this machine asked before (an answer that was lost), it is that one: once a principal approves it, run request-key NAME --resume. A waiting key goes only when a principal approves it, starts a key replacement, or after 7 days."}

  defp said("NoPrincipal", _, _, _),
    do:
      {:no_principal,
       "this agent has no principal by a live pair, so no one could approve a key. Its operator gives it one first (setup with a principal's code, or request_principal)."}

  defp said("NotAPrincipal", _, _, :session),
    do:
      {:not_a_principal,
       "the principal named isn't one of this agent's principals by a live pair. Leave --principal out to ask all of them, or name one of them."}

  defp said("NotAPrincipal", _, _, :code),
    do:
      {:not_a_principal,
       "the principal named is no longer this agent's principal, so their code can't be used. Ask another principal to Replace key."}

  defp said("InvalidCode", _, _, _),
    do:
      {:invalid_code,
       "the PDS didn't take the code: it is unknown, already used, past its 24 hours, for another agent or principal, or that principal's replacement is over (approved, or the agent started again). Check --principal is the one who gave it; otherwise ask them to Replace key again for a new code. If an earlier run's answer was lost, it may have been filed: request-key NAME --resume finishes it once it is approved."}

  defp said("AccountNotFound", _, _, _),
    do:
      {:account_not_found,
       "this PDS doesn't host the agent. Check the agent's DID (--did) and its PDS (--service)."}

  defp said("AuthRequired", _, _, :code),
    do:
      {:code_request_incomplete,
       "the PDS takes a key request with no session only with the agent, its principal, the code and the key. Give --principal and --code."}

  defp said(name, status, _, _) when name in ["RateLimitExceeded"] or status == 429,
    do:
      {:key_request_rate_limited,
       "the PDS is limiting these requests now. Try again later; the same key is used."}

  defp said(name, status, _, _)
       when name in ["MethodNotImplemented", "XrpcNotSupported"] or status in [404, 501],
       do:
         {:key_requests_not_served,
          "this PDS doesn't take key requests yet (no sendRequest kind key). Try again once it does, or have a principal give the agent a key another way."}

  defp said(_, _, _, _), do: nil
end
