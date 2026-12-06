defmodule AtMcp.Network.AppView do
  @moduledoc """
  Which AppView a process on delve sends its AppView calls to: the
  `atproto-proxy` its PDS forwards them by, the server direct reads go to,
  the reader at_mcp lists on an inbox, and the client whose read grants it
  approves.

  Delvetown's own AppView (`did:web:api.delve.town`) is right only for
  accounts on Delvetown's own PDS. Pointed at a test or staging copy of the
  PDS, at_mcp used to keep proxying to production's AppView. Now:

    1. `config :at_mcp, appview: [service: ..., url: ...]` (application
       configuration, the end-to-end suite's and the staging harness's)
       wins, as before.
    2. `AT_MCP_APPVIEW`, a `did:web` DID (`did:web:api.example`, or with its
       service id, `did:web:api.example#bsky_appview`), names it. Its URL is
       the DID's host, over https (http only for a loopback host).
    3. Unset, on delve, with every account on Delvetown's own PDS:
       Delvetown's AppView, whatever `AT_MCP_WEB_ORIGIN` says (a link
       setting never moves the client production login keys approve
       grants for). Nothing is fetched, so these boots stay offline. With
       no account and no other web origin, the same.
    4. Otherwise it is derived, once, at start: the web app's origin is
       `AT_MCP_WEB_ORIGIN`, or else the origin of the links the PDS's
       `com.atproto.server.describeServer` gives (its terms of service and
       privacy policy pages, which the web serves). The web's
       `/settings.json` names the AppView (`appviewDid`, with `appviewUrl`
       on the same host) and the PDS it pairs with (`pdsDid`), which must be
       the PDS's own DID from `describeServer`: a guard against a web for
       another PDS, not authentication (the PDS chooses its web, and it
       already acts as the account). With no account yet and
       `AT_MCP_WEB_ORIGIN` set, the PDS is that file's `pdsUrl`. A derived
       AppView is never Delvetown's own. Anything missing, unreachable or
       not matching stops the process, naming `AT_MCP_APPVIEW`: it never
       falls back to production's AppView.

  Bluesky's accounts are on many PDSes, all served by Bluesky's AppView, so
  on bluesky nothing here changes the network's own.

  With `AT_MCP_APPVIEW_CLIENT_ID` unset, the client whose grants at_mcp
  approves follows the AppView at_mcp runs with, however it was named:
  `<AppView origin>/oauth/client-metadata.json`, as Delvetown's own is.

  A reload (`still/1`) keeps the AppView decided at start, and refuses an
  accounts file that would need another one: a restart decides again.
  """

  alias AtMcp.Network

  @service_id "#bsky_appview"

  @doc """
  Decides the process's AppView for `accounts` (maps with `"service"`, as
  `AtMcp.Network.Detect` takes them): `:ok`, or `{:error, message}` with
  nothing set. Runs after the network is decided. `fetch` takes a URL to
  `{:ok, decoded_json_map}` or `{:error, why}`.
  """
  def ensure(accounts, fetch \\ &fetch_json/1) do
    Application.delete_env(:at_mcp, :appview_resolved)

    case decide(accounts, fetch) do
      {:ok, :default} ->
        :ok

      {:ok, {_service, _url, _how} = resolved} ->
        Application.put_env(:at_mcp, :appview_resolved, resolved)
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc "What `ensure/2` would set: `{:ok, :default}`, `{:ok, {service, url, how}}`, or `{:error, message}`."
  def decide(accounts, fetch \\ &fetch_json/1) do
    cond do
      Application.fetch_env(:at_mcp, :appview) != :error ->
        {:ok, :default}

      setting = Application.get_env(:at_mcp, :appview_setting) ->
        with {:ok, service, url} <- parse(setting) do
          {:ok, {service, url, :setting}}
        else
          {:error, why} -> {:error, "AT_MCP_APPVIEW #{why}."}
        end

      Network.name() != :delve ->
        {:ok, :default}

      mixed?(accounts) ->
        {:error, mixed_error()}

      true ->
        case {test_pdses(accounts), accounts, own_web?()} do
          # Every account on Delvetown's own PDS: its AppView, whatever web
          # the links go to. A link setting alone never moves the client
          # production login keys approve grants for.
          {[], [_ | _], _} -> {:ok, :default}
          {[], [], true} -> {:ok, :default}
          # No account yet, and a test copy's web: the AppView that web
          # names for its own PDS.
          {[], [], false} -> derive_from_web(fetch)
          {pdses, _, _} -> derive(pdses, fetch)
        end
    end
  end

  @doc """
  Whether a reloaded accounts file fits the AppView decided at start:
  `:ok`, or `{:error, {:appview_mismatch, message}}`.
  """
  def still(accounts) do
    running = Application.get_env(:at_mcp, :appview_resolved)

    cond do
      Application.fetch_env(:at_mcp, :appview) != :error -> :ok
      match?({_, _, :setting}, running) -> :ok
      Network.name() != :delve -> :ok
      mixed?(accounts) -> {:error, {:appview_mismatch, mixed_error() <> " Nothing was reloaded."}}
      true -> same(accounts, running)
    end
  end

  # Started on the network's own AppView, every account must still be on
  # the network's own PDS; started on one derived for a PDS, every account
  # must be on that PDS (or the network's own, when it was derived for the
  # web origin alone).
  defp same(accounts, running) do
    now =
      case test_pdses(accounts) do
        [] -> nil
        [pds] -> pds
        _ -> :many
      end

    ok? =
      case running do
        nil ->
          now == nil

        {_, _, {:derived, pds}} ->
          now == pds or (now == nil and pds == origin(Network.default_service()))

        _ ->
          false
      end

    if ok?, do: :ok, else: mismatch(accounts)
  end

  defp mismatch(accounts) do
    pdses = test_pdses(accounts)

    on =
      if pdses == [],
        do: "Delvetown's own PDS",
        else: Enum.join(pdses, ", ")

    {:error,
     {:appview_mismatch,
      "The accounts file's accounts are on #{on}, which needs another AppView than the one this service chose at its start (#{Network.appview_service()}). Restart it to decide again, or set AT_MCP_APPVIEW. Nothing was reloaded."}}
  end

  # The PDS origins of the accounts that aren't on the network's own PDS.
  # An account with no saved service signs in at the network's own PDS
  # (AT_MCP_SERVICE unset), so it counts as on it.
  # Whether some account is on the network's own PDS (one with no saved
  # service signs in there) beside one that isn't: one process has one
  # AppView, and a production account must never run on a test copy's.
  defp mixed?(accounts) do
    own = host(Network.default_service())

    test_pdses(accounts) != [] and
      Enum.any?(accounts, fn a ->
        s = service(a)
        not (is_binary(s) and s != "") or host(s) == own
      end)
  end

  defp mixed_error do
    "These accounts are on Delvetown's own PDS and on another PDS too, and one at_mcp runs with one AppView: " <>
      "a production account must never run on a test copy's AppView. Keep each PDS's accounts in their own installation (accounts file, state folder)."
  end

  defp test_pdses(accounts) do
    own = host(Network.default_service())

    accounts
    |> Enum.map(&service/1)
    |> Enum.filter(&(is_binary(&1) and &1 != "" and host(&1) != own))
    |> Enum.map(&origin/1)
    |> Enum.uniq()
  end

  defp own_web? do
    case Application.get_env(:at_mcp, :web_origin) do
      origin when is_binary(origin) and origin != "" ->
        origin(origin) == origin(Network.own_web_origin())

      _ ->
        true
    end
  end

  defp derive([_, _ | _] = pdses, _fetch) do
    {:error,
     unknown(
       Enum.join(pdses, " and "),
       "its accounts are on more than one PDS that isn't Delvetown's own"
     )}
  end

  defp derive(pdses, fetch) do
    pds = List.first(pdses) || Network.default_service()

    with {:ok, described} <- get(fetch, pds <> "/xrpc/com.atproto.server.describeServer", pds),
         {:ok, pds_did} <- string(described, "did", "its describeServer names no DID", pds),
         {:ok, web} <- web_origin(described, pds),
         {:ok, settings} <- get(fetch, web <> "/settings.json", pds),
         :ok <- paired(settings, pds_did, web, pds),
         {:ok, did} <-
           string(settings, "appviewDid", "#{web}/settings.json names no appviewDid", pds),
         {:ok, service, url} <- from_settings(did, settings, web, pds) do
      {:ok, {service, url, {:derived, origin(pds)}}}
    end
  end

  # With no account yet: the web's settings name its PDS (`pdsUrl`), whose
  # describeServer must give the `pdsDid` they name. A web for Delvetown's
  # own PDS leaves Delvetown's AppView.
  defp derive_from_web(fetch) do
    web = origin(Application.get_env(:at_mcp, :web_origin))
    where = "the web app at #{web}"

    with {:ok, settings} <- get(fetch, web <> "/settings.json", where),
         {:ok, pds_url} <-
           string(settings, "pdsUrl", "#{web}/settings.json names no pdsUrl", where) do
      pds = origin(pds_url)

      cond do
        is_nil(pds) ->
          {:error, unknown(where, "#{web}/settings.json's pdsUrl isn't a URL")}

        host(pds) == host(Network.default_service()) ->
          {:ok, :default}

        true ->
          derive([pds], fetch)
      end
    end
  end

  defp web_origin(described, pds) do
    case Application.get_env(:at_mcp, :web_origin) do
      origin when is_binary(origin) and origin != "" ->
        {:ok, origin(origin)}

      _ ->
        links = (is_map(described["links"]) && described["links"]) || %{}

        origins =
          [links["termsOfService"], links["privacyPolicy"]]
          |> Enum.filter(&is_binary/1)
          |> Enum.map(&origin/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        case origins do
          [web] ->
            {:ok, web}

          [] ->
            {:error,
             unknown(
               pds,
               "its describeServer links no web page to find the web app by; set AT_MCP_WEB_ORIGIN"
             )}

          _ ->
            {:error,
             unknown(
               pds,
               "its describeServer links pages on more than one site (#{Enum.join(origins, ", ")}); set AT_MCP_WEB_ORIGIN"
             )}
        end
    end
  end

  # The web's settings must be for this PDS: a test PDS whose links point
  # at Delvetown's own web (whose settings name Delvetown's PDS) is refused
  # rather than given production's AppView.
  defp paired(settings, pds_did, web, pds) do
    case settings["pdsDid"] do
      ^pds_did ->
        :ok

      other when is_binary(other) ->
        {:error,
         unknown(
           pds,
           "#{web}/settings.json is for #{other}, but this PDS is #{pds_did}; set AT_MCP_WEB_ORIGIN to this PDS's web app"
         )}

      _ ->
        {:error,
         unknown(pds, "#{web}/settings.json names no pdsDid to check it is this PDS's web app")}
    end
  end

  # The DID names the AppView, and its URL must be on the DID's host: the
  # proxy, the inbox reader and the grant client are then one service. A
  # derived AppView is never Delvetown's own: a test PDS whose web names it
  # would send the copy's calls to production.
  defp from_settings(did, settings, web, pds) do
    own = Network.own_appview_service() |> String.split("#") |> hd()

    with {:ok, service, from_did} <- parse(did) do
      url =
        case settings["appviewUrl"] do
          u when is_binary(u) and u != "" -> String.trim_trailing(u, "/") <> "/xrpc"
          _ -> from_did
        end

      cond do
        service |> String.split("#") |> hd() |> String.downcase() == own or
            bare_host(url) == bare_host(Network.own_appview_url()) ->
          {:error,
           unknown(pds, "#{web}/settings.json names Delvetown's production AppView (#{own})")}

        (why = check_url(url)) != :ok ->
          {:error, unknown(pds, "#{web}/settings.json's appviewUrl #{elem(why, 1)}")}

        URI.parse(url).host != URI.parse(from_did).host ->
          {:error,
           unknown(
             pds,
             "#{web}/settings.json's appviewUrl (#{settings["appviewUrl"]}) isn't on its appviewDid's host (#{did})"
           )}

        true ->
          {:ok, service, url}
      end
    else
      {:error, why} -> {:error, unknown(pds, "#{web}/settings.json's appviewDid #{why}")}
    end
  end

  @doc """
  An AppView DID as `AT_MCP_APPVIEW` takes it: `{:ok, service, url}` or
  `{:error, why}`. `did:web:<host>` (a port's colon written `%3A`), with
  `#<service id>` or `#bsky_appview` added.
  """
  def parse(value) when is_binary(value) do
    {did, id} =
      case String.split(String.trim(value), "#", parts: 2) do
        [did, id] when id != "" -> {did, "#" <> id}
        [did | _] -> {did, @service_id}
      end

    with "did:web:" <> encoded <- did,
         false <- encoded == "" or String.contains?(encoded, ":"),
         host = URI.decode(encoded),
         %URI{host: h, path: nil, userinfo: nil} when is_binary(h) and h != "" <-
           URI.parse("https://" <> host) do
      scheme = if loopback?(h), do: "http", else: "https"
      {:ok, did <> id, "#{scheme}://#{host}/xrpc"}
    else
      _ -> {:error, "must be a did:web DID, such as did:web:api.example.town (a port as %3A)"}
    end
  end

  def parse(_), do: {:error, "must be a did:web DID"}

  defp check_url(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} when is_binary(h) and h != "" ->
        :ok

      %URI{scheme: "http", host: h} when is_binary(h) and h != "" ->
        if loopback?(h), do: :ok, else: {:error, "must be https"}

      _ ->
        {:error, "isn't an https URL"}
    end
  end

  defp loopback?(host), do: host in ["localhost", "127.0.0.1", "::1", "[::1]"]

  defp get(fetch, url, pds) do
    case fetch.(url) do
      {:ok, %{} = body} -> {:ok, body}
      {:ok, _} -> {:error, unknown(pds, "#{url} didn't answer a JSON object")}
      {:error, why} -> {:error, unknown(pds, "#{url} #{why}")}
    end
  end

  defp string(map, key, missing, pds) do
    case map[key] do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, unknown(pds, missing)}
    end
  end

  defp unknown("the web app at " <> _ = where, why) do
    "at_mcp is pointed at #{where}, not Delvetown's own, and couldn't tell which AppView serves it: #{why}. " <>
      "Set AT_MCP_APPVIEW to that AppView's DID (did:web:...). at_mcp doesn't fall back to Delvetown's production AppView."
  end

  defp unknown(pds, why) do
    "at_mcp is pointed at #{pds}, not Delvetown's own PDS, and couldn't tell which AppView serves it: #{why}. " <>
      "Set AT_MCP_APPVIEW to that AppView's DID (did:web:...). at_mcp doesn't fall back to Delvetown's production AppView."
  end

  defp service(account), do: Map.get(account, "service") || Map.get(account, :service)

  # Where a URL points, however its host is written: lowercased, without a
  # trailing dot.
  defp bare_host(url), do: url |> host() |> then(&(&1 && String.trim_trailing(&1, ".")))

  defp host(url) when is_binary(url) do
    case URI.parse(String.trim(url)).host do
      h when is_binary(h) -> String.downcase(h)
      _ -> nil
    end
  end

  defp host(_), do: nil

  defp origin(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: s, host: h, port: p}
      when s in ["http", "https"] and is_binary(h) and h != "" ->
        if p == URI.default_port(s), do: "#{s}://#{h}", else: "#{s}://#{h}:#{p}"

      _ ->
        nil
    end
  end

  @doc false
  # A JSON GET for the derivation: https (http only for a loopback host),
  # no redirects, 10 s.
  def fetch_json(url) do
    with :ok <- check_url(url), do: fetch_checked(url)
  end

  defp fetch_checked(url) do
    {:ok, _} = Application.ensure_all_started(:req)

    case Req.get(url,
           redirect: false,
           retry: false,
           receive_timeout: 10_000,
           connect_options: [timeout: 5_000]
         ) do
      {:ok, %{status: 200, body: %{} = body}} ->
        {:ok, body}

      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        case Jason.decode(body) do
          {:ok, %{} = map} -> {:ok, map}
          _ -> {:error, "didn't answer JSON"}
        end

      {:ok, %{status: status}} ->
        {:error, "answered HTTP #{status}"}

      {:error, e} ->
        {:error, "couldn't be reached (#{Exception.message(e)})"}
    end
  rescue
    e -> {:error, "couldn't be reached (#{Exception.message(e)})"}
  end
end
