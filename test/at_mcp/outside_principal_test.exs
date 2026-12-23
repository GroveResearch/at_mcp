defmodule AtMcp.OutsidePrincipalTest do
  @moduledoc """
  A principal hosted outside the town lists, stops, starts and signs out its
  agents (at_mcp#623): its own server issues a service token, and the town PDS
  gets the call with that token alone. Two servers on localhost stand in for
  the two.
  """
  # Sets the network and the town PDS.
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.MCP.Tools
  alias AtMcp.Spaces
  alias AtMcp.Test.FakePDS

  @me "did:plc:self"
  @agent "did:plc:newagentxxxxxxxxxxxxxxxx"
  @mint "com.atproto.server.getServiceAuth"
  @describe_server "com.atproto.server.describeServer"
  @list "town.delve.agent.listAgents"
  @revoke "town.delve.agent.revokeSessions"
  @start "town.delve.agent.startAgent"

  setup do
    keys = [:network, :town_pds_did, :town_pds_url]
    previous = for key <- keys, do: {key, Application.fetch_env(:at_mcp, key)}

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:at_mcp, key, value)
          :error -> Application.delete_env(:at_mcp, key)
        end
      end
    end)

    Application.put_env(:at_mcp, :network, :delve)
    :ok
  end

  # The account's own server, and the town PDS; `home` and `town` add to
  # what each answers.
  defp servers(home \\ %{}, town \\ %{}) do
    {session, home_pds} =
      FakePDS.start(
        answers:
          Map.merge(
            %{
              @describe_server => {200, %{did: "did:web:elsewhere.test"}}
            },
            home
          )
      )

    listed = %{
      agents: [
        %{did: @agent, handle: "helper.test", status: "active", principal: @me, depth: 1}
      ]
    }

    {town_session, town_pds} =
      FakePDS.start(answers: Map.merge(%{@list => {200, listed}}, town))

    port = URI.parse(town_session.service_url).port
    did = "did:web:127.0.0.1%3A#{port}"
    Application.put_env(:at_mcp, :town_pds_did, did)
    # A port an earlier test's server had: what it said of itself is kept.
    base = String.replace_suffix(session.service_url, "/xrpc", "")
    :persistent_term.erase({Spaces, :service_did, base})

    %{session: session, home: home_pds, town: town_pds, town_did: did}
  end

  defp agent_calls(pds),
    do: pds |> FakePDS.methods() |> Enum.filter(&String.starts_with?(&1, "town.delve.agent."))

  defp said(failure) do
    {:ok, answer, _} = Tools.respond({:error, failure}, %{})
    answer.structuredContent
  end

  test "each call goes to the town PDS, with a token its own server issued for that call" do
    s = servers()

    assert {:ok, %{count: 1, agents: [%{did: @agent, state: "active"}]}} =
             Spaces.get_my_agents(s.session)

    # An agent paired with a moment ago can be missing: said, with what works.
    assert {:ok, %{list_note: note} = listed} = Spaces.get_my_agents(s.session)
    assert note =~ "stop_agent works for it all the same"
    text = AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(%{listed | agents: [], count: 0})))
    assert to_string(text) =~ "stop_agent works for it all the same"

    assert {:ok, %{revoked: true, state: "stopped"}} = Spaces.stop_agent(s.session, @agent)
    assert {:ok, %{state: "active"}} = Spaces.start_agent(s.session, @agent)
    assert {:ok, %{revoked: true}} = Spaces.revoke_agent_sessions(s.session, @agent)

    # Nothing to its own server but the request for each token.
    assert agent_calls(s.home) == []
    town = Agent.get(s.town, & &1.calls)
    assert Enum.uniq(Enum.map(town, & &1.method)) |> Enum.sort() == [@list, @revoke, @start]
    # The town PDS never sees the account's own session: each call has the
    # token issued for it.
    for call <- town do
      assert "Bearer " <> token = call.authorization

      assert %{"iss" => @me, "lxm" => lxm, "aud" => aud} =
               AtMcp.Test.ServiceToken.claims(token)

      assert lxm == call.method and aud == s.town_did <> "#atproto_pds"
    end

    # The stop as a stop; the sign-out keeps the login key.
    assert Enum.map(FakePDS.sent(s.town, @revoke), & &1.body) == [
             %{"did" => @agent},
             %{"did" => @agent, "keepLoginKey" => true}
           ]

    assert [%{body: %{"did" => @agent}}] = FakePDS.sent(s.town, @start)

    # A new token per call, for that method and the town PDS, 60 seconds.
    minted =
      for %{query: %{"lxm" => "town.delve.agent." <> _} = q} <- FakePDS.sent(s.home, @mint), do: q

    assert Enum.map(minted, & &1["lxm"]) == Enum.map(town, & &1.method)
    assert Enum.uniq(Enum.map(minted, & &1["aud"])) == [s.town_did <> "#atproto_pds"]
    now = System.system_time(:second)
    assert Enum.all?(minted, &(String.to_integer(&1["exp"]) in (now - 30)..(now + 61)))
  end

  test "a host that refuses the token: said as that, nothing sent, and a way that works" do
    refusal = {400, %{error: "InvalidRequest", message: "not allowed for this method"}}
    s = servers(%{@mint => refusal})

    for call <- [
          fn -> Spaces.get_my_agents(s.session) end,
          fn -> Spaces.stop_agent(s.session, @agent) end,
          fn -> Spaces.start_agent(s.session, @agent) end,
          fn -> Spaces.revoke_agent_sessions(s.session, @agent) end
        ] do
      assert {:error, %Failure{kind: :refused, detail: :host_refused_service_auth} = f} = call.()
      assert f.message =~ "Nothing was sent to Delvetown"
      assert f.message =~ "not allowed for this method"
      # Signed in with an app password: a browser sign-in may hold more.
      assert f.message =~ "at_mcp-accounts login NAME"
      assert f.message =~ "ask another of the agent's principals, or its operator"
      # Whether the web app takes such an account isn't known: not promised.
      refute f.message =~ "agent's profile"
      assert %{code: "host_refused_service_auth", retry: "no"} = said(f)
    end

    assert FakePDS.methods(s.town) == []
  end

  test "a browser sign-in that is refused isn't told to sign in with a browser" do
    s = servers(%{@mint => {403, %{error: "ScopeMissingError", message: "Missing scope"}}})

    {_, key} = JOSE.JWK.generate_key({:ec, "P-256"}) |> JOSE.JWK.to_map()

    oauth =
      AtMcp.Spaces.Login.session(
        %{
          "did" => @me,
          "accessToken" => "tok",
          "scope" => "atproto transition:generic",
          "expiresAt" => nil,
          "serviceUrl" => s.session.service_url,
          "issuer" => "http://127.0.0.1",
          "dpopJwk" => key
        },
        "self.example"
      )

    assert {:error, %Failure{detail: :host_refused_service_auth} = f} =
             Spaces.revoke_agent_sessions(oauth, @agent)

    refute f.message =~ "at_mcp-accounts login"
    assert FakePDS.methods(s.town) == []
  end

  # A server that answers with one of the account's own credentials, or a
  # token for something else: the town PDS never gets it.
  test "what isn't the token asked for is never sent on" do
    now = System.system_time(:second)
    issue = &AtMcp.Test.ServiceToken.issue(@me, &1, &2)

    wrong = %{
      "a refresh token" => %{
        "iss" => nil,
        "lxm" => nil,
        "sub" => @me,
        "scope" => "com.atproto.refresh",
        "aud" => "did:web:elsewhere.test",
        "exp" => now + 7_776_000
      },
      "a browser sign-in's access token" => %{
        "iss" => "https://elsewhere.test",
        "lxm" => nil,
        "sub" => @me,
        "scope" => "atproto transition:generic",
        "aud" => "did:web:elsewhere.test"
      },
      "another issuer" => %{"iss" => "did:plc:someoneelse"},
      "no issuer" => %{"iss" => nil},
      "another service" => %{"aud" => "did:web:elsewhere.test#atproto_pds"},
      "the server without its service" => %{"aud" => "did:web:elsewhere.test"},
      "several services" => %{"aud" => ["did:web:elsewhere.test#atproto_pds"]},
      "another method" => %{"lxm" => "com.atproto.repo.deleteRecord"},
      "any method" => %{"lxm" => "*"},
      "no method" => %{"lxm" => nil},
      "an hour" => %{"exp" => now + 3600},
      "no end" => %{"exp" => nil},
      "an end that is no number" => %{"exp" => "soon"}
    }

    for {what, claims} <- wrong do
      s = servers(%{@mint => fn call -> {200, %{token: issue.(call.query, claims)}} end})

      assert {:error, %Failure{kind: :refused, detail: :service_token_not_as_asked} = f} =
               Spaces.start_agent(s.session, @agent),
             what

      assert f.message =~ "Nothing was sent", what
      assert %{code: "service_token_not_as_asked", retry: "no"} = said(f)
      assert FakePDS.methods(s.town) == [], what
      # Not asked again: nor does the answer say what it was.
      assert length(FakePDS.sent(s.home, @mint)) == 1, what
      refute inspect(f) =~ "elsewhere.test", what
    end

    for answer <- ["access", "aaa.bbb.ccc", "a.b", "", 7, nil, "a\nb.c.d"] do
      s = servers(%{@mint => {200, %{token: answer}}})

      assert {:error, %Failure{detail: :service_token_not_as_asked}} =
               Spaces.start_agent(s.session, @agent)

      assert FakePDS.methods(s.town) == [], inspect(answer)
    end
  end

  # The JWT standard's NumericDate may have a fraction.
  test "a token whose end is a decimal is sent on; one an hour away isn't" do
    now = System.system_time(:second)
    issue = &AtMcp.Test.ServiceToken.issue(@me, &1.query, %{"exp" => &2})

    s = servers(%{@mint => &{200, %{token: issue.(&1, now + 60.5)}}})
    assert {:ok, _} = Spaces.start_agent(s.session, @agent)
    assert length(FakePDS.sent(s.town, @start)) == 1

    s = servers(%{@mint => &{200, %{token: issue.(&1, now + 3600.5)}}})

    assert {:error, %Failure{detail: :service_token_not_as_asked}} =
             Spaces.start_agent(s.session, @agent)

    assert FakePDS.methods(s.town) == []
  end

  test "a host that limits its requests: said to wait, and no other sign-in is tried" do
    s = servers(%{@mint => {429, %{error: "RateLimitExceeded", message: "Too many"}}})

    assert {:error, %Failure{detail: :host_rate_limited} = f} =
             Spaces.start_agent(s.session, @agent)

    assert f.message =~ "Nothing was sent to Delvetown"
    refute f.message =~ "won't help"
    assert %{code: "host_rate_limited", retry: "after"} = said(f)
    assert length(FakePDS.sent(s.home, @mint)) == 1
    assert FakePDS.methods(s.town) == []
  end

  test "an agent that isn't on the list may still be this account's: said" do
    s = servers()
    new = "did:plc:justpairedxxxxxxxxxxxxxx"
    space = AtMcp.Spaces.list_may_be_short(s.session)
    assert space =~ "hosted outside Delvetown" and space =~ "missing from its list"
    assert {:ok, nil} = Spaces.listed_agent_for_agent_space(s.session, new)

    # The town's own accounts have the whole list.
    Application.put_env(:at_mcp, :town_pds_did, "did:web:elsewhere.test")
    assert AtMcp.Spaces.list_may_be_short(s.session) == ""
  end

  test "a lapsed session is said as one, so it is refreshed and the call made again" do
    s = servers(%{@mint => {400, %{error: "ExpiredToken", message: "Token has expired"}}})
    assert {:error, %Failure{kind: :auth_refused}} = Spaces.start_agent(s.session, @agent)
    assert FakePDS.methods(s.town) == []
  end

  test "a token the town PDS won't take isn't taken for a lapsed session" do
    s = servers(%{}, %{@start => {401, %{error: "BadJwt", message: "no jti"}}})

    assert {:error, %Failure{kind: :refused, detail: :town_refused_token} = f} =
             Spaces.start_agent(s.session, @agent)

    assert f.message =~ "no jti"
    assert %{code: "town_refused_token", retry: "no"} = said(f)
    assert length(FakePDS.sent(s.town, @start)) == 1
  end

  test "the town PDS's own refusals keep their meaning" do
    refused = {403, %{error: "NotPrincipal", message: "not up the chain"}}
    s = servers(%{}, %{@start => refused, @revoke => refused})

    assert {:error, %Failure{detail: :not_up_chain}} = Spaces.stop_agent(s.session, @agent)

    assert {:error, %Failure{detail: :start_not_principal}} =
             Spaces.start_agent(s.session, @agent)
  end

  test "a stop whose answer was lost is unknown, and one whose token wasn't issued sent nothing" do
    down = {503, %{error: "InternalServerError", message: "down"}}
    s = servers(%{}, %{@revoke => down})
    assert {:error, %Failure{kind: :indeterminate} = f} = Spaces.stop_agent(s.session, @agent)
    refute Failure.unsent?(f)

    s = servers(%{@mint => down})
    assert {:error, %Failure{kind: :indeterminate} = f} = Spaces.stop_agent(s.session, @agent)
    assert Failure.unsent?(f)
    assert FakePDS.methods(s.town) == []
  end

  test "a server that doesn't say now what it is: nothing is sent anywhere" do
    # Its DID is read once and kept; then it stops answering.
    s =
      servers(%{
        @describe_server => [
          {200, %{did: "did:web:elsewhere.test"}},
          {503, %{error: "InternalServerError"}}
        ]
      })

    assert {:error, %Failure{kind: :indeterminate} = f} =
             Spaces.revoke_agent_sessions(s.session, @agent)

    assert Failure.unsent?(f)
    assert FakePDS.sent(s.home, @mint) == []
    assert FakePDS.methods(s.town) == []
  end

  test "another town server's account is never sent to this town's" do
    s =
      servers(%{
        @describe_server =>
          {200, %{:did => "did:web:other-town.test", "town.delve" => %{agentModel: true}}}
      })

    assert {:error, %Failure{}} = Spaces.revoke_agent_sessions(s.session, @agent)
    assert FakePDS.methods(s.town) == []
  end

  test "deleting an agent, or replacing or approving its key, isn't sent to the town PDS from outside" do
    s = servers()
    assert {:error, %Failure{}} = Spaces.approve_key(s.session, @agent, "ABCD-EFGH-JKMN-PQRS")
    assert {:error, %Failure{}} = Spaces.replace_key(s.session, @agent)
    assert {:error, %Failure{}} = Spaces.delete_agent(s.session, @agent, true)
    refute Enum.any?(agent_calls(s.town), &(&1 not in [@list]))
  end

  test "a town DID with no host in it: nothing is sent" do
    s = servers()

    for did <- ["did:plc:townxxxxxxxxxxxxxxxxxxxx", "did:web:a.test:path", "did:web:a.test%2Fx"] do
      Application.put_env(:at_mcp, :town_pds_did, did)

      assert {:error, %Failure{kind: :refused, detail: :town_pds_unknown}} =
               Spaces.revoke_agent_sessions(s.session, @agent)
    end

    assert FakePDS.sent(s.home, @mint) == []

    # The setting gives the address; the token still names the DID.
    town = "http://" <> URI.decode(String.replace_prefix(s.town_did, "did:web:", ""))
    Application.put_env(:at_mcp, :town_pds_did, "did:web:localhost")
    Application.put_env(:at_mcp, :town_pds_url, town)
    assert {:ok, _} = Spaces.revoke_agent_sessions(s.session, @agent)
    assert [%{query: %{"aud" => "did:web:localhost#atproto_pds"}}] = FakePDS.sent(s.home, @mint)
  end

  # at_mcp#624: what an account's own server doesn't have is said as that, and
  # never with a sign-in or a retry that can't help.
  test "naming a principal from outside: said that no sign-in helps, and who can" do
    s = servers()

    for call <- [
          fn -> Spaces.name_principal(s.session, @agent) end,
          fn -> Spaces.withdraw_principal_name(s.session) end
        ] do
      assert {:error, %Failure{kind: :refused, detail: :naming_not_served} = f} = call.()
      assert f.message =~ "Nothing was sent"
      assert f.message =~ "however it is signed in"
      assert f.message =~ "https://ident.link/agent-of/"
      refute f.message =~ "at_mcp-accounts"
      assert %{code: "naming_not_served", retry: "no"} = said(f)
    end

    assert agent_calls(s.home) == [] and FakePDS.methods(s.town) == []
  end

  test "naming a principal with no login key, on Delvetown: said that it takes one, not a sign-in" do
    s = servers()
    Application.put_env(:at_mcp, :town_pds_did, "did:web:elsewhere.test")

    assert {:error, %Failure{kind: :refused, detail: :use_delvetown} = f} =
             Spaces.name_principal(s.session, @agent)

    assert f.message =~ "only this account's login key can sign this"
    assert f.message =~ "in the Delvetown app"
    assert f.message =~ "at_mcp-accounts own-key NAME"
    refute f.message =~ "at_mcp-accounts login"
    # What giving it a key does to one it has elsewhere.
    assert f.message =~ "replaces any login key the account already has"
    assert %{code: "use_delvetown", retry: "no", message: answer} = said(f)
    assert answer =~ "needs a login key here"
    refute answer =~ "sign this account in with its login key"
    assert agent_calls(s.home) == []
  end

  test "an outside account with an app password: groups need a browser sign-in, never own-key" do
    s = servers()
    none = Failure.new(:auth_refused, detail: "no_session", message: "none")
    held = fn _ -> {:ok, %{"held" => false}} end

    f = Spaces.sign_in_needed(s.session, none, held)
    assert f.detail == :sign_in_needed
    assert f.message =~ "Sign it in with at_mcp-accounts login"
    refute f.message =~ "own-key" or f.message =~ "login key" or f.message =~ "otes"
    {:ok, answer, _} = Tools.respond({:error, f}, %{})
    assert %{code: "sign_in_needed", retry: "no"} = answer.structuredContent
    refute hd(answer.content).text =~ "login key"

    # On Delvetown a login key is another way.
    Application.put_env(:at_mcp, :town_pds_did, "did:web:elsewhere.test")
    assert Spaces.sign_in_needed(s.session, none, held).message =~ "own-key"
  end

  test "an outside account's own key: said that its server takes none, and no key is made" do
    s = servers()
    payload = Base.url_encode64(~s({"scope":"com.atproto.access"}), padding: false)
    session = %{s.session | access_jwt: "a.#{payload}.c"}
    helper = fn method, _ -> flunk("#{method} was called") end

    assert {:error, %Failure{detail: :own_key_not_served} = f} =
             Spaces.enroll_root_key(session, helper: helper)

    assert f.message =~ "only if its server supports Spaces"
    assert f.message =~ "Nothing changed" and f.message =~ "hosted outside Delvetown"
    refute f.message =~ "Try again" or f.message =~ "upgraded"
    assert agent_calls(s.home) == []
  end

  test "the town's address on Delvetown is its own server's" do
    Application.delete_env(:at_mcp, :town_pds_did)
    assert AtMcp.Network.town_pds_url() == "https://pds.delve.town"
    assert AtMcp.Network.town_pds_url() == AtMcp.Network.default_service()
  end
end
