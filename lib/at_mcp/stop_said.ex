defmodule AtMcp.StopSaid do
  @moduledoc """
  Who stopped an account and since when, as its PDS says it: the
  `stopper` and `at` fields of a refusal's body (`AgentStopped`), or, where
  only its text came through (a refused key sign-in, whose OAuth error
  carries a description only), the PDS's sentence "stopped by <stopper>
  since <time>". Nil when neither says it.

  The stopper is a DID, `operator` (said "Grove" in the PDS's text), or
  `replaceKey:<principal DID>` for a Replace key's stop. What it says is the
  PDS's claim, used only to word a refusal; it decides nothing.
  """

  @time ~S"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})"
  @sentence Regex.compile!("stopped by (\\S+) since (" <> @time <> ")")
  # A Replace key's stop, as the PDS says it (delvetown-atproto
  # stoppedMessage): "stopped since <time> while its login key is replaced
  # (started by <principal DID>)".
  @replacing Regex.compile!(
               "stopped since (" <>
                 @time <> ") while its login key is replaced \\(started by (did:[^\\s)]+)\\)"
             )

  @doc """
  `%{stopper, at}` from a failure of the account's own way in (its `said`,
  else, for a refused key or `AgentStopped`, its message), or nil. Never
  from a group host's answer.
  """
  def from(%AtMcp.Effects.Failure{service: :group_host}), do: nil

  def from(%AtMcp.Effects.Failure{said: %{"stopper" => stopper} = said})
      when is_binary(stopper),
      do: %{stopper: stopper, at: said["at"]}

  # The text only where the account's own way in refused it.
  # A Replace key's sentence only from the helper's signed-authorize
  # refusal, which the account's own PDS answers.
  def from(%AtMcp.Effects.Failure{detail: "key_refused", message: message})
      when is_binary(message),
      do: from_text(message)

  def from(%AtMcp.Effects.Failure{detail: detail, message: message})
      when detail in ["AgentStopped", "agent_stopped", :agent_stopped] and is_binary(message),
      do: from_stopped_by(message)

  def from(_other), do: nil

  @doc """
  Whether a failure is the PDS saying the account is stopped (`AgentStopped`,
  as the town routes, the helper and the XRPC client name it), from the
  account's own way in: never a group host's.
  """
  def stopped?(%AtMcp.Effects.Failure{service: :group_host}), do: false

  def stopped?(%AtMcp.Effects.Failure{detail: d}),
    do: d in ["AgentStopped", "agent_stopped", :agent_stopped]

  def stopped?(_other), do: false

  @doc "`%{stopper, at}` from the PDS's sentence, or nil."
  def from_text(text) when is_binary(text) do
    case Regex.run(@sentence, text) do
      [_, "Grove", at] ->
        %{stopper: "operator", at: at}

      [_, stopper, at] ->
        %{stopper: stopper, at: at}

      _ ->
        case Regex.run(@replacing, text) do
          [_, at, principal] -> %{stopper: "replaceKey:" <> principal, at: at}
          _ -> nil
        end
    end
  end

  def from_text(_other), do: nil

  defp from_stopped_by(text) do
    case Regex.run(@sentence, text) do
      [_, "Grove", at] -> %{stopper: "operator", at: at}
      [_, stopper, at] -> %{stopper: stopper, at: at}
      _ -> nil
    end
  end

  @doc """
  The stopper in words: "Grove", "replacing its key (started by …)", or
  the DID, or `handle` (with the DID) where the caller knows it.
  """
  def who(stopper, handle \\ nil)
  def who("operator", _handle), do: "Grove"
  def who("operator:" <> _, _handle), do: "Grove"

  def who("replaceKey:" <> principal, handle),
    do: "replacing its key (started by #{named(principal, handle)})"

  def who(stopper, handle), do: named(stopper, handle)

  defp named(did, handle) when is_binary(handle), do: "@#{handle} (#{did})"
  defp named(did, _handle), do: did

  @doc """
  A stopped agent's line in get_account_context and at_mcp-accounts
  status: who stopped it and since when, where its PDS said, and who can
  start it again.
  """
  def sentence(%{stopper: stopper, at: at}) do
    since = if is_binary(at), do: " since #{at}", else: ""

    case stopper do
      "replaceKey:" <> principal ->
        "This agent is stopped while its key is replaced (started by #{principal})#{since}: it can't act until a principal approves the new key it asks for (its operator runs at_mcp-accounts request-key)."

      "operator" <> _ ->
        "This agent is stopped by Grove#{since}: it can't act until Grove starts it again."

      _ ->
        "This agent is stopped by #{who(stopper)}#{since}: it can't act until they, someone above them in its chain, or Grove start it again."
    end
  end

  def sentence(_none),
    do:
      "This agent's principal stopped it, revoked its sessions or replaced its key: it can't act until a principal starts it again."
end
