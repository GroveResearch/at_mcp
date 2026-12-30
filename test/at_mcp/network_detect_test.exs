defmodule AtMcp.NetworkDetectTest do
  @moduledoc """
  With AT_MCP_NETWORK unset, the network is the one the accounts are on,
  delve with none (#433). Each case the issue names: a delve-hosted account,
  a Bluesky-hosted one, an explicit setting over both, no account, accounts
  that disagree, and a resolution that fails; and where detection runs (the
  service's start, at_mcp-accounts, a reload).
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias AtMcp.Network.Detect

  @delve %{
    "id" => "scout",
    "handle" => "scout.delve.town",
    "did" => "did:plc:scout",
    "service" => "https://pds.delve.town"
  }
  @bsky %{
    "id" => "wren",
    "handle" => "wren.bsky.social",
    "did" => "did:plc:wren",
    "service" => "https://bsky.social"
  }

  setup do
    previous = Application.get_env(:at_mcp, :network)
    # As a release's config/runtime.exs leaves it with AT_MCP_NETWORK unset.
    Application.put_env(:at_mcp, :network, nil)
    Application.delete_env(:at_mcp, :network_detected)

    on_exit(fn ->
      Application.delete_env(:at_mcp, :network_detected)
      Application.put_env(:at_mcp, :network, previous || :bluesky)
    end)

    dir = Path.join(System.tmp_dir!(), "network-detect-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, path: Path.join(dir, "accounts.json")}
  end

  # A resolver that must not be asked: the accounts file saves each PDS.
  defp unasked, do: fn who -> flunk("resolved #{who}, which has its PDS saved") end

  test "an account on delve's PDS is on delve; one on bsky.social, or any other PDS, on bluesky" do
    assert Detect.decide([@delve], unasked()) == {:ok, :delve, {:accounts, 1}}
    assert Detect.decide([@bsky], unasked()) == {:ok, :bluesky, {:accounts, 1}}

    assert Detect.decide(
             [%{@bsky | "service" => "https://morel.us-east.host.bsky.network"}],
             unasked()
           ) ==
             {:ok, :bluesky, {:accounts, 1}}

    assert Detect.decide([%{@bsky | "service" => "https://pds.example.com"}], unasked()) ==
             {:ok, :bluesky, {:accounts, 1}}

    # Its host, whatever the URL's case or trailing slash.
    assert AtMcp.Network.hosted_on("https://PDS.delve.town/") == :delve
    assert AtMcp.Network.hosted_on("https://delve.town.example") == :bluesky
  end

  test "no account yet is delve" do
    assert Detect.decide([], unasked()) == {:ok, :delve, :no_accounts}
    assert :ok = Detect.ensure([], unasked())
    assert AtMcp.Network.name() == :delve
    assert Detect.detected() == :no_accounts
  end

  test "an explicit AT_MCP_NETWORK wins over the accounts, and an unknown one still raises" do
    for {set, accounts} <- [{:bluesky, [@delve]}, {:delve, [@bsky]}, {:bluesky, []}] do
      Application.put_env(:at_mcp, :network, set)
      assert :ok = Detect.ensure(accounts, unasked())
      assert AtMcp.Network.name() == set
      assert Detect.explicit?()
      assert Detect.detected() == nil
    end

    Application.put_env(:at_mcp, :network, :mastodon)

    assert_raise ArgumentError, ~r/unknown :at_mcp network :mastodon/, fn ->
      Detect.ensure([@delve])
    end
  end

  test "accounts on different networks stop, naming each and AT_MCP_NETWORK, and set nothing" do
    assert {:error, message} =
             Detect.ensure([@delve, @bsky, %{@delve | "id" => "sage"}], unasked())

    assert message =~ "scout (@scout.delve.town) on delve"
    assert message =~ "wren (@wren.bsky.social) on bluesky"
    assert message =~ "Set AT_MCP_NETWORK"
    assert Application.get_env(:at_mcp, :network) == nil
  end

  test "an account with no PDS saved is resolved; one that can't be resolved stops, never falls back to bluesky" do
    no_pds = Map.delete(@delve, "service")

    assert Detect.decide([no_pds], fn "did:plc:scout" -> {:ok, "https://pds.delve.town"} end) ==
             {:ok, :delve, {:accounts, 1}}

    # By handle where it names no DID.
    by_handle = %{"id" => "default", "handle" => "wren.bsky.social"}

    assert Detect.decide([by_handle], fn "wren.bsky.social" -> {:ok, "https://bsky.social"} end) ==
             {:ok, :bluesky, {:accounts, 1}}

    failing = fn _ ->
      {:error, "the handle @wren.bsky.social doesn't resolve to a DID (DNS or HTTPS)"}
    end

    assert {:error, message} = Detect.ensure([by_handle], failing)
    assert message =~ "couldn't tell which network default (@wren.bsky.social) is on"
    assert message =~ "doesn't resolve to a DID"
    assert message =~ "Set AT_MCP_NETWORK"
    assert Application.get_env(:at_mcp, :network) == nil
  end

  # `at_mcp-accounts` runs without the server's Req defaults, so the bundle
  # has to be given to this request itself.
  @tag :tmp_dir
  test "a handle's server is asked with AT_MCP_CA_FILE; one that can't be asked isn't a handle that doesn't resolve",
       %{tmp_dir: dir} do
    previous = {Application.get_env(:at_mcp, :ca_file), Req.default_options()}

    on_exit(fn ->
      {ca, defaults} = previous

      if ca,
        do: Application.put_env(:at_mcp, :ca_file, ca),
        else: Application.delete_env(:at_mcp, :ca_file)

      Req.default_options(defaults)
    end)

    Req.default_options(Keyword.drop(Req.default_options(), [:adapter, :connect_options]))
    Application.delete_env(:at_mcp, :ca_file)

    # Signed with SHA-256, which TLS 1.3 accepts.
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    localhost = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

    %{server_config: tls, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: key, intermediates: [], peer: key ++ [extensions: [localhost]]},
        client_chain: %{root: key, intermediates: [], peer: key}
      })

    ref = :"handle-server-#{System.unique_integer([:positive])}"
    own = [certs_keys: [%{cert: tls[:cert], key: tls[:key]}], cacerts: tls[:cacerts]]

    {:ok, _} =
      Plug.Cowboy.https(
        __MODULE__.HandleServer,
        [],
        own ++ [port: 0, ref: ref, ip: {127, 0, 0, 1}]
      )

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    url = "https://localhost:#{:ranch.get_port(ref)}"

    assert {:error, why} = Detect.https_did(url <> "/did")
    assert why =~ "certificate isn't trusted"

    bundle = Path.join(dir, "ca.pem")
    cas = for ca <- client[:cacerts], do: {:Certificate, ca, :not_encrypted}
    File.write!(bundle, :public_key.pem_encode(cas))
    Application.put_env(:at_mcp, :ca_file, bundle)
    assert Detect.https_did(url <> "/did") == "did:plc:scout"
    assert Detect.https_did(url <> "/none") == :none

    assert {:error, "couldn't be reached (econnrefused)"} = Detect.https_did("http://127.0.0.1:1")
  end

  defmodule HandleServer do
    @moduledoc false
    def init(opts), do: opts

    def call(%{request_path: "/did"} = conn, _),
      do: Plug.Conn.send_resp(conn, 200, "did:plc:scout\n")

    def call(conn, _), do: Plug.Conn.send_resp(conn, 404, "")
  end

  test "a DID document's #atproto_pds is the PDS" do
    doc = %{
      "id" => "did:plc:scout",
      "service" => [
        %{"id" => "#atproto_labeler", "serviceEndpoint" => "https://mod.example"},
        %{
          "id" => "#atproto_pds",
          "type" => "AtprotoPersonalDataServer",
          "serviceEndpoint" => "https://pds.delve.town"
        }
      ]
    }

    assert Detect.pds_of(doc) == "https://pds.delve.town"
    assert Detect.pds_of(%{"service" => []}) == nil
  end

  describe "the service's start" do
    setup %{path: path} do
      previous = Application.get_env(:at_mcp, :accounts_file)
      Application.put_env(:at_mcp, :accounts_file, path)

      on_exit(fn ->
        Application.delete_env(:at_mcp, :env_accounts)
        if previous, do: Application.put_env(:at_mcp, :accounts_file, previous)
      end)
    end

    test "detects from the accounts file before anything starts, and stops on accounts that disagree",
         %{path: path} do
      {:ok, _} = AtMcp.AccountConfig.add(path, Map.put(@delve, "password", "pw"))
      assert :ok = AtMcp.Application.network(unasked())
      assert AtMcp.Network.name() == :delve
      assert {:accounts, 1} = Detect.detected()

      Application.delete_env(:at_mcp, :network)
      Application.delete_env(:at_mcp, :network_detected)
      {:ok, _} = AtMcp.AccountConfig.add(path, Map.put(@bsky, "password", "pw"))

      said =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert {:error, {:network_undetermined, message}} = AtMcp.Application.network(unasked())
          assert message =~ "Nothing was started."
        end)

      assert said =~ "different networks"
      assert Application.get_env(:at_mcp, :network) == nil
    end

    test "with no accounts file, the AT_MCP_HANDLE accounts it will migrate decide, resolved by handle" do
      Application.put_env(:at_mcp, :env_accounts,
        default: [handle: "wren.bsky.social", password: "pw"]
      )

      assert :ok =
               AtMcp.Application.network(fn "wren.bsky.social" ->
                 {:ok, "https://bsky.social"}
               end)

      assert AtMcp.Network.name() == :bluesky

      # AT_MCP_SERVICE saves the resolution.
      Application.delete_env(:at_mcp, :network)
      Application.delete_env(:at_mcp, :network_detected)

      Application.put_env(:at_mcp, :env_accounts,
        default: [handle: "scout.delve.town", password: "pw", service: "https://pds.delve.town"]
      )

      assert :ok = AtMcp.Application.network(unasked())
      assert AtMcp.Network.name() == :delve
    end

    test "with no accounts at all, the service runs on delve" do
      assert :ok = AtMcp.Application.network(unasked())
      assert AtMcp.Network.name() == :delve
      assert Detect.detected() == :no_accounts
    end
  end

  test "a reload keeps the detected network: a file now on another, or on several, is refused" do
    assert :ok = Detect.ensure([@delve], unasked())

    assert :ok = Detect.still([@delve, %{@delve | "id" => "sage"}])
    assert :ok = Detect.still([])
    assert {:error, {:network_mismatch, other}} = Detect.still([@bsky])
    assert other =~ "on bluesky, but this service runs on delve"
    assert other =~ "Restart it"
    assert {:error, {:network_mismatch, mixed}} = Detect.still([@delve, @bsky])
    assert mixed =~ "different networks"

    # A service that started with no account takes the first accounts'
    # network at a reload (an install's first add, then reload), and is
    # fixed from then on.
    Application.delete_env(:at_mcp, :network)
    Application.delete_env(:at_mcp, :network_detected)
    assert :ok = Detect.ensure([], unasked())
    assert AtMcp.Network.name() == :delve
    assert :ok = Detect.still([])
    assert {:error, {:network_mismatch, _}} = Detect.still([@delve, @bsky])
    assert AtMcp.Network.name() == :delve
    before = Process.whereis(AtMcp.Inbound)
    assert :ok = Detect.still([@bsky])
    assert AtMcp.Network.name() == :bluesky
    assert {:accounts, 1} = Detect.detected()

    # The shared event stream started again on the new network's collections.
    assert Process.whereis(AtMcp.Inbound) != before
    assert :sys.get_state(AtMcp.Inbound).collections == AtMcp.Network.inbound_collections()
    assert {:error, {:network_mismatch, _}} = Detect.still([@delve])

    # Set explicitly: never second-guessed.
    Application.put_env(:at_mcp, :network, :delve)
    Application.delete_env(:at_mcp, :network_detected)
    assert :ok = Detect.still([@bsky])
  end

  test "at_mcp-stdio without AT_MCP_SERVICE signs in at the detected network's own PDS" do
    assert :ok =
             Detect.ensure([%{"handle" => "scout.delve.town"}], fn _ ->
               {:ok, "https://pds.delve.town"}
             end)

    assert AtMcp.Stdio.default_service(handle: "scout.delve.town", service: nil)[:service] ==
             "https://pds.delve.town"

    # AT_MCP_SERVICE is kept as given.
    assert AtMcp.Stdio.default_service(handle: "x", service: "https://pds.example")[:service] ==
             "https://pds.example"

    Application.delete_env(:at_mcp, :network)
    Application.delete_env(:at_mcp, :network_detected)

    assert :ok =
             Detect.ensure([%{"handle" => "wren.bsky.social"}], fn _ ->
               {:ok, "https://morel.us-east.host.bsky.network"}
             end)

    assert AtMcp.Stdio.default_service(handle: "wren.bsky.social", service: nil)[:service] ==
             "https://bsky.social"
  end

  describe "at_mcp-accounts" do
    defp add(path, id, handle, extra) do
      AtMcp.AccountSetup.execute(
        ["--file", path, "add", id, "--handle", handle],
        [
          password: fn -> "pw" end,
          login: fn h, _, opts ->
            send(self(), {:login_service, opts[:service]})
            {:ok, %{did: "did:plc:" <> hd(String.split(h, ".")), handle: h}}
          end
        ] ++ extra
      )
    end

    test "add finds where the account is hosted, and the file's network follows it", %{path: path} do
      resolve = fn
        "wren.bsky.social" -> {:ok, "https://bsky.social"}
        "kite.bsky.social" -> {:ok, "https://morel.us-east.host.bsky.network"}
        "scout.delve.town" -> {:ok, "https://pds.delve.town"}
      end

      # No account yet (delve), adding a Bluesky one: it signs in at its own PDS.
      assert {:ok, %{account: %{"service" => "https://bsky.social"}}} =
               add(path, "wren", "wren.bsky.social", resolve_pds: resolve)

      assert_received {:login_service, "https://bsky.social"}

      # The next command runs on the file's network, and a second Bluesky
      # account fits it.
      Application.delete_env(:at_mcp, :network)
      Application.delete_env(:at_mcp, :network_detected)

      assert {:ok, _} = add(path, "kite", "kite.bsky.social", resolve_pds: resolve)
      assert AtMcp.Network.name() == :bluesky

      # A delve account in this file is refused: one at_mcp, one network.
      Application.delete_env(:at_mcp, :network)
      Application.delete_env(:at_mcp, :network_detected)

      assert {:error, {:network, message} = reason} =
               add(path, "scout", "scout.delve.town", resolve_pds: resolve)

      assert message =~ "scout (@scout.delve.town) on delve"
      assert AtMcp.AccountSetup.said(reason) =~ "Nothing was saved."
      {:ok, saved} = AtMcp.AccountConfig.load(path)
      assert Enum.map(saved, & &1["id"]) == ["wren", "kite"]

      # Where it can't be resolved: said, with --service and AT_MCP_NETWORK.
      Application.delete_env(:at_mcp, :network)
      Application.delete_env(:at_mcp, :network_detected)

      assert {:error, {:network, unresolved}} =
               add(path, "ghost", "ghost.example",
                 resolve_pds: fn _ -> {:error, "no such handle"} end
               )

      assert unresolved =~ "couldn't find where @ghost.example is hosted: no such handle"
      assert unresolved =~ "--service URL"
    end

    test "with accounts that disagree, only the commands that list, fix or remove them run", %{
      path: path
    } do
      {:ok, _} = AtMcp.AccountConfig.add(path, Map.put(@delve, "password", "pw"))
      {:ok, _} = AtMcp.AccountConfig.add(path, Map.put(@bsky, "password", "pw"))

      assert {:ok, %{accounts: [_, _]}} = AtMcp.AccountSetup.execute(["--file", path, "list"])

      assert {:error, {:network, message}} =
               AtMcp.AccountSetup.execute(["--file", path, "connection", "scout"])

      assert message =~ "different networks"
      assert message =~ "Nothing was changed."

      # Nothing was decided, and what still runs reads the network without
      # crashing (as remove's Spaces helper does in a release).
      assert Application.get_env(:at_mcp, :network) == nil
      assert AtMcp.Network.name() == :bluesky
      assert AtMcp.Network.spaces() == nil

      assert {:ok, _} = AtMcp.AccountSetup.execute(["--file", path, "remove", "wren"])
      Application.delete_env(:at_mcp, :network)
      Application.delete_env(:at_mcp, :network_detected)
      assert {:ok, _} = AtMcp.AccountSetup.execute(["--file", path, "list"])
      assert AtMcp.Network.name() == :delve
    end
  end
end
