defmodule AtMcp.DeleteRecordTruthTest do
  use ExUnit.Case, async: false

  alias AtMcp.Test.FakePDS

  # A delete says what happened: a private note isn't in the public
  # repository, so delete_record can't delete it and says to use
  # delete_note; a key with nothing at it says nothing was there; a copy
  # written to the public repository by mistake is deleted.
  defp pds(records) do
    {session, pds} = FakePDS.start(records: records)

    effects =
      start_supervised!(
        {AtMcp.Effects,
         backend: AtMcp.Effects.ProtoRune,
         backend_state: session,
         write_quota: AtMcp.Test.QuotaFixture.quota(10)},
        id: make_ref()
      )

    %{effects: effects, pds: pds}
  end

  defp call(effects, args) do
    {:ok, result, _} =
      AtMcp.MCP.Server.handle_call_tool("delete_record", args, %{effects: effects, tools: "full"})

    result
  end

  test "a note's rkey under a space collection, in any case, is refused, pointing to delete_note; nothing is sent" do
    %{effects: effects, pds: pds} = pds(%{})

    for collection <- ~w(town.delve.notes.note Town.delve.notes.note TOWN.DELVE.NOTES.NOTE) do
      result = call(effects, %{"collection" => collection, "rkey" => "3n3lk6lfg6q2c"})
      assert result.isError, collection
      assert result.structuredContent.code == "invalid_arguments"
      text = hd(result.content).text
      assert text =~ "delete_note", collection
      assert text =~ "update_note", collection
      refute text =~ "Done"
    end

    for c <- ~w(town.delve.space.feed TOWN.DELVE.SPACE.NOTES) do
      result = call(effects, %{"collection" => c, "rkey" => "x"})
      assert result.isError, c
      refute hd(result.content).text =~ "Done"
    end

    assert FakePDS.sent(pds, "com.atproto.repo.deleteRecord") == []
  end

  test "a key with nothing at it says nothing was there, not done" do
    %{effects: effects} = pds(%{})
    result = call(effects, %{"collection" => "sh.tangled.repo.issue", "rkey" => "gone"})
    refute Map.get(result, :isError)
    text = hd(result.content).text
    assert text =~ "Nothing was there"
    refute text =~ "Done"
  end

  test "a space record copied into the public repository by mistake is deleted from it" do
    %{effects: effects, pds: pds} =
      pds(%{"at://did:plc:self/town.delve.notes.note/leak" => %{"text" => "x"}})

    result = call(effects, %{"collection" => "town.delve.notes.note", "rkey" => "leak"})
    refute Map.get(result, :isError), hd(result.content).text
    assert [_] = FakePDS.sent(pds, "com.atproto.repo.deleteRecord")
  end
end
