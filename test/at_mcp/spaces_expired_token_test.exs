defmodule AtMcp.SpacesExpiredTokenTest do
  @moduledoc """
  A PDS answers an expired access JWT with 400 `ExpiredToken` ("Token has
  expired"). The invite inbox's background pass (`AtMcp.Spaces.InboxTokens`)
  registers the inbox and group spaces with the town AppView through the
  account's PDS, on the account's own session: an app-password session that
  nothing else used since its access JWT expired must be refreshed by that
  refusal and the registration made again, as any other call's is, or every
  pass fails with the same line until a tool call happens to refresh it.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AtMcp.Effects.Failure
  alias AtMcp.Test.FakePDS

  @expired {400, %{error: "ExpiredToken", message: "Token has expired"}}
  @fresh {200,
          %{
            accessJwt: "access-2",
            refreshJwt: "refresh-2",
            did: "did:plc:self",
            handle: "self.example"
          }}

  defp register, do: AtMcp.Network.nsid("notification.registerSpace")

  defp effects(answers) do
    {session, pds} = FakePDS.start(answers: answers)

    effects =
      start_supervised!(
        {AtMcp.Effects,
         backend: AtMcp.Effects.ProtoRune,
         backend_state: session,
         write_quota: AtMcp.Test.QuotaFixture.quota(10)},
        id: make_ref()
      )

    %{effects: effects, pds: pds, session: session}
  end

  test "a 400 ExpiredToken from registerSpace is a refused credential, not a refused request" do
    %{session: session} = effects(%{register() => @expired})

    assert {:error, %Failure{kind: :auth_refused, status: 400, detail: :expired_token}} =
             AtMcp.Spaces.register_inbox_now(session)

    assert {:error, %Failure{kind: :auth_refused, status: 400, detail: :expired_token}} =
             AtMcp.Spaces.recheck_appview(
               session,
               "did:plc:group",
               "at:space/did:plc:group/org.atgrp.members/self"
             )
  end

  test "the inbox keep-alive refreshes an expired session and registers again" do
    %{effects: effects, pds: pds} =
      effects(%{
        register() => [@expired, {200, %{status: "registered"}}],
        "com.atproto.server.refreshSession" => @fresh
      })

    assert {:ok, "registered"} = AtMcp.Effects.spaces(effects, :register_inbox_now, [])

    assert [%{authorization: "Bearer access"}, %{authorization: "Bearer access-2"}] =
             FakePDS.sent(pds, register())

    assert [%{authorization: "Bearer refresh"}] =
             FakePDS.sent(pds, "com.atproto.server.refreshSession")
  end

  test "a group's AppView check refreshes an expired session and registers again" do
    %{effects: effects, pds: pds} =
      effects(%{
        register() => [@expired, {200, %{}}],
        "com.atproto.server.refreshSession" => @fresh
      })

    members = "at:space/did:plc:group/org.atgrp.members/self"

    assert {:ok, _} =
             AtMcp.Effects.spaces(effects, :recheck_appview, ["did:plc:group", members])

    assert [%{authorization: "Bearer access"}, %{authorization: "Bearer access-2"}] =
             FakePDS.sent(pds, register())
  end

  test "a failed inbox token hand-off names the account it is for" do
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: :warning) end)

    # No Spaces helper runs here, so the hand-off fails before it is sent.
    %{effects: effects} = effects(%{})

    log =
      capture_log([level: :info], fn ->
        assert :failed = AtMcp.Spaces.InboxTokens.vouch(effects)
      end)

    assert log =~ "handing the town AppView an inbox token for did:plc:self failed"
  end
end
