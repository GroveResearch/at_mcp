defmodule AtMcp.JoinGateTest do
  @moduledoc """
  An agent waiting for its principal starts nothing (`AtMcp.Join.held/3`,
  called by `AtMcp.Accounts.Operation` before the account's runtime starts):
  no sign-in, no process, one line for every call, and no retry of its own.
  Once its PDS says `active`, the same start signs in and the waiting record
  goes. getJoinStatus is a local server, as the account's PDS.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure
  alias AtMcp.Identities

  # The account's PDS: getJoinStatus answers what the test set, and counts
  # each time it is asked.
  defmodule PDS do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/xrpc/town.delve.agent.getJoinStatus"} = conn, _opts) do
      {status, body} = :persistent_term.get({__MODULE__, :answer})
      :counters.add(:persistent_term.get({__MODULE__, :asked}), 1, 1)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end

    def call(conn, _opts), do: send_resp(conn, 404, "{}")
  end

  # A backend whose sign-in says so: a waiting account must never reach it.
  defmodule Probe do
    def login(opts) do
      did = opts[:did] || opts[:expected_did]
      send(:persistent_term.get({__MODULE__, opts[:handle]}), {:login, did})
      {:ok, %{did: did, mock: true}}
    end

    def refresh(session), do: {:ok, session}
  end

  setup do
    previous = Application.fetch_env(:at_mcp, :keys_dir)
    network = Application.fetch_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)
    dir = Path.join(System.tmp_dir!(), "at_mcp-join-gate-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :keys_dir, Path.join(dir, "keys"))

    asked = :counters.new(1, [])
    :persistent_term.put({PDS, :asked}, asked)
    ref = :"#{__MODULE__}.HTTP"

    start_supervised!(
      {Plug.Cowboy, scheme: :http, plug: PDS, options: [port: 0, ip: {127, 0, 0, 1}, ref: ref]}
    )

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:at_mcp, :keys_dir, v)
        :error -> Application.delete_env(:at_mcp, :keys_dir)
      end

      case network do
        {:ok, v} -> Application.put_env(:at_mcp, :network, v)
        :error -> Application.delete_env(:at_mcp, :network)
      end

      :persistent_term.erase({PDS, :answer})
      :persistent_term.erase({PDS, :asked})
      File.rm_rf!(dir)
    end)

    %{service: "http://127.0.0.1:#{:ranch.get_port(ref)}", asked: asked}
  end

  defp answer(status, body), do: :persistent_term.put({PDS, :answer}, {status, body})

  test "a waiting agent signs nothing in and isn't retried; once active it starts and the record goes",
       %{service: service, asked: asked} do
    id = "join-gate-#{System.unique_integer([:positive])}"
    did = "did:plc:#{id}"
    handle = "#{id}.test"
    :persistent_term.put({Probe, handle}, self())
    on_exit(fn -> :persistent_term.erase({Probe, handle}) end)

    entry = %{
      "id" => id,
      "principal" => "did:plc:principal",
      "principal_handle" => "boss.example",
      "expires_at" => "2026-12-11T02:00:00Z"
    }

    :ok = AtMcp.Join.Pending.put(did, entry)
    answer(200, %{"status" => "pendingApproval", "expiresAt" => "2026-12-11T02:00:00Z"})

    opts = [
      id: id,
      listen_enabled: false,
      backend: Probe,
      handle: handle,
      key_file: "/nonexistent/#{id}.json",
      expected_did: did,
      service: service
    ]

    on_exit(fn -> Identities.stop_identity(id) end)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:authentication_failed, %Failure{detail: "pending_approval"}}} =
               Identities.start_identity(opts)

      refute_received {:login, _}
      refute AtMcp.Identity.whereis(id)
      assert :counters.get(asked, 1) == 1

      said = AtMcp.Accounts.Unavailable.get(id)
      assert said.message == AtMcp.Join.pending_line(entry, "2026-12-11T02:00:00Z")
      assert said.retried == false

      # A tool call over HTTP answers the waiting line, never that its
      # operator disconnected it (staging rd-20261204-1233-l7, 1a).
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
      assert text =~ "waiting for @boss.example to approve it"
      refute text =~ "disconnected"

      # Not tried again by itself: the first retry would come after a second.
      refute_receive {:login, _}, 1_500
      assert :counters.get(asked, 1) == 1
      assert AtMcp.Join.Pending.get(did) == entry

      # Approved: the same start signs in, and the record goes.
      answer(200, %{"status" => "active"})
      assert {:ok, _} = Identities.start_identity(opts)
      assert_received {:login, ^did}
      assert AtMcp.Identity.whereis(id)
      assert AtMcp.Join.Pending.get(did) == nil
    end)
  end
end
