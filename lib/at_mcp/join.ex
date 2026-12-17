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
  at_mcp's `endorse_agent` or any atproto software. Nothing about the wait
  is kept here: the PDS is asked (`AtMcp.AgentState`), and the agent's next
  key sign-in, or its next ask, lets it in once the endorsement exists. A
  wait nobody answers lapses after 7 days, and the PDS deletes the account.

  Everything outside (the helper, HTTP) comes in through `deps`, so the flow
  is tested without a network.
  """

  alias AtMcp.Effects.Failure

  # Crockford's base32: no I, L, O or U. The codes below are a Replace
  # key's (`AtMcp.KeyRequest`) and those older join requests carry, until
  # key recovery moves to presentKey and approveKey.
  @crockford ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"
  @code_length 12

  @doc "A code with case, dashes and spaces taken away, as its hash is made."
  def normalize_code(code) when is_binary(code),
    do: code |> String.upcase() |> String.replace(["-", " "], "")

  @doc """
  What a person gave their agent to join with, as Create shows it: a code
  and their handle, `"Code ABCD-EFGH-JKLM for @mira.delve.town"` (the word
  "Code" optional); or a bare code.
  Lenient about case, extra spaces and a missing `@`. Answers `{code,
  handle}` (the handle lowercased, without `@`), `{code, nil}` for a bare
  code, or `{nil, nil}` for none. The code is checked where it is sent.
  """
  def read_given(nil), do: {nil, nil}

  def read_given(text) when is_binary(text) do
    # The web's line may start with the word "Code", as Replace key's does
    # ("Code <code> for @handle"): it is no part of the code.
    flat = text |> String.split() |> Enum.join(" ") |> String.replace(~r/^code\s+/iu, "")

    case Regex.run(~r/^(.+?) for @?([^\s@]+?)\.?$/iu, flat) do
      [_, code, handle] -> {code, String.downcase(handle)}
      nil -> {flat, nil}
    end
  end

  @doc "Whether two principal names are the same handle: case and `@` aside."
  def same_principal?(a, b) when is_binary(a) and is_binary(b),
    do: plain(a) == plain(b)

  defp plain(name), do: name |> String.trim() |> String.trim_leading("@") |> String.downcase()

  @doc "Whether `code` is 12 Crockford base32 characters once normalized."
  def code?(code) when is_binary(code) do
    n = normalize_code(code)
    byte_size(n) == @code_length and Enum.all?(String.to_charlist(n), &(&1 in @crockford))
  end

  def code?(_), do: false

  @doc "The hash a code record and a proof carry: base64url(SHA-256(normalized)), unpadded."
  def code_hash(code),
    do: Base.url_encode64(:crypto.hash(:sha256, normalize_code(code)), padding: false)

  @doc """
  Signs the agent up at `service`: `opts` has `:handle` (full, lowercased),
  `:principal` (handle or DID), `:note` (or nil) and `:key_file` (made if
  it isn't there; kept if it is, so a retry asks with the same key).

  Answers `%{did, handle, principal, login_key, fingerprint, status,
  expires_at}` (`principal`: the DID; `fingerprint`: the key code over the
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
         {:ok, pds_did} <- pds_did(base, deps),
         {:ok, principal} <- principal_did(opts[:principal], base, deps),
         {:ok, did_key} <- key(opts.key_file, deps),
         {:ok, tos} <- terms(opts.key_file, base, deps),
         method = names.agent <> ".requestAgent",
         {:ok, %{"proof" => proof}} when is_binary(proof) <-
           deps.helper.("key.prove", %{
             keyFile: opts.key_file,
             iss: did_key,
             sub: String.downcase(opts.handle),
             aud: pds_did,
             lxm: method,
             principal: principal
           }) do
      body =
        %{
          "handle" => String.downcase(opts.handle),
          "loginKey" => did_key,
          "loginKeyProof" => proof,
          "principal" => principal
        }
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
               "Nothing was made: this key's earlier signup lapsed (its principal didn't endorse it within 7 days), and the PDS is deleting that account. Delete #{opts.key_file} and run setup again: a new key is made. The handle may stay taken until the old account is gone; choose another meanwhile."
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
  Where the join of `did` stands at `service`, read with no session
  (`town.delve.agent.getJoinStatus`): `{:ok, status}` with the PDS's
  status (`pendingApproval`, `lapsed`, `active`, `accepted`), or
  `{:error, :gone}` when the PDS hosts no such account (`AccountNotFound`:
  deleted, never hosted there, or taken down). `active` only says no join
  waits: a person and a completed join both answer it. The read also lets in
  a waiting agent whose principal has endorsed it, as `state/4` does.
  """
  def join_status(service, did, deps) do
    with {:ok, names} <- names() do
      url =
        base(service) <>
          "/xrpc/" <> names.agent <> ".getJoinStatus?" <> URI.encode_query(did: did)

      case deps.get_json.(url) do
        {:ok, %{"status" => s}} when is_binary(s) ->
          {:ok, s}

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
         message: "Nothing was sent: an agent joins naming its principal (--principal HANDLE)."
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

  defp pds_did(base, deps) do
    case deps.get_json.(base <> "/xrpc/com.atproto.server.describeServer") do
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
           detail: :join_not_served,
           message:
             "Nothing was sent: joining with a principal is delve.town's, and at_mcp is on #{AtMcp.Network.label()}."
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
  defp signup_refusal({:http, status, %{} = body}, opts) do
    name = body["error"]
    said = said(name, status, opts)

    case said do
      {code, message} ->
        Failure.new(:refused,
          status: status,
          detail: code,
          retry_after: body["retryAfter"],
          message: "Nothing was made: " <> message
        )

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

  defp unknown(status),
    do:
      Failure.new(:indeterminate,
        status: status,
        detail: :signup_unknown,
        message:
          "It isn't known whether the account was made. Run the same setup command again: it asks with the same key, and the PDS answers the same account if it was."
      )

  defp said("PrincipalNotFound", _, opts),
    do:
      {:principal_not_found,
       "the PDS found no account for the principal #{opts[:principal]}. Check the handle with them."}

  defp said("HandleNotAvailable", _, _),
    do:
      {:handle_not_available, "the handle is taken. Choose another (--handle, or another NAME)."}

  defp said("InvalidHandle", _, _),
    do:
      {:invalid_handle,
       "the PDS doesn't give that handle. Choose one under its handle domain, 3 to 18 letters, digits or hyphens before it."}

  defp said("KeyInUse", _, opts),
    do:
      {:key_in_use,
       "this login key belongs to another account or request already. Delete #{opts.key_file} and run setup again: a new key is made."}

  defp said("UnsupportedKeyType", _, opts),
    do:
      {:key_refused,
       "the PDS didn't take this key. Delete #{opts.key_file} and run setup again: a new key is made."}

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
       "the PDS is limiting signups from this address or to this principal now. Try again later."}

  defp said("RateLimitExceeded", _, _),
    do:
      {:rate_limited,
       "the PDS is limiting signups from this address or to this principal now. Try again later."}

  defp said(name, status, _)
       when name in ["MethodNotImplemented", "XrpcNotSupported"] or status in [404, 501],
       do:
         {:join_not_served,
          "this PDS doesn't offer joining with a principal yet (no requestAgent with a principal)."}

  defp said(_, _, _), do: nil
end
