defmodule AtMcp.SpacesHelperFailureTest do
  use ExUnit.Case, async: true

  alias AtMcp.Effects.Failure
  alias AtMcp.Spaces.Helper

  # A limited sign-in is indeterminate: the same sign-in may pass once the
  # wait is over, so an account that hit it is tried again, never left
  # stopped. How long to wait comes with it.
  test "a limited sign-in keeps its kind and how long to wait" do
    error = %{
      "message" => "the PDS is limiting sign-ins from this address (HTTP 429); retry after 112 s",
      "data" => %{"class" => "indeterminate", "code" => "rate_limited", "retryAfter" => 112}
    }

    assert %Failure{kind: :indeterminate, detail: "rate_limited", retry_after: 112} =
             Helper.failure(error)

    assert Failure.kind(Helper.failure(error)) == :indeterminate
  end

  test "a wait that isn't a positive whole number of seconds is left out" do
    for value <- [nil, 0, -5, "112", 1.5] do
      error = %{
        "message" => "m",
        "data" => %{"class" => "refused", "code" => "rate_limited", "retryAfter" => value}
      }

      assert %Failure{retry_after: nil} = Helper.failure(error)
    end
  end

  # #473: the helper's guard refusing a host (a did:web group host that
  # resolves to a private address, say), as get_space_feed meets it: said
  # with its own code, as at_mcp's refusal before sending, never as "the
  # account's service answered", and not to be retried.
  test "the helper's guard refusal is host_refused on the tool's answer, not the service's" do
    error = %{
      "message" =>
        "at_mcp didn't connect to group.example.org: Hostname resolved to non-unicast address. A host named by a DID document is reached only over https at a public address; nothing was sent.",
      "data" => %{"class" => "refused", "code" => "host_refused", "host" => "group.example.org"}
    }

    failure = Helper.failure(error)
    assert %Failure{kind: :refused, detail: :host_refused} = failure

    {:ok, %{isError: true, structuredContent: said, content: [%{text: text} | _]}, :state} =
      AtMcp.MCP.Tools.respond({:error, failure}, :state)

    assert said.code == "host_refused"
    assert said.retry == "no"
    assert text =~ "group.example.org"
    assert text =~ "nothing was sent"
    refute text =~ "the account's service answered"
  end
end
