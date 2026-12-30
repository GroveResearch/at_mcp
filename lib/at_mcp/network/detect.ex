defmodule AtMcp.Network.Detect do
  @moduledoc """
  Which network a process runs on when `AT_MCP_NETWORK` doesn't say (#433):
  the one its accounts are hosted on, or delve with no account yet.

  One network per process (`AtMcp.Network` is read everywhere), so this runs
  before anything reads it: at the service's start, before `at_mcp-accounts`
  runs a command, and in `at_mcp-stdio` before its account starts. An
  explicit `AT_MCP_NETWORK` (or `config :at_mcp, network:`) always wins and
  is never second-guessed.

  An account is on delve when its PDS is delve's (`pds.delve.town`), and on
  bluesky otherwise. Its PDS is the `service` the accounts file saved for it,
  which a sign-in verified when it was saved, so detection needs no network
  for the accounts file: later boots are offline and deterministic, and
  nothing is written back. Only an account with no saved service (an
  `AT_MCP_HANDLE` migrated at first boot, `at_mcp-stdio`, `add` without
  `--service`) is resolved: its handle to a DID, the DID's document to its
  `#atproto_pds`. A resolution that fails stops with what to set, never a
  silent fallback to Bluesky. Accounts on different networks stop too,
  naming each and `AT_MCP_NETWORK`: one process can't run both.

  Town membership isn't consulted for an account hosted elsewhere: the delve
  AppView answers membership only for the signed-in viewer
  (`town.delve.membership.getMembership`, 401 `AuthMissing` without a
  session), and a session needs the network decided first. Such an account
  sets `AT_MCP_NETWORK=delve`, as it had to before.
  """

  alias AtMcp.Network

  @doc """
  The network these accounts are on: `{:ok, network, how}`, or `{:error,
  message}`. Each account is a map with `"id"`, `"handle"`, `"did"` and
  `"service"` (string or atom keys); `resolve` takes a handle or DID to its
  PDS URL.
  """
  def decide(accounts, resolve \\ &resolve_pds/1)

  def decide([], _resolve), do: {:ok, :delve, :no_accounts}

  def decide(accounts, resolve) do
    found = Enum.map(accounts, fn account -> {account, account_network(account, resolve)} end)

    case Enum.find(found, &match?({_, {:error, _}}, &1)) do
      {account, {:error, why}} ->
        {:error,
         "at_mcp couldn't tell which network #{label(account)} is on: #{why}. Set AT_MCP_NETWORK to delve or bluesky (or give the account's PDS, AT_MCP_SERVICE or --service)."}

      nil ->
        case found |> Enum.map(fn {_, {:ok, n}} -> n end) |> Enum.uniq() do
          [network] ->
            {:ok, network, {:accounts, length(accounts)}}

          _ ->
            listed =
              Enum.map_join(found, "; ", fn {a, {:ok, n}} -> "#{label(a)} on #{n}" end)

            {:error,
             "These accounts are on different networks (#{listed}), and one at_mcp runs on one network. Set AT_MCP_NETWORK to the one to run (the accounts on the other can't sign in to it), or keep each network's accounts in their own accounts file."}
        end
    end
  end

  @doc """
  Sets the process's network from `accounts` unless one is set explicitly:
  `:ok`, or `{:error, message}` with nothing set.
  """
  def ensure(accounts, resolve \\ &resolve_pds/1) do
    if explicit?() do
      _ = Network.name()
      :ok
    else
      case decide(accounts, resolve) do
        {:ok, network, how} ->
          Application.put_env(:at_mcp, :network, network)
          Application.put_env(:at_mcp, :network_detected, how)
          :ok

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Whether a reloaded accounts file still fits the running network: `:ok`,
  or `{:error, {:network_mismatch, message}}`. A network detected at start
  is the process's for good, so a file whose accounts are on another, or on
  several, is refused and the running accounts keep running; a restart
  detects anew. One set explicitly is never second-guessed, and a file with
  no accounts fits any.
  """
  def still([]), do: :ok

  def still(accounts) do
    case detected() do
      nil -> :ok
      # Started with no account (delve by default): nothing ran on it, so
      # the first accounts decide, as they would have at start.
      :no_accounts -> redecide(accounts)
      {:accounts, _} -> same(accounts)
    end
  end

  defp redecide(accounts) do
    case decide(accounts, fn _ -> {:error, "it has no PDS saved"} end) do
      {:ok, network, how} ->
        switched = network != Network.name()
        Application.put_env(:at_mcp, :network, network)
        Application.put_env(:at_mcp, :network_detected, how)
        if switched, do: restart_inbound()
        :ok

      {:error, message} ->
        {:error, {:network_mismatch, message <> " Nothing was reloaded."}}
    end
  end

  # The shared event stream takes its network's collections when it starts
  # (AtMcp.Inbound): it starts again on the new network. Nothing tracked
  # yet, as no account ran.
  defp restart_inbound do
    with pid when is_pid(pid) <- Process.whereis(AtMcp.Supervisor),
         :ok <- Supervisor.terminate_child(pid, AtMcp.Inbound) do
      _ = Supervisor.restart_child(pid, AtMcp.Inbound)
    end

    :ok
  end

  defp same(accounts) do
    if detected() == nil do
      :ok
    else
      running = Network.name()

      # The file's accounts all have their PDS saved: nothing to resolve.
      case decide(accounts, fn _ -> {:error, "it has no PDS saved"} end) do
        {:ok, ^running, _} ->
          :ok

        {:ok, other, _} ->
          {:error,
           {:network_mismatch,
            "The accounts file's accounts are on #{other}, but this service runs on #{running}, detected at its start. Restart it to run on #{other}, or set AT_MCP_NETWORK. Nothing was reloaded."}}

        {:error, message} ->
          {:error, {:network_mismatch, message <> " Nothing was reloaded."}}
      end
    end
  end

  @doc "Whether the network was set explicitly (`AT_MCP_NETWORK`), not detected."
  def explicit? do
    Application.get_env(:at_mcp, :network) != nil and
      Application.get_env(:at_mcp, :network_detected) == nil
  end

  @doc "How the running network was detected, or nil when it was set explicitly."
  def detected, do: Application.get_env(:at_mcp, :network_detected)

  @doc "One account's network: `{:ok, :delve | :bluesky}` or `{:error, why}`."
  def account_network(account, resolve \\ &resolve_pds/1) do
    case field(account, "service") do
      service when is_binary(service) and service != "" ->
        {:ok, Network.hosted_on(service)}

      _ ->
        case field(account, "did") || field(account, "handle") do
          who when is_binary(who) and who != "" ->
            with {:ok, pds} <- resolve.(who), do: {:ok, Network.hosted_on(pds)}

          _ ->
            {:error, "it names no handle, DID or PDS"}
        end
    end
  end

  # An account's field under its string key or its atom key, from a fixed
  # table: never an atom made from a string, which in a fresh VM (stdio
  # under a release's eval) may not exist yet.
  @keys %{"id" => :id, "handle" => :handle, "did" => :did, "service" => :service}

  defp field(account, key), do: Map.get(account, key) || Map.get(account, Map.fetch!(@keys, key))

  defp label(account) do
    id = field(account, "id")
    who = field(account, "handle") || field(account, "did")

    cond do
      id && who -> "#{id} (@#{String.trim_leading(who, "@")})"
      who -> "@#{String.trim_leading(who, "@")}"
      true -> to_string(id)
    end
  end

  @doc """
  A handle's or DID's PDS URL, from its DID document's `#atproto_pds`. A
  handle resolves as atproto has it: the `_atproto` DNS TXT record, then
  `https://HANDLE/.well-known/atproto-did`.
  """
  def resolve_pds(who) do
    # Its HTTP client may not be running yet: at_mcp-stdio detects before
    # any application starts (as a release's `eval` runs it), and without
    # it every HTTPS lookup fails.
    {:ok, _} = Application.ensure_all_started(:req)

    with {:ok, did} <- resolve_did(who),
         {:ok, doc} <- did_document(did) do
      case pds_of(doc) do
        nil -> {:error, "#{did}'s DID document names no PDS"}
        pds -> {:ok, pds}
      end
    end
  end

  @doc "The DID a handle names now, or a DID as it is."
  def resolve_did(who) do
    {:ok, _} = Application.ensure_all_started(:req)

    case String.trim_leading(String.trim(who), "@") do
      "did:" <> _ = did -> {:ok, did}
      handle -> handle_did(handle)
    end
  end

  defp did_document(did) do
    case AtMcp.Actors.did_document(did) do
      {:ok, doc} -> {:ok, doc}
      {:error, %{message: m}} when is_binary(m) -> {:error, String.trim_trailing(m, ".")}
      {:error, _} -> {:error, "#{did}'s DID document couldn't be read"}
    end
  end

  @doc false
  def pds_of(doc) do
    Enum.find_value(doc["service"] || [], fn s ->
      if is_binary(s["id"]) and String.ends_with?(s["id"], "#atproto_pds") and
           is_binary(s["serviceEndpoint"]),
         do: s["serviceEndpoint"]
    end)
  end

  defp handle_did(handle) do
    with nil <- dns_did(handle),
         :none <- https_did("https://#{handle}/.well-known/atproto-did") do
      {:error, "the handle @#{handle} doesn't resolve to a DID (DNS or HTTPS)"}
    else
      {:error, why} -> {:error, "https://#{handle} #{why}"}
      "did:" <> _ = did -> {:ok, did}
      _ -> {:error, "the handle @#{handle} doesn't resolve to a DID (DNS or HTTPS)"}
    end
  end

  defp dns_did(handle) do
    (~c"_atproto." ++ String.to_charlist(handle))
    |> :inet_res.lookup(:in, :txt, timeout: 5_000)
    |> Enum.find_value(fn parts ->
      case to_string(parts) do
        "did=" <> did -> String.trim(did)
        _ -> nil
      end
    end)
  rescue
    _ -> nil
  end

  @doc false
  # The DID a handle's own server names; `:none` when it names none, or no
  # such host exists; `{:error, why}` when it couldn't be asked, which says
  # nothing about the handle. The certificate authorities are given here too:
  # `at_mcp-accounts` runs without the server's defaults (`UserAgent`).
  def https_did(url) do
    options =
      [redirect: false, retry: false, receive_timeout: 10_000, decode_body: false] ++
        AtMcp.UserAgent.ca_options()

    case Req.get(url, options) do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        String.trim(body)

      {:ok, _} ->
        :none

      {:error, %{reason: :nxdomain}} ->
        :none

      {:error, %{reason: {:tls_alert, {alert, _}}}} ->
        {:error, tls_failed(alert)}

      {:error, %{reason: reason}} when is_atom(reason) ->
        {:error, "couldn't be reached (#{reason})"}

      {:error, _} ->
        {:error, "couldn't be reached"}
    end
  rescue
    _ -> :none
  end

  defp tls_failed(alert)
       when alert in [:unknown_ca, :bad_certificate, :certificate_expired, :certificate_unknown],
       do:
         "couldn't be reached: its certificate isn't trusted (#{alert}). A test network with its own certificate authority needs AT_MCP_CA_FILE"

  defp tls_failed(alert), do: "couldn't be reached (#{alert})"
end
