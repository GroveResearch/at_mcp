defmodule AtMcp.SpaceCollectionGuardTest do
  use ExUnit.Case, async: true

  # A model that couldn't update a private note wrote it with put_record into
  # the public repository, where anyone can read it. Records that live only
  # in a space are refused before anything is sent: whatever collection a
  # model derives from a note or a space URI, with or without a cid.
  @note %{"title" => "Trip", "text" => "Flight on Friday; peanut allergy", "tags" => ["travel"]}

  test "put_record refuses a space's collections, as models actually sent them, before sending anything" do
    for {collection, rkey, cid} <- [
          # The real-stack sequence: with the note's cid, then without.
          {"town.delve.notes.note", "3n3lk6lfg6q2c", "bafyreigh2akiscaildc"},
          {"town.delve.notes.note", "3n3lk6lfg6q2c", nil},
          # A collection guessed from the notes space's URI.
          {"town.delve.space.notes", "3n3lk6lfg6q2c", "bafyreigh2akiscaildc"},
          {"town.delve.space.agent", nil, nil},
          {"org.atgrp.membership", nil, nil}
        ] do
      # No effects process: anything past the refusal would crash.
      assert {:error, {:space_collection, ^collection}} =
               AtMcp.Effects.put_record(nil, collection, rkey, @note, cid),
             collection
    end
  end

  # An NSID's authority is case-insensitive.
  test "capitals in the authority don't get a space collection or an own collection past the refusal" do
    for collection <-
          ~w(Town.delve.notes.note TOWN.DELVE.notes.note town.Delve.space.agent Org.atgrp.membership town.delve.futurething.record) do
      assert {:error, {:space_collection, ^collection}} =
               AtMcp.Effects.put_record(nil, collection, nil, %{}),
             collection
    end

    assert {:error, {:own_collection, _, _}} =
             AtMcp.Effects.put_record(nil, "Town.delve.feed.post", nil, %{})

    assert {:error, {:own_collection, _, _}} =
             AtMcp.Effects.put_record(nil, "App.Bsky.feed.post", nil, %{})
  end

  test "collections of other applications aren't caught" do
    for c <- ~w(sh.tangled.repo.issue town.delvenotes.note org.atgrpx.thing) do
      refute AtMcp.Effects.space_collection?(c), c
    end
  end

  test "the refusal says notes are private and which tools keep them, and that nothing was written" do
    {:ok, result, _} =
      AtMcp.MCP.Tools.respond({:error, {:space_collection, "town.delve.notes.note"}}, %{})

    text = hd(result.content).text
    assert result.isError
    assert result.structuredContent.code == "invalid_arguments"
    assert result.structuredContent.retry == "no"
    assert text =~ "private notes"
    assert text =~ "anyone could read them"
    assert text =~ "create_note"
    assert text =~ "update_note"
    # Within the default write grant now: no grant to ask for.
    refute text =~ "--scope manage"
    assert text =~ "Nothing was written or deleted."
  end

  test "a cid for a record that isn't in the public repository says so, not that it changed" do
    failure =
      AtMcp.Effects.Failure.new(:refused,
        message:
          "There is no record at at://did:plc:a/sh.tangled.repo.issue/x in this account's public repository, so the cid given matches nothing there. Nothing was written.",
        detail: {:no_such_record, "at://did:plc:a/sh.tangled.repo.issue/x"}
      )

    {:ok, result, _} = AtMcp.MCP.Tools.respond({:error, failure}, %{})
    text = hd(result.content).text
    assert text =~ "no record at"
    refute text =~ "changed between"
    assert result.structuredContent.retry == "change_argument"
  end

  # Every path to a public repository refuses a space's records, not only
  # put_record: whatever code asks, nothing private is written there. A
  # dummy session: anything past the refusal would fail to send.
  test "every public-repository write refuses a space's records before sending" do
    session = %{did: "did:plc:a", pds: "http://unused.invalid"}
    note = %{"$type" => "town.delve.notes.note", "text" => "private"}

    for collection <-
          ~w(town.delve.notes.note town.delve.space.notes org.atgrp.membership Town.delve.notes.note TOWN.DELVE.notes.note town.Delve.space.agent Org.atgrp.membership town.delve.futurething.record) do
      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: {:space_collection, ^collection}}} =
               AtMcp.ATProto.create_record(session, %{
                 repo: "did:plc:a",
                 collection: collection,
                 record: note
               })

      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: {:space_collection, ^collection}}} =
               AtMcp.ATProto.put_record(session, %{
                 repo: "did:plc:a",
                 collection: collection,
                 rkey: "x",
                 record: note
               })

      for op <- [:create, :put] do
        assert {:error,
                %AtMcp.Effects.Failure{kind: :refused, detail: {:space_collection, ^collection}}} =
                 AtMcp.ATProto.write_record_as_given(session, %{
                   op: op,
                   collection: collection,
                   rkey: "x",
                   record: note,
                   swap: nil
                 })
      end

      # One space record among others: the whole batch is refused.
      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: {:space_collection, ^collection}}} =
               AtMcp.ATProto.apply_writes(session, "did:plc:a", [
                 {:create, "app.bsky.feed.like", "l", %{}},
                 {:update, collection, "x", note}
               ])
    end
  end

  test "the collections at_mcp itself writes publicly in those authorities still pass" do
    for c <-
          ~w(town.delve.feed.post town.delve.feed.like town.delve.actor.profile town.delve.graph.follow app.bsky.feed.post link.ident.endorsement sh.tangled.repo.issue) do
      assert AtMcp.ATProto.public_collection?(c), c
    end
  end
end
