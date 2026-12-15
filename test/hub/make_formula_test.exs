defmodule Hub.MakeFormulaTest do
  # Stage either formula from a local archive and its .sha256; no network, gh or brew.
  # The script cds to its checkout. Use an empty checkout and a separate folder for the
  # archive, so a write to either shows up.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../../rel/make-formula.sh", __DIR__)
  @v "0.1.0-pre.19-3-gab12ab1"
  @asset "agent-hub-#{@v}-macos-arm64.tar.gz"
  @commit String.duplicate("ab12", 10)

  setup %{tmp_dir: tmp} do
    checkout = Path.join(tmp, "checkout")
    File.mkdir_p!(Path.join(checkout, "rel"))
    File.cp!(@script, Path.join(checkout, "rel/make-formula.sh"))
    here = Path.join(tmp, "here")
    File.mkdir_p!(here)
    %{checkout: checkout, here: here, tmp: tmp}
  end

  # {status, stdout, stderr}, run from `here`
  defp stage(ctx, args) do
    err = Path.join(ctx.tmp, "stderr")

    {out, status} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s(exec sh "$0" "$@" 2>"$ERR"),
          Path.join(ctx.checkout, "rel/make-formula.sh") | args
        ],
        cd: ctx.here,
        env: [{"ERR", err}]
      )

    {status, out, File.read!(err)}
  end

  # agent-hub-V/{BUILD,README.md,THIRD-PARTY-NOTICES/README.md} as `name` in `here`, with its
  # .sha256 ("<hash>  <name>"). Options: name, build (its text, or :none), files (which of
  # the two READMEs), sum (the .sha256's text, or false for none)
  defp archive(ctx, opts \\ []) do
    name = opts[:name] || @asset
    src = Path.join(ctx.tmp, "src-#{System.unique_integer([:positive])}")
    top = Path.join(src, "agent-hub-#{@v}")
    File.mkdir_p!(Path.join(top, "THIRD-PARTY-NOTICES"))
    build = Keyword.get(opts, :build, "agent-hub #{@v} (commit #{@commit})\n")
    if build != :none, do: File.write!(Path.join(top, "BUILD"), build)
    files = Keyword.get(opts, :files, ["README.md", "THIRD-PARTY-NOTICES/README.md"])
    for f <- files, do: File.write!(Path.join(top, f), "text\n")
    path = Path.join(ctx.here, name)
    {_, 0} = System.cmd("tar", ["-czf", path, "-C", src, "agent-hub-#{@v}"])
    hex = Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)
    sum = Keyword.get(opts, :sum, "#{hex}  #{name}\n")
    if sum != false, do: File.write!(path <> ".sha256", sum)
    hex
  end

  # the checkout as a git repository with origin at `url`, and a gh stand-in first on PATH
  # that prints the release's .sha256 line and records that it ran
  defp with_origin(ctx, url) do
    {_, 0} = System.cmd("git", ["init", "-q", ctx.checkout])
    {_, 0} = System.cmd("git", ["-C", ctx.checkout, "remote", "add", "origin", url])
    bin = Path.join(ctx.tmp, "bin")
    File.mkdir_p!(bin)
    sha = String.duplicate("c0", 32)

    File.write!(Path.join(bin, "gh"), """
    #!/bin/sh
    echo "$*" >"#{Path.join(ctx.tmp, "gh.args")}"
    echo "#{sha}  agent-hub-#{@v}-macos-arm64.tar.gz"
    """)

    File.chmod!(Path.join(bin, "gh"), 0o755)
    {[{"PATH", bin <> ":" <> System.get_env("PATH")}], sha}
  end

  defp render_release(ctx, env) do
    System.cmd(
      "sh",
      ["-c", ~s(exec sh "$0" "$@" 2>&1), Path.join(ctx.checkout, "rel/make-formula.sh"), @v],
      cd: ctx.here,
      env: env
    )
  end

  test "rendering for a release is refused when origin is not the formula's repository", ctx do
    [_, repo] = Regex.run(~r/^repo=(\S+)$/m, File.read!(@script))
    {env, _} = with_origin(ctx, "git@github.com:someone/old-name.git")
    {out, 1} = render_release(ctx, env)

    assert out ==
             "make-formula: origin is someone/old-name, but the formula installs from #{repo} (repo= in rel/make-formula.sh): a release published from here would not be where the formula looks\n"

    refute File.exists?(Path.join(ctx.tmp, "gh.args"))
    refute File.exists?(Path.join(ctx.checkout, "Formula"))
  end

  test "with origin the formula's repository, in any URL form, the release is rendered", ctx do
    [_, repo] = Regex.run(~r/^repo=(\S+)$/m, File.read!(@script))
    {env, sha} = with_origin(ctx, "https://github.com/#{String.upcase(repo)}.git")
    {out, 0} = render_release(ctx, env)
    assert out =~ "wrote Formula/agent-hub.rb (v#{@v}"
    args = File.read!(Path.join(ctx.tmp, "gh.args"))
    assert args =~ "--repo #{repo} "
    assert args =~ "--pattern #{@asset}.sha256 "
    rb = File.read!(Path.join(ctx.checkout, "Formula/agent-hub.rb"))
    assert rb =~ ~s(sha256 "#{sha}")
    # the public form: the asset by its plain URL, no gh login for an install
    assert rb =~
             ~s(url "https://github.com/#{repo}/releases/download/v#{@v}/agent-hub-#{@v}-macos-arm64.tar.gz"\n)

    refute rb =~ "GhReleaseDownloadStrategy"
    refute rb =~ "conflicts_with"
    assert rb =~ "https://github.com/#{repo}/blob/main/docs/hub-brew-install.md"
    assert {"formula: v#{@v}\n", 0} = check(ctx)
  end

  defp check(ctx) do
    System.cmd("sh", ["-c", ~s(exec sh "$0" --check 2>&1), "rel/make-formula.sh"],
      cd: ctx.checkout
    )
  end

  test "--check takes the committed formula's form: a private fork's keeps its gh download",
       ctx do
    archive(ctx)
    {_, 0} = System.cmd("git", ["init", "-q", ctx.checkout])
    assert {0, rb, ""} = stage(ctx, ["--private", @asset])
    File.mkdir_p!(Path.join(ctx.checkout, "Formula"))
    File.write!(Path.join(ctx.checkout, "Formula/agent-hub.rb"), rb)
    assert {"formula: v#{@v}\n", 0} = check(ctx)

    # the public form of the same release is checked as public
    assert {0, public, ""} = stage(ctx, ["--public", @asset])
    File.write!(Path.join(ctx.checkout, "Formula/agent-hub.rb"), public)
    assert {"formula: v#{@v}\n", 0} = check(ctx)

    # an edited one is not
    File.write!(Path.join(ctx.checkout, "Formula/agent-hub.rb"), public <> "# edited\n")
    assert {out, 1} = check(ctx)
    assert out =~ "differs from what rel/make-formula.sh renders"
  end

  defp left_alone!(ctx, archive_files) do
    assert File.ls!(ctx.checkout) == ["rel"]
    assert File.ls!(Path.join(ctx.checkout, "rel")) == ["make-formula.sh"]
    assert Enum.sort(File.ls!(ctx.here)) == Enum.sort(archive_files)
  end

  test "the public formula on stdout, nothing on stderr, nothing written", ctx do
    hex = archive(ctx)
    # the archive named relative to the folder it is run from
    assert {0, rb, ""} = stage(ctx, ["--public", "owner-x/releases.repo", @asset])

    assert rb =~
             ~s(url "https://github.com/owner-x/releases.repo/releases/download/v#{@v}/#{@asset}"\n)

    assert rb =~ ~s(  homepage "https://github.com/owner-x/releases.repo"\n)
    # no other repository anywhere in it
    assert Regex.scan(~r{github\.com/([^/"\s]+/[^/"\s]+)}, rb, capture: :all_but_first)
           |> Enum.uniq() == [["owner-x/releases.repo"]]

    assert rb =~ ~s(  version "#{@v}"\n)
    assert rb =~ ~s(  sha256 "#{hex}"\n)
    assert rb =~ ~s(  license "MIT"\n)
    refute rb =~ "using:"
    refute rb =~ "GhReleaseDownloadStrategy"
    refute rb =~ "conflicts_with"
    assert rb =~ ~s(prefix.install "README.md")
    assert rb =~ ~s(assert_path_exists opt_prefix/"README.md")
    assert rb =~ ~s(assert_path_exists libexec/"THIRD-PARTY-NOTICES/README.md")
    left_alone!(ctx, [@asset, @asset <> ".sha256"])

    # an absolute path gives the same formula
    assert {0, ^rb, ""} =
             stage(ctx, ["--public", "owner-x/releases.repo", Path.join(ctx.here, @asset)])

    # without OWNER/REPO: repo= of the script
    [_, repo] = Regex.run(~r/^repo=(\S+)$/m, File.read!(@script))
    assert {0, own, ""} = stage(ctx, ["--public", @asset])
    assert own == String.replace(rb, "owner-x/releases.repo", repo)
  end

  test "the private formula pins the unpublished archive and keeps the private downloader", ctx do
    hex = archive(ctx)
    assert {0, rb, ""} = stage(ctx, ["--private", @asset])

    assert rb =~
             ~s(url "https://github.com/oliver-kriska/agent-hub/releases/download/v#{@v}/#{@asset}")

    assert rb =~ "using: AgentHubGhReleaseDownloadStrategy"
    assert rb =~ ~s(version "#{@v}")
    assert rb =~ ~s(sha256 "#{hex}")
    left_alone!(ctx, [@asset, @asset <> ".sha256"])
  end

  test "the documented staging command replaces the old formula only on success", ctx do
    guide = File.read!(Path.expand("../../docs/hub-brew-install.md", __DIR__))

    [stage] =
      for [_, sh] <- Regex.scan(~r/```sh\n(.*?)\n```/s, guide),
          sh =~ "rel/make-formula.sh --public",
          do: sh

    package = Path.join(ctx.checkout, "_build/package")
    File.mkdir_p!(package)
    hash = archive(%{ctx | here: package}, sum: false)
    formula = Path.join(package, "agent-hub.rb")
    File.write!(formula, "previous formula\n")

    opts = [
      cd: ctx.checkout,
      env: [{"V", @v}, {"RELEASE_REPO", "owner/releases"}],
      stderr_to_stdout: true
    ]

    assert {_, 1} = System.cmd("sh", ["-c", stage], opts)
    assert File.read!(formula) == "previous formula\n"

    File.write!(Path.join(package, @asset <> ".sha256"), "#{hash}  #{@asset}\n")
    assert {"", 0} = System.cmd("sh", ["-c", stage], opts)
    assert File.read!(formula) =~ ~s(sha256 "#{hash}")
  end

  # each refusal: its status and this one line on stderr, nothing on stdout, nothing written
  defp refused_archive(ctx, name, status, line) do
    before = File.ls!(ctx.here)

    for args <- [["--private", name], ["--public", "o/r", name]] do
      assert {^status, "", ^line} = stage(ctx, args), "for #{inspect(args)}"
    end

    left_alone!(ctx, before)
  end

  test "a wrong sum, or a sum for another name", ctx do
    archive(ctx, sum: String.duplicate("0", 64) <> "  #{@asset}\n")
    refused_archive(ctx, @asset, 1, "formula: archive checksum mismatch\n")

    hex = archive(ctx)
    File.write!(Path.join(ctx.here, @asset <> ".sha256"), "#{hex}  other.tar.gz\n")
    refused_archive(ctx, @asset, 1, "formula: archive checksum mismatch\n")
  end

  test "no .sha256 beside the archive says so", ctx do
    archive(ctx, sum: false)
    refused_archive(ctx, @asset, 1, "formula: no #{@asset}.sha256 beside the archive\n")
  end

  test "an archive that is not there says so, also in a folder that is not there", ctx do
    refused_archive(ctx, @asset, 1, "formula: no archive at #{@asset}\n")
    missing = Path.join(ctx.tmp, "nowhere/#{@asset}")
    refused_archive(ctx, missing, 1, "formula: no archive at #{missing}\n")
  end

  test "a file name that is not a packaged macOS arm64 archive", ctx do
    archive(ctx, name: "agent-hub-#{@v}-macos-x86.tar.gz")

    refused_archive(
      ctx,
      "agent-hub-#{@v}-macos-x86.tar.gz",
      2,
      "formula: expected a packaged macOS arm64 archive\n"
    )

    for name <- [
          "release.tar.gz",
          ~s(agent-hub-0.1"x-macos-arm64.tar.gz),
          "agent-hub-0.1$x-macos-arm64.tar.gz"
        ],
        do: refused_archive(ctx, name, 2, "formula: invalid archive version\n")
  end

  test "a BUILD that names another version, or a short commit", ctx do
    archive(ctx, build: "agent-hub 0.1.0-pre.98 (commit #{@commit})\n")
    line = "formula: archive version or commit disagrees with BUILD\n"
    refused_archive(ctx, @asset, 1, line)

    archive(ctx, build: "agent-hub #{@v} (commit ab12ab1)\n")
    refused_archive(ctx, @asset, 1, line)
  end

  test "an archive tar cannot read, or one without BUILD", ctx do
    path = Path.join(ctx.here, @asset)
    File.write!(path, "not a tar\n")
    hex = Base.encode16(:crypto.hash(:sha256, "not a tar\n"), case: :lower)
    File.write!(path <> ".sha256", "#{hex}  #{@asset}\n")
    line = "formula: cannot read agent-hub-#{@v}/BUILD from the archive\n"
    refused_archive(ctx, @asset, 1, line)

    archive(ctx, build: :none)
    refused_archive(ctx, @asset, 1, line)
  end

  test "an archive without the first-call guide, or without the notices README", ctx do
    line = "formula: archive lacks the first-call guide or third-party notices\n"
    archive(ctx, files: ["THIRD-PARTY-NOTICES/README.md"])
    refused_archive(ctx, @asset, 1, line)

    archive(ctx, files: ["README.md"])
    refused_archive(ctx, @asset, 1, line)
  end

  test "OWNER/REPO in another form, or no ARCHIVE", ctx do
    archive(ctx)

    for repo <- [
          "",
          "a",
          "a/b/c",
          "../b",
          "/a/b",
          "a/",
          "a/.b",
          "a b/c",
          ~s(a"/b),
          "a/$b",
          "a;b/c"
        ] do
      assert {2, "", "formula: expected OWNER/REPO\n"} = stage(ctx, ["--public", repo, @asset])
    end

    # too few or too many arguments: the usage on stderr
    for args <- [
          ["--public"],
          ["--public", "o/r", @asset, "extra"],
          ["--private"],
          ["--private", "o/r", @asset]
        ] do
      assert {2, "", err} = stage(ctx, args)
      assert err =~ "--private ARCHIVE"
      assert err =~ "--public [OWNER/REPO] ARCHIVE"
    end

    # one argument after --public is the archive
    assert {2, "", "formula: invalid archive version\n"} = stage(ctx, ["--public", "o/r"])

    left_alone!(ctx, [@asset, @asset <> ".sha256"])
  end
end
