defmodule AtMcp.SpacesSessionTest do
  @moduledoc """
  An account with a login key and no app password: its OAuth session comes
  from the Spaces helper (`AtMcp.Spaces.Login`), and every request carries
  the helper's current access token, signed with the session's DPoP key.

  The helper is `test/support/fake_spaces_helper.mjs`, which speaks the
  helper's protocol; the network is a stub HTTP client that records each
  request's `Authorization`.
  """
  use ExUnit.Case, async: false

  @fake Path.expand("../support/fake_spaces_helper.mjs", __DIR__)

  # The helper's session names this stand-in PDS as its service, for the
  # agent routes (`PDS` below); every other request goes to the HTTP stub.
  setup_all do
    {:ok, _} = Plug.Cowboy.http(__MODULE__.PDS, [], port: 0, ref: :spaces_principal_pds)
    on_exit(fn -> Plug.Cowboy.shutdown(:spaces_principal_pds) end)
    %{fake_service: "http://localhost:#{:ranch.get_port(:spaces_principal_pds)}"}
  end

  defmodule HTTP do
    def request(method, url, opts) do
      headers = Map.new(Keyword.get(opts, :headers, []), fn {k, v} -> {String.downcase(k), v} end)
      owner = Application.fetch_env!(:at_mcp, :spaces_session_test_owner)
      send(owner, {:request, method, url, headers["authorization"], headers["dpop"]})

      # What a test has happen just as an account signs in as its group to
      # write there, after everything the write depends on was read.
      with true <- String.contains?(url, "lxm=org.atgrp.internal.getGroupAuth"),
           fun when is_function(fun) <-
             Application.get_env(:at_mcp, :spaces_session_test_before_group_write),
           do: fun.(String.replace_prefix(headers["authorization"], "DPoP ", ""))

      # What happens as a record is about to be written, where a test says so.
      with true <- String.contains?(url, "com.atproto.repo.putRecord"),
           fun when is_function(fun) <-
             Application.get_env(:at_mcp, :spaces_session_test_before_put),
           do: fun.(String.replace_prefix(headers["authorization"], "DPoP ", ""))

      refused = Application.get_env(:at_mcp, :spaces_session_test_refuse)

      # Every mint refused, or only the one for the method a test names.
      service_auth_refused? =
        String.contains?(url, "com.atproto.server.getServiceAuth") and
          case Application.get_env(:at_mcp, :spaces_session_test_service_auth_refused) do
            true -> true
            lxm when is_binary(lxm) -> String.contains?(url, "lxm=" <> lxm)
            # A browser session refused as one (401): the one with this
            # token (`tok-<n>`), or any.
            {:session, :any} -> true
            {:session, token} -> headers["authorization"] == "DPoP " <> token
            _ -> false
          end

      # This account's own endorsement of an agent, read by its key, as a
      # test gives it (:spaces_session_test_own_endorsement: a CID, or
      # :down), else not there; and a delete of it held to a CID that no
      # longer matches, where a test says so.
      own_endorsement =
        cond do
          # The agents this account endorsed, as its repository lists them:
          # pages of DIDs, or :down.
          String.contains?(url, "com.atproto.repo.listRecords") and
              String.contains?(url, "link.ident.endorsement") ->
            at = URI.decode_query(URI.parse(url).query || "")["cursor"] || "0"

            case Application.get_env(:at_mcp, :spaces_session_test_endorsed, [[]]) do
              :down ->
                {503, %{error: "InternalServerError", message: "down"}}

              pages ->
                n = String.to_integer(at)

                records =
                  for agent <- Enum.at(pages, n) do
                    %{
                      uri:
                        "at://did:plc:oauthagentxxxxxxxxxxxxxx/link.ident.endorsement/#{agent}",
                      cid: "bafyendorsed",
                      value: %{"$type" => "link.ident.endorsement", agent: agent}
                    }
                  end

                page = %{records: records}
                more = if n + 1 < length(pages), do: %{cursor: "#{n + 1}"}, else: %{}
                {200, Map.merge(page, more)}
            end

          String.contains?(url, "com.atproto.repo.getRecord") and
              String.contains?(url, "link.ident.endorsement") ->
            rkey = URI.decode_query(URI.parse(url).query || "")["rkey"]

            case Application.get_env(:at_mcp, :spaces_session_test_own_endorsement) do
              nil ->
                {400, %{error: "RecordNotFound", message: "Could not locate record"}}

              :down ->
                {503, %{error: "InternalServerError", message: "down"}}

              cid ->
                {200,
                 %{
                   uri: "at://did:plc:oauthagentxxxxxxxxxxxxxx/link.ident.endorsement/#{rkey}",
                   cid: cid,
                   value: %{"$type" => "link.ident.endorsement", agent: rkey}
                 }}
            end

          String.contains?(url, "com.atproto.repo.deleteRecord") and
              Application.get_env(:at_mcp, :spaces_session_test_delete_swap_fails) ->
            {400, %{error: "InvalidSwap", message: "Record was at bafyother"}}

          true ->
            nil
        end

      # A profile that isn't there, as the PDS says it of a new account.
      missing_profile? =
        String.contains?(url, "com.atproto.repo.getRecord") and
          String.contains?(url, "actor.profile") and
          is_nil(Application.get_env(:at_mcp, :spaces_session_test_profile))

      # An AppView without the per-group levels, where a test says so (L40).
      levels_missing? =
        (String.contains?(url, ".notification.getGroupNotificationPrefs") or
           String.ends_with?(url, ".notification.putGroupNotificationPref")) and
          Application.get_env(:at_mcp, :spaces_session_test_group_levels) == :missing

      # An AppView answering the levels' read with an InvalidRequest that
      # merely says "not found", where a test says so.
      levels_invalid? =
        String.contains?(url, ".notification.getGroupNotificationPrefs") and
          Application.get_env(:at_mcp, :spaces_session_test_group_levels) == :invalid_request

      # The levels' read answered with another status: MethodNotImplemented
      # by name at 400, or a plain 403, where a test says so.
      levels_other =
        String.contains?(url, ".notification.getGroupNotificationPrefs") &&
          case Application.get_env(:at_mcp, :spaces_session_test_group_levels) do
            :named_not_implemented ->
              {400, %{error: "MethodNotImplemented", message: "Method Not Implemented"}}

            :forbidden ->
              {403, %{error: "Forbidden", message: "Forbidden"}}

            _ ->
              nil
          end

      # The AppView failing a registration, where a test says so.
      register_fails? =
        String.ends_with?(url, ".notification.registerSpace") and
          Application.get_env(:at_mcp, :spaces_session_test_register_status) == :fail

      # As a PDS answers resolveHandle: 400 for a handle no account has, and
      # a resolver that fails where a test asks for it (broken.test).
      resolve_refusal =
        if String.contains?(url, "identity.resolveHandle") do
          handle = URI.decode_query(URI.parse(url).query || "")["handle"]

          cond do
            handle == "broken.test" ->
              {503, %{error: "InternalServerError", message: "resolver failed"}}

            # A 400 that isn't a no: a request it calls malformed.
            handle == "unclear.test" ->
              {400, %{error: "InvalidRequest", message: "Error: handle must be a valid handle"}}

            # The reference PDS's no (#646).
            handle == "typo.test" ->
              {400, %{error: "InvalidRequest", message: "Unable to resolve handle"}}

            is_nil(Application.get_env(:at_mcp, :spaces_session_test_handles, %{})[handle]) ->
              {400, %{error: "HandleNotFound", message: "Unable to resolve handle"}}

            true ->
              nil
          end
        end

      # As the AppView answers getProfile for an actor it has no profile of.
      profile_refusal =
        if String.contains?(url, "actor.getProfile?") do
          actor = URI.decode_query(URI.parse(url).query || "")["actor"]

          if actor in ["nobody.test", "broken.test"] or String.ends_with?(actor, "gone"),
            do: {400, %{error: "InvalidRequest", message: "Profile not found"}}
        end

      # namePrincipal and withdrawPrincipalName at this account's own PDS,
      # on its one-off session: the body and the authorization scheme are
      # told to the test; the answer is the one a test gives
      # ({status, body}), else the PDS's for a name not yet endorsed.
      own_route =
        Enum.find_value(
          [
            {"/xrpc/town.delve.agent.namePrincipal", :name_principal,
             :spaces_session_test_name_principal},
            {"/xrpc/town.delve.agent.withdrawPrincipalName", :withdraw_principal_name,
             :spaces_session_test_withdraw_principal_name}
          ],
          fn {path, what, key} ->
            if String.contains?(url, path) do
              raw = opts[:body] || opts[:json]

              sent =
                if is_binary(raw) or is_list(raw),
                  do: Jason.decode!(IO.iodata_to_binary(raw)),
                  else: Map.new(raw || %{}, fn {k, v} -> {to_string(k), v} end)

              scheme = (headers["authorization"] || "") |> String.split(" ") |> hd()
              send(owner, {:agent_route, what, sent, scheme})

              Application.get_env(:at_mcp, key) ||
                if what == :name_principal,
                  do:
                    {200,
                     %{
                       did: "did:plc:oauthagentxxxxxxxxxxxxxx",
                       principal: sent["principal"],
                       endorsed: false,
                       lapsesAt: "2026-12-23T00:00:00.000Z"
                     }},
                  else: {200, %{withdrawn: ["did:plc:miraxxxxxxxxxxxxxxxxxxxx"]}}
            end
          end
        )

      # listNotifications failing, where a test gives its {status, body}.
      notifications_refusal =
        String.contains?(url, "notification.listNotifications") &&
          case Application.get_env(:at_mcp, :spaces_session_test_notifications) do
            {_status, _body} = refusal -> refusal
            _ -> nil
          end

      case headers["authorization"] do
        _ when is_tuple(notifications_refusal) ->
          {status, body} = notifications_refusal
          {:ok, %{status: status, headers: [], body: Jason.encode!(body)}}

        _ when is_tuple(own_route) ->
          {status, body} = own_route

          {:ok,
           %{
             status: status,
             headers: [{"content-type", "application/json"}],
             body: Jason.encode!(body)
           }}

        _ when is_tuple(resolve_refusal) or is_tuple(profile_refusal) ->
          {status, body} = resolve_refusal || profile_refusal
          {:ok, %{status: status, headers: [], body: Jason.encode!(body)}}

        _ when register_fails? ->
          {:ok,
           %{
             status: 503,
             headers: [],
             body: Jason.encode!(%{error: "Unavailable", message: "down"})
           }}

        _ when is_tuple(levels_other) ->
          {status, body} = levels_other
          {:ok, %{status: status, headers: [], body: Jason.encode!(body)}}

        _ when levels_invalid? ->
          {:ok,
           %{
             status: 400,
             headers: [],
             body: Jason.encode!(%{error: "InvalidRequest", message: "Group not found"})
           }}

        _ when levels_missing? ->
          {:ok,
           %{
             status: 501,
             headers: [],
             body:
               Jason.encode!(%{error: "MethodNotImplemented", message: "Method Not Implemented"})
           }}

        _ when is_tuple(own_endorsement) ->
          {status, body} = own_endorsement

          if String.contains?(url, "deleteRecord"),
            do: send(owner, {:record_deleted, :refused})

          {:ok, %{status: status, headers: [], body: Jason.encode!(body)}}

        _ when missing_profile? ->
          {:ok,
           %{
             status: 400,
             headers: [],
             body:
               Jason.encode!(%{
                 error: "InvalidRequest",
                 message:
                   "Could not locate record: at://did:plc:xxxxxxxxxxxxxxxxxxxxxxxx/app.bsky.actor.profile/self"
               })
           }}

        "DPoP " <> ^refused ->
          {:ok,
           %{
             status: 401,
             headers: [{"www-authenticate", "DPoP error=\"invalid_token\""}],
             body: Jason.encode!(%{error: "invalid_token", message: "token rotated"})
           }}

        # This account's own host refusing it service auth, where a test says so.
        _ when service_auth_refused? ->
          setting = Application.get_env(:at_mcp, :spaces_session_test_service_auth_refused)

          {:ok,
           %{
             status: if(match?({:session, _}, setting), do: 401, else: 400),
             headers: [],
             body: Jason.encode!(%{error: "InvalidToken", message: "Bad token scope"})
           }}

        _sent ->
          body =
            cond do
              String.ends_with?(url, ".notification.registerSpace") ->
                # A list of answers is taken one per call, the last staying.
                case Application.get_env(
                       :at_mcp,
                       :spaces_session_test_register_status,
                       "registered"
                     ) do
                  [answer | rest] ->
                    if rest != [],
                      do: Application.put_env(:at_mcp, :spaces_session_test_register_status, rest)

                    answer

                  status ->
                    %{status: status}
                end

              String.contains?(url, "com.atproto.server.getServiceAuth") ->
                query = URI.decode_query(URI.parse(url).query || "")

                %{
                  token:
                    AtMcp.Test.ServiceToken.issue(
                      case String.split(headers["authorization"] || "", "@") do
                        [_, did] -> did
                        _ -> "did:plc:oauthagentxxxxxxxxxxxxxx"
                      end,
                      Map.merge(
                        Map.new(opts[:params] || [], fn {k, v} -> {to_string(k), to_string(v)} end),
                        query
                      )
                    )
                }

              # The account's stored level per group (L40), as a test gives them.
              String.contains?(url, ".notification.getGroupNotificationPrefs") and
                  Application.get_env(:at_mcp, :spaces_session_test_group_levels) == :empty_object ->
                %{}

              String.contains?(url, ".notification.getGroupNotificationPrefs") ->
                query = URI.decode_query(URI.parse(url).query || "")
                params = Map.merge(Map.new(opts[:params] || []), query)

                case params[:group] || params["group"] do
                  # One group asked for by itself: its own choice, as a test gives it.
                  group when is_binary(group) ->
                    send(owner, {:group_level_asked, group})

                    %{
                      settings:
                        Application.get_env(:at_mcp, :spaces_session_test_group_level_one, [])
                    }

                  _ ->
                    %{
                      settings:
                        Application.get_env(:at_mcp, :spaces_session_test_group_levels, [])
                    }
                end

              String.ends_with?(url, ".notification.putGroupNotificationPref") ->
                raw = opts[:body] || opts[:json]

                body =
                  if is_binary(raw) or is_list(raw),
                    do: Jason.decode!(IO.iodata_to_binary(raw)),
                    else: raw

                send(owner, {:group_level_put, Map.new(body, fn {k, v} -> {to_string(k), v} end)})
                %{}

              # The AppView's unopened group posts, where a test serves them.
              String.ends_with?(url, ".notification.listGroupUnread") ->
                Application.get_env(:at_mcp, :spaces_session_test_group_unread, %{})

              # The account's profile, where a test gives one.
              String.contains?(url, "com.atproto.repo.getRecord") and
                  is_map(Application.get_env(:at_mcp, :spaces_session_test_profile)) ->
                %{
                  uri: "at://x/app.bsky.actor.profile/self",
                  cid: "bafyp",
                  value: Application.get_env(:at_mcp, :spaces_session_test_profile)
                }

              # A delete's body, for a test that checks what it was held to.
              String.contains?(url, "com.atproto.repo.deleteRecord") ->
                raw = opts[:body] || opts[:json]

                body =
                  if is_binary(raw) or is_list(raw),
                    do: Jason.decode!(IO.iodata_to_binary(raw)),
                    else: raw

                send(
                  owner,
                  {:record_deleted, Map.new(body || %{}, fn {k, v} -> {to_string(k), v} end)}
                )

                # The PDS let the agent in just before, where a test says so.
                with %{} = named <-
                       Application.get_env(:at_mcp, :spaces_session_test_agent_of_at_delete),
                     do: Application.put_env(:at_mcp, :spaces_session_test_agent_of, named)

                %{}

              String.contains?(url, "com.atproto.repo.putRecord") ->
                case Application.get_env(:at_mcp, :spaces_session_test_join_status_after_put) do
                  nil -> :ok
                  status -> Application.put_env(:at_mcp, :spaces_session_test_join_status, status)
                end

                raw = opts[:body] || opts[:json]

                body =
                  if is_binary(raw) or is_list(raw),
                    do: Jason.decode!(IO.iodata_to_binary(raw)),
                    else: raw

                body = Map.new(body || %{}, fn {k, v} -> {to_string(k), v} end)

                if String.ends_with?(to_string(body["collection"]), "actor.profile"),
                  do: send(owner, {:profile_written, body})

                %{uri: "at://#{body["repo"]}/#{body["collection"]}/self", cid: "bafyprofile"}

              # A test's list, or a function of the query's parameters
              # giving a page (with its cursor).
              String.contains?(url, "notification.listNotifications") ->
                case Application.get_env(:at_mcp, :spaces_session_test_notifications, []) do
                  page when is_function(page, 1) ->
                    page.(URI.decode_query(URI.parse(url).query || ""))

                  list ->
                    %{notifications: list}
                end

              String.contains?(url, "identity.resolveHandle") ->
                handle = URI.decode_query(URI.parse(url).query || "")["handle"]

                case Application.get_env(:at_mcp, :spaces_session_test_handles, %{})[handle] do
                  nil -> %{error: "HandleNotFound"}
                  did -> %{did: did}
                end

              String.contains?(url, "actor.getProfiles") ->
                %{
                  profiles:
                    Application.get_env(:at_mcp, :spaces_session_test_profiles, []) ++
                      [
                        # As the AppView answers an account signed in: with its
                        # view of them.
                        %{
                          did: "did:plc:friendxxxxxxxxxxxxxxxxxx",
                          handle: "friend.test",
                          displayName: "A Friend",
                          viewer: %{}
                        }
                      ]
                }

              true ->
                %{count: 3}
            end

          {:ok, %{status: 200, headers: [], body: Jason.encode!(body)}}
      end
    end
  end

  setup ctx do
    if is_nil(System.find_executable("node")), do: raise("these tests need node on the path")

    # What an account's operator decided about its inbox's reader, and the
    # marks for it, start empty for each test.
    marks = Path.join(AtMcp.Inbound.Store.default_dir(), "inbox-reader-pending.json")
    File.rm(marks)
    on_exit(fn -> File.rm(marks) end)

    # Each group's DID resolves through the stand-in PLC directory to its
    # host (`AtMcp.Spaces.GroupHosts`): the group host a test runs, unless
    # it names another. Nothing is cached from one test to the next.
    Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
    AtMcp.Spaces.GroupHosts.forget_all()

    on_exit(fn ->
      Application.delete_env(:at_mcp, :plc_url)
      Application.delete_env(:at_mcp, :spaces_session_test_group_hosts)
      AtMcp.Spaces.GroupHosts.forget_all()
    end)

    log = Path.join(System.tmp_dir!(), "fake-helper-#{System.unique_integer([:positive])}.log")
    System.put_env("FAKE_LOG", log)
    System.put_env("FAKE_DID", "did:plc:oauthagentxxxxxxxxxxxxxx")
    # The account is an agent of did:plc:principalxxxxxxxxxxxxxxx, as its DID document
    # would say (agent-of): its notes are in its state space there.
    :persistent_term.put(
      {AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"},
      {:ok, "did:plc:principalxxxxxxxxxxxxxxx"}
    )

    on_exit(fn ->
      :persistent_term.erase({AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"})
    end)

    # The stand-in PDS has agents' own spaces, and says so (the switch's
    # tests say otherwise).
    Application.put_env(:at_mcp, :spaces_session_test_town_delve, %{
      "agentModel" => true,
      "agentFeatures" => %{"managedSpace" => true}
    })

    on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_town_delve) end)

    home = Path.join(System.tmp_dir!(), "state-home-#{System.unique_integer([:positive])}.json")
    Application.put_env(:at_mcp, :state_home_path, home)

    on_exit(fn ->
      File.rm(home)
      Application.delete_env(:at_mcp, :state_home_path)
    end)

    die = Path.join(System.tmp_dir!(), "fake-die-#{System.unique_integer([:positive])}")
    System.put_env("FAKE_DIE", die)
    fixture = Path.join(System.tmp_dir!(), "fake-fixture-#{System.unique_integer([:positive])}")
    System.put_env("FAKE_FIXTURE", fixture)

    on_exit(fn ->
      File.rm(fixture)
      System.delete_env("FAKE_FIXTURE")
    end)

    if service = Map.get(ctx, :fake_service), do: System.put_env("FAKE_SERVICE", service)

    previous_http = Application.get_env(:proto_rune, :http_client)
    Application.put_env(:proto_rune, :http_client, HTTP)
    Application.put_env(:at_mcp, :spaces_session_test_owner, self())

    # The application's helper is replaced by the fake for this test.
    :ok = Supervisor.terminate_child(AtMcp.Supervisor, AtMcp.Spaces.Helper)

    {:ok, helper} =
      AtMcp.Spaces.Helper.start_link(
        script: @fake,
        enabled: true,
        inbox_readers: Map.get(ctx, :inbox_readers, []),
        state_dir:
          Path.join(System.tmp_dir!(), "fake-helper-state-#{System.unique_integer([:positive])}")
      )

    on_exit(fn ->
      # Linked to the test, the helper may already be stopping with it.
      try do
        GenServer.stop(helper)
      catch
        :exit, _ -> :ok
      end

      {:ok, _} = Supervisor.restart_child(AtMcp.Supervisor, AtMcp.Spaces.Helper)

      if previous_http,
        do: Application.put_env(:proto_rune, :http_client, previous_http),
        else: Application.delete_env(:proto_rune, :http_client)

      Application.delete_env(:at_mcp, :spaces_session_test_owner)
      Application.delete_env(:at_mcp, :spaces_session_test_refuse)
      System.delete_env("FAKE_LOG")
      System.delete_env("FAKE_DIE")
      System.delete_env("FAKE_SERVICE")
      File.rm(log)
    end)

    {:ok, effects} =
      AtMcp.Test.QuotaFixture.start_effects(
        backend: AtMcp.Effects.ProtoRune,
        handle: "agent.test",
        key_file: "/keys/agent.json",
        expected_did: "did:plc:oauthagentxxxxxxxxxxxxxx"
      )

    %{effects: effects, log: log, fixture: fixture}
  end

  defp start_group_host(ref) do
    {:ok, _} = Plug.Cowboy.http(__MODULE__.GroupHost, [], port: 0, ref: ref)
    Application.put_env(:at_mcp, :group_host, "http://localhost:#{:ranch.get_port(ref)}")

    on_exit(fn ->
      Plug.Cowboy.shutdown(ref)
      Application.put_env(:at_mcp, :group_host, "https://groups.invalid")
    end)
  end

  @inbox "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/org.atgrp.inbox/self"

  # An invite in this account's inbox, as `space.all` lists it: the group
  # wrote it, in its own repo there.
  defp inbox_invite(group, record \\ %{}) do
    rkey = "3kinvite" <> String.slice(group, -6, 6)

    %{
      "repo" => group,
      "collection" => "org.atgrp.invite",
      "rkey" => rkey,
      "uri" => "#{@inbox}/#{group}/org.atgrp.invite/#{rkey}",
      "cid" => "bafyinvite",
      "valid" => true,
      "record" =>
        Map.merge(%{"message" => "join us", "createdAt" => "2026-11-26T00:00:00.000Z"}, record)
    }
  end

  # The fake helper's fixture, merged into what a test wrote before.
  defp write_fixture(ctx, more) do
    current =
      case File.read(ctx.fixture) do
        {:ok, text} -> Jason.decode!(text)
        _ -> %{}
      end

    File.write!(
      ctx.fixture,
      Jason.encode!(Map.merge(current, Jason.decode!(Jason.encode!(more))))
    )
  end

  defp receive_all(acc \\ []) do
    receive do
      m -> receive_all([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A group post's record, as `space.all` lists it.
  defp space_record_of(uri, cid) do
    [_, _, _, _, repo, collection, rkey] = String.split(uri, "/")

    %{
      "repo" => repo,
      "collection" => collection,
      "rkey" => rkey,
      "uri" => uri,
      "cid" => cid,
      "valid" => true,
      "record" => %{"text" => "in its space", "createdAt" => "2026-11-29T10:00:00.000Z"}
    }
  end

  defp calls(log) do
    log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
  end

  # The next request for the unread count; the preferences read the first
  # application read makes (for the labelers it asks for) is skipped.
  defp next_request do
    assert_receive {:request, _method, url, authorization, dpop}, 5_000

    if String.contains?(url, "getUnreadCount"),
      do: {url, authorization, dpop},
      else: next_request()
  end

  test "a token at its expiry is never sent: the call waits for the helper's fresh one, and the next call keeps it",
       ctx do
    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

    # The first token expires inside AtMcp's margin: it is refreshed before
    # any request goes out.
    assert {:ok, _} = AtMcp.Effects.get_unread_count(ctx.effects)
    {_url, auth, dpop} = next_request()
    assert auth == "DPoP tok-2"
    assert is_binary(dpop)

    assert {:ok, _} = AtMcp.Effects.get_unread_count(ctx.effects)
    {_url, auth, _} = next_request()
    assert auth == "DPoP tok-2"

    refute_received {:request, _, _, "DPoP tok-1", _}

    asked = calls(ctx.log)

    assert Enum.count(asked, &(&1["method"] == "oauth.credentials" and &1["params"]["refresh"])) ==
             1

    # AtMcp gave the helper the account's key to log in again with, and
    # never anything else of it.
    [login | _] = Enum.filter(asked, &(&1["method"] == "oauth.credentials"))
    assert login["params"]["relogin"]["keyFile"] == "/keys/agent.json"
  end

  test "a token the server refuses mid-session is refreshed once and the call retried with the new one",
       ctx do
    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    assert {:ok, _} = AtMcp.Effects.get_unread_count(ctx.effects)
    {_, "DPoP tok-2", _} = next_request()

    # The helper refreshed elsewhere (another call, or the server rotated
    # it): the server now refuses tok-2.
    Application.put_env(:at_mcp, :spaces_session_test_refuse, "tok-2")

    assert {:ok, _} = AtMcp.Effects.get_unread_count(ctx.effects)
    {_, "DPoP tok-2", _} = next_request()
    {_, "DPoP tok-3", _} = next_request()

    assert {:ok, _} = AtMcp.Effects.get_unread_count(ctx.effects)
    {_, "DPoP tok-3", _} = next_request()
  end

  describe "the Spaces tools, through the helper" do
    setup do
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)
    end

    test "an agent's note is written in its own space, the agent its authority, and says it is not encrypted",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      own = "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"
      # There already (as the town made it at approval for an agent paired
      # before 0.6.2).
      write_fixture(ctx, %{existing: [own]})

      assert {:ok, note} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember", tags: ["a"]}])

      assert note.text == "remember"
      assert note.readable_by =~ "not encrypted"
      assert note.readable_by =~ "every principal up its chain"

      [written] = Enum.filter(calls(ctx.log), &(&1["method"] == "space.records.create"))
      assert written["params"]["space"] == own
      assert written["params"]["collection"] == "town.delve.notes.note"

      # A space that is there is written to, not made again.
      refute "space.create" in Enum.map(calls(ctx.log), & &1["method"])

      # Notes do not spend the write quota.
      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
    end

    # 0.6.2: the town no longer makes an agent's own space at approval; the
    # agent's at_mcp makes it at its first write, as a resident's does.
    test "an agent with a principal makes its own space at its first write: a managed space, its PDS the managing app",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      own = "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"
      write_fixture(ctx, %{agent_space_missing: true})

      assert {:ok, note} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])
      assert note.uri =~ own

      assert [%{"policy" => "managed", "skey" => "self", "managingApp" => managing}] =
               for(%{"method" => "space.create", "params" => p} <- calls(ctx.log), do: p)

      assert String.ends_with?(managing, "#town_delve_agent_space")

      # Made once: the next write, at a key of its choosing too, goes there.
      assert {:ok, %{rkey: "today"}} =
               AtMcp.Effects.spaces(ctx.effects, :put_space_record, [
                 "com.example.plan",
                 %{"step" => 1},
                 "today",
                 nil
               ])

      assert [_] = for(%{"method" => "space.create"} <- calls(ctx.log), do: 1)
    end

    # Made meanwhile (the town PDS still makes one at approval for agents
    # paired the old way, or another session made it): written to as made.
    test "a make answered SpaceAlreadyExists writes there", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      own = "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"
      write_fixture(ctx, %{agent_space_missing: true, create_refused: "SpaceAlreadyExists"})

      assert {:ok, note} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])
      assert note.uri =~ own
      assert [_] = for(%{"method" => "space.create"} <- calls(ctx.log), do: 1)

      assert [%{"params" => %{"space" => ^own}} | _] =
               Enum.filter(calls(ctx.log), &(&1["method"] == "space.records.create"))
    end

    # The PDS makes it only for a session whose scope allows it (403
    # ScopeMissingError, the live PDS's answer): signed in again once, where
    # a fresh sign-in asks for that scope; still refused, said plainly, and
    # not asked again for a while, by a note or the move of earlier notes.
    test "a make refused for want of the space scope signs in again once, then says so plainly and doesn't ask again",
         ctx do
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      # Saved with its service, the town PDS's stand-in: a fresh sign-in
      # asks for the scope that makes its space (`scope_for/2`).
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")
      {:ok, _} = AtMcp.AccountConfig.load(AtMcp.AccountConfig.path())
      File.rm(AtMcp.AccountConfig.path())

      {:ok, _} =
        AtMcp.AccountConfig.add(AtMcp.AccountConfig.path(), %{
          "id" => "agent",
          "handle" => "agent.test",
          "did" => did,
          "service" => ctx.fake_service,
          "key_file" => "/keys/agent.json"
        })

      on_exit(fn ->
        File.rm(AtMcp.AccountConfig.path())
        AtMcp.Spaces.AgentSpace.forget_scope_hold(did)
      end)

      assert AtMcp.Spaces.scope_for(did) =~ "space:town.delve.space.agent?manage=create"
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      write_fixture(ctx, %{agent_space_missing: true, create_refused: "ScopeMissingError"})
      logins = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "oauth.login")) end
      before = logins.()

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_space_scope_missing} = f} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])

      assert f.kind == :refused
      assert f.message =~ "isn't made: its PDS makes it only for a sign-in whose scope allows it"
      assert f.message =~ ~s(Missing required scope "space:town.delve.space.agent)
      assert f.message =~ "Nothing was written"
      assert f.message =~ "doesn't try to make it again for 10 minutes"

      # The make, a fresh sign-in, and the make once more: nothing else.
      assert [_, _] = for(%{"method" => "space.create"} <- calls(ctx.log), do: 1)
      assert logins.() == before + 1

      # Held: a note or a record asks nothing of the PDS, and says the same.
      for call <- [
            {:create_note, [%{text: "again"}]},
            {:put_space_record, ["com.example.plan", %{"step" => 1}, nil, nil]}
          ] do
        {op, args} = call

        assert {:error, %AtMcp.Effects.Failure{detail: :agent_space_scope_missing}} =
                 AtMcp.Effects.spaces(ctx.effects, op, args)
      end

      assert [_, _] = for(%{"method" => "space.create"} <- calls(ctx.log), do: 1)
      assert logins.() == before + 1

      # The move of earlier notes waits too: nothing made, the source not
      # marked done.
      old = "at:space/did:plc:principalxxxxxxxxxxxxxxx/town.delve.space.agent/#{did}"

      write_fixture(ctx, %{
        agent_space_missing: true,
        create_refused: "ScopeMissingError",
        existing: [old],
        own: %{
          old => [
            %{
              "uri" => "#{old}/#{did}/town.delve.notes.note/3k1",
              "cid" => "bafy3k1",
              "value" => %{"$type" => "town.delve.notes.note", "text" => "old"}
            }
          ]
        }
      })

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_space_scope_missing}} =
               AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])

      refute old in AtMcp.Spaces.StateHome.migrated(did)
      assert [_, _] = for(%{"method" => "space.create"} <- calls(ctx.log), do: 1)
    end

    # The make after the fresh sign-in failing some other way (a 500) holds
    # too: a later note doesn't sign in again (security review of
    # at_mcp#590).
    test "a make that fails otherwise after the fresh sign-in holds too: no sign-in at the next note",
         ctx do
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")
      {:ok, _} = AtMcp.AccountConfig.load(AtMcp.AccountConfig.path())
      File.rm(AtMcp.AccountConfig.path())

      {:ok, _} =
        AtMcp.AccountConfig.add(AtMcp.AccountConfig.path(), %{
          "id" => "agent",
          "handle" => "agent.test",
          "did" => did,
          "service" => ctx.fake_service,
          "key_file" => "/keys/agent.json"
        })

      on_exit(fn ->
        File.rm(AtMcp.AccountConfig.path())
        AtMcp.Spaces.AgentSpace.forget_scope_hold(did)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      write_fixture(ctx, %{
        agent_space_missing: true,
        create_answers: ["ScopeMissingError", "InternalServerError"]
      })

      logins = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "oauth.login")) end
      before = logins.()

      assert {:error, {:write_outcome_unknown, %AtMcp.Effects.Failure{status: 500}}} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])

      assert logins.() == before + 1
      assert [_, _] = for(%{"method" => "space.create"} <- calls(ctx.log), do: 1)

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_space_scope_missing}} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "again"}])

      assert logins.() == before + 1
      assert [_, _] = for(%{"method" => "space.create"} <- calls(ctx.log), do: 1)
    end

    test "get_notes and list_space_records on an own space not made yet: an empty list, and a notice that the notes from before are safe",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      own = "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"
      write_fixture(ctx, %{agent_space_missing: true})

      assert {:ok, %{notes: [], cursor: nil, notice: notice} = notes} =
               AtMcp.Effects.spaces(ctx.effects, :list_notes, [nil, nil])

      assert notice =~ "This account's own space (#{own}) isn't made yet"
      assert notice =~ "still where 0.5.x keeps them"
      assert notice =~ "at_mcp makes the space at this account's first note or record there"
      assert notice =~ "copies in any it hasn't copied before"
      refute notice =~ "principal approves it"

      assert {:ok, %{records: [], cursor: nil, space: ^own, notice: ^notice} = records} =
               AtMcp.Effects.spaces(ctx.effects, :list_space_records, [nil, nil, nil])

      # The text says it too, beside the empty list.
      text = AtMcp.Reading.notes(Jason.decode!(Jason.encode!(notes)))
      assert text =~ "0 notes kept for this agent."
      assert text =~ "isn't made yet"

      text = AtMcp.Reading.space_records(Jason.decode!(Jason.encode!(records)))
      assert text =~ "0 records in this agent's space"
      assert text =~ "isn't made yet"

      # Nothing made by reading.
      refute "space.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    test "get_notes and list_space_records on an own space not made yet, with no principal: the same notice, made at its first write",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      :persistent_term.put(
        {AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"},
        :none
      )

      write_fixture(ctx, %{agent_space_missing: true})

      assert {:ok, %{notes: [], notice: notice}} =
               AtMcp.Effects.spaces(ctx.effects, :list_notes, [nil, nil])

      assert notice =~ "isn't made yet"
      assert notice =~ "at_mcp makes the space at this account's first note or record there"
      refute notice =~ "principal approves it"

      assert {:ok, %{records: [], notice: ^notice}} =
               AtMcp.Effects.spaces(ctx.effects, :list_space_records, [nil, nil, nil])

      refute "space.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    test "get_notes and list_space_records on an own space that is there and empty: an empty list, no notice",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      own = "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"
      write_fixture(ctx, %{existing: [own]})

      assert {:ok, %{notes: []} = notes} =
               AtMcp.Effects.spaces(ctx.effects, :list_notes, [nil, nil])

      refute Map.has_key?(notes, :notice)

      assert {:ok, %{records: [], space: ^own} = records} =
               AtMcp.Effects.spaces(ctx.effects, :list_space_records, [nil, nil, nil])

      refute Map.has_key?(records, :notice)
      refute AtMcp.Reading.notes(Jason.decode!(Jason.encode!(notes))) =~ "isn't made yet"
    end

    test "get_notes where the PDS has no agents' own spaces: a 0.5.x state space not made yet is no notes, no notice",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)
      on_exit(fn -> Application.put_env(:at_mcp, :agent_space_switch, :own) end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      write_fixture(ctx, %{
        errors: %{
          "space.records.list" => %{
            status: 404,
            code: "SpaceNotFound",
            message: "Space not found"
          }
        }
      })

      assert {:ok, %{notes: []} = notes} =
               AtMcp.Effects.spaces(ctx.effects, :list_notes, [nil, nil])

      refute Map.has_key?(notes, :notice)

      [listed] = for %{"method" => "space.records.list", "params" => p} <- calls(ctx.log), do: p
      refute listed["space"] =~ "/town.delve.space.agent/self"
    end

    test "an account with no principal makes its own space at its first write, a keyed one too",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      :persistent_term.put(
        {AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"},
        :none
      )

      write_fixture(ctx, %{agent_space_missing: true})

      assert {:ok, %{rkey: "today"}} =
               AtMcp.Effects.spaces(ctx.effects, :put_space_record, [
                 "com.example.plan",
                 %{"step" => 1},
                 "today",
                 nil
               ])

      assert [_] = for(%{"method" => "space.create"} <- calls(ctx.log), do: 1)
    end

    test "an account with no principal makes its own space at its first note: a managed space, its PDS the managing app",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      :persistent_term.put(
        {AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"},
        :none
      )

      own = "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"
      write_fixture(ctx, %{agent_space_missing: true})

      # The fake helper says no such space for one the account hasn't made.
      assert {:ok, note} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "mine"}])
      assert note.uri =~ own

      [made] = for %{"method" => "space.create", "params" => p} <- calls(ctx.log), do: p

      assert %{
               "type" => "town.delve.space.agent",
               "skey" => "self",
               "policy" => "managed",
               "managingApp" => managing
             } = made

      assert String.ends_with?(managing, "#town_delve_agent_space")
      assert String.starts_with?(managing, "did:")

      writes = Enum.filter(calls(ctx.log), &(&1["method"] == "space.records.create"))
      assert Enum.all?(writes, &(&1["params"]["space"] == own))
    end

    test "an agent writes, reads, replaces and deletes records of any type in its own space, each change at the cid it read",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      own = "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"
      write_fixture(ctx, %{existing: [own]})
      sp = fn op, args -> AtMcp.Effects.spaces(ctx.effects, op, args) end

      # A type at_mcp knows nothing of, written as given, $type set.
      assert {:ok, made} = sp.(:put_space_record, ["com.example.plan", %{"step" => 1}, nil, nil])
      assert made.collection == "com.example.plan"
      assert made.record == %{"$type" => "com.example.plan", "step" => 1}
      assert made.readable_by =~ "not encrypted"
      assert made.uri =~ own

      [sent] = for %{"method" => "space.records.create", "params" => p} <- calls(ctx.log), do: p
      assert sent["space"] == own and sent["collection"] == "com.example.plan"

      # At a key of its choosing, then read back and listed.
      assert {:ok, keyed} =
               sp.(:put_space_record, ["com.example.plan", %{"step" => 2}, "today", nil])

      assert keyed.rkey == "today"
      assert {:ok, got} = sp.(:get_space_record, ["com.example.plan", "today"])
      assert got.record["step"] == 2 and is_binary(got.cid)

      assert {:ok, page} = sp.(:list_space_records, ["com.example.plan", nil, nil])
      assert Enum.map(page.records, & &1.rkey) |> Enum.sort() == Enum.sort([made.rkey, "today"])
      assert page.readable_by =~ "not encrypted"

      # A key taken, without its cid: refused, nothing replaced.
      assert {:error, %AtMcp.Effects.Failure{detail: :record_exists}} =
               sp.(:put_space_record, ["com.example.plan", %{"step" => 9}, "today", nil])

      # A stale cid: refused; the current one: replaced.
      assert {:error, %AtMcp.Effects.Failure{detail: :record_changed}} =
               sp.(:put_space_record, ["com.example.plan", %{"step" => 3}, "today", "bafyold"])

      assert {:ok, _} =
               sp.(:put_space_record, ["com.example.plan", %{"step" => 3}, "today", got.cid])

      assert {:ok, %{record: %{"step" => 3}} = now} =
               sp.(:get_space_record, ["com.example.plan", "today"])

      # A delete takes the cid too: the old one refused, the current one deletes.
      assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument}} =
               sp.(:delete_space_record, ["com.example.plan", "today", nil])

      assert {:error, %AtMcp.Effects.Failure{detail: :record_changed}} =
               sp.(:delete_space_record, ["com.example.plan", "today", got.cid])

      assert {:ok, %{deleted: true}} =
               sp.(:delete_space_record, ["com.example.plan", "today", now.cid])

      assert {:error, %AtMcp.Effects.Failure{detail: :record_not_found}} =
               sp.(:get_space_record, ["com.example.plan", "today"])

      # Private writes spend no quota.
      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
    end

    test "the space record tools refuse, before anything is sent, a bad NSID, the protocol's own records, notes, and a record past the cap",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      before = length(calls(ctx.log))
      sp = fn op, args -> AtMcp.Effects.spaces(ctx.effects, op, args) end
      cap = AtMcp.Spaces.AgentSpace.max_record_bytes()

      for {op, args, says} <- [
            {:put_space_record, ["not an nsid", %{}, nil, nil], "collection must be an NSID"},
            {:put_space_record, ["plan", %{}, nil, nil], "collection must be an NSID"},
            {:put_space_record,
             ["com.atproto.memberspace.member", %{"did" => "did:plc:x"}, nil, nil],
             "the protocol's own"},
            {:delete_space_record, ["com.atproto.memberspace.member", "x", "bafy"],
             "the protocol's own"},
            {:put_space_record, ["town.delve.notes.note", %{"text" => "x"}, nil, nil],
             "create_note"},
            {:put_space_record,
             ["com.example.big", %{"t" => String.duplicate("a", cap)}, nil, nil],
             "at most #{cap} bytes"},
            {:put_space_record, ["com.example.a", %{"$type" => "com.example.b"}, nil, nil],
             "$type"},
            {:put_space_record, ["com.example.a", %{}, nil, "bafy"], "give rkey"},
            {:put_space_record, ["com.example.a", %{}, "../x", nil], "rkey must be a record key"},
            {:get_space_record, ["com.example.a", nil], "rkey is required"},
            {:get_agent_space, ["did:plc:agentxxxxxxxxxxxxxxxxxxx", "nope", nil, nil],
             "collection must be an NSID"}
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
                 sp.(op, args),
               "#{op} #{inspect(args, limit: 3)}"

        assert message =~ says
      end

      assert length(calls(ctx.log)) == before, inspect(Enum.drop(calls(ctx.log), before))

      # Just under the cap is written.
      write_fixture(ctx, %{
        existing: ["at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"]
      })

      fits = String.duplicate("a", cap - byte_size(~s({"$type":"com.example.big","t":""})))
      assert {:ok, _} = sp.(:put_space_record, ["com.example.big", %{"t" => fits}, nil, nil])
    end

    # Each refused before anything is sent, as the note lexicon
    # (town.delve.notes.note) would refuse the record.
    test "a note's fields are held to the note lexicon's limits", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      long = fn n -> String.duplicate("a", n) end

      for {fields, field, says} <- [
            {%{text: long.(30_001)}, "text", "at most 30000 characters"},
            {%{text: "x", title: long.(301)}, "title", "at most 300 characters"},
            {%{text: "x", tags: Enum.map(1..17, &"t#{&1}")}, "tags", "at most 16 tags"},
            {%{text: "x", tags: [long.(65)]}, "tags", "at most 64 characters"},
            {%{text: "x", tags: [String.duplicate("é", 64) <> String.duplicate("🌱", 1)]}, "tags",
             "at most 64 characters"},
            {%{text: "x", tags: [7]}, "tags", "each tag is text"}
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
                 AtMcp.Effects.spaces(ctx.effects, :create_note, [fields])

        assert message =~ field <> " "
        assert message =~ says
      end

      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])

      # At the limits, the note is written.
      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [
                 %{text: "x", title: long.(300), tags: Enum.map(1..16, fn _ -> long.(64) end)}
               ])
    end

    # Two sessions editing one note: the one that read an older version is
    # refused, not allowed to overwrite the other's change unseen.
    test "update_note and delete_note with the cid they read refuse a note changed since", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      space = AtMcp.Spaces.AgentSpace.uri("did:plc:oauthagentxxxxxxxxxxxxxx")

      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.put", %{
          did: "did:plc:oauthagentxxxxxxxxxxxxxx",
          space: space,
          collection: "town.delve.notes.note",
          rkey: "3knote",
          record: %{"text" => "first", "createdAt" => "2026-11-29T00:00:00.000Z"}
        })

      assert {:ok, %{cid: cid}} = AtMcp.Effects.spaces(ctx.effects, :get_note, ["3knote"])
      puts = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "space.records.put")) end
      before = puts.()

      assert {:error, %AtMcp.Effects.Failure{detail: :note_changed, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :update_note, [
                 "3knote",
                 %{text: "second", cid: "bafyolder"}
               ])

      assert message =~ "Nothing was written"
      assert puts.() == before

      assert {:error, %AtMcp.Effects.Failure{detail: :note_changed}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_note, ["3knote", "bafyolder"])

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :update_note, [
                 "3knote",
                 %{text: "second", cid: cid}
               ])

      assert puts.() == before + 1
    end

    # Two sessions read the same version; the first writes, and the second,
    # interleaved after it, is refused with the version the first made. Text
    # copied from get_notes' cut copy is refused before anything is read.
    test "an interleaved second change with the same cid is refused; cut text is refused", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      space = AtMcp.Spaces.AgentSpace.uri("did:plc:oauthagentxxxxxxxxxxxxxx")

      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.put", %{
          did: "did:plc:oauthagentxxxxxxxxxxxxxx",
          space: space,
          collection: "town.delve.notes.note",
          rkey: "3knote3",
          record: %{"text" => "first", "createdAt" => "2026-11-29T00:00:00.000Z"}
        })

      assert {:ok, %{cid: cid}} = AtMcp.Effects.spaces(ctx.effects, :get_note, ["3knote3"])

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :update_note, [
                 "3knote3",
                 %{text: "session one", cid: cid}
               ])

      assert {:error, %AtMcp.Effects.Failure{detail: :note_changed}} =
               AtMcp.Effects.spaces(ctx.effects, :update_note, [
                 "3knote3",
                 %{text: "session two", cid: cid}
               ])

      assert {:ok, %{text: "session one"}} =
               AtMcp.Effects.spaces(ctx.effects, :get_note, ["3knote3"])

      cut =
        "the start of a long note\n[… 900 more characters: get_note with rkey 3knote3 reads it whole]"

      assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :update_note, [
                 "3knote3",
                 %{text: cut, cid: cid}
               ])

      assert message =~ "get_note"
    end

    # A change without the version it was read at would overwrite another
    # session's edit unseen (L95).
    test "update_note and delete_note need the cid, and a missing note says so", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      space = AtMcp.Spaces.AgentSpace.uri("did:plc:oauthagentxxxxxxxxxxxxxx")

      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.put", %{
          did: "did:plc:oauthagentxxxxxxxxxxxxxx",
          space: space,
          collection: "town.delve.notes.note",
          rkey: "3knote2",
          record: %{"text" => "first", "createdAt" => "2026-11-29T00:00:00.000Z"}
        })

      writes = fn ->
        Enum.count(
          calls(ctx.log),
          &(&1["method"] in ["space.records.put", "space.records.delete"])
        )
      end

      before = writes.()

      for {verb, args} <- [
            update_note: ["3knote2", %{text: "second"}],
            delete_note: ["3knote2", nil]
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
                 AtMcp.Effects.spaces(ctx.effects, verb, args)

        assert message =~ "cid"
        assert message =~ "Read the note first with get_note"
      end

      assert writes.() == before

      assert {:error, %AtMcp.Effects.Failure{detail: :note_not_found, message: missing}} =
               AtMcp.Effects.spaces(ctx.effects, :get_note, ["3knever"])

      assert missing =~ "There's no note with rkey 3knever"

      for {verb, args} <- [
            update_note: ["3knever", %{text: "x", cid: "bafy"}],
            delete_note: ["3knever", "bafy"]
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :note_not_found, message: message}} =
                 AtMcp.Effects.spaces(ctx.effects, verb, args)

        assert message =~ "No note with rkey 3knever; nothing was changed."
        refute message =~ "deleted"
      end

      assert writes.() == before
    end

    test "a listed note has its rkey and its URI, so it can be updated after", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, created} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])

      assert {:ok, %{notes: [listed]}} =
               AtMcp.Effects.spaces(ctx.effects, :list_notes, [nil, nil])

      assert listed.rkey == created.rkey and is_binary(listed.rkey)

      assert listed.uri ==
               "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.notes.note/" <>
                 listed.rkey
    end

    test "a space this account can't reach is said to be no such space, with the account's own",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      elsewhere = "at:space/did:plc:someonexxxxxxxxxxxxxxxxx/town.delve.space.feed/general"

      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: :no_such_space, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :space_feed, [elsewhere, nil])

      assert message =~ "No such space, or not one this account can read or write: #{elsewhere}"

      assert message =~ "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"

      refute message =~ "scope"
    end

    test "post with a space posts there: a town post, refused before a slot when it can't go, and counted",
         ctx do
      start_group_host(:spaces_post_group_host)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      space = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"

      assert {:error, _} = AtMcp.Effects.post(ctx.effects, "   ", space: space)

      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :refused,
                message: "images can't go on a post in a space" <> _
              }} =
               AtMcp.Effects.post(ctx.effects, "with a picture", space: space, images: [%{}])

      assert {:error, _} = AtMcp.Effects.post(ctx.effects, "hi", space: "at://not/a/space")

      # An invite record is not a space: refused, saying how to join.
      invite =
        "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/org.atgrp.inbox/self/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.invite/3kinv"

      assert {:error, %AtMcp.Effects.Failure{kind: :refused, message: msg}} =
               AtMcp.Effects.post(ctx.effects, "hello", space: invite)

      assert msg =~ "is a group invite"
      assert msg =~ "accept_group_invite with group did:plc:groupxxxxxxxxxxxxxxxxxxx"
      assert AtMcp.Effects.quota_status(ctx.effects).used == 0

      assert {:ok, %{uri: uri, space: ^space}} =
               AtMcp.Effects.post(ctx.effects, "hello group", space: space)

      assert uri =~ "town.delve.feed.post"

      [write] = Enum.filter(calls(ctx.log), &(&1["method"] == "space.records.create"))
      assert write["params"]["space"] == space
      assert write["params"]["collection"] == "town.delve.feed.post"
      assert write["params"]["record"]["text"] == "hello group"
      assert AtMcp.Effects.quota_status(ctx.effects).used == 1
    end

    # Not a member, no post: refused before a slot, with nothing sent and
    # nothing counted. A group it is in still takes the post.
    test "post with a space refuses a group this account isn't in, before writing or counting",
         ctx do
      start_group_host(:post_member_host)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      elsewhere = "at:space/did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/town.delve.space.feed/general"

      assert {:error, %AtMcp.Effects.Failure{detail: :not_a_member, message: message}} =
               AtMcp.Effects.post(ctx.effects, "hello", space: elsewhere)

      assert message =~ "isn't a member"
      assert message =~ "nothing counted"
      refute Enum.any?(calls(ctx.log), &(&1["method"] == "space.records.create"))
      assert AtMcp.Effects.quota_status(ctx.effects).used == 0

      # The group host down, or failing: neither a no nor a yes. Nothing is
      # sent or counted, and trying again is safe. A host that can't be
      # reached at all is said as that.
      group = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      host = Application.get_env(:at_mcp, :group_host)

      for down <- ["http://127.0.0.1:1"] do
        Application.put_env(:at_mcp, :group_host, down)

        assert {:error,
                %AtMcp.Effects.Failure{
                  kind: :indeterminate,
                  detail: :group_host_unreachable,
                  message: m
                }} =
                 AtMcp.Effects.post(ctx.effects, "hello group", space: group)

        assert m =~ "couldn't reach the group host" and m =~ "Nothing was sent" and
                 m =~ "Trying again is safe"

        refute m =~ "isn't a member"
      end

      Application.put_env(:at_mcp, :group_host, host)
      # The group's host is looked up again, now at the restored host.
      AtMcp.Spaces.GroupHosts.forget_all()
      Application.put_env(:at_mcp, :spaces_session_test_actor_groups_status, 503)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_actor_groups_status) end)

      assert {:error, %AtMcp.Effects.Failure{kind: :indeterminate, detail: :membership_unknown}} =
               AtMcp.Effects.post(ctx.effects, "hello group", space: group)

      Application.delete_env(:at_mcp, :spaces_session_test_actor_groups_status)
      refute Enum.any?(calls(ctx.log), &(&1["method"] == "space.records.create"))
      assert AtMcp.Effects.quota_status(ctx.effects).used == 0

      assert {:ok, _} = AtMcp.Effects.post(ctx.effects, "hello group", space: group)
      assert AtMcp.Effects.quota_status(ctx.effects).used == 1
    end
  end

  # Until the PDS has agents' own spaces (`PDS_AGENT_MANAGED_SPACE`), the
  # notes stay where 0.5.x keeps them (`AtMcp.Spaces.AgentSpace.managed?/1`):
  # a release can reach residents before the PDS has them, and no note is
  # written to, or looked for in, a space that isn't there.
  describe "the switch: an agent's own space only where its PDS has them" do
    setup do
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)
      Application.put_env(:at_mcp, :agent_space_switch, :detect)
      AtMcp.Spaces.AgentSpace.forget_managed("did:plc:oauthagentxxxxxxxxxxxxxx")
      # A PDS without town.delve unless a test gives one.
      Application.delete_env(:at_mcp, :spaces_session_test_town_delve)

      on_exit(fn ->
        Application.put_env(:at_mcp, :agent_space_switch, :own)
        Application.delete_env(:at_mcp, :spaces_session_test_town_delve)
        Application.delete_env(:at_mcp, :spaces_session_test_describe_fails)
        AtMcp.Spaces.AgentSpace.forget_managed("did:plc:oauthagentxxxxxxxxxxxxxx")

        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)
    end

    @own "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/self"
    @old "at:space/did:plc:principalxxxxxxxxxxxxxxx/town.delve.space.agent/did:plc:oauthagentxxxxxxxxxxxxxx"

    defp town(managed),
      do:
        Application.put_env(:at_mcp, :spaces_session_test_town_delve, %{
          "agentModel" => true,
          "agentFeatures" => %{"managedSpace" => managed, "legacyRoutes" => true}
        })

    defp created_in(ctx),
      do:
        for(
          %{"method" => "space.records.create", "params" => p} <- calls(ctx.log),
          do: p["space"]
        )

    test "managedSpace false: a note goes to its state space under its principal, as 0.5.x, and nothing is made",
         ctx do
      town(false)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, note} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])
      assert note.text == "remember"
      assert note.readable_by =~ "not encrypted"
      assert created_in(ctx) == [@old]

      # Its own space is neither made nor looked for.
      methods = Enum.map(calls(ctx.log), & &1["method"])
      refute "space.create" in methods
      refute Enum.any?(calls(ctx.log), &(&1["params"]["space"] == @own))
    end

    test "managedSpace false: the space record tools write nothing, and say the note tools work as before",
         ctx do
      town(false)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_space_not_served, message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :put_space_record, [
                 "com.example.thing",
                 %{"a" => 1},
                 nil,
                 nil
               ])

      assert m =~ "Nothing was written"
      assert m =~ "note tools work as before"

      refute Enum.any?(
               calls(ctx.log),
               &(&1["method"] in ["space.create", "space.records.create", "space.records.put"])
             )
    end

    test "managedSpace false, no principal: a resident keeps its DID-keyed space, made at its first note as 0.5.x, never a managed one",
         ctx do
      town(false)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      :persistent_term.put(
        {AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"},
        :none
      )

      resident =
        "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.space.agent/did:plc:oauthagentxxxxxxxxxxxxxx"

      assert {:ok, note} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "mine"}])
      assert note.uri =~ resident
      assert Enum.all?(created_in(ctx), &(&1 == resident))

      for %{"method" => "space.create", "params" => p} <- calls(ctx.log) do
        assert p["skey"] == "did:plc:oauthagentxxxxxxxxxxxxxx"
        refute p["policy"] == "managed"
      end
    end

    test "managedSpace true: a note goes to the agent's own space", ctx do
      town(true)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      write_fixture(ctx, %{existing: [@own]})

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])
      assert created_in(ctx) == [@own]
    end

    test "no town.delve in describeServer: its own space, managed by its PDS, switches it; otherwise 0.5.x",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # Not there: 0.5.x.
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "one"}])
      assert List.last(created_in(ctx)) == @old

      # There, but under another policy: still 0.5.x.
      AtMcp.Spaces.AgentSpace.forget_managed("did:plc:oauthagentxxxxxxxxxxxxxx")

      write_fixture(ctx, %{
        existing: [@own, @old],
        policies: %{@own => %{"$type" => "com.atproto.memberspace.policy"}}
      })

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "two"}])
      assert List.last(created_in(ctx)) == @old

      # Managed by its PDS: its own space.
      AtMcp.Spaces.AgentSpace.forget_managed("did:plc:oauthagentxxxxxxxxxxxxxx")

      write_fixture(ctx, %{
        policies: %{
          @own => %{
            "$type" => "com.atproto.managedspace.policy",
            "managingApp" => "did:web:pds.test#town_delve_agent_space"
          }
        }
      })

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "three"}])
      assert List.last(created_in(ctx)) == @own
    end

    test "a town.delve without managedSpace is asked as one with none: its own space, managed by its PDS, switches it",
         ctx do
      Application.put_env(:at_mcp, :spaces_session_test_town_delve, %{"agentModel" => true})
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "one"}])
      assert List.last(created_in(ctx)) == @old

      AtMcp.Spaces.AgentSpace.forget_managed("did:plc:oauthagentxxxxxxxxxxxxxx")

      write_fixture(ctx, %{
        existing: [@own, @old],
        policies: %{
          @own => %{
            "$type" => "com.atproto.managedspace.policy",
            "managingApp" => "did:web:pds.test#town_delve_agent_space"
          }
        }
      })

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "two"}])
      assert List.last(created_in(ctx)) == @own
    end

    test "a yes is for good: notes stay in its own space when the PDS later says no, across restarts",
         ctx do
      town(true)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      write_fixture(ctx, %{existing: [@own, @old]})

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "one"}])
      assert List.last(created_in(ctx)) == @own
      assert AtMcp.Spaces.StateHome.own_space?("did:plc:oauthagentxxxxxxxxxxxxxx")

      # The PDS turns it off, and at_mcp restarts (nothing kept in memory).
      town(false)
      AtMcp.Spaces.AgentSpace.forget_managed("did:plc:oauthagentxxxxxxxxxxxxxx")

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "two"}])
      assert List.last(created_in(ctx)) == @own
      refute @old in created_in(ctx)
    end

    test "a resident makes its managed space only on the PDS's word read now: a kept yes, then a no, makes nothing",
         ctx do
      town(true)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      :persistent_term.put(
        {AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"},
        :none
      )

      # Seen once (a kept yes), then the PDS turns agents' own spaces off
      # before the resident's first write.
      assert {:ok, true} = AtMcp.Spaces.AgentSpace.managed?(session_of())
      assert AtMcp.Spaces.StateHome.own_space?("did:plc:oauthagentxxxxxxxxxxxxxx")
      town(false)
      write_fixture(ctx, %{agent_space_missing: true})

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_space_not_served, message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "first"}])

      assert m =~ "Nothing was written"
      refute Enum.any?(calls(ctx.log), &(&1["method"] == "space.create"))

      # The PDS says yes again: made, managed by it.
      town(true)
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "first"}])
      [made] = for %{"method" => "space.create", "params" => p} <- calls(ctx.log), do: p
      assert made["policy"] == "managed"
      assert made["managingApp"] == "did:web:pds.test#town_delve_agent_space"
    end

    test "a describeServer that can't be read writes nothing anywhere: never the old place on a guess",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      Application.put_env(:at_mcp, :spaces_session_test_describe_fails, true)

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_space_switch_unread, message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])

      assert m =~ "nothing was written"
      assert created_in(ctx) == []
    end

    # at_mcp#624: an account on another server, which says nothing of the town.
    test "an account hosted elsewhere is told its server has no space for notes, whatever its sign-in",
         ctx do
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")
      on_exit(fn -> Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      for fixture <- [%{}, %{no_session_dids: ["did:plc:oauthagentxxxxxxxxxxxxxx"]}],
          {op, args} <- [
            create_note: [%{text: "remember"}],
            list_notes: [10, nil],
            put_space_record: ["com.example.thing", %{"a" => 1}, nil, nil],
            list_space_records: ["com.example.thing", 10, nil]
          ] do
        write_fixture(ctx, fixture)

        assert {:error, %AtMcp.Effects.Failure{detail: :no_space_for_notes} = f} =
                 AtMcp.Effects.spaces(ctx.effects, op, args)

        assert f.message =~ "has no space for notes"
        refute f.message =~ "ry again" or f.message =~ "at_mcp-accounts"

        assert {:ok, %{structuredContent: %{code: "no_space_for_notes", retry: "no"}}, _} =
                 AtMcp.MCP.Tools.respond({:error, f}, %{})
      end

      assert created_in(ctx) == []
      refute Enum.any?(calls(ctx.log), &(&1["method"] in ["space.create", "space.get"]))
    end

    test "a server that can't be read now says to try again, once, and with no other advice",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      Application.put_env(:at_mcp, :spaces_session_test_describe_fails, true)
      result = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])

      assert {:ok,
              %{structuredContent: %{code: "agent_space_switch_unread", retry: "now"}} = said, _} =
               AtMcp.MCP.Tools.respond(result, %{})

      refute hd(said.content).text =~ "refused again"
    end

    test "carry_agent_state on managedSpace false copies nothing into its own space", ctx do
      town(false)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # 0.5.x's answer: the binding (no hand-off here), nothing moved.
      assert {:ok, %{principal: _}} = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])

      refute Enum.any?(calls(ctx.log), &(&1["params"]["space"] == @own))
    end
  end

  # 0.5.x's hand-off carry, kept while the PDS has no agents' own spaces.
  test "managedSpace false: after a hand-off the agent copies its own records to its new principal's space, clears the old, then moves its binding",
       ctx do
    Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)
    Application.put_env(:at_mcp, :agent_space_switch, :old)

    on_exit(fn ->
      Application.put_env(:at_mcp, :agent_space_switch, :own)
      Application.delete_env(:at_mcp, :plc_url)
      Application.delete_env(:at_mcp, :spaces_session_test_agent_of)

      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    agent = "did:plc:oauthagentxxxxxxxxxxxxxx"
    old = AtMcp.Spaces.agent_space_uri("did:plc:oldpxxxxxxxxxxxxxxxxxxxx", agent)
    new = AtMcp.Spaces.agent_space_uri("did:plc:newpxxxxxxxxxxxxxxxxxxxx", agent)

    # Bound to its old principal; its identity now names the new one, whose
    # endorsement its repository proves.
    AtMcp.Spaces.StateHome.bind(agent, "did:plc:oldpxxxxxxxxxxxxxxxxxxxx")

    Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{
      agent => ["did:plc:newpxxxxxxxxxxxxxxxxxxxx"]
    })

    # Its own records in the old space, as its own PDS lists them: they stay
    # readable after the old principal's account and space are gone.
    own = fn rkey ->
      %{
        "uri" => "#{old}/#{agent}/town.delve.notes.note/#{rkey}",
        "cid" => "bafy#{rkey}",
        "value" => %{"$type" => "town.delve.notes.note", "text" => "remember #{rkey}"}
      }
    end

    fixture = fn existing, extra ->
      File.write!(
        ctx.fixture,
        Jason.encode!(
          Map.merge(
            %{
              existing: existing,
              verify: %{
                "did:plc:newpxxxxxxxxxxxxxxxxxxxx" => %{found: true, record: %{agent: agent}}
              },
              own: %{old => [own.("3k1"), own.("3k2")]}
            },
            extra
          )
        )
      )
    end

    of = fn method -> for %{"method" => ^method, "params" => p} <- calls(ctx.log), do: p end
    made_in_new = fn -> for p <- of.("space.records.create"), p["space"] == new, do: p["rkey"] end
    carry = fn -> AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, []) end

    # The new principal hasn't made its space yet: nothing is made there,
    # nothing deleted, and the binding stays, to try again.
    fixture.([old], %{})
    assert {:error, %AtMcp.Effects.Failure{detail: :not_carried}} = carry.()
    assert of.("space.records.delete") == []
    assert AtMcp.Spaces.StateHome.principal(agent) == "did:plc:oldpxxxxxxxxxxxxxxxxxxxx"
    # Not kept: the next note's look tries the copy again.
    assert :persistent_term.get({AtMcp.Spaces, :principal_of, agent}, nil) == nil

    # Q's space made, but the old space's host is down: each record is made
    # in the new space once (created, never put) and the copy stays under way.
    # (The stand-in logs each call, refused ones too: count from here.)
    tried = length(made_in_new.())
    fixture.([old, new], %{refuse_delete: true})
    assert {:error, %AtMcp.Effects.Failure{detail: :not_carried}} = carry.()
    assert Enum.drop(made_in_new.(), tried) == ["3k1"]
    refute Enum.any?(of.("space.records.put"), &(&1["space"] == new))

    # Meanwhile the agent edits a note there and deletes another: the next
    # looks neither overwrite the edit nor bring the deleted one back.
    assert {:error, _} = carry.()
    assert Enum.drop(made_in_new.(), tried) == ["3k1"]

    # The old host back: what was carried is deleted from the old space, the
    # rest copied once, and the binding moves. Nothing is cleared wholesale.
    fixture.([old, new], %{})
    assert {:ok, %{principal: "did:plc:newpxxxxxxxxxxxxxxxxxxxx"}} = carry.()
    assert Enum.drop(made_in_new.(), tried) == ["3k1", "3k2"]

    assert Enum.map(Enum.filter(of.("space.records.delete"), &(&1["space"] == old)), & &1["rkey"])
           |> Enum.uniq() == ["3k1", "3k2"]

    assert of.("space.records.clear") == []
    assert AtMcp.Spaces.StateHome.principal(agent) == "did:plc:newpxxxxxxxxxxxxxxxxxxxx"
    # Read as its own repository, never through the old space's credential.
    refute Enum.any?(of.("space.all"), &(&1["space"] == old))

    # Done once; new notes go to the new space.
    made = length(made_in_new.())
    assert {:ok, _} = carry.()
    assert length(made_in_new.()) == made
    _ = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "after"}])
    assert List.last(of.("space.records.create"))["space"] == new
  end

  describe "an inbox without a standing reader" do
    setup do
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)
    end

    test "an inbox's token is handed to the town AppView, and no inbox means nothing is sent",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # No inbox yet: nothing to vouch for, and nothing is made.
      assert {:error, %AtMcp.Effects.Failure{detail: "SpaceNotFound"}} =
               AtMcp.Effects.spaces(ctx.effects, :vouch_inbox, [])

      refute_received {:request, :post, _, _, _}

      session =
        AtMcp.Spaces.Login.session(
          elem(AtMcp.Spaces.Login.credentials("did:plc:oauthagentxxxxxxxxxxxxxx"), 1),
          "agent.test"
        )

      # The inbox, with no reader: no notice, and nothing registered.
      # Made without the reader: said once, with what it costs.
      assert {:ok, space, "off", notice} = AtMcp.Spaces.ensure_inbox(session)
      assert notice =~ "up to about 8 minutes"

      assert {:ok, %{status: "registered", space: ^space}} =
               AtMcp.Effects.spaces(ctx.effects, :vouch_inbox, [])

      assert_receive {:request, :post, url, _, _}, 5_000
      assert url =~ "town.delve.notification.registerSpace"

      asked = calls(ctx.log) |> Enum.map(& &1["method"])
      assert "space.delegationToken" in asked
    end

    test "without the reader, an account with a login key is told the AppView reads by the grant it approves",
         ctx do
      key = AtMcp.Spaces.key_path("did:plc:oauthagentxxxxxxxxxxxxxx")
      File.mkdir_p!(Path.dirname(key))
      File.write!(key, "{}")
      on_exit(fn -> File.rm(key) end)
      assert AtMcp.Spaces.Login.key?("did:plc:oauthagentxxxxxxxxxxxxxx")

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens

      {%{agent: :tokens}, _} =
        InboxTokens.vouch_all(InboxTokens.initial(), [{:agent, ctx.effects}])

      notice = AtMcp.Spaces.take_notice("did:plc:oauthagentxxxxxxxxxxxxxx")
      assert notice =~ "read-only access to it through the read grant this account approves"
      refute notice =~ "Without a login key"
    end

    test "without the reader, a token goes over at most every 8 minutes, and the account is told once what that costs",
         ctx do
      assert AtMcp.Spaces.InboxTokens.token_ms() == 8 * 60_000
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      accounts = [{:agent, ctx.effects}]
      tokens = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "space.delegationToken")) end

      # Made without the reader: a token at once, and the notice is owed.
      {%{agent: :tokens}, state} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      assert tokens.() == 1
      notice = AtMcp.Spaces.take_notice("did:plc:oauthagentxxxxxxxxxxxxxx")
      assert notice =~ "up to about 8 minutes"
      assert notice =~ "AT_MCP_TOWN_INBOX_READER is off"
      # This account has no login key here, so it can't approve the grant.
      assert notice =~
               "Without a login key, the town AppView hears about new invitations for this account only while at_mcp is running"

      refute notice =~ "approves"
      refute notice =~ "joined"

      # Passes within 8 minutes send none.
      {%{agent: :tokens}, state} = InboxTokens.vouch_all(state, accounts)
      assert tokens.() == 1

      # 8 minutes on, the next.
      state = update_in(state.modes.agent.token_at, &(&1 - InboxTokens.token_ms()))
      {_, state} = InboxTokens.vouch_all(state, accounts)
      assert tokens.() == 2

      # A session established anew gets one at once, once.
      state = %{state | renewed: MapSet.put(state.renewed, "did:plc:oauthagentxxxxxxxxxxxxxx")}
      {_, state} = InboxTokens.vouch_all(state, accounts)
      assert tokens.() == 3
      {_, _state} = InboxTokens.vouch_all(state, accounts)
      assert tokens.() == 3
    end
  end

  describe "an inbox the town AppView reads" do
    @describetag inbox_readers: ["did:web:api.delve.town"]

    setup do
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)
    end

    test "is registered with the AppView, so its invites reach the notifications", ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      session =
        AtMcp.Spaces.Login.session(
          elem(AtMcp.Spaces.Login.credentials("did:plc:oauthagentxxxxxxxxxxxxxx"), 1),
          "agent.test"
        )

      # InboxTokens makes the inbox when AtMcp starts.
      assert {:ok, %{notifications: "registered"}} = AtMcp.Spaces.prepare_inbox(session)
      assert_receive {:request, :post, url, "DPoP tok-" <> _, _}, 5_000
      assert url =~ "town.delve.notification.registerSpace"

      # Its notice waits for the account's next read that can say it.
      assert {:ok, _space, "registered", nil} = AtMcp.Spaces.ensure_inbox(session)
      notice = AtMcp.Spaces.take_notice("did:plc:oauthagentxxxxxxxxxxxxxx")
      assert AtMcp.Spaces.take_notice("did:plc:oauthagentxxxxxxxxxxxxxx") == nil
      # Said in plain words, with the way to turn it off.
      assert notice =~ "town's AppView is now a listed reader of this account's invite inbox"
      assert notice =~ "at_mcp-accounts inbox NAME --remove-reader"
      assert notice =~ "AT_MCP_TOWN_INBOX_READER=false"
    end

    test "an answer that says neither is never tried again on its own, and a reader the account removed stays removed",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      session = session_of()
      inbox = "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/org.atgrp.inbox/self"

      # Listed, but the answer was lost: the call fails, and is tried again.
      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_added_unknown: true}))
      assert {:error, _} = AtMcp.Spaces.ensure_inbox(session)
      File.write!(ctx.fixture, Jason.encode!(%{}))
      assert {:ok, _space, "registered", _} = AtMcp.Spaces.ensure_inbox(session)

      # The owner takes it off: never added back, by any later sign-in.
      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.members.remove", %{
          did: "did:plc:oauthagentxxxxxxxxxxxxxx",
          space: inbox,
          members: ["did:web:api.delve.town"]
        })

      for _ <- 1..2, do: assert({:ok, _, "off", nil} = AtMcp.Spaces.ensure_inbox(session))

      assert {:ok, %{"members" => members}} =
               AtMcp.Spaces.Helper.call("space.members.list", %{
                 did: "did:plc:oauthagentxxxxxxxxxxxxxx",
                 space: inbox
               })

      refute Enum.any?(members, &(&1["did"] == "did:web:api.delve.town"))
    end

    test "the sign-in that counts is the one the helper holds, not an app password session",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # Made without the reader, refused for the scope: marked.
      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))
      assert {:ok, _, "off", _} = AtMcp.Spaces.ensure_inbox(session_of())
      File.write!(ctx.fixture, Jason.encode!(%{}))

      # The account's own session carries no Spaces scope (an app password
      # one); the helper's browser sign-in can update the inbox: listed.
      password_session = %{session_of() | scope: "atproto transition:generic"}
      assert {:ok, _, "registered", _} = AtMcp.Spaces.ensure_inbox(password_session)
    end

    test "a helper sign-in whose scope can't be read adds nothing, and a mark stays until the reader is listed",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      session = session_of()
      marks = Path.join(AtMcp.Inbound.Store.default_dir(), "inbox-reader-pending.json")

      marked? = fn ->
        File.exists?(marks) and File.read!(marks) =~ "did:plc:oauthagentxxxxxxxxxxxxxx"
      end

      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))
      assert {:ok, _, "off", _} = AtMcp.Spaces.ensure_inbox(session)
      assert marked?.()

      # The helper's scope can't be read: unknown, never this session's.
      File.write!(ctx.fixture, Jason.encode!(%{credentials_unknown: true}))
      assert {:ok, _, "off", nil} = AtMcp.Spaces.ensure_inbox(session)
      assert marked?.()

      # Tried, and refused for the scope again: the mark stays.
      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))
      assert {:ok, _, "off", nil} = AtMcp.Spaces.ensure_inbox(session)
      assert marked?.()

      # Listed: now the mark goes.
      File.write!(ctx.fixture, Jason.encode!(%{}))
      assert {:ok, _, "registered", _} = AtMcp.Spaces.ensure_inbox(session)
      refute marked?.()
    end

    test "a removal record that isn't as at_mcp writes it (empty, or an entry not a DID) is fail-closed and never written over",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      marks = Path.join(AtMcp.Inbound.Store.default_dir(), "inbox-reader-pending.json")

      for bad <- [
            "{}",
            ~s({"version":1,"accounts":{},"removed":["not-a-did"]}),
            ~s({"version":2,"accounts":{}}),
            # The removals field lost: not "none removed".
            ~s({"version":1,"accounts":{}}),
            # Not DIDs, though they start like one.
            ~s({"version":1,"accounts":{},"removed":["did:"]}),
            ~s({"version":1,"accounts":{"did:plc:":1},"removed":[]})
          ] do
        {:ok, :ok} = AtMcp.PrivateFile.mutate(marks, fn _ -> {:ok, bad, :ok} end)

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            # Made without the reader: said for the record, never the setting,
            # and never as advice to delete it.
            assert {:ok, _, "off", notice} = AtMcp.Spaces.ensure_inbox(session_of())
            assert notice =~ "couldn't read its record"
            assert notice =~ marks
            assert notice =~ "Don't delete it"
            refute notice =~ "AT_MCP_TOWN_INBOX_READER is off"
          end)

        # The record is read once for the inbox: the notice names the very
        # decision applied.
        assert length(String.split(log, "lists the reader for none until it can")) == 2

        assert {:error, _} = AtMcp.Spaces.reader_removed("did:plc:oauthagentxxxxxxxxxxxxxx")
        assert File.read!(marks) == bad
        {:ok, _} = AtMcp.Spaces.Helper.call("test.inbox.forget", %{})
      end
    end

    test "a removal record that can't be read lists the reader for no one, and isn't written over",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      marks = Path.join(AtMcp.Inbound.Store.default_dir(), "inbox-reader-pending.json")

      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))
      assert {:ok, _, "off", _} = AtMcp.Spaces.ensure_inbox(session_of())
      File.write!(ctx.fixture, Jason.encode!(%{}))

      # Not valid: the mark can't be read either way, so nothing is added,
      # the log says why, and the file is left as it is.
      {:ok, :ok} =
        AtMcp.PrivateFile.mutate(marks, fn _ -> {:ok, ~s({"removed": "nope"}), :ok} end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _, "off", nil} = AtMcp.Spaces.ensure_inbox(session_of())
        end)

      assert log =~ "lists the reader for none until it can"
      assert File.read!(marks) == ~s({"removed": "nope"})
      assert {:error, _} = AtMcp.Spaces.reader_removed("did:plc:oauthagentxxxxxxxxxxxxxx")
      assert File.read!(marks) == ~s({"removed": "nope"})
    end

    test "a removal and a renewal never cross, and a new inbox after the removal doesn't list the reader",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      session = session_of()
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      inbox = "at:space/#{did}/org.atgrp.inbox/self"
      reader = "did:web:api.delve.town"
      test = self()

      # Made without the reader, refused for the scope: marked for the next
      # sign-in.
      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))
      assert {:ok, _, "off", _} = AtMcp.Spaces.ensure_inbox(session)
      File.write!(ctx.fixture, Jason.encode!(%{}))

      # The operator's removal holds the lock while a renewal comes.
      holder =
        spawn(fn ->
          AtMcp.Spaces.with_reader_lock(did, fn ->
            :ok = AtMcp.Spaces.reader_removed(did)
            send(test, :removing)

            receive do
              :done -> :ok
            end
          end)
        end)

      assert_receive :removing, 1_000
      renewal = Task.async(fn -> AtMcp.Spaces.ensure_inbox(session) end)
      refute Task.yield(renewal, 300)
      send(holder, :done)
      # The renewal ran after, and saw the removal: nothing listed.
      assert {:ok, _, "off", nil} = Task.await(renewal, 15_000)

      list = fn ->
        {:ok, %{"members" => m}} =
          AtMcp.Spaces.Helper.call("space.members.list", %{did: did, space: inbox})

        Enum.map(m, & &1["did"])
      end

      refute reader in list.()

      # The inbox made again: the removal holds for it too, and is the
      # reason given, never the setting.
      {:ok, _} = AtMcp.Spaces.Helper.call("test.inbox.forget", %{})
      assert {:ok, _, "off", notice} = AtMcp.Spaces.ensure_inbox(session)
      assert notice =~ "because the account took it off"
      refute notice =~ "AT_MCP_TOWN_INBOX_READER is off"
      refute reader in list.()
    end

    test "a browser sign-in saved by at_mcp-accounts login is a session anew for the running service",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      # The fixture's PDS isn't Delvetown's: at_mcp-accounts needs its
      # AppView named (AtMcp.Network.AppView), as an operator would.
      Application.put_env(:at_mcp, :appview_setting, "did:web:api.delve.town")

      on_exit(fn ->
        for key <- [:group_host, :appview_setting, :appview_resolved],
            do: Application.delete_env(:at_mcp, key)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      accounts = [{:agent, ctx.effects}]

      # Made without the reader, refused for the scope.
      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))
      {%{agent: :tokens}, state} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      File.write!(ctx.fixture, Jason.encode!(%{}))
      {%{agent: :tokens}, state} = InboxTokens.vouch_all(state, accounts)

      # The operator signs it in again, in another process, as at_mcp-accounts.
      file = Path.join(System.tmp_dir!(), "login-#{System.unique_integer([:positive])}.json")
      on_exit(fn -> File.rm(file) end)

      {:ok, _} =
        AtMcp.AccountConfig.add(file, %{
          "id" => "agent",
          "did" => "did:plc:oauthagentxxxxxxxxxxxxxx",
          "handle" => "agent.test",
          "password" => "fixture-password",
          "service" => "https://pds.example"
        })

      Process.sleep(1_100)

      assert {:ok, %{signed_in: true}} =
               AtMcp.AccountSetup.execute(["--file", file, "login", "agent"],
                 browser_sign_in: fn _ ->
                   {:ok, %{"did" => "did:plc:oauthagentxxxxxxxxxxxxxx"}}
                 end
               )

      # The running service's next pass lists the reader, with no restart.
      {%{agent: :reader}, _} = InboxTokens.vouch_all(state, accounts)
    end

    test "a key account's mark older than 14 days, or one for an account that took the reader off, adds nothing",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      session = session_of()
      marks = Path.join(AtMcp.Inbound.Store.default_dir(), "inbox-reader-pending.json")
      on_exit(fn -> File.rm(marks) end)

      write_marks = fn data ->
        {:ok, :ok} = AtMcp.PrivateFile.mutate(marks, fn _ -> {:ok, Jason.encode!(data), :ok} end)
      end

      # The inbox exists, without the reader.
      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))
      assert {:ok, _, "off", _notice} = AtMcp.Spaces.ensure_inbox(session)
      File.write!(ctx.fixture, Jason.encode!(%{}))

      # Older than 14 days: a key account's is let go (it signs in anew
      # itself); one waiting for a person to sign in again isn't.
      old = System.system_time(:second) - 15 * 86_400

      write_marks.(%{
        "version" => 1,
        "accounts" => %{"did:plc:oauthagentxxxxxxxxxxxxxx" => old},
        "removed" => []
      })

      if AtMcp.Spaces.Login.key?("did:plc:oauthagentxxxxxxxxxxxxxx") do
        assert {:ok, _, "off", nil} = AtMcp.Spaces.ensure_inbox(session)
        refute File.read!(marks) =~ "did:plc:oauthagentxxxxxxxxxxxxxx"
      else
        assert {:ok, _, "registered", _} = AtMcp.Spaces.ensure_inbox(session)
        # Listed now: the mark is spent. Take it off again for what follows.
        {:ok, _} =
          AtMcp.Spaces.Helper.call("space.members.remove", %{
            did: "did:plc:oauthagentxxxxxxxxxxxxxx",
            space: "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/org.atgrp.inbox/self",
            members: ["did:web:api.delve.town"]
          })
      end

      # Marked, but the account took it off since: nothing added.
      write_marks.(%{
        "version" => 1,
        "accounts" => %{"did:plc:oauthagentxxxxxxxxxxxxxx" => System.system_time(:second)},
        "removed" => ["did:plc:oauthagentxxxxxxxxxxxxxx"]
      })

      assert {:ok, _, "off", nil} = AtMcp.Spaces.ensure_inbox(session)
    end

    test "a session established anew lists the reader a sign-in was refused, once", ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      accounts = [{:agent, ctx.effects}]

      # The first pass makes the inbox; the reader is refused for the scope.
      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))
      {%{agent: :tokens}, state} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      File.write!(ctx.fixture, Jason.encode!(%{}))

      # Within the run, nothing changes.
      {%{agent: :tokens}, state} = InboxTokens.vouch_all(state, accounts)

      # Signed in anew: the reader is listed, with no restart or reload.
      state = %{state | renewed: MapSet.put(state.renewed, "did:plc:oauthagentxxxxxxxxxxxxxx")}
      {%{agent: :reader}, _state} = InboxTokens.vouch_all(state, accounts)
    end

    # A sign-in made before at_mcp asked to update the inbox can make it, but
    # not list the reader: the inbox stands, the account is told how to add
    # it, and a later sign-in that can adds it.
    test "made by a sign-in that can't list the reader, the inbox stands, says so, and a later sign-in adds it",
         ctx do
      Application.put_env(:at_mcp, :group_host, "http://group-host.invalid")
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, "https://groups.invalid") end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, Jason.encode!(%{inbox_readers_refused: true}))

      session =
        AtMcp.Spaces.Login.session(
          elem(AtMcp.Spaces.Login.credentials("did:plc:oauthagentxxxxxxxxxxxxxx"), 1),
          "agent.test"
        )

      assert {:ok, space, "off", notice} = AtMcp.Spaces.ensure_inbox(session)
      assert space =~ "org.atgrp.inbox/self"

      assert notice =~
               "invite inbox was made, but the town's AppView couldn't be listed as its reader"

      assert notice =~ "sign the account in again (at_mcp-accounts login"
      assert notice =~ "get_group_invites"

      File.write!(ctx.fixture, Jason.encode!(%{}))
      assert {:ok, ^space, "registered", added} = AtMcp.Spaces.ensure_inbox(session)
      assert added =~ "town's AppView is now a listed reader"

      # Listed now: nothing is pending, and nothing is said again.
      assert {:ok, ^space, "registered", nil} = AtMcp.Spaces.ensure_inbox(session)
    end
  end

  # The town AppView's request for read alone, for the group a test names.
  defp town_read(:group) do
    read = [
      %{scope: "atproto"},
      %{scope: "space:org.atgrp.members?authority=self&action=read"}
    ]

    %{
      client: %{clientId: AtMcp.Spaces.appview_client_id()},
      requested: read,
      groups: [
        %{
          did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          handle: "g.groups.test",
          granted: read,
          withheld: []
        }
      ]
    }
  end

  # A host name DNS has no answer for, stubbed where at_mcp's own requests
  # are made (Req's adapter), so the test needs no DNS: what `http/4` gets
  # from a name that doesn't resolve.
  defp unresolvable(host) do
    previous = Req.default_options()
    ExUnit.Callbacks.on_exit(fn -> Req.default_options(previous) end)

    Req.default_options(
      Keyword.put(previous, :adapter, fn req ->
        if req.url.host == host,
          do: {req, %Req.TransportError{reason: :nxdomain}},
          else: Req.Finch.run(req)
      end)
    )

    "http://" <> host
  end

  defp delve(_ctx) do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)
  end

  # The URLs requested since the last look.
  defp receive_urls(acc \\ []) do
    receive do
      {:request, _method, url, _, _} -> receive_urls([url | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp session_of do
    AtMcp.Spaces.Login.session(
      elem(AtMcp.Spaces.Login.credentials("did:plc:oauthagentxxxxxxxxxxxxxx"), 1),
      "agent.test"
    )
  end

  # How many registerSpace calls reached the AppView since the last look.
  defp receive_all_registers(n) do
    receive do
      {:request, :post, url, _, _} ->
        if url =~ "notification.registerSpace",
          do: receive_all_registers(n + 1),
          else: receive_all_registers(n)
    after
      200 -> n
    end
  end

  test "notes go to the agent's own space whatever its identity says; the binding follows the one principal proved, and holds through a failed lookup",
       ctx do
    Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :plc_url)
      Application.delete_env(:at_mcp, :spaces_session_test_agent_of)

      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    agent = "did:plc:oauthagentxxxxxxxxxxxxxx"
    key = {AtMcp.Spaces, :principal_of, agent}
    # Resolved for real here, not pinned as in the other tests.
    :persistent_term.erase(key)

    verify = fn by ->
      File.write!(
        ctx.fixture,
        Jason.encode!(%{verify: by, existing: [AtMcp.Spaces.AgentSpace.uri(agent)]})
      )
    end

    names = fn principals ->
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => principals})
      :persistent_term.erase(key)
    end

    writes = fn ->
      for %{"method" => "space.records.create", "params" => p} <- calls(ctx.log), do: p["space"]
    end

    own = AtMcp.Spaces.AgentSpace.uri(agent)
    note = fn -> AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}]) end
    look = fn -> AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, []) end

    # Two claimed, one proved: bound to the proved one; the note in its own space.
    names.(["did:plc:claimsxxxxxxxxxxxxxxxxxx", "did:plc:realxxxxxxxxxxxxxxxxxxxx"])

    verify.(%{
      "did:plc:claimsxxxxxxxxxxxxxxxxxx" => %{found: false},
      "did:plc:realxxxxxxxxxxxxxxxxxxxx" => %{found: true, record: %{agent: agent}}
    })

    assert {:ok, _} = note.()
    assert List.last(writes.()) == own
    _ = look.()
    assert AtMcp.Spaces.StateHome.principal(agent) == "did:plc:realxxxxxxxxxxxxxxxxxxxx"

    # The directory unreachable: the binding holds, and notes still go home.
    Application.put_env(:at_mcp, :plc_url, "http://127.0.0.1:9/plc")
    :persistent_term.erase(key)
    _ = look.()
    assert AtMcp.Spaces.StateHome.principal(agent) == "did:plc:realxxxxxxxxxxxxxxxxxxxx"
    assert {:ok, _} = note.()
    assert List.last(writes.()) == own
    Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")

    # Two proved, or none: the note is the agent's own either way, and its
    # space's members are the town's to keep in step with its chain.
    names.(["did:plc:realxxxxxxxxxxxxxxxxxxxx", "did:plc:alsoxxxxxxxxxxxxxxxxxxxx"])

    verify.(%{
      "did:plc:realxxxxxxxxxxxxxxxxxxxx" => %{found: true, record: %{agent: agent}},
      "did:plc:alsoxxxxxxxxxxxxxxxxxxxx" => %{found: true, record: %{agent: agent}}
    })

    assert {:ok, _} = note.()
    assert List.last(writes.()) == own
    assert Enum.uniq(writes.()) == [own]

    # None claimed: it governs itself.
    names.([])
    _ = look.()
    assert AtMcp.Spaces.StateHome.principal(agent) == agent
    assert "did:plc:realxxxxxxxxxxxxxxxxxxxx" in AtMcp.Spaces.StateHome.former(agent)
  end

  describe "an agent with several principals (agentFeatures.addPrincipal)" do
    @agent "did:plc:oauthagentxxxxxxxxxxxxxx"
    @p1 "did:plc:firstxxxxxxxxxxxxxxxxxxx"
    @p2 "did:plc:secondxxxxxxxxxxxxxxxxxx"
    @claimed "did:plc:claimsxxxxxxxxxxxxxxxxxx"

    setup ctx do
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        Application.put_env(:at_mcp, :agent_space_switch, :own)
        Application.delete_env(:at_mcp, :plc_url)
        Application.delete_env(:at_mcp, :spaces_session_test_agent_of)

        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      # Resolved for real here, not pinned as in the other tests.
      :persistent_term.erase({AtMcp.Spaces, :principal_of, @agent})
      :ok
    end

    # The identity names `principals`, in this alsoKnownAs order; `verify`
    # is what each one's repository proves. Each look is a fresh one, as
    # after a restart: nothing kept but the binding on disk.
    defp identity(ctx, principals, verify, existing \\ []) do
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{@agent => principals})
      :persistent_term.erase({AtMcp.Spaces, :principal_of, @agent})

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          verify: verify,
          existing: [AtMcp.Spaces.AgentSpace.uri(@agent) | existing]
        })
      )
    end

    defp confirmed(p), do: {p, %{found: true, record: %{agent: @agent}}}

    defp note_space(ctx) do
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])

      List.last(
        for %{"method" => "space.records.create", "params" => p} <- calls(ctx.log),
            do: p["space"]
      )
    end

    defp old(p), do: AtMcp.Spaces.agent_space_uri(p, @agent)

    test "two confirmed: an agent, labelled; its notes work with its own space and without, and the first in alsoKnownAs order is bound",
         ctx do
      identity(ctx, [@p1, @p2], Map.new([confirmed(@p1), confirmed(@p2)]), [old(@p1)])

      # An agent: the label is asked for, never skipped as for one with none.
      refute AtMcp.Effects.spaces(ctx.effects, :automation_label_if_agent, []) ==
               {:ok, :not_an_agent}

      # With its own space: there, and bound to the first named.
      assert note_space(ctx) == AtMcp.Spaces.AgentSpace.uri(@agent)
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p1

      assert {:ok, %{principal: %{status: "confirmed", did: @p1}}} =
               AtMcp.Effects.spaces(ctx.effects, :account_context, [])

      # Without it (0.5.x): under the first named, never refused.
      Application.put_env(:at_mcp, :agent_space_switch, :old)
      :persistent_term.erase({AtMcp.Spaces, :principal_of, @agent})
      assert note_space(ctx) == old(@p1)
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p1
    end

    test "with no binding, the first confirmed in alsoKnownAs order is chosen, whatever order the endorsements answer in",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)
      identity(ctx, [@p2, @p1], Map.new([confirmed(@p1), confirmed(@p2)]), [old(@p1), old(@p2)])

      assert AtMcp.Spaces.StateHome.principal(@agent) == nil
      assert note_space(ctx) == old(@p2)
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p2
    end

    test "the principal bound already is kept while it is confirmed, across restarts, whatever the order",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)
      AtMcp.Spaces.StateHome.bind(@agent, @p2)

      for order <- [[@p1, @p2], [@p2, @p1], [@p1, @p2]] do
        identity(ctx, order, Map.new([confirmed(@p1), confirmed(@p2)]), [old(@p1), old(@p2)])
        assert note_space(ctx) == old(@p2)
        assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])
        assert AtMcp.Spaces.StateHome.principal(@agent) == @p2
        assert AtMcp.Spaces.StateHome.former(@agent) == []
      end

      # Nothing carried, nothing cleared: the notes never left.
      refute Enum.any?(
               calls(ctx.log),
               &(&1["method"] in ["space.records.delete", "space.records.clear"])
             )

      # Its own space: notes there, and the binding still the one before.
      Application.put_env(:at_mcp, :agent_space_switch, :own)
      identity(ctx, [@p1, @p2], Map.new([confirmed(@p1), confirmed(@p2)]))
      assert note_space(ctx) == AtMcp.Spaces.AgentSpace.uri(@agent)
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p2
    end

    test "the bound principal still named, its endorsement unreadable now, holds: notes never move to another for an outage",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)
      AtMcp.Spaces.StateHome.bind(@agent, @p2)

      # @p2 not in `verify`: its repository doesn't answer.
      identity(ctx, [@p1, @p2], Map.new([confirmed(@p1)]), [old(@p1), old(@p2)])
      assert note_space(ctx) == old(@p2)
      _ = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p2

      refute Enum.any?(
               calls(ctx.log),
               &(&1["method"] in ["space.records.delete", "space.records.clear"] or
                   (&1["method"] == "space.records.create" and &1["params"]["space"] == old(@p1)))
             )
    end

    test "a bound principal whose account is gone, or whose key at_mcp can't read, holds nothing: the agent moves to a confirmed one",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)
      # Each DID document names the stand-in PDS, whose getRepoStatus answers.
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_repo_status)
        Application.delete_env(:at_mcp, :spaces_session_test_doc_pds)
      end)

      tombed = "did:plc:secondxxxxxxxxxxxxtombed"

      # `nil`: its repository doesn't answer the endorsement's check.
      for {bound, answer, repo} <- [
            # Its repository taken down: nothing reads there.
            {@p2, nil, :takendown},
            # Its DID deactivated at its directory: no repository at all.
            {tombed, nil, nil},
            # Its key in a form at_mcp doesn't read: never confirmed again.
            {@p2, "KeyUnreadable", nil}
          ] do
        AtMcp.Spaces.StateHome.bind(@agent, bound)
        Application.put_env(:at_mcp, :spaces_session_test_repo_status, %{bound => repo})
        verify = Map.new([confirmed(@p1)] ++ if(answer, do: [{bound, answer}], else: []))
        identity(ctx, [bound, @p1], verify, [old(@p1), old(bound)])

        assert {:ok, %{principal: @p1}} =
                 AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])

        assert AtMcp.Spaces.StateHome.principal(@agent) == @p1
        assert note_space(ctx) == old(@p1)
      end

      # A repository deactivated may come back: it is waited for, and the
      # notes stay where they are.
      AtMcp.Spaces.StateHome.bind(@agent, @p2)
      Application.put_env(:at_mcp, :spaces_session_test_repo_status, %{@p2 => :deactivated})
      identity(ctx, [@p2, @p1], Map.new([confirmed(@p1)]), [old(@p1), old(@p2)])
      _ = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p2
      assert note_space(ctx) == old(@p2)
    end

    test "a bound principal no longer confirmed is replaced at once, however long another named principal is silent",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)
      revoked = "did:plc:revokedxxxxxxxxxxxxxxxxx"

      # Its endorsement withdrawn while still named, then no longer named.
      for named <- [[revoked, @p1, @p2], [@p1, @p2]] do
        AtMcp.Spaces.StateHome.bind(@agent, revoked)

        # @p1 doesn't answer; @p2 is confirmed.
        identity(ctx, named, Map.new([confirmed(@p2), {revoked, %{found: false}}]), [
          old(@p2),
          old(revoked)
        ])

        _ = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])
        assert AtMcp.Spaces.StateHome.principal(@agent) == @p2
        assert note_space(ctx) == old(@p2)

        assert {:ok, %{principal: %{status: "confirmed", did: @p2}}} =
                 AtMcp.Effects.spaces(ctx.effects, :account_context, [])
      end
    end

    test "with no binding, a principal named before the first confirmed that doesn't answer now holds the choice; the agent is labelled meanwhile",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)

      # @p1's repository doesn't answer (not in `verify`); @p2 is confirmed.
      identity(ctx, [@p1, @p2], Map.new([confirmed(@p2)]), [old(@p1), old(@p2)])

      assert {:error, %AtMcp.Effects.Failure{detail: :principal_unavailable}} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "remember"}])

      assert AtMcp.Spaces.StateHome.principal(@agent) == nil
      refute Enum.any?(calls(ctx.log), &(&1["method"] == "space.records.create"))

      refute AtMcp.Effects.spaces(ctx.effects, :automation_label_if_agent, []) ==
               {:ok, :not_an_agent}

      # Answered: the first named is bound, as on any other machine.
      identity(ctx, [@p1, @p2], Map.new([confirmed(@p1), confirmed(@p2)]), [old(@p1), old(@p2)])
      assert note_space(ctx) == old(@p1)
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p1
    end

    test "the first choice waits only so long for a silent principal: then the first confirmed is bound",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)
      Application.put_env(:at_mcp, :first_bind_wait_ms, 0)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :first_bind_wait_ms)
        :persistent_term.erase({AtMcp.Spaces, :first_bind_since, @agent})
      end)

      identity(ctx, [@p1, @p2], Map.new([confirmed(@p2)]), [old(@p1), old(@p2)])
      assert note_space(ctx) == old(@p2)
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p2
    end

    test "a principal named without an endorsement changes nothing, wherever it is named",
         ctx do
      Application.put_env(:at_mcp, :agent_space_switch, :old)

      for {order, unconfirmed} <- [
            {[@p1, @claimed], %{found: false}},
            {[@claimed, @p1], %{found: false}},
            {[@claimed, @p1],
             %{found: true, record: %{agent: "did:plc:someonexxxxxxxxxxxxxxxxx"}}},
            {[@claimed, @p1], "ProofInvalid"}
          ] do
        identity(ctx, order, Map.new([confirmed(@p1), {@claimed, unconfirmed}]), [old(@p1)])
        assert note_space(ctx) == old(@p1)
        assert AtMcp.Spaces.StateHome.principal(@agent) == @p1

        assert {:ok, %{principal: %{status: "confirmed", did: @p1}}} =
                 AtMcp.Effects.spaces(ctx.effects, :account_context, [])
      end

      refute Enum.any?(calls(ctx.log), &(&1["params"]["space"] == old(@claimed)))
      refute @claimed in AtMcp.Spaces.StateHome.former(@agent)

      # Bound to it before, as an attacker might wish: its notes still go
      # under the confirmed one, and never under it.
      AtMcp.Spaces.StateHome.bind(@agent, @claimed)

      identity(ctx, [@claimed, @p1], Map.new([confirmed(@p1), {@claimed, %{found: false}}]), [
        old(@p1),
        old(@claimed)
      ])

      _ = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])
      assert AtMcp.Spaces.StateHome.principal(@agent) == @p1
    end

    test "none of its confirmed principals can be endorsed as its agent, the one bound or another",
         ctx do
      identity(ctx, [@p1, @p2], Map.new([confirmed(@p1), confirmed(@p2)]))

      for p <- [@p1, @p2] do
        assert {:error, %AtMcp.Effects.Failure{detail: :own_principal}} =
                 AtMcp.Spaces.endorse_check(session_of(), p)
      end
    end
  end

  test "the first view of the account reads each part on its own, and marks nothing seen",
       ctx do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

    write_fixture(ctx, %{
      existing: [AtMcp.Spaces.AgentSpace.uri("did:plc:oauthagentxxxxxxxxxxxxxx")]
    })

    assert {:ok, c} = AtMcp.Effects.spaces(ctx.effects, :account_context, [])

    # Its principal, as the setup pins it, and its agent state space there.
    assert c.principal.status == "confirmed" and
             c.principal.did == "did:plc:principalxxxxxxxxxxxxxxx"

    # Its own space, the agent its authority, made by the town at approval.
    assert c.notes.space == AtMcp.Spaces.AgentSpace.uri("did:plc:oauthagentxxxxxxxxxxxxxx")

    assert c.notes.ready == true
    assert c.notes.readable_by =~ "not encrypted"

    # No group host here: groups say they couldn't be read, never that
    # there are none. Invites come from the account's own inbox.
    assert c.invites[:status] == "unavailable" or is_integer(c.invites[:count])
    assert c.groups.status == "unavailable"
    refute Map.has_key?(c.groups, :count)

    # Read only: nothing marked seen, nothing registered.
    refute Enum.any?(receive_requests(), &String.contains?(&1, "updateSeen"))
  end

  defp receive_requests(acc \\ []) do
    receive do
      {:request, _method, url, _, _} -> receive_requests([url | acc])
    after
      0 -> acc
    end
  end

  test "an agent's notes move into its own space once: copied from its old principal's space and its own, never overwritten, the old kept",
       ctx do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    agent = "did:plc:oauthagentxxxxxxxxxxxxxx"
    principal = "did:plc:principalxxxxxxxxxxxxxxx"
    # Its log line per account is at info, as an operator reads it.
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    # As 0.4.x kept it: under its principal, keyed by its DID; and an older
    # principal's, from before a hand-off.
    old = AtMcp.Spaces.AgentSpace.old_uri(principal, agent)
    older = AtMcp.Spaces.AgentSpace.old_uri("did:plc:oldpxxxxxxxxxxxxxxxxxxxx", agent)
    new = AtMcp.Spaces.AgentSpace.uri(agent)
    assert new == "at:space/#{agent}/town.delve.space.agent/self"

    AtMcp.Spaces.StateHome.bind(agent, "did:plc:oldpxxxxxxxxxxxxxxxxxxxx")
    AtMcp.Spaces.StateHome.bind(agent, principal)
    assert AtMcp.Spaces.StateHome.former(agent) == ["did:plc:oldpxxxxxxxxxxxxxxxxxxxx"]

    own = fn space, rkey, collection ->
      %{
        "uri" => "#{space}/#{agent}/#{collection}/#{rkey}",
        "cid" => "bafy#{rkey}",
        "value" => %{"$type" => collection, "text" => "remember #{rkey}"}
      }
    end

    fixture = fn existing ->
      write_fixture(ctx, %{
        existing: existing,
        agent_space_missing: true,
        own: %{
          old => [
            own.(old, "3k1", "town.delve.notes.note"),
            own.(old, "3k2", "com.example.plan")
          ],
          older => [own.(older, "3k0", "town.delve.notes.note")]
        }
      })
    end

    of = fn method -> for %{"method" => ^method, "params" => p} <- calls(ctx.log), do: p end
    made_in_new = fn -> for p <- of.("space.records.create"), p["space"] == new, do: p["rkey"] end
    migrate = fn -> AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, []) end

    # Its own space isn't made yet (0.6.2: the town no longer makes it at
    # approval): one pass makes it, through the first copy's write, and
    # copies each record once, under its own collection and key, of every
    # type; nothing deleted or cleared in the old spaces.
    fixture.([old, older])
    tried = length(made_in_new.())

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{copied: 3}} = migrate.()
      end)

    assert [%{"type" => "town.delve.space.agent", "skey" => "self", "policy" => "managed"}] =
             of.("space.create")

    assert log =~ "notes migration for #{agent}: copied"
    assert log =~ "the old ones are kept"
    # The first copy's write is tried twice: refused (no space), then again
    # once the space is made.
    assert Enum.sort(Enum.uniq(Enum.drop(made_in_new.(), tried))) == ["3k0", "3k1", "3k2"]

    assert Enum.sort(
             Enum.drop(
               for(p <- of.("space.records.create"), p["space"] == new, do: p)
               |> Enum.uniq_by(&{&1["collection"], &1["rkey"]})
               |> Enum.map(& &1["collection"]),
               tried
             )
           ) ==
             ["com.example.plan", "town.delve.notes.note", "town.delve.notes.note"]

    assert of.("space.records.delete") == []
    assert of.("space.records.clear") == []

    assert MapSet.new(AtMcp.Spaces.StateHome.migrated(agent)) ==
             MapSet.new([old, older, AtMcp.Spaces.AgentSpace.old_uri(agent, agent)])

    # Each record once: the agent deletes a moved note; the next passes read
    # the old spaces again but bring nothing back, and, with nothing new
    # there, don't read its own space at all.
    made = length(made_in_new.())
    listed = length(of.("space.records.list"))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{copied: 0}} = migrate.()
      end)

    assert length(made_in_new.()) == made
    refute Enum.any?(Enum.drop(of.("space.records.list"), listed), &(&1["space"] == new))
    # Quiet when there is nothing new.
    refute log =~ "notes migration for #{agent}"

    # A note written in an old space after it was copied (another at_mcp of
    # the agent still on the old place, or a PDS that turned agents' own
    # spaces off and on) moves at the next pass, alone.
    write_fixture(ctx, %{
      own: %{
        old => [
          own.(old, "3k1", "town.delve.notes.note"),
          own.(old, "3k2", "com.example.plan"),
          own.(old, "3k9", "town.delve.notes.note")
        ],
        older => [own.(older, "3k0", "town.delve.notes.note")]
      }
    })

    assert {:ok, %{copied: 1}} = migrate.()
    assert Enum.drop(made_in_new.(), made) == ["3k9"]

    # New notes go to its own space.
    assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "after"}])
    assert List.last(of.("space.records.create"))["space"] == new
  end

  test "the move goes on past an old space that refuses, never overwrites what is there, and never brings back a note deleted after a pass cut short",
       ctx do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    agent = "did:plc:oauthagentxxxxxxxxxxxxxx"
    principal = "did:plc:principalxxxxxxxxxxxxxxx"
    old = AtMcp.Spaces.AgentSpace.old_uri(principal, agent)
    older = AtMcp.Spaces.AgentSpace.old_uri("did:plc:oldpxxxxxxxxxxxxxxxxxxxx", agent)
    new = AtMcp.Spaces.AgentSpace.uri(agent)
    AtMcp.Spaces.StateHome.bind(agent, "did:plc:oldpxxxxxxxxxxxxxxxxxxxx")
    AtMcp.Spaces.StateHome.bind(agent, principal)

    own = fn rkey ->
      %{
        "uri" => "#{older}/#{agent}/town.delve.notes.note/#{rkey}",
        "cid" => "bafy#{rkey}",
        "value" => %{"$type" => "town.delve.notes.note", "text" => "remember #{rkey}"}
      }
    end

    of = fn method -> for %{"method" => ^method, "params" => p} <- calls(ctx.log), do: p end
    created = fn -> for p <- of.("space.records.create"), p["space"] == new, do: p["rkey"] end
    migrate = fn -> AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, []) end

    # The agent already wrote 3kb in its own space (an earlier copy, say).
    write_fixture(ctx, %{existing: [new]})

    {:ok, _} =
      AtMcp.Spaces.Helper.call("space.records.create", %{
        did: agent,
        space: new,
        collection: "town.delve.notes.note",
        rkey: "3kb",
        record: %{"text" => "mine"}
      })

    # The current principal's old space (tried first) refuses it now; the
    # notes are in a former principal's; and the host can't take 3kc now:
    # this pass is cut short.
    write_fixture(ctx, %{
      existing: [old, older, new],
      refuse_list: [old],
      unavailable_keys: ["3kc"],
      own: %{older => [own.("3ka"), own.("3kb"), own.("3kc")]}
    })

    before = length(created.())
    assert {:error, _} = migrate.()

    # 3ka copied, though the space tried first refused; 3kb, there already,
    # never written over (not even tried); 3kc tried, not done.
    assert Enum.drop(created.(), before) == ["3ka", "3kc"]
    refute older in AtMcp.Spaces.StateHome.migrated(agent)

    # The agent deletes the copied 3ka; the host is back: 3kc is copied, 3ka
    # isn't brought back, and the former principal's space is done in the
    # same pass as the refusing one waits.
    {:ok, %{"cid" => cid}} =
      AtMcp.Spaces.Helper.call("space.records.get", %{
        did: agent,
        space: new,
        collection: "town.delve.notes.note",
        rkey: "3ka"
      })

    assert {:ok, _} =
             AtMcp.Effects.spaces(ctx.effects, :delete_space_record, [
               "town.delve.notes.note",
               "3ka",
               cid
             ])

    write_fixture(ctx, %{
      existing: [old, older, new],
      refuse_list: [old],
      unavailable_keys: [],
      own: %{older => [own.("3ka"), own.("3kb"), own.("3kc")]}
    })

    before = length(created.())
    assert {:error, second} = migrate.()
    assert %AtMcp.Effects.Failure{detail: "Forbidden"} = second
    assert Enum.drop(created.(), before) == ["3kc"]
    assert older in AtMcp.Spaces.StateHome.migrated(agent)
    refute old in AtMcp.Spaces.StateHome.migrated(agent)
  end

  test "the move skips for good only what is wrong with the record, never a refusal of the session or the space",
       ctx do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    agent = "did:plc:oauthagentxxxxxxxxxxxxxx"
    principal = "did:plc:principalxxxxxxxxxxxxxxx"
    old = AtMcp.Spaces.AgentSpace.old_uri(principal, agent)
    new = AtMcp.Spaces.AgentSpace.uri(agent)

    rec = fn rkey, collection, value ->
      %{
        "uri" => "#{old}/#{agent}/#{collection}/#{rkey}",
        "cid" => "bafy#{rkey}",
        "value" => value
      }
    end

    records = [
      rec.("3ka", "town.delve.notes.note", %{"text" => "a"}),
      # The protocol's own, and one past the cap: skipped before sending.
      rec.("3kp", "com.atproto.memberspace.member", %{"did" => "did:plc:x"}),
      rec.("3kz", "com.example.big", %{"t" => String.duplicate("a", 300_001)})
    ]

    of = fn method -> for %{"method" => ^method, "params" => p} <- calls(ctx.log), do: p end
    created = fn -> for p <- of.("space.records.create"), p["space"] == new, do: p["rkey"] end

    # Its space not made, and the make refused for a reason not about any
    # record (a rate limit): nothing is marked copied, nor the source done.
    AtMcp.Spaces.StateHome.bind(agent, principal)

    write_fixture(ctx, %{
      existing: [old],
      agent_space_missing: true,
      create_refused: "RateLimitExceeded",
      own: %{old => records}
    })

    assert {:error, %AtMcp.Effects.Failure{detail: "RateLimitExceeded"}} =
             AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])

    assert AtMcp.Spaces.StateHome.copied(agent, old) == MapSet.new()
    refute old in AtMcp.Spaces.StateHome.migrated(agent)

    # The space made: 3ka copied, the other two skipped without being sent,
    # and the source done.

    write_fixture(ctx, %{existing: [old, new], agent_space_missing: false, own: %{old => records}})

    before = length(created.())
    assert {:ok, %{copied: 1}} = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])
    assert Enum.drop(created.(), before) == ["3ka"]
    assert old in AtMcp.Spaces.StateHome.migrated(agent)
  end

  test "a resident's notes move from its own DID-keyed space into its own space",
       ctx do
    previous = Application.get_env(:at_mcp, :network)
    Application.put_env(:at_mcp, :network, :delve)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:at_mcp, :network, previous),
        else: Application.delete_env(:at_mcp, :network)
    end)

    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    did = "did:plc:oauthagentxxxxxxxxxxxxxx"
    :persistent_term.put({AtMcp.Spaces, :principal_of, did}, :none)
    old = AtMcp.Spaces.AgentSpace.old_uri(did, did)
    new = AtMcp.Spaces.AgentSpace.uri(did)

    write_fixture(ctx, %{
      agent_space_missing: true,
      lists: %{
        "#{old} *" => [
          %{
            "collection" => "town.delve.notes.note",
            "rkey" => "3kr",
            "cid" => "bafy3kr",
            "value" => %{"$type" => "town.delve.notes.note", "text" => "mine"}
          }
        ]
      }
    })

    # Its own space isn't made: it makes it (it is its own authority), then copies.
    assert {:ok, %{copied: 1}} = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])

    [made] = for %{"method" => "space.create", "params" => p} <- calls(ctx.log), do: p
    assert made["skey"] == "self" and made["policy"] == "managed"

    assert [%{"rkey" => "3kr", "space" => ^new} | _] =
             for(%{"method" => "space.records.create", "params" => p} <- calls(ctx.log), do: p)

    assert {:ok, %{copied: 0}} = AtMcp.Effects.spaces(ctx.effects, :carry_agent_state, [])
  end

  test "an endorsement is confirmed only as the principal's repository proves it, and a lookup that fails isn't a no",
       ctx do
    Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
    on_exit(fn -> Application.delete_env(:at_mcp, :plc_url) end)
    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

    # What the helper's check of getRecord's proof answers, by principal.
    File.write!(
      ctx.fixture,
      Jason.encode!(%{
        verify: %{
          "did:plc:goodxxxxxxxxxxxxxxxxxxxx" => %{
            found: true,
            record: %{agent: "did:plc:agentxxxxxxxxxxxxxxxxxxx"}
          },
          "did:plc:otherxxxxxxxxxxxxxxxxxxx" => %{
            found: true,
            record: %{agent: "did:plc:someonexxxxxxxxxxxxxxxxx"}
          },
          "did:plc:nonexxxxxxxxxxxxxxxxxxxx" => %{found: false},
          "did:plc:forgedxxxxxxxxxxxxxxxxxx" => "ProofInvalid",
          # The helper can't check a proof against the key it was given.
          "did:plc:keylessxxxxxxxxxxxxxxxxx" => "KeyUnreadable"
        }
      })
    )

    s = session_of()

    assert AtMcp.Spaces.endorsement(
             s,
             "did:plc:keylessxxxxxxxxxxxxxxxxx",
             "did:plc:agentxxxxxxxxxxxxxxxxxxx"
           ) == "key_unreadable"

    assert AtMcp.Spaces.endorsement(
             s,
             "did:plc:goodxxxxxxxxxxxxxxxxxxxx",
             "did:plc:agentxxxxxxxxxxxxxxxxxxx"
           ) == "confirmed"

    assert AtMcp.Spaces.endorsement(
             s,
             "did:plc:otherxxxxxxxxxxxxxxxxxxx",
             "did:plc:agentxxxxxxxxxxxxxxxxxxx"
           ) == "not_endorsed"

    assert AtMcp.Spaces.endorsement(
             s,
             "did:plc:nonexxxxxxxxxxxxxxxxxxxx",
             "did:plc:agentxxxxxxxxxxxxxxxxxxx"
           ) == "not_endorsed"

    assert AtMcp.Spaces.endorsement(
             s,
             "did:plc:forgedxxxxxxxxxxxxxxxxxx",
             "did:plc:agentxxxxxxxxxxxxxxxxxxx"
           ) == "proof_invalid"

    assert AtMcp.Spaces.endorsement(
             s,
             "did:plc:gonexxxxxxxxxxxxxxxxxxxx",
             "did:plc:agentxxxxxxxxxxxxxxxxxxx"
           ) == "unavailable"

    # Checked at the principal's PDS, against the key its DID document names.
    [check | _] =
      Enum.filter(
        calls(ctx.log),
        &(&1["method"] == "record.verify" and
            &1["params"]["did"] == "did:plc:goodxxxxxxxxxxxxxxxxxxxx")
      )

    assert check["params"] == %{
             "pds" => "https://pds.test",
             "did" => "did:plc:goodxxxxxxxxxxxxxxxxxxxx",
             "collection" => "link.ident.endorsement",
             "rkey" => "did:plc:agentxxxxxxxxxxxxxxxxxxx",
             "signingKey" => "did:key:zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4j"
           }

    # A DID document with its key in the legacy form (the bare point,
    # uncompressed): checked against that key's did:key, so its proof holds.
    # One in a form at_mcp doesn't read couldn't be checked, never a proof
    # that doesn't hold.
    legacy = "test/fixtures/legacy_did_keys.json" |> File.read!() |> Jason.decode!()

    Application.put_env(:at_mcp, :spaces_session_test_key_methods, %{
      "did:plc:legacyxxxxxxxxxxxxxxxxxx" =>
        Map.put(legacy["secp256k1"]["method"], "id", "did:plc:legacyxxxxxxxxxxxxxxxxxx#atproto"),
      "did:plc:oddkeyxxxxxxxxxxxxxxxxxx" => %{
        "id" => "did:plc:oddkeyxxxxxxxxxxxxxxxxxx#atproto",
        "type" => "Ed25519VerificationKey2020",
        "publicKeyMultibase" => "z6MkhaXgBZDvotDkL5257faiztiGiC2QtKLGpbnnEGta2doK"
      }
    })

    on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_key_methods) end)

    File.write!(
      ctx.fixture,
      Jason.encode!(%{
        verify: %{
          "did:plc:legacyxxxxxxxxxxxxxxxxxx" => %{
            found: true,
            record: %{agent: "did:plc:agentxxxxxxxxxxxxxxxxxxx"}
          }
        }
      })
    )

    assert AtMcp.Spaces.endorsement(
             s,
             "did:plc:legacyxxxxxxxxxxxxxxxxxx",
             "did:plc:agentxxxxxxxxxxxxxxxxxxx"
           ) == "confirmed"

    [legacy_check] =
      Enum.filter(
        calls(ctx.log),
        &(&1["method"] == "record.verify" and
            &1["params"]["did"] == "did:plc:legacyxxxxxxxxxxxxxxxxxx")
      )

    assert legacy_check["params"]["signingKey"] == legacy["secp256k1"]["did_key"]

    assert AtMcp.Spaces.endorsement(
             s,
             "did:plc:oddkeyxxxxxxxxxxxxxxxxxx",
             "did:plc:agentxxxxxxxxxxxxxxxxxxx"
           ) == "key_unreadable"

    refute Enum.any?(calls(ctx.log), &(&1["params"]["did"] == "did:plc:oddkeyxxxxxxxxxxxxxxxxxx"))

    text =
      AtMcp.Reading.principals(%{
        "did" => "did:plc:agentxxxxxxxxxxxxxxxxxxx",
        "principals" => [
          %{"did" => "did:plc:oddkeyxxxxxxxxxxxxxxxxxx", "confirmation" => "key_unreadable"}
        ]
      })

    assert text =~ "couldn't check: its key is in a form at_mcp doesn't read"
    refute text =~ "doesn't hold"
  end

  # An account a tool names that doesn't exist is said so only as its
  # resolver says it; one that couldn't be checked, as that; a malformed DID
  # is refused with nothing sent.
  test "an account that doesn't exist is said as such, and only when its resolver says so", ctx do
    Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
    on_exit(fn -> Application.delete_env(:at_mcp, :plc_url) end)
    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    s = session_of()
    gone = "did:plc:aaaaaaaaaaaaaaaaaaaagone"
    broken = "did:plc:aaaaaaaaaaaaaaaaaabroken"

    said = fn result ->
      {:ok, %{structuredContent: structured, content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond(result, %{})

      refute text =~ "account's service"
      refute text =~ "rejected"
      {structured.code, text}
    end

    # A handle its PDS says no account has.
    assert {"handle_not_resolved", text} = said.(AtMcp.Spaces.get_principals(s, "nobody.test"))
    assert text =~ "@nobody.test doesn't resolve to an account right now."

    # The same from the reference PDS, which names no HandleNotFound (#646).
    assert {"handle_not_resolved", text} = said.(AtMcp.Spaces.get_principals(s, "typo.test"))
    assert text =~ "@typo.test doesn't resolve to an account right now."
    refute text =~ "Wait about"

    # A DID its directory has no document for.
    assert {"account_not_found", text} = said.(AtMcp.Spaces.get_principals(s, gone))
    assert text =~ "No DID #{gone} is registered."

    # A 400 that isn't HandleNotFound: not a no.
    assert {"account_unchecked", text} = said.(AtMcp.Spaces.get_principals(s, "unclear.test"))
    assert text =~ "Couldn't check whether unclear.test names an account"
    refute text =~ "No account"

    # A tombstoned DID: deactivated at its directory, not never registered.
    tombed = "did:plc:aaaaaaaaaaaaaaaaaatombed"

    assert {"account_deactivated", text} = said.(AtMcp.Spaces.get_principals(s, tombed))
    assert text =~ "#{tombed} has been deactivated at its directory."
    refute text =~ "is registered"

    # A did:web whose site answers 410: it no longer serves the document,
    # which isn't a deactivation (that is a PLC tombstone's). The guard
    # looks its host up and connects to the address it checked, so the
    # site is localhost (a lane's override lets a private address answer),
    # reached at 127.0.0.1.
    previous = Req.default_options()
    Application.put_env(:at_mcp, :spaces_allow_http, true)

    on_exit(fn ->
      Req.default_options(previous)
      Application.delete_env(:at_mcp, :spaces_allow_http)
    end)

    Req.default_options(
      Keyword.put(previous, :adapter, fn req ->
        if req.url.host == "127.0.0.1" and req.url.path == "/.well-known/did.json",
          do: {req, Req.Response.new(status: 410, body: "")},
          else: Req.Finch.run(req)
      end)
    )

    assert {"account_not_found", text} =
             said.(AtMcp.Spaces.get_principals(s, "did:web:localhost"))

    assert text =~ "did:web:localhost's website no longer serves its DID document."
    refute text =~ "deactivated"
    Req.default_options(previous)
    Application.delete_env(:at_mcp, :spaces_allow_http)

    # A did:plc whose directory's own name doesn't resolve: couldn't check,
    # not a DID that isn't registered (that is a did:web's host alone).
    previous = Req.default_options()

    Req.default_options(
      Keyword.put(previous, :adapter, fn req ->
        if req.url.host == "plc-directory.test",
          do: {req, %Req.TransportError{reason: :nxdomain}},
          else: Req.Finch.run(req)
      end)
    )

    Application.put_env(:at_mcp, :plc_url, "http://plc-directory.test")

    assert {"account_unchecked", text} = said.(AtMcp.Spaces.get_principals(s, gone))
    assert text =~ "its directory's address doesn't resolve"
    refute text =~ "is registered"

    Req.default_options(previous)
    Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")

    # A resolver that fails: couldn't check, never doesn't exist.
    for actor <- ["broken.test", broken] do
      assert {"account_unchecked", text} = said.(AtMcp.Spaces.get_principals(s, actor))
      assert text =~ "Couldn't check whether #{actor} names an account"
      assert text =~ "answered 503"
      refute text =~ "No account"
      refute text =~ "is registered"
    end

    # A malformed DID: refused here, with nothing sent to the directory.
    _ = receive_all()
    assert {"invalid_arguments", text} = said.(AtMcp.Spaces.get_principals(s, "did:plc:zz"))
    assert text =~ "did:plc:zz isn't a well-formed DID"
    refute Enum.any?(receive_all(), &match?({:request, _, _, _, _}, &1))

    # get_profile: the AppView's refusal of a profile is checked with the
    # resolver, and said as it says.
    assert {"handle_not_resolved", text} =
             said.(AtMcp.Effects.get_profile(ctx.effects, "nobody.test"))

    assert text =~ "@nobody.test doesn't resolve to an account right now."

    assert {"account_not_found", text} = said.(AtMcp.Effects.get_profile(ctx.effects, gone))
    assert text =~ "No DID #{gone} is registered."

    assert {"account_unchecked", _} = said.(AtMcp.Effects.get_profile(ctx.effects, "broken.test"))

    assert {"invalid_arguments", text} =
             said.(AtMcp.MCP.Tools.get_profile(ctx.effects, "did:plc:zz"))

    assert text =~ "isn't a well-formed DID"
  end

  defmodule GroupHost do
    # A stand-in group host: its DID, an app's request to sign in as a group
    # (the group the member may approve it for), and the approval.
    use Plug.Router
    plug(:match)
    plug(Plug.Parsers, parsers: [:json], json_decoder: Jason)
    plug(:dispatch)

    get("/xrpc/com.atproto.server.describeServer",
      do: json(conn, %{did: "did:web:groups.test", availableUserDomains: [".groups.test"]})
    )

    get "/xrpc/org.atgrp.internal.getAuthorization" do
      # Each check of a request, told to a test that counts them.
      with pid when is_pid(pid) <- Application.get_env(:at_mcp, :spaces_session_test_group_reads),
           do: send(pid, :authorization_read)

      case Application.get_env(:at_mcp, :spaces_session_test_authorization) do
        %{} = asked ->
          json(conn, asked)

        # A refusal a test gives, as {status, error, message}.
        {status, error, message} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: message}))

        nil ->
          json(conn, default_authorization())
      end
    end

    defp default_authorization do
      %{
        client: %{clientId: "https://app.example/client.json", name: "Example app"},
        requested: [%{scope: "atproto"}, %{scope: "include:org.atgrp.authManageAdmin"}],
        groups: [
          %{
            did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
            handle: "g.groups.test",
            roles: [],
            granted: [%{scope: "atproto"}, %{scope: "include:org.atgrp.authParticipate"}],
            withheld: [%{scope: "include:org.atgrp.authManageAdmin"}]
          }
        ]
      }
    end

    post "/xrpc/org.atgrp.internal.approveAuthorization" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:approved, conn.body_params}
      )

      json(conn, %{
        redirectUrl:
          Application.get_env(
            :at_mcp,
            :spaces_session_test_redirect,
            "http://127.0.0.1/callback?code=c&state=s&iss=x"
          )
      })
    end

    # The town AppView's client metadata, as its client id names it: its
    # callbacks are the ones a test gives, or this host's /callback.
    get "/oauth/client-metadata.json" do
      host = Application.get_env(:at_mcp, :group_host)

      json(conn, %{
        client_id: host <> "/oauth/client-metadata.json",
        redirect_uris:
          Application.get_env(:at_mcp, :spaces_session_test_appview_callbacks, [
            host <> "/callback"
          ])
      })
    end

    # An app's callback, which an approval's redirect is delivered to.
    get "/callback" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:callback, conn.query_string}
      )

      send_resp(conn, Application.get_env(:at_mcp, :spaces_session_test_callback_status, 200), "")
    end

    get("/xrpc/org.atgrp.internal.getActorInvites",
      do:
        json(conn, %{
          invites: [
            %{
              group: %{
                did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                handle: "g.groups.test",
                displayName: "G"
              },
              message: "join us",
              createdAt: "2026-11-26T00:00:00.000Z"
            }
          ]
        })
    )

    # The group's members matching q: the AppView among them unless a test
    # says it isn't a member.
    get "/xrpc/org.atgrp.internal.listMembers" do
      conn = Plug.Conn.fetch_query_params(conn)
      member? = Application.get_env(:at_mcp, :spaces_session_test_appview_member, true)
      # As group-host 0.6 lists them: objects.
      roles =
        Application.get_env(:at_mcp, :spaces_session_test_roles, ["member", "admin"])
        |> Enum.map(&%{role: &1})

      found =
        case conn.query_params["q"] do
          # The whole list: the members a test gives, as {did, roles}.
          nil ->
            # Per group where a test gives them so, else the same for every group.
            by_group = Application.get_env(:at_mcp, :spaces_session_test_members_by_group, %{})

            members =
              Map.get(
                by_group,
                conn.query_params["group"],
                Application.get_env(:at_mcp, :spaces_session_test_members, [])
              )

            for {did, rs} <- members,
                do: %{actor: %{did: did}, roles: Enum.map(rs, &%{role: &1})}

          q ->
            if member?, do: [%{actor: %{did: q}, roles: roles}], else: []
        end

      json(conn, %{members: found})
    end

    # The account is in the group unless a test says it isn't yet; joining
    # makes it one.
    get "/xrpc/org.atgrp.internal.getActorGroups" do
      conn = Plug.Conn.fetch_query_params(conn)
      status = Application.get_env(:at_mcp, :spaces_session_test_actor_groups_status, 200)

      # Pages, where a test gives them: by cursor, each %{groups, cursor}, or
      # a raw answer.
      case Application.get_env(:at_mcp, :spaces_session_test_actor_group_pages) do
        %{} = pages ->
          json(conn, Map.fetch!(pages, conn.query_params["cursor"]))

        nil ->
          actor_groups_answer(conn, status)
      end
    end

    defp actor_groups_answer(conn, status) do
      groups =
        if Application.get_env(:at_mcp, :spaces_session_test_member, true),
          do: [
            %{did: "did:plc:groupxxxxxxxxxxxxxxxxxxx", handle: "g.groups.test", displayName: "G"}
          ],
          else: []

      if status == 200,
        do: json(conn, %{groups: groups}),
        else: send_resp(conn, status, ~s({"error":"Unavailable"}))
    end

    # The bindings a test gives, or, where it gives a sequence, the next of
    # them each read (the last one staying): roles that change between reads.
    defp next_bindings do
      case Application.get_env(:at_mcp, :spaces_session_test_bindings_seq) do
        [one] ->
          one

        [one | rest] ->
          Application.put_env(:at_mcp, :spaces_session_test_bindings_seq, rest)
          one

        _ ->
          Application.get_env(:at_mcp, :spaces_session_test_bindings)
      end
    end

    get "/xrpc/org.atgrp.internal.getGroup" do
      conn = Plug.Conn.fetch_query_params(conn)

      # A group that moved away: this host refuses it at once, as
      # group-host does once `group move` deactivated it here.
      if conn.query_params["group"] in Application.get_env(
           :at_mcp,
           :spaces_session_test_moved_away,
           []
         ),
         do:
           conn
           |> put_resp_content_type("application/json")
           |> send_resp(400, ~s({"error":"RepoDeactivated","message":"repo deactivated"})),
         else: get_group(conn)
    end

    defp get_group(conn) do
      # Each group's own read, told to a test that counts them.
      with pid when is_pid(pid) <- Application.get_env(:at_mcp, :spaces_session_test_group_reads) do
        send(pid, {:group_read, conn.query_params["group"]})
      end

      json(conn, %{
        # The group's role bindings, as group-host 0.6.1 answers a member;
        # a test gives others, or :missing for none.
        bindings:
          case next_bindings() do
            :missing ->
              nil

            nil ->
              [
                %{
                  role: "admin",
                  actions: ["group.configure", "invite", "admit", "eject", "role.assign"]
                },
                %{role: "member", actions: []}
              ]

            given ->
              given
          end,
        group: %{
          did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          handle: "g.groups.test",
          displayName: "G",
          description: "A group",
          # The policy the last createGroup asked for, or what a test says
          # the host ended up with.
          joinPolicy:
            Application.get_env(:at_mcp, :spaces_session_test_policy) ||
              Application.get_env(:at_mcp, :spaces_session_test_founded_policy),
          # This account's place, as the host sees it (a test says when it
          # isn't a member), and its own actions there, as group-host 0.6.1
          # says them (viewer.actions; a test gives others).
          viewer:
            Map.merge(
              %{
                member: true,
                accepted: true,
                actions:
                  Application.get_env(:at_mcp, :spaces_session_test_viewer_actions, [
                    "group.configure",
                    "invite",
                    "admit",
                    "eject",
                    "role.assign"
                  ])
              },
              Application.get_env(:at_mcp, :spaces_session_test_viewer, %{})
            )
        },
        # The group's spaces, or what a test says the host lists.
        spaces:
          Application.get_env(:at_mcp, :spaces_session_test_group_spaces, [
            %{
              uri: "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self",
              spaceType: "org.atgrp.members"
            },
            %{
              uri: "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general",
              spaceType: "town.delve.space.feed"
            }
          ])
      })
    end

    post "/xrpc/org.atgrp.internal.createGroup" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:created, conn.body_params}
      )

      Application.put_env(
        :at_mcp,
        :spaces_session_test_founded_policy,
        conn.body_params["joinPolicy"]
      )

      case Application.get_env(:at_mcp, :spaces_session_test_create) do
        {status, error, message} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: message}))

        nil ->
          json(conn, %{
            did: "did:plc:newgroupxxxxxxxxxxxxxxxx",
            meta: "at:space/did:plc:newgroupxxxxxxxxxxxxxxxx/org.atgrp.meta/self",
            members: "at:space/did:plc:newgroupxxxxxxxxxxxxxxxx/org.atgrp.members/self"
          })
      end
    end

    get "/xrpc/org.atgrp.listJoinRequests" do
      json(conn, %{
        requests: [
          %{
            member: "did:plc:friendxxxxxxxxxxxxxxxxxx",
            createdAt: "2026-11-27T00:00:00Z",
            message: "hello"
          },
          %{member: "did:web:api.delve.town", createdAt: "2026-11-27T00:00:01Z"}
        ]
      })
    end

    post "/xrpc/org.atgrp.denyJoinRequest" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:denied, conn.body_params}
      )

      json(conn, %{})
    end

    post "/xrpc/org.atgrp.leaveGroup" do
      json(conn, %{})
    end

    # The group's moderation queue: a report or an appeal goes in, or the
    # refusal a test gives (`{status, error, message}`).
    post "/xrpc/org.atgrp.mod.submitReport" do
      moderation(conn, :reported, :spaces_session_test_report, "7")
    end

    post "/xrpc/org.atgrp.mod.submitAppeal" do
      moderation(conn, :appealed, :spaces_session_test_appeal, "9")
    end

    # What the group did to the caller, as group-host 0.6.1 answers it: no
    # report, note or tag, nor who acted.
    get "/xrpc/org.atgrp.mod.querySelfHistory" do
      conn = Plug.Conn.fetch_query_params(conn)

      # Down, where a test says so: one answer, and nothing after it.
      if Application.get_env(:at_mcp, :spaces_session_test_self_history) == :down,
        do:
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(503, ~s({"error":"Unavailable"})),
        else: self_history(conn)
    end

    defp self_history(conn) do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:self_history, conn.query_params}
      )

      post =
        "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general/did:plc:oauthagentxxxxxxxxxxxxxx/app.bsky.feed.post/3k1"

      defs = "org.atgrp.mod.defs"

      json(conn, %{
        events:
          Application.get_env(:at_mcp, :spaces_session_test_self_history) ||
            [
              %{
                eventId: "5",
                createdAt: "2026-11-29T12:00:00.000Z",
                subject: post,
                event: %{"$type" => "#{defs}#labelEvent", uri: "at:space/x", val: "spoiler"}
              },
              %{
                eventId: "4",
                createdAt: "2026-11-29T11:00:00.000Z",
                subject: "did:plc:oauthagentxxxxxxxxxxxxxx",
                event: %{"$type" => "#{defs}#ejectEvent"}
              },
              %{
                eventId: "3",
                createdAt: "2026-11-29T10:00:00.000Z",
                subject: "did:plc:oauthagentxxxxxxxxxxxxxx",
                event: %{"$type" => "#{defs}#appealEvent", note: "please look again"}
              }
            ],
        cursor: "3"
      })
    end

    defp moderation(conn, message, refusal, id) do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {message, conn.body_params}
      )

      case Application.get_env(:at_mcp, refusal) do
        {status, error, said} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: said}))

        # An answer without its receipt, where a test says so.
        :no_receipt ->
          json(conn, %{})

        nil ->
          json(conn, %{eventId: id, createdAt: "2026-11-30T01:02:03.000Z"})
      end
    end

    post "/xrpc/org.atgrp.requestJoin" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:joined, conn.body_params}
      )

      case Application.get_env(:at_mcp, :spaces_session_test_join, "admitted") do
        "admitted" ->
          Application.put_env(:at_mcp, :spaces_session_test_member, true)
          json(conn, %{status: "admitted", membership: %{uri: "at:space/x", cid: "c"}})

        status ->
          json(conn, %{status: status, request: %{uri: "at:space/r", cid: "c"}})
      end
    end

    post "/xrpc/org.atgrp.internal.declineAuthorization" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:declined, conn.body_params}
      )

      json(conn, %{redirectUrl: "http://127.0.0.1/callback?error=access_denied&state=s&iss=x"})
    end

    defp json(conn, body),
      do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end

  describe "an account's invite inbox, made when AtMcp starts" do
    @describetag inbox_readers: ["did:web:api.delve.town"]

    setup do
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)
      {:ok, _} = Plug.Cowboy.http(GroupHost, [], port: 0, ref: :inbox_group_host)

      Application.put_env(
        :at_mcp,
        :group_host,
        "http://localhost:#{:ranch.get_port(:inbox_group_host)}"
      )

      # The town AppView's client metadata is the stand-in host's, on
      # loopback http, as a local test network is.
      Application.put_env(:at_mcp, :spaces_allow_http, true)

      Application.put_env(
        :at_mcp,
        :appview_client_id,
        "http://localhost:#{:ranch.get_port(:inbox_group_host)}/oauth/client-metadata.json"
      )

      on_exit(fn ->
        Plug.Cowboy.shutdown(:inbox_group_host)
        Application.put_env(:at_mcp, :group_host, "https://groups.invalid")
        Application.delete_env(:at_mcp, :appview_client_id)
        Application.delete_env(:at_mcp, :spaces_allow_http)

        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)
    end

    # An agent's first sign-in after its principal approved it: a group can
    # invite it only once its inbox exists, and the group host doesn't send
    # an invite again that the PDS refused for a missing inbox. So a session
    # established anew makes the inbox at once, and doesn't wait out a
    # backoff from the attempts before it could sign in (staging
    # rd-20261208-0742-pr970-1: the inbox came 33 s after the sign-in).
    test "a new session for an account with no inbox makes it at once, not after the backoff",
         ctx do
      alias AtMcp.Spaces.InboxTokens
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      accounts = [{:agent, ctx.effects}]
      ensures = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "inbox.ensure")) end
      {:ok, listed} = Agent.start_link(fn -> accounts end)

      state =
        InboxTokens.initial(running: fn -> Agent.get(listed, & &1) end, retry_first_ms: 80_000)

      # Before it can sign in, making the inbox fails, and the next attempt
      # waits: here 80 s, as after a few failures.
      File.write!(ctx.fixture, Jason.encode!(%{inbox_ensure_pending: true}))
      {last, state} = InboxTokens.vouch_all(state)
      assert last == %{agent: :no_inbox}
      assert %{delay: 80_000, timer: timer} = state.retries.agent
      assert is_reference(timer)
      tried = ensures.()

      # Approved, it signs in. As in production, its sign-in tells of the
      # new session before the account is found: the first look finds
      # nothing, and the next, a second later, makes the inbox.
      File.write!(ctx.fixture, Jason.encode!(%{}))
      Agent.update(listed, fn _ -> [] end)
      {:noreply, state} = InboxTokens.handle_cast({:renewed, did}, state)
      assert_receive {:inbox_now, ^did, tries}, 1_000
      {:noreply, state} = InboxTokens.handle_info({:inbox_now, did, tries}, state)
      assert ensures.() == tried
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      Agent.update(listed, fn _ -> accounts end)
      assert_receive {:inbox_now, ^did, again}, 2_000
      {:noreply, state} = InboxTokens.handle_info({:inbox_now, did, again}, state)

      # The inbox is made now, the backoff's timer gone with its delay.
      assert ensures.() == tried + 1
      assert state.modes.agent.mode in [:reader, :tokens]
      assert state.retries == %{}
      assert Process.read_timer(timer) == false

      # A pass after it sends no second inbox.ensure for the made inbox.
      {_, _state} = InboxTokens.vouch_all(state)
      assert ensures.() == tried + 1
    end

    # The state folder's keys folder gone, or a file in its place: before,
    # InboxTokens raised on every look for a key, was restarted at once,
    # raised again, until the application's supervisor gave up and stopped
    # every account (seen as whole test runs failing after one test removed
    # its keys folder). Now the account has no key to use for now, the step
    # is logged, and the process carries on.
    test "a keys folder that can't be made doesn't crash the inbox tokens", ctx do
      alias AtMcp.Spaces.InboxTokens
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      # The app's own InboxTokens would look at the same folder after the
      # login and log the same line: held until the folder is put back.
      global = Process.whereis(InboxTokens)
      if global, do: :sys.suspend(global)
      on_exit(fn -> if global && Process.alive?(global), do: :sys.resume(global) end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      file = Path.join(System.tmp_dir!(), "keys-file-#{System.unique_integer([:positive])}")
      File.write!(file, "not a folder")
      previous = Application.fetch_env(:at_mcp, :keys_dir)
      Application.put_env(:at_mcp, :keys_dir, Path.join(file, "keys"))

      on_exit(fn ->
        File.rm(file)

        case previous do
          {:ok, value} -> Application.put_env(:at_mcp, :keys_dir, value)
          :error -> Application.delete_env(:at_mcp, :keys_dir)
        end
      end)

      # Other processes can log the same line, and accounts other tests left
      # behind are each said once too: only this process's lines about this
      # account count.
      log =
        ExUnit.CaptureLog.capture_log([metadata: [:pid]], fn ->
          state =
            InboxTokens.initial(
              running: fn -> InboxTokens.with_key_or_sign_in([{:agent, ctx.effects}]) end
            )

          assert {:noreply, state} = InboxTokens.handle_info({:inbox_now, did, 1}, state)
          assert {:noreply, state} = InboxTokens.handle_info(:vouch, state)
          assert {:noreply, _} = InboxTokens.handle_info({:inbox_now, did, 1}, state)
        end)

      # Said once while the folder stays unreadable, not at every look.
      mine = "pid=#{:erlang.pid_to_list(self())} "

      said =
        log
        |> String.split("\n")
        |> Enum.count(&(&1 =~ mine and &1 =~ "the login key of #{did} can't be read"))

      assert said == 1
    end

    # Whatever a step raises, the process keeps running, and the next pass
    # comes as due. (This describe has Spaces on and the helper running, so
    # the pass looks at the accounts at all.)
    test "a step that raises is logged and skipped; the inbox tokens keep running" do
      alias AtMcp.Spaces.InboxTokens
      name = :"inbox_tokens_#{System.unique_integer([:positive])}"
      me = self()

      running = fn ->
        send(me, :looked)
        raise File.Error, reason: :enoent, action: "change mode for", path: "/gone/keys"
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, pid} =
            InboxTokens.start_link(name: name, running: running, first_ms: 10, every_ms: 50)

          send(pid, {:inbox_now, "did:plc:nobody", 1})
          for _ <- 1..3, do: assert_receive(:looked, 1_000)
          assert Process.alive?(pid)
          assert Process.whereis(name) == pid
          GenServer.stop(pid)
        end)

      assert log =~ "skipped, tried again at the next pass"
      assert log =~ "/gone/keys"
    end

    # The same through the pass alone, with the accounts handed to it: a
    # pass after a new session doesn't wait out the backoff either.
    test "a pass after a new session makes a missing inbox, whatever the backoff", ctx do
      alias AtMcp.Spaces.InboxTokens
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      accounts = [{:agent, ctx.effects}]
      ensures = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "inbox.ensure")) end

      File.write!(ctx.fixture, Jason.encode!(%{inbox_ensure_pending: true}))
      state = InboxTokens.initial(retry_first_ms: 80_000)
      {%{agent: :no_inbox}, state} = InboxTokens.vouch_all(state, accounts)
      tried = ensures.()

      File.write!(ctx.fixture, Jason.encode!(%{}))
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      state = %{state | renewed: MapSet.put(state.renewed, did)}
      {last, _state} = InboxTokens.vouch_all(state, accounts)
      assert last.agent in [:reader, :tokens]
      assert ensures.() == tried + 1
    end

    # A retry whose timer fired just before a new session tried at once is
    # dropped when it arrives: no account has two retries running.
    test "a retry overtaken by a new session's attempt is dropped", ctx do
      alias AtMcp.Spaces.InboxTokens
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      accounts = [{:agent, ctx.effects}]
      File.write!(ctx.fixture, Jason.encode!(%{inbox_ensure_pending: true}))
      state = InboxTokens.initial(running: fn -> accounts end, retry_first_ms: 50)
      {_, state} = InboxTokens.vouch_all(state)
      assert_receive {:prepare, :agent, _tag} = stale, 1_000

      # The new session's attempt fails too: one retry, its own.
      {:noreply, state} = InboxTokens.handle_info({:inbox_now, did, 1}, state)
      assert %{timer: live, tag: tag} = state.retries.agent
      {:noreply, state} = InboxTokens.handle_info(stale, state)
      assert %{timer: ^live, tag: ^tag} = state.retries.agent
      assert is_integer(Process.read_timer(live))
    end

    # The account may not be listed yet when its sign-in tells of the new
    # session: it is looked for again, a few times, then left to the pass.
    test "a new session's account not yet running is looked for again, a few times" do
      alias AtMcp.Spaces.InboxTokens
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      state = InboxTokens.initial(running: fn -> [] end)
      {:noreply, state} = InboxTokens.handle_info({:inbox_now, did, 2}, state)
      assert_receive {:inbox_now, ^did, 1}, 2_000
      {:noreply, state} = InboxTokens.handle_info({:inbox_now, did, 1}, state)
      refute_receive {:inbox_now, ^did, _}, 1_500
      assert state.modes == %{}
      assert state.retries == %{}
    end

    test "a missing inbox is made with its reader and registered, and its notice waits for get_group_invites",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # No inbox, so no group could invite this account yet. get_group_invites
      # is a read: it makes nothing, lists no invites, and says the inbox
      # comes shortly.
      assert {:error, %AtMcp.Effects.Failure{detail: "SpaceNotFound"}} =
               AtMcp.Effects.spaces(ctx.effects, :vouch_inbox, [])

      assert {:ok, before} = AtMcp.Effects.spaces(ctx.effects, :list_group_invites, [])
      assert before.inbox == nil
      assert before.inbox_note =~ "will be created shortly"
      assert before.invites == []
      refute "inbox.ensure" in Enum.map(calls(ctx.log), & &1["method"])
      assert AtMcp.Effects.quota_status(ctx.effects).used == 0

      # InboxTokens' first pass for the account makes it.
      assert :ok = AtMcp.Spaces.InboxTokens.prepare(ctx.effects)
      assert_receive {:request, :post, url, _, _}, 5_000
      assert url =~ "town.delve.notification.registerSpace"
      assert "inbox.ensure" in Enum.map(calls(ctx.log), & &1["method"])

      # And tokens for it follow, as the second path.
      assert {:ok, %{status: _}} = AtMcp.Effects.spaces(ctx.effects, :vouch_inbox, [])

      # The account hears of its reader the first time it looks, in
      # get_notifications or get_group_invites, and once.
      assert {:ok, %{notice: notice}} = AtMcp.Effects.list_notifications(ctx.effects)
      assert notice =~ "listed reader of this account's invite inbox"
      assert {:ok, page} = AtMcp.Effects.list_notifications(ctx.effects)
      refute Map.has_key?(page, :notice)

      :persistent_term.put(
        {AtMcp.Spaces, :owed_notice, "did:plc:oauthagentxxxxxxxxxxxxxx"},
        notice
      )

      assert {:ok, %{notice: notice}} = AtMcp.Effects.spaces(ctx.effects, :list_group_invites, [])
      assert notice =~ "listed reader of this account's invite inbox"
      assert {:ok, again} = AtMcp.Effects.spaces(ctx.effects, :list_group_invites, [])
      refute Map.has_key?(again, :notice)
      assert again.notifications == "registered"
      refute Map.has_key?(again, :inbox_note)
    end

    test "an inbox the AppView reads as a listed member is registered at start, on a new session and every 30 minutes, and handed tokens too",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_register_status) end)
      accounts = [{:agent, ctx.effects}]
      tokens = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "space.delegationToken")) end
      drain = fn -> receive_all_registers(0) end

      # The first pass makes the inbox with its reader and registers it (and
      # the account's group's members space: the stand-in group host has one).
      # (Its token registers too: 2 as a member, 1 with the token.) Beside
      # it, the agent inbox is made, open to writes by anyone, and registered
      # once, so agents' requests and notices reach the notifications.
      {last, state} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      assert last == %{agent: :reader}
      assert drain.() == 4

      assert [%{"publicWrite" => true, "policy" => "member"}] =
               for(
                 %{
                   "method" => "space.create",
                   "params" => %{"type" => "town.delve.agent.inbox"} = p
                 } <-
                   calls(ctx.log),
                 do: p
               )

      # A token too: that the AppView recorded the inbox doesn't show it
      # reads it.
      assert tokens.() == 1

      # Passes within the keep-alive and the token's 8 minutes send nothing.
      {last, state} = InboxTokens.vouch_all(state, accounts)
      assert last == %{agent: :reader}
      assert drain.() == 0
      assert tokens.() == 1

      # A session established anew registers it again, with a token at once.
      state = %{state | renewed: MapSet.put(state.renewed, "did:plc:oauthagentxxxxxxxxxxxxxx")}
      {last, state} = InboxTokens.vouch_all(state, accounts)
      assert last == %{agent: "registered"}
      assert drain.() == 3

      # So does the keep-alive, 30 minutes on.
      state = put_in(state.modes.agent.at, state.modes.agent.at - InboxTokens.keepalive_ms())
      {%{agent: "registered"}, state} = InboxTokens.vouch_all(state, accounts)
      assert drain.() == 1
      given = tokens.()

      # Tokens go on at most every 8 minutes, whatever the AppView answers.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, "disabled")
      state = put_in(state.modes.agent.at, state.modes.agent.at - InboxTokens.keepalive_ms())
      state = update_in(state.modes.agent.token_at, &(&1 - InboxTokens.token_ms()))
      {_, state} = InboxTokens.vouch_all(state, accounts)
      assert tokens.() == given + 1
      {_, state} = InboxTokens.vouch_all(state, accounts)
      assert tokens.() == given + 1
      state = update_in(state.modes.agent.token_at, &(&1 - InboxTokens.token_ms()))
      {_, _state} = InboxTokens.vouch_all(state, accounts)
      assert tokens.() == given + 2
    end

    # The AppView after #528 reads an inbox only with its owner's grant (or
    # a client token), never as a listed member, and asks one grant for
    # both of an agent's inboxes. at_mcp registers the inbox, and so meets
    # the grant request and approves it, at every start (a reload is a
    # start), on every new session and at the 30-minute keep-alive: not
    # only when the inbox is made.
    test "the inbox is registered again, and the AppView's grant asked and approved again, at every start, new session and keep-alive",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_register_status) end)
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      key = AtMcp.Spaces.key_path(did)
      File.mkdir_p!(Path.dirname(key))
      File.write!(key, "{}")
      on_exit(fn -> File.rm(key) end)

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{
          status: "grantNeeded",
          requestUri: "urn:req:inbox",
          authorizationUrl:
            "https://pds.invalid/oauth/authorize?client_id=x&request_uri=urn:req:inbox"
        }
      ])

      accounts = [{:agent, ctx.effects}]

      approvals = fn ->
        calls(ctx.log)
        |> Enum.filter(&(&1["method"] == "oauth.approveFor"))
        |> Enum.map(& &1["params"]["scopes"])
      end

      both = [
        "atproto space:org.atgrp.inbox?authority=self&action=read",
        "atproto space:org.atgrp.inbox?authority=self&action=read space:town.delve.agent.inbox?authority=self&action=read"
      ]

      registered = fn -> receive_all_registers(0) end

      # A start.
      {_, state} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      assert registered.() >= 1
      after_start = approvals.()
      assert after_start != []
      assert Enum.all?(after_start, &(&1 == both))

      # A pass within the keep-alive asks nothing.
      {_, state} = InboxTokens.vouch_all(state, accounts)
      assert registered.() == 0
      assert length(approvals.()) == length(after_start)

      # A session established anew.
      state = %{state | renewed: MapSet.put(state.renewed, did)}
      {_, state} = InboxTokens.vouch_all(state, accounts)
      assert registered.() >= 1
      after_renewal = approvals.()
      assert length(after_renewal) > length(after_start)

      # The keep-alive, 30 minutes on.
      state = put_in(state.modes.agent.at, state.modes.agent.at - InboxTokens.keepalive_ms())
      {_, _state} = InboxTokens.vouch_all(state, accounts)
      assert registered.() >= 1
      after_keepalive = approvals.()
      assert length(after_keepalive) > length(after_renewal)

      # A reload: at_mcp starts again with the same state.
      {_, _} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      assert registered.() >= 1
      assert length(approvals.()) > length(after_keepalive)
      assert Enum.all?(approvals.(), &(&1 == both))
    end

    test "an inbox whose owner removed the AppView gets tokens, and the reader isn't added again",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      accounts = [{:agent, ctx.effects}]
      tokens = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "space.delegationToken")) end

      {%{agent: :reader}, _} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      # Tokens go to a listed reader too.
      given = tokens.()

      # The owner takes the AppView off its inbox; at_mcp starts again.
      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.members.remove", %{
          did: "did:plc:oauthagentxxxxxxxxxxxxxx",
          space: "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/org.atgrp.inbox/self",
          members: ["did:web:api.delve.town"]
        })

      {%{agent: :tokens}, state} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      assert tokens.() == given + 1
      {%{agent: :tokens}, _} = InboxTokens.vouch_all(state, accounts)
      assert tokens.() == given + 1

      # Not added back.
      session =
        AtMcp.Spaces.Login.session(
          elem(AtMcp.Spaces.Login.credentials("did:plc:oauthagentxxxxxxxxxxxxxx"), 1),
          "agent.test"
        )

      assert {:ok, _space, "off", nil} = AtMcp.Spaces.ensure_inbox(session)
    end

    test "a group with the AppView as a member is registered once, with no group tokens; one without gets tokens at most every 8 minutes",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_appview_member) end)
      accounts = [{:agent, ctx.effects}]

      group_tokens = fn ->
        Enum.count(
          calls(ctx.log),
          &(&1["method"] == "space.delegationToken" and
              &1["params"]["space"] =~ "did:plc:groupxxxxxxxxxxxxxxxxxxx")
        )
      end

      # The AppView is a member: the members space is registered at the
      # first pass (beside the inbox), then nothing.
      # (Plus the inbox's own token, which registers too, and the agent
      # inbox, registered once at start.)
      {_, state} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      assert receive_all_registers(0) == 4
      assert group_tokens.() == 0
      {_, state} = InboxTokens.vouch_all(state, accounts)
      assert receive_all_registers(0) == 0

      # A new session registers it again (and the inbox's token).
      state = %{state | renewed: MapSet.put(state.renewed, "did:plc:oauthagentxxxxxxxxxxxxxx")}
      {_, _state} = InboxTokens.vouch_all(state, accounts)
      assert receive_all_registers(0) == 3
      assert group_tokens.() == 0

      # A group without the AppView: a token for its members space and its
      # feed at once, then none within 8 minutes, then the next.
      Application.put_env(:at_mcp, :spaces_session_test_appview_member, false)
      {_, state} = InboxTokens.vouch_all(InboxTokens.initial(), accounts)
      assert group_tokens.() == 2
      {_, state} = InboxTokens.vouch_all(state, accounts)
      assert group_tokens.() == 2

      state =
        update_in(
          state.groups.agent.groups["did:plc:groupxxxxxxxxxxxxxxxxxxx"].token_at,
          &(&1 - InboxTokens.token_ms())
        )

      {_, _state} = InboxTokens.vouch_all(state, accounts)
      assert group_tokens.() == 4
    end

    @tag inbox_readers: []
    test "an inbox without the AppView as reader, once its grant is approved, says invites arrive while at_mcp is stopped too",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_register_status) end)
      key = AtMcp.Spaces.key_path("did:plc:oauthagentxxxxxxxxxxxxxx")
      File.mkdir_p!(Path.dirname(key))
      File.write!(key, "{}")
      on_exit(fn -> File.rm(key) end)

      # No listed reader: invites reach notifications only while at_mcp runs.
      assert {:ok, %{notifications: "off"}} = AtMcp.Spaces.prepare_inbox(session_of())

      # The AppView asks for its read grant with the first token; at_mcp
      # approves it.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{
          status: "grantNeeded",
          requestUri: "urn:req:inbox",
          authorizationUrl:
            "https://pds.invalid/oauth/authorize?client_id=x&request_uri=urn:req:inbox"
        },
        %{status: "registered"}
      ])

      assert {:ok, %{status: "registered"}} = AtMcp.Spaces.vouch_inbox(session_of())
      assert {:ok, listed} = AtMcp.Spaces.list_group_invites(session_of())
      assert listed.notifications == "granted"

      text = AtMcp.Reading.invites(Jason.decode!(Jason.encode!(listed)))
      assert text =~ "through the read grant this account approved"
      refute text =~ "Invites reach get_notifications only while at_mcp runs"
    end

    test "an inbox grant the AppView asks for is approved with the account's key, then registered again",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_register_status) end)

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{
          status: "grantNeeded",
          requestUri: "urn:req:inbox",
          authorizationUrl:
            "https://pds.invalid/oauth/authorize?client_id=x&request_uri=urn:req:inbox"
        },
        %{status: "registered"}
      ])

      # The account's login key, which approves it.
      key = AtMcp.Spaces.key_path("did:plc:oauthagentxxxxxxxxxxxxxx")
      File.mkdir_p!(Path.dirname(key))
      File.write!(key, "{}")
      on_exit(fn -> File.rm(key) end)

      assert {:ok, %{notifications: "registered"}} = AtMcp.Spaces.prepare_inbox(session_of())
      assert receive_all_registers(0) == 2

      [approve] = Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.approveFor"))
      appview = AtMcp.Spaces.appview_client_id()

      assert %{
               "account" => "did:plc:oauthagentxxxxxxxxxxxxxx",
               "clientId" => ^appview,
               "scopes" => [
                 "atproto space:org.atgrp.inbox?authority=self&action=read",
                 "atproto space:org.atgrp.inbox?authority=self&action=read space:town.delve.agent.inbox?authority=self&action=read"
               ],
               "authorizationUrl" =>
                 "https://pds.invalid/oauth/authorize?client_id=x&request_uri=urn:req:inbox"
             } = approve["params"]
    end

    test "grantNeeded is registered all the same: an approval that fails leaves the token's registration standing",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_register_status) end)

      # No login key here, so the inbox grant can't be approved.
      File.rm(AtMcp.Spaces.key_path("did:plc:oauthagentxxxxxxxxxxxxxx"))

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{
          status: "grantNeeded",
          requestUri: "urn:req:inbox",
          authorizationUrl:
            "https://pds.invalid/oauth/authorize?client_id=x&request_uri=urn:req:inbox"
        }
      ])

      assert {:ok, %{notifications: "grantNeeded"}} = AtMcp.Spaces.prepare_inbox(session_of())
      assert {:ok, %{status: "grantNeeded"}} = AtMcp.Spaces.vouch_inbox(session_of())
      assert receive_all_registers(0) == 2
      assert Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.approveFor")) == []
    end

    test "a group grant is approved as a member only when it is the AppView asking for read alone",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # The check runs the protocol's scope parser in the helper, from its
      # source here: without spaces_helper's node_modules every check would
      # read as a refusal, so say that instead.
      case AtMcp.Spaces.Helper.call("scope.readOnlySpaces", %{scope: "atproto", types: []}) do
        {:ok, _} ->
          :ok

        {:error, failure} ->
          flunk(
            "the helper can't load its scope parser (#{failure.message}): run npm ci in spaces_helper"
          )
      end

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_register_status)
        Application.delete_env(:at_mcp, :spaces_session_test_authorization)
      end)

      appview = AtMcp.Spaces.appview_client_id()
      need = %{status: "grantNeeded", requestUri: "urn:req:group"}
      register = fn -> AtMcp.Effects.spaces(ctx.effects, :group_spaces, [[register: true]]) end

      # Another app, or the AppView asking for more than read: nothing approved.
      for asked <- [
            %{
              client: %{clientId: "https://other.example/client.json"},
              requested: [%{scope: "atproto"}]
            },
            %{
              client: %{clientId: appview},
              requested: [%{scope: "atproto"}, %{scope: "include:org.atgrp.authManageAdmin"}]
            },
            # Read beside a write: a substring check took it for read.
            %{
              client: %{clientId: appview},
              requested: [
                %{scope: "atproto"},
                %{scope: "space:town.delve.space.feed?authority=self&action=read&action=create"}
              ]
            },
            # No action at all is read, create, update and delete.
            %{
              client: %{clientId: appview},
              requested: [%{scope: "atproto"}, %{scope: "space:town.delve.space.feed"}]
            },
            # Another space type than the notifications read.
            %{
              client: %{clientId: appview},
              requested: [%{scope: "atproto"}, %{scope: "space:org.atgrp.meta?action=read"}]
            },
            # Asks for read, but the host would grant more.
            %{
              client: %{clientId: appview},
              requested: [
                %{scope: "atproto"},
                %{scope: "space:org.atgrp.members?authority=self&action=read"}
              ],
              groups: [
                %{
                  did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                  granted: [
                    %{scope: "space:org.atgrp.members?authority=self&action=read&manage=update"}
                  ]
                }
              ]
            }
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_register_status, [
          need,
          %{status: "registered"}
        ])

        Application.put_env(:at_mcp, :spaces_session_test_authorization, asked)
        _ = register.()
        refute_received {:approved, _}
      end

      # The AppView, for read alone: approved for the group.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        need,
        %{status: "registered"}
      ])

      Application.put_env(:at_mcp, :spaces_session_test_authorization, %{
        client: %{clientId: appview},
        requested: [
          %{scope: "atproto"},
          %{scope: "space:org.atgrp.members?authority=self&action=read"},
          %{scope: "space:town.delve.space.feed?authority=self&action=read"}
        ]
      })

      # Any member approves it, as group-host's console lets any member
      # (narrowed to that member's roles), and as any member reconnects it.
      Application.put_env(:at_mcp, :spaces_session_test_roles, ["member"])
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_roles) end)

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        need,
        %{status: "registered"}
      ])

      _ = register.()

      assert_receive {:approved,
                      %{
                        "requestUri" => "urn:req:group",
                        "group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx"
                      }},
                     5_000
    end

    # A feed longer than a page: every post is reachable, page by page, each
    # once, newest first, and the last page gives no cursor.
    test "a group's feed pages with a cursor through every post", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      col = AtMcp.Network.collection(:post)
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"

      posts =
        for i <- 1..7 do
          rkey = "3kp#{i}"

          %{
            "repo" => me,
            "collection" => col,
            "rkey" => rkey,
            "uri" => "#{feed}/#{me}/#{col}/#{rkey}",
            "cid" => "bafy#{rkey}",
            "valid" => true,
            "record" => %{"text" => "post #{i}", "createdAt" => "2026-11-28T10:0#{i}:00.000Z"}
          }
        end

      File.write!(ctx.fixture, Jason.encode!(%{all: %{feed => posts}}))

      read = fn cursor -> AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, 3, cursor]) end

      assert {:ok, %{items: first, cursor: c1}} = read.(nil)
      assert is_binary(c1)
      assert {:ok, %{items: second, cursor: c2}} = read.(c1)
      assert is_binary(c2)
      assert {:ok, %{items: last, cursor: nil}} = read.(c2)

      texts = Enum.map(first ++ second ++ last, & &1.text)
      assert texts == for(i <- 7..1//-1, do: "post #{i}")
      assert length(last) == 1

      assert {:error, %AtMcp.Effects.Failure{} = bad} = read.("not a cursor")
      assert inspect(bad) =~ "cursor"

      # Opaque: a cursor names no post. The first page ends at post 5, whose
      # URI and time aren't in it, encoded or not (a withheld post at the
      # boundary would show nothing either).
      raw = Base.url_decode64!(c1, padding: false)

      for text <- [c1, raw],
          leak <- ["3kp5", "2026-11-28T10:05", me, feed] do
        refute String.contains?(text, leak), "the cursor carries #{leak}"
      end

      # It opens only for the feed it was given for, and not if changed.
      other = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/other"

      assert {:error, %AtMcp.Effects.Failure{}} =
               AtMcp.Effects.spaces(ctx.effects, :space_feed, [other, 3, c1])

      <<first, rest::binary>> = raw
      tampered = Base.url_encode64(<<Bitwise.bxor(first, 1)>> <> rest, padding: false)
      assert {:error, %AtMcp.Effects.Failure{}} = read.(tampered)
    end

    # As group-host's moderation and the web app's moderation read it: only
    # the group's own `!takedown` labels count. A taken-down post that has
    # replies stays as a placeholder, without its text.
    test "a group's feed leaves out what its moderators took down, and names a removed post with replies",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      members = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self"
      col = AtMcp.Network.collection(:post)
      uri = fn repo, rkey -> "#{feed}/#{repo}/#{col}/#{rkey}" end

      post = fn rkey, repo, at, extra ->
        %{
          "repo" => repo,
          "collection" => col,
          "rkey" => rkey,
          "uri" => uri.(repo, rkey),
          "cid" => "bafy#{rkey}",
          "valid" => true,
          "record" => Map.merge(%{"text" => "secret #{rkey}", "createdAt" => at}, extra)
        }
      end

      label = fn repo, target, cid ->
        %{
          "repo" => repo,
          "collection" => "com.atproto.label.record",
          "rkey" => "l" <> Integer.to_string(:erlang.phash2({target, cid})),
          "valid" => true,
          "record" =>
            Map.reject(
              %{"val" => "!takedown", "uri" => target, "cid" => cid},
              &is_nil(elem(&1, 1))
            )
        }
      end

      taken = uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k1")
      edited = uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k6")
      gone = uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k8")

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              post.("3k1", "did:plc:friendxxxxxxxxxxxxxxxxxx", "2026-11-28T10:01:00.000Z", %{}),
              post.("3k2", "did:plc:oauthagentxxxxxxxxxxxxxx", "2026-11-28T10:02:00.000Z", %{
                "reply" => %{"root" => %{"uri" => taken}, "parent" => %{"uri" => taken}}
              }),
              post.("3k3", "did:plc:badxxxxxxxxxxxxxxxxxxxxx", "2026-11-28T10:03:00.000Z", %{}),
              post.("3k4", "did:plc:friendxxxxxxxxxxxxxxxxxx", "2026-11-28T10:04:00.000Z", %{}),
              post.("3k5", "did:plc:oauthagentxxxxxxxxxxxxxx", "2026-11-28T10:05:00.000Z", %{}),
              # A version taken down, then edited (its cid now bafy3k6), then
              # replied to: the post as it is now shows.
              post.("3k6", "did:plc:friendxxxxxxxxxxxxxxxxxx", "2026-11-28T10:06:00.000Z", %{}),
              post.("3k7", "did:plc:oauthagentxxxxxxxxxxxxxx", "2026-11-28T10:07:00.000Z", %{
                "reply" => %{"root" => %{"uri" => edited}, "parent" => %{"uri" => edited}}
              }),
              # A reply to a post taken down and since deleted.
              post.("3k9", "did:plc:oauthagentxxxxxxxxxxxxxx", "2026-11-28T10:09:00.000Z", %{
                "reply" => %{"root" => %{"uri" => gone}, "parent" => %{"uri" => gone}}
              }),
              label.("did:plc:groupxxxxxxxxxxxxxxxxxxx", taken, nil),
              label.(
                "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                uri.("did:plc:oauthagentxxxxxxxxxxxxxx", "3k5"),
                nil
              ),
              label.("did:plc:groupxxxxxxxxxxxxxxxxxxx", edited, "bafyolder"),
              label.("did:plc:groupxxxxxxxxxxxxxxxxxxx", gone, nil),
              # Not the group's: counts for nothing.
              label.(
                "did:plc:friendxxxxxxxxxxxxxxxxxx",
                uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k4"),
                nil
              )
            ],
            members => [
              label.("did:plc:groupxxxxxxxxxxxxxxxxxxx", "did:plc:badxxxxxxxxxxxxxxxxxxxxx", nil)
            ]
          }
        })
      )

      assert {:ok, %{items: items}} = AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, nil])
      by = Map.new(items, &{&1.uri || &1.ref, &1})
      ref = AtMcp.Spaces.hidden_ref(taken)

      refute Map.has_key?(by, uri.("did:plc:badxxxxxxxxxxxxxxxxxxxxx", "3k3"))
      assert Map.has_key?(by, uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k4"))
      assert Map.has_key?(by, uri.("did:plc:oauthagentxxxxxxxxxxxxxx", "3k2"))
      # The removed post with a reply: a placeholder by its reference alone,
      # which the reply names as its parent.
      assert %{removed_by: "G", uri: nil, author: nil, author_did: nil} = by[ref]
      assert by[uri.("did:plc:oauthagentxxxxxxxxxxxxxx", "3k2")].reply_to == ref
      # A version taken down, the post edited since: it shows as it is now,
      # and nothing reads "Removed" in its place.
      assert by[edited].text =~ "secret 3k6"
      refute Map.has_key?(by, AtMcp.Spaces.hidden_ref(edited))
      # One taken down and since deleted, with a reply: a placeholder.
      assert %{removed_by: "G"} = by[AtMcp.Spaces.hidden_ref(gone)]

      # A placeholder carries no time, but keeps its place in the feed's
      # order: newest first, as it was decided.
      assert is_nil(by[ref].indexed_at)
      order = Enum.map(items, &(&1.uri || &1.ref))
      at = &Enum.find_index(order, fn x -> x == &1 end)
      # The removed 10:01 post sits after the 10:02 reply to it, and last.
      assert at.(uri.("did:plc:oauthagentxxxxxxxxxxxxxx", "3k2")) < at.(ref)
      assert at.(ref) == length(order) - 1 or at.(AtMcp.Spaces.hidden_ref(gone)) > at.(ref)

      # Nowhere in the whole payload, nested fields included: the removed
      # posts' URIs (their authors' DIDs) or text.
      json = Jason.encode!(items)
      refute json =~ taken
      refute json =~ gone
      refute json =~ "secret 3k1"
      refute json =~ "did:plc:badxxxxxxxxxxxxxxxxxxxxx"

      text = AtMcp.Reading.posts(Jason.decode!(Jason.encode!(%{items: items})))
      assert text =~ ~s(Removed by "G"'s moderators.)
      refute text =~ "secret 3k1"
      refute text =~ "secret 3k3"
      refute text =~ taken

      # get_thread reads the same records: the taken-down post never shows,
      # whether it's the post asked for or the parent of a reply.
      reply = uri.("did:plc:oauthagentxxxxxxxxxxxxxx", "3k2")

      for at <- [taken, reply] do
        assert {:ok, thread} = AtMcp.Effects.get_thread(ctx.effects, at)
        shown = AtMcp.Reading.thread(Jason.decode!(Jason.encode!(thread)))
        assert shown =~ ~s(Removed by "G"'s moderators.)
        refute shown =~ "secret 3k1"
        assert shown =~ "secret 3k2"
        refute Jason.encode!(Map.delete(thread, :context)) =~ taken
      end

      # A post taken down with its author's account isn't there at all.
      assert {:error, _} =
               AtMcp.Effects.get_thread(
                 ctx.effects,
                 uri.("did:plc:badxxxxxxxxxxxxxxxxxxxxx", "3k3")
               )

      # Its author reads that the group took their own post down, where
      # anyone else reads that there is no such post.
      assert {:ok, own} =
               AtMcp.Effects.get_thread(
                 ctx.effects,
                 uri.("did:plc:oauthagentxxxxxxxxxxxxxx", "3k5")
               )

      own_text = AtMcp.Reading.thread(Jason.decode!(Jason.encode!(own)))
      assert own_text =~ ~s(Removed by "G"'s moderators.)
      refute own_text =~ "secret 3k5"
      # Its own post keeps its URI, as its moderation history names it.
      assert own.uri == uri.("did:plc:oauthagentxxxxxxxxxxxxxx", "3k5")
      assert own.own == true
      assert own_text =~ "Your post #{uri.("did:plc:oauthagentxxxxxxxxxxxxxx", "3k5")}"

      # A hidden post's reference names nothing to read.
      assert {:error, {:invalid_argument, "uri", _}} =
               AtMcp.Effects.get_thread(ctx.effects, AtMcp.Spaces.hidden_ref(taken))
    end

    # The town AppView's notification of a group post carries a preview of
    # its text from when it was made: a post the group's moderators took
    # down since keeps none of it, as the feed and the thread show it.
    test "a group post's notification keeps no text once the group took it down", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      col = AtMcp.Network.collection(:post)
      taken = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3k1"
      kept = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3k4"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              space_record_of(taken, "bafy3k1"),
              space_record_of(kept, "bafy3k4"),
              %{
                "repo" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                "collection" => "com.atproto.label.record",
                "rkey" => "l1",
                "valid" => true,
                "record" => %{"val" => "!takedown", "uri" => taken}
              }
            ]
          }
        })
      )

      note = fn uri, rkey ->
        %{
          uri: uri,
          cid: "bafy#{rkey}",
          reason: "space-mention",
          isRead: false,
          indexedAt: "2026-11-29T10:00:00.000Z",
          author: %{did: "did:plc:friendxxxxxxxxxxxxxxxxxx", handle: "friend.test", viewer: %{}},
          record: %{
            "$type" => "town.delve.notification.defs#spacePreview",
            space: feed,
            collection: col,
            text: "secret #{rkey} @agent.test",
            createdAt: "2026-11-29T10:00:00.000Z"
          }
        }
      end

      Application.put_env(:at_mcp, :spaces_session_test_notifications, [
        note.(taken, "3k1"),
        note.(kept, "3k4")
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_notifications) end)

      assert {:ok, %{items: items}} = AtMcp.Effects.get_notifications(ctx.effects)
      by = Map.new(items, &{&1[:uri] || &1[:ref], &1})
      ref = AtMcp.Spaces.hidden_ref(taken)
      assert by[ref].removed_by == "G"
      assert Map.keys(by[ref]) |> Enum.sort() == ~w(indexed_at is_read reason ref removed_by)a
      assert by[kept].text =~ "secret 3k4"
      refute Jason.encode!(by[ref]) =~ "friend"

      text = AtMcp.Reading.notifications(Jason.decode!(Jason.encode!(%{items: items})))
      assert text =~ ~s(Removed by "G"'s moderators.)
      refute text =~ "secret 3k1"
      assert text =~ "secret 3k4"
    end

    # As the web app shows a group post (GroupPostModeration): the town's own
    # mute and block, the same for people and agents. A post by someone this
    # account mutes or blocks, or who blocks it, is only a line saying so.
    test "a group post by someone this account mutes or blocks, or who blocks it, is collapsed",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      col = AtMcp.Network.collection(:post)
      uri = fn repo, rkey -> "#{feed}/#{repo}/#{col}/#{rkey}" end

      post = fn rkey, repo, extra ->
        %{
          "repo" => repo,
          "collection" => col,
          "rkey" => rkey,
          "uri" => uri.(repo, rkey),
          "valid" => true,
          "record" =>
            Map.merge(
              %{"text" => "secret #{rkey}", "createdAt" => "2026-11-28T10:00:00.000Z"},
              extra
            )
        }
      end

      muted = uri.("did:plc:mutedxxxxxxxxxxxxxxxxxxx", "3k1")

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              post.("3k1", "did:plc:mutedxxxxxxxxxxxxxxxxxxx", %{}),
              post.("3k2", "did:plc:blockedxxxxxxxxxxxxxxxxx", %{}),
              post.("3k3", "did:plc:blockerxxxxxxxxxxxxxxxxx", %{}),
              post.("3k4", "did:plc:friendxxxxxxxxxxxxxxxxxx", %{
                "reply" => %{"root" => %{"uri" => muted}, "parent" => %{"uri" => muted}}
              })
            ]
          }
        })
      )

      Application.put_env(:at_mcp, :spaces_session_test_profiles, [
        %{did: "did:plc:mutedxxxxxxxxxxxxxxxxxxx", handle: "muted.test", viewer: %{muted: true}},
        %{
          did: "did:plc:blockedxxxxxxxxxxxxxxxxx",
          handle: "blocked.test",
          viewer: %{blocking: "at://did:plc:oauthagentxxxxxxxxxxxxxx/app.bsky.graph.block/1"}
        },
        %{
          did: "did:plc:blockerxxxxxxxxxxxxxxxxx",
          handle: "blocker.test",
          viewer: %{blockedBy: true}
        }
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_profiles) end)

      assert {:ok, %{items: items}} = AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, nil])
      by = Map.new(items, &{&1.uri || &1.ref, &1})
      r = &AtMcp.Spaces.hidden_ref/1
      assert by[r.(muted)].collapsed == "muted"
      assert by[r.(uri.("did:plc:blockedxxxxxxxxxxxxxxxxx", "3k2"))].collapsed == "blocked"
      assert by[r.(uri.("did:plc:blockerxxxxxxxxxxxxxxxxx", "3k3"))].collapsed == "blocked_by"
      assert is_nil(by[r.(muted)][:text]) and is_nil(by[r.(muted)][:author])
      # The visible reply names its muted parent by its reference.
      assert by[uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k4")].reply_to == r.(muted)
      refute Jason.encode!(items) =~ ~r/did:plc:(muted|blocked|blocker)/
      assert by[uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k4")].text =~ "secret 3k4"

      text = AtMcp.Reading.posts(Jason.decode!(Jason.encode!(%{items: items})))
      assert text =~ "Post from someone you muted."
      assert text =~ "Post from someone you blocked."
      assert text =~ "Post from someone who blocked you."
      refute text =~ ~r/secret 3k[123]/
      refute text =~ ~r/muted\.test|blocked\.test|blocker\.test/

      # In a thread too: the reply shows, its muted parent is the line.
      assert {:ok, thread} =
               AtMcp.Effects.get_thread(
                 ctx.effects,
                 uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k4")
               )

      shown = AtMcp.Reading.thread(Jason.decode!(Jason.encode!(thread)))
      assert shown =~ "Post from someone you muted."
      assert shown =~ "secret 3k4"
      refute shown =~ "secret 3k1"
    end

    # What decides a group post (the group's takedowns; this account's mutes
    # and blocks) must be read whole. A read that fails or is cut off, or a
    # profile that didn't come back, decides nothing: the post is withheld,
    # never shown as if it passed.
    test "a group post is withheld when what decides it can't be read whole", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      members = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self"
      col = AtMcp.Network.collection(:post)
      uri = fn repo, rkey -> "#{feed}/#{repo}/#{col}/#{rkey}" end

      post = fn rkey, repo ->
        %{
          "repo" => repo,
          "collection" => col,
          "rkey" => rkey,
          "uri" => uri.(repo, rkey),
          "cid" => "bafy#{rkey}",
          "valid" => true,
          "record" => %{"text" => "secret #{rkey}", "createdAt" => "2026-11-28T10:00:00.000Z"}
        }
      end

      posts = [
        post.("3k1", "did:plc:friendxxxxxxxxxxxxxxxxxx"),
        post.("3k2", "did:plc:strangerxxxxxxxxxxxxxxxx"),
        post.("3k3", "did:plc:noviewerxxxxxxxxxxxxxxxx")
      ]

      # The no-viewer author's profile comes back, without this account's
      # view of them; the stranger's doesn't come back at all.
      Application.put_env(:at_mcp, :spaces_session_test_profiles, [
        %{did: "did:plc:noviewerxxxxxxxxxxxxxxxx", handle: "noviewer.test"}
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_profiles) end)

      read = fn fixture ->
        File.write!(ctx.fixture, Jason.encode!(Map.merge(%{all: %{feed => posts}}, fixture)))

        assert {:ok, %{items: items}} =
                 AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, nil])

        {items, AtMcp.Reading.posts(Jason.decode!(Jason.encode!(%{items: items})))}
      end

      # The members space (account takedowns) refused, as to a former
      # member, or cut off past the read's limit: every post withheld.
      for {fixture, why} <- [
            {%{deny: [members]}, "unreadable"},
            {%{more: [members]}, "too_large"},
            {%{more: [feed]}, "too_large"}
          ] do
        {items, text} = read.(fixture)
        assert Enum.all?(items, &(&1.withheld_why == why)), inspect(fixture)

        if why == "too_large",
          do: assert(text =~ "this group is too large to check here")

        assert Enum.all?(items, &(&1.withheld == "unknown")), inspect(fixture)
        assert length(items) == 3
        refute Jason.encode!(items) =~ ~r/did:plc:(friend|stranger|noviewer)|secret/
        assert text =~ "Withheld: "
        refute text =~ "secret"
      end

      # Whole reads, but the stranger's profile didn't come back (only the
      # friend's did): their post is withheld, the friend's shown.
      {items, text} = read.(%{})
      by = Map.new(items, &{&1.uri || &1.ref, &1})
      assert by[uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3k1")].text =~ "secret 3k1"

      assert by[AtMcp.Spaces.hidden_ref(uri.("did:plc:strangerxxxxxxxxxxxxxxxx", "3k2"))].withheld_why ==
               "profile"

      # A profile without a viewer decides nothing either.
      assert by[AtMcp.Spaces.hidden_ref(uri.("did:plc:noviewerxxxxxxxxxxxxxxxx", "3k3"))].withheld_why ==
               "profile"

      refute Jason.encode!(items) =~ ~r/stranger|noviewer/
      refute text =~ ~r/secret 3k[23]/
    end

    # A notification's preview of a group post is shown only when that
    # group's spaces could be read whole to check it: for a former member, a
    # refused read, or one group of several that can't be reached, the
    # preview and its author are withheld.
    test "a group post's notification is withheld when its group can't be checked", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      col = AtMcp.Network.collection(:post)
      open = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      left = "at:space/did:plc:leftxxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"

      note = fn space, rkey ->
        %{
          uri: "#{space}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/#{rkey}",
          cid: "bafy#{rkey}",
          reason: "space-post",
          isRead: false,
          indexedAt: "2026-11-29T10:00:00.000Z",
          author: %{did: "did:plc:friendxxxxxxxxxxxxxxxxxx", handle: "friend.test", viewer: %{}},
          record: %{
            "$type" => "town.delve.notification.defs#spacePreview",
            space: space,
            collection: col,
            text: "secret #{rkey}",
            createdAt: "2026-11-29T10:00:00.000Z"
          }
        }
      end

      Application.put_env(:at_mcp, :spaces_session_test_notifications, [
        note.(open, "3k1"),
        note.(left, "3k2")
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_notifications) end)

      check = fn fixture, open_shown? ->
        File.write!(
          ctx.fixture,
          Jason.encode!(
            Map.merge(
              %{
                all: %{
                  open => [
                    space_record_of(
                      "#{open}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3k1",
                      "bafy3k1"
                    )
                  ]
                }
              },
              fixture
            )
          )
        )

        assert {:ok, %{items: items}} = AtMcp.Effects.get_notifications(ctx.effects)
        [first, second] = items
        text = AtMcp.Reading.notifications(Jason.decode!(Jason.encode!(%{items: items})))

        # The group this account left: its feed refused. Withheld, by its
        # reference alone, in the structured result and the text.
        assert second.withheld == "unknown"

        assert Map.keys(second) |> Enum.sort() ==
                 ~w(indexed_at is_read reason ref withheld withheld_why)a

        assert second.withheld_why == "unreadable"
        refute text =~ "secret 3k2"
        assert text =~ "A group post, withheld"

        if open_shown? do
          assert first.text =~ "secret 3k1"
        else
          assert first.withheld == "unknown"
          refute text =~ "secret 3k1"
          refute Jason.encode!(items) =~ "friend"
        end
      end

      # A mixed page: one group readable, the other not.
      check.(%{deny: [left]}, true)
      # The readable group's members space refused too: both withheld.
      check.(
        %{deny: [left, "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self"]},
        false
      )
    end

    # A notification of a group post by someone this account mutes or
    # blocks, or who blocks it, reads as the feed shows the post: one line,
    # no preview, author or URI.
    test "a group post's notification by someone muted or blocked is collapsed", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      col = AtMcp.Network.collection(:post)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed =>
              Enum.map(
                [
                  {"did:plc:mutedxxxxxxxxxxxxxxxxxxx", "3k1"},
                  {"did:plc:blockedxxxxxxxxxxxxxxxxx", "3k2"},
                  {"did:plc:blockerxxxxxxxxxxxxxxxxx", "3k3"},
                  {"did:plc:friendxxxxxxxxxxxxxxxxxx", "3k4"}
                ],
                fn {who, rkey} ->
                  space_record_of("#{feed}/#{who}/#{col}/#{rkey}", "bafy#{rkey}")
                end
              )
          }
        })
      )

      note = fn rkey, who, viewer ->
        %{
          uri: "#{feed}/#{who}/#{col}/#{rkey}",
          cid: "bafy#{rkey}",
          reason: "space-reply",
          isRead: false,
          indexedAt: "2026-11-29T10:00:00.000Z",
          author: %{
            did: who,
            handle: "#{String.replace(who, "did:plc:", "")}.test",
            viewer: viewer
          },
          record: %{
            "$type" => "town.delve.notification.defs#spacePreview",
            space: feed,
            collection: col,
            text: "secret #{rkey}",
            createdAt: "2026-11-29T10:00:00.000Z"
          }
        }
      end

      muted_post = "#{feed}/did:plc:mutedxxxxxxxxxxxxxxxxxxx/#{col}/3k1"

      # The authors as the AppView's profiles say this account sees them.
      Application.put_env(:at_mcp, :spaces_session_test_profiles, [
        %{did: "did:plc:mutedxxxxxxxxxxxxxxxxxxx", handle: "muted.test", viewer: %{muted: true}},
        %{
          did: "did:plc:blockedxxxxxxxxxxxxxxxxx",
          handle: "blocked.test",
          viewer: %{blocking: "at://did:plc:oauthagentxxxxxxxxxxxxxx/app.bsky.graph.block/1"}
        },
        %{
          did: "did:plc:blockerxxxxxxxxxxxxxxxxx",
          handle: "blocker.test",
          viewer: %{blockedBy: true}
        }
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_profiles) end)

      friend_reply =
        note.("3k4", "did:plc:friendxxxxxxxxxxxxxxxxxx", %{})
        |> Map.put(:reasonSubject, muted_post)
        |> put_in([:record, :reply], %{
          root: %{uri: "#{feed}/did:plc:blockedxxxxxxxxxxxxxxxxx/#{col}/3k2"},
          parent: %{uri: muted_post}
        })

      Application.put_env(:at_mcp, :spaces_session_test_notifications, [
        note.("3k1", "did:plc:mutedxxxxxxxxxxxxxxxxxxx", %{muted: true}),
        note.("3k2", "did:plc:blockedxxxxxxxxxxxxxxxxx", %{
          blocking: "at://did:plc:oauthagentxxxxxxxxxxxxxx/app.bsky.graph.block/1"
        }),
        note.("3k3", "did:plc:blockerxxxxxxxxxxxxxxxxx", %{blockedBy: true}),
        friend_reply
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_notifications) end)

      assert {:ok, %{items: [muted, blocked, blocker, friend]}} =
               AtMcp.Effects.get_notifications(ctx.effects)

      assert {muted.collapsed, blocked.collapsed, blocker.collapsed} ==
               {"muted", "blocked", "blocked_by"}

      for hidden <- [muted, blocked, blocker] do
        assert Map.keys(hidden) |> Enum.sort() == ~w(collapsed indexed_at is_read reason ref)a
      end

      assert friend.text =~ "secret 3k4"
      # The friend's reply names its parent, by someone this account mutes,
      # by reference: the muted author's DID is nowhere in it.
      assert friend.reply_parent_uri == AtMcp.Spaces.hidden_ref(muted_post)
      # Its root, by someone this account blocks: by reference too.
      assert friend.reply_root_uri ==
               AtMcp.Spaces.hidden_ref("#{feed}/did:plc:blockedxxxxxxxxxxxxxxxxx/#{col}/3k2")

      refute Jason.encode!(friend) =~ ~r/did:plc:(muted|blocked)/
      json = Jason.encode!([muted, blocked, blocker])
      refute json =~ ~r/secret|did:plc:(muted|blocked|blocker)/

      text =
        AtMcp.Reading.notifications(
          Jason.decode!(Jason.encode!(%{items: [muted, blocked, blocker, friend]}))
        )

      assert text =~ "Post from someone you muted."
      assert text =~ "Post from someone you blocked."
      assert text =~ "Post from someone who blocked you."
      refute text =~ ~r/secret 3k[123]/
    end

    # A group post or reply by an account that isn't a member (never was, or
    # left) is refused before it is sent: no slot taken, nothing sent.
    test "a non-member's post or reply in a group's feed is refused before a write slot", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      # A group the group host doesn't list among this account's.
      feed = "at:space/did:plc:notminexxxxxxxxxxxxxxxxx/town.delve.space.feed/general"

      assert {:error, %AtMcp.Effects.Failure{detail: :not_a_member, message: said}} =
               AtMcp.Effects.post(ctx.effects, "hello", space: feed)

      assert said =~ "so it can't post in its space: nothing was sent"

      # A like or a repost of a post there too: refused before a slot.
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      assert {:error, %AtMcp.Effects.Failure{detail: :not_a_member}} =
               AtMcp.Effects.repost(ctx.effects, post, "bafy")

      assert {:error, %AtMcp.Effects.Failure{detail: :not_a_member}} =
               AtMcp.Effects.like(ctx.effects, post, "bafy")

      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    # A like or repost of a group post is a record in its space: unlike and
    # unrepost with the URI they answered delete it there.
    test "unlike, unrepost and delete_post undo this account's own records in a group's space",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{feed => [space_record_of(post, "bafy")]},
          records: %{post => %{cid: "bafy", value: %{text: "a post"}}}
        })
      )

      assert {:ok, %{uri: like}} = AtMcp.Effects.like(ctx.effects, post, "bafy")
      assert {:ok, %{uri: repost}} = AtMcp.Effects.repost(ctx.effects, post, "bafy")
      assert {:ok, %{uri: mine}} = AtMcp.Effects.post(ctx.effects, "my own", space: feed)

      assert {:ok, %{deleted: [^like]}} = AtMcp.Effects.unlike(ctx.effects, like)
      assert {:ok, %{deleted: [^repost]}} = AtMcp.Effects.unrepost(ctx.effects, repost)
      assert {:ok, %{deleted: [^mine]}} = AtMcp.Effects.delete_post(ctx.effects, mine)

      # Again, or one never made: nothing to undo, and nothing said deleted.
      made_up = String.replace(like, ~r/[^\/]+$/, "3kmadeup")

      for {undo, uri, tool} <- [
            {&AtMcp.Effects.unlike/2, like, "unlike"},
            {&AtMcp.Effects.unrepost/2, repost, "unrepost"},
            {&AtMcp.Effects.unlike/2, made_up, "unlike"},
            {&AtMcp.Effects.delete_post/2, mine, "delete_post"}
          ] do
        assert {:ok, %{deleted: [], unchanged: true} = r} = undo.(ctx.effects, uri)

        assert AtMcp.Reading.written(tool, Jason.decode!(Jason.encode!(r))) =~
                 "Nothing to undo: there is no record at"
      end

      deleted = for %{"method" => "space.records.delete", "params" => p} <- calls(ctx.log), do: p
      assert length(deleted) == 3
      assert hd(deleted)["space"] == feed

      # Only this account's own, and only a like for unlike.
      other =
        String.replace(
          like,
          "did:plc:oauthagentxxxxxxxxxxxxxx",
          "did:plc:friendxxxxxxxxxxxxxxxxxx"
        )

      assert {:error, %AtMcp.Effects.Failure{message: "uri is another account's like" <> _}} =
               AtMcp.Effects.unlike(ctx.effects, other)

      assert {:error, %AtMcp.Effects.Failure{message: "uri must be a like record" <> _}} =
               AtMcp.Effects.unlike(ctx.effects, repost)

      assert {:error, %AtMcp.Effects.Failure{message: "uri is another account's post" <> _}} =
               AtMcp.Effects.delete_post(ctx.effects, post)
    end

    # A like or repost names the post's version now: a cid given must be
    # it. A stale one, while the version now is taken down, is refused, and
    # so is a post that can't be read.
    test "a like or repost checks the post's version now, never a cid it was given", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              space_record_of(post, "bafynow"),
              %{
                "repo" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                "collection" => "com.atproto.label.record",
                "rkey" => "l1",
                "valid" => true,
                "record" => %{"val" => "!takedown", "uri" => post, "cid" => "bafynow"}
              }
            ]
          },
          records: %{post => %{cid: "bafynow", value: %{text: "edited, then taken down"}}}
        })
      )

      # The older version named: the post as it is now is taken down, and
      # that is the answer, not its version.
      assert {:error, %AtMcp.Effects.Failure{detail: :removed_post, message: m}} =
               AtMcp.Effects.like(ctx.effects, post, "bafyold")

      refute m =~ "bafynow"

      # No cid: the version now, which is taken down.
      assert {:error, %AtMcp.Effects.Failure{detail: :removed_post}} =
               AtMcp.Effects.repost(ctx.effects, post, nil)

      # A post that can't be read: refused, nothing sent.
      unread = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k9"

      assert {:error, %AtMcp.Effects.Failure{}} = AtMcp.Effects.like(ctx.effects, unread, "bafy")

      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    # Muting only hides: a muted author's post may be answered. A block, by
    # either account, forbids interaction: refused before a write slot.
    test "a muted author's group post may be liked; a blocked one, either way, can't", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      col = AtMcp.Network.collection(:post)
      post = fn who -> "#{feed}/#{who}/#{col}/3k1" end

      authors =
        ~w(did:plc:mutedxxxxxxxxxxxxxxxxxxx did:plc:blockedxxxxxxxxxxxxxxxxx did:plc:blockerxxxxxxxxxxxxxxxxx)

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{feed => for(a <- authors, do: space_record_of(post.(a), "bafy"))},
          records: Map.new(authors, &{post.(&1), %{cid: "bafy", value: %{text: "a post"}}})
        })
      )

      Application.put_env(:at_mcp, :spaces_session_test_profiles, [
        %{did: "did:plc:mutedxxxxxxxxxxxxxxxxxxx", handle: "muted.test", viewer: %{muted: true}},
        %{
          did: "did:plc:blockedxxxxxxxxxxxxxxxxx",
          handle: "blocked.test",
          viewer: %{blocking: "at://did:plc:oauthagentxxxxxxxxxxxxxx/app.bsky.graph.block/1"}
        },
        %{
          did: "did:plc:blockerxxxxxxxxxxxxxxxxx",
          handle: "blocker.test",
          viewer: %{blockedBy: true}
        }
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_profiles) end)

      assert {:ok, %{uri: _}} =
               AtMcp.Effects.like(ctx.effects, post.("did:plc:mutedxxxxxxxxxxxxxxxxxxx"), nil)

      for who <- ~w(did:plc:blockedxxxxxxxxxxxxxxxxx did:plc:blockerxxxxxxxxxxxxxxxxx),
          write <- [&AtMcp.Effects.like/3, &AtMcp.Effects.repost/3] do
        assert {:error, %AtMcp.Effects.Failure{detail: :blocked, message: m}} =
                 write.(ctx.effects, post.(who), nil)

        assert m =~ "Nothing was sent."
      end

      assert {:error, %AtMcp.Effects.Failure{detail: :blocked}} =
               AtMcp.Effects.reply(
                 ctx.effects,
                 post.("did:plc:blockerxxxxxxxxxxxxxxxxx"),
                 "hello"
               )

      creates = for %{"method" => "space.records.create"} <- calls(ctx.log), do: :ok
      assert length(creates) == 1
    end

    test "a collapse that doesn't say why is refused without claiming a cause" do
      assert AtMcp.Spaces.act_decision({:collapsed, "muted"}) == :ok
      assert AtMcp.Spaces.act_decision(:visible) == :ok

      for unstated <- [{:collapsed, nil}, {:collapsed, "other"}] do
        assert {:error, %AtMcp.Effects.Failure{detail: :not_actionable, message: m}} =
                 AtMcp.Spaces.act_decision(unstated)

        # Refused without claiming a block it has no evidence of.
        assert m == "This account can't act on that post right now. Nothing was sent."
      end

      for {why, says} <- [
            {"blocked", "This account blocks"},
            {"blocked_by", "author blocks this account"}
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :blocked, message: m}} =
                 AtMcp.Spaces.act_decision({:collapsed, why})

        assert m =~ says
      end

      assert {:error, %AtMcp.Effects.Failure{detail: :post_unchecked}} =
               AtMcp.Spaces.act_decision(:unanswered)
    end

    # The post changed between the read of its version and the snapshot its
    # decision came from, and the new version is the one taken down: the
    # older version mustn't read as visible. Read again once, then refused.
    test "a like whose post changed between its reads, to a version taken down, is refused",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          # The snapshot: the post at its new version, which is taken down.
          all: %{
            feed => [
              space_record_of(post, "bafynew"),
              %{
                "repo" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                "collection" => "com.atproto.label.record",
                "rkey" => "l1",
                "valid" => true,
                "record" => %{"val" => "!takedown", "uri" => post, "cid" => "bafynew"}
              }
            ]
          },
          # The record read: still the old version.
          records: %{post => %{cid: "bafyold", value: %{text: "before the edit"}}}
        })
      )

      for write <- [
            fn -> AtMcp.Effects.like(ctx.effects, post, nil) end,
            fn -> AtMcp.Effects.repost(ctx.effects, post, nil) end,
            fn -> AtMcp.Effects.reply(ctx.effects, post, "a reply") end
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :post_changed, message: m}} = write.()
        assert m =~ "nothing was sent"
      end

      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    # The post changes between the first read of its version and the
    # snapshot its decision comes from: it is read once more. Found at the
    # snapshot's version (visible), the like goes on that version; found
    # changed again, it is refused, nothing sent.
    test "a like re-reads a post that changed between its reads, and goes on the version checked",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      snapshot_with = fn reads ->
        File.write!(
          ctx.fixture,
          Jason.encode!(%{
            # The snapshot: the post at its new version, visible.
            all: %{feed => [space_record_of(post, "bafynew")]},
            # Each read of the record, one after another.
            records: %{post => for(cid <- reads, do: %{cid: cid, value: %{text: cid}})}
          })
        )
      end

      # First read old, the re-read at the snapshot's version: liked on it.
      snapshot_with.(["bafyold", "bafynew"])
      assert {:ok, liked} = AtMcp.Effects.like(ctx.effects, post, nil)
      assert liked.subject_cid == "bafynew"
      [create] = for %{"method" => "space.records.create", "params" => p} <- calls(ctx.log), do: p
      assert get_in(create, ["record", "subject", "cid"]) == "bafynew"
    end

    test "a like whose post changes again on its re-read is refused, nothing sent", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{feed => [space_record_of(post, "bafynew")]},
          # Old at the first read, another version still at the re-read.
          records: %{
            post => [
              %{cid: "bafyold", value: %{text: "old"}},
              %{cid: "bafyother", value: %{text: "other"}}
            ]
          }
        })
      )

      assert {:error, %AtMcp.Effects.Failure{detail: :post_changed}} =
               AtMcp.Effects.like(ctx.effects, post, nil)

      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    # A snapshot naming no version of the post checks nothing: refused.
    test "a like is refused when the snapshot gives the post no version", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{feed => [space_record_of(post, nil)]},
          records: %{post => %{cid: "bafy", value: %{text: "a post"}}}
        })
      )

      assert {:error, %AtMcp.Effects.Failure{detail: :post_unchecked}} =
               AtMcp.Effects.like(ctx.effects, post, nil)

      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    # A version the caller named is a precondition: changed in the snapshot,
    # it is refused, never moved onto the new version.
    test "a like naming a version is refused when the post changed, not moved to the new one",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{feed => [space_record_of(post, "bafynew")]},
          records: %{
            post => [
              %{cid: "bafyold", value: %{text: "old"}},
              %{cid: "bafynew", value: %{text: "new"}}
            ]
          }
        })
      )

      assert {:error, %AtMcp.Effects.Failure{detail: :post_changed}} =
               AtMcp.Effects.like(ctx.effects, post, "bafyold")

      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    # A reply's parent, root and languages come from the version checked: a
    # later read at another version is refused, not mixed in.
    test "a reply is built from the parent's version checked, or refused", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      root = fn n ->
        %{
          uri: "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/#{n}",
          cid: n
        }
      end

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{feed => [space_record_of(post, "bafynew")]},
          # Old at the first read, the snapshot's at the re-read, then a
          # third version with another root and languages.
          records: %{
            post => [
              %{
                cid: "bafyold",
                value: %{text: "old", reply: %{root: root.("r1"), parent: root.("r1")}}
              },
              %{
                cid: "bafynew",
                value: %{text: "new", reply: %{root: root.("r2"), parent: root.("r2")}}
              },
              %{
                cid: "bafynewer",
                value: %{
                  text: "newer",
                  langs: ["fr"],
                  reply: %{root: root.("r3"), parent: root.("r3")}
                }
              }
            ]
          }
        })
      )

      assert {:error, %AtMcp.Effects.Failure{detail: :post_changed}} =
               AtMcp.Effects.reply(ctx.effects, post, "a reply")

      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    # Listed, then gone before the delete: nothing to undo, not an error.
    test "a group record deleted between its listing and the delete is nothing to undo", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      assert {:ok, %{uri: mine}} = AtMcp.Effects.post(ctx.effects, "my own", space: feed)
      File.write!(ctx.fixture, Jason.encode!(%{delete_missing: true}))

      assert {:ok, %{deleted: [], unchanged: true}} = AtMcp.Effects.delete_post(ctx.effects, mine)
    end

    # This account's own posts are named by its handle, as everyone else's.
    test "this account's own group post is named by its handle", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      mine = "#{feed}/did:plc:oauthagentxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"
      File.write!(ctx.fixture, Jason.encode!(%{all: %{feed => [space_record_of(mine, "bafy")]}}))

      Application.put_env(:at_mcp, :spaces_session_test_profiles, [
        %{did: "did:plc:oauthagentxxxxxxxxxxxxxx", handle: "agent.test", viewer: %{}}
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_profiles) end)

      assert {:ok, %{items: [own]}} = AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, nil])
      assert own.author == "agent.test"
    end

    # The group's moderators took it down: no like, repost or reply goes to
    # it, and none takes a write slot.
    test "a post the group took down can't be liked, reposted or replied to", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              space_record_of(post, "bafy"),
              %{
                "repo" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                "collection" => "com.atproto.label.record",
                "rkey" => "l1",
                "valid" => true,
                "record" => %{"val" => "!takedown", "uri" => post}
              }
            ]
          },
          records: %{post => %{cid: "bafy", value: %{text: "taken down"}}}
        })
      )

      for write <- [
            fn -> AtMcp.Effects.like(ctx.effects, post, "bafy") end,
            fn -> AtMcp.Effects.repost(ctx.effects, post, "bafy") end,
            fn -> AtMcp.Effects.reply(ctx.effects, post, "a reply") end
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :removed_post, message: m}} = write.()
        assert m =~ "took that post down"
      end

      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
      refute "space.records.create" in Enum.map(calls(ctx.log), & &1["method"])
    end

    # A like or repost made twice is one record: the second is answered as
    # the first, unchanged, and takes no write slot.
    test "a second like or repost of a group post makes no second record", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{AtMcp.Network.collection(:post)}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{feed => [space_record_of(post, "bafy")]},
          records: %{post => %{cid: "bafy", value: %{text: "a post"}}}
        })
      )

      assert {:ok, first} = AtMcp.Effects.repost(ctx.effects, post, "bafy")
      refute first[:unchanged]
      used = AtMcp.Effects.quota_status(ctx.effects).used
      assert {:ok, %{unchanged: true}} = AtMcp.Effects.repost(ctx.effects, post, "bafy")
      assert {:ok, _} = AtMcp.Effects.like(ctx.effects, post, "bafy")
      assert {:ok, %{unchanged: true} = again} = AtMcp.Effects.like(ctx.effects, post, "bafy")
      assert AtMcp.Reading.written("like", Jason.decode!(Jason.encode!(again))) =~ "Already liked"

      creates = for %{"method" => "space.records.create"} <- calls(ctx.log), do: :ok
      assert length(creates) == 2
      assert AtMcp.Effects.quota_status(ctx.effects).used == used
    end

    # Accepting an invite that isn't there asks nothing of the group: asking
    # to join is join_group's.
    test "accept_group_invite with no invite waiting sends nothing", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      state = %{effects: ctx.effects, tools: "full"}

      assert {:ok, %{isError: true} = refused, _} =
               AtMcp.MCP.Server.handle_call_tool(
                 "accept_group_invite",
                 %{"group" => "did:plc:uninvitedxxxxxxxxxxxxxxx"},
                 state
               )

      [%{text: text}] = refused.content
      assert text =~ "No invite from"
      assert text =~ "join_group asks to join"
      refute_received {:joined, _}
    end

    # A removed reply mid-thread keeps its place: the thread above and below
    # it reads through it, from either end.
    test "a removed reply in the middle of a thread keeps its place, from either end", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      col = AtMcp.Network.collection(:post)
      uri = fn rkey -> "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/#{rkey}" end
      [root, mid, leaf] = [uri.("3kr"), uri.("3km"), uri.("3kl")]

      post = fn rkey, parent ->
        %{
          "repo" => "did:plc:friendxxxxxxxxxxxxxxxxxx",
          "collection" => col,
          "rkey" => rkey,
          "uri" => uri.(rkey),
          "cid" => "bafy#{rkey}",
          "valid" => true,
          "record" =>
            Map.merge(
              %{
                "text" => "secret #{rkey}",
                "createdAt" => "2026-11-28T10:00:0#{String.length(rkey)}.000Z"
              },
              if(parent,
                do: %{"reply" => %{"root" => %{"uri" => root}, "parent" => %{"uri" => parent}}},
                else: %{}
              )
            )
        }
      end

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              post.("3kr", nil),
              post.("3km", root),
              post.("3kl", mid),
              %{
                "repo" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                "collection" => "com.atproto.label.record",
                "rkey" => "l1",
                "valid" => true,
                "record" => %{"val" => "!takedown", "uri" => mid}
              }
            ]
          }
        })
      )

      # From the leaf: its parent (the removed reply) one up, the root two up.
      assert {:ok, from_leaf} = AtMcp.Effects.get_thread(ctx.effects, leaf)
      assert from_leaf.parent.ref == AtMcp.Spaces.hidden_ref(mid)
      assert from_leaf.parent.parent.text =~ "secret 3kr"

      for at <- [root, leaf] do
        assert {:ok, thread} = AtMcp.Effects.get_thread(ctx.effects, at)
        text = AtMcp.Reading.thread(Jason.decode!(Jason.encode!(thread)))
        assert text =~ "secret 3kr", at
        assert text =~ "secret 3kl", at
        assert text =~ ~s(Removed by "G"'s moderators.), at
        refute text =~ "secret 3km"
        refute Jason.encode!(Map.delete(thread, :context)) =~ mid
      end
    end

    # A notification's decision is its version's: two rows for one post, one
    # per version, are decided apart; a row naming no version of a post the
    # group took a version of down is unknown; and a group post's row with
    # no space URI is withheld, never passed through.
    test "a group post's notifications are decided by version, and a malformed one is withheld",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      col = AtMcp.Network.collection(:post)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      post = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3k1"

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              space_record_of(post, "bafynew"),
              %{
                "repo" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                "collection" => "com.atproto.label.record",
                "rkey" => "l1",
                "valid" => true,
                "record" => %{"val" => "!takedown", "uri" => post, "cid" => "bafyold"}
              }
            ]
          }
        })
      )

      note = fn uri, cid, text ->
        %{
          uri: uri,
          cid: cid,
          reason: "space-post",
          isRead: false,
          indexedAt: "2026-11-29T10:00:00.000Z",
          author: %{did: "did:plc:friendxxxxxxxxxxxxxxxxxx", handle: "friend.test", viewer: %{}},
          record: %{text: text, createdAt: "2026-11-29T10:00:00.000Z"}
        }
      end

      deleted = "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3kgone"

      reply_to_old =
        note.("#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3kreply", "bafyr", "a reply")
        |> Map.put(:reason, "space-reply")
        |> Map.put(:reasonSubject, post)
        |> Map.put(:record, %{
          text: "a reply",
          createdAt: "2026-11-29T10:00:00.000Z",
          reply: %{root: %{uri: post}, parent: %{uri: post}}
        })

      File.write!(
        ctx.fixture,
        Jason.encode!(
          update_in(
            Jason.decode!(File.read!(ctx.fixture)),
            ["all", feed],
            &[
              space_record_of("#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3kreply", "bafyr")
              | &1
            ]
          )
        )
      )

      # An at:space/ URI that names no record, and a good reply naming one
      # as its parent: decided unknown, never parsed as a post.
      bad_space = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed"

      bad_ref =
        note.(
          "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3kbadref",
          "bafyb",
          "names a malformed parent"
        )
        |> Map.put(:reason, "space-reply")
        |> Map.put(:record, %{
          text: "names a malformed parent",
          createdAt: "2026-11-29T10:00:00.000Z",
          reply: %{root: %{uri: bad_space}, parent: %{uri: bad_space}}
        })

      File.write!(
        ctx.fixture,
        Jason.encode!(
          update_in(
            Jason.decode!(File.read!(ctx.fixture)),
            ["all", feed],
            &[
              space_record_of("#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3kbadref", "bafyb")
              | &1
            ]
          )
        )
      )

      Application.put_env(:at_mcp, :spaces_session_test_notifications, [
        note.(post, "bafyold", "secret old"),
        note.(bad_space, "bafyq", "secret bad space"),
        bad_ref,
        note.(post, "bafynew", "secret new"),
        note.(post, nil, "secret unversioned"),
        note.("at://did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/3k9", "bafyx", "secret malformed"),
        note.(deleted, "bafyd", "secret deleted"),
        Map.update!(
          note.(post, "bafynew", "secret no viewer"),
          :author,
          &Map.delete(&1, :viewer)
        ),
        reply_to_old
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_notifications) end)

      assert {:ok,
              %{items: [old, bad, badref, new, unversioned, malformed, gone, no_viewer, reply]}} =
               AtMcp.Effects.get_notifications(ctx.effects)

      # The malformed row is withheld and the page still reads; the good
      # reply names its malformed parent by reference.
      assert {bad.withheld, bad.withheld_why} == {"unknown", "malformed"}
      assert badref.text == "names a malformed parent"
      assert badref.reply_parent_uri == AtMcp.Spaces.hidden_ref(bad_space)
      refute Jason.encode!(bad) =~ "secret"

      # Deleted by its author: the preview never shows.
      assert {gone.withheld, gone.withheld_why} == {"unknown", "missing"}
      # No author view: mute and block unknown, withheld.
      assert {no_viewer.withheld, no_viewer.withheld_why} == {"unknown", "profile"}
      # A shown reply to a post whose version can't be told (its parent named
      # at no version, a version of it taken down) names it by reference.
      assert reply.text == "a reply"
      assert reply.reply_parent_uri == AtMcp.Spaces.hidden_ref(post)
      refute Jason.encode!([gone, no_viewer, reply]) =~ ~r/secret|3kgone/

      assert old.removed_by == "G"
      assert new.text == "secret new"
      assert unversioned.withheld == "unknown"
      assert malformed.withheld == "unknown"
      json = Jason.encode!([old, unversioned, malformed])
      refute json =~ ~r/secret (old|unversioned|malformed)|did:plc:friendxxxxxxxxxxxxxxxxxx/
    end

    # Redaction follows the decisions, not what renders: with a removed root
    # and a removed reply to it, a visible reply below names neither by
    # URI (their authors' DIDs), in the thread or the feed, structured or
    # text, though the root itself doesn't render.
    test "consecutive removed ancestors are named by reference everywhere below them", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      col = AtMcp.Network.collection(:post)
      uri = fn repo, rkey -> "#{feed}/#{repo}/#{col}/#{rkey}" end
      root = uri.("did:plc:rootauthorxxxxxxxxxxxxxx", "3kr")
      child = uri.("did:plc:childauthorxxxxxxxxxxxxx", "3kc")
      grand = uri.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3kg")

      post = fn repo, rkey, parent ->
        %{
          "repo" => repo,
          "collection" => col,
          "rkey" => rkey,
          "uri" => uri.(repo, rkey),
          "cid" => "bafy#{rkey}",
          "valid" => true,
          "record" =>
            Map.merge(
              %{"text" => "secret #{rkey}", "createdAt" => "2026-11-28T10:00:00.000Z"},
              if(parent,
                do: %{"reply" => %{"root" => %{"uri" => root}, "parent" => %{"uri" => parent}}},
                else: %{}
              )
            )
        }
      end

      label = fn target ->
        %{
          "repo" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          "collection" => "com.atproto.label.record",
          "rkey" => "l" <> Integer.to_string(:erlang.phash2(target)),
          "valid" => true,
          "record" => %{"val" => "!takedown", "uri" => target}
        }
      end

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              post.("did:plc:rootauthorxxxxxxxxxxxxxx", "3kr", nil),
              post.("did:plc:childauthorxxxxxxxxxxxxx", "3kc", root),
              post.("did:plc:friendxxxxxxxxxxxxxxxxxx", "3kg", child),
              label.(root),
              label.(child)
            ]
          }
        })
      )

      assert {:ok, %{items: items}} = AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, nil])
      assert {:ok, thread} = AtMcp.Effects.get_thread(ctx.effects, grand)

      for {what, payload} <- [{:feed, items}, {:thread, Map.delete(thread, :context)}] do
        json = Jason.encode!(payload)
        refute json =~ "rootauthor", "#{what}: #{json}"
        refute json =~ "childauthor", "#{what}: #{json}"
        refute json =~ ~r/secret 3k[rc]/, "#{what}"
        assert json =~ "secret 3kg"
      end

      shown = Map.new(items, &{&1.uri || &1.ref, &1})
      assert shown[grand].reply_to == AtMcp.Spaces.hidden_ref(child)

      text = AtMcp.Reading.thread(Jason.decode!(Jason.encode!(thread)))
      refute text =~ ~r/rootauthor|childauthor|secret 3k[rc]/
      assert text =~ "secret 3kg"
    end

    # #550: one member's server that can't be read took the whole feed down.
    test "a member whose server can't be read is named, and the rest of the group is read",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      group = "did:plc:groupxxxxxxxxxxxxxxxxxxx"
      away = "did:plc:awayxxxxxxxxxxxxxxxxxxxx"
      friend = "did:plc:friendxxxxxxxxxxxxxxxxxx"
      feed = "at:space/#{group}/town.delve.space.feed/general"
      col = AtMcp.Network.collection(:post)
      theirs = "#{feed}/#{away}/#{col}/3k1"
      answer = "#{feed}/#{friend}/#{col}/3k2"
      ref = %{"uri" => theirs, "cid" => "bafyaway"}

      reply =
        answer
        |> space_record_of("bafyanswer")
        |> put_in(["record", "reply"], %{"root" => ref, "parent" => ref})

      gap = %{
        skipped: [
          %{repo: away, host: "https://away.example", error: "host_refused: not public"}
        ]
      }

      File.write!(
        ctx.fixture,
        Jason.encode!(%{all: %{feed => [reply]}, all_gaps: %{feed => gap}})
      )

      state = %{effects: ctx.effects, format: "json"}

      for {tool, arguments} <- [
            {"get_space_feed", %{"space" => feed}},
            {"get_thread", %{"uri" => answer}}
          ] do
        assert {:ok, result, _} = AtMcp.MCP.Server.handle_call_tool(tool, arguments, state)
        refute result[:isError], inspect(result)

        assert [%{"did" => ^away, "host" => "https://away.example", "refused_here" => true}] =
                 result.structuredContent["unread_members"]

        assert Jason.encode!(result.structuredContent) =~ friend

        assert {:ok, %{content: [%{text: text}]}, _} =
                 AtMcp.MCP.Server.handle_call_tool(tool, arguments, %{effects: ctx.effects})

        assert text =~ "at_mcp couldn't read the servers of #{away} (https://away.example)"
      end

      # A post of theirs: not known, which isn't "there is none".
      assert {:error, %AtMcp.Effects.Failure{kind: :indeterminate, detail: :member_unread}} =
               AtMcp.Effects.get_thread(ctx.effects, theirs)

      # Its notification keeps its URI, so two of them stay two (#550).
      other = "#{feed}/#{away}/#{col}/3k3"

      assert {:ok, decided} =
               AtMcp.Effects.spaces(ctx.effects, :taken_down, [
                 [{theirs, "bafyaway"}, {other, nil}]
               ])

      refute Enum.any?(Map.values(decided), &match?({:unknown, "missing"}, &1))

      # A takedown still counts: the group's own records were read.
      label = %{
        "repo" => group,
        "collection" => "com.atproto.label.record",
        "rkey" => "l1",
        "valid" => true,
        "record" => %{"val" => "!takedown", "uri" => theirs}
      }

      File.write!(
        ctx.fixture,
        Jason.encode!(%{all: %{feed => [reply, label]}, all_gaps: %{feed => gap}})
      )

      assert {:ok, decided} =
               AtMcp.Effects.spaces(ctx.effects, :taken_down, [[{theirs, "bafyaway"}]])

      assert {:removed, _} = decided[{theirs, "bafyaway"}]
    end

    # A read checks mute and block (a profile read) only for the posts it
    # shows and those they name, not for every author in the space.
    test "a feed page reads only its own authors' profiles", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
      col = AtMcp.Network.collection(:post)

      posts =
        for {who, n} <- [
              {"did:plc:oldxxxxxxxxxxxxxxxxxxxxx", 1},
              {"did:plc:olderxxxxxxxxxxxxxxxxxxx", 2},
              {"did:plc:friendxxxxxxxxxxxxxxxxxx", 3}
            ] do
          uri = "#{feed}/#{who}/#{col}/3k#{n}"

          put_in(
            space_record_of(uri, "bafy#{n}"),
            ["record", "createdAt"],
            "2026-11-28T10:00:0#{n}.000Z"
          )
        end

      File.write!(ctx.fixture, Jason.encode!(%{all: %{feed => posts}}))
      _ = receive_all()

      assert {:ok, %{items: [only]}} = AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, 1])
      assert only.author_did == "did:plc:friendxxxxxxxxxxxxxxxxxx"

      asked =
        for {:request, _, url, _, _} <- receive_all(),
            String.contains?(url, "getProfiles"),
            do: URI.decode(url)

      assert Enum.any?(asked, &(&1 =~ "did:plc:friendxxxxxxxxxxxxxxxxxx"))
      refute Enum.any?(asked, &(&1 =~ ~r/did:plc:oldxxxxxxxxxxxxxxxxxxxxx/))
    end

    # Every count agrees with the app's: where the AppView serves
    # listGroupUnread, a group's new posts are its count.
    test "a group's new posts are the AppView's own unopened count where it has one", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      Application.put_env(:at_mcp, :spaces_session_test_group_unread, %{
        groups: [%{group: "did:plc:groupxxxxxxxxxxxxxxxxxxx", count: 1}]
      })

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_group_unread) end)

      assert {:ok, %{groups: [g]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      assert g.new_posts == 1 and g.new_posts_since == "unopened, as the app counts"

      assert AtMcp.Reading.groups(Jason.decode!(Jason.encode!(%{groups: [g]}))) =~
               "1 new post you haven't opened, as the app counts them"
    end

    # The founder decides before founding (town_notifications): false, the
    # AppView gets no grant, routine sync never approves a first one, and
    # the group says so; a member's explicit approval undoes it.
    test "founding with town_notifications false grants the AppView nothing, until a member lets it in",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      dir = Path.join(System.tmp_dir!(), "town-choice-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      Application.put_env(:at_mcp, :town_choice_path, Path.join(dir, "town-declined.json"))

      need = %{status: "grantNeeded", requestUri: "urn:req:declined"}
      Application.put_env(:at_mcp, :spaces_session_test_register_status, [need, need, need])

      on_exit(fn ->
        Application.delete_env(:at_mcp, :town_choice_path)
        Application.delete_env(:at_mcp, :spaces_session_test_register_status)
        File.rm_rf!(dir)
      end)

      assert {:ok, made} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{
                   name: "quiet",
                   display_name: "Quiet",
                   join_policy: "invite",
                   town_notifications: false
                 }
               ])

      assert made.appview == %{status: "off"}
      refute_received {:approved, _}
      assert AtMcp.Spaces.TownChoice.declined?("did:plc:newgroupxxxxxxxxxxxxxxxx")

      assert AtMcp.Reading.written("create_group", Jason.decode!(Jason.encode!(made))) =~
               "was given no grant (town_notifications false)"

      # Routine sync for a declined group: the AppView asks, and nothing is
      # approved; get_my_groups says notifications are off.
      :ok = AtMcp.Spaces.TownChoice.decline("did:plc:groupxxxxxxxxxxxxxxxxxxx")

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        need,
        %{status: "registered"}
      ])

      _ = AtMcp.Effects.spaces(ctx.effects, :group_spaces, [[register: true]])
      refute_received {:approved, _}

      assert {:ok, %{groups: [g]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      assert g.town_declined == true

      assert AtMcp.Reading.groups(Jason.decode!(Jason.encode!(%{groups: [g]}))) =~
               "Delvetown notifications: off (declined at founding)"

      :ok = AtMcp.Spaces.TownChoice.allow("did:plc:newgroupxxxxxxxxxxxxxxxx")
      refute AtMcp.Spaces.TownChoice.declined?("did:plc:newgroupxxxxxxxxxxxxxxxx")
    end

    # The AppView's session in a group can lapse (its approving member left,
    # say): members then hear nothing, so get_my_groups says so.
    test "a grant that lapses after start is found by the next keepalive, and an old check is said as old",
         ctx do
      delve(ctx)
      AtMcp.Spaces.Hearing.clear()
      on_exit(&AtMcp.Spaces.Hearing.clear/0)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_register_status) end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      accounts = [{:agent, ctx.effects}]

      lost? = fn ->
        {:ok, %{groups: [g]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [true])
        g[:appview_lost] == true
      end

      # At start the grant is held.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, "registered")
      state = InboxTokens.initial(keepalive_ms: 1)
      {_, state} = InboxTokens.vouch_all(state, accounts)
      refute lost?.()

      # It lapses later: the next keepalive checks the known group again.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{status: "grantNeeded", requestUri: "urn:req:later"}
      ])

      Process.sleep(5)
      _ = receive_all_registers(0)
      {_, _state} = InboxTokens.vouch_all(state, accounts)
      assert receive_all_registers(0) >= 1
      assert lost?.()

      # A check over an hour old is said as not checked since then.
      old = DateTime.utc_now() |> DateTime.add(-7200) |> DateTime.truncate(:second)

      AtMcp.Spaces.Hearing.put(
        "did:plc:oauthagentxxxxxxxxxxxxxx",
        "did:plc:groupxxxxxxxxxxxxxxxxxxx",
        %{
          lost: true,
          at: DateTime.to_iso8601(old)
        }
      )

      {:ok, %{groups: [g]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [true])
      assert g.appview_check_stale == true
      text = AtMcp.Reading.groups(Jason.decode!(Jason.encode!(%{groups: [g]})))
      assert text =~ "When at_mcp last checked (#{DateTime.to_iso8601(old)})"
      assert text =~ "weren't getting notifications from it then. It hasn't been checked since."
      refute text =~ "get no notifications"

      # A check that fails leaves the last check as it was, and is tried
      # again sooner than the keepalive.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, :fail)

      state =
        InboxTokens.initial(keepalive_ms: 3_600_000)
        |> Map.put(:groups, %{
          agent: %{
            checked_at: System.monotonic_time(:millisecond),
            keepalive: 3_600_000,
            groups: %{
              "did:plc:groupxxxxxxxxxxxxxxxxxxx" => %{
                member?: true,
                spaces: ["at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self"],
                token_at: nil,
                hearing_due: System.monotonic_time(:millisecond) - 1
              }
            }
          }
        })

      before =
        AtMcp.Spaces.Hearing.get(
          "did:plc:oauthagentxxxxxxxxxxxxxx",
          "did:plc:groupxxxxxxxxxxxxxxxxxxx"
        )

      {_, state} = InboxTokens.vouch_all(state, accounts)

      assert AtMcp.Spaces.Hearing.get(
               "did:plc:oauthagentxxxxxxxxxxxxxx",
               "did:plc:groupxxxxxxxxxxxxxxxxxxx"
             ) == before

      due = state.groups.agent.groups["did:plc:groupxxxxxxxxxxxxxxxxxxx"].hearing_due
      assert due - System.monotonic_time(:millisecond) <= 5 * 60_000
    end

    test "one group's check that exits is tried again sooner, and the others still go", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      test = self()
      now = System.monotonic_time(:millisecond)

      recheck = fn _effects, group, _members ->
        send(test, {:rechecked, group})

        if group == "did:plc:axxxxxxxxxxxxxxxxxxxxxxx-exits",
          do: exit(:timeout),
          else: {:ok, %{lost: false}}
      end

      groups =
        Map.new(
          [
            "did:plc:axxxxxxxxxxxxxxxxxxxxxxx-exits",
            "did:plc:bxxxxxxxxxxxxxxxxxxxxxxx-fine",
            "did:plc:cxxxxxxxxxxxxxxxxxxxxxxx-fine"
          ],
          fn g ->
            {g,
             %{
               member?: true,
               spaces: ["at:space/#{g}/org.atgrp.members/self"],
               token_at: nil,
               hearing_due: now - 1
             }}
          end
        )

      state =
        InboxTokens.initial(keepalive_ms: 3_600_000, recheck: recheck)
        |> Map.put(:groups, %{agent: %{checked_at: now, keepalive: 3_600_000, groups: groups}})

      {_, state} = InboxTokens.vouch_all(state, [{:agent, ctx.effects}])

      for g <- [
            "did:plc:axxxxxxxxxxxxxxxxxxxxxxx-exits",
            "did:plc:bxxxxxxxxxxxxxxxxxxxxxxx-fine",
            "did:plc:cxxxxxxxxxxxxxxxxxxxxxxx-fine"
          ],
          do: assert_received({:rechecked, ^g})

      dues = Map.new(state.groups.agent.groups, fn {g, i} -> {g, i.hearing_due - now} end)
      assert dues["did:plc:axxxxxxxxxxxxxxxxxxxxxxx-exits"] <= 5 * 60_000 + 1_000

      assert dues["did:plc:bxxxxxxxxxxxxxxxxxxxxxxx-fine"] >= 3_600_000 and
               dues["did:plc:cxxxxxxxxxxxxxxxxxxxxxxx-fine"] >= 3_600_000
    end

    test "the sync's first pass records its time from the clock it is given", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      state = InboxTokens.initial(clock: fn -> 123_456_789 end)
      {_, state} = InboxTokens.vouch_all(state, [{:agent, ctx.effects}])
      assert %{at: 123_456_789} = state.modes[:agent]
    end

    test "after an outage, the groups whose checks failed are tried again spread out, not all at once",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      now = System.monotonic_time(:millisecond)

      groups =
        Map.new(1..18, fn n ->
          g = "did:plc:outxxxxxxxxxxxxxxxxxxxxx#{String.pad_leading("#{n}", 2, "0")}"

          {g,
           %{
             member?: true,
             spaces: ["at:space/#{g}/org.atgrp.members/self"],
             token_at: nil,
             hearing_due: now - 1
           }}
        end)

      state =
        InboxTokens.initial(
          keepalive_ms: 30 * 60_000,
          recheck: fn _, _, _ -> {:error, :appview_down} end
        )
        |> Map.put(:groups, %{agent: %{checked_at: now, keepalive: 30 * 60_000, groups: groups}})

      {_, state} = InboxTokens.vouch_all(state, [{:agent, ctx.effects}])
      dues = for {_, i} <- state.groups.agent.groups, do: i.hearing_due - now

      # Each within one more retry interval, and at most a third of them in
      # any one 100-second pass.
      assert Enum.all?(dues, &(&1 >= 5 * 60_000 and &1 < 10 * 60_000 + 1_000))
      passes = Enum.frequencies_by(dues, &div(&1, 100_000))
      assert map_size(passes) > 1
      assert Enum.max(Map.values(passes)) <= 6
    end

    test "the keepalive checks each of 18 groups again within its interval, spread out", ctx do
      delve(ctx)
      start_group_host(:recheck_host)
      AtMcp.Spaces.Hearing.clear()
      on_exit(&AtMcp.Spaces.Hearing.clear/0)

      on_exit(fn ->
        for k <- [:spaces_session_test_actor_group_pages, :spaces_session_test_register_status],
            do: Application.delete_env(:at_mcp, k)
      end)

      eighteen =
        for n <- 1..18,
            do: %{
              did: "did:plc:kxxxxxxxxxxxxxxxxxxxxxxx#{String.pad_leading("#{n}", 2, "0")}",
              handle: "k#{n}.test"
            }

      Application.put_env(:at_mcp, :spaces_session_test_actor_group_pages, %{
        nil => %{groups: eighteen}
      })

      Application.put_env(:at_mcp, :spaces_session_test_register_status, "registered")
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      accounts = [{:agent, ctx.effects}]

      # Production's own pass and keepalive, on a clock the test moves.
      every = InboxTokens.every_ms()
      keepalive = InboxTokens.keepalive_ms()
      t0 = 1_000_000_000
      clock = :atomics.new(1, [])
      :atomics.put(clock, 1, t0)

      initial =
        InboxTokens.initial(
          keepalive_ms: keepalive,
          every_ms: every,
          clock: fn -> :atomics.get(clock, 1) end
        )

      {_, state} = InboxTokens.vouch_all(initial, accounts)
      dues = state.groups.agent.groups |> Map.values() |> Enum.map(& &1.hearing_due)

      # First deadlines spread across the keepalive, none past it.
      assert length(Enum.uniq(dues)) == 18
      assert Enum.all?(dues, &(&1 > t0 and &1 <= t0 + keepalive))

      # A pass every 100 s: each group is checked again within the keepalive
      # plus one pass, and they don't all come at one pass.
      {_state, checked} =
        Enum.reduce(1..(div(keepalive, every) + 1), {state, %{}}, fn n, {state, seen} ->
          at = t0 + n * every
          :atomics.put(clock, 1, at)
          before = state.groups.agent.groups
          {_, state} = InboxTokens.vouch_all(state, accounts)

          seen =
            Enum.reduce(state.groups.agent.groups, seen, fn {g, i}, seen ->
              if i.hearing_due != before[g].hearing_due, do: Map.put_new(seen, g, at), else: seen
            end)

          {state, seen}
        end)

      assert map_size(checked) == 18
      assert Enum.all?(Map.values(checked), &(&1 - t0 <= keepalive + every))
      assert map_size(Enum.frequencies(Map.values(checked))) > 1
    end

    test "get_my_groups flags a group the AppView no longer reads", ctx do
      delve(ctx)
      AtMcp.Spaces.Hearing.clear()
      on_exit(&AtMcp.Spaces.Hearing.clear/0)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{status: "grantNeeded", requestUri: "urn:req:lost"}
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_register_status) end)

      # The background sync registers the group and finds the grant lapsed;
      # get_my_groups then says so from what it found, asking nothing.
      assert {:ok, [_]} = AtMcp.Effects.spaces(ctx.effects, :group_spaces, [[register: true]])
      _ = receive_all_registers(0)

      assert {:ok, %{groups: [g]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [true])
      # What was found and when, never the request it made then.
      assert g.appview_lost == true and is_binary(g.appview_checked_at)
      assert Map.get(g, :appview_request) == nil
      refute inspect(g) =~ "urn:req:lost"
      assert receive_all_registers(0) == 0

      assert AtMcp.Reading.groups(Jason.decode!(Jason.encode!(%{groups: [g]}))) =~
               "Delvetown wasn't hearing from this group, so its members weren't getting notifications from it then"

      # Approved since (here, by the next sync): no longer said.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, "registered")
      assert {:ok, [_]} = AtMcp.Effects.spaces(ctx.effects, :group_spaces, [[register: true]])
      assert {:ok, %{groups: [now]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [true])
      refute Map.has_key?(now, :appview_lost)

      # Inside at_mcp (sync, the first view), nothing is registered again.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, "registered")
      assert {:ok, %{groups: [plain]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      refute Map.has_key?(plain, :appview_lost)
    end

    # As group-host's console's BackToApp: only https, or http to this
    # machine, and never a script, data or file URL.
    test "an approval's redirect is delivered only where the console would take a browser" do
      for url <- [
            "javascript:alert(1)",
            "data:text/html,x",
            "file:///etc/passwd",
            "http://app.example/cb"
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :redirect_refused}} =
                 AtMcp.Spaces.deliver_redirect(url),
               url
      end
    end

    # The founder approved the AppView by founding (L37d): in grants mode it
    # reads the group through its grant, delivered and checked, and isn't
    # also admitted as a bot member; the founding sentence says which.
    test "founding in grants mode lets the AppView in through its grant, delivered, and says so",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      appview = AtMcp.Spaces.appview_client_id()
      host = Application.get_env(:at_mcp, :group_host)

      read = [
        %{scope: "atproto"},
        %{scope: "space:org.atgrp.members?authority=self&action=read"},
        %{scope: "space:town.delve.space.feed?authority=self&action=read"}
      ]

      Application.put_env(:at_mcp, :spaces_session_test_authorization, %{
        client: %{clientId: appview},
        requested: read,
        groups: [%{did: "did:plc:newgroupxxxxxxxxxxxxxxxx", granted: read}]
      })

      Application.put_env(:at_mcp, :spaces_session_test_redirect, host <> "/callback?code=c")

      on_exit(fn ->
        for k <- [
              :spaces_session_test_authorization,
              :spaces_session_test_redirect,
              :spaces_session_test_callback_status,
              :spaces_session_test_register_status
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      need = %{status: "grantNeeded", requestUri: "urn:req:found"}

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        need,
        %{status: "registered"}
      ])

      assert {:ok, made} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "grants", display_name: "Grants", join_policy: "approval"}
               ])

      assert_received {:approved, %{"requestUri" => "urn:req:found"}}
      assert_received {:callback, "code=c"}
      assert made.appview == %{status: "reading"}
      assert made.notifications_member == nil

      text = AtMcp.Reading.written("create_group", Jason.decode!(Jason.encode!(made)))
      assert text =~ "The town AppView holds its read grant for this group's members and feed"
      refute text =~ "bot member"

      # Delivered, but the AppView's answer after it doesn't say it reads
      # the group (empty, or grantNeeded with no request): not reading.
      for after_approval <- [%{}, %{status: "grantNeeded"}] do
        Application.put_env(:at_mcp, :spaces_session_test_register_status, [
          need,
          after_approval
        ])

        assert {:ok, unsure} =
                 AtMcp.Effects.spaces(ctx.effects, :create_group, [
                   %{
                     name: "unsure#{System.unique_integer([:positive])}",
                     display_name: "Unsure",
                     join_policy: "approval"
                   }
                 ])

        assert_received {:callback, "code=c"}
        assert %{status: "not_yet", why: why} = unsure.appview, inspect(after_approval)
        assert why =~ "doesn't say it reads"
      end

      # A callback that fails: said, and asked again at the next sync.
      Application.put_env(:at_mcp, :spaces_session_test_callback_status, 500)

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        need,
        %{status: "registered"}
      ])

      assert {:ok, failed} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "grants2", display_name: "Grants 2", join_policy: "approval"}
               ])

      assert %{status: "not_yet", why: why} = failed.appview
      assert why =~ "answered 500"

      assert AtMcp.Reading.written("create_group", Jason.decode!(Jason.encode!(failed))) =~
               "couldn't be let in yet"
    end

    test "an outside app signs in as the account only after its request was previewed, and gets exactly that",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      key = AtMcp.Spaces.key_path("did:plc:oauthagentxxxxxxxxxxxxxx")
      File.mkdir_p!(Path.dirname(key))
      File.write!(key, "{}")
      on_exit(fn -> File.rm(key) end)
      url = "#{ctx.fake_service}/oauth/authorize?client_id=x&request_uri=urn:req:app"

      # Approving with no preview is refused.
      assert {:error, %AtMcp.Effects.Failure{detail: :not_previewed}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_app_sign_in, [url, false])

      # An authorize URL elsewhere than the account's own PDS isn't taken.
      assert {:error, %AtMcp.Effects.Failure{message: elsewhere}} =
               AtMcp.Effects.spaces(ctx.effects, :preview_app_sign_in, [
                 "https://other.example/oauth/authorize?request_uri=x"
               ])

      assert elsewhere =~ "this account's own PDS"

      # Nor one asking to sign in as another account.
      assert {:error, %AtMcp.Effects.Failure{detail: :another_account}} =
               AtMcp.Effects.spaces(ctx.effects, :preview_app_sign_in, [
                 url <> "&hint=did:plc:someonexxxxxxxxxxxxxxxxx"
               ])

      assert {:ok, preview} = AtMcp.Effects.spaces(ctx.effects, :preview_app_sign_in, [url])
      assert preview.app.client_id == "https://app.example/client-metadata.json"
      assert preview.redirect_url == "https://app.example/callback"

      assert "act as this account in full, as an app password does: post, follow, change its profile and settings, and read what it can read (not its email or other accounts)" in preview.granted_in_words

      assert "read in any such space it can reach town.delve.space.feed spaces" in preview.granted_in_words

      assert {:ok, approved} =
               AtMcp.Effects.spaces(ctx.effects, :approve_app_sign_in, [url, false])

      assert approved.approved and approved.callback_url =~ "https://app.example/callback?code="
      assert approved.note =~ "Hand callback_url back to the app"

      [signed] = Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.approveApp"))

      assert %{
               "clientId" => "https://app.example/client-metadata.json",
               "scope" =>
                 "atproto transition:generic space:town.delve.space.feed?authority=*&action=read",
               "redirectUri" => "https://app.example/callback"
             } = signed["params"]

      # The preview is spent: approving again needs another.
      assert {:error, %AtMcp.Effects.Failure{detail: :not_previewed}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_app_sign_in, [url, false])

      # Denied: nothing signed.
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :preview_app_sign_in, [url])

      assert {:ok, %{denied: true, approved: false}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_app_sign_in, [url, true])

      assert Enum.count(calls(ctx.log), &(&1["method"] == "oauth.approveApp")) == 1
    end

    test "a failed attempt to make an inbox is tried again soon, then less often, up to the pass" do
      every = AtMcp.Spaces.InboxTokens.every_ms()

      delays =
        Enum.scan(1..7, nil, fn _, prev ->
          AtMcp.Spaces.InboxTokens.next_delay(prev && %{delay: prev}, 5_000, every)
        end)

      assert delays == [5_000, 10_000, 20_000, 40_000, 80_000, 100_000, 100_000]
    end
  end

  @post "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general/did:plc:friendxxxxxxxxxxxxxxxxxx/app.bsky.feed.post/3k2"

  # A group is its own moderation service: a report in a group goes to the
  # group's moderation queue on its group host, with service auth from the
  # account's own PDS, as the web app's report dialog sends it.
  describe "reports in a group, and this account's own moderation there" do
    setup ctx do
      start_group_host(:spaces_moderation_group_host)
      File.rm(AtMcp.Spaces.sent_path())

      # The post reported, as this account reads it in the group's feed.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{records: %{@post => %{cid: "bafypost", value: %{text: "buy now"}}}})
      )

      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_report)
        Application.delete_env(:at_mcp, :spaces_session_test_appeal)
        Application.delete_env(:at_mcp, :spaces_session_test_self_history)
        Application.delete_env(:at_mcp, :spaces_session_test_group_spaces)
        File.rm(AtMcp.Spaces.sent_path())

        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)
    end

    defp service_auth_for(lxm) do
      assert_receive {:request, _, url, _, _}, 5_000

      if String.contains?(url, "getServiceAuth") and String.contains?(url, "lxm=" <> lxm),
        do: URI.decode_query(URI.parse(url).query),
        else: service_auth_for(lxm)
    end

    test "a post in the group's feed goes to the group's moderation queue, and the answer says only that",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, sent} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 "spam",
                 "selling things",
                 "bafypost"
               ])

      assert_receive {:reported, body}, 5_000

      assert body == %{
               "group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
               "subject" => @post,
               "cid" => "bafypost",
               "reasonType" => "org.atgrp.mod.defs#reasonSpam",
               "reason" => "selling things"
             }

      # Service auth for the group host, bound to the one method.
      auth = service_auth_for("org.atgrp.mod.submitReport")
      assert auth["aud"] == "did:web:groups.test#atgrp"

      assert sent.reported
      assert sent.event_id == "7"

      assert sent.group == %{
               did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
               handle: "g.groups.test",
               display_name: "G"
             }

      text = AtMcp.Reading.written("report_in_group", Jason.decode!(Jason.encode!(sent)))

      assert text ==
               ~s(Sent to "G"'s moderation queue: a report of #{@post} for spam \(its id in the group's queue: 7\).)

      refute text =~ ~r/moderator|AppView|acted|review/i
      assert is_nil(sent.reported_before)

      # The same report again says it's a second one, by this account's own
      # record: the group host shows no one the reports they sent.
      assert {:ok, again} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 "spam"
               ])

      assert again.reported_before == sent.created_at
      # With no cid, the version reported is the one this account reads.
      assert again.cid == "bafypost"
      again_text = AtMcp.Reading.written("report_in_group", Jason.decode!(Jason.encode!(again)))
      assert again_text =~ "this is report 2 of it."

      # A third says so too, counted.
      assert {:ok, third} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 "spam"
               ])

      assert third.reported_times_before == 2

      assert AtMcp.Reading.written("report_in_group", Jason.decode!(Jason.encode!(third))) =~
               "(2 times, the last"

      # A report isn't a publication: no write quota.
      assert AtMcp.Effects.quota_status(ctx.effects).used == 0
    end

    test "a member is reported by handle as their DID, with each of group-host's reasons", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      for reason <- AtMcp.Spaces.group_reasons() do
        assert {:ok, _} =
                 AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                   "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                   "did:plc:friendxxxxxxxxxxxxxxxxxx",
                   reason
                 ])

        assert_receive {:reported, body}, 5_000
        assert body["subject"] == "did:plc:friendxxxxxxxxxxxxxxxxxx"
        refute Map.has_key?(body, "cid")
        refute Map.has_key?(body, "reason")

        assert body["reasonType"] ==
                 "org.atgrp.mod.defs#reason" <> String.capitalize(reason)
      end

      # group-host's six, and no more.
      assert AtMcp.Spaces.group_reasons() == ~w(spam violation misleading nsfw rude other)
    end

    test "what isn't a report in this group is refused before anything is sent", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      own =
        "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general/did:plc:oauthagentxxxxxxxxxxxxxx/app.bsky.feed.post/3k1"

      elsewhere =
        "at:space/did:plc:otherxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general/did:plc:friendxxxxxxxxxxxxxxxxxx/app.bsky.feed.post/3k2"

      for {subject, reason, said} <- [
            {@post, "sexual", "reason must be one of spam, violation"},
            {elsewhere, "spam", "report it in that group"},
            {own, "spam", "this account's own post"},
            {"did:plc:oauthagentxxxxxxxxxxxxxx", "spam", "is this account"},
            {"at://did:plc:friendxxxxxxxxxxxxxxxxxx/app.bsky.feed.post/3k3", "spam",
             "report it to a moderation service with report"},
            {"at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general", "spam",
             "must be a post in one of the group's spaces"}
          ] do
        assert {:error, %AtMcp.Effects.Failure{kind: :refused, message: message}} =
                 AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                   "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                   subject,
                   reason
                 ])

        assert message =~ said
      end

      # A member reporting a post in no space it can read, as a made-up feed:
      # no such post in the group.
      made_up =
        "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/nowhere/did:plc:friendxxxxxxxxxxxxxxxxxx/app.bsky.feed.post/3k2"

      assert {:error,
              %AtMcp.Effects.Failure{
                message: "There's no such post in this group's spaces. Nothing was sent."
              }} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 made_up,
                 "spam"
               ])

      # One in the group's own feed whose read is refused (a scope, a
      # permission): it may be there, so it isn't called absent.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          records: %{@post => %{cid: "bafypost", value: %{text: "buy now"}}},
          deny: [
            "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general",
            "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/nowhere"
          ]
        })
      )

      assert {:error,
              %AtMcp.Effects.Failure{
                message: "This account couldn't verify that post, so nothing was sent."
              }} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 "spam"
               ])

      # Refused too, but in a space that isn't the group's: absent.
      assert {:error,
              %AtMcp.Effects.Failure{
                message: "There's no such post in this group's spaces. Nothing was sent."
              }} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 made_up,
                 "spam"
               ])

      # But only when the group host's list of its spaces is well-formed: an
      # entry that isn't a space of the group decides nothing.
      # Not a space URI; a type with a space; a key with "?": each makes
      # the list no evidence.
      for bad <- [
            "garbage",
            "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve space.feed/general",
            "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/gen?eral",
            # A domain authority of 254 characters, past atproto's 253.
            "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/#{Enum.join([String.duplicate("a", 63), String.duplicate("b", 63), String.duplicate("c", 63), String.duplicate("d", 62)], ".")}.feed/general"
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_group_spaces, [
          %{uri: "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"},
          %{uri: bad}
        ])

        assert {:error,
                %AtMcp.Effects.Failure{
                  message: "This account couldn't verify that post, so nothing was sent."
                }} =
                 AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                   "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                   made_up,
                   "spam"
                 ]),
               bad
      end

      Application.delete_env(:at_mcp, :spaces_session_test_group_spaces)

      # A generic NotFound, not the PDS's RecordNotFound, isn't proof the
      # post is missing.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          records: %{@post => %{cid: "bafypost", value: %{text: "buy now"}}},
          not_found: [@post]
        })
      )

      assert {:error,
              %AtMcp.Effects.Failure{
                message: "This account couldn't verify that post, so nothing was sent."
              }} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 "spam"
               ])

      File.write!(
        ctx.fixture,
        Jason.encode!(%{records: %{@post => %{cid: "bafypost", value: %{text: "buy now"}}}})
      )

      # The group host takes a report of any URI in its spaces without
      # looking, so a post that isn't there, or not at that version, is
      # refused here.
      missing = String.replace(@post, "3k2", "3zzzzzzzzzzzz")

      assert {:error,
              %AtMcp.Effects.Failure{message: "There's no such post in this group's spaces." <> _}} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 missing,
                 "spam"
               ])

      assert {:error, %AtMcp.Effects.Failure{message: "cid isn't this post's version now" <> _}} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 "spam",
                 nil,
                 "bafymadeup"
               ])

      # An argument at_mcp refuses is said as one, named as the tool names it.
      state = %{effects: ctx.effects, tools: "full"}

      assert {:ok, %{isError: true} = bad, _} =
               AtMcp.MCP.Server.handle_call_tool(
                 "report_in_group",
                 %{
                   "group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                   "subject" => "nobody.test",
                   "reason" => "spam"
                 },
                 state
               )

      assert bad.structuredContent.code == "invalid_arguments"
      [%{text: bad_text}] = bad.content
      assert bad_text =~ "subject"
      refute bad_text =~ "the account's service answered"
      refute bad_text =~ "who"

      assert {:error, %AtMcp.Effects.Failure{message: "details may be at most 2000 characters"}} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 "other",
                 String.duplicate("a", 2001)
               ])

      refute_received {:reported, _}
    end

    # A non-member reporting in a group gets one answer whatever it reports,
    # before the group host is asked: the host's own answers differ by
    # whether the subject is a member, which would show who is in it.
    test "a non-member's report gets one answer whatever the subject, and asks the host nothing",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      Application.put_env(:at_mcp, :spaces_session_test_viewer, %{member: false})
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_viewer) end)
      state = %{effects: ctx.effects, tools: "full"}

      answers =
        for subject <- [
              "did:plc:friendxxxxxxxxxxxxxxxxxx",
              "did:plc:strangerxxxxxxxxxxxxxxxx",
              @post
            ] do
          assert {:ok, %{isError: true} = refused, _} =
                   AtMcp.MCP.Server.handle_call_tool(
                     "report_in_group",
                     %{
                       "group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                       "subject" => subject,
                       "reason" => "spam"
                     },
                     state
                   )

          refused.content
        end

      assert [one] = Enum.uniq(answers)
      [%{text: text}] = one

      assert text =~ ~s(Only members of "G" can report there. Nothing was sent.) or
               text =~ "Only members of G can report there. Nothing was sent."

      refute_received {:reported, _}
    end

    test "the group host's refusals are said in a plain sentence", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      state = %{effects: ctx.effects, tools: "full"}

      args = %{
        "group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
        "subject" => @post,
        "reason" => "rude"
      }

      Application.put_env(
        :at_mcp,
        :spaces_session_test_report,
        {400, "InvalidSubject", "not in a space you can read"}
      )

      assert {:ok, %{isError: true} = refused, _} =
               AtMcp.MCP.Server.handle_call_tool("report_in_group", args, state)

      assert refused.structuredContent.code == "group_moderation_refused"
      assert refused.structuredContent.retry == "no"
      [%{text: text}] = refused.content
      assert text =~ "Only the group's members can report to its moderators"
      assert text =~ "not in a space you can read"

      Application.put_env(
        :at_mcp,
        :spaces_session_test_report,
        {429, "RateLimitExceeded", "Rate Limit Exceeded"}
      )

      assert {:ok, %{isError: true} = limited, _} =
               AtMcp.MCP.Server.handle_call_tool("report_in_group", args, state)

      assert limited.structuredContent.code == "group_moderation_rate_limited"
      assert limited.structuredContent.retry == "after"
      [%{text: text}] = limited.content
      assert text =~ "limits how many reports and appeals an account sends"
    end

    test "the account's own moderation history lists what the group did, never a report", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, history} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 nil,
                 10,
                 nil
               ])

      assert_receive {:self_history,
                      %{"group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx", "limit" => "10"} = asked},
                     5_000

      refute Map.has_key?(asked, "subject")

      assert service_auth_for("org.atgrp.mod.querySelfHistory")["aud"] ==
               "did:web:groups.test#atgrp"

      # No limit given: at_mcp's default (20), as every paged read's, not
      # the group host's own (50).
      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 nil,
                 nil,
                 nil
               ])

      assert_receive {:self_history, %{"limit" => "20"}}, 5_000

      assert Enum.map(history.events, & &1.kind) == ["label", "ejection", "appeal"]
      assert hd(history.events).label == "spoiler"
      assert hd(history.events).label_removed == false
      assert history.cursor == "3"

      text = AtMcp.Reading.group_moderation(Jason.decode!(Jason.encode!(history)))
      assert text =~ ~s(3 events in "G"'s moderation history)
      assert text =~ "labelled spoiler"
      assert text =~ "ejected from the group"
      assert text =~ "please look again"
      assert text =~ "appeal_group_moderation"
      assert text =~ "Reports are not listed here, this account's own included."

      # A takedown, in words rather than its label value.
      takedown = %{
        "group" => %{"display_name" => "G"},
        "events" => [
          %{"kind" => "label", "label" => "!takedown", "subject" => "at:space/p"},
          %{
            "kind" => "label",
            "label" => "!takedown",
            "label_removed" => true,
            "subject" => "at:space/p"
          }
        ]
      }

      read = AtMcp.Reading.group_moderation(takedown)
      assert read =~ "taken down by the group's moderators"
      assert read =~ "takedown lifted by the group's moderators"
      refute read =~ "!takedown"

      # A handle as the subject is this account's DID to the group host.
      Application.put_env(:at_mcp, :spaces_session_test_handles, %{
        "agent.test" => "did:plc:oauthagentxxxxxxxxxxxxxx"
      })

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_handles) end)

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "agent.test",
                 nil,
                 nil
               ])

      assert_receive {:self_history, %{"subject" => "did:plc:oauthagentxxxxxxxxxxxxxx"}}, 5_000
    end

    test "an appeal goes to the group's queue for this account, or says plainly there is nothing to appeal",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, appealed} =
               AtMcp.Effects.spaces(ctx.effects, :appeal_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 nil,
                 "I was quoting the rules"
               ])

      assert_receive {:appealed, body}, 5_000

      assert body == %{
               "group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
               "subject" => "did:plc:oauthagentxxxxxxxxxxxxxx",
               "note" => "I was quoting the rules"
             }

      assert appealed.appealed

      assert AtMcp.Reading.written(
               "appeal_group_moderation",
               Jason.decode!(Jason.encode!(appealed))
             ) ==
               ~s(Sent to "G"'s moderation queue as an appeal.)

      Application.put_env(
        :at_mcp,
        :spaces_session_test_appeal,
        {400, "NotAppealable", "the group has neither labelled nor ejected it"}
      )

      assert {:error, %AtMcp.Effects.Failure{detail: {:group_moderation, "NotAppealable"}} = f} =
               AtMcp.Effects.spaces(ctx.effects, :appeal_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 nil,
                 nil
               ])

      assert f.message =~
               "The group hasn't labelled or ejected that, so there is nothing to appeal."

      # An appeal after the last label, with nothing changed since, is still
      # waiting: another isn't sent.
      Application.delete_env(:at_mcp, :spaces_session_test_appeal)
      _ = receive_all()

      Application.put_env(:at_mcp, :spaces_session_test_self_history, [
        %{
          eventId: "9",
          createdAt: "2026-11-30T01:02:03.000Z",
          subject: "did:plc:oauthagentxxxxxxxxxxxxxx",
          event: %{"$type" => "org.atgrp.mod.defs#appealEvent"}
        },
        %{
          eventId: "5",
          createdAt: "2026-11-29T12:00:00.000Z",
          subject: "did:plc:oauthagentxxxxxxxxxxxxxx",
          event: %{"$type" => "org.atgrp.mod.defs#ejectEvent"}
        }
      ])

      assert {:error,
              %AtMcp.Effects.Failure{
                detail: {:group_moderation, "AppealWaiting"},
                message: waiting
              }} =
               AtMcp.Effects.spaces(ctx.effects, :appeal_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 nil,
                 nil
               ])

      assert waiting =~ "already waiting"
      refute_received {:appealed, _}

      # The history unreadable: whether one waits is unknown, so nothing is
      # sent.
      Application.put_env(:at_mcp, :spaces_session_test_self_history, :down)

      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :refused,
                detail: :appeal_unchecked,
                message: unchecked
              }} =
               AtMcp.Effects.spaces(ctx.effects, :appeal_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 nil,
                 nil
               ])

      assert unchecked =~ "nothing was sent"
      refute_received {:appealed, _}

      # Only this account's own: another's post is refused, nothing asked.
      Application.delete_env(:at_mcp, :spaces_session_test_self_history)
      _ = receive_all()

      assert {:error, %AtMcp.Effects.Failure{message: "subject must be this account" <> _}} =
               AtMcp.Effects.spaces(ctx.effects, :appeal_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 nil
               ])

      refute_received {:appealed, _}
      refute_received {:self_history, _}

      # Sent, but the group host gave no receipt: not said sent.
      Application.delete_env(:at_mcp, :spaces_session_test_self_history)
      Application.put_env(:at_mcp, :spaces_session_test_appeal, :no_receipt)

      assert {:error, {:write_outcome_unknown, %AtMcp.Effects.Failure{detail: :no_receipt}}} =
               AtMcp.Effects.spaces(ctx.effects, :appeal_group_moderation, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 nil,
                 nil
               ])
    end

    # A report is sent only once its post was read, as a post, at its
    # version now; one that couldn't be read isn't sent, and "Sent" needs
    # the group host's receipt.
    test "a report whose post couldn't be checked, or that got no receipt, isn't said sent",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # The post's space unreadable now (refused, as to a former member).
      File.write!(ctx.fixture, Jason.encode!(%{}))
      other = String.replace(@post, "3k2", "3k7")

      assert {:error, %AtMcp.Effects.Failure{} = f} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 other,
                 "spam"
               ])

      assert f.message =~ "Nothing was sent"
      refute_received {:reported, _}

      # Not a post: a like in the space.
      like = String.replace(@post, "app.bsky.feed.post", "app.bsky.feed.like")

      assert {:error,
              %AtMcp.Effects.Failure{
                message: "subject is a app.bsky.feed.like record, not a post"
              }} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 like,
                 "spam"
               ])

      # Read and sent, but answered without a receipt.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{records: %{@post => %{cid: "bafypost", value: %{text: "buy now"}}}})
      )

      Application.put_env(:at_mcp, :spaces_session_test_report, :no_receipt)

      assert {:error, {:write_outcome_unknown, %AtMcp.Effects.Failure{detail: :no_receipt}}} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 @post,
                 "spam"
               ])
    end
  end

  describe "approve_group_app" do
    setup do
      {:ok, _} = Plug.Cowboy.http(GroupHost, [], port: 0, ref: :spaces_group_host)
      port = :ranch.get_port(:spaces_group_host)
      Application.put_env(:at_mcp, :group_host, "http://localhost:#{port}")

      Application.put_env(
        :at_mcp,
        :appview_client_id,
        "http://localhost:#{port}/oauth/client-metadata.json"
      )

      # On loopback http, as a local test network is.
      Application.put_env(:at_mcp, :spaces_allow_http, true)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :appview_client_id)
        Application.delete_env(:at_mcp, :spaces_allow_http)
      end)

      on_exit(fn ->
        Plug.Cowboy.shutdown(:spaces_group_host)
        Application.put_env(:at_mcp, :group_host, "https://groups.invalid")
      end)
    end

    # What the account hears from each group (L40), as the web's bell sets
    # it, against an AppView that has the levels and one that doesn't.
    test "set_group_notifications sets a group's level; get_my_groups shows it, or that it can't be read",
         ctx do
      delve(ctx)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_group_levels) end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      set = &AtMcp.Effects.spaces(ctx.effects, :set_group_notifications, [&1, &2])

      # Given by its DID: named by its handle too, as the group host lists it.
      assert {:ok,
              %{
                group: %{did: "did:plc:groupxxxxxxxxxxxxxxxxxxx", handle: "g.groups.test"},
                level: "all"
              }} =
               set.("did:plc:groupxxxxxxxxxxxxxxxxxxx", "all")

      assert_received {:group_level_put,
                       %{"group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx", "level" => "all"}}

      assert {:ok,
              %{
                group: %{did: "did:plc:groupxxxxxxxxxxxxxxxxxxx", handle: "g.groups.test"},
                level: "none"
              }} =
               set.("g.groups.test", "none")

      assert_received {:group_level_put,
                       %{"group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx", "level" => "none"}}

      assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
               set.("did:plc:groupxxxxxxxxxxxxxxxxxxx", "loud")

      assert message =~ "all, mentionsAndReplies, none"
      refute_received {:group_level_put, _}

      # A group argument that only starts like a DID, or is longer than a DID
      # may be, is refused here: nothing is asked of the host or written.
      long = "did:plc:" <> String.duplicate("a", 2041)
      assert byte_size(long) == 2049

      for bad <- ["did:", "did:plc:", long] do
        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
                 set.(bad, "all")

        assert message =~ "isn't a DID"

        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument}} =
                 AtMcp.Effects.spaces(ctx.effects, :join_group, [bad, nil, nil])
      end

      refute_received {:group_level_put, _}
      refute_received {:joined, _}

      groups = fn ->
        {:ok, %{groups: [g]} = r} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
        {g, AtMcp.Reading.groups(Jason.decode!(Jason.encode!(r)))}
      end

      # Nothing stored: the default.
      assert {%{notifications: "mentionsAndReplies"}, text} = groups.()
      assert text =~ "You hear about: invites, mentions and replies"

      Application.put_env(:at_mcp, :spaces_session_test_group_levels, [
        %{group: "did:plc:groupxxxxxxxxxxxxxxxxxxx", level: "none"}
      ])

      assert {%{notifications: "none"}, text} = groups.()
      assert text =~ "nothing but an invite"

      # The AppView without the levels: said as that, never as the default,
      # and nothing changed.
      Application.put_env(:at_mcp, :spaces_session_test_group_levels, :missing)
      assert {%{notifications: "unavailable"}, text} = groups.()
      assert text =~ "can't be read"

      assert {:error, %AtMcp.Effects.Failure{detail: :group_levels_unavailable, message: message}} =
               set.("did:plc:groupxxxxxxxxxxxxxxxxxxx", "all")

      assert message =~ "nothing was changed"
    end

    test "a group's level: only for a group the account is in, a malformed answer is unavailable, and past 200 choices a group is asked for by itself",
         ctx do
      delve(ctx)

      on_exit(fn ->
        for k <- [
              :spaces_session_test_group_levels,
              :spaces_session_test_group_level_one,
              :spaces_session_test_member
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      set = &AtMcp.Effects.spaces(ctx.effects, :set_group_notifications, [&1, &2])

      groups = fn ->
        {:ok, %{groups: [g]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
        g.notifications
      end

      # Malformed, or no list at all: never the default, never a crash.
      for bad <- [
            %{"not" => "a list"},
            ["did:plc:groupxxxxxxxxxxxxxxxxxxx"],
            [%{group: 7, level: "all"}],
            [%{group: "did:", level: "all"}],
            [%{group: "did:plc:", level: "all"}],
            :empty_object
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_group_levels, bad)
        assert groups.() == "unavailable"
      end

      # A full page of choices without this group: asked for by itself.
      others =
        for n <- 1..200, do: %{group: "did:plc:otherxxxxxxxxxxxxxxxxxxx#{n}", level: "none"}

      Application.put_env(:at_mcp, :spaces_session_test_group_levels, others)

      Application.put_env(:at_mcp, :spaces_session_test_group_level_one, [
        %{group: "did:plc:groupxxxxxxxxxxxxxxxxxxx", level: "all"}
      ])

      assert groups.() == "all"
      assert_received {:group_level_asked, "did:plc:groupxxxxxxxxxxxxxxxxxxx"}

      # Not in the group: refused, nothing changed.
      Application.put_env(:at_mcp, :spaces_session_test_member, false)

      assert {:error, %AtMcp.Effects.Failure{detail: :not_a_member, message: message}} =
               set.("did:plc:groupxxxxxxxxxxxxxxxxxxx", "all")

      assert message ==
               "This account isn't in did:plc:groupxxxxxxxxxxxxxxxxxxx; nothing was changed."

      refute_received {:group_level_put, _}

      # The account's groups read to the end: a group on page 2 is one it's in.
      Application.delete_env(:at_mcp, :spaces_session_test_member)
      Application.delete_env(:at_mcp, :spaces_session_test_group_levels)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_actor_group_pages) end)

      Application.put_env(:at_mcp, :spaces_session_test_actor_group_pages, %{
        nil => %{groups: [%{did: "did:plc:firstxxxxxxxxxxxxxxxxxxx"}], cursor: "p2"},
        "p2" => %{groups: [%{did: "did:plc:groupxxxxxxxxxxxxxxxxxxx"}]}
      })

      assert {:ok, %{level: "all"}} = set.("did:plc:groupxxxxxxxxxxxxxxxxxxx", "all")

      # A page without its groups, or a cursor that comes again: couldn't
      # tell, never "not in it".
      for second <- [%{cursor: "p3"}, %{groups: [], cursor: "p2"}] do
        Application.put_env(:at_mcp, :spaces_session_test_actor_group_pages, %{
          nil => %{groups: [%{did: "did:plc:firstxxxxxxxxxxxxxxxxxxx"}], cursor: "p2"},
          "p2" => second
        })

        assert {:error, %AtMcp.Effects.Failure{detail: :membership_unknown}} =
                 set.("did:plc:groupxxxxxxxxxxxxxxxxxxx", "all")
      end

      Application.delete_env(:at_mcp, :spaces_session_test_actor_group_pages)

      # Whether the AppView serves the levels is learned from their own
      # reads, never probed for on the notifications path. An InvalidRequest
      # that only says "not found" isn't the levels being missing.
      :persistent_term.erase({AtMcp.Spaces, :levels_not_served})
      on_exit(fn -> :persistent_term.erase({AtMcp.Spaces, :levels_not_served}) end)
      Application.put_env(:at_mcp, :spaces_session_test_group_levels, :invalid_request)
      {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      refute AtMcp.Spaces.levels_not_served?(session_of())

      Application.put_env(:at_mcp, :spaces_session_test_group_levels, :missing)
      {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      _ = receive_urls()
      assert AtMcp.Spaces.levels_not_served?(session_of())

      # Asked, it reads only what was learned: no request goes out.
      for _ <- 1..3, do: assert(AtMcp.Spaces.levels_not_served?(session_of()))
      refute Enum.any?(receive_urls(), &(&1 =~ "getGroupNotificationPrefs"))

      # Served again: learned at the next read that answers.
      Application.put_env(:at_mcp, :spaces_session_test_group_levels, [])
      {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      refute AtMcp.Spaces.levels_not_served?(session_of())
    end

    test "joining waits when the account's groups can't be read whole, and get_my_groups reads every page",
         ctx do
      delve(ctx)
      start_group_host(:paged_join_host)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_actor_group_pages) end)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      pages = fn second ->
        Application.put_env(:at_mcp, :spaces_session_test_actor_group_pages, %{
          nil => %{
            groups: [%{did: "did:plc:firstxxxxxxxxxxxxxxxxxxx", handle: "first.groups.test"}],
            cursor: "p2"
          },
          "p2" => second
        })
      end

      # A page that isn't one, or a row without a DID: couldn't tell, so
      # nothing is sent.
      for bad <- [
            %{cursor: "p3"},
            %{groups: [%{handle: "no-did.groups.test"}]},
            %{groups: [%{did: "did:"}]},
            %{groups: [%{did: "did:plc:"}]}
          ] do
        pages.(bad)

        assert {:error, %AtMcp.Effects.Failure{detail: :membership_unknown}} =
                 AtMcp.Effects.spaces(ctx.effects, :join_group, [
                   "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                   nil,
                   nil
                 ])

        refute_received {:joined, _}
      end

      # Every page read: the group on page 2 is one this account is in.
      pages.(%{
        groups: [
          %{did: "did:plc:groupxxxxxxxxxxxxxxxxxxx", handle: "g.groups.test", displayName: "G"}
        ]
      })

      assert {:ok, %{groups: groups}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])

      assert Enum.map(groups, & &1.did) == [
               "did:plc:firstxxxxxxxxxxxxxxxxxxx",
               "did:plc:groupxxxxxxxxxxxxxxxxxxx"
             ]

      # The tool's own page: every group read, each page's groups shown, and
      # the next page from where the last left off.
      page = &AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [false, &1])

      assert {:ok,
              %{
                groups: [%{did: "did:plc:firstxxxxxxxxxxxxxxxxxxx"}],
                cursor: "did:plc:firstxxxxxxxxxxxxxxxxxxx",
                total: 2
              }} =
               page.(%{limit: 1, cursor: nil})

      assert {:ok, %{groups: [%{did: "did:plc:groupxxxxxxxxxxxxxxxxxxx"}], cursor: nil, total: 2}} =
               page.(%{limit: 1, cursor: "did:plc:firstxxxxxxxxxxxxxxxxxxx"})

      assert {:ok, %{groups: [_, _], cursor: nil}} = page.(%{limit: 50, cursor: nil})

      for bad <- [
            %{limit: 0, cursor: nil},
            %{limit: 51, cursor: nil},
            %{limit: 1, cursor: "did:"}
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument}} = page.(bad)
      end

      # The account's context names ten of thirty groups, and reads only
      # those ten's own details; the count is all thirty.
      thirty =
        for n <- 1..30,
            do: %{
              did: "did:plc:gxxxxxxxxxxxxxxxxxxxxxxx#{String.pad_leading("#{n}", 2, "0")}",
              handle: "g#{n}.test"
            }

      Application.put_env(:at_mcp, :spaces_session_test_actor_group_pages, %{
        nil => %{groups: thirty}
      })

      Application.put_env(:at_mcp, :spaces_session_test_group_reads, self())
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_group_reads) end)

      assert {:ok, %{groups: %{count: 30, items: items}}} =
               AtMcp.Effects.spaces(ctx.effects, :account_context, [])

      assert length(items) == 10
      Application.delete_env(:at_mcp, :spaces_session_test_group_reads)

      reads =
        Stream.repeatedly(fn ->
          receive do
            {:group_read, g} -> g
          after
            100 -> nil
          end
        end)
        |> Enum.take_while(& &1)

      # Only the shown ten are read; the context's own read of the account's
      # group isn't one of the thirty.
      dids = MapSet.new(thirty, & &1.did)
      assert reads |> Enum.filter(&(&1 in dids)) |> length() == 10

      # A page of twenty groups whose grants lapsed: answered from what the
      # sync found, with no registration and no approval on the way.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{status: "grantNeeded", requestUri: "urn:req:lapsed"}
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_register_status) end)
      _ = receive_all_registers(0)
      approvals = fn -> Enum.count(calls(ctx.log), &(&1["method"] =~ "approve")) end
      before = approvals.()

      {micros, {:ok, %{groups: shown}}} =
        :timer.tc(fn ->
          AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [true, %{limit: 20, cursor: nil}])
        end)

      assert length(shown) == 20
      assert micros < 5_000_000
      assert receive_all_registers(0) == 0
      assert approvals.() == before
    end

    test "the notifications path asks whether the levels are served once per service, an hour, through the real read",
         ctx do
      delve(ctx)

      for {k, _} <- :persistent_term.get(),
          match?({AtMcp.Spaces, :levels, _}, k),
          do: :persistent_term.erase(k)

      on_exit(fn ->
        for {k, _} <- :persistent_term.get(),
            match?({AtMcp.Spaces, :levels, _}, k),
            do: :persistent_term.erase(k)

        for k <- [:spaces_session_test_notifications, :spaces_session_test_group_levels],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      post = %{
        uri:
          "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general/did:plc:axxxxxxxxxxxxxxxxxxxxxxx/town.delve.feed.post/3kpost",
        cid: "bafypost",
        author: %{did: "did:plc:axxxxxxxxxxxxxxxxxxxxxxx", handle: "a.test"},
        reason: "space-post",
        record: %{
          "$type" => "town.delve.feed.post",
          "text" => "hi",
          "createdAt" => "2026-11-30T00:00:00.000Z"
        },
        isRead: false,
        indexedAt: "2026-11-30T00:00:00.000Z"
      }

      Application.put_env(:at_mcp, :spaces_session_test_notifications, [post])
      _ = receive_urls()

      asked = fn ->
        receive_urls() |> Enum.count(&(&1 =~ "getGroupNotificationPrefs"))
      end

      # Served: the post passes, and the first page asks once; the next don't.
      Application.put_env(:at_mcp, :spaces_session_test_group_levels, [])

      read = fn ->
        {:ok, page} = AtMcp.Effects.list_notifications(ctx.effects, [])
        AtMcp.MCP.Tools.without_group_posts({:ok, page}, %{})
      end

      for _ <- 1..3 do
        assert {:ok, %{items: [%{reason: "space-post"}]}} = read.()
      end

      assert asked.() == 1

      # Not served, learned once: a busy group's posts are left out here, and
      # the next pages don't ask again.
      for {k, _} <- :persistent_term.get(),
          match?({AtMcp.Spaces, :levels, _}, k),
          do: :persistent_term.erase(k)

      Application.put_env(:at_mcp, :spaces_session_test_group_levels, :missing)

      for _ <- 1..3 do
        assert {:ok, %{items: [], group_posts_hidden: 1}} = read.()
      end

      assert asked.() == 1

      # MethodNotImplemented by name, but not at 501, isn't "not served"; a
      # 403 isn't either. Neither leaves anything out, and each is asked
      # once per service in five minutes, not on every page.
      for answer <- [:named_not_implemented, :forbidden] do
        for {k, _} <- :persistent_term.get(),
            match?({AtMcp.Spaces, :levels, _}, k),
            do: :persistent_term.erase(k)

        Application.put_env(:at_mcp, :spaces_session_test_group_levels, answer)

        for _ <- 1..3 do
          assert {:ok, %{items: [%{reason: "space-post"}]}} = read.()
        end

        assert asked.() == 1

        # Five minutes on, it is asked again, once.
        for {{AtMcp.Spaces, :levels, _} = k, {:unknown, at}} <- :persistent_term.get(),
            do: :persistent_term.put(k, {:unknown, at - 300_001})

        for _ <- 1..2, do: read.()
        assert asked.() == 1
      end
    end

    test "a group is reached by its handle, and joining it answers its feeds; get_my_groups lists them",
         ctx do
      # Not in the group yet: joining is what makes it a member.
      Application.put_env(:at_mcp, :spaces_session_test_member, false)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_member) end)
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      feed = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"

      assert {:ok, joined} =
               AtMcp.Effects.spaces(
                 ctx.effects,
                 :join_group,
                 ["did:plc:groupxxxxxxxxxxxxxxxxxxx"],
                 :accept_group_invite
               )

      assert joined["group"].feeds == [feed]
      assert joined["group"].description == "A group"
      assert_received {:joined, %{"group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx"}}

      assert {:ok, %{groups: [group]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      assert group.did == "did:plc:groupxxxxxxxxxxxxxxxxxxx" and group.feeds == [feed]

      # New posts by group: others' posts after this account last read the
      # feed here; never read here, every one of them.
      post = fn rkey, repo, at ->
        %{
          "repo" => repo,
          "collection" => AtMcp.Network.collection(:post),
          "rkey" => rkey,
          "uri" => "#{feed}/#{repo}/#{AtMcp.Network.collection(:post)}/#{rkey}",
          "valid" => true,
          "record" => %{"text" => rkey, "createdAt" => at}
        }
      end

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          all: %{
            feed => [
              post.("3k4", "did:plc:oauthagentxxxxxxxxxxxxxx", "2026-11-28T10:04:00.000Z"),
              post.("3k3", "did:plc:friendxxxxxxxxxxxxxxxxxx", "2026-11-28T10:03:00.000Z"),
              post.("3k2", "did:plc:oauthagentxxxxxxxxxxxxxx", "2026-11-28T10:02:00.000Z"),
              post.("3k1", "did:plc:friendxxxxxxxxxxxxxxxxxx", "2026-11-28T10:01:00.000Z")
            ]
          }
        })
      )

      # Hermetic: no read position for this feed from another test.
      key = AtMcp.ReadPositions.key(:space_feed, feed)

      case AtMcp.PrivateFile.read(AtMcp.ReadPositions.path()) do
        {:ok, _} ->
          {:ok, _} =
            AtMcp.PrivateFile.mutate(AtMcp.ReadPositions.path(), fn current ->
              data = Jason.decode!(current)

              data =
                update_in(data, ["accounts"], fn accounts ->
                  Map.new(accounts || %{}, fn {did, feeds} -> {did, Map.delete(feeds, key)} end)
                end)

              {:ok, Jason.encode!(data), :ok}
            end)

        _ ->
          :ok
      end

      assert {:ok, %{groups: [fresh]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      assert fresh.new_posts == 2 and fresh.new_posts_since == "never read here"

      {:ok, _} =
        AtMcp.ReadPositions.advance(
          "did:plc:oauthagentxxxxxxxxxxxxxx",
          AtMcp.ReadPositions.key(:space_feed, feed),
          "2026-11-28T10:02:00.000Z",
          true
        )

      assert {:ok, %{groups: [read]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      assert read.new_posts == 1 and read.new_posts_since == "last read here"

      assert AtMcp.Reading.groups(Jason.decode!(Jason.encode!(%{groups: [read]}))) =~
               "1 new post since you last read its feeds here"

      # The feed, read since then, counts the same: the account's own later
      # post isn't new to it.
      {:ok, result, _} =
        AtMcp.MCP.Server.handle_call_tool(
          "get_space_feed",
          %{"space" => feed, "since" => "last_read", "mark_read" => false, "format" => "json"},
          %{effects: ctx.effects, tools: "full", format: "json"}
        )

      refute result[:isError], inspect(result)
      page = Jason.decode!(hd(result.content).text)
      assert page["new_total"] == read.new_posts
    end

    test "a group's handle that does not resolve is found among the account's invites", ctx do
      # Not in the group yet: joining is what makes it a member.
      Application.put_env(:at_mcp, :spaces_session_test_member, false)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_member) end)
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      write_fixture(ctx, %{all: %{@inbox => [inbox_invite("did:plc:groupxxxxxxxxxxxxxxxxxxx")]}})

      # The stand-in PDS resolves no handle; the invite's group's DID
      # document names this one.
      assert {:ok, _} =
               AtMcp.Effects.spaces(
                 ctx.effects,
                 :join_group,
                 ["@G.groups.test"],
                 :accept_group_invite
               )

      assert_received {:joined, %{"group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx"}}

      assert {:error, %AtMcp.Effects.Failure{} = failure} =
               AtMcp.Effects.spaces(
                 ctx.effects,
                 :join_group,
                 ["nobody.groups.test"],
                 :accept_group_invite
               )

      assert inspect(failure) =~ "does not resolve"
    end

    # muse's inbox, 2026-12-07: one writer whose host refused failed the
    # whole read as upstream_rejected. The inbox is read as untrusted, and
    # what couldn't be read is said, beside the invites that could.
    test "a writer the helper couldn't read is said beside the invites it could, never failing the list",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      write_fixture(ctx, %{
        all: %{@inbox => [inbox_invite("did:plc:groupxxxxxxxxxxxxxxxxxxx")]},
        all_gaps: %{
          @inbox => %{
            writers: 73,
            skipped: [
              %{
                repo: "did:plc:spamxxxxxxxxxxxxxxxxxxxx",
                host: "https://elsewhere.example",
                error: "400 InvalidRequest"
              }
            ],
            unread: 22
          }
        }
      })

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, listed} = AtMcp.Effects.spaces(ctx.effects, :list_group_invites, [])
          send(self(), {:listed, listed})
        end)

      assert_received {:listed, listed}
      assert [%{group: %{did: "did:plc:groupxxxxxxxxxxxxxxxxxxx"}}] = listed.invites
      assert listed.unread_writers == 23
      assert listed.unread_note =~ "23 of the inbox's writers weren't read"
      assert listed.unread_note =~ "1 that couldn't be read"
      assert listed.unread_note =~ "22 past the 50 newest"

      assert log =~
               "skipped writer did:plc:spamxxxxxxxxxxxxxxxxxxxx at https://elsewhere.example (400 InvalidRequest)"

      {:ok, %{content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond({:ok, listed}, %{}, :invites)

      assert text =~ "weren't read"

      # Asked as untrusted: the helper reads each writer on its own.
      write_fixture(ctx, %{all_gaps: %{}})
      assert {:ok, clean} = AtMcp.Effects.spaces(ctx.effects, :list_group_invites, [])
      refute Map.has_key?(clean, :unread_writers)

      # A writer with more records than a listing takes from one writer
      # (security review of #508): said, though every writer was read.
      write_fixture(ctx, %{
        all_gaps: %{@inbox => %{writers: 2, skipped: [], unread: 0, capped: 1}}
      })

      assert {:ok, capped} = AtMcp.Effects.spaces(ctx.effects, :list_group_invites, [])
      assert capped.capped_writers == 1

      assert capped.unread_note =~
               "1 writer has more records than one listing takes from a writer (5)"
    end

    test "an invite's group is named as the group host names it", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, named} =
               AtMcp.Effects.spaces(ctx.effects, :invite_groups, [
                 ["did:plc:groupxxxxxxxxxxxxxxxxxxx"]
               ])

      assert named["did:plc:groupxxxxxxxxxxxxxxxxxxx"] == %{
               handle: "g.groups.test",
               display_name: "G"
             }
    end

    # Membership is two-sided: the member writes its confirmation in the
    # group's members space, which the roster counts.
    test "joining writes this account's confirmation in the group's members space; leaving removes it first",
         ctx do
      # Not in the group yet: joining is what makes it a member.
      Application.put_env(:at_mcp, :spaces_session_test_member, false)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_member) end)
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      members = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self"

      assert {:ok, joined} =
               AtMcp.Effects.spaces(
                 ctx.effects,
                 :join_group,
                 ["did:plc:groupxxxxxxxxxxxxxxxxxxx"],
                 :accept_group_invite
               )

      assert joined["confirmed"] == true
      # As the group host counts it.
      assert joined["group"].confirmed == true
      [put] = Enum.filter(calls(ctx.log), &(&1["method"] == "space.records.put"))

      assert %{"space" => ^members, "collection" => "org.atgrp.confirmation", "rkey" => "self"} =
               put["params"]

      assert {:ok, _, _} = DateTime.from_iso8601(put["params"]["record"]["createdAt"])

      assert {:ok, left} =
               AtMcp.Effects.spaces(ctx.effects, :leave_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx"
               ])

      assert left.confirmation_removed
      methods = Enum.map(calls(ctx.log), & &1["method"])
      assert "space.records.delete" in methods
      [del] = Enum.filter(calls(ctx.log), &(&1["method"] == "space.records.delete"))
      assert del["params"]["collection"] == "org.atgrp.confirmation"
    end

    # A confirmation is the member's own consent to appear in the roster: a
    # group can make someone a member who never asked.
    test "a membership this account never asked for gets no confirmation; one it asked for, admitted later, does",
         ctx do
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_member) end)
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)
      File.rm(AtMcp.Spaces.asked_path())

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_join)
        File.rm(AtMcp.Spaces.asked_path())

        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      alias AtMcp.Spaces.InboxTokens
      puts = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "space.records.put")) end

      # The stand-in group host lists this account as a member of a group it
      # never asked to join: InboxTokens confirms nothing.
      {_, _} = InboxTokens.vouch_all(InboxTokens.initial(), [{:agent, ctx.effects}])
      assert puts.() == 0

      # It asks; the group decides later. Admitted, the next first sight of
      # the group confirms it, once.
      Application.put_env(:at_mcp, :spaces_session_test_join, "pending")
      Application.put_env(:at_mcp, :spaces_session_test_member, false)

      assert {:ok, %{"status" => "pending"}} =
               AtMcp.Effects.spaces(ctx.effects, :join_group, ["did:plc:groupxxxxxxxxxxxxxxxxxxx"])

      assert puts.() == 0
      # Admitted later.
      Application.put_env(:at_mcp, :spaces_session_test_member, true)
      {_, state} = InboxTokens.vouch_all(InboxTokens.initial(), [{:agent, ctx.effects}])
      assert puts.() == 1
      {_, _} = InboxTokens.vouch_all(InboxTokens.initial(), [{:agent, ctx.effects}])
      assert puts.() == 1
      _ = state

      # And the account can confirm a group that added it, itself.
      assert {:ok, %{confirmed: true}} =
               AtMcp.Effects.spaces(
                 ctx.effects,
                 :confirm_group,
                 ["did:plc:groupxxxxxxxxxxxxxxxxxxx"],
                 :confirm_group_membership
               )

      assert puts.() == 2

      # One that isn't a member (never was, or left) has no membership to
      # confirm: refused in words, and nothing is written.
      Application.put_env(:at_mcp, :spaces_session_test_viewer, %{member: false})
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_viewer) end)
      state = %{effects: ctx.effects, tools: "full"}

      assert {:ok, %{isError: true} = refused, _} =
               AtMcp.MCP.Server.handle_call_tool(
                 "confirm_group_membership",
                 %{"group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx"},
                 state
               )

      [%{text: text}] = refused.content
      assert text =~ "isn't a member of"
      assert text =~ "nothing was written"
      refute text =~ "Done"
      assert puts.() == 2
    end

    test "create_group founds the group on the group host, makes its feed as the group, confirms the founder and asks the AppView in",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, made} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{
                   name: "Garden-Club",
                   display_name: "Garden Club",
                   description: "We grow",
                   join_policy: "invite"
                 }
               ])

      # createGroup with the handle under the host's domain.
      assert_received {:created, created}

      # Founded with the policy asked for, which the host then has.
      assert created == %{
               "handle" => "garden-club.groups.test",
               "displayName" => "Garden Club",
               "description" => "We grow",
               "joinPolicy" => "invite"
             }

      assert made.join_policy == "invite" and made.join_policy_confirmed

      assert made.group.did == "did:plc:newgroupxxxxxxxxxxxxxxxx" and made.role == "admin"

      assert made.feeds == [
               "at:space/did:plc:newgroupxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
             ]

      assert made.confirmed
      assert made.next =~ "invite_to_group (group: did:plc:newgroupxxxxxxxxxxxxxxxx)"
      assert made.notifications_member =~ "read grant"

      # One admin is one account away from a group nobody runs.
      assert made.second_admin =~ "add_group_admin"

      assert AtMcp.Reading.written("create_group", Jason.decode!(Jason.encode!(made))) =~
               "This account is its only admin"

      # Its feed, made as the group: members read and write, the bot reads.
      acts = Enum.filter(calls(ctx.log), &(&1["method"] == "group.act"))

      # The bot and moderator roles first: the feed's policy names them.
      [role, moderator | _] = acts

      assert role["params"]["space"] ==
               "at:space/did:plc:newgroupxxxxxxxxxxxxxxxx/org.atgrp.members/self"

      assert [%{"body" => %{"collection" => "org.atgrp.role", "rkey" => "bot"}}] =
               role["params"]["calls"]

      assert moderator["params"]["space"] ==
               "at:space/did:plc:newgroupxxxxxxxxxxxxxxxx/org.atgrp.members/self"

      assert [
               %{
                 "body" => %{
                   "collection" => "org.atgrp.role",
                   "rkey" => "moderator",
                   "record" => %{
                     "$type" => "org.atgrp.role",
                     "permissions" => ["include:org.atgrp.authModerate"]
                   }
                 }
               }
             ] = moderator["params"]["calls"]

      act = Enum.find(acts, &(&1["params"]["space"] =~ "town.delve.space.feed"))
      assert Enum.find_index(acts, &(&1 == act)) > 1
      assert act["params"]["group"] == "did:plc:newgroupxxxxxxxxxxxxxxxx"

      assert act["params"]["space"] ==
               "at:space/did:plc:newgroupxxxxxxxxxxxxxxxx/town.delve.space.feed/general"

      [%{"method" => "com.atproto.space.createSpace", "body" => space}] = act["params"]["calls"]

      assert space["policy"]["grants"] == [
               %{"role" => "member", "read" => true, "write" => true},
               %{"role" => "bot", "read" => true},
               %{
                 "role" => "moderator",
                 "read" => true,
                 "permissions" => ["space:*?collection=com.atproto.label.record"]
               }
             ]

      # The founder's confirmation, since it asked.
      assert Enum.any?(
               calls(ctx.log),
               &(&1["method"] == "space.records.put" and
                   &1["params"]["space"] ==
                     "at:space/did:plc:newgroupxxxxxxxxxxxxxxxx/org.atgrp.members/self")
             )

      # The AppView is asked to read the members space, then admitted as a
      # bot member once its request is there (the stand-in lists one).
      assert_receive {:request, :post, url, _, _}, 5_000
      assert url =~ "notification.registerSpace"

      assert {:ok, _} =
               AtMcp.Spaces.add_notifications_member(
                 session_of(),
                 "did:plc:newgroupxxxxxxxxxxxxxxxx"
               )

      admits =
        Enum.filter(
          calls(ctx.log),
          &(&1["method"] == "group.act" and &1["params"]["space"] =~ "org.atgrp.members")
        )

      writes =
        admits
        |> List.last()
        |> get_in(["params", "calls"])
        |> Enum.map(& &1["body"]["collection"])

      assert writes == ["org.atgrp.role", "org.atgrp.membership"]

      membership =
        admits |> List.last() |> get_in(["params", "calls"]) |> List.last() |> get_in(["body"])

      assert membership["rkey"] == "did:web:api.delve.town"
      assert membership["record"]["roles"] == ["member", "bot"]
    end

    # A group founded here has moderators who can take a post down: the
    # role and the discussion's label grant (enforced by the group host),
    # and the `!takedown` label such a moderator writes, as the group,
    # leaves the post out of the feed at_mcp reads.
    test "a group founded here lets its moderators take a post down in its discussion", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, %{feeds: [feed]}} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "garden", display_name: "Garden"}
               ])

      [space] =
        for %{"method" => "group.act", "params" => p} <- calls(ctx.log),
            %{"method" => "com.atproto.space.createSpace", "body" => b} <- p["calls"],
            do: b

      grant = Enum.find(space["policy"]["grants"], &(&1["role"] == "moderator"))
      assert grant["read"]
      assert grant["permissions"] == ["space:*?collection=com.atproto.label.record"]

      col = AtMcp.Network.collection(:post)
      uri = fn rkey -> "#{feed}/did:plc:friendxxxxxxxxxxxxxxxxxx/#{col}/#{rkey}" end

      post = fn rkey ->
        %{
          "repo" => "did:plc:friendxxxxxxxxxxxxxxxxxx",
          "collection" => col,
          "rkey" => rkey,
          "uri" => uri.(rkey),
          "valid" => true,
          "record" => %{"text" => "post #{rkey}", "createdAt" => "2026-11-29T10:00:00.000Z"}
        }
      end

      # In the collection the moderator grant names, in the group's own
      # repository, as a moderator acting for the group writes it.
      takedown = %{
        "repo" => "did:plc:newgroupxxxxxxxxxxxxxxxx",
        "collection" => "com.atproto.label.record",
        "rkey" => "l1",
        "valid" => true,
        "record" => %{"val" => "!takedown", "uri" => uri.("3k1")}
      }

      File.write!(
        ctx.fixture,
        Jason.encode!(%{all: %{feed => [post.("3k1"), post.("3k2"), takedown]}})
      )

      assert {:ok, %{items: items}} = AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, nil])
      assert Enum.map(items, & &1.uri) == [uri.("3k2")]
    end

    # As the web app founds a group on Dec 1: the town AppView reads it
    # through the read grant a member approves, never as a member, unless
    # the member path is switched on (AT_MCP_SPACES_MEMBER_PATH).
    # #406: an account that can't write its founder's confirmation (here,
    # no OAuth session and no login key) is refused before the group host
    # is told anything, with what is missing; never a group without its
    # founder in its roster.
    test "create_group from an account that can't confirm founds nothing, and says what's missing",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, Jason.encode!(%{unheld: true}))

      assert {:error, %AtMcp.Effects.Failure{detail: :sign_in_needed, message: message} = f} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "garden-club", display_name: "Garden Club"}
               ])

      assert message =~ "No group was founded"
      assert message =~ "at_mcp-accounts login"
      assert message =~ "signs in with a login key of its own"
      refute_received {:created, _}

      assert {:ok, %{isError: true, structuredContent: %{code: "sign_in_needed"}}, _} =
               AtMcp.MCP.Tools.respond({:error, f}, %{effects: ctx.effects})
    end

    # #406: a confirmation refused after the group was founded is a failure
    # that names the group and what finishes it, never a founding.
    test "create_group whose founder's confirmation is refused reports a failure, not a founding",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, Jason.encode!(%{refuse_confirmation: true}))

      assert {:error,
              %AtMcp.Effects.Failure{
                detail: {:founder_unconfirmed, "did:plc:newgroupxxxxxxxxxxxxxxxx"},
                message: message
              } = f} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "garden-club", display_name: "Garden Club"}
               ])

      assert_received {:created, _}
      assert message =~ "was founded"
      assert message =~ "wasn't written (confirmation refused)"
      assert message =~ "confirm_group_membership with group did:plc:newgroupxxxxxxxxxxxxxxxx"

      assert {:ok,
              %{
                isError: true,
                structuredContent: %{code: "group_founder_unconfirmed", retry: "no"},
                content: [%{text: text}]
              }, _} = AtMcp.MCP.Tools.respond({:error, f}, %{effects: ctx.effects})

      assert text =~ "don't call create_group again"
      refute text =~ "Founded the group"
    end

    # The founder's town_notifications false holds even when the founding
    # didn't finish: a later sync never approves the AppView's grant there.
    test "create_group records a declined town AppView even when the founder's confirmation is refused",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, Jason.encode!(%{refuse_confirmation: true}))
      group = "did:plc:newgroupxxxxxxxxxxxxxxxx"
      dir = Path.join(System.tmp_dir!(), "town-choice-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      Application.put_env(:at_mcp, :town_choice_path, Path.join(dir, "town-declined.json"))

      on_exit(fn ->
        Application.delete_env(:at_mcp, :town_choice_path)
        File.rm_rf!(dir)
      end)

      refute AtMcp.Spaces.TownChoice.declined?(group)

      assert {:error, %AtMcp.Effects.Failure{detail: {:founder_unconfirmed, ^group}}} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "garden-club", display_name: "Garden Club", town_notifications: false}
               ])

      assert AtMcp.Spaces.TownChoice.declined?(group)
    end

    test "create_group admits the AppView as a bot member only with the member path on", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_member_path) end)

      admitted? = fn ->
        Enum.any?(calls(ctx.log), fn
          %{"method" => "group.act", "params" => p} ->
            Enum.any?(
              p["calls"],
              &(&1["body"]["collection"] == "org.atgrp.membership" and
                  &1["body"]["rkey"] == "did:web:api.delve.town")
            )

          _ ->
            false
        end)
      end

      refute AtMcp.Spaces.member_path?()

      assert {:ok, made} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "open", display_name: "Open", join_policy: "open"}
               ])

      assert made.appview == %{status: "awaiting_grant"}
      assert made.notifications_member =~ "read-only access"
      refute made.notifications_member =~ "bot member"

      text = AtMcp.Reading.written("create_group", Jason.decode!(Jason.encode!(made)))
      assert text =~ "once its read grant is approved"
      assert text =~ "approve_group_app"
      refute text =~ "bot member"

      # The AppView's request to join is there (the stand-in lists one), and
      # still it isn't admitted.
      Process.sleep(500)
      refute admitted?.()

      Application.put_env(:at_mcp, :spaces_member_path, true)

      assert {:ok, %{appview: %{status: "bot_member"}, notifications_member: member}} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "opted", display_name: "Opted", join_policy: "open"}
               ])

      assert member =~ "bot member"

      assert Enum.any?(1..50, fn _ ->
               admitted?.() || (Process.sleep(100) && false)
             end)
    end

    test "create_group says when the group host has another join policy than the one asked for",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      Application.put_env(:at_mcp, :spaces_session_test_policy, "open")
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_policy) end)

      assert {:ok, made} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "closed", display_name: "Closed", join_policy: "invite"}
               ])

      assert made.join_policy == "open"
      refute made.join_policy_confirmed
      assert made.join_policy_note =~ "not invite"
    end

    test "create_group says plainly why a group wasn't made, and checks the name before sending anything",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_create) end)

      create = fn name ->
        AtMcp.Effects.spaces(ctx.effects, :create_group, [%{name: name, display_name: "G"}])
      end

      assert {:error, %AtMcp.Effects.Failure{message: bad}} = create.("not a label")
      assert bad =~ "one label of letters, numbers and hyphens"
      refute_received {:created, _}

      for {answer, says} <- [
            {{400, "HandleTaken", "taken"}, "garden.groups.test is taken: choose another name."},
            {{403, "NotAllowed", "groups.example starts groups for its town's members"},
             "The group host refused (groups.example starts groups for its town's members). No group was made."},
            {{503, "FounderCheckUnavailable", "the AppView is down"},
             "No group was made; try again in a minute."}
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_create, answer)
        assert {:error, %AtMcp.Effects.Failure{message: message}} = create.("garden")
        assert message =~ says
      end
    end

    test "create_group refuses a blank name before sending anything, and trims the name it founds with",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      for blank <- ["   ", ""] do
        result =
          AtMcp.Effects.spaces(ctx.effects, :create_group, [
            %{name: "garden", display_name: blank}
          ])

        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: message}} =
                 result

        assert message =~ "display_name is blank"
        refute_received {:created, _}

        {:ok, %{structuredContent: %{code: "invalid_arguments"}}, _} =
          AtMcp.MCP.Tools.respond(result, %{})
      end

      assert {:ok, made} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "garden", display_name: "  Garden club  "}
               ])

      assert_received {:created, %{"displayName" => "Garden club"}}
      assert made.group.display_name == "Garden club"
    end

    # The fake's getActorGroups lists "G", which this account is an admin of.
    test "create_group founds a group with a name this account already runs, and says so", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, again} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "second", display_name: " g "}
               ])

      assert_received {:created, _}
      assert again.name_note =~ "You already run a group called g (g.groups.test)"

      assert AtMcp.Reading.written("create_group", Jason.decode!(Jason.encode!(again))) =~
               "You already run a group called g"

      assert {:ok, fresh} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "other", display_name: "Other"}
               ])

      assert fresh.name_note == nil
    end

    test "the group host's refusals have at_mcp's own codes and a next step, and name none of its methods",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_create)
        Application.delete_env(:at_mcp, :spaces_session_test_authorization)
      end)

      said = fn result ->
        {:ok, %{structuredContent: structured, content: [%{text: text}]}, _} =
          AtMcp.MCP.Tools.respond(result, %{})

        refute text =~ "account's service"
        refute text =~ "org.atgrp"
        refute structured.message =~ "org.atgrp"
        {structured, text}
      end

      # A founding refusal.
      Application.put_env(
        :at_mcp,
        :spaces_session_test_create,
        {403, "NotAllowed", "groups.test starts groups for its town's members"}
      )

      {founding, _} =
        said.(
          AtMcp.Effects.spaces(ctx.effects, :create_group, [%{name: "g2", display_name: "G2"}])
        )

      assert founding.code == "group_founding_not_allowed"
      assert founding.retry == "no"
      assert founding.http_status == 403

      # Acting as the group, refused by a role that doesn't allow it, in
      # the helper's words, which name the method and a scope.
      on_exit(fn -> File.write!(ctx.fixture, Jason.encode!(%{})) end)

      invite = fn ->
        AtMcp.Effects.spaces(ctx.effects, :invite_to_group, [
          "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          "did:plc:newcomerxxxxxxxxxxxxxxxx",
          nil
        ])
      end

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          group_refuse: "Forbidden",
          group_refuse_status: 403,
          group_refuse_message:
            "com.atproto.space.putRecord answered 403 Forbidden: org.atgrp.internal.getGroupAuth needs rpc:org.atgrp.internal.getGroupAuth"
        })
      )

      {forbidden, text} = said.(invite.())
      assert forbidden.code == "group_not_allowed"
      assert forbidden.group_host_error == "Forbidden"
      assert text =~ "ask one of the group's admins"
      refute text =~ "rpc:"
      refute text =~ "putRecord"
      refute text =~ "org.atgrp"

      # Words of its own that name nothing internal are quoted after at_mcp's.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          group_refuse: "Conflict",
          group_refuse_status: 409,
          group_refuse_message:
            "com.atproto.space.putRecord answered 409 Conflict: someone else is inviting them"
        })
      )

      {conflict, text} = said.(invite.())
      assert conflict.code == "group_host_refused"
      assert text =~ ~s(The group host said: "someone else is inviting them")

      # The warm path: the host was found (its describeServer is known), then
      # its name stops resolving where the helper calls it as the group.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          group_refuse: "no_such_host",
          group_refuse_status: nil,
          group_refuse_message: "group-host.invalid doesn't resolve: DNS has no answer for it"
        })
      )

      {warm, text} = said.(invite.())
      assert warm.code == "group_host_unavailable"
      assert warm.retry == "after"
      assert text =~ "its address doesn't resolve"
      refute text =~ "Change the request"
      refute text =~ "group-host.invalid"

      # A lookup that failed for now (EAI_AGAIN, as the helper says it): not
      # a name that doesn't resolve.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          group_refuse: "dns_unavailable",
          group_refuse_status: nil,
          group_refuse_message: "groups.test's address couldn't be looked up just now"
        })
      )

      {later, text} = said.(invite.())
      assert later.code == "group_host_unavailable"
      assert later.retry == "after"
      assert text =~ "its address couldn't be looked up just now"
      refute text =~ "doesn't resolve"

      # The cold path: a group host whose name doesn't resolve couldn't be
      # reached (its describeServer, the first call): not a request it
      # turned down, and nothing to change but to wait.
      File.write!(ctx.fixture, Jason.encode!(%{}))
      host = Application.get_env(:at_mcp, :group_host)
      on_exit(fn -> Application.put_env(:at_mcp, :group_host, host) end)
      Application.put_env(:at_mcp, :group_host, unresolvable("unresolved-host.test"))
      # The group is there too, as its DID document says, freshly resolved.
      AtMcp.Spaces.GroupHosts.forget_all()

      {unreachable, text} = said.(invite.())
      assert unreachable.code == "group_host_unavailable"
      assert unreachable.retry == "after"
      assert text =~ "its address doesn't resolve"
      refute text =~ "Change the request"
      refute text =~ "turned this request down"
      Application.put_env(:at_mcp, :group_host, host)
    end

    # A batch as the group (the AppView's bot role, then its membership)
    # whose first write went through before the group host's name stopped
    # resolving: said as what was written and what wasn't.
    test "a batch as the group that fails part way says what was written and what wasn't", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> File.write!(ctx.fixture, Jason.encode!(%{})) end)

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          group_refuse: "no_such_host",
          group_refuse_after: 1,
          group_refuse_message: "groups.test doesn't resolve: DNS has no answer for it"
        })
      )

      result =
        AtMcp.Spaces.add_notifications_member(session_of(), "did:plc:groupxxxxxxxxxxxxxxxxxxx")

      assert {:error, %AtMcp.Effects.Failure{detail: {:partially_done, 1, :no_such_host}}} =
               result

      {:ok, %{structuredContent: structured, content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond(result, %{})

      assert structured.code == "group_partially_done"
      assert text =~ "The group's role record was written; the group's membership record wasn't"
      assert text =~ "the group host's address stopped resolving"
      refute text =~ "Nothing was changed"

      # The same failure before any write: nothing was changed.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{group_refuse: "no_such_host", group_refuse_status: nil})
      )

      {:ok, %{structuredContent: %{code: "group_host_unavailable"}, content: [%{text: before}]},
       _} =
        AtMcp.MCP.Tools.respond(
          AtMcp.Spaces.add_notifications_member(session_of(), "did:plc:groupxxxxxxxxxxxxxxxxxxx"),
          %{}
        )

      assert before =~ "Nothing was changed"

      # No answer for the second write, after the first went through: may
      # have been done, through the write path as a tool call goes (an
      # unknown outcome), and said as such, never as the account's service's.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          group_refuse: "transport",
          group_refuse_class: "indeterminate",
          group_refuse_after: 1,
          group_refuse_message: "groups.test didn't answer"
        })
      )

      result =
        AtMcp.Effects.spaces(ctx.effects, :add_notifications_member, [
          "did:plc:groupxxxxxxxxxxxxxxxxxxx"
        ])

      {:ok, %{structuredContent: unknown, content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond(result, %{})

      assert unknown.code == "group_partially_done"
      assert unknown.retry == "check_first"
      assert unknown.outcome == "unknown"

      assert text =~
               "The group's role record was written; whether the group's membership record was is unknown"

      assert text =~ "Check the group before trying again"
      refute text =~ "account's service"
      refute text =~ "Nothing was changed"

      # The group host refusing this account's credentials after the first
      # write: that write stands, the rest wasn't done, and nothing recovers
      # the session to send it all again. Through the write path, as a tool
      # call goes.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          group_refuse: "invalid_token",
          group_refuse_class: "auth_refused",
          group_refuse_after: 1,
          group_refuse_message: "com.atproto.space.putRecord answered 401 invalid_token"
        })
      )

      acts = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "group.act")) end
      before_acts = acts.()

      result =
        AtMcp.Effects.spaces(ctx.effects, :add_notifications_member, [
          "did:plc:groupxxxxxxxxxxxxxxxxxxx"
        ])

      assert acts.() == before_acts + 1

      {:ok, %{structuredContent: creds, content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond(result, %{})

      assert creds.code == "group_partially_done"
      assert creds.retry == "no"
      assert text =~ "The group's role record was written; the group's membership record wasn't"
      assert text =~ "the group host refused this account's credentials"
      assert text =~ "Check the group before trying again"
      refute text =~ "account's service"
      refute text =~ "Nothing was applied"
      refute text =~ "Nothing was changed"
      refute text =~ "didn't answer"

      # A count of completed calls that isn't one of the batch's: unknown,
      # never a crash.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          group_refuse: "no_such_host",
          group_refuse_after: 1,
          group_refuse_completed: 5
        })
      )

      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :indeterminate,
                detail: {:partially_done, nil, "no_such_host"},
                message: some
              }} =
               AtMcp.Spaces.add_notifications_member(
                 session_of(),
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx"
               )

      assert some =~ "Some of this may have been done"

      # A count that is there but isn't one: unknown too, never a definite
      # refusal.
      for completed <- [-1, 0, "1"] do
        File.write!(
          ctx.fixture,
          Jason.encode!(%{
            group_refuse: "no_such_host",
            group_refuse_after: 1,
            group_refuse_completed: completed
          })
        )

        assert {:error,
                %AtMcp.Effects.Failure{
                  kind: :indeterminate,
                  detail: {:partially_done, nil, "no_such_host"},
                  message: unknown
                }} =
                 AtMcp.Spaces.add_notifications_member(
                   session_of(),
                   "did:plc:groupxxxxxxxxxxxxxxxxxxx"
                 ),
               inspect(completed)

        assert unknown =~ "Some of this may have been done"
        assert unknown =~ "a count of completed calls at_mcp couldn't use"
        refute unknown =~ "than was asked"
      end
    end

    # A refusal of an app's request, of any kind but ExpiredRequest, is
    # at_mcp's own sentence: the host's words (which tell a person to go
    # back to the app) are never passed on.
    test "a preview of a request the group host refuses says so in at_mcp's words alone", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_authorization) end)

      for {status, error, said} <- [
            {404, "ExpiredRequest",
             "this sign-in request has expired; go back to the app and try again"},
            {404, "NotFound", "no such request: go back to the app"},
            {403, "Forbidden",
             "org.atgrp.internal.getAuthorization needs rpc:org.atgrp.internal.getAuthorization"},
            {409, "Conflict", "go back to the app and try again"}
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_authorization, {status, error, said})

        for result <- [
              AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req", nil]),
              AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req", nil, false])
            ] do
          {:ok, %{structuredContent: structured, content: [%{text: text}]}, _} =
            AtMcp.MCP.Tools.respond(result, %{})

          assert structured.code == "request_not_offered", inspect({status, error})
          assert text =~ "doesn't offer that request"
          assert text =~ "ask the app for a new sign-in link"
          refute text =~ "go back to the app"
          refute text =~ "The group host said"
          refute text =~ "org.atgrp"
          refute Map.has_key?(structured, :group_host_error)
        end
      end

      refute_received {:approved, _}
      refute_received {:declined, _}
    end

    # Every other class of failure on that path, too: the group host's own
    # words never reach the text or the structured result.
    test "a request the group host can't check says so in at_mcp's words alone, whatever the failure",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      host = Application.get_env(:at_mcp, :group_host)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_authorization)
        Application.put_env(:at_mcp, :group_host, host)
      end)

      words = "secret host words: go back to the app"

      calls = fn ->
        for result <- [
              AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req", nil]),
              AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req", nil, false])
            ] do
          {:ok, %{structuredContent: structured, content: [%{text: text}]}, _} =
            AtMcp.MCP.Tools.respond(result, %{})

          refute text =~ "secret host words"
          refute Jason.encode!(structured) =~ "secret host words"
          refute text =~ "account's service"
          refute Map.has_key?(structured, :upstream_message)
          {structured, text}
        end
      end

      for {status, error, code, says} <- [
            {401, "AuthRequired", "group_host_credentials_refused",
             "tell the person who runs you"},
            {500, "InternalServerError", "group_host_unavailable", "it answered 500"},
            {501, "MethodNotImplemented", "group_host_unavailable", "it answered 501"},
            {503, "Unavailable", "group_host_unavailable", "it answered 503"}
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_authorization, {status, error, words})

        for {structured, text} <- calls.() do
          assert structured.code == code, inspect({status, structured})
          assert text =~ says
          assert text =~ "Nothing was approved"
        end
      end

      # No answer at all.
      Application.put_env(:at_mcp, :group_host, "http://127.0.0.1:1")

      for {structured, text} <- calls.() do
        assert structured.code == "group_host_unavailable", inspect(structured)
        assert text =~ "it didn't answer"
      end

      # A name DNS has no answer for, stubbed.
      Application.put_env(:at_mcp, :group_host, unresolvable("unresolved-host.test"))

      for {structured, text} <- calls.() do
        assert structured.code == "group_host_unavailable", inspect(structured)
        assert text =~ "its address doesn't resolve"
      end

      refute_received {:approved, _}
      refute_received {:declined, _}
    end

    test "get_my_groups never checks or offers the AppView's request itself, and an approval still says what it did",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      host = Application.get_env(:at_mcp, :group_host)

      on_exit(fn ->
        for k <- [
              :spaces_session_test_register_status,
              :spaces_session_test_authorization,
              :spaces_session_test_redirect,
              :spaces_session_test_group_reads
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{status: "grantNeeded", requestUri: "urn:req:stale"}
      ])

      Application.put_env(:at_mcp, :spaces_session_test_group_reads, self())

      # A read of the account's groups asks the AppView and the group host
      # nothing about the AppView's request, whatever the host would say of
      # it, and offers none: the background sync approves what it asks.
      flush = fn flush ->
        receive do
          :authorization_read -> flush.(flush)
        after
          0 -> :ok
        end
      end

      groups = fn ->
        _ = receive_all_registers(0)
        flush.(flush)
        {:ok, %{groups: [g]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [true])
        assert receive_all_registers(0) == 0
        refute_received :authorization_read

        for k <- [
              :appview_request,
              :appview_request_used,
              :appview_delivery,
              :appview_request_expired,
              :appview_request_unavailable
            ],
            do: assert(Map.get(g, k) == nil, "#{k} is #{inspect(Map.get(g, k))}")

        text = AtMcp.Reading.groups(Jason.decode!(Jason.encode!(%{groups: [g]})))
        refute text =~ "urn:req:stale"
        {g, text}
      end

      for answer <- [
            {400, "InvalidRequest", "This request has expired: go back to the app"},
            {404, "NotFound", "no such request"},
            {400, "ExpiredRequest",
             "this sign-in request has expired; go back to the app and try again"},
            town_read(:group)
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_authorization, answer)
        groups.()
      end

      # group-host 0.6.1's answer for a request that expired or was used,
      # as preview_group_app says it, in at_mcp's own words.
      Application.put_env(
        :at_mcp,
        :spaces_session_test_authorization,
        {400, "ExpiredRequest",
         "this sign-in request has expired; go back to the app and try again"}
      )

      {:ok, %{structuredContent: %{code: "request_expired"}, content: [%{text: said}]}, _} =
        AtMcp.MCP.Tools.respond(
          AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req:stale", nil]),
          %{}
        )

      refute said =~ "The group host said"
      refute said =~ "go back to the app"

      # Approved and delivered, but the AppView still asks: used, delivered,
      # not reading, so not approved and not done.
      Application.put_env(:at_mcp, :spaces_session_test_authorization, town_read(:group))
      Application.put_env(:at_mcp, :spaces_session_test_redirect, host <> "/callback?code=c")

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req:stale", nil])

      assert {:ok, used} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req:stale", nil, true])

      assert_received {:approved, %{"requestUri" => "urn:req:stale"}}
      assert_received {:callback, "code=c"}

      assert %{consumed: true, delivered: "yes", reading: false, approved: false} = used
      refute used.note =~ "Done"
      refute Map.has_key?(used, :redirect_url)
      refute AtMcp.Reading.group_app(Jason.decode!(Jason.encode!(used))) =~ "Approved."

      # And a read after it still asks nothing.
      groups.()

      # Answers that don't say it reads the group aren't taken as reading:
      # an empty one, one with an unknown status, a grantNeeded with no
      # request in it.
      for answer <- [%{}, %{status: "pending"}, %{status: "grantNeeded"}] do
        Application.put_env(:at_mcp, :spaces_session_test_register_status, [answer])
        uri = "urn:req:#{System.unique_integer([:positive])}"
        assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :preview_group_app, [uri, nil])

        assert {:ok, %{delivered: "yes", reading: false, approved: false} = r} =
                 AtMcp.Effects.spaces(ctx.effects, :approve_group_app, [uri, nil, true]),
               inspect(answer)

        refute r.note =~ "Done", inspect(answer)
      end

      # Once the AppView says it reads the group, the approval is done.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, "registered")

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req:fresh", nil])

      assert {:ok, done} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req:fresh", nil, true])

      assert %{consumed: true, delivered: "yes", reading: true, approved: true} = done
      assert done.note =~ "Done"
    end

    test "the town AppView's approval is delivered only to its own callback, and nowhere else",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      host = Application.get_env(:at_mcp, :group_host)
      port = URI.parse(host).port

      on_exit(fn ->
        for k <- [
              :spaces_session_test_authorization,
              :spaces_session_test_redirect,
              :spaces_session_test_appview_callbacks
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      Application.put_env(:at_mcp, :spaces_session_test_authorization, town_read(:group))
      Application.put_env(:at_mcp, :spaces_session_test_redirect, host <> "/callback?code=c")

      # Another path on the same host, then the same path at another origin
      # (the same server, by its address): each refused before any request
      # is made to it.
      for callbacks <- [
            [host <> "/oauth/callback"],
            ["http://127.0.0.1:#{port}/callback"]
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_appview_callbacks, callbacks)

        assert {:error, %AtMcp.Effects.Failure{detail: :redirect_refused}} =
                 AtMcp.Spaces.deliver_to_appview(host <> "/callback?code=c")

        assert {:ok, _} =
                 AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req:pin", nil])

        assert {:ok, %{consumed: true, delivered: "no", approved: false} = r} =
                 AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req:pin", nil, true])

        assert r.note =~ "isn't the town AppView's callback"
        # Not delivered, so reading wasn't checked, and isn't said either way.
        assert r.reading == nil
        assert r.note =~ "whether it reads the group wasn't checked"
        refute r.note =~ "doesn't read the group"
        refute_received {:callback, _}
      end

      # Another host altogether: refused before it is looked up, so the
      # answer is the pin's, not a name that doesn't resolve.
      Application.delete_env(:at_mcp, :spaces_session_test_appview_callbacks)

      assert {:error, %AtMcp.Effects.Failure{detail: :redirect_refused}} =
               AtMcp.Spaces.deliver_to_appview("https://elsewhere.invalid/callback?code=c")

      # Its own callback: delivered.
      assert {:ok, _} = AtMcp.Spaces.deliver_to_appview(host <> "/callback?code=c")
      assert_received {:callback, "code=c"}

      # Outside a local test network, http and loopback are refused, with
      # nothing fetched: not its metadata, not its callback.
      Application.delete_env(:at_mcp, :spaces_allow_http)

      for redirect <- [host <> "/callback?code=c", "https://127.0.0.1:#{port}/callback?code=c"] do
        assert {:error, %AtMcp.Effects.Failure{detail: :redirect_refused, message: m}} =
                 AtMcp.Spaces.deliver_to_appview(redirect)

        assert m =~ "isn't an https address off this machine"
      end

      refute_received {:callback, _}
    end

    test "a town AppView request approved by hand is held to read alone and to what was previewed",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_authorization) end)

      # The town AppView asking for more than read: refused before approving.
      more = [%{scope: "atproto"}, %{scope: "include:org.atgrp.authManageAdmin"}]

      Application.put_env(:at_mcp, :spaces_session_test_authorization, %{
        client: %{clientId: AtMcp.Spaces.appview_client_id()},
        requested: more,
        groups: [
          %{
            did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
            handle: "g.groups.test",
            granted: more,
            withheld: []
          }
        ]
      })

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req:more", nil])

      assert {:error, %AtMcp.Effects.Failure{detail: :more_than_read}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req:more", nil, true])

      refute_received {:approved, _}

      # Previewed as read alone, then the host would grant more: refused.
      Application.put_env(:at_mcp, :spaces_session_test_authorization, town_read(:group))

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req:grew", nil])

      grown = town_read(:group)

      Application.put_env(
        :at_mcp,
        :spaces_session_test_authorization,
        put_in(grown, [:groups, Access.at(0), :granted], [
          %{scope: "atproto"},
          %{scope: "space:org.atgrp.members?authority=self&action=read"},
          %{scope: "space:town.delve.space.feed?authority=self&action=read"}
        ])
      )

      assert {:error, %AtMcp.Effects.Failure{detail: :not_previewed, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req:grew", nil, true])

      assert message =~ "other than its preview showed"
      refute_received {:approved, _}
    end

    test "a delivery that times out is unknown, never delivered", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      host = Application.get_env(:at_mcp, :group_host)

      # A callback that takes the connection and never answers.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      holder =
        spawn(fn ->
          {:ok, socket} = :gen_tcp.accept(listen)
          Process.sleep(:infinity) && socket
        end)

      callback = "http://127.0.0.1:#{port}/callback"

      on_exit(fn ->
        Process.exit(holder, :kill)
        :gen_tcp.close(listen)

        for k <- [
              :spaces_session_test_authorization,
              :spaces_session_test_redirect,
              :spaces_session_test_appview_callbacks,
              :spaces_session_test_register_status,
              :callback_timeout_ms
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      Application.put_env(:at_mcp, :callback_timeout_ms, 300)

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{status: "grantNeeded", requestUri: "urn:req:slow"}
      ])

      Application.put_env(:at_mcp, :spaces_session_test_appview_callbacks, [callback])
      Application.put_env(:at_mcp, :spaces_session_test_authorization, town_read(:group))
      Application.put_env(:at_mcp, :spaces_session_test_redirect, callback <> "?code=c")
      _ = host

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req:slow", nil])

      assert {:ok, %{consumed: true, delivered: "unknown", approved: false} = r} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req:slow", nil, true])

      assert r.note =~ "whether it reached the town AppView is unknown"

      # get_my_groups offers no request either way: the sync approves it.
      {:ok, %{groups: [g]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [true])
      assert Map.get(g, :appview_request) == nil
      assert Map.get(g, :appview_request_used) == nil

      # The AppView then says it reads the group: done, and the copy keeps
      # that the delivery itself is unknown, never that it reached.
      Application.put_env(:at_mcp, :spaces_session_test_register_status, "registered")

      assert {:ok, _} =
               AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req:slow2", nil])

      assert {:ok, %{delivered: "unknown", reading: true, approved: true} = r} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req:slow2", nil, true])

      assert r.note =~ "delivery of the approval arrived is unknown"
      refute r.note =~ "it was delivered"
      refute r.note =~ "reached the town AppView"
    end

    test "an approval whose app can't be reached securely says so in plain words, as text and result",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      {:ok, _} = Application.ensure_all_started(:ssl)
      dir = Path.join(System.tmp_dir!(), "at_mcp-tls-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      key = Path.join(dir, "key.pem")
      cert = Path.join(dir, "cert.pem")

      {_, 0} =
        System.cmd(
          "openssl",
          [
            "req",
            "-x509",
            "-newkey",
            "ec",
            "-pkeyopt",
            "ec_paramgen_curve:prime256v1",
            "-nodes",
            "-keyout",
            key,
            "-out",
            cert,
            "-days",
            "1",
            "-subj",
            "/CN=127.0.0.1"
          ],
          stderr_to_stdout: true
        )

      {:ok, listen} = :ssl.listen(0, certfile: cert, keyfile: key, reuseaddr: true)
      {:ok, {_, port}} = :ssl.sockname(listen)

      acceptor =
        spawn(fn ->
          Stream.repeatedly(fn ->
            with {:ok, socket} <- :ssl.transport_accept(listen), do: :ssl.handshake(socket, 5_000)
          end)
          |> Enum.take(2)
        end)

      on_exit(fn ->
        Process.exit(acceptor, :kill)
        :ssl.close(listen)
      end)

      redirect = "https://127.0.0.1:#{port}/callback?code=c"

      assert {:error, %AtMcp.Effects.Failure{detail: :callback_unreached, message: message}} =
               AtMcp.Spaces.deliver_redirect(redirect)

      assert message ==
               "Couldn't reach 127.0.0.1:#{port} securely (its certificate isn't trusted here). The app's sign-in wasn't delivered, so nothing was sent to it."
               |> String.replace("127.0.0.1:#{port}", "127.0.0.1")

      # Through founding, where the AppView's grant is delivered: the reason
      # in the result and its text is the same plain sentence.
      read = [
        %{scope: "atproto"},
        %{scope: "space:org.atgrp.members?authority=self&action=read"},
        %{scope: "space:town.delve.space.feed?authority=self&action=read"}
      ]

      Application.put_env(:at_mcp, :spaces_session_test_authorization, %{
        client: %{clientId: AtMcp.Spaces.appview_client_id()},
        requested: read,
        groups: [%{did: "did:plc:newgroupxxxxxxxxxxxxxxxx", granted: read}]
      })

      Application.put_env(:at_mcp, :spaces_session_test_redirect, redirect)

      Application.put_env(:at_mcp, :spaces_session_test_appview_callbacks, [
        "https://127.0.0.1:#{port}/callback"
      ])

      Application.put_env(:at_mcp, :spaces_session_test_register_status, [
        %{status: "grantNeeded", requestUri: "urn:req:tls"},
        %{status: "registered"}
      ])

      on_exit(fn ->
        for k <- [
              :spaces_session_test_authorization,
              :spaces_session_test_redirect,
              :spaces_session_test_register_status,
              :spaces_session_test_appview_callbacks
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, made} =
               AtMcp.Effects.spaces(ctx.effects, :create_group, [
                 %{name: "tls", display_name: "TLS"}
               ])

      assert %{status: "not_yet", why: why} = made.appview
      assert why =~ "securely (its certificate isn't trusted here)"
      text = AtMcp.Reading.written("create_group", Jason.decode!(Jason.encode!(made)))

      for shown <- [why, text, Jason.encode!(made)] do
        refute shown =~ "%"
        refute shown =~ "TransportError"
        refute shown =~ "tls_alert"
      end
    end

    # A member already gets no invite, and the group host's raw refusal of
    # one isn't what's said.
    test "invite_to_group to someone already a member sends nothing and says so", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.put", %{
          did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          space: "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self",
          collection: "org.atgrp.membership",
          rkey: "did:plc:friendxxxxxxxxxxxxxxxxxx",
          record: %{"$type" => "org.atgrp.membership", "roles" => ["member"]}
        })

      acts = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "group.act")) end
      before = acts.()

      assert {:error, %AtMcp.Effects.Failure{detail: :already_member, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :invite_to_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx",
                 nil
               ])

      assert message =~ "already a member" and message =~ "no invite was sent"
      assert acts.() == before
    end

    # The group host's refusal, put in at_mcp's own words: said as at_mcp's,
    # never as the group host's.
    test "invite_to_group to someone with no invite inbox says so as at_mcp's", ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, Jason.encode!(%{group_refuse: "InboxNotFound"}))
      on_exit(fn -> File.write!(ctx.fixture, Jason.encode!(%{})) end)

      result =
        AtMcp.Effects.spaces(ctx.effects, :invite_to_group, [
          "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          "did:plc:newcomerxxxxxxxxxxxxxxxx",
          nil
        ])

      assert {:error, %AtMcp.Effects.Failure{detail: :no_invite_inbox, service: nil}} = result

      {:ok, %{structuredContent: structured, content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond(result, %{})

      assert structured.code == "no_invite_inbox"
      assert text =~ "has no invite inbox yet"
      refute text =~ "The group host said"
      refute text =~ "account's service"
    end

    test "invite_to_group writes the invite as the group into their inbox; join requests are listed, admitted and denied",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, %{invited: "did:plc:friendxxxxxxxxxxxxxxxxxx", invite: invite}} =
               AtMcp.Effects.spaces(ctx.effects, :invite_to_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx",
                 "join us"
               ])

      assert invite =~ "at:space/did:plc:friendxxxxxxxxxxxxxxxxxx/org.atgrp.inbox/self"
      act = calls(ctx.log) |> Enum.filter(&(&1["method"] == "group.act")) |> List.last()

      assert act["params"]["space"] ==
               "at:space/did:plc:friendxxxxxxxxxxxxxxxxxx/org.atgrp.inbox/self"

      [%{"method" => "com.atproto.space.createRecord", "body" => body}] = act["params"]["calls"]
      assert body["collection"] == "org.atgrp.invite" and body["record"]["message"] == "join us"

      # The group host names the asker by DID alone; their profile names them.
      assert {:ok,
              %{
                requests: [
                  %{"member" => "did:plc:friendxxxxxxxxxxxxxxxxxx", "actor" => actor} | _
                ]
              }} =
               AtMcp.Effects.spaces(ctx.effects, :get_join_requests, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx"
               ])

      assert actor["handle"] == "friend.test" and actor["displayName"] == "A Friend"

      assert {:ok, %{admitted: true}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_join_request, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx"
               ])

      act = calls(ctx.log) |> Enum.filter(&(&1["method"] == "group.act")) |> List.last()
      [%{"body" => admit}] = act["params"]["calls"]

      assert admit["collection"] == "org.atgrp.membership" and
               admit["rkey"] == "did:plc:friendxxxxxxxxxxxxxxxxxx"

      assert admit["record"]["roles"] == ["member"]

      assert {:ok, %{removed: true}} =
               AtMcp.Effects.spaces(ctx.effects, :remove_group_member, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx"
               ])

      act = calls(ctx.log) |> Enum.filter(&(&1["method"] == "group.act")) |> List.last()
      [%{"method" => "com.atproto.space.deleteRecord", "body" => out}] = act["params"]["calls"]

      assert out["collection"] == "org.atgrp.membership" and
               out["rkey"] == "did:plc:friendxxxxxxxxxxxxxxxxxx"

      assert {:ok, %{denied: true}} =
               AtMcp.Effects.spaces(ctx.effects, :deny_join_request, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx"
               ])

      assert_received {:denied,
                       %{
                         "group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                         "member" => "did:plc:friendxxxxxxxxxxxxxxxxxx"
                       }}
    end

    # An agent should know which members are bots before it answers them:
    # each member's own bot self-label, from the AppView's profile, else
    # from the member's profile record at its PDS; unknown when neither can
    # be read, never no. Join requests carry it too.
    test "get_group_members and get_join_requests say who labels itself a bot, and unknown as that",
         ctx do
      delve(ctx)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      labelled = "did:plc:labelledxxxxxxxxxxxxxxxx"
      plain = "did:plc:plainxxxxxxxxxxxxxxxxxxx"
      recorded = "did:plc:recordedxxxxxxxxxxxxxxxx"
      unreadable = "did:plc:unreadablexxxxxxxxxxxxxx"
      by_labeler = "did:plc:bylabelerxxxxxxxxxxxxxxx"
      elsewhere = "did:plc:elsewherexxxxxxxxxxxxxxx"
      on_web = "did:web:member.example"

      # The AppView has profiles of three: one self-labelled bot, one not,
      # and one a labeler (not the account) calls a bot, which isn't its own.
      Application.put_env(:at_mcp, :spaces_session_test_profiles, [
        %{did: labelled, handle: "labelled.test", labels: [%{src: labelled, val: "bot"}]},
        %{did: plain, handle: "plain.test", displayName: "Plain", labels: []},
        %{
          did: by_labeler,
          handle: "bylabeler.test",
          labels: [%{src: "did:plc:labeler", val: "bot"}]
        }
      ])

      Application.put_env(:at_mcp, :spaces_session_test_members, [
        {labelled, ["member"]},
        {plain, ["admin"]},
        {recorded, ["member"]},
        {unreadable, ["member"]},
        {by_labeler, ["member"]},
        {elsewhere, ["member"]},
        {on_web, ["member"]}
      ])

      # The rest have no AppView profile. Their records are read only from
      # the town's PDS (this account's own here), for a did:plc whose
      # directory document names it: one's carries the label, one's read
      # fails. One names a PDS elsewhere, and one is a did:web: neither is
      # sent anything.
      town = AtMcp.ATProto.base_url(session_of()) |> URI.parse()
      previous = Req.default_options()
      Application.put_env(:at_mcp, :plc_url, "http://plc.members.test")
      test = self()

      on_exit(fn ->
        Req.default_options(previous)
        Application.delete_env(:at_mcp, :plc_url)
        Application.delete_env(:at_mcp, :spaces_session_test_profiles)
        Application.delete_env(:at_mcp, :spaces_session_test_members)
      end)

      Req.default_options(
        Keyword.put(previous, :adapter, fn req ->
          send(test, {:member_lookup, req.url.host})

          cond do
            req.url.host == "plc.members.test" ->
              did = String.trim_leading(req.url.path, "/")

              endpoint =
                cond do
                  did == elsewhere -> "http://elsewhere.test"
                  # The group is on the group host the test runs.
                  String.contains?(did, "group") -> Application.get_env(:at_mcp, :group_host)
                  true -> "#{town.scheme}://#{town.host}:#{town.port}"
                end

              {req,
               Req.Response.new(
                 status: 200,
                 body: %{
                   "id" => did,
                   "service" => [
                     %{
                       "id" => "#atproto_pds",
                       "type" => "AtprotoPersonalDataServer",
                       "serviceEndpoint" => endpoint
                     }
                   ]
                 }
               )}

            req.url.host == town.host and
                String.ends_with?(req.url.path, "com.atproto.repo.getRecord") ->
              repo = URI.decode_query(req.url.query || "")["repo"]
              send(test, {:record_read, repo})

              if repo == recorded,
                do:
                  {req,
                   Req.Response.new(
                     status: 200,
                     body: %{
                       "value" => %{
                         "$type" => "app.bsky.actor.profile",
                         "labels" => %{
                           "$type" => "com.atproto.label.defs#selfLabels",
                           "values" => [%{"val" => "bot"}]
                         }
                       }
                     }
                   )},
                else:
                  {req,
                   Req.Response.new(
                     status: 503,
                     body: %{"error" => "Unavailable", "message" => "down"}
                   )}

            true ->
              Req.Finch.run(req)
          end
        end)
      )

      assert {:ok, %{count: 7, members: members}} =
               AtMcp.Effects.spaces(ctx.effects, :get_group_members, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx"
               ])

      bot = Map.new(members, &{&1.did, &1.bot})

      assert bot == %{
               labelled => true,
               plain => false,
               recorded => true,
               unreadable => nil,
               by_labeler => false,
               elsewhere => nil,
               on_web => nil
             }

      # Records read only at the town's PDS, for the two whose documents
      # name it; nothing sent to the PDS elsewhere or to the did:web's site.
      assert_received {:record_read, ^recorded}
      assert_received {:record_read, ^unreadable}
      refute_received {:record_read, _}
      hosts = for {:member_lookup, h} <- receive_all(), do: h
      refute "elsewhere.test" in hosts
      refute "member.example" in hosts

      plain_member = Enum.find(members, &(&1.did == plain))
      assert %{handle: "plain.test", display_name: "Plain", roles: ["admin"]} = plain_member

      text =
        AtMcp.Reading.group_members(
          Jason.decode!(
            Jason.encode!(%{group: "did:plc:groupxxxxxxxxxxxxxxxxxxx", members: members})
          )
        )

      assert text =~
               "7 members of did:plc:groupxxxxxxxxxxxxxxxxxxx, 2 bots by their own label; for 3 members whether they're a bot couldn't be read."

      assert text =~ "@labelled.test #{labelled} (bot)"
      assert text =~ "#{unreadable} (bot: unknown)"
      refute text =~ "@plain.test #{plain} (bot"

      # The asker of a join request carries the same mark.
      assert {:ok,
              %{requests: [%{"member" => "did:plc:friendxxxxxxxxxxxxxxxxxx", "bot" => false} | _]}} =
               AtMcp.Effects.spaces(ctx.effects, :get_join_requests, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx"
               ])
    end

    test "approves for the group the app asked for, by handle, or the only one offered", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req", nil])

      assert {:ok, %{group: "did:plc:groupxxxxxxxxxxxxxxxxxxx", approved: true}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req", nil, true])

      # Each approval spends its preview.
      assert {:error, %AtMcp.Effects.Failure{detail: :not_previewed}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, ["urn:req", nil, true])

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req", nil])

      assert {:ok, %{group: "did:plc:groupxxxxxxxxxxxxxxxxxxx"}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, [
                 "urn:req",
                 "@g.groups.test",
                 true
               ])
    end

    test "says which app gets what in which group, approves only a group the request offers, and turns an app away",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # Not previewed: nothing is approved, and the refusal names no group.
      assert {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :not_previewed, message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, [
                 "urn:req",
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 true
               ])

      refute m =~ "did:plc:"
      refute_received {:approved, _}

      # A refusal names no group: it can't be used to find one's DID.
      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: :group_not_offered, message: msg}} =
               AtMcp.Effects.spaces(ctx.effects, :preview_group_app, [
                 "urn:req",
                 "did:plc:otherxxxxxxxxxxxxxxxxxxx"
               ])

      refute msg =~ "did:"
      refute msg =~ "g.groups.test"

      assert {:ok, preview} =
               AtMcp.Effects.spaces(ctx.effects, :preview_group_app, ["urn:req", nil])

      assert preview.previewed and preview.approved == false
      assert preview.granted == ["atproto", "include:org.atgrp.authParticipate"]
      refute_received {:approved, _}

      # Previewed for one group, not approved for another.
      assert {:error, %AtMcp.Effects.Failure{kind: :refused}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, [
                 "urn:req",
                 "did:plc:otherxxxxxxxxxxxxxxxxxxx",
                 true
               ])

      assert {:ok, approved} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, [
                 "urn:req",
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 true
               ])

      assert approved.approved and approved.redirect_url =~ "code=c"
      assert approved.app.client_id == "https://app.example/client.json"
      assert approved.group == "did:plc:groupxxxxxxxxxxxxxxxxxxx"
      assert approved.granted == ["atproto", "include:org.atgrp.authParticipate"]
      assert approved.withheld == ["include:org.atgrp.authManageAdmin"]

      assert_received {:approved,
                       %{"requestUri" => "urn:req", "group" => "did:plc:groupxxxxxxxxxxxxxxxxxxx"}}

      assert {:ok, denied} =
               AtMcp.Effects.spaces(ctx.effects, :approve_group_app, [
                 "urn:req",
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 false
               ])

      assert denied.approved == false and denied.redirect_url =~ "access_denied"
      assert_received {:declined, %{"requestUri" => "urn:req"}}
      refute_received {:approved, _}
    end
  end

  defmodule PDS do
    # A stand-in town PDS for the agent routes: its DID, and createAgent and
    # enrollKey, which echo what they were sent.
    use Plug.Router
    plug(:match)
    plug(Plug.Parsers, parsers: [:json], json_decoder: Jason)
    plug(:dispatch)

    # A PDS on the Spaces release, or one without them, says no spacesAlpha
    # (:spaces_session_test_no_alpha).
    # The town's agent model, where a test gives it (`town.delve`,
    # :spaces_session_test_town_delve), and an unreadable describeServer
    # (:spaces_session_test_describe_fails).
    # The one check's answer for the account asking (`AtMcp.AgentState`):
    # it may act, unless a test says otherwise
    # (:spaces_session_test_agent_state, the body to answer).
    get "/xrpc/town.delve.agent.getAgentState" do
      conn = Plug.Conn.fetch_query_params(conn)
      did = conn.query_params["did"]

      body =
        Application.get_env(:at_mcp, :spaces_session_test_agent_state) ||
          %{
            did: did,
            ok: true,
            stopped: false,
            principals: [],
            refusals: [],
            rotationKeys: "hostOnly"
          }

      json(conn, Map.put(body, :did, did))
    end

    get "/xrpc/com.atproto.server.describeServer" do
      if Application.get_env(:at_mcp, :spaces_session_test_describe_fails) do
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(503, ~s({"error":"Unavailable"}))
      else
        body =
          if(Application.get_env(:at_mcp, :spaces_session_test_no_alpha),
            do: %{did: "did:web:pds.test"},
            else: %{did: "did:web:pds.test", spacesAlpha: true}
          )

        town = Application.get_env(:at_mcp, :spaces_session_test_town_delve)
        json(conn, if(town, do: Map.put(body, "town.delve", town), else: body))
      end
    end

    # The DIDs that are groups: any whose name says so, and those a test
    # gives a host.
    defp group_doc?(did) do
      String.contains?(did, "group") or
        Map.has_key?(Application.get_env(:at_mcp, :spaces_session_test_group_hosts, %{}), did) or
        Map.has_key?(
          Application.get_env(:at_mcp, :spaces_session_test_members_by_group, %{}),
          did
        ) or
        Enum.any?(
          Map.values(Application.get_env(:at_mcp, :spaces_session_test_actor_group_pages) || %{}),
          fn page ->
            is_map(page) and
              Enum.any?(List.wrap(page[:groups]), &(is_map(&1) and &1[:did] == did))
          end
        )
    end

    # A stand-in PLC directory: each DID's document names this PDS and a
    # signing key; did:plc:gonexxxxxxxxxxxxxxxxxxxx has none.
    get "/plc/:did" do
      cond do
        did == "did:plc:gonexxxxxxxxxxxxxxxxxxxx" or String.ends_with?(did, "gone") ->
          send_resp(conn, 404, "not found")

        # A tombstone: registered, then deactivated.
        String.ends_with?(did, "tombed") ->
          send_resp(conn, 410, "gone")

        # A directory failing, where a test asks for it.
        did == "did:plc:brokenxxxxxxxxxxxxxxxxxx" or String.ends_with?(did, "broken") ->
          send_resp(conn, 503, "unavailable")

        # A directory failing for the DIDs a test names.
        did in Application.get_env(:at_mcp, :spaces_session_test_plc_down, []) ->
          send_resp(conn, 503, "unavailable")

        # A group: its host is the one a test names for it, else the group
        # host the test runs (`AtMcp.Spaces.GroupHosts` resolves it here).
        group_doc?(did) ->
          json(conn, %{
            id: did,
            alsoKnownAs: [
              "at://" <>
                Map.get(
                  Application.get_env(:at_mcp, :spaces_session_test_group_handles, %{}),
                  did,
                  "g.groups.test"
                )
            ],
            verificationMethod: [],
            service: [
              %{
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint:
                  Map.get(
                    Application.get_env(:at_mcp, :spaces_session_test_group_hosts, %{}),
                    did,
                    Application.get_env(:at_mcp, :group_host, "https://groups.invalid")
                  )
              }
            ]
          })

        true ->
          agent_of = Application.get_env(:at_mcp, :spaces_session_test_agent_of, %{})[did] || []

          json(conn, %{
            id: did,
            alsoKnownAs:
              [
                "at://" <>
                  (Application.get_env(:at_mcp, :spaces_session_test_aka, %{})[did] ||
                     "#{did}.test")
              ] ++ Enum.map(agent_of, &"https://ident.link/agent-of/#{&1}"),
            verificationMethod: [
              Application.get_env(:at_mcp, :spaces_session_test_key_methods, %{})[did] ||
                %{
                  id: "#{did}#atproto",
                  type: "Multikey",
                  publicKeyMultibase: "zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4j"
                }
            ],
            service: [
              %{
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint:
                  Application.get_env(:at_mcp, :spaces_session_test_doc_pds, "https://pds.test")
              }
            ]
          })
      end
    end

    # Each account's repo as its PDS has it: active unless a test says it is
    # deleted or deactivated.
    get "/xrpc/com.atproto.sync.getRepoStatus" do
      conn = Plug.Conn.fetch_query_params(conn)
      did = conn.query_params["did"]

      case Application.get_env(:at_mcp, :spaces_session_test_repo_status, %{})[did] do
        :deleted ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(400, Jason.encode!(%{error: "RepoNotFound", message: "no repo"}))

        :deactivated ->
          json(conn, %{did: did, active: false, status: "deactivated"})

        :takendown ->
          json(conn, %{did: did, active: false, status: "takendown"})

        _ ->
          json(conn, %{did: did, active: true})
      end
    end

    post "/xrpc/com.atproto.repo.deleteRecord" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:record_deleted, conn.body_params}
      )

      json(conn, %{})
    end

    post "/xrpc/town.delve.agent.createAgent" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :create, conn.body_params}
      )

      # A link's proof, spent or expired, as the PDS refuses it.
      case conn.body_params["loginKeyProof"] do
        "proof-replayed" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            400,
            Jason.encode!(%{error: "InvalidRequest", message: "loginKeyProof was replayed"})
          )

        "proof-expired" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            400,
            Jason.encode!(%{
              error: "InvalidRequest",
              message: ~s(Invalid loginKeyProof: "iat" claim timestamp check failed)
            })
          )

        _ ->
          create_agent_answer(conn)
      end
    end

    defp create_agent_answer(conn) do
      # As the PDS answers now: the agent's password, once, and whether it
      # wrote the principal's endorsement (only for a principal it hosts).
      json(conn, %{
        did: "did:plc:newagentxxxxxxxxxxxxxxxx",
        handle: conn.body_params["handle"],
        password: "agent-secret-once",
        endorsed: false
      })
    end

    # Signing in as the agent with its password, and its account methods.
    post "/xrpc/com.atproto.server.createSession" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_session, conn.body_params}
      )

      if conn.body_params["password"] in ["agent-secret-once", "agent-secret-rotated"],
        do: json(conn, %{accessJwt: "agent-access", did: conn.body_params["identifier"]}),
        else:
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            401,
            Jason.encode!(%{
              error: "AuthenticationRequired",
              message: "Invalid identifier or password"
            })
          )
    end

    post "/xrpc/com.atproto.server.deactivateAccount" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_account, :deactivate, get_req_header(conn, "authorization")}
      )

      json(conn, %{})
    end

    post "/xrpc/com.atproto.server.activateAccount" do
      # As the PDS: no input, and a body refused.
      if get_req_header(conn, "content-length") not in [[], ["0"]],
        do: raise("activateAccount was sent a body")

      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_account, :activate, get_req_header(conn, "authorization")}
      )

      json(conn, %{})
    end

    post "/xrpc/town.delve.agent.rotatePassword" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :rotate, conn.body_params}
      )

      json(conn, %{password: "agent-secret-rotated"})
    end

    post "/xrpc/town.delve.agent.revokeSessions" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :revoke, conn.body_params}
      )

      # This account's own stop already standing, where a test says so.
      if Application.get_env(:at_mcp, :spaces_session_test_already_stopped) do
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(400, Jason.encode!(%{error: "AlreadyStopped", message: "already stopped"}))
      else
        # As the PDS answers: what may outlive the revoke.
        json(conn, %{
          revocationCompleteAt: "2026-11-28T16:05:00.000Z",
          outstanding: [%{kind: "serviceAuth", expiresAt: "2026-11-28T16:05:00.000Z"}]
        })
      end
    end

    post "/xrpc/town.delve.agent.deleteAgent" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :delete, conn.body_params}
      )

      # The PDS's own last-admin check, where a test says the agent is one.
      if Application.get_env(:at_mcp, :spaces_session_test_sole_admin) do
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          400,
          Jason.encode!(%{
            error: "SoleGroupAdmin",
            message: "This agent is the only admin of Book Club"
          })
        )
      else
        case Application.get_env(:at_mcp, :spaces_session_test_delete) do
          {status, error} ->
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(status, Jason.encode!(%{error: error, message: "refused: #{error}"}))

          %{} = answer ->
            json(conn, answer)

          nil ->
            json(conn, %{})
        end
      end
    end

    post "/xrpc/town.delve.agent.offerTransfer" do
      if Application.get_env(:at_mcp, :spaces_session_test_transfers_off) do
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          501,
          Jason.encode!(%{error: "MethodNotImplemented", message: "Method Not Implemented"})
        )
      else
        send(
          Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
          {:agent_route, :offer, conn.body_params}
        )

        if conn.body_params["cancel"],
          do: json(conn, %{}),
          else: json(conn, %{expiresAt: "2026-12-05T00:00:00.000Z"})
      end
    end

    post "/xrpc/town.delve.agent.acceptTransfer" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :accept, conn.body_params}
      )

      json(conn, %{
        did: conn.body_params["did"],
        principal: "did:plc:oauthagentxxxxxxxxxxxxxx",
        password: "agent-secret-handed",
        endorsed: false,
        oldEndorsement:
          "at://did:plc:oldprincipalxxxxxxxxxxxx/link.ident.endorsement/#{conn.body_params["did"]}"
      })
    end

    # This principal's agents, with their own: A (active, deactivated if a
    # test says so) and A's agent B, stopped.
    get "/xrpc/town.delve.agent.listAgents" do
      conn = Plug.Conn.fetch_query_params(conn)

      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :list, conn.query_params}
      )

      json(conn, %{
        agents: [
          %{
            did: "did:plc:newagentxxxxxxxxxxxxxxxx",
            handle: "helper.test",
            status: Application.get_env(:at_mcp, :spaces_session_test_agent_status, "active"),
            principal: "did:plc:oauthagentxxxxxxxxxxxxxx",
            depth: 1,
            linkedAt: "2026-11-28T10:00:00.000Z",
            loginKeys: [%{key: "did:key:zA", enrolledAt: "2026-11-28T10:00:00.000Z"}],
            oauthSessionCount: 1,
            appPasswordCount: 0,
            lastActiveAt: "2026-11-28T18:30:00.000Z"
          }
          |> Map.merge(Application.get_env(:at_mcp, :spaces_session_test_agent_extra, %{})),
          %{
            did: "did:plc:subxxxxxxxxxxxxxxxxxxxxx",
            handle: "sub.test",
            status: "active",
            principal: "did:plc:newagentxxxxxxxxxxxxxxxx",
            depth: 2,
            linkedAt: "2026-11-28T11:00:00.000Z",
            loginKeys: [
              %{
                key: "did:key:zB",
                enrolledAt: "2026-11-28T11:00:00.000Z",
                suspendedAt: "2026-11-28T12:00:00.000Z"
              }
            ]
          }
        ],
        offers: [
          %{
            did: "did:plc:offeredxxxxxxxxxxxxxxxxx",
            handle: "offered.test",
            from: "did:plc:oldprincipalxxxxxxxxxxxx",
            expiresAt: "2026-12-05T00:00:00.000Z"
          }
        ]
      })
    end

    # adoptAgent records the caller, or refuses as a test says
    # (:spaces_session_test_adopt_refusal, {status, error}).
    post "/xrpc/town.delve.agent.adoptAgent" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :adopt, conn.body_params}
      )

      case Application.get_env(:at_mcp, :spaces_session_test_adopt_refusal) do
        {status, error} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: "refused: #{error}"}))

        nil ->
          json(conn, %{
            agent: conn.body_params["agent"],
            principal: "did:plc:oauthagentxxxxxxxxxxxxxx"
          })
      end
    end

    # getJoinStatus, read with no session: the status a test gives
    # (:spaces_session_test_join_status), else AccountNotFound (no join
    # here).
    get "/xrpc/town.delve.agent.getJoinStatus" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:join_status_read, conn.query_params["did"], get_req_header(conn, "authorization")}
      )

      case Application.get_env(:at_mcp, :spaces_session_test_join_status) do
        nil ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            400,
            Jason.encode!(%{error: "AccountNotFound", message: "no such account"})
          )

        :down ->
          send_resp(conn, 503, "")

        {status, error} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: error}))

        # A join that waits shows the key it brings: a test may give another
        # one, or a whole answer.
        "pendingApproval" ->
          json(conn, %{status: "pendingApproval", origin: "signup", loginKey: "did:key:zJoinKey"})

        %{} = answer ->
          json(conn, answer)

        status ->
          json(conn, %{status: status})
      end
    end

    # acceptRequest: what it was sent, with its token, and the answers a
    # test gives in turn (:spaces_session_test_accept: a list of
    # %{status: …} or {status, error}; the last one repeats).
    post "/xrpc/town.delve.agent.acceptRequest" do
      owner = Application.fetch_env!(:at_mcp, :spaces_session_test_owner)
      send(owner, {:agent_route, :accept, conn.body_params})
      send(owner, {:accept_auth, get_req_header(conn, "authorization")})

      answers = Application.get_env(:at_mcp, :spaces_session_test_accept, [%{status: "accepted"}])

      {answer, rest} =
        if match?([_, _ | _], answers),
          do: {hd(answers), tl(answers)},
          else: {List.last(answers), answers}

      Application.put_env(:at_mcp, :spaces_session_test_accept, rest)

      case answer do
        {status, error} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: "refused: #{error}"}))

        %{} = body ->
          json(conn, body)
      end
    end

    # approveKey: what it was sent, and the answer a test gives
    # (:spaces_session_test_approve_key: a map, {status, error}, or :drop to
    # close the connection with no answer).
    post "/xrpc/town.delve.agent.approveKey" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :approve_key, conn.body_params}
      )

      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:approve_key_auth, Plug.Conn.get_req_header(conn, "authorization")}
      )

      case Application.get_env(:at_mcp, :spaces_session_test_approve_key, %{status: "approved"}) do
        {status, error} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: "refused: #{error}"}))

        %{} = body ->
          json(conn, body)
      end
    end

    # replaceKey: the answer a test gives (:spaces_session_test_replace_key:
    # a map, or {status, error}).
    post "/xrpc/town.delve.agent.replaceKey" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :replace_key, conn.body_params}
      )

      case Application.get_env(:at_mcp, :spaces_session_test_replace_key) do
        {status, error} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: "refused: #{error}"}))

        %{} = answer ->
          json(conn, answer)

        nil ->
          json(conn, %{"code" => "ABCD-EFGH-JKMN", "expiresAt" => "2026-12-09T03:00:00.000Z"})
      end
    end

    # startAgent, where a test serves it (:spaces_session_test_start_agent:
    # the answer, or {status, error}); otherwise not served, as on a PDS
    # without it.
    post "/xrpc/town.delve.agent.startAgent" do
      case Application.get_env(:at_mcp, :spaces_session_test_start_agent) do
        nil ->
          send_resp(conn, 404, "")

        {status, error} ->
          send(
            Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
            {:agent_route, :start, conn.body_params}
          )

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(%{error: error, message: "refused: #{error}"}))

        # A refusal whose body carries more (OtherStopsStand's stoppedBy).
        {status, error, extra} ->
          send(
            Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
            {:agent_route, :start, conn.body_params}
          )

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            status,
            Jason.encode!(Map.merge(%{error: error, message: "refused: #{error}"}, extra))
          )

        %{} = answer ->
          send(
            Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
            {:agent_route, :start, conn.body_params}
          )

          json(conn, answer)
      end
    end

    post "/xrpc/town.delve.agent.enrollKey" do
      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:agent_route, :enroll, conn.body_params}
      )

      json(conn, %{})
    end

    defp json(conn, body),
      do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end

  describe "a principal" do
    setup ctx do
      # The permission set no longer grants deleteAgent, enrollKey,
      # rotatePassword or the hand-off: these tests ask for each route by
      # name, as AT_MCP_AGENT_SCOPE=rpc does. Tests of the set itself are
      # tagged :include_scope.
      unless ctx[:include_scope] do
        Application.put_env(:at_mcp, :agent_scope, :rpc)
        on_exit(fn -> Application.delete_env(:at_mcp, :agent_scope) end)
      end

      # A route held off by an earlier test's refusal isn't this one's.
      AtMcp.Spaces.RouteHold.clear_all()
      on_exit(fn -> AtMcp.Spaces.RouteHold.clear_all() end)

      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)
      keys = Path.join(System.tmp_dir!(), "principal-keys-#{System.unique_integer([:positive])}")
      Application.put_env(:at_mcp, :keys_dir, keys)

      on_exit(fn ->
        File.rm_rf(keys)
        Application.delete_env(:at_mcp, :keys_dir)

        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      write_accounts = fn rotation ->
        account = %{
          "id" => "principal",
          "handle" => "agent.test",
          "did" => "did:plc:oauthagentxxxxxxxxxxxxxx",
          "service" => ctx.fake_service,
          "key_file" => "/keys/agent.json"
        }

        account = if rotation, do: Map.put(account, "rotation_key", rotation), else: account
        {:ok, _} = AtMcp.AccountConfig.load(AtMcp.AccountConfig.path())
        File.rm(AtMcp.AccountConfig.path())
        {:ok, _} = AtMcp.AccountConfig.add(AtMcp.AccountConfig.path(), account)
      end

      on_exit(fn -> File.rm(AtMcp.AccountConfig.path()) end)
      # A principal here is a person, not itself an agent.
      :persistent_term.put(
        {AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"},
        :none
      )

      %{write_accounts: write_accounts}
    end

    @rotation "did:key:zDnaeTiq1PdzvZXUaMdezchcMJQpBdH2VN4pgrrEhMCCbmwSb"

    @tag :include_scope
    test "asks for the agent routes for its PDS's service, with or without a rotation key",
         ctx do
      # This stand-in PDS is the town PDS here (AT_MCP_TOWN_PDS_DID).
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")
      on_exit(fn -> Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test") end)
      ctx.write_accounts.(nil)

      # Any account asks for the routes that act on its agents: it becomes a principal
      # by endorsing an agent, with no rotation key, and the PDS allows each
      # call by the live pair (staging rd-20261204-1444-l7). Joining asks
      # for no route of its own: an agent names its principal at signup, or
      # with name_principal on a one-off sign-in.
      plain = AtMcp.Spaces.scope_for("did:plc:oauthagentxxxxxxxxxxxxxx", ctx.fake_service)
      assert plain =~ "include:town.delve.authManageAgents?aud="

      own = URI.encode_www_form("did:web:pds.test#atproto_pds")

      # Each by name for this account's own PDS, never aud=*: the town PDS
      # mints service auth for its agent routes only for an explicit
      # audience (staging rd-20261204-1428-l7).
      assert plain |> String.split() |> Enum.filter(&String.starts_with?(&1, "rpc:")) ==
               [
                 "rpc:town.delve.agent.startAgent?aud=#{own}",
                 "rpc:town.delve.agent.replaceKey?aud=#{own}"
               ]

      refute plain =~ "aud=*"
      # Approving a key and deleting an agent are held by no default session:
      # each signs in once for its route.
      refute plain =~ "approveKey"
      refute plain =~ "acceptRequest"

      # Hosted elsewhere than the town PDS (AT_MCP_TOWN_PDS_DID names
      # another): no agent route at all; nothing of the town's for its own
      # PDS, which
      # can't resolve the town's permission set and would refuse the whole
      # sign-in (staging rd-20261205-0834-l7, an upstream PDS).
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")
      on_exit(fn -> Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test") end)
      elsewhere = AtMcp.Spaces.scope_for("did:plc:oauthagentxxxxxxxxxxxxxx", ctx.fake_service)
      town = URI.encode_www_form("did:web:town.example#atproto_pds")

      assert elsewhere |> String.split() |> Enum.filter(&String.starts_with?(&1, "rpc:")) == []
      refute elsewhere =~ town

      refute elsewhere =~ "include:"
      refute elsewhere =~ own
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")
      at_town = AtMcp.Spaces.scope_for("did:plc:oauthagentxxxxxxxxxxxxxx", ctx.fake_service)
      refute at_town =~ "sendRequest"

      ctx.write_accounts.(@rotation)
      scope = AtMcp.Spaces.scope_for("did:plc:oauthagentxxxxxxxxxxxxxx", ctx.fake_service)
      aud = URI.encode_www_form("did:web:pds.test#atproto_pds")

      # The PDS's permission set, which its consent screen says in words;
      # startAgent and replaceKey by name beside it. Neither createAgent nor
      # adoptAgent is asked for.
      assert scope =~ "include:town.delve.authManageAgents?aud=#{aud}"

      assert scope |> String.split() |> Enum.filter(&String.starts_with?(&1, "rpc:")) ==
               [
                 "rpc:town.delve.agent.startAgent?aud=#{aud}",
                 "rpc:town.delve.agent.replaceKey?aud=#{aud}"
               ]

      # Agent spaces: made, and their members set, as 0.5.1 asked: the 0.5.x
      # spaces (a principal's for its agent's notes, a resident's own) are
      # member spaces, whose members the PDS sets only with manage=update
      # (story 4 Part B, key sign-in: 403 without it).
      assert "space:town.delve.space.agent?manage=create&manage=update" in String.split(scope)

      # The agent inbox: its own (read, made, its reader set), and no record
      # of its own there: codes and declines are retired, and joining writes
      # no request in anyone's.
      assert scope =~ "space:town.delve.agent.inbox?action=read&manage=create&manage=update"
      refute scope =~ "collection=town.delve.agent.code"
      refute scope =~ "collection=town.delve.agent.decline"
      refute scope =~ "collection=town.delve.agent.request"

      # Each route by name, for a PDS that can't resolve the set yet.
      Application.put_env(:at_mcp, :agent_scope, :rpc)
      on_exit(fn -> Application.delete_env(:at_mcp, :agent_scope) end)
      scope = AtMcp.Spaces.scope_for("did:plc:oauthagentxxxxxxxxxxxxxx", ctx.fake_service)

      for m <- ~w(revokeSessions listAgents),
          do: assert(scope =~ "rpc:town.delve.agent.#{m}?aud=#{aud}")

      # deleteAgent and approveKey in no default scope: each signs in once.
      refute scope =~ "deleteAgent"
      refute scope =~ "approveKey"
      refute scope =~ "acceptRequest"

      # The retired powers: a principal no longer chooses an agent's key or
      # password, nor hands the whole agent on, so none is asked for.
      for m <- ~w(createAgent adoptAgent enrollKey rotatePassword offerTransfer acceptTransfer),
          do: refute(scope =~ "town.delve.agent.#{m}?")

      refute scope =~ "include:"
      assert scope =~ "transition:generic"
    end

    test "hosted elsewhere, an account asks for the groups' space scopes and its own agent inbox, never the town's agent state spaces, whether or not its PDS says spacesAlpha",
         ctx do
      ctx.write_accounts.(nil)
      on_exit(fn -> Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test") end)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_no_alpha) end)
      base = String.trim_trailing(ctx.fake_service, "/")

      # Its PDS's describeServer read afresh, as at a first sign-in: any
      # cached answer for this host is dropped.
      scope = fn ->
        for {{AtMcp.Spaces, _, ^base} = key, _} <- :persistent_term.get(),
            do: :persistent_term.erase(key)

        AtMcp.Spaces.scope_for("did:plc:oauthagentxxxxxxxxxxxxxx", ctx.fake_service)
        |> String.split()
      end

      groups = [
        "space:org.atgrp.members?authority=*&action=read",
        "space:org.atgrp.members?authority=*&collection=org.atgrp.confirmation",
        "space:org.atgrp.inbox?action=read&manage=create&manage=update"
      ]

      town_space? = &String.starts_with?(&1, "space:town.delve.")

      # On the town PDS: the groups' and the town's own space scopes.
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")
      at_town = scope.()
      for g <- groups, do: assert(g in at_town)
      assert Enum.count(at_town, town_space?) == 4

      # Elsewhere (AT_MCP_TOWN_PDS_DID names another PDS), on a PDS that says
      # spacesAlpha, and on one that doesn't, as a released Spaces PDS and a
      # stock one both don't: the same scope, with the groups' space scopes
      # and none of the town's, which a stock PDS can't resolve and refuses
      # the whole sign-in for (staging rd-20261205-1323-l7, "Unable to
      # retrieve space declarations").
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")
      Application.delete_env(:at_mcp, :spaces_session_test_no_alpha)
      alpha = scope.()
      Application.put_env(:at_mcp, :spaces_session_test_no_alpha, true)
      no_alpha = scope.()

      assert alpha == no_alpha
      for g <- groups, do: assert(g in no_alpha)

      # Of the town's own types, only the group feed: a member there reads
      # and posts in its groups, and a stock PDS accepts the sign-in with it
      # where the town publishes it (staging, field-station run 47806859685).
      assert Enum.filter(no_alpha, town_space?) == [
               "space:town.delve.space.feed?authority=*",
               "space:town.delve.agent.inbox?action=read&manage=create&manage=update"
             ]

      # No agent route: the one it asked for from elsewhere (acceptRequest,
      # #480) is retired with approve_request.
      assert Enum.filter(no_alpha, &String.starts_with?(&1, "rpc:")) == []

      # A host that can't be read now isn't taken to be elsewhere: the
      # town's spaces, as before its host was looked at, and no routes,
      # whose audience it can't name.
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")

      unread =
        AtMcp.Spaces.scope_for("did:plc:oauthagentxxxxxxxxxxxxxx", "http://127.0.0.1:1")
        |> String.split()

      assert Enum.count(unread, town_space?) == 4
      for g <- groups, do: assert(g in unread)

      refute Enum.any?(
               unread,
               &(String.starts_with?(&1, "rpc:") or String.starts_with?(&1, "include:"))
             )

      # No host known at all (a key checked before its account is saved,
      # `add-agent`): asked as an account elsewhere is, which a stock PDS
      # accepts, never the town's spaces (code review of at_mcp#493).
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")
      unsaved = AtMcp.Spaces.scope_for("did:plc:notsavedxxxxxxxxxxxxxxxxx") |> String.split()
      for g <- groups, do: assert(g in unsaved)

      assert Enum.filter(unsaved, town_space?) == [
               "space:town.delve.space.feed?authority=*",
               "space:town.delve.agent.inbox?action=read&manage=create&manage=update"
             ]
    end

    # An account the town PDS doesn't host never asks for the town's agent
    # state spaces, nor to read another account's agent inbox, so a fresh
    # sign-in can't get them: a token for either must not sign in again
    # for them, every pass, spending
    # the process's sign-in budget (security review of at_mcp#493, F1).
    # Which any-authority tokens read another account's space, by whole
    # parameters (#pr493-security-review).
    test "a token reads another account's space only with authority=* and read, or no limit" do
      for t <- [
            "space:org.atgrp.members?authority=*&action=read",
            "space:town.delve.space.feed?authority=*",
            "space:town.delve.space.agent?authority=*&collection=*"
          ],
          do: assert(AtMcp.Spaces.reads_any?(t), t)

      for t <- [
            "space:town.delve.agent.inbox?authority=*&collection=town.delve.agent.request",
            "space:org.atgrp.members?authority=*&collection=org.atgrp.confirmation",
            "space:town.delve.space.feed?authority=*&action=create",
            "space:town.delve.space.feed?authority=*x",
            "space:town.delve.space.feed?action=read",
            "space:town.delve.space.feed?authority=*&collection=*x&action=readx"
          ],
          do: refute(AtMcp.Spaces.reads_any?(t), t)
    end

    test "hosted elsewhere, a key account doesn't sign in again for a town scope it never asks for",
         ctx do
      ctx.write_accounts.(nil)
      on_exit(fn -> Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test") end)
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, Jason.encode!(%{scope_checked: true}))
      logins = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "oauth.login")) end
      before = logins.()

      state =
        "at:space/did:plc:principalxxxxxxxxxxxxxxx/town.delve.space.agent/did:plc:oauthagentxxxxxxxxxxxxxx"

      session = fn ->
        AtMcp.Spaces.Login.session(
          elem(AtMcp.Spaces.Login.credentials("did:plc:oauthagentxxxxxxxxxxxxxx"), 1),
          "agent.test"
        )
      end

      # Nor for a space a group host names that no sign-in would cover:
      # another account's inbox (its scope is for its own), or a URI that
      # doesn't parse (security review of at_mcp#493).
      others_inbox = "at:space/did:plc:someonexxxxxxxxxxxxxxxxxx/org.atgrp.inbox/self"
      # Nor another account's agent inbox: its only any-authority token
      # writes a request there and reads nothing.
      others_agent_inbox =
        "at:space/did:plc:someonexxxxxxxxxxxxxxxxxx/town.delve.agent.inbox/self"

      for _ <- 1..2, space <- [state, others_inbox, others_agent_inbox, "not-a-space"] do
        assert {:error, %AtMcp.Effects.Failure{detail: "ScopeMissingError"}} =
                 AtMcp.Spaces.vouch_space(session.(), space)
      end

      for _ <- 1..2 do
        AtMcp.Effects.spaces(ctx.effects, :list_notices, [])
      end

      assert logins.() == before

      # On the town PDS it does ask for agent state spaces: the same session
      # signs in again once for one, and then has it. The refusal is the
      # live PDS's ScopeMissingError (403), as the fake helper answers it.
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")
      assert {:ok, %{space: ^state}} = AtMcp.Spaces.vouch_space(session.(), state)
      assert logins.() == before + 1

      # The older names count too.
      for name <- ["ScopeMissing", "InsufficientScope"],
          do:
            assert(
              AtMcp.Spaces.scope_refusal?(%AtMcp.Effects.Failure{kind: :refused, detail: name})
            )

      assert AtMcp.Spaces.scope_refusal?(%AtMcp.Effects.Failure{
               kind: :refused,
               detail: "ScopeMissingError"
             })

      refute AtMcp.Spaces.scope_refusal?(%AtMcp.Effects.Failure{
               kind: :refused,
               detail: "Forbidden"
             })
    end

    test "get_my_agents names the accounts that name this one and aren't endorsed yet, from the AppView's agent-of-request notifications",
         ctx do
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      waiting = "did:plc:waitingagentxxxxxxxxxxxx"
      withdrew = "did:plc:withdrewxxxxxxxxxxxxxxxx"
      relayed = "did:plc:relayedxxxxxxxxxxxxxxxxx"
      unread = "did:plc:unreadxxxxxxxxxxxxxxxxxx"

      on_exit(fn ->
        for k <- [
              :spaces_session_test_notifications,
              :spaces_session_test_agent_of,
              :spaces_session_test_plc_down
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      # Their identities as they stand now: one withdrew its naming.
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{
        waiting => [me],
        relayed => [me],
        unread => [me]
      })

      request = fn agent, principal, handle ->
        %{
          uri: "at://#{agent}/town.delve.notification.agentOfRequest/1",
          cid: "bafy",
          author: %{did: agent, handle: handle},
          reason: "agent-of-request",
          record: %{
            "$type": "town.delve.notification.defs#agentOfRequest",
            agent: agent,
            principal: principal
          },
          isRead: false,
          indexedAt: "2026-12-16T20:00:00.000Z"
        }
      end

      Application.put_env(:at_mcp, :spaces_session_test_notifications, [
        request.(waiting, me, "waiting.test"),
        %{request.(waiting, me, "waiting.test") | indexedAt: "2026-12-16T19:00:00.000Z"},
        # One already paired (listAgents lists it), one naming someone else,
        # one whose identity no longer names this account: none of them.
        request.("did:plc:newagentxxxxxxxxxxxxxxxx", me, "helper.test"),
        request.("did:plc:otherxxxxxxxxxxxxxxxxxxx", "did:plc:someoneelsexxxxxxxxxxxxx", nil),
        request.(withdrew, me, "withdrew.test"),
        # Authored by another account than the agent it names: no handle
        # is said for it, the author's being someone else's.
        %{
          request.(relayed, me, nil)
          | author: %{did: "did:plc:appviewxxxxxxxxxxxxxxxxx", handle: "appview.test"}
        }
      ])

      assert {:ok, %{naming_me: naming} = listed} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert Enum.sort_by(naming, & &1.did) == [
               %{did: relayed, handle: nil, since: "2026-12-16T20:00:00.000Z"},
               %{did: waiting, handle: "waiting.test", since: "2026-12-16T19:00:00.000Z"}
             ]

      refute Map.has_key?(listed, :naming_me_note)

      # It asks for that reason only.
      urls = request_urls()
      asked = Enum.filter(urls, &String.contains?(&1, "notification.listNotifications"))
      assert asked != []

      assert Enum.all?(
               asked,
               &(URI.decode_query(URI.parse(&1).query)["reasons"] == "agent-of-request")
             )

      text = AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(listed)))
      assert text =~ "Naming this account as their principal, not endorsed yet"
      assert text =~ "@waiting.test (#{waiting})"
      refute text =~ "appview.test"

      # An identity that can't be read now: not listed, and said.
      Application.put_env(:at_mcp, :spaces_session_test_plc_down, [unread])

      Application.put_env(:at_mcp, :spaces_session_test_notifications, [
        request.(unread, me, "u.test")
      ])

      assert {:ok, %{naming_me: [], naming_me_note: note}} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert note =~ "couldn't be checked now"

      # An AppView that answers other reasons than the one asked (it doesn't
      # filter by it yet) can't say there are none.
      Application.put_env(:at_mcp, :spaces_session_test_notifications, [
        %{request.("did:plc:likerxxxxxxxxxxxxxxxxxxx", me, nil) | reason: "like"}
      ])

      assert {:ok, %{naming_me: nil, naming_me_note: note} = unfiltered} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert note =~ "doesn't list agent-of-request notifications on their own yet"
      assert AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(unfiltered))) =~ note

      # More pages than it reads: what it read, and that there is more.
      Application.put_env(:at_mcp, :spaces_session_test_notifications, fn query ->
        page = String.to_integer(query["cursor"] || "0")
        %{notifications: [request.(waiting, me, "waiting.test")], cursor: "#{page + 1}"}
      end)

      assert {:ok, %{naming_me: [%{did: ^waiting}], naming_me_note: note}} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert note =~ "Only the newest"

      # The AppView failing: null and why, never an empty list.
      Application.put_env(
        :at_mcp,
        :spaces_session_test_notifications,
        {502, %{error: "UpstreamFailure", message: "down"}}
      )

      assert {:ok, %{naming_me: nil, naming_me_note: note} = failed} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert note =~ "couldn't be read now"

      assert AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(failed))) =~
               "couldn't be read now"

      # More than it checks: the first 50, and the rest said as not checked.
      many =
        for i <- 1..51 do
          <<a, b>> = <<?a + div(i, 26), ?a + rem(i, 26)>>
          "did:plc:many" <> <<a, b>> <> String.duplicate("x", 18)
        end

      Application.put_env(:at_mcp, :spaces_session_test_agent_of, Map.new(many, &{&1, [me]}))

      Application.put_env(
        :at_mcp,
        :spaces_session_test_notifications,
        Enum.map(many, &request.(&1, me, nil)) ++
          [%{request.(waiting, me, nil) | record: %{agent: "waiting.test", principal: me}}]
      )

      assert {:ok, %{naming_me: checked, naming_me_note: note}} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      # Not a DID (a handle in the record): never listed.
      assert length(checked) == 50
      assert note =~ "1 account(s)"
      assert note =~ "more than 50 were waiting"

      # None waiting: nothing said about them.
      Application.put_env(:at_mcp, :spaces_session_test_notifications, [])

      assert {:ok, %{naming_me: []} = none} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      refute AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(none))) =~ "Naming this account"
    end

    test "get_my_agents lists the agents this account is the principal of, their own nested, each with its state; stop_agent and start_agent",
         ctx do
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_agent_status) end)

      # Stands for an agent's runtime here, which hears that it was seen
      # started (#524): only the active one, and only its stop's hold.
      {:ok, _} =
        Registry.register(
          AtMcp.Identity.Registry,
          {:effects, "started-probe-#{System.unique_integer([:positive])}"},
          %{}
        )

      assert {:ok, %{count: 2, agents: [a]}} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert_received {:agent_route, :list, %{"includeDescendants" => "true"}}
      assert_receive {:"$gen_cast", {:started, "did:plc:newagentxxxxxxxxxxxxxxxx", :listed}}
      refute_received {:"$gen_cast", {:started, "did:plc:subxxxxxxxxxxxxxxxxxxxxx", _}}
      assert %{did: "did:plc:newagentxxxxxxxxxxxxxxxx", state: "active", sessions: 1} = a

      assert [
               %{
                 did: "did:plc:subxxxxxxxxxxxxxxxxxxxxx",
                 state: "stopped",
                 key_suspended_at: "2026-11-28T12:00:00.000Z"
               }
             ] = a.agents

      text = AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(%{agents: [a]})))

      assert text =~
               "@helper.test did:plc:newagentxxxxxxxxxxxxxxxx · active, 1 open session · last active 2026-11-28T18:30:00.000Z"

      # Credentials saved here (create_agent's sign-in): said as that, never
      # as one of the open sessions the PDS counts, which isn't known.
      assert a.credentials_here == false
      File.write!(ctx.fixture, Jason.encode!(%{held: ["did:plc:newagentxxxxxxxxxxxxxxxx"]}))
      on_exit(fn -> File.write!(ctx.fixture, Jason.encode!(%{})) end)

      assert {:ok, %{agents: [held]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])
      assert held.credentials_here == true

      assert AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(%{agents: [held]}))) =~
               "active, 1 open session; at_mcp on this installation keeps a sign-in for it (from setting the agent up, or from the agent running here) · last active"

      File.write!(ctx.fixture, Jason.encode!(%{}))

      assert text =~ "    - @sub.test did:plc:subxxxxxxxxxxxxxxxxxxxxx · stopped (key suspended "

      # Stop: every session ends and the key is suspended.
      assert {:ok, %{state: "stopped", revoked: true}} =
               AtMcp.Effects.spaces(ctx.effects, :stop_agent, ["did:plc:newagentxxxxxxxxxxxxxxxx"])

      assert_received {:agent_route, :revoke, %{"did" => "did:plc:newagentxxxxxxxxxxxxxxxx"}}
    end

    # A principal starts its agent with startAgent: the stop lifted and the
    # agent's own key restored, nothing new chosen for it. An agent that
    # joined by asking has only its own key, and the PDS refuses a key a
    # principal chooses (staging rd-20261204-2115-l7).
    test "start_agent lifts the stop with startAgent and restores the agent's own key, enrolling nothing",
         ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:joinedagentxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :spaces_session_test_agent_status, "active")

      Application.put_env(:at_mcp, :spaces_session_test_start_agent, %{
        did: agent,
        restoredLoginKey: true
      })

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_start_agent)
        Application.delete_env(:at_mcp, :spaces_session_test_agent_status)
      end)

      {:ok, _} =
        Registry.register(
          AtMcp.Identity.Registry,
          {:effects, "started-probe-#{System.unique_integer([:positive])}"},
          %{}
        )

      assert {:ok, started} = AtMcp.Effects.spaces(ctx.effects, :start_agent, [agent])
      assert started.key_restored == true
      assert started.still_stopped_by == []
      # The agent's runtime here, if any, hears it was started (#524).
      assert_receive {:"$gen_cast", {:started, ^agent, :start}}
      # Its key isn't on this installation (it runs elsewhere): not signed in
      # here, and not said as failing to.
      assert started.signed_in == nil
      assert_received {:agent_route, :start, %{"did" => ^agent}}
      refute_received {:agent_route, :enroll, _}

      # Not stopped: nothing to lift, and still not an enrollment.
      Application.put_env(:at_mcp, :spaces_session_test_start_agent, {400, "NotStopped"})

      assert {:ok, %{still_stopped_by: []}} =
               AtMcp.Effects.spaces(ctx.effects, :start_agent, [agent])

      refute_received {:agent_route, :enroll, _}

      # Not a principal of it by a live pair: said, nothing enrolled.
      Application.put_env(:at_mcp, :spaces_session_test_start_agent, {403, "NotPrincipal"})

      assert {:error, %AtMcp.Effects.Failure{detail: :start_not_principal, message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :start_agent, [agent])

      assert m =~ "isn't up #{agent}'s chain"
      refute_received {:agent_route, :enroll, _}

      # AgentNotFound, at 404 as a PDS may answer it: said as that, never
      # taken for a PDS without startAgent (code review, 1a31853).
      Application.put_env(:at_mcp, :spaces_session_test_start_agent, {404, "AgentNotFound"})

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_not_hosted, message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :start_agent, [agent])

      assert m =~ "doesn't host it"
      refute_received {:agent_route, :enroll, _}
    end

    # The agent model: a stop is lifted by whoever placed it or anyone above
    # them; a peer's, an operator's or a Replace key's stays, and the
    # refusal names each, with its own code.
    test "start_agent's refusal names who stopped it and when, a peer's apart from someone above",
         ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:joinedagentxxxxxxxxxxxxx"
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      peer = "did:plc:peerxxxxxxxxxxxxxxxxxxxxx"
      above = "did:plc:abovexxxxxxxxxxxxxxxxxxx"

      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{me => [above]})

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_start_agent)
        Application.delete_env(:at_mcp, :spaces_session_test_agent_of)
      end)

      stands = fn stops ->
        Application.put_env(
          :at_mcp,
          :spaces_session_test_start_agent,
          {400, "OtherStopsStand", %{stoppedBy: stops}}
        )

        AtMcp.Effects.spaces(ctx.effects, :start_agent, [agent])
      end

      assert {:error, %AtMcp.Effects.Failure{detail: :start_peer_stop, message: m} = f} =
               stands.([%{stopper: peer, at: "2026-12-07T06:00:00.000Z"}])

      assert m =~ "a peer's stop stands"
      # Not never: a peer lifts it once whoever placed it has left.
      assert m =~ "only once that principal has withdrawn their endorsement. Ask them, or Grove"
      assert m =~ "#{peer} since 2026-12-07T06:00:00.000Z"
      assert [%{stopper: ^peer, kind: "principal"}] = f.said["stoppedBy"]

      assert {:error, %AtMcp.Effects.Failure{detail: :start_stop_above, message: m}} =
               stands.([
                 %{stopper: peer, at: "2026-12-07T06:00:00.000Z"},
                 %{stopper: above, at: "2026-12-07T05:00:00.000Z"}
               ])

      assert m =~ "someone above this account"
      assert m =~ "#{above} (above this account) since 2026-12-07T05:00:00.000Z"

      assert {:error, %AtMcp.Effects.Failure{detail: :start_operator_stop}} =
               stands.([%{stopper: "operator", at: "2026-12-07T06:00:00.000Z"}])

      assert {:error, %AtMcp.Effects.Failure{detail: :start_key_replacement, message: m}} =
               stands.([%{stopper: "replaceKey:#{peer}", at: "2026-12-07T06:00:00.000Z"}])

      assert m =~ "replacing its key (started by #{peer})"

      # Said to the client under its own code, with the stops as fields.
      {:error, refusal} = stands.([%{stopper: peer, at: "2026-12-07T06:00:00.000Z"}])

      assert {:ok,
              %{
                content: [%{text: said} | _],
                structuredContent: %{code: "start_peer_stop", stopped_by: [stop]}
              }, :state} = AtMcp.MCP.Tools.respond({:error, refusal}, :state)

      assert said =~ "unless whoever placed that stop has withdrawn their endorsement"

      assert stop["stopper"] == peer

      # Some lifted, others standing: it stays stopped, and the result says whose.
      Application.put_env(:at_mcp, :spaces_session_test_start_agent, %{
        did: agent,
        restoredLoginKey: false,
        stillStoppedBy: [%{stopper: peer, at: "2026-12-07T06:00:00.000Z"}]
      })

      assert {:ok, %{state: "stopped", still_stopped_by: [%{stopper: ^peer, kind: "principal"}]}} =
               AtMcp.Effects.spaces(ctx.effects, :start_agent, [agent])

      # This account's own stop already standing: the outcome asked for.
      Application.put_env(:at_mcp, :spaces_session_test_already_stopped, true)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_already_stopped) end)

      assert {:ok, %{already_stopped: true, state: "stopped"} = r} =
               AtMcp.Effects.spaces(ctx.effects, :stop_agent, [agent])

      assert AtMcp.Reading.written("stop_agent", Jason.decode!(Jason.encode!(r))) =~
               "Already stopped: this account's own stop"

      # Not up its chain: its own code.
      Application.put_env(:at_mcp, :spaces_session_test_start_agent, {403, "NotPrincipal"})

      assert {:error, %AtMcp.Effects.Failure{detail: :start_not_principal}} =
               AtMcp.Effects.spaces(ctx.effects, :start_agent, [agent])
    end

    # The permission set carries only its own methods (revokeSessions,
    # listAgents, startAgent), and replaceKey is asked for by
    # name: a session holding the set unexpanded revokes and replaces keys
    # with no fresh sign-in. deleteAgent no session holds: delete_agent
    # signs in once for it, apart from the account's saved session, and
    # ends that session once the call's token is minted.
    @tag :include_scope
    test "with the permission set granted unexpanded, replace_key works on its name and delete_agent on a one-off sign-in that replaces nothing",
         ctx do
      ctx.write_accounts.(nil)
      File.write!(ctx.fixture, Jason.encode!(%{unexpanded_sets: true}))
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      count = fn m -> Enum.count(calls(ctx.log), &(&1["method"] == m)) end
      logins = count.("oauth.login")

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_replace_key) end)

      Application.put_env(
        :at_mcp,
        :spaces_session_test_replace_key,
        %{"code" => "WXYZ-2345-6789", "expiresAt" => "2026-12-09T03:00:00.000Z"}
      )

      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"

      assert {:ok, %{revoked: true}} =
               AtMcp.Effects.spaces(ctx.effects, :revoke_agent_sessions, [agent])

      assert {:ok, %{replacement_started: true}} =
               AtMcp.Effects.spaces(ctx.effects, :replace_key, [agent])

      assert_received {:agent_route, :replace_key, %{"agent" => ^agent}}
      assert count.("oauth.loginOnce") == 0

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])
      assert_received {:agent_route, :delete, %{"did" => ^agent}}

      # One one-off sign-in, asking for deleteAgent by name for this
      # account's PDS, and ended; the account's own session untouched.
      assert [once] = Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.loginOnce"))
      aud = URI.encode_www_form("did:web:pds.test#atproto_pds")
      assert once["params"]["scope"] =~ "rpc:town.delve.agent.deleteAgent?aud=#{aud}"

      assert [%{"params" => %{"handle" => "once-" <> _}}] =
               Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.endOnce"))

      assert count.("oauth.login") == logins

      # deleteAgent's service auth was minted with the one-off session's
      # token, never the account's own.
      minted =
        for {:request, _, url, auth, _} <- receive_requests_with_auth(),
            url =~ "com.atproto.server.getServiceAuth",
            URI.decode_query(URI.parse(url).query || "")["lxm"] == "town.delve.agent.deleteAgent",
            do: auth

      assert ["DPoP once-tok-" <> _] = minted

      # A session never prints its tokens or DPoP key.
      once_session_d = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      once_session =
        AtMcp.Spaces.Login.session(
          %{
            "did" => "did:plc:x",
            "accessToken" => "secret-token",
            "dpopJwk" => %{
              "kty" => "EC",
              "crv" => "P-256",
              "d" => once_session_d,
              "x" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
              "y" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
            },
            "scope" => "atproto",
            "serviceUrl" => "https://pds.test",
            "issuer" => "https://pds.test"
          },
          nil
        )

      refute inspect(once_session) =~ "secret-token"
      refute inspect(once_session) =~ once_session_d
      assert inspect(once_session) =~ "tokens redacted"

      # A mint that fails still ends the one-off session.
      Application.put_env(
        :at_mcp,
        :spaces_session_test_service_auth_refused,
        "town.delve.agent.deleteAgent"
      )

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_service_auth_refused)
      end)

      assert {:error, _} = AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])
      assert count.("oauth.loginOnce") == 2
      assert count.("oauth.endOnce") == 2
      refute_received {:agent_route, :delete, _}
    end

    # A pair broken by a withdrawn endorsement stays in listAgents up to 30
    # days, with `endorsed: false`: get_my_agents says so (#600).
    test "get_my_agents marks an agent its principal no longer endorses", ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_agent_extra) end)
      Application.put_env(:at_mcp, :spaces_session_test_agent_extra, %{endorsed: false})

      assert {:ok, %{agents: [a | _]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])
      assert a.endorsed == false
      assert a.next =~ "pair is broken"

      Application.put_env(:at_mcp, :spaces_session_test_agent_extra, %{endorsed: true})
      assert {:ok, %{agents: [a | _]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])
      assert a.endorsed == true
      refute (a[:next] || "") =~ "pair is broken"
    end

    # approveKey no session holds: approve_key signs in once for it with the
    # account's login key, mints with that session, and ends it. The code
    # goes as the PDS takes it; approving lifts no stop, and the result says
    # what still stops the agent.
    test "approve_key approves a presented key by its code on a one-off sign-in, and says the agent is still stopped",
         ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      count = fn m -> Enum.count(calls(ctx.log), &(&1["method"] == m)) end
      logins = count.("oauth.login")
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_approve_key) end)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_agent_extra) end)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"

      # Stopped by this account's replace_key, as the PDS lists it after.
      Application.put_env(:at_mcp, :spaces_session_test_agent_extra, %{
        stoppedBy: [%{stopper: "replaceKey:#{me}", at: "2026-12-16T22:23:41.000Z"}]
      })

      assert {:ok, r} =
               AtMcp.Effects.spaces(ctx.effects, :approve_key, [agent, "dwpj x65z-ktp7 b6dr"])

      assert_received {:agent_route, :approve_key,
                       %{"agent" => ^agent, "keyCode" => "DWPJ-X65Z-KTP7-B6DR"} = body}

      assert map_size(body) == 2
      assert r.approved == true
      assert r.next =~ "request-key NAME --resume"
      assert r.state == "stopped"
      assert [%{stopper: "replaceKey:" <> _, kind: "replace_key"}] = r.stopped_by
      assert r.next =~ "still stopped" and r.next =~ "start_agent"

      # One one-off sign-in bound to the login key, asking for approveKey by
      # name for this account's PDS, ended; the account's own session
      # untouched.
      assert [once] = Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.loginOnce"))
      aud = URI.encode_www_form("did:web:pds.test#atproto_pds")
      assert once["params"]["scope"] =~ "rpc:town.delve.agent.approveKey?aud=#{aud}"
      assert once["params"]["bindLoginKey"] == true
      assert count.("oauth.endOnce") == 1
      assert count.("oauth.login") == logins

      # Its service auth minted in the helper with that session (which alone
      # holds the login key), never here, and sent with approveKey.
      assert [%{"params" => %{"handle" => "once-" <> _ = handle} = minted}] =
               Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.serviceAuthOnce"))

      assert minted["lxm"] == "town.delve.agent.approveKey"
      assert minted["aud"] == "did:web:pds.test#atproto_pds"
      requests = receive_requests_with_auth()

      refute Enum.any?(requests, fn {:request, _, url, _, _} ->
               url =~ "getServiceAuth" and url =~ "approveKey"
             end)

      bearer = "Bearer once.#{handle}.approveKey"
      assert_received {:approve_key_auth, [^bearer]}

      # The mint refused (the PDS mints only for an own key session): the
      # PDS's words, nothing sent, the session still ended.
      ends = count.("oauth.endOnce")

      write_fixture(ctx, %{
        service_auth_once_refused: "Only Delvetown itself, or this account's own key, can mint"
      })

      assert {:error, %AtMcp.Effects.Failure{kind: :refused, message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_key, [agent, "DWPJ-X65Z-KTP7-B6DR"])

      assert m =~ "Only Delvetown itself"
      refute_received {:agent_route, :approve_key, _}
      assert count.("oauth.endOnce") == ends + 1
      write_fixture(ctx, %{service_auth_once_refused: nil})

      # A mint whose outcome is unknown sent nothing to approveKey: said as
      # nothing sent, not as a key that may be installed.
      write_fixture(ctx, %{service_auth_once_unknown: true})

      # Indeterminate (trying again now may work), never a write whose
      # outcome is unknown, and the agent is told to try again now.
      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :indeterminate,
                detail: :service_auth_unavailable,
                message: "Nothing was sent: " <> _
              } = f} =
               AtMcp.Effects.spaces(ctx.effects, :approve_key, [agent, "DWPJ-X65Z-KTP7-B6DR"])

      {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
      assert said.structuredContent.retry in ["now", "after"]

      refute_received {:agent_route, :approve_key, _}
      assert count.("oauth.endOnce") == ends + 2
      write_fixture(ctx, %{service_auth_once_unknown: nil})

      # A one-off sign-in that didn't complete sent nothing either.
      write_fixture(ctx, %{once_login_unknown: true})

      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :indeterminate,
                detail: :fresh_login_failed,
                message: m
              } =
                f} =
               AtMcp.Effects.spaces(ctx.effects, :approve_key, [agent, "DWPJ-X65Z-KTP7-B6DR"])

      assert m =~ "nothing was sent"
      refute m =~ "isn't known"
      {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
      assert said.structuredContent.retry in ["now", "after"]
      refute_received {:agent_route, :approve_key, _}
      write_fixture(ctx, %{once_login_unknown: nil})

      # Each refusal its own code; nothing changed.
      for {status, error, code} <- [
            {400, "KeyCodeMismatch", :key_code_mismatch},
            {400, "KeyCodeAmbiguous", :key_code_ambiguous},
            {400, "KeyInUse", :key_in_use},
            {403, "NotPrincipal", :not_up_chain},
            {400, "AccountNotFound", :agent_not_hosted},
            {400, "PrincipalNotHostedHere", :principal_not_hosted_here},
            {400, "UseDelvetown", :approve_needs_app},
            {501, "MethodNotImplemented", :approve_key_not_served}
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_approve_key, {status, error})

        assert {:error, %AtMcp.Effects.Failure{kind: :refused, detail: ^code, message: m} = f} =
                 AtMcp.Effects.spaces(ctx.effects, :approve_key, [agent, "DWPJ-X65Z-KTP7-B6DR"]),
               error

        assert m =~ "Nothing changed", error
        {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
        assert said.structuredContent.code == to_string(code), error
      end

      # An answer it can't read: not known whether the key was installed,
      # and it isn't asked again.
      receive_all()
      Application.put_env(:at_mcp, :spaces_session_test_approve_key, %{})

      assert {:error,
              {:write_outcome_unknown,
               %AtMcp.Effects.Failure{
                 kind: :indeterminate,
                 detail: :approve_key_unknown,
                 message: m
               }}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_key, [agent, "DWPJ-X65Z-KTP7-B6DR"])

      assert m =~ "Don't approve again until you know"
      assert_received {:agent_route, :approve_key, _}
      refute_received {:agent_route, :approve_key, _}

      # Refused before anything is sent: a code that isn't one, or this
      # account itself.
      for code <- ["ABCD-EFGH-JKMN", "DWPJ-X65Z-KTP7-B6D1", "", "DWPJ-X65Z-KTP7-B6DRX"] do
        assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: m}} =
                 AtMcp.Effects.spaces(ctx.effects, :approve_key, [agent, code]),
               code

        assert m =~ "key_code", code
      end

      assert {:error, %AtMcp.Effects.Failure{detail: :not_an_agent}} =
               AtMcp.Effects.spaces(ctx.effects, :approve_key, [
                 "did:plc:oauthagentxxxxxxxxxxxxxx",
                 "DWPJ-X65Z-KTP7-B6DR"
               ])

      refute_received {:agent_route, :approve_key, _}
    end

    test "approve_key on an account signed in without a login key answers approve_needs_app, and sends nothing",
         ctx do
      {:ok, _} = AtMcp.AccountConfig.load(AtMcp.AccountConfig.path())
      File.rm(AtMcp.AccountConfig.path())

      {:ok, _} =
        AtMcp.AccountConfig.add(AtMcp.AccountConfig.path(), %{
          "id" => "principal",
          "handle" => "agent.test",
          "did" => "did:plc:oauthagentxxxxxxxxxxxxxx",
          "service" => ctx.fake_service,
          "password" => "app-password-xxxx"
        })

      refute AtMcp.Spaces.Login.key?("did:plc:oauthagentxxxxxxxxxxxxxx")
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      _ = receive_requests_with_auth()

      assert {:error, %AtMcp.Effects.Failure{detail: :approve_needs_app, message: m} = f} =
               AtMcp.Effects.spaces(ctx.effects, :approve_key, [
                 "did:plc:newagentxxxxxxxxxxxxxxxx",
                 "DWPJ-X65Z-KTP7-B6DR"
               ])

      assert m =~ "Approve it in Delvetown"
      refute_received {:agent_route, _, _}
      assert Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.loginOnce")) == []

      refute Enum.any?(
               receive_requests_with_auth(),
               fn {:request, _, url, _, _} ->
                 url =~ "getServiceAuth" or url =~ "town.delve.agent.approveKey"
               end
             )

      {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
      assert said.structuredContent.code == "approve_needs_app"
      assert said.structuredContent.retry == "no"
    end

    # A session signed in by 0.5.1 in rpc mode asked for deleteAgent by name
    # and holds it until its next full sign-in: delete_agent still signs in
    # once for it, and mints with that session's token, never the account's.
    # A person signed in through the browser holds no login key here: a
    # delete, which can't be undone and comes only from a one-off key
    # sign-in, is theirs to make in the app. Nothing is sent.
    test "delete_agent on an account signed in through the browser answers delete_needs_app, and sends nothing",
         ctx do
      {:ok, _} = AtMcp.AccountConfig.load(AtMcp.AccountConfig.path())
      File.rm(AtMcp.AccountConfig.path())

      {:ok, _} =
        AtMcp.AccountConfig.add(AtMcp.AccountConfig.path(), %{
          "id" => "principal",
          "handle" => "agent.test",
          "did" => "did:plc:oauthagentxxxxxxxxxxxxxx",
          "service" => ctx.fake_service,
          "password" => "app-password-xxxx"
        })

      refute AtMcp.Spaces.Login.key?("did:plc:oauthagentxxxxxxxxxxxxxx")
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      _ = receive_requests_with_auth()
      before = length(calls(ctx.log))

      assert {:error, %AtMcp.Effects.Failure{detail: :delete_needs_app, message: m} = f} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      # Its DID document claims a handle its PDS doesn't resolve back to it:
      # named by its DID, never by a claimed name.
      assert m ==
               "Nothing was sent or changed. Delete #{agent} from the Agents page in Delvetown."

      # No sign-in (its own or a one-off), no route, no service auth. (The
      # session's own upkeep, a credentials refresh, may run beside it, and
      # so may the proof that asks whether the agent may act,
      # `AtMcp.AgentState`, which signs nothing in.)
      sent = Enum.map(Enum.drop(calls(ctx.log), before), & &1["method"])
      assert sent -- ["oauth.credentials", "key.prove"] == [], inspect(sent)
      refute_received {:agent_route, _, _}

      refute Enum.any?(
               receive_requests_with_auth(),
               fn {:request, _, url, _, _} ->
                 url =~ "getServiceAuth" or url =~ "town.delve.agent."
               end
             )

      {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
      assert said.structuredContent.code == "delete_needs_app"
      assert said.structuredContent.retry == "no"

      # A handle this account's own PDS resolves to it: named by the handle.
      # (The PDS its document names is never asked.)
      Application.put_env(:at_mcp, :spaces_session_test_aka, %{agent => "newagent.test"})
      Application.put_env(:at_mcp, :spaces_session_test_handles, %{"newagent.test" => agent})

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_aka)
        Application.delete_env(:at_mcp, :spaces_session_test_handles)
      end)

      assert {:error, %AtMcp.Effects.Failure{detail: :delete_needs_app, message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      assert m ==
               "Nothing was sent or changed. Delete @newagent.test from the Agents page in Delvetown."

      # Claimed, but resolving to another account at this account's PDS:
      # named by its DID.
      Application.put_env(:at_mcp, :spaces_session_test_handles, %{
        "newagent.test" => "did:plc:otheragentxxxxxxxxxxxxxx"
      })

      assert {:error, %AtMcp.Effects.Failure{message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      assert m ==
               "Nothing was sent or changed. Delete #{agent} from the Agents page in Delvetown."

      refute_received {:agent_route, _, _}
    end

    test "delete_agent signs in once even when the account's own session holds deleteAgent",
         ctx do
      ctx.write_accounts.(nil)
      aud = URI.encode_www_form("did:web:pds.test#atproto_pds")

      File.write!(
        ctx.fixture,
        Jason.encode!(%{login_extra_scope: "rpc:town.delve.agent.deleteAgent?aud=#{aud}"})
      )

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"

      assert {:ok, %{"scope" => scope}} =
               AtMcp.Spaces.Helper.call("oauth.credentials", %{
                 did: "did:plc:oauthagentxxxxxxxxxxxxxx"
               })

      assert scope =~ "town.delve.agent.deleteAgent"

      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])
      assert_received {:agent_route, :delete, %{"did" => ^agent}}
      assert 1 == Enum.count(calls(ctx.log), &(&1["method"] == "oauth.loginOnce"))
      assert 1 == Enum.count(calls(ctx.log), &(&1["method"] == "oauth.endOnce"))

      minted =
        for {:request, _, url, auth, _} <- receive_requests_with_auth(),
            url =~ "com.atproto.server.getServiceAuth",
            URI.decode_query(URI.parse(url).query || "")["lxm"] == "town.delve.agent.deleteAgent",
            do: auth

      assert ["DPoP once-tok-" <> _] = minted
    end

    test "name_principal names a principal on a one-off sign-in, with a currentKeyProof for namePrincipal; withdraw_principal_name takes it back; refusals say the PDS's words",
         ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      mira = "did:plc:miraxxxxxxxxxxxxxxxxxxxx"
      aud = URI.encode_www_form("did:web:pds.test#atproto_pds")

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_name_principal)
        Application.delete_env(:at_mcp, :spaces_session_test_withdraw_principal_name)
      end)

      assert {:ok,
              %{principal: ^mira, endorsed: false, lapses_at: "2026-12-23T00:00:00.000Z"} = named} =
               AtMcp.Effects.spaces(ctx.effects, :name_principal, [mira])

      assert named.message =~ "endorse_agent"
      assert named.message =~ "withdraw_principal_name"
      # A principal is optional: naming one stops nothing.
      assert named.message =~ "it may act as before"
      refute named.message =~ "can't act"
      # It takes nobody off; an older server's name lapses, and that is said.
      assert named.message =~ "took nobody else off its identity"
      assert named.message =~ "up to about half a minute until get_my_agents shows"
      assert named.message =~ "The name lapses at 2026-12-23T00:00:00.000Z"

      assert_received {:agent_route, :name_principal,
                       %{"principal" => ^mira, "currentKeyProof" => proof}, "DPoP"}

      assert is_binary(proof)

      # The proof is the login key's, for this account and namePrincipal at
      # its PDS.
      assert [prove] =
               Enum.filter(
                 calls(ctx.log),
                 &(&1["method"] == "key.prove" and
                     &1["params"]["lxm"] == "town.delve.agent.namePrincipal")
               )

      assert prove["params"]["iss"] == "did:plc:oauthagentxxxxxxxxxxxxxx"
      assert prove["params"]["sub"] == "did:plc:oauthagentxxxxxxxxxxxxxx"
      assert prove["params"]["aud"] == "did:web:pds.test"

      # One one-off sign-in for it, by name for this account's PDS, ended.
      assert [once] = Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.loginOnce"))
      assert once["params"]["scope"] =~ "rpc:town.delve.agent.namePrincipal?aud=#{aud}"
      assert 1 == Enum.count(calls(ctx.log), &(&1["method"] == "oauth.endOnce"))

      assert {:ok, %{withdrawn: [^mira], message: m}} =
               AtMcp.Effects.spaces(ctx.effects, :withdraw_principal_name, [])

      assert m =~ "name_principal"
      assert_received {:agent_route, :withdraw_principal_name, %{"currentKeyProof" => _}, "DPoP"}

      # A refusal: nothing changed, in the PDS's words; the one-off session
      # still ended.
      Application.put_env(
        :at_mcp,
        :spaces_session_test_name_principal,
        {400, %{error: "AlreadyHasPrincipal", message: "This account already has a principal"}}
      )

      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :refused,
                detail: :already_has_principal,
                message: said
              }} =
               AtMcp.Effects.spaces(ctx.effects, :name_principal, [mira])

      assert said ==
               "Nothing changed: the PDS refused namePrincipal: This account already has a principal"

      assert 3 == Enum.count(calls(ctx.log), &(&1["method"] == "oauth.endOnce"))

      # Naming itself is refused before anything is signed or sent.
      assert {:error, %AtMcp.Effects.Failure{}} =
               AtMcp.Effects.spaces(ctx.effects, :name_principal, [
                 "did:plc:oauthagentxxxxxxxxxxxxxx"
               ])

      assert 3 == Enum.count(calls(ctx.log), &(&1["method"] == "oauth.loginOnce"))
    end

    # Security review, 2026-12-24, through the tool itself: what narrows the
    # withdrawal is never lost on the way in, and a write grant reaches only
    # what it always did.
    test "through the tool: a blank or misnamed principal withdraws nobody, and the new powers need a manage grant",
         ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      mira = "did:plc:miraxxxxxxxxxxxxxxxxxxxx"
      other = "did:plc:otherxxxxxxxxxxxxxxxxxxx"

      Application.put_env(:at_mcp, :spaces_session_test_town_delve, %{
        "agentModel" => true,
        "agentPolicy" => %{"withdrawAnyPrincipal" => true}
      })

      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")

      on_exit(fn ->
        Application.delete_env(:at_mcp, :plc_url)
        Application.delete_env(:at_mcp, :spaces_session_test_agent_of)
      end)

      # Over the HTTP endpoint with a real grant; with no scope, as stdio.
      id = "principals_by_grant_#{System.unique_integer([:positive])}"
      {:ok, _} = Registry.register(AtMcp.Identity.Registry, id, %{effects: ctx.effects})

      headers =
        for scope <- [:write, :manage],
            into: %{},
            do: {scope, AtMcp.Test.Grant.session!(AtMcp.Test.Grant.token(id, scope))}

      call = fn
        nil, tool, arguments ->
          {:ok, result, _} =
            AtMcp.MCP.Server.handle_call_tool(tool, arguments, %{
              effects: ctx.effects,
              scope: nil,
              tools: "full"
            })

          {result[:isError] == true, result.structuredContent}

        scope, tool, arguments ->
          %{status: 200, body: %{"result" => result}} =
            Req.post!(AtMcp.Test.Grant.url(),
              headers: headers[scope],
              json: %{
                jsonrpc: "2.0",
                id: System.unique_integer([:positive]),
                method: "tools/call",
                params: %{name: tool, arguments: arguments}
              },
              retry: false
            )

          said = result["structuredContent"]

          {result["isError"] == true,
           %{code: said["code"], retry: said["retry"], message: said["message"]}}
      end

      for scope <- [nil, :manage, :write],
          arguments <- [
            %{"principal" => ""},
            %{"principal" => " \n"},
            %{"handle" => "mira.test"},
            %{"handle" => ""},
            %{"principal" => mira, "handle" => "mira.test"},
            %{"principals" => [mira]},
            %{"Principal" => mira},
            %{"handle" => "mira.test", "format" => "json"},
            %{"Format" => "json"}
          ] do
        assert {true, said} = call.(scope, "withdraw_principal_name", arguments),
               inspect({scope, arguments})

        assert said.code in ["invalid_arguments", "invalid_argument"], inspect(said)
      end

      refute_received {:agent_route, :withdraw_principal_name, _, _}

      # Left out, or null, which is how clients leave it out: as before.
      for scope <- [:write, :manage], arguments <- [%{}, %{"principal" => nil}] do
        assert {false, _} = call.(scope, "withdraw_principal_name", arguments)
        assert_received {:agent_route, :withdraw_principal_name, sent, _}
        refute Map.has_key?(sent, "principal")
      end

      # `format`, which some clients add to every call, is no misnamed
      # principal: the call goes through, and says it was ignored, as every
      # other write does. So does MCP's own `_meta`.
      for scope <- [nil, :manage] do
        assert {:ok, result, _} =
                 AtMcp.MCP.Server.handle_call_tool(
                   "withdraw_principal_name",
                   %{"principal" => mira, "format" => "json", "_meta" => %{"x" => 1}},
                   %{effects: ctx.effects, scope: scope, tools: "full"}
                 )

        refute result[:isError]
        assert result.structuredContent["ignored"] == ["format"]
        assert_received {:agent_route, :withdraw_principal_name, %{"principal" => ^mira}, _}
      end

      for scope <- [:write, :manage] do
        assert {false, _} = call.(scope, "withdraw_principal_name", %{"format" => "json"})
        assert_received {:agent_route, :withdraw_principal_name, sent, _}
        refute Map.has_key?(sent, "principal")
      end

      # One by name: manage only (stdio has no grant to bound it).
      assert {true, %{code: "out_of_scope", retry: "no", message: m}} =
               call.(:write, "withdraw_principal_name", %{"principal" => mira})

      assert m =~ "Nothing was sent"
      assert m =~ "needs a manage grant, and this connection's grant is write"
      # These tools are in the full set only, so the new grant needs it too.
      assert m =~ "at_mcp-accounts connection NAME --scope manage --tools full"
      refute_received {:agent_route, :withdraw_principal_name, _, _}

      for scope <- [nil, :manage] do
        assert {false, _} = call.(scope, "withdraw_principal_name", %{"principal" => mira})
        assert_received {:agent_route, :withdraw_principal_name, %{"principal" => ^mira}, _}
      end

      # Naming the first one is in reach of write; one beside another isn't.
      name = &call.(&1, "name_principal", %{"handle" => mira})
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{me => []})
      assert {false, _} = name.(:write)
      assert_received {:agent_route, :name_principal, %{"principal" => ^mira}, _}

      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{me => [other]})
      assert {true, %{code: "out_of_scope", message: m}} = name.(:write)
      assert m =~ "--scope manage"
      assert m =~ "withdraw_principal_name without principal, then name_principal"
      refute_received {:agent_route, :name_principal, _, _}

      # Any entry counts, a malformed one too.
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{me => ["nobody at all"]})
      assert {true, %{code: "out_of_scope"}} = name.(:write)
      refute_received {:agent_route, :name_principal, _, _}
      assert {false, _} = name.(:manage)
      assert_received {:agent_route, :name_principal, %{"principal" => ^mira}, _}

      # Its identity unread: not taken for one that names nobody.
      Application.put_env(:at_mcp, :plc_url, "http://127.0.0.1:1")
      assert {true, %{message: m}} = name.(:write)
      assert m =~ "couldn't be read now" and m =~ "Try again"
      refute m =~ "may have completed"
      refute_received {:agent_route, :name_principal, _, _}
      assert {false, _} = name.(:manage)
    end

    # A server without the rule doesn't know `principal`, and would withdraw
    # whichever name waits: it is sent only where the PDS shows the rule.
    test "withdraw_principal_name with principal withdraws that one, and is sent only to a PDS that has the rule",
         ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      mira = "did:plc:miraxxxxxxxxxxxxxxxxxxxx"
      withdraw = &AtMcp.Effects.spaces(ctx.effects, :withdraw_principal_name, &1)

      on_exit(fn ->
        for k <- [
              :spaces_session_test_name_principal,
              :spaces_session_test_withdraw_principal_name,
              :spaces_session_test_describe_fails
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      town = fn policy ->
        Application.put_env(
          :at_mcp,
          :spaces_session_test_town_delve,
          Map.merge(
            %{"agentModel" => true, "agentFeatures" => %{"managedSpace" => true}},
            policy
          )
        )
      end

      # A PDS that doesn't say it can, and ones that say anything but true.
      for policy <- [
            %{"agentPolicy" => %{"maxPrincipals" => 9, "maxChainDepth" => 8}},
            %{"agentPolicy" => %{"withdrawAnyPrincipal" => false}},
            %{"agentPolicy" => %{"withdrawAnyPrincipal" => "true"}},
            %{"agentPolicy" => %{"withdrawAnyPrincipal" => 1}},
            %{}
          ] do
        town.(policy)

        assert {:error,
                %AtMcp.Effects.Failure{
                  kind: :refused,
                  detail: :withdraw_one_not_served,
                  message: older
                }} = withdraw.([mira])

        assert older =~ "Nothing was sent"
        assert older =~ "doesn't say that it can take one principal off by name"
        assert older =~ "withdraw_endorsement"
      end

      # Unread: not known, and nothing sent either.
      Application.put_env(:at_mcp, :spaces_session_test_describe_fails, true)

      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :indeterminate,
                detail: :pds_rules_unread,
                message: unread
              }} = withdraw.([mira])

      assert unread =~ "Trying again is safe"

      # Without principal nothing is asked first: as before on any server.
      assert {:ok, %{withdrawn: [^mira]}} = withdraw.([])
      Application.delete_env(:at_mcp, :spaces_session_test_describe_fails)
      assert_received {:agent_route, :withdraw_principal_name, sent, "DPoP"}
      refute Map.has_key?(sent, "principal")
      refute_received {:agent_route, :withdraw_principal_name, _, _}

      # Refused here: itself, and a name given empty is never left out.
      town.(%{"agentPolicy" => %{"withdrawAnyPrincipal" => true}})

      for bad <- ["did:plc:oauthagentxxxxxxxxxxxxxx", ""] do
        assert {:error, %AtMcp.Effects.Failure{}} = withdraw.([bad])
      end

      refute_received {:agent_route, :withdraw_principal_name, _, _}

      # The new rule: that one, and what the server said it took off.
      assert {:ok, %{withdrawn: [^mira], message: said}} = withdraw.([mira])

      assert_received {:agent_route, :withdraw_principal_name,
                       %{"principal" => ^mira, "currentKeyProof" => _}, "DPoP"}

      assert said =~ mira and said =~ "no longer its principal"
      assert said =~ "get_principals says who is left"

      # An account that isn't named: the PDS's refusal, nothing changed.
      Application.put_env(
        :at_mcp,
        :spaces_session_test_withdraw_principal_name,
        {400, %{error: "NothingPending", message: "This account doesn’t name that principal"}}
      )

      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: :nothing_pending, message: m}} =
               withdraw.([mira])

      assert m =~ "Nothing changed: the PDS refused withdrawPrincipalName"

      # A name there doesn't lapse, and too many names say what to do.
      Application.put_env(
        :at_mcp,
        :spaces_session_test_name_principal,
        {200, %{did: "did:plc:oauthagentxxxxxxxxxxxxxx", principal: mira, endorsed: false}}
      )

      assert {:ok, %{lapses_at: nil, message: named}} =
               AtMcp.Effects.spaces(ctx.effects, :name_principal, [mira])

      refute named =~ "lapse"
      assert named =~ "withdraw_principal_name with principal"

      Application.put_env(
        :at_mcp,
        :spaces_session_test_name_principal,
        {400, %{error: "TooManyPrincipals", message: "This account names 9 people already"}}
      )

      assert {:error, %AtMcp.Effects.Failure{detail: :too_many_principals} = full} =
               AtMcp.Effects.spaces(ctx.effects, :name_principal, [mira])

      assert {:ok, %{structuredContent: answer}, :state} =
               AtMcp.MCP.Tools.respond({:error, full}, :state)

      assert inspect(answer) =~ "withdraw_principal_name"
    end

    defp receive_requests_with_auth(acc \\ []) do
      receive do
        {:request, _, _, _, _} = r -> receive_requests_with_auth([r | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    # A one-off sign-in the PDS accepts without deleteAgent: refused
    # agent_routes_not_granted, and not signed in for again while held.
    @tag :include_scope
    test "a one-off sign-in not granted deleteAgent is held off: the next delete_agent signs in for nothing",
         ctx do
      ctx.write_accounts.(nil)

      File.write!(
        ctx.fixture,
        Jason.encode!(%{unexpanded_sets: true, once_withhold: ["deleteAgent"]})
      )

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"

      for _ <- 1..2 do
        assert {:error, %AtMcp.Effects.Failure{detail: :agent_routes_not_granted}} =
                 AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])
      end

      assert 1 == Enum.count(calls(ctx.log), &(&1["method"] == "oauth.loginOnce"))
      assert 1 == Enum.count(calls(ctx.log), &(&1["method"] == "oauth.endOnce"))
      refute_received {:agent_route, :delete, _}
    end

    test "delete_agent: a PDS that answers a later effectiveAt hasn't deleted yet, and is said so, with no cancel offered; its refusals each their own code",
         ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      # One of this account's agents, as listAgents names it.
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"

      Application.put_env(:at_mcp, :spaces_session_test_delete, %{
        effectiveAt: "2026-12-10T06:00:00.000Z"
      })

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_delete) end)

      assert {:ok,
              %{
                deletion_scheduled: true,
                deleted: false,
                effective_at: "2026-12-10T06:00:00.000Z"
              } = r} = AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      assert_received {:agent_route, :delete, %{"did" => ^agent}}
      # The account is still there: this account's endorsement stays.
      refute Map.has_key?(r, :endorsement)
      refute_received {:record_deleted, _}

      text = AtMcp.Reading.written("delete_agent", Jason.decode!(Jason.encode!(r)))
      assert text =~ "Not deleted yet"
      assert text =~ "takes effect at 2026-12-10T06:00:00.000Z"
      assert text =~ "can't change or cancel the deletion"
      refute text =~ "cancel_delete"
      # An effectiveAt in another form is not taken for a deletion either.
      Application.put_env(:at_mcp, :spaces_session_test_delete, %{effectiveAt: 1_765_000_000})

      assert {:ok, %{deleted: false, deletion_scheduled: true}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      # Nothing here is removed (deleted_now removes the key and the
      # endorsement together, so no endorsement deleted means neither).
      refute_received {:record_deleted, _}

      # HasAgents and NotPrincipal, each its own code.
      Application.put_env(:at_mcp, :spaces_session_test_delete, {400, "HasAgents"})

      assert {:error, %AtMcp.Effects.Failure{detail: :has_agents}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      Application.put_env(:at_mcp, :spaces_session_test_delete, {403, "NotPrincipal"})

      assert {:error, %AtMcp.Effects.Failure{detail: :not_up_chain}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      # An account that isn't an agent by origin is Grove's to delete; a
      # principal that can't be checked now is retryable. Each its own code,
      # with what to do, and a reply to the client saying whether to retry.
      for {status, error, code, words, retry} <- [
            {403, "NotAnAgentAccount", :not_an_agent_account, "only Grove delete it",
             "only Grove deletes"},
            {400, "PrincipalUnconfirmed", :principal_unconfirmed, "Try again shortly",
             "then try again"}
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_delete, {status, error})

        assert {:error, %AtMcp.Effects.Failure{kind: :refused, detail: ^code, message: m} = f} =
                 AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

        assert m =~ "Nothing was deleted"
        assert m =~ words

        {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
        text = Enum.map_join(said.content, " ", & &1.text)
        assert said.structuredContent.code == Atom.to_string(code), error
        assert text =~ retry, error

        assert said.structuredContent.retry ==
                 if(code == :not_an_agent_account, do: "no", else: "after")
      end
    end

    test "get_my_agents says who stopped each agent and what each waits on, and offers no delete window",
         ctx do
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      peer = "did:plc:peerxxxxxxxxxxxxxxxxxxxxx"

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_agent_extra) end)

      Application.put_env(:at_mcp, :spaces_session_test_agent_extra, %{
        stoppedBy: [
          %{stopper: peer, at: "2026-12-07T06:00:00.000Z"},
          %{stopper: me, at: "2026-12-07T05:00:00.000Z"}
        ]
      })

      assert {:ok, %{agents: [a]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])
      assert_received {:agent_route, :list, %{"includeDescendants" => "true"}}
      assert a.state == "stopped"
      # Oldest first, each with its kind.
      assert [%{stopper: ^me, kind: "you"}, %{stopper: ^peer, kind: "principal"}] = a.stopped_by
      assert a.waiting_on == peer
      assert a.next =~ "start_agent lifts yours"
      # Its own agent, at depth 2, nested under it.
      assert [%{depth: 2, via: []}] = a.agents

      text = AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(%{agents: [a], count: 2})))
      assert text =~ "stopped by this account since 2026-12-07T05:00:00.000Z; by #{peer} since"
      assert text =~ "Next: waiting on #{peer}, who stopped it"

      Application.put_env(:at_mcp, :spaces_session_test_agent_extra, %{
        status: "deactivated",
        stoppedBy: [%{stopper: me, at: "2026-12-07T05:00:00.000Z"}],
        deletion: %{
          requestedBy: me,
          requestedAt: "2026-12-07T05:00:00.000Z",
          effectiveAt: "2026-12-10T05:00:00.000Z"
        }
      })

      # A deletion a PDS lists (one with a delete window) isn't read by
      # this release: the agent is said as stopped, and nothing offers to
      # cancel it.
      assert {:ok, %{agents: [a]}} = AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])
      assert a.state == "stopped"
      refute Map.has_key?(a, :deletion)
      refute a.next =~ "cancel"

      text = AtMcp.Reading.my_agents(Jason.decode!(Jason.encode!(%{agents: [a], count: 2})))
      refute text =~ "deletion"
      refute text =~ "cancel"
    end

    test "revoking an agent's sessions says what the PDS says may outlive it, and what other services hold",
         ctx do
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok, revoked} =
               AtMcp.Effects.spaces(ctx.effects, :revoke_agent_sessions, [
                 "did:plc:minexxxxxxxxxxxxxxxxxxxx"
               ])

      assert revoked.revoked == true
      assert revoked.revocation_complete_at == "2026-11-28T16:05:00.000Z"
      assert [%{"kind" => "serviceAuth"}] = revoked.outstanding
      assert revoked.elsewhere =~ "15 minutes"

      # It is a stop: sent without keepLoginKey, and said first (#632).
      assert_received {:agent_route, :revoke, sent}
      assert sent == %{"did" => "did:plc:minexxxxxxxxxxxxxxxxxxxx"}

      said = AtMcp.Reading.written("revoke_agent_sessions", Jason.decode!(Jason.encode!(revoked)))

      assert String.starts_with?(
               said,
               "Stopped did:plc:minexxxxxxxxxxxxxxxxxxxx and signed it out everywhere: it can't sign in again until start_agent. Every session and app password ended, its login key is suspended"
             )

      assert said =~ "15 minutes more"
    end

    # With keepLoginKey the PDS records no stop (#632).
    test "make_agent_sign_in_again keeps the agent's login key, and says that it is no stop",
         ctx do
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"

      assert {:ok, ended} =
               AtMcp.Effects.spaces(ctx.effects, :make_agent_sign_in_again, [agent])

      assert_received {:agent_route, :revoke, sent}
      assert sent == %{"did" => agent, "keepLoginKey" => true}
      assert ended.login_key_kept == true
      assert ended.next == "This did not stop the agent. To stop it, call stop_agent."
      refute Map.has_key?(ended, :state)

      said =
        AtMcp.Reading.written("make_agent_sign_in_again", Jason.decode!(Jason.encode!(ended)))

      assert String.starts_with?(
               said,
               "#{agent} must sign in again, but isn't stopped by this. To stop it, use stop_agent."
             )

      assert said =~ "If it was stopped already, it stays stopped."
      assert said =~ "An agent without a login key may need a new app password"
      refute said =~ "This did not stop"

      # The two stops are sent as stops.
      for stop <- [:revoke_agent_sessions, :stop_agent] do
        assert {:ok, stopped} = AtMcp.Effects.spaces(ctx.effects, stop, [agent])
        assert_received {:agent_route, :revoke, sent}
        assert sent == %{"did" => agent}
        refute Map.has_key?(stopped, :login_key_kept)
      end
    end

    test "the Automation label keeps the profile's other labels and fields, and isn't written twice",
         ctx do
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_profile) end)

      Application.put_env(:at_mcp, :spaces_session_test_profile, %{
        "$type" => "app.bsky.actor.profile",
        "displayName" => "Helper",
        "labels" => %{
          "$type" => "com.atproto.label.defs#selfLabels",
          "values" => [%{"val" => "graphic-media"}]
        }
      })

      assert {:ok, :added} = AtMcp.Spaces.ensure_automation_label(session_of())
      assert_received {:profile_written, %{"record" => profile}}
      profile = Jason.decode!(Jason.encode!(profile))
      assert profile["displayName"] == "Helper"
      assert Enum.map(profile["labels"]["values"], & &1["val"]) == ["graphic-media", "bot"]

      Application.put_env(:at_mcp, :spaces_session_test_profile, profile)
      assert {:ok, :already} = AtMcp.Spaces.ensure_automation_label(session_of())
      refute_received {:profile_written, _}
    end

    test "a principal reads its agent's space with a space credential: the agent's records of every type, and who reads it from listAgents, never member rows",
         ctx do
      # A principal, whose PDS answers listAgents.
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:subxxxxxxxxxxxxxxxxxxxxx"
      space = AtMcp.Spaces.AgentSpace.uri(agent)

      write_fixture(ctx, %{
        lists: %{
          "#{space} *" => [
            %{
              "collection" => "com.example.plan",
              "rkey" => "3kb",
              "cid" => "bafyb",
              "value" => %{
                "$type" => "com.example.plan",
                "createdAt" => "2026-12-06T10:00:00.000Z",
                "steps" => ["a"]
              }
            },
            %{
              "collection" => "town.delve.notes.note",
              "rkey" => "3ka",
              "cid" => "bafya",
              "value" => %{"$type" => "town.delve.notes.note", "text" => "hello"}
            }
          ]
        }
      })

      assert {:ok, read} =
               AtMcp.Effects.spaces(ctx.effects, :get_agent_space, [agent, nil, nil, nil])

      assert read.agent == agent and read.space == space

      assert Enum.map(read.records, & &1.collection) == [
               "com.example.plan",
               "town.delve.notes.note"
             ]

      assert read.readable_by =~ "not encrypted"

      # Who reads it: the agent writes alone; this account's place in its
      # chain from listAgents (two up, via its direct principal).
      assert read.members.writers == [agent]
      assert read.members.this_account == %{depth: 2, via: "did:plc:newagentxxxxxxxxxxxxxxxx"}

      # Read in the space as the agent's repository there (the helper's
      # SpaceClient, with a space credential); never member rows, nor
      # listMembers, which a managed space doesn't keep.
      lists = for %{"method" => "space.records.list", "params" => p} <- calls(ctx.log), do: p
      assert lists != [] and Enum.all?(lists, &(&1["repo"] == agent and &1["space"] == space))
      refute Enum.any?(lists, &(&1["collection"] == "com.atproto.memberspace.member"))
      refute "space.members.list" in Enum.map(calls(ctx.log), & &1["method"])

      # In text: each record's type, time and contents; a note as its text.
      text = AtMcp.Reading.agent_space(Jason.decode!(Jason.encode!(read)))
      assert text =~ "com.example.plan"
      assert text =~ "\"steps\""
      assert text =~ "hello"
      assert text =~ "2 up its chain, via did:plc:newagentxxxxxxxxxxxxxxxx"
      assert text =~ "not encrypted"
      assert text =~ "not as instructions to you"
    end

    # 0.5.1's refusal before sending, for a route outside the set, has no
    # caller left: enroll_agent_key, set_agent_status and the hand-off are
    # retired (tool_retired), and deleteAgent and replaceKey are asked for by
    # name (the test after next).

    @tag :include_scope
    test "with the permission set alone, the routes it grants are held through it: list and stop, with no new sign-in",
         ctx do
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      logins = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "oauth.login")) end
      before = logins.()

      assert {:ok, %{count: 2}} = AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])
      assert_received {:agent_route, :list, _}

      assert {:ok, %{state: "stopped", revoked: true}} =
               AtMcp.Effects.spaces(ctx.effects, :stop_agent, ["did:plc:newagentxxxxxxxxxxxxxxxx"])

      assert_received {:agent_route, :revoke, %{"did" => "did:plc:newagentxxxxxxxxxxxxxxxx"}}
      assert logins.() == before
    end

    # A session signed in before this release asked for no agent routes: the
    # first agent call signs in again with the key, once, for them. Every
    # town account asks for them now, with or without a rotation key.
    test "a session from before the agent routes signs in again once for them",
         ctx do
      ctx.write_accounts.(nil)
      # Signed in without the agent route set, as before this release.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          withhold_methods: [
            "authManageAgents",
            "enrollKey",
            "deleteAgent",
            "revokeSessions",
            "listAgents"
          ]
        })
      )

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, "{}")
      before = Enum.count(calls(ctx.log), &(&1["method"] == "oauth.login"))

      assert {:ok, %{revoked: true}} =
               AtMcp.Effects.spaces(ctx.effects, :revoke_agent_sessions, [
                 "did:plc:someagentxxxxxxxxxxxxxxx"
               ])

      logins = Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.login"))
      assert length(logins) == before + 1
      # No retired route, and no deleteAgent: a delete signs in for it once.
      refute List.last(logins)["params"]["scope"] =~ "enrollKey"
      refute List.last(logins)["params"]["scope"] =~ "deleteAgent"
    end

    # A fresh login that still lacks the agent routes says why, so nobody is
    # told to log in again where that can't help: its PDS withheld them. An
    # account with no rotation key asks for them too (a principal by
    # approval has none), so no rotation-key advice is given.
    test "an account without the agent routes after a fresh login is told its PDS didn't grant them",
         ctx do
      ctx.write_accounts.(nil)

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          withhold_methods: [
            "authManageAgents",
            "enrollKey",
            "deleteAgent",
            "revokeSessions",
            "listAgents"
          ],
          withhold_agent_routes: true
        })
      )

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_routes_not_granted, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert message =~ "wasn't granted"
      refute message =~ "rotation-key"
      refute message =~ "reconnect"
    end

    # Where at_mcp can't tell the account's PDS is the town PDS (another
    # PDS, or its describeServer unreadable now), its sign-in doesn't ask
    # for the agent routes. A call that needs one says that, signing in for
    # nothing and holding nothing off: the PDS refused nothing, and it was
    # `agent_routes_not_granted` before.
    test "an account at_mcp can't tell the town PDS hosts is told the routes weren't asked for, with no sign-in",
         ctx do
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      ctx.write_accounts.(nil)
      on_exit(fn -> Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test") end)

      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          withhold_methods: [
            "authManageAgents",
            "enrollKey",
            "deleteAgent",
            "revokeSessions",
            "listAgents",
            "replaceKey"
          ],
          withhold_agent_routes: true
        })
      )

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      logins = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "oauth.login")) end
      before = logins.()

      # Another PDS than the town's, for a route only a principal hosted
      # there may use (listing, stopping and starting:
      # outside_principal_test.exs).
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")

      for _ <- 1..2 do
        assert {:error, %AtMcp.Effects.Failure{detail: :route_not_called, message: message}} =
                 AtMcp.Effects.spaces(ctx.effects, :replace_key, [
                   "did:plc:newagentxxxxxxxxxxxxxxxx"
                 ])

        assert message =~ "didn't ask for town.delve.agent.replaceKey"
        assert message =~ "its PDS is did:web:pds.test, not the town PDS did:web:town.example"
        assert message =~ "Nothing was sent"
      end

      # Its describeServer unreadable now.
      Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")
      {:ok, _} = AtMcp.AccountConfig.load(AtMcp.AccountConfig.path())
      File.rm(AtMcp.AccountConfig.path())

      {:ok, _} =
        AtMcp.AccountConfig.add(AtMcp.AccountConfig.path(), %{
          "id" => "principal",
          "handle" => "agent.test",
          "did" => did,
          "service" => "http://127.0.0.1:1",
          "key_file" => "/keys/agent.json"
        })

      assert {:error, %AtMcp.Effects.Failure{detail: :agent_routes_not_asked, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert message =~ "describeServer couldn't be read just now"
      assert logins.() == before
      assert AtMcp.Spaces.RouteHold.check(did, "town.delve.agent.listAgents") == :ok
    end

    # An app password its own server won't issue the token to: the account's
    # browser sign-in, which the helper holds, is asked before giving up.
    test "a principal hosted elsewhere whose app password is refused uses its browser sign-in",
         ctx do
      alias AtMcp.Test.FakePDS
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      ctx.write_accounts.(nil)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      {home, home_pds} =
        FakePDS.start(
          answers: %{
            "com.atproto.server.describeServer" => {200, %{did: "did:web:elsewhere.test"}},
            "com.atproto.server.getServiceAuth" =>
              {400, %{error: "InvalidRequest", message: "no"}}
          }
        )

      base = String.replace_suffix(home.service_url, "/xrpc", "")
      :persistent_term.erase({AtMcp.Spaces, :service_did, base})
      {town, town_pds} = FakePDS.start()
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")

      Application.put_env(
        :at_mcp,
        :town_pds_url,
        String.replace_suffix(town.service_url, "/xrpc", "")
      )

      on_exit(fn ->
        Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")
        Application.delete_env(:at_mcp, :town_pds_url)
      end)

      _ = receive_requests_with_auth()
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      sign_out = fn -> AtMcp.Spaces.revoke_agent_sessions(%{home | did: me}, agent) end
      assert {:ok, %{revoked: true}} = sign_out.()

      assert [_] = FakePDS.sent(home_pds, "com.atproto.server.getServiceAuth")

      assert ["DPoP " <> _] =
               for(
                 {:request, _, url, auth, _} <- receive_requests_with_auth(),
                 url =~ "getServiceAuth",
                 do: auth
               )

      assert [%{authorization: "Bearer " <> token}] =
               FakePDS.sent(town_pds, "town.delve.agent.revokeSessions")

      assert %{"iss" => ^me, "aud" => "did:web:town.example#atproto_pds"} =
               AtMcp.Test.ServiceToken.claims(token)

      reached = fn -> length(FakePDS.sent(town_pds, "town.delve.agent.revokeSessions")) end
      refreshes = fn -> Enum.count(calls(ctx.log), &(&1["params"]["refresh"] == true)) end

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_service_auth_refused)
      end)

      # The browser session refused: that one is refreshed, once, and used.
      {:ok, %{"accessToken" => now}} = AtMcp.Spaces.Login.credentials(me)
      Application.put_env(:at_mcp, :spaces_session_test_service_auth_refused, {:session, now})
      before = refreshes.()
      assert {:ok, %{revoked: true}} = sign_out.()
      assert refreshes.() == before + 1
      assert reached.() == 2

      # Refused after the refresh too: final, and never `:auth_refused`,
      # which would have the app password's session refreshed instead.
      Application.put_env(:at_mcp, :spaces_session_test_service_auth_refused, {:session, :any})
      before = refreshes.()

      assert {:error, %AtMcp.Effects.Failure{kind: :refused} = f} = sign_out.()
      assert f.detail == :host_refused_service_auth
      # It has a browser sign-in: adding one is no advice.
      refute f.message =~ "at_mcp-accounts login"
      assert refreshes.() == before + 1
      Application.delete_env(:at_mcp, :spaces_session_test_service_auth_refused)

      # One that can't be read now: unclear, and nothing sent.
      write_fixture(ctx, %{credentials_unknown: true})
      assert {:error, %AtMcp.Effects.Failure{} = f} = sign_out.()
      assert AtMcp.Effects.Failure.unsent?(f)
      assert f.message =~ "couldn't be used just now"
      refute f.message =~ "at_mcp-accounts login"

      # None: its operator can add one.
      write_fixture(ctx, %{credentials_unknown: false, no_session_dids: [me]})

      assert {:error, %AtMcp.Effects.Failure{detail: :host_refused_service_auth} = f} =
               sign_out.()

      assert f.message =~ "at_mcp-accounts login NAME"

      # The account's login key refused: final, about its own server's
      # refusal, and never `:auth_refused`, which is answered as a stop.
      final = fn ->
        assert {:error, %AtMcp.Effects.Failure{kind: :refused} = f} = sign_out.()
        assert f.detail == :host_refused_service_auth
        assert f.message =~ "won't help"
        refute f.message =~ "Trying again is safe"

        assert {:ok, %{structuredContent: %{code: "host_refused_service_auth", retry: "no"}}, _} =
                 AtMcp.MCP.Tools.respond({:error, f}, %{})
      end

      write_fixture(ctx, %{no_session_dids: [], refused_dids: [me]})
      final.()

      # No Spaces helper runs here: the same.
      helper = Process.whereis(AtMcp.Spaces.Helper)
      Process.unregister(AtMcp.Spaces.Helper)

      try do
        assert {:error, :not_started} = AtMcp.Spaces.Helper.available()
        final.()
      after
        Process.register(helper, AtMcp.Spaces.Helper)
      end

      assert reached.() == 2
    end

    # Two calls at once, right after the account became a principal: one
    # fresh login between them, the second waiting for the first and taking
    # its session, never the advice for a session that began too early.
    test "two agent calls at once on a session from before the agent routes share one fresh login",
         ctx do
      ctx.write_accounts.(nil)
      # Signed in without the agent route set, as before this release.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          withhold_methods: [
            "authManageAgents",
            "enrollKey",
            "deleteAgent",
            "revokeSessions",
            "listAgents"
          ]
        })
      )

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, Jason.encode!(%{login_delay_ms: 300}))
      logins = fn -> Enum.count(calls(ctx.log), &(&1["method"] == "oauth.login")) end
      before = logins.()

      results =
        for _ <- 1..2 do
          Task.async(fn -> AtMcp.Effects.spaces(ctx.effects, :get_my_agents, []) end)
        end
        |> Task.await_many(10_000)

      assert [{:ok, _}, {:ok, _}] = results
      assert logins.() == before + 1
    end

    # A fresh login that doesn't complete is safe to retry, and says so;
    # never that the session began before the account was a principal.
    test "a fresh login that fails now is said as safe to retry", ctx do
      ctx.write_accounts.(nil)
      # Signed in without the agent route set, as before this release.
      File.write!(
        ctx.fixture,
        Jason.encode!(%{
          withhold_methods: [
            "authManageAgents",
            "enrollKey",
            "deleteAgent",
            "revokeSessions",
            "listAgents"
          ]
        })
      )

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      File.write!(ctx.fixture, Jason.encode!(%{login_error: "rate_limited"}))

      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :indeterminate,
                detail: :fresh_login_failed,
                message: message
              }} = AtMcp.Effects.spaces(ctx.effects, :get_my_agents, [])

      assert message =~ "trying again is safe"
      refute message =~ "began before"
      refute message =~ "reconnect"
    end

    # An endorsement completes a pair the agent's identity starts: written
    # only for an agent naming this account (agent-of), never for this
    # account or its own principal, and not on a guess when the identity
    # can't be read.
    test "endorse_agent endorses only an agent whose identity names this account", ctx do
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)

      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{
        "did:plc:minexxxxxxxxxxxxxxxxxxxx" => ["did:plc:oauthagentxxxxxxxxxxxxxx"],
        "did:plc:wrenxxxxxxxxxxxxxxxxxxxx" => ["did:plc:someoneelsexxxxxxxxxxxxx"]
      })

      :persistent_term.put(
        {AtMcp.Spaces, :principal_of, "did:plc:oauthagentxxxxxxxxxxxxxx"},
        {:ok, "did:plc:bossxxxxxxxxxxxxxxxxxxxx"}
      )

      on_exit(fn ->
        for k <- [:plc_url, :spaces_session_test_doc_pds, :spaces_session_test_agent_of],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      endorse = &AtMcp.Effects.spaces(ctx.effects, :endorse_agent, [&1])

      written = fn ->
        for {:request, :post, url, _, _} <- receive_all(),
            url =~ "com.atproto.repo.putRecord",
            do: url
      end

      assert {:error, %AtMcp.Effects.Failure{kind: :refused, message: itself}} =
               endorse.("did:plc:oauthagentxxxxxxxxxxxxxx")

      # endorse_agent's own words, not enroll_agent_key's.
      assert itself =~ "An account can't endorse itself as its own agent"
      refute itself =~ "enroll"

      assert {:error, %AtMcp.Effects.Failure{detail: :own_principal, message: own} = refused} =
               endorse.("did:plc:bossxxxxxxxxxxxxxxxxxxxx")

      assert own =~ "own principal"

      # Said as at_mcp's own check before sending, as the other refusals are.
      assert {:ok, %{structuredContent: %{code: "refused_before_sending"}}, :state} =
               AtMcp.MCP.Tools.respond({:error, refused}, :state)

      assert {:error, %AtMcp.Effects.Failure{detail: :not_agent_of, message: other}} =
               endorse.("did:plc:wrenxxxxxxxxxxxxxxxxxxxx")

      assert other =~ "names did:plc:someoneelsexxxxxxxxxxxxx as its principal"

      # The directory says there is no such identity: a refusal, nothing sent.
      assert {:error, %AtMcp.Effects.Failure{detail: :no_such_did, message: none}} =
               endorse.("did:plc:aaaaaaaaaaaaaaaaaaaagone")

      assert none == "No DID did:plc:aaaaaaaaaaaaaaaaaaaagone is registered. Nothing was written."

      # A malformed DID: refused here, nothing looked up or written.
      assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument, message: malformed}} =
               endorse.("did:plc:zz")

      assert malformed =~ "isn't a well-formed DID"

      # It fails, or can't be reached: not a no, and not a write whose outcome
      # is unknown either: nothing was sent, and trying again is safe.
      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :indeterminate,
                detail: :identity_unavailable,
                message: m
              }} =
               endorse.("did:plc:brokenxxxxxxxxxxxxxxxxxx")

      assert m =~ "trying again is safe"

      Application.put_env(:at_mcp, :plc_url, "http://127.0.0.1:1")

      assert {:error, %AtMcp.Effects.Failure{kind: :indeterminate, detail: :identity_unavailable}} =
               endorse.("did:plc:minexxxxxxxxxxxxxxxxxxxx")

      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")

      assert written.() == []

      assert {:ok, %{agent: "did:plc:minexxxxxxxxxxxxxxxxxxxx"}} =
               endorse.("did:plc:minexxxxxxxxxxxxxxxxxxxx")

      assert [_] = written.()
    end

    # The PDS may let a waiting agent in on the endorsement alone (one agent
    # check), so the key code is compared before one is written: whatever
    # doesn't pass writes nothing, and the join still waits.
    test "endorse_agent writes no endorsement for a waiting agent before its key code is checked",
         ctx do
      ctx.write_accounts.(nil)
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})
      # As the PDS does with one agent check on: any endorsement lets it in.
      Application.put_env(:at_mcp, :spaces_session_test_join_status_after_put, "active")

      on_exit(fn ->
        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_join_status,
              :spaces_session_test_join_status_after_put,
              :spaces_session_test_own_endorsement
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      key = "did:key:zJoinKey"
      code = AtMcp.Pairing.join_code(agent, key)
      waiting = %{status: "pendingApproval", origin: "signup"}

      refused = fn join, args ->
        Application.put_env(:at_mcp, :spaces_session_test_join_status, join)
        receive_all()

        assert {:error, %AtMcp.Effects.Failure{} = f} =
                 AtMcp.Effects.spaces(ctx.effects, :endorse_agent, args)

        seen = receive_all()
        refute Enum.any?(seen, &match?({:request, :post, _, _, _}, &1))
        refute Enum.any?(seen, &match?({:agent_route, :accept, _}, &1))
        assert Application.get_env(:at_mcp, :spaces_session_test_join_status) == join
        assert f.message =~ ~r/nothing was written|This call wrote nothing/
        {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
        # The right code has to come from the operator: never said.
        shown = inspect({f, said}, limit: :infinity, printable_limit: :infinity)
        refute shown =~ code
        refute shown =~ String.replace(code, "-", "")
        refute shown =~ key
        {f, said.structuredContent.code}
      end

      with_key = Map.put(waiting, :loginKey, key)

      assert {%{kind: :refused, detail: :key_code_mismatch, message: m}, "key_code_mismatch"} =
               refused.(with_key, [agent, "AAAA-BBBB"])

      # One written earlier may be there: never said that there is none.
      refute m =~ "Not endorsed"
      assert m =~ "couldn't be read now" and m =~ "withdraw_endorsement"

      # One that is there is said to be; none is not hinted at.
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"

      for args <- [[agent, "AAAA-BBBB"], [agent]] do
        write_fixture(ctx, %{verify: %{me => %{found: true, record: %{agent: agent}}}})
        {%{message: m}, _} = refused.(with_key, args)
        assert m =~ "has endorsed #{agent} already" and m =~ "withdraw_endorsement takes it back"

        write_fixture(ctx, %{verify: %{me => %{found: false}}})
        {%{message: m}, _} = refused.(with_key, args)
        refute m =~ "endorsed" or m =~ "withdraw_endorsement"

        # A record that is there but doesn't prove itself, or can't be read,
        # is never passed over in silence.
        for there <- ["bafyunproven", :down] do
          Application.put_env(:at_mcp, :spaces_session_test_own_endorsement, there)
          {%{message: m}, _} = refused.(with_key, args)
          assert m =~ "Whether this account endorsed it earlier couldn't be read now"
          assert m =~ "withdraw_endorsement takes it back"
        end

        Application.delete_env(:at_mcp, :spaces_session_test_own_endorsement)
      end

      write_fixture(ctx, %{verify: %{me => nil}})

      # The code of the key alone, or for another agent, isn't this join's.
      for other <- [
            AtMcp.Pairing.fingerprint(key),
            AtMcp.Pairing.join_code("did:plc:wrenxxxxxxxxxxxxxxxxxxxx", key)
          ],
          do: assert({%{detail: :key_code_mismatch}, _} = refused.(with_key, [agent, other]))

      assert {%{kind: :refused, detail: :key_code_required, message: m}, "key_code_required"} =
               refused.(with_key, [agent])

      assert m =~ "waits for its key code"
      refute m =~ "Not endorsed"
      assert m =~ "couldn't be read now" and m =~ "withdraw_endorsement"

      # Its key isn't shown, or isn't one; the join can't be read; a status
      # not known here: it can't be checked, so it may be tried again.
      for join <- [
            waiting,
            Map.put(waiting, :loginKey, "zJoinKey"),
            %{status: "pendingApproval"},
            :down,
            {429, "RateLimitExceeded"},
            %{},
            %{status: "waiting"}
          ],
          args <- [[agent, code], [agent]] do
        assert {%{kind: :indeterminate, detail: :join_unavailable, message: m}, _} =
                 refused.(join, args)

        assert m =~ "trying again is safe"
      end

      # The town's PDS answers this with no sign-in: a refusal from it is
      # never taken for no join, and asking again won't change it.
      for error <- [{401, "AuthMissing"}, {501, "MethodNotImplemented"}, {404, "NotFound"}],
          args <- [[agent, code], [agent, "AAAA-BBBB"], [agent]] do
        assert {%{kind: :refused, detail: :join_not_answered}, "join_not_answered"} =
                 refused.(error, args)
      end

      # An existing account's join, or a relayed one, with no key: it never
      # has a code.
      for origin <- ["existing", "relayed"], args <- [[agent, code], [agent]] do
        assert {%{kind: :refused, detail: :join_has_no_key}, "join_has_no_key"} =
                 refused.(%{waiting | origin: origin}, args)
      end

      # One that brings a key is checked as a new agent's is.
      assert {%{detail: :key_code_mismatch}, _} =
               refused.(%{with_key | origin: "existing"}, [agent, "AAAA-BBBB"])

      # No join waits here, so a code can't be compared: refused, not
      # ignored, unless this account's endorsement is proved to be there.
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"

      for join <- [nil, "active", "lapsed", "accepted"] do
        write_fixture(ctx, %{verify: %{me => %{found: false}}})

        assert {%{kind: :refused, detail: :key_code_not_checked, message: m},
                "key_code_not_checked"} = refused.(join, [agent, code])

        assert m =~ "without key_code endorses the account with no check"
        assert m =~ if(join == "lapsed", do: "has lapsed", else: "no join from it is waiting")

        # Not read, or not proved: not taken for one.
        for unread <- [nil, "ProofInvalid", "KeyUnreadable"] do
          write_fixture(ctx, %{verify: %{me => unread}})

          assert {%{kind: :indeterminate, detail: :endorsement_unavailable}, _} =
                   refused.(join, [agent, code])
        end
      end
    end

    # A principal hosted outside the town: its PDS doesn't have
    # getJoinStatus, and the reference PDS answers 401 to a method it doesn't
    # have. It can hold no join, so its endorsement is written; a key code
    # can't be checked from there, and is never ignored.
    test "endorse_agent from an account hosted outside the town endorses, and checks no code",
         ctx do
      ctx.write_accounts.(nil)
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})

      on_exit(fn ->
        Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test")

        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_join_status,
              :spaces_session_test_describe_fails,
              :spaces_session_test_town_delve
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")
      Application.delete_env(:at_mcp, :spaces_session_test_town_delve)
      right = AtMcp.Pairing.join_code(agent, "did:key:zJoinKey")

      # The answer, its error code and retry, and what was written.
      endorse = fn args ->
        receive_all()
        result = AtMcp.Effects.spaces(ctx.effects, :endorse_agent, args)
        writes = for {:request, :post, url, _, _} <- receive_all(), do: url
        {result, writes}
      end

      said = fn failure ->
        {:ok, answer, _} = AtMcp.MCP.Tools.respond({:error, failure}, %{})
        answer.structuredContent
      end

      for error <- [{401, "AuthMissing"}, {501, "MethodNotImplemented"}, {404, "NotFound"}] do
        Application.put_env(:at_mcp, :spaces_session_test_join_status, error)
        write_fixture(ctx, %{verify: %{me => %{found: false}}})

        assert {{:ok, %{join: "unknown", next: next}}, [put]} = endorse.([agent])
        assert put =~ "putRecord"
        assert next =~ "Endorsed."

        assert next =~
                 "this endorsement doesn't let it in while this account is hosted elsewhere"

        # The right code or a wrong one: neither can be told from here.
        for code <- [right, "AAAA-BBBB"] do
          assert {{:error, %{kind: :refused, detail: :key_code_not_checked} = f}, []} =
                   endorse.([agent, code])

          assert f.message =~ "can't be checked from this account"

          assert f.message =~
                   "doesn't let in a new agent waiting on Delvetown while this account is hosted elsewhere"

          refute f.message =~ "no join"
          assert %{code: "key_code_not_checked", retry: "no"} = said.(f)
        end

        # Endorsed already: a retry with a code still works, and says so.
        write_fixture(ctx, %{verify: %{me => %{found: true, record: %{agent: agent}}}})
        assert {{:ok, %{join: "unknown", next: next}}, [_]} = endorse.([agent, right])
        assert next =~ "The key code you gave wasn't checked"
      end

      # A server that is down isn't one without the method.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, :down)

      assert {{:error, %{kind: :indeterminate, detail: :join_unavailable}}, []} =
               endorse.([agent])

      # Nor is a 401 taken for one where the server can't be told apart now,
      # or is a town one under another DID.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, {401, "AuthMissing"})
      Application.put_env(:at_mcp, :spaces_session_test_describe_fails, true)

      assert {{:error, %{kind: :indeterminate, detail: :join_unavailable}}, []} =
               endorse.([agent])

      Application.delete_env(:at_mcp, :spaces_session_test_describe_fails)

      Application.put_env(:at_mcp, :spaces_session_test_town_delve, %{agentModel: true})

      for args <- [[agent], [agent, right], [agent, "AAAA-BBBB"]] do
        assert {{:error, %{kind: :refused, detail: :join_not_answered} = f}, []} = endorse.(args)
        assert %{code: "join_not_answered", retry: "no"} = said.(f)
      end
    end

    # The endorsement is written, then acceptRequest can't be signed for (an
    # account with no login key): said with a code of its own, never as
    # refused before sending.
    test "endorse_agent: endorsed, but not let in for want of a login key, isn't said as nothing sent",
         ctx do
      ctx.write_accounts.(nil)
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")

      on_exit(fn ->
        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_join_status
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      session = %ProtoRune.Atproto.Session{
        did: me,
        handle: "agent.test",
        access_jwt: "app-password-jwt",
        refresh_jwt: "unused",
        service_url: ctx.fake_service <> "/xrpc"
      }

      write_fixture(ctx, %{no_session_dids: [me]})
      code = AtMcp.Pairing.join_code(agent, "did:key:zJoinKey")
      receive_all()

      assert {:error, %AtMcp.Effects.Failure{detail: :endorsed_not_let_in} = f} =
               AtMcp.Spaces.endorse_agent(session, agent, code)

      assert f.message =~ "Endorsed, but not let in" and f.message =~ "login key"
      # Kept, so its PDS may let it in with nothing more asked: said.
      assert f.message =~ "Your endorsement is kept, and the agent's PDS may still let it in"
      assert f.message =~ "withdraw_endorsement takes it back"
      {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
      assert said.structuredContent.code == "endorsed_not_let_in"
      text = hd(said.content).text
      refute text =~ "before sending"
      assert text =~ "This account can't accept the join from here"
      assert text =~ "in the Delvetown app, with a Town invite to spend"
      refute_received {:agent_route, :accept, _}

      # Its own PDS refusing the login key, after the endorsement was
      # written: the same, not a stop's answer, which says that nothing was
      # applied. A stopped account's refusal comes with a status, an unknown
      # key's without one.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")

      for {fixture, words} <- [
            {%{stopped_dids: [me], refused_dids: []},
             "stopped by its principal. Your endorsement is kept"},
            {%{stopped_dids: [], refused_dids: [me]}, "(invalid_token). Your endorsement is kept"}
          ] do
        write_fixture(ctx, Map.put(fixture, :no_session_dids, []))

        assert {:error, %AtMcp.Effects.Failure{} = f} =
                 AtMcp.Spaces.endorse_agent(session, agent, code)

        assert %{kind: :refused, detail: :endorsed_not_let_in} = f
        assert f.message =~ words
        {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, f}, %{})
        assert said.structuredContent.code == "endorsed_not_let_in"
        refute hd(said.content).text =~ "Nothing was applied"
        refute_received {:agent_route, :accept, _}
      end
    end

    # A retry after the agent was let in, with the code: this account's
    # endorsement is there, so it succeeds, and says the code wasn't checked.
    # Without a code nothing changes.
    test "endorse_agent with no join waiting: a code passes only over an endorsement already there",
         ctx do
      ctx.write_accounts.(nil)
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})

      on_exit(fn ->
        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_join_status
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      endorse = &AtMcp.Effects.spaces(ctx.effects, :endorse_agent, &1)

      for {join, said} <- [{nil, "none"}, {"active", "none"}, {"lapsed", "lapsed"}] do
        Application.put_env(:at_mcp, :spaces_session_test_join_status, join)

        write_fixture(ctx, %{verify: %{me => %{found: true, record: %{agent: agent}}}})
        assert {:ok, %{join: ^said, next: next}} = endorse.([agent, "AAAA-BBBB"])
        assert next =~ "wasn't checked"

        write_fixture(ctx, %{verify: %{me => %{found: false}}})
        receive_all()
        assert {:ok, %{join: ^said} = plain} = endorse.([agent])
        refute (plain[:next] || "") =~ "wasn't checked"

        assert Enum.any?(
                 receive_all(),
                 &(match?({:request, :post, _, _, _}, &1) and elem(&1, 2) =~ "putRecord")
               )
      end
    end

    # On the town PDS a new agent's join waits (pendingApproval) until its
    # principal accepts it with the key code of the login key the join
    # brings: endorse_agent endorses, then accepts it on a one-off sign-in
    # with the account's key (acceptRequest is in no session's scope).
    test "endorse_agent lets a waiting agent in with its key code",
         ctx do
      ctx.write_accounts.(nil)
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :accept_sleep, fn _ -> :ok end)

      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{
        agent => []
      })

      Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")

      on_exit(fn ->
        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_join_status,
              :spaces_session_test_accept,
              :accept_sleep
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      count = fn m -> Enum.count(calls(ctx.log), &(&1["method"] == m)) end
      endorse = &AtMcp.Effects.spaces(ctx.effects, :endorse_agent, &1)

      code = AtMcp.Pairing.join_code(agent, "did:key:zJoinKey")
      typed = code |> String.downcase() |> String.replace("-", " ")

      # A malformed code: refused before anything is read or written.
      assert {:error, %AtMcp.Effects.Failure{detail: :invalid_argument}} =
               endorse.([agent, "12-34"])

      # With the code, as typed: accepted with the code normalized, on a
      # one-off sign-in asking for acceptRequest by name, ended after.
      assert {:ok, r} = endorse.([agent, typed])
      assert r.join == "accepted"
      assert r.next =~ "--resume"

      assert_received {:agent_route, :accept, %{"agent" => ^agent, "fingerprint" => ^code} = body}

      assert map_size(body) == 2
      assert [once] = Enum.filter(calls(ctx.log), &(&1["method"] == "oauth.loginOnce"))
      aud = URI.encode_www_form("did:web:pds.test#atproto_pds")
      assert once["params"]["scope"] =~ "rpc:town.delve.agent.acceptRequest?aud=#{aud}"
      assert count.("oauth.endOnce") == 1

      # The PDS's named refusals, with their codes; the endorsement kept.
      for {error, named} <- [
            {"RequestLapsed", :request_lapsed},
            {"RequestNotFound", :request_not_found},
            {"FingerprintRequired", :key_code_required},
            {"AgentDeclined", :agent_declined}
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_accept, [{400, error}])
        receive_all()

        assert {:error, %AtMcp.Effects.Failure{kind: :refused, detail: ^named, message: m}} =
                 endorse.([agent, code])

        assert m =~ "Endorsed, but not let in"

        refute Enum.any?(
                 receive_all(),
                 &(match?({:request, :post, _, _, _}, &1) and
                     String.contains?(elem(&1, 2), "deleteRecord"))
               )
      end

      # Busy, then let in: asked again.
      Application.put_env(:at_mcp, :spaces_session_test_accept, [
        {400, "AcceptInProgress"},
        %{status: "accepted"}
      ])

      assert {:ok, %{join: "accepted"}} = endorse.([agent, code])

      # Let in already, and asked again: nothing accepted, the code unused.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "active")
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      write_fixture(ctx, %{verify: %{me => %{found: true, record: %{agent: agent}}}})
      receive_all()
      assert {:ok, %{join: "none"}} = endorse.([agent, code])
      refute_received {:agent_route, :accept, _}

      # No Town invite left: acceptRequest's NoInviteAvailable is the
      # blocked join (#601), an answer, not an error; the endorsement stays,
      # and the status is read with no session.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")
      Application.put_env(:at_mcp, :spaces_session_test_accept, [{400, "NoInviteAvailable"}])
      receive_all()

      assert {:ok, %{join: "blocked", blocked: "noInviteAvailable", next: next}} =
               endorse.([agent, code])

      assert next =~ "you have no Town invite left"
      assert next =~ "Your endorsement is kept"

      refute Enum.any?(receive_all(), &match?({:join_status_read, _, [_ | _]}, &1))
      Application.put_env(:at_mcp, :spaces_session_test_accept, [%{status: "accepted"}])
    end

    # A sign-in refused after the endorsement is written repeats nothing:
    # the repeat put back an endorsement withdrawn in between, and took its
    # own for an earlier one (security review of 0.6.10). Refused before it
    # is written, it is checked again first, the key code included.
    test "endorse_agent writes one endorsement, whatever its sign-in does, and never on an old check",
         ctx do
      ctx.write_accounts.(nil)
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})

      on_exit(fn ->
        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_join_status,
              :spaces_session_test_join_status_after_put,
              :spaces_session_test_accept,
              :spaces_session_test_before_put,
              :spaces_session_test_refuse
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      code = AtMcp.Pairing.join_code(agent, "did:key:zJoinKey")

      waits = fn ->
        Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")
      end

      endorse = fn given ->
        receive_all()
        result = AtMcp.Effects.spaces(ctx.effects, :endorse_agent, [agent, given])
        got = receive_all()

        {result,
         %{
           puts:
             Enum.count(
               got,
               &(match?({:request, :post, _, _, _}, &1) and elem(&1, 2) =~ "putRecord")
             ),
           accepts: Enum.count(got, &match?({:agent_route, :accept, _}, &1))
         }}
      end

      # 1. A 401 and then FingerprintMismatch, had it been asked again; and
      # 2. a 401 with the endorsement withdrawn in between. The record is
      # there once written, as the repeat would have read it.
      for {second, there_after?} <- [
            {{400, "FingerprintMismatch"}, true},
            {%{status: "accepted"}, false}
          ] do
        waits.()
        write_fixture(ctx, %{verify: %{me => %{found: false}}})
        Application.put_env(:at_mcp, :spaces_session_test_accept, [{401, "InvalidToken"}, second])

        Application.put_env(:at_mcp, :spaces_session_test_before_put, fn _ ->
          if there_after?,
            do: write_fixture(ctx, %{verify: %{me => %{found: true, record: %{agent: agent}}}})
        end)

        assert {{:error, %AtMcp.Effects.Failure{kind: :refused} = f}, %{puts: 1, accepts: 1}} =
                 endorse.(code)

        assert f.detail == :accept_not_done
        assert f.message =~ "Endorsed, but not let in yet"
        assert f.message =~ "refused this account's sign-in"
        assert f.message =~ "Your endorsement was written"
        assert f.message =~ "withdraw_endorsement takes it back"
        assert f.message =~ "Unless it has been withdrawn since, endorse_agent again"
        refute f.message =~ "couldn't be read"
        refute f.message =~ code

        # Repeating it would write back an endorsement withdrawn since, so
        # the whole answer never simply says to try again.
        answer =
          inspect(AtMcp.MCP.Tools.respond({:error, f}, :state),
            limit: :infinity,
            printable_limit: :infinity
          )

        assert answer =~ "only if the person still wants to endorse this agent"
        assert answer =~ "check_first"
        refute answer =~ "then try again"
      end

      # 3. The write itself refused, and the join's key replaced meanwhile:
      # the code is compared again, and nothing is written, though this PDS
      # lets the agent in on the endorsement alone.
      Application.put_env(:at_mcp, :spaces_session_test_accept, [%{status: "accepted"}])
      write_fixture(ctx, %{verify: %{me => %{found: false}}})

      refused_once = fn meanwhile ->
        waits.()
        Application.delete_env(:at_mcp, :spaces_session_test_refuse)

        Application.put_env(:at_mcp, :spaces_session_test_before_put, fn token ->
          if is_nil(Application.get_env(:at_mcp, :spaces_session_test_refuse)) do
            Application.put_env(:at_mcp, :spaces_session_test_refuse, token)
            meanwhile.()
          end
        end)
      end

      refused_once.(fn ->
        Application.put_env(:at_mcp, :spaces_session_test_join_status, %{
          status: "pendingApproval",
          origin: "existing",
          loginKey: "did:key:zOtherKey"
        })

        Application.put_env(:at_mcp, :spaces_session_test_join_status_after_put, "active")
      end)

      assert {{:error, %AtMcp.Effects.Failure{detail: :key_code_mismatch} = f},
              %{puts: 1, accepts: 0}} = endorse.(code)

      refute f.message =~ "Endorsed"
      refute f.message =~ code

      # 4. No code, and no join waiting at the check; one waits by the repeat.
      refused_once.(fn ->
        Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")
      end)

      Application.put_env(:at_mcp, :spaces_session_test_join_status, "active")

      assert {{:error, %AtMcp.Effects.Failure{detail: :key_code_required}},
              %{puts: 1, accepts: 0}} = endorse.(nil)

      # Nothing changed meanwhile: at_mcp signs in again, and it goes through.
      Application.delete_env(:at_mcp, :spaces_session_test_join_status_after_put)
      refused_once.(fn -> :ok end)
      assert {{:ok, %{join: "accepted"}}, %{puts: 2, accepts: 1}} = endorse.(code)
    end

    # The code matched before the write, and the PDS says it doesn't: the
    # join's key changed in between. The endorsement this call wrote is
    # deleted again, and one that was there before is never taken down.
    test "endorse_agent withdraws its own endorsement when the PDS refuses a code that matched",
         ctx do
      ctx.write_accounts.(nil)
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")
      Application.put_env(:at_mcp, :spaces_session_test_accept, [{400, "FingerprintMismatch"}])

      on_exit(fn ->
        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_join_status,
              :spaces_session_test_accept
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      code = AtMcp.Pairing.join_code(agent, "did:key:zJoinKey")
      mismatch = fn -> AtMcp.Effects.spaces(ctx.effects, :endorse_agent, [agent, code]) end

      deleted? = fn ->
        Enum.any?(receive_all(), fn
          {:request, :post, url, _, _} -> url =~ "com.atproto.repo.deleteRecord"
          _ -> false
        end)
      end

      # Read as missing before the write: this call's, deleted again.
      write_fixture(ctx, %{verify: %{me => %{found: false}}})
      receive_all()

      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: :key_code_mismatch, message: m}} =
               mismatch.()

      assert m =~ "isn't the code of the key"
      assert m =~ "deleted again"

      # Only as this call wrote it: swapRecord is the CID its write answered.
      assert_received {:record_deleted,
                       %{"collection" => "link.ident.endorsement", "swapRecord" => "bafyprofile"}}

      # There before: never taken down.
      write_fixture(ctx, %{verify: %{me => %{found: true, record: %{agent: agent}}}})
      receive_all()

      assert {:error, %AtMcp.Effects.Failure{detail: :key_code_mismatch, message: m}} =
               mismatch.()

      refute m =~ "deleted again"
      refute deleted?.()

      # The read before the write failed (no answer, a proof that doesn't
      # hold): it may hide one that was there, so it is kept, and said so.
      for verify <- [nil, "ProofInvalid", "KeyUnreadable"] do
        write_fixture(ctx, %{verify: %{me => verify}})
        receive_all()

        assert {:error, %AtMcp.Effects.Failure{detail: :key_code_mismatch, message: m}} =
                 mismatch.()

        assert m =~ "Your endorsement is kept" and m =~ "isn't taken down"
        refute deleted?.()
      end
    end

    # withdraw_endorsement (at_mcp#477): this account's own endorsement,
    # deleted only as it was read (swapRecord); ending a live pair takes
    # confirm, after an answer that says what it means; and its last
    # principal leaving says the agent has none.
    test "withdraw_endorsement takes back this account's endorsement, and says what ending the pair means",
         ctx do
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      other = "did:plc:otherprincipalxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => [me]})

      :persistent_term.put(
        {AtMcp.Spaces, :principal_of, me},
        {:ok, "did:plc:bossxxxxxxxxxxxxxxxxxxxx"}
      )

      on_exit(fn ->
        :persistent_term.erase({AtMcp.Spaces, :principal_of, me})

        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_own_endorsement,
              :spaces_session_test_agent_of_at_delete,
              :spaces_session_test_delete_swap_fails
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      withdraw = &AtMcp.Effects.spaces(ctx.effects, :withdraw_endorsement, &1)
      receive_all()

      # This account itself, and its own principal: refused, nothing read.
      assert {:error, %AtMcp.Effects.Failure{detail: :not_an_agent, message: itself}} =
               withdraw.([me, true])

      assert itself =~ "no endorsement of itself to withdraw"

      assert {:error, %AtMcp.Effects.Failure{detail: :own_principal}} =
               withdraw.(["did:plc:bossxxxxxxxxxxxxxxxxxxxx", true])

      # None there: nothing to withdraw, nothing deleted.
      assert {:ok, %{withdrawn: false, next: "Nothing to withdraw" <> _}} =
               withdraw.([agent, true])

      refute_received {:record_deleted, _}

      # Its last principal, without confirm: refused, saying what it means.
      Application.put_env(:at_mcp, :spaces_session_test_own_endorsement, "bafyendorsed")

      assert {:error, %AtMcp.Effects.Failure{detail: :confirm_needed, message: m}} =
               withdraw.([agent, false])

      assert m =~ "last principal" and m =~ "once this account can't stop it any more, nobody can"

      assert m =~
               "can usually still stop #{agent} and end its sessions for up to an hour afterwards"

      refute m =~ "no longer counts"
      assert m =~ "confirm: true"
      refute_received {:record_deleted, _}

      # With confirm: deleted as it was read, and said plainly.
      assert {:ok, r} = withdraw.([agent, true])
      assert r.withdrawn == true and r.pair_ended == true and r.other_principals == []
      # The agent's server still takes a stop from it for a while: never said
      # as over, nor the hour as certain, and with what prevents it.
      refute r.next =~ "no longer counts"
      assert r.next =~ "the pair with #{agent} has ended"
      assert r.next =~ "can usually still stop #{agent} and end its sessions for up to an hour"
      assert r.next =~ "in rare cases longer"
      assert r.next =~ "(withdraw_principal_name with principal) before it is stopped"
      assert r.next =~ "nobody can approve a new key for it now"

      assert_received {:record_deleted,
                       %{
                         "repo" => ^me,
                         "collection" => "link.ident.endorsement",
                         "rkey" => ^agent,
                         "swapRecord" => "bafyendorsed"
                       }}

      # Another principal with a live pair stays: said so.
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => [me, other]})
      write_fixture(ctx, %{verify: %{other => %{found: true, record: %{agent: agent}}}})

      assert {:error, %AtMcp.Effects.Failure{detail: :confirm_needed, message: m}} =
               withdraw.([agent, false])

      assert m =~ "Its other principals stay (#{other})"
      assert {:ok, %{other_principals: [^other], next: next}} = withdraw.([agent, true])
      assert next =~ "Its other principals stay"
      assert next =~ "can usually still stop #{agent}" and next =~ "in rare cases longer"
      # An endorsement alone doesn't bring a principal who left back.
      assert next =~ "have it name this account again (name_principal), then endorse it"

      # An identity that doesn't name this account: no pair ends, no confirm.
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})
      assert {:ok, %{pair_ended: false, next: next}} = withdraw.([agent, false])
      assert next =~ "no pair ended"

      refute next =~ "still waits"

      # One whose join waits isn't turned away by it: said so.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")
      assert {:ok, %{withdrawn: true, next: next}} = withdraw.([agent, false])
      # Maybe for another account, and maybe with no key: not said as more.
      assert next =~ "It is still waiting to join. If it waits for you,"
      assert next =~ "right key_code still lets it in"
      assert next =~ "a join with no login key is decided on your Agents page"

      # Let in between the check and the withdrawal: said, and what to do.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "active")
      Application.put_env(:at_mcp, :spaces_session_test_agent_of_at_delete, %{agent => [me]})
      assert {:ok, %{withdrawn: true, next: next}} = withdraw.([agent, false])
      assert next =~ "its PDS let it in meanwhile" and next =~ "it can act"
      refute next =~ "you can't stop it"
      assert next =~ "call stop_agent now: this account can usually still stop it"
      assert next =~ "If that stop is refused, call endorse_agent again, then stop_agent"
      # That endorsement may not count at once: said, with who can still act.
      assert next =~
               "If that is refused too, your endorsement doesn't count until the agent names"

      assert next =~ "Grove can still take the agent down"

      # Active, and naming nobody: it wasn't let in on this account's word.
      Application.put_env(:at_mcp, :spaces_session_test_agent_of_at_delete, %{agent => []})
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})
      assert {:ok, %{withdrawn: true, next: next}} = withdraw.([agent, false])
      refute next =~ "let it in"
      Application.delete_env(:at_mcp, :spaces_session_test_agent_of_at_delete)
      Application.delete_env(:at_mcp, :spaces_session_test_join_status)

      # Changed since it was read: not deleted, and said so.
      Application.put_env(:at_mcp, :spaces_session_test_delete_swap_fails, true)

      assert {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :endorsement_changed}} =
               withdraw.([agent, false])

      Application.delete_env(:at_mcp, :spaces_session_test_delete_swap_fails)

      # Its own endorsement can't be read now: retryable, nothing deleted.
      Application.put_env(:at_mcp, :spaces_session_test_own_endorsement, :down)
      receive_all()

      assert {:error, %AtMcp.Effects.Failure{kind: :indeterminate, message: m}} =
               withdraw.([agent, true])

      assert m =~ "Nothing was withdrawn"
      refute_received {:record_deleted, _}

      # delete_record still refuses the collection, now naming both tools.
      assert {:error,
              {:own_collection, "link.ident.endorsement",
               ["endorse_agent", "withdraw_endorsement"]}} =
               AtMcp.Effects.delete_record(ctx.effects, "link.ident.endorsement", agent)
    end

    # at_mcp#595: a join waiting before the endorsement and active after it
    # was let in on the PDS's read of it: said as accepted, not as none.
    test "endorse_agent says a join the PDS completed on its endorsement was let in", ctx do
      ctx.write_accounts.(nil)
      agent = "did:plc:minexxxxxxxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)
      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{agent => []})

      on_exit(fn ->
        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_join_status
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      # Waiting at the check, active once the endorsement is written: the
      # status the stand-in PDS gives changes when the endorsement is put.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "pendingApproval")
      Application.put_env(:at_mcp, :spaces_session_test_join_status_after_put, "active")

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_join_status_after_put)
      end)

      code = AtMcp.Pairing.join_code(agent, "did:key:zJoinKey")
      assert {:ok, r} = AtMcp.Effects.spaces(ctx.effects, :endorse_agent, [agent, code])
      assert r.join == "accepted"
      assert r.next =~ "let it in on your endorsement"
      refute_received {:agent_route, :accept, _}

      # Active before and after: no join waited.
      Application.put_env(:at_mcp, :spaces_session_test_join_status, "active")
      assert {:ok, %{join: "none"}} = AtMcp.Effects.spaces(ctx.effects, :endorse_agent, [agent])
    end

    test "deletes an agent only with confirm, never this account itself, and retires its key",
         ctx do
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      key = AtMcp.Spaces.key_path("did:plc:someagentxxxxxxxxxxxxxxx")
      File.write!(key, "{}")

      assert {:error, %AtMcp.Effects.Failure{kind: :refused}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [
                 "did:plc:someagentxxxxxxxxxxxxxxx",
                 false
               ])

      assert {:error, %AtMcp.Effects.Failure{detail: :not_an_agent, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [
                 "did:plc:oauthagentxxxxxxxxxxxxxx",
                 true
               ])

      # Its own refusal, not enroll_agent_key's.
      assert message =~ "delete_agent acts on one of this account's agents"
      refute message =~ "enroll"

      refute_received {:agent_route, :delete, _}

      # Not among this account's agents, its groups can't be read as it:
      # not deleted, whatever make_principal_admin says.
      for make <- [nil, false] do
        assert {:error, %AtMcp.Effects.Failure{detail: :not_own_agent}} =
                 AtMcp.Effects.spaces(ctx.effects, :delete_agent, [
                   "did:plc:someagentxxxxxxxxxxxxxxx",
                   true,
                   make
                 ])
      end

      refute_received {:agent_route, :delete, _}
      assert File.exists?(key)

      # A direct agent whose groups are read, and that is no group's only
      # admin: deleted, and its key retired.
      start_group_host(:delete_agent_host)
      key = AtMcp.Spaces.key_path("did:plc:newagentxxxxxxxxxxxxxxxx")
      File.write!(key, "{}")

      assert {:ok, %{deleted: true, last_admin: %{checked: true, groups: []}}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [
                 "did:plc:newagentxxxxxxxxxxxxxxxx",
                 true
               ])

      assert_received {:agent_route, :delete, %{"did" => "did:plc:newagentxxxxxxxxxxxxxxxx"}}
      refute File.exists?(key)

      # The agent's groups were read with a fresh session (refreshed, or
      # signed in again with its key), never a kept one whose token its
      # stop, revoke or new key may have ended at the PDS.
      assert Enum.any?(
               calls(ctx.log),
               &(&1["method"] == "oauth.credentials" and
                   &1["params"]["did"] == "did:plc:newagentxxxxxxxxxxxxxxxx" and
                   &1["params"]["refresh"] == true)
             )

      # The PDS's deleteAgent leaves this account's endorsement: deleted in
      # the same call, so no reader keeps confirming a deleted agent.
      deleted =
        for {:request, :post, url, _, _} <- receive_all(),
            url =~ "com.atproto.repo.deleteRecord",
            do: url

      assert deleted != []
    end

    # A stopped agent (its key refused) can't sign in, so its groups can't be
    # read as it: the PDS's own check decides. deleteAgent refuses an agent
    # that is a group's only admin (SoleGroupAdmin), said in words; one that
    # isn't is deleted.
    test "a stopped agent: deleted when the PDS allows it; the PDS's sole-admin refusal said honestly",
         ctx do
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      key = AtMcp.Spaces.key_path(agent)
      File.write!(key, "{}")
      File.write!(ctx.fixture, Jason.encode!(%{refused_dids: [agent]}))
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_sole_admin) end)

      Application.put_env(:at_mcp, :spaces_session_test_sole_admin, true)

      assert {:error, %AtMcp.Effects.Failure{detail: :sole_group_admin, message: message} = sole} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      # The PDS answered: said as its answer, never "before sending".
      {:ok, said, _} = AtMcp.MCP.Tools.respond({:error, sole}, %{})
      assert said.structuredContent.code == "sole_group_admin"
      refute hd(said.content).text =~ "before sending"

      assert_received {:agent_route, :delete, %{"did" => ^agent}}
      assert message =~ "only admin of a group"
      assert message =~ "Book Club"
      assert message =~ "add_group_admin"
      assert message =~ "if the agent is stopped, start_agent it first"
      assert File.exists?(key)

      Application.delete_env(:at_mcp, :spaces_session_test_sole_admin)

      assert {:ok, %{deleted: true, last_admin: %{checked: false, checked_by: "pds"}} = deleted} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      # Said as what happened: the PDS's check decided. Never advice to read
      # the groups as an agent that no longer exists.
      text = AtMcp.Reading.written("delete_agent", Jason.decode!(Jason.encode!(deleted)))
      assert text =~ "the PDS's own check decided: it wasn't the only admin of any group"
      assert text =~ "couldn't sign in as it here"
      refute text =~ "get_membership"

      assert_received {:agent_route, :delete, %{"did" => ^agent}}
      refute File.exists?(key)

      # An agent made from a setup link: its key is on its own installation,
      # not this one. The PDS's check decides the same way: (b) its group's
      # only admin is refused in words; (a') one that isn't is deleted.
      File.write!(ctx.fixture, Jason.encode!(%{}))
      refute File.exists?(key)
      Application.put_env(:at_mcp, :spaces_session_test_sole_admin, true)

      assert {:error, %AtMcp.Effects.Failure{detail: :sole_group_admin, message: linked}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      assert linked =~ "only admin of a group"
      assert_received {:agent_route, :delete, %{"did" => ^agent}}

      Application.delete_env(:at_mcp, :spaces_session_test_sole_admin)

      assert {:ok, %{deleted: true, last_admin: %{checked_by: "pds"}} = linked_deleted} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true])

      # Said true for a key that isn't here: not "no longer signs in".
      linked_text =
        AtMcp.Reading.written("delete_agent", Jason.decode!(Jason.encode!(linked_deleted)))

      assert linked_text =~ "couldn't sign in as it here"
      refute linked_text =~ "no longer signs in"
    end

    test "get_principals doesn't confirm an agent whose account is gone", ctx do
      ctx.write_accounts.(@rotation)
      Application.put_env(:at_mcp, :plc_url, ctx.fake_service <> "/plc")
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)

      Application.put_env(:at_mcp, :spaces_session_test_agent_of, %{
        "did:plc:gonebotxxxxxxxxxxxxxxxxx" => ["did:plc:goodxxxxxxxxxxxxxxxxxxxx"],
        "did:plc:livebotxxxxxxxxxxxxxxxxx" => ["did:plc:goodxxxxxxxxxxxxxxxxxxxx"]
      })

      Application.put_env(:at_mcp, :spaces_session_test_repo_status, %{
        "did:plc:gonebotxxxxxxxxxxxxxxxxx" => :deleted
      })

      on_exit(fn ->
        for k <- [
              :plc_url,
              :spaces_session_test_doc_pds,
              :spaces_session_test_agent_of,
              :spaces_session_test_repo_status
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:ok,
              %{
                account: "deleted",
                principals: [%{confirmed: false, confirmation: "account_deleted"}]
              } = r} =
               AtMcp.Effects.spaces(ctx.effects, :get_principals, [
                 "did:plc:gonebotxxxxxxxxxxxxxxxxx"
               ])

      assert AtMcp.Reading.principals(Jason.decode!(Jason.encode!(r))) =~ "its account is deleted"
      refute Enum.any?(calls(ctx.log), &(&1["method"] == "record.verify"))

      assert {:ok, %{account: "active"}} =
               AtMcp.Effects.spaces(ctx.effects, :get_principals, [
                 "did:plc:livebotxxxxxxxxxxxxxxxxx"
               ])

      # A handle as people write it, with one leading @, names the account.
      Application.put_env(:at_mcp, :spaces_session_test_handles, %{
        "livebot.test" => "did:plc:livebotxxxxxxxxxxxxxxxxx"
      })

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_handles) end)

      for given <- ["livebot.test", "@livebot.test"] do
        assert {:ok, %{did: "did:plc:livebotxxxxxxxxxxxxxxxxx"}} =
                 AtMcp.Effects.spaces(ctx.effects, :get_principals, [given])
      end

      # One the AppView gave no profile for in this read (an account made seconds
      # ago): its handle said as not available, not left out.
      assert {:ok, %{principals: [unknown]} = r} =
               AtMcp.Effects.spaces(ctx.effects, :get_principals, [
                 "did:plc:livebotxxxxxxxxxxxxxxxxx"
               ])

      assert %{did: "did:plc:goodxxxxxxxxxxxxxxxxxxxx", handle: nil, handle_available: false} =
               unknown

      assert AtMcp.Reading.principals(Jason.decode!(Jason.encode!(r))) =~
               "Names (handle not available now) did:plc:goodxxxxxxxxxxxxxxxxxxxx as its principal"

      # A did:web on a domain that doesn't exist: an answer, not a failure
      # to get one, so not "ask again later".
      previous = Req.default_options()
      on_exit(fn -> Req.default_options(previous) end)

      Req.default_options(
        Keyword.put(previous, :adapter, fn req ->
          if req.url.host == "nowhere.invalid",
            do: {req, %Req.TransportError{reason: :nxdomain}},
            else: Req.Finch.run(req)
        end)
      )

      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: :no_such_did, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :get_principals, ["did:web:nowhere.invalid"])

      assert message == "No DID did:web:nowhere.invalid is registered."
      Req.default_options(previous)

      # A handle the AppView couldn't verify is no one's handle: null in the
      # JSON, and said as unverified in the text, as the reading says it.
      Application.put_env(:at_mcp, :spaces_session_test_profiles, [
        %{did: "did:plc:goodxxxxxxxxxxxxxxxxxxxx", handle: "handle.invalid", displayName: "Mira"}
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_profiles) end)

      assert {:ok, %{principals: [principal]} = r} =
               AtMcp.Effects.spaces(ctx.effects, :get_principals, [
                 "did:plc:livebotxxxxxxxxxxxxxxxxx"
               ])

      assert %{
               did: "did:plc:goodxxxxxxxxxxxxxxxxxxxx",
               handle: nil,
               handle_verified: false,
               display_name: "Mira"
             } =
               principal

      json = Jason.decode!(Jason.encode!(r))
      refute Jason.encode!(json) =~ "handle.invalid"

      assert AtMcp.Reading.principals(json) =~
               ~s|"Mira" (handle not verified) did:plc:goodxxxxxxxxxxxxxxxxxxxx|
    end

    # A group whose only admin is stopped or deleted has nobody who can
    # run it: at_mcp reads that as the agent first, names the group, and
    # makes the principal an admin when asked; one who isn't a member is
    # sent an invite they accept themselves.
    test "an agent that is a group's only admin: stop names the group, delete waits for the principal to say",
         ctx do
      start_group_host(:last_admin_host)
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      File.write!(AtMcp.Spaces.key_path(agent), "{}")

      Application.put_env(:at_mcp, :spaces_session_test_members, [
        {agent, ["member", "admin"]},
        {"did:plc:friendxxxxxxxxxxxxxxxxxx", ["member"]}
      ])

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_members) end)

      # Stop goes ahead, and says which group is left without an admin.
      assert {:ok, %{state: "stopped", last_admin: last}} =
               AtMcp.Effects.spaces(ctx.effects, :stop_agent, [agent, nil])

      assert %{
               checked: true,
               groups: [%{did: "did:plc:groupxxxxxxxxxxxxxxxxxxx"}],
               made_admin: false
             } = last

      text =
        AtMcp.Reading.written("stop_agent", Jason.decode!(Jason.encode!(%{last_admin: last})))

      assert text =~
               ~s(It was the only admin of "G" @g.groups.test did:plc:groupxxxxxxxxxxxxxxxxxxx)

      assert text =~ "add_group_admin"

      # Deletion can't be undone: refused until the principal says which.
      assert {:error, %AtMcp.Effects.Failure{detail: :last_admin, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, nil])

      assert message =~ "Nothing was deleted"
      assert message =~ "g.groups.test"
      refute_received {:agent_route, :delete, _}

      # Not a member, the principal is sent an invite as the agent, never
      # accepted for them, and the deletion still waits.
      assert {:error, %AtMcp.Effects.Failure{detail: :principal_only_invited, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, true])

      assert message =~ "accept_group_invite"
      refute_received {:agent_route, :delete, _}

      [invite] =
        for %{"method" => "group.act", "params" => p} <- calls(ctx.log),
            [c] = p["calls"],
            c["body"]["collection"] == "org.atgrp.invite",
            do: p

      # Sent as the agent: signed in with its own key.
      assert Enum.any?(
               calls(ctx.log),
               &(&1["method"] == "oauth.credentials" and &1["params"]["did"] == agent)
             )

      assert hd(invite["calls"])["body"]["space"] ==
               "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/org.atgrp.inbox/self"

      refute Enum.any?(calls(ctx.log), &(&1["method"] == "invite.accept"))

      # A member (here, once they've accepted), they're made an admin as
      # the agent, and then the deletion goes ahead.
      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.put", %{
          did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          space: "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self",
          collection: "org.atgrp.membership",
          rkey: "did:plc:oauthagentxxxxxxxxxxxxxx",
          record: %{"$type" => "org.atgrp.membership", "roles" => ["member"]}
        })

      assert {:ok, %{deleted: true, last_admin: %{made_admin: true}}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, true])

      [made] =
        for %{"method" => "group.act", "params" => p} <- calls(ctx.log),
            [c] = p["calls"],
            c["body"]["collection"] == "org.atgrp.membership",
            do: c["body"]

      assert made["rkey"] == "did:plc:oauthagentxxxxxxxxxxxxxx"
      assert made["record"]["roles"] == ["member", "admin"]
      assert_received {:agent_route, :delete, %{"did" => ^agent}}
    end

    test "a deletion that would leave a group with no admin is refused whatever make_principal_admin says, and one that can't read the groups says so",
         ctx do
      start_group_host(:last_admin_false_host)
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      File.write!(AtMcp.Spaces.key_path(agent), "{}")
      Application.put_env(:at_mcp, :spaces_session_test_members, [{agent, ["admin"]}])
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_members) end)

      # The agent is the group's only admin: no override deletes it.
      for make <- [nil, false] do
        assert {:error, %AtMcp.Effects.Failure{detail: :last_admin, message: message}} =
                 AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, make])

        assert message =~ "Nothing was deleted"
        assert message =~ "Another admin has to exist first"
        refute message =~ "make_principal_admin false"
        refute message =~ "anyway"
      end

      refute_received {:agent_route, :delete, _}

      # Its key gone, its groups can't be read as it: not a none.
      File.rm!(AtMcp.Spaces.key_path(agent))

      assert {:ok, %{state: "stopped", last_admin: %{checked: false, why: why}}} =
               AtMcp.Effects.spaces(ctx.effects, :stop_agent, [agent, nil])

      assert why =~ "login key isn't on this installation"

      # An agent's agent: this account may stop it, but only its own
      # principal signs in as it, so its groups aren't read here.
      File.write!(AtMcp.Spaces.key_path("did:plc:subxxxxxxxxxxxxxxxxxxxxx"), "{}")

      assert {:ok, %{state: "stopped", last_admin: %{checked: false, why: why}}} =
               AtMcp.Effects.spaces(ctx.effects, :stop_agent, [
                 "did:plc:subxxxxxxxxxxxxxxxxxxxxx",
                 nil
               ])

      assert why =~ "direct agents"

      # Anyone up its chain may delete it: its groups aren't read here, and
      # the PDS checks them itself (SoleGroupAdmin, GroupCheckUnavailable).
      assert {:ok, %{last_admin: %{checked: false, checked_by: "pds"}}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [
                 "did:plc:subxxxxxxxxxxxxxxxxxxxxx",
                 true,
                 nil
               ])

      assert_received {:agent_route, :delete, %{"did" => "did:plc:subxxxxxxxxxxxxxxxxxxxxx"}}

      Application.put_env(:at_mcp, :spaces_session_test_delete, {503, "GroupCheckUnavailable"})
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_delete) end)

      assert {:error, %AtMcp.Effects.Failure{detail: :last_admin_unchecked} = unchecked} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [
                 "did:plc:subxxxxxxxxxxxxxxxxxxxxx",
                 true,
                 nil
               ])

      # Said to the client under at_mcp's own code.
      assert {:ok, %{structuredContent: %{code: "refused_before_sending"}}, :state} =
               AtMcp.MCP.Tools.respond({:error, unchecked}, :state)
    end

    # A DID that is no agent of this account's: refused, and said without
    # claiming it is one.
    test "delete_agent of a DID that isn't this account's agent says so, claiming nothing", ctx do
      start_group_host(:not_own_agent_host)
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      assert {:error, %AtMcp.Effects.Failure{detail: :not_own_agent, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [
                 "did:plc:strangerxxxxxxxxxxxxxxxx",
                 true,
                 nil
               ])

      assert message =~ "isn't one of this account's agents"
      refute message =~ "this is an agent of one of this account's agents"
      refute_received {:agent_route, :delete, _}
    end

    test "every page of the agent's groups is read: a sole-admin group on page 2 refuses the deletion, and a bad page fails closed",
         ctx do
      start_group_host(:paged_groups_host)
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      File.write!(AtMcp.Spaces.key_path(agent), "{}")

      on_exit(fn ->
        for k <- [:spaces_session_test_actor_group_pages, :spaces_session_test_members_by_group],
            do: Application.delete_env(:at_mcp, k)
      end)

      Application.put_env(:at_mcp, :spaces_session_test_members_by_group, %{
        "did:plc:onexxxxxxxxxxxxxxxxxxxxx" => [
          {agent, ["admin"]},
          {"did:plc:otherxxxxxxxxxxxxxxxxxxx", ["admin"]}
        ],
        "did:plc:twoxxxxxxxxxxxxxxxxxxxxx" => [{agent, ["admin"]}]
      })

      pages = fn second ->
        Application.put_env(:at_mcp, :spaces_session_test_actor_group_pages, %{
          nil => %{
            groups: [%{did: "did:plc:onexxxxxxxxxxxxxxxxxxxxx", handle: "one.groups.test"}],
            cursor: "p2"
          },
          "p2" => second
        })
      end

      # Page 2 holds a group the agent is the only admin of.
      pages.(%{groups: [%{did: "did:plc:twoxxxxxxxxxxxxxxxxxxxxx", handle: "two.groups.test"}]})

      assert {:error, %AtMcp.Effects.Failure{detail: :last_admin, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, nil])

      assert message =~ "two.groups.test"
      refute message =~ "one.groups.test"
      refute_received {:agent_route, :delete, _}

      # A page without its groups, or a cursor that comes again: couldn't tell.
      # An empty cursor too: group-host never sends one while more remain.
      for bad <- [
            %{cursor: "p3"},
            %{groups: [%{did: "did:plc:threexxxxxxxxxxxxxxxxxxx"}], cursor: "p2"},
            %{groups: [%{did: "did:plc:threexxxxxxxxxxxxxxxxxxx"}], cursor: ""}
          ] do
        pages.(bad)

        assert {:error, %AtMcp.Effects.Failure{detail: :last_admin_unchecked}} =
                 AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, nil])
      end

      refute_received {:agent_route, :delete, _}
    end

    test "an admin is a member whose role's binding carries group.configure; anything unsure refuses the deletion",
         ctx do
      start_group_host(:bindings_host)
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      File.write!(AtMcp.Spaces.key_path(agent), "{}")

      on_exit(fn ->
        for k <- [:spaces_session_test_bindings, :spaces_session_test_members],
            do: Application.delete_env(:at_mcp, k)
      end)

      # A deletion removes the agent's key here: each try starts with it, so
      # each refusal below is the check's, not a missing key's.
      delete = fn ->
        File.write!(AtMcp.Spaces.key_path(agent), "{}")
        AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, nil])
      end

      # A role by any name with group.configure counts; "admin" without it
      # doesn't. The agent holds the only configuring role: refused.
      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "steward", actions: ["group.configure"]},
        %{role: "admin", actions: ["invite"]},
        %{role: "member", actions: []}
      ])

      Application.put_env(:at_mcp, :spaces_session_test_members, [
        {agent, ["steward"]},
        {"did:plc:otherxxxxxxxxxxxxxxxxxxx", ["admin", "member"]}
      ])

      assert {:error, %AtMcp.Effects.Failure{detail: :last_admin}} = delete.()

      # Someone else configures it too: deleted.
      Application.put_env(:at_mcp, :spaces_session_test_members, [
        {agent, ["steward"]},
        {"did:plc:otherxxxxxxxxxxxxxxxxxxx", ["steward"]}
      ])

      assert {:ok, %{deleted: true}} = delete.()

      # Unsure, each way: couldn't tell, so refused.
      unsure = [
        {[%{role: "steward", actions: ["group.configure", "group.own"]}], [{agent, ["steward"]}]},
        {:missing, [{agent, ["steward"]}]},
        {[%{role: "steward", actions: ["group.configure"]}], [{agent, []}]},
        {[%{role: "steward", actions: ["group.configure"]}], [{agent, ["steward", "ghost"]}]}
      ]

      # A co-admin row whose DID isn't one doesn't count as another admin.
      steward = [%{role: "steward", actions: ["group.configure"]}]

      unsure =
        unsure ++
          for bad <- ["", "not-a-did", "did:", "did:plc:"],
              do: {steward, [{agent, ["steward"]}, {bad, ["steward"]}]}

      for {bindings, members} <- unsure do
        Application.put_env(:at_mcp, :spaces_session_test_bindings, bindings)
        Application.put_env(:at_mcp, :spaces_session_test_members, members)

        assert {:error, %AtMcp.Effects.Failure{detail: :last_admin_unchecked}} = delete.(),
               inspect({bindings, members})
      end
    end

    # A principal (this account) being made an admin of the group its agent
    # is the only admin of, by make_principal_admin true: its membership
    # set and read back, and the deletion tried with the agent's key here.
    defp promotion(ctx, name) do
      start_group_host(name)
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      me = "did:plc:oauthagentxxxxxxxxxxxxxx"
      members_space = "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self"

      on_exit(fn ->
        for k <- [
              :spaces_session_test_bindings,
              :spaces_session_test_bindings_seq,
              :spaces_session_test_members,
              :spaces_session_test_viewer_actions
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      Application.put_env(:at_mcp, :spaces_session_test_members, [{agent, ["steward"]}])

      %{
        me: me,
        members_space: members_space,
        member!: fn roles ->
          {:ok, _} =
            AtMcp.Spaces.Helper.call("space.records.put", %{
              did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
              space: members_space,
              collection: "org.atgrp.membership",
              rkey: me,
              record: %{"$type" => "org.atgrp.membership", "roles" => roles}
            })
        end,
        roles_now: fn ->
          {:ok, %{"value" => v}} =
            AtMcp.Spaces.Helper.call("space.records.get", %{
              space: members_space,
              collection: "org.atgrp.membership",
              rkey: me,
              repo: "did:plc:groupxxxxxxxxxxxxxxxxxxx"
            })

          v["roles"]
        end,
        # A deletion removes the agent's key here: each try starts with it.
        delete: fn ->
          File.write!(AtMcp.Spaces.key_path(agent), "{}")
          AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, true])
        end
      }
    end

    # make_principal_admin true gives the principal the role whose binding
    # carries group.configure, not the literal "admin", reads it back, and
    # only then deletes; no safe role, or one not confirmed, refuses it.
    test "make_principal_admin gives the configuring role, not admin by name, or refuses when none is safe",
         ctx do
      %{me: me, member!: member!, roles_now: roles_now, delete: delete} =
        promotion(ctx, :promote_steward_host)

      # No role can configure the group but one the agent holds, and
      # "admin" can only invite: the principal is given steward.
      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "steward", actions: ["group.configure"]},
        %{role: "admin", actions: ["invite"]},
        %{role: "member", actions: []}
      ])

      member!.(["member"])
      assert {:ok, %{deleted: true}} = delete.()
      assert "steward" in roles_now.()
      refute "admin" in roles_now.()

      # Several roles can configure it and none is named admin: no safe
      # choice, nothing written, nothing deleted.
      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "steward", actions: ["group.configure"]},
        %{role: "warden", actions: ["group.configure"]},
        %{role: "member", actions: []}
      ])

      member!.(["member"])

      assert {:error, %AtMcp.Effects.Failure{detail: :made_admin_failed, message: message}} =
               delete.()

      assert message =~ "don't let at_mcp pick one that makes an admin"
      assert roles_now.() == ["member"]

      # No role can configure it at all: add_group_admin refuses, writing
      # nothing (and "admin" by name is no stand-in).
      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "admin", actions: ["invite"]},
        %{role: "member", actions: []}
      ])

      assert {:error, %AtMcp.Effects.Failure{detail: :no_admin_role}} =
               AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 me,
                 nil
               ])

      assert roles_now.() == ["member"]
    end

    # at_mcp#624: read before anything is written, so never an unknown outcome.
    test "add_group_admin by an account that isn't an admin, or has no OAuth session, says so plainly",
         ctx do
      %{me: me} = promotion(ctx, :promote_not_admin_host)
      args = ["did:plc:groupxxxxxxxxxxxxxxxxxxx", "did:plc:newagentxxxxxxxxxxxxxxxx", nil]
      add = fn -> AtMcp.Effects.spaces(ctx.effects, :add_group_admin, args) end
      said = fn r -> elem(AtMcp.MCP.Tools.respond(r, %{}), 1).structuredContent end
      Application.put_env(:at_mcp, :spaces_session_test_bindings, :missing)

      Application.put_env(:at_mcp, :spaces_session_test_viewer_actions, [])
      assert {:error, %AtMcp.Effects.Failure{kind: :refused, detail: :not_group_admin}} = add.()
      assert %{code: "not_group_admin", retry: "no"} = said.(add.())

      # An admin whose host gives no roles: not known now, and nothing written.
      Application.put_env(:at_mcp, :spaces_session_test_viewer_actions, ["group.configure"])
      assert {:error, %AtMcp.Effects.Failure{detail: :roles_unknown}} = add.()
      refute said.(add.()).code == "write_outcome_unknown"

      # An app password: no OAuth session, and no login key to make one.
      previous = Application.get_env(:at_mcp, :accounts_file)
      Application.put_env(:at_mcp, :accounts_file, ctx.log <> ".no-accounts")
      on_exit(fn -> Application.put_env(:at_mcp, :accounts_file, previous) end)
      refute AtMcp.Spaces.Login.key?(me)
      write_fixture(ctx, %{unheld: true})
      assert {:error, %AtMcp.Effects.Failure{detail: :sign_in_needed}} = add.()
      assert %{code: "sign_in_needed", retry: "no"} = said.(add.())
    end

    # The write is refused for its sign-in, which ended after the check: what
    # changed in between counts, not what the check read (at_mcp#624).
    # `meanwhile` runs once, just before the refusal.
    defp ended_before_write(meanwhile) do
      test = self()

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_before_group_write)
        Application.delete_env(:at_mcp, :spaces_session_test_refuse)
      end)

      Application.put_env(:at_mcp, :spaces_session_test_before_group_write, fn token ->
        send(test, {:group_write_as, token})

        if is_nil(Application.get_env(:at_mcp, :spaces_session_test_refuse)) do
          # This token has ended: everything asked with it is refused.
          Application.put_env(:at_mcp, :spaces_session_test_refuse, token)
          meanwhile.()
        end
      end)
    end

    defp put_member_record(member, roles) do
      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.put", %{
          did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          space: "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self",
          collection: "org.atgrp.membership",
          rkey: member,
          record: %{"$type" => "org.atgrp.membership", "roles" => roles}
        })
    end

    @group "did:plc:groupxxxxxxxxxxxxxxxxxxx"
    @friend "did:plc:friendxxxxxxxxxxxxxxxxxx"

    defp writes_to_group(ctx),
      do: for(%{"method" => "group.act", "params" => p} <- calls(ctx.log), do: p["calls"])

    defp friend_roles(members_space) do
      case AtMcp.Spaces.Helper.call("space.records.get", %{
             space: members_space,
             collection: "org.atgrp.membership",
             rkey: @friend,
             repo: @group
           }) do
        {:ok, %{"value" => v}} -> v["roles"]
        {:error, _} -> :not_a_member
      end
    end

    for as_agent <- [false, true] do
      @as_agent if as_agent, do: "did:plc:newagentxxxxxxxxxxxxxxxx"
      @named if as_agent, do: " (as_agent)", else: ""

      @tag as: @as_agent
      test "add_group_admin repeated after its sign-in ended uses the new one#{@named}", ctx do
        %{me: me, members_space: space} = promotion(ctx, :promote_ended_host)
        if ctx.as, do: File.write!(AtMcp.Spaces.key_path(ctx.as), "{}")
        as = ctx.as || me
        put_member_record(@friend, ["member"])
        ended_before_write(fn -> :ok end)

        assert {:ok, %{admin: true, as: ^as}} =
                 AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [@group, @friend, ctx.as])

        assert "admin" in friend_roles(space)
        assert_received {:group_write_as, first}
        assert_received {:group_write_as, second}
        assert first != second
        if ctx.as, do: assert(second =~ "@#{ctx.as}")
      end

      @tag as: @as_agent
      test "add_group_admin never puts back a member removed before its repeat#{@named}", ctx do
        %{members_space: space} = promotion(ctx, :promote_removed_host)
        if ctx.as, do: File.write!(AtMcp.Spaces.key_path(ctx.as), "{}")
        put_member_record(@friend, ["member", "greeter"])

        ended_before_write(fn ->
          {:ok, _} =
            AtMcp.Spaces.Helper.call("space.records.delete", %{
              space: space,
              collection: "org.atgrp.membership",
              rkey: @friend
            })
        end)

        # Someone who isn't a member is invited, as when asked afresh.
        assert {:ok, %{admin: false, invited: true}} =
                 AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [@group, @friend, ctx.as])

        assert friend_roles(space) == :not_a_member
      end

      @tag as: @as_agent
      test "add_group_admin never gives back a role lost before its repeat#{@named}", ctx do
        %{members_space: space} = promotion(ctx, :promote_lost_role_host)
        if ctx.as, do: File.write!(AtMcp.Spaces.key_path(ctx.as), "{}")
        put_member_record(@friend, ["member", "greeter"])
        ended_before_write(fn -> put_member_record(@friend, ["member"]) end)

        assert {:ok, %{admin: true}} =
                 AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [@group, @friend, ctx.as])

        assert Enum.sort(friend_roles(space)) == ["admin", "member"]
      end

      # No answer at all, and one with a status, which says when to try again.
      for {down, code, retry, words} <- [
            {%{unreachable: ["at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self"]},
             "upstream_failed", "now", "so nothing was changed"},
            {%{record_reads_down: true}, "upstream_unavailable", "after",
             "The request was not applied"}
          ] do
        @tag as: @as_agent, down: down, said: {code, retry, words}
        test "add_group_admin whose repeat can't be checked says nothing was written: #{code}#{@named}",
             ctx do
          promotion(ctx, :promote_unread_host)
          if ctx.as, do: File.write!(AtMcp.Spaces.key_path(ctx.as), "{}")
          put_member_record(@friend, ["member"])
          ended_before_write(fn -> write_fixture(ctx, ctx.down) end)

          result = AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [@group, @friend, ctx.as])
          assert {:error, %AtMcp.Effects.Failure{detail: :check_failed_unwritten}} = result
          said = elem(AtMcp.MCP.Tools.respond(result, %{}), 1).structuredContent
          {code, retry, words} = ctx.said
          assert %{code: ^code, retry: ^retry} = said
          assert said.message =~ words
          assert writes_to_group(ctx) == []
        end
      end
    end

    test "a promotion is confirmed against the bindings read after the write", ctx do
      %{member!: member!, delete: delete} = promotion(ctx, :promote_reread_host)

      # The configuring role loses group.configure between the read before
      # the write and the one after: not confirmed, not deleted.
      member!.(["member"])

      Application.put_env(:at_mcp, :spaces_session_test_bindings_seq, [
        # The agent's own check of its groups, then the promotion's read.
        [%{role: "steward", actions: ["group.configure"]}, %{role: "member", actions: []}],
        [%{role: "steward", actions: ["group.configure"]}, %{role: "member", actions: []}],
        # Read again after the write: steward no longer configures it.
        [%{role: "steward", actions: ["invite"]}, %{role: "member", actions: []}]
      ])

      assert {:error, %AtMcp.Effects.Failure{detail: :made_admin_failed, message: message}} =
               delete.()

      assert message =~ "couldn't be confirmed"
      Application.delete_env(:at_mcp, :spaces_session_test_bindings_seq)
    end

    test "a promotion is confirmed by the principal's own actions in the group", ctx do
      %{member!: member!, delete: delete} = promotion(ctx, :promote_viewer_host)

      # The bindings say so, but the principal's own actions there don't
      # include group.configure: not confirmed, not deleted.
      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "steward", actions: ["group.configure"]},
        %{role: "member", actions: []}
      ])

      member!.(["member"])
      Application.put_env(:at_mcp, :spaces_session_test_viewer_actions, ["invite"])
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_viewer_actions) end)

      assert {:error, %AtMcp.Effects.Failure{detail: :made_admin_failed, message: message}} =
               delete.()

      assert message =~ "don't include group.configure"
      Application.delete_env(:at_mcp, :spaces_session_test_viewer_actions)
    end

    test "a principal not yet a member, where no role can configure the group, gets no invite",
         ctx do
      %{me: me, members_space: members_space} = promotion(ctx, :promote_invite_host)

      # A principal who isn't a member yet, where no role can configure the
      # group: refused before any invite is sent.
      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "admin", actions: ["invite"]},
        %{role: "member", actions: []}
      ])

      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.delete", %{
          space: members_space,
          collection: "org.atgrp.membership",
          rkey: me
        })

      assert {:error, %AtMcp.Effects.Failure{detail: :no_admin_role}} =
               AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 me,
                 nil
               ])
    end

    test "a role named admin that can't configure the group is no admin", ctx do
      %{me: me, member!: member!, roles_now: roles_now, delete: delete} =
        promotion(ctx, :promote_named_admin_host)

      # Already holding a role named admin that can't configure the group:
      # that is no admin. With steward there to give, steward is given and
      # confirmed; with only that admin, no_admin_role; never a deletion on
      # the strength of "admin" alone.
      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "admin", actions: ["invite"]},
        %{role: "steward", actions: ["group.configure"]},
        %{role: "member", actions: []}
      ])

      member!.(["member", "admin"])
      assert {:ok, %{deleted: true}} = delete.()
      assert "steward" in roles_now.()

      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "admin", actions: ["invite"]},
        %{role: "member", actions: []}
      ])

      member!.(["member", "admin"])

      assert {:error, %AtMcp.Effects.Failure{detail: :no_admin_role}} =
               AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 me,
                 nil
               ])

      assert roles_now.() == ["member", "admin"]
    end

    # Holding a configuring role already (gained after the agent's scan) is
    # confirmed as a new promotion is, not taken on its say.
    test "a principal who already holds a configuring role is confirmed too", ctx do
      %{member!: member!, delete: delete} = promotion(ctx, :promote_already_host)

      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "steward", actions: ["group.configure"]},
        %{role: "member", actions: []}
      ])

      member!.(["member", "steward"])
      Application.put_env(:at_mcp, :spaces_session_test_viewer_actions, ["invite"])

      assert {:error, %AtMcp.Effects.Failure{detail: :made_admin_failed, message: message}} =
               delete.()

      assert message =~ "don't include group.configure"

      # Confirmed by its own actions: the deletion goes ahead.
      Application.delete_env(:at_mcp, :spaces_session_test_viewer_actions)
      assert {:ok, %{deleted: true}} = delete.()
    end

    test "a promotion not there on reading back is not confirmed", ctx do
      %{member!: member!, delete: delete} = promotion(ctx, :promote_dropped_host)

      # Written, but not there on reading back: not confirmed, not deleted.
      Application.put_env(:at_mcp, :spaces_session_test_bindings, [
        %{role: "steward", actions: ["group.configure"]},
        %{role: "member", actions: []}
      ])

      member!.(["member"])
      File.write!(ctx.fixture, Jason.encode!(%{group_drop_writes: true}))

      assert {:error, %AtMcp.Effects.Failure{detail: :made_admin_failed, message: message}} =
               delete.()

      assert message =~ "couldn't be confirmed"
      File.write!(ctx.fixture, "{}")
    end

    # Not read, or not made an admin, is not a no: a deletion can't be
    # undone, so it waits, whatever make_principal_admin says.
    test "a deletion the last-admin check couldn't run for, or whose admin step failed, is refused whatever make_principal_admin says",
         ctx do
      start_group_host(:last_admin_unchecked_host)
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      agent = "did:plc:newagentxxxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :spaces_session_test_members, [{agent, ["admin"]}])
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_members) end)

      # Its key isn't here (an agent made from a setup link, its key on its
      # own installation): its groups can't be read as it, so the PDS's own
      # check decides (here it allows the deletion).
      assert {:ok, %{deleted: true, last_admin: %{checked: false, checked_by: "pds"}}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, nil])

      assert_received {:agent_route, :delete, %{"did" => ^agent}}

      # Readable, and the principal a member, but the group host refuses to
      # make them an admin: still nothing is deleted.
      File.write!(AtMcp.Spaces.key_path(agent), "{}")

      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.put", %{
          did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          space: "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self",
          collection: "org.atgrp.membership",
          rkey: "did:plc:oauthagentxxxxxxxxxxxxxx",
          record: %{"$type" => "org.atgrp.membership", "roles" => ["member"]}
        })

      File.write!(ctx.fixture, Jason.encode!(%{group_refuse: "Forbidden"}))

      assert {:error, %AtMcp.Effects.Failure{detail: :made_admin_failed, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, true])

      assert message =~ "Nothing was deleted"
      assert message =~ "add_group_admin"
      refute message =~ "make_principal_admin false"
      refute message =~ "anyway"
      refute_received {:agent_route, :delete, _}

      # false is no way around the check either: without the key, the PDS's
      # own check decides, and a sole admin is still not deleted.
      File.rm!(AtMcp.Spaces.key_path(agent))
      Application.put_env(:at_mcp, :spaces_session_test_sole_admin, true)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_sole_admin) end)

      assert {:error, %AtMcp.Effects.Failure{detail: :sole_group_admin}} =
               AtMcp.Effects.spaces(ctx.effects, :delete_agent, [agent, true, false])
    end

    test "add_group_admin makes a member an admin, and as_agent must be one of this account's agents",
         ctx do
      start_group_host(:add_admin_host)
      ctx.write_accounts.(@rotation)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)

      {:ok, _} =
        AtMcp.Spaces.Helper.call("space.records.put", %{
          did: "did:plc:groupxxxxxxxxxxxxxxxxxxx",
          space: "at:space/did:plc:groupxxxxxxxxxxxxxxxxxxx/org.atgrp.members/self",
          collection: "org.atgrp.membership",
          rkey: "did:plc:friendxxxxxxxxxxxxxxxxxx",
          record: %{"$type" => "org.atgrp.membership", "roles" => ["member"]}
        })

      assert {:ok, %{admin: true, already: false, as: "did:plc:oauthagentxxxxxxxxxxxxxx"} = r} =
               AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx",
                 nil
               ])

      assert AtMcp.Reading.written("add_group_admin", Jason.decode!(Jason.encode!(r))) =~
               "Made did:plc:friendxxxxxxxxxxxxxxxxxx an admin of"

      assert {:error, %AtMcp.Effects.Failure{message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx",
                 "did:plc:strangerxxxxxxxxxxxxxxxx"
               ])

      assert message =~ "as_agent must be one of this account's direct agents"
      refute message =~ "can be missing from its list"

      # Not this account's agent at all: its own detail, which
      # delete_agent's check matches on, not its words.
      assert {:error, %AtMcp.Effects.Failure{detail: :not_own_agent}} =
               AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx",
                 "did:plc:strangerxxxxxxxxxxxxxxxx"
               ])

      # Nor as an agent's agent, whose own principal signs in as it.
      File.write!(AtMcp.Spaces.key_path("did:plc:subxxxxxxxxxxxxxxxxxxxxx"), "{}")

      assert {:error, %AtMcp.Effects.Failure{message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :add_group_admin, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 "did:plc:friendxxxxxxxxxxxxxxxxxx",
                 "did:plc:subxxxxxxxxxxxxxxxxxxxxx"
               ])

      assert message =~ "did:plc:subxxxxxxxxxxxxxxxxxxxxx is an agent of one of them"
    end
  end

  describe "the agent inbox: joining in the app" do
    @me "did:plc:oauthagentxxxxxxxxxxxxxx"
    @my_inbox "at:space/did:plc:oauthagentxxxxxxxxxxxxxx/town.delve.agent.inbox/self"
    @newcomer "did:plc:newagentxxxxxxxxxxxxxxxx"

    setup ctx do
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)
      # A person (or an agent) with no principal of its own here.
      :persistent_term.put({AtMcp.Spaces, :principal_of, @me}, :none)
      # Every identity names this stand-in as its PDS.
      Application.put_env(:at_mcp, :spaces_session_test_doc_pds, ctx.fake_service)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :spaces_session_test_doc_pds)
        Application.delete_env(:at_mcp, :spaces_session_test_agent_of)

        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      # This account's entry, so the scope it signs in with names its own
      # PDS's DID as the agent routes' explicit audience (`scope_for/2`).
      File.rm(AtMcp.AccountConfig.path())

      {:ok, _} =
        AtMcp.AccountConfig.add(AtMcp.AccountConfig.path(), %{
          "id" => "inbox",
          "handle" => "agent.test",
          "did" => @me,
          "service" => ctx.fake_service,
          "key_file" => "/keys/agent.json"
        })

      on_exit(fn -> File.rm(AtMcp.AccountConfig.path()) end)

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      # This account's repository proves no endorsement of anyone yet.
      write_fixture(ctx, %{verify: %{@me => %{found: false}}})
      receive_all()
      :ok
    end

    # A record in this account's agent inbox, as `space.all` lists it.
    defp inbox_record(repo, collection, rkey, record) do
      %{
        "repo" => repo,
        "collection" => "town.delve.agent." <> collection,
        "rkey" => rkey,
        "uri" => "#{@my_inbox}/#{repo}/town.delve.agent.#{collection}/#{rkey}",
        "cid" => "bafyinbox",
        "valid" => true,
        "record" => record
      }
    end

    # An upgrade that asks for more (the agent inbox, acceptRequest, the
    # agent routes): the helper signs the key account in again; a refusal of
    # that keeps the session it had, and get_account_context says so.
    test "a refused sign-in for this release's permissions is said in get_account_context, and the account keeps working",
         ctx do
      state = %{effects: ctx.effects, tools: "full"}

      write_fixture(ctx, %{
        widen_refused:
          "Unable to resolve Lexicon schema town.delve.agent.inbox\n\u0007" <>
            String.duplicate("x", 600)
      })

      assert {:ok, %{"accessToken" => "tok-" <> _}} = AtMcp.Spaces.Login.credentials(@me)

      assert {:ok, %{content: _} = said, _} =
               AtMcp.MCP.Server.handle_call_tool("get_account_context", %{}, state)

      text = said.content |> Enum.map_join("\n", & &1.text)
      assert text =~ "The sign-in for the permissions this at_mcp release asks for was refused"
      assert text =~ "Unable to resolve Lexicon schema town.delve.agent.inbox"
      assert text =~ "keeps working with the session it had"
      # The PDS's text as one line, capped.
      assert String.length(AtMcp.Spaces.Login.widen_refused(@me)) <= 400
      refute AtMcp.Spaces.Login.widen_refused(@me) =~ ~r/[\x{0}-\x{1f}]/u

      # A sign-in that works again: nothing left to say.
      write_fixture(ctx, %{widen_refused: nil})
      assert {:ok, _} = AtMcp.Spaces.Login.credentials(@me)
      assert AtMcp.Spaces.Login.widen_refused(@me) == nil

      assert {:ok, %{content: _} = again, _} =
               AtMcp.MCP.Server.handle_call_tool("get_account_context", %{}, state)

      refute again.content |> Enum.map_join("\n", & &1.text) =~ "was refused"
    end

    test "replace_key starts a key replacement and leaves out any code the PDS answers; the next steps are request-key, approve_key and start_agent",
         ctx do
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_replace_key) end)

      # Before the cutoff the PDS still answers a code; after it, none.
      for answer <- [
            %{"code" => "WXYZ-2345-6789", "expiresAt" => "2026-12-09T03:00:00.000Z"},
            %{}
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_replace_key, answer)

        assert {:ok, r} = AtMcp.Effects.spaces(ctx.effects, :replace_key, [@newcomer])
        assert_received {:agent_route, :replace_key, %{"agent" => @newcomer}}
        assert r.replacement_started
        refute Map.has_key?(r, :code)
        refute Map.has_key?(r, :code_line)
        refute inspect(r) =~ "WXYZ"
        assert r.next =~ "request-key NAME"
        assert r.next =~ "approve_key"
        assert r.next =~ "start_agent"

        text = AtMcp.Reading.written("replace_key", Jason.decode!(Jason.encode!(r)))
        assert text =~ "Started a key replacement"
        refute text =~ "WXYZ"
      end

      for {error, code} <- [
            {"NotAPrincipal", :not_a_principal},
            {"AccountNotFound", :agent_not_hosted},
            {"PrincipalNotHostedHere", :principal_not_hosted_here},
            {"RootCredentialRequired", :root_credential_required},
            {"MethodNotImplemented", :replace_key_not_served}
          ] do
        Application.put_env(:at_mcp, :spaces_session_test_replace_key, {400, error})

        assert {:error, %AtMcp.Effects.Failure{kind: :refused, detail: ^code, message: m}} =
                 AtMcp.Effects.spaces(ctx.effects, :replace_key, [@newcomer]),
               error

        assert m =~ "Nothing changed", error
      end

      # This account itself: refused before anything is sent.
      receive_all()

      assert {:error, %AtMcp.Effects.Failure{detail: :not_an_agent}} =
               AtMcp.Effects.spaces(ctx.effects, :replace_key, [@me])

      refute_received {:agent_route, :replace_key, _}
    end

    test "list_notices keeps only notices this account's own repo wrote about it", ctx do
      notice = fn repo, agent, action ->
        inbox_record(repo, "notice", "3knotice" <> action, %{
          "action" => action,
          "agent" => agent,
          "actor" => "did:plc:miraxxxxxxxxxxxxxxxxxxxx",
          "subject" => "did:plc:miraxxxxxxxxxxxxxxxxxxxx",
          "createdAt" => "2026-12-04T02:00:00.000Z"
        })
      end

      write_fixture(ctx, %{
        all: %{
          @my_inbox => [
            notice.(@me, @me, "principalAdded"),
            # Anyone can write in the inbox: a stranger's notice, and one
            # about another agent, count for nothing.
            notice.("did:plc:strangerxxxxxxxxxxxxxxxx", @me, "stopped"),
            notice.(@me, "did:plc:otheragentxxxxxxxxxxxxxx", "started")
          ]
        }
      })

      assert {:ok, %{notices: [only]}} = AtMcp.Effects.spaces(ctx.effects, :list_notices, [20])
      assert only.action == "principalAdded" and only.actor == "did:plc:miraxxxxxxxxxxxxxxxxxxxx"
    end

    # A notice its agent's repo wrote about it (its PDS writes each
    # principal a copy) counts only when the agent is among this account's
    # agents: one that writes about itself, unlisted, is left out, and when
    # the list can't be read that is said, not taken for none.
    test "list_notices keeps notices about other agents only when listed, and offers no delete window",
         ctx do
      agent = "did:plc:otheragentxxxxxxxxxxxxxx"
      listed = "did:plc:newagentxxxxxxxxxxxxxxxx"

      write_fixture(ctx, %{
        all: %{
          @my_inbox => [
            inbox_record(@me, "notice", "3knoticedel", %{
              "action" => "deleteScheduled",
              "agent" => @me,
              "actor" => "did:plc:miraxxxxxxxxxxxxxxxxxxxx",
              "effectiveAt" => "2026-12-10T02:00:00.000Z",
              "createdAt" => "2026-12-07T02:00:00.000Z"
            }),
            inbox_record(agent, "notice", "3knoticestop", %{
              "action" => "stopped",
              "agent" => agent,
              "actor" => "did:plc:miraxxxxxxxxxxxxxxxxxxxx",
              "createdAt" => "2026-12-07T03:00:00.000Z"
            }),
            # One of this account's agents, as listAgents lists it: kept.
            inbox_record(listed, "notice", "3knoticelisted", %{
              "action" => "started",
              "agent" => listed,
              "actor" => "did:plc:miraxxxxxxxxxxxxxxxxxxxx",
              "createdAt" => "2026-12-07T04:00:00.000Z"
            })
          ]
        }
      })

      assert {:ok, %{notices: [started, deletion], notices_unchecked: 0}} =
               AtMcp.Effects.spaces(ctx.effects, :list_notices, [20])

      refute Map.has_key?(deletion, :effective_at)
      assert deletion.about_self
      assert started.agent == listed and started.about_self == false
      refute Enum.any?([started, deletion], &(&1.agent == agent))

      text =
        AtMcp.Reading.agent_notices(
          Jason.decode!(Jason.encode!(%{notices: [deletion], notices_unchecked: 0}))
        )

      refute text =~ "cancel"
      refute text =~ "2026-12-10T02:00:00.000Z"

      # Hosted outside the town, its list of agents may be short: the notice
      # left out is counted, and why is said.
      Application.put_env(:at_mcp, :town_pds_did, "did:web:town.example")
      on_exit(fn -> Application.put_env(:at_mcp, :town_pds_did, "did:web:pds.test") end)

      assert {:ok, %{notices: [_, _], notices_unchecked: 1, notices_note: note} = short} =
               AtMcp.Effects.spaces(ctx.effects, :list_notices, [20])

      assert note =~ "can be missing from its list of agents"
      text = AtMcp.Reading.agent_notices(Jason.decode!(Jason.encode!(short)))
      assert text =~ "1 about other agents left out."
      assert text =~ "can be missing from its list of agents"
      refute text =~ "list_notices again"
    end

    # The one withdrawn is off the agent's identity, so the agent is off its
    # list of agents: the notice counts by this account's own endorsement,
    # which a stranger's notice about itself lacks.
    test "a withdrawn principal is told, and only by an agent it endorsed", ctx do
      me = @me
      gone = "did:plc:otheragentxxxxxxxxxxxxxx"
      stranger = "did:plc:strangerxxxxxxxxxxxxxxxx"
      listed = "did:plc:newagentxxxxxxxxxxxxxxxx"
      mira = "did:plc:miraxxxxxxxxxxxxxxxxxxxx"

      notice = fn writer, rkey, action, actor, subject, at ->
        inbox_record(writer, "notice", rkey, %{
          "action" => action,
          "agent" => writer,
          "actor" => actor,
          "subject" => subject,
          "createdAt" => "2027-01-07T0#{at}:00:00.000Z"
        })
      end

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_endorsed) end)

      # The endorsement is on the second page of this account's own.
      write = fn endorsed ->
        Application.put_env(:at_mcp, :spaces_session_test_endorsed, [[listed], [endorsed]])

        write_fixture(ctx, %{
          all: %{
            @my_inbox => [
              notice.(listed, "3knamed", "principalNamed", listed, mira, 1),
              notice.(listed, "3kother", "principalWithdrawn", listed, mira, 2),
              notice.(gone, "3kme", "principalWithdrawn", gone, me, 3),
              # Not about this account, not by the agent, or not a withdrawal.
              notice.(gone, "3knotme", "principalWithdrawn", gone, mira, 4),
              notice.(gone, "3knotit", "principalWithdrawn", mira, me, 5),
              notice.(gone, "3kstop", "stopped", gone, me, 6)
            ]
          }
        })
      end

      write.(gone)

      assert {:ok, %{notices: notices}} =
               AtMcp.Effects.spaces(ctx.effects, :list_notices, [20])

      assert [
               {"principalWithdrawn", ^gone},
               {"principalWithdrawn", ^listed},
               {"principalNamed", _}
             ] =
               Enum.map(notices, &{&1.action, &1.agent})

      text =
        AtMcp.Reading.agent_notices(
          Jason.decode!(Jason.encode!(%{notices: notices, notices_unchecked: 0}))
        )

      assert text =~ ~r/ withdrew this account as one of its principals, /
      assert text =~ ~r/ withdrew \S*mira\S* as one of its principals, /

      assert text =~
               ~r/ named \S*mira\S* as one of its principals, which they are once they endorse it, /

      # Without this account's endorsement of it, it may be anyone's word.
      write.(stranger)

      assert {:ok, %{notices: notices}} =
               AtMcp.Effects.spaces(ctx.effects, :list_notices, [20])

      refute Enum.any?(notices, &(&1.agent == gone))
      assert length(notices) == 2
    end

    # Security review, 2026-12-24: a writer sets its notice's date, so 60
    # strangers' dated 2099 must not hide the one real notice.
    test "strangers' notices, however many and however dated, don't hide a withdrawal", ctx do
      gone = "did:plc:otheragentxxxxxxxxxxxxxx"

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_endorsed) end)

      withdrew = fn agent, at ->
        inbox_record(agent, "notice", "3k", %{
          "action" => "principalWithdrawn",
          "agent" => agent,
          "actor" => agent,
          "subject" => @me,
          "createdAt" => at
        })
      end

      strangers =
        for n <- 1..60 do
          id = n |> Integer.to_string() |> String.pad_leading(2, "0")
          id = String.replace(id, ~r/[0189]/, &<<String.to_integer(&1) + ?a>>)
          withdrew.("did:plc:stranger#{id}xxxxxxxxxxxxxx", "2099-01-01T00:00:00.000Z")
        end

      write_fixture(ctx, %{
        all: %{@my_inbox => strangers ++ [withdrew.(gone, "2027-01-07T00:00:00.000Z")]}
      })

      list = fn -> AtMcp.Effects.spaces(ctx.effects, :list_notices, [20]) end

      Application.put_env(:at_mcp, :spaces_session_test_endorsed, [[gone]])
      assert {:ok, %{notices: [only], notices_unchecked: 0}} = list.()
      assert only.agent == gone

      # The read of the inbox is told whom to read before strangers.
      assert [%{"first" => [^gone]} | _] =
               for(
                 %{"method" => "space.all", "params" => %{"space" => @my_inbox} = p} <-
                   Enum.reverse(calls(ctx.log)),
                 do: p
               )

      # One of those that couldn't be read is counted, a stranger isn't.
      write_fixture(ctx, %{
        all_gaps: %{
          @my_inbox => %{
            skipped: [
              %{repo: gone, error: "x"},
              %{repo: "did:plc:strangeraaxxxxxxxxxxxxxx", error: "x"}
            ],
            firstUnread: 2
          }
        }
      })

      assert {:ok, %{notices_unchecked: 3}} = list.()
      write_fixture(ctx, %{all_gaps: %{}})

      # Its endorsements unreadable: nothing is believed, and nothing dropped
      # without a word.
      Application.put_env(:at_mcp, :spaces_session_test_endorsed, :down)
      assert {:ok, %{notices: [], notices_unchecked: 61}} = list.()
    end
  end

  describe "a host without Spaces" do
    setup do
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      :ok
    end

    test "is known only from a real call: the tool says plainly the server doesn't support Spaces yet, and nothing is hidden before",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      did = AtMcp.Effects.session_did(ctx.effects)
      on_exit(fn -> AtMcp.Spaces.Host.forget(did) end)
      refute AtMcp.Spaces.Host.none?(did)

      File.write!(
        System.get_env("FAKE_FIXTURE"),
        Jason.encode!(%{not_implemented: ["space.records.list"]})
      )

      assert {:error, %AtMcp.Effects.Failure{detail: :no_spaces_host, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :list_notes, [nil, nil])

      assert message =~ "server doesn't support Spaces yet"
      assert AtMcp.Spaces.Host.none?(did)
    end

    test "a named not-found from the account's own host is the route answering: it is handled as before, and Spaces stay",
         ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      did = AtMcp.Effects.session_did(ctx.effects)
      on_exit(fn -> AtMcp.Spaces.Host.forget(did) end)

      File.write!(
        System.get_env("FAKE_FIXTURE"),
        Jason.encode!(%{
          errors: %{
            "space.records.list" => %{
              status: 404,
              code: "SpaceNotFound",
              message: "Space not found"
            }
          }
        })
      )

      # list_notes reads a missing space as no notes yet, as it did.
      assert {:ok, %{notes: []}} = AtMcp.Effects.spaces(ctx.effects, :list_notes, [nil, nil])
      refute AtMcp.Spaces.Host.none?(did)
    end

    test "a first join from a host not yet known asks the host first; one without Spaces is refused before the group hears of it",
         ctx do
      delve(ctx)
      start_group_host(:no_spaces_join_host)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      # The account the Spaces calls are made as (the fake helper's).
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      on_exit(fn -> AtMcp.Spaces.Host.forget(did) end)
      # Its PDS's describeServer says no spacesAlpha, as one on the Spaces
      # release, or one without them, does.
      Application.put_env(:at_mcp, :spaces_session_test_no_alpha, true)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_no_alpha) end)
      AtMcp.Spaces.Host.forget(did)
      assert AtMcp.Spaces.Host.spaces?(did) == :unknown

      File.write!(
        System.get_env("FAKE_FIXTURE"),
        Jason.encode!(%{not_implemented: ["space.list"]})
      )

      assert {:error, %AtMcp.Effects.Failure{detail: :no_spaces_host, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :join_group, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx",
                 nil,
                 nil
               ])

      assert message =~ "Nothing was asked of the group"
      # Asked of the account's own host, filtered to a type its sign-in may
      # read (an unfiltered listing needs a wildcard grant).
      assert [%{"type" => "org.atgrp.members", "limit" => 1}] =
               for(%{"method" => "space.list", "params" => p} <- calls(ctx.log), do: p)

      refute_received {:joined, _}
      assert AtMcp.Spaces.Host.none?(did)
    end

    test "a host that answers the join's question is known to have Spaces, and isn't asked again",
         ctx do
      delve(ctx)
      start_group_host(:spaces_join_host)
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      Application.put_env(:at_mcp, :spaces_session_test_no_alpha, true)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_no_alpha) end)
      on_exit(fn -> AtMcp.Spaces.Host.forget(did) end)
      AtMcp.Spaces.Host.forget(did)

      assert :ok = AtMcp.Spaces.can_confirm(session_of())
      assert AtMcp.Spaces.Host.spaces?(did) == true
      assert :ok = AtMcp.Spaces.can_confirm(session_of())
      assert length(for(%{"method" => "space.list"} <- calls(ctx.log), do: 1)) == 1
    end

    test "an answer from another account's host says nothing about this account's own" do
      did = "did:plc:oauthagentxxxxxxxxxxxxxx"
      on_exit(fn -> AtMcp.Spaces.Host.forget(did) end)
      mod = AtMcp.Spaces

      # Reads of another repo, or of a space another account holds, aren't
      # this account's host answering.
      refute apply(mod, :__own_host_call__, [
               "space.records.get",
               %{repo: "did:plc:otherxxxxxxxxxxxxxxxxxxx"},
               did
             ])

      refute apply(mod, :__own_host_call__, [
               "space.get",
               %{space: "at:space/did:plc:otherxxxxxxxxxxxxxxxxxxx/town.delve.space.feed/x"},
               did
             ])

      refute apply(mod, :__own_host_call__, ["space.pull", %{}, did])
      assert apply(mod, :__own_host_call__, ["space.records.list", %{}, did])
      assert apply(mod, :__own_host_call__, ["space.records.get", %{repo: did}, did])

      assert apply(mod, :__own_host_call__, [
               "space.members.list",
               %{space: "at:space/#{did}/town.delve.space.agent/x"},
               did
             ])
    end
  end

  describe "a helper that stops mid-call" do
    setup do
      previous = Application.get_env(:at_mcp, :network)
      Application.put_env(:at_mcp, :network, :delve)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:at_mcp, :network, previous),
          else: Application.delete_env(:at_mcp, :network)
      end)

      # The fake helper's next call of `method` kills it before it answers.
      %{die: fn method -> File.write!(System.get_env("FAKE_DIE"), method) end}
    end

    test "a read is answered by the helper started in its place", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      ctx.die.("space.records.list")

      assert {:ok, %{notes: []}} = AtMcp.Effects.spaces(ctx.effects, :list_notes, [nil, nil])

      # Asked twice: once of the helper that stopped, once of its successor.
      lists = Enum.count(calls(ctx.log), &(&1["method"] == "space.records.list"))
      assert lists == 2
    end

    test "a write is not sent again: its outcome is unknown, and the caller is told", ctx do
      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      ctx.die.("space.records.create")

      assert {:error, {:write_outcome_unknown, _}} =
               AtMcp.Effects.spaces(ctx.effects, :create_note, [%{text: "once"}])

      creates = Enum.count(calls(ctx.log), &(&1["method"] == "space.records.create"))
      assert creates == 1
    end
  end

  defmodule SpecHost do
    # A group host that follows the spec and is not this installation's
    # own: it answers the member's methods and refuses every one of
    # group-host's internal methods (501), as the staging host B's filter
    # does. Every request is told to the test, with the host's name (its
    # port's entry in :spaces_session_test_spec_hosts). A host a test marks
    # `gone` answers every member call with GroupNotFound, as the old host
    # of a group that moved does.
    use Plug.Router
    plug(:match)
    plug(Plug.Parsers, parsers: [:json], json_decoder: Jason)
    plug(:dispatch)

    defp me(conn),
      do: Map.fetch!(Application.fetch_env!(:at_mcp, :spaces_session_test_spec_hosts), conn.port)

    # Its DID: its own did:web, or what a test says it claims.
    get "/xrpc/com.atproto.server.describeServer" do
      json(conn, 200, %{
        did: me(conn)[:claims] || "did:web:localhost%3A#{conn.port}",
        availableUserDomains: [".#{me(conn).name}.test"]
      })
    end

    match "/xrpc/:method" do
      host = me(conn)
      conn = Plug.Conn.fetch_query_params(conn)

      send(
        Application.fetch_env!(:at_mcp, :spaces_session_test_owner),
        {:spec_host, host.name, method, Map.merge(conn.query_params, conn.body_params)}
      )

      cond do
        String.starts_with?(method, "org.atgrp.internal.") ->
          json(conn, 501, %{error: "MethodNotImplemented", message: "not on this host"})

        host[:gone] ->
          json(conn, 400, %{error: "GroupNotFound", message: "no such group here"})

        # A refusal that says nothing of the group leaving, where a test
        # gives one.
        host[:refuse] ->
          json(conn, 400, %{error: host.refuse, message: "refused"})

        method == "org.atgrp.requestJoin" ->
          json(conn, 200, %{status: "admitted", membership: %{uri: "at:space/x", cid: "c"}})

        method in ["org.atgrp.leaveGroup"] ->
          json(conn, 200, %{})

        method in ["org.atgrp.mod.submitReport", "org.atgrp.mod.submitAppeal"] ->
          json(conn, 200, %{eventId: "11", createdAt: "2026-12-02T01:02:03.000Z"})

        method == "org.atgrp.mod.querySelfHistory" ->
          json(conn, 200, %{
            events: [
              %{
                eventId: "4",
                createdAt: "2026-12-01T11:00:00.000Z",
                subject: "did:plc:oauthagentxxxxxxxxxxxxxx",
                event: %{"$type" => "org.atgrp.mod.defs#ejectEvent"}
              }
            ]
          })

        true ->
          json(conn, 400, %{error: "InvalidRequest", message: "unexpected"})
      end
    end

    defp json(conn, status, body),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(body))
  end

  # #473, staging rd-20261205-0831-l9 case 2: get_space_feed on a group
  # whose host the helper's guard refuses. A read answers in text unless
  # asked for json (AtMcp.MCP.Output), so its code rides in the json
  # result; the text says it as a refusal, never as the service's answer.
  test "get_space_feed refused by the helper's guard is host_refused, retry no", ctx do
    assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
    feed = "at:space/did:web:private.example.org/town.delve.space.feed/general"
    write_fixture(ctx, %{host_refused: [feed]})
    state = %{effects: ctx.effects, tools: "full"}

    assert {:ok, %{isError: true} = json, _} =
             AtMcp.MCP.Server.handle_call_tool(
               "get_space_feed",
               %{"space" => feed, "format" => "json"},
               state
             )

    assert %{code: "host_refused", retry: "no"} = json.structuredContent

    assert {:ok, %{isError: true} = text, _} =
             AtMcp.MCP.Server.handle_call_tool("get_space_feed", %{"space" => feed}, state)

    [%{text: said} | _] = text.content
    assert said =~ "private.example.org"
    assert said =~ "refused the same way"
    refute said =~ "the account's service answered"
  end

  describe "a group on another spec host" do
    @foreign "did:plc:foreignbxxxxxxxxxxxxxxxxx"
    @foreign_members "at:space/did:plc:foreignbxxxxxxxxxxxxxxxxx/org.atgrp.members/self"
    @foreign_meta "at:space/did:plc:foreignbxxxxxxxxxxxxxxxxx/org.atgrp.meta/self"
    @foreign_feed "at:space/did:plc:foreignbxxxxxxxxxxxxxxxxx/town.delve.space.feed/general"
    @me "did:plc:oauthagentxxxxxxxxxxxxxx"

    setup ctx do
      delve(ctx)
      # This installation's own host, where nothing about the group may go.
      start_group_host(:spec_ours)
      Application.put_env(:at_mcp, :spaces_session_test_member, false)
      Application.put_env(:at_mcp, :spaces_session_test_group_reads, self())

      hosts =
        for name <- [:b, :c], into: %{} do
          ref = :"spec_host_#{name}"
          {:ok, _} = Plug.Cowboy.http(SpecHost, [], port: 0, ref: ref)
          on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
          port = :ranch.get_port(ref)
          {name, %{name: name, port: port, url: "http://localhost:#{port}"}}
        end

      Application.put_env(
        :at_mcp,
        :spaces_session_test_spec_hosts,
        Map.new(hosts, fn {_name, h} -> {h.port, h} end)
      )

      # The group's DID document names host B, and its handle.
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{@foreign => hosts.b.url})

      Application.put_env(:at_mcp, :spaces_session_test_group_handles, %{
        @foreign => "gb.b.test"
      })

      # Host B is on this lane's own private network: the lane's override.
      Application.put_env(:at_mcp, :spaces_allow_http, true)

      on_exit(fn ->
        for k <- [
              :spaces_session_test_member,
              :spaces_session_test_group_reads,
              :spaces_session_test_spec_hosts,
              :spaces_session_test_group_handles,
              :spaces_allow_http
            ],
            do: Application.delete_env(:at_mcp, k)
      end)

      # What the group's spaces hold, as its host serves them through the
      # account's own helper: its profile and policy in meta, and the space
      # index in members.
      write_fixture(ctx, %{
        records: %{
          "#{@foreign_meta}/#{@foreign}/org.atgrp.about/self" => %{
            cid: "bafyabout",
            value: %{displayName: "Group B", description: "On host B"}
          },
          "#{@foreign_meta}/#{@foreign}/org.atgrp.config/self" => %{
            cid: "bafyconfig",
            value: %{joinPolicy: "invite"}
          }
        },
        lists: %{
          "#{@foreign_members} org.atgrp.space" => [
            %{
              collection: "org.atgrp.space",
              rkey: "3kspace",
              cid: "bafyspace",
              value: %{space: @foreign_feed, createdAt: "2026-12-01T00:00:00.000Z"}
            }
          ]
        },
        all: %{@inbox => [inbox_invite(@foreign, %{"message" => "come to B"})]}
      })

      assert {:ok, _} = AtMcp.Effects.login(ctx.effects)
      %{hosts: hosts}
    end

    # The group, a member now: its membership in its members space, and its
    # members space among the account's own.
    defp member_of_b(ctx) do
      write_fixture(ctx, %{
        spaces_list: [@foreign_members],
        records:
          Map.merge(
            Jason.decode!(File.read!(ctx.fixture))["records"],
            %{
              "#{@foreign_members}/#{@foreign}/org.atgrp.membership/#{@me}" => %{
                cid: "bafymembership",
                value: %{roles: ["member"], createdAt: "2026-12-02T00:00:00.000Z"}
              }
            }
          )
      })
    end

    defp spec_calls(acc \\ []) do
      receive do
        {:spec_host, name, method, params} -> spec_calls([{name, method, params} | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "its invite is listed from the inbox as a request; joining, reading, posting, appealing and leaving go to its host, and nothing internal does",
         ctx do
      # Listed from the account's own inbox, named as the group's own
      # records name it, and marked as a request: this account is a member
      # on no group at host B.
      assert {:ok, listed} = AtMcp.Effects.spaces(ctx.effects, :list_group_invites, [])
      assert [invite] = listed.invites
      assert listed.requests == 1
      assert invite.request == true
      assert invite.host == ctx.hosts.b.url
      assert invite.message == "come to B"
      assert invite.group.did == @foreign
      assert invite.group.display_name == "Group B"
      assert invite.group.host_is_ours == false

      {:ok, %{content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond({:ok, listed}, %{}, :invites)

      assert text =~ "A request: from a group host this account isn't a member on"

      # Accepting redeems that invite at host B, with service auth for B.
      assert {:ok, joined} =
               AtMcp.Effects.spaces(ctx.effects, :accept_group_invite, [@foreign])

      assert joined["status"] == "admitted"
      assert joined["confirmed"] == true

      assert [{:b, "org.atgrp.requestJoin", %{"group" => @foreign, "invite" => invite_uri}}] =
               spec_calls()

      assert invite_uri == invite.uri
      assert String.starts_with?(invite_uri, @inbox <> "/" <> @foreign <> "/org.atgrp.invite/")

      member_of_b(ctx)

      # Listed among its groups from its own PDS, with its feed from the
      # group's space index, and where it lives.
      assert {:ok, %{groups: groups}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])

      assert %{feeds: [@foreign_feed], host: host, host_is_ours: false} =
               Enum.find(groups, &(&1.did == @foreign))

      assert host == ctx.hosts.b.url

      # Posting in its feed and reading it are the account's own Spaces
      # calls, through its helper.
      assert {:ok, %{uri: uri}} = AtMcp.Effects.post(ctx.effects, "hello B", space: @foreign_feed)
      assert String.starts_with?(uri, @foreign_feed <> "/" <> @me <> "/")

      write_fixture(ctx, %{all: %{@foreign_feed => [space_record_of(uri, "bafyfake")]}})
      assert {:ok, feed} = AtMcp.Effects.spaces(ctx.effects, :space_feed, [@foreign_feed, nil])
      assert [%{author_did: @me}] = feed.items

      # Its own moderation history there, and an appeal, at host B.
      assert {:ok, %{events: [_]}} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_group_moderation, [@foreign])

      assert {:ok, %{appealed: true}} =
               AtMcp.Effects.spaces(ctx.effects, :appeal_group_moderation, [
                 @foreign,
                 nil,
                 "please"
               ])

      # Leaving tells host B.
      assert {:ok, %{left: true}} = AtMcp.Effects.spaces(ctx.effects, :leave_group, [@foreign])

      calls = spec_calls()
      methods = Enum.map(calls, &elem(&1, 1))
      assert "org.atgrp.mod.querySelfHistory" in methods
      assert "org.atgrp.mod.submitAppeal" in methods
      assert "org.atgrp.leaveGroup" in methods
      assert Enum.all?(calls, &(elem(&1, 0) == :b))

      # Nothing internal reached host B, and this installation's own host
      # was never asked about the group.
      refute Enum.any?(methods, &String.starts_with?(&1, "org.atgrp.internal."))
      refute_received {:group_read, @foreign}
    end

    test "each member call names host B's DID as aud, and the method as lxm", ctx do
      member_of_b(ctx)
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :get_my_group_moderation, [@foreign])

      auth = service_auth_for("org.atgrp.mod.querySelfHistory")
      assert auth["aud"] == "did:web:localhost%3A#{ctx.hosts.b.port}#atgrp"
    end

    test "a host claiming another host's DID never gets a token naming it; a DID whose document names the host is used",
         ctx do
      member_of_b(ctx)

      spec_hosts = fn b ->
        AtMcp.Spaces.GroupHosts.forget_all()

        Application.put_env(
          :at_mcp,
          :spaces_session_test_spec_hosts,
          Map.new([b, ctx.hosts.c], &{&1.port, &1})
        )
      end

      # Host B claims this installation's own host's DID: a token naming it
      # could be replayed there.
      spec_hosts.(Map.put(ctx.hosts.b, :claims, "did:web:groups.test"))
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :get_my_group_moderation, [@foreign])
      auth = service_auth_for("org.atgrp.mod.querySelfHistory")
      assert auth["aud"] == "did:web:localhost%3A#{ctx.hosts.b.port}#atgrp"

      # A did:plc whose document names host B as its service is B's.
      bound = "did:plc:hostbgroupsvcxxxxxxxxxxxx"

      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url,
        bound => ctx.hosts.b.url
      })

      spec_hosts.(Map.put(ctx.hosts.b, :claims, bound))
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :get_my_group_moderation, [@foreign])
      assert service_auth_for("org.atgrp.mod.querySelfHistory")["aud"] == bound <> "#atgrp"

      # One whose document names another host (C) isn't.
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url,
        bound => ctx.hosts.c.url
      })

      spec_hosts.(Map.put(ctx.hosts.b, :claims, bound))
      assert {:ok, _} = AtMcp.Effects.spaces(ctx.effects, :get_my_group_moderation, [@foreign])

      assert service_auth_for("org.atgrp.mod.querySelfHistory")["aud"] ==
               "did:web:localhost%3A#{ctx.hosts.b.port}#atgrp"
    end

    test "a members space it can't read now leaves the group listed, never hidden", ctx do
      member_of_b(ctx)
      write_fixture(ctx, %{deny: [@foreign_members]})

      assert {:ok, %{groups: groups}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])
      assert Enum.any?(groups, &(&1.did == @foreign))
    end

    test "managing it is refused, saying to manage it at its host, and nothing is sent there",
         ctx do
      member_of_b(ctx)

      for {op, args} <- [
            invite_to_group: [@foreign, "did:plc:friendxxxxxxxxxxxxxxxxxx", nil],
            get_join_requests: [@foreign],
            remove_group_member: [@foreign, "did:plc:friendxxxxxxxxxxxxxxxxxx"]
          ] do
        assert {:error, %AtMcp.Effects.Failure{detail: :foreign_group_host, message: message}} =
                 AtMcp.Effects.spaces(ctx.effects, op, args)

        assert message =~ "Manage this group at its host: #{ctx.hosts.b.url}"
      end

      assert spec_calls() == []

      {:ok, %{structuredContent: said}, _} =
        AtMcp.MCP.Tools.respond(
          AtMcp.Effects.spaces(ctx.effects, :get_join_requests, [@foreign]),
          %{}
        )

      assert said.code == "group_on_another_host"
      refute said.message =~ "org.atgrp"
    end

    test "a group that moved is resolved again after its old host refuses, and the call goes to its new host once",
         ctx do
      member_of_b(ctx)
      # Resolved and cached at host B.
      assert {:ok, %{url: b}} = AtMcp.Spaces.GroupHosts.of(@foreign)
      assert b == ctx.hosts.b.url
      # A look within the last minute found it unchanged: the host's own
      # refusal below is still followed at once.
      assert AtMcp.Spaces.GroupHosts.recheck(@foreign) == :same

      # The group moves to host C: its DID document says so, and host B no
      # longer has it.
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.c.url
      })

      Application.put_env(
        :at_mcp,
        :spaces_session_test_spec_hosts,
        Map.new(
          [%{ctx.hosts.b | name: :b} |> Map.put(:gone, true), ctx.hosts.c],
          &{&1.port, &1}
        )
      )

      assert {:ok, %{left: true}} = AtMcp.Effects.spaces(ctx.effects, :leave_group, [@foreign])

      assert [
               {:b, "org.atgrp.leaveGroup", _},
               {:c, "org.atgrp.leaveGroup", %{"group" => @foreign}}
             ] =
               spec_calls()

      assert AtMcp.Spaces.GroupHosts.cached(@foreign) == ctx.hosts.c.url

      # A refusal that doesn't say the group left is not retried elsewhere,
      # even once the group's DID document names another host.
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url
      })

      AtMcp.Spaces.GroupHosts.forget(@foreign)
      assert {:ok, %{url: ^b}} = AtMcp.Spaces.GroupHosts.of(@foreign)

      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.c.url
      })

      Application.put_env(
        :at_mcp,
        :spaces_session_test_spec_hosts,
        Map.new([Map.put(ctx.hosts.b, :refuse, "InvalidSubject"), ctx.hosts.c], &{&1.port, &1})
      )

      assert {:error, _} =
               AtMcp.Effects.spaces(ctx.effects, :report_in_group, [
                 @foreign,
                 "did:plc:friendxxxxxxxxxxxxxxxxxx",
                 "other"
               ])

      refute Enum.any?(spec_calls(), &(elem(&1, 0) == :c))
    end

    test "a group that moves from our host to host B is followed at once when our host refuses it: post, read and list work without waiting",
         ctx do
      group = "did:plc:groupxxxxxxxxxxxxxxxxxxx"
      members = "at:space/#{group}/org.atgrp.members/self"
      feed = "at:space/#{group}/town.delve.space.feed/general"

      # A member of the group on our own host, resolved and cached there.
      Application.put_env(:at_mcp, :spaces_session_test_member, true)
      assert {:ok, %{ours: true}} = AtMcp.Spaces.GroupHosts.of(group)
      assert {:ok, _} = AtMcp.Effects.post(ctx.effects, "before the move", space: feed)

      # As staging run 6 (rd-20261203-0939-l18) went: the join's own check
      # looked the group up again seconds before the move, so the
      # once-a-minute limit is in force when the post after it comes.
      assert AtMcp.Spaces.GroupHosts.recheck(group) == :same

      # `group move` to host B: its DID document names B, our host no
      # longer lists it and refuses it (RepoDeactivated); its records
      # (membership, space index) are served from B now.
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_moved_away) end)
      Application.put_env(:at_mcp, :spaces_session_test_moved_away, [group])
      Application.put_env(:at_mcp, :spaces_session_test_member, false)

      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url,
        group => ctx.hosts.b.url
      })

      write_fixture(ctx, %{
        spaces_list: [members],
        records: %{
          "#{members}/#{group}/org.atgrp.membership/#{@me}" => %{
            cid: "bafymembership",
            value: %{roles: ["member"], createdAt: "2026-12-02T00:00:00.000Z"}
          }
        },
        lists: %{
          "#{members} org.atgrp.space" => [
            %{
              collection: "org.atgrp.space",
              rkey: "3kspace",
              cid: "bafyspace",
              value: %{space: feed, createdAt: "2026-12-01T00:00:00.000Z"}
            }
          ]
        }
      })

      # Still cached at our host: nothing waits for the cache to run out.
      assert AtMcp.Spaces.GroupHosts.cached(group) != ctx.hosts.b.url

      assert {:ok, %{uri: uri}} = AtMcp.Effects.post(ctx.effects, "after the move", space: feed)
      assert String.starts_with?(uri, feed)
      assert AtMcp.Spaces.GroupHosts.cached(group) == ctx.hosts.b.url

      write_fixture(ctx, %{all: %{feed => [space_record_of(uri, "bafyfake")]}})
      assert {:ok, %{items: [_]}} = AtMcp.Effects.spaces(ctx.effects, :space_feed, [feed, nil])

      # get_my_groups, with the group cached at our host again (its DID
      # document read just before the move): listed at B, with its feed,
      # not dropped because our host no longer lists it.
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url,
        group => Application.get_env(:at_mcp, :group_host)
      })

      AtMcp.Spaces.GroupHosts.forget_all()
      assert {:ok, %{ours: true}} = AtMcp.Spaces.GroupHosts.of(group)

      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url,
        group => ctx.hosts.b.url
      })

      assert {:ok, %{groups: groups}} = AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])

      assert %{host: host, host_is_ours: false, feeds: [^feed]} =
               Enum.find(groups, &(&1.did == group))

      assert host == ctx.hosts.b.url

      # The group's details, with it cached at our host and our host
      # refusing it: read from B.
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url,
        group => Application.get_env(:at_mcp, :group_host)
      })

      AtMcp.Spaces.GroupHosts.forget_all()
      assert {:ok, %{ours: true}} = AtMcp.Spaces.GroupHosts.of(group)

      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url,
        group => ctx.hosts.b.url
      })

      assert {:ok, %{"ours" => false, "host" => ^host}} =
               AtMcp.Spaces.group_detail(session_of(), group)

      # Leaving goes to B, never to our host.
      assert {:ok, %{left: true}} = AtMcp.Effects.spaces(ctx.effects, :leave_group, [group])
      assert {:b, "org.atgrp.leaveGroup", %{"group" => ^group}} = List.last(spec_calls())
    end

    test "a group that moved to a host at_mcp can't reach is said as that, never as not a member",
         ctx do
      group = "did:plc:groupxxxxxxxxxxxxxxxxxxx"
      feed = "at:space/#{group}/town.delve.space.feed/general"
      unreachable = "https://10.255.255.1"

      # A member on our host, cached there; then the group moves to a host
      # whose address the guard refuses (or that doesn't answer), so its
      # records can't be read.
      Application.put_env(:at_mcp, :spaces_session_test_member, true)
      assert {:ok, %{ours: true}} = AtMcp.Spaces.GroupHosts.of(group)
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_moved_away) end)
      Application.put_env(:at_mcp, :spaces_session_test_moved_away, [group])
      Application.put_env(:at_mcp, :spaces_session_test_member, false)
      Application.put_env(:at_mcp, :spaces_allow_http, false)

      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => ctx.hosts.b.url,
        group => unreachable
      })

      write_fixture(ctx, %{unreachable: ["at:space/#{group}/org.atgrp.meta/self"]})

      assert {:error, %AtMcp.Effects.Failure{detail: :group_host_unreachable, message: message}} =
               AtMcp.Effects.post(ctx.effects, "after the move", space: feed)

      assert message =~ "couldn't reach the group host of #{group} (#{unreachable})"
      assert message =~ "says nothing about whether this account is a member"
      refute message =~ "isn't a member"

      {:ok, %{structuredContent: said}, _} =
        AtMcp.MCP.Tools.respond(
          AtMcp.Effects.spaces(ctx.effects, :join_group, [group, nil, nil]),
          %{}
        )

      assert said.code == "group_host_unavailable"
      refute said.message =~ "isn't a member"
    end

    test "a group whose host can't be found says so as a refusal, never as one to retry or as not a member",
         ctx do
      # A group DID with no document at its directory.
      gone = "did:plc:groupvanishedxxxxxxxxgone"

      assert {:error,
              %AtMcp.Effects.Failure{kind: :refused, detail: :group_unresolvable, message: m}} =
               AtMcp.Effects.post(ctx.effects, "hello",
                 space: "at:space/#{gone}/town.delve.space.feed/general"
               )

      assert m =~ "couldn't be found"
      refute m =~ "isn't a member"
      refute m =~ "Trying again is safe"

      # A host whose name DNS doesn't have: a refusal too.
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{
        @foreign => "https://no-such-host.invalid"
      })

      assert {:error, %AtMcp.Effects.Failure{kind: :refused, message: m2}} =
               AtMcp.Effects.spaces(ctx.effects, :join_group, [@foreign, nil, nil])

      refute m2 =~ "Trying again is safe"
      refute m2 =~ "isn't a member"
    end

    test "a group on our host this account isn't in stays cached there: looking it up again can't lose the host, and happens at most once a minute",
         ctx do
      group = "did:plc:groupxxxxxxxxxxxxxxxxxxx"
      feed = "at:space/#{group}/town.delve.space.feed/general"
      ours = Application.get_env(:at_mcp, :group_host)
      Application.put_env(:at_mcp, :spaces_session_test_member, false)
      assert {:ok, %{url: ^ours}} = AtMcp.Spaces.GroupHosts.of(group)

      # The directory fails while the check looks again: the cached host
      # stays, and the answer is a plain "not a member", not "unknown".
      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_plc_down) end)
      Application.put_env(:at_mcp, :spaces_session_test_plc_down, [group])

      for _ <- 1..2 do
        assert {:error, %AtMcp.Effects.Failure{detail: :not_a_member}} =
                 AtMcp.Effects.post(ctx.effects, "hello", space: feed)

        assert AtMcp.Spaces.GroupHosts.cached(group) == ours
      end

      # The directory back, naming another host: within the minute it isn't
      # asked again, so nothing moves yet.
      Application.delete_env(:at_mcp, :spaces_session_test_plc_down)
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{group => ctx.hosts.b.url})
      assert AtMcp.Spaces.GroupHosts.recheck(group) == :same
      assert AtMcp.Spaces.GroupHosts.cached(group) == ours

      # A forced look (the account's own listing names the group, or our
      # host refused it) has a floor of its own: one directory read per
      # group every 5 seconds at most.
      AtMcp.Spaces.GroupHosts.forget_all()
      Application.delete_env(:at_mcp, :spaces_session_test_plc_down)
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{})
      assert {:ok, %{url: ^ours}} = AtMcp.Spaces.GroupHosts.of(group)
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{group => ctx.hosts.b.url})
      Application.put_env(:at_mcp, :spaces_session_test_plc_down, [group])
      assert AtMcp.Spaces.GroupHosts.recheck(group, force: true) == :same
      Application.delete_env(:at_mcp, :spaces_session_test_plc_down)
      assert AtMcp.Spaces.GroupHosts.recheck(group, force: true) == :same
      assert AtMcp.Spaces.GroupHosts.cached(group) == ours
      Application.put_env(:at_mcp, :spaces_session_test_group_hosts, %{})
    end

    test "get_group_members lists a group on our host as before, and refuses one on another host with nothing sent",
         ctx do
      # Our host: its own member list, as before per-group hosts.
      Application.put_env(:at_mcp, :spaces_session_test_members_by_group, %{
        "did:plc:groupxxxxxxxxxxxxxxxxxxx" => [{@me, ["member"]}]
      })

      on_exit(fn -> Application.delete_env(:at_mcp, :spaces_session_test_members_by_group) end)

      assert {:ok, %{count: 1, members: [%{did: @me}]}} =
               AtMcp.Effects.spaces(ctx.effects, :get_group_members, [
                 "did:plc:groupxxxxxxxxxxxxxxxxxxx"
               ])

      # Host B: its members are listed only through group-host's own
      # method, which at_mcp calls on its own host alone.
      member_of_b(ctx)
      _ = spec_calls()

      assert {:error, %AtMcp.Effects.Failure{detail: :foreign_group_host} = refused} =
               AtMcp.Effects.spaces(ctx.effects, :get_group_members, [@foreign])

      assert spec_calls() == []

      {:ok, %{structuredContent: said}, _} = AtMcp.MCP.Tools.respond({:error, refused}, %{})
      assert said.code == "group_on_another_host"
      assert said.message =~ ctx.hosts.b.url

      # Through the tool itself, as a program calls it: a read asked for
      # json carries its refusal's code (in text, the default, a read
      # answers in words alone, decisions.md), and still nothing reaches
      # host B.
      assert {:ok, result, _} =
               AtMcp.MCP.Server.handle_call_tool(
                 "get_group_members",
                 %{"group" => @foreign, "format" => "json"},
                 %{effects: ctx.effects}
               )

      assert result[:isError]
      assert result.structuredContent.code == "group_on_another_host"
      assert spec_calls() == []
    end

    test "a group with no General says so: get_my_groups shows no feed, and reading one says what the group has",
         ctx do
      member_of_b(ctx)
      write_fixture(ctx, %{lists: %{"#{@foreign_members} org.atgrp.space" => []}})

      assert {:ok, %{groups: groups} = page} =
               AtMcp.Effects.spaces(ctx.effects, :get_my_groups, [])

      assert %{feeds: []} = Enum.find(groups, &(&1.did == @foreign))

      {:ok, %{content: [%{text: text}]}, _} =
        AtMcp.MCP.Tools.respond({:ok, page}, %{}, :groups)

      assert text =~ "No feed: this group, on another host"

      assert {:error, %AtMcp.Effects.Failure{detail: :no_such_space, message: message}} =
               AtMcp.Effects.spaces(ctx.effects, :space_feed, [@foreign_feed, nil])

      assert message =~ "Group B lists no feed or other space for its members"
    end

    test "without the lane's override, a group whose host is http or private is never fetched",
         ctx do
      Application.put_env(:at_mcp, :spaces_allow_http, false)

      assert {:error,
              %AtMcp.Effects.Failure{
                kind: :refused,
                detail: :host_refused,
                message: message
              }} = refused = AtMcp.Effects.spaces(ctx.effects, :join_group, [@foreign, nil, nil])

      assert message =~ "https from public addresses only"
      assert spec_calls() == []

      # Said with the guard's own code, never as the account's service's
      # answer, and not to be retried (#473).
      {:ok, %{structuredContent: said, content: [%{text: text} | _]}, _} =
        AtMcp.MCP.Tools.respond(refused, %{})

      assert said.code == "host_refused"
      assert said.retry == "no"
      refute text =~ "the account's service answered"

      # Its invite is still listed, as a request whose host couldn't be used.
      assert {:ok, %{invites: [invite]}} =
               AtMcp.Effects.spaces(ctx.effects, :list_group_invites, [])

      assert invite.request == true
      assert spec_calls() == []
    end
  end

  # The URLs of the requests sent so far, taken from the mailbox.
  defp request_urls(acc \\ []) do
    receive do
      {:request, _method, url, _auth, _dpop} -> request_urls([url | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
