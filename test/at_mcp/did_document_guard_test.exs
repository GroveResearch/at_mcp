defmodule AtMcp.DidDocumentGuardTest do
  @moduledoc """
  A DID's document, and the account state its PDS gives, are fetched
  through the guard (`AtMcp.Spaces.Guard`): a DID comes from whoever wrote
  it, and a did:web (or a document's PDS) names any address it likes. The
  PLC directory is the operator's, trusted by name.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Actors
  alias AtMcp.Effects.Failure

  defmodule Stub do
    # A PLC directory, a did:web's site and a PDS on loopback. Every request
    # is told to the test, so a test can say none was sent.
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/plc/:did" do
      send(Application.fetch_env!(:at_mcp, :did_guard_test_owner), {:request, conn.request_path})

      case Application.get_env(:at_mcp, :did_guard_test_docs, %{})[did] do
        nil ->
          send_resp(conn, 404, "not found")

        :gone ->
          send_resp(conn, 410, "tombstoned")

        doc ->
          conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(doc))
      end
    end

    match _ do
      send(Application.fetch_env!(:at_mcp, :did_guard_test_owner), {:request, conn.request_path})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"id":"did:web:anything","active":true}))
    end
  end

  @plc "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"

  setup do
    {:ok, _} = Plug.Cowboy.http(Stub, [], port: 0, ref: :did_guard_stub)
    port = :ranch.get_port(:did_guard_stub)
    url = "http://localhost:#{port}"
    Application.put_env(:at_mcp, :did_guard_test_owner, self())
    # The directory on loopback, over http: reached only because it is trusted.
    Application.put_env(:at_mcp, :plc_url, url <> "/plc")

    on_exit(fn ->
      Plug.Cowboy.shutdown(:did_guard_stub)

      for k <- [:did_guard_test_owner, :did_guard_test_docs, :plc_url, :spaces_allow_http],
          do: Application.delete_env(:at_mcp, k)
    end)

    %{url: url, port: port}
  end

  test "a did:web naming a private or loopback address is refused, with nothing sent", ctx do
    for did <- [
          "did:web:10.0.0.5%3A8443:admin",
          "did:web:127.0.0.1%3A#{ctx.port}",
          "did:web:localhost%3A#{ctx.port}",
          "did:web:localhost%3A#{ctx.port}:user:alice",
          "did:web:169.254.169.254"
        ] do
      assert {:error, %Failure{kind: :refused, detail: :host_refused, message: message}} =
               Actors.did_document(did),
             did

      assert message =~ "public addresses only", did
      # Refused is not "no such DID", and not "couldn't check".
      refute message =~ "registered"
    end

    refute_received {:request, _}
  end

  test "a did:web whose decoded host or path would change the address is refused, with nothing sent",
       ctx do
    for did <- [
          # A path, user info, a query or a fragment smuggled into the host.
          "did:web:example.com%2F@127.0.0.1",
          "did:web:user%40localhost%3A#{ctx.port}",
          "did:web:example.com%3F.localhost",
          "did:web:example.com%23x",
          "did:web:%5B%3A%3A1%5D%3A#{ctx.port}",
          # A segment that climbs out of the path, or holds a separator.
          "did:web:example.com:..:x",
          "did:web:example.com:a%2Fb",
          "did:web:example.com:a%3Fb"
        ] do
      assert {:error, %Failure{kind: :refused, detail: :host_refused}} =
               Actors.did_document(did),
             did
    end

    refute_received {:request, _}
  end

  test "the PLC directory is trusted by name, and its 404 and 410 keep their answers" do
    Application.put_env(:at_mcp, :did_guard_test_docs, %{
      @plc => %{id: @plc, service: []},
      "did:plc:bbbbbbbbbbbbbbbbbbbbbbbb" => :gone
    })

    # On loopback and over http, as a box whose DNS answers 198.18.0.0/15
    # reaches it: the guard's address checks aren't made for it.
    assert {:ok, %{"id" => @plc}} = Actors.did_document(@plc)
    assert_received {:request, "/plc/" <> @plc}

    assert {:error,
            %Failure{
              detail: :no_such_did,
              message: "No DID did:plc:cccccccccccccccccccccccc is registered."
            }} =
             Actors.did_document("did:plc:cccccccccccccccccccccccc")

    assert {:error, %Failure{detail: :did_deactivated}} =
             Actors.did_document("did:plc:bbbbbbbbbbbbbbbbbbbbbbbb")
  end

  test "a did:web's site answering 404 or 410, or DNS having no name for it, is still a no" do
    # A lane's override lets localhost answer; the connection goes to the
    # address the guard checked.
    Application.put_env(:at_mcp, :spaces_allow_http, true)
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)

    Req.default_options(
      Keyword.put(previous, :adapter, fn req ->
        case {req.url.host, req.url.path} do
          {"127.0.0.1", "/gone/did.json"} -> {req, Req.Response.new(status: 410, body: "")}
          {"127.0.0.1", "/missing/did.json"} -> {req, Req.Response.new(status: 404, body: "")}
          {"127.0.0.1", "/list/did.json"} -> {req, Req.Response.new(status: 200, body: "[1]")}
          _ -> Req.Finch.run(req)
        end
      end)
    )

    assert {:error, %Failure{detail: :no_such_did, message: message}} =
             Actors.did_document("did:web:localhost:gone")

    assert message == "did:web:localhost:gone's website no longer serves its DID document."

    assert {:error, %Failure{detail: :no_such_did}} =
             Actors.did_document("did:web:localhost:missing")

    assert {:error, %Failure{detail: :account_unchecked}} =
             Actors.did_document("did:web:localhost:list")

    assert {:error, %Failure{detail: :no_such_did}} =
             Actors.did_document("did:web:nowhere.invalid")
  end

  test "an account's state is read from its document's PDS only through the guard", ctx do
    # A document naming a PDS on loopback: refused, so the state is unknown,
    # and nothing is sent there.
    doc = %{
      "id" => @plc,
      "service" => [
        %{
          "id" => "#atproto_pds",
          "type" => "AtprotoPersonalDataServer",
          "serviceEndpoint" => ctx.url
        }
      ]
    }

    assert AtMcp.Spaces.account_state(nil, doc) == "unknown"

    for pds <- ["https://10.0.0.5:8443", "https://[::ffff:127.0.0.1]:#{ctx.port}"] do
      assert AtMcp.Spaces.account_state(
               nil,
               put_in(doc, ["service"], [%{"id" => "#atproto_pds", "serviceEndpoint" => pds}])
             ) ==
               "unknown"
    end

    refute_received {:request, _}

    # The same PDS, on a lane whose override allows it, is read.
    Application.put_env(:at_mcp, :spaces_allow_http, true)
    assert AtMcp.Spaces.account_state(nil, doc) == "active"
    assert_received {:request, "/xrpc/com.atproto.sync.getRepoStatus"}
  end

  test "a did:plc whose identifier isn't one is refused, with nothing sent to the trusted directory" do
    for did <- [
          "did:plc:aaaa%2F..%2Fadmin",
          "did:plc:../../admin",
          "did:plc:AAAAAAAAAAAAAAAAAAAAAAAA"
        ] do
      assert {:error, %Failure{detail: :host_refused}} = Actors.did_document(did), did
    end

    refute_received {:request, _}
  end

  test "a principal's handle is looked up through the guard: its document and PDS can't point at a private address",
       ctx do
    alias AtMcp.MCP.PrincipalName

    # A did:web on loopback: the guard refuses it, with nothing sent.
    assert PrincipalName.lookup("did:web:localhost%3A#{ctx.port}", &PrincipalName.get_json/1) ==
             nil

    # One whose decoded host smuggles a path, query, user info or fragment,
    # even on a public host: refused before any fetch is asked for.
    test = self()

    asking = fn url ->
      send(test, {:asked, url})
      {:error, :not_here}
    end

    for did <- [
          "did:web:localhost%3A#{ctx.port}%2Finternal%2Fadmin%3Fx%3D",
          "did:web:example.com%2Finternal%3Fx%3D",
          "did:web:example.com%3Fx%3D",
          "did:web:user%40example.com",
          "did:web:example.com%23x"
        ] do
      assert PrincipalName.lookup(did, asking) == nil, did
    end

    refute_received {:asked, _}

    refute_received {:request, _}

    # A did:plc from the trusted directory whose document names a PDS on
    # loopback: the directory is asked, the PDS never is.
    principal = "did:plc:dddddddddddddddddddddddd"

    Application.put_env(:at_mcp, :did_guard_test_docs, %{
      principal => %{
        id: principal,
        alsoKnownAs: ["at://maya.test"],
        service: [
          %{
            id: "#atproto_pds",
            type: "AtprotoPersonalDataServer",
            serviceEndpoint: ctx.url <> "/bounce"
          }
        ]
      }
    })

    assert PrincipalName.lookup(principal, &PrincipalName.get_json/1) == nil
    assert_received {:request, "/plc/" <> ^principal}
    refute_received {:request, _}

    # The same, on a lane whose override allows loopback: the PDS is asked.
    Application.put_env(:at_mcp, :spaces_allow_http, true)
    assert PrincipalName.lookup(principal, &PrincipalName.get_json/1) == nil
    assert_received {:request, "/plc/" <> ^principal}
    assert_received {:request, "/bounce/xrpc/com.atproto.identity.resolveHandle"}
  end

  test "a principal's name is looked up with the guarded fetch when none is given", ctx do
    alias AtMcp.MCP.PrincipalName

    dir = Path.join(System.tmp_dir!(), "did-guard-named-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :state_home_path, Path.join(dir, "agent-state-spaces.json"))

    principal = "did:plc:eeeeeeeeeeeeeeeeeeeeeeee"

    on_exit(fn ->
      Application.delete_env(:at_mcp, :state_home_path)
      :persistent_term.erase({PrincipalName, principal})
      File.rm_rf!(dir)
    end)

    # The directory (trusted) names a PDS on loopback, which answers
    # anything with 200: an unguarded fetch would ask it.
    Application.put_env(:at_mcp, :did_guard_test_docs, %{
      principal => %{
        id: principal,
        alsoKnownAs: ["at://maya.test"],
        service: [
          %{id: "#atproto_pds", type: "AtprotoPersonalDataServer", serviceEndpoint: ctx.url}
        ]
      }
    })

    assert PrincipalName.named("did:plc:ffffffffffffffffffffffff", principal) == nil
    assert_received {:request, "/plc/" <> ^principal}
    refute_received {:request, _}
  end
end
