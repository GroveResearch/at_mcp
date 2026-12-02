defmodule AtMcp.RequestLog do
  @moduledoc """
  Every outbound request at_mcp makes, one JSON line each, to the file
  `AT_MCP_REQUEST_LOG` names (`:request_log`), for a person or a test
  harness reading what at_mcp asked of which server. Off unless set.

  Each line: `t` (when it started) and `end`, `ms`, `actor` (`at_mcp`, or
  `spaces_helper` for the Spaces helper's own requests, which it writes to
  the same file), `method`, `host`, `nsid` (an XRPC method) or `path`
  (anything else), `status` (or `failed`, naming the transport error), and
  `url`: scheme, host and path only. Never a query, a header or a body, so
  never a token, a code or a password.

  at_mcp's requests are read from Finch's telemetry, so every HTTP client
  call through Req is logged, whichever module made it.
  """

  @handler {__MODULE__, :finch}

  @doc "The file requests are logged to, or nil."
  def path, do: Application.get_env(:at_mcp, :request_log)

  @doc "Starts logging when a file is set; a no-op otherwise."
  def attach do
    case path() do
      nil ->
        :ok

      file ->
        File.mkdir_p!(Path.dirname(file))
        :telemetry.detach(@handler)

        :telemetry.attach(
          @handler,
          [:finch, :request, :stop],
          &__MODULE__.handle/4,
          file
        )
    end
  end

  @doc false
  def handle(_event, %{duration: duration}, %{request: request, result: result}, file) do
    ms = System.convert_time_unit(duration, :native, :millisecond)
    ended = DateTime.utc_now()

    line(file, %{
      t: ended |> DateTime.add(-ms, :millisecond) |> DateTime.to_iso8601(),
      end: DateTime.to_iso8601(ended),
      ms: ms,
      method: request.method,
      scheme: request.scheme,
      # A request pinned to an address it checked (`AtMcp.Spaces.Guard`)
      # names its origin in its Host header: that is logged, not the
      # address.
      host: named_host(request),
      port: if(named_host(request) == request.host, do: request.port),
      path: request.path,
      result: result
    })
  rescue
    _ -> :ok
  end

  def handle(_event, _measurements, _metadata, _file), do: :ok

  defp named_host(%{headers: headers, host: host}) when is_list(headers) do
    Enum.find_value(headers, host, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        if String.downcase(name) == "host", do: value

      _ ->
        nil
    end)
  end

  defp named_host(%{host: host}), do: host

  @doc false
  # The line for one request: only the fields above.
  def line(file, %{} = r) do
    host = host(r.host, r.scheme, r.port)
    path = r.path || "/"
    nsid = nsid(path)

    entry =
      %{
        t: r.t,
        end: r.end,
        ms: r.ms,
        actor: "at_mcp",
        method: r.method,
        host: host,
        status: status(r.result),
        url: "#{r.scheme}://#{host}#{path}"
      }
      |> Map.merge(if nsid, do: %{nsid: nsid}, else: %{path: path})
      |> Map.merge(failed(r.result))

    append_private(file, Jason.encode!(entry) <> "\n")
  end

  # Only the service's user reads the file: a URL's path is logged, and a
  # path may hold a secret (a webhook-style address). Each line opens the
  # file (making it if it was moved or deleted), sets 0600, checks on the
  # open file itself that it is 0600, and only then writes; anything that
  # fails skips the line, never writing to a file others could read.
  @doc false
  def append_private(file, data) do
    case :file.open(file, [:append, :raw, :binary]) do
      {:ok, fd} ->
        try do
          with :ok <- chmod(file),
               {:ok, info} <- :file.read_file_info(fd),
               0o600 <- Bitwise.band(elem(info, 7), 0o777),
               :ok <- :file.write(fd, data) do
            :ok
          else
            _ -> :skipped
          end
        after
          :file.close(fd)
        end

      _ ->
        :skipped
    end
  end

  # A seam for the test of a chmod that fails.
  defp chmod(file) do
    case Application.get_env(:at_mcp, :request_log_chmod) do
      nil -> :file.change_mode(file, 0o600)
      fun -> fun.(file)
    end
  end

  defp host(host, scheme, port) when scheme in [:https, "https"] and port in [443, nil], do: host
  defp host(host, scheme, port) when scheme in [:http, "http"] and port in [80, nil], do: host
  defp host(host, _scheme, port), do: "#{host}:#{port}"

  defp nsid("/xrpc/" <> rest), do: rest |> String.split("/") |> hd()
  defp nsid(_path), do: nil

  # Finch.request answers {:ok, response}; a stream (as Req uses it) its
  # accumulator, which holds the status; a failure {:error, exception} or,
  # from a stream, {:error, exception, acc}.
  defp status({:ok, acc}), do: status_in(acc)
  defp status(_), do: nil

  # Req's stream accumulator is {request, response}, its response a
  # %Req.Response{} or a tuple led by the status ({status, headers, body,
  # trailers}).
  defp status_in(%{status: status}) when is_integer(status), do: status

  defp status_in(t) when is_tuple(t) and tuple_size(t) >= 3 and is_integer(elem(t, 0)),
    do: elem(t, 0)

  defp status_in({_request, response}), do: status_in(response)
  defp status_in(_), do: nil

  defp failed({:error, e, _acc}), do: failed({:error, e})
  defp failed({:error, %{__exception__: true} = e}), do: %{failed: inspect(e.__struct__)}
  defp failed({:error, _}), do: %{failed: "error"}
  defp failed(_), do: %{}
end
