defmodule Hub.WorkerCheckTest do
  # script/worker-check.sh in a git checkout of its own under tmp_dir: the table, the module
  # grep, the names check, the ancestor check and --run, with mix left out
  # (WORKER_CHECK_SKIP_MIX) and a stand-in for script/test-lock.sh
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "script/worker-check.sh")
  @no_git_env for v <- ~w(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR), do: {v, nil}

  # what test-lock was asked to run, and the code it gives back
  @fake_lock ~S"""
  #!/bin/sh
  echo "test-lock $*" >>"$FAKE_LOG"
  [ -z "${FAKE_LOCK_REFUSE:-}" ] || { echo "test-lock: not started: held"; exit 2; }
  exit "${FAKE_LOCK_EXIT:-0}"
  """

  setup %{tmp_dir: tmp} do
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(Path.join(repo, "script"))
    # without the row that every changed file asks for: it would stand in each list below
    every = Regex.replace(~r/^\*\t.*\n/m, File.read!(@script), "")
    File.write!(Path.join(repo, "script/worker-check.sh"), every)
    File.write!(Path.join(repo, "script/test-lock.sh"), @fake_lock)

    # every test file the table names, so that the table check passes
    for t <- table_tests(), do: put(repo, t, "")

    put(repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\n  def a, do: 1\nend\n")
    put(repo, "lib/demo/bar.ex", "defmodule Demo.Bar do\nend\n")
    put(repo, "test/demo/foo_test.exs", "defmodule Demo.FooTest do\n  Demo.Foo.a()\nend\n")
    put(repo, "test/demo/alias_test.exs", "alias Demo.{Bar, Foo}\n")
    put(repo, "test/demo/foobar_test.exs", "Demo.FooBar\n")
    put(repo, "test/demo/other_test.exs", "Demo.Other\n")

    git(repo, ["init", "-q", "-b", "main"])
    git(repo, ["add", "."])
    commit(repo, "base")
    git(repo, ["checkout", "-q", "-b", "work"])

    %{repo: repo, log: Path.join(tmp, "fake.log")}
  end

  # the test files the real script's table names
  defp table_tests do
    [_, rest] = String.split(File.read!(@script), "cat <<'EOF'\n", parts: 2)
    [body, _] = String.split(rest, "\nEOF\n", parts: 2)

    for line <- String.split(body, "\n"),
        not String.starts_with?(line, "#"),
        [_globs, tests] <- [String.split(line, "\t")],
        t <- String.split(tests),
        t != "ALL",
        uniq: true,
        do: t
  end

  defp put(repo, path, text) do
    File.mkdir_p!(Path.dirname(Path.join(repo, path)))
    File.write!(Path.join(repo, path), text)
  end

  defp git(repo, args) do
    {out, 0} = System.cmd("git", args, cd: repo, env: @no_git_env, stderr_to_stdout: true)
    out
  end

  defp commit(repo, message) do
    git(
      repo,
      ~w(-c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm) ++ [message]
    )
  end

  defp check(ctx, args \\ [], env \\ []) do
    {out, code} =
      System.cmd("sh", ["script/worker-check.sh", "--base", "main" | args],
        cd: ctx.repo,
        env:
          [
            {"WORKER_CHECK_SKIP_MIX", "1"},
            {"WORKER_CHECK_NAMES", Path.join(ctx.tmp_dir, "no-names")},
            {"FAKE_LOG", ctx.log}
            | @no_git_env
          ] ++ env,
        stderr_to_stdout: true
      )

    {code, out}
  end

  defp line(out, name) do
    case Regex.run(~r/^#{name} +(.*)$/m, out) do
      [_, rest] -> rest
      nil -> nil
    end
  end

  test "every test file the table names is in this repository" do
    assert table_tests() != []
    for t <- table_tests(), do: assert(File.exists?(Path.join(@root, t)), t)
  end

  test "a changed module: the test files that name it, by full name or in a multi-alias", ctx do
    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\n  def a, do: 2\nend\n")
    {0, out} = check(ctx)

    assert out =~ "  test/demo/foo_test.exs  (names Demo.Foo)"
    assert out =~ "  test/demo/alias_test.exs  (names Demo.Foo)"
    refute out =~ "foobar_test.exs"
    refute out =~ "other_test.exs"
    assert line(out, "tests") == "2 files"

    assert line(out, "run") ==
             "script/test-lock.sh --wait-max 15m --what worker-check -- mix test " <>
               "test/demo/alias_test.exs test/demo/foo_test.exs"

    assert line(out, "base") =~ ~r/^main \(merge-base [0-9a-f]+\); 1 files changed$/
    assert line(out, "main") == "ok: main is in HEAD"
    assert line(out, "exit") == "0 (ok)"
  end

  test "a deleted module still asks for the tests that name it; a changed test file runs", ctx do
    File.rm!(Path.join(ctx.repo, "lib/demo/bar.ex"))
    put(ctx.repo, "test/demo/other_test.exs", "Demo.Other\n# more\n")
    {0, out} = check(ctx)
    assert out =~ "  test/demo/alias_test.exs  (names Demo.Bar)"
    assert out =~ "  test/demo/other_test.exs  (changed)"
  end

  test "the table: a guard a path needs, with the path that asked for it", ctx do
    put(ctx.repo, "lib/hub/tools.ex", "defmodule Hub.Tools do\nend\n")
    put(ctx.repo, "priv/repo/migrations/1_x.exs", "")
    {0, out} = check(ctx)
    assert out =~ "  test/hub/ledger_plans_test.exs  (table: "
    assert out =~ "  test/hub/upgrade_path_test.exs  (table: priv/repo/migrations/1_x.exs)"
    assert line(out, "run") =~ "test/hub/ledger_plans_test.exs"
  end

  test "a page under docs/ asks for the tests that read it; any file for those of the whole tree",
       ctx do
    File.cp!(@script, Path.join(ctx.repo, "script/worker-check.sh"))
    git(ctx.repo, ["add", "script/worker-check.sh"])
    commit(ctx.repo, "the script as it is")
    git(ctx.repo, ["branch", "-f", "main", "HEAD"])

    put(ctx.repo, "notes.txt", "x\n")
    {0, out} = check(ctx)
    assert out =~ "  test/hub/word_boundary_test.exs  (table: notes.txt)"
    refute out =~ "docs_cli_drift_test.exs"

    put(ctx.repo, "docs/a.md", "x\n")
    {0, out} = check(ctx)
    assert out =~ "  test/hub/ledger_import_test.exs  (table: docs/a.md)"
    assert out =~ "  test/hub/docs_cli_drift_test.exs  (table: docs/a.md)"
  end

  test "a test file the table names that is not there fails the check", ctx do
    File.rm!(Path.join(ctx.repo, "test/hub/ledger_plans_test.exs"))
    put(ctx.repo, "lib/hub/tools.ex", "")
    {1, out} = check(ctx)

    assert line(out, "table") ==
             "FAIL: names test files that are not there: test/hub/ledger_plans_test.exs " <>
               "(script/worker-check.sh)"
  end

  test "the plugins: both Bun suites on the same line", ctx do
    put(ctx.repo, "priv/amp/hub-inbox.ts", "x\n")
    {0, out} = check(ctx)
    assert line(out, "tests") == "0 files, and bun test test/amp test/opencode"
    assert line(out, "run") =~ ~r/-- bun test test\/amp test\/opencode$/

    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\nend\n")
    {0, out} = check(ctx)

    assert line(out, "run") =~
             "-- sh -c 'mix test test/demo/alias_test.exs test/demo/foo_test.exs && bun test test/amp test/opencode'"
  end

  test "nothing to run: says so, and the static checks alone decide", ctx do
    put(ctx.repo, "notes.txt", "a new untracked file\n")
    {0, out} = check(ctx)
    assert line(out, "base") =~ "; 1 files changed"
    assert line(out, "tests") =~ "none: no test file is changed"
    refute line(out, "run")
  end

  test "main: the base must be in HEAD", ctx do
    git(ctx.repo, ["checkout", "-q", "main"])
    put(ctx.repo, "README.md", "new\n")
    git(ctx.repo, ["add", "."])
    commit(ctx.repo, "on main")
    git(ctx.repo, ["checkout", "-q", "work"])

    {1, out} = check(ctx)
    assert line(out, "main") == "FAIL: merge main first (git merge main)"
    assert line(out, "exit") == "1 (a check failed)"

    git(ctx.repo, ~w(-c user.name=t -c user.email=t@t merge -q --no-edit main))
    {0, out} = check(ctx)
    assert line(out, "main") == "ok: main is in HEAD"
  end

  test "names: the login name, a home path and a scratch path, named by kind and line only",
       ctx do
    {login, 0} = System.cmd("id", ["-un"])
    login = String.trim(login)

    # the paths are cut in two here, so that this file passes the check itself
    put(
      ctx.repo,
      "docs/a.md",
      "fine\nby #{login} today\nsee /Users" <>
        "/somebody/x\nin /private/tmp" <>
        "/claude-1/y\n#{System.user_home!()}/z\nkept /Users" <>
        "/somebody/x # worker-check: allow\n"
    )

    {1, out} = check(ctx)
    [_, block] = String.split(out, ~r/^names .*$/m, parts: 2)

    hits =
      block
      |> String.trim_leading("\n")
      |> String.split("\n")
      |> Enum.take_while(&String.starts_with?(&1, "  "))

    assert hits == [
             "  docs/a.md:2: the login name",
             "  docs/a.md:3: a /Users/ path",
             "  docs/a.md:4: a scratch path",
             "  docs/a.md:5: the home path"
           ]
  end

  test "names: the local names file, one regex a line, never printed", ctx do
    names = Path.join(ctx.tmp_dir, "names")
    File.write!(names, "# a comment\n\nZeb[e]dee\n")
    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\n  # asked by Zebedee\nend\n")

    {1, out} = check(ctx, [], [{"WORKER_CHECK_NAMES", names}])
    assert out =~ "  lib/demo/foo.ex:2: a name from the local names file (its line 1)"
    refute out =~ "Zebedee"

    File.write!(names, "Nobody\n")
    {0, out} = check(ctx, [], [{"WORKER_CHECK_NAMES", names}])

    assert line(out, "names") ==
             "ok: 1 added line; the login name, paths and the local names file checked"

    {0, out} = check(ctx)

    assert line(out, "names") ==
             "ok: 1 added line; no local names file: only the login name and paths were checked"
  end

  test "shell: sh -n on a changed script", ctx do
    put(ctx.repo, "script/x.sh", "#!/bin/sh\nif true; then\n")
    put(ctx.repo, "script/y", "#!/bin/sh\necho ok\n")
    {1, out} = check(ctx)
    assert line(out, "shell") =~ ~r/^FAIL: script\/x.sh; see sh -n/
    refute line(out, "shell") =~ "script/y"
  end

  test "shell: a .sh whose #! names another interpreter is not a shell script", ctx do
    put(ctx.repo, "test/support/fake.sh", "#!/usr/bin/perl\nmy $x = 1; if ($x) { print 1 }\n")
    {0, out} = check(ctx)
    assert line(out, "shell") == "not needed: no shell script changed"
  end

  test "tree: names-check on the whole tree, a hit outside the diff failing it; secrets not here",
       ctx do
    names = Path.join(ctx.tmp_dir, "names")
    File.write!(names, "Zeb[e]dee\n")

    File.cp!(
      Path.join(@root, "script/names-check.sh"),
      Path.join(ctx.repo, "script/names-check.sh")
    )

    {0, out} = check(ctx, [], [{"WORKER_CHECK_NAMES", names}])
    assert line(out, "tree") =~ ~r/^ok: names-check: ok: \d+ tracked files outside .claude\/$/
    assert line(out, "secrets") == "not here: script/secrets-scan.sh is not on this branch"

    # in the base, not in the diff: the names line passes, the tree line does not
    git(ctx.repo, ["checkout", "-q", "main"])
    put(ctx.repo, "docs/old.md", "asked by Zebedee\n")
    git(ctx.repo, ["add", "docs/old.md"])
    commit(ctx.repo, "old")
    git(ctx.repo, ["checkout", "-q", "work"])

    git(
      ctx.repo,
      ~w(-c user.name=t -c user.email=t@t -c commit.gpgsign=false merge -q --no-edit main)
    )

    {1, out} = check(ctx, [], [{"WORKER_CHECK_NAMES", names}])
    assert line(out, "names") =~ ~r/^ok:/
    assert line(out, "tree") == "FAIL: sh script/names-check.sh"
    assert out =~ "\n  docs/old.md:1: a name from the names file (its line 1)\n"
    refute out =~ "Zebedee"
  end

  test "--run: the line through test-lock, after the static checks", ctx do
    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\nend\n")
    {0, out} = check(ctx, ["--run"])
    assert line(out, "ran") =~ ~r/^ok \(\d+ s\)$/

    assert File.read!(ctx.log) ==
             "test-lock --wait-max 15m --what worker-check -- mix test " <>
               "test/demo/alias_test.exs test/demo/foo_test.exs\n"

    # a failing mix test exits 2 under test-lock: a failure, not a refusal
    {1, out} = check(ctx, ["--run"], [{"FAKE_LOCK_EXIT", "2"}])

    assert [_, log] =
             Regex.run(~r/^exit 2 \(\d+ s\): the tests failed; log: (\S+)$/, line(out, "ran"))

    assert File.exists?(log)
    File.rm_rf!(Path.dirname(log))

    {2, out} = check(ctx, ["--run"], [{"FAKE_LOCK_REFUSE", "1"}])
    assert line(out, "ran") == "not started: test-lock refused (see above)"
    assert line(out, "exit") == "2"

    File.rm!(ctx.log)
    put(ctx.repo, "script/x.sh", "#!/bin/sh\nif true; then\n")
    {1, out} = check(ctx, ["--run"])
    assert line(out, "ran") == "not run: a check above failed"
    refute File.exists?(ctx.log)
  end

  test "a module's exact name: not the start of a longer one; a function call counts", ctx do
    put(ctx.repo, "lib/hub.ex", "defmodule Hub do\n  defmodule Error do\n  end\nend\n")
    git(ctx.repo, ["add", "."])
    commit(ctx.repo, "hub")
    git(ctx.repo, ["branch", "-f", "main"])
    put(ctx.repo, "test/hub/a_test.exs", "Hub.Tools.x()\nError\n")
    put(ctx.repo, "test/hub/b_test.exs", "Hub.call(1)\n")
    put(ctx.repo, "test/hub/c_test.exs", "alias Hub\n")
    git(ctx.repo, ["add", "."])
    commit(ctx.repo, "tests")
    git(ctx.repo, ["branch", "-f", "main"])

    put(ctx.repo, "lib/hub.ex", "defmodule Hub do\n  defmodule Error do\n  end\n  # x\nend\n")
    {0, out} = check(ctx)
    assert out =~ "  test/hub/b_test.exs  (names Hub)"
    assert out =~ "  test/hub/c_test.exs  (names Hub)"
    refute out =~ "a_test.exs"
    refute out =~ "names Error"
  end

  test "mix.exs, the test config and test/support: one line, the gate covers it", ctx do
    put(ctx.repo, "mix.exs", "x\n")
    {0, out} = check(ctx)
    assert line(out, "whole") == "this change touches every test (mix.exs): the gate covers it"
    assert line(out, "tests") =~ "none"
  end

  test "a client module under priv/hub: the tests that name it, and the pin's row", ctx do
    put(ctx.repo, "script/hub-client-check.sh", "#!/bin/sh\nexit 0\n")
    put(ctx.repo, "test/demo/mcp_user_test.exs", "HubMcp.tools()\n")
    git(ctx.repo, ["add", "."])
    commit(ctx.repo, "client check stand-in")
    git(ctx.repo, ["branch", "-f", "main"])

    put(ctx.repo, "priv/hub/client/mcp.exs", "defmodule HubMcp do\nend\n")
    {0, out} = check(ctx)
    assert out =~ "  test/demo/mcp_user_test.exs  (names HubMcp)"
    assert out =~ "  test/hub/setup/allow_test.exs  (table: priv/hub/client/mcp.exs)"
    assert out =~ "  test/hub/hub_client_build_test.exs  (table: priv/hub/client/mcp.exs)"
  end

  test "a multi-alias over several lines, and a renamed module's old name", ctx do
    put(ctx.repo, "test/demo/multi_test.exs", "alias Demo.{\n  Bar,\n  Other\n}\n")
    git(ctx.repo, ["add", "."])
    commit(ctx.repo, "multi")
    git(ctx.repo, ["branch", "-f", "main"])

    git(ctx.repo, ["mv", "lib/demo/bar.ex", "lib/demo/baz.ex"])
    put(ctx.repo, "lib/demo/baz.ex", "defmodule Demo.Baz do\nend\n")
    {0, out} = check(ctx)
    assert out =~ "  test/demo/multi_test.exs  (names Demo.Bar)"
    assert out =~ "  test/demo/alias_test.exs  (names Demo.Bar)"
  end

  test "names: a body line that starts with ++ is an added line too", ctx do
    put(ctx.repo, "docs/b.md", "++ see /Users" <> "/somebody/x\n")
    {1, out} = check(ctx)
    assert out =~ "  docs/b.md:1: a /Users/ path"
  end

  test "names: a line of the names file that is no regex fails, and is not shown", ctx do
    names = Path.join(ctx.tmp_dir, "names")
    File.write!(names, "fine\nZeb(edee\n")
    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\nend\n")
    {1, out} = check(ctx, [], [{"WORKER_CHECK_NAMES", names}])

    assert line(out, "names") ==
             "FAIL: lines of the local names file that are not an extended regex: 2 (nothing was checked)"

    refute out =~ "Zeb"
  end

  test "names: a line with \\b, \\w, \\d or \\s is refused by its number, never shown", ctx do
    names = Path.join(ctx.tmp_dir, "names")
    File.write!(names, "# words\n(^|[^A-Za-z])fine([^A-Za-z]|$)\n\\bZebedee\\b\n")
    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\n  # Zebedee\nend\n")
    {1, out} = check(ctx, [], [{"WORKER_CHECK_NAMES", names}])

    assert line(out, "names") =~
             ~r/^FAIL: lines of the local names file with .* awk reads otherwise: 3 \(write a whole word as/

    refute out =~ "Zebedee"

    # the same name as a whole word, written as the header says: found, and not shown
    File.write!(names, "(^|[^A-Za-z])Zebedee([^A-Za-z]|$)\n")
    {1, out} = check(ctx, [], [{"WORKER_CHECK_NAMES", names}])
    assert out =~ "lib/demo/foo.ex:2: a name from the local names file (its line 1)"
    refute out =~ "Zebedee"
  end

  test "compile: a lock that does not match says mix deps.get", ctx do
    bin = Path.join(ctx.tmp_dir, "bin")
    File.mkdir_p!(bin)
    mix = Path.join(bin, "mix")

    File.write!(mix, """
    #!/bin/sh
    case "$1" in
      compile) echo "the dependency jason is out of date. To fix, run: mix deps.get (lock mismatch)"; exit 1 ;;
      *) exit 0 ;;
    esac
    """)

    File.chmod!(mix, 0o755)
    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\nend\n")
    env = [{"WORKER_CHECK_SKIP_MIX", nil}, {"PATH", bin <> ":" <> System.get_env("PATH")}]
    {1, out} = check(ctx, [], env)
    assert line(out, "format") == "ok"
    assert line(out, "compile") == "FAIL: dependencies are not current: mix deps.get"
  end

  test "a test path with other characters is refused, and nothing runs", ctx do
    put(ctx.repo, "test/demo/x$(touch PWNED)_test.exs", "")
    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\nend\n")
    {1, out} = check(ctx, ["--run"])
    assert line(out, "paths") =~ "FAIL: 1 test paths hold other characters"
    assert line(out, "ran") == "not run: a check above failed"
    refute File.exists?(Path.join(ctx.repo, "PWNED"))
    refute File.exists?(ctx.log)
  end

  test "over 25 files: those named only by a module are left to the gate; --all keeps them",
       ctx do
    put(ctx.repo, "lib/demo/big.ex", "defmodule Demo.Big do\nend\n")

    for i <- 1..26,
        do: put(ctx.repo, "test/demo/big_#{i}_test.exs", "Demo.Big.x()\n")

    put(ctx.repo, "test/demo/own_test.exs", "x\n")
    git(ctx.repo, ["add", "."])
    commit(ctx.repo, "big")
    git(ctx.repo, ["branch", "-f", "main"])

    put(ctx.repo, "lib/demo/big.ex", "defmodule Demo.Big do\n  # x\nend\n")
    put(ctx.repo, "test/demo/own_test.exs", "y\n")
    {0, out} = check(ctx, ["--run"])
    assert out =~ "== named by module, left to the gate (26 files; --all lists and runs them too)"
    assert line(out, "gate") =~ ~r/^26 files named only by a module, left to the gate/
    assert line(out, "tests") == "1 file"

    assert File.read!(ctx.log) ==
             "test-lock --wait-max 15m --what worker-check -- mix test test/demo/own_test.exs\n"

    {0, out} = check(ctx, ["--all"])
    assert line(out, "tests") == "27 files"
    assert line(out, "gate") == nil
    refute out =~ "left to the gate"
  end

  test "a run that fails keeps its log and names it; test-lock's limit is said", ctx do
    put(ctx.repo, "lib/demo/foo.ex", "defmodule Demo.Foo do\n  # x\nend\n")
    {1, out} = check(ctx, ["--run"], [{"FAKE_LOCK_EXIT", "124"}])

    assert [_, log] =
             Regex.run(~r/^ran +exit 124 \(\d+ s\): test-lock's time limit; log: (\S+)$/m, out)

    assert File.exists?(log)
    File.rm_rf!(Path.dirname(log))

    {0, out} = check(ctx, ["--run"])
    refute out =~ "log:"
  end

  test "names: the repository's own owner/repo never counts, the rest of the line does",
       ctx do
    names = Path.join(ctx.tmp_dir, "names")
    File.write!(names, "(^|[^A-Za-z])zebedee([^A-Za-z]|$)\n")
    env = [{"WORKER_CHECK_NAMES", names}]

    for url <- ["git@github.com:zebedee/demo.git", "https://github.com/zebedee/demo"] do
      git(ctx.repo, ["config", "remote.origin.url", url])

      put(
        ctx.repo,
        "docs/r.md",
        "see https://github.com/zebedee/demo/releases and brew tap zebedee/demo\n"
      )

      {0, out} = check(ctx, [], env)
      assert line(out, "names") =~ "the local names file checked"

      put(ctx.repo, "docs/r.md", "zebedee/demo, by zebedee\n")
      {1, out} = check(ctx, [], env)
      assert out =~ "docs/r.md:1: a name from the local names file (its line 1)"
      refute out =~ "zebedee"
    end
  end

  test "a base that is not there, or a flag it does not know: exit 2", ctx do
    {2, out} = check(ctx, ["--base", "nope"])
    assert out =~ "worker-check: no commit nope"
    {2, out} = check(ctx, ["--bogus"])
    assert out =~ "usage: script/worker-check.sh [--base REF] [--run]"
  end
end
