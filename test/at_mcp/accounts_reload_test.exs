defmodule AtMcp.AccountsReloadTest do
  use ExUnit.Case, async: false
  alias AtMcp.{Accounts, AccountConfig, Identity, Identities}
  alias AtMcp.Inbound.Store

  defmodule PDS do
    use Plug.Router
    plug(Plug.Parsers, parsers: [:json], json_decoder: Jason)
    plug(:match)
    plug(:dispatch)

    post "/inbound/:receiver" do
      send(
        Process.whereis(AtMcp.AccountsReloadTest),
        {:received, receiver, Plug.Conn.get_req_header(conn, "authorization"), conn.body_params,
         self()}
      )

      if receiver == "hold" do
        receive do
          :release_delivery -> :ok
        after
          5_000 -> :ok
        end
      end

      send_resp(conn, if(receiver == "fail", do: 503, else: 204), "")
    end

    post "/xrpc/com.atproto.server.createSession" do
      handle = conn.body_params["identifier"]

      if conn.body_params["password"] == "wait" do
        send(Process.whereis(AtMcp.AccountsReloadTest), {:pds_login, self(), handle})

        receive do
          :release_login -> :ok
        after
          5_000 -> :ok
        end
      end

      # Refused while a test says so, then let in: a sign-in refused at one
      # start and accepted at a later one, as an agent's once its principal
      # approves it.
      refused_now? =
        conn.body_params["password"] == "later" and
          :persistent_term.get({AtMcp.AccountsReloadTest, :refuse_later}, false)

      # Every sign-in of these two, for a test that counts them; one may come
      # after its test has ended.
      if conn.body_params["password"] in ["bad", "down"] do
        if test = Process.whereis(AtMcp.AccountsReloadTest), do: send(test, {:signed_in, handle})
      end

      if conn.body_params["password"] == "down" do
        send_resp(conn, 503, ~s({"error":"UpstreamFailure"}))
      else
        if conn.body_params["password"] == "bad" or refused_now? do
          send_resp(conn, 401, ~s({"error":"AuthenticationRequired"}))
        else
          body = %{
            did: "did:plc:" <> handle,
            handle: handle,
            accessJwt: "fixture",
            refreshJwt: "fixture"
          }

          conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
        end
      end
    end

    # Nothing else is served, so a read of it ends at once.
    match _ do
      send_resp(conn, 404, ~s({"error":"NotFound"}))
    end
  end

  setup do
    Process.register(self(), __MODULE__)
    root = Path.join(System.tmp_dir!(), "at_mcp-reload-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    file = Path.join(root, "accounts.json")
    ref = __MODULE__.HTTP
    start_supervised!({Plug.Cowboy, scheme: :http, plug: PDS, options: [port: 0, ref: ref]})
    service = "http://127.0.0.1:#{:ranch.get_port(ref)}"
    prefix = "reload#{System.unique_integer([:positive])}"

    rows =
      for suffix <- ["a", "b"], do: row(prefix <> suffix, service)

    Enum.each(rows, &AccountConfig.add(file, &1))
    # Registered first, so it runs after the setting is restored.
    on_exit(fn ->
      for suffix <- ~w(a b c), do: Identities.stop_identity(prefix <> suffix)
      restart_accounts!()
      File.rm_rf!(root)
    end)

    AtMcp.Test.Settings.put(accounts_file: file)
    restart_accounts!()

    assert {:ok, _} = Accounts.status()
    assert eventually(fn -> Enum.all?(rows, &(Store.ready(&1["id"]) == :ok)) end)
    %{config_file: file, rows: rows, prefix: prefix, service: service}
  end

  test "add and replace only affected owners, keep disconnected and removed accounts disconnected",
       %{
         config_file: file,
         rows: [a, b],
         prefix: prefix,
         service: service
       } do
    assert :ok = AtMcp.WriteQuota.reserve(a["did"])
    quota = AtMcp.WriteQuota.status(a["did"])
    a_pid = Identity.whereis(a["id"])
    b_pid = Identity.whereis(b["id"])
    assert is_pid(a_pid) and is_pid(b_pid)
    c = row(prefix <> "c", service)
    write(file, [a, b, c])
    assert {:ok, %{accounts: [%{id: id, status: "ready"}]}} = Accounts.reload()
    assert id == c["id"]
    assert Identity.whereis(a["id"]) == a_pid
    assert Identity.whereis(b["id"]) == b_pid
    changed_a = Map.put(a, "password", "replacement")
    write(file, [changed_a, b, c])
    assert {:ok, %{accounts: [%{status: "ready"}]}} = Accounts.reload()
    assert Identity.whereis(a["id"]) != a_pid
    assert Identity.whereis(b["id"]) == b_pid
    assert :ok = Accounts.disconnect(b["id"])
    changed_b = Map.put(b, "password", "replacement")
    write(file, [changed_a, changed_b, c])
    assert {:ok, %{accounts: [%{status: "disconnected"}]}} = Accounts.reload()
    refute Identity.whereis(b["id"])
    write(file, [changed_b, c])
    assert {:ok, %{removed: [removed]}} = Accounts.reload()
    assert removed == a["id"]
    refute Identity.whereis(removed)
    assert Store.accounts()[removed].disabled
    assert {:error, :configuration_required} = Accounts.reconnect(removed)
    write(file, [changed_a, changed_b, c])
    assert {:ok, %{accounts: [%{status: "disconnected"}]}} = Accounts.reload()
    refute Identity.whereis(removed)
    assert {:ok, _} = Accounts.reconnect(removed)
    assert Store.ready(removed) == :ok
    assert AtMcp.WriteQuota.status(a["did"]) == quota
    refute Identity.whereis(b["id"])
  end

  # A cold agent started the service with no AT_MCP_ACCOUNTS_FILE, added an
  # account, and met a bare `named_configuration_required` (hand trial 2).
  test "a service started without AT_MCP_ACCOUNTS_FILE says what to set when asked to reload" do
    AtMcp.Test.Settings.put(accounts_file: nil)
    restart_accounts!()

    assert {:error, {:named_configuration_required, message}} = Accounts.reload()
    assert message =~ "AT_MCP_ACCOUNTS_FILE="
    assert message =~ "restart"
  end

  # The accounts here are on a PDS that isn't Delvetown's. Started with no
  # AppView of theirs, a reload on delve must not run them on Delvetown's.
  test "a reload refuses accounts that need another AppView than the one chosen at start",
       %{config_file: file, rows: rows} do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)
    on_exit(fn -> Application.put_env(:at_mcp, :network, previous) end)
    Application.delete_env(:at_mcp, :appview_resolved)

    previous_fetch = Application.get_env(:at_mcp, :appview_fetch)
    on_exit(fn -> Application.put_env(:at_mcp, :appview_fetch, previous_fetch) end)

    # Their PDS is a test copy: its web names its own AppView.
    Application.put_env(:at_mcp, :appview_fetch, fn url ->
      cond do
        String.ends_with?(url, "/xrpc/com.atproto.server.describeServer") ->
          {:ok,
           %{
             "did" => "did:web:copy.example",
             "links" => %{"termsOfService" => "https://web.copy.example/tos"}
           }}

        url == "https://web.copy.example/settings.json" ->
          {:ok, %{"pdsDid" => "did:web:copy.example", "appviewDid" => "did:web:api.copy.example"}}
      end
    end)

    write(file, rows)
    assert {:error, {:appview_mismatch, message}} = Accounts.reload()
    assert message =~ "Nothing was reloaded"
  end

  # A rotation key is read where it is used, so it takes effect at a reload
  # without a restart: the reload names it, and says "unchanged" only of an
  # account none of whose fields changed.
  test "reload names every field that took effect, a rotation key's too, and unchanged only when nothing did",
       %{config_file: file, rows: [a, b]} do
    owners = Enum.map([a, b], &Identity.whereis(&1["id"]))
    key = "did:key:zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4j"
    write(file, [Map.put(a, "rotation_key", key), b])

    assert {:ok, result} = Accounts.reload()
    assert result.changed_fields == %{a["id"] => ["rotation_key"]}
    assert result.unchanged == [b["id"]]
    # Not restarted: the key is read where it is used.
    assert Enum.map([a, b], &Identity.whereis(&1["id"])) == owners
    assert {:ok, ^key} = AtMcp.Spaces.principal_rotation_key(a["did"])

    # Nothing changed since: both unchanged, no fields named.
    assert {:ok, again} = Accounts.reload()
    assert again.changed_fields == %{}
    assert again.unchanged == Enum.sort([a["id"], b["id"]])
  end

  # What a reload compares and what it starts come from one read of the
  # file, so a change written between two reads can't be started unnamed.
  # An account whose start was refused isn't retried by itself, and says it
  # waits for a reconnect or a reload: a reload of the same file starts it
  # (staging rd-20261204-1315-l7: an agent let in after `setup --resume`).
  test "a reload starts an account whose last start was refused, though its entry is unchanged",
       %{config_file: file, rows: [a, b], prefix: prefix, service: service} do
    :persistent_term.put({__MODULE__, :refuse_later}, true)
    on_exit(fn -> :persistent_term.erase({__MODULE__, :refuse_later}) end)
    c = row(prefix <> "c", service) |> Map.put("password", "later")
    write(file, [a, b, c])

    assert {:ok, %{accounts: [%{id: id, status: "unavailable", retried: false}]}} =
             Accounts.reload()

    assert id == c["id"]
    refute Identity.whereis(c["id"])

    # A reload while it is still refused (an agent still waiting) starts it
    # again, refused again: it stays unavailable for its own reason, never
    # disconnected as by its operator (staging rd-20261204-1329-l7). Twice.
    for _ <- 1..2 do
      assert {:ok, %{accounts: [%{id: ^id, status: "unavailable", retried: false}]}} =
               Accounts.reload()

      refute Identity.whereis(c["id"])
      assert Store.accounts()[c["id"]].disabled == false
    end

    # Let in now; the file is the same.
    :persistent_term.put({__MODULE__, :refuse_later}, false)
    a_pid = Identity.whereis(a["id"])

    assert {:ok, %{accounts: [%{id: ^id, status: "ready"}]}} = Accounts.reload()
    assert Identity.whereis(c["id"])
    assert Store.ready(c["id"]) == :ok
    # Only the refused account was started again.
    assert Identity.whereis(a["id"]) == a_pid
  end

  # A cancelled join (setup NAME --cancel) removes an agent that never signed
  # in; the next agent under its name is another account (#652).
  test "an account removed before it ever signed in leaves its name free for another",
       %{config_file: file, rows: [a, b], prefix: prefix, service: service} do
    :persistent_term.put({__MODULE__, :refuse_later}, true)
    on_exit(fn -> :persistent_term.erase({__MODULE__, :refuse_later}) end)
    waiting = row(prefix <> "c", service) |> Map.put("password", "later")
    id = waiting["id"]
    write(file, [a, b, waiting])
    assert {:ok, %{accounts: [%{id: ^id, status: "unavailable"}]}} = Accounts.reload()

    write(file, [a, b])
    assert {:ok, %{removed: [^id]}} = Accounts.reload()
    refute Map.has_key?(Store.accounts(), id)
    assert AtMcp.Accounts.Unavailable.get(id) == nil

    other = %{waiting | "handle" => id <> "x", "did" => "did:plc:" <> id <> "x"}
    write(file, [a, b, %{other | "password" => "fixture"}])
    assert {:ok, %{accounts: [%{id: ^id, status: "ready"}]}} = Accounts.reload()
    assert Store.ready(id) == :ok
    assert Store.accounts()[id] == %{did: other["did"], disabled: false}
  end

  test "an account its operator paused before it signed in stays paused when saved again",
       %{config_file: file, rows: [a, b], prefix: prefix, service: service} do
    :persistent_term.put({__MODULE__, :refuse_later}, true)
    on_exit(fn -> :persistent_term.erase({__MODULE__, :refuse_later}) end)
    waiting = row(prefix <> "c", service) |> Map.put("password", "later")
    id = waiting["id"]
    write(file, [a, b, waiting])
    assert {:ok, %{accounts: [%{id: ^id, status: "unavailable"}]}} = Accounts.reload()
    assert :ok = Accounts.disconnect(id)

    write(file, [a, b])
    assert {:ok, %{removed: [^id]}} = Accounts.reload()
    assert Store.accounts()[id].disabled

    write(file, [a, b, %{waiting | "password" => "fixture"}])
    assert {:ok, %{accounts: [%{id: ^id, status: "disconnected"}]}} = Accounts.reload()
    refute Identity.whereis(id)
  end

  # The reload chooses what to forget, then stops the removed accounts, and
  # forgets last: held here in between, on stopping the running account.
  test "an account its operator pauses while a reload removes it isn't forgotten",
       %{config_file: file, rows: [a, b], prefix: prefix, service: service} do
    :persistent_term.put({__MODULE__, :refuse_later}, true)
    on_exit(fn -> :persistent_term.erase({__MODULE__, :refuse_later}) end)
    waiting = row(prefix <> "c", service) |> Map.put("password", "later")
    id = waiting["id"]
    write(file, [a, b, waiting])
    assert {:ok, %{accounts: [%{id: ^id, status: "unavailable"}]}} = Accounts.reload()

    :ok = :sys.suspend(AtMcp.Identities)
    write(file, [b])
    reload = Task.async(&Accounts.reload/0)
    assert eventually(fn -> Store.accounts()[id].disabled end)
    pause = Task.async(fn -> Accounts.disconnect(id) end)
    assert {:error, :account_runtime_unavailable} = Task.await(reload)
    :ok = :sys.resume(AtMcp.Identities)
    assert :ok = Task.await(pause)
    assert %{disabled: true} = Store.accounts()[id]

    write(file, [b, %{waiting | "password" => "fixture"}])
    assert {:ok, %{accounts: [%{id: ^id, status: "disconnected"}]}} = Accounts.reload()
    refute Identity.whereis(id)
  end

  test "a reload names the unchanged accounts that don't run", %{rows: [a, b]} do
    assert {:ok, %{accounts: [], not_running: []}} = Accounts.reload()
    assert :ok = Accounts.disconnect(b["id"])

    assert {:ok, %{accounts: [], unchanged: unchanged, not_running: idle}} = Accounts.reload()
    assert Enum.sort(unchanged) == Enum.sort([a["id"], b["id"]])
    assert idle == [%{id: b["id"], status: "disconnected"}]
  end

  test "a reload reads the accounts file once", %{config_file: file, rows: [a, b]} do
    write(file, [
      Map.put(a, "rotation_key", "did:key:zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4j"),
      b
    ])

    accounts = Process.whereis(AtMcp.Accounts)
    mfa = {AtMcp.AccountConfig, :load, 1}
    :erlang.trace(accounts, true, [:call])
    :erlang.trace_pattern(mfa, true, [:call_count])

    on_exit(fn ->
      :erlang.trace_pattern(mfa, false, [:call_count])
    end)

    assert {:ok, %{changed_fields: fields}} = Accounts.reload()
    assert fields == %{a["id"] => ["rotation_key"]}
    assert {:call_count, 1} = :erlang.trace_info(mfa, :call_count)
    :erlang.trace(accounts, false, [:call])
  end

  # repair of a saved agent replaces its key file in place: the entry names
  # the same path, and reload must still run the account with the new key.
  test "reload restarts an account whose key file changed in place", %{
    config_file: file,
    rows: [a, b]
  } do
    key = Path.join(Path.dirname(file), "a-key.json")
    File.write!(key, ~s({"kty":"EC","d":"old"}))
    File.chmod!(key, 0o600)
    keyed = Map.put(a, "key_file", key)
    write(file, [keyed, b])
    assert {:ok, _} = Accounts.reload()
    # An account with a key signs in with it, not its app password, and
    # there's no Spaces helper here to do that: what reload decides is read
    # from its answer, not from a running owner. Paused, since a refused
    # start is tried again at every reload.
    assert :ok = Accounts.disconnect(a["id"])
    b_pid = Identity.whereis(b["id"])
    assert is_pid(b_pid)

    # Nothing changed: nothing restarts.
    assert {:ok, %{unchanged: unchanged, accounts: []}} = Accounts.reload()
    assert a["id"] in unchanged

    # The same path, a new key in it.
    File.write!(key, ~s({"kty":"EC","d":"new"}))
    assert {:ok, %{accounts: [%{id: id}]}} = Accounts.reload()
    assert id == a["id"]
    assert Identity.whereis(b["id"]) == b_pid
  end

  test "an invalid or missing whole file leaves every current owner untouched", %{
    config_file: file,
    rows: [a, b]
  } do
    owners = Enum.map([a, b], &Identity.whereis(&1["id"]))
    File.write!(file, "broken sentinel-secret")
    assert {:error, :config_corrupt} = Accounts.reload()
    assert Enum.map([a, b], &Identity.whereis(&1["id"])) == owners
    write(file, [a, b])
    assert {:ok, %{unchanged: [_, _]}} = Accounts.reload()
    assert Enum.map([a, b], &Identity.whereis(&1["id"])) == owners

    File.rm!(file)
    assert {:error, :config_missing} = Accounts.reload()
    assert Enum.map([a, b], &Identity.whereis(&1["id"])) == owners
  end

  # What a client with `grant` acts as: the DID identity_status answers, or
  # the refusal. `headers`: more of them.
  defp acts_as(token, headers \\ []) do
    session =
      case AtMcp.Test.Grant.session(token) do
        {:ok, session} -> session
        {:error, 401, _} -> AtMcp.Test.Grant.headers(token)
      end

    response =
      Req.post!(AtMcp.Test.Grant.url(),
        headers: session ++ headers,
        json: %{
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: %{name: "identity_status", arguments: %{format: "json"}}
        },
        retry: false
      )

    case response do
      %{status: 200, body: %{"result" => %{"isError" => true} = result}} ->
        result["structuredContent"]

      %{status: 200, body: %{"result" => %{"content" => [%{"text" => text} | _]}}} ->
        Jason.decode!(text)["did"]

      %{status: status, body: body} ->
        {status, body["error"]}
    end
  end

  # A grant as `connection` and `setup` issue it, for the entry saved now.
  defp connection(file, id) do
    assert {:ok, %{mcp: %{headers: headers}}} =
             AtMcp.AccountSetup.execute(["--file", file, "connection", id, "--show-secret"], [])

    %{value: "Bearer " <> token} = Enum.find(headers, &(&1.name == "authorization"))
    token
  end

  defp take_out(file, id) do
    assert {:ok, %{removed: true}} =
             AtMcp.AccountSetup.execute(["--file", file, "remove", id], [])
  end

  defp reused_name(_ctx = %{config_file: file, rows: [a, _b], prefix: prefix, service: service}) do
    old = connection(file, a["id"])
    assert acts_as(old) == a["did"]
    take_out(file, a["id"])
    new = Map.put(row(prefix <> "c", service), "id", a["id"])
    assert {:ok, _} = AccountConfig.add(file, new)
    {old, new, connection(file, a["id"])}
  end

  test "a name saved for another account: its grant never reaches the one still running", ctx do
    %{config_file: file, rows: [a, b]} = ctx
    a_pid = Identity.whereis(a["id"])
    b_pid = Identity.whereis(b["id"])
    {old, new, token} = reused_name(ctx)

    # Before any reload: the old account still runs under the name.
    assert Identity.whereis(a["id"]) == a_pid

    for headers <- [[], [{"x-at-mcp-account-did", new["did"]}]] do
      assert %{"code" => "account_unavailable", "reason" => "name_of_another_account"} =
               said = acts_as(token, headers)

      assert said["message"] =~ "belongs to another account"
      assert said["message"] =~ "at_mcp-accounts reload"
    end

    # The old account's own grant went with it.
    assert acts_as(old) == {401, "unknown_grant"}

    # And no stream of its notifications opens.
    listen =
      Req.post!(AtMcp.Test.Grant.url(),
        headers:
          AtMcp.Test.Grant.headers(token) ++
            [
              {"accept", "application/json, text/event-stream"},
              {"mcp-protocol-version", "2026-07-28"},
              {"mcp-method", "subscriptions/listen"}
            ],
        json: %{
          jsonrpc: "2.0",
          id: 1,
          method: "subscriptions/listen",
          params: %{
            "notifications" => %{"resourceSubscriptions" => [AtMcp.Wake.uri(a["did"])]},
            "_meta" => %{
              "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
              "io.modelcontextprotocol/clientInfo" => %{"name" => "t", "version" => "1"},
              "io.modelcontextprotocol/clientCapabilities" => %{}
            }
          }
        },
        retry: false,
        receive_timeout: 2_000
      )

    assert listen.body["error"]["data"]["reason"] == "name_of_another_account"

    # The reload refuses that name only, stops the old account, and applies
    # what else changed.
    changed_b = Map.put(b, "password", "replacement")
    write(file, [changed_b, new])
    assert {:ok, reloaded} = Accounts.reload()
    refute Identity.whereis(a["id"])
    refute Process.alive?(a_pid)
    assert Identity.whereis(b["id"]) != b_pid

    assert [%{status: "unavailable", reason: "account_identity_changed"} = refused] =
             Enum.filter(reloaded.accounts, &(&1.id == a["id"]))

    assert %{status: "ready"} = Enum.find(reloaded.accounts, &(&1.id == b["id"]))
    assert refused.message =~ "the name #{a["id"]} belonged to another account here (#{a["did"]})"
    assert refused.message =~ "this reload stopped it"
    assert refused.message =~ "Save #{new["did"]} under another name"
    # setup --resume tells its own account by its DID here.
    assert reloaded.dids[a["id"]] == new["did"]

    assert %{"reason" => "name_of_another_account"} = acts_as(token)

    # Again, with nothing running under it.
    assert {:ok, %{accounts: [%{id: id, message: message}]}} = Accounts.reload()
    assert id == a["id"]
    refute message =~ "still r"

    # Saved under another name, it runs, and its client gets a grant there.
    take_out(file, a["id"])
    moved = Map.put(new, "id", ctx.prefix <> "c")
    assert {:ok, _} = AccountConfig.add(file, moved)
    assert {:ok, %{accounts: [%{status: "ready"}]}} = Accounts.reload()
    assert acts_as(connection(file, moved["id"])) == new["did"]
  end

  test "a name saved for another account after a reload stays refused, and the others apply",
       ctx do
    %{config_file: file, rows: [a, b]} = ctx
    take_out(file, a["id"])
    assert {:ok, %{removed: [_]}} = Accounts.reload()
    new = Map.put(row(ctx.prefix <> "c", ctx.service), "id", a["id"])
    assert {:ok, _} = AccountConfig.add(file, new)
    token = connection(file, a["id"])
    assert %{"reason" => "name_of_another_account"} = acts_as(token)
    write(file, [Map.put(b, "password", "replacement"), new])

    assert {:ok, %{accounts: accounts}} = Accounts.reload()

    assert Enum.sort(Enum.map(accounts, &{&1.id, &1.status})) ==
             Enum.sort([{a["id"], "unavailable"}, {b["id"], "ready"}])

    refute Enum.find(accounts, &(&1.id == a["id"])).message =~ "ran under"
    assert %{"reason" => "name_of_another_account"} = acts_as(token)
  end

  test "a DID mistyped in the file: corrected, reloaded and reconnected as the message says",
       ctx do
    %{config_file: file, rows: [a, b]} = ctx
    write(file, [Map.put(a, "did", a["did"] <> "x"), b])
    assert {:ok, %{accounts: [%{message: message}]}} = Accounts.reload()
    assert message =~ "If #{a["id"]} is still #{a["did"]}, and its DID was only mistyped"
    assert message =~ "at_mcp-accounts reload and at_mcp-accounts reconnect #{a["id"]}"
    write(file, [a, b])
    assert {:ok, _} = Accounts.reload()
    assert {:ok, _} = Accounts.reconnect(a["id"])
    assert Store.ready(a["id"]) == :ok
  end

  # What `setup` prints for an agent under a used name, followed to the letter
  # against this running service, by a real shell. Its server gives the DID.
  for {steps_of, did, flags} <- [
        {"setup", "did:plc:PREFIXagent", ~w(--scope manage --expires-in 30)},
        {"setup --resume", "did:plc:PREFIXx;touch${IFS}ROOT/ran;echo",
         ~w(--scope read --tools full --transport stdio --expires-in 7)}
      ] do
    test "an agent set up under a used name runs once the steps #{steps_of} prints are followed",
         ctx do
      follow_printed_steps(ctx, unquote(steps_of), unquote(did), unquote(flags))
    end
  end

  defp follow_printed_steps(ctx, steps_of, did, flags) do
    %{config_file: file, rows: [a, b], prefix: prefix, service: service} = ctx
    id = a["id"]
    other = prefix <> "c"
    root = Path.dirname(file)
    did = did |> String.replace("PREFIX", prefix) |> String.replace("ROOT", root)
    grants = AtMcp.Grants.path_for(file)
    waits = &File.write!(Path.join(root, "fixture"), Jason.encode!(%{login_waits: &1}))
    waits.(true)

    env = %{
      "FAKE_FIXTURE" => Path.join(root, "fixture"),
      "FAKE_DID" => did,
      "FAKE_SERVICE" => service,
      "FAKE_FIRST_TTL" => "3600"
    }

    System.put_env(env)
    on_exit(fn -> Enum.each(Map.keys(env), &System.delete_env/1) end)
    AtMcp.Test.Settings.put(network: :delve, keys_dir: Path.join(root, "keys"))

    # In place of the application's own, which finds no key sign-in to serve.
    :ok = Supervisor.terminate_child(AtMcp.Supervisor, AtMcp.Spaces.Helper)

    on_exit(fn ->
      Supervisor.restart_child(AtMcp.Supervisor, AtMcp.Spaces.Helper)
    end)

    start_supervised!(
      {AtMcp.Spaces.Helper,
       script: Path.expand("../support/fake_spaces_helper.mjs", __DIR__),
       enabled: true,
       state_dir: Path.join(root, "spaces")}
    )

    deps = printed_steps_deps(service, did)
    run = &AtMcp.AccountSetup.execute(&1, deps)

    # A command as printed, with a name for OTHER_NAME.
    follow = fn "at_mcp-accounts " <> command ->
      case command |> String.replace("OTHER_NAME", other) |> AtMcp.Test.ShellWords.all() do
        ["reload"] -> AtMcp.AccountControl.execute(["reload"], deps)
        args -> run.(if("--file" in args, do: args, else: ["--file", file | args]))
      end
    end

    take_out(file, id)
    assert {:ok, %{removed: [^id]}} = Accounts.reload()

    assert {:ok, set_up} =
             run.(
               ["--file", file, "setup", id, "--principal", "boss.example"] ++
                 ["--service", service, "--wake", "run 'it'" | flags]
             )

    assert set_up.reason == "account_identity_changed"
    assert ["wait until boss.example has endorsed @" <> _ = wait | steps] = set_up.left
    assert wait =~ "at_mcp-accounts setup #{id} --resume"
    assert set_up.next =~ "Waiting for boss.example"
    assert set_up.next =~ Enum.join(set_up.left, " ; ")
    assert set_up.message =~ "it can't run as #{id}"
    refute set_up.message =~ "and it starts"
    # What the principal needs is still said.
    assert set_up.message =~ "Key code: #{set_up.fingerprint}"
    refute "at_mcp-accounts setup #{id} --resume" in set_up.left
    # The reload's own words name the wait and a mistyped DID too.
    assert set_up.applied_note =~ "first wait until they have endorsed it"
    assert set_up.applied_note =~ "If #{id} is still #{a["did"]}"
    assert set_up.applied_note =~ "at_mcp-accounts reconnect #{id}"

    # What it says for any shell is quoted for one.
    assert AtMcp.Test.ShellWords.after_flag(set_up.applied_note, "--did", " --key-file") == [did]
    assert set_up.applied_note =~ "same scope and other options as before"
    assert {:ok, [granted]} = AtMcp.Grants.list(path: grants)

    # Settings of its own that remove drops.
    secret = Path.join(root, "wake-secret")
    File.write!(secret, String.duplicate("s", 40))
    File.chmod!(secret, 0o600)
    url_wake = %{"url" => service <> "/inbound/x", "secret_file" => secret}
    quota = %{"limit" => 4, "window_seconds" => 60}

    if steps_of == "setup --resume" do
      assert {:ok, _} = AccountConfig.set_wake(file, id, url_wake)
      assert {:ok, _} = AccountConfig.set_write_quota(file, id, quota)
    end

    # Too early: nothing starts, and add-agent says why.
    assert {:ok, %{status: "waiting"}} = follow.("at_mcp-accounts setup #{id} --resume")
    [_remove, add | _] = steps
    assert {:error, :key_login_waits = early} = follow_early(add, other, root, deps)

    assert AtMcp.AccountSetup.said(early) =~ "Run the same command again once they have"

    # Endorsed: --resume gives the same steps, without the wait.
    waits.(false)
    assert {:ok, resumed} = follow.("at_mcp-accounts setup #{id} --resume")
    refute resumed.applied
    assert resumed.next =~ "It may act, but it can't run under the name #{id}"
    refute resumed.next =~ "or restart it"
    assert Enum.take(resumed.left, 2) == Enum.take(steps, 2)
    assert resumed.next =~ Enum.join(resumed.left, " ; ")
    refute Identity.whereis(id)
    b_pid = Identity.whereis(b["id"])

    results = Enum.map(if(steps_of == "setup", do: steps, else: resumed.left), follow)
    assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
    assert eventually(fn -> Store.ready(other) == :ok end)
    assert Store.accounts()[other].did == did
    assert Identity.whereis(b["id"]) == b_pid
    {:ok, saved} = AccountConfig.load(file)

    entry = Enum.find(saved, &(&1["id"] == other))
    assert entry["did"] == did
    assert entry["handle"] == set_up.account["handle"]

    if steps_of == "setup" do
      assert entry["wake"] == %{"command" => "run 'it'"}
    else
      assert entry["wake"] == url_wake
      assert entry["write_quota"] == quota
    end

    # The same access as its client had, and the same transport.
    assert {:ok, [%{account: ^other} = again]} = AtMcp.Grants.list(path: grants)
    same = &Map.take(&1, [:scope, :tools, :format])
    assert same.(again) == same.(granted)
    assert_in_delta lifetime(again), lifetime(granted), 5
    client = fn name -> File.read!(Path.join([root, "connections", name <> ".json"])) end
    assert client.(other) =~ "command" == "stdio" in flags
    refute File.exists?(Path.join(root, "ran"))
  end

  # The step run before its principal endorsed the agent.
  defp follow_early("at_mcp-accounts " <> add, other, root, deps) do
    args = add |> String.replace("OTHER_NAME", other) |> AtMcp.Test.ShellWords.all()
    AtMcp.AccountSetup.execute(args ++ ["--file", Path.join(root, "none.json")], deps)
  end

  defp lifetime(grant) do
    [from, until] =
      for at <- [grant.issued_at, grant.expires_at], do: elem(DateTime.from_iso8601(at), 1)

    DateTime.diff(until, from)
  end

  test "the steps copy the access only from the one grant that is the account's own and still works",
       ctx do
    %{config_file: file, rows: [a, b]} = ctx
    id = a["id"]
    did = "did:plc:" <> ctx.prefix <> "agent"
    key = Path.join(Path.dirname(file), "agent-key.json")
    File.write!(key, "{}")
    File.chmod!(key, 0o600)
    agent = a |> Map.delete("password") |> Map.merge(%{"did" => did, "key_file" => key})
    AtMcp.Test.Settings.put(network: :delve)
    write(file, [agent, b])

    deps =
      printed_steps_deps(ctx.service, did)
      |> Keyword.merge(
        key_login: fn _, _ -> {:ok, %{did: did, service: ctx.service, handle: nil}} end,
        join_state: fn _, _, _, _ -> {:ok, %{"did" => did, "agent" => true, "ok" => true}} end
      )

    last = fn ->
      assert {:ok, %{left: left}} =
               AtMcp.AccountSetup.execute(["--file", file, "setup", id, "--resume"], deps)

      List.last(left)
    end

    connect = fn scope ->
      assert {:ok, _} =
               AtMcp.AccountSetup.execute(
                 ["--file", file, "connection", id, "--scope", scope],
                 []
               )
    end

    asks =
      "at_mcp-accounts connection OTHER_NAME --scope SCOPE --file #{file} (use the same scope"

    assert last.() =~ asks
    connect.("read")
    assert last.() =~ "connection OTHER_NAME --scope read"

    # One grant under the name that says nothing of what this client may do.
    grants = AtMcp.Grants.path_for(file)
    own = File.read!(grants)

    for {whose, change} <- [
          {"another account's", &Map.put(&1, "did", a["did"])},
          {"an older version's, with no DID", &Map.delete(&1, "did")},
          {"issued with no DID known", &Map.put(&1, "did", nil)},
          {"expired",
           &Map.merge(&1, %{
             "issued_at" => "2026-01-01T00:00:00Z",
             "expires_at" => "2026-01-31T00:00:00Z"
           })}
        ] do
      data = Jason.decode!(own)
      assert [row] = data["grants"]
      File.write!(grants, Jason.encode!(%{data | "grants" => [change.(row)]}))
      assert {:ok, [_]} = AtMcp.Grants.list(path: grants)
      assert last.() =~ asks, whose
    end

    File.write!(grants, own)
    assert last.() =~ "connection OTHER_NAME --scope read"
    connect.("write")
    assert last.() =~ asks

    # Pasted as it is, it issues nothing.
    assert {:error, :invalid_scope} =
             AtMcp.AccountSetup.execute(
               ["--file", file, "connection", id, "--scope", "SCOPE"],
               []
             )
  end

  # The other ends of `setup`: a PDS that takes the signup and says whether the
  # agent is in, as the fake helper's key sign-in does, and this service.
  defp printed_steps_deps(service, did) do
    alias AtMcp.Spaces.Helper

    login = fn asked, key_file ->
      with {:ok, %{"did" => signed_in}} <-
             Helper.call("oauth.login", %{account: asked, keyFile: key_file}),
           do: {:ok, %{did: signed_in, service: service, handle: nil}}
    end

    helper = fn
      "key.signTos", _ -> {:ok, %{"tosSignature" => "sig", "tosHash" => "hash"}}
      "key.public", _ -> {:ok, %{"didKey" => "did:key:zDnaeJoinKey", "jkt" => "jkt"}}
      method, params -> Helper.call(method, params)
    end

    get_json = fn url ->
      cond do
        url =~ "describeServer" ->
          {:ok, %{"did" => "did:web:pds.example", "availableUserDomains" => [".example"]}}

        url =~ "resolveHandle?handle=boss.example" ->
          {:ok, %{"did" => "did:plc:boss"}}

        url =~ "describeRepo?repo=" <> URI.encode_www_form("did:plc:boss") ->
          {:ok, %{"did" => "did:plc:boss", "handle" => "boss.example", "handleIsCorrect" => true}}

        url =~ "getAgentState" ->
          in? = match?({:ok, _}, login.(did, "key"))
          {:ok, %{"did" => did, "agent" => in?, "ok" => in?, "principals" => []}}

        true ->
          {:error, {:http, 400}}
      end
    end

    [
      pairing: %{
        helper: helper,
        get_json: get_json,
        post_json: fn _, _ -> {:ok, %{"did" => did, "status" => "pendingApproval"}} end
      },
      key_login: login,
      release_root: "/opt/at_mcp",
      rpc: fn _command, ["rpc", expression], _ ->
        {ExUnit.CaptureIO.capture_io(fn -> Code.eval_string(expression) end), 0}
      end
    ]
  end

  test "a grant an earlier version issued has no DID: it works for its account, and none outlives it",
       ctx do
    %{config_file: file, rows: [a, b]} = ctx
    grants = AtMcp.Grants.path_for(file)
    old_a = connection(file, a["id"])
    old_b = connection(file, b["id"])

    without_did = fn ->
      data = grants |> File.read!() |> Jason.decode!()
      rows = Enum.map(data["grants"], &Map.delete(&1, "did"))
      File.write!(grants, Jason.encode!(%{data | "grants" => rows}))
    end

    without_did.()
    assert acts_as(old_a) == a["did"]
    assert acts_as(old_b) == b["did"]

    # Left behind by an older version's remove, which didn't take it: gone
    # once the name is saved again.
    assert {:ok, _} = AccountConfig.remove(file, a["id"])
    {:ok, before} = AtMcp.Grants.list(path: grants)
    assert Enum.count(before, &(&1.account == a["id"])) == 1
    new = Map.put(row(ctx.prefix <> "c", ctx.service), "id", a["id"])
    assert {:ok, _} = AccountConfig.add(file, new)
    assert acts_as(old_a) == {401, "unknown_grant"}
    assert {:ok, [%{account: only}]} = AtMcp.Grants.list(path: grants)
    assert only == b["id"]
    assert acts_as(old_b) == b["did"]
  end

  test "a request under way never goes on as an account that takes the name meanwhile", ctx do
    %{config_file: file, rows: [a, _]} = ctx
    token = connection(file, a["id"])
    session = AtMcp.Test.Grant.session!(token)

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: %{name: "identity_status", arguments: %{format: "json"}}
      })

    # The headers alone: the grant and the account are checked with them, and
    # the request then waits for its body.
    ask = fn between ->
      {:ok, socket} =
        :gen_tcp.connect({127, 0, 0, 1}, :ranch.get_port(:at_mcp_http), [:binary, active: false])

      :ok =
        :gen_tcp.send(socket, [
          "POST /mcp HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\n",
          "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n",
          for({k, v} <- session, do: "#{k}: #{v}\r\n"),
          "\r\n"
        ])

      Process.sleep(300)
      between.()
      :ok = :gen_tcp.send(socket, body)
      {:ok, answer} = read_all(socket, "")
      answer
    end

    other = "did:plc:taken-meanwhile"

    answer =
      ask.(fn ->
        Identities.stop_identity(a["id"])

        assert {:ok, _} =
                 Identities.start_identity(
                   id: a["id"],
                   listen_enabled: false,
                   backend: AtMcp.Test.MockBackend,
                   backend_state: %{did: other, mock: true},
                   expected_did: other
                 )
      end)

    assert answer =~ "HTTP/1.1"
    refute answer =~ other
    refute answer =~ "login_count"
  end

  defp read_all(socket, seen) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} -> read_all(socket, seen <> data)
      {:error, :closed} -> {:ok, seen}
      error -> error
    end
  end

  test "a name that is in use is refused, and its grants stay", ctx do
    %{config_file: file, rows: [a, _]} = ctx
    token = connection(file, a["id"])
    other = Map.put(row(ctx.prefix <> "c", ctx.service), "id", a["id"])
    assert {:error, :duplicate_id} = AccountConfig.add(file, other)
    assert acts_as(token) == a["did"]
  end

  test "bad updated credentials leave old owner stopped and visibly unavailable", %{
    config_file: file,
    rows: [a, b]
  } do
    previous = Identity.whereis(a["id"])
    b_pid = Identity.whereis(b["id"])
    write(file, [Map.put(a, "password", "bad"), b])
    assert {:ok, %{accounts: [%{status: "unavailable"}]}} = Accounts.reload()
    refute Process.alive?(previous)
    refute Identity.whereis(a["id"])
    assert {:error, _} = Store.ready(a["id"])
    assert Identity.whereis(b["id"]) == b_pid
    assert {:ok, rows} = Accounts.status()
    assert Enum.find(rows, &(&1.id == a["id"])).configured
  end

  # #661: a reconnect and a reload disconnect a running account to replace it.
  test "after a failed reconnect or reload, a working password and a reload start the account",
       %{config_file: file, rows: [a, b]} do
    id = a["id"]
    bad = Map.put(a, "password", "bad")

    # Refused at a reload, and at a reconnect of what that left.
    write(file, [bad, b])
    assert {:ok, %{accounts: [%{id: ^id, status: "unavailable"}]}} = Accounts.reload()
    refute Store.accounts()[id].disabled
    assert {:error, {:authentication_failed, _}} = Accounts.reconnect(id)
    refute Store.accounts()[id].disabled
    refute Identity.whereis(id)
    assert {:error, _} = Store.ready(id)

    write(file, [Map.put(a, "password", "working"), b])
    assert {:ok, %{accounts: [%{id: ^id, status: "ready"}]}} = Accounts.reload()
    assert Store.ready(id) == :ok
  end

  test "after a reload or reconnect, only a failure that may pass is tried again by itself",
       %{config_file: file, rows: [a, b]} do
    id = a["id"]
    write(file, [Map.put(a, "password", "bad"), b])
    assert {:ok, %{accounts: [%{id: ^id, retried: false}]}} = Accounts.reload()
    assert_received {:signed_in, ^id}
    # The first try again would come after a second.
    refute_receive {:signed_in, _}, 1_500

    # The same for one refused before, which a reload starts anew.
    assert {:ok, %{accounts: [%{id: ^id, retried: false}]}} = Accounts.reload()
    assert_received {:signed_in, ^id}
    refute_receive {:signed_in, _}, 1_500

    assert {:error, _} = Accounts.reconnect(id)
    assert_received {:signed_in, ^id}
    refute_receive {:signed_in, _}, 1_500

    write(file, [Map.put(a, "password", "down"), b])
    assert {:ok, %{accounts: [%{id: ^id, retried: true}]}} = Accounts.reload()
    assert_received {:signed_in, ^id}
    assert_receive {:signed_in, ^id}, 5_000
  end

  test "an account its operator paused stays paused through a failed reconnect and a reload",
       %{config_file: file, rows: [a, b]} do
    id = a["id"]
    assert :ok = Accounts.disconnect(id)
    write(file, [Map.put(a, "password", "bad"), b])
    assert {:ok, %{accounts: [%{id: ^id, status: "disconnected"}]}} = Accounts.reload()
    assert {:error, {:authentication_failed, _}} = Accounts.reconnect(id)
    assert Store.accounts()[id].disabled

    write(file, [Map.put(a, "password", "working"), b])
    assert {:ok, %{accounts: [%{id: ^id, status: "disconnected"}]}} = Accounts.reload()
    refute Identity.whereis(id)
  end

  test "an account its operator pauses while a reload replaces it stays paused",
       %{config_file: file, rows: [a, b]} do
    id = a["id"]
    write(file, [Map.put(a, "password", "wait"), b])
    reload = Task.async(&Accounts.reload/0)
    assert_receive {:pds_login, pds, _}, 2_000
    assert :ok = Accounts.disconnect(id)
    send(pds, :release_login)
    assert {:error, :account_runtime_unavailable} = Task.await(reload)

    write(file, [Map.put(a, "password", "working"), b])
    assert {:ok, %{accounts: [%{id: ^id, status: "disconnected"}]}} = Accounts.reload()
    refute Identity.whereis(id)
  end

  # The new name's own record says nothing of the DID before it signs in.
  test "an account paused under one name isn't started under another, however many reloads; reconnect starts it",
       %{config_file: file, rows: [a, b], prefix: prefix} do
    old = b["id"]
    id = prefix <> "c"
    renamed = %{b | "id" => id}
    assert :ok = Accounts.disconnect(old)

    # "wait" would hold its sign-in while the next reload runs: none is sent.
    for password <- ["wait", "working", "fixture"] do
      write(file, [a, %{renamed | "password" => password}])
      assert {:ok, %{accounts: [%{id: ^id, status: "disconnected"}]}} = Accounts.reload()
      refute_received {:pds_login, _, _}
      refute Identity.whereis(id)
      assert Store.accounts()[old].disabled
      assert Store.accounts()[id].disabled
    end

    assert {:ok, %{accounts: [], not_running: [%{id: ^id, status: "disconnected"}]}} =
             Accounts.reload()

    assert {:ok, _} = Accounts.reconnect(id)
    assert Store.ready(id) == :ok
    refute Store.accounts()[old].disabled
  end

  test "pausing the old name while a reload starts the new one keeps the account paused",
       %{config_file: file, rows: [a, b], prefix: prefix} do
    old = b["id"]
    id = prefix <> "c"
    renamed = %{b | "id" => id}

    # Three reloads at once, the pause between the first two.
    write(file, [a, %{renamed | "password" => "wait"}])
    first = Task.async(&Accounts.reload/0)
    assert_receive {:pds_login, pds, _}, 2_000
    assert :ok = Accounts.disconnect(old)

    write(file, [a, Map.merge(renamed, %{"password" => "wait", "handle" => id})])
    assert {:ok, %{accounts: [%{id: ^id, status: "disconnected"}]}} = Accounts.reload()
    write(file, [a, %{renamed | "password" => "working"}])
    assert {:ok, %{accounts: [%{id: ^id, status: "disconnected"}]}} = Accounts.reload()
    send(pds, :release_login)
    Task.await(first)

    refute Identity.whereis(id)
    assert Store.accounts()[old].disabled
    assert Store.accounts()[id].disabled
  end

  test "a refused reconnect of a new name leaves it disconnected while its DID is",
       %{config_file: file, rows: [a, b], prefix: prefix} do
    id = prefix <> "c"
    # Refused before its record names the DID; the old name, removed, stays
    # disconnected.
    write(file, [a, %{b | "id" => id, "password" => "bad"}])
    assert {:ok, %{accounts: [%{id: ^id, status: "unavailable"}]}} = Accounts.reload()
    assert Store.accounts()[id] == %{did: nil, disabled: false}
    assert Store.accounts()[b["id"]].disabled

    assert {:error, {:authentication_failed, _}} = Accounts.reconnect(id)
    assert Store.accounts()[id].disabled
  end

  test "a reload that takes over from one still running starts the account it was replacing",
       %{config_file: file, rows: [a, b]} do
    id = a["id"]
    write(file, [Map.put(a, "password", "wait"), b])
    first = Task.async(&Accounts.reload/0)
    assert_receive {:pds_login, pds, _}, 2_000

    write(file, [Map.put(a, "password", "working"), b])
    assert {:ok, %{accounts: [%{id: ^id, status: "ready"}]}} = Accounts.reload()
    send(pds, :release_login)
    assert {:error, :account_runtime_unavailable} = Task.await(first)
    assert Store.ready(id) == :ok
  end

  test "a live owner that cannot be stopped stays disconnected and is never reused", %{
    config_file: file,
    rows: [a, b]
  } do
    :ok = Identities.stop_identity(a["id"])

    {:ok, orphan} =
      Identity.start_link(
        id: a["id"],
        expected_did: a["did"],
        handle: a["handle"],
        password: a["password"],
        service: a["service"],
        listen_enabled: false
      )

    on_exit(fn -> if Process.alive?(orphan), do: Supervisor.stop(orphan) end)
    write(file, [Map.put(a, "password", "bad"), b])
    assert {:ok, %{accounts: [%{status: "unavailable"}], stop_failed: [id]}} = Accounts.reload()
    assert id == a["id"]
    assert Identity.whereis(id) == orphan
    assert {:error, _} = Store.ready(id)
    assert Store.accounts()[id].disabled
    assert {:ok, %{accounts: [%{status: "unavailable"}], stop_failed: [^id]}} = Accounts.reload()
    assert {:error, :account_runtime_unavailable} = Accounts.reconnect(id)
    assert Identity.whereis(id) == orphan
    assert {:error, _} = Store.ready(id)
    # Once the stale owner is actually gone, reconnect must try the saved bad
    # credentials, not recover the old session. Only a new good config can work.
    Supervisor.stop(orphan)
    assert {:error, _} = Accounts.reconnect(id)
    refute Identity.whereis(id)
    write(file, [Map.put(a, "password", "replacement"), b])
    assert {:ok, %{accounts: [%{status: "disconnected"}]}} = Accounts.reload()
    assert {:ok, fresh} = Accounts.reconnect(id)
    refute fresh == orphan
    assert Store.ready(id) == :ok
  end

  test "removing an account cancels an in-flight reload and late authentication cannot restore it",
       %{
         config_file: file,
         rows: [a, b]
       } do
    write(file, [Map.put(a, "password", "wait"), b])
    first_reload = Task.async(&Accounts.reload/0)
    assert_receive {:pds_login, pds, _}, 2_000

    write(file, [b])
    assert {:ok, %{removed: [removed]}} = Accounts.reload()
    assert removed == a["id"]
    send(pds, :release_login)
    assert {:error, :account_runtime_unavailable} = Task.await(first_reload)
    assert Store.accounts()[removed].disabled
    refute Identity.whereis(removed)
    assert {:error, :configuration_required} = Accounts.reconnect(removed)
    assert Store.ready(b["id"]) == :ok
  end

  test "start during a multi-account reload returns its identity PID, not the reload report", %{
    config_file: file,
    rows: [a, b]
  } do
    write(file, [Map.put(a, "password", "replacement"), Map.put(b, "password", "wait")])
    reload = Task.async(&Accounts.reload/0)
    assert_receive {:pds_login, pds, handle}, 2_000
    assert handle == b["handle"]
    assert :ok = Store.ready(a["id"])
    opts = :sys.get_state(Accounts).configs[a["id"]]
    start = Task.async(fn -> Identities.start_identity(opts) end)

    assert eventually(fn ->
             Enum.any?(:sys.get_state(Accounts).operations, fn {_, op} ->
               length(op.waiters) == 2
             end)
           end)

    send(pds, :release_login)
    assert {:ok, _} = Task.await(reload)
    assert {:ok, pid} = Task.await(start)
    assert is_pid(pid)
    assert pid == Identity.whereis(a["id"])
  end

  test "separate destinations survive failures, route edits, removal and owner restart", %{
    config_file: file,
    rows: [a, b],
    service: service
  } do
    AtMcp.Test.Settings.put(
      delivery: [token: "global-token-must-not-be-used"],
      notifications_enabled: true
    )

    root = Path.dirname(file)
    token_a = Path.join(root, "token-a")
    token_b = Path.join(root, "token-b")
    File.write!(token_a, "alice-token")
    File.write!(token_b, "bob-token")

    route = fn row, endpoint, token ->
      Map.put(row, "delivery", %{
        "url" => service <> "/inbound/" <> endpoint,
        "token_file" => token
      })
    end

    a = route.(a, "fail", token_a)
    b = route.(b, "bob", token_b)
    write(file, [a, b])
    assert {:ok, _} = Accounts.reload()
    b_pid = Identity.whereis(b["id"])
    parent = self()
    AtMcp.Deliver.set_callback(fn _ -> send(parent, :wrong_fallback) end)
    on_exit(fn -> AtMcp.Deliver.clear_callback() end)

    ea = notification(a, "first")
    eb = notification(b, "first")
    assert {:ok, [_, _]} = Store.accept([ea, eb])
    assert_receive {:received, "fail", ["Bearer alice-token"], body_a, _}, 2_000
    assert body_a["matched_did"] == a["did"]
    assert_receive {:received, "bob", ["Bearer bob-token"], body_b, _}, 2_000
    assert body_b["matched_did"] == b["did"]
    assert eventually(fn -> Store.stalls()[a["did"]] != nil end)
    assert eventually(fn -> Store.stalls()[b["did"]] == nil end)
    refute_receive :wrong_fallback

    # A failed destination retains its event; a route edit sends that same
    # event to the new destination without touching Bob's account runtime.
    a = route.(a, "alice", token_a)
    File.write!(token_a, "rotated-alice-token")
    write(file, [a, b])
    assert {:ok, _} = Accounts.reload()
    assert Identity.whereis(b["id"]) == b_pid
    assert_receive {:received, "alice", ["Bearer rotated-alice-token"], replay, _}, 5_000
    assert replay["uri"] == ea.uri

    restart_accounts!()
    assert :ok = Accounts.await_initialization()
    assert {:account, destination} = Accounts.delivery_route(a["did"])
    assert destination == a["delivery"]
    assert {:ok, [_]} = Store.accept([notification(a, "after-restart")])
    assert_receive {:received, "alice", ["Bearer rotated-alice-token"], _, _}, 2_000

    # Disabling a destination retains its queued work without using the host
    # callback, and does not stop Bob's deliveries or Alice's account access.
    write(file, [Map.put(a, "delivery", nil), b])
    assert {:ok, _} = Accounts.reload()
    held = notification(a, "held")
    assert {:ok, [_]} = Store.accept([held])
    assert {:account, nil} = Accounts.delivery_route(a["did"])
    assert {:error, :no_callback} = AtMcp.Deliver.deliver(held)
    assert Store.ready(a["id"]) == :ok
    refute_receive :wrong_fallback
    write(file, [a, b])
    assert {:ok, _} = Accounts.reload()
    assert_receive {:received, "alice", ["Bearer rotated-alice-token"], resumed, _}, 5_000
    assert resumed["uri"] == held.uri

    # Cancel a request already in flight, then remove its route and identity.
    a = route.(a, "hold", token_a)
    write(file, [a, b])
    assert {:ok, _} = Accounts.reload()
    assert {:ok, [_]} = Store.accept([notification(a, "remove-in-flight")])
    assert_receive {:received, "hold", _, _, receiver}, 2_000
    worker = :sys.get_state(Store).workers[a["did"]].pid
    write(file, [b])
    assert {:ok, _} = Accounts.reload()
    refute Process.alive?(worker)
    assert Store.accounts()[a["id"]].disabled

    assert Enum.any?(:sys.get_state(Store).data.pending, fn {_, entry} ->
             entry.event.uri == notification(a, "remove-in-flight").uri
           end)

    assert {:account, nil} = Accounts.delivery_route(a["did"])
    assert {:error, :no_callback} = AtMcp.Deliver.deliver(notification(a, "removed"))
    send(receiver, :release_delivery)
    refute_receive :wrong_fallback
    assert {:ok, [_]} = Store.accept([notification(b, "still-running")])
    assert_receive {:received, "bob", ["Bearer bob-token"], _, _}, 2_000
  end

  test "entering account delivery fences existing callbacks and removing the last route stays disabled",
       %{
         config_file: file,
         rows: [a, b],
         service: service
       } do
    parent = self()

    AtMcp.Deliver.set_callback(fn event ->
      send(parent, {:fallback_entered, event.matched_did, self()})

      receive do
        :continue -> :ok
      end
    end)

    on_exit(fn -> AtMcp.Deliver.clear_callback() end)
    assert {:ok, [_]} = Store.accept([notification(b, "legacy-in-flight")])
    assert_receive {:fallback_entered, did, old_worker}, 2_000
    assert did == b["did"]
    token = Path.join(Path.dirname(file), "only-token")
    File.write!(token, "alice")
    AtMcp.Test.Settings.put(notifications_enabled: true)

    assert {:ok, _} =
             AccountConfig.set_delivery(file, a["id"], %{
               "url" => service <> "/inbound/alice",
               "token_file" => token
             })

    assert {:ok, _} = Accounts.reload()
    refute Process.alive?(old_worker)
    assert {:account, nil} = Accounts.delivery_route(b["did"])
    assert {:ok, _} = AccountConfig.remove(file, a["id"])
    assert {:ok, _} = Accounts.reload()
    restart_accounts!()
    assert :ok = Accounts.await_initialization()
    assert {:account, nil} = Accounts.delivery_route(b["did"])
    assert {:error, :no_callback} = AtMcp.Deliver.deliver(notification(b, "still-held"))
    refute_receive {:fallback_entered, _, _}
  end

  test "account destinations require a collector and complete explicit configuration", %{
    config_file: file,
    rows: [a, b],
    service: service
  } do
    routed =
      Map.put(a, "delivery", %{
        "url" => service <> "/inbound/alice",
        "token_file" => "/private/token"
      })

    write(file, [routed, b])
    assert {:error, :incomplete_delivery_configuration} = Identities.named_identity_specs(file)
    write(file, [routed, Map.put(b, "delivery", nil)])
    assert {:error, {:delivery_bridge_unready, [:no_inbound_collector]}} = Accounts.reload()
    assert Store.ready(a["id"]) == :ok
  end

  test "mixed global and account destinations reject reload without changing owners", %{
    config_file: file,
    rows: [a, b],
    service: service
  } do
    before = Identity.whereis(a["id"])

    a =
      Map.put(a, "delivery", %{
        "url" => service <> "/inbound/alice",
        "token_file" => "/private/token"
      })

    write(file, [a, b])
    AtMcp.Test.Settings.put(delivery: [url: service <> "/inbound/global"])
    assert {:error, :mixed_delivery_configuration} = Identities.named_identity_specs(file)
    assert {:error, :mixed_delivery_configuration} = Accounts.reload()
    assert Identity.whereis(a["id"]) == before
  end

  test "reload gives an account its own write limit and takes it away", %{
    config_file: file,
    rows: [a, b]
  } do
    default = AtMcp.WriteQuota.status(a["did"])
    b_pid = Identity.whereis(b["id"])
    status = fn row -> AtMcp.Effects.quota_status(Identity.effects_name(row["id"])) end

    assert {:ok, _} =
             AccountConfig.set_write_quota(file, a["id"], %{"limit" => 2, "window_seconds" => 60})

    assert {:ok, %{accounts: [%{id: id, status: "ready"}]}} = Accounts.reload()
    assert id == a["id"]
    assert Identity.whereis(b["id"]) == b_pid
    assert %{limit: 2, window_seconds: 60, used: 0} = status.(a)
    assert status.(b) == default

    # The count is the DID's and survives the account being replaced.
    for _ <- 1..2, do: assert(:ok = AtMcp.WriteQuota.reserve(a["did"]))
    assert %{used: 2} = status.(a)

    assert {:ok, _} = AccountConfig.set_write_quota(file, a["id"], nil)
    assert {:ok, %{accounts: [%{status: "ready"}]}} = Accounts.reload()
    assert %{limit: limit, window_seconds: seconds, used: 2} = status.(a)
    assert {limit, seconds} == {default.limit, default.window_seconds}
  end

  test "an embedding host's invalid write limit is refused before the account starts", %{
    prefix: prefix,
    service: service
  } do
    for bad <- [[write_limit: 0], [write_window_seconds: "3600"]] do
      assert {:error, :invalid_configuration} =
               Identities.start_identity(
                 [id: prefix <> "c", handle: prefix <> "c", password: "fixture", service: service] ++
                   bad
               )

      refute Identity.whereis(prefix <> "c")
    end
  end

  test "the first reload after a boot leaves accounts whose file is unchanged running as they were",
       %{config_file: file, rows: [a, b], service: service} do
    # As the application boots: a fresh owner, then each configured account
    # started, then the boot waits for them.
    boot = fn rows ->
      write(file, rows)
      restart_accounts!()
      assert :ok = Identities.boot_from_env!()
      assert :ok = Accounts.await_initialization()
      assert eventually(fn -> Enum.all?(rows, &(Store.ready(&1["id"]) == :ok)) end)
      pids = Map.new(rows, &{&1["id"], Identity.whereis(&1["id"])})

      assert {:ok, %{accounts: [], removed: [], unchanged: unchanged}} = Accounts.reload()
      assert unchanged == Enum.sort(Enum.map(rows, & &1["id"]))
      assert Map.new(rows, &{&1["id"], Identity.whereis(&1["id"])}) == pids
    end

    # An account with its own write limit, and one with neither field.
    boot.([Map.put(a, "write_quota", %{"limit" => 4, "window_seconds" => 60}), b])

    # An account with a delivery destination and its own write limit, and one
    # with delivery turned off.
    AtMcp.Test.Settings.put(notifications_enabled: true)
    token = Path.join(Path.dirname(file), "token-a")
    File.write!(token, "alice-token")

    boot.([
      a
      |> Map.put("delivery", %{"url" => service <> "/inbound/alice", "token_file" => token})
      |> Map.put("write_quota", %{"limit" => 4}),
      Map.put(b, "delivery", nil)
    ])
  end

  test "starting a running account again with a changed write limit holds it to the new one at once",
       %{prefix: prefix, service: service} do
    id = prefix <> "c"
    base = [id: id, handle: id, password: "fixture", service: service]
    status = fn -> AtMcp.Effects.quota_status(Identity.effects_name(id)) end

    assert {:ok, first} = Identities.start_identity(base ++ [write_limit: 2])
    assert %{limit: 2} = status.()

    # Lowering or raising it replaces the running account, which then holds it.
    assert {:ok, second} = Identities.start_identity(base ++ [write_limit: 50])
    assert second != first
    assert Identity.whereis(id) == second
    assert %{limit: 50} = status.()

    # The same options, or fewer, change nothing and replace nothing.
    assert {:ok, ^second} = Identities.start_identity(base ++ [write_limit: 50])
    assert {:ok, ^second} = Identities.start_identity(id: id)
    assert %{limit: 50} = status.()

    # What it would refuse is refused before anything changes, and is not kept
    # for the next reconnect.
    for bad <- [[write_limit: nil], [write_window_seconds: nil], [write_limit: 0]] do
      assert {:error, :invalid_configuration} = Identities.start_identity(base ++ bad)
      assert Identity.whereis(id) == second
      assert %{limit: 50} = status.()
    end

    assert {:ok, _} = Accounts.reconnect(id)
    assert %{limit: 50} = status.()
  end

  defp notification(account, suffix),
    do: %{
      source: :notifications,
      matched_did: account["did"],
      uri: "at://author/post/" <> account["id"] <> "-" <> suffix,
      kind: :inbound_notification
    }

  defp row(id, service),
    do: %{
      "id" => id,
      "handle" => id,
      "did" => "did:plc:" <> id,
      "password" => "fixture",
      "service" => service
    }

  defp write(file, accounts),
    do: File.write!(file, Jason.encode!(%{version: 1, accounts: accounts}))

  defp restart_accounts! do
    :ok = Supervisor.terminate_child(AtMcp.Supervisor, Accounts)
    {:ok, _} = Supervisor.restart_child(AtMcp.Supervisor, Accounts)
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(_, 0), do: false

  defp eventually(fun, attempts) do
    if fun.(),
      do: true,
      else:
        (
          Process.sleep(10)
          eventually(fun, attempts - 1)
        )
  end
end
