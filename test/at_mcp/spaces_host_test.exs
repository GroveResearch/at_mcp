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

    assert text =~ "Notes: none: this account's host serves no Spaces (see Spaces)."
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
end
