defmodule Hub.StartWrapperTest do
  # rel/env.sh.eex's start wrapper, run by a stand-in bin/hubd (what the generated one does
  # up to `start`: its root from its own path, RELEASE_* kept when inherited, env.sh sourced)
  # over a fake BEAM that records its environment and exits with a chosen status.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @env_sh Path.expand("../../rel/env.sh.eex", __DIR__)

  @bin_hubd """
  #!/bin/sh
  set -e
  RELEASE_ROOT="$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P)"
  export RELEASE_ROOT
  RELEASE_VSN="${RELEASE_VSN:-"$(cut -d' ' -f2 "$RELEASE_ROOT/releases/start_erl.data")"}"
  export RELEASE_VSN
  RELEASE_COMMAND="$1"
  export RELEASE_COMMAND
  . "$RELEASE_ROOT/releases/$RELEASE_VSN/env.sh"
  exec "$RELEASE_ROOT/fake-beam" "$@"
  """

  # Records who ran and with what, reads its `status`, runs the release's `on-start` (if any;
  # it may delete this release, as an upgrade does), then exits with that status.
  @fake_beam """
  #!/bin/sh
  echo "beam $(basename "$RELEASE_ROOT") vsn=$RELEASE_VSN restartable=${HUB_RESTARTABLE:-} handover=${HUB_HANDOVER:-} child=${HUB_INNER_RUN:-}" >> "$LOG"
  printf '%s\n' "${HUB_STABLE_ROOT:-}" > "$LOG.stable"
  status="$(cat "$RELEASE_ROOT/status" 2>/dev/null || echo 0)"
  if [ -x "$RELEASE_ROOT/on-start" ]; then "$RELEASE_ROOT/on-start"; fi
  exit "$status"
  """

  defp release(dir, name, vsn, status, on_start \\ nil) do
    root = Path.join(dir, name)
    File.mkdir_p!(Path.join(root, "bin"))
    File.mkdir_p!(Path.join(root, "releases/#{vsn}"))
    File.write!(Path.join(root, "releases/start_erl.data"), "17 #{vsn}")
    File.write!(Path.join(root, "releases/COOKIE"), "cookie")
    File.cp!(@env_sh, Path.join(root, "releases/#{vsn}/env.sh"))

    File.cp!(
      Path.join(Path.dirname(@env_sh), "overlays/open-files.sh"),
      Path.join(root, "open-files.sh")
    )

    File.write!(Path.join(root, "BUILD"), "agent-hub #{name}\n")
    File.write!(Path.join(root, "status"), "#{status}")
    write_exec(Path.join(root, "bin/hubd"), @bin_hubd)
    write_exec(Path.join(root, "fake-beam"), @fake_beam)
    if on_start, do: write_exec(Path.join(root, "on-start"), "#!/bin/sh\n" <> on_start)
    root
  end

  # A path as one sh word, whatever it holds (a test name's apostrophe ends up in tmp_dir).
  defp q(path), do: "'" <> String.replace(path, "'", ~S('\'')) <> "'"

  defp write_exec(path, body) do
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end

  defp point(link, target) do
    File.rm(link)
    File.ln_s!(target, link)
  end

  defp start(dir, hubd, env \\ [], args \\ ["start"]) do
    log = Path.join(dir, "log")
    File.rm(log)
    File.rm(log <> ".stable")

    env =
      [{"LOG", log}, {"HOME", Path.join(dir, "home")}, {"HUB_HOME", Path.join(dir, "data")}] ++
        env

    {out, status} =
      System.cmd(hubd, args,
        env:
          Enum.map(
            ~w(RELEASE_ROOT RELEASE_VSN RELEASE_COMMAND RELEASE_PROG HUB_INNER_RUN
               HUB_STABLE_ROOT HUB_RESTARTABLE HUB_HANDOVER HUB_AUTO_RESTART ERL_CRASH_DUMP),
            &{&1, nil}
          ) ++ env,
        stderr_to_stdout: true
      )

    lines = if File.exists?(log), do: File.read!(log) |> String.split("\n", trim: true), else: []
    {lines, out, status}
  end

  setup %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "home"))
    %{current: Path.join(dir, "current")}
  end

  test "start raises only the soft file limit, up to the hard limit, never down", %{tmp_dir: dir} do
    root = release(dir, "a", "0.1.0", 0, "ulimit -S -n; ulimit -H -n")
    launcher = Path.join(dir, "launch")
    {hard, 0} = System.cmd("/bin/sh", ["-c", "ulimit -H -n"])
    ceiling = if hard == "unlimited\n", do: 8192, else: String.to_integer(String.trim(hard))

    for {command, soft, max, expected} <- [
          {"start", 256, 512, 512},
          {"start", 256, 8192, 4096},
          {"start", 6144, 8192, 6144},
          {"eval", 256, 8192, 256}
        ],
        max <= ceiling do
      write_exec(launcher, """
      #!/bin/sh
      set -e
      ulimit -S -n 256
      ulimit -H -n #{max}
      ulimit -S -n #{soft}
      exec #{q(root)}/bin/hubd "$@"
      """)

      assert {[_], output, 0} = start(dir, launcher, [], [command])
      assert output == "#{expected}\n#{max}\n"
    end
  end

  test "through the stable root: a child, restartable; its status is ours",
       %{tmp_dir: dir, current: current} do
    a = release(dir, "a", "0.1.0", 3)
    point(current, a)

    assert {[line], "", 3} =
             start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

    assert line == "beam a vsn=0.1.0 restartable=1 handover= child=1"
  end

  test "status 75 after an upgrade hands over to the new version, which starts clean",
       %{tmp_dir: dir, current: current} do
    a =
      release(
        dir,
        "a",
        "0.1.0",
        75,
        "ln -sfn #{q(dir <> "/b")} #{q(current)}\nrm -rf #{q(dir <> "/a")}\n"
      )

    release(dir, "b", "0.2.0", 0)
    point(current, a)

    {lines, out, status} =
      start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

    assert lines == [
             "beam a vsn=0.1.0 restartable=1 handover= child=1",
             "beam b vsn=0.2.0 restartable=1 handover=1 child=1"
           ]

    assert out =~ "hubd: handing over to agent-hub b"
    assert status == 0
  end

  test "the current link of the archive install is found without HUB_STABLE_ROOT", %{
    tmp_dir: dir
  } do
    current = Path.join(dir, "home/.local/agent-hub/current")
    File.mkdir_p!(Path.dirname(current))
    a = release(dir, "a", "0.1.0", 75, "ln -sfn #{q(dir <> "/b")} #{q(current)}\n")
    release(dir, "b", "0.2.0", 0)
    point(current, a)

    assert {[_, "beam b vsn=0.2.0 restartable=1 handover=1 child=1"], _, 0} =
             start(dir, Path.join(current, "bin/hubd"))
  end

  test "HUB_AUTO_RESTART=0 still names the archive install's stable root to the hub", %{
    tmp_dir: dir
  } do
    # Hub.Upgrade then watches its BUILD and only says, at most hourly, that a newer version
    # is installed: not wrapped, not restartable, as under Homebrew's wrapper
    current = Path.join(dir, "home/.local/agent-hub/current")
    File.mkdir_p!(Path.dirname(current))
    a = release(dir, "a", "0.1.0", 0)
    b = release(dir, "b", "0.2.0", 0)
    point(current, a)

    assert {["beam a vsn=0.1.0 restartable= handover= child="], "", 0} =
             start(dir, Path.join(current, "bin/hubd"), [{"HUB_AUTO_RESTART", "0"}])

    assert stable(dir) == current

    # the same root with the restart on (the child has it); none for a release that is not
    # the one at current, nor one a stable root set by the user does not name (kept as set)
    assert {["beam a vsn=0.1.0 restartable=1 handover= child=1"], "", 0} =
             start(dir, Path.join(current, "bin/hubd"))

    assert stable(dir) == current

    assert {["beam b vsn=0.2.0 restartable= handover= child="], "", 0} =
             start(dir, Path.join(b, "bin/hubd"), [{"HUB_AUTO_RESTART", "0"}])

    assert stable(dir) == ""

    assert {["beam b vsn=0.2.0 restartable= handover= child="], "", 0} =
             start(dir, Path.join(b, "bin/hubd"), [
               {"HUB_STABLE_ROOT", current},
               {"HUB_AUTO_RESTART", "0"}
             ])

    assert stable(dir) == current

    # a command other than start: as before, not named
    assert {[_], "", 0} = start(dir, Path.join(current, "bin/hubd"), [], ["daemon"])
    assert stable(dir) == ""
  end

  defp stable(dir), do: dir |> Path.join("log.stable") |> File.read!() |> String.trim_trailing()

  test "a new version that fails at once is not restarted, nor one asking again at once",
       %{tmp_dir: dir, current: current} do
    for {b_status, words} <- [{1, "exited 1 after"}, {75, "exited 75 after"}] do
      a = release(dir, "a", "0.1.0", 75, "ln -sfn #{q(dir <> "/b")} #{q(current)}\n")
      release(dir, "b", "0.2.0", b_status)
      point(current, a)

      {lines, out, status} =
        start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

      assert length(lines) == 2
      assert out =~ "hubd: the version started by the handover #{words}"
      assert out =~ "not restarting it"
      assert status == b_status
    end
  end

  test "status 75 with nothing new at the stable root ends with 75", %{
    tmp_dir: dir,
    current: current
  } do
    a = release(dir, "a", "0.1.0", 75)
    point(current, a)

    {lines, out, status} =
      start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

    assert length(lines) == 1
    assert out =~ "has no other version to start"
    assert status == 75
  end

  test "not wrapped: HUB_AUTO_RESTART=0, or a release that is not the stable root",
       %{tmp_dir: dir, current: current} do
    a = release(dir, "a", "0.1.0", 0)
    b = release(dir, "b", "0.2.0", 0)
    point(current, a)

    assert {["beam a vsn=0.1.0 restartable= handover= child="], "", 0} =
             start(dir, Path.join(current, "bin/hubd"), [
               {"HUB_STABLE_ROOT", current},
               {"HUB_AUTO_RESTART", "0"}
             ])

    assert {["beam b vsn=0.2.0 restartable= handover= child="], "", 0} =
             start(dir, Path.join(b, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])
  end

  test "local pid uses the release's socket lookup on both platforms", %{tmp_dir: dir} do
    hubd = Path.join(release(dir, "a", "0.1.0", 0), "bin/hubd")
    write_exec(Path.join(dir, "elixir"), "#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
    env = [{"RELEASE_DISTRIBUTION", "none"}, {"REL_VSN_DIR", dir}]
    assert {[], out, 0} = start(dir, hubd, env, ["pid"])
    assert out =~ "--eval\nSystem.halt(Hub.Release.hub_pid())\n"
  end

  test "only the hub's commands write a crash dump, into the data directory; one-shot ones none",
       %{tmp_dir: dir} do
    a = release(dir, "a", "0.1.0", 0)
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)

    write_exec(Path.join(a, "fake-beam"), """
    #!/bin/sh
    echo "$RELEASE_COMMAND dump=${ERL_CRASH_DUMP:-} seconds=${ERL_CRASH_DUMP_SECONDS:-}" >> "$LOG"
    """)

    run_out = fn command, env ->
      log = Path.join(dir, "log")
      File.rm(log)

      {out, status} =
        System.cmd(Path.join(a, "bin/hubd"), [command],
          env:
            [
              {"LOG", log},
              {"HOME", Path.join(dir, "home")},
              {"HUB_HOME", data},
              {"HUB_AUTO_RESTART", "0"}
            ] ++
              Enum.map(
                ~w(RELEASE_ROOT RELEASE_VSN RELEASE_COMMAND ERL_CRASH_DUMP ERL_CRASH_DUMP_SECONDS),
                &{&1, nil}
              ) ++ env,
          stderr_to_stdout: true
        )

      assert status == 0, out
      {File.read!(log) |> String.trim(), out}
    end

    run = fn command, env -> elem(run_out.(command, env), 0) end

    dump = Path.join(data, "erl_crash.dump")

    for command <- ~w(start start_iex daemon daemon_iex),
        do: assert(run_out.(command, []) == {"#{command} dump=#{dump} seconds=", ""})

    for command <- ~w(eval rpc remote restart version),
        do: assert(run.(command, []) == "#{command} dump= seconds=0")

    assert run.("pid", [{"RELEASE_DISTRIBUTION", "sname"}]) == "pid dump= seconds=0"

    # what the user set stays
    assert run.("eval", [{"ERL_CRASH_DUMP_SECONDS", "5"}]) == "eval dump= seconds=5"
    assert run.("eval", [{"ERL_CRASH_DUMP_SECONDS", ""}]) == "eval dump= seconds=0"
    assert run.("start", [{"ERL_CRASH_DUMP", "/x/d"}]) == "start dump=/x/d seconds="
  end

  # The emulator writes its dump 0640 (staff can read it on macOS), and the hub's holds names'
  # secrets: only a data directory of the user's alone gets it.
  test "the hub's crash dump goes only into a data directory of the user's alone; a missing one is made 0700",
       %{tmp_dir: dir} do
    a = release(dir, "a", "0.1.0", 0)

    write_exec(Path.join(a, "fake-beam"), """
    #!/bin/sh
    echo "$RELEASE_COMMAND dump=${ERL_CRASH_DUMP:-} seconds=${ERL_CRASH_DUMP_SECONDS:-}" >> "$LOG"
    """)

    run = fn data, env ->
      log = Path.join(dir, "log")
      File.rm(log)

      {out, 0} =
        System.cmd(Path.join(a, "bin/hubd"), ["start"],
          env:
            [
              {"LOG", log},
              {"HOME", Path.join(dir, "home")},
              {"HUB_HOME", data},
              {"HUB_AUTO_RESTART", "0"}
            ] ++
              Enum.map(
                ~w(RELEASE_ROOT RELEASE_VSN RELEASE_COMMAND ERL_CRASH_DUMP ERL_CRASH_DUMP_SECONDS),
                &{&1, nil}
              ) ++ env,
          stderr_to_stdout: true
        )

      {File.read!(log) |> String.trim(), out}
    end

    mode = fn path -> Bitwise.band(File.stat!(path).mode, 0o777) end

    # missing, with missing parents: made 0700 like migrate makes it, and the dump goes there
    data = Path.join(dir, "new/parent/data")
    assert run.(data, []) == {"start dump=#{data}/erl_crash.dump seconds=", ""}
    for d <- [data, Path.dirname(data), Path.join(dir, "new")], do: assert(mode.(d) == 0o700)

    # open to others, by any bit: left as it is, the dump goes nowhere (/dev/null: never
    # passed on to the agents, unlike ERL_CRASH_DUMP_SECONDS), and the start says why
    open = Path.join(dir, "open")
    File.mkdir_p!(open)

    why = fn d ->
      "hubd: the hub writes no crash dump: #{d} is not a directory of yours alone " <>
        "(chmod 700 it, with no ACL, to get one)\n"
    end

    for bits <- [0o755, 0o750, 0o701, 0o710] do
      File.chmod!(open, bits)
      assert run.(open, []) == {"start dump=/dev/null seconds=", why.(open)}
      assert mode.(open) == bits
    end

    # a seconds value set by the user stays, and still writes nothing anywhere
    assert run.(open, [{"ERL_CRASH_DUMP_SECONDS", "5"}]) ==
             {"start dump=/dev/null seconds=5", why.(open)}

    # a file where the directory should be: no dump
    file = Path.join(dir, "file")
    File.write!(file, "")
    File.chmod!(file, 0o700)
    assert run.(file, []) == {"start dump=/dev/null seconds=", why.(file)}

    acl = Path.join(dir, "acl")
    File.mkdir_p!(acl)
    File.chmod!(acl, 0o700)

    case :os.type() do
      {:unix, :darwin} ->
        # mode 700 with an extended attribute and an ACL for others: `ls -l` shows only `@`
        {_, 0} = System.cmd("/usr/bin/xattr", ["-w", "com.example.hub-test", "1", acl])
        {_, 0} = System.cmd("/bin/chmod", ["+a", "group:staff allow list,search", acl])
        assert {"drwx------@" <> _, 0} = System.cmd("/bin/ls", ["-ldL", acl])
        assert run.(acl, []) == {"start dump=/dev/null seconds=", why.(acl)}

      {:unix, :linux} ->
        # chmod changes the mask, not the named entry. Only the first grants access.
        {_, 0} = System.cmd("setfacl", ["-m", "u:65534:rx", acl])
        assert mode.(acl) == 0o750
        assert run.(acl, []) == {"start dump=/dev/null seconds=", why.(acl)}
        File.chmod!(acl, 0o700)
        assert run.(acl, []) == {"start dump=#{acl}/erl_crash.dump seconds=", ""}
    end

    # a link to a directory of the user's alone counts as that directory
    File.chmod!(open, 0o700)
    link = Path.join(dir, "link")
    File.ln_s!(open, link)
    assert run.(link, []) == {"start dump=#{link}/erl_crash.dump seconds=", ""}
  end

  # The start wrapper's child sources env.sh again: it keeps what the wrapper chose and says
  # nothing more.
  test "through the stable root the dump is chosen once, and an open data directory is told once",
       %{tmp_dir: dir, current: current} do
    a = release(dir, "a", "0.1.0", 0)
    point(current, a)

    write_exec(Path.join(a, "fake-beam"), """
    #!/bin/sh
    echo "child=${HUB_INNER_RUN:-} dump=${ERL_CRASH_DUMP:-} seconds=${ERL_CRASH_DUMP_SECONDS:-}" >> "$LOG"
    """)

    data = Path.join(dir, "data")
    File.mkdir_p!(data)

    File.chmod!(data, 0o755)

    assert {["child=1 dump=/dev/null seconds="], out, 0} =
             start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

    assert out ==
             "hubd: the hub writes no crash dump: #{data} is not a directory of yours alone " <>
               "(chmod 700 it, with no ACL, to get one)\n"

    File.chmod!(data, 0o700)

    assert {["child=1 dump=#{data}/erl_crash.dump seconds="], "", 0} ==
             start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])
  end

  # A stop from outside (launchd's, a `kill` of the wrapper's PID) reaches the wrapper's shell
  # alone: it passes the signal on to the hub as TERM, waits for it and ends with its status.
  # The wrapper runs from a port here, so its stdin is a pipe, not a terminal.
  describe "signals to the wrapper" do
    import Hub.Test.Helpers, only: [await_child: 1, child_wait_ms: 0]

    @describetag timeout: 5 * child_wait_ms()

    # Waits for a TERM (it never gets INT: a background child starts with INT ignored), then
    # exits with its release's `status`.
    @waiting_beam """
    #!/bin/sh
    echo "beam $(basename "$RELEASE_ROOT") pid=$$" >> "$LOG"
    trap 'echo "beam $(basename "$RELEASE_ROOT") got TERM" >> "$LOG"; exit "$(cat "$RELEASE_ROOT/status")"' TERM
    : > "$UP"
    while :; do /bin/sleep 0.05; done
    """

    defp waiting(dir, name, vsn, status) do
      root = release(dir, name, vsn, status)
      write_exec(Path.join(root, "fake-beam"), @waiting_beam)
      root
    end

    # The wrapper from a port: the port, its PID, and a function that sends it a signal and returns
    # {log lines, output, status} once it has ended.
    defp spawn_start(dir, hubd, env) do
      log = Path.join(dir, "log")
      up = Path.join(dir, "up")
      File.rm(log)
      File.rm(up)

      env =
        [
          {"LOG", log},
          {"UP", up},
          {"HOME", Path.join(dir, "home")},
          {"HUB_HOME", Path.join(dir, "data")}
        ] ++
          Enum.map(
            ~w(RELEASE_ROOT RELEASE_VSN RELEASE_COMMAND RELEASE_PROG HUB_INNER_RUN
               HUB_RESTARTABLE HUB_HANDOVER HUB_AUTO_RESTART ERL_CRASH_DUMP),
            &{&1, false}
          ) ++ env

      port =
        Port.open({:spawn_executable, hubd}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["start"],
          env: Enum.map(env, fn {k, v} -> {~c"#{k}", v && ~c"#{v}"} end)
        ])

      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> kill_left(dir) end)
      await_wrapper(fn -> File.exists?(up) end, "the hub did not come up")

      signal = fn sig ->
        {_, 0} = System.cmd("/bin/kill", ["-#{sig}", "#{pid}"])
        {out, status} = collect(port, "")

        lines =
          if File.exists?(log), do: File.read!(log) |> String.split("\n", trim: true), else: []

        {lines, out, status}
      end

      {port, pid, signal}
    end

    defp await_wrapper(fun, message) do
      await_child(fun)
    rescue
      e in RuntimeError -> flunk("#{message}: #{Exception.message(e)}")
    end

    defp collect(port, out) do
      receive do
        {^port, {:data, data}} -> collect(port, out <> data)
        {^port, {:exit_status, status}} -> {out, status}
      after
        child_wait_ms() -> flunk("the wrapper did not end; output so far: " <> out)
      end
    end

    defp alive?(pid),
      do: match?({_, 0}, System.cmd("/bin/kill", ["-0", "#{pid}"], stderr_to_stdout: true))

    # Whatever a failed test left running, found by this test's directory in its command line
    # (the wrapper and the stand-in beam by their paths, the real BEAM by its -home): never a
    # PID that has since gone to another process.
    defp kill_left(dir) do
      {ps, 0} = System.cmd("/bin/ps", ["-axo", "pid=,command="])

      for line <- String.split(ps, "\n", trim: true),
          [pid, command] = String.split(String.trim_leading(line), " ", parts: 2),
          String.contains?(command, dir),
          do: System.cmd("/bin/kill", ["-KILL", pid], stderr_to_stdout: true)
    end

    test "TERM, INT and HUP reach the hub as TERM; the wrapper ends with the hub's status",
         %{tmp_dir: dir, current: current} do
      a = waiting(dir, "a", "0.1.0", 0)
      point(current, a)

      for sig <- ~w(TERM INT HUP) do
        {_, _, signal} =
          spawn_start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

        assert {["beam a pid=" <> _, "beam a got TERM"], "", 0} = signal.(sig), sig
      end

      File.write!(Path.join(a, "status"), "3")

      {_, _, signal} =
        spawn_start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

      assert {[_, "beam a got TERM"], "", 3} = signal.("TERM")
    end

    # macOS's /bin/sh can be made dash, which gives a background command /dev/null after its
    # own `<&0`: the hub would lose the terminal (its BREAK menu would read EOF and halt).
    test "under sh and dash: the hub keeps the wrapper's stdin, and gets the TERM",
         %{tmp_dir: dir, current: current} do
      a = release(dir, "a", "0.1.0", 0)
      point(current, a)

      write_exec(Path.join(a, "fake-beam"), """
      #!/bin/sh
      echo "beam pid=$$" >> "$LOG"
      trap 'echo "beam got TERM" >> "$LOG"; exit 0' TERM
      : > "$UP"
      read -r line
      echo "beam read $line" >> "$LOG"
      while :; do /bin/sleep 0.05; done
      """)

      for shell <- ["/bin/sh", "/bin/dash"], File.exists?(shell) do
        File.write!(
          Path.join(a, "bin/hubd"),
          String.replace(@bin_hubd, "#!/bin/sh", "#!" <> shell)
        )

        {port, _, signal} =
          spawn_start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

        Port.command(port, "hello\n")
        log = Path.join(dir, "log")

        await_wrapper(
          fn -> File.read!(log) =~ "beam read hello" end,
          "#{shell}: hub did not read hello"
        )

        assert {[_, "beam read hello", "beam got TERM"], "", 0} = signal.("TERM"), shell
      end
    end

    # The hub that sees a new version exits 75; one that is being stopped is not restarted.
    test "a 75 after a signal passed on is not a handover", %{tmp_dir: dir, current: current} do
      a = waiting(dir, "a", "0.1.0", 75)
      release(dir, "b", "0.2.0", 0)
      point(current, a)

      {_, _, signal} =
        spawn_start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

      # a new version installed meanwhile
      point(current, Path.join(dir, "b"))

      {lines, out, status} = signal.("TERM")
      assert [_, "beam a got TERM"] = lines
      assert {out, status} == {"", 75}
    end

    # The real thing: SIGTERM makes the BEAM stop in order (init:stop), with status 0 and no
    # crash dump. A stand-in release whose beam is this machine's elixir, not a built one.
    test "a real BEAM under the wrapper stops in order on a TERM to the wrapper",
         %{tmp_dir: dir, current: current} do
      a = release(dir, "a", "0.1.0", 0)
      point(current, a)
      data = Path.join(dir, "data")
      File.mkdir_p!(data)
      File.chmod!(data, 0o700)

      elixir = Path.expand("../../bin/elixir", :code.lib_dir(:elixir))
      erl_bin = Path.join(:code.root_dir(), "bin")

      write_exec(Path.join(a, "fake-beam"), """
      #!/bin/sh
      PATH=#{q(erl_bin)}:"$PATH"; export PATH
      exec #{q(elixir)} --no-halt -e 'File.write!(System.get_env("UP"), System.pid())'
      """)

      {_, wrapper, signal} =
        spawn_start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}])

      beam = String.trim(File.read!(Path.join(dir, "up")))
      assert beam != "#{wrapper}"

      {[], out, status} = signal.("TERM")
      assert status == 0, out
      assert out =~ "SIGTERM received - shutting down"
      refute alive?(beam)
      refute File.exists?(Path.join(data, "erl_crash.dump"))
    end
  end

  test "release help gives the local start and status commands without running a VM", %{
    tmp_dir: dir
  } do
    hubd = Path.join(release(dir, "a", "0.1.0", 0), "bin/hubd")

    for flag <- ~w(--help -h) do
      assert {[], help, 0} = start(dir, hubd, [], [flag])
      assert help =~ "hubd start              Start the local hub in this terminal."
      refute help =~ "HUB_ONLY"
      assert help =~ "hubd status"
    end
  end

  test "stop, restart and status with help or extra arguments leave the running system alone", %{
    tmp_dir: dir
  } do
    root = release(dir, "a", "0.1.0", 0)
    hubd = Path.join(root, "bin/hubd")
    write_exec(Path.join(root, "bin/hubctl"), @fake_beam)
    cookie = Path.join(root, "releases/COOKIE")
    File.rm!(cookie)

    for command <- ~w(stop restart status), distribution <- ~w(none sname) do
      env = [{"RELEASE_DISTRIBUTION", distribution}, {"RELEASE_COOKIE", nil}]

      for flag <- ~w(--help -h) do
        assert {[], help, 0} = start(dir, hubd, env, [command, flag])
        assert help =~ "Usage: hubd #{command}"
      end

      for extra <- [["--dry-run"], ["another-hub"], ["--help", "another-hub"]] do
        assert {[], message, 64} = start(dir, hubd, env, [command | extra])
        assert message =~ "hubd #{command} --help"
      end
    end

    refute File.exists?(cookie)
  end

  describe "arguments after a start command" do
    test "--help and -h print what start reads and exit 0; no BEAM starts, not even through the stable root",
         %{tmp_dir: dir, current: current} do
      a = release(dir, "a", "0.1.0", 0)
      point(current, a)

      for command <- ~w(start start_iex daemon daemon_iex), flag <- ~w(--help -h) do
        for hubd <- [Path.join(a, "bin/hubd"), Path.join(current, "bin/hubd")] do
          {lines, out, status} =
            start(dir, hubd, [{"HUB_STABLE_ROOT", current}], [command, flag])

          assert {lines, status} == {[], 0}, out
          assert out =~ "Usage: hubd #{command}\n"
          assert out =~ "takes no arguments"
          assert out =~ "HUB_HOME"
        end
      end
    end

    test "any other argument is refused with one line and a non-zero exit, before a BEAM starts",
         %{tmp_dir: dir, current: current} do
      a = release(dir, "a", "0.1.0", 0)
      point(current, a)

      for command <- ~w(start start_iex daemon daemon_iex),
          extra <- [["--foreground"], ["x", "y"]] do
        {lines, out, status} =
          start(dir, Path.join(current, "bin/hubd"), [{"HUB_STABLE_ROOT", current}], [
            command | extra
          ])

        assert lines == []
        assert status == 64

        assert out ==
                 "hubd: #{command} takes no arguments (got: #{hd(extra)}); " <>
                   "`hubd #{command} --help` says what it reads\n"
      end

      # other commands keep their arguments
      assert {["beam a vsn=0.1.0 restartable= handover= child="], "", 0} =
               start(dir, Path.join(a, "bin/hubd"), [], ["eval", "1 + 1"])
    end
  end
end
