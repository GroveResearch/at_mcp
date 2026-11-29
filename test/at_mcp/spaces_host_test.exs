defmodule AtMcp.SpacesHostTest do
  use ExUnit.Case, async: false

  alias AtMcp.Spaces.Host

  defmodule PDS do
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/xrpc/com.atproto.server.describeServer" do
      case Application.get_env(:at_mcp, :spaces_host_test_answer) do
        :fail ->
          Plug.Conn.send_resp(conn, 502, "")

        answer ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(answer))
      end
    end
  end

  setup do
    {:ok, _} = Plug.Cowboy.http(PDS, [], port: 0, ref: :spaces_host_pds)

    on_exit(fn ->
      Plug.Cowboy.shutdown(:spaces_host_pds)
      Application.delete_env(:at_mcp, :spaces_host_test_answer)
      Host.forget("did:plc:host")
    end)

    %{base: "http://localhost:#{:ranch.get_port(:spaces_host_pds)}"}
  end

  # What V6b showed: an account on a host without Spaces found out only by
  # failing. Its host says, at sign-in.
  test "a host's describeServer says whether it serves Spaces; one that can't be read is unknown, not none",
       %{base: base} do
    Application.put_env(:at_mcp, :spaces_host_test_answer, %{
      did: "did:web:pds",
      spacesAlpha: true
    })

    assert Host.check("did:plc:host", base) == true
    refute Host.none?("did:plc:host")

    Application.put_env(:at_mcp, :spaces_host_test_answer, %{did: "did:web:pds"})
    assert Host.check("did:plc:host", base) == false
    assert Host.none?("did:plc:host")

    Application.put_env(:at_mcp, :spaces_host_test_answer, :fail)
    assert Host.check("did:plc:host", base) == :unknown
    refute Host.none?("did:plc:host")
  end

  test "an account whose host serves no Spaces isn't offered notes, joining or a group's feed, and is told so up front" do
    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend)
    assert {:ok, _} = AtMcp.Effects.login(effects)
    did = AtMcp.Effects.session_did(effects)
    on_exit(fn -> Host.forget(did) end)

    names = fn ->
      {:ok, tools, nil, _} =
        AtMcp.MCP.Server.handle_list_tools(nil, %{effects: effects, tools: "full"})

      Enum.map(tools, & &1.name)
    end

    assert "accept_group_invite" in names.()

    :persistent_term.put({Host, did}, false)
    offered = names.()

    for tool <- ~w(create_note get_notes join_group accept_group_invite get_space_feed),
        do: refute(tool in offered, tool)

    assert "get_group_invites" in offered
    assert "post" in offered

    text =
      AtMcp.Reading.account_context(%{
        "spaces_host" => "none",
        "identity" => %{"did" => did, "handle" => "mock.test", "logged_in" => true},
        "principal" => %{"status" => "self"},
        "notes" => %{"status" => "no_spaces_host"},
        "notifications" => %{"unread" => 0},
        "invites" => %{"count" => 0},
        "groups" => %{"status" => "no_spaces_host"}
      })

    assert text =~
             "Spaces: this account's host serves no Spaces, so it can't keep notes or join groups here (it still sees group invites); it can post, reply, follow, be mentioned and be woken."

    assert text =~
             "Notes: not available on this account's host (see Spaces); don't keep private things in public records instead."

    refute text =~ "unavailable now"
  end

  # No half-members: a join it couldn't confirm is never asked for.
  test "a join that couldn't be confirmed is refused before the group host is told" do
    session = %ProtoRune.Atproto.Session{did: "did:plc:host", handle: "host.example"}
    :persistent_term.put({Host, "did:plc:host"}, false)

    assert {:error, %AtMcp.Effects.Failure{detail: :no_spaces_host, message: message}} =
             AtMcp.Spaces.can_confirm(session)

    assert message =~ "Nothing was asked of the group"
  end

  # Story 3 on RC1: the host comes first. On a host with no Spaces no
  # sign-in helps, so none is suggested; on one with Spaces and no session,
  # the first view says so in a line of its own.
  test "on a host with no Spaces the refusal says so, and names no login" do
    session = %ProtoRune.Atproto.Session{did: "did:plc:host", handle: "host.example"}
    :persistent_term.put({Host, "did:plc:host"}, false)

    helper_said =
      AtMcp.Effects.Failure.new(:auth_refused, detail: "no_session", message: "no OAuth session")

    assert %AtMcp.Effects.Failure{detail: :no_spaces_host, message: message} =
             AtMcp.Spaces.sign_in_needed(session, helper_said)

    assert message =~ "serves no Spaces"
    refute message =~ "at_mcp-accounts login"
  end

  test "the first view names the account's own host, carries the sign-in line, and offers no join on a host without Spaces" do
    base = %{
      "identity" => %{
        "did" => "did:plc:host",
        "handle" => "host.example",
        "network" => "delve.town",
        "host" => "localhost:2586",
        "logged_in" => true
      },
      "principal" => %{"status" => "self"},
      "notes" => %{"status" => "unavailable"},
      "notifications" => %{"unread" => 0},
      "invites" => %{
        "count" => 1,
        "items" => [%{"did" => "did:plc:g", "handle" => "g.groups.test", "display_name" => "G"}]
      },
      "groups" => %{"count" => 0}
    }

    text =
      AtMcp.Reading.account_context(
        Map.put(
          base,
          "sign_in",
          "Groups, notes and the invite inbox need an OAuth sign-in for @host.example; it signs in here with an app password. Its operator runs at_mcp-accounts login @host.example on this installation."
        )
      )

    assert text =~ ~s(on "delve.town", hosted at localhost:2586.)
    assert text =~ "Sign-in: "
    assert text =~ "at_mcp-accounts login @host.example"
    assert text =~ "accept_group_invite group: did:plc:g"

    none =
      AtMcp.Reading.account_context(
        Map.merge(base, %{
          "spaces_host" => "none",
          "notes" => %{"status" => "no_spaces_host"},
          "groups" => %{"status" => "no_spaces_host"}
        })
      )

    refute none =~ "accept_group_invite"
    refute none =~ "at_mcp-accounts login"
    assert none =~ "Its host serves no Spaces, so it can't accept them."
  end

  # The first view's offers as data, with exact arguments, each a tool the
  # connection's grant reaches: a read grant is offered no join.
  test "the first view's next actions carry exact arguments and only what the grant reaches" do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: AtMcp.Test.MockBackend)
    assert {:ok, _} = AtMcp.Effects.login(effects)

    {:ok, %{next: write}} = AtMcp.MCP.Tools.account_context(effects, :write)

    assert %{tool: "accept_group_invite", arguments: %{group: "did:plc:g"}} in Enum.map(
             write,
             &Map.drop(&1, [:about])
           )

    assert Enum.any?(
             write,
             &(&1.tool == "get_space_feed" and
                 &1.arguments.space == "at:space/did:plc:h/town.delve.space.feed/general")
           )

    {:ok, %{next: read}} = AtMcp.MCP.Tools.account_context(effects, :read)
    refute Enum.any?(read, &(&1.tool == "accept_group_invite"))
    assert Enum.any?(read, &(&1.tool == "get_space_feed"))
  end

  test "a Spaces call that succeeds or answers 501 says what the host serves" do
    Host.mark("did:plc:host", false)
    assert Host.none?("did:plc:host")
    Host.mark("did:plc:host", true)
    refute Host.none?("did:plc:host")
  end
end
