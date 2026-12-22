defmodule Script.NamesCheckTest do
  # script/names-check.sh, run in a throwaway git repository with a throwaway names file and a
  # made-up HOME: what it names (file, line, kind), what it never prints (the text), and what
  # it leaves alone (.claude/, an allowed line, the repository's own owner/repo, the neutral
  # /Users/ paths).
  use ExUnit.Case, async: true

  @script Path.expand("../../script/names-check.sh", __DIR__)
  # built, so that no line of this file holds a /Users/ path the check would name
  @home "/Users/" <> "tester-home-0"

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "names-check-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, "repo"))
    on_exit(fn -> File.rm_rf!(dir) end)

    names = Path.join(dir, "names")
    File.write!(names, "# people\n(^|[^A-Za-z])Zelda([^A-Za-z]|$)\n\n")
    git(Path.join(dir, "repo"), ["init", "-q"])
    %{repo: Path.join(dir, "repo"), names: names, dir: dir}
  end

  defp git(repo, args) do
    {_, 0} = System.cmd("git", args, cd: repo, env: git_env(), stderr_to_stdout: true)
  end

  defp git_env do
    [
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"XDG_CONFIG_HOME", "/dev/null"},
      {"GIT_DIR", nil},
      {"GIT_WORK_TREE", nil},
      {"GIT_COMMON_DIR", nil}
    ]
  end

  defp put(repo, files) do
    for {path, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(repo, path)))
      File.write!(Path.join(repo, path), text)
    end

    git(repo, ["add", "-A"])
  end

  defp check(repo, args, env \\ []) do
    System.cmd("sh", [@script | args],
      cd: repo,
      env:
        Map.merge(
          Map.new([{"HOME", @home}, {"WORKER_CHECK_NAMES", nil} | git_env()]),
          Map.new(env)
        ),
      stderr_to_stdout: true
    )
  end

  test "a clean tree passes with one line", %{repo: repo, names: names} do
    put(repo, %{
      "README.md" => "Install it in " <> "/Users/" <> "me/bin or " <> "/Users/" <> "someone/x.\n"
    })

    assert {out, 0} = check(repo, [names])
    assert out == "names-check: ok: 1 tracked files outside .claude/\n"
  end

  test "hits are named by file, line and kind, never by their text", %{repo: repo, names: names} do
    {login, 0} = System.cmd("id", ["-un"])

    put(repo, %{
      "a.md" => "one\nasked by Zelda today\n",
      "lib/b.ex" => "# from #{@home}/project\n",
      "c.txt" => "x\ny\nthe user #{String.trim(login)} ran it\n",
      "d.md" => "see /Users/" <> "zed/notes\n"
    })

    assert {out, 1} = check(repo, [names])

    assert out =~ "a.md:2: a name from the names file (its line 2)\n"
    assert out =~ "lib/b.ex:1: the home path\n"
    assert out =~ "c.txt:3: the login name\n"
    assert out =~ "d.md:1: a /Users/ path\n"
    assert out =~ "4 lines in 4 files hold a personal string"
    refute out =~ "Zelda"
    refute out =~ "zed/notes"
  end

  test "LICENSE's copyright line may name its holder, no other line", %{repo: repo, names: names} do
    {login, 0} = System.cmd("id", ["-un"])

    put(repo, %{
      "LICENSE" =>
        "MIT License\n\nCopyright (c) 2026 Zelda\n\nThanks to Zelda.\n" <>
          "Copyright (c) 2026 #{String.trim(login)}\n",
      "lib/LICENSE" => "Copyright (c) 2026 Zelda\n",
      "NOTICE" => "Copyright (c) 2026 Zelda\n",
      "README.md" => "LICENSE: Copyright (c) 2026 Zelda\n"
    })

    assert {out, 1} = check(repo, [names])
    refute out =~ "LICENSE:3:"
    assert out =~ "LICENSE:5: a name from the names file (its line 2)\n"
    assert out =~ "LICENSE:6: the login name\n"
    assert out =~ "lib/LICENSE:1: a name from the names file (its line 2)\n"
    assert out =~ "NOTICE:1: a name from the names file (its line 2)\n"
    assert out =~ "README.md:1: a name from the names file (its line 2)\n"
    assert out =~ "5 lines in 4 files hold a personal string"
  end

  test "the host name, in any case", %{repo: repo, names: names} do
    {host, 0} = System.cmd("hostname", ["-s"])
    put(repo, %{"notes.md" => "read on #{String.upcase(String.trim(host))} at noon\n"})
    assert {out, 1} = check(repo, [names])
    assert out =~ "notes.md:1: the host name\n"
  end

  test "left alone: .claude/, an allowed line, the repository's own owner/repo, untracked files",
       %{repo: repo, names: names} do
    git(repo, ["remote", "add", "origin", "git@github.com:Zelda/tool.git"])

    put(repo, %{
      ".claude/research/x.md" => "Zelda said so\n",
      "a.md" => "Zelda wrote this example # worker-check: allow\n",
      "b.md" => "https://github.com/Zelda/tool/releases\n",
      # the project's repository after the move: the same owner, agent-hub
      "c.md" => "brew tap Zelda/agent-hub https://github.com/Zelda/agent-hub.git\n"
    })

    File.write!(Path.join(repo, "untracked.md"), "Zelda\n")
    assert {"names-check: ok: 3 tracked files outside .claude/\n", 0} = check(repo, [names])
  end

  test "the names file from the environment; none at all still checks the rest",
       %{repo: repo, names: names, dir: dir} do
    put(repo, %{"a.md" => "Zelda\n"})
    assert {out, 1} = check(repo, [], [{"WORKER_CHECK_NAMES", names}])
    assert out =~ "a.md:1: a name from the names file"

    missing = Path.join(dir, "no-such-file")
    assert {out, 0} = check(repo, [missing])
    assert out =~ "names-check: no names file (#{missing}); the login name"
    assert out =~ "names-check: ok: 1 tracked files"

    put(repo, %{"b.md" => "#{@home}/x\n"})
    assert {out, 1} = check(repo, [missing])
    assert out =~ "b.md:1: the home path\n"
  end

  test "names file lines that cannot be used: exit 2, nothing checked, the line never printed",
       %{repo: repo, dir: dir} do
    put(repo, %{"a.md" => "Zelda\n"})
    bad = Path.join(dir, "bad")
    # An unclosed bracket fails on macOS awk, mawk and gawk. Some accept a leading *.
    File.write!(bad, "ok\n\\bZelda\\b\n[Zelda\n(^|Zelda)\nZelda\r\n")
    assert {out, 2} = check(repo, [bad])

    assert out =~
             "lines of the names file that cannot be used: 2 (\\b \\w \\d or \\s) " <>
               "3 (not a regex awk reads) 4 (matches an empty line) 5 (a carriage return)"

    refute out =~ "Zelda"
  end

  test "file names with a space or a leading dash; run from a subfolder; a local origin",
       %{repo: repo, names: names, dir: dir} do
    git(repo, ["remote", "add", "origin", Path.join(dir, "Zelda/tool")])
    put(repo, %{"docs/a b.md" => "by Zelda\n", "-x.md" => "x\n", "docs/-y.md" => "Zelda/tool\n"})
    File.mkdir_p!(Path.join(repo, "docs"))

    {out, 1} =
      System.cmd("sh", [@script, names],
        cd: Path.join(repo, "docs"),
        env: Map.new([{"HOME", @home}, {"WORKER_CHECK_NAMES", nil} | git_env()]),
        stderr_to_stdout: true
      )

    assert out =~ "docs/a b.md:1: a name from the names file (its line 2)\n"
    assert out =~ "docs/-y.md:1: a name from the names file (its line 2)\n"
    assert out =~ "2 lines in 2 files"
  end
end
