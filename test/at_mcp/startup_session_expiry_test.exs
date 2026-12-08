defmodule AtMcp.StartupSessionExpiryTest do
  @moduledoc """
  A session handed over at start-up inside `AtMcp.Spaces.Login`'s expiry
  margin is recovered by the first call that needs it. A recovery that ends
  without the service refusing anything (the forced refresh outlived the
  call deadline, as one queued behind the helper's own start-up refresh
  does) keeps the account signed in. (Written by #atmcp-boot-session-expiry
  from the production probe's start-up runs.)
  """
  use ExUnit.Case, async: false

  alias ProtoRune.Atproto.OAuth.Session

  @did "did:plc:startupexpiry"

  defmodule Backend do
    @moduledoc false
    # login: a session `seconds_left` from expiry, as the helper's 'auto'
    # refresh hands over one its random 10–40 s threshold did not refresh.
    # refresh: reports and hangs until released, as a forced refresh
    # waiting on the helper's refresh lock does.
    def requires_credentials?, do: true

    def login(_opts) do
      %{seconds_left: left} = state()

      {:ok,
       %Session{
         did: "did:plc:startupexpiry",
         handle: "startup.test",
         access_token: "old",
         expires_at: System.system_time(:second) + left,
         dpop_key: <<1::256>>,
         dpop_jwk: %{}
       }}
    end

    def refresh(session) do
      %{test: test} = state()
      send(test, {:refresh_started, self()})

      receive do
        :release ->
          {:ok, %{session | access_token: "new", expires_at: System.system_time(:second) + 3600}}
      after
        30_000 -> {:error, :never_released}
      end
    end

    def get_profile(session, actor),
      do: {:ok, %{did: session.did, handle: actor, token: session.access_token}}

    defp state, do: :persistent_term.get({__MODULE__, :state})
  end

  setup do
    previous = Application.fetch_env(:at_mcp, :call_deadline_ms)
    Application.put_env(:at_mcp, :call_deadline_ms, 300)

    on_exit(fn ->
      :persistent_term.erase({Backend, :state})
      Application.delete_env(:at_mcp, :session_deadline_ms)

      case previous do
        {:ok, value} -> Application.put_env(:at_mcp, :call_deadline_ms, value)
        :error -> Application.delete_env(:at_mcp, :call_deadline_ms)
      end
    end)
  end

  defp start_effects do
    start_supervised!(
      {AtMcp.Effects,
       backend: Backend,
       handle: "startup.test",
       key_file: "/nonexistent/key",
       expected_did: @did,
       write_quota: AtMcp.Test.QuotaFixture.quota(100)}
    )
  end

  test "a start-up session inside the expiry margin stays signed in when its recovery outlives the deadline" do
    :persistent_term.put({Backend, :state}, %{test: self(), seconds_left: 20})
    # The helper never answers in time: even the session lane's own
    # deadline (as long as the helper's call timeout) passes.
    Application.put_env(:at_mcp, :session_deadline_ms, 300)

    effects =
      start_supervised!(
        {AtMcp.Effects,
         backend: Backend,
         handle: "startup.test",
         key_file: "/nonexistent/key",
         expected_did: @did,
         write_quota: AtMcp.Test.QuotaFixture.quota(100)}
      )

    assert {:ok, _} = AtMcp.Effects.authenticate(effects)
    assert AtMcp.Effects.logged_in?(effects)
    assert AtMcp.Spaces.Login.expiring?(:sys.get_state(effects).backend_state)

    # The first call recovers the session; the refresh is held past the deadline.
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "someone")
    assert_received {:refresh_started, _}
    # The session lane's own deadline has passed too, and its task has stopped.
    Process.sleep(500)
    assert :sys.get_state(effects).session_task == nil

    # Nothing refused the session: the account is still signed in.
    assert AtMcp.Effects.logged_in?(effects)
  end

  test "a start-up session's refresh that the helper answers after the call's deadline becomes the account's session" do
    :persistent_term.put({Backend, :state}, %{test: self(), seconds_left: 20})
    effects = start_effects()
    assert {:ok, _} = AtMcp.Effects.authenticate(effects)

    # The call gives up at its deadline; the refresh goes on.
    assert {:error, _} = AtMcp.Effects.get_profile(effects, "someone")
    assert_received {:refresh_started, refresh}
    assert AtMcp.Effects.logged_in?(effects)

    # The helper answers late, as the PDS's 200 came in production.
    send(refresh, :release)
    Process.sleep(100)
    assert :sys.get_state(effects).backend_state.access_token == "new"
    assert {:ok, %{token: "new"}} = AtMcp.Effects.get_profile(effects, "someone")
  end
end
