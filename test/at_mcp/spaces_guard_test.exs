defmodule AtMcp.SpacesGuardTest do
  @moduledoc """
  The guard on every fetch to an address someone else names
  (`AtMcp.Spaces.Guard`), and finding a group's host from its DID document
  (`AtMcp.Spaces.GroupHosts`).
  """
  use ExUnit.Case, async: false

  alias AtMcp.Spaces.{Guard, GroupHosts}

  defmodule Stub do
    # A PLC directory and a host: DID documents a test gives, an answer
    # larger than the cap, and a redirect.
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/big" do
      send_resp(conn, 200, ~s({"x":") <> String.duplicate("a", 300 * 1024) <> ~s("}))
    end

    get "/redirect" do
      conn |> put_resp_header("location", "http://127.0.0.1:9/elsewhere") |> send_resp(302, "")
    end

    get "/ok" do
      conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"ok":true}))
    end

    get "/xrpc/com.atproto.server.describeServer" do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"did":"did:web:host.test"}))
    end

    get "/plc/:did" do
      send(Application.fetch_env!(:at_mcp, :guard_test_owner), {:plc, did})

      case Application.get_env(:at_mcp, :guard_test_docs, %{})[did] do
        nil ->
          send_resp(conn, 404, "not found")

        doc ->
          conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(doc))
      end
    end
  end

  setup do
    {:ok, _} = Plug.Cowboy.http(Stub, [], port: 0, ref: :guard_stub)
    url = "http://localhost:#{:ranch.get_port(:guard_stub)}"
    Application.put_env(:at_mcp, :guard_test_owner, self())
    Application.put_env(:at_mcp, :plc_url, url <> "/plc")
    GroupHosts.forget_all()

    on_exit(fn ->
      Plug.Cowboy.shutdown(:guard_stub)
      GroupHosts.forget_all()

      for k <- [:guard_test_owner, :guard_test_docs, :plc_url, :spaces_allow_http, :group_host],
          do: Application.delete_env(:at_mcp, k)
    end)

    %{url: url}
  end

  test "public addresses are the ones outside every special-purpose range" do
    for ip <- [{8, 8, 8, 8}, {1, 1, 1, 1}, {2606, 0x4700, 0, 0, 0, 0, 0, 0x1111}],
        do: assert(Guard.public?(ip), inspect(ip))

    for ip <- [
          {127, 0, 0, 1},
          {10, 1, 2, 3},
          {172, 16, 0, 1},
          {172, 31, 255, 255},
          {192, 168, 1, 1},
          {169, 254, 169, 254},
          {100, 64, 0, 1},
          {0, 0, 0, 0},
          {224, 0, 0, 1},
          {255, 255, 255, 255},
          {198, 18, 0, 1},
          {192, 0, 2, 1},
          {0, 0, 0, 0, 0, 0, 0, 1},
          {0, 0, 0, 0, 0, 0, 0, 0},
          {0xFE80, 0, 0, 0, 0, 0, 0, 1},
          {0xFC00, 0, 0, 0, 0, 0, 0, 1},
          {0xFF02, 0, 0, 0, 0, 0, 0, 1},
          # IPv4-mapped loopback and private, and NAT64.
          {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
          {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001},
          {0x64, 0xFF9B, 0, 0, 0, 0, 0x0A00, 0x0001},
          {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1}
        ],
        do: refute(Guard.public?(ip), inspect(ip))
  end

  test "an address someone names is refused unless it is https and public, before any connection",
       ctx do
    for url <- [
          ctx.url <> "/ok",
          "https://127.0.0.1/xrpc/x",
          "https://localhost/xrpc/x",
          "https://10.0.0.1/xrpc/x",
          "https://[::1]/xrpc/x",
          "https://user:pw@example.org/xrpc/x",
          "ftp://example.org/x"
        ] do
      assert {:error, %AtMcp.Effects.Failure{detail: :address_refused}} =
               Guard.request(method: :get, url: url),
             url
    end
  end

  test "an operator's own address is trusted; a lane's override allows http and private ones; no redirect is followed, and an answer past its cap is refused",
       ctx do
    # Trusted: AT_MCP_GROUP_HOST, the PLC directory.
    assert {:ok, %{status: 200, body: %{"ok" => true}}} =
             Guard.request([method: :get, url: ctx.url <> "/ok"], trusted: true)

    Application.put_env(:at_mcp, :spaces_allow_http, true)
    assert {:ok, %{status: 200}} = Guard.request(method: :get, url: ctx.url <> "/ok")

    # The redirect is the answer, never followed.
    assert {:ok, %{status: 302}} = Guard.request(method: :get, url: ctx.url <> "/redirect")

    assert {:error, %AtMcp.Effects.Failure{detail: :answer_too_large}} =
             Guard.request(method: :get, url: ctx.url <> "/big")

    assert {:ok, %{status: 200}} =
             Guard.request([method: :get, url: ctx.url <> "/big"], cap: Guard.cap(:listing))
  end

  test "a group's host is its DID document's #atproto_pds, as an origin, and its describeServer's DID",
       ctx do
    group = "did:plc:groupguardxxxxxxxxxxxxxx"
    Application.put_env(:at_mcp, :spaces_allow_http, true)

    Application.put_env(:at_mcp, :guard_test_docs, %{
      group => %{
        id: group,
        alsoKnownAs: ["at://G.Host.Test"],
        service: [
          %{
            id: "#atproto_labeler",
            type: "AtprotoLabeler",
            serviceEndpoint: "https://elsewhere.test"
          },
          %{
            id: "#{group}#atproto_pds",
            type: "AtprotoPersonalDataServer",
            serviceEndpoint: ctx.url <> "/some/path/"
          }
        ]
      }
    })

    assert {:ok, host} = GroupHosts.of(group)
    assert host.url == ctx.url
    assert host.did == "did:web:host.test"
    assert host.handle == "g.host.test"
    assert host.ours == false
    assert GroupHosts.aud(host.did) == "did:web:host.test#atgrp"

    # Cached by the group's DID: the directory isn't asked again.
    assert_received {:plc, ^group}
    assert {:ok, ^host} = GroupHosts.of(group)
    refute_received {:plc, _}

    # Ours is the founding host, by origin.
    Application.put_env(:at_mcp, :group_host, ctx.url <> "/")
    assert GroupHosts.ours?(ctx.url)
    GroupHosts.forget(group)
    assert {:ok, %{ours: true}} = GroupHosts.of(group)
  end

  test "a group whose host can't be found says why, and that is kept for a while" do
    Application.put_env(:at_mcp, :spaces_allow_http, true)
    none = "did:plc:nonexxxxxxxxxxxxxxxxxxxx"
    other = "did:plc:otherdocxxxxxxxxxxxxxxxx"
    bare = "did:plc:barexxxxxxxxxxxxxxxxxxxx"

    Application.put_env(:at_mcp, :guard_test_docs, %{
      other => %{id: "did:plc:someoneelsexxxxxxxxxxxx", service: []},
      bare => %{
        id: bare,
        service: [%{id: "#atproto_pds", type: "Other", serviceEndpoint: "https://x.test"}]
      }
    })

    for {did, why} <- [
          {none, "no DID document is registered"},
          {other, "isn't its own"},
          {bare, "names no host"},
          {"did:web:host.test:path", "with a path"},
          {"did:key:z6Mk", "isn't a did:plc or did:web"}
        ] do
      assert {:error, %AtMcp.Effects.Failure{detail: :group_unresolvable, message: message}} =
               GroupHosts.of(did)

      assert message =~ why
    end

    # Negative cache: the directory isn't asked again right away.
    _ = receive_plc()
    assert {:error, _} = GroupHosts.of(none)
    refute_received {:plc, _}
  end

  test "a DID document naming a private or http host is refused without the lane's override" do
    group = "did:plc:privatehostxxxxxxxxxxxxx"

    Application.put_env(:at_mcp, :guard_test_docs, %{
      group => %{
        id: group,
        service: [
          %{
            id: "#atproto_pds",
            type: "AtprotoPersonalDataServer",
            serviceEndpoint: "http://10.0.0.5"
          }
        ]
      }
    })

    assert {:error, %AtMcp.Effects.Failure{detail: :address_refused}} = GroupHosts.of(group)
  end

  test "a host's answer that says the group may have left is the one that resolves again" do
    alias AtMcp.Effects.Failure

    for f <- [
          Failure.new(:refused, detail: "GroupNotFound"),
          Failure.new(:refused, status: 404),
          Failure.new(:refused, detail: "RepoNotFound"),
          Failure.new(:refused, detail: "AccountDeactivated"),
          Failure.new(:indeterminate, detail: :connection_refused),
          Failure.new(:refused, detail: :no_such_host)
        ],
        do: assert(GroupHosts.moved?(f), inspect(f))

    for f <- [
          Failure.new(:refused, detail: "InvalidInvite"),
          Failure.new(:refused, status: 403, detail: "Forbidden"),
          Failure.new(:indeterminate, detail: :transport)
        ],
        do: refute(GroupHosts.moved?(f), inspect(f))
  end

  defp receive_plc(acc \\ []) do
    receive do
      {:plc, did} -> receive_plc([did | acc])
    after
      0 -> acc
    end
  end
end
