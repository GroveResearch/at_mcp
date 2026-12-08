defmodule AtMcp.UpgradeNotice do
  @moduledoc """
  Whether a newer at_mcp is out, as each account's own PDS says it:
  `describeServer`'s `town.delve.atMcp`, `{"latest": "X.Y.Z", "minimum":
  "X.Y.Z"}`.

  Read through the describeServer read the agent-space switch already
  makes (`AtMcp.Spaces.town_features_for_agent_space/1`): every such read
  records what it says here, and an account's sign-in reads it when it
  hasn't been read for that account in the last hour (`check/1`), on a
  network with Spaces only.

  A read that fails counts toward the hour too, and keeps what was said
  before. Two reads at once may log the line twice; nothing worse.

  Running an older version than `latest` logs one line, once per account
  and version, and puts an `upgrade` entry in `get_account_context`. Older
  than `minimum` says too that the PDS may stop accepting it. at_mcp refuses
  nothing on this account.

  Says nothing where it can't be sure: no `town.delve`, a `town.delve`
  without `atMcp` (the agent model off says `town.delve` too, so its
  presence alone means nothing), a version that isn't `X.Y.Z`, or a dev
  build (`0.0.0-dev`). What it couldn't read is logged at debug only.

  What it found is in an ETS table this process owns, so a read costs a
  row, not a `:persistent_term` write.
  """

  use GenServer
  require Logger

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  @docs "https://github.com/GroveResearch/at_mcp/blob/main/docs/operations.md#upgrade"
  # Tests shorten it; nothing in a release sets it.
  defp reread_ms, do: Application.get_env(:at_mcp, :upgrade_notice_reread_ms, 60 * 60_000)

  @doc "The upgrade docs' address, as the notice gives it."
  def docs, do: @docs

  @doc """
  Reads the account's PDS's describeServer in the background, unless it was
  read for this account in the last hour. Called at each sign-in and
  refresh; never fails the sign-in.
  """
  def check(session) do
    did = ProtoRune.Session.did(session)

    if enabled?() and AtMcp.Network.spaces() != nil and is_binary(did) and stale?(did) and
         is_pid(Process.whereis(AtMcp.Accounts.TaskSupervisor)) do
      # Marked first, so a sign-in soon after doesn't read it again. Two at
      # the very same moment may both read; that costs a request, nothing more.
      mark_read(did)

      Task.Supervisor.start_child(AtMcp.Accounts.TaskSupervisor, fn ->
        read(session)
      end)
    end

    :ok
  end

  @doc false
  # The read itself, synchronous (tests): records what it says.
  def read(session) do
    case AtMcp.Spaces.town_features_for_agent_space(session) do
      {:ok, _} ->
        :ok

      # Unreadable now: the mark stays, so a PDS that keeps failing is asked
      # hourly, not at every refresh. What was said before is kept.
      {:error, reason} ->
        Logger.debug(
          "at_mcp upgrade notice: describeServer unread for #{ProtoRune.Session.did(session)}: #{inspect(reason)}"
        )

        :error
    end
  catch
    kind, reason ->
      Logger.debug("at_mcp upgrade notice: read failed: #{inspect({kind, reason})}")
      :error
  end

  @doc """
  Records what `did`'s PDS said in its describeServer's `town.delve`
  (a map, or nil where it says none), and logs the notice the first time
  it says one for this version.
  """
  def observe(did, town) when is_binary(did) do
    mark_read(did)
    notice = notice(own_version(), at_mcp_field(town))

    case notice do
      nil ->
        delete({:notice, did})

      %{} ->
        if get({:notice, did}) != notice do
          put({:notice, did}, notice)
          Logger.warning("#{notice.message} (account #{did})")
        end
    end

    notice
  rescue
    error ->
      Logger.debug("at_mcp upgrade notice: #{Exception.message(error)}")
      nil
  end

  def observe(_did, _town), do: nil

  @doc "The notice for `did`, for get_account_context: a map, or nil."
  def for_did(did) when is_binary(did), do: get({:notice, did})
  def for_did(_did), do: nil

  @doc false
  # Forgets everything recorded for `did` (tests).
  def forget(did) do
    delete({:notice, did})
    delete({:read_at, did})
  end

  @doc """
  The notice for a running version `own` and the PDS's `atMcp` field, or
  nil: only when both `own` and `latest` are `X.Y.Z` versions and `own` is
  older. `minimum`, where it is one and `own` is older, adds the warning.
  """
  def notice(own, %{"latest" => latest} = field) do
    with {:ok, own_v} <- release_version(own),
         {:ok, latest_v} <- release_version(latest),
         :lt <- Version.compare(own_v, latest_v) do
      below_minimum =
        case release_version(field["minimum"]) do
          {:ok, min_v} -> Version.compare(own_v, min_v) == :lt
          _ -> false
        end

      text = "at_mcp #{latest} is out; this is #{own}. Upgrade: #{@docs}"

      text =
        if below_minimum,
          do:
            text <>
              " This version is older than #{field["minimum"]}: the PDS may stop accepting this version.",
          else: text

      %{
        message: text,
        version: own,
        latest: latest,
        minimum: if(below_minimum, do: field["minimum"]),
        below_minimum: below_minimum,
        docs: @docs
      }
    else
      _ -> nil
    end
  end

  def notice(_own, _field), do: nil

  # A plain X.Y.Z, as releases are numbered: a pre-release (`0.0.0-dev`, a
  # dev build) or anything else says nothing.
  defp release_version(v) when is_binary(v) do
    case Version.parse(v) do
      {:ok, %Version{pre: []} = parsed} -> {:ok, parsed}
      _ -> :error
    end
  end

  defp release_version(_v), do: :error

  defp at_mcp_field(%{"atMcp" => %{} = field}), do: field

  defp at_mcp_field(%{"atMcp" => other}) do
    Logger.debug("at_mcp upgrade notice: town.delve.atMcp isn't an object: #{inspect(other)}")
    nil
  end

  defp at_mcp_field(_town), do: nil

  defp own_version do
    # Tests pin it; nothing in a release sets it.
    Application.get_env(:at_mcp, :upgrade_notice_version) ||
      to_string(Application.spec(:at_mcp, :vsn) || "")
  end

  defp enabled?, do: Application.get_env(:at_mcp, :upgrade_notice, true) != false

  defp stale?(did) do
    case get({:read_at, did}) do
      nil -> true
      at -> System.monotonic_time(:millisecond) - at >= reread_ms()
    end
  end

  defp mark_read(did), do: put({:read_at, did}, System.monotonic_time(:millisecond))

  defp table?, do: :ets.whereis(@table) != :undefined

  defp put(key, value) do
    if table?(), do: :ets.insert(@table, {key, value})
    :ok
  end

  defp get(key) do
    case table?() && :ets.lookup(@table, key) do
      [{_, value}] -> value
      _ -> nil
    end
  end

  defp delete(key) do
    if table?(), do: :ets.delete(@table, key)
    :ok
  end
end
