defmodule Hub.GateScriptTest do
  # script/gate.sh and script/test-lock.sh (with script/gate-lock.sh), each run in a git
  # checkout of its own under tmp_dir, with stand-ins for mix and bun first on PATH and a lock
  # file of its own (CHIEF_GATE_LOCK): never the machine's /tmp/chief-gate.lock, never the
  # real suite. What is checked: the lock's rules, the refusals, the exit codes, the summary,
  # and that a stopped run ends what it started.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  # a test runs one of the scripts two or three times, each some hundred short processes: on a
  # machine with a load over 200 that took more than ExUnit's 60 s
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()
  @scripts ~w(gate.sh gate-lock.sh test-lock.sh test-partitions.sh names-check.sh)
  @root Path.expand("../..", __DIR__)

  @fake_mix ~S"""
  #!/bin/sh
  echo "$*" >>"$FAKE_LOG"
  case $1 in
    format) [ -z "${FAKE_FORMAT_FAIL:-}" ] || exit 1 ;;
    compile) [ -z "${FAKE_COMPILE_FAIL:-}" ] || exit 1 ;;
    test)
      case " $* " in
        *" --failed "*)
          if [ -n "${FAKE_RERUN_FAIL:-}" ] && [ "${MIX_TEST_PARTITION:-1}" = 1 ]; then
            echo "  1) test the first one (XTest)"
            echo "     test/x_test.exs:3"
            echo "     Assertion failed again"
            echo "Result: 0 passed, 1 failed"
            exit 2
          fi
          echo "Result: 1 passed"
          exit 0
          ;;
      esac
      if [ -n "${FAKE_SLEEP:-}" ]; then
        sleep "$FAKE_SLEEP" &
        echo "$$ $!" >>"$FAKE_PIDS"
        wait
      fi
      # a partition killed outright: no summary line, no failed test named
      if [ -n "${FAKE_CRASH:-}" ] && [ "${MIX_TEST_PARTITION:-1}" = 2 ]; then exit 137; fi
      if [ -n "${FAKE_FAIL:-}" ] && [ "${MIX_TEST_PARTITION:-1}" = 1 ]; then
        echo "  1) test the first one (XTest)"
        echo "     test/x_test.exs:3"
        echo "     Assertion with == failed"
        i=1
        while [ "$i" -le "${FAKE_FAIL_LINES:-0}" ]; do echo "     stack line $i"; i=$((i + 1)); done
        echo ""
        echo "Finished in 0.1 seconds"
        echo "Result: 2 passed, 1 failed"
        exit 2
      fi
      echo "Result: 3 passed"
      ;;
  esac
  """

  @fake_bun ~S"""
  #!/bin/sh
  echo "bun $*" >>"$FAKE_LOG"
  [ -z "${FAKE_TOUCH_INSTALL:-}" ] || touch "$CHIEF_GATE_INSTALL/new-file"
  [ -z "${FAKE_NEW_LISTENER:-}" ] || {
    echo "beam.smp 4242 me 20u IPv4 0x1 0t0 TCP 127.0.0.1:50884 (LISTEN)"
    echo "node 4343 me 21u IPv4 0x2 0t0 TCP *:3000 (LISTEN)"
    echo "beam.smp 4242 me 22u IPv6 0x3 0t0 TCP [::1]:4001 (LISTEN)"
  } >>"$FAKE_LSOF"
  # FAKE_BUN_FAIL: the first run fails (FAKE_BUN_RERUN_FAIL: every run)
  failed="$FAKE_LOG.bun-failed"
  if [ -n "${FAKE_BUN_FAIL:-}" ] && { [ ! -e "$failed" ] || [ -n "${FAKE_BUN_RERUN_FAIL:-}" ]; }; then
    touch "$failed"
    echo "(pass) a quick one [3.00ms]"
    echo "(fail) a slow one [5001.00ms]"
    echo " 4 pass"
    echo " 1 fail"
    exit 1
  fi
  echo " 5 pass"
  echo " 0 fail"
  """

  # the machine's listeners, as lsof prints them: what FAKE_LSOF holds
  @fake_lsof ~S"""
  #!/bin/sh
  echo "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME"
  cat "$FAKE_LSOF" 2>/dev/null
  exit 0
  """

  @no_git_env [{"GIT_DIR", nil}, {"GIT_INDEX_FILE", nil}, {"GIT_WORK_TREE", nil}]

  setup %{tmp_dir: tmp} do
    repo = Path.join(tmp, "repo")
    bin = Path.join(tmp, "bin")
    install = Path.join(tmp, "install")
    Enum.each([Path.join(repo, "script"), Path.join(repo, "rel"), bin, install], &File.mkdir_p!/1)

    for s <- @scripts,
        do: File.cp!(Path.join([@root, "script", s]), Path.join([repo, "script", s]))

    File.write!(Path.join(repo, "rel/make-formula.sh"), "exit 0\n")
    File.mkdir_p!(Path.join(repo, "Formula"))
    File.write!(Path.join(repo, "Formula/agent-hub.rb"), "class AgentHub\nend\n")
    File.write!(Path.join(repo, ".gitignore"), "/tmp/\n")
    File.write!(Path.join(install, "hub"), "x")

    for {name, body} <- [{"mix", @fake_mix}, {"bun", @fake_bun}, {"lsof", @fake_lsof}] do
      File.write!(Path.join(bin, name), body)
      File.chmod!(Path.join(bin, name), 0o755)
    end

    git = fn args ->
      {_, 0} = System.cmd("git", args, cd: repo, env: @no_git_env, stderr_to_stdout: true)
    end

    git.(["init", "-q"])
    git.(["add", "."])
    git.(~w(-c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm c))

    pids = Path.join(tmp, "fake.pids")
    child = Path.join(repo, "child.pid")

    # whatever a failing test left running
    on_exit(fn ->
      for f <- [pids, child],
          {:ok, text} <- [File.read(f)],
          pid <- String.split(text),
          do: System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
    end)

    %{
      repo: repo,
      lock: Path.join(tmp, "gate.lock"),
      log: Path.join(tmp, "fake.log"),
      pids: Path.join(tmp, "fake.pids"),
      env: [
        {"PATH", bin <> ":" <> System.get_env("PATH")},
        {"CHIEF_GATE_LOCK", Path.join(tmp, "gate.lock")},
        {"CHIEF_GATE_LOADAVG", "1.0 2.0"},
        {"CHIEF_GATE_POLL", "1"},
        {"CHIEF_GATE_INSTALL", install},
        {"FAKE_LOG", Path.join(tmp, "fake.log")},
        {"FAKE_PIDS", pids},
        {"FAKE_LSOF", Path.join(tmp, "lsof.txt")},
        {"HUB_NAME", nil}
        | @no_git_env
      ]
    }
  end

  defp sh(ctx, script, args, env \\ [], shell \\ "sh", into \\ "") do
    {out, code} =
      System.cmd(shell, [Path.join("script", script) | args],
        cd: ctx.repo,
        env: ctx.env ++ env,
        into: into,
        stderr_to_stdout: true
      )

    {code, out}
  end

  defp gate(ctx, args \\ [], env \\ [], shell \\ "sh"),
    do: sh(ctx, "gate.sh", ["-n", "2", "--who", "tester" | args] ++ ["HEAD"], env, shell)

  defp commit(ctx) do
    for args <- [
          ~w(add -A),
          ~w(-c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm c)
        ],
        do:
          {_, 0} = System.cmd("git", args, cd: ctx.repo, env: @no_git_env, stderr_to_stdout: true)
  end

  defp in_background(fun), do: Task.async(fun)

  # A run in the background, and the file with its output so far: a test that goes on once the
  # run has said something waits for the line, not for a time in which it should have come.
  defp watched(ctx, script, args) do
    said = Path.join(ctx.tmp_dir, "said")
    File.write!(said, "")

    run =
      in_background(fn ->
        {code, _} = sh(ctx, script, args, [], "sh", File.stream!(said))
        {code, File.read!(said)}
      end)

    {run, said}
  end

  defp says(said, text), do: until(fn -> File.read!(said) =~ text end)

  defp until(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("not reached")
      true -> Process.sleep(100) && until(fun, tries - 1)
    end
  end

  # a lock line held by this test's own BEAM (a live pid)
  defp hold(path, state),
    do: File.write!(path, "#{state} by mgr (pid #{System.pid()}) since 15:00\n")

  # running, not a zombie
  defp alive?(pid) do
    case System.cmd("ps", ["-o", "stat=", "-p", pid], stderr_to_stdout: true) do
      {stat, 0} -> not String.starts_with?(String.trim(stat), "Z")
      _ -> false
    end
  end

  defp lock_says?(path, text), do: match?({:ok, _}, File.read(path)) and File.read!(path) =~ text

  describe "test-lock.sh" do
    test "runs the command under its own lock, with its end time, then removes it", ctx do
      {code, out} =
        sh(ctx, "test-lock.sh", [
          "--gap",
          "0",
          "--who",
          "w4",
          "--",
          "sh",
          "-c",
          ~S(cat "$CHIEF_GATE_LOCK"; exit 7)
        ])

      assert code == 7
      assert out =~ ~r/^TESTS running by w4 \(pid \d+\) since \d\d:\d\d until \d\d:\d\d: sh -c/m
      refute File.exists?(ctx.lock)
    end

    test "refuses under a live gate's or run's lock and says whose; runs nothing", ctx do
      for state <- ["GATE running", "TESTS running"] do
        hold(ctx.lock, state)
        {code, out} = sh(ctx, "test-lock.sh", ["--gap", "0", "--", "touch", "ran"])
        assert code == 2
        assert out =~ "held: #{state} by mgr"
        refute File.exists?(Path.join(ctx.repo, "ran"))
        assert File.read!(ctx.lock) =~ "#{state} by mgr"
      end
    end

    test "a lock whose holder is gone, or older than 60 minutes, is reported and replaced", ctx do
      File.write!(ctx.lock, "GATE running by mgr (pid 9999999) since 09:00\n")
      {0, out} = sh(ctx, "test-lock.sh", ["--gap", "0", "--", "true"])
      assert out =~ "replacing a left-over lock: GATE running by mgr (pid 9999999)"

      hold(ctx.lock, "GATE running")
      {_, 0} = System.cmd("touch", ["-t", "200001010000", ctx.lock])
      {0, out} = sh(ctx, "test-lock.sh", ["--gap", "0", "--", "true"])
      assert out =~ "replacing a left-over lock"
      refute File.exists?(ctx.lock)
    end

    test "beside a waiting gate it runs in LOCK.side and leaves the gate's lock alone", ctx do
      hold(ctx.lock, "GATE waiting")

      {0, out} =
        sh(ctx, "test-lock.sh", [
          "--gap",
          "0",
          "--who",
          "w4",
          "--",
          "sh",
          "-c",
          ~S(cat "$CHIEF_GATE_LOCK.side")
        ])

      assert out =~ "running beside a waiting gate: GATE waiting by mgr"
      assert out =~ "TESTS beside a waiting gate by w4"
      assert File.read!(ctx.lock) =~ "GATE waiting by mgr"
      refute File.exists?(ctx.lock <> ".side")
    end

    test "stops its command, and what it started, when a gate starts running", ctx do
      hold(ctx.lock, "GATE waiting")
      pidfile = Path.join(ctx.repo, "child.pid")

      run =
        in_background(fn ->
          sh(ctx, "test-lock.sh", [
            "--gap",
            "0",
            "--",
            "sh",
            "-c",
            ~s(sleep 60 & echo $! >#{pidfile}; wait)
          ])
        end)

      until(fn -> File.exists?(pidfile) and File.read!(pidfile) != "" end)
      hold(ctx.lock, "GATE running")
      {code, out} = Task.await(run, 15_000)
      assert code == 125
      assert out =~ "stopped: the lock is no longer this run's: GATE running by mgr"
      until(fn -> not alive?(String.trim(File.read!(pidfile))) end)
      refute File.exists?(ctx.lock <> ".side")
    end

    test "stopped by TERM: ends its command, removes its lock, exits 143", ctx do
      pidfile = Path.join(ctx.repo, "child.pid")

      run =
        in_background(fn ->
          sh(ctx, "test-lock.sh", [
            "--gap",
            "0",
            "--",
            "sh",
            "-c",
            ~s(sleep 60 & echo $! >#{pidfile}; wait)
          ])
        end)

      until(fn -> File.exists?(pidfile) and File.read!(pidfile) != "" end)
      [pid] = Regex.run(~r/\(pid (\d+)\)/, File.read!(ctx.lock), capture: :all_but_first)
      {_, 0} = System.cmd("kill", ["-TERM", pid])
      {code, out} = Task.await(run, 30_000)
      assert code == 143
      assert out =~ "stopped (TERM)"
      refute File.exists?(ctx.lock)
      until(fn -> not alive?(String.trim(File.read!(pidfile))) end)
    end

    test "--wait-max: waits for a held lock, writing nothing, and takes it the moment it is free",
         ctx do
      hold(ctx.lock, "TESTS running")
      held = File.read!(ctx.lock)

      {run, said} =
        watched(ctx, "test-lock.sh", [
          "--gap",
          "0",
          "--wait-max",
          "60s",
          "--who",
          "w4",
          "--",
          "sh",
          "-c",
          ~S(cat "$CHIEF_GATE_LOCK")
        ])

      # and for a few polls more (CHIEF_GATE_POLL is 1 here): the holder's line stays as it was
      says(said, "waiting for the lock")
      Process.sleep(2_500)
      assert File.read!(ctx.lock) == held
      File.rm!(ctx.lock)

      {0, out} = Task.await(run, 15_000)

      assert [_] =
               Regex.scan(
                 ~r/waiting for the lock \(at most 60s\): held: TESTS running by mgr/,
                 out
               )

      assert out =~ ~r/^TESTS running by w4 \(pid \d+\)/m
      refute File.exists?(ctx.lock)
    end

    test "--wait-max: still held at its end, it gives up and runs nothing", ctx do
      hold(ctx.lock, "GATE running")
      {2, out} = sh(ctx, "test-lock.sh", ["--gap", "0", "--wait-max", "2s", "--", "touch", "ran"])
      assert out =~ "not started: still held after 2s: held: GATE running by mgr"
      refute File.exists?(Path.join(ctx.repo, "ran"))
      assert File.read!(ctx.lock) =~ "GATE running by mgr"
    end

    test "beside a waiting gate, one run at a time", ctx do
      hold(ctx.lock, "GATE waiting")
      hold(ctx.lock <> ".side", "TESTS beside a waiting gate")
      {2, out} = sh(ctx, "test-lock.sh", ["--gap", "0", "--", "touch", "ran"])
      assert out =~ "another run is beside the waiting gate"
      refute File.exists?(Path.join(ctx.repo, "ran"))
    end

    test "stops at its end time; at most 15 minutes; a pause between one name's runs", ctx do
      {code, out} = sh(ctx, "test-lock.sh", ["-m", "2s", "--gap", "0", "--", "sleep", "60"])
      assert code == 124
      assert out =~ "stopped at its end time"
      refute File.exists?(ctx.lock)

      {2, out} = sh(ctx, "test-lock.sh", ["-m", "20m", "--", "true"])
      assert out =~ "at most 15 minutes"

      {0, _} = sh(ctx, "test-lock.sh", ["--who", "w9", "--", "true"])
      {2, out} = sh(ctx, "test-lock.sh", ["--who", "w9", "--", "true"])
      assert out =~ ~r/your last run ended at \d\d:\d\d; the next from \d\d:\d\d/
    end

    test "the pause follows the last duration, bounded to 1–15 minutes unless overridden", ctx do
      # Move only the script's clock. Hold it still for the refusal and the exact boundary.
      clock = Path.join(ctx.tmp_dir, "clock")
      date = Path.join(ctx.tmp_dir, "bin/date")

      File.write!(date, """
      #!/bin/sh
      if [ "$1" = +%s ]; then cat "$CLOCK"; else exec /bin/date "$@"; fi
      """)

      File.chmod!(date, 0o755)

      run = fn name, now, args ->
        File.write!(clock, "#{now}\n")
        sh(ctx, "test-lock.sh", ["--who", name | args], [{"CLOCK", clock}])
      end

      for {duration, pause} <- [{3, 60}, {143, 143}, {920, 900}] do
        name = "worker-#{duration}"
        finish = 1_700_000_000 + duration

        if duration > 900 do
          # A stopped command can finish cleaning up after its 15-minute limit.
          File.write!(ctx.lock <> ".last.#{name}", "#{finish}\n#{duration}\n")
        else
          File.write!(clock <> ".end", "#{finish}\n")
          assert {0, _} = run.(name, 1_700_000_000, ["--", "mv", clock <> ".end", clock])
        end

        assert {2, _} = run.(name, finish + pause - 1, ["--", "true"])
        assert {0, _} = run.(name, finish + pause, ["--", "true"])
      end

      File.write!(ctx.lock <> ".last.old", "1700000000\n")
      assert {2, _} = run.("old", 1_700_000_120, ["--", "true"])
      assert {0, _} = run.("old", 1_700_000_120, ["--gap", "0", "--", "true"])
    end
  end

  describe "gate.sh" do
    test "a tree with no Formula/ folder: the formula step is a line saying so, not run", ctx do
      File.rm_rf!(Path.join(ctx.repo, "Formula"))
      # were the step run, it would fail the gate
      File.write!(Path.join(ctx.repo, "rel/make-formula.sh"), "exit 1\n")
      commit(ctx)

      {code, out} = gate(ctx)
      assert code == 0, out
      [_, summary] = String.split(out, "==== GATE SUMMARY\n")
      assert summary =~ ~r/^formula +not here: no Formula\/ folder in this tree$/m
    end

    test "green: every step once, one summary block, the lock removed", ctx do
      {code, out} = gate(ctx)
      assert code == 0, out
      [_, summary] = String.split(out, "==== GATE SUMMARY\n")
      assert summary =~ ~r/^commit +[0-9a-f]{40}$/m
      assert summary =~ ~r/^format +ok/m
      assert summary =~ ~r/^compile +ok/m
      assert summary =~ ~r/^suite +exit 0 .*2 partitions/m
      assert summary =~ ~r/^  partition 1 of 2: exit 0 after \d+ s: Result: 3 passed$/m
      assert summary =~ ~r/^rerun +not needed$/m
      assert summary =~ ~r/^  bun: 5 pass, 0 fail$/m
      assert summary =~ ~r/^head +unchanged, worktree clean$/m
      assert summary =~ ~r/^formula +ok/m
      assert summary =~ ~r/^names +ok/m
      assert summary =~ ~r/^  names-check: ok: \d+ tracked files outside .claude\/$/m
      assert summary =~ ~r/^secrets +not here: script\/secrets-scan.sh is not on this branch$/m
      assert summary =~ ~r/^listeners /m
      assert summary =~ ~r/^install +.* unchanged$/m
      assert summary =~ ~r/^exit +0 \(green\)$/m
      refute File.exists?(ctx.lock)

      calls = File.read!(ctx.log)
      assert calls =~ "format --check-formatted\n"
      assert calls =~ "compile --force --warnings-as-errors\n"
      assert calls =~ "test --partitions 2\n"
      assert calls =~ "bun test test/amp test/opencode\n"
    end

    test "a personal string in a tracked file: red, named by file, line and kind", ctx do
      names = Path.join(Path.dirname(ctx.repo), "names")
      File.write!(names, "(^|[^A-Za-z])Zelda([^A-Za-z]|$)\n")
      File.write!(Path.join(ctx.repo, "notes.md"), "one\nasked by Zelda\n")

      {_, 0} =
        System.cmd(
          "sh",
          [
            "-c",
            "git add notes.md && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm n"
          ],
          cd: ctx.repo,
          env: @no_git_env
        )

      {code, out} = gate(ctx, [], [{"WORKER_CHECK_NAMES", names}])
      assert code == 1, out
      [_, summary] = String.split(out, "==== GATE SUMMARY\n")
      assert summary =~ ~r/^names +exit 1 /m
      assert summary =~ ~r/^  notes.md:2: a name from the names file \(its line 1\)$/m
      assert summary =~ ~r/^exit +1 /m
      refute out =~ "Zelda"
    end

    test "failures that pass when rerun: exit 3, named; failing again: exit 1", ctx do
      {code, out} = gate(ctx, [], [{"FAKE_FAIL", "1"}])
      assert code == 3, out
      assert out =~ ~r/^  test\/x_test.exs:3$/m
      assert out =~ ~r/^rerun +ok .*every failure above passed again$/m
      assert out =~ "exit      3 (the full run had failures and all of them passed when rerun"

      {code, out} = gate(ctx, [], [{"FAKE_FAIL", "1"}, {"FAKE_RERUN_FAIL", "1"}])
      assert code == 1, out
      assert out =~ "exit      1 (red)"
      assert out =~ ~r/^  rerun partition 1 of 2: exit 2/m

      assert out =~
               ~r/^failures +rerun run: partition 1 of 2 \(1 failed\); kept in tmp\/gate\/rerun-failures-1.log$/m

      assert out =~ "    Assertion failed again"
    end

    test "bun failing once: run once more, exit 3, the first run's log kept; failing again: exit 1",
         ctx do
      {code, out} = gate(ctx, [], [{"FAKE_BUN_FAIL", "1"}])
      assert code == 3, out
      [_, summary] = String.split(out, "==== GATE SUMMARY\n")
      assert summary =~ ~r/^bun +exit 1 \(\d+ s\); output in tmp\/gate\/bun.log$/m
      assert summary =~ ~r/^  bun: 4 pass, 1 fail\n  \(fail\) a slow one \[5001.00ms\]\n/m
      refute summary =~ "a quick one"

      assert summary =~
               ~r/^bun rerun ok \(\d+ s\): every failure above passed again; the first run's output is in tmp\/gate\/bun.log$/m

      assert summary =~ ~r/^  bun rerun: 5 pass, 0 fail$/m
      assert summary =~ ~r/^rerun +not needed$/m

      assert summary =~
               "exit      3 (bun test had failures and all of them passed when rerun: a person decides)"

      assert File.read!(Path.join(ctx.repo, "tmp/gate/bun.log")) =~ "(fail) a slow one"
      refute File.read!(Path.join(ctx.repo, "tmp/gate/bun-rerun.log")) =~ "(fail)"
      assert length(String.split(File.read!(ctx.log), "bun test test/amp test/opencode\n")) == 3

      File.rm!(ctx.log <> ".bun-failed")
      {code, out} = gate(ctx, [], [{"FAKE_BUN_FAIL", "1"}, {"FAKE_BUN_RERUN_FAIL", "1"}])
      assert code == 1, out
      assert out =~ ~r/^bun rerun exit 1 \(\d+ s\); output in tmp\/gate\/bun-rerun.log$/m
      assert out =~ ~r/^  rerun \(fail\) a slow one/m
      assert out =~ "exit      1 (red)"
    end

    test "the suite and bun both failing once: exit 3, both named", ctx do
      {code, out} = gate(ctx, [], [{"FAKE_FAIL", "1"}, {"FAKE_BUN_FAIL", "1"}])
      assert code == 3, out

      assert out =~
               "exit      3 (the full run and bun test had failures and all of them passed when rerun"
    end

    test "the first run's failures are kept before the rerun, and shown in the summary", ctx do
      {code, out} = gate(ctx, [], [{"FAKE_FAIL", "1"}, {"FAKE_FAIL_LINES", "30"}])
      assert code == 3, out

      assert out =~
               ~r/^failures +first run: partition 1 of 2 \(1 failed\); kept in tmp\/gate\/first-failures-1.log$/m

      [_, block] = String.split(out, ~r/^failures .*$/m, parts: 2)
      assert block =~ ~r/\A\n    1\) test the first one \(XTest\)\n       test\/x_test.exs:3\n/
      assert block =~ "       Assertion with == failed"
      assert block =~ "stack line 17\n"
      refute block =~ "stack line 18"
      refute block =~ "Finished in"

      # the rerun wrote over the partition's log; the kept copy holds the first run
      kept = File.read!(Path.join(ctx.repo, "tmp/gate/first-failures-1.log"))
      assert kept =~ "Assertion with == failed"
      refute File.read!(Path.join(ctx.repo, "tmp/test-partitions/2-1.log")) =~ "Assertion"
    end

    test "not started: another commit, a changed checkout, or a lock that is held", ctx do
      {2, out} = sh(ctx, "gate.sh", ["0000000"])
      assert out =~ "not started: no commit 0000000"

      File.write!(Path.join(ctx.repo, "stray"), "x")
      {2, out} = gate(ctx)
      assert out =~ "not started: this checkout is not clean"
      File.rm!(Path.join(ctx.repo, "stray"))

      hold(ctx.lock, "TESTS running")
      # (what it says while it waits: the next test. A first look that itself takes 2 s ends it)
      {2, out} = gate(ctx, ["--wait-max", "2s"])
      assert out =~ "held: TESTS running by mgr"
      assert out =~ "not started: the focused run's lock is still held after 2s"
      assert File.read!(ctx.lock) =~ "TESTS running by mgr"
      refute File.exists?(ctx.log)
    end

    test "waits for a focused run's lock, writing nothing, and runs once it is gone", ctx do
      hold(ctx.lock, "TESTS running")
      held = File.read!(ctx.lock)
      File.rm(ctx.log)
      {run, said} = watched(ctx, "gate.sh", ["-n", "2", "--who", "tester", "HEAD"])

      says(said, "waiting for a focused run to end")
      Process.sleep(2_500)
      assert File.read!(ctx.lock) == held
      refute File.exists?(ctx.log)
      File.rm!(ctx.lock)

      {code, out} = Task.await(run, 60_000)
      assert code == 0, out

      assert [_] =
               Regex.scan(
                 ~r/waiting for a focused run to end \(at most 20m\): TESTS running by mgr/,
                 out
               )

      assert out =~ "==== GATE SUMMARY"
      refute File.exists?(ctx.lock)
    end

    test "waits for a calm machine under a 'GATE waiting' lock; then gives up, or runs anyway",
         ctx do
      busy = [{"CHIEF_GATE_LOADAVG", "30 30"}]
      # long enough that the lock is there to be read, on a loaded machine too
      run = in_background(fn -> gate(ctx, ["--wait-max", "10s", "--give-up"], busy) end)
      until(fn -> lock_says?(ctx.lock, "GATE waiting by tester") end)

      assert File.read!(ctx.lock) =~
               ~r/^GATE waiting by tester \(pid \d+\) since \d\d:\d\d, commit [0-9a-f]+, for a calm machine at most 10s/

      {code, out} = Task.await(run, 60_000)
      assert code == 2
      assert out =~ "not started: the load was 30 30 after 10s (limit 12)"
      refute File.exists?(ctx.lock)

      {code, out} = gate(ctx, ["--wait-max", "1s"], busy)
      assert code == 0, out
      assert out =~ "running anyway after 1s: load 30 30, limit 12, hard limit 60"

      assert out =~
               ~r/^started .* at load 30 30 \(limit 12, hard limit 60\), after \d+ s waiting/m
    end

    test "over --load-hard it does not run anyway: it waits on, then exits 2", ctx do
      File.rm(ctx.log)

      # 9 s between the two limits: a look that takes that long would pass both at once and
      # not say that it waits on
      {code, out} =
        gate(ctx, ["--wait-max", "1s", "--load-hard", "20", "--hard-wait-max", "10s"], [
          {"CHIEF_GATE_LOADAVG", "30 30"}
        ])

      assert code == 2, out
      assert out =~ "load 30 30 is over the hard limit 20 after 1s: waiting on, at most 10s"

      assert out =~
               "not started: the load was 30 30 after 10s, over the hard limit 20 (and the limit 12)"

      refute out =~ "running anyway"
      refute File.exists?(ctx.lock)
      refute File.exists?(ctx.log)
    end

    test "starts only after a focused run beside it is done", ctx do
      hold(ctx.lock <> ".side", "TESTS beside a waiting gate")

      {run, said} =
        watched(ctx, "gate.sh", ["-n", "2", "--who", "tester", "--wait-max", "1s", "HEAD"])

      # past its wait limit it waits on for the run beside it, and has started nothing
      says(said, "waiting on past 1s for the run beside it")
      assert File.read!(ctx.lock) =~ "GATE waiting by tester"
      refute File.exists?(ctx.log)
      File.rm!(ctx.lock <> ".side")
      {code, out} = Task.await(run, 30_000)
      assert code == 0, out
    end

    for {signal, code} <- [{"TERM", 143}, {"INT", 130}] do
      test "stopped by #{signal}: it ends what it started, removes its lock, exits #{code}",
           ctx do
        run = in_background(fn -> gate(ctx, [], [{"FAKE_SLEEP", "60"}]) end)
        # both partitions' stand-ins are in their sleep: "MIXPID SLEEPPID" each
        until(fn ->
          File.exists?(ctx.pids) and length(String.split(File.read!(ctx.pids))) == 4
        end)

        assert File.read!(ctx.lock) =~ "GATE running by tester"
        [gate_pid] = Regex.run(~r/\(pid (\d+)\)/, File.read!(ctx.lock), capture: :all_but_first)
        {_, 0} = System.cmd("kill", ["-#{unquote(signal)}", gate_pid])
        {status, out} = Task.await(run, 30_000)
        assert status == unquote(code)
        assert out =~ "gate: stopped (#{unquote(signal)})"
        refute File.exists?(ctx.lock)
        for pid <- String.split(File.read!(ctx.pids)), do: until(fn -> not alive?(pid) end)
      end
    end

    test "a partition that crashes names no failures: red, not a rerun of none", ctx do
      {code, out} = gate(ctx, [], [{"FAKE_CRASH", "1"}])
      assert code == 1, out
      assert out =~ ~r/^rerun +not possible: a partition ended without naming its failures/m
    end

    test "a failed format check or compile ends the gate before any test runs", ctx do
      {code, out} = gate(ctx, [], [{"FAKE_FORMAT_FAIL", "1"}])
      assert code == 1, out
      assert out =~ ~r/^format +exit 1 /m

      assert out =~
               ~r/^stopped +after the format step failed: no test, bun, formula or tree check ran$/m

      assert out =~ "exit      1 (red: format)"
      refute File.read!(ctx.log) =~ "test"
      refute File.read!(ctx.log) =~ "compile"
      refute File.exists?(ctx.lock)

      File.rm!(ctx.log)
      {code, out} = gate(ctx, [], [{"FAKE_COMPILE_FAIL", "1"}])
      assert code == 1, out
      assert out =~ "exit      1 (red: compile)"
      refute File.read!(ctx.log) =~ "test --"
    end

    test "under a live gate's lock it refuses; a left-over one it reports and replaces", ctx do
      hold(ctx.lock, "GATE running")
      {2, out} = gate(ctx)
      assert out =~ "held: GATE running by mgr"

      File.write!(ctx.lock, "GATE running by mgr (pid 9999999) since 09:00\n")
      {0, out} = gate(ctx)
      assert out =~ "replacing a left-over lock: GATE running by mgr (pid 9999999)"
      refute File.exists?(ctx.lock)
    end

    test "says which listeners are new after the run, their ports grouped by program", ctx do
      {0, out} = gate(ctx, [], [{"FAKE_NEW_LISTENER", "1"}])

      assert out =~
               ~r"^listeners the machine's TCP listeners: new: beam.smp: 4001, 50884 / node: 3000; gone: none$"m
    end

    test "says what changed in the install folder", ctx do
      {0, out} = gate(ctx, [], [{"FAKE_TOUCH_INSTALL", "1"}])
      assert out =~ ~r/^install +.* changed: tmp\/gate\/install.diff$/m
    end
  end

  if System.find_executable("dash") do
    describe "under dash" do
      test "the gate, green", ctx do
        {code, out} = gate(ctx, [], [], "dash")
        assert code == 0, out
        assert out =~ "exit      0 (green)"
      end

      test "a focused run", ctx do
        {code, out} =
          sh(
            ctx,
            "test-lock.sh",
            ["--gap", "0", "--who", "w4", "--", "sh", "-c", ~S(cat "$CHIEF_GATE_LOCK")],
            [],
            "dash"
          )

        assert code == 0, out
        assert out =~ "TESTS running by w4"
      end
    end
  end
end
