defmodule AtMcp.Pairing do
  @moduledoc """
  Pairs an agent this installation runs with a principal on the web, so the
  principal's own client creates the agent's account (`setup`) or gives a
  stopped agent a new key (`repair`).

  The agent's login key is made here and never leaves this machine. What
  goes to the web is a pairing link carrying the key's public half and a
  `loginKeyProof` the key signed: bound to the principal (`iss`), the name
  (`sub`: the handle for `createAgent`, the agent's DID for `enrollKey`),
  the PDS (`aud`) and the method (`lxm`), at most 5 minutes old and good
  once. So a link that leaks creates nothing for anyone but that principal,
  and only for a few minutes. While it waits, a new link is printed every
  4 minutes.

  How at_mcp learns the new account: it signs in with the key alone at the
  PDS (no `login_hint`). The PDS finds the account from the key's
  thumbprint, and the token's `sub` is its DID. Until the principal has
  acted, the key is unknown and each try is refused (`key_refused`).

  The PDS counts every signed sign-in against the address it comes from, a
  refused one too (30 per 5 minutes, 300 a day). So `setup` doesn't wait by
  signing in: it asks the PDS, with no credential, whether the agent's
  handle exists yet, and signs in once it does. A `repair` has nothing
  public to look at (enrolling a key changes no public record), so it signs
  in about once a minute.

  Everything outside (the helper, HTTP, time, output) comes in through
  `deps`, so the flow is tested without a network.
  """

  alias AtMcp.Effects.Failure

  @create "town.delve.agent.createAgent"
  @enroll "town.delve.agent.enrollKey"
  # The PDS takes a proof at most 5 minutes old; a new link comes a minute
  # before that, so the one on screen always has time left.
  @link_ms 4 * 60_000
  # The PDS allows 30 signed-authorize attempts per 5 minutes and 300 a day
  # from one address, for unknown keys as for known ones (the
  # `agent-authorization` rate-limit policy). A setup looks for its handle,
  # which costs no sign-in, every 5 s. A sign-in that can't wait on the
  # handle (a repair, or a PDS that doesn't say) is tried every minute: 5 per
  # 5 minutes, at most 30 over the default 30-minute wait. Each wait has up
  # to a quarter added at random, so many waiting don't come back together.
  @look_ms 5_000
  # A 400 from resolveHandle is read as "no such handle yet", but a PDS may
  # answer 400 for other reasons: a setup signs in at least this often
  # whatever the lookup says, so it never waits on a lookup that can't say.
  @fallback_ms 5 * 60_000
  @poll_ms 60_000
  @limited_ms 60_000
  # How often a wait looks for a cancel from another terminal.
  @nap_ms 250
  @limit_window_ms 5 * 60_000
  @default_wait_ms 30 * 60_000
  # Errors that waiting will not fix.
  @fatal ~w(preview_mismatch signed_authorize_unsupported tos_changed file_corrupt file_insecure)

  @type deps :: %{
          required(:helper) => (String.t(), map() -> {:ok, map()} | {:error, term()}),
          required(:get_json) => (String.t() -> {:ok, map()} | {:error, term()}),
          optional(:say) => (String.t() -> any()),
          optional(:sleep) => (non_neg_integer() -> any()),
          optional(:jitter) => (non_neg_integer() -> non_neg_integer()),
          optional(:now_ms) => (-> integer())
        }

  @doc """
  Makes a key, prints links to `<web>/agents/new` until the principal has
  created the account, and answers the account it signed in to.

  `opts`: `:principal` (handle or DID), `:name` (a bare name, completed with
  the PDS's first handle domain) or `:handle` (a full handle), `:service`
  (the PDS URL), `:key_file` (where the new key goes; it must not exist),
  `:scope`, `:web_origin`, and `:wait_ms`.
  """
  def setup(opts, deps) do
    deps = defaults(deps)
    deps.say.("Contacting #{opts.service}, the server the agent's account is made on.")

    # Anything refused before the key is made, on a new pairing, is
    # `before_link`: nothing was made or shown, and the caller removes the
    # record it just wrote. A resumed one keeps its record and key.
    with {:ok, server} <- describe(opts.service, deps) |> pre_key(opts),
         {:ok, handle} <- agent_handle(opts, server) |> pre_key(opts),
         :ok <- handle_allowed(handle, server, opts, deps),
         {:ok, principal} <- resolve(opts.principal, opts.service, deps) |> pre_key(opts),
         {:ok, key} <- key(opts, deps) |> pre_key(opts) do
      proof = %{iss: principal, sub: handle, aud: server["did"], lxm: @create}

      link = fn proof_jwt ->
        opts.web_origin <>
          "/agents/new#" <>
          URI.encode_query(
            v: 1,
            key: key["didKey"],
            proof: proof_jwt,
            handle: handle,
            principal: principal
          )
      end

      # Said just before the first link, so a resumed run that finds the
      # agent at its first look asks for no code.
      opts = Map.put(opts, :announce, fn -> announce(opts, key, deps) end)
      intro = "Open this link signed in as #{opts.principal}, and create the agent @#{handle}:"
      opts = Map.put(opts, :ready?, fn -> handle_made(handle, opts.service, deps) end)

      with {:ok, did} <- await(Map.put(opts, :intro, intro), proof, link, opts.service, deps) do
        {:ok,
         %{
           did: did,
           handle: handle,
           principal: principal,
           login_key: key["didKey"],
           fingerprint: fingerprint(key["didKey"]),
           confirmed: confirmed?(did, principal, deps)
         }}
      end
    end
  end

  @doc """
  Makes a new key for a stopped agent, prints links to
  `<web>/agents/<did>/start` until its principal has enrolled it, and
  answers once the agent signs in with it. The old key is not touched; the
  caller replaces it after this succeeds.

  `opts`: `:did`, `:service`, `:key_file` (the new key's path; it must not
  exist), `:principal` (optional: by default the one ident.link confirms),
  `:scope`, `:web_origin`, `:wait_ms`.
  """
  def repair(opts, deps) do
    deps = defaults(deps)

    with {:ok, server} <- describe(opts.service, deps) |> pre_key(opts),
         {:ok, principal} <- repair_principal(opts, deps) |> pre_key(opts),
         {:ok, key} <- key(opts, deps) |> pre_key(opts) do
      proof = %{iss: principal, sub: opts.did, aud: server["did"], lxm: @enroll}

      link = fn proof_jwt ->
        opts.web_origin <>
          "/agents/" <>
          opts.did <>
          "/start#" <> URI.encode_query(v: 1, key: key["didKey"], proof: proof_jwt)
      end

      # Said just before the first link, so a resumed run that finds the
      # agent at its first look asks for no code.
      opts = Map.put(opts, :announce, fn -> announce(opts, key, deps) end)

      intro =
        "Open this link signed in as the agent's principal (#{given_or(opts, principal)}) to start it again:"

      with {:ok, did} <- await(Map.put(opts, :intro, intro), proof, link, opts.did, deps) do
        {:ok,
         %{
           did: did,
           principal: principal,
           login_key: key["didKey"],
           fingerprint: fingerprint(key["didKey"])
         }}
      end
    end
  end

  # Prints a link, then waits for the account (see `loop/8`); a fresh link every
  # 4 minutes; gives up after `wait_ms`.
  defp await(opts, proof, link, account, deps) do
    # What tell_failure/2 has said, for this wait only.
    Process.delete({__MODULE__, :told})
    start = deps.now_ms.()
    deadline = start + Map.get(opts, :wait_ms, @default_wait_ms)
    # One sign-in before any link. Resuming, the account may already exist
    # (the principal acted after at_mcp stopped waiting, or an answer was
    # lost). New, a PDS that doesn't offer sign-in by key says so now, before
    # a principal is sent a link that could only make an agent nothing can
    # sign in as: `{:before_link, failure}`, and nothing was shown to anyone.
    case try_login(opts, account, deps) do
      {:ok, _} = found ->
        found

      {:error, %Failure{detail: "file_missing"}} ->
        {:error, :pairing_cancelled}

      {:error, %Failure{detail: code} = failure} when code in @fatal ->
        if Map.get(opts, :resume), do: {:error, failure}, else: {:error, {:before_link, failure}}

      {:error, %Failure{detail: "rate_limited"} = failure} ->
        wait = limited_wait(failure, @poll_ms)
        nap(limited_nap(wait, deadline, deps), opts, deps)
        loop(opts, proof, link, account, deps, deadline, nil, {:limited, wait})

      {:error, failure} ->
        tell_failure(failure, deps)
        loop(opts, proof, link, account, deps, deadline, nil, @poll_ms)

      _ ->
        loop(opts, proof, link, account, deps, deadline, nil, @poll_ms)
    end
  end

  # While it waits, the key is refused until the agent exists or its key is
  # enrolled (key_refused): that is the wait itself. Anything else is a
  # failure the operator can act on, said once each, as it keeps waiting.
  defp tell_failure(%Failure{detail: "key_refused"}, _deps), do: :ok

  defp tell_failure(failure, deps) do
    said = failure_said(failure)

    if Process.get({__MODULE__, :told}) != said do
      Process.put({__MODULE__, :told}, said)

      deps.say.(
        "The new key's sign-in failed: #{said}. Still waiting; if this doesn't pass, fix it and run the same command again."
      )
    end

    :ok
  end

  defp failure_said(%Failure{message: m}) when is_binary(m) and m != "", do: m
  defp failure_said(%Failure{detail: d}) when not is_nil(d), do: to_string(d)
  defp failure_said(other), do: inspect(other)

  defp try_login(opts, account, deps) do
    Process.put({__MODULE__, :signed_at}, deps.now_ms.())

    case deps.helper.("oauth.login", %{
           account: account,
           keyFile: opts.key_file,
           scope: opts.scope
         }) do
      {:ok, %{"did" => did}} ->
        _ = deps.helper.("oauth.logout", %{did: did})
        {:ok, did}

      other ->
        other
    end
  end

  # A new key, or, resuming, the one the pending pairing kept.
  defp key(%{resume: true} = opts, deps),
    do: deps.helper.("key.public", %{keyFile: opts.key_file})

  defp key(opts, deps), do: deps.helper.("key.generate", %{keyFile: opts.key_file})

  defp announce(opts, key, deps) do
    if Map.get(opts, :resume),
      do: deps.say.("Resuming the pairing started earlier, with the same key."),
      else: deps.say.("Made the agent's login key. It stays on this machine.")

    deps.say.(
      "Key code: #{fingerprint(key["didKey"])}. Enter this code on the page: it tells the principal the link is for this key."
    )
  end

  @doc """
  A join request's key code (`town.delve.agent.requestAgent` naming a
  principal): the same form over `"<agent DID>|<did:key>"`, as the web
  computes it from `getJoinStatus`. The DID is made by the server after the
  key is fixed, so the 40-bit code can't be ground offline from the public
  key alone, as the key-only form can once `getJoinStatus` shows the key.
  """
  def join_fingerprint(did, did_key), do: fingerprint(did <> "|" <> did_key)

  @doc """
  A short fingerprint of a login key, for a person to compare on two
  screens: the first 8 characters of the base32 (RFC 4648, no padding) of
  the SHA-256 of its did:key string, as `XXXX-XXXX`. The web page computes
  the same from the link's `key`.
  """
  def fingerprint(did_key) do
    <<a::binary-size(4), b::binary-size(4), _::binary>> =
      Base.encode32(:crypto.hash(:sha256, did_key), padding: false)

    a <> "-" <> b
  end

  @doc "The handle an account's DID document names (its `at://` alias), or nil."
  def handle_of(did, deps) do
    case did_doc(did, defaults(deps)) do
      {:ok, %{} = doc} ->
        Enum.find_value(doc["alsoKnownAs"] || [], fn
          "at://" <> h -> h
          _ -> nil
        end)

      _ ->
        nil
    end
  end

  @doc "The PDS an account's DID document names, for `repair` on a machine that has only the DID."
  # A document that couldn't be read (the directory unreachable, or no such
  # DID there) is said as that, apart from one that names no PDS.
  def service_of(did, deps) do
    case did_doc(did, deps) do
      {:ok, %{} = doc} ->
        case pds_endpoint(doc) do
          url when is_binary(url) ->
            handle =
              Enum.find_value(doc["alsoKnownAs"] || [], fn
                "at://" <> h -> h
                _ -> nil
              end)

            {:ok, %{service: url, handle: handle}}

          _ ->
            {:error, :unresolvable_did}
        end

      {:error, :unsupported_did} ->
        {:error, :unresolvable_did}

      {:error, reason} ->
        {:error, {:did_unreadable, directory(did), reason}}

      _ ->
        {:error, :unresolvable_did}
    end
  end

  defp directory("did:plc:" <> _),
    do: Application.get_env(:at_mcp, :plc_url) || "https://plc.directory"

  defp directory("did:web:" <> host), do: URI.decode(host)
  defp directory(_), do: "its directory"

  # `wait` is the pause after a refused try: a minute, or after a 429 from
  # the PDS, its Retry-After, or a minute doubling up to its 5-minute window,
  # back to a minute once a try is answered. A setup signs in only once its
  # handle exists (`ready?`), looking every 5 s.
  defp loop(opts, proof, link, account, deps, deadline, minted_at, wait) do
    now = deps.now_ms.()

    cond do
      Map.get(opts, :cancelled?, fn -> false end).() ->
        {:error, :pairing_cancelled}

      now >= deadline ->
        {:error, :pairing_timeout}

      minted_at == nil or now - minted_at >= @link_ms ->
        mint = fn ->
          case deps.helper.("key.prove", Map.put(proof, :keyFile, opts.key_file)) do
            {:ok, %{"proof" => jwt}} -> {:ok, jwt}
            other -> other
          end
        end

        # The caller's `linking` makes it under the pairing's lock and records
        # it before it is shown, so a cancel keeps the key while it works;
        # a pairing cancelled meanwhile gets no link.
        show = fn jwt ->
          if minted_at == nil do
            Map.get(opts, :announce, fn -> :ok end).()
            deps.say.(opts.intro)
          end

          deps.say.(link.(jwt))
          if minted_at, do: deps.say.("(The link above replaces the earlier one.)")
        end

        # Shown inside `linking` too, under the lock: no link appears after
        # a cancel has answered.
        linking =
          Map.get(opts, :linking, fn mint, show ->
            with {:ok, jwt} <- mint.(),
                 do:
                   (
                     show.(jwt)
                     {:ok, jwt}
                   )
          end)

        case linking.(mint, show) do
          {:ok, _jwt} ->
            loop(opts, proof, link, account, deps, deadline, now, wait)

          {:error, :pairing_cancelled} ->
            {:error, :pairing_cancelled}

          # The pending key is gone: the pairing was cancelled while this
          # waited (setup --cancel), from another terminal.
          {:error, %Failure{detail: "file_missing"}} ->
            {:error, :pairing_cancelled}

          {:error, _} = error ->
            error
        end

      not_yet?(opts, now) ->
        nap(jitter(@look_ms, deps), opts, deps)
        loop(opts, proof, link, account, deps, deadline, minted_at, wait)

      true ->
        case try_login(opts, account, deps) do
          {:ok, _} = found ->
            found

          {:error, %Failure{detail: "file_missing"}} ->
            {:error, :pairing_cancelled}

          {:error, %Failure{detail: code}} = error when code in @fatal ->
            error

          {:error, %Failure{detail: "rate_limited"} = failure} ->
            backoff = limited_wait(failure, wait)

            # The same line as reload and a client get (AtMcp.Accounts.Unavailable):
            # whose limit it met, and the wait it gave (at most a day), not
            # this command's own next look, which is never more than 5 minutes.
            deps.say.(
              AtMcp.Accounts.Unavailable.limited_sentence(
                failure,
                failure.status,
                said_wait(failure, backoff)
              ) <>
                " Still waiting."
            )

            nap(limited_nap(backoff, deadline, deps), opts, deps)
            loop(opts, proof, link, account, deps, deadline, minted_at, {:limited, backoff})

          {:error, failure} ->
            tell_failure(failure, deps)
            nap(jitter(@poll_ms, deps), opts, deps)
            loop(opts, proof, link, account, deps, deadline, minted_at, @poll_ms)
        end
    end
  end

  # How long to wait after a sign-in was limited: what the PDS (or at_mcp's
  # own budget) said, else a minute doubling up to the PDS's window; with
  # jitter added by the caller's nap.
  # Never longer than the PDS's 5-minute window at a time: a longer wait
  # is waited out in steps (the helper holds sign-ins meanwhile), so a
  # wrong value can't hold the command past its deadline.
  defp limited_wait(%Failure{retry_after: s}, _wait) when is_integer(s) and s > 0,
    do: min(s * 1000, @limit_window_ms)

  defp limited_wait(_failure, {:limited, ms}), do: min(ms * 2, @limit_window_ms)

  defp limited_wait(_failure, _wait), do: @limited_ms

  # The wait a held sign-in was given, in seconds, as said: the limit's own
  # (at most a day, the PDS's longest), or this command's when it gave none.
  defp said_wait(%Failure{retry_after: s}, _backoff) when is_integer(s) and s > 0,
    do: min(s, 86_400)

  defp said_wait(_failure, backoff), do: div(backoff, 1000)

  defp jitter(ms, deps), do: deps.jitter.(ms)

  # The pause after a limited sign-in: the wait with jitter, never past the
  # PDS's 5-minute window, nor past the deadline as it stands now (after the
  # sign-in that was limited, not before it).
  defp limited_nap(wait, deadline, deps),
    do: jitter(wait, deps) |> min(@limit_window_ms) |> min(max(deadline - deps.now_ms.(), 0))

  # Whether a setup should keep looking, not sign in: its handle doesn't
  # exist yet. When the PDS can't say, sign in (once a minute).
  defp not_yet?(opts, now) do
    case Map.get(opts, :ready?) do
      nil ->
        false

      ready? ->
        now - Process.get({__MODULE__, :signed_at}, now) < @fallback_ms and ready?.() == :no
    end
  end

  # Whether the agent's account exists yet, from the PDS's public
  # resolveHandle: no credential, so no sign-in is spent on it. `:yes` once
  # it names a DID, `:no` while the PDS says it has no such handle (400),
  # `:unknown` otherwise. A 400 isn't only "no such handle", so `not_yet?/2`
  # still signs in every `@fallback_ms`.
  defp handle_made(handle, service, deps) do
    url =
      String.trim_trailing(service, "/") <>
        "/xrpc/com.atproto.identity.resolveHandle?" <> URI.encode_query(handle: handle)

    case deps.get_json.(url) do
      {:ok, %{"did" => "did:" <> _}} -> :yes
      {:error, {:http, 400}} -> :no
      _ -> :unknown
    end
  end

  # A pause between looks. Given a way to see a cancel, it looks every
  # 250 ms, so a cancel from another terminal stops the wait within a
  # second rather than at the next sign-in; the loop then says so.
  defp nap(ms, opts, deps) do
    case Map.fetch(opts, :cancelled?) do
      {:ok, cancelled?} -> nap_until(ms, cancelled?, deps)
      :error -> deps.sleep.(ms)
    end
  end

  defp nap_until(ms, cancelled?, deps) do
    cond do
      ms <= 0 or cancelled?.() ->
        :ok

      true ->
        step = min(ms, @nap_ms)
        deps.sleep.(step)
        nap_until(ms - step, cancelled?, deps)
    end
  end

  @doc """
  Whether a pending pairing's key already signs in: `{:ok, did}` when the
  account it was for exists (or its key is enrolled); `:refused` when the
  PDS refuses the key, which it does alike for a key no agent has and for
  an agent made with it and then stopped, so it doesn't show that none was
  made; `{:error, failure}` when it couldn't be told.
  `account` is the agent's DID for a repair, the PDS URL for a setup.
  """
  def signs_in(account, key_file, scope, deps) do
    case try_login(%{key_file: key_file, scope: scope}, account, deps) do
      {:ok, did} -> {:ok, did}
      {:error, %Failure{detail: "key_refused"}} -> :refused
      {:error, %Failure{detail: "file_missing"}} -> :refused
      other -> {:error, other}
    end
  end

  # The PDS's own rules for a handle it gives, checked before any key or
  # link is made, so a principal never acts on a link the PDS would refuse:
  # the handle's syntax, one of its handle domains, and, for the part before
  # it, the reference PDS's limits (no dots, 3 to 18 characters). Then
  # whether someone has it already, where the PDS can say. The PDS still has
  # the last word when the account is created.
  # Resuming, the handle was checked when the pairing started, and the
  # agent made since may hold it: nothing about the handle is looked at, and
  # the first look is a sign-in with the kept key (`await/5`), which finds
  # that agent. A resumed run never answers `before_link`, and a discard
  # needs the record to show no link was ever printed (`Pending.discard/2`).
  defp handle_allowed(_handle, _server, %{resume: true}, _deps), do: :ok

  defp handle_allowed(handle, server, opts, deps) do
    domains =
      for d <- server["availableUserDomains"] || [], is_binary(d), do: String.downcase(d)

    with :ok <- handle_syntax(handle),
         {:ok, domain, front} <- handle_domain(handle, domains),
         :ok <- handle_front(front, domain) do
      handle_free(handle, opts.service, deps)
    else
      {:error, reason} -> {:error, {:before_link, reason}}
    end
  end

  # The reference PDS's reserved names (vendored; licenses/lexicons/NOTICE.md).
  # Its length limits (3 to 18 before the domain) are in its code only:
  # describeServer doesn't say them, so they are the reference PDS's here.
  @external_resource Path.join(__DIR__, "pairing/reserved_handles.txt")
  @reserved Path.join(__DIR__, "pairing/reserved_handles.txt")
            |> File.read!()
            |> String.split("\n", trim: true)
            |> Enum.reject(&String.starts_with?(&1, "#"))
            |> MapSet.new()

  @handle ~r/^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$/

  defp handle_syntax(handle) do
    if byte_size(handle) <= 253 and Regex.match?(@handle, handle),
      do: :ok,
      else: {:error, {:handle_refused, "Invalid handle: #{handle} is not a valid handle"}}
  end

  # The longest domain the handle ends with, as the PDS would take it: of
  # ".delve.town" and ".town", "a.delve.town" is under ".delve.town".
  defp handle_domain(handle, domains) do
    domains
    |> Enum.filter(&String.ends_with?(handle, "." <> String.trim_leading(&1, ".")))
    |> Enum.max_by(&byte_size(String.trim_leading(&1, ".")), fn -> nil end)
    |> case do
      # A PDS that lists no handle domain: a full --handle is its to judge.
      nil when domains == [] ->
        {:ok, nil, nil}

      nil ->
        {:error,
         {:handle_refused,
          "Unsupported handle domain: this server gives handles under #{Enum.map_join(domains, " or ", &dotted/1)}"}}

      domain ->
        domain = dotted(domain)
        {:ok, domain, binary_part(handle, 0, byte_size(handle) - byte_size(domain))}
    end
  end

  defp dotted(domain), do: "." <> String.trim_leading(domain, ".")

  defp handle_front(nil, _domain), do: :ok

  defp handle_front(front, domain) do
    cond do
      String.contains?(front, ".") ->
        {:error,
         {:handle_refused,
          "Invalid characters in handle: only letters, digits and hyphens before #{domain}"}}

      String.length(front) < 3 ->
        {:error, {:handle_refused, "Handle too short: at least 3 characters before #{domain}"}}

      String.length(front) > 18 ->
        {:error, {:handle_refused, "Handle too long: at most 18 characters before #{domain}"}}

      MapSet.member?(@reserved, front) ->
        {:error,
         {:handle_refused, "Reserved handle: #{front}#{domain} is a name the PDS keeps back"}}

      true ->
        :ok
    end
  end

  # resolveHandle at the PDS finds an account that already has the handle;
  # a 400 (the reference PDS's "Unable to resolve handle") is one nobody
  # has. Anything else can't tell: said, and left to the PDS when the
  # account is created, so it reads neither as taken nor silently as free.
  defp handle_free(handle, service, deps) do
    url =
      String.trim_trailing(service, "/") <>
        "/xrpc/com.atproto.identity.resolveHandle?" <> URI.encode_query(handle: handle)

    case deps.get_json.(url) do
      {:ok, %{"did" => "did:" <> _}} ->
        {:error,
         {:before_link,
          {:handle_refused, "Handle already taken: @#{handle} belongs to another account"}}}

      {:error, {:http, 400}} ->
        :ok

      other ->
        deps.say.(
          "Couldn't check whether @#{handle} is free (#{unchecked(other)}); the PDS checks when the agent is created, and says so then if it's taken."
        )

        :ok
    end
  end

  defp unchecked({:error, {:http, status}}), do: "the PDS answered #{status}"
  defp unchecked({:error, reason}) when is_atom(reason), do: to_string(reason)
  defp unchecked({:ok, _}), do: "its answer named no account"
  defp unchecked(_), do: "no answer"

  defp pre_key({:error, {:before_link, _}} = refused, _opts), do: refused

  defp pre_key({:error, reason}, opts) do
    if Map.get(opts, :resume), do: {:error, reason}, else: {:error, {:before_link, reason}}
  end

  defp pre_key(result, _opts), do: result

  defp describe(service, deps) do
    base = service |> String.trim_trailing("/")

    case deps.get_json.(base <> "/xrpc/com.atproto.server.describeServer") do
      {:ok, %{"did" => "did:" <> _} = server} -> {:ok, server}
      _ -> {:error, :unreadable_server}
    end
  end

  defp agent_handle(%{handle: handle}, _server) when is_binary(handle),
    do: {:ok, String.downcase(handle)}

  defp agent_handle(%{name: name}, server) when is_binary(name) do
    case server["availableUserDomains"] do
      [domain | _] when is_binary(domain) ->
        {:ok, String.downcase(name <> "." <> String.trim_leading(domain, "."))}

      _ ->
        {:error, :no_handle_domain}
    end
  end

  defp agent_handle(_, _), do: {:error, :usage}

  defp resolve("did:" <> _ = did, _service, _deps), do: {:ok, did}

  # The PDS first, then the network's AppView: a PDS may not resolve a
  # handle hosted elsewhere that the AppView knows.
  defp resolve(handle, service, deps) do
    handle = String.trim_leading(handle, "@")

    [String.trim_trailing(service, "/"), appview_base()]
    |> Enum.reject(&is_nil/1)
    |> Enum.find_value({:error, :principal_not_found}, fn base ->
      url =
        base <> "/xrpc/com.atproto.identity.resolveHandle?" <> URI.encode_query(handle: handle)

      case deps.get_json.(url) do
        {:ok, %{"did" => "did:" <> _ = did}} -> {:ok, did}
        _ -> nil
      end
    end)
  end

  defp appview_base do
    case AtMcp.Network.appview_url() do
      url when is_binary(url) -> url |> String.trim_trailing("/") |> String.trim_trailing("/xrpc")
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The principal as given (a handle, say), else the DID it resolved to.
  # The principal as it was given (a handle, say), beside the DID it is.
  defp given_or(%{principal: p}, did) when is_binary(p) and p != did, do: "#{p}, #{did}"
  defp given_or(_opts, did), do: did

  defp repair_principal(%{principal: p} = opts, deps) when is_binary(p),
    do: resolve(p, opts.service, deps)

  defp repair_principal(opts, deps) do
    case principals(opts.did, deps) do
      [principal | _] -> {:ok, principal}
      [] -> {:error, :no_confirmed_principal}
    end
  end

  @doc """
  The principals ident.link confirms for `did`: each `agent-of` its DID
  document names whose endorsement of it exists.
  """
  def principals(did, deps) do
    deps = defaults(deps)

    with {:ok, doc} <- did_doc(did, deps) do
      for "https://ident.link/agent-of/" <> p <- doc["alsoKnownAs"] || [],
          endorsed?(p, did, deps),
          do: p
    else
      _ -> []
    end
  end

  # The PDS writes the endorsement for a principal it hosts; another
  # principal's client writes it just after createAgent. So a few looks.
  defp confirmed?(did, principal, deps, tries \\ 3) do
    cond do
      principal in principals(did, deps) ->
        true

      tries > 1 ->
        deps.sleep.(2_000)
        confirmed?(did, principal, deps, tries - 1)

      true ->
        false
    end
  end

  defp endorsed?(principal, agent, deps) do
    with {:ok, doc} <- did_doc(principal, deps),
         pds when is_binary(pds) <- pds_endpoint(doc),
         {:ok, %{"value" => %{"agent" => ^agent}}} <-
           deps.get_json.(
             String.trim_trailing(pds, "/") <>
               "/xrpc/com.atproto.repo.getRecord?" <>
               URI.encode_query(
                 repo: principal,
                 collection: "link.ident.endorsement",
                 rkey: agent
               )
           ) do
      true
    else
      _ -> false
    end
  end

  defp did_doc("did:plc:" <> _ = did, deps) do
    plc = Application.get_env(:at_mcp, :plc_url) || "https://plc.directory"
    deps.get_json.(String.trim_trailing(plc, "/") <> "/" <> did)
  end

  defp did_doc("did:web:" <> host, deps) do
    host = URI.decode(host)
    scheme = if String.starts_with?(host, "localhost"), do: "http", else: "https"
    deps.get_json.("#{scheme}://#{host}/.well-known/did.json")
  end

  defp did_doc(_, _), do: {:error, :unsupported_did}

  defp pds_endpoint(doc) do
    Enum.find_value(doc["service"] || [], fn
      %{"id" => id, "serviceEndpoint" => url} when id in ["#atproto_pds", "atproto_pds"] -> url
      _ -> nil
    end)
  end

  defp defaults(deps) do
    deps
    |> Map.put_new(:say, &IO.puts(:stderr, &1))
    |> Map.put_new(:sleep, &Process.sleep/1)
    |> Map.put_new(:jitter, fn ms -> ms + :rand.uniform(div(ms, 4) + 1) - 1 end)
    |> Map.put_new(:now_ms, fn -> System.monotonic_time(:millisecond) end)
  end

  @doc "A plain JSON GET, for `deps.get_json`."
  def get_json(url) do
    case Req.get(url, retry: false, decode_body: false, receive_timeout: 10_000) do
      {:ok, %{status: 200, body: body}} -> Jason.decode(body)
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, reason} -> {:error, reason}
    end
  end
end
