defmodule AtMcp.NotificationsTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @now DateTime.to_unix(~U[2026-09-13 18:00:00Z], :microsecond)
  @did "did:plc:paged"

  defmodule Backend do
    def login(_), do: {:ok, %{did: "did:plc:paged"}}

    def list_notifications(_, opts) do
      Agent.get(__MODULE__, fn %{pages: pages, owner: owner} ->
        send(owner, {:page, opts[:cursor]})
        Map.fetch!(pages, opts[:cursor])
      end)
    end

    # Whether the AppView serves the groups' levels (L40), as a test sets it.
    def spaces(_, :levels_state, []),
      do: Agent.get(__MODULE__, &Map.get(&1, :levels, :served))

    # How each group post's notification may show (`AtMcp.Spaces.taken_down/2`):
    # visible, unless a test says otherwise.
    def spaces(_, :taken_down, [asked]) do
      Agent.get(__MODULE__, fn %{owner: owner} ->
        send(owner, {:checked, Enum.map(asked, &elem(&1, 0))})
      end)

      {:ok,
       Map.new(asked, fn {uri, _cid} = key ->
         {key, Application.get_env(:at_mcp, :mock_taken_down, %{})[uri] || :visible}
       end)}
    end

    def update_seen(_, datetime) do
      Agent.get(__MODULE__, fn %{owner: owner} -> send(owner, {:seen, datetime}) end)
      {:ok, %{ok: true}}
    end
  end

  setup %{tmp_dir: dir} do
    owner = self()

    start_supervised!(%{
      id: Backend,
      start:
        {Agent, :start_link, [fn -> %{owner: owner, pages: %{}, now: @now} end, [name: Backend]]}
    })

    effects = start_supervised!({AtMcp.Effects, backend: Backend})
    assert {:ok, _} = AtMcp.Effects.login(effects)
    store = start_supervised!({AtMcp.Inbound.Store, name: nil, state_dir: dir})
    AtMcp.Deliver.clear_callback()
    AtMcp.Deliver.clear_callback(:all)
    AtMcp.Deliver.clear_callback(@did)
    on_exit(fn -> AtMcp.Deliver.clear_callback(@did) end)
    %{effects: effects, store: store, dir: dir}
  end

  test "collects read notifications with subject context without marking the account seen", ctx do
    notification = item("reply", -10)
    pages(%{nil => page([notification])})
    parent = self()

    AtMcp.Deliver.set_callback(@did, fn event ->
      send(parent, {:delivered, event})
      :ok
    end)

    assert {:ok, _} = AtMcp.Listen.subscribe({:did, @did})
    poller = poller(ctx)
    send(poller, :poll)

    assert_receive {:delivered, event}, 2_000
    assert event.matched_did == @did
    assert event.source == :notifications
    assert event.reply_parent_uri == notification.reply_parent_uri
    assert event.subject_uri == notification.subject_uri
    assert event.indexed_at == notification.indexed_at
    assert_receive {:at_mcp_listen, ^event}
    refute_receive {:seen, _}

    send(poller, :poll)
    assert_receive {:page, nil}
    :sys.get_state(poller)
    refute_receive {:delivered, _}
  end

  test "the town AppView's Spaces activity is delivered, with its at:space/ thread", ctx do
    space = "at:space/did:plc:group/town.delve.space.feed/general"

    reply =
      Map.merge(item("space reply", -20), %{
        reason: "space-reply",
        uri: "#{space}/did:plc:author/town.delve.feed.post/3kreply",
        author_viewer: %{},
        reply_parent_uri: "#{space}/did:plc:paged/town.delve.feed.post/3kparent",
        subject_uri: "#{space}/did:plc:paged/town.delve.feed.post/3kparent"
      })

    invite =
      Map.merge(item("invite", -10), %{
        reason: "space-invite",
        uri: "at:space/did:plc:paged/org.atgrp.inbox/self/did:plc:group/org.atgrp.invite/3kinv",
        reply_parent_uri: nil,
        subject_uri: nil
      })

    pages(%{nil => page([invite, reply])})
    parent = self()

    AtMcp.Deliver.set_callback(@did, fn event ->
      send(parent, {:delivered, event})
      :ok
    end)

    send(poller(ctx), :poll)

    assert_receive {:delivered, %{reason: "space-reply"} = delivered}, 2_000
    assert delivered.thread_parent_uri == reply.reply_parent_uri
    assert delivered.thread_root_uri == reply.reply_parent_uri

    assert_receive {:delivered, %{reason: "space-invite"} = delivered}, 2_000
    refute Map.has_key?(delivered, :thread_root_uri)

    for reason <-
          ~w(space-mention space-reply space-post space-invite space-join-approved space-group-join),
        do: assert(reason in AtMcp.Notifications.reasons())
  end

  # The town's join notifications go out like any other; only an approved
  # join asks something of the agent.
  test "the town's join notifications are delivered, and only an approved join wakes", ctx do
    members = "at:space/did:plc:group/org.atgrp.members/self/org.atgrp.membership"

    approved =
      Map.merge(item("approved", -20), %{
        reason: "space-join-approved",
        uri: "#{members}/#{@did}",
        reply_parent_uri: nil,
        subject_uri: nil
      })

    joined =
      Map.merge(item("joined", -10), %{
        reason: "space-group-join",
        uri: "#{members}/did:plc:newcomer",
        reply_parent_uri: nil,
        subject_uri: nil
      })

    pages(%{nil => page([joined, approved])})
    parent = self()

    AtMcp.Deliver.set_callback(@did, fn event ->
      send(parent, {:delivered, event})
      :ok
    end)

    send(poller(ctx), :poll)

    assert_receive {:delivered, %{reason: "space-join-approved"} = approved_event}, 2_000
    assert_receive {:delivered, %{reason: "space-group-join"} = joined_event}, 2_000
    assert AtMcp.Wake.wakes?(approved_event)
    refute AtMcp.Wake.wakes?(joined_event)
  end

  # A group post's notification shown without its URI (the group took the
  # post down, or it couldn't be checked) wakes no one, and the sweep moves
  # past it rather than stopping at it.
  test "a group post shown without its URI wakes no one and doesn't stop the sweep", ctx do
    space = "at:space/did:plc:group/town.delve.space.feed/general"
    taken = "#{space}/did:plc:author/town.delve.feed.post/3ktaken"
    Application.put_env(:at_mcp, :mock_taken_down, %{taken => {:removed, "G"}})
    on_exit(fn -> Application.delete_env(:at_mcp, :mock_taken_down) end)

    removed = Map.merge(item("removed", -20), %{reason: "space-post", uri: taken})
    later = item("later", -10)
    pages(%{nil => page([later, removed])})
    parent = self()

    AtMcp.Deliver.set_callback(@did, fn event ->
      send(parent, {:delivered, event})
      :ok
    end)

    send(poller(ctx), :poll)
    assert_receive {:delivered, %{text: "later"}}, 2_000
    refute_receive {:delivered, %{reason: "space-post"}}, 300
  end

  # One that couldn't be checked (its group's spaces unreadable for now)
  # isn't lost: the watermark holds at it and the next sweeps read it again;
  # after an hour it wakes the host without its content, so the host knows
  # something waits.
  test "a group post that couldn't be checked holds the sweep, then wakes the host without its content",
       ctx do
    space = "at:space/did:plc:group/town.delve.space.feed/general"
    unchecked = "#{space}/did:plc:author/town.delve.feed.post/3kunk"
    Application.put_env(:at_mcp, :mock_taken_down, %{unchecked => {:unknown, "unreadable"}})
    on_exit(fn -> Application.delete_env(:at_mcp, :mock_taken_down) end)

    row =
      Map.merge(item("secret unchecked", -20), %{
        reason: "space-mention",
        uri: unchecked,
        author_viewer: %{}
      })

    later = item("later", -10)
    pages(%{nil => page([later, row])})
    parent = self()

    AtMcp.Deliver.set_callback(@did, fn event ->
      send(parent, {:delivered, event})
      :ok
    end)

    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:delivered, %{text: "later"}}, 2_000
    refute_receive {:delivered, %{reason: "space-mention"}}, 300
    # Held: the poller reads back to it on each sweep.
    assert map_size(:sys.get_state(poller).held) == 1

    # Ten minutes on, past the sweep's usual overlap: still read, still held.
    Agent.update(Backend, &%{&1 | now: @now + 600_000_000})
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    refute_receive {:delivered, %{reason: "space-mention"}}, 300
    assert map_size(:sys.get_state(poller).held) == 1

    # An hour on, still unchecked: delivered without its content.
    Agent.update(Backend, &%{&1 | now: @now + 3_700_000_000})
    send(poller, :poll)
    assert_receive {:delivered, %{reason: "space-mention"} = woke}, 2_000
    assert woke.withheld == "unknown"
    assert is_binary(woke.ref) and is_binary(woke.note)
    refute Map.has_key?(woke, :uri)
    refute inspect(woke) =~ "secret"
  end

  # A held notification survives a restart: the hold is committed with the
  # checkpoint, and is what carries the restarted poller back to it once
  # the watermark has moved on past the sweep's usual overlap.
  test "a held group post survives restarts, carried by its saved hold past the overlap", ctx do
    space = "at:space/did:plc:group/town.delve.space.feed/general"
    unchecked = "#{space}/did:plc:author/town.delve.feed.post/3kunk"
    Application.put_env(:at_mcp, :mock_taken_down, %{unchecked => {:unknown, "unreadable"}})
    on_exit(fn -> Application.delete_env(:at_mcp, :mock_taken_down) end)

    row =
      Map.merge(item("secret unchecked", -20), %{
        reason: "space-mention",
        uri: unchecked,
        author_viewer: %{}
      })

    parent = self()

    deliver = fn ->
      AtMcp.Deliver.set_callback(@did, fn event ->
        send(parent, {:delivered, event})
        :ok
      end)
    end

    restart = fn store ->
      stop_supervised!(AtMcp.Notifications)
      stop_supervised!(AtMcp.Inbound.Store)
      _ = store
      store = start_supervised!({AtMcp.Inbound.Store, name: nil, state_dir: ctx.dir})
      {store, poller(%{ctx | store: store})}
    end

    held = fn store -> map_size(AtMcp.Inbound.Store.notification_holds(store, @did)) end

    # A sweep run to its end: its pages one after another, then nothing left.
    sweep = fn poller ->
      send(poller, :poll)

      Stream.repeatedly(fn -> :sys.get_state(poller) end)
      |> Enum.find(&is_nil(&1.sweep))
    end

    flush = fn ->
      Stream.repeatedly(fn -> receive do: (m -> m), after: (0 -> nil) end) |> Enum.find(&is_nil/1)
    end

    # The first sweep: the row is held.
    pages(%{nil => page([item("later", -10), row])})
    deliver.()
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:delivered, %{text: "later"}}, 2_000
    :sys.get_state(poller)
    assert held.(ctx.store) == 1

    # Restarted, ten minutes on: a newer notification moves the watermark
    # to nine minutes past, so the usual overlap no longer reaches the row.
    {store, poller} = restart.(ctx.store)
    Agent.update(Backend, &%{&1 | now: @now + 600_000_000})

    pages(%{
      nil => page([item("newer", 540)], "older"),
      "older" => page([item("later", -10), row])
    })

    sweep.(poller)
    assert_receive {:delivered, %{text: "newer"}}, 2_000
    assert AtMcp.Inbound.Store.notification_checkpoint(store, @did) >= @now + 540_000_000
    assert held.(store) == 1

    # Restarted again, twenty minutes on: only the saved hold carries the
    # sweep back to the row; it is read again and still held.
    {store, poller} = restart.(store)
    flush.()
    Agent.update(Backend, &%{&1 | now: @now + 1_200_000_000})
    sweep.(poller)
    assert_received {:page, "older"}
    assert held.(store) == 1
    refute_received {:delivered, %{reason: "space-mention"}}

    # An hour on: it wakes the host, without its content, and is let go.
    Agent.update(Backend, &%{&1 | now: @now + 3_700_000_000})
    sweep.(poller)
    assert_receive {:delivered, %{reason: "space-mention"} = woke}, 2_000
    refute inspect(woke) =~ "secret"
    :sys.get_state(poller)
    assert held.(store) == 0
  end

  # A shown group post's notification names a parent by someone this
  # account mutes by its reference, in the wake as in the read.
  test "a woken group reply names a muted author's parent and a blocked author's root by reference",
       ctx do
    space = "at:space/did:plc:group/town.delve.space.feed/general"
    parent_post = "#{space}/did:plc:muted/town.delve.feed.post/3kparent"
    root_post = "#{space}/did:plc:blocked/town.delve.feed.post/3kroot"

    Application.put_env(:at_mcp, :mock_taken_down, %{
      parent_post => {:collapsed, "muted"},
      root_post => {:collapsed, "blocked"}
    })

    on_exit(fn -> Application.delete_env(:at_mcp, :mock_taken_down) end)

    reply =
      Map.merge(item("a reply", -20), %{
        reason: "space-reply",
        uri: "#{space}/did:plc:author/town.delve.feed.post/3kreply",
        reply_parent_uri: parent_post,
        reply_root_uri: root_post,
        subject_uri: parent_post,
        author_viewer: %{}
      })

    pages(%{nil => page([reply])})
    parent = self()

    AtMcp.Deliver.set_callback(@did, fn event ->
      send(parent, {:delivered, event})
      :ok
    end)

    send(poller(ctx), :poll)
    assert_receive {:delivered, %{reason: "space-reply"} = woke}, 2_000
    assert woke.reply_parent_uri == AtMcp.Spaces.hidden_ref(parent_post)
    # Its root, by someone this account blocks: by reference too.
    assert woke.reply_root_uri == AtMcp.Spaces.hidden_ref(root_post)
    refute inspect(woke) =~ ~r/did:plc:(muted|blocked)/
  end

  test "first collection takes a recent window rather than waking the entire unread inbox", ctx do
    recent = Map.put(item("recent", -30), :is_read, false)
    ancient = Map.put(item("ancient", -86_400), :is_read, false)
    pages(%{nil => page([recent, ancient])})
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 1
    refute_receive {:seen, _}
  end

  test "continues through read pages to private watermark and stops before unrelated history",
       ctx do
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(ctx.store, @did, @now - 600_000_000)

    pages(%{
      nil => page([item("first", -10)], "older"),
      "older" => page([item("second", -700)], "old"),
      "old" => page([item("ancient", -1000)], "must-not-fetch")
    })

    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, "old"}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 2
    assert AtMcp.Inbound.Store.notification_checkpoint(ctx.store, @did) == @now - 10_000_000
    refute_receive {:page, "must-not-fetch"}
    refute_receive {:seen, _}
  end

  # Pages run newest first, so the page after one that reaches back past the
  # window (the watermark less the overlap) holds only what the sweep drops.
  test "stops paging once a page reaches back past the window", ctx do
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(ctx.store, @did, @now - 600_000_000)

    pages(%{
      nil => page([item("new", -10), item("before", -1000)], "older"),
      "older" => page([item("ancient", -2000)], "must-not-fetch")
    })

    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 1
    refute_receive {:page, "older"}, 300
  end

  # A page out of order (the town AppView merges Spaces activity in) says
  # nothing about the next page: it goes on until a page is wholly older.
  test "a page out of order doesn't end the sweep unless all of it is before the window",
       ctx do
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(ctx.store, @did, @now - 600_000_000)

    pages(%{
      nil =>
        page(
          [
            item("new", -10),
            item("before", -1000),
            item("merged", -20),
            item("older-merged", -1100)
          ],
          "older"
        ),
      "older" => page([item("ancient", -2000), item("late-merged", -30)], "oldest"),
      "oldest" => page([item("old", -3000)], "must-not-fetch")
    })

    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, "older"}, 2_000
    assert_receive {:page, "oldest"}, 2_000
    :sys.get_state(poller)
    # new, merged and late-merged: the one on the second page isn't skipped.
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 3
    refute_receive {:page, "must-not-fetch"}, 300
  end

  # A group post the sweep drops (indexed before its window) isn't checked:
  # checking reads its group's feed and members space whole, every sweep.
  test "a group post before the sweep's window isn't checked", ctx do
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(ctx.store, @did, @now - 600_000_000)
    space = "at:space/did:plc:group/town.delve.space.feed/general"

    post = fn id, s ->
      Map.merge(item(id, s), %{
        reason: "space-post",
        author_viewer: %{},
        uri: "#{space}/did:plc:author/town.delve.feed.post/#{id}"
      })
    end

    recent = post.("3krecent", -10)
    old = post.("3kold", -1000)
    pages(%{nil => page([recent, old])})
    parent = self()
    AtMcp.Deliver.set_callback(@did, fn event -> send(parent, {:delivered, event}) end)

    send(poller(ctx), :poll)
    recent_uri = recent.uri
    assert_receive {:checked, [^recent_uri]}, 2_000
    assert_receive {:delivered, %{uri: ^recent_uri}}, 2_000
    refute_receive {:checked, _}, 300
    refute_receive {:delivered, _}, 300
  end

  test "get_notifications still checks every group post on its page", ctx do
    space = "at:space/did:plc:group/town.delve.space.feed/general"

    old =
      Map.merge(item("3kold", -100_000), %{
        reason: "space-post",
        author_viewer: %{},
        uri: "#{space}/did:plc:author/town.delve.feed.post/3kold"
      })

    pages(%{nil => page([old])})

    assert {:ok, %{items: [%{uri: uri}]}} =
             AtMcp.Effects.list_notifications(ctx.effects, limit: 50)

    assert uri == old.uri
    assert_receive {:checked, [^uri]}
  end

  # listNotifications pages newest first. A sweep is accepted as a whole, oldest
  # first, so a consumer sees a post before the reply that answers it.
  test "a sweep's notifications are delivered oldest first across its pages", ctx do
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(ctx.store, @did, @now - 600_000_000)

    pages(%{
      nil => page([item("newest", -10), item("newer", -20)], "older"),
      "older" => page([item("older", -300), item("oldest", -400)])
    })

    parent = self()
    AtMcp.Deliver.set_callback(@did, fn event -> send(parent, {:delivered, event.text}) end)
    poller = poller(ctx)
    send(poller, :poll)

    delivered =
      for _ <- 1..4 do
        assert_receive {:delivered, text}, 2_000
        text
      end

    assert delivered == ["oldest", "older", "newer", "newest"]
  end

  test "empty page with continuation still fetches the next page", ctx do
    pages(%{nil => page([], "next"), "next" => page([item("next", -10)])})
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, "next"}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 1
  end

  test "partial failure restarts from newest page without advancing or duplicating", ctx do
    boundary = @now - 600_000_000
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(ctx.store, @did, boundary)
    pages(%{nil => page([item("first", -10)], "older"), "older" => {:error, :timeout}})
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, "older"}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.notification_checkpoint(ctx.store, @did) == boundary
    # An incomplete sweep accepts nothing; the next one collects it again.
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 0

    pages(%{nil => page([item("first", -10)], "older"), "older" => page([item("second", -500)])})
    send(poller, :poll)
    assert_receive {:page, "older"}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 2
    assert AtMcp.Inbound.Store.notification_checkpoint(ctx.store, @did) == @now - 10_000_000
  end

  test "initial network failure pins the boundary before a long outage", ctx do
    pages(%{nil => {:error, :timeout}})
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.notification_checkpoint(ctx.store, @did) == @now

    Agent.update(Backend, &%{&1 | now: @now + 3_600_000_000})
    pages(%{nil => page([item("during-outage", 60)])})
    stop_supervised!(AtMcp.Notifications)
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 1
  end

  test "restart uses durable boundary and overlap catches a late indexed item", ctx do
    pages(%{nil => page([item("first", 10)])})
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    stop_supervised!(AtMcp.Notifications)
    stop_supervised!(AtMcp.Inbound.Store)
    store = start_supervised!({AtMcp.Inbound.Store, name: nil, state_dir: ctx.dir})
    Agent.update(Backend, &%{&1 | now: @now + 3_600_000_000})
    pages(%{nil => page([item("first", 10), item("late", -120)])})
    poller = poller(%{ctx | store: store})
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(store).pending == 2
  end

  test "a sweep larger than the account's room accepts its oldest events and holds the checkpoint",
       ctx do
    stop_supervised!(AtMcp.Inbound.Store)

    store =
      start_supervised!({AtMcp.Inbound.Store, name: nil, state_dir: ctx.dir, max_pending: 50})

    boundary = @now - 600_000_000
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(store, @did, boundary)
    items = for n <- 1..60, do: item("n#{n}", -n)
    pages(%{nil => page(items)})
    poller = poller(%{ctx | store: store})
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(store).pending == 50
    assert AtMcp.Inbound.Store.notification_checkpoint(store, @did) == boundary

    parent = self()
    AtMcp.Deliver.set_callback(@did, fn event -> send(parent, {:delivered, event.text}) end)
    assert_receive {:delivered, "n60"}, 2_000
  end

  test "full outbox does not advance an established checkpoint", ctx do
    stop_supervised!(AtMcp.Inbound.Store)

    store =
      start_supervised!({AtMcp.Inbound.Store, name: nil, state_dir: ctx.dir, max_pending: 0})

    boundary = @now - 600_000_000
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(store, @did, boundary)
    pages(%{nil => page([item("full", -10)])})
    poller = poller(%{ctx | store: store})
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.status(store).pending == 0
    assert AtMcp.Inbound.Store.notification_checkpoint(store, @did) == boundary
    refute_receive {:seen, _}
  end

  # A wake but no delivery receiver, a cap of 5.
  # Six mentions filled the outbox, and the seventh never woke the agent.
  test "with no receiver nothing is kept for delivery, and the wake hears every new notification",
       ctx do
    stop_supervised!(AtMcp.Inbound.Store)

    store =
      start_supervised!({AtMcp.Inbound.Store, name: nil, state_dir: ctx.dir, max_pending: 5})

    :ok = AtMcp.Inbound.Store.checkpoint_notifications(store, @did, @now - 600_000_000)
    assert {:ok, _} = AtMcp.Listen.subscribe({:did, @did})

    poller =
      start_supervised!(
        {AtMcp.Notifications,
         name: nil,
         effects: ctx.effects,
         store: store,
         enabled: false,
         receivers: :deliver,
         clock: fn -> Agent.get(Backend, & &1.now) end}
      )

    pages(%{nil => page(for n <- 1..6, do: item("fill-#{n}", -60 + n))})
    send(poller, :poll)
    for _ <- 1..6, do: assert_receive({:at_mcp_listen, %{matched_did: @did}}, 2_000)

    pages(%{nil => page([item("seventh", -1) | for(n <- 1..6, do: item("fill-#{n}", -60 + n))])})
    send(poller, :poll)
    assert_receive {:at_mcp_listen, %{uri: uri}}, 2_000
    assert uri =~ "seventh"
    # The overlap with the last sweep wakes no one again.
    refute_receive {:at_mcp_listen, _}, 200
    assert AtMcp.Inbound.Store.status(store).pending == 0
  end

  test "a full outbox for a receiver holds back delivery, not the wake", ctx do
    stop_supervised!(AtMcp.Inbound.Store)

    store =
      start_supervised!({AtMcp.Inbound.Store, name: nil, state_dir: ctx.dir, max_pending: 1})

    :ok = AtMcp.Inbound.Store.checkpoint_notifications(store, @did, @now - 600_000_000)
    AtMcp.Deliver.set_callback(@did, fn _ -> {:error, {:http_status, 503}} end)
    assert {:ok, _} = AtMcp.Listen.subscribe({:did, @did})
    poller = poller(%{ctx | store: store})

    pages(%{nil => page([item("one", -20), item("two", -10)])})
    send(poller, :poll)
    assert_receive {:at_mcp_listen, %{uri: first}}, 2_000
    assert_receive {:at_mcp_listen, %{uri: second}}, 2_000

    assert Enum.sort([first, second]) |> Enum.map(&List.last(String.split(&1, "/"))) == [
             "one",
             "two"
           ]

    # Two don't fit in a room of one: neither is queued, both woke the agent.
    assert AtMcp.Inbound.Store.status(store).pending == 0

    # The next sweep, still full: the wake isn't told again.
    send(poller, :poll)
    refute_receive {:at_mcp_listen, _}, 300
  end

  test "malformed item cannot be silently skipped while checkpoint advances", ctx do
    boundary = @now - 600_000_000
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(ctx.store, @did, boundary)
    pages(%{nil => page([Map.delete(item("broken", -10), :uri)])})
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.notification_checkpoint(ctx.store, @did) == boundary
    assert AtMcp.Inbound.Store.status(ctx.store).pending == 0
  end

  test "repeated pagination cursor cannot commit an incomplete sweep", ctx do
    boundary = @now - 600_000_000
    :ok = AtMcp.Inbound.Store.checkpoint_notifications(ctx.store, @did, boundary)

    pages(%{
      nil => page([item("first", -10)], "loop"),
      "loop" => page([item("second", -20)], "loop")
    })

    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:page, "loop"}, 2_000
    :sys.get_state(poller)
    assert AtMcp.Inbound.Store.notification_checkpoint(ctx.store, @did) == boundary
  end

  # An agent woken by a notification is given the thread to read, so every
  # notification publishes a thread root — including a top-level mention, whose
  # record declares no reply of its own.
  test "a reply notification carries the thread root, its parent, text and author", ctx do
    notification =
      Map.merge(item("reply1", -10), %{
        reason: "reply",
        reply_parent_uri: "at://did:plc:paged/app.bsky.feed.post/mid",
        reply_root_uri: "at://did:plc:paged/app.bsky.feed.post/root"
      })

    event = deliver_one(ctx, notification)

    assert event.thread_root_uri == "at://did:plc:paged/app.bsky.feed.post/root"
    assert event.thread_parent_uri == "at://did:plc:paged/app.bsky.feed.post/mid"
    assert event.text == "reply1"
    assert event.author == "alice.test"
    # The two inputs a host can hash into an event id are untouched.
    assert event.uri == notification.uri
    assert event.matched_did == @did
    # The names that say "this record was a reply" keep their meaning.
    assert event.reply_root_uri == "at://did:plc:paged/app.bsky.feed.post/root"
    assert event.reply_parent_uri == "at://did:plc:paged/app.bsky.feed.post/mid"
  end

  test "a top-level mention is its own thread root and has no parent", ctx do
    notification =
      "mention1"
      |> item(-10)
      |> Map.drop([:reply_parent_uri, :reply_root_uri])
      |> Map.put(:reason, "mention")

    event = deliver_one(ctx, notification)

    assert event.thread_root_uri == notification.uri
    refute Map.has_key?(event, :thread_parent_uri)
    assert event.text == "mention1"
    assert event.author == "alice.test"
  end

  test "a top-level quote is its own thread root", ctx do
    notification =
      "quote1"
      |> item(-10)
      |> Map.drop([:reply_parent_uri, :reply_root_uri])
      |> Map.put(:reason, "quote")

    event = deliver_one(ctx, notification)
    assert event.thread_root_uri == notification.uri
  end

  # A like's uri is the like record, not a post. Publishing it as a thread root
  # would send the host to fetch a record that has no thread.
  test "a like notification publishes no thread root or parent", ctx do
    notification =
      Map.merge(item("like1", -10), %{
        reason: "like",
        uri: "at://did:plc:author/app.bsky.feed.like/like1"
      })

    event = deliver_one(ctx, notification)

    refute Map.has_key?(event, :thread_root_uri)
    refute Map.has_key?(event, :thread_parent_uri)
    assert event.subject_uri == "at://did:plc:paged/app.bsky.feed.post/parent"
  end

  # The same shape as the Jetstream path: a notification carrying a parent and no
  # root must not be rooted at itself, because the parent it also publishes is by
  # definition an ancestor that such a thread cannot contain.
  test "a reply notification declaring only a parent is rooted at that parent", ctx do
    notification =
      "noroot"
      |> item(-10)
      |> Map.merge(%{
        reason: "reply",
        reply_parent_uri: "at://did:plc:paged/app.bsky.feed.post/mid"
      })

    event = deliver_one(ctx, notification)

    assert event.thread_root_uri == "at://did:plc:paged/app.bsky.feed.post/mid"
    assert event.thread_parent_uri == "at://did:plc:paged/app.bsky.feed.post/mid"
    refute event.thread_root_uri == event.uri
  end

  # A reply that declared only a root: the root is the thread, and there is no
  # parent to publish. A host tells this apart from a top-level post by
  # thread_root_uri != uri, which is what docs/operations.md now states.
  test "a reply notification declaring only a root has a root and no parent", ctx do
    notification =
      "rootonly"
      |> item(-10)
      |> Map.drop([:reply_parent_uri])
      |> Map.merge(%{
        reason: "reply",
        reply_root_uri: "at://did:plc:paged/app.bsky.feed.post/root"
      })

    event = deliver_one(ctx, notification)

    assert event.thread_root_uri == "at://did:plc:paged/app.bsky.feed.post/root"
    refute event.thread_root_uri == event.uri
    refute Map.has_key?(event, :thread_parent_uri)
  end

  test "a reply notification naming itself as its parent publishes no parent", ctx do
    base = item("cycle", -10)

    notification =
      Map.merge(base, %{
        reason: "reply",
        reply_parent_uri: base.uri,
        reply_root_uri: base.uri
      })

    event = deliver_one(ctx, notification)

    refute Map.has_key?(event, :thread_parent_uri)
    assert event.thread_root_uri == base.uri
    # The unresolved record-level name still reports what the record declared.
    assert event.reply_parent_uri == base.uri
  end

  # A quote posted as a reply in someone else's thread: the thread root is that
  # thread, which need not mention the quoted post. subject_uri is the pointer.
  test "a quote notification inside another thread keeps the quoted post in subject_uri", ctx do
    notification =
      Map.merge(item("quotereply", -10), %{
        reason: "quote",
        subject_uri: "at://did:plc:paged/app.bsky.feed.post/mine",
        reply_parent_uri: "at://did:plc:stranger/app.bsky.feed.post/p",
        reply_root_uri: "at://did:plc:stranger/app.bsky.feed.post/r"
      })

    event = deliver_one(ctx, notification)

    assert event.thread_root_uri == "at://did:plc:stranger/app.bsky.feed.post/r"
    assert event.subject_uri == "at://did:plc:paged/app.bsky.feed.post/mine"
  end

  # Both collectors gate on AtMcp.Inbound.Match.post_reason?/1, so neither can
  # gain a post-bearing reason the other does not know about.
  test "both collectors gate thread context on the same reason list" do
    assert Enum.sort(AtMcp.Inbound.Match.post_reasons()) == [:mention, :quote, :reply]

    for reason <- ["mention", "reply", "quote"] do
      assert AtMcp.Inbound.Match.post_reason?(reason)
      assert AtMcp.Inbound.Match.post_reason?(String.to_existing_atom(reason))
    end

    for reason <- ["like", "repost"] do
      refute AtMcp.Inbound.Match.post_reason?(reason)
      refute AtMcp.Inbound.Match.post_reason?(String.to_existing_atom(reason))
    end

    refute AtMcp.Inbound.Match.post_reason?(:own_repo)
  end

  defp deliver_one(ctx, notification) do
    pages(%{nil => page([notification])})
    parent = self()

    AtMcp.Deliver.set_callback(@did, fn event ->
      send(parent, {:delivered, event})
      :ok
    end)

    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:delivered, event}, 2_000
    event
  end

  test "an enabled poller sweeps on the interval the operator set", ctx do
    on_exit(fn -> Application.delete_env(:at_mcp, :notifications_interval_ms) end)
    Application.put_env(:at_mcp, :notifications_interval_ms, 50)
    pages(%{nil => page([])})

    start_supervised!(
      {AtMcp.Notifications,
       name: nil,
       effects: ctx.effects,
       store: ctx.store,
       enabled: true,
       clock: fn -> Agent.get(Backend, & &1.now) end}
    )

    assert_receive {:page, nil}, 1_000
    assert_receive {:page, nil}, 1_000
  end

  test "a group post the AppView answers wakes the agent; where it doesn't serve levels, a group post wakes no one",
       ctx do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    test = self()

    {:ok, wake} =
      AtMcp.Wake.start_link(
        name: :"wake_#{System.unique_integer([:positive])}",
        interval_ms: 50,
        hook: fn did -> {:test, did} end,
        run: fn {:test, _}, payload ->
          send(test, {:woke, payload})
          :ok
        end,
        notify: fn _ -> :ok end
      )

    on_exit(fn -> if Process.alive?(wake), do: GenServer.stop(wake) end)

    AtMcp.Deliver.set_callback(@did, fn event ->
      send(test, {:delivered, event})
      :ok
    end)

    space = "at:space/did:plc:group/town.delve.space.feed/general"

    post = fn id, seconds ->
      Map.merge(item(id, seconds), %{
        reason: "space-post",
        # The AppView's view of the author: no mute or block.
        author_viewer: %{},
        uri: "#{space}/did:plc:author/town.delve.feed.post/#{id}",
        reply_parent_uri: nil,
        subject_uri: nil
      })
    end

    # A group at all: the AppView answers its post (it filters by each
    # group's level), and the agent is woken for it.
    pages(%{nil => page([post.("3kall", -20)])})
    poller = poller(ctx)
    send(poller, :poll)
    assert_receive {:woke, %{notifications: [%{reason: "space-post"}]}}, 2_000

    # A group at mentions and replies: the AppView doesn't answer its posts,
    # so there is nothing to wake for.
    pages(%{nil => page([])})
    send(poller, :poll)
    assert_receive {:page, nil}, 2_000
    refute_receive {:woke, _}, 300

    # An AppView without the levels answers every group's posts: delivered,
    # and no wake.
    Agent.update(Backend, &Map.put(&1, :levels, :not_served))
    busy = post.("3kbusy", -10)
    pages(%{nil => page([busy])})
    send(poller, :poll)
    busy_uri = busy.uri
    assert_receive {:delivered, %{reason: "space-post", uri: ^busy_uri}}, 2_000
    refute_receive {:woke, _}, 500

    # Whether it serves them unknown (its read failed some other way): the
    # same. The group post is delivered and wakes no one; a mention beside
    # it still wakes.
    Agent.update(Backend, &Map.put(&1, :levels, :unknown))
    mention = Map.merge(item("3kmention", -4), %{reason: "mention"})
    unknown = post.("3kunknown", -5)
    pages(%{nil => page([mention, unknown])})
    send(poller, :poll)
    unknown_uri = unknown.uri
    assert_receive {:delivered, %{reason: "space-post", uri: ^unknown_uri}}, 2_000
    assert_receive {:woke, %{notifications: woke}}, 2_000
    assert Enum.map(woke, & &1.reason) == ["mention"]
  end

  defp pages(pages), do: Agent.update(Backend, &%{&1 | pages: pages})
  defp page(items, cursor \\ nil), do: {:ok, %{items: items, cursor: cursor}}

  defp poller(ctx) do
    start_supervised!(
      {AtMcp.Notifications,
       name: nil,
       effects: ctx.effects,
       store: ctx.store,
       enabled: false,
       clock: fn -> Agent.get(Backend, & &1.now) end}
    )
  end

  defp item(id, seconds) do
    %{
      reason: "reply",
      uri: "at://did:plc:author/app.bsky.feed.post/#{id}",
      indexed_at:
        DateTime.to_iso8601(DateTime.from_unix!(@now + seconds * 1_000_000, :microsecond)),
      is_read: true,
      author: "alice.test",
      author_did: "did:plc:author",
      text: id,
      subject_uri: "at://did:plc:paged/app.bsky.feed.post/parent",
      reply_parent_uri: "at://did:plc:paged/app.bsky.feed.post/parent"
    }
  end
end
