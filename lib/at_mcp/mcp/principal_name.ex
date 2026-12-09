defmodule AtMcp.MCP.PrincipalName do
  @moduledoc """
  The handle of the principal an agent account answers to, for the words
  of a refusal that only that person can lift (`agent_paused`,
  `agent_stopped`): every call of a stopped agent fails, so the agent
  can't look its principal up itself.

  The principal is the one at_mcp last confirmed for the account
  (`AtMcp.Spaces.StateHome`); its handle is read from its DID document and
  kept for a while. Nil when there is none, it is the account itself, or
  the handle couldn't be read within a moment.
  """

  @ttl_ms 10 * 60_000
  @lookup_ms 3_000

  @doc """
  The principal's handle for the account `effects` runs: `{:verified,
  handle}` when it resolves back to them now, `{:kept, handle, at}` for the
  one last verified (at `at`) when it doesn't, or nil.
  """
  def handle(effects) do
    with did when is_binary(did) <- account_did(effects),
         principal when is_binary(principal) and principal != did <-
           AtMcp.Spaces.StateHome.principal(did) do
      named(did, principal)
    else
      _ -> nil
    end
  end

  @doc """
  `principal`'s handle, verified now, else the one last verified while
  `did` was bound to it (`AtMcp.Spaces.StateHome`). A deactivated
  principal's handle doesn't resolve, and `agent_paused` is said exactly
  then: the handle verified while the account was active still names them.
  """
  def named(did, principal, get_json \\ &get_json/1) do
    case cached(principal, get_json) do
      {handle, verified_at} when is_binary(handle) ->
        # Kept for this account with the time it was verified (the lookup's
        # own, cached or fresh): each agent of one principal keeps it, and
        # the time is always that of a real verification.
        AtMcp.Spaces.StateHome.remember_handle(did, principal, handle, verified_at)
        {:verified, handle}

      {nil, _} ->
        case AtMcp.Spaces.StateHome.principal_handle_kept(did, principal) do
          {handle, at} -> {:kept, handle, at}
          nil -> nil
        end
    end
  end

  @doc """
  Verifies and keeps `principal`'s handle for `did` in the background, when
  none is kept yet: done as the binding is confirmed, while the principal is
  active, so a later pause can name them.
  """
  def warm(did, principal) when did != principal do
    if Application.get_env(:at_mcp, :principal_name_warm, true) and
         is_nil(AtMcp.Spaces.StateHome.principal_handle(did, principal)) do
      Task.start(fn -> named(did, principal) end)
    end

    :ok
  end

  def warm(_did, _principal), do: :ok

  defp account_did(nil), do: nil

  # A stopped agent has no session, so its DID is the one its accounts
  # entry names.
  defp account_did(effects) do
    AtMcp.Effects.account_did(effects) || AtMcp.Effects.expected_did(effects)
  catch
    _, _ -> nil
  end

  # The lookup and the wall-clock time it was made, kept 10 minutes per
  # principal.
  defp cached(principal, get_json) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get({__MODULE__, principal}, nil) do
      {handle, at, verified_at} when now - at < @ttl_ms ->
        {handle, verified_at}

      {handle, at} when now - at < @ttl_ms ->
        {handle, wall_now()}

      _ ->
        handle = lookup(principal, get_json)
        verified_at = wall_now()
        :persistent_term.put({__MODULE__, principal}, {handle, now, verified_at})
        {handle, verified_at}
    end
  end

  defp wall_now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  # The handle the principal's DID document claims, only once its PDS
  # resolves that handle back to the same DID: a document can claim any
  # handle, and a name shown to a person must be theirs.
  defp verified_handle(principal, get_json) do
    with {:ok, %{service: pds, handle: handle}} when is_binary(handle) <-
           AtMcp.Pairing.service_of(principal, %{get_json: get_json}),
         {:ok, %{"did" => ^principal}} <-
           get_json.(
             String.trim_trailing(pds, "/") <>
               "/xrpc/com.atproto.identity.resolveHandle?" <> URI.encode_query(handle: handle)
           ) do
      handle
    else
      _ -> nil
    end
  end

  @doc false
  # A JSON GET for the lookup, through the guard (`AtMcp.Spaces.Guard`):
  # the principal's DID document, and the PDS it names, are whatever the
  # principal writes, so each host gets the full guard (https, public
  # addresses only, no redirect followed). The PLC directory is the
  # operator's, trusted by name. Answers as `AtMcp.Pairing.get_json/1`
  # does, which stays the operator's CLI's.
  def get_json(url) do
    # Trusted only for a did:plc's document there: a did:web, or a PDS a
    # document names, on the directory's own host gets the full guard too.
    plc = String.trim_trailing(AtMcp.Network.plc_url(), "/") <> "/"

    trusted? =
      case String.split_at(url, String.length(plc)) do
        {^plc, did} -> Regex.match?(~r/\Adid:plc:[a-z2-7]{24}\z/, did)
        _ -> false
      end

    case AtMcp.Spaces.Guard.request([method: :get, url: url],
           cap: AtMcp.Spaces.Guard.cap(:document),
           trusted: trusted?
         ) do
      {:ok, %{status: 200, body: body}} when is_binary(body) -> Jason.decode(body)
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  # The handle, or nil: never longer than `@lookup_ms`, and never a crash of
  # the caller's reply, whatever the principal's DID document holds (it is
  # whatever their host serves). The task is linked, so its body can't raise.
  def lookup(principal, get_json) do
    task =
      Task.async(fn ->
        try do
          verified_handle(principal, get_json)
        rescue
          _ -> nil
        catch
          _, _ -> nil
        end
      end)

    case Task.yield(task, @lookup_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, handle} when is_binary(handle) -> handle
      _ -> nil
    end
  end
end
