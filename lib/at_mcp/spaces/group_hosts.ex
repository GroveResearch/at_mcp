defmodule AtMcp.Spaces.GroupHosts do
  @moduledoc """
  Where each group lives: its host, found from the group's own DID
  document, the way an account's PDS is found from its own. A group can be
  on any host that follows the Atmosphere Groups spec, and can move between
  them (§11), so at_mcp never assumes a group's host and never keys
  anything durable by one. The shared contract is delvetown-web#596's
  `group-resolution.md`; the AppView and the web follow it too.

  - **A group's host** (`of/1`): the group DID's document (`did:plc`
    through the PLC directory at_mcp uses, `AT_MCP_PLC_URL`; `did:web` at
    its host's `/.well-known/did.json`, never one with a path), and its
    `#atproto_pds` service of type `AtprotoPersonalDataServer`, as an
    origin: no path, no trailing slash.
  - **The host's service DID** (`service_did/1`): its `describeServer`'s
    `did` where it is bound to the host called (its own `did:web`, or a
    DID whose document names this origin as `#atgrp` or `#atproto_pds`),
    else `did:web:<its hostname>`, so a host can't have a member's token
    minted for another host's DID. A member's service
    auth names it as `aud`, with `#atgrp` (`aud/1`). The spec doesn't say
    which DID a host answers to: a gap noted on delvetown-web#596.
  - **Ours or not** (`ours?/1`): a group whose host is the one this
    installation founds groups on (`AT_MCP_GROUP_HOST`, else the network's
    own, `AtMcp.Network.default_group_host/1`). Only there does at_mcp use
    group-host's own `org.atgrp.internal.*` methods.
  - **Caching**: a group's host for #{div(12 * 60_000, 60_000)} minutes, a failed
    resolution for #{div(2 * 60_000, 60_000)} (one that couldn't be read, #{div(60_000, 60_000)}); a host's
    service DID for an hour. Keyed by the group's DID, never by host.
  - **Migration**: when a host turns a member's call down in a way that
    says the group may have left (`moved?/1`), `forget/1` drops the group's
    cached host, and the caller resolves once more and, if the host
    changed, tries once more (`AtMcp.Spaces`). Credentials don't move with
    a group: a service token names its host's DID, and at_mcp mints one per
    call, for that call's host.

  Every fetch to an address a DID document names goes through
  `AtMcp.Spaces.Guard`. The table is owned by this process, so a cached
  host costs one row.
  """
  use GenServer

  alias AtMcp.Effects.Failure
  alias AtMcp.Spaces.Guard

  @table __MODULE__

  @host_ttl 12 * 60_000
  @refused_ttl 2 * 60_000
  @unread_ttl 60_000
  @service_ttl 60 * 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  The host this installation founds groups on, `{:ok, %{url: origin, did:
  service DID}}`: `AT_MCP_GROUP_HOST`, else the network's own. Its address
  is the operator's, so it is fetched as trusted (`AtMcp.Spaces.Guard`).
  """
  def founding do
    case founding_url() do
      nil ->
        {:error,
         Failure.new(:refused,
           detail: :no_group_host,
           message:
             "No group host is configured for this installation for founding groups (AT_MCP_GROUP_HOST)."
         )}

      url ->
        with {:ok, %{did: did} = described} <- described(url, true) do
          {:ok, %{url: url, did: did, domains: described.domains}}
        end
    end
  end

  @doc "The founding host's origin, or nil when none is configured."
  def founding_url do
    case Application.get_env(:at_mcp, :group_host) ||
           AtMcp.Network.default_group_host(AtMcp.Network.name()) do
      nil -> nil
      url -> origin(url)
    end
  end

  @doc "Whether `url` is this installation's founding host (`founding/0`)."
  def ours?(url) when is_binary(url), do: origin(url) == founding_url()
  def ours?(_url), do: false

  @doc """
  `group`'s host: `{:ok, %{url: origin, did: service DID, ours: boolean}}`,
  or the refusal or failure saying why it can't be found.
  """
  def of(group) when is_binary(group) do
    now = now()

    case lookup({:group, group}) do
      {:ok, {:host, url, handle}, until} when until > now ->
        host(url, handle)

      {:ok, {:failed, failure}, until} when until > now ->
        {:error, failure}

      _ ->
        case resolve(group) do
          {:ok, url, handle} ->
            :ets.insert(@table, {{:group, group}, {:host, url, handle}, now + @host_ttl})
            host(url, handle)

          {:error, %Failure{kind: kind} = failure} ->
            ttl = if kind == :refused, do: @refused_ttl, else: @unread_ttl
            :ets.insert(@table, {{:group, group}, {:failed, failure}, now + ttl})
            {:error, failure}
        end
    end
  end

  def of(_group), do: {:error, unresolvable("(none)", "it isn't a DID")}

  @doc "The cached host of `group`, if any, without resolving it."
  def cached(group) do
    case lookup({:group, group}) do
      {:ok, {:host, url, _handle}, until} -> if until > now(), do: url
      _ -> nil
    end
  end

  @recheck_every 60_000
  @forced_every 5_000

  @doc """
  Whether `group` has moved away from its cached host: its DID document is
  read again (at most once a minute per group, whoever asks), and only an
  answer naming another host replaces the cached one, `{:moved, host}`. A
  read that fails, or names the same host, leaves the cache as it was,
  `:same`; so does a group with nothing cached.
  """
  #
  # `force: true` skips the once-a-minute limit, for the strongest signal:
  # the group's own host refusing it as gone (`AtMcp.Spaces`' member calls),
  # which happens at most once per call.
  def recheck(group, opts \\ [])

  def recheck(group, opts) when is_binary(group) do
    now = now()

    with url when is_binary(url) <- cached(group),
         true <-
           if(Keyword.get(opts, :force, false),
             do: recheck_due?({:forced, group}, now, @forced_every),
             else: recheck_due?(group, now, @recheck_every)
           ),
         {:ok, new, handle} when new != url <- resolve(group) do
      :ets.insert(@table, {{:group, group}, {:host, new, handle}, now + @host_ttl})

      case host(new, handle) do
        {:ok, host} -> {:moved, host}
        _ -> :same
      end
    else
      _ -> :same
    end
  end

  def recheck(_group, _opts), do: :same

  # A forced recheck has its own, short floor: the strong signals that
  # force one (our host refusing the group, the account's own listing
  # naming it) can't each cost a directory read, call after call.
  defp recheck_due?(key, now, every) do
    case lookup({:recheck, key}) do
      {:ok, _, until} when until > now ->
        false

      _ ->
        :ets.insert(@table, {{:recheck, key}, :recheck, now + every})
        true
    end
  end

  @doc "Drops `group`'s cached host, so the next call resolves it again."
  def forget(group) do
    :ets.delete(@table, {:group, group})
    :ok
  end

  @doc false
  # Every cached host and service DID; for tests that change hosts.
  def forget_all do
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc """
  Whether a host's answer to a member's call says the group may have left
  it (§11): the group or its repo isn't there, it is deactivated, or the
  host refused the connection or didn't resolve.
  """
  def moved?(%Failure{status: 404}), do: true

  def moved?(%Failure{detail: detail})
      when detail in [
             "GroupNotFound",
             "RepoNotFound",
             "AccountDeactivated",
             "RepoDeactivated",
             "RepoTakendown",
             "AccountTakendown",
             "RepoSuspended",
             "AccountSuspended",
             "AccountNotFound",
             :no_such_host,
             "no_such_host",
             :connection_refused
           ],
      do: true

  def moved?(_failure), do: false

  @doc "The `aud` of a member's service auth for the host with service DID `did`."
  def aud(did), do: did <> "#atgrp"

  @doc """
  The host at `url`'s service DID: its `describeServer`'s `did`, or
  `did:web:<hostname>` where that can't be read.
  """
  #
  # Another host's claimed DID is used only when it is that host's own name
  # (`did:web:<its hostname>`): a member's token names it as `aud`, and a
  # host that could name another's DID (ours, say) would be handed tokens it
  # could replay there. Anything else is the `did:web` fallback.
  def service_did(url) do
    case described(url, ours?(url)) do
      {:ok, %{did: did}} -> did
      {:error, _} -> fallback_did(url)
    end
  end

  # The DID a host claims, bound to the host that was called: its own
  # `did:web`, or a DID whose document names this origin as its `#atgrp`
  # or `#atproto_pds` service. Anything else isn't used: the `did:web`
  # fallback, which only this host's own name can answer to, is.
  defp bound_did(did, url) do
    cond do
      did == fallback_did(url) -> did
      names_origin?(did, url) -> did
      true -> fallback_did(url)
    end
  end

  defp names_origin?("did:" <> _ = did, url) do
    with {:ok, doc_url, trusted?} <- doc_url(did),
         {:ok, doc} <- fetch_doc(did, doc_url, trusted?) do
      Enum.any?(List.wrap(doc["service"]), fn
        %{"id" => id, "serviceEndpoint" => endpoint} when is_binary(id) and is_binary(endpoint) ->
          id in ["#atgrp", did <> "#atgrp", "#atproto_pds", did <> "#atproto_pds"] and
            origin(endpoint) == url

        _ ->
          false
      end)
    else
      _ -> false
    end
  end

  defp names_origin?(_did, _url), do: false

  defp doc_url("did:plc:" <> _ = did) do
    plc =
      String.trim_trailing(Application.get_env(:at_mcp, :plc_url) || "https://plc.directory", "/")

    {:ok, plc <> "/" <> did, true}
  end

  defp doc_url("did:web:" <> rest) do
    case String.split(rest, ":") do
      [host] when host != "" -> {:ok, "https://#{URI.decode(host)}/.well-known/did.json", false}
      _ -> :error
    end
  end

  defp doc_url(_did), do: :error

  # `handle` is what the group's DID document claims (its first at://
  # alsoKnownAs), unverified: `AtMcp.Spaces` checks it resolves back.
  # Our own host's DID is the one at_mcp founds groups with, so its
  # describeServer must answer; another host's falls back (`service_did/1`).
  defp host(url, handle) do
    if ours?(url) do
      with {:ok, %{did: did}} <- described(url, true),
           do: {:ok, %{url: url, did: did, ours: true, handle: handle}}
    else
      {:ok, %{url: url, did: service_did(url), ours: false, handle: handle}}
    end
  end

  defp fallback_did(url) do
    %URI{host: host, port: port, scheme: scheme} = URI.parse(url)

    if (scheme == "https" and port == 443) or (scheme == "http" and port == 80),
      do: "did:web:" <> host,
      else: "did:web:" <> host <> "%3A" <> Integer.to_string(port)
  end

  # describeServer at `url`: its DID and handle domains, for an hour.
  # The founding host's answer is required (its DID is the one at_mcp
  # founds groups with); another host's is a hint.
  defp described(url, trusted?) do
    now = now()

    case lookup({:described, url}) do
      {:ok, {:failed, failure}, until} when until > now ->
        {:error, failure}

      {:ok, described, until} when until > now ->
        {:ok, described}

      _ ->
        case fetch(url <> "/xrpc/com.atproto.server.describeServer", trusted?) do
          {:ok, %{"did" => "did:" <> _ = did} = body} ->
            # Our own host's DID is the operator's; another's is bound to
            # the host called (`bound_did/2`).
            did = if trusted?, do: did, else: bound_did(did, url)
            described = %{did: did, domains: body["availableUserDomains"]}
            :ets.insert(@table, {{:described, url}, described, now + @service_ttl})
            {:ok, described}

          {:ok, _} ->
            described_failed(
              url,
              Failure.new(:indeterminate,
                detail: :group_host_unavailable,
                message: "The group host at #{url} gave no DID in its describeServer.",
                service: :group_host
              )
            )

          {:error, %Failure{} = f} ->
            described_failed(url, %{f | service: :group_host})
        end
    end
  end

  # A describeServer that failed is kept as that for a while, so a host
  # that stalls it isn't asked again at every call.
  defp described_failed(url, failure) do
    :ets.insert(@table, {{:described, url}, {:failed, failure}, now() + @refused_ttl})
    {:error, failure}
  end

  # --- resolving a group's DID ---

  defp resolve("did:plc:" <> _ = did) do
    plc =
      String.trim_trailing(Application.get_env(:at_mcp, :plc_url) || "https://plc.directory", "/")

    with {:ok, doc} <- fetch_doc(did, plc <> "/" <> did, true),
         {:ok, url} <- pds_of(did, doc),
         do: {:ok, url, handle_claim(doc)}
  end

  defp resolve("did:web:" <> rest = did) do
    case String.split(rest, ":") do
      [host] when host != "" ->
        host = URI.decode(host)

        with {:ok, doc} <- fetch_doc(did, "https://#{host}/.well-known/did.json", false),
             {:ok, url} <- pds_of(did, doc),
             do: {:ok, url, handle_claim(doc)}

      _ ->
        {:error, unresolvable(did, "a did:web with a path isn't a group at_mcp resolves")}
    end
  end

  defp resolve(did), do: {:error, unresolvable(did, "it isn't a did:plc or did:web")}

  defp handle_claim(doc) do
    Enum.find_value(List.wrap(doc["alsoKnownAs"]), fn
      "at://" <> handle when handle != "" -> String.downcase(handle)
      _ -> nil
    end)
  end

  defp fetch_doc(did, url, trusted?) do
    case fetch(url, trusted?) do
      {:ok, %{"id" => ^did} = doc} ->
        {:ok, doc}

      {:ok, _} ->
        {:error, unresolvable(did, "its DID document isn't its own")}

      {:error, %Failure{status: status}} when status in [404, 410] ->
        {:error, unresolvable(did, "no DID document is registered for it")}

      {:error, %Failure{} = f} ->
        {:error, f}
    end
  end

  # The document's `#atproto_pds` (or `<did>#atproto_pds`), of type
  # AtprotoPersonalDataServer, as an origin.
  defp pds_of(did, doc) do
    found =
      Enum.find_value(List.wrap(doc["service"]), fn
        %{"id" => id, "type" => "AtprotoPersonalDataServer", "serviceEndpoint" => url}
        when is_binary(url) ->
          if id in ["#atproto_pds", did <> "#atproto_pds"], do: url

        _ ->
          nil
      end)

    case found && origin(found) do
      origin when is_binary(origin) ->
        case Guard.check_url(origin) do
          :ok ->
            {:ok, origin}

          # The founding host may be on a private network of the
          # operator's; it is theirs, so a group there resolves.
          {:error, _} = refused ->
            if origin == founding_url(), do: {:ok, origin}, else: refused
        end

      _ ->
        {:error, unresolvable(did, "its DID document names no host (#atproto_pds)")}
    end
  end

  defp fetch(url, trusted?) do
    case Guard.request([method: :get, url: url], cap: Guard.cap(:document), trusted: trusted?) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, if(is_map(body), do: body, else: %{})}

      {:ok, %{status: status, body: body}} ->
        body = if is_map(body), do: body, else: %{}
        kind = if status in 400..499, do: :refused, else: :indeterminate

        {:error,
         Failure.new(kind,
           status: status,
           detail: body["error"],
           message: "#{Guard.origin(url)} answered #{status}",
           service: :group_host
         )}

      {:error, %Failure{} = f} ->
        {:error, %{f | service: :group_host}}

      {:error, %{reason: :econnrefused}} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :connection_refused,
           message: "#{Guard.origin(url)} refused the connection",
           service: :group_host
         )}

      {:error, %{reason: :nxdomain}} ->
        {:error,
         Failure.new(:refused,
           detail: :no_such_host,
           message: "#{URI.parse(url).host} doesn't exist: DNS has no such name",
           service: :group_host
         )}

      {:error, _} ->
        {:error,
         Failure.new(:indeterminate,
           detail: :transport,
           message: "#{Guard.origin(url)} didn't answer",
           service: :group_host
         )}
    end
  end

  defp unresolvable(did, why),
    do:
      Failure.new(:refused,
        detail: :group_unresolvable,
        message: "#{did}'s host couldn't be found: #{why}.",
        service: :group_host
      )

  @doc "A URL's origin: scheme, host and port, no path, no trailing slash."
  def origin(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["https", "http"] and is_binary(host) and host != "" ->
        port = uri.port
        host = if String.contains?(host, ":"), do: "[#{host}]", else: String.downcase(host)

        if (scheme == "https" and port == 443) or (scheme == "http" and port == 80),
          do: "#{scheme}://#{host}",
          else: "#{scheme}://#{host}:#{port}"

      _ ->
        nil
    end
  end

  def origin(_url), do: nil

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, value, until}] -> {:ok, value, until}
      _ -> :none
    end
  rescue
    ArgumentError -> :none
  end

  defp now, do: System.monotonic_time(:millisecond)
end
