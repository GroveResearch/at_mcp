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

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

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
    pid = spawn_link(fn -> serve(socket, counter) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    {counter, port}
  end

  defp serve(socket, counter) do
    {:ok, conn} = :gen_tcp.accept(socket)
    Agent.update(counter, &(&1 + 1))
    {:ok, request} = :gen_tcp.recv(conn, 0, 5_000)

    reply =
      if String.starts_with?(request, "GET /redirect "),
        do:
          "HTTP/1.1 302 Found\r\nlocation: http://elsewhere.invalid/\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
        else: "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"

    :ok = :gen_tcp.send(conn, reply)
    :gen_tcp.close(conn)
    serve(socket, counter)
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
