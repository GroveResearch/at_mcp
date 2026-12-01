defmodule AtMcp.RequestLogTest do
  use ExUnit.Case, async: false

  setup do
    file = Path.join(System.tmp_dir!(), "request-log-#{System.unique_integer([:positive])}.jsonl")
    Application.put_env(:at_mcp, :request_log, file)

    on_exit(fn ->
      :telemetry.detach({AtMcp.RequestLog, :finch})
      Application.delete_env(:at_mcp, :request_log)
      File.rm(file)
    end)

    %{log: file}
  end

  defp lines(file),
    do: file |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

  test "a request is one line: method, host, NSID, status and times, never its query or headers",
       %{log: file} do
    request = %Finch.Request{
      scheme: :https,
      host: "pds.example",
      port: 443,
      method: "GET",
      path: "/xrpc/com.atproto.repo.getRecord",
      query: "repo=did:plc:x&code=SECRETCODE",
      headers: [{"authorization", "Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ4In0.c2ln"}],
      body: "password=hunter2"
    }

    AtMcp.RequestLog.handle(
      [:finch, :request, :stop],
      %{duration: System.convert_time_unit(12, :millisecond, :native)},
      %{request: request, result: {:ok, %Finch.Response{status: 200}}},
      file
    )

    assert [line] = lines(file)

    assert %{
             "actor" => "at_mcp",
             "method" => "GET",
             "host" => "pds.example",
             "nsid" => "com.atproto.repo.getRecord",
             "status" => 200,
             "ms" => 12,
             "url" => "https://pds.example/xrpc/com.atproto.repo.getRecord"
           } = line

    assert is_binary(line["t"]) and is_binary(line["end"])
    raw = File.read!(file)
    refute raw =~ "SECRETCODE"
    refute raw =~ "eyJ"
    refute raw =~ "hunter2"
    refute raw =~ "repo="
  end

  test "a response Req streamed (its accumulator) gives its status", %{log: file} do
    request = %Finch.Request{
      scheme: :http,
      host: "127.0.0.1",
      port: 3000,
      method: "POST",
      path: "/oauth/par",
      headers: [],
      body: nil,
      query: nil
    }

    AtMcp.RequestLog.handle(
      [:finch, :request, :stop],
      %{duration: 0},
      %{request: request, result: {:ok, {Req.new(), {201, [], "", []}}}},
      file
    )

    assert [%{"status" => 201, "path" => "/oauth/par", "host" => "127.0.0.1:3000"} = line] =
             lines(file)

    refute Map.has_key?(line, "nsid")
  end

  test "attached, a real request through Req is logged, a failed one with what failed",
       %{log: file} do
    :ok = AtMcp.RequestLog.attach()

    # Nothing listens on port 1: the connection is refused.
    {:error, _} = Req.get("http://127.0.0.1:1/xrpc/com.example.ping?token=SECRET", retry: false)

    assert [%{"host" => "127.0.0.1:1", "nsid" => "com.example.ping", "status" => nil} = line] =
             lines(file)

    assert is_binary(line["failed"])
    refute File.read!(file) =~ "SECRET"
    # Only the service's user reads it.
    assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600
  end

  test "a log moved or deleted (rotated) is made again 0600, and a looser one narrowed, before a write",
       %{log: file} do
    :ok = AtMcp.RequestLog.attach()
    {:error, _} = Req.get("http://127.0.0.1:1/xrpc/com.example.ping", retry: false)
    File.rm!(file)
    {:error, _} = Req.get("http://127.0.0.1:1/xrpc/com.example.ping", retry: false)
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600

    File.chmod!(file, 0o644)
    {:error, _} = Req.get("http://127.0.0.1:1/xrpc/com.example.ping", retry: false)
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    assert length(lines(file)) == 2
  end

  test "a line is written only once the open file is 0600: a chmod that fails writes nothing",
       %{log: file} do
    File.write!(file, "")
    File.chmod!(file, 0o644)
    Application.put_env(:at_mcp, :request_log_chmod, fn _ -> {:error, :eperm} end)
    on_exit(fn -> Application.delete_env(:at_mcp, :request_log_chmod) end)

    assert AtMcp.RequestLog.append_private(file, "line\n") == :skipped
    assert File.read!(file) == ""

    # A chmod that "succeeds" but leaves the file loose is caught on the
    # open file itself.
    Application.put_env(:at_mcp, :request_log_chmod, fn _ -> :ok end)
    assert AtMcp.RequestLog.append_private(file, "line\n") == :skipped
    assert File.read!(file) == ""

    Application.delete_env(:at_mcp, :request_log_chmod)
    assert AtMcp.RequestLog.append_private(file, "line\n") == :ok
    assert File.read!(file) == "line\n"
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
  end

  test "unset, nothing is attached and nothing written", %{log: file} do
    Application.delete_env(:at_mcp, :request_log)
    :ok = AtMcp.RequestLog.attach()
    {:error, _} = Req.get("http://127.0.0.1:1/xrpc/com.example.ping", retry: false)
    refute File.exists?(file)
  end
end
