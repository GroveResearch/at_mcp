defmodule AtMcp.WriteOutcomeTest do
  use ExUnit.Case, async: false

  defmodule Backend do
    # References are read before the write quota is charged; nothing here
    # refers to another record.
    def prepare_post(%{mode: :prepare_auth_refused}, _text, _opts),
      do: {:error, AtMcp.Effects.Failure.new(:auth_refused, status: 401)}

    def prepare_post(session, _text, opts) do
      Agent.update(session.ledger, &Map.update!(&1, :preparations, fn n -> n + 1 end))
      resolve_references(session, opts)
    end

    def resolve_references(_state, opts), do: {:ok, opts}

    def post(session, text, _opts \\ []), do: perform(session, text)
    def update_seen(session, _seen), do: perform(session, "seen")

    def login(opts) do
      case Application.get_env(:at_mcp, :write_outcome_login) do
        # The PDS's answer to a stopped agent's key: refused, and counted.
        {:key_refused, test} ->
          send(test, :signed_in_with_key)
          send(test, {:login_opts, opts})

          {:error,
           AtMcp.Effects.Failure.new(:auth_refused,
             status: 401,
             detail: "key_refused",
             message: "the PDS refused this account's login key (invalid_token)"
           )}

        # The PDS's answer to a stopped agent's signed authorize, as the
        # helper passes it on: the key's refusal, with the PDS's words.
        {:agent_stopped, test, status, said} ->
          send(test, :signed_in_with_key)

          {:error,
           AtMcp.Effects.Failure.new(:auth_refused,
             status: status,
             detail: "key_refused",
             message: "the PDS refused this account's login key (AgentStopped): " <> said
           )}

        # Taken down, then reversed: refused until the test says the
        # reversal landed, then signed in.
        {:takedown, test, reversed, ledger} ->
          send(test, :signed_in_with_key)

          if :persistent_term.get(reversed, false),
            do: {:ok, %{did: "did:plc:fixture", ledger: ledger, mode: :success}},
            else:
              {:error,
               AtMcp.Effects.Failure.new(:auth_refused,
                 status: 401,
                 detail: "key_refused",
                 message: "the PDS refused this account's login key (invalid_token)"
               )}

        _ ->
          {:error, AtMcp.Effects.Failure.new(:auth_refused)}
      end
    end

    # The PDS's answer to a paused agent's sign-in (its principal's account
    # deactivated), exactly as it sends it.
    def refresh(%{mode: :paused_sign_in} = session) do
      Agent.update(session.ledger, &Map.update!(&1, :refreshes, fn n -> n + 1 end))

      {:error,
       AtMcp.Effects.Failure.new(:refused,
         status: 401,
         detail: "AgentPaused",
         message: "This agent is paused: its principal's account is deactivated"
       )}
    end

    def refresh(%{mode: :auth_refused_permanently} = session) do
      Agent.update(session.ledger, &Map.update!(&1, :refreshes, fn n -> n + 1 end))
      {:error, AtMcp.Effects.Failure.new(:auth_refused, detail: :refresh_refused)}
    end

    def refresh(session) do
      Agent.update(session.ledger, &Map.update!(&1, :refreshes, fn n -> n + 1 end))
      {:ok, %{session | mode: :success}}
    end

    defp perform(session, text) do
      Agent.update(session.ledger, &Map.update!(&1, :attempts, fn n -> n + 1 end))

      cond do
        session.mode == :pausable and Agent.get(session.ledger, &Map.get(&1, :paused, false)) ->
          # The PDS's answer to a paused agent's call, exactly as it sends it.
          {:error,
           AtMcp.Effects.Failure.new(:auth_refused,
             status: 401,
             detail: "AgentPaused",
             message: "This agent is paused: its principal's account is deactivated"
           )}

        session.mode == :pausable ->
          Agent.update(
            session.ledger,
            &Map.update!(&1, :records, fn records -> records ++ [text] end)
          )

          {:ok, %{uri: "at://did:plc:fixture/app.bsky.feed.post/1"}}

        true ->
          perform_mode(session, text)
      end
    end

    defp perform_mode(session, text) do
      if session.mode in [:auth_refused, :auth_refused_permanently, :paused_sign_in] do
        # The backend declares the credential was refused; AtMcp may recover once.
        {:error, AtMcp.Effects.Failure.new(:auth_refused, status: 400, detail: :expired_token)}
      else
        # The independently retained remote record exists before its response is
        # lost. Repeating this operation would create another record.
        Agent.update(
          session.ledger,
          &Map.update!(&1, :records, fn records -> records ++ [text] end)
        )

        case session.mode do
          :output_timeout ->
            # The input check has already succeeded. Force only the later
            # output check to time out, after this write was recorded.
            Application.put_env(:ex_mcp, :json_schema, validation_timeout_ms: 0)
            {:ok, %{uri: "at://did:plc:fixture/app.bsky.feed.post/1"}}

          :success ->
            {:ok, %{uri: "at://did:plc:fixture/app.bsky.feed.post/1"}}

          :malformed ->
            {:ok, %{uri: 42}}

          :timeout ->
            {:error, %Req.TransportError{reason: :timeout}}

          :exit ->
            exit(:connection_closed)

          :exception ->
            raise "private backend detail"

          :expired_text ->
            {:error, "response deadline expired"}

          :proxy ->
            {:error, AtMcp.Effects.Failure.new(:indeterminate, status: 503)}

          :proxy_401 ->
            {:error, %{http_status: 401, message: "proxy says expired"}}
        end
      end
    end
  end

  # update_seen is documented as not counting against the write quota. Its recovery retry must not
  # take one either, or marking notifications seen would spend an account's
  # writes and be refused once they ran out.
  @paused_text "This agent is paused: its principal has deactivated their account. Nothing was applied."

  # Each sign-in with a key is a signed authorize the PDS counts against the
  # address: a key it refused (the agent stopped) isn't tried again on every
  # call or notification sweep, only after a hold.
  test "a stopped agent's refused key isn't signed in with again on each call, only after the hold" do
    Application.put_env(:at_mcp, :write_outcome_login, {:key_refused, self()})
    Application.put_env(:at_mcp, :key_refused_hold_ms, 300)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :write_outcome_login)
      Application.delete_env(:at_mcp, :key_refused_hold_ms)
    end)

    {effects, _ledger} =
      fixture(:auth_refused_permanently, handle: "scout.test", key_file: "/nonexistent/key.json")

    for _ <- 1..3 do
      assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} =
               AtMcp.Effects.post(effects, "while stopped")
    end

    assert_received :signed_in_with_key
    refute_received :signed_in_with_key
    assert AtMcp.Effects.stopped(effects) == "key_refused"

    # Past the hold, a call tries the key once more.
    Process.sleep(350)

    assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} =
             AtMcp.Effects.post(effects, "after the hold")

    assert_received :signed_in_with_key
  end

  # A call refused for its session (invalid_token, or a refresh refused
  # invalid_grant) signs in with the key once; a stopped agent's key is
  # refused AgentStopped, and the call says who stopped it and when, in
  # at_mcp's words and then the PDS's.
  for {status, label} <- [{401, "401"}, {400, "400"}] do
    test "recovery signs in with the key once and reaches the stop the PDS names (#{label})" do
      said =
        "This account is stopped by did:plc:principalfixture since 2026-12-08T04:00:00.000Z: ask them, or Grove, to start it (anyone above them can too)"

      Application.put_env(
        :at_mcp,
        :write_outcome_login,
        {:agent_stopped, self(), unquote(status), said}
      )

      Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :write_outcome_login)
        Application.delete_env(:at_mcp, :key_refused_hold_ms)
      end)

      {effects, _ledger} =
        fixture(:auth_refused_permanently,
          handle: "scout.test",
          key_file: "/nonexistent/key.json"
        )

      assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"} = refused} =
               AtMcp.Effects.post(effects, "while stopped")

      assert_received :signed_in_with_key
      refute_received :signed_in_with_key

      assert {:ok, %{structuredContent: out, content: [%{text: text}]}, _} =
               AtMcp.MCP.Tools.respond({:error, refused}, %{effects: effects})

      assert %{code: "agent_stopped", stopper: "did:plc:principalfixture"} = out
      assert out.stopped_at == "2026-12-08T04:00:00.000Z"
      refute Map.has_key?(out, :operator_hint)
      assert text =~ ~r/^error: This agent is stopped by \S+ since 2026-12-08T04:00:00\.000Z/
      assert String.ends_with?(String.trim(text), "(The PDS said: \"" <> said <> "\")")
    end
  end

  # A stopped agent's call ends its session (the key is refused at the
  # sign-in that follows): identity_status, logged out, still says why.
  test "a stopped agent's identity_status says it was stopped, though logged out" do
    Application.put_env(:at_mcp, :write_outcome_login, {:key_refused, self()})
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :write_outcome_login)
      Application.delete_env(:at_mcp, :key_refused_hold_ms)
    end)

    {effects, _ledger} =
      fixture(:auth_refused_permanently, handle: "scout.test", key_file: "/nonexistent/key.json")

    assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} =
             AtMcp.Effects.post(effects, "after the stop")

    assert {:ok, %{logged_in: false, can_act: false, stopped: stopped} = status} =
             AtMcp.MCP.Tools.identity_status(effects)

    assert stopped =~ "principal stopped it"
    refute Map.has_key?(status, :logged_out)
  end

  test "calls answered from the hold don't move the next sign-in later" do
    Application.put_env(:at_mcp, :write_outcome_login, {:key_refused, self()})
    Application.put_env(:at_mcp, :key_refused_hold_ms, 300)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :write_outcome_login)
      Application.delete_env(:at_mcp, :key_refused_hold_ms)
    end)

    {effects, _ledger} =
      fixture(:auth_refused_permanently, handle: "scout.test", key_file: "/nonexistent/key.json")

    assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} =
             AtMcp.Effects.post(effects, "the stop")

    assert_received :signed_in_with_key
    started = System.monotonic_time(:millisecond)

    # A call every 50 ms, past the hold: one of them signs in again.
    Stream.repeatedly(fn ->
      Process.sleep(50)
      AtMcp.Effects.post(effects, "again")
    end)
    |> Enum.take_while(fn _ -> System.monotonic_time(:millisecond) - started < 600 end)

    assert_received :signed_in_with_key
  end

  # An operator reverses a takedown, or a principal starts the agent again:
  # the refused key's first hold is short, so the agent acts again within a
  # minute, with no reload.
  test "a reversed takedown: the agent acts again within 60 s" do
    assert {first, cap} = AtMcp.Effects.key_refused_backoff()
    assert first <= 30_000 and cap == 600_000
    # The time scaled down: the first hold here is 150 ms, standing for 30 s.
    reversed = {__MODULE__, make_ref()}
    Application.put_env(:at_mcp, :key_refused_hold_ms, 150)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :write_outcome_login)
      Application.delete_env(:at_mcp, :key_refused_hold_ms)
    end)

    {effects, ledger} =
      fixture(:auth_refused_permanently, handle: "scout.test", key_file: "/nonexistent/key.json")

    Application.put_env(:at_mcp, :write_outcome_login, {:takedown, self(), reversed, ledger})

    assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} =
             AtMcp.Effects.post(effects, "taken down")

    # The reversal lands; calls keep coming, as a client's would.
    :persistent_term.put(reversed, true)
    on_exit(fn -> :persistent_term.erase(reversed) end)
    started = System.monotonic_time(:millisecond)

    acted =
      Stream.repeatedly(fn ->
        Process.sleep(25)
        AtMcp.Effects.post(effects, "back")
      end)
      |> Enum.find(fn r ->
        match?({:ok, _}, r) or System.monotonic_time(:millisecond) - started > 1_200
      end)

    assert {:ok, _} = acted
    # Within 2 holds (60 s at the real scale).
    assert System.monotonic_time(:millisecond) - started <= 300
    assert Agent.get(ledger, & &1.records) |> Enum.member?("back")
  end

  # A principal starts its agent again on this installation: the new key is
  # enrolled here, so the agent doesn't wait out its old key's hold.
  test "a key enrolled here ends the old key's hold at once" do
    reenrolled = {__MODULE__, make_ref()}
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :write_outcome_login)
      Application.delete_env(:at_mcp, :key_refused_hold_ms)
      :persistent_term.erase(reenrolled)
    end)

    {effects, ledger} =
      fixture(:auth_refused_permanently,
        handle: "scout.test",
        key_file: "/nonexistent/key.json",
        expected_did: "did:plc:fixture"
      )

    Application.put_env(:at_mcp, :write_outcome_login, {:takedown, self(), reenrolled, ledger})

    assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} =
             AtMcp.Effects.post(effects, "stopped")

    assert_received :signed_in_with_key
    # The new key is enrolled at the PDS; the hold would keep it unused.
    :persistent_term.put(reenrolled, true)

    assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} =
             AtMcp.Effects.post(effects, "still held")

    refute_received :signed_in_with_key

    # Another agent's new key changes nothing here.
    AtMcp.Effects.key_enrolled(effects, "did:plc:someoneelse")
    assert AtMcp.Effects.stopped(effects) == "key_refused"

    AtMcp.Effects.key_enrolled(effects, "did:plc:fixture")
    assert AtMcp.Effects.stopped(effects) == nil
    assert {:ok, _} = AtMcp.Effects.post(effects, "started again")
    assert_received :signed_in_with_key
    assert "started again" in Agent.get(ledger, & &1.records)
  end

  # A key that stays refused: each hold doubles, so it is tried less and less.
  test "a key that stays refused is tried again less and less often" do
    Application.put_env(:at_mcp, :write_outcome_login, {:key_refused, self()})
    Application.put_env(:at_mcp, :key_refused_hold_ms, 50)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :write_outcome_login)
      Application.delete_env(:at_mcp, :key_refused_hold_ms)
    end)

    {effects, _ledger} =
      fixture(:auth_refused_permanently, handle: "scout.test", key_file: "/nonexistent/key.json")

    started = System.monotonic_time(:millisecond)

    Stream.repeatedly(fn ->
      AtMcp.Effects.post(effects, "again")
      Process.sleep(10)
    end)
    |> Enum.take_while(fn _ -> System.monotonic_time(:millisecond) - started < 800 end)

    tries = length(for :signed_in_with_key <- drain_messages(), do: 1)
    # Holds of 50, 100, 200, 400 ms: about 5 sign-ins in 800 ms, not 16.
    assert tries in 3..6, "#{tries} sign-ins"
  end

  # A login its operator asks for (starting, reconnecting, reloading) isn't
  # held by at_mcp's own sign-in budget; a call's sign-in is.
  test "an explicit login carries priority; a call's sign-in doesn't" do
    Application.put_env(:at_mcp, :write_outcome_login, {:key_refused, self()})
    Application.put_env(:at_mcp, :key_refused_hold_ms, 0)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :write_outcome_login)
      Application.delete_env(:at_mcp, :key_refused_hold_ms)
    end)

    {effects, _ledger} =
      fixture(:auth_refused_permanently, handle: "scout.test", key_file: "/nonexistent/key.json")

    AtMcp.Effects.post(effects, "a call")
    assert_received {:login_opts, call_opts}
    refute call_opts[:priority]

    # Effects.login/1 (Listen's eager login) is no operator's: no priority.
    AtMcp.Effects.login(effects)
    assert_received {:login_opts, eager_opts}
    refute eager_opts[:priority]

    # Only the operator's (Accounts' start, reconnect, reload) has it.
    AtMcp.Effects.authenticate(effects, priority: true)
    assert_received {:login_opts, explicit_opts}
    assert explicit_opts[:priority] == true
  end

  # An eager login on a held key sends nothing: only the operator's skips
  # the hold.
  test "Effects.login on a held key sends nothing; authenticate still tries" do
    Application.put_env(:at_mcp, :write_outcome_login, {:key_refused, self()})
    Application.put_env(:at_mcp, :key_refused_hold_ms, 60_000)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :write_outcome_login)
      Application.delete_env(:at_mcp, :key_refused_hold_ms)
    end)

    {effects, _ledger} =
      fixture(:auth_refused_permanently, handle: "scout.test", key_file: "/nonexistent/key.json")

    AtMcp.Effects.post(effects, "the refusal")
    assert_received :signed_in_with_key

    assert {:error, %AtMcp.Effects.Failure{detail: "key_refused"}} = AtMcp.Effects.login(effects)
    refute_received :signed_in_with_key

    # at_mcp's own retry (authenticate without priority) is held too.
    assert {:error, _} = AtMcp.Effects.authenticate(effects)
    refute_received :signed_in_with_key

    AtMcp.Effects.authenticate(effects, priority: true)
    assert_received :signed_in_with_key
  end

  defp drain_messages(acc \\ []) do
    receive do
      m -> drain_messages([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a paused agent's call says agent_paused, keeps its session and signs in nowhere" do
    {effects, ledger} = fixture(:pausable)
    Agent.update(ledger, &Map.put(&1, :paused, true))

    assert {:error, %AtMcp.Effects.Failure{detail: "AgentPaused"} = paused} =
             AtMcp.Effects.post(effects, "while paused")

    assert AtMcp.Effects.logged_in?(effects)
    assert Agent.get(ledger, & &1.refreshes) == 0

    assert {:ok,
            %{
              isError: true,
              structuredContent: %{code: "agent_paused", retry: "no"},
              content: [%{text: text}]
            }, :state} = AtMcp.MCP.Tools.respond({:error, paused}, :state)

    assert text =~ @paused_text
    assert text =~ "It resumes by itself when its principal reactivates the account"
    refute text =~ "stopped"
    # What only the operator can do is a field, never in the sentence a model
    # passes on to a person.
    refute text =~ "at_mcp-accounts"

    assert AtMcp.Effects.stopped(effects) == "AgentPaused"

    # Reactivated: the same session acts again, with no reload or sign-in,
    # and the pause is over: nothing says it was paused any more.
    Agent.update(ledger, &Map.put(&1, :paused, false))
    assert {:ok, _} = AtMcp.Effects.post(effects, "after reactivation")
    assert Agent.get(ledger, & &1.refreshes) == 0
    assert AtMcp.Effects.stopped(effects) == nil
  end

  # Every call of a paused or stopped agent fails, so it can't look its
  # principal up: the refusal names them, and what that person can do.
  test "a paused or stopped agent's refusal names its principal and what they can do" do
    dir = Path.join(System.tmp_dir!(), "principal-name-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :state_home_path, Path.join(dir, "agent-state-spaces.json"))

    on_exit(fn ->
      Application.delete_env(:at_mcp, :state_home_path)
      File.rm_rf!(dir)
    end)

    :ok = AtMcp.Spaces.StateHome.bind("did:plc:fixture", "did:plc:principalfixture")
    network = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if network,
        do: Application.put_env(:at_mcp, :network, network),
        else: Application.delete_env(:at_mcp, :network)
    end)

    :persistent_term.put(
      {AtMcp.MCP.PrincipalName, "did:plc:principalfixture"},
      {"maya.test", System.monotonic_time(:millisecond)}
    )

    {effects, _ledger} = fixture(:pausable)
    state = %{effects: effects}

    paused =
      AtMcp.Effects.Failure.new(:auth_refused,
        status: 401,
        detail: "AgentPaused",
        message: "This agent is paused: its principal's account is deactivated"
      )

    assert {:ok, %{structuredContent: paused_out, content: [%{text: text}]}, ^state} =
             AtMcp.MCP.Tools.respond({:error, paused}, state)

    assert text =~
             "This agent is paused: its principal @maya.test has deactivated their account. Nothing was applied. It resumes by itself when @maya.test reactivates the account"

    assert text =~ "if that's @maya.test, reactivating their account brings this agent back"
    refute text =~ "at_mcp-accounts"

    assert %{code: "agent_paused", retry: "no", principal: "maya.test", operator_hint: hint} =
             paused_out

    assert hint =~ "at_mcp-accounts reload"

    stopped =
      AtMcp.Effects.Failure.new(:auth_refused,
        status: 401,
        detail: "key_refused",
        message: "the PDS refused this account's login key (invalid_token)"
      )

    assert {:ok, %{structuredContent: stopped_out, content: [%{text: text}]}, ^state} =
             AtMcp.MCP.Tools.respond({:error, stopped}, state)

    # at_mcp's meaning first; the service's own words last.
    assert text =~
             ~r/^error: This agent was stopped by its principal @maya\.test \(Stop on [^)]+\/agents, or stop_agent\)/

    assert text =~ "if that's @maya.test, they can start it again"
    refute text =~ "login key refused"
    assert String.ends_with?(String.trim(text), ".)")
    assert %{code: "agent_stopped", retry: "no", principal: "maya.test"} = stopped_out
    # A bare key refusal could be a stop or a replaced key: both ways back.
    assert stopped_out.operator_hint =~ "at_mcp-accounts reload"
    assert stopped_out.operator_hint =~ "request-key"
    assert text =~ "Start on delve.town/agents"

    # Elsewhere, no page that doesn't exist is named.
    Application.put_env(:at_mcp, :network, :bluesky)

    assert {:ok, %{content: [%{text: elsewhere}]}, ^state} =
             AtMcp.MCP.Tools.respond({:error, stopped}, state)

    assert elsewhere =~ "Start on its principal's agents page"
    refute elsewhere =~ "/agents"
  end

  # A paused agent's principal is deactivated, and a deactivated account's
  # handle doesn't resolve: the handle at_mcp last verified names them, said
  # as that, never as verified now.
  test "a paused agent whose principal's handle no longer resolves names the handle last verified, as that" do
    dir = Path.join(System.tmp_dir!(), "principal-kept-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :state_home_path, Path.join(dir, "agent-state-spaces.json"))

    on_exit(fn ->
      Application.delete_env(:at_mcp, :state_home_path)
      :persistent_term.erase({AtMcp.MCP.PrincipalName, "did:plc:principalfixture"})
      File.rm_rf!(dir)
    end)

    :ok = AtMcp.Spaces.StateHome.bind("did:plc:fixture", "did:plc:principalfixture")

    :ok =
      AtMcp.Spaces.StateHome.remember_handle(
        "did:plc:fixture",
        "did:plc:principalfixture",
        "maya.test",
        "2026-12-01T08:00:00Z"
      )

    # Looked up just now: it didn't resolve.
    :persistent_term.put(
      {AtMcp.MCP.PrincipalName, "did:plc:principalfixture"},
      {nil, System.monotonic_time(:millisecond)}
    )

    {effects, _ledger} = fixture(:pausable)
    state = %{effects: effects}

    paused =
      AtMcp.Effects.Failure.new(:auth_refused,
        status: 401,
        detail: "AgentPaused",
        message: "This agent is paused: its principal's account is deactivated"
      )

    assert {:ok, %{structuredContent: out, content: [%{text: text}]}, ^state} =
             AtMcp.MCP.Tools.respond({:error, paused}, state)

    assert text =~
             ~r/This agent is paused: its principal @maya\.test \(its handle when at_mcp last verified it, 2026-12-01T08:00:00Z; it doesn't resolve now\) has deactivated their account/

    assert %{code: "agent_paused", principal: "maya.test"} = out
  end

  test "a sign-in refused AgentPaused says agent_paused, not agent_stopped or account_authentication_failed" do
    {effects, _ledger} = fixture(:paused_sign_in)

    assert {:error, %AtMcp.Effects.Failure{detail: "AgentPaused"} = paused} =
             AtMcp.Effects.post(effects, "while paused")

    assert {:ok, %{structuredContent: %{code: "agent_paused"}, content: [%{text: text}]}, :state} =
             AtMcp.MCP.Tools.respond({:error, paused}, :state)

    assert text =~ @paused_text

    # The session is kept, not dropped: no new sign-in is spent while paused,
    # and the next call is answered agent_paused again, not a login failure.
    assert AtMcp.Effects.logged_in?(effects)

    assert {:error, %AtMcp.Effects.Failure{detail: "AgentPaused"}} =
             AtMcp.Effects.post(effects, "still paused")

    assert AtMcp.Effects.logged_in?(effects)
  end

  test "a credential that cannot be renewed is reported as such, not as a bad request" do
    {effects, _ledger} = fixture(:auth_refused_permanently)

    assert {:error, :account_authentication_failed} = AtMcp.Effects.post(effects, "after logout")
    refute AtMcp.Effects.logged_in?(effects)

    assert {:ok,
            %{
              isError: true,
              structuredContent: %{code: "account_authentication_failed"},
              content: [%{text: text}]
            }, :state} = AtMcp.MCP.Tools.respond({:error, :account_authentication_failed}, :state)

    assert text =~ "logged out"
    assert text =~ "Nothing was applied"
    refute text =~ "Check the request"
  end

  test "marking notifications seen stays outside the write quota through session recovery" do
    dir = Path.join(System.tmp_dir!(), "at_mcp-seen-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    quota = start_supervised!({AtMcp.WriteQuota, name: nil, state_dir: dir, limit: 2})
    {effects, ledger} = fixture(:auth_refused, write_quota: quota)

    assert {:ok, _} = AtMcp.Effects.update_seen(effects)
    assert %{attempts: 2, refreshes: 1} = Agent.get(ledger, & &1)
    assert %{used: 0} = AtMcp.WriteQuota.status(quota, "did:plc:fixture")
    assert AtMcp.Effects.quota_status(effects).used == 0
  end

  # The write quota is used up before the fixture exists, so the credential is still
  # refused when update_seen runs and the retry after recovery is the thing
  # under test. Exhausting it with a post instead would leave the session
  # recovered, and update_seen would never reach a retry at all.
  test "an exhausted write quota still permits marking notifications seen through recovery" do
    dir = Path.join(System.tmp_dir!(), "at_mcp-seen-full-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    quota = start_supervised!({AtMcp.WriteQuota, name: nil, state_dir: dir, limit: 1})
    assert :ok = AtMcp.WriteQuota.reserve(quota, "did:plc:fixture")

    assert {:error, {:write_quota_exhausted, _}} =
             AtMcp.WriteQuota.reserve(quota, "did:plc:fixture")

    {effects, ledger} = fixture(:auth_refused, write_quota: quota)

    assert {:ok, _} = AtMcp.Effects.update_seen(effects)
    # Refused once, recovered, retried — with no slot to spend on either attempt.
    assert %{attempts: 2, refreshes: 1} = Agent.get(ledger, & &1)
    assert %{used: 1} = AtMcp.WriteQuota.status(quota, "did:plc:fixture")
  end

  test "the retry after recovery takes its own write quota slot" do
    dir = Path.join(System.tmp_dir!(), "at_mcp-retry-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    quota = start_supervised!({AtMcp.WriteQuota, name: nil, state_dir: dir, limit: 2})
    {effects, ledger} = fixture(:auth_refused, write_quota: quota)

    # One refused dispatch plus its retry is two attempts, so it is two slots.
    assert {:ok, %{uri: _}} = AtMcp.Effects.post(effects, "authorized after refresh")
    assert %{attempts: 2, refreshes: 1} = Agent.get(ledger, & &1)
    assert %{used: 2} = AtMcp.WriteQuota.status(quota, "did:plc:fixture")
  end

  test "a retry that would exceed the write quota is refused, not dispatched" do
    dir = Path.join(System.tmp_dir!(), "at_mcp-retry-cap-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    quota = start_supervised!({AtMcp.WriteQuota, name: nil, state_dir: dir, limit: 1})
    {effects, ledger} = fixture(:auth_refused, write_quota: quota)

    assert {:error, {:write_quota_exhausted, _}} = AtMcp.Effects.post(effects, "one slot only")
    # The refused dispatch happened; the retry did not, because there was no slot.
    assert %{attempts: 1, records: []} = Agent.get(ledger, & &1)
    assert %{used: 1} = AtMcp.WriteQuota.status(quota, "did:plc:fixture")
  end

  test "committed writes with lost responses stay unknown without retry or leaking backend details" do
    for mode <- [:timeout, :exit, :exception, :expired_text, :proxy, :proxy_401] do
      {effects, ledger} = fixture(mode)

      assert {:error, {:write_outcome_unknown, _}} =
               result = AtMcp.Effects.post(effects, "one record")

      assert %{attempts: 1, refreshes: 0, records: ["one record"]} = Agent.get(ledger, & &1)
      assert AtMcp.Effects.quota_status(effects).used == 1

      assert {:ok, %{isError: true, content: [%{text: message}]}, :state} =
               AtMcp.MCP.Tools.respond(result, :state)

      assert message =~ "may have completed"
      assert message =~ "Don't retry until you have read the account"
      assert message =~ "did not retry"
      refute message =~ "private backend detail"
    end
  end

  test "refusing an account that is not ready reaches no backend and does not claim an ambiguous write" do
    {effects, ledger} = fixture(:success, write_quota: :unavailable_quota_fixture)
    assert {:error, :write_quota_unavailable} = AtMcp.Effects.post(effects, "not sent")
    assert %{attempts: 0, records: []} = Agent.get(ledger, & &1)
    assert {:error, :write_quota_unavailable} = AtMcp.Effects.quota_status(effects)
  end

  test "authentication refused during post preparation recovers before the only quota debit" do
    {effects, ledger} = fixture(:prepare_auth_refused)
    assert {:ok, %{uri: _}} = AtMcp.Effects.post(effects, "after preparation refresh")

    assert %{attempts: 1, refreshes: 1, records: ["after preparation refresh"]} =
             Agent.get(ledger, & &1)

    assert AtMcp.Effects.quota_status(effects).used == 1
  end

  test "explicit authentication refusal still refreshes once before the only committed record" do
    {effects, ledger} = fixture(:auth_refused)
    assert {:ok, %{uri: _}} = AtMcp.Effects.post(effects, "authorized after refresh")

    assert %{attempts: 2, refreshes: 1, records: ["authorized after refresh"]} =
             Agent.get(ledger, & &1)

    # Two dispatches reached the backend, so two slots were taken. Counting the
    # retry as free let a recovering account spend more than its write quota.
    assert AtMcp.Effects.quota_status(effects).used == 2
  end

  test "marking notifications seen also preserves uncertain write outcomes" do
    {effects, ledger} = fixture(:timeout)
    assert {:error, {:write_outcome_unknown, _}} = AtMcp.Effects.update_seen(effects)
    assert %{attempts: 1, records: ["seen"]} = Agent.get(ledger, & &1)
    assert AtMcp.Effects.quota_status(effects).used == 0
  end

  test "invalid input never reaches preparation or spends write quota" do
    {effects, ledger} = fixture(:success)
    state = %{effects: effects}

    for arguments <- [
          %{},
          %{"text" => 42},
          %{text: :not_a_string},
          %{"text" => "valid-looking", :text => 42},
          %{text: "not sent", langs: [42]}
        ] do
      assert {:ok, %{isError: true, structuredContent: %{code: "invalid_arguments"}}, ^state} =
               AtMcp.MCP.Server.handle_call_tool("post", arguments, state)
    end

    assert %{attempts: 0, preparations: 0, records: []} = Agent.get(ledger, & &1)
    assert AtMcp.Effects.quota_status(effects).used == 0

    assert {:ok, result, ^state} =
             AtMcp.MCP.Server.handle_call_tool("post", %{text: "once"}, state)

    refute result[:isError]
    assert %{attempts: 1, records: ["once"]} = Agent.get(ledger, & &1)
  end

  test "input validation timeout refuses before a write rather than claiming an unknown outcome" do
    previous = Application.fetch_env(:ex_mcp, :json_schema)
    Application.put_env(:ex_mcp, :json_schema, validation_timeout_ms: 0)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ex_mcp, :json_schema, value)
        :error -> Application.delete_env(:ex_mcp, :json_schema)
      end
    end)

    {effects, ledger} = fixture(:success)

    assert {:ok, %{isError: true, structuredContent: %{code: "input_validation_unavailable"}}, _} =
             AtMcp.MCP.Server.handle_call_tool("post", %{text: "not sent"}, %{effects: effects})

    assert %{attempts: 0, preparations: 0, records: []} = Agent.get(ledger, & &1)
    assert AtMcp.Effects.quota_status(effects).used == 0
  end

  # ExMCP validates a tool's output against its schema after the tool has run,
  # under a deadline (one second in AtMcp's config) that a loaded machine can miss on
  # correct output. A zero deadline misses it every time. The post has landed by
  # then, so the caller must get its result: an error would invite a retry that
  # posts twice.
  test "a completed post returns its result when output validation misses its deadline" do
    previous = Application.fetch_env(:ex_mcp, :json_schema)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ex_mcp, :json_schema, value)
        :error -> Application.delete_env(:ex_mcp, :json_schema)
      end
    end)

    {effects, ledger} = fixture(:output_timeout)
    state = %{effects: effects}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(self(), AtMcp.MCP.Server.handle_call_tool("post", %{"text" => "once"}, state))
      end)

    assert_received {:ok, result, ^state}
    refute result[:isError], inspect(result)
    assert result.structuredContent["uri"] == "at://did:plc:fixture/app.bsky.feed.post/1"
    assert log =~ "unvalidated"
    assert %{attempts: 1, records: ["once"]} = Agent.get(ledger, & &1)
  end

  test "output schema defects are diagnosed without changing a completed write's outcome" do
    {effects, ledger} = fixture(:malformed)
    state = %{effects: effects}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(
          self(),
          AtMcp.MCP.Server.handle_call_tool("post", %{"text" => "private post"}, state)
        )
      end)

    assert_received {:ok, result, ^state}
    refute result[:isError]
    assert result.structuredContent["uri"] == 42
    assert log =~ "output schema mismatch"
    refute log =~ "private post"
    assert %{attempts: 1, records: ["private post"]} = Agent.get(ledger, & &1)
  end

  defp fixture(mode, opts \\ []) do
    ledger =
      start_supervised!(
        {Agent, fn -> %{attempts: 0, preparations: 0, records: [], refreshes: 0} end},
        id: make_ref()
      )

    effects =
      start_supervised!(
        {AtMcp.Effects,
         Keyword.merge(
           [
             write_quota: AtMcp.Test.QuotaFixture.quota(100),
             backend: Backend,
             backend_state: %{did: "did:plc:fixture", ledger: ledger, mode: mode}
           ],
           opts
         )},
        id: make_ref()
      )

    {effects, ledger}
  end
end
