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

    def refresh(session), do: {:ok, session}
    def requires_credentials?, do: true

    def get_profile(session, actor), do: {:ok, %{did: session.did, handle: actor}}
  end

  setup do
    saved =
      for key <- [:sign_in_hold_test_owner, :sign_in_hold_test_answer, :key_refused_hold_ms],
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
    AtMcp.Effects.started(effects, "did:plc:someoneelsexxxxxxxxxxxx")
    assert {:error, %Failure{detail: "AgentStopped"}} = AtMcp.Effects.get_profile(effects, "me")
    assert logins() == []

    answer(:works)
    AtMcp.Effects.started(effects, @did)
    assert {:ok, %{handle: "me"}} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()
    assert AtMcp.Effects.stopped(effects) == nil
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
    Application.put_env(:at_mcp, :key_refused_hold_ms, 150)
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
    Process.sleep(170)
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()

    Process.sleep(170)
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert logins() == [], "the second hold is 300 ms: not yet over"

    Process.sleep(160)
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [_] = logins()
  end
end
