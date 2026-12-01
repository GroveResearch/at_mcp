defmodule AtMcp.ReadPositionTest do
  @moduledoc """
  A held read position (#204): a read with `since: "last_read"` returns only
  what is newer than where the account last read that feed, the position
  moves as reads return items, it outlives the process that saved it, and
  every at_mcp client using that state folder shares it.

  The service is a stand-in timeline, newest first, that the test posts to
  between reads, built from a recorded Delvetown post
  (test/fixtures/fieldnote-post.json).
  """
  use ExUnit.Case, async: false

  alias AtMcp.ReadPositions

  @fixture Path.expand("../fixtures/fieldnote-post.json", __DIR__)

  defmodule HTTP do
    def request(:get, url, _opts) do
      uri = URI.parse(url)
      query = URI.decode_query(uri.query || "")

      body =
        cond do
          String.ends_with?(uri.path, ".actor.getPreferences") ->
            %{"preferences" => []}

          String.ends_with?(uri.path, ".notification.listNotifications") ->
            all = Application.get_env(:at_mcp, :read_position_test_notifications, [])
            seen = Application.get_env(:at_mcp, :read_position_test_seen_at)
            from = String.to_integer(query["cursor"] || "0")
            limit = String.to_integer(query["limit"] || "50")

            # As the AppView's listNotifications: read only when the marker
            # is past it (isRead: seenAt > indexedAt), so an item at the
            # marker's exact time reads as unread, where a test asks it to
            # work that out.
            all =
              if Application.get_env(:at_mcp, :read_position_test_compute_read) && seen,
                do: Enum.map(all, &Map.put(&1, "isRead", seen > &1["indexedAt"])),
                else: all

            Map.merge(
              %{"notifications" => all |> Enum.drop(from) |> Enum.take(limit), "seenAt" => seen},
              if(from + limit < length(all),
                do: %{"cursor" => Integer.to_string(from + limit)},
                else: %{}
              )
            )

          true ->
            send(Application.fetch_env!(:at_mcp, :read_position_test_owner), {:read, query})
            AtMcp.ReadPositionTest.page(query)
        end

      {:ok, %{status: 200, headers: [], body: Jason.encode!(body)}}
    end

    # updateSeen: the stand-in AppView's marker moves.
    def request(:post, url, opts) do
      if String.ends_with?(URI.parse(url).path, ".notification.updateSeen") do
        body =
          case Keyword.get(opts, :body) || Keyword.get(opts, :json) do
            %{} = map -> map
            raw when is_binary(raw) or is_list(raw) -> Jason.decode!(IO.iodata_to_binary(raw))
          end

        body = Map.new(body, fn {k, v} -> {to_string(k), v} end)
        send(Application.fetch_env!(:at_mcp, :read_position_test_owner), {:seen, body["seenAt"]})
        Application.put_env(:at_mcp, :read_position_test_seen_at, body["seenAt"])
      end

      {:ok, %{status: 200, headers: [], body: "{}"}}
    end
  end

  # One page of the timeline as it stands, from the cursor (an index).
  def page(query) do
    posts = Application.get_env(:at_mcp, :read_position_test_posts, [])
    from = String.to_integer(query["cursor"] || "0")
    limit = String.to_integer(query["limit"] || "20")
    shown = posts |> Enum.drop(from) |> Enum.take(limit)
    cursor = if from + limit < length(posts), do: Integer.to_string(from + limit)

    Map.merge(
      %{"feed" => Enum.map(shown, &%{"post" => &1})},
      if(cursor, do: %{"cursor" => cursor}, else: %{})
    )
  end

  # Post n, posted n minutes after 08:00.
  defp post(n) do
    at = DateTime.add(~U[2026-10-29 08:00:00.000Z], n * 60) |> DateTime.to_iso8601()

    @fixture
    |> File.read!()
    |> Jason.decode!()
    |> Map.merge(%{"uri" => uri(n), "indexedAt" => at})
    |> put_in(["record", "text"], "Post #{n}.")
    |> put_in(["record", "createdAt"], at)
    |> put_in(["record", "facets"], [])
  end

  # A reply to the account, written at `made` and indexed by the service at
  # `indexed`, as a notification.
  defp reply(n, made, indexed) do
    post = @fixture |> File.read!() |> Jason.decode!()

    %{
      "uri" => uri(n),
      "cid" => post["cid"],
      "author" => post["author"],
      "reason" => "reply",
      "record" => %{
        "$type" => "town.delve.feed.post",
        "text" => "Reply #{n}.",
        "createdAt" => made
      },
      "isRead" => false,
      "indexedAt" => indexed
    }
  end

  defp uri(n),
    do:
      "at://did:plc:fixture0201/town.delve.feed.post/3kfixture#{String.pad_leading("#{n}", 4, "0")}"

  # The timeline holds posts 1..n, newest first.
  defp posted(n),
    do: Application.put_env(:at_mcp, :read_position_test_posts, Enum.map(n..1//-1, &post/1))

  setup do
    previous = Application.get_env(:proto_rune, :http_client)
    network = Application.get_env(:at_mcp, :network)
    Application.put_env(:proto_rune, :http_client, HTTP)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :read_position_test_owner, self())

    on_exit(fn ->
      restore(:proto_rune, :http_client, previous)
      restore(:at_mcp, :network, network)
      Application.delete_env(:at_mcp, :read_position_test_posts)
      Application.delete_env(:at_mcp, :read_position_test_notifications)
      Application.delete_env(:at_mcp, :read_position_test_seen_at)
      Application.delete_env(:at_mcp, :read_position_test_owner)
    end)

    did = "did:plc:reader#{System.unique_integer([:positive])}"
    %{did: did, state: client(did)}
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)

  # A client of the account: its own handler state over its own session.
  defp client(did) do
    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Effects.ProtoRune,
        backend_state: %ProtoRune.Atproto.Session{
          did: did,
          handle: "reader.test",
          access_jwt: "access",
          refresh_jwt: "refresh",
          service_url: "https://pds.invalid/xrpc"
        }
      )

    %{effects: effects, format: "json"}
  end

  defp timeline(state, args \\ %{}) do
    {:ok, result, ^state} = AtMcp.MCP.Server.handle_call_tool("get_timeline", args, state)
    refute result[:isError], inspect(result)
    {result.structuredContent, Jason.decode!(hd(result.content).text)}
  end

  defp text(state, args) do
    state = Map.delete(state, :format)
    {:ok, result, ^state} = AtMcp.MCP.Server.handle_call_tool("get_timeline", args, state)
    hd(result.content).text
  end

  defp uris(page), do: Enum.map(page["items"], & &1["uri"])

  test "two reads in a row with since last_read return what is new, then nothing", ctx do
    posted(5)

    # No position yet: the newest page, which moves the position to post 5.
    {first, _} = timeline(ctx.state, %{"since" => "last_read"})
    assert uris(first) == Enum.map(5..1//-1, &uri/1)
    assert first["since"] == nil
    assert first["read_position"] == post(5)["indexedAt"]

    posted(8)
    assert text(ctx.state, %{"since" => "last_read", "mark_read" => false}) =~ "3 new since"

    {new, _} = timeline(ctx.state, %{"since" => "last_read"})
    assert uris(new) == Enum.map(8..6//-1, &uri/1)
    assert new["new_total"] == 3 and new["new_total_exact"]
    assert new["cursor"] == nil

    {none, _} = timeline(ctx.state, %{"since" => "last_read"})
    assert none["items"] == []
    assert none["new_total"] == 0

    assert text(ctx.state, %{"since" => "last_read"}) =~
             "0 posts. 0 new since #{post(8)["indexedAt"]}."
  end

  test "more new than a page holds: the page counts them all, and its cursor reads the rest",
       ctx do
    posted(2)
    timeline(ctx.state, %{"mark_read" => true})
    posted(9)

    {page, _} = timeline(ctx.state, %{"since" => "last_read", "limit" => 3})
    assert uris(page) == Enum.map(9..7//-1, &uri/1)
    assert page["new_total"] == 7 and page["new_total_exact"]
    assert page["since"] == post(2)["indexedAt"]

    # Posts 3 to 6 are not read yet, so the position has not moved past them.
    assert {:ok, %{at: at, pending: pending}} = ReadPositions.get(ctx.did, "timeline")
    assert at == post(2)["indexedAt"] and pending == post(9)["indexedAt"]

    text = text(ctx.state, %{"since" => "last_read", "limit" => 3, "mark_read" => false})
    assert text =~ "To get the rest of the new items, pass cursor: 3 with since: last_read"

    # The rest, by the cursor and the same since, back to where the account
    # had read; reaching it commits the newest post read.
    {rest, _} =
      timeline(ctx.state, %{"since" => "last_read", "cursor" => page["cursor"], "limit" => 50})

    assert uris(rest) == Enum.map(6..3//-1, &uri/1)

    assert ReadPositions.get(ctx.did, "timeline") ==
             {:ok, %{at: post(9)["indexedAt"], pending: nil}}
  end

  test "a page cut short and not followed loses nothing: the next read returns it all again",
       ctx do
    posted(2)
    timeline(ctx.state, %{"mark_read" => true})
    posted(9)

    {first, _} = timeline(ctx.state, %{"since" => "last_read", "limit" => 3})
    assert length(first["items"]) == 3

    # A new session, a dropped cursor: the same read from the top.
    {again, _} = timeline(ctx.state, %{"since" => "last_read"})
    assert uris(again) == Enum.map(9..3//-1, &uri/1)
    assert again["new_total"] == 7

    assert ReadPositions.get(ctx.did, "timeline") ==
             {:ok, %{at: post(9)["indexedAt"], pending: nil}}
  end

  test "a read since a time looks back without moving the shared position", ctx do
    posted(2)
    timeline(ctx.state, %{"mark_read" => true})
    posted(5)

    {page, _} = timeline(ctx.state, %{"since" => post(3)["indexedAt"]})
    assert uris(page) == Enum.map(5..4//-1, &uri/1)
    refute Map.has_key?(page, "read_position")

    # Not even when it asks to: a look-back is not a mark.
    {asked, _} = timeline(ctx.state, %{"since" => post(3)["indexedAt"], "mark_read" => true})
    refute Map.has_key?(asked, "read_position")

    assert ReadPositions.get(ctx.did, "timeline") ==
             {:ok, %{at: post(2)["indexedAt"], pending: nil}}
  end

  test "a read since a time still counts what is new when the positions cannot be loaded",
       ctx do
    posted(5)
    path = ReadPositions.path()
    saved = File.read(path)
    File.write!(path, "not json")
    File.chmod!(path, 0o600)

    on_exit(fn ->
      case saved do
        {:ok, bytes} -> File.write!(path, bytes)
        _ -> File.rm(path)
      end
    end)

    {page, _} = timeline(ctx.state, %{"since" => post(3)["indexedAt"]})
    assert uris(page) == Enum.map(5..4//-1, &uri/1)
    assert page["new_total"] == 2

    {page, _} = timeline(ctx.state, %{"since" => "last_read"})
    assert length(page["items"]) == 5
    assert page["since_unread"] == "config_corrupt"
    assert text(ctx.state, %{"since" => "last_read"}) =~ "(config_corrupt)"
  end

  test "a reply indexed after the position is new, though its author dated it earlier", ctx do
    # at_mcp's own notifications position, apart from the seen marker: the
    # off switch (AT_MCP_NOTIFICATIONS_SEEN_MARKER=false).
    Application.put_env(:at_mcp, :notifications_seen_marker, false)
    on_exit(fn -> Application.delete_env(:at_mcp, :notifications_seen_marker) end)

    notifications = fn args ->
      {:ok, result, _} =
        AtMcp.MCP.Server.handle_call_tool(
          "get_notifications",
          Map.put(args, "since", "last_read"),
          ctx.state
        )

      refute result[:isError], inspect(result)
      result.structuredContent
    end

    Application.put_env(:at_mcp, :read_position_test_notifications, [
      reply(1, "2026-10-29T10:01:00.000Z", "2026-10-29T10:01:00.000Z")
    ])

    assert notifications.(%{})["read_position"] == "2026-10-29T10:01:00.000Z"

    # Written at 10:00 on its author's server, reached the AppView at 10:05.
    late = reply(2, "2026-10-29T10:00:00.000Z", "2026-10-29T10:05:00.000Z")

    Application.put_env(:at_mcp, :read_position_test_notifications, [
      late,
      reply(1, "2026-10-29T10:01:00.000Z", "2026-10-29T10:01:00.000Z")
    ])

    page = notifications.(%{})
    assert Enum.map(page["items"], & &1["uri"]) == [uri(2)]
    assert page["new_total"] == 1
  end

  test "the first notifications read with last_read starts where the account last marked them seen",
       ctx do
    # at_mcp's own notifications position, apart from the seen marker: the
    # off switch (AT_MCP_NOTIFICATIONS_SEEN_MARKER=false).
    Application.put_env(:at_mcp, :notifications_seen_marker, false)
    on_exit(fn -> Application.delete_env(:at_mcp, :notifications_seen_marker) end)

    notifications = fn ->
      {:ok, result, _} =
        AtMcp.MCP.Server.handle_call_tool(
          "get_notifications",
          %{"since" => "last_read"},
          Map.delete(ctx.state, :format)
        )

      refute result[:isError], inspect(result)
      hd(result.content).text
    end

    # Five replies, indexed 10:01 to 10:05, newest first; the app marked them
    # seen at 10:02:30, so it shows three as unread.
    at = &"2026-10-29T10:0#{&1}:00.000Z"
    Application.put_env(:at_mcp, :read_position_test_seen_at, "2026-10-29T10:02:30.000Z")

    Application.put_env(
      :at_mcp,
      :read_position_test_notifications,
      Enum.map(5..1//-1, &reply(&1, at.(&1), at.(&1)))
    )

    first = notifications.()
    assert first =~ "3 notifications. Seen in the app up to "
    assert first =~ " 3 new since this account last read here at "
    # The read moved at_mcp's position, not the app's seen marker.
    assert first =~ " The app still counts them unread; update_seen marks them seen."
    assert Enum.filter([1, 2, 3, 4, 5], &(first =~ uri(&1))) == [3, 4, 5]
    assert {:ok, %{at: "2026-10-29T10:05:00.000Z"}} = ReadPositions.get(ctx.did, "notifications")

    second = notifications.()
    assert second =~ "0 notifications. Seen in the app up to "
    assert second =~ " 0 new since this account last read here at "
    # The app is seen up to 10:02 and this account read here to 10:05, so the
    # app still counts three unread: the page says where they are.
    assert second =~ "read without since to see them again, and update_seen marks them seen"
  end

  describe "with the network's seen marker as the only read position" do
    setup do
      Application.put_env(:at_mcp, :notifications_seen_marker, true)
      Application.put_env(:at_mcp, :read_position_test_compute_read, true)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :notifications_seen_marker)
        Application.delete_env(:at_mcp, :read_position_test_compute_read)
      end)

      at = &"2026-10-29T10:0#{&1}:00.000Z"
      Application.put_env(:at_mcp, :read_position_test_seen_at, "2026-10-29T10:02:30.000Z")

      Application.put_env(
        :at_mcp,
        :read_position_test_notifications,
        Enum.map(5..1//-1, &reply(&1, at.(&1), at.(&1)))
      )

      :ok
    end

    defp notifications(state, args) do
      {:ok, result, _} =
        AtMcp.MCP.Server.handle_call_tool("get_notifications", args, Map.delete(state, :format))

      result
    end

    defp mark_seen(state, at) do
      {:ok, result, _} =
        AtMcp.MCP.Server.handle_call_tool("update_seen", %{"seen_at" => at}, state)

      refute result[:isError], inspect(result)
    end

    # The AppView's stand-in for an account that never marked anything seen
    # is its newest notification's time: not a place the account read to.
    # Read from it, a fresh agent would see only its newest notification and
    # never be offered mark_seen_at.
    test "a never-marked account sees all its notifications, and is offered mark_seen_at past the newest",
         ctx do
      at = &"2026-10-29T10:0#{&1}:00.000Z"
      Application.put_env(:at_mcp, :read_position_test_seen_at, at.(2))

      Application.put_env(:at_mcp, :read_position_test_notifications, [
        Map.merge(reply(2, at.(2), at.(2)), %{"reason" => "mention", "isRead" => false}),
        Map.put(reply(1, at.(1), at.(1)), "isRead", true)
      ])

      read = notifications(ctx.state, %{"since" => "last_read", "format" => "json"})
      text = hd(read.content).text
      assert text =~ uri(1) and text =~ uri(2)
      assert read.structuredContent["mark_seen_at"] == "2026-10-29T10:02:00.001Z"
      refute_received {:seen, _}

      # The stand-in on a group post: told apart as on any other.
      Application.put_env(:at_mcp, :read_position_test_seen_at, at.(2))

      Application.put_env(:at_mcp, :read_position_test_notifications, [
        Map.merge(reply(2, at.(2), at.(2)), %{"reason" => "space-post", "isRead" => false}),
        Map.put(reply(1, at.(1), at.(1)), "isRead", true)
      ])

      held_back = notifications(ctx.state, %{"since" => "last_read", "format" => "json"})
      assert hd(held_back.content).text =~ uri(1)
      refute Map.has_key?(held_back.structuredContent, "group_posts_hidden")
      refute Map.has_key?(held_back.structuredContent, "seen_stand_in")

      Application.put_env(:at_mcp, :read_position_test_notifications, [
        Map.merge(reply(2, at.(2), at.(2)), %{"reason" => "mention", "isRead" => false}),
        Map.put(reply(1, at.(1), at.(1)), "isRead", true)
      ])

      # The same with the AppView's later stand-in, a millisecond before.
      Application.put_env(:at_mcp, :read_position_test_seen_at, "2026-10-29T10:01:59.999Z")
      again = hd(notifications(ctx.state, %{"since" => "last_read"}).content).text
      assert again =~ uri(1) and again =~ uri(2)
    end

    # getUnreadCount counts every notification of an account that never
    # marked them seen; the AppView's list calls only the newest unread, read
    # against its stand-in. The list says them all unread, so an agent told
    # "3 unread" is shown 3, with since and without, in text and in JSON.
    test "a never-marked account's rows are all unread, as get_unread_count counts them", ctx do
      at = &"2026-10-29T10:0#{&1}:00.000Z"

      for seen_at <- [at.(3), "2026-10-29T10:02:59.999Z"] do
        Application.put_env(:at_mcp, :read_position_test_seen_at, seen_at)

        Application.put_env(:at_mcp, :read_position_test_notifications, [
          Map.merge(reply(3, at.(3), at.(3)), %{"reason" => "mention", "isRead" => false}),
          Map.merge(reply(2, at.(2), at.(2)), %{"reason" => "space-post", "isRead" => true}),
          Map.put(reply(1, at.(1), at.(1)), "isRead", true)
        ])

        for args <- [%{}, %{"since" => "last_read"}] do
          json = notifications(ctx.state, Map.put(args, "format", "json"))
          rows = json.structuredContent["items"]
          assert length(rows) == 3
          assert Enum.all?(rows, &(&1["is_read"] == false)), inspect(rows)

          text = hd(notifications(ctx.state, args).content).text
          assert length(Regex.scan(~r/· unread/, text)) == 3, text
        end
      end

      # An account with a real marker keeps the AppView's read state.
      Application.put_env(:at_mcp, :read_position_test_seen_at, "2026-10-29T10:02:30.000Z")
      json = notifications(ctx.state, %{"format" => "json"})
      assert Enum.map(json.structuredContent["items"], & &1["is_read"]) == [false, true, true]
    end

    # Later pages of a never-seen read are all unread too.
    test "a never-marked account's later pages are unread too", ctx do
      at = &"2026-10-29T10:0#{&1}:00.000Z"
      Application.put_env(:at_mcp, :read_position_test_seen_at, "2026-10-29T10:02:59.999Z")

      Application.put_env(:at_mcp, :read_position_test_notifications, [
        Map.merge(reply(3, at.(3), at.(3)), %{"reason" => "mention", "isRead" => false}),
        Map.merge(reply(2, at.(2), at.(2)), %{"reason" => "mention", "isRead" => true}),
        Map.merge(reply(1, at.(1), at.(1)), %{"reason" => "mention", "isRead" => true})
      ])

      for args <- [%{}, %{"since" => "last_read"}] do
        first = notifications(ctx.state, Map.merge(args, %{"limit" => 2, "format" => "json"}))
        assert Enum.map(first.structuredContent["items"], & &1["is_read"]) == [false, false]
        cursor = first.structuredContent["cursor"]
        assert is_binary(cursor)

        rest =
          notifications(
            ctx.state,
            Map.merge(args, %{"limit" => 2, "cursor" => cursor, "format" => "json"})
          )

        assert Enum.map(rest.structuredContent["items"], & &1["is_read"]) == [false]
      end
    end

    # A real marker at_mcp's own update_seen wrote can sit a millisecond
    # below the newest notification, as the stand-in does: kept before a
    # notification still being delivered. It is a marker: the rows the
    # agent marked seen stay read.
    test "a marker update_seen wrote just below the newest isn't taken for the stand-in", ctx do
      at = &"2026-10-29T10:0#{&1}:00.000Z"
      Application.put_env(:at_mcp, :read_position_test_seen_at, at.(0))
      Application.put_env(:at_mcp, :read_position_test_compute_read, true)
      on_exit(fn -> Application.delete_env(:at_mcp, :read_position_test_compute_read) end)

      Application.put_env(:at_mcp, :read_position_test_notifications, [
        Map.put(reply(3, at.(3), at.(3)), "reason", "mention"),
        Map.put(reply(2, at.(2), at.(2)), "reason", "mention"),
        Map.put(reply(1, at.(1), at.(1)), "reason", "mention")
      ])

      mark_seen(ctx.state, "2026-10-29T10:02:59.999Z")
      assert_received {:seen, "2026-10-29T10:02:59.999Z"}

      json = notifications(ctx.state, %{"format" => "json"})
      assert Enum.map(json.structuredContent["items"], & &1["is_read"]) == [false, true, true]

      text = hd(notifications(ctx.state, %{"since" => "last_read"}).content).text
      refute text =~ "never marked"
      assert length(Regex.scan(~r/· unread/, text)) <= 1, text
    end

    # With only the stand-in, there is no previous marker to reach: a mark
    # is offered only once the read has paged to the end of the list.
    test "a never-marked account is offered a mark only after reading to the end", ctx do
      at = &"2026-10-29T10:0#{&1}:00.000Z"
      Application.put_env(:at_mcp, :read_position_test_seen_at, at.(3))

      Application.put_env(:at_mcp, :read_position_test_notifications, [
        Map.merge(reply(3, at.(3), at.(3)), %{"reason" => "mention", "isRead" => false}),
        Map.put(reply(2, at.(2), at.(2)), "isRead", true),
        Map.put(reply(1, at.(1), at.(1)), "isRead", true)
      ])

      first =
        notifications(ctx.state, %{"since" => "last_read", "limit" => 2, "format" => "json"})

      refute Map.has_key?(first.structuredContent, "mark_seen_at")
      cursor = first.structuredContent["cursor"]
      assert is_binary(cursor)

      rest =
        notifications(ctx.state, %{
          "since" => "last_read",
          "limit" => 2,
          "cursor" => cursor,
          "format" => "json"
        })

      assert rest.structuredContent["mark_seen_at"] == "2026-10-29T10:03:00.001Z"
    end

    # As Slack marks read only what the reader saw: with no time, update_seen
    # marks up to the newest notification this connection read, not now, so
    # a mention that arrived since stays unread for the person too.
    test "update_seen with no time marks only up to what this connection read",
         ctx do
      fresh = Map.put(ctx.state, :connection, "never-read")

      {:ok, refused, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, fresh)
      assert refused.isError
      assert hd(refused.content).text =~ "this connection has read no notifications yet"
      refute_received {:seen, _}

      reader = Map.put(ctx.state, :connection, "reader")
      _ = notifications(reader, %{"limit" => 2})

      {:ok, marked, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, reader)
      refute marked[:isError], inspect(marked)
      # Its newest read was 10:05: marked just past it, not at the time now.
      assert_received {:seen, "2026-10-29T10:05:00.001Z"}

      # Another connection on the same account read nothing: still refused.
      {:ok, other, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, fresh)
      assert other.isError
    end

    # A notification a wake hasn't delivered yet is never marked seen by an
    # update_seen with no time: its agent would then never answer it.
    test "update_seen with no time stops before a notification a wake hasn't delivered", ctx do
      reader = Map.put(ctx.state, :connection, "reader-held")
      _ = notifications(reader, %{"limit" => 2})
      did = AtMcp.Effects.account_did(ctx.state.effects)

      held = %{
        reason: "mention",
        uri: "at://did:plc:friend/app.bsky.feed.post/held",
        author: "did:plc:friend",
        indexed_at: "2026-10-29T10:03:00.000Z",
        clock: :appview
      }

      :sys.replace_state(AtMcp.Wake, fn state ->
        account = Map.get(state.accounts, did) || %{pending: [], retry: nil, inflight: []}
        put_in(state, [:accounts, did], Map.merge(account, %{pending: [held]}))
      end)

      on_exit(fn ->
        :sys.replace_state(AtMcp.Wake, fn state ->
          %{state | accounts: Map.delete(state.accounts, did)}
        end)
      end)

      {:ok, marked, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, reader)
      refute marked[:isError], inspect(marked)
      # Read up to 10:05, but a wake still holds 10:03: marked just before it.
      assert_received {:seen, "2026-10-29T10:02:59.999Z"}

      # A time given is held back the same, and the note says what was used;
      # one equal to the held notification's is held back too.
      for given <- ["2026-10-29T10:05:00.000Z", "2026-10-29T10:03:00.000Z"] do
        {:ok, marked, _} =
          AtMcp.MCP.Server.handle_call_tool("update_seen", %{"seen_at" => given}, reader)

        refute marked[:isError], inspect(marked)
        assert_received {:seen, "2026-10-29T10:02:59.999Z"}
        assert inspect(marked) =~ "Marked seen up to 2026-10-29T10:02:59.999Z, not #{given}"
      end

      # A time on another clock than the AppView's (the stream's) is allowed
      # a minute.
      :sys.replace_state(AtMcp.Wake, fn state ->
        update_in(state, [:accounts, did, :pending], fn [h] -> [Map.put(h, :clock, :other)] end)
      end)

      {:ok, _, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, reader)
      assert_received {:seen, "2026-10-29T10:01:59.999Z"}

      # One held with no time it can read: nothing is marked.
      :sys.replace_state(AtMcp.Wake, fn state ->
        update_in(state, [:accounts, did, :pending], fn [h] -> [Map.delete(h, :indexed_at)] end)
      end)

      {:ok, refused, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, reader)
      assert refused.isError
      assert hd(refused.content).text =~ "nothing was marked seen"
      refute_received {:seen, _}
    end

    test "the held time: the AppView's as it is, another a minute earlier, none unknown" do
      alias AtMcp.Wake.Held
      assert Held.oldest([]) == {:ok, nil}

      assert Held.oldest([
               %{indexed_at: "2026-10-29T10:03:00.000Z", clock: :appview},
               %{indexed_at: "2026-10-29T10:03:30.000Z", clock: :other}
             ]) == {:ok, "2026-10-29T10:02:30.000Z"}

      assert Held.oldest([%{indexed_at: nil}]) == :unknown
      # Only its author's client's time: unknown, never held by it.
      assert Held.oldest([%{indexed_at: "2026-10-29T10:03:00.000Z", clock: :unknown}]) == :unknown
      assert Held.oldest([%{indexed_at: "not a time", clock: :appview}]) == :unknown
      # A wake or store not there (restarting) can't say: unknown, not none.
      assert AtMcp.Wake.oldest_undelivered("did:plc:x", :no_such_wake) == :unknown
      assert AtMcp.Inbound.Store.oldest_unwoken("did:plc:x", :no_such_store) == :unknown
    end

    # What the store keeps for a wake that couldn't take it yet counts too.
    test "update_seen with no time stops before a notification the store keeps for the wake",
         ctx do
      reader = Map.put(ctx.state, :connection, "reader-store-held")
      _ = notifications(reader, %{"limit" => 2})
      did = AtMcp.Effects.account_did(ctx.state.effects)

      held = %{
        source: :notifications,
        kind: :inbound_notification,
        inbound?: true,
        matched_did: did,
        reason: "mention",
        uri: "at://did:plc:friend/app.bsky.feed.post/store-held",
        indexed_at: "2026-10-29T10:02:00.000Z"
      }

      :sys.replace_state(AtMcp.Inbound.Store, fn state ->
        put_in(state, [:data, :unwoken], [held | Map.get(state.data, :unwoken, [])])
      end)

      on_exit(fn ->
        :sys.replace_state(AtMcp.Inbound.Store, fn state ->
          put_in(state, [:data, :unwoken], Enum.reject(state.data.unwoken, &(&1 == held)))
        end)
      end)

      {:ok, marked, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, reader)
      refute marked[:isError], inspect(marked)
      assert_received {:seen, "2026-10-29T10:01:59.999Z"}
    end

    # An event the store hands to the wake while update_seen reads them is
    # read in one or the other: the store is read first, and lets an event go
    # only once the wake has it.
    test "update_seen with no time never misses an event moving from the store to the wake",
         ctx do
      reader = Map.put(ctx.state, :connection, "reader-moving")
      _ = notifications(reader, %{"limit" => 2})
      did = AtMcp.Effects.account_did(ctx.state.effects)

      held = %{
        source: :notifications,
        kind: :inbound_notification,
        inbound?: true,
        matched_did: did,
        reason: "mention",
        uri: "at://did:plc:friend/app.bsky.feed.post/moving",
        indexed_at: "2026-10-29T10:02:00.000Z"
      }

      :sys.replace_state(AtMcp.Inbound.Store, fn state ->
        put_in(state, [:data, :unwoken], [held | Map.get(state.data, :unwoken, [])])
      end)

      on_exit(fn ->
        :sys.resume(AtMcp.Inbound.Store)

        :sys.replace_state(AtMcp.Inbound.Store, fn state ->
          put_in(state, [:data, :unwoken], Enum.reject(state.data.unwoken, &(&1 == held)))
        end)

        :sys.replace_state(AtMcp.Wake, fn state ->
          %{state | accounts: Map.delete(state.accounts, did)}
        end)
      end)

      # The store is held up while update_seen reads, and the event moves to
      # the wake meanwhile, as a hand-off does: the wake has it, then the
      # store lets it go.
      :ok = :sys.suspend(AtMcp.Inbound.Store)

      marking =
        Task.async(fn -> AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, reader) end)

      Process.sleep(100)

      :sys.replace_state(AtMcp.Wake, fn state ->
        account = Map.get(state.accounts, did) || %{pending: [], retry: nil, inflight: []}

        item = %{
          reason: "mention",
          uri: held.uri,
          indexed_at: held.indexed_at,
          clock: :appview
        }

        put_in(state, [:accounts, did], Map.merge(account, %{pending: [item]}))
      end)

      :sys.replace_state(AtMcp.Inbound.Store, fn state ->
        put_in(state, [:data, :unwoken], Enum.reject(state.data.unwoken, &(&1 == held)))
      end)

      :sys.resume(AtMcp.Inbound.Store)
      {:ok, marked, _} = Task.await(marking)
      refute marked[:isError], inspect(marked)
      assert_received {:seen, "2026-10-29T10:01:59.999Z"}
    end

    test "update_seen with no time marks nothing while the wake isn't running", ctx do
      reader = Map.put(ctx.state, :connection, "reader-wake-gone")
      _ = notifications(reader, %{"limit" => 2})
      :ok = Supervisor.terminate_child(AtMcp.Supervisor, AtMcp.Wake)
      on_exit(fn -> Supervisor.restart_child(AtMcp.Supervisor, AtMcp.Wake) end)

      {:ok, refused, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, reader)
      {:ok, _} = Supervisor.restart_child(AtMcp.Supervisor, AtMcp.Wake)
      assert refused.isError
      assert hd(refused.content).text =~ "nothing was marked seen"
      refute_received {:seen, _}
    end

    # A wake that can't say what it still holds is never taken for one
    # holding nothing: nothing is marked.
    test "update_seen with no time marks nothing when the wake can't say what it still holds",
         ctx do
      reader = Map.put(ctx.state, :connection, "reader-wake-down")
      _ = notifications(reader, %{"limit" => 2})
      :ok = :sys.suspend(AtMcp.Wake)
      on_exit(fn -> :sys.resume(AtMcp.Wake) end)

      {:ok, refused, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, reader)
      :sys.resume(AtMcp.Wake)
      assert refused.isError
      assert hd(refused.content).text =~ "nothing was marked seen"
      refute_received {:seen, _}
    end

    # A woken agent reads what its wake named, by uri (L97): exactly those,
    # group posts included, those not found named, and update_seen with no
    # time then marks up to the newest of them, not past what it read.
    test "a read by uri returns just those notifications, and update_seen marks up to the newest of them",
         ctx do
      woken = Map.put(ctx.state, :connection, "woken")
      gone = "at://did:plc:fixture0201/town.delve.feed.post/3kgone"

      read =
        notifications(woken, %{"uris" => [uri(3), uri(1), gone], "format" => "json"})

      items = read.structuredContent["items"] || read.structuredContent[:items]
      assert Enum.map(items, &(&1["uri"] || &1[:uri])) == [uri(3), uri(1)]

      assert (read.structuredContent["uris_missing"] || read.structuredContent[:uris_missing]) ==
               [gone]

      # Filtered: it offers no mark of the whole list.
      refute Map.get(read.structuredContent, "mark_seen_at") ||
               Map.get(read.structuredContent, :mark_seen_at)

      text = hd(notifications(woken, %{"uris" => [uri(3), gone]}).content).text
      assert text =~ uri(3) and not (text =~ uri(5))

      assert text =~
               "1 named notification not among the account's newest: older, or gone. " <> gone

      {:ok, marked, _} = AtMcp.MCP.Server.handle_call_tool("update_seen", %{}, woken)
      refute marked[:isError], inspect(marked)
      assert_received {:seen, "2026-10-29T10:03:00.001Z"}

      for {other, value} <- [{"reasons", ["reply"]}, {"grouped", true}, {"cursor", "2"}] do
        refused = notifications(woken, %{"uris" => [uri(1)], other => value})
        assert refused.isError
        assert hd(refused.content).text =~ "can't be given with " <> other
      end

      too_many = notifications(woken, %{"uris" => Enum.map(1..51, &uri/1)})
      assert too_many.isError
    end

    test "a read by uri finds a notification past the first page", ctx do
      at = fn n ->
        "2026-10-29T08:00:00.000Z"
        |> DateTime.from_iso8601()
        |> elem(1)
        |> DateTime.add(-n, :second)
        |> DateTime.to_iso8601()
      end

      Application.put_env(
        :at_mcp,
        :read_position_test_notifications,
        Enum.map(1..150, &reply(&1, at.(&1), at.(&1)))
      )

      read = notifications(ctx.state, %{"uris" => [uri(140)], "format" => "json"})
      items = read.structuredContent["items"] || read.structuredContent[:items]
      assert Enum.map(items, &(&1["uri"] || &1[:uri])) == [uri(140)]
    end

    test "a last_read read moves nothing; it says where update_seen marks what it returned seen",
         ctx do
      first = notifications(ctx.state, %{"since" => "last_read"})
      text = hd(first.content).text
      assert text =~ " 3 new since they were marked seen, at "
      refute text =~ "First read on this account"
      assert Enum.filter([1, 2, 3, 4, 5], &(text =~ uri(&1))) == [3, 4, 5]
      # A read, as a read-only grant may make it, leaves the app's marker.
      refute_received {:seen, _}
      assert text =~ "update_seen with seen_at 2026-10-29T10:05:00.001Z marks these seen"

      {:ok, contents} = AtMcp.PrivateFile.read(ReadPositions.path())
      refute Map.has_key?(Jason.decode!(contents)["accounts"][ctx.did] || %{}, "notifications")

      # Read again before marking: the same three, still new.
      again = hd(notifications(ctx.state, %{"since" => "last_read"}).content).text
      assert again =~ " 3 new since "

      # update_seen, a write, marks them seen; then nothing is new.
      mark_seen(ctx.state, "2026-10-29T10:05:00.001Z")
      assert_received {:seen, "2026-10-29T10:05:00.001Z"}
      second = hd(notifications(ctx.state, %{"since" => "last_read"}).content).text
      assert second =~ " 0 new since "
    end

    test "mark_read true is refused on the notifications before anything is sent; a filtered read offers no mark",
         ctx do
      filtered = notifications(ctx.state, %{"since" => "last_read", "reasons" => ["reply"]})
      refute hd(filtered.content).text =~ "update_seen with seen_at"
      refute_received {:seen, _}

      refused = notifications(ctx.state, %{"since" => "last_read", "mark_read" => true})
      assert refused[:isError]
      assert hd(refused.content).text =~ "never marks them seen; update_seen does"
      refute_received {:seen, _}
    end

    test "a page that stops short of the marker offers no mark; the page that reaches it offers the newest of both",
         ctx do
      # Two of the three new: nothing to mark yet.
      short = notifications(ctx.state, %{"since" => "last_read", "limit" => 2})
      refute short[:isError]
      refute hd(short.content).text =~ "update_seen with seen_at"

      [_, cursor] =
        Regex.run(~r/pass cursor: (\S+) with since: last_read/, hd(short.content).text)

      # The rest, reaching the marker: the mark is past the newest the first
      # page returned, not this page's.
      rest = notifications(ctx.state, %{"since" => "last_read", "cursor" => cursor})
      assert hd(rest.content).text =~ "update_seen with seen_at 2026-10-29T10:05:00.001Z"
      refute_received {:seen, _}
    end

    test "an earlier file's notifications positions go at the next write; feeds keep theirs",
         ctx do
      {:ok, _} =
        AtMcp.PrivateFile.mutate(ReadPositions.path(), fn _ ->
          {:ok,
           Jason.encode!(%{
             "version" => 1,
             "accounts" => %{
               ctx.did => %{
                 "notifications" => %{"at" => "2026-10-29T09:00:00.000Z"},
                 "timeline" => %{"at" => "2026-10-29T08:00:00.000Z"}
               }
             }
           }), :ok}
        end)

      _ = notifications(ctx.state, %{"since" => "last_read"})
      {:ok, contents} = AtMcp.PrivateFile.read(ReadPositions.path())
      feeds = Jason.decode!(contents)["accounts"][ctx.did]
      refute Map.has_key?(feeds, "notifications")
      assert feeds["timeline"]["at"] == "2026-10-29T08:00:00.000Z"
    end
  end

  # The AppView applies each group's level (L40): a group post in its
  # answer is for a group set to all, and is listed as it is.
  test "the notifications are listed as the AppView answers them, a group's posts included",
       ctx do
    at = &"2026-10-29T10:0#{&1}:00.000Z"
    Application.put_env(:at_mcp, :read_position_test_seen_at, "2026-10-29T09:00:00.000Z")
    group_post = Map.put(reply(9, at.(4), at.(4)), "reason", "space-post")

    Application.put_env(:at_mcp, :read_position_test_notifications, [
      reply(5, at.(5), at.(5)),
      group_post,
      reply(3, at.(3), at.(3))
    ])

    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool("get_notifications", %{"mark_read" => false}, ctx.state)

    refute result[:isError], inspect(result)
    plain = Jason.decode!(hd(result.content).text)
    assert Enum.map(plain["items"], & &1["reason"]) == ["reply", "space-post", "reply"]
    refute Map.has_key?(plain, "group_posts_hidden")

    # And in words, as any other notification.
    text =
      AtMcp.MCP.Server.handle_call_tool(
        "get_notifications",
        %{"mark_read" => false},
        Map.delete(ctx.state, :format)
      )
      |> elem(1)
      |> Map.get(:content)
      |> hd()
      |> Map.get(:text)

    refute text =~ ~s("items")
    assert text =~ "space-post"
  end

  test "the first notifications read of a never-seen account returns the newest, which the app counts unread",
       ctx do
    # at_mcp's own notifications position, apart from the seen marker: the
    # off switch (AT_MCP_NOTIFICATIONS_SEEN_MARKER=false).
    Application.put_env(:at_mcp, :notifications_seen_marker, false)
    on_exit(fn -> Application.delete_env(:at_mcp, :notifications_seen_marker) end)

    at = &"2026-10-29T10:0#{&1}:00.000Z"
    Application.put_env(:at_mcp, :read_position_test_seen_at, at.(3))

    Application.put_env(
      :at_mcp,
      :read_position_test_notifications,
      Enum.map(3..1//-1, &Map.put(reply(&1, at.(&1), at.(&1)), "isRead", &1 != 3))
    )

    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool(
        "get_notifications",
        %{"since" => "last_read"},
        Map.delete(ctx.state, :format)
      )

    text = hd(result.content).text
    # The AppView's seenAt for a never-seen account is its newest
    # notification's time: said as never seen, not as a marker there.
    assert text =~ "1 notification. 1 new: this account has never marked its notifications seen."
    refute text =~ "Seen in the app up to"
    assert Enum.filter([1, 2, 3], &(text =~ uri(&1))) == [3]
    # The older two are left out: say where they are.
    assert text =~ "First read on this account; older notifications: read without since."
    assert {:ok, %{at: "2026-10-29T10:03:00.000Z"}} = ReadPositions.get(ctx.did, "notifications")

    # Once read here, it is not new again, though the app still counts it unread.
    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool(
        "get_notifications",
        %{"since" => "last_read"},
        Map.delete(ctx.state, :format)
      )

    assert hd(result.content).text =~ "0 notifications."
    refute hd(result.content).text =~ "First read"
  end

  test "a feed with no position held starts from its newest item, as it has no seen marker",
       ctx do
    posted(3)
    {page, _json} = timeline(ctx.state, %{"since" => "last_read"})
    assert uris(page) == Enum.map(3..1//-1, &uri/1)
    assert page["since"] == nil
  end

  test "since last_read on an account that cannot log in is a plain refusal, not a crash" do
    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend)
    state = %{effects: effects}

    assert {:ok, %{isError: true} = result, ^state} =
             AtMcp.MCP.Server.handle_call_tool("get_timeline", %{"since" => "last_read"}, state)

    assert hd(result.content).text =~ "not connected"
  end

  test "since last_read before the account has a session reads, rather than failing" do
    # No session yet: the read logs in, then the position is read.
    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Test.MockBackend,
        handle: "reader.test",
        password: "app-password"
      )

    assert AtMcp.Effects.account_did(effects) == nil
    state = %{effects: effects}

    assert {:ok, result, ^state} =
             AtMcp.MCP.Server.handle_call_tool("get_timeline", %{"since" => "last_read"}, state)

    refute result[:isError], inspect(result)
  end

  test "a read without since leaves the position, unless it asks to move it", ctx do
    posted(3)
    timeline(ctx.state, %{"mark_read" => true})
    posted(6)

    # An operator's or another client's plain read: the agent's new posts stay new.
    {plain, _} = timeline(ctx.state)
    assert length(plain["items"]) == 6
    refute Map.has_key?(plain, "read_position")

    assert ReadPositions.get(ctx.did, "timeline") ==
             {:ok, %{at: post(3)["indexedAt"], pending: nil}}

    assert text(ctx.state, %{"since" => "last_read", "mark_read" => false}) =~ "3 new since"
  end

  test "mark_read false leaves the position where it was", ctx do
    posted(3)
    timeline(ctx.state, %{"mark_read" => true})
    posted(6)
    {page, _} = timeline(ctx.state, %{"since" => "last_read", "mark_read" => false})
    assert length(page["items"]) == 3
    refute Map.has_key?(page, "read_position")

    assert ReadPositions.get(ctx.did, "timeline") ==
             {:ok, %{at: post(3)["indexedAt"], pending: nil}}
  end

  test "the position outlives the process that saved it, and every at_mcp client using its state folder shares it",
       ctx do
    posted(4)
    timeline(ctx.state, %{"mark_read" => true})

    # Another client, with a session of its own and no memory of the first:
    # the position is on disk, in the state directory, and nowhere else.
    GenServer.stop(ctx.state.effects)
    other = client(ctx.did)
    posted(5)
    {page, _} = timeline(other, %{"since" => "last_read"})
    assert uris(page) == [uri(5)]

    assert {:ok, saved} = File.read(ReadPositions.path())
    assert saved =~ ctx.did

    # A different account's position is its own.
    {fresh, _} =
      timeline(client("did:plc:another#{System.unique_integer([:positive])}"), %{
        "since" => "last_read"
      })

    assert fresh["since"] == nil
  end

  test "a since that is neither last_read nor a time is refused before anything is read", ctx do
    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool("get_timeline", %{"since" => "yesterday"}, ctx.state)

    assert result.isError
    assert hd(result.content).text =~ "last_read or a time"
    refute_received {:read, _}
  end

  test "a position moves only forward, and each feed keeps its own" do
    did = "did:plc:feeds#{System.unique_integer([:positive])}"
    timeline = ReadPositions.key(:timeline, nil)
    at = "2026-10-29T08:05:00.000Z"
    assert {:ok, %{at: ^at}} = ReadPositions.advance(did, timeline, at, true)
    assert {:ok, %{at: ^at}} = ReadPositions.advance(did, timeline, "2026-10-29T08:01:00Z", true)

    # Not reached: held as pending, and committed by the read that reaches it.
    later = "2026-10-29T09:00:00.000Z"
    assert {:ok, %{at: ^at, pending: ^later}} = ReadPositions.advance(did, timeline, later, false)

    assert {:ok, %{at: ^later, pending: nil}} =
             ReadPositions.advance(did, timeline, "2026-10-29T08:30:00Z", true)

    list = ReadPositions.key(:list_feed, "at://l")
    assert {:ok, %{at: nil, pending: nil}} = ReadPositions.get(did, list)
    assert ReadPositions.key(:author, "Alice.Test") == ReadPositions.key(:author, "alice.test")
  end

  test "nothing new since the last read, though the app still counts some unread, says where they are",
       ctx do
    # at_mcp's own notifications position, apart from the seen marker: the
    # off switch (AT_MCP_NOTIFICATIONS_SEEN_MARKER=false).
    Application.put_env(:at_mcp, :notifications_seen_marker, false)
    on_exit(fn -> Application.delete_env(:at_mcp, :notifications_seen_marker) end)

    read = fn ->
      {:ok, result, _} =
        AtMcp.MCP.Server.handle_call_tool(
          "get_notifications",
          %{"since" => "last_read"},
          Map.delete(ctx.state, :format)
        )

      hd(result.content).text
    end

    # Never marked seen in the app; one mention, which a read here returns.
    Application.put_env(:at_mcp, :read_position_test_seen_at, nil)

    Application.put_env(:at_mcp, :read_position_test_notifications, [
      reply(1, "2026-10-29T10:01:00.000Z", "2026-10-29T10:01:00.000Z")
    ])

    assert read.() =~ uri(1)

    # The next read finds nothing new here, while the app still counts it.
    second = read.()
    assert second =~ " 0 new since this account last read here at "
    assert second =~ "read without since to see them again, and update_seen marks them seen"
  end
end
