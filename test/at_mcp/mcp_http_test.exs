defmodule AtMcp.MCP.HTTPTest do
  @moduledoc """
  The one endpoint, against the wire.

  There is nothing per-account left to separate these identities: one listener,
  one URL, and a grant each. So the claims worth making here are that the
  separation survives on a shared listener — each credential reaches its own
  account's Effects, its own durable account quota, and nothing else — and that a
  caller cannot reach an identity its grant does not name.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Test.Grant

  test "one listener serves every identity, and a grant reaches only its own" do
    identities =
      for {id, did} <- [{"http_alice", "did:plc:alice"}, {"http_bob", "did:plc:bob"}] do
        {:ok, _} =
          AtMcp.Identities.start_identity(
            id: id,
            listen_enabled: false,
            backend: AtMcp.Test.MockBackend,
            backend_state: %{did: did, mock: true},
            expected_did: did,
            write_quota: AtMcp.Test.QuotaFixture.quota(1)
          )

        on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
        {client, token} = Grant.client(id)
        {id, did, client, token}
      end

    # One URL for both, so the only thing that differs is the credential.
    assert length(Enum.uniq(Enum.map(identities, fn _ -> Grant.url() end))) == 1

    for {_id, did, client, _token} <- identities do
      assert call(client, "identity_status", %{}) |> Jason.decode!() |> Map.fetch!("did") == did

      # Account quotas stay separate across identities on one listener.
      assert call(client, "post", %{"text" => "mock only"}) =~ "post"
      assert call(client, "post", %{"text" => "over quota"}) =~ "quota exhausted"
    end

    # A grant for alice asserting bob's DID is refused, rather than serving
    # either of them: the header confirms and never selects.
    [{_, alice_did, _, alice_token}, {_, bob_did, _, _}] = identities

    mismatched =
      Req.post!(Grant.url(),
        headers: Grant.headers(alice_token) ++ [{"x-at-mcp-account-did", bob_did}],
        json: request("identity_status", %{"format" => "json"}),
        retry: false
      )

    assert mismatched.status == 409
    assert mismatched.body["error"] == "account_identity_mismatch"

    # And with its own DID asserted it still reaches only alice.
    matched =
      Req.post!(Grant.url(),
        headers: Grant.session!(alice_token) ++ [{"x-at-mcp-account-did", alice_did}],
        json: request("identity_status", %{"format" => "json"}),
        retry: false
      )

    assert matched.status == 200
    assert structured(matched)["did"] == alice_did
  end

  test "invalid arguments leave the HTTP session usable and its quota untouched" do
    id = "http_invalid_arguments"

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:invalidargs", mock: true},
        write_quota: AtMcp.Test.QuotaFixture.quota(1)
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
    headers = Grant.session!(Grant.token(id))

    for {tool, arguments} <- [{"get_author_feed", %{}}, {"post", %{"text" => 42}}] do
      response = post(headers, tool, arguments)
      assert response.status == 200
      assert response.body["result"]["isError"] == true
      assert structured(response)["code"] == "invalid_arguments"
    end

    assert structured(post(headers, "identity_status", %{"format" => "json"}))["write_quota"][
             "used"
           ] == 0

    assert post(headers, "post", %{"text" => "valid mock write"}).body["result"]["isError"] !=
             true

    assert structured(post(headers, "identity_status", %{"format" => "json"}))["write_quota"][
             "used"
           ] == 1
  end

  test "a grant issued for json makes json its reads' default, and a call can still ask for text" do
    id = "http_json_grant"

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:jsongrant", mock: true}
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
    {:ok, json} = AtMcp.Grants.issue(id, scope: :read, format: "json")
    on_exit(fn -> AtMcp.Grants.revoke(json.token) end)
    plain = Grant.token(id, :read)

    by_grant = post(Grant.session!(json.token), "get_timeline").body["result"]
    assert %{"count" => 0, "items" => []} = by_grant["structuredContent"]
    assert Jason.decode!(hd(by_grant["content"])["text"]) == by_grant["structuredContent"]

    asked_text =
      post(Grant.session!(json.token), "get_timeline", %{"format" => "text"}).body["result"]

    refute Map.has_key?(asked_text, "structuredContent")

    default = post(Grant.session!(plain), "get_timeline").body["result"]
    refute Map.has_key?(default, "structuredContent")
    assert hd(default["content"])["text"] == hd(asked_text["content"])["text"]
  end

  test "the endpoint refuses a caller that presents nothing" do
    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: "http_uncredentialed",
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:uncredentialed", mock: true}
      )

    on_exit(fn -> AtMcp.Identities.stop_identity("http_uncredentialed") end)

    # If an uncredentialed caller were served, nothing would be separated: an
    # agent that wanted another identity would simply omit the header.
    response =
      Req.post!(Grant.url(),
        json: request("identity_status", %{"format" => "json"}),
        retry: false
      )

    assert response.status == 401
    assert response.body["error"] == "grant_required"
    assert response.body["message"] =~ "has no Authorization header"
    assert response.body["message"] =~ "at_mcp-accounts connection NAME"
    assert Req.Response.get_header(response, "www-authenticate") == [~s(Bearer realm="at_mcp")]

    revoked = Grant.token("http_uncredentialed")
    :ok = AtMcp.Grants.revoke(revoked)

    refused =
      Req.post!(Grant.url(),
        headers: Grant.headers(revoked),
        json: request("identity_status", %{"format" => "json"}),
        retry: false
      )

    assert refused.status == 401
    assert refused.body["error"] == "unknown_grant"
    assert refused.body["message"] =~ "revoked, or issued for another accounts file"
    assert refused.body["message"] =~ "at_mcp-accounts connection NAME issues a new one"
    assert refused.body["message"] =~ "mcp_file"

    # A made-up token gets the same words: which grants were ever issued here,
    # or for whom, doesn't show.
    made_up =
      Req.post!(Grant.url(),
        headers: Grant.headers("at_mcp-made-up"),
        json: request("identity_status", %{"format" => "json"}),
        retry: false
      )

    assert made_up.status == 401
    assert made_up.body == refused.body

    # One past its time says that, and the same way to a new one.
    expired = Grant.token("http_uncredentialed", :manage, expires_in_days: 1)
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
    data = AtMcp.Grants.path() |> File.read!() |> Jason.decode!()

    data =
      update_in(data["grants"], fn rows ->
        Enum.map(rows, &if(&1["expires_at"], do: Map.put(&1, "expires_at", past), else: &1))
      end)

    File.write!(AtMcp.Grants.path(), Jason.encode!(data))

    late =
      Req.post!(Grant.url(),
        headers: Grant.headers(expired),
        json: request("identity_status", %{"format" => "json"}),
        retry: false
      )

    assert late.status == 401
    assert late.body["error"] == "grant_expired"
    assert late.body["message"] =~ "This grant has expired."
    assert late.body["message"] =~ "at_mcp-accounts connection NAME issues a new one"
    refute late.body["message"] =~ "http_uncredentialed"

    # What `connection` prints in the grant's place, or no grant after
    # Bearer: told where the grant is, and never counted as a failed grant,
    # so a script reading the printed header isn't locked out (429) for it.
    for header <- ["Bearer <in /tmp/x/connections/a.json>", "Bearer <not shown>", "Bearer "] do
      for _ <- 1..12 do
        placeholder =
          Req.post!(Grant.url(),
            headers: [{"authorization", header}],
            json: request("identity_status", %{"format" => "json"}),
            retry: false
          )

        assert placeholder.status == 401
        assert placeholder.body["error"] == "grant_required"
        assert placeholder.body["message"] =~ "mcp_file"
      end
    end
  end

  test "a grant's scope bounds the tools it reaches, from the tools' own hints" do
    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: "http_reader",
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:reader", mock: true},
        write_quota: AtMcp.Test.QuotaFixture.quota(10)
      )

    on_exit(fn -> AtMcp.Identities.stop_identity("http_reader") end)

    read = Grant.session!(Grant.token("http_reader", :read))
    write = Grant.session!(Grant.token("http_reader", :write))

    assert post(read, "identity_status").status == 200
    assert post(write, "identity_status").status == 200

    refused = post(read, "post", %{"text" => "not in scope"})
    # A tool result with isError, as any refusal is, so the host shows it.
    assert refused.status == 200
    assert %{"result" => %{"isError" => true, "structuredContent" => structured}} = refused.body

    assert %{"code" => "out_of_scope", "tool" => "post", "needs" => "write", "grant" => "read"} =
             structured

    assert structured["message"] =~ "post needs a write grant"
    assert structured["message"] =~ "nothing was done"

    # No tool by that name at all: its own code, not a grant too small.
    unknown = post(read, "no_such_tool", %{})
    assert unknown.status == 200

    assert %{"result" => %{"isError" => true, "structuredContent" => missing}} = unknown.body
    assert %{"code" => "unknown_tool", "tool" => "no_such_tool", "retry" => "no"} = missing
    refute Map.has_key?(missing, "needs")

    assert post(write, "post", %{"text" => "mock only"}).status == 200

    # block declares destructiveHint, so :write does not reach it and the
    # classification comes from the tool rather than from a list of verbs.
    blocked = post(write, "block", %{"actor" => "did:plc:someone"})

    assert %{"result" => %{"isError" => true, "structuredContent" => %{"code" => "out_of_scope"}}} =
             blocked.body

    assert AtMcp.Grants.permits_scope?(:manage, "block")

    # Taking back the account's own action is a write: delete_post,
    # unfollow, unlike and unrepost declare at_mcp/undoesOwn, so :write reaches
    # them, while :read doesn't.
    for tool <- ~w(delete_post unfollow unlike unrepost) do
      assert AtMcp.Grants.permits_scope?(:write, tool), tool
      refute AtMcp.Grants.permits_scope?(:read, tool), tool
    end

    # A tool nobody declares is reached by no scope, so a rename fails closed.
    refute AtMcp.Grants.permits_scope?(:manage, "post_but_renamed")
  end

  # A PDS that answers every call and records it, for a backend that talks to
  # one (AtMcp.Effects.ProtoRune).
  defmodule RecordingPDS do
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, body, conn} = read_body(conn)
      method = String.replace_prefix(conn.request_path, "/xrpc/", "")

      Agent.update(
        opts[:calls],
        &(&1 ++ [%{method: method, query: conn.query_params, body: body}])
      )

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{}))
    end
  end

  # A write grant reaches the undo tools because they take back this account's
  # own action, so a record of another account's is refused before the
  # account's PDS is asked anything; this account's own goes through.
  test "under a write grant, the undo tools refuse another account's record and send nothing" do
    calls = start_supervised!({Agent, fn -> [] end})
    ref = :"http_undo_pds_#{System.unique_integer([:positive])}"

    start_supervised!(
      Plug.Cowboy.child_spec(
        scheme: :http,
        plug: {RecordingPDS, calls: calls},
        options: [port: 0, ip: {127, 0, 0, 1}, ref: ref]
      )
    )

    session = %ProtoRune.Atproto.Session{
      access_jwt: "access",
      refresh_jwt: "refresh",
      did: "did:plc:undoer",
      handle: "undoer.example",
      service_url: "http://127.0.0.1:#{:ranch.get_port(ref)}/xrpc"
    }

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: "http_undoer",
        listen_enabled: false,
        backend: AtMcp.Effects.ProtoRune,
        backend_state: session,
        write_quota: AtMcp.Test.QuotaFixture.quota(10)
      )

    on_exit(fn -> AtMcp.Identities.stop_identity("http_undoer") end)
    write = Grant.session!(Grant.token("http_undoer", :write))

    for {tool, collection} <- [
          {"delete_post", "app.bsky.feed.post"},
          {"unlike", "app.bsky.feed.like"},
          {"unrepost", "app.bsky.feed.repost"}
        ] do
      refused = post(write, tool, %{"uri" => "at://did:plc:someone-else/#{collection}/3kabc"})

      assert %{"result" => %{"isError" => true, "structuredContent" => structured}} = refused.body,
             tool

      refute structured["code"] == "out_of_scope", tool
      assert structured["message"] =~ "only this account's own records", tool
      assert Agent.get(calls, & &1) == [], tool
    end

    # This account's own post is deleted, from its own repository.
    assert %{"result" => result} =
             post(write, "delete_post", %{"uri" => "at://did:plc:undoer/app.bsky.feed.post/3kabc"}).body

    refute result["isError"]

    assert [%{method: "com.atproto.repo.deleteRecord", body: body}] =
             Enum.filter(Agent.get(calls, & &1), &(&1.method == "com.atproto.repo.deleteRecord"))

    assert %{"repo" => "did:plc:undoer", "collection" => "app.bsky.feed.post"} =
             Jason.decode!(body)
  end

  test "tools/list offers only the tools a grant's scope reaches" do
    id = "http_lister"

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:lister", mock: true}
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)

    listed =
      Map.new([:read, :write, :manage], fn scope ->
        headers = Grant.session!(Grant.token(id, scope, tools: "full"))
        response = Req.post!(Grant.url(), headers: headers, json: list_request(), retry: false)
        assert response.status == 200
        {scope, response.body["result"]["tools"]}
      end)

    # :manage is offered every tool the network serves; the other two are
    # judged against each tool's own annotations as :manage was shown them.
    everything = listed.manage
    {:ok, declared, nil, :state} = AtMcp.MCP.Server.handle_list_tools(nil, :state)
    unserved = Enum.map(declared -- AtMcp.MCP.Served.offered(declared), & &1.name)

    assert MapSet.new(everything, & &1["name"]) ==
             MapSet.new(Map.keys(AtMcp.Grants.tool_scopes()) -- unserved)

    hint = fn tool, key -> get_in(tool, ["annotations", key]) == true end

    names = fn tools -> tools |> Enum.map(& &1["name"]) |> Enum.sort() end
    read_only = Enum.filter(everything, &hint.(&1, "readOnlyHint"))
    # A destructive tool that only undoes the account's own action
    # (at_mcp/undoesOwn), or changes only this agent's own notes
    # (at_mcp/ownNotes), is a write. So is one that asks for manage itself
    # for its harmful call (at_mcp/managePart).
    not_destructive =
      Enum.reject(
        everything,
        &(hint.(&1, "destructiveHint") and not hint.(&1, "at_mcp/undoesOwn") and
            not hint.(&1, "at_mcp/ownNotes") and not hint.(&1, "at_mcp/managePart"))
      )

    assert names.(listed.read) == names.(read_only)
    assert names.(listed.write) == names.(not_destructive)

    # Each set is a real cut: the narrower scopes are offered less.
    assert length(listed.read) < length(listed.write)
    assert length(listed.write) < length(everything)
  end

  # A host that gets 503 at initialize marks the whole server failed, and
  # the model has nothing to tell the person. So the connection is served:
  # initialize and tools/list answer as always, and each tool call says the
  # account isn't running, and when to try again.
  test "an account that isn't running: initialize and tools/list answer; a tool call says why and when" do
    token = Grant.token("http_never_started")

    post = fn body ->
      Req.post!(Grant.url(), headers: Grant.headers(token), json: body, retry: false)
    end

    init =
      post.(%{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-06-18",
          capabilities: %{},
          clientInfo: %{name: "test", version: "0"}
        }
      })

    assert init.status == 200
    assert init.body["result"]["serverInfo"]["name"] == "at_mcp"

    session = Grant.session!(token)

    list =
      Req.post!(Grant.url(),
        headers: session,
        json: %{jsonrpc: "2.0", id: 2, method: "tools/list", params: %{}},
        retry: false
      )

    assert list.status == 200
    assert is_list(list.body["result"]["tools"]) and list.body["result"]["tools"] != []

    call = post.(request("identity_status", %{"format" => "json"}))
    assert call.status == 200

    assert %{
             "isError" => true,
             "content" => [%{"text" => "error: " <> _}],
             "structuredContent" => %{
               "code" => "account_unavailable",
               "retry" => "no",
               "reason" => "not_configured"
             }
           } = call.body["result"]

    # Not configured here: no "try again in a minute".
    refute hd(call.body["result"]["content"])["text"] =~ "try again"
  end

  # An operator's disconnect comes first: a failed start on record from
  # before it (a rate limit) doesn't make the account say it will be retried.
  test "a disconnected account's tool call says its operator disconnected it, not to retry" do
    id = "http_disconnected"

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:httpdisconnected", mock: true}
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
    token = Grant.token(id)

    AtMcp.Accounts.Unavailable.put(
      id,
      {:error,
       {:authentication_failed,
        AtMcp.Effects.Failure.new(:indeterminate,
          detail: "rate_limited",
          status: 429,
          retry_after: 90
        )}}
    )

    :ok = AtMcp.Accounts.disconnect(id)

    response =
      Req.post!(Grant.url(),
        headers: Grant.headers(token),
        json: request("identity_status", %{"format" => "json"}),
        retry: false
      )

    assert %{"code" => "account_unavailable", "retry" => "no", "reason" => "disconnected"} =
             response.body["result"]["structuredContent"]

    text = hd(response.body["result"]["content"])["text"]
    assert text =~ "disconnected"
    refute text =~ "try again"
    refute text =~ "paused"
    # Said once, not twice.
    assert length(Regex.scan(~r/nothing was done/i, text)) == 1
  end

  test "a rate-limited account's tool call says to retry after the wait, with retry_after" do
    result =
      AtMcp.MCP.HTTP.unavailable_result(
        %{
          reason: "rate_limited",
          http_status: 429,
          retry_after_s: 90,
          retried: true,
          message: "The PDS is limiting sign-ins from this address: retry after 90 s."
        },
        "post"
      )

    assert %{code: "account_unavailable", retry: "after", retry_after: at, retry_after_s: 90} =
             result.structuredContent

    assert {:ok, _, _} = DateTime.from_iso8601(at)
    assert hd(result.content).text =~ "Try again in about 90 s"

    refused =
      AtMcp.MCP.HTTP.unavailable_result(
        %{reason: "refused", retried: false, message: "Its key was refused."},
        "post"
      )

    assert refused.structuredContent.retry == "no"
    assert hd(refused.content).text =~ "tell the person who runs you"
  end

  test "initialize reports the running release's version as serverInfo.version" do
    id = "http_version"

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:version", mock: true},
        expected_did: "did:plc:version"
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
    {client, _token} = Grant.client(id)

    assert {:ok, info} = ExMCP.Client.server_info(client)
    version = Map.get(info, "version") || Map.get(info, :version)
    assert version == to_string(Application.spec(:at_mcp, :vsn))
  end

  test "logging/setLevel answers without changing the node's log level" do
    id = "http_log_level"

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:loglevel", mock: true}
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
    headers = Grant.session!(Grant.token(id))
    before = Logger.level()
    on_exit(fn -> Logger.configure(level: before) end)

    # The test runs at a level other than debug, so a change would show.
    refute before == :debug

    set_level = fn level ->
      Req.post!(Grant.url(),
        headers: headers,
        json: %{
          jsonrpc: "2.0",
          id: System.unique_integer([:positive]),
          method: "logging/setLevel",
          params: %{level: level}
        },
        retry: false
      )
    end

    accepted = set_level.("debug")
    assert accepted.status == 200
    assert accepted.body["result"] == %{}
    assert Logger.level() == before

    refused = set_level.("chatty")
    assert refused.body["error"]
    assert Logger.level() == before
  end

  test "a cancellation for a request that never ran leaves nothing behind" do
    id = "http_cancel_unknown"

    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: "did:plc:cancelunknown", mock: true}
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
    headers = Grant.session!(Grant.token(id))

    # ExMCP's private table of cancellable requests (GHSA-22m7-hr37-pxg3: up to
    # 1.6.1 every cancellation for an unknown id added a row to it that was
    # never removed). If upstream renames it, this fails rather than passing on
    # :undefined.
    table = :ex_mcp_cancelled_requests
    assert is_integer(:ets.info(table, :size))

    for n <- 1..50 do
      response =
        Req.post!(Grant.url(),
          headers: headers,
          json: %{
            jsonrpc: "2.0",
            method: "notifications/cancelled",
            params: %{requestId: "never-sent-#{n}"}
          },
          retry: false
        )

      assert response.status in 200..299
    end

    # Only these ids are checked, so other rows (requests in flight, upstream's
    # sweep) cannot move the result. Keys are a bare id up to 1.6.1 and
    # {scope, id} after.
    left_behind =
      for row <- :ets.tab2list(table),
          key = elem(row, 0),
          id = if(is_tuple(key), do: elem(key, tuple_size(key) - 1), else: key),
          is_binary(id) and String.starts_with?(id, "never-sent-"),
          do: id

    assert left_behind == []
  end

  defp post(headers, tool, arguments \\ %{}) do
    Req.post!(Grant.url(), headers: headers, json: request(tool, arguments), retry: false)
  end

  defp request(tool, arguments) do
    %{
      jsonrpc: "2.0",
      id: System.unique_integer([:positive]),
      method: "tools/call",
      params: %{name: tool, arguments: arguments}
    }
  end

  defp list_request,
    do: %{jsonrpc: "2.0", id: System.unique_integer([:positive]), method: "tools/list"}

  defp structured(response), do: response.body["result"]["structuredContent"]

  defp call(client, name, args) do
    assert {:ok, result} = ExMCP.Client.call_tool(client, name, args, format: :map)
    content = Map.get(result, "content") || Map.fetch!(result, :content)
    Enum.map_join(content, fn item -> Map.get(item, "text") || Map.fetch!(item, :text) end)
  end
end
