Code.require_file("../../rel/notices.exs", __DIR__)
Code.require_file("../../rel/node.exs", __DIR__)

defmodule AtMcp.ReleaseNodeTest do
  @moduledoc """
  The release bundles Node.js for the Spaces helper (`rel/node.exs`): only
  `bin/node`, from the pinned archive with its pinned SHA-256, and only when
  its LICENSE matches the notices the release ships. No network here: the
  archives are made by the test.
  """
  use ExUnit.Case, async: true

  @version AtMcp.ReleaseNode.version()

  setup do
    root = Path.join(System.tmp_dir!(), "at-mcp-node-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    File.mkdir_p!(Path.join(root, "notices/node-#{@version}"))
    File.write!(Path.join(root, "notices/node-#{@version}/LICENSE"), "Node.js terms\n")
    release = %{path: Path.join(root, "release"), applications: %{at_mcp: %{vsn: ~c"9.9.9"}}}
    %{root: root, release: release, notices: Path.join(root, "notices")}
  end

  # A Node.js archive as nodejs.org lays it out, with more in it than bin/node.
  defp archive(root, top, license) do
    src = Path.join(root, "src")
    File.mkdir_p!(Path.join([src, top, "bin"]))
    File.mkdir_p!(Path.join([src, top, "lib/node_modules/npm"]))
    File.write!(Path.join([src, top, "bin/node"]), "#!/bin/sh\necho v#{@version}\n")
    File.write!(Path.join([src, top, "bin/npm"]), "npm")
    File.write!(Path.join([src, top, "lib/node_modules/npm/index.js"]), "npm")
    File.write!(Path.join([src, top, "LICENSE"]), license)
    path = Path.join(root, "#{top}.tar.gz")

    :ok =
      :erl_tar.create(
        String.to_charlist(path),
        [{String.to_charlist(top), String.to_charlist(Path.join(src, top))}],
        [:compressed]
      )

    path
  end

  defp bin(release), do: Path.join(release.path, "lib/at_mcp-9.9.9/priv/node/bin/node")

  test "only bin/node goes into the release, executable, when the archive's LICENSE matches the notices",
       ctx do
    top = "node-v#{@version}-linux-x64"
    path = archive(ctx.root, top, "Node.js terms\n")

    :ok = AtMcp.ReleaseNode.extract!(path, top, bin(ctx.release), ctx.notices)

    assert File.read!(bin(ctx.release)) =~ "echo v#{@version}"
    assert Bitwise.band(File.stat!(bin(ctx.release)).mode, 0o777) == 0o755

    assert Path.wildcard(Path.join(ctx.release.path, "**/*"), match_dot: true)
           |> Enum.filter(&File.regular?/1) == [bin(ctx.release)]
  end

  test "an archive whose LICENSE differs from the notices stops the release", ctx do
    top = "node-v#{@version}-linux-x64"
    path = archive(ctx.root, top, "other terms\n")

    assert_raise RuntimeError, ~r/LICENSE doesn't match .*update the notices/, fn ->
      AtMcp.ReleaseNode.extract!(path, top, bin(ctx.release), ctx.notices)
    end

    refute File.exists?(bin(ctx.release))
  end

  test "an archive that isn't the pinned one is refused, downloaded or cached, and removed",
       ctx do
    cache = Path.join(ctx.root, "cache")

    fetch = fn _url, to ->
      File.cp!(archive(ctx.root, "node-v#{@version}-linux-x64", "Node.js terms\n"), to)
      :ok
    end

    for strict <- [true, false] do
      assert_raise RuntimeError, ~r/not the pinned c54118104acc/, fn ->
        AtMcp.ReleaseNode.install(ctx.release,
          strict: strict,
          platform: {:linux, :x86_64},
          cache: cache,
          fetch: fetch,
          notices: ctx.notices
        )
      end

      assert File.ls!(cache) == []
      refute File.exists?(bin(ctx.release))
    end
  end

  test "a build for distribution fails without Node; a local build goes on without it", ctx do
    opts = [cache: Path.join(ctx.root, "cache"), notices: ctx.notices]
    offline = fn _url, _to -> {:error, "no network"} end

    assert_raise RuntimeError,
                 ~r/Could not download https:\/\/nodejs.org\/dist\/v#{@version}\//,
                 fn ->
                   AtMcp.ReleaseNode.install(
                     ctx.release,
                     [strict: true, platform: {:linux, :x86_64}, fetch: offline] ++ opts
                   )
                 end

    assert_raise RuntimeError, ~r/No Node.js .* archive is pinned for \{:linux, :riscv64\}/, fn ->
      AtMcp.ReleaseNode.install(ctx.release, [strict: true, platform: {:linux, :riscv64}] ++ opts)
    end

    ExUnit.CaptureIO.capture_io(fn ->
      assert AtMcp.ReleaseNode.install(
               ctx.release,
               [strict: false, platform: {:linux, :x86_64}, fetch: offline] ++ opts
             ) == nil

      assert AtMcp.ReleaseNode.install(
               ctx.release,
               [strict: false, platform: {:linux, :riscv64}] ++ opts
             ) ==
               nil
    end)
  end

  test "both release platforms are pinned, each with a SHA-256, and their notices are in the repository" do
    assert Map.keys(AtMcp.ReleaseNode.archives()) |> Enum.sort() ==
             [{:darwin, :aarch64}, {:linux, :x86_64}]

    for {_, {_name, digest}} <- AtMcp.ReleaseNode.archives(),
        do: assert(digest =~ ~r/\A[0-9a-f]{64}\z/)

    notices = Path.expand("../../rel/notices/node-#{@version}", __DIR__)
    assert File.regular?(Path.join(notices, "LICENSE"))
    assert File.read!(Path.join(notices, "SOURCE")) =~ "v#{@version}"
  end

  test "a bundled Node.js's notices go into the release's licenses with the rest", ctx do
    File.mkdir_p!(Path.join(ctx.release.path, "lib"))

    for entry <- ["otp-1", "elixir-1", "openssl-1", "node-#{@version}"] do
      dir = Path.join(ctx.notices, entry)
      File.mkdir_p!(dir)
      if entry != "node-#{@version}", do: File.write!(Path.join(dir, "LICENSE"), entry)
      text = File.read!(Path.join(dir, "LICENSE"))
      digest = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
      File.write!(Path.join(dir, "SHA256SUMS"), digest <> "  LICENSE\n")
    end

    :ok =
      AtMcp.ReleaseNotices.copy!(
        ctx.release.path,
        %{},
        [otp: "1", elixir: "1", openssl: "1", node: @version, strict: true],
        ctx.notices
      )

    assert File.read!(Path.join(ctx.release.path, "licenses/bundled/node/LICENSE")) ==
             "Node.js terms\n"
  end
end
