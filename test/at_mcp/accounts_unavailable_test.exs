defmodule AtMcp.Accounts.UnavailableTest do
  use ExUnit.Case, async: false

  alias AtMcp.Accounts.Unavailable
  alias AtMcp.Effects.Failure

  test "a rate-limited sign-in says so, with how long to wait, and keeps no credential" do
    failure =
      Failure.new(:indeterminate,
        status: 429,
        detail: "rate_limited",
        retry_after: 42,
        message: "Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ4In0.c2ln refused"
      )

    reason = Unavailable.reason({:error, {:authentication_failed, failure}})

    assert %{reason: "rate_limited", http_status: 429, error: "rate_limited", retry_after_s: 42} =
             reason

    assert reason.message =~ "retry after 42 s"
    assert reason.message =~ "tries it again by itself"
    assert reason.retried

    assert Map.keys(reason) -- [:reason, :http_status, :error, :retry_after_s, :retried, :message] ==
             []

    refute inspect(reason) =~ "eyJ"
  end

  test "another refusal names its status and error; an atom reason is named as it is" do
    # Refused: AtMcp.Accounts doesn't retry it, and the reason says so.
    assert %{reason: "AccountTakedown", http_status: 401, retried: false, message: message} =
             Unavailable.reason(
               {:error,
                {:authentication_failed,
                 Failure.new(:refused, status: 401, detail: "AccountTakedown")}}
             )

    assert message =~ "HTTP 401 (AccountTakedown)"
    assert message =~ "isn't tried again until the account is reconnected or reloaded"
    refute message =~ "by itself"

    assert %{reason: "account_runtime_unavailable"} =
             Unavailable.reason({:error, :account_runtime_unavailable})
  end

  test "the reason is kept until the account starts" do
    Unavailable.put("acct-u", {:error, Failure.new(:indeterminate, status: 429, retry_after: 5)})
    assert %{reason: "rate_limited", retry_after_s: 5} = Unavailable.get("acct-u")
    Unavailable.clear("acct-u")
    assert Unavailable.get("acct-u") == nil
  end
end
