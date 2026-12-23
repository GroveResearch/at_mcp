defmodule AtMcp.SettingsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  # A release reads config/runtime.exs at boot; this is that read, given only
  # the variables a test names.
  defp boot(env) do
    saved =
      for {name, value} <- System.get_env(), name =~ ~r/^(AT_MCP|BLUESKY)_/, do: {name, value}

    Enum.each(saved, fn {name, _} -> System.delete_env(name) end)
    System.put_env(env)

    try do
      Config.Reader.read!("config/runtime.exs", env: :prod)[:at_mcp]
    after
      Enum.each(env, fn {name, _} -> System.delete_env(name) end)
      System.put_env(saved)
    end
  end

  test "with nothing set, every setting has its default" do
    config = boot(%{})
    assert config[:mcp_port] == 4400
    assert config[:notifications_enabled] == true
    assert config[:jetstream_enabled] == false
    assert {"AT_MCP_DELIVERY_TOKEN", "unset", :default} in config[:settings]
  end

  test "AT_MCP_GROUP_HOST defaults to the network's group host, and a setting wins" do
    # delve's own, with the setting unset: the group tools have a host.
    delve = boot(%{"AT_MCP_NETWORK" => "delve"})
    assert delve[:group_host] == "https://groups.delve.town"

    assert {"AT_MCP_GROUP_HOST", "https://groups.delve.town", :default} in delve[:settings]

    # An explicit setting wins, on delve as anywhere.
    assert boot(%{
             "AT_MCP_NETWORK" => "delve",
             "AT_MCP_GROUP_HOST" => "https://groups.example"
           })[:group_host] == "https://groups.example"

    # Bluesky names none.
    assert boot(%{})[:group_host] == nil
    assert boot(%{"AT_MCP_NETWORK" => "bluesky"})[:group_host] == nil

    assert boot(%{"AT_MCP_GROUP_HOST" => "https://groups.example"})[:group_host] ==
             "https://groups.example"
  end

  test "AT_MCP_TOOL_HEADER: unset or empty is on; false or 0 turns it off" do
    assert boot(%{})[:tool_header] == true
    assert boot(%{"AT_MCP_TOOL_HEADER" => ""})[:tool_header] == true
    assert boot(%{"AT_MCP_TOOL_HEADER" => "false"})[:tool_header] == false
    assert boot(%{"AT_MCP_TOOL_HEADER" => "0"})[:tool_header] == false
    assert boot(%{"AT_MCP_TOOL_HEADER" => "true"})[:tool_header] == true
  end

  test "AT_MCP_WEB_ORIGIN names the web app's origin; unset, the network's own" do
    assert boot(%{})[:web_origin] == nil

    assert boot(%{"AT_MCP_WEB_ORIGIN" => "https://staging.app.example/"})[:web_origin] ==
             "https://staging.app.example"

    assert boot(%{"AT_MCP_WEB_ORIGIN" => "http://localhost:3000"})[:web_origin] ==
             "http://localhost:3000"

    for bad <- ["https://app.example/agents", "app.example", "https://app.example/?x=1"] do
      error = assert_raise ArgumentError, fn -> boot(%{"AT_MCP_WEB_ORIGIN" => bad}) end
      assert error.message =~ "AT_MCP_WEB_ORIGIN must be an http or https origin"
    end

    # http only on this machine: the setup link's fragment carries the key's proof.
    for ok <- ["http://127.0.0.1:8100", "http://[::1]:8100", "http://app.localhost"] do
      assert boot(%{"AT_MCP_WEB_ORIGIN" => ok})[:web_origin] == ok
    end

    for plain <- ["http://app.example", "http://10.0.0.5:3000", "http://localhost.example"] do
      error = assert_raise ArgumentError, fn -> boot(%{"AT_MCP_WEB_ORIGIN" => plain}) end
      assert error.message =~ "https, or http only for localhost or a loopback address"
    end

    AtMcp.Test.Settings.put(web_origin: nil)
    default = AtMcp.Network.web_origin()
    assert String.starts_with?(default, "https://")
    AtMcp.Test.Settings.put(web_origin: "https://staging.app.example")
    assert AtMcp.Network.web_origin() == "https://staging.app.example"
  end

  test "AT_MCP_APPVIEW takes a did:web DID; unset, it is decided at start" do
    assert boot(%{})[:appview_setting] == nil

    assert boot(%{"AT_MCP_APPVIEW" => "did:web:api.staging.example"})[:appview_setting] ==
             "did:web:api.staging.example"

    for bad <- ["https://api.staging.example", "did:plc:abc", "api.staging.example"] do
      error = assert_raise ArgumentError, fn -> boot(%{"AT_MCP_APPVIEW" => bad}) end
      assert error.message =~ "AT_MCP_APPVIEW must be a did:web DID"
    end
  end

  # #473: the PLC directory and group host are trusted by name, so Elixir
  # and the helper's URL parser must agree on their host.
  test "a trusted host's URL with a backslash or user info refuses to start" do
    for name <- ["AT_MCP_PLC_URL", "AT_MCP_GROUP_HOST"],
        value <- ["https://plc.directory\\@evil.example", "https://u:p@plc.directory"] do
      error = assert_raise ArgumentError, fn -> boot(%{name => value}) end
      assert error.message =~ "#{name} must be an http or https URL without a backslash"
    end

    assert boot(%{"AT_MCP_PLC_URL" => "https://plc.example:8443"})[:plc_url] ==
             "https://plc.example:8443"
  end

  test "AT_MCP_TOWN_PDS_URL is an origin, and needs the DID it goes with" do
    did = %{"AT_MCP_TOWN_PDS_DID" => "did:web:localhost"}
    url = &Map.put(did, "AT_MCP_TOWN_PDS_URL", &1)
    assert boot(url.("http://localhost:2583/"))[:town_pds_url] == "http://localhost:2583"
    assert boot(url.("https://town.example"))[:town_pds_url] == "https://town.example"

    for bad <- [
          "http://town.example",
          "https://town.example/p",
          "https://town.example?x=1",
          "https://town.example#x",
          "https://a:b@town.example",
          "https://town.example\\@other.example",
          "ftp://town.example"
        ] do
      assert_raise ArgumentError, ~r/AT_MCP_TOWN_PDS_URL must be/, fn -> boot(url.(bad)) end
    end

    assert_raise ArgumentError, ~r/needs AT_MCP_TOWN_PDS_DID/, fn ->
      boot(%{"AT_MCP_TOWN_PDS_URL" => "http://localhost:2583"})
    end

    # The DID alone is a staging lane's.
    assert boot(did)[:town_pds_did] == "did:web:localhost"
  end

  test "a bad value refuses to start, naming the variable" do
    error = assert_raise ArgumentError, fn -> boot(%{"AT_MCP_WRITE_LIMIT" => "ten"}) end
    assert error.message =~ "AT_MCP_WRITE_LIMIT must be a positive integer"
  end

  test "the wake command's inherited names are variable names, none of them where at_mcp keeps a credential" do
    assert boot(%{})[:wake][:env] == []

    assert boot(%{"AT_MCP_WAKE_ENV" => "XDG_RUNTIME_DIR, AGENT_HOME"})[:wake][:env] == [
             "XDG_RUNTIME_DIR",
             "AGENT_HOME"
           ]

    for listed <- ~w(AT_MCP_APP_PASSWORD BLUESKY_APP_PASSWORD RELEASE_COOKIE) do
      error =
        assert_raise ArgumentError, fn -> boot(%{"AT_MCP_WAKE_ENV" => "LC_ALL," <> listed}) end

      assert error.message =~ "AT_MCP_WAKE_ENV must be names other than at_mcp's own settings"
    end

    assert_raise ArgumentError, fn -> boot(%{"AT_MCP_WAKE_ENV" => "not-a-name"}) end
  end

  test "an unknown AT_MCP_ variable refuses to start, suggesting the closest setting" do
    error = assert_raise ArgumentError, fn -> boot(%{"AT_MCP_WRITE_LIMT" => "4"}) end
    assert error.message =~ "AT_MCP_WRITE_LIMT is not an AtMcp setting"
    assert error.message =~ "did you mean AT_MCP_WRITE_LIMIT?"
  end

  test "an old account variable still works, with a warning, and a secret is never shown" do
    env = %{"BLUESKY_HANDLE" => "agent.test", "AT_MCP_APP_PASSWORD" => "private-fixture"}

    stderr =
      capture_io(:stderr, fn ->
        config = boot(env)

        assert config[:env_accounts][:default] == [
                 handle: "agent.test",
                 password: "private-fixture"
               ]

        assert {"AT_MCP_HANDLE", "agent.test", "BLUESKY_HANDLE"} in config[:settings]
        assert {"AT_MCP_APP_PASSWORD", "set", "AT_MCP_APP_PASSWORD"} in config[:settings]
        refute inspect(config[:settings]) =~ "private-fixture"
      end)

    assert stderr =~ "BLUESKY_HANDLE is deprecated; rename it AT_MCP_HANDLE"
  end
end
