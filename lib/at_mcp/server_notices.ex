defmodule AtMcp.ServerNotices do
  @moduledoc """
  The server notices an account has heard this session (`AtMcp.ServerNotice`),
  and which tool call each one reaches.

  The account's `AtMcp.Effects` process holds them, in memory only, so a
  session is that process's life: a restart starts with none, and nothing is
  written to disk. The agent sees each distinct notice once per session, in
  the text of the tool call whose request got it; `get_account_context` lists
  every one still in force.

  A notice arrives in whichever process made the request: a tool call's own
  process, an account call's task (`AtMcp.Effects` runs each call in a task
  of its own), or a task one of those started. So a tool call registers its
  process here while it runs (`during/2`), and each account call's task
  registers itself with the processes that asked for it (`in_call/3`); a
  notice is handed to the account by the first process registered among the
  one that heard it and its `$callers`. A request nobody registered for (a
  sign-in, a background poll) reaches no account. What at_mcp asks for on its
  own account, whether a newer version is out (`AtMcp.UpgradeNotice`), is
  handed over with `said/3` and only listed: no tool call shows it.

  This module's struct is the account's record: `note/3`, `show/2` and
  `in_force/2` are pure, and `AtMcp.Effects` calls them in its own process.
  """

  alias AtMcp.ServerNotice

  @registry __MODULE__.Calls
  @max_notices 64

  defstruct notices: %{}, shown: MapSet.new(), pending: []

  @type t :: %__MODULE__{
          notices: %{term() => ServerNotice.t()},
          shown: MapSet.t(),
          pending: [{[pid()], term()}]
        }

  @doc false
  def child_spec(_), do: Registry.child_spec(keys: :unique, name: @registry)

  @doc """
  Runs `fun`, a tool call on the account `effects`, with this process
  registered as where the notices its requests get are shown.
  """
  def during(effects, fun) do
    case owner_pid(effects) do
      pid when is_pid(pid) ->
        try do
          registered(pid, [self()], fun)
        after
          # A call that ended without taking its notices (it raised) leaves
          # none behind for the next call in this process (a stdio server's
          # one process runs every call): they wait for a call that hears
          # them again.
          drop(pid, self())
        end

      _ ->
        fun.()
    end
  end

  defp drop(owner, pid) do
    GenServer.call(owner, {:drop_server_notices, pid}, 5_000)
  catch
    :exit, _ -> :ok
  end

  @doc """
  Runs `fun` in an account call's task, owned by `owner`, for the processes
  in `listeners` (the caller and its `$callers`).
  """
  def in_call(owner, listeners, fun), do: registered(owner, listeners, fun)

  defp registered(owner, listeners, fun) do
    case Process.whereis(@registry) && Registry.register(@registry, self(), {owner, listeners}) do
      {:ok, _} ->
        try do
          fun.()
        after
          Registry.unregister(@registry, self())
        end

      # Not started (a test without the application), or this process is
      # already registered (a call made inline from inside another): the
      # registration in place stands.
      _ ->
        fun.()
    end
  end

  @doc """
  Hands `notice`, heard in this process, to the account whose call made the
  request. Never fails the caller: an account that is gone hears nothing.
  """
  def heard(nil), do: :ok

  def heard(%ServerNotice{} = notice) do
    case registration() do
      {owner, listeners} ->
        try do
          GenServer.call(owner, {:server_notice, listeners, notice}, 5_000)
        catch
          :exit, _ -> :ok
        end

      nil ->
        :ok
    end
  end

  defp registration do
    if Process.whereis(@registry) do
      Enum.find_value([self() | Process.get(:"$callers", [])], fn pid ->
        case Registry.lookup(@registry, pid) do
          [{_, value} | _] -> value
          [] -> nil
        end
      end)
    end
  end

  @doc """
  The notices the tool call in `pid` got that this session hasn't shown yet,
  each as one sentence; they count as shown from now on.
  """
  def take(effects, pid \\ self()) do
    case owner_pid(effects) do
      owner when is_pid(owner) and owner != pid ->
        try do
          GenServer.call(owner, {:take_server_notices, pid}, 5_000)
        catch
          :exit, _ -> []
        end

      _ ->
        []
    end
  end

  @doc "Every notice the account `effects` heard that is still in force, as data."
  def listed(effects) do
    case owner_pid(effects) do
      owner when is_pid(owner) ->
        try do
          GenServer.call(owner, :server_notices, 5_000)
        catch
          :exit, _ -> []
        end

      _ ->
        []
    end
  end

  defp owner_pid(effects) do
    GenServer.whereis(effects)
  catch
    _, _ -> nil
  end

  # --- the account's record, kept by AtMcp.Effects ---

  @doc """
  Whether `notice` came from one of the account's own servers: its PDS (the
  `service_url` of `session`) or the network's AppView. Only those are
  shown: a web page fetched for a link card, a group host or a principal's
  PDS speaks for itself, not for the account's servers.
  """
  def own_server?(%ServerNotice{host: host}, session) do
    pds =
      case session do
        %{service_url: url} when is_binary(url) -> url
        %{"service_url" => url} when is_binary(url) -> url
        _ -> nil
      end

    appview =
      try do
        AtMcp.Network.appview_url()
      rescue
        _ -> nil
      end

    is_binary(host) and host in Enum.map([pds, appview], &ServerNotice.host_of/1)
  end

  @doc """
  Records `notice`, heard for a call by `listeners`. At most #{64} notices
  are kept; one whose Sunset has passed makes room, and past that a new one
  is not kept (a server whose text changes with every answer can't fill the
  account's memory).
  """
  def note(
        %__MODULE__{} = s,
        listeners,
        %ServerNotice{key: key} = notice,
        now \\ DateTime.utc_now()
      ) do
    notices = Map.filter(s.notices, fn {_, n} -> ServerNotice.in_force?(n, now) end)

    if map_size(notices) >= @max_notices and not Map.has_key?(notices, key) do
      %{s | notices: notices}
    else
      note_kept(%{s | notices: Map.put_new(notices, key, notice)}, listeners, key)
    end
  end

  @doc """
  Records what a server says of `subject` now, read on at_mcp's own account
  and not in answer to a tool call: `notice`, whose key is `{subject, _}`, or
  nil when it says nothing. It takes the place of what was said of `subject`
  before. It is listed (`in_force/2`) and never shown after a tool call.
  There is one per subject, so the limit on notices doesn't hold it back.
  """
  def said(%__MODULE__{} = s, subject, notice) do
    others = Map.reject(s.notices, fn {key, _} -> match?({^subject, _}, key) end)
    %{s | notices: if(notice, do: Map.put(others, notice.key, notice), else: others)}
  end

  @doc "Whether the account holds `notice` already."
  def known?(%__MODULE__{} = s, %ServerNotice{key: key}), do: Map.has_key?(s.notices, key)

  defp note_kept(s, listeners, key) do
    # Calls whose processes are all gone will never take theirs.
    pending = Enum.filter(s.pending, fn {ls, _} -> Enum.any?(ls, &alive?/1) end)

    pending =
      if MapSet.member?(s.shown, key) or {listeners, key} in pending,
        do: pending,
        else: [{listeners, key} | pending]

    %{s | pending: pending}
  end

  @doc "The record without the notices waiting for the tool call in `pid`."
  def forget(%__MODULE__{} = s, pid),
    do: %{s | pending: Enum.reject(s.pending, fn {ls, _} -> pid in ls end)}

  @doc "The notices for the tool call in `pid` not shown yet, and the record with them shown."
  def show(%__MODULE__{} = s, pid) do
    {mine, rest} = Enum.split_with(s.pending, fn {ls, _} -> pid in ls end)

    keys =
      mine
      |> Enum.reverse()
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(s.shown, &1))
      # One whose Sunset passed meanwhile was let go.
      |> Enum.filter(&Map.has_key?(s.notices, &1))

    sentences = for key <- keys, do: ServerNotice.sentence(s.notices[key])
    {sentences, %{s | pending: rest, shown: Enum.into(keys, s.shown)}}
  end

  @doc "The notices still in force at `now`, soonest Sunset first (none last), as data."
  def in_force(%__MODULE__{} = s, now \\ DateTime.utc_now()) do
    s.notices
    |> Map.values()
    |> Enum.filter(&ServerNotice.in_force?(&1, now))
    |> Enum.sort_by(&{&1.sunset && DateTime.to_unix(&1.sunset), &1.text || ""})
    |> Enum.map(&ServerNotice.to_map/1)
  end

  defp alive?(pid) when is_pid(pid) and node(pid) == node(), do: Process.alive?(pid)
  defp alive?(_), do: true
end
