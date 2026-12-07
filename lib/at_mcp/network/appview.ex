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
    4. Otherwise each other PDS is read once, at start: its
       `com.atproto.server.describeServer`, then the web app's
       `/settings.json` (the web is `AT_MCP_WEB_ORIGIN`, or else the one
       site the PDS's terms and privacy pages are on).
       - A Delvetown-shaped `settings.json` (it names `pdsDid` or
         `appviewDid`) makes the PDS a test copy: its `pdsDid` must be the
         PDS's own DID (a guard against a web for another PDS, not
         authentication), `appviewUrl` on `appviewDid`'s host, and the
         AppView never Delvetown's own. That AppView is used.
       - A PDS no Delvetown web describes (no links, no settings.json, or
         one of another shape, a describeServer it doesn't serve) is a
         member's own host elsewhere: Delvetown's AppView, as before.
       - A Delvetown web that doesn't pair with it stops the process
         naming `AT_MCP_APPVIEW`: it never falls back to production's
         AppView for a copy. With `AT_MCP_WEB_ORIGIN` set, that web must
         describe the PDS.
       - Something down (no answer, a 5xx) never decides: the PDS is what
         it was the last time it answered (`appview-hosts.json` in the
         state folder). Never seen, it is taken for a member's host beside
         town accounts (so one member's outage doesn't stop the town's),
         and stops the process otherwise.
       - A test copy's accounts run alone: beside an account on
         Delvetown's own PDS, on a host elsewhere, or on another copy, they
         are refused. With no account yet and `AT_MCP_WEB_ORIGIN` set, the
         PDS is that web's `pdsUrl`.

  Bluesky's accounts are on many PDSes, all served by Bluesky's AppView, so
  on bluesky nothing here changes the network's own.

  With `AT_MCP_APPVIEW_CLIENT_ID` unset, the client whose grants at_mcp
  approves follows the AppView at_mcp runs with, however it was named:
  `<AppView origin>/oauth/client-metadata.json`, as Delvetown's own is.

  A reload (`still/2`) decides again for the file and keeps the AppView
  decided at start, refusing a file that would need another one: a
  restart decides again.
  """

  alias AtMcp.Network

  require Logger

  @service_id "#bsky_appview"

  @doc """
  Decides the process's AppView for `accounts` (maps with `"service"`, as
  `AtMcp.Network.Detect` takes them): `:ok`, or `{:error, message}` with
  nothing set. Runs after the network is decided. `fetch` takes a URL to
  `{:ok, decoded_json_map}` or `{:error, why}`.
  """
  def ensure(accounts, fetch \\ default_fetch()) do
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
  def decide(accounts, fetch \\ default_fetch()) do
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

      true ->
        case {other_pdses(accounts), accounts, own_web?()} do
          # Every account on Delvetown's own PDS: its AppView, whatever web
          # the links go to. A link setting alone never moves the client
          # production login keys approve grants for.
          {[], [_ | _], _} -> {:ok, :default}
          {[], [], true} -> {:ok, :default}
          # No account yet, and a test copy's web: the AppView that web
          # names for its own PDS.
          {[], [], false} -> derive_from_web(fetch)
          {pdses, _, _} -> combine(accounts, Enum.map(pdses, &{&1, classify(&1, fetch)}))
        end
    end
  end

  # Each PDS that isn't Delvetown's own is a test copy (its web names its
  # AppView) or a member's own host elsewhere (Delvetown's AppView). One
  # process runs one AppView, so a test copy's accounts run alone.
  defp combine(accounts, results) do
    case Enum.find(results, &match?({_, {:error, _}}, &1)) do
      {_, error} ->
        error

      nil ->
        copies = for {pds, {:ok, {service, url}}} <- results, do: {pds, service, url}
        elsewhere = for {pds, {:ok, :external}} <- results, do: pds
        unknown = for {pds, {:unknown, message}} <- results, do: {pds, message}

        cond do
          # A PDS that didn't answer and was never seen: beside a town
          # account it is taken for a member's host (a copy's accounts are
          # refused beside town accounts once it answers); alone, the start
          # stops, as a copy must never run on production's AppView.
          unknown != [] and (copies != [] or not Enum.any?(accounts, &on_own_pds?/1)) ->
            {:error, unknown |> hd() |> elem(1)}

          copies == [] ->
            {:ok, :default}

          elsewhere != [] or Enum.any?(accounts, &on_own_pds?/1) ->
            {:error, mixed_error(Enum.map(copies, &elem(&1, 0)))}

          length(Enum.uniq_by(copies, &elem(&1, 1))) > 1 ->
            {:error,
             "These accounts are on test copies with different AppViews (#{Enum.map_join(copies, ", ", fn {p, s, _} -> "#{p}: #{s}" end)}), and one at_mcp runs with one AppView. Keep each copy's accounts in their own installation."}

          true ->
            [{_, service, url} | _] = copies
            {:ok, {service, url, {:derived, Enum.map(copies, &elem(&1, 0))}}}
        end
    end
  end

  @doc """
  Whether a reloaded accounts file fits the AppView decided at start:
  `:ok`, or `{:error, {:appview_mismatch, message}}`. It decides again
  for the file (reading the PDSes' and webs' descriptions as at start) and
  takes it only if that gives the AppView already running.
  """
  def still(accounts, fetch \\ default_fetch()) do
    running = Application.get_env(:at_mcp, :appview_resolved)

    cond do
      Application.fetch_env(:at_mcp, :appview) != :error ->
        :ok

      match?({_, _, :setting}, running) ->
        :ok

      Network.name() != :delve ->
        :ok

      true ->
        case {decide(accounts, fetch), running} do
          {{:ok, :default}, nil} ->
            :ok

          {{:ok, {service, _, _}}, {service, _, _}} ->
            :ok

          {{:error, message}, _} ->
            {:error, {:appview_mismatch, message <> " Nothing was reloaded."}}

          {{:ok, other}, _} ->
            wanted = if other == :default, do: Network.own_appview_service(), else: elem(other, 0)

            {:error,
             {:appview_mismatch,
              "The accounts file's accounts need the AppView #{wanted}, but this service chose #{Network.appview_service()} at its start. Restart it to decide again, or set AT_MCP_APPVIEW. Nothing was reloaded."}}
        end
    end
  end

  defp on_own_pds?(account) do
    s = service(account)
    not (is_binary(s) and s != "") or host(s) == host(Network.default_service())
  end

  defp mixed_error(copies) do
    "These accounts are on a test copy of Delvetown (#{Enum.join(copies, ", ")}) and on Delvetown's own PDS or another host too, and one at_mcp runs with one AppView: " <>
      "an account that isn't the copy's must never run on the copy's AppView. Keep the copy's accounts in their own installation (accounts file, state folder)."
  end

  # The PDS origins of the accounts that aren't on the network's own PDS.
  # An account with no saved service signs in at the network's own PDS
  # (AT_MCP_SERVICE unset), so it counts as on it.
  defp other_pdses(accounts) do
    accounts
    |> Enum.reject(&on_own_pds?/1)
    |> Enum.map(&(&1 |> service() |> origin()))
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

  # AT_MCP_WEB_ORIGIN when it names another web than Delvetown's own.
  defp explicit_web do
    if own_web?(), do: nil, else: origin(Application.get_env(:at_mcp, :web_origin))
  end

  # A PDS that isn't Delvetown's own: `{:ok, {service, url}}` for a test
  # copy, whose web's settings.json (Delvetown's shape: `pdsDid`,
  # `appviewDid`) pairs with it; `{:ok, :external}` for a member's host
  # elsewhere, which no Delvetown web describes, and keeps Delvetown's
  # AppView, as before; `{:error, message}` when it can't be told: the PDS
  # unreachable, or a Delvetown web that doesn't pair with it.
  # AT_MCP_WEB_ORIGIN, when set, must describe the PDS.
  defp classify(pds, fetch) do
    case {classify_fresh(pds, fetch), remembered(pds)} do
      # A copy seen before never quietly becomes a host elsewhere: an
      # answer that looks like one (a deploy's 404, a broken route) keeps
      # the copy. Moving a copy's PDS to another use means clearing
      # `appview-hosts.json` in the state folder, or AT_MCP_APPVIEW.
      {{:ok, :external}, {_, _} = copy} ->
        Logger.warning([
          "AppView: ",
          pds,
          " looks like a host no Delvetown web describes now, but was a test copy (",
          elem(copy, 0),
          "): it stays one. Delete appview-hosts.json in the state folder if it no longer is."
        ])

        {:ok, copy}

      {{:ok, found} = ok, _} ->
        remember(pds, found)
        ok

      # The PDS or its web didn't answer: what was found the last time it
      # did, kept in the state folder, else unknown (`combine/2`).
      {{:unknown, message}, nil} ->
        {:unknown, message}

      {{:unknown, _}, found} ->
        {:ok, found}

      {{:error, _} = error, _} ->
        error
    end
  end

  # An answer that says nothing about the PDS: no answer, a timeout or a
  # rate limit (408, 429), a server error, or a 200 that isn't JSON (a
  # maintenance page, a broken route).
  defp unanswered?({:error, _}), do: true
  defp unanswered?({:status, status}), do: status in [408, 429] or status >= 500
  defp unanswered?({:ok, :not_json}), do: true
  defp unanswered?(_), do: false

  # What the PDS and its web say now. Only a clear answer decides: a
  # describeServer refused (4xx), no web, a settings.json the web doesn't
  # have (404, 410) or of another shape: a host elsewhere; a Delvetown
  # settings.json: a copy. No answer, or a 5xx, is unknown. With
  # AT_MCP_WEB_ORIGIN set, that web must describe the PDS.
  defp classify_fresh(pds, fetch) do
    explicit = explicit_web()
    url = pds <> "/xrpc/com.atproto.server.describeServer"

    answer = fetch.(url)

    case answer do
      _ when elem(answer, 0) != :ok or answer == {:ok, :not_json} ->
        if unanswered?(answer),
          do: {:unknown, unknown(pds, "#{url} #{said(answer)}")},
          else: describe_refused(pds, url, answer, explicit)

      {:ok, %{} = described} ->
        classify_described(pds, described, explicit, fetch)

      {:ok, _} when is_nil(explicit) ->
        {:ok, :external}

      {:ok, _} ->
        {:error, unknown(pds, "#{url} didn't answer a JSON object")}
    end
  end

  # describeServer refused (a 4xx other than 408 and 429, a redirect): a
  # host that doesn't describe itself, so not a copy; with
  # AT_MCP_WEB_ORIGIN set, a stop.
  defp describe_refused(_pds, _url, _answer, nil), do: {:ok, :external}

  defp describe_refused(pds, url, answer, _explicit),
    do: {:error, unknown(pds, "#{url} #{said(answer)}")}

  defp said({:status, status}), do: "answered HTTP #{status}"
  defp said({:ok, :not_json}), do: "didn't answer JSON"
  defp said({:ok, _}), do: "didn't answer a JSON object"
  defp said({:error, why}), do: why

  defp classify_described(pds, described, explicit, fetch) do
    case explicit || links_web(described) do
      nil ->
        {:ok, :external}

      web ->
        answer = fetch.(web <> "/settings.json")

        case {answer, explicit} do
          _ when elem(answer, 0) != :ok or answer == {:ok, :not_json} ->
            cond do
              unanswered?(answer) ->
                {:unknown, unknown(pds, "#{web}/settings.json #{said(answer)}")}

              is_nil(explicit) and answer in [{:status, 404}, {:status, 410}] ->
                {:ok, :external}

              true ->
                {:error, unknown(pds, "#{web}/settings.json #{said(answer)}")}
            end

          {{:ok, %{} = settings}, _} ->
            if explicit || delvetown_shaped?(settings),
              do: copy_appview(pds, described, web, settings),
              else: {:ok, :external}

          {{:ok, _}, nil} ->
            {:ok, :external}

          {{:ok, _}, _} ->
            {:error, unknown(pds, "#{web}/settings.json didn't answer a JSON object")}
        end
    end
  end

  # Each PDS's last clear answer, in the state folder, so a PDS or web that
  # is down at a start doesn't decide it: `"external"`, or the copy's
  # AppView. Best effort: a folder that can't be written only loses the
  # memory.
  defp memory_path, do: Path.join(AtMcp.Inbound.Store.default_dir(), "appview-hosts.json")

  defp memory do
    with {:ok, body} <- File.read(memory_path()),
         {:ok, %{} = map} <- Jason.decode(body) do
      map
    else
      _ -> %{}
    end
  end

  defp remembered(pds) do
    case memory()[pds] do
      "external" -> :external
      %{"service" => s, "url" => u} when is_binary(s) and is_binary(u) -> {s, u}
      _ -> nil
    end
  end

  defp remember(pds, found) do
    value =
      if found == :external,
        do: "external",
        else: %{"service" => elem(found, 0), "url" => elem(found, 1)}

    if memory()[pds] != value do
      # Written whole and renamed over, so a reader (another at_mcp process
      # on the same state folder) never sees half a file.
      path = memory_path()
      tmp = path <> ".#{System.unique_integer([:positive])}.tmp"
      _ = File.mkdir_p(Path.dirname(path))

      with :ok <- File.write(tmp, Jason.encode!(Map.put(memory(), pds, value))),
           :ok <- File.rename(tmp, path) do
        :ok
      else
        _ -> File.rm(tmp)
      end
    end

    :ok
  end

  defp delvetown_shaped?(settings),
    do: Map.has_key?(settings, "pdsDid") or Map.has_key?(settings, "appviewDid")

  defp copy_appview(pds, described, web, settings) do
    with {:ok, pds_did} <- string(described, "did", "its describeServer names no DID", pds),
         :ok <- paired(settings, pds_did, web, pds),
         {:ok, did} <-
           string(settings, "appviewDid", "#{web}/settings.json names no appviewDid", pds),
         {:ok, service, url} <- from_settings(did, settings, web, pds) do
      {:ok, {service, url}}
    end
  end

  # With no account yet: the web's settings name its PDS (`pdsUrl`), whose
  # describeServer must give the `pdsDid` they name. A web for Delvetown's
  # own PDS leaves Delvetown's AppView.
  defp derive_from_web(fetch) do
    web = explicit_web()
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
          case classify(pds, fetch) do
            {:ok, {service, url}} -> {:ok, {service, url, {:derived, [pds]}}}
            {:ok, :external} -> {:error, unknown(where, "#{pds} isn't described by it")}
            {_, message} -> {:error, message}
          end
      end
    end
  end

  # The one site the PDS's describeServer links its terms and privacy
  # policy to, or nil.
  defp links_web(described) do
    links = (is_map(described["links"]) && described["links"]) || %{}

    case [links["termsOfService"], links["privacyPolicy"]]
         |> Enum.filter(&is_binary/1)
         |> Enum.map(&origin/1)
         |> Enum.reject(&is_nil/1)
         |> Enum.uniq() do
      [web] -> web
      _ -> nil
    end
  end

  # The web's settings must be for this PDS: a test PDS whose links point
  # at Delvetown's own web (whose settings name Delvetown's PDS) is refused
  # rather than given production's AppView. A guard against a web for
  # another PDS, not authentication.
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
      {:status, status} -> {:error, unknown(pds, "#{url} answered HTTP #{status}")}
      {:error, why} -> {:error, unknown(pds, "#{url} #{why}")}
    end
  end

  @doc false
  # The JSON fetch: `fetch_json/1`, or the test suite's (`:appview_fetch`,
  # test/test_helper.exs), for the paths that don't take one.
  def default_fetch, do: Application.get_env(:at_mcp, :appview_fetch, &fetch_json/1)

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
  # no redirects, 10 s. `{:ok, map}` (`{:ok, :not_json}` for a 200 that
  # isn't a JSON object), `{:status, code}` for an answer other than 200,
  # or `{:error, why}` when there was no answer to read.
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
          _ -> {:ok, :not_json}
        end

      {:ok, %{status: status}} ->
        {:status, status}

      {:error, e} ->
        {:error, "couldn't be reached (#{Exception.message(e)})"}
    end
  rescue
    e -> {:error, "couldn't be reached (#{Exception.message(e)})"}
  end
end
