defmodule AtMcp.Pairing.Pending do
  @moduledoc """
  A pairing that has started and not yet settled: its login key and what it
  was for, kept in the key folder (0700) as `pairing-<NAME>.json` (0600)
  beside the key.

  A pairing's outcome can be unknown: the principal may have created the
  agent (or enrolled its key) after at_mcp stopped waiting, or a response
  may have been lost. So the key is kept until the outcome is settled: the
  key signs in to an account (the pairing is finished), or the operator
  cancels it (`--cancel`). Running the same command again resumes with the
  same key, and its first step is a sign-in, which finds the account if
  it exists.

  A cancel doesn't discard the key while a link it printed can still be
  used: a link works for #{div(300, 60)} minutes (the PDS takes a key proof
  that long), and an agent made from it would have no key anywhere. So a
  cancelled pairing keeps its key until the newest link it printed
  (`link_at`) has expired (`cancelled_until`), or discards it at once when
  that link already has; a waiting setup stops, and running the same command
  again within that time takes it up again; after it, the next look
  discards the key. A pending pairing older than #{7} days is discarded when next
  looked at: its links expired long ago, and a principal who acted on one
  has an agent whose key `repair` can replace.
  """

  @max_age_s 7 * 86_400
  # How long a printed link stays usable: the age of key proof the PDS takes.
  @link_s 300

  defp path(name), do: Path.join(AtMcp.Spaces.keys_dir(), "pairing-#{name}.json")

  @doc "The pending pairing for `name`, or `:none`. An expired one is discarded."
  def load(name) do
    with {:ok, body} <- File.read(path(name)),
         {:ok, %{"key_file" => key_file, "started_at" => started} = pending} <-
           Jason.decode(body),
         true <- File.regular?(key_file) do
      now = System.os_time(:second)

      cond do
        now - started > @max_age_s ->
          discard(name)

        is_integer(pending["cancelled_until"]) and now >= pending["cancelled_until"] ->
          discard(name)

        true ->
          {:ok, pending}
      end
    else
      {:error, :enoent} -> :none
      _ -> {:error, :pairing_state_unreadable}
    end
  end

  @doc "Records a new pairing for `name`; answers it, with the path its key goes to."
  def start(name, attrs) do
    pending =
      Map.merge(attrs, %{
        "key_file" =>
          Path.join(
            AtMcp.Spaces.keys_dir(),
            "login-pending-" <>
              Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false) <> ".json"
          ),
        "started_at" => System.os_time(:second),
        # When the newest link was printed; nil until one is.
        "link_at" => nil
      })

    file = path(name)

    with :ok <- File.write(file, Jason.encode!(pending), [:exclusive]),
         :ok <- File.chmod(file, 0o600) do
      {:ok, pending}
    else
      {:error, :eexist} -> {:error, :pairing_pending}
      {:error, _} -> {:error, :pairing_state_unreadable}
    end
  end

  @doc "The pairing is settled and its key moved: forget it."
  def finish(name) do
    _ = File.rm(path(name))
    :ok
  end

  @doc """
  The operator gives up on it. While the newest link it printed still works,
  the key is kept until then (`{:ok, {:kept, unix_seconds}}`) and the next
  look after it discards it. When no link it printed still works, the key is
  discarded now (`{:ok, {:discarded, unix_seconds | nil}}`: when the last
  link stopped working, nil if none was printed). One already cancelled is
  no pending pairing.
  """
  def cancel(name) do
    case load(name) do
      {:ok, %{"cancelled_until" => _}} ->
        {:error, :no_pending_pairing}

      {:ok, pending} ->
        now = System.os_time(:second)

        case link_expiry(pending, now) do
          until when is_integer(until) and until > now ->
            write(name, Map.put(pending, "cancelled_until", until))
            {:ok, {:kept, until}}

          expired ->
            discard(name)
            {:ok, {:discarded, expired}}
        end

      :none ->
        {:error, :no_pending_pairing}

      {:error, _} ->
        discard(name)
        {:error, :no_pending_pairing}
    end
  end

  # When the newest link stops working. A record from before links were
  # recorded may have printed one just now: it is given the whole time.
  defp link_expiry(pending, now) do
    case Map.fetch(pending, "link_at") do
      {:ok, at} when is_integer(at) -> at + @link_s
      {:ok, nil} -> nil
      _ -> now + @link_s
    end
  end

  @doc "A link was printed just now: a cancel keeps the key until it stops working."
  def linked(name) do
    case load(name) do
      {:ok, pending} -> write(name, Map.put(pending, "link_at", System.os_time(:second)))
      _ -> :ok
    end
  end

  @doc "Takes a cancelled pairing up again, as the same command run again does."
  def resume(name) do
    case load(name) do
      {:ok, pending} -> write(name, Map.delete(pending, "cancelled_until"))
      _ -> :ok
    end
  end

  @doc "Whether the pairing was cancelled: its record says so, or is gone with its key."
  def cancelled?(name) do
    not File.exists?(path(name)) or cancelled_until(name) != nil
  end

  @doc "When a cancelled pairing's last link stops working, or nil if it isn't cancelled."
  def cancelled_until(name) do
    case File.read(path(name)) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"cancelled_until" => until}} when is_integer(until) -> until
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc "Its key and record go, now: refused before any link was shown, or past its time."
  def discard(name) do
    with {:ok, body} <- File.read(path(name)),
         {:ok, %{"key_file" => key_file}} <- Jason.decode(body),
         do: File.rm(key_file)

    File.rm(path(name))
    :none
  end

  defp write(name, pending) do
    file = path(name)
    tmp = file <> ".tmp"

    with :ok <- File.write(tmp, Jason.encode!(pending)),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, file),
         do: :ok
  end
end
