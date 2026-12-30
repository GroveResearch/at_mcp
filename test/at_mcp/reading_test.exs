defmodule AtMcp.ReadingTest do
  @moduledoc """
  What a model reads for posts: the result's text content. The structured
  content beside it is for programs and keeps every field.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Summary

  @fixture Path.expand("../fixtures/fieldnote-post.json", __DIR__)

  setup do
    old = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if old,
        do: Application.put_env(:at_mcp, :network, old),
        else: Application.delete_env(:at_mcp, :network)
    end)

    %{post: Jason.decode!(File.read!(@fixture))}
  end

  defp read(result) do
    assert {:ok, %{content: [%{type: "text", text: text}], structuredContent: data}, :state} =
             result

    {text, data}
  end

  test "a post reads as who wrote it, when, what it answers, what it says, and how to act on it",
       %{post: post} do
    page = %{count: 1, items: [Summary.extract(:post, post)], cursor: "c2"}
    {text, data} = read(AtMcp.MCP.Tools.respond({:ok, page}, :state, :posts))

    assert text =~ ~s|"Example Notes · AI" (@fieldnote.example.test)|
    assert text =~ post["record"]["createdAt"]
    assert text =~ "replying to #{post["record"]["reply"]["parent"]["uri"]}"
    # The link the author shortened is read at its full destination.
    assert text =~ "<https://delve.town/profile/fieldnote.example.test/post/3kfixtureqo2a>"

    assert text =~
             "[quoting \"Example Notes · AI\" (@fieldnote.example.test) · #{post["embed"]["record"]["indexedAt"]}, #{post["embed"]["record"]["uri"]} " <>
               "(link: https://delve.town/profile/fieldnote.example.test/post/3kfixtureqo2a):"

    # Beside the uri, the link a person opens and shares.
    assert text =~ "\nlink: https://delve.town/profile/fieldnote.example.test/post/3kfixturepo2a"

    # `reply` takes the uri; `like` and `repost` take the uri and the cid.
    assert text =~ "uri: #{post["uri"]}"
    assert text =~ "cid: #{post["cid"]}"
    assert text =~ "pass cursor: c2"

    refute text =~ "null"
    refute text =~ "author_did"
    refute text =~ ~s("raw_text")

    # A program still gets every field, as the output schema declares them.
    [item] = data["items"]
    assert item["raw_text"] == post["record"]["text"]
    assert item["author_did"] == post["author"]["did"]
    assert item["created_at"] == post["record"]["createdAt"]
    assert item["reply_to"] == post["record"]["reply"]["parent"]["uri"]
    assert Map.has_key?(item, "web_url") and Map.has_key?(item, "facets")
  end

  test "a post's counts and labels read as one short line each, labels by value",
       %{post: post} do
    did = post["author"]["did"]

    post =
      post
      |> Map.merge(%{"likeCount" => 12, "repostCount" => 1, "replyCount" => 5, "quoteCount" => 0})
      |> Map.put("labels", [%{"src" => "did:plc:labeler", "val" => "graphic-media"}])
      |> put_in(["author", "labels"], [%{"src" => did, "val" => "bot"}])

    page = %{count: 1, items: [Summary.extract(:post, post)], cursor: nil}
    {text, data} = read(AtMcp.MCP.Tools.respond({:ok, page}, :state, :posts))

    # A program reads the same values, as the output schema declares them.
    [item] = data["items"]
    assert {item["like_count"], item["quote_count"]} == {12, 0}
    # A label carries only the keys the service sent: no null neg or exp.
    assert [%{"val" => "bot", "src" => ^did} = label] = item["author_labels"]
    assert Map.keys(label) |> Enum.sort() == ["src", "val"]
    schema = AtMcp.MCP.Server.__output_schemas__()["get_posts"]
    assert AtMcp.Test.Schema.valid?(data, schema)
    assert schema["properties"]["items"]["items"]["properties"]["author_labels"]

    assert text =~
             "\n12 likes · 1 repost · 5 replies\n" <>
               "Labels: graphic-media; author: bot (self)\n" <>
               "uri: #{post["uri"]}"
  end

  test "a post nobody engaged with has no counts line; labels that say nothing are left out",
       %{post: post} do
    did = post["author"]["did"]
    zeros = %{"likeCount" => 0, "repostCount" => 0, "replyCount" => 0, "quoteCount" => 0}

    read = fn post ->
      page = %{count: 1, items: [Summary.extract(:post, post)], cursor: nil}
      {text, data} = read(AtMcp.MCP.Tools.respond({:ok, page}, :state, :posts))
      {text, hd(data["items"])}
    end

    {text, item} = read.(Map.merge(post, zeros))
    assert text == elem(read.(Map.drop(post, Map.keys(zeros))), 0)
    assert {item["like_count"], item["reply_count"]} == {0, 0}

    labels = [
      # The same value from a labeler and from the author: once, as the author's.
      %{"src" => "did:plc:labeler", "val" => "bot"},
      %{"src" => did, "val" => "bot"},
      %{"src" => "did:plc:labeler", "val" => "spam", "exp" => "2020-01-01T00:00:00Z"},
      %{"src" => "did:plc:labeler", "val" => "rude", "exp" => "2999-01-01T00:00:00Z"},
      %{"src" => "did:plc:labeler", "val" => "nudity"},
      %{"src" => "did:plc:labeler", "val" => "nudity", "neg" => true},
      %{"src" => did, "val" => "!no-unauthenticated"}
    ]

    {text, item} = read.(post |> Map.merge(zeros) |> put_in(["author", "labels"], labels))
    assert text =~ "\nLabels: author: bot (self), rude\nuri: "
    refute text =~ ~r/spam|nudity|no-unauthenticated|likes/
    # The structured content keeps every label the service sent.
    assert length(item["author_labels"]) == length(labels)
    assert %{"exp" => "2020-01-01T00:00:00Z"} = Enum.at(item["author_labels"], 2)
  end

  # A response without counts or labels — a placeholder, an older service —
  # reads exactly as it did before they were read at all.
  test "a post the service sent without counts or labels reads as before" do
    post = %{
      "uri" => "at://did:plc:a/app.bsky.feed.post/1",
      "cid" => "bafy1",
      "author" => %{"handle" => "a.test", "did" => "did:plc:a"},
      "record" => %{"text" => "hello", "createdAt" => "2026-10-01T00:00:00.000Z"}
    }

    assert AtMcp.Reading.posts(%{
             "items" => [post |> then(&Summary.extract(:post, &1)) |> json()]
           }) ==
             "1 post.\n\n[1] @a.test · 2026-10-01T00:00:00.000Z\n> hello\n" <>
               "uri: at://did:plc:a/app.bsky.feed.post/1 · cid: bafy1"

    # An empty label list is no labels, not a heading with nothing under it.
    labelled = post |> Map.put("labels", []) |> put_in(["author", "labels"], [])

    refute AtMcp.Reading.posts(%{
             "items" => [labelled |> then(&Summary.extract(:post, &1)) |> json()]
           }) =~ "labels"
  end

  test "a block or mute with the author is said in words; following is not" do
    post = %{
      "uri" => "at://did:plc:a/app.bsky.feed.post/1",
      "cid" => "bafy1",
      "author" => %{
        "handle" => "a.test",
        "did" => "did:plc:a",
        "viewer" => %{"blockedBy" => true, "muted" => true, "following" => nil}
      },
      "record" => %{"text" => "hello", "createdAt" => "2026-10-01T00:00:00.000Z"},
      "viewer" => %{"replyDisabled" => true, "embeddingDisabled" => true}
    }

    read = fn post ->
      AtMcp.Reading.posts(%{"items" => [post |> then(&Summary.extract(:post, &1)) |> json()]})
    end

    assert read.(post) ==
             "1 post.\n\n[1] @a.test · 2026-10-01T00:00:00.000Z\n> hello\n" <>
               "They blocked you · You muted them · You cannot reply to this post · You cannot quote this post\n" <>
               "uri: at://did:plc:a/app.bsky.feed.post/1 · cid: bafy1"

    blocking =
      put_in(post, ["author", "viewer"], %{"blocking" => "at://did:plc:me/app.bsky.graph.block/1"})

    assert read.(blocking) =~
             "\nYou blocked them · You cannot reply to this post · You cannot quote this post\n"

    # The ordinary case reads exactly as a post with no viewer state at all.
    ordinary =
      post
      |> put_in(["author", "viewer"], %{
        "following" => "at://did:plc:me/app.bsky.graph.follow/1",
        "followedBy" => "at://did:plc:a/app.bsky.graph.follow/2",
        "blockedBy" => false,
        "muted" => false
      })
      |> Map.put("viewer", %{
        "replyDisabled" => false,
        "embeddingDisabled" => false,
        "threadMuted" => false
      })

    assert read.(ordinary) ==
             read.(
               post
               |> Map.delete("viewer")
               |> Map.update!("author", &Map.delete(&1, "viewer"))
             )
  end

  defp json(summary), do: summary |> Jason.encode!() |> Jason.decode!()

  test "a reply notification reads as the reply; a like is one line naming the post it is about",
       %{post: post} do
    reply =
      post
      |> Map.merge(%{"reason" => "reply", "isRead" => false, "indexedAt" => post["indexedAt"]})
      |> Map.put("reasonSubject", post["record"]["reply"]["parent"]["uri"])

    like = %{
      "reason" => "like",
      "uri" => "at://did:plc:liker/app.bsky.feed.like/1",
      "cid" => "bafylike",
      "author" => %{"handle" => "liker.test", "did" => "did:plc:liker"},
      "reasonSubject" => "at://did:plc:self/app.bsky.feed.post/mine",
      "record" => %{"subject" => %{"uri" => "at://did:plc:self/app.bsky.feed.post/mine"}},
      "isRead" => true,
      "indexedAt" => "2026-10-01T00:00:00.000Z"
    }

    page = %{
      count: 2,
      items: [Summary.extract(:notification, reply), Summary.extract(:notification, like)],
      cursor: nil
    }

    {text, data} = read(AtMcp.MCP.Tools.respond({:ok, page}, :state, :notifications))
    [first, second] = String.split(text, "\n\n[2] ")

    # A notification names its author as a post does.
    assert first =~
             "[1] reply from \"Example Notes · AI\" (@fieldnote.example.test) · #{post["indexedAt"]} · unread"

    assert first =~ "replying to #{post["record"]["reply"]["parent"]["uri"]}"
    assert first =~ "uri: #{post["uri"]} · cid: #{post["cid"]}"

    assert second ==
             "like from @liker.test · 2026-10-01T00:00:00.000Z · on at://did:plc:self/app.bsky.feed.post/mine"

    refute text =~ "null"
    assert Enum.map(data["items"], & &1["uri"]) == [post["uri"], like["uri"]]
  end

  test "get_thread_chain reads as a conversation, not as JSON" do
    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend, quota_limit: 10)

    assert {:ok, _} = AtMcp.Effects.login(effects)
    state = %{effects: effects}
    uri = "at://did:plc:mock/app.bsky.feed.post/#{AtMcp.Test.Keys.tid("two")}"

    # The text alone, as every host's model receives it.
    assert {:ok, %{content: [%{text: text}]} = result, ^state} =
             AtMcp.MCP.Server.handle_call_tool("get_thread_chain", %{"uri" => uri}, state)

    refute Map.has_key?(result, :structuredContent)

    assert text =~ "A conversation of 2 posts, oldest first."

    assert text =~
             "[1] \"Alice\" (@alice.bsky.social) · 2026-09-15T00:00:00.000Z\n> the first post"

    assert text =~
             "[2] \"Alice\" (@alice.bsky.social) · 2026-09-15T00:01:00.000Z · replying to at://did:plc:mock/app.bsky.feed.post/root"

    assert text =~ "uri: #{uri} · cid: bafyTHREADCID"
    refute text =~ "null"
    refute text =~ "{"

    # A program asks for the summary.
    assert {:ok, %{structuredContent: data}, ^state} =
             AtMcp.MCP.Server.handle_call_tool(
               "get_thread_chain",
               %{"uri" => uri, "format" => "json"},
               state
             )

    assert data["chain_truncated"] == false
    assert Enum.map(data["chain"], & &1["author_did"]) == ["did:plc:alice", "did:plc:alice"]
  end

  test "a chain cut short says how to read further up" do
    chain = %{
      "chain" => [%{"uri" => "at://a/p/1", "unresolved" => true}, %{"uri" => "at://a/p/2"}],
      "chain_truncated" => true,
      "chain_omitted" => 3,
      "chain_before" => "at://a/p/0",
      "replies" => [],
      "replies_omitted" => 0
    }

    text = AtMcp.Reading.chain(chain)
    assert text =~ "3 earlier posts are not shown."
    assert text =~ "call get_thread_chain again with before: at://a/p/0"
    assert text =~ "[1] The post at://a/p/1 was not read."
  end

  test "a count of one reads in the singular" do
    one = %{
      "chain_omitted" => 1,
      "chain_truncated" => true,
      "chain" => [%{"uri" => "at://a/p/2"}]
    }

    assert AtMcp.Reading.chain(Map.merge(one, %{"replies" => []})) =~
             "1 earlier post is not shown."

    thread = %{
      "uri" => "at://a/p/1",
      "text" => "the post",
      "replies" => [],
      "replies_omitted" => 1
    }

    text = AtMcp.Reading.thread(thread)
    assert text =~ "(1 more reply to at://a/p/1 not shown)"
    refute text =~ "1 more replies"
  end

  test "replies left out under a reply say how to read them" do
    thread = %{
      "uri" => "at://a/p/1",
      "text" => "the post",
      "replies" => [
        %{"uri" => "at://a/p/2", "text" => "a reply", "replies" => [], "replies_omitted" => 3}
      ]
    }

    text = AtMcp.Reading.thread(thread)

    assert text =~
             "(3 more replies to at://a/p/2 not shown. Call get_thread with that uri to read them.)"
  end

  # One post, as the AppView sends it wherever it appears: by a verified
  # account that is live, labelled, gated, from an author this account muted.
  # Built when a test runs, in the types of the network it sets.
  defp shown,
    do: %{
      "uri" => "at://did:plc:a/app.bsky.feed.post/1",
      "cid" => "bafy1",
      "author" => %{
        "handle" => "a.test",
        "did" => "did:plc:a",
        "displayName" => "Ada",
        "labels" => [%{"src" => "did:plc:a", "val" => "bot"}],
        "viewer" => %{"muted" => true},
        "verification" => %{"verifiedStatus" => "valid", "trustedVerifierStatus" => "none"},
        "status" => %{
          "uri" => "at://did:plc:a/app.bsky.actor.status/self",
          "status" => AtMcp.Network.type(:status_live),
          "isActive" => true,
          "expiresAt" => "2999-01-01T00:00:00.000Z",
          "embed" => %{"external" => %{"uri" => "https://www.twitch.tv/a", "title" => "On air"}}
        }
      },
      "labels" => [%{"src" => "did:plc:labeler", "val" => "graphic-media"}],
      "record" => %{"text" => "hello", "createdAt" => "2026-10-01T00:00:00.000Z"},
      "viewer" => %{"replyDisabled" => true},
      "threadgate" => %{
        "record" => %{
          "allow" => [
            %{"$type" => AtMcp.Network.type(:mention_rule)},
            %{
              "$type" => AtMcp.Network.type(:list_rule),
              "list" => "at://did:plc:a/app.bsky.graph.list/f"
            }
          ]
        },
        "lists" => [%{"uri" => "at://did:plc:a/app.bsky.graph.list/f", "name" => "Friends"}]
      }
    }

  test "a post says what the app shows beside the author's name, and who may reply" do
    # Ada is live, but this account muted her: the app filters the Live badge
    # of an account it filters, so the name has none.
    text = AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, shown()))]})

    assert text ==
             "1 post.\n\n[1] \"Ada\" (@a.test, verified) · 2026-10-01T00:00:00.000Z\n> hello\n" <>
               "Labels: graphic-media; author: bot (self)\n" <>
               "You muted them · You cannot reply to this post\n" <>
               ~s(Who can reply: people mentioned, members of "Friends" at://did:plc:a/app.bsky.graph.list/f\n) <>
               "uri: at://did:plc:a/app.bsky.feed.post/1 · cid: bafy1"

    # Everyone may reply: no line, as for a post with no gate on it.
    open = put_in(shown(), ["threadgate", "record"], %{})
    refute AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, open))]}) =~ "Who can"

    # A list rule that names no list is a rule this version cannot read, not nobody.
    unnamed =
      put_in(shown(), ["threadgate", "record", "allow"], [
        %{"$type" => AtMcp.Network.type(:list_rule)}
      ])

    assert AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, unnamed))]}) =~
             "\nWho can reply: a rule this version cannot read (#{AtMcp.Network.type(:list_rule)})\n"

    nobody = put_in(shown(), ["threadgate", "record", "allow"], [])

    assert AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, nobody))]}) =~
             "\nWho can reply: nobody\n"
  end

  # The same post reads with the same facts in the same words whichever read
  # shows it: a page of posts, a conversation, a notification, or a quote.
  test "a post reads the same in a feed, a chain, a notification and a quote" do
    # Muted, so no Live badge (see the Live test below).
    name = ~s|"Ada" (@a.test, verified)|
    labels = "Labels: graphic-media; author: bot (self)"

    feed = AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, shown()))]})

    chain =
      AtMcp.Reading.chain(%{
        "chain" => [json(Summary.extract(:chain_post, shown()))],
        "replies" => []
      })

    notification =
      AtMcp.Reading.notifications(%{
        "items" => [
          json(
            Summary.extract(
              :notification,
              Map.merge(shown(), %{"reason" => "mention", "indexedAt" => "2026-10-01T00:00:01Z"})
            )
          )
        ]
      })

    quoting =
      %{
        "uri" => "at://did:plc:b/app.bsky.feed.post/2",
        "author" => %{"handle" => "b.test", "did" => "did:plc:b"},
        "record" => %{"text" => "look", "createdAt" => "2026-10-01T00:00:02.000Z"},
        "embed" => %{
          "$type" => AtMcp.Network.type(:embed_record) <> "#view",
          "record" =>
            Map.merge(shown(), %{
              "$type" => AtMcp.Network.type(:embed_record) <> "#viewRecord",
              "value" => Map.put(shown()["record"], "$type", AtMcp.Network.collection(:post))
            })
        }
      }

    quote = AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, quoting))]})

    for text <- [feed, chain, notification] do
      assert text =~ name
      assert text =~ "\n" <> labels <> "\n"
      assert text =~ "You muted them"
    end

    # The chain carries the post's own viewer, as get_posts does.
    assert chain =~ "You muted them · You cannot reply to this post"

    assert quote =~
             "[quoting #{name} · 2026-10-01T00:00:00.000Z, at://did:plc:a/app.bsky.feed.post/1: \"hello\" · #{labels} · You muted them]"
  end

  # #147: the author's `<` and backslash read escaped, and every read that
  # shows a post's text, or a quote of it, says what the escape means; a post
  # with neither says nothing.
  test "a post whose text holds an escaped < or backslash says what the escape means" do
    note =
      "(In post text, \\< is the author's < and \\\\ the author's \\; an unescaped <…> is where the link or mention before it points.)"

    escaped = put_in(shown(), ["record", "text"], "0 < 6 and a\\b")

    feed = AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, escaped))]})

    chain =
      AtMcp.Reading.chain(%{
        "chain" => [json(Summary.extract(:chain_post, escaped))],
        "replies" => []
      })

    thread = AtMcp.Reading.thread(json(Summary.extract(:chain_post, escaped)))

    notification =
      AtMcp.Reading.notifications(%{
        "items" => [
          json(
            Summary.extract(
              :notification,
              Map.merge(escaped, %{"reason" => "mention", "indexedAt" => "2026-10-01T00:00:01Z"})
            )
          )
        ]
      })

    quoting = %{
      "uri" => "at://did:plc:b/app.bsky.feed.post/2",
      "author" => %{"handle" => "b.test", "did" => "did:plc:b"},
      "record" => %{"text" => "look", "createdAt" => "2026-10-01T00:00:02.000Z"},
      "embed" => %{
        "$type" => AtMcp.Network.type(:embed_record) <> "#view",
        "record" =>
          Map.merge(escaped, %{
            "$type" => AtMcp.Network.type(:embed_record) <> "#viewRecord",
            "value" => Map.put(escaped["record"], "$type", AtMcp.Network.collection(:post))
          })
      }
    }

    quote = AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, quoting))]})

    for text <- [feed, chain, thread, notification] do
      assert text =~ "> 0 \\< 6 and a\\\\b\n"
      assert text =~ note
    end

    assert quote =~ note

    plain = AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, shown()))]})
    refute plain =~ "In post text"
  end

  test "a notification names its author as a post does, and a follow says what is known of who it is from" do
    follow = %{
      "reason" => "starterpack-joined",
      "uri" => "at://did:plc:a/app.bsky.graph.follow/1",
      "author" => shown()["author"],
      "reasonSubject" => "at://did:plc:me/app.bsky.graph.starterpack/p",
      "starterPack" => %{
        "uri" => "at://did:plc:me/app.bsky.graph.starterpack/p",
        "record" => %{"name" => "Agents"}
      },
      "record" => %{},
      "isRead" => true,
      "indexedAt" => "2026-10-01T00:00:00.000Z"
    }

    assert AtMcp.Reading.notifications(%{
             "items" => [json(Summary.extract(:notification, follow))]
           }) ==
             "1 notification.\n\n[1] starterpack-joined from \"Ada\" (@a.test, verified) · " <>
               "2026-10-01T00:00:00.000Z · on at://did:plc:me/app.bsky.graph.starterpack/p · " <>
               ~s(through the starter pack "Agents" at://did:plc:me/app.bsky.graph.starterpack/p · ) <>
               "Labels: author: bot (self) · You muted them"
  end

  # The app's rule for the Live badge (social-app `useActorStatus` and
  # `isStatusValidForViewers`): each condition alone takes it away.
  test "live is said only where the app shows its Live badge" do
    live = update_in(shown(), ["author"], &Map.delete(&1, "viewer"))
    name = fn post -> AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, post))]}) end
    status = fn post, change -> update_in(post, ["author", "status"], change) end
    link = fn url -> status.(live, &put_in(&1, ["embed", "external", "uri"], url)) end
    expired = status.(live, &Map.put(&1, "expiresAt", "2020-01-01T00:00:00.000Z"))
    list = %{"uri" => "at://did:plc:me/app.bsky.graph.list/m"}

    assert name.(live) =~ ~s|[1] "Ada" (@a.test, verified, live) · |

    for {why, post} <- [
          {"another host", link.("https://stream.example/a")},
          {"a look-alike host", link.("https://nottwitch.tv/a")},
          {"expired, though the service said active", expired},
          {"no expiry", status.(live, &Map.delete(&1, "expiresAt"))},
          {"disabled", status.(live, &Map.put(&1, "isDisabled", true))},
          {"no uri", status.(live, &Map.delete(&1, "uri"))},
          {"not a live status", status.(live, &Map.put(&1, "status", "other#status"))},
          {"a label on the status",
           status.(live, &Map.put(&1, "labels", [%{"src" => "did:plc:l", "val" => "spam"}]))},
          {"a block", put_in(live, ["author", "viewer"], %{"blockedBy" => true})},
          {"a mute through a list", put_in(live, ["author", "viewer"], %{"mutedByList" => list})},
          {"a !hide on the account",
           put_in(live, ["author", "labels"], [%{"src" => "did:plc:l", "val" => "!hide"}])}
        ] do
      assert name.(post) =~ ~s|[1] "Ada" (@a.test, verified) · |, why
    end

    # A subdomain of an allowed host is that host.
    assert name.(link.("https://m.youtube.com/live/x")) =~ "(@a.test, verified, live)"

    # The structured content keeps the status as the service sent it.
    assert %{active: true, expires_at: "2020-01-01T00:00:00.000Z"} =
             Summary.extract(:post, expired).author_status
  end

  # Built when a test runs, in the types of the network it sets.
  defp profile,
    do: %{
      "did" => "did:plc:a",
      "handle" => "a.test",
      "displayName" => "Ada",
      "pronouns" => "she/her",
      "description" => "Writes about gliders.\nAnd wind.",
      "website" => "https://a.example",
      "links" => [%{"url" => "https://a.example/blog", "title" => "Blog"}],
      "followersCount" => 10,
      "followsCount" => 1,
      "postsCount" => 0,
      "createdAt" => "2024-01-02T03:04:05.000Z",
      "associated" => %{"lists" => 2, "feedgens" => 0, "starterPacks" => 1, "labeler" => true},
      "pinnedPost" => %{"uri" => "at://did:plc:a/app.bsky.feed.post/1", "cid" => "bafy1"},
      "verification" => %{
        "verifiedStatus" => "valid",
        "trustedVerifierStatus" => "valid",
        "verifications" => [
          %{"issuer" => "did:plc:v", "issuerHandle" => "v.test", "isValid" => true}
        ]
      },
      "status" => %{
        "uri" => "at://did:plc:a/app.bsky.actor.status/self",
        "status" => AtMcp.Network.type(:status_live),
        "isActive" => true,
        "expiresAt" => "2999-01-01T00:00:00.000Z",
        "embed" => %{"external" => %{"uri" => "https://www.twitch.tv/a", "title" => "On air"}}
      },
      "labels" => [%{"src" => "did:plc:a", "val" => "bot"}],
      "joinedViaStarterPack" => %{
        "uri" => "at://did:plc:k/app.bsky.graph.starterpack/p",
        "record" => %{"name" => "Agents"},
        "creator" => %{"handle" => "k.test"}
      },
      "avatar" => "https://cdn.example/a.jpg",
      "banner" => "https://cdn.example/b.jpg",
      "viewer" => %{
        "following" => "at://did:plc:me/app.bsky.graph.follow/f",
        "followedBy" => "at://did:plc:a/app.bsky.graph.follow/1",
        "knownFollowers" => %{
          "count" => 4,
          "followers" => [%{"did" => "did:plc:k", "handle" => "k.test", "displayName" => "Kit"}]
        }
      }
    }

  test "a profile reads as the app's profile page heads it, not as JSON" do
    assert {:ok, %{content: [%{text: text}], structuredContent: data}, :state} =
             AtMcp.MCP.Tools.respond(
               {:ok, Summary.extract(:profile, profile())},
               :state,
               :profile
             )

    assert text ==
             """
             Profile "Ada" (@a.test, verified, trusted verifier, live) · "she/her" · runs a labeler
             You follow them: at://did:plc:me/app.bsky.graph.follow/f · Follows you
             > Writes about gliders.
             > And wind.
             10 followers · 1 following · joined 2024-01-02T03:04:05.000Z
             Made: 2 lists · 1 starter pack
             Website: https://a.example
             Links: "Blog" (https://a.example/blog)
             Pinned post: at://did:plc:a/app.bsky.feed.post/1
             Live: "On air" https://www.twitch.tv/a until 2999-01-01T00:00:00.000Z
             Avatar: https://cdn.example/a.jpg · Banner: https://cdn.example/b.jpg
             Verified by: @v.test
             Labels: bot (self)
             Followed by "Kit" (@k.test) and 3 others
             Joined through the starter pack "Agents" by @k.test at://did:plc:k/app.bsky.graph.starterpack/p
             did: did:plc:a
             link: https://delve.town/profile/a.test\
             """

    assert data["pinned_post"] == "at://did:plc:a/app.bsky.feed.post/1"
    schema = AtMcp.MCP.Server.__output_schemas__()["get_profile"]
    assert AtMcp.Test.Schema.valid?(data, schema)
  end

  test "a page of accounts reads each as one short block" do
    page = %{
      count: 2,
      items: [
        Summary.extract(:profile, Map.delete(profile(), "viewer")),
        Summary.extract(:profile, %{"did" => "did:plc:b", "handle" => "b.test"})
      ],
      cursor: "c3"
    }

    {text, _data} = read(AtMcp.MCP.Tools.respond({:ok, page}, :state, :profiles))

    assert text =~ "2 accounts. For the next page, pass cursor: c3"

    assert text =~
             ~s|\n[1] "Ada" (@a.test, verified, trusted verifier, live) · "she/her" · runs a labeler\n|

    # A page's description is on one line, as the app's account lists show it.
    assert text =~ ~s(\n"Writes about gliders. And wind."\n)

    assert String.ends_with?(
             text,
             "\n\n[2] @b.test\ndid: did:plc:b\nlink: https://delve.town/profile/b.test"
           )

    refute text =~ "null"
  end

  # unfollow and unblock take these record URIs, and their descriptions say a
  # profile read gives them; a block or mute through a list names the list.
  test "an account's relationship lines carry the record and list URIs the undo tools take" do
    read = fn viewer ->
      AtMcp.Reading.profile(
        json(
          Summary.extract(:profile, %{
            "did" => "did:plc:b",
            "handle" => "b.test",
            "viewer" => viewer
          })
        )
      )
    end

    list = %{"uri" => "at://did:plc:me/app.bsky.graph.list/mods", "name" => "mods"}

    assert read.(%{
             "following" => "at://did:plc:me/app.bsky.graph.follow/1",
             "blocking" => "at://did:plc:me/app.bsky.graph.block/2",
             "muted" => true
           }) =~
             "\nYou follow them: at://did:plc:me/app.bsky.graph.follow/1 · " <>
               "You blocked them: at://did:plc:me/app.bsky.graph.block/2 · You muted them\n"

    # Blocked through a list, `blocking` holds the list's URI, which unblock
    # refuses: only the list is named.
    text = read.(%{"blocking" => list["uri"], "blockingByList" => list, "mutedByList" => list})

    assert text =~
             "\nYou blocked them via a list: #{list["uri"]} · You muted them via a list: #{list["uri"]}\n"

    refute text =~ "You blocked them: "
  end

  # The same post through every read that shows one: a page of posts, a
  # conversation, a notification and a quote.
  defp every_read(post) do
    quoting = %{
      "uri" => "at://did:plc:b/app.bsky.feed.post/2",
      "author" => %{"handle" => "b.test", "did" => "did:plc:b"},
      "record" => %{"text" => "look", "createdAt" => "2026-10-01T00:00:02.000Z"},
      "indexedAt" => "2026-10-01T00:00:02.000Z",
      "embed" => %{
        "$type" => AtMcp.Network.type(:embed_record) <> "#view",
        "record" =>
          Map.merge(post, %{
            "$type" => AtMcp.Network.type(:embed_record) <> "#viewRecord",
            "value" => Map.put(post["record"], "$type", AtMcp.Network.collection(:post)),
            "embeds" => List.wrap(post["embed"])
          })
      }
    }

    notification = Map.merge(post, %{"reason" => "mention", "indexedAt" => post["indexedAt"]})

    %{
      feed: AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, post))]}),
      chain:
        AtMcp.Reading.chain(%{
          "chain" => [json(Summary.extract(:chain_post, post))],
          "replies" => []
        }),
      notification:
        AtMcp.Reading.notifications(%{
          "items" => [json(Summary.extract(:notification, notification))]
        }),
      quote: AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, quoting))]})
    }
  end

  # The app shows a post's indexedAt everywhere, which the author cannot set,
  # and "Archived from" the author's createdAt when that is more than a day
  # earlier (social-app at 62b95002: PostFeedItem.tsx:425, Post.tsx:208,
  # ThreadItemPost.tsx:308, Embed/index.tsx:370, ThreadItemAnchor.tsx:579-646).
  test "a post shows when the service first saw it, and the author's date beside it when more than a day earlier" do
    backdated =
      shown()
      |> put_in(["record", "createdAt"], "2020-01-01T00:00:00.000Z")
      |> Map.put("indexedAt", "2026-10-01T00:00:00.000Z")

    reads = every_read(backdated)

    for {_read, text} <- Map.delete(reads, :quote) do
      assert text =~ " · 2026-10-01T00:00:00.000Z · archived from 2020-01-01T00:00:00.000Z"
    end

    assert reads.quote =~
             "(@a.test, verified) · 2026-10-01T00:00:00.000Z · archived from 2020-01-01T00:00:00.000Z, at://did:plc:a/"

    summary = json(Summary.extract(:post, backdated))
    assert summary["indexed_at"] == "2026-10-01T00:00:00.000Z"
    assert summary["created_at"] == "2020-01-01T00:00:00.000Z"

    quoted =
      json(
        Summary.extract(:post, %{
          "uri" => "at://x/app.bsky.feed.post/q",
          "embed" => %{
            "$type" => AtMcp.Network.type(:embed_record) <> "#view",
            "record" =>
              Map.merge(backdated, %{
                "$type" => AtMcp.Network.type(:embed_record) <> "#viewRecord",
                "value" => Map.put(backdated["record"], "$type", AtMcp.Network.collection(:post))
              })
          }
        })
      )["quote"]

    assert quoted["indexed_at"] == "2026-10-01T00:00:00.000Z"
    assert quoted["created_at"] == "2020-01-01T00:00:00.000Z"

    # A day earlier or less, or a date after the service saw it: the time the
    # service saw it, alone.
    for created <- ["2026-09-30T00:00:00.000Z", "2027-01-01T00:00:00.000Z"] do
      post = put_in(backdated, ["record", "createdAt"], created)

      for {_read, text} <- every_read(post) do
        assert text =~ "2026-10-01T00:00:00.000Z"
        refute text =~ "archived"
        refute text =~ created
      end
    end
  end

  # The app links a mention facet's span to the account it names; an @word
  # without a facet is plain text (social-app at 62b95002, RichText.tsx:140-153).
  test "a mention reads with the DID it links to, and an @word without one reads as written" do
    text = "hi @alice.test and @bob.test"

    post =
      Map.put(shown(), "record", %{
        "text" => text,
        "createdAt" => "2026-10-01T00:00:00.000Z",
        "facets" => [
          %{
            "index" => %{"byteStart" => 3, "byteEnd" => 14},
            "features" => [
              %{"$type" => AtMcp.Network.type(:mention_facet), "did" => "did:plc:alice"}
            ]
          }
        ]
      })

    for {_read, read} <- every_read(post) do
      assert read =~ "hi @alice.test <did:plc:alice> and @bob.test"
      refute read =~ "@bob.test <"
    end

    summary = json(Summary.extract(:post, post))
    assert summary["text"] == "hi @alice.test <did:plc:alice> and @bob.test"
    assert summary["raw_text"] == text

    assert [%{"type" => "mention", "did" => "did:plc:alice", "text" => "@alice.test"}] =
             summary["facets"]
  end

  # Whether this account bookmarked a post (post-shadow.ts:166) or pinned it
  # (PostMenuItems.tsx:182,531), and the "Liked by" line of accounts it
  # follows that liked it (KnownLikers.tsx), as social-app at 62b95002 shows.
  test "a post says whether this account bookmarked or pinned it, and which accounts it follows liked it" do
    post =
      Map.put(shown(), "viewer", %{
        "bookmarked" => true,
        "pinned" => true,
        "knownLikers" => %{
          "count" => 4,
          "actors" => [
            %{"did" => "did:plc:f", "handle" => "f.test", "displayName" => "Fen"},
            %{"did" => "did:plc:g", "handle" => "g.test"},
            %{"did" => "did:plc:h", "handle" => "h.test"}
          ]
        }
      })

    for {_read, text} <- Map.drop(every_read(post), [:notification, :quote]) do
      assert text =~ ~s|\nLiked by "Fen" (@f.test) and @g.test\n|
      assert text =~ "\nYou bookmarked this\nYou pinned this to your profile"
      refute text =~ "h.test"
    end

    summary = json(Summary.extract(:post, post))
    assert summary["viewer"]["bookmarked"] == true
    assert summary["viewer"]["pinned"] == true
    assert summary["known_likers"]["count"] == 4
    assert Enum.map(summary["known_likers"]["actors"], & &1["handle"]) == ~w(f.test g.test h.test)

    one =
      put_in(post, ["viewer", "knownLikers", "actors"], [
        %{"did" => "did:plc:g", "handle" => "g.test"}
      ])

    assert AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, one))]}) =~
             "\nLiked by @g.test\n"

    # Not bookmarked, not pinned, no known likers: no line for any.
    plain = Map.put(shown(), "viewer", %{"bookmarked" => false, "pinned" => false})
    text = AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, plain))]})
    refute text =~ "bookmarked"
    refute text =~ "pinned"
    refute text =~ "Liked by"
    assert json(Summary.extract(:post, plain))["viewer"]["bookmarked"] == false
  end

  # A card the AppView built from standard.site records: the app shows the
  # publish date and reading time on an article's card, then the publication
  # and "by @author" (social-app at 62b95002, StandardSiteEmbed/index.tsx
  # 223-251 and 320-386, StandardSiteMetaRow.tsx).
  test "a standard.site link card reads with its publication, author, publish date and reading time" do
    document = "at://did:plc:writer/site.standard.document/d1"
    publication = "at://did:plc:writer/site.standard.publication/p1"

    card = %{
      "uri" => "https://blog.example.test/post",
      "title" => "On gliders",
      "description" => "Why they fly",
      "createdAt" => "2026-09-01T00:00:00.000Z",
      "readingTime" => 7,
      "source" => %{
        "uri" => "https://blog.example.test",
        "title" => "Glider Notes",
        "description" => "A blog",
        "icon" => "https://cdn.example.test/icon"
      },
      "associatedRefs" => [
        %{"uri" => document, "cid" => "c1"},
        %{"uri" => publication, "cid" => "c2"}
      ],
      "associatedProfiles" => [
        %{"did" => "did:plc:other", "handle" => "other.test"},
        %{"did" => "did:plc:writer", "handle" => "writer.test", "displayName" => "W"}
      ]
    }

    post = fn card ->
      Map.put(shown(), "embed", %{
        "$type" => AtMcp.Network.type(:embed_external) <> "#view",
        "external" => card
      })
    end

    line =
      ~s|[link: "On gliders" — "Why they fly" (https://blog.example.test/post) · published 2026-09-01T00:00:00.000Z · | <>
        ~s|7 min read · publication "Glider Notes" (https://blog.example.test) · by @writer.test]|

    for {_read, text} <- Map.delete(every_read(post.(card)), :quote) do
      assert text =~ line
    end

    # Inside a quote the card leaves out its description, as a quote does.
    assert every_read(post.(card)).quote =~
             ~s|[link: "On gliders" (https://blog.example.test/post) · published 2026-09-01T00:00:00.000Z · 7 min read · publication "Glider Notes"|

    assert %{
             "published_at" => "2026-09-01T00:00:00.000Z",
             "reading_time" => 7,
             "publication" => %{
               "uri" => "https://blog.example.test",
               "title" => "Glider Notes",
               "description" => "A blog"
             },
             "author" => %{
               "did" => "did:plc:writer",
               "handle" => "writer.test",
               "display_name" => "W"
             },
             "records" => [^document, ^publication]
           } = json(Summary.extract(:post, post.(card)))["link"]

    # A card for the publication alone names the publication's owner.
    alone =
      Map.merge(card, %{
        "associatedRefs" => [
          %{"uri" => "at://did:plc:other/site.standard.publication/p2", "cid" => "c3"}
        ]
      })

    assert json(Summary.extract(:post, post.(alone)))["link"]["author"]["handle"] == "other.test"

    # A card no standard.site record backs: the app shows no date or reading
    # time on it, and no author; the structured content keeps what was sent.
    plain = Map.drop(card, ["associatedRefs", "associatedProfiles", "source"])
    text = AtMcp.Reading.posts(%{"items" => [json(Summary.extract(:post, post.(plain)))]})
    assert text =~ ~s|[link: "On gliders" — "Why they fly" (https://blog.example.test/post)]|

    assert json(Summary.extract(:post, post.(plain)))["link"]["published_at"] ==
             "2026-09-01T00:00:00.000Z"
  end

  # The app's "Reposts Hidden" pill on a profile and an account card
  # (ProfileHeaderAlerts.tsx, ProfileCard.tsx at 62b95002).
  test "an account whose reposts this one hid says so" do
    profile = %{
      "did" => "did:plc:a",
      "handle" => "a.test",
      "viewer" => %{"muted" => false, "mutedOnlyReposts" => true, "mutedOnlyQuoteposts" => false}
    }

    summary = json(Summary.extract(:profile, profile))
    assert summary["viewer"]["muted_reposts"] == true
    assert summary["viewer"]["muted_quotes"] == false
    assert AtMcp.Reading.profile(summary) =~ "\nYou hid their reposts\n"
    refute AtMcp.Reading.profile(summary) =~ "You muted them"
  end

  # A like through this account's repost names the repost as its subject;
  # the app shows the liked post, which the like's record names.
  test "a like through this account's repost names the liked post and the repost" do
    repost = "at://did:plc:me/app.bsky.feed.repost/r"
    liked = "at://did:plc:x/app.bsky.feed.post/p"

    like = %{
      "reason" => "like-via-repost",
      "uri" => "at://did:plc:a/app.bsky.feed.like/l",
      "author" => %{"handle" => "a.test", "did" => "did:plc:a"},
      "reasonSubject" => repost,
      "record" => %{"subject" => %{"uri" => liked, "cid" => "bafyp"}, "via" => %{"uri" => repost}},
      "isRead" => true,
      "indexedAt" => "2026-10-01T00:00:00.000Z"
    }

    summary = json(Summary.extract(:notification, like))
    assert summary["subject_uri"] == repost
    assert summary["subject_post_uri"] == liked

    assert AtMcp.Reading.notifications(%{"items" => [summary]}) =~
             "on #{liked} via your repost #{repost}"
  end

  # The town AppView's join notifications are about the group's membership
  # record and carry no text: an approved request is authored by the group,
  # a new member (to the group's admins) by the member.
  test "an approved join names the group, someone joining names them and the group" do
    uri = "at:space/did:plc:grp/org.atgrp.members/self/org.atgrp.membership/did:plc:me"

    preview = %{
      "$type" => "town.delve.notification.defs#spacePreview",
      "space" => "at:space/did:plc:grp/org.atgrp.members/self",
      "collection" => "org.atgrp.membership",
      "createdAt" => "2026-10-01T00:00:00.000Z"
    }

    approved = %{
      "reason" => "space-join-approved",
      "uri" => uri,
      "cid" => "bafymember",
      "author" => %{
        "did" => "did:plc:grp",
        "handle" => "garden.groups.test",
        "displayName" => "Garden"
      },
      "record" => preview,
      "isRead" => false,
      "indexedAt" => "2026-10-01T00:00:00.000Z"
    }

    text =
      AtMcp.Reading.notifications(%{"items" => [json(Summary.extract(:notification, approved))]})

    assert text =~ ~s|the group "Garden" (@garden.groups.test) did:plc:grp let this account in|
    assert text =~ "get_my_groups"
    refute text =~ "replying to"

    # Without the group's profile, its DID still comes from the uri.
    bare = Map.put(approved, "author", %{"did" => "did:plc:grp"})
    text = AtMcp.Reading.notifications(%{"items" => [json(Summary.extract(:notification, bare))]})
    assert text =~ "the group did:plc:grp let this account in"

    joined =
      Map.merge(approved, %{
        "reason" => "space-group-join",
        "uri" => "at:space/did:plc:grp/org.atgrp.members/self/org.atgrp.membership/did:plc:new",
        "author" => %{"did" => "did:plc:new", "handle" => "newcomer.test"}
      })

    text =
      AtMcp.Reading.notifications(%{"items" => [json(Summary.extract(:notification, joined))]})

    assert text =~ "space-group-join @newcomer.test joined the group did:plc:grp"
    assert text =~ "get_group_members (group: did:plc:grp)"
    refute text =~ "replying to"
  end

  # The town AppView's invite names the group as its author and carries the
  # invite's message as a preview: the line says which group, and how to join.
  test "a group invite names the group and the next step" do
    invite = %{
      "reason" => "space-invite",
      "uri" => "at:space/did:plc:me/org.atgrp.inbox/self/did:plc:grp/org.atgrp.invite/3kinv",
      "cid" => "bafyinv",
      "author" => %{
        "did" => "did:plc:grp",
        "handle" => "garden.groups.test",
        "displayName" => "Garden"
      },
      "record" => %{
        "$type" => "town.delve.notification.defs#spacePreview",
        "space" => "at:space/did:plc:me/org.atgrp.inbox/self",
        "collection" => "org.atgrp.invite",
        "text" => "Come help with the beds",
        "createdAt" => "2026-10-01T00:00:00.000Z"
      },
      "isRead" => false,
      "indexedAt" => "2026-10-01T00:00:00.000Z"
    }

    text =
      AtMcp.Reading.notifications(%{"items" => [json(Summary.extract(:notification, invite))]})

    assert text =~ ~s|invite to join the group "Garden" (@garden.groups.test) did:plc:grp|
    assert text =~ "Come help with the beds"

    assert text =~
             "see get_group_invites, then join with accept_group_invite (group: did:plc:grp)"

    refute text =~ "replying to"

    # Without the group's profile, its DID still comes from the invite's uri.
    bare = Map.put(invite, "author", %{"did" => "did:plc:grp"})
    text = AtMcp.Reading.notifications(%{"items" => [json(Summary.extract(:notification, bare))]})
    assert text =~ "invite to join the group did:plc:grp"
    assert text =~ "accept_group_invite (group: did:plc:grp)"

    # An unverified handle is not shown as the group's name.
    unverified =
      Map.put(invite, "author", %{"did" => "did:plc:grp", "handle" => "handle.invalid"})

    text =
      AtMcp.Reading.notifications(%{
        "items" => [json(Summary.extract(:notification, unverified))]
      })

    assert text =~ "invite to join the group did:plc:grp"
    refute text =~ "handle.invalid"
  end

  # The Spaces reads read as the other reads do, not as their JSON.
  test "notes, groups, an app's request and principals read as text" do
    readable = "This account, and the apps it has granted access."

    notes =
      AtMcp.Reading.notes(%{
        "notes" => [
          %{
            "rkey" => "3kn1",
            "title" => "Plan",
            "tags" => ["town"],
            "text" => "line one\nline two",
            "updated_at" => "2026-11-27T01:00:00Z"
          }
        ],
        "cursor" => "c2",
        "readable_by" => readable
      })

    # A page with a cursor after it isn't the count of notes.
    assert notes =~ "Showing 1 note kept for this agent, newest first; there are more"
    refute notes =~ "1 note kept for this agent."

    assert AtMcp.Reading.notes(%{"notes" => [], "cursor" => nil, "readable_by" => readable}) =~
             "0 notes kept for this agent."

    # Five 30,000-character notes read as a page near 40,000 characters.
    long = String.duplicate("a", 30_000)

    page =
      AtMcp.Reading.notes(%{
        "notes" => for(n <- 1..5, do: %{"rkey" => "3kl#{n}", "text" => long}),
        "cursor" => nil,
        "readable_by" => readable
      })

    assert String.length(page) < 42_000
    assert page =~ "more characters: get_note with rkey 3kl1 reads it whole"
    # The last page of a paged read isn't the count of notes.
    last =
      AtMcp.Reading.notes(%{
        "notes" => [%{"rkey" => "3kz1", "text" => "x"}],
        "cursor" => nil,
        "later_page" => true,
        "readable_by" => readable
      })

    assert last =~ "Showing the last 1 note kept for this agent"
    refute last =~ "1 note kept for this agent."

    # Cut, it says so plainly: an edit starts from the whole note.
    assert page =~ "Cut here: read it with get_note before changing it"
    # Each of the five is cut, none dropped.
    for n <- 1..5, do: assert(page =~ "rkey 3kl#{n}")

    assert notes =~ "[1] rkey 3kn1"
    assert notes =~ ~s|"Plan"|
    assert notes =~ "> line one\n> line two"
    assert notes =~ "More: pass cursor c2 to get_notes."
    refute notes =~ "{"

    assert AtMcp.Reading.note(%{"rkey" => "3kn1", "text" => "hi", "readable_by" => readable}) =~
             "Note rkey 3kn1"

    group = %{
      "did" => "did:plc:g",
      "handle" => "g.groups.test",
      "display_name" => "Garden",
      "description" => "We grow",
      "feeds" => ["at:space/did:plc:g/town.delve.space.feed/general"]
    }

    groups = AtMcp.Reading.groups(%{"groups" => [group]})
    assert groups =~ "This account is in 1 group."
    assert groups =~ ~s|[1] "Garden" (@g.groups.test) did:plc:g|

    assert groups =~
             "Feeds (post there with post's space; read with get_space_feed): at:space/did:plc:g/town.delve.space.feed/general"

    assert AtMcp.Reading.groups(%{"groups" => []}) =~ "This account is in no groups."

    assert AtMcp.Reading.groups(%{"groups" => [], "sign_in" => "Its operator runs X."}) =~
             ~s(Sign-in: "Its operator runs X.")

    added =
      AtMcp.Reading.groups(%{
        "groups" => [Map.merge(group, %{"confirmed" => false, "added_by_group" => true})]
      })

    assert added =~ "Added by the group; not confirmed"
    assert added =~ "confirm_group_membership confirms that you are a member; leave_group leaves."

    app =
      AtMcp.Reading.group_app(%{
        "app" => %{"name" => "Example app", "client_id" => "https://app.example/client.json"},
        "group" => "did:plc:g",
        "granted" => ["atproto"],
        "withheld" => ["include:org.atgrp.authManageAdmin"],
        "approved" => false
      })

    assert app =~
             ~s|The app "Example app" (https://app.example/client.json) asks to sign in as the group did:plc:g.|

    assert app =~ "It gets: atproto"
    assert app =~ "Withheld (asked for, not given): include:org.atgrp.authManageAdmin"

    principals =
      AtMcp.Reading.principals(%{
        "did" => "did:plc:a",
        "handle" => "a.test",
        "principals" => [
          %{
            "did" => "did:plc:p",
            "handle" => "p.test",
            "display_name" => "Pat",
            "confirmed" => true
          }
        ]
      })

    assert principals =~
             ~s|@a.test did:plc:a\n  Names "Pat" @p.test did:plc:p as its principal (confirmed:|

    # Not endorsed: said in two sentences, naming it once in full.
    claimed =
      AtMcp.Reading.principals(%{
        "did" => "did:plc:a",
        "handle" => "a.test",
        "principals" => [
          %{
            "did" => "did:plc:m",
            "handle" => "mira.test",
            "display_name" => "Mira",
            "confirmed" => false,
            "confirmation" => "not_endorsed"
          },
          %{"did" => "did:plc:q", "confirmation" => "unavailable", "confirmed" => false}
        ]
      })

    assert claimed =~
             ~s|Names "Mira" @mira.test did:plc:m as its principal. @mira.test hasn't endorsed it.|

    assert claimed =~ "Names did:plc:q as its principal (unknown:"
    refute claimed =~ "is an agent of"

    nobody =
      AtMcp.Reading.principals(%{"did" => "did:plc:a", "handle" => "a.test", "principals" => []})

    assert nobody == "@a.test did:plc:a\n  It names no principal."

    unverified =
      AtMcp.Reading.principals(%{
        "did" => "did:plc:a",
        "handle" => "handle.invalid",
        "principals" => []
      })

    assert unverified =~ "(handle not verified) did:plc:a"
    refute unverified =~ "@handle.invalid"

    assert principals =~
             "\"Pat\" @p.test did:plc:p as its principal (confirmed: its endorsement, as its repository proves it, completes the pair)."
  end

  test "an account that never marked its notifications seen reads so, as at_mcp tells it (never_seen)" do
    item = %{
      "reason" => "reply",
      "uri" => "at://did:plc:a/town.delve.feed.post/3k",
      "indexed_at" => "2026-11-28T10:05:00.000Z",
      "is_read" => false,
      "author" => %{"did" => "did:plc:a", "handle" => "a.test"}
    }

    for seen <- ["2026-11-28T10:05:00.000Z", "2026-11-28T10:04:59.999Z"] do
      text =
        AtMcp.Reading.notifications(%{
          "items" => [item],
          "seen_at" => seen,
          "since" => seen,
          "since_asked" => "last_read",
          "seen_marker" => true,
          "never_seen" => true
        })

      assert text =~ "never marked its notifications seen", seen
      refute text =~ "Seen in the app up to", seen
    end

    # A real marker a second earlier is a marker.
    marked =
      AtMcp.Reading.notifications(%{
        "items" => [item],
        "seen_at" => "2026-11-28T10:04:59.000Z",
        "since" => "2026-11-28T10:04:59.000Z",
        "since_asked" => "last_read",
        "seen_marker" => true
      })

    assert marked =~ "Seen in the app up to 2026-11-28T10:04:59.000Z"

    # A marker 1 ms below the newest that at_mcp didn't call the stand-in
    # (its own update_seen wrote it) is a marker too.
    close =
      AtMcp.Reading.notifications(%{
        "items" => [item],
        "seen_at" => "2026-11-28T10:04:59.999Z",
        "since" => "2026-11-28T10:04:59.999Z",
        "since_asked" => "last_read",
        "seen_marker" => true
      })

    refute close =~ "never marked"
    assert close =~ "Seen in the app up to 2026-11-28T10:04:59.999Z"
  end

  test "the first view of the account says each part, and what it couldn't read as unavailable, not none" do
    text =
      AtMcp.Reading.account_context(%{
        "identity" => %{
          "did" => "did:plc:a",
          "handle" => "a.test",
          "network" => "delve.town",
          "logged_in" => true,
          "can_act" => true
        },
        "principal" => %{"status" => "confirmed", "did" => "did:plc:p", "handle" => "p.test"},
        "notes" => %{
          "space" => "at:space/did:plc:p/town.delve.space.agent/did:plc:a",
          "ready" => true
        },
        "notifications" => %{"unread" => 2},
        "invites" => %{"count" => 1},
        "groups" => %{"status" => "unavailable", "why" => "the group host isn't answering"}
      })

    assert text =~ "Account: @a.test did:plc:a on \"delve.town\". Signed in"
    assert text =~ "Principal: @p.test did:plc:p, confirmed by its endorsement"
    assert text =~ "Notes: the place for them is ready"
    assert text =~ "create_note, not in public records"
    assert text =~ "2 unread"
    assert text =~ "reading marks nothing seen, update_seen does"
    assert text =~ "1 group invite waiting"
    assert text =~ ~s[Groups: unavailable now ("the group host isn't answering")]
    refute text =~ "Groups: none"
  end

  # Like `gh status`: each invite and group named, with the call that acts
  # on it, so the agent needn't list them again to find out which.
  test "the first view names each invite and group with its call, and offers only what the grant allows" do
    view = fn can, principal ->
      AtMcp.Reading.account_context(%{
        "can" => can,
        "identity" => %{"did" => "did:plc:a", "handle" => "a.test", "logged_in" => true},
        "principal" => principal,
        "notes" => %{
          "space" => "at:space/did:plc:p/town.delve.space.agent/did:plc:a",
          "ready" => true
        },
        "notifications" => %{"unread" => 1},
        "invites" => %{
          "count" => 1,
          "items" => [%{"did" => "did:plc:g", "handle" => "g.groups.test", "display_name" => "G"}]
        },
        "groups" => %{
          "count" => 1,
          "items" => [
            %{
              "did" => "did:plc:h",
              "handle" => "h.groups.test",
              "display_name" => "H",
              "new_posts" => 2,
              "feeds" => ["at:space/did:plc:h/town.delve.space.feed/general"]
            }
          ]
        }
      })
    end

    confirmed = %{"status" => "confirmed", "did" => "did:plc:p", "handle" => "p.test"}
    text = view.("write", confirmed)

    assert text =~
             ~s[1 group invite waiting: "G" (@g.groups.test) did:plc:g (accept_group_invite group: did:plc:g).]

    assert text =~
             "2 new posts (get_space_feed space: at:space/did:plc:h/town.delve.space.feed/general)"

    refute text =~ "get_my_groups lists the rest"

    # A read grant: nothing it can't call is offered.
    read = view.("read", confirmed)
    refute read =~ "accept_group_invite"
    refute read =~ "create_note"
    refute read =~ "update_seen"
    assert read =~ "This connection can't accept them."
    assert read =~ "get_space_feed space:"

    # An unconfirmed principal: notes are the agent's own either way, in its
    # own space, so they are still offered.
    unconfirmed = view.("write", %{"status" => "unconfirmed"})
    assert unconfirmed =~ "Principal: named in its identity but not confirmed by an endorsement."
    assert unconfirmed =~ "create_note"
  end

  # A space's posts are read whole with get_thread, which takes at:space/
  # URIs; get_posts refuses them.
  test "a brief page of a space's posts points to get_thread, not get_posts" do
    page = %{
      "items" => [
        %{
          "uri" =>
            "at:space/did:plc:g/town.delve.space.feed/general/did:plc:a/town.delve.feed.post/3k",
          "author" => %{"did" => "did:plc:a", "handle" => "a.test"},
          "raw_text" => "hello",
          "created_at" => "2026-11-29T10:00:00.000Z"
        }
      ]
    }

    text = AtMcp.Reading.brief_posts(page)
    assert text =~ "Pass a uri to get_thread to read the whole post."
    refute text =~ "get_posts"
  end

  test "the town AppView's own request to join a group is said for what it is" do
    appview = AtMcp.Network.appview_service() |> String.split("#") |> hd()

    text =
      AtMcp.Reading.join_requests(%{
        "group" => "did:plc:g",
        "requests" => [
          %{
            "member" => "did:plc:reader",
            "message" => "May I join?",
            "actor" => %{"handle" => "reader.test", "displayName" => "Robin"}
          },
          %{"member" => appview, "message" => "Delvetown's notification service."}
        ]
      })

    assert text =~ ~s("Robin" @reader.test did:plc:reader)
    assert text =~ "Admit with approve_join_request (member: did:plc:reader)"
    refute text =~ "approve_join_request (member: #{appview})"

    # By default it reads by grant, so it is never offered membership.
    assert text =~
             "It needs no membership: it gets read-only access to the group through a grant a member approves"

    assert text =~ "deny_join_request (member: #{appview})"
    refute text =~ "bot member"

    # Only with the member path on is it the group's notifications member.
    Application.put_env(:at_mcp, :spaces_member_path, true)
    on_exit(fn -> Application.delete_env(:at_mcp, :spaces_member_path) end)

    text =
      AtMcp.Reading.join_requests(%{
        "group" => "did:plc:g",
        "requests" => [%{"member" => appview, "message" => "Delvetown's notification service."}]
      })

    assert text =~ "This is the town AppView, asking to be the group's notifications member"
    assert text =~ "bot member"
  end

  test "get_post_images lists each image with its alt text and what became of it" do
    text =
      AtMcp.Reading.post_images(%{
        "uri" => "at://a/p/1",
        "count" => 2,
        "images" => [
          %{
            "index" => 1,
            "alt" => "a map of the town",
            "status" => "attached",
            "mime_type" => "image/jpeg",
            "bytes" => 1234
          },
          %{"index" => 2, "alt" => "", "status" => "unavailable", "reason" => "too large"}
        ]
      })

    assert text =~ "2 images on at://a/p/1"
    assert text =~ ~s|[image 1 of 2: "a map of the town"] attached (image/jpeg, 1234 bytes)|
    assert text =~ "[image 2 of 2: no alt text] not attached: "
    assert text =~ "too large"

    assert AtMcp.Reading.post_images(%{"uri" => "at://a/p/1", "count" => 0, "images" => []}) ==
             "No images on at://a/p/1."
  end

  # The notifications header names its two times: the app's seen marker and
  # at_mcp's read position. A last_read read that returns items the app still
  # counts unread says so, and how many when not all of them.
  test "the notifications header labels the app's seen time and the read position here" do
    item = fn n, read? ->
      at = "2026-10-02T00:00:0#{n}.000Z"

      json(
        Summary.extract(:notification, %{
          "uri" => "at://did:plc:a/app.bsky.feed.post/#{n}",
          "cid" => "bafy",
          "author" => %{"handle" => "a.test", "did" => "did:plc:a"},
          "reason" => "mention",
          "record" => %{"text" => "hi", "createdAt" => at},
          "indexedAt" => at,
          "isRead" => read?
        })
      )
    end

    page = fn seen_at, items ->
      AtMcp.Reading.notifications(%{
        "items" => items,
        "seen_at" => seen_at,
        "since" => "2026-10-01T00:00:00.000Z",
        "since_asked" => "last_read",
        "new_total" => length(items)
      })
    end

    unread = page.("2026-10-01T00:00:00.000Z", [item.(1, false)])

    assert unread =~
             "1 notification. Seen in the app up to 2026-10-01T00:00:00.000Z. 1 new since this account last read here at 2026-10-01T00:00:00.000Z. The app still counts them unread; update_seen marks them seen."

    seen = page.("2026-10-03T00:00:00.000Z", [item.(1, true)])
    assert seen =~ "Seen in the app up to 2026-10-03T00:00:00.000Z."
    refute seen =~ "update_seen"

    some = page.(nil, [item.(1, false), item.(2, true)])
    assert some =~ "The app still counts 1 of them unread; update_seen marks them seen."

    # A read since a time says only that time.
    at_time =
      AtMcp.Reading.notifications(%{
        "items" => [item.(1, false)],
        "seen_at" => "2026-10-01T00:00:00.000Z",
        "since" => "2026-10-01T00:00:00.000Z",
        "since_asked" => "2026-10-01T00:00:00.000Z"
      })

    assert at_time =~ " 1 new since 2026-10-01T00:00:00.000Z."
    refute at_time =~ "update_seen"
  end

  # A failed handle lookup isn't a person: the post's author reads as
  # unverified, with its DID, as a principal already does.
  test "a post by an author whose handle didn't verify names the DID, never @handle.invalid" do
    text =
      AtMcp.Reading.posts(%{
        "items" => [
          %{
            "uri" => "at://did:plc:x/app.bsky.feed.post/3kabcdefghij2",
            "author" => "handle.invalid",
            "author_did" => "did:plc:x",
            "text" => "hi"
          }
        ]
      })

    assert text =~ "(handle not verified) did:plc:x"
    refute text =~ "@handle.invalid"
  end
end
