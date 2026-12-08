defmodule AtMcp.ScopeLexiconTest do
  @moduledoc """
  A PDS whose lexicon authority hasn't published a permission's lexicon
  refuses every sign-in asking for it (its OAuth provider: 400
  invalid_request, "Unable to resolve Lexicon schema <nsid>"). at_mcp says
  that, with what fixes it, wherever a sign-in's failure is said.
  """
  use ExUnit.Case, async: true

  alias AtMcp.Effects.Failure

  @refused {:error,
            Failure.new(:refused,
              status: 400,
              detail: "invalid_request",
              message: "Unable to resolve Lexicon schema town.delve.agent.inbox"
            )}

  test "a sign-in refused for a lexicon the PDS can't resolve names it and what fixes it" do
    assert {:error, %Failure{kind: :refused, detail: :scope_lexicon_missing, message: m}} =
             AtMcp.Spaces.Login.lexicon_missing(@refused)

    assert m =~ "town.delve.agent.inbox"
    assert m =~ "publishes that lexicon"
    assert m =~ "Nothing is wrong with the key"

    # Any other failure is left as it is.
    other = {:error, Failure.new(:refused, detail: "invalid_grant", message: "nope")}
    assert AtMcp.Spaces.Login.lexicon_missing(other) == other
    assert AtMcp.Spaces.Login.lexicon_missing({:ok, %{}}) == {:ok, %{}}
  end

  test "an account that couldn't start for it says the same, not a bare status, and isn't retried" do
    {:error, failure} = AtMcp.Spaces.Login.lexicon_missing(@refused)
    said = AtMcp.Accounts.Unavailable.reason({:error, {:authentication_failed, failure}})

    assert said.reason == "scope_lexicon_missing"
    assert said.message =~ "can't resolve the lexicon for town.delve.agent.inbox"
    assert said.retried == false
  end
end
