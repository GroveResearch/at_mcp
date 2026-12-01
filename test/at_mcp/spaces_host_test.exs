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

  # A sign-in can say yes (spacesAlpha), never no: a PDS on the Spaces
  # release doesn't say spacesAlpha, and an account must never lose its
  # Spaces tools before a real call has answered.
  test "a sign-in takes spacesAlpha as a yes and never decides no; without it, or unread, the host is unknown",
       %{base: base} do
    Application.put_env(:at_mcp, :spaces_host_test_answer, %{
      did: "did:web:pds",
      spacesAlpha: true
    })

    assert Host.check("did:plc:host", base) == true
    refute Host.none?("did:plc:host")
    Host.forget("did:plc:host")

    # A PDS on the Spaces release: no spacesAlpha in describeServer.
    Application.put_env(:at_mcp, :spaces_host_test_answer, %{did: "did:web:pds"})
    assert Host.check("did:plc:host", base) == :unknown
    refute Host.none?("did:plc:host")

    Application.put_env(:at_mcp, :spaces_host_test_answer, :fail)
    assert Host.check("did:plc:host", base) == :unknown
    refute Host.none?("did:plc:host")

    # What a real call showed stands over a sign-in that says nothing.
    Host.mark("did:plc:host", false)
    Application.put_env(:at_mcp, :spaces_host_test_answer, %{did: "did:web:pds"})
    assert Host.check("did:plc:host", base) == false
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

    Host.mark(did, false)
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
             "Spaces: this account's server doesn't support Spaces yet, so it can't keep notes or join groups here for now (it still sees group invites); it can post, reply, follow, be mentioned and be woken."

    assert text =~
             "Notes: not available on this account's host (see Spaces); don't keep private things in public records instead."

    refute text =~ "unavailable now"
  end

  # No half-members: a join it couldn't confirm is never asked for.
  test "a join that couldn't be confirmed is refused before the group host is told" do
    session = %ProtoRune.Atproto.Session{did: "did:plc:host", handle: "host.example"}
    Host.mark("did:plc:host", false)

    assert {:error, %AtMcp.Effects.Failure{detail: :no_spaces_host, message: message}} =
             AtMcp.Spaces.can_confirm(session)

    assert message =~ "Nothing was asked of the group"
  end

  # Story 3 on RC1: the host comes first. On a host with no Spaces no
  # sign-in helps, so none is suggested; on one with Spaces and no session,
  # the first view says so in a line of its own.
  test "on a host with no Spaces the refusal says so, and names no login" do
    session = %ProtoRune.Atproto.Session{did: "did:plc:host", handle: "host.example"}
    Host.mark("did:plc:host", false)

    helper_said =
      AtMcp.Effects.Failure.new(:auth_refused, detail: "no_session", message: "no OAuth session")

    assert %AtMcp.Effects.Failure{detail: :no_spaces_host, message: message} =
             AtMcp.Spaces.sign_in_needed(session, helper_said)

    assert message =~ "doesn't support Spaces yet"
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
    assert none =~ "Its server doesn't support Spaces yet, so it can't accept them for now."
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

  # The answers that say a host has no Spaces method, and those that don't.
  # The 501 is what a pre-Spaces PDS answered a space call through the helper
  # (the e2e network at its default atproto commit); the 401 is what a host in
  # front of an authenticated proxy answers any method, a made-up one too.
  test "only no-such-method answers mark a host as without Spaces; a 401, AuthMissing included, or a scope refusal doesn't" do
    for f <- [
          %AtMcp.Effects.Failure{
            kind: :indeterminate,
            status: 501,
            message: "Method Not Implemented",
            detail: "MethodNotImplemented"
          },
          %AtMcp.Effects.Failure{
            kind: :indeterminate,
            status: 400,
            message: "XRPCNotSupported",
            detail: "XRPCNotSupported"
          },
          %AtMcp.Effects.Failure{
            kind: :indeterminate,
            status: 404,
            message: "Not Found",
            detail: nil
          },
          %AtMcp.Effects.Failure{
            kind: :indeterminate,
            status: 501,
            message: "Not Implemented",
            detail: nil
          }
        ],
        do: assert(Host.unsupported?(f), inspect(f))

    for f <- [
          %AtMcp.Effects.Failure{
            kind: :refused,
            status: 401,
            message: "Authentication Required",
            detail: "AuthMissing"
          },
          %AtMcp.Effects.Failure{
            kind: :refused,
            status: 401,
            message: "Authentication Required",
            detail: "AuthenticationRequired"
          },
          %AtMcp.Effects.Failure{
            kind: :refused,
            status: 403,
            message: "scope",
            detail: "ScopeMissing"
          },
          %AtMcp.Effects.Failure{
            kind: :refused,
            status: 403,
            message: "scope",
            detail: "InsufficientScope"
          },
          %AtMcp.Effects.Failure{kind: :indeterminate, status: 500, message: "boom", detail: nil},
          # A named not-found is the route answering.
          %AtMcp.Effects.Failure{
            kind: :refused,
            status: 404,
            message: "Space not found",
            detail: "SpaceNotFound"
          },
          %AtMcp.Effects.Failure{
            kind: :refused,
            status: 404,
            message: "Record not found",
            detail: "RecordNotFound"
          }
        ],
        do: refute(Host.unsupported?(f), inspect(f))
  end

  test "a host marked without Spaces by a call is so for ten minutes, then unknown again, so a host that gains Spaces serves them" do
    Host.mark("did:plc:host", false)
    assert Host.spaces?("did:plc:host") == false
    # As if the mark were ten minutes and a second old.
    :persistent_term.put(
      {Host, "did:plc:host"},
      {false, System.monotonic_time(:millisecond) - 601_000}
    )

    assert Host.spaces?("did:plc:host") == :unknown
    refute Host.none?("did:plc:host")
  end
end
