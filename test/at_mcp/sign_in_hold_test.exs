defmodule AtMcp.SignInHoldTest do
  @moduledoc """
  No sign-in while stopped, and a refused app password backed off (#524).

  Once the PDS says an agent is stopped (`AgentStopped`, to a sign-in or a
  call), at_mcp doesn't sign it in again until its hold passes (30 s,
  doubling to 10 min), a start is seen here, or a reload; calls meanwhile
  answer the stop they saw, sending nothing. A saved app password the PDS
  refuses, on an account with no key, is held off the same way. Seen in
  field-station story 501: a stopped agent's account tried `createSession`
  every 2 to 5 seconds, 20 times a minute.

  The backend records each sign-in; what it answers is set per test.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure

  @did "did:plc:holdxxxxxxxxxxxxxxxxxxxx"

  defmodule Backend do
    @moduledoc false

    def login(opts) do
      send(Application.fetch_env!(:at_mcp, :sign_in_hold_test_owner), {:login, Map.new(opts)})

      case Application.get_env(:at_mcp, :sign_in_hold_test_answer) do
        :works -> {:ok, %{did: "did:plc:holdxxxxxxxxxxxxxxxxxxxx"}}
        {:error, _} = refused -> refused
      end
    end

    def refresh(session) do
      case Application.get_env(:at_mcp, :sign_in_hold_test_refresh) do
        {:error, _} = refused -> refused
        _ -> {:ok, session}
      end
    end

    def requires_credentials?, do: true

    def get_profile(session, actor) do
      case Application.get_env(:at_mcp, :sign_in_hold_test_call) do
        {:error, _} = refused -> refused
        _ -> {:ok, %{did: session.did, handle: actor}}
      end
    end
  end

  setup do
    saved =
      for key <- [
            :sign_in_hold_test_owner,
            :sign_in_hold_test_answer,
            :key_refused_hold_ms,
            :sign_in_hold_test_call,
            :sign_in_hold_test_refresh
          ],
          do: {key, Application.fetch_env(:at_mcp, key)}

    Application.put_env(:at_mcp, :sign_in_hold_test_owner, self())

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:at_mcp, key, v)
          :error -> Application.delete_env(:at_mcp, key)
        end
      end
    end)
  end

  defp answer(a), do: Application.put_env(:at_mcp, :sign_in_hold_test_answer, a)

  defp stopped do
    {:error,
     Failure.new(:auth_refused,
       status: 401,
       detail: "AgentStopped",
       message: "This account is stopped by did:plc:principal since 2026-12-08T19:21:41.980Z"
     )}
  end

  defp password_refused do
    {:error,
     Failure.new(:auth_refused,
       status: 401,
       detail: "AuthenticationRequired",
       message: "Invalid identifier or password"
     )}
  end

  defp owner(opts) do
    start_supervised!(
      {AtMcp.Effects,
       [
         backend: Backend,
         write_quota: AtMcp.Test.QuotaFixture.quota(100),
         handle: "hold.delve.town",
         expected_did: @did
       ] ++ opts},
      id: make_ref()
    )
  end

  defp logins(acc \\ []) do
    receive do
      {:login, opts} -> logins([opts | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a stopped agent isn't signed in again while its hold stands: calls answer the stop, sending nothing" do
    answer(stopped())
    effects = owner(key_file: "/nonexistent/login.json")

    assert {:error, %Failure{detail: "AgentStopped"}} = AtMcp.Effects.get_profile(effects, "me")
    assert [_one] = logins()

    for _ <- 1..5 do
      assert {:error, %Failure{detail: "AgentStopped"} = f} =
               AtMcp.Effects.get_profile(effects, "me")

      assert f.message =~ "stopped by did:plc:principal"
    end

    assert logins() == []
    assert AtMcp.Effects.stopped(effects) == "AgentStopped"
  end

  test "a start seen here drops the hold: the next call signs in at once" do
    answer(stopped())
    effects = owner(key_file: "/nonexistent/login.json")
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()

    # Another account's start, or this one's seen elsewhere, changes nothing.
    GenServer.cast(effects, {:started, "did:plc:someoneelsexxxxxxxxxxxx", :start})
    assert {:error, %Failure{detail: "AgentStopped"}} = AtMcp.Effects.get_profile(effects, "me")
    assert logins() == []

    answer(:works)
    GenServer.cast(effects, {:started, @did, :start})
    assert {:ok, %{handle: "me"}} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()
    assert AtMcp.Effects.stopped(effects) == nil
  end

  # A start made in another installation isn't seen here before the hold ends
  # (#644): the answer says when to try again, and never after it ended.
  test "a held stop says when at_mcp checks again, for an agent started elsewhere since" do
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)
    answer(stopped())
    effects = owner(key_file: "/nonexistent/login.json")
    assert AtMcp.Effects.sign_in_held(effects) == nil

    said = fn ->
      {:ok, %{structuredContent: %{code: "agent_stopped"}, content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond(AtMcp.Effects.get_profile(effects, "me"), %{effects: effects})

      text
    end

    for _ <- 1..2 do
      text = said.()

      assert [_, s] =
               Regex.run(~r/at_mcp checks again at the first call after (\d+) seconds/, text)

      assert String.to_integer(s) in 50..60
    end

    assert [_] = logins()

    # A bare key refusal, which names no stopper, says it too.
    bare = Failure.new(:auth_refused, status: 401, detail: "key_refused", message: "refused")

    {:ok, %{content: [%{text: text}]}, _} =
      AtMcp.MCP.Tools.respond({:error, bare}, %{effects: effects})

    assert text =~ "If it has been started since, this answer is out of date"

    GenServer.cast(effects, {:started, @did, :start})
    assert AtMcp.Effects.sign_in_held(effects) == nil
  end

  test "a stopped agent with only an app password is told that a start doesn't bring it back" do
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)
    answer(stopped())
    effects = owner(password: "saved-app-password")

    {:ok, %{structuredContent: %{code: "agent_stopped"}, content: [%{text: text}]}, _} =
      AtMcp.MCP.Tools.respond(AtMcp.Effects.get_profile(effects, "me"), %{effects: effects})

    assert text =~ "at_mcp-accounts update NAME"
    refute text =~ "try again then"
  end

  test "a start ends a stop's hold, never a refused app password's" do
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)
    answer(password_refused())
    effects = owner(password: "saved-app-password")
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()

    GenServer.cast(effects, {:started, @did, :start})

    assert {:error, %Failure{message: "Invalid identifier or password"}} =
             AtMcp.Effects.get_profile(effects, "me")

    assert logins() == []
  end

  test "an agent listed active drops a stop's hold, but not a refused key's: an approved Replace key leaves the key here revoked" do
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)

    answer(
      {:error,
       Failure.new(:auth_refused,
         status: 401,
         detail: "key_refused",
         message: "the key was refused"
       )}
    )

    effects = owner(key_file: "/nonexistent/login.json")
    assert {:error, %Failure{detail: "key_refused"}} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()

    GenServer.cast(effects, {:started, @did, :listed})
    assert {:error, %Failure{detail: "key_refused"}} = AtMcp.Effects.get_profile(effects, "me")
    assert logins() == []

    # A principal's start here restores the key: it drops that hold too.
    answer(:works)
    GenServer.cast(effects, {:started, @did, :start})
    assert {:ok, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()
  end

  test "a hold refused again long after it ended starts over, as RouteHold does" do
    Application.put_env(:at_mcp, :key_refused_hold_ms, 300)
    answer(password_refused())
    effects = owner(password: "saved-app-password")

    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    Process.sleep(350)
    # Refused again just after: doubled, to 600 ms.
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_, _] = logins()

    # Refused again long after that ended: back to 300 ms, so a call 350 ms
    # later signs in (doubling would have held it for 1200).
    Process.sleep(1_300)
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()
    Process.sleep(350)
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()
  end

  test "Effects.started/2 reaches the runtimes registered here" do
    probe = "sign-in-hold-probe-#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.register(AtMcp.Identity.Registry, {:effects, probe}, %{})

    assert :ok = AtMcp.Effects.started(@did, :listed)
    assert_receive {:"$gen_cast", {:started, @did, :listed}}
    assert :ok = AtMcp.Effects.started(@did)
    assert_receive {:"$gen_cast", {:started, @did, :start}}
  end

  # Story 501's case: the PDS answers a stopped agent's call AgentStopped,
  # and its createSession only "Invalid identifier or password" (the stop
  # ended the app password).
  test "a stopped agent whose app password is then refused: held calls say the stop, with who and when" do
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)
    Application.put_env(:at_mcp, :sign_in_hold_test_call, stopped())

    Application.put_env(
      :at_mcp,
      :sign_in_hold_test_refresh,
      {:error, Failure.new(:auth_refused, status: 400, detail: "ExpiredToken")}
    )

    answer(password_refused())

    effects =
      owner(
        password: "saved-app-password",
        backend_state: %{did: @did},
        logged_in: true
      )

    # The call's stop, its recovery's one sign-in with the password, refused.
    assert {:error, %Failure{detail: "AgentStopped"}} = AtMcp.Effects.get_profile(effects, "me")
    assert [%{password: "saved-app-password"}] = logins()

    # Held: nothing sent, and the stop said, not the password's refusal.
    for _ <- 1..3 do
      assert {:error, %Failure{detail: "AgentStopped", message: m}} =
               AtMcp.Effects.get_profile(effects, "me")

      assert m =~ "stopped by did:plc:principal since 2026-12-08T19:21:41.980Z"
    end

    assert logins() == []

    # A listing showing it active ends a stop's hold, never a refused
    # password's: the password the stop ended isn't tried again.
    GenServer.cast(effects, {:started, @did, :listed})
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert logins() == []
  end

  test "an operator's wrong password, typed for a login, holds off nothing" do
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)
    answer(password_refused())
    effects = owner(password: "saved-app-password")

    assert {:error, _} =
             GenServer.call(
               effects,
               {:login, [handle: "hold.delve.town", password: "typo", priority: true]}
             )

    assert [%{password: "typo"}] = logins()

    answer(:works)
    assert {:ok, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [%{password: "saved-app-password"}] = logins()
  end

  test "an operator's login (start, reconnect, reload) isn't held" do
    answer(stopped())
    effects = owner(key_file: "/nonexistent/login.json")
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()

    answer(:works)

    assert {:ok, _} =
             GenServer.call(effects, {:login, [priority: true]})

    assert [_] = logins()
  end

  test "a refused app password backs off, doubling: repeated sign-ins are spaced by the hold" do
    Application.put_env(:at_mcp, :key_refused_hold_ms, 400)
    answer(password_refused())
    effects = owner(password: "saved-app-password")

    assert {:error, %Failure{kind: :auth_refused}} = AtMcp.Effects.get_profile(effects, "me")
    assert [first] = logins()
    assert first.password == "saved-app-password"

    # Within the hold: answered with the refusal, nothing sent.
    assert {:error, %Failure{message: "Invalid identifier or password"}} =
             AtMcp.Effects.get_profile(effects, "me")

    assert logins() == []

    # After it: one try, refused again, and the hold doubles.
    Process.sleep(450)
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()

    Process.sleep(400)
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert logins() == [], "the second hold is 800 ms: not yet over"

    Process.sleep(450)
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()
  end
end
