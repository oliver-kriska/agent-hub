defmodule Hub.ReleaseBuildTest do
  # script/release-build.sh in a throwaway git repository: a copy of the script, stand-ins for
  # rel/package.sh (an archive with its BUILD and .sha256), rel/make-formula.sh, mix and the
  # trial script, an annotated tag and an origin/main ref. The real build, formula and trial
  # are what a release cut runs; here only the script's own job is tried.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  @package ~S"""
  #!/bin/sh
  set -e
  v=$(git describe --tags --exact-match | sed 's/^v//')
  top=_build/package/src/agent-hub-$v
  mkdir -p "$top"
  echo "agent-hub $v (commit $(git rev-parse HEAD))" >"$top/BUILD"
  tar -czf "_build/package/agent-hub-$v-macos-arm64.tar.gz" -C _build/package/src "agent-hub-$v"
  (cd _build/package && shasum -a 256 "agent-hub-$v-macos-arm64.tar.gz" >"agent-hub-$v-macos-arm64.tar.gz.sha256")
  echo "package: built agent-hub $v"
  """

  @formula ~S"""
  #!/bin/sh
  repo=owner-x/agent-hub
  [ "$1" = --public ] && [ -f "$2" ] || exit 1
  echo "class AgentHub < Formula # $(basename "$2")"
  """

  # the trial: its arguments to a file, a summary, the exit status from TRIAL_RC
  @trial ~S"""
  #!/bin/sh
  echo "$@" >"$TRIAL_ARGS"
  echo "==== RELEASE TRIAL SUMMARY"
  echo "exit       ${TRIAL_RC:-0}"
  exit "${TRIAL_RC:-0}"
  """

  @mix ~S"""
  #!/bin/sh
  echo "mix $* (MIX_ENV=$MIX_ENV)"
  """

  setup %{tmp_dir: tmp} do
    base = Path.join("/tmp", "rbt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    repo = Path.join(tmp, "repo")

    for {path, body} <- [
          {"script/release-build.sh", File.read!("script/release-build.sh")},
          {"rel/package.sh", @package},
          {"rel/make-formula.sh", @formula}
        ] do
      file = Path.join(repo, path)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, body)
      File.chmod!(file, 0o755)
    end

    stubs = Path.join(tmp, "stubs")
    File.mkdir_p!(stubs)
    File.write!(Path.join(stubs, "trial.sh"), @trial)
    File.write!(Path.join(stubs, "mix"), @mix)
    File.chmod!(Path.join(stubs, "mix"), 0o755)

    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-q", "-m", "first"])
    git!(repo, ["tag", "-a", "v0.0.9", "-m", "v0.0.9"])
    git!(repo, ["tag", "v0.0.8-light"])
    git!(repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    git!(repo, ["remote", "add", "origin", "https://github.com/owner-x/agent-hub.git"])

    %{base: base, repo: repo, stubs: stubs, tmp: tmp}
  end

  defp git!(repo, args) do
    {_, 0} =
      System.cmd(
        "git",
        ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid"] ++
          ["-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false" | args],
        stderr_to_stdout: true
      )
  end

  defp build(ctx, args, env \\ []) do
    {out, code} =
      System.cmd("sh", [Path.join(ctx.repo, "script/release-build.sh") | args],
        env:
          [
            {"HUB_BUILD_BASE", ctx.base},
            {"HUB_BUILD_MIX", Path.join(ctx.stubs, "mix")},
            {"HUB_BUILD_TRIAL", Path.join(ctx.stubs, "trial.sh")},
            {"CHIEF_GATE_LOCK", Path.join(ctx.tmp, "no-gate.lock")},
            {"TRIAL_ARGS", Path.join(ctx.tmp, "trial.args")}
          ] ++ env,
        stderr_to_stdout: true
      )

    {code, out}
  end

  defp line(out, name),
    do: Regex.run(~r/^#{name} +(ok|FAIL) +(.*)$/m, out, capture: :all_but_first)

  test "green: built, staged, tried; the files in --out, the clone removed, nothing published",
       ctx do
    {code, out} = build(ctx, ["--out", Path.join(ctx.tmp, "out"), "v0.0.9"])
    assert code == 0, out
    [_, summary] = String.split(out, "==== RELEASE BUILD SUMMARY\n")
    for name <- ~w(clone build formula trial), do: assert(["ok", _] = line(summary, name), out)

    name = "agent-hub-0.0.9-macos-arm64.tar.gz"
    [_, real_out] = Regex.run(~r/^out +(\S+)$/m, summary)
    assert Path.basename(real_out) == "out"

    for f <- [
          name,
          name <> ".sha256",
          "agent-hub.rb.staged",
          "build.log",
          "trial.log",
          "formula.log"
        ],
        do: assert(File.exists?(Path.join(real_out, f)), f)

    assert File.read!(Path.join(real_out, "agent-hub.rb.staged")) =~
             "class AgentHub < Formula # #{name}"

    assert File.read!(Path.join(real_out, "build.log")) =~
             "mix deps.get --only prod (MIX_ENV=prod)"

    assert File.read!(Path.join(ctx.tmp, "trial.args")) == Path.join(real_out, name) <> "\n"
    assert summary =~ ~r/^clone +\S+release-build-0\.0\.9 \(removed\)$/m
    refute File.exists?(Path.join(ctx.base, "release-build-0.0.9"))
    assert summary =~ ~r/^sha256 +[0-9a-f]{64}$/m
    # the steps that publish are printed, not run
    assert summary =~ "Left for a person (this script ran none of them):"
    assert summary =~ "  git push origin v0.0.9\n"
    linux = Path.join(ctx.repo, "_build/package/agent-hub-0.0.9-linux")

    assert summary =~ """
           gh release create v0.0.9 --verify-tag --title "agent-hub v0.0.9" --notes-file NOTES.md \\
               '#{real_out}/#{name}' '#{real_out}/#{name}.sha256' \\
               '#{linux}-arm64.tar.gz' '#{linux}-arm64.tar.gz.sha256' \\
               '#{linux}-x86_64.tar.gz' '#{linux}-x86_64.tar.gz.sha256'
           """

    refute summary =~ "--prerelease"
    assert summary =~ "sh rel/make-formula.sh 0.0.9 && cmp Formula/agent-hub.rb"
    assert summary =~ ~s(git commit -m "Formula: install the 0.0.9 release")
    # the public release checked as a stranger would: no GitHub login
    assert summary =~
             "curl -fsSIL -o /dev/null https://github.com/owner-x/agent-hub/releases/download/v0.0.9/agent-hub-0.0.9-macos-arm64.tar.gz"

    assert summary =~
             "brew tap owner-x/agent-hub https://github.com/owner-x/agent-hub.git && brew install owner-x/agent-hub/agent-hub"

    assert out =~ "==== RELEASE TRIAL SUMMARY"
    assert summary =~ ~r/^exit +0$/m
  end

  test "--from goes to the trial; --keep keeps the clone; a red trial is exit 1", ctx do
    older = Path.join(ctx.tmp, "older.tar.gz")
    File.write!(older, "")
    {1, out} = build(ctx, ["--from", older, "--keep", "v0.0.9"], [{"TRIAL_RC", "1"}])
    assert ["FAIL", "exit 1: " <> _] = line(out, "trial")
    assert File.read!(Path.join(ctx.tmp, "trial.args")) =~ ~r/^--from #{older} \S+\.tar\.gz$/
    assert out =~ ~r/^clone +\S+release-build-0\.0\.9 \(kept\)$/m
    assert File.dir?(Path.join([ctx.base, "release-build-0.0.9", ".git"]))
    refute out =~ "Left for a person"

    # the kept clone is in the way of the next build of the tag
    {1, out} = build(ctx, ["v0.0.9"])
    assert ["FAIL", said] = line(out, "clone")
    assert said =~ "release-build-0.0.9 is there already"
  end

  test "--import-from goes to the trial; with --from too: usage; a missing one: refused", ctx do
    old = Path.join(ctx.tmp, "old-install.tar.gz")
    File.write!(old, "")
    {0, _out} = build(ctx, ["--import-from", old, "v0.0.9"])

    assert File.read!(Path.join(ctx.tmp, "trial.args")) =~
             ~r/^--import-from #{old} \S+\.tar\.gz$/

    {2, out} = build(ctx, ["--from", old, "--import-from", old, "v0.0.9"])

    assert out =~
             "usage: script/release-build.sh [--from OLDER_ARCHIVE | --import-from CHIEF_ARCHIVE]"

    {2, out} = build(ctx, ["--import-from", Path.join(ctx.tmp, "none.tar.gz"), "v0.0.9"])
    assert out =~ "not started: no chief archive"
    assert Path.wildcard(Path.join(ctx.base, "release-build-*")) == []
  end

  test "refused: no such tag, a lightweight tag, a tag not on origin/main, a non-empty --out",
       ctx do
    {2, out} = build(ctx, ["v9.9.9"])
    assert out =~ "not started: no tag v9.9.9"
    {2, out} = build(ctx, ["v0.0.8-light"])
    assert out =~ "not started: v0.0.8-light is not an annotated tag"
    git!(ctx.repo, ["tag", "-a", "release-x", "-m", "x"])
    {2, out} = build(ctx, ["release-x"])
    assert out =~ "not started: release-x is not a release tag"

    File.write!(Path.join(ctx.repo, "later.txt"), "x")
    git!(ctx.repo, ["add", "later.txt"])
    git!(ctx.repo, ["commit", "-q", "-m", "later"])
    git!(ctx.repo, ["tag", "-a", "v0.1.0-pre.1", "-m", "v0.1.0-pre.1"])
    {2, out} = build(ctx, ["v0.1.0-pre.1"])
    assert out =~ ~r/not started: v0\.1\.0-pre\.1 \([0-9a-f]{7}\) is not on origin\/main/

    full = Path.join(ctx.tmp, "full")
    File.mkdir_p!(full)
    File.write!(Path.join(full, "x"), "")
    {2, out} = build(ctx, ["--out", full, "v0.0.9"])
    assert out =~ "not started: #{full} is not empty"
    assert Path.wildcard(Path.join(ctx.base, "release-build-*")) == []
  end

  test "refused: origin is not the repository the formula installs from, or there is none",
       ctx do
    git!(ctx.repo, ["remote", "set-url", "origin", "git@github.com:owner-x/old-name.git"])
    {2, out} = build(ctx, ["v0.0.9"])

    assert out =~
             "not started: origin is owner-x/old-name, but the formula installs from owner-x/agent-hub (repo= in rel/make-formula.sh at v0.0.9)"

    git!(ctx.repo, ["remote", "set-url", "origin", "https://example.com/owner-x/agent-hub.git"])
    {2, out} = build(ctx, ["v0.0.9"])
    assert out =~ "not started: origin is https://example.com/owner-x/agent-hub.git, but"

    git!(ctx.repo, ["remote", "remove", "origin"])
    git!(ctx.repo, ["update-ref", "refs/remotes/origin/main", "v0.0.9^{commit}"])
    {2, out} = build(ctx, ["v0.0.9"])
    assert out =~ "not started: no origin remote in"
    assert Path.wildcard(Path.join(ctx.base, "release-build-*")) == []
    refute File.exists?(Path.join(ctx.tmp, "trial.args"))
  end

  test "origin in the ssh or scp form, in another case, is the same repository", ctx do
    for url <- [
          "ssh://git@github.com/owner-x/agent-hub.git",
          "git@github.com:Owner-X/Agent-Hub"
        ] do
      git!(ctx.repo, ["remote", "set-url", "origin", url])
      {0, out} = build(ctx, ["v0.0.9"])
      assert out =~ "exit      0", out
    end
  end

  test "a pre-release's command says --prerelease", ctx do
    # a commit of its own: the stand-in package names the archive by the tag on HEAD
    File.write!(Path.join(ctx.repo, "pre.txt"), "x")
    git!(ctx.repo, ["add", "pre.txt"])
    git!(ctx.repo, ["commit", "-q", "-m", "pre"])
    git!(ctx.repo, ["tag", "-a", "v0.0.9-pre.2", "-m", "v0.0.9-pre.2"])
    git!(ctx.repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    {0, out} = build(ctx, ["v0.0.9-pre.2"])
    assert out =~ ~s(gh release create v0.0.9-pre.2 --prerelease --verify-tag)
  end
end
