defmodule AtMcp.Join do
  @moduledoc """
  An agent joining Delvetown by asking a principal to let it in (the agent
  model's step 1, "joining in the app"): `at_mcp-accounts setup NAME
  --code CODE` with an agent invite, or `setup NAME --principal HANDLE
  [--code CODE]`, then `setup NAME --resume`.

  **Signing up.** The login key is made on this installation and never leaves
  it. The PDS's unauthenticated `town.delve.agent.requestAgent` takes the
  handle, the key's did:key, a `loginKeyProof` the key signed (`iss` the
  did:key, `sub` the lowercased handle, `aud` the PDS's DID, `lxm` the
  method, `principal` the principal's DID when one is sent and, with a code,
  `codeHash`; at most 5 minutes old and good once), the key's signature over
  the exact bytes of the PDS's agent terms (`GET /tos`), the principal (when
  given) and the code. It makes
  the account at once, **deactivated** while it waits for the principal
  (`pendingApproval`), writes its `bot` self-label, and writes its `join`
  request into the principal's `town.delve.agent.inbox`. The same key and
  handle again answer the same account, so a lost answer is retried with the
  key kept for it.

  **Waiting.** `status/3` reads `town.delve.agent.getJoinStatus` with no
  session (`pendingApproval`, `lapsed` or `active`), so waiting costs nothing
  against the PDS's sign-in limit, and nothing signs in until it is `active`:
  a pending account's sign-in is refused (`AccountPendingApproval`). A
  request nobody approves within 7 days lapses, and the PDS deletes the
  account.

  **Codes** come in two kinds (`code_kind/1`):

  - an **agent invite** (`:invite`), which a person's "Create an agent" (or
    an agent principal's `make_code`) names with the PDS's
    `createAgentInvite`: one of their Town invites, such as
    `delve-town-abcde-fghij`, naming them as principal for 7 days. The
    invite names the principal, so `principal` may be left out (sent, it
    must be them: `PrincipalMismatch`). It is sent exactly as given (Town
    invites are matched as they are written), and the person's approval
    spends it.
  - an **inbox code** (`:inbox`), from before agent invites: 12 Crockford
    base32 characters, shown in groups of 4, whose record in the
    principal's agent inbox holds only its hash. It lives 24 hours, goes
    with a principal, and is sent normalized. A PDS without Town invites
    mints an agent invite of this same shape, so one given alone is sent
    too, and the PDS says whether it names a principal.

  Either way the proof's `codeHash` = base64url(SHA-256(the normalized
  code)), unpadded; normalized means upper case with dashes and spaces
  removed (`normalize_code/1`, `code_hash/1`), as the PDS hashes `code`.

  A plain Town invite names no principal: the PDS spends it and makes that
  account active at once, and at_mcp can't tell one from an agent invite
  before sending. `signup/3` answers that account as it is (`status:
  "active"`, `principal: nil`), never as a join waiting for anyone; the
  caller decides what to do with it (`AtMcp.AccountSetup` keeps its key and
  says so: `plain_invite_made`).

  Everything outside (the helper, HTTP) comes in through `deps`, so the flow
  is tested without a network.
  """

  import Bitwise
  alias AtMcp.Effects.Failure

  # Crockford's base32: no I, L, O or U.
  @crockford ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"
  @code_length 12

  @doc "How long a code lives, in seconds."
  def code_lifetime_s, do: 24 * 3600

  @doc """
  A new code: 12 Crockford base32 characters (60 random bits), shown as
  `XXXX-XXXX-XXXX`.
  """
  def new_code do
    <<n::60, _::4>> = :crypto.strong_rand_bytes(8)

    for(i <- (@code_length - 1)..0//-1, do: Enum.at(@crockford, n >>> (i * 5) &&& 31))
    |> to_string()
    |> show_code()
  end

  @doc "A code as people read it: groups of 4 joined by dashes."
  def show_code(code) do
    code
    |> normalize_code()
    |> String.graphemes()
    |> Enum.chunk_every(4)
    |> Enum.map_join("-", &Enum.join/1)
  end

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

  # A Town invite as the PDS issues them (genInvCode: its hostname, dots as
  # dashes, then two groups of 5 base32 characters, as
  # delve-town-abcde-fghij), at most the 64 characters requestAgent's code
  # takes. Anything else is refused here, before a key is made; the PDS
  # decides whether an invite of this shape is usable.
  @invite_code ~r/\A[a-z0-9]+(-[a-z0-9]+)*-[a-z2-7]{5}-[a-z2-7]{5}\z/i

  @doc """
  Which kind of code `code` is: `:inbox` (12 Crockford base32 characters,
  from before agent invites), `:invite` (a Town invite, which an agent
  invite is), or `:invalid`.
  """
  def code_kind(code) when is_binary(code) do
    trimmed = String.trim(code)

    # The invite's shape first: an invite from a short hostname can be 12
    # Crockford characters once normalized (x-y-abcde-fghj2).
    cond do
      byte_size(trimmed) <= 64 and Regex.match?(@invite_code, trimmed) -> :invite
      code?(trimmed) -> :inbox
      true -> :invalid
    end
  end

  def code_kind(_), do: :invalid

  @doc """
  The code as `requestAgent` takes it: an inbox code normalized, an invite
  as written (trimmed), since the PDS matches Town invites as issued.
  """
  def code_to_send(code) do
    case code_kind(code) do
      :inbox -> normalize_code(code)
      _ -> String.trim(code)
    end
  end

  @doc "The hash a code record and a proof carry: base64url(SHA-256(normalized)), unpadded."
  def code_hash(code), do: hash(normalize_code(code))

  @doc "base64url(SHA-256(text)), unpadded: a plain invite's hash is over it as sent."
  def hash(text), do: Base.url_encode64(:crypto.hash(:sha256, text), padding: false)

  @doc """
  Signs the agent up at `service`: `opts` has `:handle` (full, lowercased),
  `:principal` (handle or DID; nil with an agent invite, which names its
  principal), `:code` (or nil) and `:key_file` (made if it isn't there; kept
  if it is, so a retry asks with the same key).

  Answers `%{did, handle, principal, principal_handle, login_key,
  fingerprint, status, expires_at}` (`principal`: the DID, read back from
  the PDS's join status when none was given, nil if it couldn't be read;
  `principal_handle` its handle then, from its PDS, else nil; `fingerprint`: the join's
  key code, over the DID the PDS answered and `login_key`, as
  `AtMcp.Pairing.join_code/2`), or a
  `Failure` whose `detail` names the refusal and whose message says what
  would change it.

  `deps`: `:helper` (the Spaces helper's call), `:get_json` (a GET answering
  decoded JSON or `{:error, {:http, status}}`) and `:post_json` (a POST
  answering decoded JSON or `{:error, {:http, status, body}}`).
  """
  def signup(service, opts, deps) do
    base = base(service)
    post = Map.get(deps, :post_json, &post_json/2)

    with {:ok, names} <- names(),
         :ok <- code_valid(opts[:code]),
         :ok <- note_valid(opts[:note]),
         {:ok, pds_did} <- pds_did(base, deps),
         {:ok, principal} <- principal_did(opts[:principal], base, deps),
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
        # Left out with an agent invite given alone: the invite names them.
        |> put_present("principal", principal)
        |> put_present("tosSignature", tos && tos["tosSignature"])
        |> put_present("code", opts[:code] && code_to_send(opts[:code]))
        # A few words for the principal, which the PDS copies into the join
        # request it writes; not bound by the proof, as a request's note isn't.
        |> put_present("note", opts[:note])

      case post.(base <> "/xrpc/" <> method, body) do
        # The same key, handle and principal again, for an account whose
        # request lapsed: the PDS is deleting it. A new key starts over.
        {:ok, %{"did" => "did:" <> _, "status" => "lapsed"}} ->
          {:error,
           Failure.new(:refused,
             detail: :join_lapsed,
             message:
               "Nothing was made: this key's earlier signup lapsed (nobody approved it within 7 days), and the PDS is deleting that account. Delete #{opts.key_file} and run setup again: a new key is made. The handle may stay taken until the old account is gone; choose another meanwhile."
           )}

        # Active at once: a plain Town invite, spent, and an account with no
        # principal; or the same key and handle again for that account,
        # whatever principal is named now. Answered as it is, never as a
        # join waiting for anyone: nobody approved it.
        {:ok, %{"did" => "did:" <> _ = did, "status" => "active"} = answer} ->
          {:ok,
           %{
             did: did,
             handle: String.downcase(opts.handle),
             principal: nil,
             login_key: did_key,
             fingerprint: AtMcp.Pairing.join_code(did, did_key),
             status: "active",
             expires_at: answer["expiresAt"],
             tos_hash: tos && tos["tosHash"]
           }}

        {:ok, %{"did" => "did:" <> _ = did} = answer} ->
          named = if is_nil(principal), do: principal_from_status(service, did, deps)

          {:ok,
           %{
             did: did,
             handle: String.downcase(opts.handle),
             principal: principal || named,
             login_key: did_key,
             fingerprint: AtMcp.Pairing.join_code(did, did_key),
             status: answer["status"] || "pendingApproval",
             expires_at: answer["expiresAt"],
             tos_hash: tos && tos["tosHash"]
           }
           # Who the invite named, by handle, for the operator to check: only
           # when no principal was given.
           |> put_present(:principal_handle, named && handle_of(base, named, deps))}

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

  # A DID's handle as its PDS says it (the invite's principal is hosted where
  # the invite was issued), or nil.
  defp handle_of(base, did, deps) do
    case deps.get_json.(
           base <> "/xrpc/com.atproto.repo.describeRepo?" <> URI.encode_query(repo: did)
         ) do
      # Only a handle its PDS says is correct (it resolves back to the DID):
      # otherwise the DID alone names them.
      {:ok, %{"did" => ^did, "handle" => handle, "handleIsCorrect" => true}}
      when is_binary(handle) ->
        handle

      _ ->
        nil
    end
  end

  # The principal an agent invite named, as the PDS's join status says it;
  # nil if it can't be read now (the waiting line then says "its
  # principal").
  defp principal_from_status(service, did, deps) do
    case status(service, did, deps) do
      {:ok, %{principal: "did:" <> _ = p}} -> p
      _ -> nil
    end
  end

  @doc """
  Where the agent `did` stands at `service`, read with no session:
  `%{status: "pendingApproval" | "lapsed" | "active", principal, expires_at}`.
  """
  def status(service, did, deps) do
    with {:ok, names} <- names() do
      url =
        base(service) <>
          "/xrpc/" <> names.agent <> ".getJoinStatus?" <> URI.encode_query(did: did)

      case deps.get_json.(url) do
        {:ok, %{"status" => s} = r} when s in ~w(pendingApproval lapsed active) ->
          {:ok, %{status: s, principal: r["principal"], expires_at: r["expiresAt"]}}

        {:ok, _} ->
          {:error,
           Failure.new(:indeterminate,
             detail: :unreadable_answer,
             message: "The PDS's answer about the join had no status it knows."
           )}

        {:error, {:http, s, %{"error" => "AccountNotFound"}}} ->
          {:error, account_gone(s)}

        {:error, {:http, s}} when s in [404, 501] ->
          {:error, status_not_served()}

        {:error, {:http, s, _}} when s in [404, 501] ->
          {:error, status_not_served()}

        {:error, {:http, s} = e} ->
          {:error, status_failure(s, e)}

        {:error, {:http, s, _} = e} ->
          {:error, status_failure(s, e)}

        {:error, _} ->
          {:error,
           Failure.new(:indeterminate,
             detail: :unreachable,
             message: "The PDS couldn't be reached to ask about the join. Try again shortly."
           )}
      end
    end
  end

  @doc """
  Whether the account `did` may start, for `AtMcp.Accounts.Operation`: `:ok`
  for one that isn't waiting here (`AtMcp.Join.Pending`) or that the PDS says
  is `active`; otherwise a refusal (`pending_approval`, `join_lapsed`) whose
  message is the one line every call to it answers, so it signs nothing in
  and writes nothing. An unreachable PDS is indeterminate, and the start is
  tried again as for any sign-in.
  """
  def held(did, service, get_json \\ &get_json/1) do
    case AtMcp.Join.Pending.get(did) do
      nil ->
        :ok

      entry ->
        case status(service, did, %{get_json: get_json}) do
          # Approved: the waiting record goes, so a later start asks
          # nothing and `setup NAME --cancel` can't take an approved
          # agent's key. One that can't be dropped now is dropped at the
          # next start.
          {:ok, %{status: "active"}} ->
            _ = AtMcp.Join.Pending.delete(did)
            :ok

          {:ok, %{status: "pendingApproval"} = s} ->
            {:error,
             Failure.new(:refused,
               detail: "pending_approval",
               message: pending_line(entry, s.expires_at || entry["expires_at"])
             )}

          {:ok, %{status: "lapsed"}} ->
            {:error,
             Failure.new(:refused,
               detail: "join_lapsed",
               message:
                 "This agent's join request to #{who(entry)} lapsed without approval, and the PDS deletes the account. Its operator signs it up again (at_mcp-accounts setup #{entry["id"] || "NAME"} --cancel, then setup again)."
             )}

          {:error, %Failure{kind: :refused} = f} ->
            {:error, %{f | detail: if(f.detail, do: to_string(f.detail), else: "join_unknown")}}

          {:error, f} ->
            {:error, f}
        end
    end
  end

  @doc """
  The one line said for an account waiting for its principal: who, until
  when, and the key code of the login key it signed up with (`fingerprint`
  in its waiting record), which they type on their approval card.
  """
  def pending_line(entry, expires_at) do
    "This agent is waiting for #{who(entry)} to approve it in the app" <>
      if(is_binary(expires_at), do: " (the request lapses at #{expires_at})", else: "") <>
      "." <>
      key_code_line(entry) <>
      " Nothing is signed in or written until then. Once they approve it, its operator runs at_mcp-accounts setup #{entry["id"] || "NAME"} --resume (or reload), and it starts."
  end

  @doc """
  What is said of the key code of a join's login key: the same
  `XXXX-XXXX` the principal types on the approval card, which Approve
  needs to match (`AtMcp.Pairing.join_code/2`: over the agent's DID and
  its did:key).
  "" for a waiting record that has none.
  """
  def key_code_line(%{"fingerprint" => code} = entry) when is_binary(code),
    do:
      " Key code: #{code}. Tell #{who(entry)} this code by another channel than the request: they type it on their approval card, and Approve works only when it matches."

  def key_code_line(_), do: ""

  defp who(%{"principal_handle" => "did:" <> _, "principal" => p}), do: p
  defp who(%{"principal_handle" => h}) when is_binary(h), do: "@" <> String.trim_leading(h, "@")
  defp who(%{"principal" => p}) when is_binary(p), do: p
  defp who(_), do: "its principal"

  defp account_gone(status),
    do:
      Failure.new(:refused,
        status: status,
        detail: :join_account_gone,
        message:
          "The PDS has no account with this DID any more: a join nobody approved lapses after 7 days, and the account is deleted. Forget it here (at_mcp-accounts setup NAME --cancel) and sign up again."
      )

  defp status_not_served,
    do:
      Failure.new(:refused,
        detail: :join_not_served,
        message:
          "This PDS doesn't say where a join stands (no getJoinStatus): it doesn't offer joining in the app yet."
      )

  # A rate limit or a timeout says nothing about the join: asked again.
  defp status_failure(s, _e),
    do:
      Failure.new(if(s in 400..499 and s not in [408, 429], do: :refused, else: :indeterminate),
        status: s,
        message: "The PDS answered #{s} when asked about the join."
      )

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

  defp code_valid(nil), do: :ok

  defp code_valid(code) do
    if code_kind(code) != :invalid,
      do: :ok,
      else:
        {:error,
         Failure.new(:refused,
           detail: :invalid_code,
           message:
             "Nothing was sent: that isn't a code. An agent invite is a Town invite, letters and digits joined by dashes (such as delve-town-abcde-fghij), from the principal's Create an agent or their make_code; an older code is 12 letters and digits, as XXXX-XXXX-XXXX. Check it with them."
         )}
  end

  # The principal as a DID: given as one, or a handle resolved at the PDS,
  # then at the network's AppView (a principal hosted elsewhere).
  defp principal_did(nil, _base, _deps), do: {:ok, nil}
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
  A plain JSON GET, for `status/3` and `held/3`: unlike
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
  # A retry of an invite signup (its key kept from a try whose answer was
  # lost) that the PDS answers InvalidCode: the first try may have made the
  # account and spent the invite, so the outcome isn't known, and the kept
  # key, maybe the account's only one, stays.
  defp signup_refusal(
         {:http, status, %{"error" => "InvalidCode"}},
         %{invite: true, retry: true} = opts
       ) do
    Failure.new(:indeterminate,
      status: status,
      detail: :signup_unknown,
      message:
        "The PDS says the invite is spent, and an earlier try with this key may be what spent it: whether the account was made isn't known. The key is kept at #{opts.key_file}; don't delete it: if the account was made, it is the account's only credential. Ask the PDS's operator whether an account was made for this handle; a new invite with the same key would be refused as KeyInUse if it was."
    )
  end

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

  defp said("InvalidCode", _, %{invite: true}),
    do:
      {:invalid_code,
       "the invite is unknown, used or expired. Ask for a new one (a Town invite, or a code from the person's Create an agent)."}

  defp said("InvalidCode", _, %{principal: p}) when is_binary(p),
    do:
      {:invalid_code,
       "the code is unknown, spent or expired (an agent invite is named for 7 days, an older code lives 24 hours). Ask the principal for a new one, or leave --code out to ask by handle alone."}

  defp said("InvalidCode", _, _),
    do:
      {:invalid_code,
       "the code is unknown, spent or expired: an agent invite is named for 7 days and spent once its agent is let in. Ask the person who gave it to you for a new one (their Create an agent, or make_code). An older 12-character code goes with its principal: add --principal HANDLE."}

  defp said("PrincipalMismatch", _, opts),
    do:
      {:principal_mismatch,
       "the code is an agent invite naming someone other than #{opts[:principal] || "the principal given"}. Leave --principal (and any \"for @handle\") out: the invite names who it is for. Or check with them which code is theirs."}

  defp said("InviteRequired", _, _),
    do:
      {:invite_required,
       "without a principal, the PDS needs an agent invite as the code, and this code isn't one. Give --code with the invite the person made for this agent; an older 12-character code goes with --principal HANDLE."}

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
       "#{opts[:principal] || "The person whose invite this is"} has declined this agent. Only they can lift that (in the app's Declined agents, or decline_request with undo); ask them by another channel first."}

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
