defmodule AtMcp.Spaces.Login do
  @moduledoc """
  An account's OAuth session, approved by its own login key, as a proto_rune
  session every tool can use.

  The Spaces helper holds the session and its refresh token. This module asks
  it for the current access token and the session's DPoP key
  (`oauth.credentials`) and builds a `ProtoRune.Atproto.OAuth.Session`, which
  signs each request with a DPoP proof and retries once on a new DPoP nonce.

  - **Expiry:** the session keeps the expiry the helper gave. `expiring?/1`
    is true from #{30} seconds before it, and `AtMcp.Effects` then gets a
    fresh session before the next call, so no access token is used past
    that expiry.
  - **Refused tokens:** a request refused as an invalid token is an
    `auth_refused` failure, which `AtMcp.Effects` recovers by `refresh/1`
    (a forced refresh in the helper) and retries once.
  - **Re-login:** a loopback client's session lasts two weeks. When the
    helper cannot refresh it, it logs in again with the account's key, and
    says so in the log. Only a refusal of the key itself (a principal
    revoked the agent or replaced its key) ends in `auth_refused`, with a
    message saying so.
  """

  alias AtMcp.Effects.Failure
  alias AtMcp.Spaces.Helper
  alias ProtoRune.Atproto.OAuth.Session

  @margin_seconds 30

  @doc "Logs in with `opts[:key_file]` (and `:handle`, `:expected_did` or `:did`)."
  def login(opts) do
    did = opts[:did] || opts[:expected_did]

    # By DID when it is known: it resolves through the PLC directory, with no
    # handle lookup to go wrong.
    relogin = %{
      account: did || opts[:handle],
      keyFile: opts[:key_file],
      scope: opts[:scope] || AtMcp.Spaces.scope_for(did, opts[:service]),
      # A login its operator asked for: not held by at_mcp's own budget.
      priority: opts[:priority] == true
    }

    result =
      if is_binary(did) do
        # `refresh: true`: refreshed first, never a kept session's token as
        # it is (one the PDS may have revoked); signed in again with the key
        # when the refresh is refused.
        Helper.call("oauth.credentials", %{
          did: did,
          relogin: relogin,
          refresh: opts[:refresh] == true
        })
      else
        with {:ok, %{"did" => did}} <- Helper.call("oauth.login", relogin),
             do: Helper.call("oauth.credentials", %{did: did})
      end

    with {:ok, creds} <- lexicon_missing(result) |> note_widen(did) do
      # A session established anew: the town AppView hears of its inbox again.
      AtMcp.Spaces.InboxTokens.renewed(creds["did"])
      {:ok, session(creds, opts[:handle])}
    end
  end

  @doc """
  A sign-in the PDS refused because it couldn't resolve the lexicon of a
  permission at_mcp asks for (its OAuth provider answers 400
  `invalid_request`, "Unable to resolve Lexicon schema <nsid>"): said as
  that, with what fixes it, since no retry or other key helps. On the town
  network this is the agent inbox's (`town.delve.agent.inbox`), which the
  town's lexicon authority publishes before a release that asks for it.
  """
  def lexicon_missing({:error, %Failure{} = f} = error) do
    text = (f.message || "") <> " " <> to_string(f.detail || "")

    case Regex.run(~r/Unable to resolve Lexicon schema ([A-Za-z0-9.-]+)/, text) do
      [_, nsid] ->
        {:error,
         %{
           f
           | kind: :refused,
             detail: :scope_lexicon_missing,
             message:
               "The PDS refused this sign-in: it can't resolve the lexicon for #{nsid}, a permission at_mcp #{AtMcp.MCP.Server.server_info().version} asks for. Its operator publishes that lexicon (the town's lexicons) to the PDS's lexicon authority; until then key sign-ins fail. Nothing is wrong with the key."
         }}

      _ ->
        error
    end
  end

  def lexicon_missing(result), do: result

  @doc "A fresh session for `stale`'s account: the helper refreshes first."
  def refresh(%Session{did: did, handle: handle}) do
    with {:ok, creds} <- credentials(did, refresh: true), do: {:ok, session(creds, handle)}
  end

  @doc """
  The helper's credentials for `did`, with the account's key to log in again
  if the session is lost, when the accounts file names one.
  """
  def credentials(did, opts \\ []) do
    params = %{did: did, refresh: Keyword.get(opts, :refresh, false)}

    params =
      case relogin_for(did) do
        nil -> params
        relogin -> Map.put(params, :relogin, relogin)
      end

    Helper.call("oauth.credentials", params) |> note_widen(did)
  end

  @doc """
  Why the sign-in for the permissions this release asks for was refused for
  `did`, or nil. The helper signs a key account in again at start and reload
  when its session was asked for less (an upgrade that needs more); when the
  PDS refuses that, the account keeps the session it has and works with what
  it holds, and the helper says why (`widenRefused`), until a sign-in works.
  """
  def widen_refused(did) when is_binary(did),
    do: :persistent_term.get({__MODULE__, :widen_refused, did}, nil)

  def widen_refused(_), do: nil

  @doc """
  `widen_refused/1` as get_account_context says it: what was refused, why
  (the PDS's text, one line of at most 400 characters), and that the account
  keeps working with what it had.
  """
  def widen_notice(did) do
    case widen_refused(did) do
      nil ->
        nil

      why ->
        "The sign-in for the permissions this at_mcp release asks for was refused (" <>
          why <>
          "). This account keeps working with the session it had: what needs the new permissions (the agent inbox, approving requests, codes, starting agents) is refused until a sign-in works. at_mcp tries the sign-in again after an hour, or when it is restarted."
    end
  end

  # Kept per DID, written only when it changes (rarely: an upgrade).
  defp note_widen({:ok, %{} = creds} = result, did) do
    did = creds["did"] || did

    if is_binary(did) do
      key = {__MODULE__, :widen_refused, did}
      now = said(creds["widenRefused"])

      cond do
        :persistent_term.get(key, nil) == now -> :ok
        is_nil(now) -> :persistent_term.erase(key)
        true -> :persistent_term.put(key, now)
      end
    end

    result
  end

  defp note_widen(result, _did), do: result

  # Server-written text for the model's context: one line, no control
  # characters, at most 400 characters (as the helper keeps it too).
  defp said(text) when is_binary(text) do
    flat =
      text
      |> String.replace(~r/[\x{0}-\x{1f}\x{7f}-\x{9f}\x{2028}\x{2029}]+/u, " ")
      |> String.trim()

    case flat do
      "" -> nil
      flat -> if String.length(flat) > 400, do: String.slice(flat, 0, 399) <> "…", else: flat
    end
  end

  defp said(_), do: nil

  defp relogin_for(did) do
    case AtMcp.AccountConfig.with_key(did) do
      {:ok, account} ->
        %{
          account: did,
          keyFile: account["key_file"],
          scope: AtMcp.Spaces.scope_for(did, account["service"])
        }

      _ ->
        path = AtMcp.Spaces.key_path(did)

        if File.exists?(path),
          do: %{account: did, keyFile: path, scope: AtMcp.Spaces.scope_for(did)},
          else: nil
    end
  end

  @doc """
  A new session for `did`, logged in with its key for the scope it needs
  now (`AtMcp.Spaces.scope_for/2`), and its credentials: for an account whose
  needs changed while it ran, such as becoming a principal.
  """
  def fresh(did) do
    case relogin_for(did) do
      nil ->
        {:error,
         Failure.new(:refused, detail: :no_login_key, message: "No login key for #{did}.")}

      relogin ->
        with {:ok, %{"did" => ^did}} <- Helper.call("oauth.login", relogin),
             {:ok, creds} <- Helper.call("oauth.credentials", %{did: did}) do
          AtMcp.Spaces.InboxTokens.renewed(did)
          {:ok, creds}
        end
    end
  end

  @doc """
  A one-off session for `did`, signed in with its key for the scope it
  needs now plus `extra` (an agent route its own session doesn't hold,
  such as deleteAgent): kept only in the helper's memory, never over the
  account's saved session, for one use. Its credentials carry `"handle"`,
  which `end_once/1` revokes it by.

  With `bind_login_key: true`, the session's DPoP key is the login key
  itself, so the PDS takes it as the account's own key session (approveKey's
  service auth needs one). Its credentials then carry the access token and only
  the key's public part: mint with `service_auth_once/3`, never as a session here.
  """
  def once(did, extra, opts \\ []) when is_binary(extra) do
    case relogin_for(did) do
      nil ->
        {:error,
         Failure.new(:refused, detail: :no_login_key, message: "No login key for #{did}.")}

      relogin ->
        params =
          relogin
          |> Map.put(:scope, relogin.scope <> " " <> extra)
          |> Map.put(:bindLoginKey, Keyword.get(opts, :bind_login_key, false))

        case Helper.call("oauth.loginOnce", params) do
          {:ok, %{"did" => ^did} = creds} ->
            {:ok, creds}

          {:ok, %{"handle" => handle}} ->
            end_once(handle)

            {:error,
             Failure.new(:refused,
               detail: :wrong_account,
               message: "The login key signed in as another account than #{did}."
             )}

          {:error, _} = error ->
            error
        end
    end
  end

  @doc """
  Service auth for `lxm` at `aud`, minted by the helper with the one-off
  session `handle`. For a session bound to the login key
  (`once(did, extra, bind_login_key: true)`), whose credentials carry the
  access token and only the key's public part: its DPoP proofs are signed in the helper, which
  alone holds the login key.
  """
  def service_auth_once(handle, aud, lxm)
      when is_binary(handle) and is_binary(aud) and is_binary(lxm) do
    case Helper.call("oauth.serviceAuthOnce", %{handle: handle, aud: aud, lxm: lxm}) do
      {:ok, %{"token" => token}} when is_binary(token) -> {:ok, token}
      {:ok, _} -> {:error, Failure.new(:indeterminate, detail: :spaces_helper_unreadable)}
      {:error, _} = error -> error
    end
  end

  @doc "Revokes a one-off session (`once/2`) at its server. Never fails."
  def end_once(handle) when is_binary(handle) do
    _ = Helper.call("oauth.endOnce", %{handle: handle})
    :ok
  end

  def end_once(_), do: :ok

  @doc "The login key file of the account `did`, or nil when AtMcp has none."
  def key_file(did) do
    case relogin_for(did) do
      %{keyFile: file} -> file
      _ -> nil
    end
  end

  @doc "Whether the account `did` has a login key AtMcp can log it in with."
  def key?(did), do: relogin_for(did) != nil

  @doc "Whether `session` is an OAuth session at or near its expiry."
  def expiring?(%Session{expires_at: at}) when is_integer(at),
    do: System.system_time(:second) >= at - @margin_seconds

  def expiring?(_session), do: false

  @doc false
  def session(creds, handle) do
    jwk = creds["dpopJwk"]

    %Session{
      did: creds["did"],
      handle: handle,
      access_token: creds["accessToken"],
      token_type: "DPoP",
      scope: creds["scope"],
      expires_at: expires_at(creds["expiresAt"]),
      service_url: creds["serviceUrl"],
      issuer: creds["issuer"],
      dpop_key: Base.url_decode64!(jwk["d"], padding: false),
      dpop_jwk: Map.take(jwk, ["kty", "crv", "x", "y"])
    }
  end

  defp expires_at(nil), do: nil

  defp expires_at(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> DateTime.to_unix(at)
      _ -> nil
    end
  end

  @doc false
  def unknown_failure(reason), do: Failure.new(:indeterminate, message: inspect(reason))
end
