defmodule AtMcp.HTTPPoolTest do
  @moduledoc """
  #529: a pooled keep-alive connection dropped on the way while idle (a NAT
  or proxy forgetting it, a suspended machine) takes the next request and
  never answers. at_mcp's pools never reuse a connection idle that long, and
  a GET on a connection found closed is sent once more on a fresh one.
  """
  # Sets :http_conn_max_idle_ms and Req's default options.
  use ExUnit.Case, async: false

  setup do
    previous = Application.fetch_env(:at_mcp, :http_conn_max_idle_ms)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:at_mcp, :http_conn_max_idle_ms, value)
        :error -> Application.delete_env(:at_mcp, :http_conn_max_idle_ms)
      end
    end)

    :ok
  end

  # A server whose connections each answer `answered` requests, then do
  # what `after_that` says with the next: `:silent` reads it and never
  # answers, keeping the socket open (a connection dropped on the way, seen
  # from the client), `:close` closes at once. Every accepted connection is
  # reported to the test.
  defp server(after_that, answered \\ 1, family \\ :inet) do
    owner = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, family, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    host = if family == :inet6, do: "[::1]", else: "127.0.0.1"

    acceptor =
      spawn_link(fn -> accept(listen, owner, after_that, answered) end)

    on_exit(fn ->
      Process.unlink(acceptor)
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listen)
    end)

    "http://#{host}:#{port}/xrpc/com.atproto.server.describeServer"
  end

  defp accept(listen, owner, after_that, answered) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        send(owner, :connected)
        pid = spawn(fn -> serve(socket, after_that, answered) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        accept(listen, owner, after_that, answered)

      _ ->
        :ok
    end
  end

  defp serve(socket, after_that, left) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _request} when left > 0 ->
        body = ~s({"did":"did:web:pds.test"})

        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <>
            body
        )

        serve(socket, after_that, left - 1)

      {:ok, _request} when after_that == :close ->
        :gen_tcp.close(socket)

      {:ok, _request} ->
        Process.sleep(:infinity)

      _ ->
        :ok
    end
  end

  defp get(url, adapter, extra \\ []) do
    Req.get(
      url,
      [adapter: adapter, retry: false, receive_timeout: 1_000] ++ extra
    )
  end

  defp connections do
    receive do
      :connected -> 1 + connections()
    after
      0 -> 0
    end
  end

  test "a connection idle past the cap is not reused, so a silently dropped one costs nothing" do
    Application.put_env(:at_mcp, :http_conn_max_idle_ms, 200)

    # As describeServer is read: its own connect timeout, so a pool of its
    # own; and with no options, the default pool.
    for extra <- [[connect_options: [timeout: 5_000]], []] do
      url = server(:silent)
      assert {:ok, %{status: 200}} = get(url, AtMcp.HTTPPool, extra)
      Process.sleep(400)

      assert {:ok, %{status: 200, body: %{"did" => "did:web:pds.test"}}} =
               get(url, AtMcp.HTTPPool, extra)

      assert connections() == 2
    end
  end

  test "Req's own pool reuses the dropped connection and waits out the timeout (the #529 failure)" do
    url = server(:silent)
    assert {:ok, %{status: 200}} = get(url, Req.Finch, connect_options: [timeout: 5_000])
    Process.sleep(400)

    assert {:error, %Req.TransportError{reason: :timeout}} =
             get(url, Req.Finch, connect_options: [timeout: 5_000])

    assert connections() == 1
  end

  test "a GET on a reused connection found closed is sent once more, on a fresh one" do
    url = server(:close)
    assert {:ok, %{status: 200}} = get(url, AtMcp.HTTPPool)
    assert {:ok, %{status: 200}} = get(url, AtMcp.HTTPPool)
    assert connections() == 2
  end

  # A proof sent twice is refused as a replay (AtMcp.ProtoRuneHTTP).
  test "a GET carrying a DPoP proof is never sent twice" do
    url = server(:close)
    assert {:ok, %{status: 200}} = get(url, AtMcp.HTTPPool)

    assert {:error, %Req.TransportError{reason: :closed}} =
             get(url, AtMcp.HTTPPool, headers: [{"dpop", "proof"}])

    assert connections() == 1
  end

  # Spaces.Guard's trusted path passes inet6: false; Req connects to an IPv6
  # literal over IPv6 whatever it says, and so must the pool started here.
  test "an IPv6 literal host is reached over IPv6, even with inet6: false" do
    url = server(:close, 1, :inet6)
    assert {:ok, %{status: 200}} = get(url, AtMcp.HTTPPool, inet6: false)
  end

  test "Finch pool options under :finch get the cap" do
    Application.put_env(:at_mcp, :http_conn_max_idle_ms, 200)
    url = server(:silent)
    assert {:ok, %{status: 200}} = get(url, AtMcp.HTTPPool, finch: [pool_timeout: 1_000])
    Process.sleep(400)
    assert {:ok, %{status: 200}} = get(url, AtMcp.HTTPPool, finch: [pool_timeout: 1_000])
    assert connections() == 2
  end

  # Spaces.Guard stops a pool only once no request can be in flight on it;
  # should one still be gone between its lookup and the request, that is a
  # failed request, never a crash of its caller.
  test "a pool gone before the request is a closed connection, not a crash" do
    url = server(:silent)

    assert {:error, %Req.TransportError{reason: :closed}} =
             get(url, AtMcp.HTTPPool, finch: [name: AtMcp.HTTPPoolTest.NoSuchPool])
  end

  # #627: Finch registers a pool's top supervisor before the processes a
  # request calls, so a request in between met one that wasn't there.
  test "requests that arrive while their pool is starting wait for it" do
    url = server(:silent, 1_000)

    for round <- 1..15 do
      # A connect timeout nobody else uses: a pool nobody started.
      options = [connect_options: [timeout: 40_000 + round]]
      gate = make_ref()

      tasks =
        for _ <- 1..24 do
          Task.async(fn ->
            receive do: (^gate -> :ok)

            try do
              get(url, AtMcp.HTTPPool, options)
            catch
              :exit, reason -> {:exit, reason}
            end
          end)
        end

      for task <- tasks, do: send(task.pid, gate)

      for answer <- Task.await_many(tasks, 10_000),
          do: assert({:ok, %{status: 200}} = answer)
    end
  end

  test "a POST is never sent twice" do
    url = server(:close)
    post = fn -> Req.post(url, adapter: AtMcp.HTTPPool, retry: false, json: %{}) end
    assert {:ok, %{status: 200}} = post.()
    assert {:error, %Req.TransportError{reason: :closed}} = post.()
    assert connections() == 1
  end

  test "install makes it Req's adapter, and keeps a test's own" do
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)

    Req.default_options(Keyword.delete(previous, :adapter))
    :ok = AtMcp.UserAgent.install()
    assert Req.default_options()[:adapter] == AtMcp.HTTPPool

    Req.default_options(adapter: AtMcp.TestDirectRouteAdapter)
    :ok = AtMcp.UserAgent.install()
    assert Req.default_options()[:adapter] == AtMcp.TestDirectRouteAdapter
  end
end
