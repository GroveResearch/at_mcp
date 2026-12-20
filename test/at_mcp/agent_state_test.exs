defmodule AtMcp.AgentStateTest do
  @moduledoc """
  Ask, don't keep (`AtMcp.AgentState`): an agent writes only when its PDS's
  `town.delve.agent.getAgentState` says now that it may act.

  - The ask: a fresh `keyProof` the login key signs (iss = sub = the
    account, aud = the PDS's DID, lxm = the method) on each call, no
    session; the PDS's answer kept as it is.
  - `ok` false refuses with the PDS's own `refusals[].message`; a refused
    proof, a method the PDS doesn't serve, an unreadable answer or no answer
    refuse too, with nothing sent.
  - Through `AtMcp.Effects`: an agent's write asks first and, refused,
    reaches the backend not at all; an answer is held in memory for a short
    while, so a burst asks once; a write refused for an agent reason drops
    it; an account that doesn't sign in with a key isn't asked about.
  - get_account_context says the rotation keys plainly when they are
    `foreign`, naming the account's own key when it is one of them.
  """
  use ExUnit.Case, async: false

  alias AtMcp.AgentState
  alias AtMcp.Effects.Failure

  @did "did:plc:agentstatexxxxxxxxxxxxx"
  @pds "did:web:pds.example"
  @base "https://pds.example"
  @own_key "did:key:zDnaeOwnLoginKey"

  setup do
    saved =
      for k <- [:network, :agent_state_ttl_ms, :agent_state_test],
          do: {k, Application.fetch_env(:at_mcp, k)}

    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :agent_state_test, self())

    on_exit(fn ->
      for {k, v} <- saved do
        case v do
          {:ok, v} -> Application.put_env(:at_mcp, k, v)
          :error -> Application.delete_env(:at_mcp, k)
        end
      end
    end)
  end

  defp ok_answer,
    do: %{"did" => @did, "ok" => true, "refusals" => [], "rotationKeys" => "hostOnly"}

  # An agent its PDS refuses, where the PDS enforces the one check
  # (describeServer's agentPolicy.enforced, kept in the answer by ask/3).
  defp refused_answer do
    %{
      "did" => @did,
      "agent" => true,
      "enforced" => true,
      "ok" => false,
      "stopped" => false,
      "principals" => [%{"did" => "did:plc:p", "pair" => "noEndorsement", "standing" => "good"}],
      "rotationKeys" => "hostOnly",
      "refusals" => [
        %{
          "reason" => "AgentPairIncomplete",
          "message" => "did:plc:p hasn't endorsed this account yet"
        },
        %{"reason" => "AgentSpaceUnavailable", "message" => "Its own space isn't there yet."}
      ]
    }
  end

  defp deps(answer) do
    me = self()

    %{
      helper: fn "key.prove", params ->
        send(me, {:prove, params})
        {:ok, %{"proof" => "proof-#{System.unique_integer([:positive])}"}}
      end,
      get_json: fn url ->
        send(me, {:get, url})
        answer
      end
    }
  end

  defp flush_gets do
    receive do
      {:get, _} -> flush_gets()
    after
      0 -> :ok
    end
  end

  defp ask(answer),
    do: AgentState.ask(%{did: @did, base: @base, key_file: "/k.json"}, {:ok, @pds}, deps(answer))

  describe "the ask" do
    test "a fresh proof bound to the account, the PDS and the method, sent with the DID and no session" do
      assert {:ok, %{"ok" => true}} = ask({:ok, ok_answer()})

      assert_received {:prove,
                       %{
                         keyFile: "/k.json",
                         iss: @did,
                         sub: @did,
                         aud: @pds,
                         lxm: "town.delve.agent.getAgentState"
                       }}

      assert_received {:get, url}
      uri = URI.parse(url)
      assert uri.path == "/xrpc/town.delve.agent.getAgentState"
      q = URI.decode_query(uri.query)
      assert q["did"] == @did
      assert "proof-" <> _ = first = q["keyProof"]

      # Each ask signs its own: the PDS takes a proof once.
      assert {:ok, _} = ask({:ok, ok_answer()})
      assert_received {:get, url2}
      refute URI.decode_query(URI.parse(url2).query)["keyProof"] == first
    end

    test "an agent refused is asked whether the PDS enforces: describeServer's agentPolicy.enforced" do
      me = self()

      route = fn policy ->
        fn url ->
          send(me, {:get, url})

          if String.ends_with?(url, "/xrpc/com.atproto.server.describeServer"),
            do: policy,
            else: {:ok, Map.drop(refused_answer(), ["enforced"])}
        end
      end

      ask_with = fn policy ->
        AgentState.ask(
          %{did: @did, base: @base, key_file: "/k.json"},
          {:ok, @pds},
          %{deps(nil) | get_json: route.(policy)}
        )
      end

      assert {:ok, %{"enforced" => true}} =
               ask_with.({:ok, %{"town.delve" => %{"agentPolicy" => %{"enforced" => true}}}})

      assert_received {:get, @base <> "/xrpc/com.atproto.server.describeServer"}

      for policy <- [
            {:ok, %{"town.delve" => %{"agentPolicy" => %{"enforced" => false}}}},
            {:ok, %{"town.delve" => %{"agentFeatures" => %{"oneCheck" => true}}}},
            {:error, :timeout}
          ] do
        assert {:ok, %{"enforced" => false}} = ask_with.(policy)
      end

      # An answer that lets it act asks nothing more.
      flush_gets()
      assert {:ok, answer} = ask({:ok, ok_answer()})
      refute Map.has_key?(answer, "enforced")
      refute_received {:get, @base <> "/xrpc/com.atproto.server.describeServer"}
    end

    test "a service URL that ends in /xrpc is asked at the same method" do
      assert {:ok, _} =
               AgentState.ask(
                 %{did: @did, base: @base <> "/xrpc/", key_file: "/k.json"},
                 {:ok, @pds},
                 deps({:ok, ok_answer()})
               )

      assert_received {:get, url}
      assert URI.parse(url).path == "/xrpc/town.delve.agent.getAgentState"
    end

    test "an answer about another account, or without ok, isn't taken" do
      assert {:error, %Failure{kind: :unreadable}} =
               ask({:ok, %{ok_answer() | "did" => "did:plc:other"}})

      assert {:error, %Failure{kind: :unreadable}} = ask({:ok, %{"did" => @did}})
    end

    test "a 200 that isn't JSON is unreadable, and none of its body is said" do
      page = "<html>" <> String.duplicate("x", 4000) <> "</html>"

      assert {:error, %Failure{kind: :unreadable, message: m}} =
               ask({:error, %Jason.DecodeError{position: 0, token: nil, data: page}})

      refute m =~ "<html>"
      assert String.length(m) < 300
    end

    test "a method the PDS doesn't serve refuses: no answer, no write" do
      assert {:error, %Failure{kind: :refused, detail: :agent_state_not_served} = f} =
               ask(
                 {:error, {:http, 501, %{"error" => "MethodNotImplemented", "message" => "off"}}}
               )

      assert f.message =~ "Nothing was written"
    end

    test "a refused proof says the PDS's words" do
      assert {:error, %Failure{kind: :refused, detail: "InvalidKeyProof"} = f} =
               ask(
                 {:error, {:http, 400, %{"error" => "InvalidKeyProof", "message" => "replayed"}}}
               )

      assert f.message =~ "replayed"
    end

    test "no answer refuses, retryable, and never guesses" do
      assert {:error, %Failure{kind: :indeterminate, detail: :agent_state_unavailable} = f} =
               ask({:error, %Req.TransportError{reason: :econnrefused}})

      assert f.message =~ "writes nothing without that answer"
    end

    test "no PDS DID, or a key that doesn't sign, asks nothing" do
      assert {:error, %Failure{detail: :agent_state_unavailable}} =
               AgentState.ask(%{did: @did, base: @base, key_file: "/k.json"}, :error, deps(nil))

      refute_received {:get, _}

      bad = %{
        deps(nil)
        | helper: fn _, _ -> {:error, Failure.new(:refused, message: "no key")} end
      }

      assert {:error, %Failure{detail: :agent_state_unavailable}} =
               AgentState.ask(%{did: @did, base: @base, key_file: "/k.json"}, {:ok, @pds}, bad)

      refute_received {:get, _}
    end
  end

  describe "may_write/1" do
    test "only ok lets a write through" do
      assert :ok = AgentState.may_write(ok_answer())
    end

    test "ok false says every refusal in the PDS's words, the first one's reason as the detail" do
      assert {:error, %Failure{kind: :refused, detail: "AgentPairIncomplete", message: m}} =
               AgentState.may_write(refused_answer())

      assert m ==
               "Nothing was written. Its host says: did:plc:p hasn't endorsed this account yet. Its own space isn't there yet."
    end

    test "a stop's stopper is kept for its wording" do
      answer =
        refused_answer()
        |> Map.merge(%{
          "stopped" => true,
          "stop" => %{"stopper" => "did:plc:p", "message" => "stopped"},
          "refusals" => [%{"reason" => "AgentStopped", "message" => "stopped by did:plc:p"}]
        })

      assert {:error, %Failure{detail: "AgentStopped", said: %{"stopper" => "did:plc:p"}}} =
               AgentState.may_write(answer)
    end

    test "observe mode (enforced not true): only a stop blocks; the other refusals are left to the PDS" do
      observed = Map.delete(refused_answer(), "enforced")
      assert :ok = AgentState.may_write(observed)
      assert :ok = AgentState.may_write(Map.put(observed, "enforced", false))

      stopped =
        Map.put(observed, "refusals", [
          %{"reason" => "AgentStopped", "message" => "stopped by did:plc:p"}
        ])

      assert {:error, %Failure{detail: "AgentStopped"}} = AgentState.may_write(stopped)

      assert {:error, %Failure{}} =
               AgentState.may_write(%{observed | "refusals" => []} |> Map.put("stopped", true))
    end

    test "a stop refuses whatever else the answer says: agent false, or ok true" do
      stopped = %{
        "did" => @did,
        "ok" => false,
        "agent" => false,
        "stopped" => true,
        "refusals" => [%{"reason" => "AgentStopped", "message" => "Stopped."}]
      }

      assert {:error, %Failure{detail: "AgentStopped"}} = AgentState.may_write(stopped)
      refute AgentState.lets_write?(stopped)

      assert {:error, %Failure{}} =
               AgentState.may_write(%{"did" => @did, "ok" => true, "stopped" => true})
    end

    test "an answer with no agent field (its identity unreadable) refuses, enforced or not" do
      answer =
        refused_answer()
        |> Map.drop(["agent", "enforced"])
        |> Map.put("refusals", [
          %{"reason" => "AgentIdentityUnreadable", "message" => "its identity couldn't be read"}
        ])

      assert {:error, %Failure{detail: "AgentIdentityUnreadable"}} = AgentState.may_write(answer)
    end

    test "ok false with no reason still refuses" do
      assert {:error, %Failure{kind: :refused}} =
               AgentState.may_write(%{"did" => @did, "ok" => false, "refusals" => []})
    end
  end

  describe "rotation keys" do
    test "foreign, with the account's own key among them: says that key, plainly" do
      line =
        AgentState.rotation_keys_line(
          %{"rotationKeys" => "foreign", "foreignRotationKeys" => [@own_key]},
          @own_key
        )

      assert line =~ "isn't a complete agent yet"
      assert line =~ "its own login key (#{@own_key})"
      assert line =~ "once that key is removed from its PLC rotation keys"
    end

    test "foreign keys that aren't its own: names those the host says it doesn't hold" do
      line =
        AgentState.rotation_keys_line(
          %{"rotationKeys" => "foreign", "foreignRotationKeys" => ["did:key:zOther"]},
          @own_key
        )

      assert line =~ "isn't a complete agent yet"
      assert line =~ "did:key:zOther"
      refute line =~ @own_key
    end

    test "the host's keys alone, or a host it isn't on, say nothing" do
      assert AgentState.rotation_keys_line(%{"rotationKeys" => "hostOnly"}, @own_key) == nil
      assert AgentState.rotation_keys_line(%{"rotationKeys" => "notHostedHere"}, @own_key) == nil
    end

    test "get_account_context's text says it, and the PDS's own refusal for it once" do
      text =
        AtMcp.Reading.account_context(%{
          "identity" => %{"did" => @did},
          "agent" => %{
            "ok" => false,
            "refusals" => [
              %{"reason" => "AgentForeignRotationKey", "message" => "PDS words about keys"},
              %{"reason" => "AgentPairIncomplete", "message" => "Not endorsed yet."}
            ],
            "rotation_keys_said" =>
              AgentState.rotation_keys_line(
                %{"rotationKeys" => "foreign", "foreignRotationKeys" => [@own_key]},
                @own_key
              )
          }
        })

      assert text =~ "Agent: its host says it may not act now"
      assert text =~ ~s(Its host says: "Not endorsed yet.")
      assert text =~ "its own login key (#{@own_key})"
      refute text =~ "PDS words about keys"
    end

    # A join its principal confirmed that can't complete (#770): why, in
    # plain words, from the PDS's `blocked`.
    test "blocked says why a confirmed join can't complete, in plain words" do
      assert AgentState.blocked_line(%{"blocked" => "noInviteAvailable"}) =~
               "its principal has no invite left"

      assert AgentState.blocked_line(%{"blocked" => "principalNotInGoodStanding"}) =~
               "its principal isn't in good standing"

      assert AgentState.blocked_line(%{"blocked" => "somethingNew"}) =~ "(somethingNew)"
      assert AgentState.blocked_line(%{"ok" => false}) == nil

      text =
        AtMcp.Reading.account_context(%{
          "identity" => %{"did" => @did},
          "agent" => %{
            "ok" => false,
            "refusals" => [%{"reason" => "AgentNoPrincipal", "message" => "No principal yet."}],
            "blocked" => "noInviteAvailable",
            "blocked_said" => AgentState.blocked_line(%{"blocked" => "noInviteAvailable"})
          }
        })

      assert text =~ "its principal has no invite left"
    end

    # A waiting agent's sign-in refused as pending: its own getAgentState
    # says whether its principal endorsed it and why the join is stuck
    # (#601).
    test "a pending sign-in is said as endorsed and stuck when getAgentState says blocked" do
      f = %AtMcp.Effects.Failure{
        kind: :refused,
        detail: "pending_approval",
        message: "This agent's join is waiting for its principal to endorse it"
      }

      opts = [expected_did: @did, service: "https://pds.test", key_file: "/k.json"]

      deps = fn answer ->
        %{
          helper: fn "key.prove", _ -> {:ok, %{"proof" => "p"}} end,
          get_json: fn url ->
            if url =~ "describeServer",
              do: {:ok, %{"did" => "did:web:pds.test"}},
              else: {:ok, Map.put(answer, "did", @did)}
          end
        }
      end

      blocked = %{"agent" => false, "ok" => true, "blocked" => "noInviteAvailable"}

      assert {:error, {:authentication_failed, %{message: m}}} =
               AtMcp.Join.pending_said(
                 {:error, {:authentication_failed, f}},
                 opts,
                 deps.(blocked)
               )

      assert m =~ "Its principal has endorsed it"
      assert m =~ "its principal has no invite left"

      # Not endorsed yet: the sign-in's own line, as it came.
      same = {:error, {:authentication_failed, f}}

      assert same ==
               AtMcp.Join.pending_said(same, opts, deps.(%{"agent" => false, "ok" => true}))

      # Any other failure: untouched, nothing asked.
      other = {:error, {:authentication_failed, %{f | detail: "key_refused"}}}
      assert other == AtMcp.Join.pending_said(other, opts, %{})
    end

    test "each refusal is said as its own sentence" do
      text =
        AtMcp.Reading.account_context(%{
          "identity" => %{"did" => @did},
          "agent" => %{
            "ok" => false,
            "refusals" => [
              %{"reason" => "AgentPairIncomplete", "message" => "Not endorsed yet"},
              %{"reason" => "AgentSpaceUnavailable", "message" => "No space"}
            ]
          }
        })

      assert text =~ ~s(Its host says: "Not endorsed yet. No space.")
    end

    test "an answer that couldn't be had is said as such, never as an account not asked about" do
      text =
        AtMcp.Reading.account_context(%{
          "identity" => %{"did" => @did},
          "agent" => %{"status" => "unavailable", "why" => nil}
        })

      assert text =~ "Agent: whether it may act couldn't be asked now; at_mcp writes nothing"
    end

    test "with the rotation keys the only refusal, nothing empty is said before them" do
      line =
        AgentState.rotation_keys_line(
          %{"rotationKeys" => "foreign", "foreignRotationKeys" => [@own_key]},
          @own_key
        )

      text =
        AtMcp.Reading.account_context(%{
          "identity" => %{"did" => @did},
          "agent" => %{
            "ok" => false,
            "refusals" => [%{"reason" => "AgentForeignRotationKey", "message" => "PDS words"}],
            "rotation_keys_said" => line
          }
        })

      refute text =~ ~s("")
      refute text =~ "Its host says:"
      assert text =~ "at_mcp writes nothing for it."
      assert text =~ "its own login key (#{@own_key})"
    end
  end

  describe "get_account_context's principal" do
    test "a pair the PDS says is complete wins over at_mcp's own read that says none" do
      agent = %{principals: [%{did: "did:plc:p", pair: "complete", standing: "good"}]}

      assert %{status: "confirmed", did: "did:plc:p"} =
               AtMcp.MCP.Tools.principal_now(%{status: "self", did: @did}, agent)

      waiting = %{principals: [%{did: "did:plc:p", pair: "noEndorsement", standing: "good"}]}
      assert %{status: "self"} = AtMcp.MCP.Tools.principal_now(%{status: "self"}, waiting)
      assert %{status: "self"} = AtMcp.MCP.Tools.principal_now(%{status: "self"}, nil)

      # A principal held as confirmed whose pair the PDS says is broken now
      # (its endorsement withdrawn): named, not confirmed (#600).
      p = "did:plc:principalxxxxxxxxxxxxxxx"
      broken = %{principals: [%{did: p, pair: "noEndorsement", standing: "good"}]}

      assert %{status: "unconfirmed", did: ^p} =
               AtMcp.MCP.Tools.principal_now(%{status: "confirmed", did: p}, broken)

      whole = %{principals: [%{did: p, pair: "complete", standing: "good"}]}

      assert %{status: "confirmed"} =
               AtMcp.MCP.Tools.principal_now(%{status: "confirmed", did: p}, whole)
    end
  end

  describe "agent_refusal?/1" do
    test "the one check's reasons and a refused key drop the held answer; others don't" do
      assert AgentState.agent_refusal?(Failure.new(:refused, detail: "AgentStopped"))
      assert AgentState.agent_refusal?(Failure.new(:auth_refused, detail: "key_refused"))
      refute AgentState.agent_refusal?(Failure.new(:refused, detail: "InvalidRequest"))
      refute AgentState.agent_refusal?(:other)
    end
  end

  # --- through AtMcp.Effects ---

  defmodule Backend do
    @moduledoc false

    defp owner, do: Application.fetch_env!(:at_mcp, :agent_state_test)

    def requires_credentials?, do: true

    def login(_opts), do: {:ok, %{did: "did:plc:agentstatexxxxxxxxxxxxx"}}

    def refresh(session), do: {:ok, session}

    def agent_state(session, key_file) do
      send(owner(), {:agent_state, session.did, key_file})

      # A slow ask, where a test holds it until it says go.
      if Application.get_env(:at_mcp, :agent_state_test_hold) do
        Application.delete_env(:at_mcp, :agent_state_test_hold)
        send(owner(), {:asking, self()})

        receive do
          :go -> :ok
        end
      end

      case Application.get_env(:at_mcp, :agent_state_test_answer) do
        {:error, _} = e -> e
        answer -> {:ok, answer}
      end
    end

    def follow(_session, subject) do
      send(owner(), {:write, subject})

      case Application.get_env(:at_mcp, :agent_state_test_write) do
        {:error, _} = e -> e
        _ -> {:ok, %{uri: "at://did:plc:agentstatexxxxxxxxxxxxx/app.bsky.graph.follow/1"}}
      end
    end

    def resolve_actor(_session, actor), do: {:ok, actor}

    def viewer_record(_session, _action, _subject), do: {:ok, nil}
  end

  # A backend that can't ask (no agent_state/2).
  defmodule Unasking do
    @moduledoc false

    def requires_credentials?, do: true
    def login(_opts), do: {:ok, %{did: "did:plc:agentstatexxxxxxxxxxxxx"}}
    def refresh(session), do: {:ok, session}

    def follow(_session, _subject) do
      send(Application.fetch_env!(:at_mcp, :agent_state_test), {:write, :unasking})
      {:ok, %{uri: "at://x"}}
    end

    def resolve_actor(_session, actor), do: {:ok, actor}
    def viewer_record(_session, _action, _subject), do: {:ok, nil}
  end

  defp effects(opts) do
    start_supervised!(
      {AtMcp.Effects,
       [
         backend: Backend,
         write_quota: AtMcp.Test.QuotaFixture.quota(100),
         handle: "agent.delve.town",
         expected_did: @did
       ] ++ opts},
      id: make_ref()
    )
  end

  defp answer(a), do: Application.put_env(:at_mcp, :agent_state_test_answer, a)

  defp write(effects), do: AtMcp.Effects.follow(effects, "did:plc:someonexxxxxxxxxxxxxxxxx")

  setup do
    on_exit(fn ->
      Application.delete_env(:at_mcp, :agent_state_test_answer)
      Application.delete_env(:at_mcp, :agent_state_test_write)
      Application.delete_env(:at_mcp, :agent_state_test_hold)
    end)
  end

  describe "an agent's writes" do
    test "ok false: the write is refused with the PDS's reasons and never reaches the backend" do
      answer(refused_answer())
      fx = effects(key_file: "/keys/login.json")

      assert {:error, %Failure{kind: :refused, detail: "AgentPairIncomplete", message: m}} =
               write(fx)

      assert m =~ "hasn't endorsed this account yet"
      assert_received {:agent_state, @did, "/keys/login.json"}
      refute_received {:write, _}
    end

    test "observe mode: an agent its PDS reports but doesn't refuse writes, and get_account_context says so" do
      answer(Map.delete(refused_answer(), "enforced"))
      fx = effects(key_file: "/keys/login.json")

      assert {:ok, _} = write(fx)
      assert_received {:write, _}

      text =
        AtMcp.Reading.account_context(%{
          "identity" => %{"did" => @did},
          "agent" => Map.put(refused_answer(), "enforced", false)
        })

      assert text =~ "doesn't refuse on that yet, so at_mcp writes for it as before"
      assert text =~ "hasn't endorsed this account yet"

      # A stop blocks even so.
      answer(
        Map.delete(refused_answer(), "enforced")
        |> Map.put("refusals", [%{"reason" => "AgentStopped", "message" => "Stopped."}])
      )

      fx = effects(key_file: "/keys/login.json")
      assert {:error, %Failure{detail: "AgentStopped"}} = write(fx)
    end

    test "no answer: refused, nothing sent" do
      answer(
        {:error, Failure.new(:indeterminate, detail: :agent_state_unavailable, message: "x")}
      )

      fx = effects(key_file: "/keys/login.json")

      assert {:error, %Failure{detail: :agent_state_unavailable}} = write(fx)
      refute_received {:write, _}

      # Nothing was held: the next write asks again.
      answer(ok_answer())
      assert {:ok, _} = write(fx)
      assert_received {:agent_state, _, _}
      assert_received {:agent_state, _, _}
    end

    test "ok: the write goes, and a burst asks once while the answer is fresh" do
      answer(ok_answer())
      fx = effects(key_file: "/keys/login.json")

      for _ <- 1..3, do: assert({:ok, _} = write(fx))
      assert_received {:agent_state, _, _}
      refute_received {:agent_state, _, _}
      assert_received {:write, _}
    end

    test "the held answer lasts its ttl only" do
      Application.put_env(:at_mcp, :agent_state_ttl_ms, 0)
      answer(ok_answer())
      fx = effects(key_file: "/keys/login.json")

      assert {:ok, _} = write(fx)
      assert {:ok, _} = write(fx)
      assert_received {:agent_state, _, _}
      assert_received {:agent_state, _, _}
    end

    test "a write refused for an agent reason drops the held answer, so the next asks again" do
      answer(ok_answer())
      fx = effects(key_file: "/keys/login.json")
      assert {:ok, _} = write(fx)
      assert_received {:agent_state, _, _}

      Application.put_env(
        :at_mcp,
        :agent_state_test_write,
        {:error, Failure.new(:refused, detail: "AgentStopped", message: "stopped")}
      )

      assert {:error, %Failure{detail: "AgentStopped"}} = write(fx)
      refute_received {:agent_state, _, _}

      answer(refused_answer())
      assert {:error, %Failure{detail: "AgentPairIncomplete"}} = write(fx)
      assert_received {:agent_state, _, _}
    end

    test "a refusal isn't held: once endorsed, the next write goes" do
      answer(refused_answer())
      fx = effects(key_file: "/keys/login.json")
      assert {:error, %Failure{detail: "AgentPairIncomplete"}} = write(fx)

      answer(ok_answer())
      assert {:ok, _} = write(fx)
      assert_received {:agent_state, _, _}
      assert_received {:agent_state, _, _}
      assert_received {:write, _}
    end

    test "an ok on its way when the held answer is dropped isn't held after it" do
      answer(ok_answer())
      fx = effects(key_file: "/keys/login.json")
      Application.put_env(:at_mcp, :agent_state_test_hold, true)

      # get_account_context's fresh ask, slow, on the read lane.
      slow = Task.async(fn -> AtMcp.Effects.agent_state(fx) end)
      assert_receive {:asking, asker}, 5_000

      # Meanwhile a write is refused for an agent reason: the answer drops.
      GenServer.cast(fx, :forget_agent_state)
      send(asker, :go)
      assert {:ok, %{"ok" => true}} = Task.await(slow)
      assert_received {:agent_state, _, _}

      # The late ok wasn't held: the next write asks again.
      answer(refused_answer())
      assert {:error, %Failure{detail: "AgentPairIncomplete"}} = write(fx)
      assert_received {:agent_state, _, _}
      refute_received {:write, _}
    end

    test "a start seen here drops the held answer" do
      answer(ok_answer())
      fx = effects(key_file: "/keys/login.json")
      assert {:ok, _} = write(fx)
      assert_received {:agent_state, _, _}

      GenServer.cast(fx, {:started, @did, :start})
      assert {:ok, _} = write(fx)
      assert_received {:agent_state, _, _}
    end

    test "a backend that can't ask writes nothing" do
      fx =
        start_supervised!(
          {AtMcp.Effects,
           [
             backend: Unasking,
             write_quota: AtMcp.Test.QuotaFixture.quota(100),
             handle: "agent.delve.town",
             expected_did: @did,
             key_file: "/keys/login.json"
           ]},
          id: make_ref()
        )

      assert {:error, %Failure{detail: :agent_state_unavailable}} = write(fx)
      refute_received {:write, _}
    end

    test "a person who signs in with a login key (agent false) writes as anyone, and that answer is held" do
      answer(%{
        "did" => @did,
        "agent" => false,
        "ok" => false,
        "principals" => [],
        "refusals" => [
          %{
            "reason" => "AgentNoPrincipal",
            "message" => "The account's identity names no principal"
          }
        ]
      })

      fx = effects(key_file: "/keys/login.json")
      assert {:ok, _} = write(fx)
      assert {:ok, _} = write(fx)
      assert_received {:agent_state, _, _}
      refute_received {:agent_state, _, _}
      assert_received {:write, _}

      text =
        AtMcp.Reading.account_context(%{
          "identity" => %{"did" => @did},
          "agent" => %{"agent" => false, "ok" => false, "refusals" => [%{"message" => "x"}]}
        })

      refute text =~ "Agent:"
    end

    test "an account that doesn't sign in with a key isn't asked about" do
      answer(refused_answer())
      fx = effects(password: "app-password")

      assert {:ok, _} = write(fx)
      refute_received {:agent_state, _, _}
      assert_received {:write, _}
    end

    test "a network without town agents isn't asked about" do
      Application.put_env(:at_mcp, :network, :bluesky)
      answer(refused_answer())
      fx = effects(key_file: "/keys/login.json")

      assert {:ok, _} = write(fx)
      refute_received {:agent_state, _, _}
    end

    test "Effects.agent_state/1 asks fresh, even with an answer held" do
      answer(ok_answer())
      fx = effects(key_file: "/keys/login.json")
      assert {:ok, _} = write(fx)
      assert {:ok, %{"ok" => true}} = AtMcp.Effects.agent_state(fx)
      assert_received {:agent_state, _, _}
      assert_received {:agent_state, _, _}

      assert :skip = AtMcp.Effects.agent_state(effects(password: "p"))
    end
  end
end
