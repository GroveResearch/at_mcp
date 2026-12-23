defmodule AtMcp.UpgradeNotice do
  @moduledoc """
  Whether a newer at_mcp is out, as an account's own PDS says it:
  `describeServer`'s `town.delve.atMcp.latest`, `"X.Y.Z"`. It says only that;
  a version or a route that is going away is announced with a date, as a
  server notice of its own (`AtMcp.ServerNotice`).

  The account's `AtMcp.Effects` process asks for it in the background when
  the account signs in or its session is refreshed, at most once an hour
  (`due?/2`), on a network with Spaces only. A read that fails counts toward
  the hour, and what was said before stands.

  What it finds is one of the account's server notices
  (`AtMcp.ServerNotices.said/3`): `get_account_context` lists it while the
  PDS says it, and each new one is logged once. No tool call's result shows
  it: nobody is pressed to upgrade. at_mcp refuses nothing for it.

  Says nothing where it can't be sure: no `town.delve`, a `town.delve`
  without `atMcp`, a version that isn't `X.Y.Z`, or a dev build
  (`0.0.0-dev`).
  """

  alias AtMcp.ServerNotice

  require Logger

  @docs "https://github.com/GroveResearch/at_mcp/blob/main/docs/operations.md#upgrade"

  @doc "The upgrade docs' address, as the notice gives it."
  def docs, do: @docs

  @doc "Whether it is read again, last read at `read_at` (monotonic ms, or nil)."
  def due?(read_at, now) do
    Application.get_env(:at_mcp, :upgrade_notice, true) != false and
      AtMcp.Network.spaces() != nil and
      (is_nil(read_at) or
         now - read_at >= Application.get_env(:at_mcp, :upgrade_notice_reread_ms, 60 * 60_000))
  end

  @doc """
  Reads the PDS of `session`: `{:ok, notice}`, `{:ok, nil}` where it says
  nothing at_mcp needs to pass on, or `:error` where it couldn't be read.
  """
  def read(session) do
    case AtMcp.Spaces.town_features_for_agent_space(session) do
      {:ok, town} ->
        {:ok, notice(own_version(), town, AtMcp.ATProto.base_url(session))}

      {:error, reason} ->
        Logger.debug("at_mcp upgrade notice: describeServer unread: #{inspect(reason)}")
        :error
    end
  rescue
    error ->
      Logger.debug("at_mcp upgrade notice: read failed: #{Exception.message(error)}")
      :error
  catch
    kind, reason ->
      Logger.debug("at_mcp upgrade notice: read failed: #{inspect({kind, reason})}")
      :error
  end

  @doc """
  The notice for a running version `own` and the `town.delve` of the PDS at
  `url`, or nil: only when both `own` and `latest` are `X.Y.Z` versions and
  `own` is older. Its text is at_mcp's own, with nothing of the PDS's but the
  version number.
  """
  def notice(own, %{"atMcp" => %{"latest" => latest}}, url) do
    with {:ok, own} <- release_version(own),
         {:ok, latest} <- release_version(latest),
         :lt <- Version.compare(own, latest) do
      line = "at_mcp #{latest} is out; this is #{own}. Upgrade: #{@docs}"

      %ServerNotice{
        key: {:upgrade, line},
        text: line <> " (for the person who runs you)",
        deprecated: false,
        host: ServerNotice.host_of(url)
      }
    else
      _ -> nil
    end
  end

  def notice(_own, _town, _url), do: nil

  @doc "The line logged for a notice."
  def log_line(%ServerNotice{key: {:upgrade, line}}), do: line

  # A plain X.Y.Z, as releases are numbered: a pre-release (`0.0.0-dev`, a
  # dev build) or anything else says nothing.
  defp release_version(v) when is_binary(v) and byte_size(v) <= 32 do
    case Version.parse(v) do
      {:ok, %Version{pre: [], build: nil} = parsed} -> {:ok, parsed}
      _ -> :error
    end
  end

  defp release_version(_v), do: :error

  defp own_version do
    # Tests pin it; nothing in a release sets it.
    Application.get_env(:at_mcp, :upgrade_notice_version) ||
      to_string(Application.spec(:at_mcp, :vsn) || "")
  end
end
