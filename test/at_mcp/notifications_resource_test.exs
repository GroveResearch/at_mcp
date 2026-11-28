defmodule AtMcp.NotificationsResourceTest do
  @moduledoc """
  An account's notifications as an MCP resource, against the wire: a
  connection lists only its own account's, reads what `get_notifications`
  would return, subscribes to it, and is told when a notification that asks
  something of its agent arrives. Another account's is refused.
  """
  use ExUnit.Case, async: false

  alias AtMcp.Test.Grant

  defp start(id, did) do
    {:ok, _} =
      AtMcp.Identities.start_identity(
        id: id,
        listen_enabled: false,
        backend: AtMcp.Test.MockBackend,
        backend_state: %{did: did, mock: true},
        expected_did: did,
        write_quota: AtMcp.Test.QuotaFixture.quota(1)
      )

    on_exit(fn -> AtMcp.Identities.stop_identity(id) end)
    {client, _token} = Grant.client(id)
    client
  end

  defp event(did, reason),
    do: %{
      source: :notifications,
      kind: :inbound_notification,
      matched_did: did,
      reason: reason,
      uri: "at://did:plc:friend/app.bsky.feed.post/#{System.unique_integer([:positive])}",
      author: %{did: "did:plc:friend"},
      indexed_at: "2026-11-28T10:00:00.000Z"
    }

  test "a connection lists, reads and subscribes to its own account's notifications, and is told when one arrives" do
    alice = "did:plc:resalice"
    bob = "did:plc:resbob"
    client = start("res_alice", alice)
    _bob_client = start("res_bob", bob)
    own = AtMcp.Wake.uri(alice)

    assert {:ok, %{resources: [resource]}} = list(client)
    assert (resource["uri"] || resource[:uri]) == own

    assert {:ok, read} = ExMCP.Client.read_resource(client, own, format: :map)
    contents = Map.get(read, "contents") || Map.fetch!(read, :contents)
    assert [%{} = text] = contents
    assert is_binary(Map.get(text, "text") || Map.fetch!(text, :text))

    # Another account's resource is neither readable nor subscribable.
    assert {:error, _} = ExMCP.Client.read_resource(client, AtMcp.Wake.uri(bob))

    # Asking to hear of both, it hears only of its own.
    {:ok, listener} =
      ExMCP.Client.listen(client, %{"resourceSubscriptions" => [own, AtMcp.Wake.uri(bob)]})

    # A like asks nothing of the agent; a mention does. Bob's mention isn't
    # alice's to hear about.
    AtMcp.Listen.notify(event(alice, "like"))
    AtMcp.Listen.notify(event(bob, "mention"))
    refute_receive {:ex_mcp_subscription, ^listener, _, _}, 300

    AtMcp.Listen.notify(event(alice, "mention"))

    assert_receive {:ex_mcp_subscription, ^listener, "notifications/resources/updated",
                    %{"uri" => ^own}},
                   2_000
  end

  defp list(client) do
    case ExMCP.Client.list_resources(client, format: :map) do
      {:ok, %{"resources" => resources}} -> {:ok, %{resources: resources}}
      {:ok, %{resources: resources}} -> {:ok, %{resources: resources}}
      other -> other
    end
  end
end
