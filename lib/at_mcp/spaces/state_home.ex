defmodule AtMcp.Spaces.StateHome do
  @moduledoc """
  Each account's binding to the principal whose state space holds its notes
  (`agent-state-spaces.json` in the state folder, by DID): the principal
  last confirmed for it (`AtMcp.Spaces.principal_of/1`, private), or the
  account itself when it governs itself. While the account's identity
  can't be read, the binding holds, so a passing outage neither sends notes
  elsewhere nor stops them.
  """

  @doc false
  def path,
    do:
      Application.get_env(:at_mcp, :state_home_path) ||
        Path.join(AtMcp.Inbound.Store.default_dir(), "agent-state-spaces.json")

  @doc "The principal bound for `did` (itself, when it governs itself), or nil."
  def principal(did) when is_binary(did) do
    case AtMcp.PrivateFile.read(path()) do
      {:ok, contents} -> get_in(decode(contents), [did, "principal"])
      _ -> nil
    end
  end

  @doc "Binds `did` to `principal`; what was carried for an earlier one is forgotten."
  def bind(did, principal) when is_binary(did) and is_binary(principal) do
    if principal(did) == principal and carried(did) == {nil, MapSet.new()} do
      :ok
    else
      now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

      change(fn data -> Map.put(data, did, %{"principal" => principal, "at" => now}) end)
    end
  end

  @doc """
  The handle last verified (resolving back to its DID) for the principal
  `did` is bound to, or nil: kept with the binding, so a principal whose
  handle no longer resolves (its account deactivated) can still be named.
  """
  def principal_handle(did, principal) when is_binary(did) and is_binary(principal) do
    case principal_handle_kept(did, principal) do
      {handle, _at} -> handle
      nil -> nil
    end
  end

  @doc "That handle and when it was verified (ISO 8601), or nil."
  def principal_handle_kept(did, principal) when is_binary(did) and is_binary(principal) do
    case AtMcp.PrivateFile.read(path()) do
      {:ok, contents} ->
        case decode(contents)[did] do
          %{"principal" => ^principal, "principal_handle" => handle} = row
          when is_binary(handle) ->
            {handle, row["principal_handle_at"]}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  @doc """
  Keeps `handle`, verified at `verified_at` (ISO 8601), as `principal`'s
  while `did` is bound to it: written only when none is kept, it differs,
  or the one kept was verified earlier, so the time kept is always the last
  real verification.
  """
  def remember_handle(did, principal, handle, verified_at)
      when is_binary(did) and is_binary(principal) and is_binary(handle) and
             is_binary(verified_at) do
    case principal_handle_kept(did, principal) do
      {^handle, at} when is_binary(at) and at >= verified_at ->
        :ok

      _ ->
        if principal(did) == principal do
          change(fn data ->
            case data[did] do
              %{"principal" => ^principal} = row ->
                Map.put(
                  data,
                  did,
                  Map.merge(row, %{
                    "principal_handle" => handle,
                    "principal_handle_at" => verified_at
                  })
                )

              _ ->
                data
            end
          end)
        else
          :ok
        end
    end
  end

  @doc """
  The records already carried for `did` during a change of principal still
  under way:
  the space they came from, and their `collection/rkey` keys. A record
  carried once is never carried again, so a note the agent deleted in its
  new space can't come back from the old one.
  """
  def carried(did) do
    case AtMcp.PrivateFile.read(path()) do
      {:ok, contents} ->
        case get_in(decode(contents), [did, "carrying"]) do
          %{"from" => from, "keys" => keys} -> {from, MapSet.new(keys)}
          _ -> {nil, MapSet.new()}
        end

      _ ->
        {nil, MapSet.new()}
    end
  end

  @doc "Records that `key` (`collection/rkey`) was carried for `did` from `from`."
  def carried!(did, from, key) do
    change(fn data ->
      row = Map.get(data, did, %{})

      keys =
        case row["carrying"] do
          %{"from" => ^from, "keys" => keys} -> keys
          _ -> []
        end

      Map.put(
        data,
        did,
        Map.put(row, "carrying", %{"from" => from, "keys" => Enum.uniq([key | keys])})
      )
    end)
  end

  defp change(fun) do
    case AtMcp.PrivateFile.mutate(path(), fn current ->
           {:ok, Jason.encode!(%{"version" => 1, "accounts" => fun.(decode(current))}), :ok}
         end) do
      {:ok, :ok} -> :ok
      other -> other
    end
  end

  defp decode(contents) when is_binary(contents) do
    case Jason.decode(contents) do
      {:ok, %{"accounts" => %{} = accounts}} -> accounts
      _ -> %{}
    end
  end

  defp decode(_missing), do: %{}
end
