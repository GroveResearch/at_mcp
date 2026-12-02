defmodule AtMcp.ReleaseNode do
  @moduledoc false
  # The Node.js runtime the release bundles for the Spaces helper
  # (`AtMcp.Spaces.Helper`), so a release needs nothing else installed. Only
  # `bin/node` is shipped, in the at_mcp application's `priv/node/bin/`, where
  # the helper looks before the PATH; `AT_MCP_NODE` still overrides it.
  #
  # The pin is here and nowhere else: the version, and each platform's
  # archive with its SHA-256 as https://nodejs.org/dist/vVERSION/SHASUMS256.txt
  # gives it. An archive whose digest differs is refused, downloaded or
  # cached. Its LICENSE must match `rel/notices/node-VERSION/`, so a pin bump
  # can't ship without its notices. A Node security release is a pin bump and
  # a patch release (CONTRIBUTING.md, "Publish a release").

  @version "22.23.5"

  @archives %{
    {:linux, :x86_64} =>
      {"linux-x64", "c54118104acc524633b5abe106bbf44a53126ec8b4e5fa105cb92b5d7de8a1a1"},
    {:darwin, :aarch64} =>
      {"darwin-arm64", "e7131995759b61a0170b646010d2ad35a5d37b4cb0d471f3e8317eac6f742f3d"}
  }

  def version, do: @version
  def archives, do: @archives

  @doc """
  Puts `bin/node` into the release. Returns the bundled version, or nil when
  a local build (not strict) can't bundle it: an unsupported platform, or no
  network. A strict build (CI, or RELEASE_VERSION set) fails instead.
  """
  def install(release, opts \\ []) do
    strict = Keyword.get(opts, :strict, AtMcp.ReleaseNotices.strict?())
    platform = Keyword.get_lazy(opts, :platform, &platform/0)
    cache = Keyword.get(opts, :cache, Path.join(Mix.Project.build_path(), "../node"))
    fetch = Keyword.get(opts, :fetch, &download/2)
    notices = Keyword.get(opts, :notices, Path.join(__DIR__, "notices"))

    case Map.fetch(@archives, platform) do
      {:ok, {name, digest}} ->
        archive = Path.join(cache, "node-v#{@version}-#{name}.tar.gz")

        with :ok <- cached_or_fetched(archive, fetch, strict) do
          check_digest!(archive, digest)
          bin = Path.join(app_priv(release), "node/bin/node")
          extract!(archive, "node-v#{@version}-#{name}", bin, notices)
          @version
        end

      :error ->
        if strict,
          do: raise("No Node.js #{@version} archive is pinned for #{inspect(platform)}"),
          else: skip("no Node.js archive is pinned for #{inspect(platform)}")
    end
  end

  defp cached_or_fetched(archive, fetch, strict) do
    if File.regular?(archive) do
      :ok
    else
      File.mkdir_p!(Path.dirname(archive))
      url = "https://nodejs.org/dist/v#{@version}/#{Path.basename(archive)}"

      case fetch.(url, archive) do
        :ok ->
          :ok

        {:error, why} ->
          File.rm(archive)

          if strict,
            do: raise("Could not download #{url}: #{why}"),
            else: skip("#{url} could not be downloaded (#{why})")
      end
    end
  end

  defp skip(why) do
    Mix.shell().info(
      "This local build doesn't bundle Node.js: #{why}. The Spaces helper uses AT_MCP_NODE or the node on the PATH."
    )

    nil
  end

  def check_digest!(archive, digest) do
    actual = :crypto.hash(:sha256, File.read!(archive)) |> Base.encode16(case: :lower)

    if actual != digest do
      File.rm(archive)
      raise "#{Path.basename(archive)} has SHA-256 #{actual}, not the pinned #{digest}"
    end

    :ok
  end

  # Only bin/node, and the LICENSE to check against the notices.
  def extract!(archive, top, bin, notices) do
    tmp = Path.join(System.tmp_dir!(), "at_mcp-node-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    try do
      wanted = [~c"#{top}/bin/node", ~c"#{top}/LICENSE"]

      :ok =
        :erl_tar.extract(String.to_charlist(archive), [
          :compressed,
          {:cwd, String.to_charlist(tmp)},
          {:files, wanted}
        ])

      license = File.read!(Path.join([tmp, top, "LICENSE"]))
      expected = Path.join([notices, "node-#{@version}", "LICENSE"])

      if not File.regular?(expected) or File.read!(expected) != license,
        do: raise("Node.js #{@version}'s LICENSE doesn't match #{expected}: update the notices")

      File.mkdir_p!(Path.dirname(bin))
      File.cp!(Path.join([tmp, top, "bin/node"]), bin)
      File.chmod!(bin, 0o755)
    after
      File.rm_rf!(tmp)
    end
  end

  defp app_priv(release) do
    vsn = to_string(release.applications[:at_mcp][:vsn])
    Path.join([release.path, "lib", "at_mcp-#{vsn}", "priv"])
  end

  def platform do
    os =
      case :os.type() do
        {:unix, :linux} -> :linux
        {:unix, :darwin} -> :darwin
        other -> other
      end

    arch =
      case :erlang.system_info(:system_architecture) |> to_string() |> String.split("-") do
        ["x86_64" | _] -> :x86_64
        [a | _] when a in ["aarch64", "arm64"] -> :aarch64
        [a | _] -> a
      end

    {os, arch}
  end

  defp download(url, path) do
    Application.ensure_all_started(:req)

    case Req.get(url, into: File.stream!(path), retry: :transient, max_retries: 3) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status}} -> {:error, "HTTP #{status}"}
      {:error, error} -> {:error, Exception.message(error)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end
end
