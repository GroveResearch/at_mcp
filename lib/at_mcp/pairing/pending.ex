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

  A cancel doesn't discard the key once a link was shown: a link works for
  #{div(300, 60)} minutes (the PDS takes a key proof that long), and an
  agent made from it would have no key anywhere. Nor can a refused sign-in
  show that none was made: the PDS refuses an unknown key and a stopped
  agent's alike. So a cancelled pairing that showed a link keeps its key for
  the pairing's whole time (`cancelled_until`), one that showed none has it
  discarded at once; a waiting setup stops, and running the same command
  again within that time takes it up again. Past that time, and for a
  pending pairing older than #{7} days, the next look forgets the pairing.
  Its key file goes only if no link was ever shown: a principal may have
  acted on one, and only a principal hosted on Delvetown can approve
  another key, so the file stays in the key folder and its path is logged.
  """

  require Logger

  @max_age_s 7 * 86_400
  # How long a printed link stays usable: the age of key proof the PDS takes.
  @link_s 300

  defp path(name), do: Path.join(AtMcp.Spaces.keys_dir(), "pairing-#{name}.json")

  @doc """
  The pending pairing for `name`, or `:none`. An expired one is
  forgotten, its key file kept if a link was ever shown.
  A record whose key file is missing is one of two things:
  `{:unfinished, pending}` when it shows no link was ever printed (a setup
  that stopped before its key was made: nothing can exist for it), and
  `{:error, {:pairing_key_missing, key_file}}` when a link was printed (an
  agent may exist with that key). Only a refusal to read is said as one
  (`{:pairing_state_denied, path}`); a record that isn't one is
  `{:pairing_state_corrupt, path}`.
  """
  def load(name), do: locked(name, fn -> do_load(name) end)

  defp do_load(name) do
    file = path(name)

    with {:ok, body} <- File.read(file),
         {:ok, %{"key_file" => key_file, "started_at" => _} = pending} <- Jason.decode(body) do
      now = System.os_time(:second)

      cond do
        now > kept_until(pending) ->
          expire(name, pending)

        is_integer(pending["cancelled_until"]) and now >= pending["cancelled_until"] ->
          expire(name, pending)

        true ->
          case stat(key_file) do
            {:ok, %{type: :regular}} ->
              {:ok, pending}

            # No key file, for certain. With link_at there and nil, no link
            # was ever printed: a setup that never finished. Otherwise one
            # was (or a record from before links were recorded): an agent may
            # exist.
            {:error, :enoent} ->
              if never_shown?(pending),
                do: {:unfinished, pending},
                else: {:error, {:pairing_key_missing, key_file}}

            {:error, :eacces} ->
              {:error, {:pairing_state_denied, key_file}}

            # Anything else (an I/O error, something not a file there):
            # nothing is decided on it, and record and key stay.
            {:ok, %{type: type}} ->
              {:error, {:pairing_key_unusable, key_file, "it is a #{type}, not a file"}}

            {:error, reason} ->
              {:error, {:pairing_key_unusable, key_file, posix(reason)}}
          end
      end
    else
      {:error, :enoent} -> :none
      {:error, :eacces} -> {:error, {:pairing_state_denied, file}}
      _ -> {:error, {:pairing_state_corrupt, file}}
    end
  end

  @doc """
  Removes a record that never finished (`load/1`'s `{:unfinished, _}`): only
  if, under its lock, it is still that record, its key still missing and no
  link printed. Answers :ok when it is gone.
  """
  def forget_unfinished(name, key_file) do
    locked(name, fn ->
      case do_load(name) do
        {:unfinished, %{"key_file" => ^key_file}} ->
          remove(path(name))

        :none ->
          :ok

        _ ->
          {:error, :pairing_pending}
      end
    end)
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
      {:error, :eacces} -> {:error, {:pairing_state_denied, file}}
      {:error, _} -> {:error, :pairing_state_unwritable}
    end
  end

  @doc "The pairing is settled and its key moved: forget it."
  def finish(name) do
    locked(name, fn ->
      _ = File.rm(path(name))
      :ok
    end)
  end

  @doc """
  The operator gives up on it. With no link ever shown, the key is
  discarded now (`{:ok, {:discarded, nil}}`). Once one was, the key is kept
  until the pairing's #{7} days are up (`{:ok, {:kept, until, link_until}}`,
  with when the newest link stops or stopped working); the next look after
  that forgets the pairing and leaves the key file: a refused key can be an
  agent made and stopped. One already cancelled is
  no pending pairing. Under the pairing's lock, so a link being made waits
  for it, or it for the link (`link/2`).
  """
  def cancel(name) do
    locked(name, fn ->
      case do_load(name) do
        # Cancelled already, its key kept: said with until when and where.
        {:ok, %{"cancelled_until" => until, "key_file" => key_file}} ->
          {:error, {:cancelled_kept, until, key_file}}

        # No link was ever shown: nothing can have been made with its key.
        # Said discarded only once record and key are both gone: the record
        # first, then the key, each unlink checked.
        {:ok, %{"link_at" => nil, "key_file" => key_file}} ->
          with :ok <- remove(path(name)),
               :ok <- remove_key(key_file),
               do: {:ok, {:discarded, nil}}

        # Never finished: no key was made, no link shown. Said cancelled
        # only once its record is gone.
        {:unfinished, _} ->
          with :ok <- remove(path(name)), do: {:ok, {:discarded, nil}}

        # A link was shown, and its key file is already gone: nothing is
        # left to keep; said so, with the path, once the record is gone.
        {:error, {:pairing_key_missing, key_file}} ->
          with :ok <- remove(path(name)), do: {:ok, {:key_gone, key_file}}

        # A link was shown. Its PDS refuses the key alike when no agent has
        # it and when one made with it was stopped, so nothing here can
        # tell that none was made: the key is kept for the pairing's whole
        # time, and the waiting setup stops.
        {:ok, pending} ->
          now = System.os_time(:second)
          until = kept_until(pending)

          # Kept only if that is on record: a cancel that isn't saved would
          # let a waiting setup go on printing links.
          with :ok <- write(name, Map.put(pending, "cancelled_until", until)),
               do: {:ok, {:kept, until, link_expiry(pending, now)}}

        :none ->
          {:error, :no_pending_pairing}

        # A record or key that can't be read or used: nothing is removed on
        # it; the reason, with its path.
        {:error, _} = error ->
          error
      end
    end)
  end

  # The later of the pairing's own 7 days and its newest link's 5 minutes: a
  # pairing resumed near its end can show a link that outlives it, and the
  # key stays while that link works.
  defp kept_until(%{"started_at" => started} = pending) do
    case pending["link_at"] do
      at when is_integer(at) -> max(started + @max_age_s, at + @link_s)
      _ -> started + @max_age_s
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

  @doc """
  Makes a link's proof (`mint`, answering `{:ok, proof}`) under the
  pairing's lock, records when, and then shows it (`show`), still under
  the lock: only for
  a pairing still pending and not cancelled, with its key. A cancel waits
  for it and then keeps the key for that link; one before it means no link.
  `{:error, :pairing_cancelled}` when it is gone or cancelled, and
  `{:error, :pairing_state_unwritable}` when the time couldn't be recorded:
  the link isn't shown then either.
  """
  def link(name, key_file, mint, show \\ fn _ -> :ok end) do
    locked(name, fn ->
      with {:ok, pending} <- pending_now(name, key_file),
           {:ok, proof} <- mint.(),
           :ok <- write(name, Map.put(pending, "link_at", System.os_time(:second))) do
        # Shown before the lock goes, so no link appears once a cancel
        # has answered.
        show.(proof)
        {:ok, proof}
      end
    end)
  end

  @doc """
  Runs `save` (the account saved, its key moved) under the pairing's lock,
  only if it is still pending and not cancelled, and forgets the pairing
  when `save` succeeds: so a cancel lands wholly before a save, which then
  doesn't happen, or after it, when there is nothing left to cancel.
  """
  def commit(name, key_file, save) do
    locked(name, fn ->
      with {:ok, _pending} <- pending_now(name, key_file),
           {:ok, _} = saved <- save.() do
        # The record first, then its key: a stop in between leaves a key
        # file nothing points to, never a record whose key is missing.
        _ = File.rm(path(name))
        _ = File.rm(key_file)
        saved
      end
    end)
  end

  # The pairing that began this run, by its key: after --cancel --force the
  # name can hold another pairing, which a late result of this one must
  # never touch.
  defp pending_now(name, key_file) do
    case do_load(name) do
      {:ok, %{"key_file" => ^key_file, "cancelled_until" => _}} -> {:error, :pairing_cancelled}
      {:ok, %{"key_file" => ^key_file} = pending} -> {:ok, pending}
      _ -> {:error, :pairing_cancelled}
    end
  end

  @doc """
  Stops the pairing without deciding about its key (`--cancel --force`):
  the record goes, so a waiting setup stops and nothing takes it up again,
  and the key file stays where it is, never discarded here. Answers its
  path.
  """
  def stop(name) do
    locked(name, fn ->
      with {:ok, body} <- File.read(path(name)),
           {:ok, %{"key_file" => key_file}} <- Jason.decode(body),
           :ok <- File.rm(path(name)) do
        {:ok, key_file}
      else
        {:error, :enoent} -> {:error, :no_pending_pairing}
        _ -> {:error, :pairing_state_unreadable}
      end
    end)
  end

  @doc """
  Runs `fun` under a lock for the account `did`, apart from any pairing's,
  so two commands placing a key for one agent (two names, a setup and a
  repair) take turns. Taken inside a pairing's lock, never around one.
  """
  def with_did(did, fun) when is_binary(did),
    do: locked("did-" <> String.replace(did, ~r/[^A-Za-z0-9._-]/, "_"), fun)

  @doc "Takes a cancelled pairing up again, as the same command run again does."
  def resume(name, key_file) do
    locked(name, fn ->
      case do_load(name) do
        {:ok, %{"key_file" => ^key_file} = pending} ->
          write(name, Map.delete(pending, "cancelled_until"))

        _ ->
          {:error, :pairing_cancelled}
      end
    end)
  end

  @doc """
  Whether the pairing whose key is `key_file` was cancelled: its record
  says so, is gone, or now belongs to another pairing under the name.
  """
  def cancelled?(name, key_file) do
    case File.read(path(name)) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"key_file" => ^key_file} = pending} -> is_integer(pending["cancelled_until"])
          # Another pairing under the name, or a record that can't be read.
          _ -> true
        end

      _ ->
        true
    end
  end

  @doc """
  What became of the pairing whose key is `key_file`, once it is no longer
  pending: `{:cancelled, until}` when its record says so (its key kept
  until then), `{:stopped, key_file}` when its record is gone or the name
  holds another pairing and its key file is still there (`--cancel
  --force`), `:gone` otherwise.
  """
  def outcome(name, key_file) do
    with {:ok, body} <- File.read(path(name)),
         {:ok, %{"key_file" => ^key_file, "cancelled_until" => until}} when is_integer(until) <-
           Jason.decode(body) do
      {:cancelled, until}
    else
      _ -> if File.regular?(key_file), do: {:stopped, key_file}, else: :gone
    end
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

  @doc """
  The pairing whose key is `key_file` goes, refused before any link was
  shown: its record and key, only when the record is still this pairing's
  and shows it never printed a link (`link_at` there, and nil). Anything
  else (another pairing under the name, a record gone, a link printed, a
  record from before links were recorded) keeps everything: a key that
  may have been published may be an agent's only key.
  """
  def discard(name, key_file) do
    locked(name, fn ->
      with {:ok, body} <- File.read(path(name)),
           {:ok, %{"key_file" => ^key_file, "link_at" => nil}} <- Jason.decode(body) do
        _ = File.rm(path(name))
        _ = File.rm(key_file)
        :none
      else
        _ -> :kept
      end
    end)
  end

  # Past its time: forgotten. Its key goes only if no link was ever shown;
  # otherwise an agent may have it as its only key, so the file stays.
  defp expire(name, %{"key_file" => key_file} = pending) do
    _ = File.rm(path(name))

    if never_shown?(pending) do
      _ = File.rm(key_file)
    else
      if File.exists?(key_file),
        do:
          Logger.warning(
            "The pairing for #{name} is past its time and forgotten. An agent may have been made with its key, so the key file stays: #{key_file}"
          )
    end

    :none
  end

  # Its record shows that no link was ever printed. One from before links
  # were recorded shows nothing either way.
  defp never_shown?(pending),
    do: Map.has_key?(pending, "link_at") and is_nil(pending["link_at"])

  # Removed, or said what is left in place: a record gone already is gone.
  defp remove(file) do
    case Application.get_env(:at_mcp, :pairing_file_rm, &File.rm/1).(file) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, {:pairing_record_left, file, posix(reason)}}
    end
  end

  # The key, once its record is gone: one that can't be removed is said,
  # with its path, as left in place.
  defp remove_key(key_file) do
    case remove(key_file) do
      :ok -> :ok
      {:error, {:pairing_record_left, _, why}} -> {:error, {:pairing_key_left, key_file, why}}
    end
  end

  # File.stat/1, which a test can replace to give an error it can't make.
  defp stat(file), do: Application.get_env(:at_mcp, :pairing_file_stat, &File.stat/1).(file)

  defp posix(reason) when is_atom(reason), do: "#{reason}: #{:file.format_error(reason)}"
  defp posix(reason), do: inspect(reason)

  # A temporary file of its own for each write, renamed into place.
  defp write(name, pending) do
    file = path(name)
    tmp = file <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)

    with :ok <- File.write(tmp, Jason.encode!(pending)),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, file) do
      :ok
    else
      # Said as permissions only when it is that.
      {:error, :eacces} ->
        _ = File.rm(tmp)
        {:error, {:pairing_state_denied, file}}

      _ ->
        _ = File.rm(tmp)
        {:error, :pairing_state_unwritable}
    end
  end

  # One lock per pairing (a dotfile beside its record), held by whichever of
  # link/2, commit/2, cancel/1 and the rest is changing it, so a link isn't
  # made across a cancel and a cancel doesn't land between a check and a
  # save. Not a blocking wait in the NIF: tried every 20 ms, for up to 30 s
  # (`:pairing_lock_wait_ms`, for tests).

  defp locked(name, fun) do
    dir = AtMcp.Spaces.keys_dir()

    with :ok <- AtMcp.PrivateFile.prepare_directory(dir),
         lock = Path.join(dir, ".pairing-#{name}.lock"),
         {:ok, held} <-
           take(lock, div(Application.get_env(:at_mcp, :pairing_lock_wait_ms, 30_000), 20)) do
      try do
        _ = File.chmod(lock, 0o600)
        fun.()
      after
        AtMcp.NativeLock.unflock(held)
      end
    else
      # Held by another command all that time.
      {:error, :eagain} -> {:error, :pairing_busy}
      _ -> {:error, :pairing_state_unreadable}
    end
  end

  defp take(lock, tries) do
    case AtMcp.NativeLock.flock(lock, wait: false) do
      {:error, :eagain} when tries > 1 ->
        Process.sleep(20)
        take(lock, tries - 1)

      other ->
        other
    end
  end
end
