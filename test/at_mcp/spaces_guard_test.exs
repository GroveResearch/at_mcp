defmodule AtMcp.SpacesGuardTest do
  @moduledoc """
  The guard on every fetch to an address someone else names
  (`AtMcp.Spaces.Guard`), and finding a group's host from its DID document
  (`AtMcp.Spaces.GroupHosts`).
  """
  use ExUnit.Case, async: false

  alias AtMcp.Spaces.{Guard, GroupHosts}

  defmodule Stub do
    # A PLC directory and a host: DID documents a test gives, an answer
    # larger than the cap, and a redirect.
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/big" do
      send_resp(conn, 200, ~s({"x":") <> String.duplicate("a", 300 * 1024) <> ~s("}))
    end

    get "/redirect" do
      conn |> put_resp_header("location", "http://127.0.0.1:9/elsewhere") |> send_resp(302, "")
    end

    get "/host" do
      host = Plug.Conn.get_req_header(conn, "host") |> List.first()

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{host: host}))
    end

    get "/ok" do
      conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"ok":true}))
    end

    get "/xrpc/com.atproto.server.describeServer" do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"did":"did:web:host.test"}))
    end

    get "/plc/:did" do
      send(Application.fetch_env!(:at_mcp, :guard_test_owner), {:plc, did})

      case Application.get_env(:at_mcp, :guard_test_docs, %{})[did] do
        nil ->
          send_resp(conn, 404, "not found")

        doc ->
          conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(doc))
      end
    end
  end

  setup do
    {:ok, _} = Plug.Cowboy.http(Stub, [], port: 0, ref: :guard_stub)
    url = "http://localhost:#{:ranch.get_port(:guard_stub)}"
    Application.put_env(:at_mcp, :guard_test_owner, self())
    Application.put_env(:at_mcp, :plc_url, url <> "/plc")
    GroupHosts.forget_all()

    on_exit(fn ->
      Plug.Cowboy.shutdown(:guard_stub)
      GroupHosts.forget_all()

      for k <- [:guard_test_owner, :guard_test_docs, :plc_url, :spaces_allow_http, :group_host],
          do: Application.delete_env(:at_mcp, k)
    end)

    %{url: url}
  end

  test "public addresses are the ones outside every special-purpose range" do
    for ip <- [
          {8, 8, 8, 8},
          {1, 1, 1, 1},
          {0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111},
          {0x2A00, 0x1450, 0, 0, 0, 0, 0, 1},
          {0x3FFE, 0, 0, 0, 0, 0, 0, 1}
        ],
        do: assert(Guard.public?(ip), inspect(ip))

    # IPv6: only 2000::/3 is public. Every ::/8 form of an IPv4 address,
    # NAT64, and 2000::/3's own documentation, 6to4 and protocol ranges
    # are not.
    for ip <- [
          {0, 0, 0, 0, 0, 0xFFFF, 0, 0x0808},
          {0, 0, 0, 0, 0xFFFF, 0, 0x0808, 0x0808},
          {0x0100, 0, 0, 0, 0, 0, 0, 1},
          {0x1FFF, 0xFFFF, 0, 0, 0, 0, 0, 1},
          {0x4000, 0, 0, 0, 0, 0, 0, 1},
          {0x2002, 0x0A00, 0x0001, 0, 0, 0, 0, 1},
          {0x2001, 0, 0, 0, 0, 0, 0, 1},
          {0x3FFF, 0x0001, 0, 0, 0, 0, 0, 1}
        ],
        do: refute(Guard.public?(ip), inspect(ip))

    for ip <- [
          {127, 0, 0, 1},
          {10, 1, 2, 3},
          {172, 16, 0, 1},
          {172, 31, 255, 255},
          {192, 168, 1, 1},
          {169, 254, 169, 254},
          {100, 64, 0, 1},
          {0, 0, 0, 0},
          {224, 0, 0, 1},
          {255, 255, 255, 255},
          {198, 18, 0, 1},
          {192, 0, 2, 1},
          {0, 0, 0, 0, 0, 0, 0, 1},
          {0, 0, 0, 0, 0, 0, 0, 0},
          {0xFE80, 0, 0, 0, 0, 0, 0, 1},
          {0xFC00, 0, 0, 0, 0, 0, 0, 1},
          {0xFF02, 0, 0, 0, 0, 0, 0, 1},
          # IPv4-mapped loopback and private, and NAT64.
          {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
          {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001},
          {0x64, 0xFF9B, 0, 0, 0, 0, 0x0A00, 0x0001},
          {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1}
        ],
        do: refute(Guard.public?(ip), inspect(ip))
  end

  test "an IPv4 address answered as IPv6 is judged and connected to as that IPv4 address; NAT64 and SIIT are refused" do
    # IPv4-mapped (as the staging lane's resolver answers AAAA) and the
    # deprecated IPv4-compatible form are their IPv4 address.
    assert Guard.unmap({0, 0, 0, 0, 0, 0xFFFF, 0x4017, 0xBF6B}) == {64, 23, 191, 107}
    assert Guard.unmap({0, 0, 0, 0, 0, 0, 0x0808, 0x0808}) == {8, 8, 8, 8}
    assert Guard.public?({0, 0, 0, 0, 0, 0xFFFF, 0x4017, 0xBF6B})
    assert Guard.public?({0, 0, 0, 0, 0, 0, 0x0808, 0x0808})

    for ip <- [
          # ::ffff:10.0.0.1, ::ffff:127.0.0.1, ::ffff:169.254.169.254
          {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001},
          {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
          {0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE},
          # ::127.0.0.1, and :: and ::1 themselves
          {0, 0, 0, 0, 0, 0, 0x7F00, 0x0001},
          {0, 0, 0, 0, 0, 0, 0, 0},
          {0, 0, 0, 0, 0, 0, 0, 1},
          # NAT64 and SIIT, even to a public IPv4 address
          {0x64, 0xFF9B, 0, 0, 0, 0, 0x0808, 0x0808},
          {0, 0, 0, 0, 0xFFFF, 0, 0x0808, 0x0808}
        ],
        do: refute(Guard.public?(ip), inspect(ip))

    # The connection goes to the IPv4 address, over IPv4.
    assert {:ok, %{address: "64.23.191.107", inet6: false}} =
             Guard.connect_address("https://[::ffff:64.23.191.107]/xrpc/x")

    for url <- [
          "https://[::ffff:10.0.0.1]/x",
          "https://[::ffff:127.0.0.1]/x",
          "https://[64:ff9b::808:808]/x"
        ] do
      assert {:error, %AtMcp.Effects.Failure{detail: :host_refused}} =
               Guard.connect_address(url),
             url
    end
  end

  describe "where DNS answers in 198.18.0.0/15 (#550)" do
    # Names answered as a proxy's DNS would, from Erlang's own host table.
    defp names(names) do
      lookup = :inet_db.res_option(:lookup)
      :ok = :inet_db.set_lookup([:file, :native])
      for {name, ip} <- names, do: :ok = :inet_db.add_host(ip, [String.to_charlist(name)])

      on_exit(fn ->
        for {_name, ip} <- names, do: :inet_db.del_host(ip)
        :inet_db.set_lookup(lookup)
      end)
    end

    defp host_refused?(url),
      do:
        match?(
          {:error, %AtMcp.Effects.Failure{detail: :host_refused}},
          Guard.connect_address(url)
        )

    test "for the PLC directory too, a host there is connected to, by name and over https" do
      Application.put_env(:at_mcp, :plc_url, "https://plc.guardtest.org")

      names(%{
        "plc.guardtest.org" => {198, 18, 0, 1},
        "pds.guardtest.org" => {198, 19, 0, 7},
        "inside.guardtest.org" => {10, 0, 0, 5},
        "wiki.internal" => {198, 19, 0, 8},
        "wiki" => {198, 19, 0, 9}
      })

      assert {:ok, %{address: "198.19.0.7"}} =
               Guard.connect_address("https://pds.guardtest.org/x")

      for url <- [
            "http://pds.guardtest.org/x",
            "https://198.19.0.7/x",
            "https://[::ffff:198.19.0.7]/x",
            "https://inside.guardtest.org/x",
            "https://wiki.internal/x",
            "https://WIKI.internal/x",
            "https://wiki/x"
          ],
          do: assert(host_refused?(url), url)
    end

    test "only for the host itself, it is refused" do
      names(%{"plc.guardtest.org" => {8, 8, 8, 8}, "pds.guardtest.org" => {198, 19, 0, 7}})

      # A directory on an address of its own says nothing about DNS.
      for plc <- ["https://plc.guardtest.org", "https://198.18.0.1", "https://nowhere.invalid"] do
        Application.put_env(:at_mcp, :plc_url, plc)
        assert host_refused?("https://pds.guardtest.org/x"), plc
      end
    end
  end

  test "a host answered as an IPv4-mapped address is reached over IPv4", ctx do
    Application.put_env(:at_mcp, :spaces_allow_http, true)
    port = :ranch.get_port(:guard_stub)

    assert {:ok, %{status: 200, body: %{"ok" => true}}} =
             Guard.request(method: :get, url: "http://[::ffff:127.0.0.1]:#{port}/ok")

    _ = ctx
  end

  test "an address someone names is refused unless it is https and public, before any connection",
       ctx do
    for url <- [
          ctx.url <> "/ok",
          "https://127.0.0.1/xrpc/x",
          "https://localhost/xrpc/x",
          "https://10.0.0.1/xrpc/x",
          "https://[::1]/xrpc/x",
          "https://user:pw@example.org/xrpc/x",
          "ftp://example.org/x"
        ] do
      assert {:error, %AtMcp.Effects.Failure{detail: :host_refused}} =
               Guard.request(method: :get, url: url),
             url
    end
  end

  test "an operator's own address is trusted; a lane's override allows http and private ones; no redirect is followed, and an answer past its cap is refused",
       ctx do
    # Trusted: AT_MCP_GROUP_HOST, the PLC directory.
    assert {:ok, %{status: 200, body: %{"ok" => true}}} =
             Guard.request([method: :get, url: ctx.url <> "/ok"], trusted: true)

    Application.put_env(:at_mcp, :spaces_allow_http, true)
    assert {:ok, %{status: 200}} = Guard.request(method: :get, url: ctx.url <> "/ok")

    # The redirect is the answer, never followed.
    assert {:ok, %{status: 302}} = Guard.request(method: :get, url: ctx.url <> "/redirect")

    assert {:error, %AtMcp.Effects.Failure{detail: :answer_too_large}} =
             Guard.request(method: :get, url: ctx.url <> "/big")

    assert {:ok, %{status: 200}} =
             Guard.request([method: :get, url: ctx.url <> "/big"], cap: Guard.cap(:listing))
  end

  test "an address someone names is connected to at the address that was checked, with its name for Host",
       ctx do
    Application.put_env(:at_mcp, :spaces_allow_http, true)
    port = :ranch.get_port(:guard_stub)

    assert {:ok, %{status: 200, body: %{"host" => host}}} =
             Guard.request(method: :get, url: "http://localhost:#{port}/host")

    assert host == "localhost:#{port}"
    assert Guard.pools() >= 1
    _ = ctx
  end

  # Each pinned name gets a pool of its own (AtMcp.HTTPPool's, as
  # UserAgent.install makes it Req's adapter); past 32, the least recently
  # used is stopped, so names DID documents make up don't each keep one.
  test "at most 32 pinned pools are kept: past that, the least recently used one stops", ctx do
    table = AtMcp.Spaces.GroupHosts
    :ets.match_delete(table, {{:pool, :_}, :_, :pool})
    names = for i <- 1..34, do: [timeout: 5_000, hostname: "pool#{i}.test"]
    previous = Application.fetch_env(:at_mcp, :guard_pool_min_idle_ms)
    Application.put_env(:at_mcp, :guard_pool_min_idle_ms, 60_000)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:at_mcp, :guard_pool_min_idle_ms, value)
        :error -> Application.delete_env(:at_mcp, :guard_pool_min_idle_ms)
      end

      :ets.match_delete(table, {{:pool, :_}, :_, :pool})

      for connect_options <- names,
          pid =
            %{connect_options: connect_options, inet6: false}
            |> AtMcp.HTTPPool.pool_name()
            |> Module.concat("Supervisor")
            |> Process.whereis(),
          do: DynamicSupervisor.terminate_child(Req.FinchSupervisor, pid)
    end)

    use_pool = fn connect_options ->
      {:ok, %{status: 200}} =
        Req.get(ctx.url <> "/ok",
          adapter: AtMcp.HTTPPool,
          connect_options: connect_options,
          inet6: false,
          retry: false
        )

      :ok = Guard.pool_used(connect_options, false)

      %{connect_options: connect_options, inet6: false}
      |> AtMcp.HTTPPool.pool_name()
      |> Module.concat("Supervisor")
    end

    # 33 pools in quick succession: the oldest may still have a request in
    # flight, so none is stopped yet.
    supervisors = Enum.map(Enum.take(names, 33), use_pool)
    assert Guard.pools() == 33
    assert Enum.all?(supervisors, &Process.whereis/1)

    # Once none can, the next pool past the cap stops the oldest two.
    Application.put_env(:at_mcp, :guard_pool_min_idle_ms, 300)
    Process.sleep(400)
    supervisors = supervisors ++ [use_pool.(List.last(names))]

    assert Guard.pools() == 32
    {stopped, kept} = Enum.split(supervisors, 2)
    refute Enum.any?(stopped, &Process.whereis/1)
    assert Enum.all?(kept, &Process.whereis/1)
  end

  test "over https, the pinned address is verified against the host's name, not the address" do
    Application.put_env(:at_mcp, :spaces_allow_http, true)
    {:ok, _} = Application.ensure_all_started(:ssl)
    dir = Path.join(System.tmp_dir!(), "at_mcp-guard-tls-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    # A test CA, trusted as the installation's CA bundle, and a certificate
    # it signs for one name only: no address in it, so only a check by name
    # can pass.
    ca_key = Path.join(dir, "ca.key")
    ca = Path.join(dir, "ca.pem")

    openssl = fn args ->
      {out, status} = System.cmd("openssl", args, stderr_to_stdout: true)
      assert status == 0, out
    end

    openssl.(
      ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=test-ca) ++
        ["-keyout", ca_key, "-out", ca]
    )

    cert_for = fn name ->
      key = Path.join(dir, "#{name}.key")
      csr = Path.join(dir, "#{name}.csr")
      cert = Path.join(dir, "#{name}.pem")
      ext = Path.join(dir, "#{name}.ext")
      File.write!(ext, "subjectAltName=DNS:#{name}\nbasicConstraints=CA:FALSE\n")

      openssl.(
        ~w(req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes) ++
          ["-keyout", key, "-out", csr, "-subj", "/CN=#{name}"]
      )

      openssl.(
        ~w(x509 -req -days 1 -CAcreateserial) ++
          ["-in", csr, "-CA", ca, "-CAkey", ca_key, "-out", cert, "-extfile", ext]
      )

      {key, cert}
    end

    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)

    for {name, ok?} <- [{"localhost", true}, {"other.test", false}] do
      {key, cert} = cert_for.(name)
      ref = :"guard_tls_#{System.unique_integer([:positive])}"
      {:ok, _} = Plug.Cowboy.https(Stub, [], port: 0, ref: ref, keyfile: key, certfile: cert)
      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      Req.default_options(
        Keyword.put(previous, :connect_options, transport_opts: [cacertfile: ca])
      )

      result = Guard.request(method: :get, url: "https://localhost:#{:ranch.get_port(ref)}/ok")

      if ok?,
        do: assert({:ok, %{status: 200, body: %{"ok" => true}}} = result),
        else: assert({:error, %Req.TransportError{}} = result)
    end
  end

  test "a group's host is its DID document's #atproto_pds, as an origin, and its describeServer's DID",
       ctx do
    group = "did:plc:groupguardxxxxxxxxxxxxxx"
    Application.put_env(:at_mcp, :spaces_allow_http, true)

    Application.put_env(:at_mcp, :guard_test_docs, %{
      group => %{
        id: group,
        alsoKnownAs: ["at://G.Host.Test"],
        service: [
          %{
            id: "#atproto_labeler",
            type: "AtprotoLabeler",
            serviceEndpoint: "https://elsewhere.test"
          },
          %{
            id: "#{group}#atproto_pds",
            type: "AtprotoPersonalDataServer",
            serviceEndpoint: ctx.url <> "/some/path/"
          }
        ]
      }
    })

    assert {:ok, host} = GroupHosts.of(group)
    assert host.url == ctx.url
    # The DID it claims isn't bound to this host: its own did:web is used.
    assert host.did == "did:web:localhost%3A#{:ranch.get_port(:guard_stub)}"
    assert host.handle == "g.host.test"
    assert host.ours == false
    assert GroupHosts.aud(host.did) == host.did <> "#atgrp"

    # Cached by the group's DID: the directory isn't asked again.
    assert_received {:plc, ^group}
    assert {:ok, ^host} = GroupHosts.of(group)
    refute_received {:plc, _}

    # Ours is the founding host, by origin.
    Application.put_env(:at_mcp, :group_host, ctx.url <> "/")
    assert GroupHosts.ours?(ctx.url)
    GroupHosts.forget(group)
    assert {:ok, %{ours: true}} = GroupHosts.of(group)
  end

  test "a group whose host can't be found says why, and that is kept for a while" do
    Application.put_env(:at_mcp, :spaces_allow_http, true)
    none = "did:plc:nonexxxxxxxxxxxxxxxxxxxx"
    other = "did:plc:otherdocxxxxxxxxxxxxxxxx"
    bare = "did:plc:barexxxxxxxxxxxxxxxxxxxx"

    Application.put_env(:at_mcp, :guard_test_docs, %{
      other => %{id: "did:plc:someoneelsexxxxxxxxxxxx", service: []},
      bare => %{
        id: bare,
        service: [%{id: "#atproto_pds", type: "Other", serviceEndpoint: "https://x.test"}]
      }
    })

    for {did, why} <- [
          {none, "no DID document is registered"},
          {other, "isn't its own"},
          {bare, "names no host"},
          {"did:web:host.test:path", "with a path"},
          {"did:key:z6Mk", "isn't a did:plc or did:web"}
        ] do
      assert {:error, %AtMcp.Effects.Failure{detail: :group_unresolvable, message: message}} =
               GroupHosts.of(did)

      assert message =~ why
    end

    # Negative cache: the directory isn't asked again right away.
    _ = receive_plc()
    assert {:error, _} = GroupHosts.of(none)
    refute_received {:plc, _}
  end

  test "a DID document naming a private or http host is refused without the lane's override" do
    group = "did:plc:privatehostxxxxxxxxxxxxx"

    Application.put_env(:at_mcp, :guard_test_docs, %{
      group => %{
        id: group,
        service: [
          %{
            id: "#atproto_pds",
            type: "AtprotoPersonalDataServer",
            serviceEndpoint: "http://10.0.0.5"
          }
        ]
      }
    })

    assert {:error, %AtMcp.Effects.Failure{detail: :host_refused}} = GroupHosts.of(group)
  end

  test "a host's answer that says the group may have left is the one that resolves again" do
    alias AtMcp.Effects.Failure

    for f <- [
          Failure.new(:refused, detail: "GroupNotFound"),
          Failure.new(:refused, status: 404),
          Failure.new(:refused, detail: "RepoNotFound"),
          Failure.new(:refused, detail: "AccountDeactivated"),
          Failure.new(:indeterminate, detail: :connection_refused),
          Failure.new(:refused, detail: :no_such_host)
        ],
        do: assert(GroupHosts.moved?(f), inspect(f))

    for f <- [
          Failure.new(:refused, detail: "InvalidInvite"),
          Failure.new(:refused, status: 403, detail: "Forbidden"),
          Failure.new(:indeterminate, detail: :transport)
        ],
        do: refute(GroupHosts.moved?(f), inspect(f))
  end

  # A name doesn't exist only when both its A and AAAA lookups say so: an
  # IPv6-only host whose AAAA lookup timed out is unknown, not gone.
  test "a name is said not to exist only when both its lookups say so" do
    v4 = {:ok, [{192, 0, 2, 1}]}
    v6 = {:ok, [{0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}]}

    assert Guard.lookups(v4, v6) == {:ok, [{192, 0, 2, 1}, {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}]}
    assert Guard.lookups(v4, {:error, :timeout}) == {:ok, [{192, 0, 2, 1}]}
    assert Guard.lookups({:error, :nxdomain}, v6) == v6
    assert Guard.lookups({:error, :nxdomain}, {:error, :nxdomain}) == {:error, :nxdomain}

    for reason <- [:timeout, :servfail, :refused, :formerr] do
      assert Guard.lookups({:error, :nxdomain}, {:error, reason}) == {:error, reason}
      assert Guard.lookups({:error, reason}, {:error, :nxdomain}) == {:error, reason}
      assert Guard.lookups({:error, reason}, {:error, reason}) == {:error, reason}
    end
  end

  defp receive_plc(acc \\ []) do
    receive do
      {:plc, did} -> receive_plc([did | acc])
    after
      0 -> acc
    end
  end
end
