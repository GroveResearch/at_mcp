defmodule AtMcp.Spaces.StateHome do
  @moduledoc """
  Each account's binding to its principal (`agent-state-spaces.json` in the
  state folder, by DID): the principal last confirmed for it
  (`AtMcp.Spaces.principal_of/1`, private), or the account itself when it
  governs itself, with the ones before it. While the account's identity
  can't be read, the binding holds. Its notes live in its own space whoever
  its principal is (`AtMcp.Spaces.AgentSpace`); the binding remembers where
  they lived before the agent model, and which of those old spaces were
  copied into its own (`migrated/1`).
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

  @doc """
  Binds `did` to `principal`. A principal bound before is kept among the
  former ones (`former/1`), since its old space may hold notes still to be
  moved (`AtMcp.Spaces.AgentSpace.migrate/2`).
  """
  def bind(did, principal) when is_binary(did) and is_binary(principal) do
    # A carry (0.5.x's hand-off, `carried!/3`) is forgotten once bound.
    if principal(did) == principal and is_nil(row(did)["carrying"]) do
      :ok
    else
      now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

      change(fn data ->
        row = Map.get(data, did, %{})

        former =
          case row["principal"] do
            p when is_binary(p) and p != principal -> Enum.uniq([p | row["former"] || []])
            _ -> row["former"] || []
          end

        Map.put(
          data,
          did,
          row
          |> Map.take(["migrated", "copied", "own_space"])
          |> Map.merge(%{"principal" => principal, "at" => now, "former" => former})
        )
      end)
    end
  end

  @doc "The principals `did` was bound to before the one bound now."
  def former(did) when is_binary(did), do: row(did)["former"] || []

  @doc """
  The old spaces whose records were copied whole into `did`'s own space at
  least once. A record copied from one (`copied/2`) is never copied again,
  so a record deleted in its own space never comes back.
  """
  def migrated(did) when is_binary(did), do: row(did)["migrated"] || []

  @doc """
  Records that every record of `from` was copied into `did`'s own space
  once. Its copied keys are kept (`copied/2`): the source is read again for
  records written there since (another at_mcp, or a PDS that turned its
  agents' own spaces off and on), never for those already copied.
  """
  def migrated!(did, from) when is_binary(did) and is_binary(from) do
    if from in migrated(did) do
      :ok
    else
      change(fn data ->
        row = Map.get(data, did, %{})
        Map.put(data, did, Map.put(row, "migrated", Enum.uniq([from | row["migrated"] || []])))
      end)
    end
  end

  @doc """
  Whether `did`'s notes have moved into its own space: once they have, they
  stay there (`AtMcp.Spaces.AgentSpace.managed?/1`).
  """
  def own_space?(did) when is_binary(did), do: row(did)["own_space"] == true

  @doc "Records that `did`'s notes live in its own space, for good."
  def own_space!(did) when is_binary(did) do
    if own_space?(did) do
      :ok
    else
      change(fn data ->
        Map.put(data, did, Map.put(Map.get(data, did, %{}), "own_space", true))
      end)
    end
  end

  @doc """
  The `collection/rkey` keys copied from `from` into `did`'s own space while
  that source isn't done: a record copied once is never copied again, so
  one the agent deleted after a pass cut short stays deleted.
  """
  def copied(did, from) when is_binary(did) and is_binary(from),
    do: MapSet.new(get_in(row(did), ["copied", from]) || [])

  @doc "Records that `key` (`collection/rkey`) was copied from `from` for `did`."
  def copied!(did, from, key) when is_binary(did) and is_binary(from) and is_binary(key) do
    change(fn data ->
      row = Map.get(data, did, %{})
      copied = row["copied"] || %{}
      keys = Enum.uniq([key | copied[from] || []])
      Map.put(data, did, Map.put(row, "copied", Map.put(copied, from, keys)))
    end)
  end

  @doc """
  0.5.x, for a PDS without agents' own spaces: the records already carried
  for `did` during a hand-off still under way:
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

  defp row(did) do
    case AtMcp.PrivateFile.read(path()) do
      {:ok, contents} -> Map.get(decode(contents), did) || %{}
      _ -> %{}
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
