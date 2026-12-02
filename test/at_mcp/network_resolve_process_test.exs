defmodule AtMcp.NetworkResolveProcessTest do
  @moduledoc """
  at_mcp-stdio detects its account's network before any application has
  started, as a release's `eval` runs it, so the lookup must start its own
  HTTP client. Run in a separate VM with nothing started (`mix run
  --no-start`), against a stand-in PLC directory here: a VM that already
  runs everything, as the rest of the suite does, can't show it.
  """
  use ExUnit.Case, async: false

  defmodule Directory do
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/:did" do
      "did:plc:scoutxxxxxxxxxxxxxxxxxxx" = did

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{
          id: "did:plc:scoutxxxxxxxxxxxxxxxxxxx",
          service: [
            %{
              id: "#atproto_pds",
              type: "AtprotoPersonalDataServer",
              serviceEndpoint: "https://pds.delve.town"
            }
          ]
        })
      )
    end
  end

  test "detection reads an account that names no DID in a VM where nothing has made :did" do
    # As at_mcp-stdio's one account: a handle, no DID, no service.
    script = """
    account = %{"handle" => "wren.bsky.social", "service" => nil}
    IO.puts("RESULT " <> inspect(AtMcp.Network.Detect.decide([account], fn _ -> {:ok, "https://bsky.social"} end)))
    """

    {out, status} =
      System.cmd("mix", ["run", "--no-start", "--no-compile", "-e", script],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, out
    assert out =~ "RESULT {:ok, :bluesky, {:accounts, 1}}"
  end

  test "a PDS lookup works in a VM where no application has started" do
    {:ok, _} = Plug.Cowboy.http(Directory, [], port: 0, ref: :resolve_process_plc)
    on_exit(fn -> Plug.Cowboy.shutdown(:resolve_process_plc) end)
    plc = "http://127.0.0.1:#{:ranch.get_port(:resolve_process_plc)}"

    script = """
    false = Enum.any?(Application.started_applications(), fn {app, _, _} -> app == :req end)
    Application.put_env(:at_mcp, :plc_url, "#{plc}")
    IO.puts("RESULT " <> inspect(AtMcp.Network.Detect.resolve_pds("did:plc:scoutxxxxxxxxxxxxxxxxxxx")))
    """

    {out, status} =
      System.cmd("mix", ["run", "--no-start", "--no-compile", "-e", script],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, out
    assert out =~ ~s(RESULT {:ok, "https://pds.delve.town"})
  end
end
