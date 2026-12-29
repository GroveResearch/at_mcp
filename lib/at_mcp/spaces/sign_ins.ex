defmodule AtMcp.Spaces.SignIns do
  @moduledoc """
  OAuth sign-ins a person approved in a browser (`at_mcp-accounts login`),
  for accounts with no login key here: when each was made and when it ends
  (`oauth-sign-ins.json` in the state folder, by DID). The helper holds the
  session itself; this says how long it lasts.

  at_mcp is a loopback client, a public client to the authorization server,
  and its session lasts #{14} days from the sign-in. With no key to approve
  it again, at_mcp can't renew it alone: the operator signs in again before
  then. From #{2} days before the end, `status/2` says to.
  """

  @lifetime_days 14
  @warn_days 2

  @doc false
  def path,
    do:
      Application.get_env(:at_mcp, :sign_ins_path) ||
        Path.join(AtMcp.Inbound.Store.default_dir(), "oauth-sign-ins.json")

  @doc "How long a browser sign-in lasts."
  def lifetime_days, do: @lifetime_days

  @doc "Records a sign-in for `did` (as `handle`) made at `at`; answers when it ends."
  def record(did, handle \\ nil, at \\ DateTime.utc_now()) when is_binary(did) do
    at = DateTime.truncate(at, :second)
    until = DateTime.add(at, @lifetime_days * 86_400, :second)

    {:ok, :ok} =
      AtMcp.PrivateFile.mutate(path(), fn current ->
        data =
          Map.put(decode(current), did, %{
            "signed_in_at" => DateTime.to_iso8601(at),
            "until" => DateTime.to_iso8601(until),
            "handle" => handle
          })

        {:ok, Jason.encode!(%{"version" => 1, "accounts" => data}), :ok}
      end)

    until
  end

  @doc "The sign-in recorded for `did`, as `%{signed_in_at, until}`, or nil."
  def get(did) when is_binary(did) do
    with {:ok, contents} <- AtMcp.PrivateFile.read(path()),
         %{"signed_in_at" => at, "until" => until} = entry <- decode(contents)[did],
         {:ok, at, _} <- DateTime.from_iso8601(at),
         {:ok, until, _} <- DateTime.from_iso8601(until) do
      %{signed_in_at: at, until: until, handle: entry["handle"]}
    else
      _ -> nil
    end
  end

  @doc """
  Where `did`'s browser sign-in stands at `now`: nil when it has none;
  otherwise `%{until, status}`, status `active`, `renew_soon` (within
  #{@warn_days} days of the end) or `ended`.
  """
  def status(did, now \\ DateTime.utc_now()) do
    case get(did) do
      nil ->
        nil

      %{until: until} ->
        left = DateTime.diff(until, now, :second)

        status =
          cond do
            left <= 0 -> "ended"
            left <= @warn_days * 86_400 -> "renew_soon"
            true -> "active"
          end

        %{until: DateTime.to_iso8601(until), status: status}
    end
  end

  @doc """
  The sentence every Spaces tool result carries from #{@warn_days} days before
  `did`'s sign-in ends, and once it has ended, so the agent sees it and can
  tell its principal; nil before then, or with no browser sign-in.
  """
  def notice(did, now \\ DateTime.utc_now()) when is_binary(did) do
    with %{status: status, until: until} when status in ["renew_soon", "ended"] <-
           status(did, now) do
      handle = (get(did) || %{})[:handle]
      who = who(did, handle)
      {:ok, t, _} = DateTime.from_iso8601(until)
      date = Calendar.strftime(t, "%Y-%m-%d %H:%M UTC")

      if status == "ended",
        do:
          "The sign-in for #{who} ended #{date}: groups, notes and the invite inbox are stopped until its operator runs #{steps(did, handle)}." <>
            no_more_browser(did, handle),
        else:
          "Sign-in for #{who} ends #{date}; run #{steps(did, handle)}." <>
            no_more_browser(did, handle)
    else
      _ -> nil
    end
  end

  # The way to stop renewing it, where the account can have a login key.
  defp no_more_browser(did, handle) do
    if own_key?(did),
      do:
        " To need no browser again, give it a login key instead: #{key_steps(did, handle)}, once, with the account's main password.",
      else: ""
  end

  @doc "What a key-login account is told when the helper it signs in through can't run."
  def helper_down(why) when is_binary(why),
    do:
      "This account signs in with its login key, through at_mcp's Spaces helper, which can't run here (#{why}), so it can't sign in. Its operator fixes that, or gives the account an app password too (at_mcp-accounts update)."

  @doc """
  What an account with no sign-in yet is told it needs, for its first view;
  `key?` as `how/3` takes it.
  """
  def needed(did, handle, key? \\ nil) do
    key? = if is_nil(key?), do: own_key?(did), else: key?

    "Groups, notes and the invite inbox need an OAuth session with Spaces permission for #{who(did, handle)}; it signs in here with an app password. #{how(did, handle, key?)}"
  end

  @doc "`needed/2` for an account that has neither a login key nor a browser session here, else nil."
  def missing(did, handle) do
    if not AtMcp.Spaces.Login.key?(did) and
         match?({:ok, %{"held" => false}}, AtMcp.Spaces.Helper.call("oauth.status", %{did: did})),
       do: needed(did, handle)
  end

  # Whether `did` last signed in at the town's own server, the only one that
  # takes a login key. Not known yet counts as no: the browser sign-in works
  # on either.
  defp own_key?(did) do
    town = AtMcp.Network.spaces() && AtMcp.Network.town_pds_url()
    host = AtMcp.Spaces.Host.host(did)

    is_binary(town) and is_binary(host) and
      URI.parse(town).host == host |> String.split(":") |> hd()
  end

  @doc """
  How the account's operator gives it a session for Spaces. With `key?` (an
  account on Delvetown's server), its own login key first: one command, and
  it signs in again by itself from then on. A browser sign-in is for a person
  without the account's main password, and lasts #{@lifetime_days} days.
  """
  def how(did, handle, true) do
    "Its operator runs #{key_steps(did, handle)} on this installation and types the account's main password once (not an app password). Then they run at_mcp-accounts reload, or restart the MCP client if it starts at_mcp itself. From then on the account signs in with a login key of its own, with no browser. Without the main password: #{steps(did, handle)}, a browser sign-in that lasts #{@lifetime_days} days."
  end

  def how(did, handle, false),
    do:
      "Sign it in with at_mcp-accounts login: its operator runs #{steps(did, handle)} on this installation."

  @doc """
  The command that gives `did` its own login key, `at_mcp-accounts own-key`
  with the name this installation's accounts file gives it; an account the
  file doesn't name is saved by the same command, from its handle.
  """
  def key_steps(did, handle) do
    case named(did) do
      {:ok, name} ->
        "at_mcp-accounts own-key #{name}"

      :none ->
        "at_mcp-accounts own-key #{suggested_name(handle)} --handle #{AtMcp.Shell.quote(handle || "HANDLE")}" <>
          test_copy()
    end
  end

  # On a test copy the command names the copy's server: run without the
  # copy's settings, it would otherwise ask the network's own.
  defp test_copy do
    town = AtMcp.Network.town_pds_url()

    if is_binary(town) and town != AtMcp.Network.default_service(),
      do: " --service #{AtMcp.Shell.quote(town)}",
      else: ""
  end

  @doc """
  The commands that sign `did` in through a browser: `at_mcp-accounts login`
  with the name this installation's accounts file gives it. An account the
  file doesn't name (one `at_mcp-stdio` runs from its environment, say) is
  added first, since login takes a saved account: `add NAME --handle
  HANDLE`, then `login NAME`.
  """
  def steps(did, handle) do
    case named(did) do
      {:ok, name} ->
        "at_mcp-accounts login #{name}"

      :none ->
        name = suggested_name(handle)

        "at_mcp-accounts add #{name} --handle #{AtMcp.Shell.quote(handle || "HANDLE")}#{if own_key?(did), do: test_copy(), else: ""} (with its app password; it isn't in this installation's accounts file yet, and login needs it there), then at_mcp-accounts login #{name}"
    end
  end

  defp who(did, handle), do: "@" <> (handle || did)

  defp named(did) do
    with true <- is_binary(did),
         {:ok, accounts} <- AtMcp.AccountConfig.load(AtMcp.AccountConfig.path()),
         %{"id" => id} <- Enum.find(accounts, &(&1["did"] == did)) do
      {:ok, id}
    else
      _ -> :none
    end
  catch
    _, _ -> :none
  end

  # The handle's first label, where it makes an account name.
  defp suggested_name(handle) when is_binary(handle) do
    name = handle |> String.trim_leading("@") |> String.split(".") |> hd()
    if Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/, name), do: name, else: "NAME"
  end

  defp suggested_name(_), do: "NAME"

  defp decode(contents) when is_binary(contents) do
    case Jason.decode(contents) do
      {:ok, %{"accounts" => %{} = accounts}} -> accounts
      _ -> %{}
    end
  end

  defp decode(_missing), do: %{}
end
