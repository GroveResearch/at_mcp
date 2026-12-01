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
end
