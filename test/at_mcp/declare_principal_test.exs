defmodule AtMcp.DeclarePrincipalTest do
  @moduledoc """
  An account naming its own principal (`declare_principal`, the town PDS's
  `declarePrincipal`) from an app-password session, and the endorsement it
  needs first (`endorse_agent`, for an agent whose identity names no
  principal yet). The PDS and the AppView are a stub HTTP client that
  records each request; DID documents come from a stand-in PLC directory.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.Spaces

  @me "did:plc:agentxxxxxxxxxxxxxxxxxxx"
  @boss "did:plc:bossxxxxxxxxxxxxxxxxxxxx"
  @other "did:plc:otherxxxxxxxxxxxxxxxxxxx"
  @cancel_until "2026-12-03T16:00:00.000Z"

  defmodule PLC do
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/:did" do
      case Application.get_env(:at_mcp, :declare_test_docs, %{})[did] do
        nil ->
          send_resp(conn, 404, "")

        aka ->
          doc = %{"id" => did, "alsoKnownAs" => aka, "service" => [], "verificationMethod" => []}

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(doc))
      end
    end
  end

  defmodule HTTP do
    def request(method, url, opts) do
      owner = Application.fetch_env!(:at_mcp, :declare_test_owner)
      headers = Map.new(Keyword.get(opts, :headers, []), fn {k, v} -> {String.downcase(k), v} end)
      send(owner, {:request, method, url, headers, Keyword.get(opts, :json)})

      {status, body} =
        cond do
          url =~ "com.atproto.identity.resolveHandle" ->
            handle = URI.decode_query(URI.parse(url).query || "")["handle"]

            case Application.get_env(:at_mcp, :declare_test_handles, %{})[handle] do
              nil -> {400, %{"error" => "HandleNotFound"}}
              did -> {200, %{"did" => did}}
            end

          url =~ "town.delve.agent.declarePrincipal" ->
            Application.get_env(:at_mcp, :declare_test_answer)

          url =~ "town.delve.agent.getDeclaration" ->
            {200,
             %{
               "principal" => "did:plc:bossxxxxxxxxxxxxxxxxxxxx",
               "status" => "provisional",
               "declaredAt" => "2026-12-02T16:00:00.000Z",
               "cancelUntil" => "2026-12-03T16:00:00.000Z"
             }}

          true ->
            {404, %{"error" => "NotFound"}}
        end

      {:ok,
       %Req.Response{
         status: status,
         headers: %{"content-type" => ["application/json"]},
         body: Jason.encode!(body)
       }}
    end
  end

  setup_all do
    {:ok, _} = Plug.Cowboy.http(PLC, [], port: 0, ref: :declare_test_plc)
    on_exit(fn -> Plug.Cowboy.shutdown(:declare_test_plc) end)
    %{plc: "http://localhost:#{:ranch.get_port(:declare_test_plc)}"}
  end

  setup ctx do
    saved =
      for {app, key} <- [
            {:proto_rune, :http_client},
            {:at_mcp, :network},
            {:at_mcp, :plc_url}
          ],
          do: {app, key, Application.fetch_env(app, key)}

    Application.put_env(:proto_rune, :http_client, HTTP)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :plc_url, ctx.plc)
    Application.put_env(:at_mcp, :declare_test_owner, self())

    Application.put_env(:at_mcp, :declare_test_docs, %{
      @me => ["at://agent.test"],
      @boss => ["at://boss.test"]
    })

    Application.put_env(:at_mcp, :declare_test_handles, %{
      "agent.test" => @me,
      "boss.test" => @boss
    })

    on_exit(fn ->
      for {app, key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(app, key, v)
          :error -> Application.delete_env(app, key)
        end
      end

      for k <- [
            :declare_test_owner,
            :declare_test_docs,
            :declare_test_handles,
            :declare_test_answer
          ],
          do: Application.delete_env(:at_mcp, k)
    end)

    %{
      session: %ProtoRune.Atproto.Session{
        did: @me,
        handle: "agent.test",
        access_jwt: "app-password-jwt",
        refresh_jwt: "unused",
        service_url: "https://pds.delve.town/xrpc"
      }
    }
  end

  defp answer(status, body),
    do: Application.put_env(:at_mcp, :declare_test_answer, {status, body})

  defp declare(session, principal) do
    with {:ok, checked} <- Spaces.declare_check(session, principal),
         do: Spaces.write_declaration(session, checked)
  end

  defp sent(fragment) do
    for {:request, method, url, headers, json} <- receive_all(),
        url =~ fragment,
        do: {method, url, headers, json}
  end

  defp receive_all(acc \\ []) do
    receive do
      {:request, _, _, _, _} = r -> receive_all([r | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp text(result) do
    {:ok, %{content: [%{text: text}]} = response, :state} =
      AtMcp.MCP.Tools.respond(result, :state)

    {text, response}
  end

  test "declares a principal named by handle, from the app-password session, as provisional",
       ctx do
    answer(200, %{"did" => @me, "principal" => @boss, "cancelUntil" => @cancel_until})

    assert {:ok, result} = declare(ctx.session, "@boss.test")

    assert result.principal == @boss
    assert result.principal_handle == "boss.test"
    assert result.status == "provisional"
    assert result.cancel_until == @cancel_until

    # One POST to the account's own PDS with the principal's DID, its own
    # bearer token, and no atproto-proxy: the PDS serves the route itself.
    assert [{:post, url, headers, body}] = sent("declarePrincipal")
    assert url == "https://pds.delve.town/xrpc/town.delve.agent.declarePrincipal"
    assert Jason.decode!(Jason.encode!(body)) == %{"principal" => @boss}
    assert headers["authorization"] == "Bearer app-password-jwt"
    refute Map.has_key?(headers, "atproto-proxy")

    text = AtMcp.Reading.written("declare_principal", Jason.decode!(Jason.encode!(result)))
    assert text =~ "Declared @boss.test (#{@boss}) as this account's principal. It is provisional"
    assert text =~ "can cancel it at least until #{@cancel_until}"
    assert text =~ "once the account's email is confirmed"
    assert text =~ "confirmDeclaration"
    assert text =~ "every app password of this account ends"
    assert text =~ "getDeclaration"
    refute text =~ "declare_principal again"
  end

  test "a principal named by DID is sent as given, with the handle its DID document names, checked",
       ctx do
    answer(200, %{"did" => @me, "principal" => @boss, "cancelUntil" => @cancel_until})

    assert {:ok, %{principal: @boss, principal_handle: "boss.test"}} =
             declare(ctx.session, @boss)

    # The handle is looked up only to check it names the DID; the DID is sent.
    assert [{:post, _, _, body}] = sent("declarePrincipal")
    assert Jason.decode!(Jason.encode!(body)) == %{"principal" => @boss}
  end

  test "each of the PDS's refusals is said with its code and what would change it", ctx do
    cases = [
      {"EndorsementRequired", "principal_not_endorsed", "endorse_agent with this account's DID"},
      {"EndorsementUnconfirmed", "endorsement_unconfirmed", "Trying again later is safe"},
      {"PrincipalRecorded", "principal_recorded", "never replaces one"},
      {"AgentOfPresent", "agent_of_present", "already names a principal"},
      {"AgentStopped", "agent_stopped", "this account is stopped"},
      {"PrincipalInactive", "principal_not_active", "isn't an active did:plc account"},
      {"PrincipalTooNew", "principal_too_new", "less than 7 days old"},
      {"DeclarationLimit", "declaration_limit", "at most once a day"},
      {"InvalidPrincipal", "invalid_principal", "one of its own agents"},
      {"PlcKeyMissing", "plc_key_missing", "can't sign a PLC update"},
      {{501, "MethodNotImplemented"}, "declaration_not_served", "doesn't offer declarePrincipal"},
      {{429, "RateLimitExceeded"}, "declaration_limit", "limiting declarations"}
    ]

    for {name, code, said} <- cases do
      {status, name} = if is_tuple(name), do: name, else: {400, name}
      answer(status, %{"error" => name, "message" => "the PDS's own words"})

      assert {:error, %Failure{kind: :refused, message: message} = failure} =
               declare(ctx.session, @boss),
             name

      assert message =~ "Nothing changed: "
      assert message =~ said, name
      assert Atom.to_string(failure.detail) == code

      {text, response} = text({:error, failure})
      assert response.isError
      assert response.structuredContent.code == code
      assert text =~ said
    end
  end

  test "a principal already recorded is said with where the declaration stands", ctx do
    answer(400, %{"error" => "PrincipalRecorded"})

    assert {:error, %Failure{detail: :principal_recorded, message: message}} =
             declare(ctx.session, @boss)

    assert message =~ "Its principal is #{@boss}, provisional"
    assert message =~ "cancel until #{@cancel_until}"
    assert [{:get, _, headers, _}] = sent("getDeclaration")
    refute Map.has_key?(headers, "atproto-proxy")
  end

  test "a sign-in the PDS won't take for it says to use an app password", ctx do
    answer(403, %{"error" => "InsufficientScope"})

    assert {:error, %Failure{detail: :declaration_not_allowed, message: message}} =
             declare(ctx.session, @boss)

    assert message =~ "app password"
  end

  test "refused off the delve network, and for this account itself, with nothing sent", ctx do
    Application.put_env(:at_mcp, :network, :bluesky)

    assert {:error, %Failure{kind: :refused, detail: :spaces_not_served, message: message}} =
             declare(ctx.session, @boss)

    assert message =~ "Nothing was sent"
    assert message =~ "delve.town"

    Application.put_env(:at_mcp, :network, :delve)

    assert {:error, %Failure{detail: :invalid_principal, message: itself}} =
             declare(ctx.session, @me)

    assert itself =~ "this account itself"
    assert [] = sent("declarePrincipal")
  end

  test "an account whose PDS isn't the town's is told its PDS doesn't offer it", ctx do
    # Not judged from the PDS's address: a staging or self-hosted copy of the
    # town's PDS is called as pds.delve.town is.
    elsewhere = %{ctx.session | service_url: "https://pds.staging.example/xrpc"}

    answer(400, %{
      "error" => "InvalidRequest",
      "message" => "No service configured for town.delve.agent.declarePrincipal"
    })

    assert {:error, %Failure{detail: :declaration_not_served, message: message}} =
             declare(elsewhere, @boss)

    assert message =~ "Nothing changed"
    assert message =~ "doesn't offer declarePrincipal"
    assert [{:post, "https://pds.staging.example/xrpc/" <> _, _, _}] = sent("declarePrincipal")

    # Another InvalidRequest stays the PDS's own answer.
    answer(400, %{"error" => "InvalidRequest", "message" => "Input/principal must be a did"})

    assert {:error, %Failure{detail: detail}} = declare(elsewhere, @boss)
    refute detail == :declaration_not_served
  end

  test "a principal's handle is said only where it resolves back to its DID", ctx do
    answer(200, %{"did" => @me, "principal" => @boss, "cancelUntil" => @cancel_until})
    Application.put_env(:at_mcp, :declare_test_handles, %{"boss.test" => @other})

    assert {:ok, %{principal: @boss, principal_handle: nil}} = declare(ctx.session, @boss)
  end

  describe "endorse_agent, ahead of a declaration" do
    setup ctx do
      %ProtoRune.Atproto.Session{} = session = ctx.session
      principal = %{session | did: @boss, handle: "boss.test"}

      :persistent_term.put(
        {Spaces, :principal_of, @boss},
        {:ok, "did:plc:nobodyxxxxxxxxxxxxxxxxxx"}
      )

      on_exit(fn -> :persistent_term.erase({Spaces, :principal_of, @boss}) end)
      %{principal: principal}
    end

    test "passes an agent whose identity names no principal yet, with its handle", ctx do
      assert {:ok, %{agent: @me, handle: "agent.test"}} = Spaces.endorse_check(ctx.principal, @me)
    end

    test "names the agent by a handle it claims only where that handle resolves to it", ctx do
      Application.put_env(:at_mcp, :declare_test_docs, %{@me => ["at://trusted.test"]})
      Application.put_env(:at_mcp, :declare_test_handles, %{"trusted.test" => @other})

      assert {:ok, %{agent: @me, handle: nil}} = Spaces.endorse_check(ctx.principal, @me)
    end

    test "passes an agent whose identity names this account", ctx do
      Application.put_env(:at_mcp, :declare_test_docs, %{
        @me => ["at://agent.test", "https://ident.link/agent-of/" <> @boss]
      })

      assert {:ok, %{agent: @me}} = Spaces.endorse_check(ctx.principal, @me)
    end

    test "refuses an agent whose identity names anyone else, beside this account or not", ctx do
      for aka <- [
            ["https://ident.link/agent-of/" <> @other],
            ["https://ident.link/agent-of/" <> @boss, "https://ident.link/agent-of/" <> @other]
          ] do
        Application.put_env(:at_mcp, :declare_test_docs, %{@me => aka})

        assert {:error, %Failure{kind: :refused, detail: :not_agent_of, message: message}} =
                 Spaces.endorse_check(ctx.principal, @me)

        assert message =~ "names #{@other} as its principal"
        refute message =~ @boss
      end
    end

    test "its result says the endorsement is public, what it allows, and how to withdraw it" do
      text =
        AtMcp.Reading.written("endorse_agent", %{
          "agent" => @me,
          "handle" => "agent.test",
          "uri" => "at://#{@boss}/link.ident.endorsement/#{@me}"
        })

      assert text =~ "Endorsed @agent.test (#{@me})"
      assert text =~ "The endorsement is public"
      assert text =~ "name this one as its principal (declare_principal)"
      assert text =~ "Deleting the record withdraws it"
    end
  end
end
