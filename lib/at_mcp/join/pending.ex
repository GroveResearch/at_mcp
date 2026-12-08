defmodule AtMcp.Join.Pending do
  @moduledoc """
  The agents on this installation that signed up and wait for their principal
  (`AtMcp.Join`), by DID: who was asked, by which handle, until when, and the
  key code of its login key (`fingerprint`).

  It is its own 0600 file beside the login keys (`joins.json`), not a field in
  the accounts file, so an older at_mcp rolled back to reads the accounts file
  it knows: it sees an ordinary key account, whose sign-in the PDS refuses
  while it waits (`AccountPendingApproval`), which is the truth.

  `AtMcp.Accounts.Operation` reads it before it starts an account: an entry
  here means `getJoinStatus` decides whether it signs in at all, so a pending
  account signs nothing in and writes nothing. `setup NAME --resume` drops the
  entry once the PDS says `active`; `setup NAME --cancel` drops it with the
  account.
  """

  @doc "Where the entries are kept."
  def path, do: Path.join(AtMcp.Spaces.keys_dir(), "joins.json")

  @doc "The entry for `did`, or nil."
  def get(did) when is_binary(did) do
    case read() do
      {:ok, all} -> all[did]
      _ -> nil
    end
  end

  def get(_), do: nil

  @doc """
  Records `did` as waiting: `entry` holds `principal`, `principal_handle`,
  `expires_at`, `id`, and `fingerprint` (the key code of its login key).
  """
  def put(did, %{} = entry) when is_binary(did),
    do:
      change(
        &Map.put(
          &1,
          did,
          Map.take(entry, ~w(id principal principal_handle expires_at fingerprint))
        )
      )

  @doc "Forgets `did`: it joined, or its signup was given up."
  def delete(did) when is_binary(did), do: change(&Map.delete(&1, did))

  defp read do
    case AtMcp.PrivateFile.read(path()) do
      {:ok, body} -> decode(body)
      {:error, :config_missing} -> {:ok, %{}}
      error -> error
    end
  end

  defp change(fun) do
    AtMcp.PrivateFile.mutate(path(), fn
      :missing ->
        {:ok, Jason.encode!(%{"version" => 1, "joins" => fun.(%{})}), :ok}

      body ->
        with {:ok, all} <- decode(body) do
          {:ok, Jason.encode!(%{"version" => 1, "joins" => fun.(all)}), :ok}
        end
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{"version" => 1, "joins" => %{} = all}} -> {:ok, all}
      _ -> {:error, :config_corrupt}
    end
  end
end
