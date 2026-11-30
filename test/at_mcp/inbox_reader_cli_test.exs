defmodule AtMcp.InboxReaderCliTest do
  use ExUnit.Case, async: false

  # at_mcp-accounts inbox NAME: the invite inbox's members, and the town
  # AppView taken off them, recorded so at_mcp never adds it back.
  setup do
    marks = Path.join(AtMcp.Inbound.Store.default_dir(), "inbox-reader-pending.json")
    on_exit(fn -> File.rm(marks) end)
    dir = Path.join(System.tmp_dir!(), "inbox-cli-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    path = Path.join(dir, "accounts.json")

    {:ok, _} =
      AtMcp.AccountConfig.add(path, %{
        "id" => "scout",
        "did" => "did:plc:scoutinbox",
        "handle" => "scout.example",
        "password" => "fixture-password",
        "service" => "https://pds.example"
      })

    %{path: path}
  end

  test "lists the inbox's members, and takes the town AppView off them for good", %{path: path} do
    test = self()
    reader = AtMcp.Spaces.town_reader()
    members = :ets.new(:members, [:public])
    :ets.insert(members, {:dids, [reader, "did:plc:friend"]})

    helper = fn method, params ->
      send(test, {method, params})
      [{:dids, dids}] = :ets.lookup(members, :dids)

      dids =
        if method == "space.members.remove",
          do: dids -- Enum.map(params.members, & &1.did),
          else: dids

      :ets.insert(members, {:dids, dids})
      {:ok, %{"members" => Enum.map(dids, &%{"did" => &1})}}
    end

    assert {:ok, %{reader_listed: true, next: next, members: [^reader, "did:plc:friend"]}} =
             AtMcp.AccountSetup.execute(["--file", path, "inbox", "scout"], inbox_helper: helper)

    assert next ==
             "The town AppView is listed as a read-only member. To take it off: at_mcp-accounts inbox scout --remove-reader"

    assert_received {"space.members.list",
                     %{space: "at:space/did:plc:scoutinbox/org.atgrp.inbox/self"}}

    assert {:ok, %{reader_listed: false, next: next}} =
             AtMcp.AccountSetup.execute(["--file", path, "inbox", "scout", "--remove-reader"],
               inbox_helper: helper
             )

    assert next =~ "no longer a member of this inbox, and at_mcp doesn't add it back"
    assert next =~ "A read grant the account approved"
    assert_received {"space.members.remove", %{members: [%{did: ^reader}]}}

    # Said done only when the read-back shows it gone.
    stuck = fn
      "space.members.list", _ -> {:ok, %{"members" => [%{"did" => reader}]}}
      _, _ -> {:ok, %{"members" => []}}
    end

    assert {:error, {:inbox_unreadable, :reader_still_listed}} =
             AtMcp.AccountSetup.execute(["--file", path, "inbox", "scout", "--remove-reader"],
               inbox_helper: stuck
             )

    # The removal fails after the choice is recorded: said as that.
    failing = fn
      "space.members.remove", _ -> {:error, :timeout}
      _, _ -> {:ok, %{"members" => []}}
    end

    assert {:error, {:inbox_unreadable, :reader_removal_failed} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "inbox", "scout", "--remove-reader"],
               inbox_helper: failing
             )

    assert AtMcp.AccountSetup.message_for(reason) ==
             "Your choice is recorded, so at_mcp won't add the reader again. Removing it failed; run the same command again to take it off."

    # Recorded: at_mcp never lists it there again.
    marks = Path.join(AtMcp.Inbound.Store.default_dir(), "inbox-reader-pending.json")
    assert File.read!(marks) =~ "did:plc:scoutinbox"
  end

  test "a removal record it can't change is said as that, never as a sign-in to make", %{
    path: path
  } do
    marks = AtMcp.Spaces.reader_record_path()
    File.mkdir_p!(Path.dirname(marks))
    helper = fn _, _ -> {:ok, %{"members" => []}} end

    # Not valid: nothing removed, the file named and left untouched.
    {:ok, :ok} = AtMcp.PrivateFile.mutate(marks, fn _ -> {:ok, "{}", :ok} end)

    assert {:error, {:inbox_unreadable, :reader_record_invalid} = reason} =
             AtMcp.AccountSetup.execute(["--file", path, "inbox", "scout", "--remove-reader"],
               inbox_helper: helper
             )

    said = AtMcp.AccountSetup.message_for(reason)
    assert said =~ "Nothing was removed"
    assert said =~ marks
    assert said =~ "left it untouched"
    # Never deleted: a missing record vetoes no one, so the reader would
    # come back. A valid copy that keeps the removals, or one rebuilt so.
    assert said =~ "Don't delete it"
    assert said =~ "keeps the removals"
    refute said =~ "remove that file"
    refute said =~ "login"
    assert File.read!(marks) == "{}"

    # Another process writing it: try again in a moment.
    said = AtMcp.AccountSetup.message_for({:inbox_unreadable, :config_busy})
    assert said =~ marks
    assert said =~ "Try again in a moment"
    refute said =~ "login"
  end
end
