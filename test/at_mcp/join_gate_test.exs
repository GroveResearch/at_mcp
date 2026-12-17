defmodule AtMcp.JoinGateTest do
  @moduledoc """
  An agent whose join waits for its principal's endorsement: its PDS refuses
  its key sign-in (`AccountPendingApproval`, which the helper reports as
  `pending_approval`). at_mcp keeps no record of the wait: the refusal's own
  line is what every call says, the account isn't retried by itself, and once
  the principal has endorsed it the same start signs in (the PDS completes
  the join on that sign-in).
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.Identities

  @waiting "This agent's join is waiting for its principal to endorse it (AccountPendingApproval). Once they have, its operator runs at_mcp-accounts setup NAME --resume (or reload), and the sign-in that follows completes the join."

  # A backend whose sign-in is refused as the PDS refuses a waiting agent's
  # key, until the test says it was endorsed.
  defmodule Probe do
    def login(opts) do
      did = opts[:did] || opts[:expected_did]
      send(:persistent_term.get({__MODULE__, opts[:handle]}), {:login, did})

      if :persistent_term.get({__MODULE__, :endorsed, opts[:handle]}, false),
        do: {:ok, %{did: did, mock: true}},
        else:
          {:error,
           AtMcp.Effects.Failure.new(:refused,
             detail: "pending_approval",
             message: AtMcp.JoinGateTest.waiting()
           )}
    end

    def refresh(session), do: {:ok, session}
  end

  def waiting, do: @waiting

  setup do
    network = Application.fetch_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      case network do
        {:ok, v} -> Application.put_env(:at_mcp, :network, v)
        :error -> Application.delete_env(:at_mcp, :network)
      end
    end)

    :ok
  end

  test "a waiting agent says its PDS's wait on every call and isn't retried; once endorsed it starts" do
    id = "join-gate-#{System.unique_integer([:positive])}"
    did = "did:plc:#{id}"
    handle = "#{id}.test"
    :persistent_term.put({Probe, handle}, self())

    on_exit(fn ->
      :persistent_term.erase({Probe, handle})
      :persistent_term.erase({Probe, :endorsed, handle})
    end)

    opts = [
      id: id,
      listen_enabled: false,
      backend: Probe,
      handle: handle,
      key_file: "/nonexistent/#{id}.json",
      expected_did: did,
      service: "https://pds.example"
    ]

    on_exit(fn -> Identities.stop_identity(id) end)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:authentication_failed, %Failure{detail: "pending_approval"}}} =
               Identities.start_identity(opts)

      assert_received {:login, ^did}
      refute AtMcp.Identity.whereis(id)

      said = AtMcp.Accounts.Unavailable.get(id)
      assert said.message == @waiting
      assert said.retried == false

      # A tool call over HTTP answers the wait, never that its operator
      # disconnected it, nor that its key was stopped or replaced.
      token = AtMcp.Test.Grant.token(id)

      response =
        Req.post!(AtMcp.Test.Grant.url(),
          headers: AtMcp.Test.Grant.headers(token),
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/call",
            params: %{name: "get_account_context", arguments: %{}}
          },
          retry: false
        )

      assert %{"code" => "account_unavailable", "reason" => "pending_approval", "retry" => "no"} =
               response.body["result"]["structuredContent"]

      text = hd(response.body["result"]["content"])["text"]
      assert text =~ "waiting for its principal to endorse it"
      refute text =~ "disconnected"
      refute text =~ "replaced"

      # Not tried again by itself: the first retry would come after a second.
      refute_receive {:login, _}, 1_500

      # Endorsed: the same start signs in.
      :persistent_term.put({Probe, :endorsed, handle}, true)
      assert {:ok, _} = Identities.start_identity(opts)
      assert_received {:login, ^did}
      assert AtMcp.Identity.whereis(id)
    end)
  end
end
