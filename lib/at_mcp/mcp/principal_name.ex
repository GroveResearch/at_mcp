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

  @doc "The principal's handle for the account `effects` runs, or nil."
  def handle(effects) do
    with did when is_binary(did) <- account_did(effects),
         principal when is_binary(principal) and principal != did <-
           AtMcp.Spaces.StateHome.principal(did) do
      cached(principal)
    else
      _ -> nil
    end
  end

  defp account_did(nil), do: nil

  # A stopped agent has no session, so its DID is the one its accounts
  # entry names.
  defp account_did(effects) do
    AtMcp.Effects.account_did(effects) || AtMcp.Effects.expected_did(effects)
  catch
    _, _ -> nil
  end

  defp cached(principal) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get({__MODULE__, principal}, nil) do
      {handle, at} when now - at < @ttl_ms ->
        handle

      _ ->
        handle = lookup(principal)
        :persistent_term.put({__MODULE__, principal}, {handle, now})
        handle
    end
  end

  defp lookup(principal), do: lookup(principal, &AtMcp.Pairing.get_json/1)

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
