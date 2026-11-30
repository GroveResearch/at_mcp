defmodule AtMcp.OutboundTest do
  # Req's default options are one setting for the whole node.
  use ExUnit.Case, async: false

  alias AtMcp.Outbound

  setup do
    defaults = Req.default_options()
    previous = Application.fetch_env(:at_mcp, :allowed_hosts)

    on_exit(fn ->
      Req.default_options(defaults)

      case previous do
        {:ok, value} -> Application.put_env(:at_mcp, :allowed_hosts, value)
        :error -> Application.delete_env(:at_mcp, :allowed_hosts)
      end
    end)

    :ok
  end

  test "the setting is host names, addresses and *. patterns, nothing else" do
    assert Outbound.parse("localhost, 127.0.0.1,[::1],*.Groups.Example.,pds.example") ==
             {:ok, ["localhost", "127.0.0.1", "::1", "*.groups.example", "pds.example"]}

    for bad <- ["https://pds.example", "pds.example:443", "*.", "*", "a b", " , "] do
      assert {:error, _} = Outbound.parse(bad), bad
    end
  end

  test "a pattern names a host exactly, or the hosts below a domain" do
    patterns = ["localhost", "*.groups.example"]
    assert Outbound.allowed?("LOCALHOST", patterns)
    assert Outbound.allowed?("a.groups.example", patterns)
    assert Outbound.allowed?("a.b.groups.example.", patterns)
    refute Outbound.allowed?("groups.example", patterns)
    refute Outbound.allowed?("evilgroups.example", patterns)
    refute Outbound.allowed?("localhost.example", patterns)
    refute Outbound.allowed?(nil, patterns)
  end

  # The spellings a host can take, compared as the Spaces helper compares
  # them (spaces_helper/test/hosts.test.ts has the same table): case, a final
  # dot, brackets and IPv6 zeros don't matter; an internationalized name
  # matches only in its xn-- form; IPv4 is read only as four decimal numbers.
  test "a host is compared in one spelling" do
    patterns =
      elem(Outbound.parse("localhost,127.0.0.1,0:0:0:0:0:0:0:1,xn--bcher-kva.example"), 1)

    assert patterns == ["localhost", "127.0.0.1", "::1", "xn--bcher-kva.example"]

    for host <- [
          "LOCALHOST",
          "localhost.",
          "127.0.0.1",
          "::1",
          "[::1]",
          "[0:0::1]",
          "xn--bcher-kva.example"
        ] do
      assert Outbound.allowed?(host, patterns), host
    end

    # at_mcp doesn't map these to an address or an xn-- name, so they match
    # nothing and are refused.
    for host <- ["bücher.example", "127.1", "0x7f.0.0.1", "2130706433"] do
      refute Outbound.allowed?(host, patterns), host
    end

    # A name that isn't ASCII matches no pattern, not even a wildcard it
    # would otherwise end in.
    refute Outbound.allowed?("ü.example", ["*.example"])

    assert {:error, _} = Outbound.parse("bücher.example")
  end

  test "unset, Req's defaults are left alone and every host is allowed" do
    Application.delete_env(:at_mcp, :allowed_hosts)
    before = Req.default_options()
    assert Outbound.install() == :ok
    assert Req.default_options() == before
    assert Outbound.check("https://anywhere.example/") == :ok
  end

  test "set, an allowed host is reached and any other is refused before it is looked up or connected to" do
    {listener, port} = listen()
    Application.put_env(:at_mcp, :allowed_hosts, ["127.0.0.1"])
    :ok = Outbound.install()

    # Allowed: the request reaches the listener.
    assert {:ok, %{status: 200, body: "ok"}} = Req.get("http://127.0.0.1:#{port}/", retry: false)
    assert accepted(listener) == 1

    # The same listener under a name the list doesn't give: refused, and
    # nothing reached it.
    assert {:error, %Outbound.Refused{host: "localhost"} = refused} =
             Req.get("http://localhost:#{port}/", retry: false)

    assert Exception.message(refused) =~ ~s("localhost")
    assert Exception.message(refused) =~ "AT_MCP_ALLOWED_HOSTS"
    assert accepted(listener) == 1

    # A redirect to a host the list doesn't give is a request like any other.
    assert {:error, %Outbound.Refused{host: "elsewhere.invalid"}} =
             Req.get("http://127.0.0.1:#{port}/redirect", retry: false)

    # No lookup of a refused name, while the same lookup is seen when the
    # request is allowed to go (the tracer's own check).
    assert lookups("blocked.invalid", fn ->
             assert {:error, %Outbound.Refused{}} =
                      Req.get("http://blocked.invalid/", retry: false)
           end) == []

    Application.put_env(:at_mcp, :allowed_hosts, ["*.invalid"])

    assert lookups("blocked.invalid", fn ->
             assert {:error, %Req.TransportError{}} =
                      Req.get("http://blocked.invalid/", retry: false)
           end) != []
  end

  # Req drops Authorization on a hop to another origin, but not DPoP, cookies
  # or a 307's body. While the list is set, a credentialed or body-carrying
  # request gets such a redirect back instead of following it; within its own
  # origin, and without credentials, it follows as before.
  test "a credentialed request doesn't follow a redirect to another allowed origin" do
    {listener, port} = listen()
    Application.put_env(:at_mcp, :allowed_hosts, ["127.0.0.1", "localhost"])
    :ok = Outbound.install()
    at = "http://127.0.0.1:#{port}"

    for {label, options} <- [
          authorization: [headers: [authorization: "Bearer t"]],
          dpop: [headers: [dpop: "proof"]],
          cookie: [headers: [cookie: "a=b"]],
          proxy_authorization: [headers: ["proxy-authorization": "Basic eA=="]],
          body: [method: :post, body: "signed"]
        ] do
      before = accepted(listener)

      assert {:ok, %{status: 307}} =
               Req.request([url: at <> "/to-other", retry: false] ++ options),
             "#{label}"

      # Only the request itself reached the listener: the landing was not asked.
      assert accepted(listener) == before + 1, "#{label}"
    end

    # Req's legacy :follow_redirects, which it reads before :redirect, doesn't
    # bring the hop back.
    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      assert {:ok, %{status: 307}} =
               Req.get(at <> "/to-other",
                 headers: [dpop: "proof"],
                 follow_redirects: true,
                 retry: false
               )
    end)

    # The same credential within its own origin follows.
    assert {:ok, %{status: 200, body: "landed"}} =
             Req.get(at <> "/to-same", headers: [dpop: "proof"], retry: false)

    # Without a credential or a body, another allowed origin is followed.
    assert {:ok, %{status: 200, body: "landed"}} = Req.get(at <> "/to-other", retry: false)
  end

  # A redirect's origin is compared on the ports Req connects to: a
  # protocol-relative or relative location on a default port is the same
  # origin, and a different port or host is another.
  test "a redirect's origin is compared on effective ports" do
    cross? = &Outbound.Adapter.cross_origin?/2
    refute cross?.("https://pds.example/a", "//pds.example/b")
    refute cross?.("https://pds.example/a", "https://pds.example:443/b")
    refute cross?.("http://pds.example/a", "//PDS.example:80/b")
    refute cross?.("https://pds.example:8443/a", "/b")
    assert cross?.("https://pds.example/a", "//pds.example:8443/b")
    assert cross?.("https://pds.example/a", "http://pds.example/b")
    assert cross?.("https://pds.example/a", "//other.example/b")
  end

  test "the Jetstream WebSocket is refused the same way" do
    Application.put_env(:at_mcp, :allowed_hosts, ["127.0.0.1"])

    assert {:error, %Outbound.Refused{host: "jetstream.invalid"}} =
             AtMcp.Stream.Jetstream.HTTP1.connect("wss://jetstream.invalid/subscribe", [])
  end

  test "the Spaces helper is given the list at init" do
    Application.put_env(:at_mcp, :allowed_hosts, ["127.0.0.1", "*.example"])

    log =
      Path.join(System.tmp_dir!(), "outbound-helper-#{System.unique_integer([:positive])}.log")

    System.put_env("FAKE_LOG", log)

    on_exit(fn ->
      System.delete_env("FAKE_LOG")
      File.rm(log)
    end)

    {:ok, pid} =
      AtMcp.Spaces.Helper.start_link(
        name: nil,
        enabled: true,
        script: Path.expand("../support/fake_spaces_helper.mjs", __DIR__)
      )

    # Linked to the test, the helper may be gone already by the time this runs.
    on_exit(fn ->
      try do
        GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    assert {:ok, _} =
             AtMcp.Spaces.Helper.call("space.members.remove", %{members: []}, server: pid)

    [init | _] =
      log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    assert init["method"] == "init"
    assert init["params"]["allowedHosts"] == ["127.0.0.1", "*.example"]
  end

  # A one-request-at-a-time HTTP listener on 127.0.0.1 that counts what it
  # accepts: `/redirect` answers a redirect to elsewhere.invalid, anything
  # else 200 "ok".
  defp listen do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(socket)
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    pid = spawn_link(fn -> serve(socket, counter, port) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    {counter, port}
  end

  defp serve(socket, counter, port) do
    {:ok, conn} = :gen_tcp.accept(socket)
    Agent.update(counter, &(&1 + 1))
    {:ok, request} = :gen_tcp.recv(conn, 0, 5_000)
    [_method, path | _] = String.split(request, " ", parts: 3)

    redirect = fn location ->
      "HTTP/1.1 307 Temporary Redirect\r\nlocation: #{location}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    end

    reply =
      case path do
        "/redirect" -> redirect.("http://elsewhere.invalid/")
        # Allowed, but another origin: localhost is not 127.0.0.1.
        "/to-other" -> redirect.("http://localhost:#{port}/landing")
        "/to-same" -> redirect.("/landing")
        "/landing" -> "HTTP/1.1 200 OK\r\ncontent-length: 6\r\nconnection: close\r\n\r\nlanded"
        _ -> "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"
      end

    :ok = :gen_tcp.send(conn, reply)
    :gen_tcp.close(conn)
    serve(socket, counter, port)
  end

  defp accepted(counter), do: Agent.get(counter, & &1)

  # The calls into Erlang's resolvers that name `host` while `fun` runs.
  @resolvers [:inet_gethost_native, :inet_res, :inet_hosts, :inet_db]
  defp lookups(host, fun) do
    for m <- @resolvers, do: :erlang.trace_pattern({m, :_, :_}, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, self()}])

    try do
      fun.()
      Process.sleep(100)
    after
      :erlang.trace(:all, false, [:call])
      for m <- @resolvers, do: :erlang.trace_pattern({m, :_, :_}, false, [:local])
    end

    collect(host, [])
  end

  defp collect(host, acc) do
    receive do
      {:trace, _, :call, {m, f, args}} ->
        if inspect(args, limit: :infinity, printable_limit: :infinity) =~ host,
          do: collect(host, [{m, f} | acc]),
          else: collect(host, acc)
    after
      0 -> acc
    end
  end
end
