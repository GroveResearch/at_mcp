defmodule AtMcp.SpacesHelperConfigTest do
  # Changes the application's :plc_url, so not async.
  use ExUnit.Case, async: false

  alias AtMcp.Spaces.Helper

  setup do
    previous = Application.fetch_env(:at_mcp, :plc_url)
    dir = Path.join(System.tmp_dir!(), "helper-config-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      File.rm_rf!(dir)

      case previous do
        {:ok, value} -> Application.put_env(:at_mcp, :plc_url, value)
        :error -> Application.delete_env(:at_mcp, :plc_url)
      end
    end)

    %{dir: dir}
  end

  # #473: with AT_MCP_PLC_URL unset, the helper resolves with the default
  # PLC directory, so its guard must trust that directory by name too, or a
  # box whose DNS answers fake IPs (198.18.0.0/15) can't resolve a DID.
  test "with no PLC directory set, the default is the helper's and is trusted by name", %{
    dir: dir
  } do
    Application.delete_env(:at_mcp, :plc_url)
    config = Helper.init_config(state_dir: dir)

    assert config.plcDirectoryUrl == "https://plc.directory"
    assert "https://plc.directory" in config.trustedOrigins
    assert AtMcp.Network.plc_url() == "https://plc.directory"
  end

  test "a PLC directory that is set is the one given and trusted, and the default isn't", %{
    dir: dir
  } do
    Application.put_env(:at_mcp, :plc_url, "https://plc.example.test:8443/")
    config = Helper.init_config(state_dir: dir)

    assert config.plcDirectoryUrl == "https://plc.example.test:8443/"
    assert "https://plc.example.test:8443" in config.trustedOrigins
    refute "https://plc.directory" in config.trustedOrigins
  end
end
