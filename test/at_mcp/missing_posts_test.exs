defmodule AtMcp.MissingPostsTest do
  @moduledoc """
  A post asked for by its address that the service doesn't show (#677):
  at_mcp asks its author's own server and says which case it is, in both the
  text and the json of `get_posts`, `get_thread` and `get_thread_chain`.
  """
  use ExUnit.Case, async: false

  alias AtMcp.MissingPosts
  alias AtMcp.Test.FakePDS

  defmodule Directory do
    # A PLC directory whose one account has the PDS the test names.
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _opts) do
      did = List.last(conn.path_info)

      case Application.get_env(:at_mcp, :missing_test_pds) do
        nil ->
          send_resp(conn, 404, "")

        pds ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "id" => did,
              "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => pds}]
            })
          )
      end
    end
  end

  @other "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"
  @collection "app.bsky.feed.post"

  setup do
    {:ok, _} = Plug.Cowboy.http(Directory, [], port: 0, ref: :missing_posts_plc)
    plc = Application.get_env(:at_mcp, :plc_url)
    port = :ranch.get_port(:missing_posts_plc)
    Application.put_env(:at_mcp, :plc_url, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      Plug.Cowboy.shutdown(:missing_posts_plc)
      Application.delete_env(:at_mcp, :missing_test_pds)

      if plc,
        do: Application.put_env(:at_mcp, :plc_url, plc),
        else: Application.delete_env(:at_mcp, :plc_url)
    end)
  end

  defp key(minutes_ago),
    do: AtMcp.ATProto.tid(System.os_time(:microsecond) - minutes_ago * 60_000_000)

  defp uri(did, key), do: "at://#{did}/#{@collection}/#{key}"

  defp record(more \\ %{"createdAt" => "2026-12-29T00:00:00Z"}),
    do: Map.merge(%{"$type" => @collection, "text" => "hello"}, more)

  defp start(opts) do
    thread = %{
      "hasOtherReplies" => false,
      "thread" => [
        %{
          "uri" => opts[:asked] || "at://x",
          "depth" => 0,
          "value" => %{"$type" => "app.bsky.unspecced.defs#threadItemNotFound"}
        }
      ]
    }

    chain = %{
      "thread" => %{
        "$type" => "app.bsky.feed.defs#notFoundPost",
        "uri" => opts[:asked] || "at://x",
        "notFound" => true
      }
    }

    {session, pds} =
      FakePDS.start(
        records: opts[:records] || %{},
        answers:
          Map.merge(
            %{
              "app.bsky.feed.getPosts" => {200, %{"posts" => opts[:posts] || []}},
              "app.bsky.unspecced.getPostThreadV2" => {200, thread},
              "app.bsky.feed.getPostThread" => {200, chain}
            },
            opts[:answers] || %{}
          )
      )

    Application.put_env(
      :at_mcp,
      :missing_test_pds,
      String.replace_suffix(session.service_url, "/xrpc", "")
    )

    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Effects.ProtoRune,
        backend_state: session,
        quota_limit: 1
      )

    {%{effects: effects}, pds}
  end

  defp json(state, tool, arguments) do
    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool(tool, arguments, Map.put(state, :format, "json"))

    refute result[:isError], inspect(result)
    result.structuredContent
  end

  defp text(state, tool, arguments) do
    {:ok, result, _} = AtMcp.MCP.Server.handle_call_tool(tool, arguments, state)
    refute result[:isError], inspect(result)
    hd(result.content).text
  end

  test "get_posts names each post that didn't come back, and why" do
    new = uri("did:plc:self", key(1))
    undated = uri("did:plc:self", key(2))
    old = uri(@other, key(600))
    never = uri(@other, key(3))
    shown = uri("did:plc:self", key(5))

    {state, _pds} =
      start(
        records: %{new => record(), undated => record(%{}), old => record()},
        posts: [
          %{
            "uri" => shown,
            "cid" => "bafy",
            "author" => %{"did" => "did:plc:self", "handle" => "self.example"},
            "record" => record(),
            "indexedAt" => "2026-12-29T00:00:00Z"
          }
        ]
      )

    uris = [new, shown, undated, old, never]
    answer = json(state, "get_posts", %{"uris" => uris})

    assert answer["count"] == 1

    assert Enum.map(answer["missing"], &{&1["uri"], &1["why"]}) == [
             {new, "not_indexed_yet"},
             {undated, "no_created_at"},
             {old, "not_shown"},
             {never, "not_in_repository"}
           ]

    text = text(state, "get_posts", %{"uris" => uris})
    assert text =~ "The post #{new} exists"
    assert text =~ "Don't write it again"
    assert text =~ "#{undated} exists, but its record has no createdAt"
    assert text =~ "#{old} exists on its author's server"
    assert text =~ "#{never} isn't on its author's server"
  end

  test "get_posts adds nothing when every post came back, also one asked for by handle" do
    key = key(5)

    {state, pds} =
      start(
        posts: [
          %{
            "uri" => uri("did:plc:self", key),
            "cid" => "bafy",
            "author" => %{"did" => "did:plc:self", "handle" => "self.example"},
            "record" => record(),
            "indexedAt" => "2026-12-29T00:00:00Z"
          }
        ]
      )

    for asked <- ["did:plc:self", "self.example"] do
      refute Map.has_key?(json(state, "get_posts", %{"uris" => [uri(asked, key)]}), "missing")
    end

    assert FakePDS.sent(pds, "com.atproto.repo.getRecord") == []
  end

  test "get_thread and get_thread_chain say which case the post asked for is" do
    new = uri(@other, key(1))
    {state, _pds} = start(asked: new, records: %{new => record()})

    assert %{"not_found" => true, "missing" => %{"why" => "not_indexed_yet", "uri" => ^new}} =
             json(state, "get_thread", %{"uri" => new})

    assert text(state, "get_thread", %{"uri" => new}) =~ "Don't write it again"

    assert %{"chain" => [%{"missing" => %{"why" => "not_indexed_yet"}}]} =
             json(state, "get_thread_chain", %{"uri" => new})

    refute text(state, "get_thread_chain", %{"uri" => new}) =~ "deleted or missing"
  end

  test "another account's server is asked without this account's credential" do
    gone = uri(@other, key(1))
    {state, pds} = start([])
    json(state, "get_posts", %{"uris" => [gone]})

    assert [%{authorization: nil, query: %{"repo" => @other}}] =
             FakePDS.sent(pds, "com.atproto.repo.getRecord")
  end

  test "a server that can't be asked leaves the reason unchecked, never deleted" do
    asked = uri(@other, key(1))
    {state, _pds} = start([])

    # Loopback, and not this account's own server: the guard refuses it.
    for pds <- ["https://127.0.0.1:1", "http://localhost:1", nil] do
      Application.put_env(:at_mcp, :missing_test_pds, pds)

      assert %{"missing" => [%{"why" => "unchecked"}]} =
               json(state, "get_posts", %{"uris" => [asked]})
    end

    assert text(state, "get_posts", %{"uris" => [asked]}) =~ "couldn't be asked which"
  end

  test "a server failing isn't a record missing" do
    asked = uri(@other, key(1))

    for answer <- [
          {500, %{"error" => "InternalServerError"}},
          {400, %{"error" => "RepoNotFound"}},
          {400, %{"error" => "InvalidRequest"}},
          {200, %{}}
        ] do
      {state, _pds} = start(answers: %{"com.atproto.repo.getRecord" => answer})

      assert %{"missing" => [%{"why" => "unchecked"}]} =
               json(state, "get_posts", %{"uris" => [asked]})
    end
  end

  test "one server that doesn't answer doesn't hold the others back" do
    look = fn
      "at://slow" <> _ -> Process.sleep(:infinity)
      _ -> {:ok, nil}
    end

    asked = [uri("slow", key(1)), uri("did:plc:x", key(1))]
    {took, answer} = :timer.tc(fn -> MissingPosts.explain(asked, look) end)

    assert Enum.map(answer, & &1.why) == ["unchecked", "not_in_repository"]
    assert took < 8_000_000
  end

  test "a clock a little ahead of this one still wrote a new post" do
    ahead = uri(@other, key(-3))
    far = uri(@other, key(-60))
    look = fn _ -> {:ok, record()} end

    assert Enum.map(MissingPosts.explain([ahead, far], look), & &1.why) ==
             ["not_indexed_yet", "not_shown"]
  end

  test "a record of another type is another network's, and nothing is asked" do
    other = "at://did:plc:x/com.example.feed.post/" <> key(1)
    look = fn _ -> flunk("asked") end

    assert [%{why: "other_network", uri: ^other}] = MissingPosts.explain([other], look)

    {state, _pds} = start([])
    assert text(state, "get_posts", %{"uris" => [other]}) =~ other
  end

  test "an answer the client library can't take is one post unchecked, not the read's end" do
    asked = uri(@other, key(1))
    look = fn _ -> raise ArgumentError, "error names are strings" end
    assert [%{why: "unchecked"}] = MissingPosts.explain([asked], look)
  end

  test "of the address a DID document gives, only the origin is asked" do
    gone = uri(@other, key(1))
    {state, pds} = start([])
    base = Application.get_env(:at_mcp, :missing_test_pds)
    Application.put_env(:at_mcp, :missing_test_pds, base <> "/admin?x=1#")

    assert %{"missing" => [%{"why" => "not_in_repository"}]} =
             json(state, "get_posts", %{"uris" => [gone]})

    assert [_] = FakePDS.sent(pds, "com.atproto.repo.getRecord")
  end

  test "a did:web with a path is no account, and isn't looked up" do
    {state, pds} = start([])
    asked = uri("did:web:evil.example:what-the-agent-knows", key(1))

    assert %{"missing" => [%{"why" => "unchecked"}]} =
             json(state, "get_posts", %{"uris" => [asked]})

    assert FakePDS.sent(pds, "com.atproto.repo.getRecord") == []
  end

  test "a key gives its time back, and one that isn't a TID gives none" do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    key = AtMcp.ATProto.tid(DateTime.to_unix(now, :microsecond))

    assert MissingPosts.written_at(uri(@other, key)) == now
    assert MissingPosts.written_at(uri(@other, "self")) == nil
  end
end
