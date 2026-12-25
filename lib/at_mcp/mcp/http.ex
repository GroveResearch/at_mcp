defmodule AtMcp.MCP.HTTP do
  @moduledoc """
  One loopback MCP endpoint for every identity an installation holds.

  `Authorization: Bearer <grant>` resolves through `AtMcp.Grants` to exactly one
  account, and the grant's scope bounds how much of the tool surface the caller
  reaches: `tools/list` offers only the tools the scope permits, and
  `tools/call` for any other tool is refused with `403`. A grant issued for one
  identity cannot reach another, whatever the caller asks for.

  A request that presents no grant is refused with `401`; the credential, not
  the address, is what separates two clients.

  `x-at-mcp-account-did` confirms and never selects. A host that was told a DID
  may assert it, and a grant naming a different account is refused with `409` —
  a binding check against a stale or mistyped configuration.

  `AtMcp.AccountConfig.descriptor/3` generates a client's configuration, carrying
  the shared URL and a grant together.

  ## Turns

  All clients share the durable account quota. Activity policy belongs to hosts.
  """
  @behaviour Plug
  import Plug.Conn

  # Room for everything in a request besides the post's images and text: alt
  # text, the other arguments and the JSON-RPC envelope.
  @envelope_bytes 1_000_000

  @doc """
  The largest request body the endpoint reads, in bytes.

  It is derived from the largest request a tool legitimately takes: a post
  with as many images as this network's lexicon allows, each at its largest,
  base64-encoded because JSON carries them as text, and the longest text the
  lexicon allows at its longest JSON encoding (six bytes per byte, `\\u0000`),
  plus `@envelope_bytes` for the rest. The body is read before ExMCP sees it so
  the tool name can be checked against the grant's scope, and handed on
  through `:raw_body` rather than read twice; ExMCP is given the same limit.
  """
  def body_limit do
    %{count: count, bytes: bytes} = AtMcp.Network.post_image_limits()
    %{bytes: text_bytes} = AtMcp.Network.post_limits()
    count * 4 * div(bytes + 2, 3) + 6 * text_bytes + @envelope_bytes
  end

  @doc """
  The listener's own options (Cowboy's), for the server this plug runs in.

  Cowboy closes a connection that carried nothing for `idle_ms`, and by
  default counts only what the client sends: a `subscriptions/listen`
  stream, where only the service talks, ended after a minute. What the
  service sends counts too here, and ExMCP sends a comment on an open
  stream every `keepalive_ms` (`init/1`), so a stream stays. A request that
  is silent both ways still ends, and so does the stream of a client that
  is gone: its connection closes, or nothing more can be sent on it.
  """
  def protocol_options(idle_ms \\ 60_000),
    do: [idle_timeout: idle_ms, reset_idle_timeout_on_send: true]

  # `:keepalive_ms` must stay well under `protocol_options/1`'s idle time.
  def init(opts) do
    port = Keyword.fetch!(opts, :port)
    body_limit = body_limit()

    %{
      port: port,
      body_limit: body_limit,
      mcp:
        ExMCP.HttpPlug.init(
          handler: AtMcp.MCP.Server,
          handler_opts: fn conn, _request ->
            [
              effects: conn.private.at_mcp_effects,
              scope: conn.private.at_mcp_scope,
              format: conn.private.at_mcp_format,
              tools: conn.private.at_mcp_tools,
              connection: conn.private[:at_mcp_grant]
            ]
          end,
          server_info: AtMcp.MCP.Server.server_info(),
          handler_call_timeout: handler_call_timeout(),
          subscription_keepalive_interval_ms: Keyword.get(opts, :keepalive_ms, 15_000),
          body_limit: body_limit,
          legacy_http_sse: false,
          cors_enabled: false,
          allowed_hosts: ["localhost", "127.0.0.1", "::1", "[::1]"],
          # `call/2` has already checked the Origin against the port this
          # request actually arrived on. See `same_origin/1`.
          allowed_origins: :any,
          # The account a request reaches is its principal, so a modern
          # `subscriptions/listen` hears only of that account's resources.
          principal_id: &principal/1,
          authorize_subscription_filter: &AtMcp.Wake.authorize_filter/2,
          authorize_subscription_publication: &AtMcp.Wake.authorize_publication/3
        )
    }
  end

  # The handler's own work after the account answers: building the summary and
  # validating it against the tool's output schema, which ExMCP bounds at
  # one second (`config/config.exs`). Three seconds is room for a loaded machine.
  @result_margin_ms 3_000

  @doc """
  How long the endpoint waits for a tool call, in milliseconds.

  ExMCP abandons a call that outlives this and answers with a bare JSON-RPC
  error, which says nothing about a write it abandoned. Every account call has
  answered by `AtMcp.Effects.answered_within/0`, and the endpoint waits that
  long plus `@result_margin_ms` for the handler to turn the answer into a tool
  result, so every call is answered by AtMcp, in AtMcp's vocabulary, before
  ExMCP gives up on it. `get_post_images` fetches its pictures after the
  account answers, for at most `AtMcp.PostImages.fetch_ms/0`, so that is added
  too.
  """
  def handler_call_timeout,
    do: AtMcp.Effects.answered_within() + AtMcp.PostImages.fetch_ms() + @result_margin_ms

  @doc false
  # The DID a client's session is bound to: the account its grant names,
  # whether or not that account runs. ExMCP answers a session whose DID
  # changed with `Session not found`. A grant that keeps no DID is for the
  # account under its name: one that isn't signed in yet (an agent waiting
  # for its principal, a start under way) has the DID it is configured with,
  # which is the only one it can sign in as.
  def principal(conn) do
    case conn.private do
      %{at_mcp_effects: effects, at_mcp_account: account, at_mcp_did: did} ->
        did || running_did(effects) || AtMcp.Accounts.known_did(account)

      _ ->
        nil
    end
  end

  defp running_did(nil), do: nil

  defp running_did(effects) do
    AtMcp.Effects.account_did(effects)
  catch
    :exit, _ -> nil
  end

  def call(conn, opts) do
    with :ok <- same_origin(conn),
         {:ok, %{account: account, scope: scope, format: format, tools: tools} = granted} <-
           grant(conn),
         {:ok, effects} <- effects(account, granted),
         :ok <- confirmed_binding(conn, effects) do
      if conn.method == "GET", do: watch_stream(conn)

      conn
      |> put_private(:at_mcp_unavailable, nil)
      |> put_private(:at_mcp_effects, effects)
      |> put_private(:at_mcp_account, account)
      |> put_private(:at_mcp_did, granted.did)
      |> put_private(:at_mcp_scope, scope)
      |> put_private(:at_mcp_format, format)
      |> put_private(:at_mcp_tools, tools)
      |> put_private(:at_mcp_grant, granted[:id])
      |> authorize(scope, opts)
    else
      # The account isn't running (its sign-in failed, or it's starting):
      # the connection is still served, so its host doesn't mark the whole
      # server failed and the model has something to tell the person.
      # initialize and tools/list answer as always; each tool call answers
      # why, and when to try again (`unavailable_result/3`).
      {:unavailable, reason, granted} ->
        conn
        |> put_private(:at_mcp_unavailable, reason)
        |> put_private(:at_mcp_effects, nil)
        |> put_private(:at_mcp_account, granted.account)
        |> put_private(:at_mcp_did, granted.did)
        |> put_private(:at_mcp_scope, granted.scope)
        |> put_private(:at_mcp_format, granted.format)
        |> put_private(:at_mcp_tools, granted.tools)
        |> put_private(:at_mcp_grant, granted[:id])
        |> authorize(granted.scope, opts)

      {:error, status, body} ->
        json(conn, status, body)
    end
  catch
    :exit, _ -> json(conn, 503, %{error: "account_unavailable"})
  end

  # AtMcp checks the Origin itself rather than handing ExMCP an allowlist, because
  # an allowlist is built when the plug is initialized — before the listener has
  # bound — so it is wrong by exactly the amount the configured port differs from
  # the real one, which is all of it when the port is ephemeral. `conn.port` is
  # the port this request actually arrived on.
  #
  # Only this endpoint's own loopback origin passes, which is what protects it
  # from a page in a browser on this machine reaching it.
  defp same_origin(conn) do
    case get_req_header(conn, "origin") do
      [] ->
        :ok

      [origin] ->
        uri = URI.parse(origin)

        if uri.scheme == "http" and uri.host in ["localhost", "127.0.0.1", "::1"] and
             uri.port == conn.port,
           do: :ok,
           else: {:error, 403, %{error: "origin_not_allowed"}}

      _ ->
        {:error, 403, %{error: "origin_not_allowed"}}
    end
  end

  # The credential, and nothing else, says which identity this is. A valid
  # grant is always served; failed presentations are counted per source, and
  # past the limit a source's failures are answered 429
  # (`AtMcp.MCP.GrantAttempts`), so nobody sharing an address can lock out a
  # grant that is good.
  defp grant(conn) do
    case get_req_header(conn, "authorization") do
      # What `at_mcp-accounts connection` prints in the grant's place
      # (`Bearer <in FILE>`, `Bearer <not shown>`), or a header with no
      # grant at all: no grant was given, so nothing is counted, and the
      # answer says where the grant is.
      ["Bearer " <> token] when token == "" or binary_part(token, 0, 1) == "<" ->
        {:error, 401, grant_not_given()}

      # "Bearer " with nothing after it, as a client trims it.
      ["Bearer"] ->
        {:error, 401, grant_not_given()}

      ["Bearer " <> token] when token != "" ->
        case AtMcp.Grants.request(token) do
          {:ok, grant} -> {:ok, grant}
          {:error, :grants_unreadable} -> {:error, 503, %{error: "grants_unreadable"}}
          {:error, :expired_grant} -> failed(conn, grant_expired())
          {:error, _} -> failed(conn, unknown_grant())
        end

      [] ->
        {:error, 401, no_authorization()}

      _ ->
        failed(conn, %{error: "invalid_credential"})
    end
  end

  @new_grant "On the machine at_mcp runs on, at_mcp-accounts connection NAME issues a new one: give the client the whole MCP entry in the file it prints as mcp_file."

  # Anyone can send a made-up token, so these two say nothing of any grant or
  # account here: each is the same words for every token.
  defp unknown_grant,
    do: %{
      error: "unknown_grant",
      message:
        "This service has no such grant: it was revoked, or issued for another accounts file than the one this service reads. #{@new_grant}"
    }

  defp grant_expired,
    do: %{error: "grant_expired", message: "This grant has expired. #{@new_grant}"}

  defp no_authorization,
    do: %{
      error: "grant_required",
      message: "This request has no Authorization header, so it names no grant. #{@new_grant}"
    }

  defp grant_not_given,
    do: %{
      error: "grant_required",
      message:
        "The Authorization header holds no grant. at_mcp-accounts connection doesn't print it: the whole MCP entry, grant included, is in the file it prints as mcp_file (or pass --show-secret)."
    }

  # A stream (MCP's GET, or a `subscriptions/listen` POST) stays open past
  # the request that opened it: it is closed once its grant expires or is
  # revoked, checked every `AT_MCP_GRANT_WATCH_MS` (30 s). Any other POST is
  # answered and done, and never cut off while it is; the next request is
  # checked anew.
  defp watch_stream(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        watch_grant(self(), token, Application.get_env(:at_mcp, :grant_watch_ms, 30_000))

      _ ->
        :ok
    end
  end

  @doc false
  # Kills `handler` once `token` no longer names a live grant, looking every
  # `every` ms while the handler lives. Returns the watcher's pid.
  def watch_grant(handler, token, every) do
    spawn(fn ->
      ref = Process.monitor(handler)
      watch(handler, ref, token, every)
    end)
  end

  defp watch(handler, ref, token, every) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      every ->
        case AtMcp.Grants.request(token) do
          {:ok, _} -> watch(handler, ref, token, every)
          # Unreadable is not revoked: keep the stream, look again.
          {:error, :grants_unreadable} -> watch(handler, ref, token, every)
          {:error, _} -> Process.exit(handler, :kill)
        end
    end
  end

  defp failed(conn, body) do
    source = AtMcp.MCP.GrantAttempts.source(conn)

    case AtMcp.MCP.GrantAttempts.check(source) do
      {:wait, seconds} ->
        {:error, 429, %{error: "too_many_failed_grants", retry_after: seconds}}

      :ok ->
        AtMcp.MCP.GrantAttempts.failed(source)
        {:error, 401, body}
    end
  end

  # The account running under the grant's name, which must be the one the
  # grant was issued for: a name can be saved for another account while the
  # old one still runs, or a grant can outlive its account. Asked for every
  # request, a new stream's included. The answer is the runtime itself, not
  # its name, so a request under way never goes on as an account that takes
  # the name meanwhile.
  defp effects(account, granted) do
    case AtMcp.Identity.effects_name(account) do
      nil -> {:unavailable, not_there(account, granted), granted}
      name -> name |> GenServer.whereis() |> issued_for(account, granted)
    end
  end

  # Under its name, but its owner is gone: being started again.
  defp issued_for(nil, _account, _granted), do: {:error, 503, %{error: "account_unavailable"}}

  defp issued_for(effects, account, granted) do
    if granted.did == nil or running_dids(effects) == [granted.did],
      do: {:ok, effects},
      else: {:unavailable, another_account(account), granted}
  end

  # The DID it signed in as and the one it is configured with: the same one,
  # or only the second before it has signed in.
  defp running_dids(effects) do
    [AtMcp.Effects.account_did(effects), AtMcp.Effects.expected_did(effects)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp not_there(account, %{did: did}) do
    case known_record(account) do
      %{did: known} when is_binary(known) and is_binary(did) and known != did ->
        another_account(account)

      _ ->
        unavailable(account)
    end
  end

  defp known_record(account) do
    AtMcp.Inbound.Store.accounts()[account]
  catch
    :exit, _ -> nil
  end

  defp another_account(account) do
    %{
      error: "account_unavailable",
      reason: "name_of_another_account",
      retried: false,
      message:
        "On this at_mcp the name #{account} belongs to another account than the one this connection's grant was issued for, so nothing was done. Its operator runs at_mcp-accounts reload, which says what to do."
    }
  end

  # Why the account isn't running, when its last start failed: the
  # service's status and error name, and how long a rate limit asked to wait
  # (AtMcp.Accounts.Unavailable, which keeps no credential).
  defp unavailable(account) do
    # Its operator's disconnect, or no configuration, comes first: an older
    # failed start on record says nothing about either.
    case not_running(account) do
      %{retried: false} = said -> said
      _ -> unavailable_since_start(account)
    end
  end

  defp unavailable_since_start(account) do
    case AtMcp.Accounts.Unavailable.get(account) do
      # No failed start on record: the account is starting, its operator
      # disconnected it, or it isn't configured here. Each says so, and only
      # a start under way is worth trying again.
      nil ->
        not_running(account)

      reason ->
        Map.put(reason, :error, "account_unavailable")
        |> Map.put(:upstream_error, reason[:error])
        |> Map.reject(fn {_, v} -> is_nil(v) end)
    end
  end

  defp not_running(account) do
    configured? =
      try do
        Map.has_key?(AtMcp.Inbound.Store.accounts(), account)
      catch
        :exit, _ -> true
      end

    cond do
      not configured? ->
        %{
          error: "account_unavailable",
          reason: "not_configured",
          retried: false,
          message:
            "This connection's account isn't configured on this at_mcp, so nothing was done."
        }

      # Only its operator's disconnect says "disconnected": an account whose
      # start was refused (waiting for its principal, a sign-in refused) is
      # not running either, and says why (`unavailable_since_start/1`).
      operator_disconnected?(account) ->
        %{
          error: "account_unavailable",
          reason: "disconnected",
          retried: false,
          message: "Its operator has disconnected this account, so nothing was done."
        }

      true ->
        %{error: "account_unavailable", reason: "starting"}
    end
  end

  defp operator_disconnected?(account) do
    records = AtMcp.Inbound.Store.accounts()

    case records[account] do
      %{disabled: true} ->
        true

      %{did: did} when is_binary(did) ->
        Enum.any?(records, fn {_, r} -> r.did == did and r.disabled end)

      _ ->
        false
    end
  catch
    :exit, _ -> false
  end

  defp confirmed_binding(conn, effects) do
    case get_req_header(conn, "x-at-mcp-account-did") do
      [] ->
        :ok

      [did] when did != "" ->
        if AtMcp.Effects.expected_did(effects) == did,
          do: :ok,
          else: {:error, 409, %{error: "account_identity_mismatch"}}

      _ ->
        {:error, 400, %{error: "invalid_account_binding"}}
    end
  end

  defp authorize(%{method: "POST"} = conn, scope, opts) do
    case read_body(conn, length: opts.body_limit, read_length: opts.body_limit) do
      {:ok, body, conn} ->
        call = Jason.decode(body)
        if match?({:ok, %{"method" => "subscriptions/listen"}}, call), do: watch_stream(conn)

        case {conn.private[:at_mcp_unavailable], requested_tool(call)} do
          {nil, requested} -> authorize_body(conn, body, requested, scope, opts)
          {reason, requested} -> while_unavailable(conn, body, requested, reason, opts)
        end

      _ ->
        json(conn, 413, %{error: "request_too_large"})
    end
  end

  defp authorize(conn, _scope, opts), do: dispatch(conn, opts)

  defp authorize_body(conn, body, requested, scope, opts) do
    case requested do
      {:ok, tool, id} ->
        if AtMcp.Grants.permits_scope?(scope, tool),
          do: dispatch(assign(conn, :raw_body, body), opts),
          else: json(conn, 200, out_of_scope(scope, tool, id))

      :none ->
        dispatch(assign(conn, :raw_body, body), opts)
    end
  end

  # While the account isn't running: what needs no account (initialize, the
  # lists, ping, notifications) is served as always; a tool call answers
  # account_unavailable as a tool result the model reads; anything else
  # that would need the account is a JSON-RPC error saying the same.
  @served_while_unavailable ~w(initialize ping tools/list resources/list resources/templates/list prompts/list)

  defp while_unavailable(conn, body, requested, reason, opts) do
    case {requested, Jason.decode(body)} do
      {{:ok, tool, id}, _} ->
        json(conn, 200, %{jsonrpc: "2.0", id: id, result: unavailable_result(reason, tool)})

      {:none, {:ok, %{"method" => method}}} when method in @served_while_unavailable ->
        dispatch(assign(conn, :raw_body, body), opts)

      {:none, {:ok, %{"method" => "notifications/" <> _}}} ->
        dispatch(assign(conn, :raw_body, body), opts)

      {:none, {:ok, %{"method" => _} = call}} ->
        json(conn, 200, %{
          jsonrpc: "2.0",
          id: Map.get(call, "id"),
          error: %{code: -32603, message: unavailable_sentence(reason), data: reason}
        })

      _ ->
        dispatch(assign(conn, :raw_body, body), opts)
    end
  end

  @doc false
  # A tool call while the account isn't running: an MCP tool result, as any
  # other refusal is, so the host shows the model the sentence. Retry after
  # the wait a rate limit gave, when at_mcp tries the account again by
  # itself; otherwise its operator must act.
  def unavailable_result(reason, tool) do
    reason = reason || %{error: "account_unavailable"}
    message = unavailable_sentence(reason)

    {retry, fields} =
      case reason do
        %{retried: false} ->
          {"no", %{}}

        %{retry_after_s: s} when is_integer(s) and s > 0 ->
          at =
            DateTime.utc_now()
            |> DateTime.add(s, :second)
            |> DateTime.truncate(:second)
            |> DateTime.to_iso8601()

          {"after", %{retry_after: at}}

        _ ->
          {"after", %{}}
      end

    %{
      content: [%{type: "text", text: "error: " <> message}],
      isError: true,
      structuredContent:
        Map.merge(
          %{code: "account_unavailable", tool: tool, message: message, retry: retry},
          fields
        )
        |> Map.merge(Map.take(reason, [:reason, :http_status, :retry_after_s, :retried]))
    }
  end

  defp unavailable_sentence(reason) do
    said =
      case reason do
        %{message: m} when is_binary(m) and m != "" -> m
        _ -> "This account isn't signed in yet, so nothing was done."
      end

    # Said once: a reason that already says nothing was done isn't followed
    # by it again.
    done = if said =~ ~r/nothing was done/i, do: "", else: " Nothing was done."

    case reason do
      %{retried: false} ->
        said <>
          done <>
          " Trying again will not help until its operator acts: tell the person who runs you."

      %{retry_after_s: s} when is_integer(s) and s > 0 ->
        said <> done <> " Try again in about #{s} s."

      _ ->
        said <> done <> " Try again in a minute."
    end
  end

  # Only `tools/call` names a tool. Anything else — initialize, a notification,
  # a body ExMCP will reject itself — carries no scope question here, and ExMCP
  # stays the one place that decides whether a body is well formed. `tools/list`
  # is answered by the handler from the scope passed in `handler_opts`.
  defp requested_tool(call) do
    case call do
      {:ok, %{"method" => "tools/call", "params" => %{"name" => name}} = call}
      when is_binary(name) ->
        {:ok, name, Map.get(call, "id")}

      _ ->
        :none
    end
  end

  # A refusal a person can read: which tool, the grant it needs and the one
  # this connection has, and that nothing was done. It names no command that
  # widens the grant: that's the operator's choice, not the agent's.
  defp out_of_scope(scope, tool, id) do
    case Map.get(AtMcp.Grants.tool_scopes(), tool) do
      # No tool by that name at all: said as that, not as a grant too small.
      nil -> unknown_tool(tool, id)
      needs -> out_of_scope(scope, tool, needs, id)
    end
  end

  defp unknown_tool(tool, id) do
    message =
      "There's no tool called #{inspect(tool)}; nothing was done. tools/list shows the tools this connection has."

    %{
      jsonrpc: "2.0",
      id: id,
      result: %{
        content: [%{type: "text", text: "error: " <> message}],
        isError: true,
        structuredContent: %{code: "unknown_tool", tool: tool, message: message, retry: "no"}
      }
    }
  end

  defp out_of_scope(scope, tool, needs, id) do
    message =
      "#{tool} needs a #{needs} grant, and this connection's grant is #{scope}; nothing was done. Its tools/list shows what this grant can call."

    # An MCP tool result, as any other refusal is, so the host shows the
    # model the sentence: a bare HTTP 403 body may never reach it.
    %{
      jsonrpc: "2.0",
      id: id,
      result: %{
        content: [%{type: "text", text: "error: " <> message}],
        isError: true,
        structuredContent: %{
          code: "out_of_scope",
          tool: tool,
          needs: needs,
          grant: scope,
          message: message,
          retry: "no"
        }
      }
    }
  end

  defp dispatch(conn, opts), do: ExMCP.HttpPlug.call(conn, opts.mcp)

  defp json(conn, 401, body) do
    conn
    |> put_resp_header("www-authenticate", ~s(Bearer realm="at_mcp"))
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(body))
  end

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
