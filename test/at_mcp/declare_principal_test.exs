defmodule AtMcp.DeclarePrincipalTest do
  @moduledoc """
  An account naming its own principal (`declare_principal`, the town PDS's
  `declarePrincipal`), signed with the account's own key as its root (the
  Spaces helper's `key.request`, a function here), and recorded at once.
  The AppView and the PDS's reads are a stub HTTP client; DID documents come
  from a stand-in PLC directory.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.Spaces

  @me "did:plc:agentxxxxxxxxxxxxxxxxxxx"
  @boss "did:plc:bossxxxxxxxxxxxxxxxxxxxx"
  @other "did:plc:otherxxxxxxxxxxxxxxxxxxx"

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
               "status" => "full",
               "declaredAt" => "2026-12-02T16:00:00.000Z"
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
            {:at_mcp, :plc_url},
            {:at_mcp, :keys_dir}
          ],
          do: {app, key, Application.fetch_env(app, key)}

    Application.put_env(:proto_rune, :http_client, HTTP)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :plc_url, ctx.plc)
    Application.put_env(:at_mcp, :declare_test_owner, self())

    # The account's own key on this installation: its root.
    keys = Path.join(System.tmp_dir!(), "declare-keys-#{System.unique_integer([:positive])}")
    Application.put_env(:at_mcp, :keys_dir, keys)
    File.write!(Spaces.key_path(@me), "{}")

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

  # The Spaces helper's root-signed call: told to the test, answered as the
  # test says.
  defp helper do
    owner = self()

    fn "key.request", params ->
      send(owner, {:root, params})
      {status, body} = Application.get_env(:at_mcp, :declare_test_answer)
      {:ok, %{"status" => status, "body" => body}}
    end
  end

  defp declare(session, principal) do
    with {:ok, checked} <- Spaces.declare_check(session, principal),
         do: Spaces.write_declaration(session, Map.put(checked, :helper, helper()))
  end

  defp rooted do
    for {:root, params} <- receive_all_root(), do: params
  end

  defp receive_all_root(acc \\ []) do
    receive do
      {:root, _} = r -> receive_all_root([r | acc])
    after
      0 -> Enum.reverse(acc)
    end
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

  test "declares a principal named by handle, signed with the account's own key, recorded at once",
       ctx do
    answer(200, %{"did" => @me, "principal" => @boss})

    assert {:ok, result} = declare(ctx.session, "@boss.test")

    assert result.principal == @boss
    assert result.principal_handle == "boss.test"
    assert result.status == "full"
    assert result.cancel_until == nil

    # One call, to the account's own PDS, signed by its key (the helper's
    # key.request), with the principal's DID; nothing through the session.
    key_file = Spaces.key_path(@me)

    assert [
             %{
               keyFile: ^key_file,
               url: url,
               body: %{"principal" => @boss},
               claims: %{"principal" => @boss}
             }
           ] = rooted()

    assert url == "https://pds.delve.town/xrpc/town.delve.agent.declarePrincipal"
    assert [] = sent("declarePrincipal")

    text = AtMcp.Reading.written("declare_principal", Jason.decode!(Jason.encode!(result)))
    assert text =~ "Declared @boss.test (#{@boss}) as this account's principal: recorded now"
    assert text =~ "this account's identity now says it is that principal's agent"
    refute text =~ ~r/provisional:|cancel/i
  end

  test "with a key made from the password, the PDS declares provisionally, and the result says so",
       ctx do
    answer(200, %{"did" => @me, "principal" => @boss, "cancelUntil" => "2030-12-03T21:00:00.000Z"})

    assert {:ok, result} = declare(ctx.session, "@boss.test")
    assert result.status == "provisional"
    assert result.cancel_until == "2030-12-03T21:00:00.000Z"

    text = AtMcp.Reading.written("declare_principal", Jason.decode!(Jason.encode!(result)))
    assert text =~ "@boss.test (#{@boss}) is this account's principal, provisionally"
    assert text =~ "can cancel it at least until 2030-12-03T21:00:00.000Z"
    assert text =~ "You can keep posting and using Spaces meanwhile"

    assert text =~
             "appears after the window ends (cancel_until), unless the account's password holder cancels it"

    refute text =~ "recorded now"

    # The PDS saying it confirmed wins over a window it also names.
    answer(200, %{
      "did" => @me,
      "principal" => @boss,
      "cancelUntil" => "2030-12-03T21:00:00.000Z",
      "confirmed" => true
    })

    assert {:ok, %{status: "full", cancel_until: nil}} = declare(ctx.session, "@boss.test")
  end

  test "a principal named by DID is sent as given, with the handle its DID document names, checked",
       ctx do
    answer(200, %{"did" => @me, "principal" => @boss})

    assert {:ok, %{principal: @boss, principal_handle: "boss.test"}} =
             declare(ctx.session, @boss)

    # The handle is looked up only to check it names the DID; the DID is sent.
    assert [%{body: %{"principal" => @boss}}] = rooted()
  end

  test "each of the PDS's refusals is said with its code and what would change it", ctx do
    cases = [
      {"EndorsementRequired", "principal_not_endorsed", "endorse_agent with this account's DID"},
      {"EndorsementUnconfirmed", "endorsement_unconfirmed", "Trying again later is safe"},
      {"PrincipalRecorded", "principal_recorded", "names one principal at a time"},
      {"ApprovalRequired", "principal_approval_required",
       "already has a full principal, and adding"},
      {{403, "NotPrincipal"}, "declare_not_principal", "isn't a full principal of this one"},
      {"TooManyPrincipals", "too_many_principals", "already has 8 principals"},
      {"AgentOfPresent", "agent_of_present", "already names a principal"},
      {"AgentStopped", "agent_stopped", "this account is stopped"},
      {"PrincipalInactive", "principal_not_active", "isn't an active did:plc account"},
      {"PrincipalTooNew", "principal_too_new", "less than 7 days old"},
      {"DeclarationLimit", "declaration_limit", "at most once a day"},
      {"InvalidPrincipal", "invalid_principal", "one of its own agents"},
      {"PlcKeyMissing", "plc_key_missing", "can't sign a PLC update"},
      {{501, "MethodNotImplemented"}, "declaration_not_served", "doesn't offer declarePrincipal"},
      {{429, "RateLimitExceeded"}, "declaration_limit", "limiting declarations"},
      {{403, "RootCredentialRequired"}, "root_credential_required",
       "needs this account's root credential"},
      {{401, "InvalidToken"}, "root_key_refused", "didn't accept this account's key"},
      {{409, "DeclarationConflict"}, "declaration_conflict",
       "nothing was recorded. Trying again is safe"}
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

  test "a key-signed call whose outcome isn't known is indeterminate; any 401 refuses the key, not the session",
       ctx do
    for status <- [500, 502] do
      answer(status, %{"error" => "InternalServerError", "message" => "plc timed out"})

      assert {:error, %Failure{kind: :indeterminate, message: message}} =
               declare(ctx.session, @boss),
             "#{status}"

      refute message =~ "Nothing changed"
    end

    # Any 401 to the key-signed request is the key's refusal: never a
    # session to refresh or sign in again.
    for name <- ["InvalidToken", "invalid_dpop_proof", "UseDpopNonce"] do
      answer(401, %{"error" => name, "message" => "nope"})

      assert {:error, %Failure{kind: :refused, detail: :root_key_refused}} =
               declare(ctx.session, @boss),
             name
    end
  end

  # A root-key token minted in the same whole second as a credentials
  # cutoff is refused as revoked (401 ExpiredToken): after at least a
  # second a fresh token is minted and the call made once more, and only
  # once.
  test "a token refused in a cutoff's second is minted again after a second, once", ctx do
    owner = self()
    {:ok, answers} = Agent.start_link(fn -> [] end)

    helper = fn "key.request", params ->
      send(owner, {:root, params})

      case Agent.get_and_update(answers, fn [a | rest] -> {a, rest} end) do
        {status, body} -> {:ok, %{"status" => status, "body" => body}}
      end
    end

    sleep = fn ms -> send(owner, {:slept, ms}) end
    expired = {401, %{"error" => "ExpiredToken", "message" => "This session was revoked"}}

    Agent.update(answers, fn _ -> [expired, {200, %{"did" => @me, "principal" => @boss}}] end)
    {:ok, checked} = Spaces.declare_check(ctx.session, @boss)

    assert {:ok, %{status: "full"}} =
             Spaces.write_declaration(
               ctx.session,
               Map.merge(checked, %{helper: helper, sleep: sleep})
             )

    assert_received {:slept, ms} when ms >= 1_000
    assert [_, _] = rooted()

    # Refused again: the refusal stands, with no third try.
    Agent.update(answers, fn _ -> [expired, expired, {200, %{}}] end)

    assert {:error, %Failure{kind: :refused, detail: :root_key_refused}} =
             Spaces.write_declaration(
               ctx.session,
               Map.merge(checked, %{helper: helper, sleep: sleep})
             )

    assert [_, _] = rooted()

    # Any other 401 isn't tried again.
    Agent.update(answers, fn _ -> [{401, %{"error" => "InvalidToken"}}, {200, %{}}] end)

    assert {:error, %Failure{detail: :root_key_refused}} =
             Spaces.write_declaration(
               ctx.session,
               Map.merge(checked, %{helper: helper, sleep: sleep})
             )

    assert [_] = rooted()
  end

  test "an identity that already names the principal is said plainly, as nothing to do", ctx do
    answer(400, %{"error" => "AgentOfPresent", "message" => "agent-of already present"})

    Application.put_env(:at_mcp, :declare_test_docs, %{
      @me => ["at://agent.test", "https://ident.link/agent-of/" <> @boss],
      @boss => ["at://boss.test"]
    })

    assert {:ok, %{status: "already_named"} = result} = declare(ctx.session, "@boss.test")

    text = AtMcp.Reading.written("declare_principal", Jason.decode!(Jason.encode!(result)))

    assert text =~
             "Your identity already names @boss.test (#{@boss}) as your principal; nothing to do, and the PDS recorded nothing new."

    # Naming someone else: still the PDS's refusal.
    Application.put_env(:at_mcp, :declare_test_docs, %{
      @me => ["at://agent.test", "https://ident.link/agent-of/" <> @other],
      @boss => ["at://boss.test"]
    })

    assert {:error, %Failure{detail: :agent_of_present}} = declare(ctx.session, "@boss.test")
  end

  # B2: an account with a full principal meets
  # ApprovalRequired for a declaration of its own, its own principal
  # included: that one is nothing to do; another is the refusal.
  test "ApprovalRequired for the principal the identity already names is nothing to do", ctx do
    answer(400, %{"error" => "ApprovalRequired", "message" => "approval required"})

    Application.put_env(:at_mcp, :declare_test_docs, %{
      @me => ["at://agent.test", "https://ident.link/agent-of/" <> @boss],
      @boss => ["at://boss.test"]
    })

    assert {:ok, %{status: "already_named"}} = declare(ctx.session, "@boss.test")

    Application.put_env(:at_mcp, :declare_test_docs, %{
      @me => ["at://agent.test", "https://ident.link/agent-of/" <> @other],
      @boss => ["at://boss.test"]
    })

    assert {:error, %Failure{detail: :principal_approval_required, message: message}} =
             declare(ctx.session, "@boss.test")

    assert message =~ "Ask your principal to add @boss.test (#{@boss}) from its own account"
  end

  # B2: a principal the account already has is answered as a success with
  # that link's time (cancelUntil, else when it became full or was made).
  # A time already past is no new declaration, never "provisional".
  test "a declaration the PDS already had is said as nothing new, not as a fresh window", ctx do
    answer(200, %{"did" => @me, "principal" => @boss, "cancelUntil" => "2026-11-01T00:00:00.000Z"})

    assert {:ok, %{status: "already_recorded", cancel_until: nil} = result} =
             declare(ctx.session, "@boss.test")

    text = AtMcp.Reading.written("declare_principal", Jason.decode!(Jason.encode!(result)))
    assert text =~ "@boss.test (#{@boss}) is already this account's principal at its PDS"
    refute text =~ ~r/provisional|cancel/i
  end

  test "a principal already recorded is said with where the declaration stands", ctx do
    answer(400, %{"error" => "PrincipalRecorded"})

    assert {:error, %Failure{detail: :principal_recorded, message: message}} =
             declare(ctx.session, @boss)

    assert message =~ "Its principal is #{@boss}, full"
    assert [{:get, _, headers, _}] = sent("getDeclaration")
    refute Map.has_key?(headers, "atproto-proxy")
  end

  test "without the account's own key here, nothing is sent, and it says which credential is needed",
       ctx do
    File.rm!(Spaces.key_path(@me))

    assert {:error, %Failure{detail: :root_credential_required, message: message} = failure} =
             declare(ctx.session, @boss)

    assert message =~ "Nothing was sent."

    assert message =~
             "Naming your principal changes your identity, so it needs this account's root credential: its own key (pair it, or run at_mcp-accounts own-key NAME). An app password can't."

    assert [] = rooted()

    {_text, response} = text({:error, failure})
    assert response.structuredContent.code == "root_credential_required"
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
    assert [] = rooted()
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
    assert [%{url: "https://pds.staging.example/xrpc/" <> _}] = rooted()

    # Another InvalidRequest stays the PDS's own answer.
    answer(400, %{"error" => "InvalidRequest", "message" => "Input/principal must be a did"})

    assert {:error, %Failure{detail: detail}} = declare(elsewhere, @boss)
    refute detail == :declaration_not_served
  end

  test "a principal's handle is said only where it resolves back to its DID", ctx do
    answer(200, %{"did" => @me, "principal" => @boss})
    Application.put_env(:at_mcp, :declare_test_handles, %{"boss.test" => @other})

    assert {:ok, %{principal: @boss, principal_handle: nil}} = declare(ctx.session, @boss)
  end
end
