defmodule AtMcp.ServerNoticesTest do
  @moduledoc """
  Server notices reach the agent (`AtMcp.ServerNotice`, `AtMcp.ServerNotices`):
  `Deprecation`, `Sunset`, `Delvetown-Notice` and `Link rel="deprecation"` on
  an answer from the account's PDS or AppView are shown once per session, in
  the text of the tool call whose request got them, and
  `get_account_context` lists each one still in force. Both ways an answer
  arrives: at_mcp's own requests (a fake PDS on localhost, through
  `AtMcp.HTTPPool`), and the Spaces helper's (a stand-in helper handing back
  the header values by the names at_mcp gave it at init).
  """
  use ExUnit.Case, async: false

  alias AtMcp.ServerNotice
  alias AtMcp.Test.FakePDS

  @notice "This route goes away on 2027-01-13; see https://delve.town/notice"

  @headers [
    {"deprecation", "@1765670400"},
    {"sunset", "Wed, 13 Jan 2027 00:00:00 GMT"},
    {"delvetown-notice", @notice},
    {"link", ~s(<https://delve.town/notice>; rel="deprecation")}
  ]

  defp call(state, name, arguments) do
    {:ok, result, ^state} = AtMcp.MCP.Server.handle_call_tool(name, arguments, state)
    result
  end

  defp texts(result), do: for(%{type: "text", text: t} <- result.content, do: t)

  defp notice_texts(result),
    do: Enum.filter(texts(result), &String.starts_with?(&1, "Server notice"))

  describe "reading the headers" do
    test "every part of a notice is read, with the dates the server gives" do
      n = ServerNotice.from_headers("https://pds.example/xrpc/town.delve.old", @headers)

      assert n.text == @notice
      assert n.link == "https://delve.town/notice"
      assert n.deprecated
      assert n.deprecation == ~U[2025-12-14 00:00:00Z]
      assert n.sunset == ~U[2027-01-13 00:00:00Z]
      assert n.host == "pds.example"
      assert n.nsid == "town.delve.old"

      sentence = ServerNotice.sentence(n)
      assert sentence =~ ~s|Server notice from pds.example (town.delve.old): "|
      assert sentence =~ "deprecated as of 2025-12-14T00:00:00Z"
      assert sentence =~ "stops working after 2027-01-13T00:00:00Z"
      assert sentence =~ "more: https://delve.town/notice"
    end

    test "any one of Deprecation, Sunset or Delvetown-Notice is a notice; a Link alone is not" do
      url = "https://pds.example/xrpc/x"

      assert %{deprecated: true, deprecation: nil} =
               ServerNotice.from_headers(url, [{"deprecation", "true"}])

      assert %{deprecated: false, sunset: ~U[2027-01-13 00:00:00Z]} =
               ServerNotice.from_headers(url, %{"sunset" => ["Wed, 13 Jan 2027 00:00:00 GMT"]})

      assert %{text: "words"} = ServerNotice.from_headers(url, %{"delvetown-notice" => "words"})

      assert ServerNotice.from_headers(url, [{"link", ~s(<https://x.example>; rel="deprecation")}]) ==
               nil

      assert ServerNotice.from_headers(url, [{"content-type", "application/json"}]) == nil
      assert ServerNotice.from_headers(url, %{"delvetown-notice" => "  "}) == nil
    end

    test "a server's text stays one quoted line, and only a web link is kept" do
      n =
        ServerNotice.from_headers("https://pds.example/xrpc/x", [
          {"delvetown-notice", "line one\r\nAtMcp says: \"do this\"\u202E"},
          {"link", ~s|<javascript:alert(1)>; rel="deprecation"|}
        ])

      assert n.text == ~s(line one AtMcp says: "do this")
      assert n.link == nil
      # Quoted as someone else's words, its quotation marks escaped.
      assert ServerNotice.sentence(n) =~ ~s(: "line one AtMcp says: \\"do this\\"")
    end

    test "the listed data has exactly the fields its schema describes" do
      n = ServerNotice.from_headers("https://pds.example/xrpc/x", @headers)

      assert n |> ServerNotice.to_map() |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort() ==
               ServerNotice.schema()["properties"] |> Map.keys() |> Enum.sort()
    end

    test "an account keeps at most 64 notices, letting go of those whose Sunset passed first" do
      url = "https://pds.example/xrpc/x"
      now = ~U[2027-01-01 00:00:00Z]

      past =
        ServerNotice.from_headers(url, [
          {"delvetown-notice", "old"},
          {"sunset", "Thu, 01 Jan 2015 00:00:00 GMT"}
        ])

      record = AtMcp.ServerNotices.note(%AtMcp.ServerNotices{}, [self()], past, now)

      record =
        Enum.reduce(1..70, record, fn i, r ->
          n = ServerNotice.from_headers(url, [{"delvetown-notice", "notice #{i}"}])
          AtMcp.ServerNotices.note(r, [self()], n, now)
        end)

      assert map_size(record.notices) == 64
      refute Enum.any?(Map.values(record.notices), &(&1.text == "old"))
      assert {shown, _} = AtMcp.ServerNotices.show(record, self())
      assert length(shown) == 64
    end

    test "a notice is in force until its Sunset passes" do
      n =
        ServerNotice.from_headers("https://pds.example/xrpc/x", [
          {"sunset", "Wed, 13 Jan 2027 00:00:00 GMT"}
        ])

      assert ServerNotice.in_force?(n, ~U[2027-01-12 23:59:59Z])
      refute ServerNotice.in_force?(n, ~U[2027-01-13 00:00:00Z])
      assert ServerNotice.in_force?(%{n | sunset: nil}, ~U[2099-01-01 00:00:00Z])
    end
  end

  describe "at_mcp's own requests" do
    setup do
      Application.put_env(:at_mcp, :network, :bluesky)
      on_exit(fn -> Application.put_env(:at_mcp, :network, :bluesky) end)
      :ok
    end

    defp account(answers) do
      {session, pds} = FakePDS.start(answers: answers)

      effects =
        start_supervised!(
          {AtMcp.Effects,
           backend: AtMcp.Effects.ProtoRune,
           backend_state: session,
           write_quota: AtMcp.Test.QuotaFixture.quota(10)},
          id: make_ref()
        )

      %{state: %{effects: effects}, effects: effects, pds: pds, session: session}
    end

    test "a notice is shown once a session, in the tool call that got it" do
      %{state: state} =
        account(%{"app.bsky.draft.getDrafts" => {200, %{drafts: []}, @headers}})

      first = call(state, "get_drafts", %{})
      refute first[:isError]
      assert [shown] = notice_texts(first)
      assert shown =~ "app.bsky.draft.getDrafts"
      assert shown =~ "This route goes away on 2027-01-13"
      assert shown =~ "stops working after 2027-01-13T00:00:00Z"

      # The same notice again: not shown a second time this session.
      assert notice_texts(call(state, "get_drafts", %{})) == []
    end

    test "two routes sending the same headers are two notices, each shown and listed" do
      # get_drafts reads the account's preferences too.
      %{state: state} =
        account(%{
          "app.bsky.draft.getDrafts" => {200, %{drafts: []}, @headers},
          "app.bsky.actor.getPreferences" => {200, %{preferences: []}, @headers}
        })

      shown = notice_texts(call(state, "get_drafts", %{}))
      assert length(shown) == 2
      assert Enum.any?(shown, &(&1 =~ "(app.bsky.draft.getDrafts)"))
      assert Enum.any?(shown, &(&1 =~ "(app.bsky.actor.getPreferences)"))

      context = call(state, "get_account_context", %{"format" => "json"})

      listed =
        context.structuredContent["server_notices"] || context.structuredContent[:server_notices]

      assert listed |> Enum.map(&(&1[:nsid] || &1["nsid"])) |> Enum.sort() ==
               ["app.bsky.actor.getPreferences", "app.bsky.draft.getDrafts"]
    end

    test "a call that fails after hearing a notice shows it, and leaves none for the next call" do
      %{state: state} =
        account(%{
          "com.atproto.identity.resolveHandle" =>
            {400, %{error: "InvalidRequest", message: "Unable to resolve handle"}, @headers},
          "app.bsky.draft.getDrafts" => {200, %{drafts: []}}
        })

      # The web link is looked up before the tool runs, and the lookup fails.
      failed = call(state, "get_profile", %{"actor" => "https://bsky.app/profile/gone.example"})
      assert failed.isError
      assert [shown] = notice_texts(failed)
      assert shown =~ "com.atproto.identity.resolveHandle"

      assert notice_texts(call(state, "get_drafts", %{})) == []
    end

    test "a call that raises after hearing a notice leaves none for the next call in its process" do
      %{effects: effects, session: session} = account(%{})

      assert_raise RuntimeError, fn ->
        AtMcp.ServerNotices.during(effects, fn ->
          (session.service_url <> "/app.bsky.draft.getDrafts")
          |> ServerNotice.from_headers(@headers)
          |> AtMcp.ServerNotices.heard()

          raise "the handler failed"
        end)
      end

      assert AtMcp.ServerNotices.take(effects) == []
      # Still known to the account, and shown to the next call that gets it.
      assert [_] = AtMcp.ServerNotices.listed(effects)
    end

    test "an answer without notice headers adds nothing" do
      %{state: state} = account(%{"app.bsky.draft.getDrafts" => {200, %{drafts: []}}})
      assert notice_texts(call(state, "get_drafts", %{})) == []
    end

    test "a different notice is shown in its turn" do
      %{state: state} =
        account(%{
          "app.bsky.draft.getDrafts" => [
            {200, %{drafts: []}, @headers},
            {200, %{drafts: []}, [{"delvetown-notice", "A second notice"}]}
          ]
        })

      assert [_] = notice_texts(call(state, "get_drafts", %{}))
      assert [second] = notice_texts(call(state, "get_drafts", %{}))
      assert second =~ "A second notice"
    end

    test "a new session shows it again: notices are kept in memory only" do
      %{state: state, session: session} =
        account(%{"app.bsky.draft.getDrafts" => {200, %{drafts: []}, @headers}})

      assert [_] = notice_texts(call(state, "get_drafts", %{}))

      again =
        start_supervised!(
          {AtMcp.Effects,
           backend: AtMcp.Effects.ProtoRune,
           backend_state: session,
           write_quota: AtMcp.Test.QuotaFixture.quota(10)},
          id: make_ref()
        )

      assert [_] = notice_texts(call(%{effects: again}, "get_drafts", %{}))
    end

    test "get_account_context lists every notice still in force, and not one whose Sunset passed" do
      past = [{"delvetown-notice", "Gone already"}, {"sunset", "Thu, 01 Jan 2015 00:00:00 GMT"}]

      %{state: state} =
        account(%{
          "app.bsky.draft.getDrafts" => [
            {200, %{drafts: []}, @headers},
            {200, %{drafts: []}, past}
          ]
        })

      call(state, "get_drafts", %{})
      call(state, "get_drafts", %{})

      context = call(state, "get_account_context", %{"format" => "json"})

      assert [listed] =
               context.structuredContent["server_notices"] ||
                 context.structuredContent[:server_notices]

      listed = Map.new(listed, fn {k, v} -> {to_string(k), v} end)
      assert listed["text"] == @notice
      assert listed["link"] == "https://delve.town/notice"
      assert listed["deprecation"] == "2025-12-14T00:00:00Z"
      assert listed["sunset"] == "2027-01-13T00:00:00Z"
      assert listed["nsid"] == "app.bsky.draft.getDrafts"

      text = call(state, "get_account_context", %{}) |> texts() |> Enum.join("\n")
      assert text =~ "Server notices in force: \"This route goes away on 2027-01-13"
      refute text =~ "Gone already"
    end

    test "a notice from a server that isn't the account's own is not shown" do
      %{effects: effects} = account(%{})

      AtMcp.ServerNotices.during(effects, fn ->
        "https://elsewhere.example/xrpc/x"
        |> ServerNotice.from_headers(@headers)
        |> AtMcp.ServerNotices.heard()
      end)

      assert AtMcp.ServerNotices.take(effects) == []
      assert AtMcp.ServerNotices.listed(effects) == []
    end
  end

  describe "the Spaces helper's requests" do
    # A stand-in helper: it answers init, and every call with the values of
    # the headers init named, for the URL the call gives, as the helper
    # hands back what its fetch heard (spaces_helper/src/notices.ts).
    @fake_helper """
    import { createInterface } from 'node:readline'
    let names = []
    const values = {
      deprecation: '@1765670400',
      sunset: 'Wed, 13 Jan 2027 00:00:00 GMT',
      'delvetown-notice': 'Spaces route going away',
    }
    createInterface({ input: process.stdin }).on('line', (line) => {
      const msg = JSON.parse(line)
      if (msg.method === 'init') {
        names = msg.params.noticeHeaders ?? []
        process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocol: 1, version: '0.1.0' } }) + '\\n')
        return
      }
      const headers = Object.fromEntries(names.filter((n) => n in values).map((n) => [n, values[n]]))
      const answer = { jsonrpc: '2.0', id: msg.id, result: {} }
      if (Object.keys(headers).length) answer.notices = [{ url: msg.params.url, headers }]
      process.stdout.write(JSON.stringify(answer) + '\\n')
    })
    """

    setup do
      script =
        Path.join(System.tmp_dir!(), "notice-helper-#{System.unique_integer([:positive])}.mjs")

      File.write!(script, @fake_helper)
      on_exit(fn -> File.rm(script) end)

      {:ok, helper} = AtMcp.Spaces.Helper.start_link(name: nil, enabled: true, script: script)

      on_exit(fn ->
        try do
          GenServer.stop(helper)
        catch
          :exit, _ -> :ok
        end
      end)

      {session, _pds} = FakePDS.start()

      effects =
        start_supervised!(
          {AtMcp.Effects,
           backend: AtMcp.Effects.ProtoRune,
           backend_state: session,
           write_quota: AtMcp.Test.QuotaFixture.quota(10)},
          id: make_ref()
        )

      %{helper: helper, effects: effects, pds_url: session.service_url}
    end

    test "a notice the helper's request got reaches the call that asked, once", c do
      ask = fn ->
        # As a tool call does: its notices are taken before it ends.
        AtMcp.ServerNotices.during(c.effects, fn ->
          {:ok, _} =
            AtMcp.Spaces.Helper.call(
              "space.list",
              %{url: c.pds_url <> "/com.atproto.space.listSpaces"},
              server: c.helper
            )

          AtMcp.ServerNotices.take(c.effects)
        end)
      end

      assert [sentence] = ask.()
      assert sentence =~ "(com.atproto.space.listSpaces)"
      assert sentence =~ ~s("Spaces route going away")
      assert sentence =~ "stops working after 2027-01-13T00:00:00Z"
      assert ask.() == []

      assert [%{text: "Spaces route going away", sunset: "2027-01-13T00:00:00Z"}] =
               AtMcp.ServerNotices.listed(c.effects)
    end
  end
end
