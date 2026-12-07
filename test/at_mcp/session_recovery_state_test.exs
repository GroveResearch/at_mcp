defmodule AtMcp.SessionRecoveryStateTest do
  # Production write journey, 2026-12-06 and 2026-12-07: a refresh of the
  # account's OAuth session that the PDS answered, then identity_status
  # said "not logged in" while the session worked, and nothing was sent.
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure

  defmodule Backend do
    @moduledoc false
    # An OAuth account whose session nears its expiry. Its refresh is as a
    # test sets it (:recovery_test_refresh): :ok, {:slow, ms} or
    # {:fail, failure}; signing in again likewise (:recovery_test_login).
    def login(_opts) do
      case Application.get_env(:at_mcp, :recovery_test_login, :ok) do
        {:fail, f} -> {:error, f}
        _ -> {:ok, session(10)}
      end
    end

    def refresh(_stale) do
      case Application.get_env(:at_mcp, :recovery_test_refresh, :ok) do
        {:slow, ms} ->
          Process.sleep(ms)
          {:ok, session(3600)}

        {:fail, f} ->
          {:error, f}

        :ok ->
          {:ok, session(3600)}
      end
    end

    def get_unread_count(_session), do: {:ok, %{count: 0}}

    defp session(ttl) do
      %ProtoRune.Atproto.OAuth.Session{
        did: "did:plc:recoverytestxxxxxxxxxxxx",
        handle: "recovery.test",
        access_token: "tok",
        token_type: "DPoP",
        scope: "atproto",
        expires_at: System.system_time(:second) + ttl,
        service_url: "https://pds.invalid",
        issuer: "https://pds.invalid",
        dpop_key: :crypto.strong_rand_bytes(32),
        dpop_jwk: %{}
      }
    end
  end

  setup do
    on_exit(fn ->
      for k <- [
            :recovery_test_refresh,
            :recovery_test_login,
            :call_deadline_ms,
            :session_deadline_ms
          ],
          do: Application.delete_env(:at_mcp, k)
    end)

    {:ok, effects} = AtMcp.Test.QuotaFixture.start_effects(backend: Backend)
    assert {:ok, _} = AtMcp.Effects.login(effects)
    assert AtMcp.Effects.logged_in?(effects)
    %{effects: effects}
  end

  defp logged_in(effects) do
    {:ok, status} = AtMcp.MCP.Tools.identity_status(effects)
    status.logged_in
  end

  test "a refresh whose outcome is unknown, and a sign-in that couldn't be made, leave the account signed in",
       %{effects: effects} do
    unknown = Failure.new(:indeterminate, detail: :refresh_unknown, message: "no answer")
    Application.put_env(:at_mcp, :recovery_test_refresh, {:fail, unknown})
    Application.put_env(:at_mcp, :recovery_test_login, {:fail, unknown})

    # The session is within its margin: the call recovers it first.
    _ = AtMcp.Effects.get_unread_count(effects)

    assert logged_in(effects) == true
  end

  # The helper answers a refresh within its own 60 s; a call gives up after
  # 20 s. The refresh goes on past the call that started it, and the
  # session it gives is the account's.
  test "a refresh slower than the call's deadline goes on, and its session is kept", %{
    effects: effects
  } do
    Application.put_env(:at_mcp, :call_deadline_ms, 300)
    Application.put_env(:at_mcp, :recovery_test_refresh, {:slow, 1_000})
    before = :sys.get_state(effects).backend_state.expires_at

    assert {:error, _} = AtMcp.Effects.get_unread_count(effects)
    assert logged_in(effects) == true

    # Once the helper has answered, the account holds the new session.
    Process.sleep(1_200)
    after_refresh = :sys.get_state(effects).backend_state.expires_at
    assert after_refresh > before + 600
    Application.put_env(:at_mcp, :recovery_test_refresh, {:fail, :unexpected})
    assert {:ok, _} = AtMcp.Effects.get_unread_count(effects)
  end

  # Past even the session's own deadline (the helper never answered):
  # nothing refused the session, so it stays the account's.
  test "a refresh that outlasts the session's deadline leaves the account signed in", %{
    effects: effects
  } do
    Application.put_env(:at_mcp, :call_deadline_ms, 200)
    Application.put_env(:at_mcp, :session_deadline_ms, 400)
    Application.put_env(:at_mcp, :recovery_test_refresh, {:slow, 2_000})

    _ = AtMcp.Effects.get_unread_count(effects)
    Process.sleep(500)

    assert logged_in(effects) == true
  end

  # A refusal still ends it, as before.
  test "a refresh refused, and a sign-in refused, log the account out", %{effects: effects} do
    refused = Failure.new(:auth_refused, detail: "session_lost", message: "refused")
    Application.put_env(:at_mcp, :recovery_test_refresh, {:fail, refused})
    Application.put_env(:at_mcp, :recovery_test_login, {:fail, refused})

    _ = AtMcp.Effects.get_unread_count(effects)

    assert logged_in(effects) == false
  end
end
