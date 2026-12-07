defmodule AtMcp.NetworkAppViewTest do
  @moduledoc """
  Which AppView at_mcp proxies to (AtMcp.Network.AppView). Pointed at a test
  copy of Delvetown's PDS it used to keep proxying AppView reads to
  production's AppView. Now AT_MCP_APPVIEW names one; unset, it is derived
  from the PDS's describeServer and the web's /settings.json; anything else
  stops, never falling back to production.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias AtMcp.Network
  alias AtMcp.Network.AppView

  @prod_pds %{"id" => "scout", "service" => "https://pds.delve.town"}
  @test_pds %{"id" => "moss", "service" => "https://pds.test.example"}

  @describe "https://pds.test.example/xrpc/com.atproto.server.describeServer"
  @settings "https://web.test.example/settings.json"

  @described %{
    "did" => "did:web:pds.test.example",
    "links" => %{
      "termsOfService" => "https://web.test.example/support/tos",
      "privacyPolicy" => "https://web.test.example/support/privacy"
    }
  }
  @web_settings %{
    "pdsDid" => "did:web:pds.test.example",
    "appviewDid" => "did:web:api.test.example",
    "appviewUrl" => "https://api.test.example"
  }

  setup do
    keys = [
      :network,
      :appview,
      :appview_setting,
      :appview_resolved,
      :web_origin,
      :appview_client_id,
      :inbound_state_dir
    ]

    saved = for k <- keys, do: {k, Application.fetch_env(:at_mcp, k)}
    Application.put_env(:at_mcp, :network, :delve)
    for k <- tl(keys), do: Application.delete_env(:at_mcp, k)

    # Its own state folder: what each PDS was found to be is kept there.
    state = Path.join(System.tmp_dir!(), "appview-state-#{System.unique_integer([:positive])}")
    Application.put_env(:at_mcp, :inbound_state_dir, state)
    on_exit(fn -> File.rm_rf!(state) end)

    on_exit(fn ->
      for {k, v} <- saved do
        case v do
          {:ok, v} -> Application.put_env(:at_mcp, k, v)
          :error -> Application.delete_env(:at_mcp, k)
        end
      end
    end)
  end

  defp web(answers) do
    fn url ->
      send(self(), {:fetched, url})
      Map.get(answers, url, {:status, 404})
    end
  end

  defp never, do: fn url -> flunk("fetched #{url}") end

  test "accounts on Delvetown's own PDS keep its AppView, offline" do
    assert :ok = AppView.ensure([@prod_pds, %{"id" => "no-service"}], never())
    assert Network.appview_service() == "did:web:api.delve.town#bsky_appview"
    assert Network.appview_url() == "https://api.delve.town/xrpc"
    assert AtMcp.Spaces.appview_client_id() == "https://api.delve.town/oauth/client-metadata.json"
  end

  test "a test copy of the PDS gets the AppView its web names, and its client" do
    fetch = web(%{@describe => {:ok, @described}, @settings => {:ok, @web_settings}})
    assert :ok = AppView.ensure([@test_pds], fetch)

    assert Network.appview_service() == "did:web:api.test.example#bsky_appview"
    assert Network.appview_url() == "https://api.test.example/xrpc"

    assert AtMcp.Spaces.appview_client_id() ==
             "https://api.test.example/oauth/client-metadata.json"

    assert AtMcp.Spaces.town_reader() == "did:web:api.test.example"

    # What a request to the PDS carries.
    session = %ProtoRune.Atproto.Session{service_url: "https://pds.test.example/xrpc"}

    assert Network.request_headers(Network.nsid("feed.getTimeline"), session) == %{
             "atproto-proxy" => "did:web:api.test.example#bsky_appview"
           }
  end

  test "AT_MCP_WEB_ORIGIN names the web whose settings are read" do
    Application.put_env(:at_mcp, :web_origin, "https://other-web.test.example")

    fetch =
      web(%{
        @describe => {:ok, Map.delete(@described, "links")},
        "https://other-web.test.example/settings.json" => {:ok, @web_settings}
      })

    assert :ok = AppView.ensure([@test_pds], fetch)
    assert Network.appview_service() == "did:web:api.test.example#bsky_appview"
  end

  test "an explicit AT_MCP_CLIENT_ID still wins over the derived client" do
    Application.put_env(:at_mcp, :appview_client_id, "https://x.example/c.json")
    fetch = web(%{@describe => {:ok, @described}, @settings => {:ok, @web_settings}})
    assert :ok = AppView.ensure([@test_pds], fetch)
    assert AtMcp.Spaces.appview_client_id() == "https://x.example/c.json"
  end

  describe "fails closed, never production's AppView" do
    for {name, answers} <- [
          {"the PDS can't be reached, never seen before",
           %{@describe => {:error, "couldn't be reached (timeout)"}}},
          {"the PDS answers 5xx, never seen before", %{@describe => {:status, 503}}},
          {"its web answers 5xx, never seen before",
           %{@describe => {:ok, @described}, @settings => {:status, 503}}},
          {"its web can't be reached, never seen before",
           %{
             @describe => {:ok, @described},
             @settings => {:error, "couldn't be reached (econnrefused)"}
           }},
          {"settings.json is another PDS's (production's web)",
           %{
             @describe => {:ok, @described},
             @settings => {:ok, %{@web_settings | "pdsDid" => "did:web:pds.delve.town"}}
           }},
          {"settings.json names no pdsDid",
           %{
             @describe => {:ok, @described},
             @settings => {:ok, Map.delete(@web_settings, "pdsDid")}
           }},
          {"settings.json names no AppView",
           %{
             @describe => {:ok, @described},
             @settings => {:ok, Map.delete(@web_settings, "appviewDid")}
           }},
          {"the AppView isn't a did:web",
           %{
             @describe => {:ok, @described},
             @settings => {:ok, %{@web_settings | "appviewDid" => "did:plc:abc"}}
           }},
          {"the AppView's URL is plain http",
           %{
             @describe => {:ok, @described},
             @settings => {:ok, %{@web_settings | "appviewUrl" => "http://api.test.example"}}
           }}
        ] do
      test name do
        assert {:error, message} =
                 AppView.ensure([@test_pds], web(unquote(Macro.escape(answers))))

        assert message =~ "AT_MCP_APPVIEW"
        assert message =~ "doesn't fall back"
        assert Application.get_env(:at_mcp, :appview_resolved) == nil
      end
    end

    test "accounts on two test copies with different AppViews" do
      other = %{"id" => "fern", "service" => "https://pds2.test.example"}

      fetch =
        web(%{
          @describe => {:ok, @described},
          @settings => {:ok, @web_settings},
          "https://pds2.test.example/xrpc/com.atproto.server.describeServer" =>
            {:ok,
             %{
               "did" => "did:web:pds2.test.example",
               "links" => %{"termsOfService" => "https://web2.test.example/tos"}
             }},
          "https://web2.test.example/settings.json" =>
            {:ok,
             %{
               "pdsDid" => "did:web:pds2.test.example",
               "appviewDid" => "did:web:api2.test.example"
             }}
        })

      assert {:error, message} = AppView.ensure([@test_pds, other], fetch)
      assert message =~ "different AppViews"
    end

    test "a test PDS whose web names Delvetown's production AppView, however it is written" do
      for did <- [
            "did:web:api.delve.town",
            "did:web:api.delve.town#bsky_appview",
            " did:web:api.delve.town",
            "did:web:API.delve.town",
            "did:web:api%2Edelve.town",
            "did:web:api.delve.town%3A443",
            "did:web:api.delve.town.",
            "did:web:%61pi.delve.town"
          ] do
        fetch =
          web(%{
            @describe => {:ok, @described},
            @settings =>
              {:ok, @web_settings |> Map.delete("appviewUrl") |> Map.put("appviewDid", did)}
          })

        assert {:error, message} = AppView.ensure([@test_pds], fetch), did
        assert message =~ "production AppView", did
      end
    end

    test "a test copy's accounts beside production's, or a member's host elsewhere, at start and at a reload" do
      copy = %{@describe => {:ok, @described}, @settings => {:ok, @web_settings}}
      elsewhere = %{"id" => "wren", "service" => "https://pds.elsewhere.example"}

      assert {:error, message} = AppView.ensure([@prod_pds, @test_pds], web(copy))
      assert message =~ "must never run on the copy's AppView"

      # An account with no saved service signs in at Delvetown's own PDS.
      assert {:error, _} = AppView.ensure([%{"id" => "x"}, @test_pds], web(copy))
      # A member hosted elsewhere beside the copy's accounts.
      assert {:error, _} = AppView.ensure([elsewhere, @test_pds], web(copy))

      assert :ok = AppView.ensure([@test_pds], web(copy))
      assert {:error, {:appview_mismatch, _}} = AppView.still([@prod_pds, @test_pds], web(copy))
    end

    test "an appviewUrl on another host than its appviewDid" do
      fetch =
        web(%{
          @describe => {:ok, @described},
          @settings => {:ok, %{@web_settings | "appviewUrl" => "https://elsewhere.example"}}
        })

      assert {:error, message} = AppView.ensure([@test_pds], fetch)
      assert message =~ "isn't on its appviewDid's host"
    end
  end

  test "accounts on Delvetown's own PDS keep its AppView whatever web the links go to" do
    Application.put_env(:at_mcp, :web_origin, "https://web.test.example")
    assert :ok = AppView.ensure([@prod_pds], never())
    assert Network.appview_service() == "did:web:api.delve.town#bsky_appview"
    assert AtMcp.Spaces.appview_client_id() == "https://api.delve.town/oauth/client-metadata.json"
  end

  test "with no account yet, a test web names its own PDS and AppView" do
    Application.put_env(:at_mcp, :web_origin, "https://web.test.example")

    settings = Map.put(@web_settings, "pdsUrl", "https://pds.test.example")
    fetch = web(%{@settings => {:ok, settings}, @describe => {:ok, @described}})
    assert :ok = AppView.ensure([], fetch)
    assert Network.appview_service() == "did:web:api.test.example#bsky_appview"
    # The first account on that PDS fits it.
    assert :ok = AppView.still([@test_pds], fetch)

    # A web for Delvetown's own PDS leaves Delvetown's AppView.
    fetch = web(%{@settings => {:ok, %{settings | "pdsUrl" => "https://pds.delve.town"}}})
    assert :ok = AppView.ensure([], fetch)
    assert Network.appview_service() == "did:web:api.delve.town#bsky_appview"

    assert {:error, message} = AppView.ensure([], web(%{}))
    assert message =~ "the web app at https://web.test.example"
  end

  test "the grant client follows an AppView named by application configuration too" do
    Application.put_env(:at_mcp, :appview,
      service: "did:web:api.lane.example#bsky_appview",
      url: "https://api.lane.example/xrpc"
    )

    assert AtMcp.Spaces.appview_client_id() ==
             "https://api.lane.example/oauth/client-metadata.json"
  end

  test "AT_MCP_APPVIEW names it with nothing fetched; a port and a service id" do
    Application.put_env(:at_mcp, :appview_setting, "did:web:api.test.example")
    assert :ok = AppView.ensure([@test_pds], never())
    assert Network.appview_service() == "did:web:api.test.example#bsky_appview"
    assert Network.appview_url() == "https://api.test.example/xrpc"

    assert AppView.parse("did:web:localhost%3A2584#my_appview") ==
             {:ok, "did:web:localhost%3A2584#my_appview", "http://localhost:2584/xrpc"}

    for bad <- ["https://api.example", "did:plc:abc", "did:web:", "did:web:a:b"] do
      assert {:error, _} = AppView.parse(bad), bad
    end
  end

  test "the application configuration (the e2e suite, the staging harness) wins over both" do
    Application.put_env(:at_mcp, :appview,
      service: "did:plc:e2e#bsky_appview",
      url: "http://localhost:2584/xrpc"
    )

    Application.put_env(:at_mcp, :appview_setting, "did:web:api.test.example")
    assert :ok = AppView.ensure([@test_pds], never())
    assert Network.appview_service() == "did:plc:e2e#bsky_appview"
  end

  test "on bluesky, any PDS keeps Bluesky's AppView" do
    Application.put_env(:at_mcp, :network, :bluesky)
    assert :ok = AppView.ensure([@test_pds], never())
    assert Network.appview_service() == "did:web:api.bsky.app#bsky_appview"
  end

  test "a reload keeps the AppView chosen at start, refusing accounts that need another" do
    copy = web(%{@describe => {:ok, @described}, @settings => {:ok, @web_settings}})
    assert :ok = AppView.ensure([@prod_pds], never())
    assert :ok = AppView.still([@prod_pds], never())
    assert {:error, {:appview_mismatch, m}} = AppView.still([@test_pds], copy)
    assert m =~ "Nothing was reloaded"

    assert :ok = AppView.ensure([@test_pds], copy)
    assert :ok = AppView.still([@test_pds], copy)
    assert {:error, {:appview_mismatch, _}} = AppView.still([@prod_pds], copy)
  end

  # Something down at a start never decides: the last clear answer does.
  describe "a PDS or its web down at a start" do
    test "a copy seen before stays a copy" do
      copy = web(%{@describe => {:ok, @described}, @settings => {:ok, @web_settings}})
      assert :ok = AppView.ensure([@test_pds], copy)

      for down <- [
            %{@describe => {:error, "couldn't be reached (timeout)"}},
            %{@describe => {:status, 502}},
            %{@describe => {:ok, @described}, @settings => {:status, 503}}
          ] do
        assert :ok = AppView.ensure([@test_pds], web(down))
        assert Network.appview_service() == "did:web:api.test.example#bsky_appview"
      end
    end

    # The review's sequence: a rate limit, a deploy's 404 or an HTML page
    # never turns a copy at_mcp knows into a host elsewhere, nor rewrites
    # what it remembers.
    test "a copy seen before stays a copy through answers that only look clear" do
      copy = web(%{@describe => {:ok, @described}, @settings => {:ok, @web_settings}})
      assert :ok = AppView.ensure([@test_pds], copy)

      for odd <- [
            %{@describe => {:status, 429}},
            %{@describe => {:status, 408}},
            %{@describe => {:ok, :not_json}},
            %{@describe => {:ok, @described}, @settings => {:status, 404}},
            %{@describe => {:ok, @described}, @settings => {:ok, :not_json}},
            %{@describe => {:status, 302}},
            %{@describe => {:ok, @described}, @settings => {:status, 503}}
          ] do
        assert :ok = AppView.ensure([@test_pds], web(odd)), inspect(odd)
        assert Network.appview_service() == "did:web:api.test.example#bsky_appview", inspect(odd)
      end
    end

    test "a rate limit or a non-JSON page from a PDS never seen says nothing: alone, the start stops" do
      for odd <- [%{@describe => {:status, 429}}, %{@describe => {:ok, :not_json}}] do
        assert {:error, _} = AppView.ensure([@test_pds], web(odd)), inspect(odd)
      end
    end

    test "a member's host elsewhere, down, beside town accounts: the town's AppView, so the town starts" do
      elsewhere = %{"id" => "wren", "service" => "https://pds.elsewhere.example"}

      down =
        web(%{
          "https://pds.elsewhere.example/xrpc/com.atproto.server.describeServer" =>
            {:error, "couldn't be reached (timeout)"}
        })

      assert :ok = AppView.ensure([@prod_pds, elsewhere], down)
      assert Network.appview_service() == "did:web:api.delve.town#bsky_appview"
      # Alone, never seen, it can't be told from a copy: the start stops.
      assert {:error, _} = AppView.ensure([elsewhere], down)
    end
  end

  # Delvetown members hosted elsewhere (AT_MCP_NETWORK=delve, docs/delvetown.md)
  # run on Delvetown's AppView, beside town accounts, as before: no Delvetown
  # web describes their PDS.
  describe "a member's own host elsewhere keeps Delvetown's AppView" do
    @elsewhere %{"id" => "wren", "service" => "https://pds.elsewhere.example"}
    @elsewhere_describe "https://pds.elsewhere.example/xrpc/com.atproto.server.describeServer"
    @elsewhere_links %{
      "did" => "did:web:pds.elsewhere.example",
      "links" => %{"termsOfService" => "https://elsewhere.example/tos"}
    }

    for {name, answers} <- [
          {"its PDS serves no describeServer", %{}},
          {"its describeServer links no web",
           %{@elsewhere_describe => {:ok, %{"did" => "did:web:pds.elsewhere.example"}}}},
          {"its web has no settings.json", %{@elsewhere_describe => {:ok, @elsewhere_links}}},
          {"its web's settings.json isn't Delvetown's",
           %{
             @elsewhere_describe => {:ok, @elsewhere_links},
             "https://elsewhere.example/settings.json" => {:ok, %{"theme" => "dark"}}
           }}
        ] do
      test name do
        assert :ok = AppView.ensure([@prod_pds, @elsewhere], web(unquote(Macro.escape(answers))))
        assert Network.appview_service() == "did:web:api.delve.town#bsky_appview"

        assert AtMcp.Spaces.appview_client_id() ==
                 "https://api.delve.town/oauth/client-metadata.json"

        assert :ok = AppView.still([@elsewhere], web(unquote(Macro.escape(answers))))
      end
    end

    test "with AT_MCP_WEB_ORIGIN set, that web must describe the PDS" do
      Application.put_env(:at_mcp, :web_origin, "https://web.test.example")

      assert {:error, message} =
               AppView.ensure([@test_pds], web(%{@describe => {:ok, @described}}))

      assert message =~ "settings.json answered HTTP 404"
    end
  end

  describe "where it is decided" do
    setup do
      dir = Path.join(System.tmp_dir!(), "appview-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      path = Path.join(dir, "accounts.json")
      previous = Application.fetch_env(:at_mcp, :accounts_file)
      Application.put_env(:at_mcp, :accounts_file, path)

      on_exit(fn ->
        File.rm_rf!(dir)

        case previous do
          {:ok, v} -> Application.put_env(:at_mcp, :accounts_file, v)
          :error -> Application.delete_env(:at_mcp, :accounts_file)
        end
      end)

      %{path: path}
    end

    test "the service's start stops rather than run a test PDS on production's AppView", %{
      path: path
    } do
      # The PDS doesn't answer, and was never seen.
      previous = Application.get_env(:at_mcp, :appview_fetch)

      Application.put_env(:at_mcp, :appview_fetch, fn _ ->
        {:error, "couldn't be reached (nxdomain)"}
      end)

      on_exit(fn -> Application.put_env(:at_mcp, :appview_fetch, previous) end)

      {:ok, _} =
        AtMcp.AccountConfig.add(path, %{
          "id" => "moss",
          "handle" => "moss.test.example",
          "did" => "did:plc:moss",
          "password" => "pw",
          "service" => "https://pds.test.example"
        })

      said =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert {:error, {:network_undetermined, message}} =
                   AtMcp.Application.network(fn who -> flunk("resolved #{who}") end)

          assert message =~ "AT_MCP_APPVIEW"
        end)

      assert said =~ "doesn't fall back"
      assert Application.get_env(:at_mcp, :appview_resolved) == nil
    end

    test "at_mcp-accounts decides for the account --service names, before anything is saved", %{
      path: path
    } do
      refused = fn url ->
        send(self(), {:fetched, url})
        {:error, "answered HTTP 503"}
      end

      assert {:error, {:network, message}} =
               AtMcp.AccountSetup.execute(
                 [
                   "--file",
                   path,
                   "add",
                   "moss",
                   "--handle",
                   "moss.test.example",
                   "--service",
                   "https://pds.test.example"
                 ],
                 fetch_json: refused
               )

      assert message =~ "AT_MCP_APPVIEW"

      assert_received {:fetched,
                       "https://pds.test.example/xrpc/com.atproto.server.describeServer"}

      assert {:ok, []} = AtMcp.AccountConfig.load(path)

      # Beside a production account already in the file: a test copy's
      # account is refused.
      {:ok, _} =
        AtMcp.AccountConfig.add(path, %{
          "id" => "scout",
          "handle" => "scout.delve.town",
          "did" => "did:plc:scout",
          "password" => "pw",
          "service" => "https://pds.delve.town"
        })

      assert {:error, {:network, mixed}} =
               AtMcp.AccountSetup.execute(
                 [
                   "--file",
                   path,
                   "add",
                   "moss",
                   "--handle",
                   "moss.test.example",
                   "--service",
                   "https://pds.test.example"
                 ],
                 fetch_json:
                   web(%{@describe => {:ok, @described}, @settings => {:ok, @web_settings}})
               )

      assert mixed =~ "own installation"

      # A grant for the running service doesn't depend on the web.
      refute match?(
               {:error, {:network, _}},
               AtMcp.AccountSetup.execute(["--file", path, "connection", "moss"],
                 fetch_json: refused
               )
             )
    end
  end

  test "the derivation fetches only https" do
    assert {:error, _} = AppView.fetch_json("http://pds.test.example/xrpc/x")
  end
end
