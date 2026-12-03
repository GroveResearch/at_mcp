defmodule AtMcp.KeyRequest do
  @moduledoc """
  A first login key an account asks its principal for, to be approved later
  (`at_mcp-accounts repair NAME --request`, then `--resume`): the town PDS's
  `requestFirstKey` and `getKeyRequest`.

  The key is made on this installation and never leaves it. The request is
  filed from the account's own session (its app password), with a proof the
  key signed: `iss` the key's did:key, `sub` the account's DID, `aud` the
  PDS's DID, `lxm` the method, good for 5 minutes and once. The PDS keeps
  the key it proved; the principal approves it in the app, after typing the
  key's fingerprint (`AtMcp.Pairing.fingerprint/1`), which at_mcp prints and
  the principal gets through another channel than the app password.

  `status/4` reads where a request stands without a session or a sign-in
  (`getKeyRequest`, keyed by the account's DID and the key), so waiting costs
  nothing against the PDS's sign-in limit.

  Everything outside (the helper, HTTP) comes in as functions, so it is
  tested without a network.
  """

  alias AtMcp.Effects.Failure

  @doc """
  Files the request for the key at `key_file` (made first if it isn't
  there) from `session`, the account's own. `principal`, a DID, only where
  the account's identity names more than one. Answers the request and the
  key's did:key and fingerprint, or a refusal in plain words.

  `deps`: `:helper` (the Spaces helper's call), `:get_json` (a GET answering
  decoded JSON), `:post` (the call to the account's own PDS:
  `AtMcp.ATProto.agent_route/3` by default).
  """
  def file(session, key_file, principal, deps) do
    did = ProtoRune.Session.did(session)
    service = AtMcp.ATProto.base_url(session)

    with {:ok, names} <- names(),
         {:ok, pds_did} <- pds_did(service, deps),
         {:ok, principal} <- principal_did(principal, service, deps),
         {:ok, did_key} <- key(key_file, deps),
         method = names.agent <> ".requestFirstKey",
         {:ok, %{"proof" => proof}} when is_binary(proof) <-
           deps.helper.("key.prove", %{
             keyFile: key_file,
             iss: did_key,
             sub: did,
             aud: pds_did,
             lxm: method
           }) do
      body =
        %{"loginKey" => did_key, "loginKeyProof" => proof}
        |> then(&if(principal, do: Map.put(&1, "principal", principal), else: &1))

      post = Map.get(deps, :post, &AtMcp.ATProto.agent_route/3)

      case post.(session, method, body) do
        {:ok, answer} ->
          {:ok,
           %{
             did: did,
             login_key: did_key,
             fingerprint: AtMcp.Pairing.fingerprint(did_key),
             status: get(answer, "status") || "pending",
             principal: get(answer, "principal"),
             expires_at: get(answer, "expiresAt")
           }}

        {:error, reason} ->
          {:error, refusal(reason, key_file)}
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
  Where the request for `did_key` stands, read once from `service` with no
  session: `"none"`, `"pending"`, `"approved"`, `"declined"` or `"expired"`,
  with its principal and expiry where the PDS gives them.
  """
  def status(service, did, did_key, deps) do
    with {:ok, names} <- names() do
      url =
        base(service) <>
          "/xrpc/" <>
          names.agent <>
          ".getKeyRequest?" <> URI.encode_query(did: did, loginKey: did_key)

      case deps.get_json.(url) do
        {:ok, %{"status" => s} = r} when s in ~w(none pending approved declined expired) ->
          {:ok, %{status: s, principal: r["principal"], expires_at: r["expiresAt"]}}

        {:ok, _} ->
          {:error,
           Failure.new(:indeterminate,
             detail: :unreadable_answer,
             message: "The PDS's answer about the request had no status."
           )}

        {:error, {:http, s}} when s in [404, 501] ->
          {:error, not_served()}

        {:error, {:http, s}} ->
          {:error,
           Failure.new(if(s in 400..499, do: :refused, else: :indeterminate),
             status: s,
             message: "The PDS answered #{s} when asked about the request."
           )}

        {:error, _} ->
          {:error,
           Failure.new(:indeterminate,
             detail: :unreachable,
             message: "The PDS couldn't be reached to ask about the request."
           )}
      end
    end
  end

  # The principal the request names, as a DID: given as one, or a handle
  # resolved at the account's PDS. None: the PDS takes the one the
  # account's identity names.
  defp principal_did(nil, _service, _deps), do: {:ok, nil}
  defp principal_did("did:" <> _ = did, _service, _deps), do: {:ok, did}

  defp principal_did(handle, service, deps) do
    handle = String.trim_leading(handle, "@")

    case deps.get_json.(
           base(service) <>
             "/xrpc/com.atproto.identity.resolveHandle?" <> URI.encode_query(handle: handle)
         ) do
      {:ok, %{"did" => "did:" <> _ = did}} ->
        {:ok, did}

      # An answer without a DID, or the PDS saying no: no such handle.
      result when elem(result, 0) == :ok ->
        no_handle(handle)

      {:error, {:http, status}} when status in 400..499 ->
        no_handle(handle)

      _ ->
        {:error,
         Failure.new(:indeterminate,
           detail: :unreachable,
           message:
             "Nothing was sent: #{handle} couldn't be looked up now; try again, or give the principal's DID."
         )}
    end
  end

  defp no_handle(handle),
    do:
      {:error,
       Failure.new(:refused,
         detail: :invalid_argument,
         message:
           "Nothing was sent: #{handle} didn't resolve to an account; give the principal's DID."
       )}

  # The key the request is for: kept from an earlier filing (the PDS answers
  # the same request for it), or made now.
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
           detail: :spaces_not_served,
           message:
             "Nothing was sent: a first-key request goes to delve.town's own PDS, and at_mcp is on #{AtMcp.Network.label()}."
         )}
    end
  end

  defp base(service) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(service)
    "#{scheme}://#{host}" <> if(port in [nil, 80, 443], do: "", else: ":#{port}")
  end

  defp get(map, key) when is_map(map),
    do: map[key] || map[String.to_atom(Macro.underscore(key))]

  defp get(_, _), do: nil

  defp not_served,
    do:
      Failure.new(:refused,
        detail: :key_requests_not_served,
        message:
          "Nothing changed: this account's PDS doesn't take first-key requests yet. Pair the key instead (at_mcp-accounts repair NAME, and the principal opens the link), or try again once the PDS has them."
      )

  # The PDS's refusals of requestFirstKey, each with what would change it.
  # Nothing is filed on any of them.
  defp refusal(reason, key_file) do
    f =
      case reason do
        %Failure{} = f ->
          f

        %ProtoRune.XRPC.Error{} = e ->
          Failure.new(
            cond do
              e.http_status in 400..499 or e.http_status == 501 -> :refused
              true -> :indeterminate
            end,
            status: e.http_status,
            detail: e.reason,
            message: e.message
          )

        _ ->
          Failure.new(:indeterminate, message: "The request's outcome isn't known.")
      end

    name = if f.detail, do: f.detail |> to_string() |> Macro.camelize()

    case said(name, f.status, key_file) do
      nil when f.kind == :indeterminate ->
        %{
          f
          | message:
              "It isn't known whether the request was filed: run at_mcp-accounts repair NAME --resume to see; filing again reuses the same key."
        }

      nil ->
        f

      %Failure{} = nf ->
        nf

      {code, message} ->
        %{f | kind: :refused, detail: code, message: "Nothing was filed: " <> message}
    end
  end

  defp said("KeyPresent", _, _),
    do:
      {:key_present,
       "this account has had a login key, and a first-key request is only for an account that never had one. A principal no longer replaces an agent's key: if you hold the account's password, at_mcp-accounts own-key NAME gives it a new one."}

  defp said("RequestPending", _, _),
    do:
      {:request_pending,
       "a request is already waiting for your principal; ask them to approve or decline it (it also lapses after 24 hours), then file again."}

  defp said("NoPrincipal", _, _),
    do:
      {:no_principal,
       "this account's identity names no principal with a confirmed pair, so no one can approve it. Its principal endorses it first (endorse_agent, or the web's Link an existing agent)."}

  defp said("PrincipalRequired", _, _),
    do:
      {:principal_required,
       "this account names more than one principal: say which one approves it (--principal HANDLE_OR_DID)."}

  defp said("NotAllowlisted", _, _),
    do:
      {:not_allowlisted,
       "this PDS takes first-key requests only from accounts its operator listed, and this one isn't listed."}

  defp said("InvalidKeyProof", _, _),
    do:
      {:invalid_key_proof,
       "the PDS didn't accept the key's proof. Try again (a new proof is made); if it fails again, check this machine's clock."}

  defp said(name, _, key_file) when name in ["KeyInUse", "UnsupportedKeyType"],
    do:
      {:key_refused,
       "the PDS didn't take this key (#{name}). Delete the pending key (#{key_file}) and file again: a new one is made."}

  defp said(_, 429, _),
    do:
      {:request_rate_limited, "the PDS is limiting this account's filings now. Try again later."}

  defp said(name, status, _)
       when name in ["MethodNotImplemented", "XrpcNotSupported"] or status in [404, 501],
       do: not_served()

  defp said(_, _, _), do: nil
end
