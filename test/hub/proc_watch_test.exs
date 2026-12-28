defmodule Hub.ProcWatchTest do
  # Hub.Proc.watched/5: a turn whose caller (an Oban job) dies while the hub runs. Real child
  # processes; TMPDIR is pointed at this test's directory, so the module is not async.
  use ExUnit.Case, async: false

  import Hub.Test.Helpers,
    only: [await_child: 1, child_wait_ms: 0, eventually: 1, eventually: 2]

  alias Hub.Test.ProcHelpers
  alias Hub.Proc

  # Sleeps in the background, records both pids, ignores SIGPIPE: closing its stdout alone
  # does not stop it. With "noterm" both also ignore SIGTERM (inherited by the sleep).
  @hang """
  #!/bin/sh
  trap '' PIPE
  if [ "$2" = noterm ]; then trap '' TERM; fi
  cat > /dev/null
  sleep 60 &
  echo "$$ $!" > "$1"
  echo started
  wait
  echo "still here"
  wait
  """

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "proc-watch-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    old = System.get_env("TMPDIR")
    System.put_env("TMPDIR", dir)

    script = Path.join(dir, "hang.sh")
    File.write!(script, @hang)
    File.chmod!(script, 0o755)

    pids = Path.join(dir, "pids")

    on_exit(fn ->
      if old, do: System.put_env("TMPDIR", old), else: System.delete_env("TMPDIR")
      # a failed test's children must not outlive it: the group its own script recorded. A
      # group id is not reused while a member lives; an empty group gets ESRCH.
      with {:ok, text} <- File.read(pids), [leader | _] <- String.split(text) do
        System.cmd("/bin/kill", ["-KILL", "--", "-" <> leader], stderr_to_stdout: true)
      end

      File.rm_rf!(dir)
    end)

    %{dir: dir, script: script, pids: pids, err: Path.join(dir, "turn.err")}
  end

  defp opts(ctx), do: [cd: ctx.dir, stderr_path: ctx.err]
  defp stdin_files(ctx), do: Path.wildcard(Path.join(ctx.dir, "hub-stdin-*"))

  # Up to 10 s: under the full suite a shell can take seconds to start.
  defp started_pids(ctx) do
    pids =
      eventually(
        fn ->
          with {:ok, text} <- File.read(ctx.pids),
               [_, _] = pids <- String.split(text),
               do: pids,
               else: (_ -> nil)
        end,
        500
      )

    Enum.map(pids, &String.to_integer/1)
  end

  # a "job": runs the watched turn and reports its os_pid, like Hub.ThreadTurn's runtimes.
  # `started: true` starts the timeout only once the script is up: a short timeout counted
  # from the spawn could end the group before it wrote its pids (a slow start under load).
  defp start_job(ctx, timeout_ms, args \\ [], started \\ false) do
    test = self()

    spawn(fn ->
      result =
        Proc.watched(ctx.script, [ctx.pids | args], opts(ctx), "the prompt", fn port, pid ->
          send(test, {:os_pid, pid})
          if started, do: started_pids(ctx)
          Proc.collect(port, pid, timeout_ms)
        end)

      send(test, {:result, result})
    end)
  end

  # the watchers `Proc.watched/5` started for this job
  defp watchers(job) do
    for pid <- Task.Supervisor.children(Hub.TaskSup),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        job in Keyword.get(dictionary, :"$callers", []),
        do: pid
  end

  # ps, not kill -0: a killed child that is not reaped yet counts as gone
  defp gone?(pids), do: Enum.all?(pids, &(not ProcHelpers.alive?(&1)))
  defp running?(pids), do: Enum.all?(pids, &ProcHelpers.alive?/1)

  test "the group and both temp files go when the job process is killed", ctx do
    job = start_job(ctx, 60_000)
    assert_receive {:os_pid, leader}, 5_000
    [^leader, sleeper] = pids = started_pids(ctx)
    assert running?(pids)
    assert [_stdin] = stdin_files(ctx)
    assert File.exists?(ctx.err)

    Process.exit(job, :kill)

    # bound: TERM to the group, which ends sh and sleep at once (test grace 100 ms)
    eventually(fn -> gone?([leader, sleeper]) end)
    eventually(fn -> stdin_files(ctx) == [] and not File.exists?(ctx.err) end)
  end

  test "a group that ignores TERM is KILLed after the grace, as at the timeout", ctx do
    job = start_job(ctx, 60_000, ["noterm"])
    assert_receive {:os_pid, _}, 5_000
    pids = started_pids(ctx)

    Process.exit(job, :kill)

    eventually(fn -> gone?(pids) end)
    eventually(fn -> stdin_files(ctx) == [] and not File.exists?(ctx.err) end)
  end

  # The hub stopping: the host stops Oban (and the job) first, then Hub.TaskSup, which stops
  # the watcher. A watcher stopped while its turn still runs ends the turn.
  test "the watcher runs under Hub.TaskSup and ends the group when that stops it", ctx do
    job = start_job(ctx, 60_000)
    assert_receive {:os_pid, _}, 5_000
    pids = started_pids(ctx)

    [watcher] = watchers(job)
    Process.exit(watcher, :shutdown)

    eventually(fn -> gone?(pids) end)
    eventually(fn -> stdin_files(ctx) == [] and not File.exists?(ctx.err) end)
    Process.exit(job, :kill)
  end

  test "an Oban-style :shutdown of the job ends the group too", ctx do
    job = start_job(ctx, 60_000)
    assert_receive {:os_pid, _}, 5_000
    pids = started_pids(ctx)

    Process.exit(job, :shutdown)

    eventually(fn -> gone?(pids) end)
    eventually(fn -> stdin_files(ctx) == [] and not File.exists?(ctx.err) end)
  end

  # a turn prints its result last: the cap keeps the start and the end, and drops the middle
  test "collect/4: 20 MB then a result line keeps the first line and the result, capped", ctx do
    script = Path.join(ctx.dir, "big.sh")

    File.write!(script, """
    #!/bin/sh
    cat > /dev/null
    echo '{"type":"system","first":true}'
    awk 'BEGIN { s = sprintf("%999s", ""); for (i = 0; i < 20000; i++) print s }'
    echo '{"type":"result","result":"done"}'
    """)

    File.chmod!(script, 0o755)
    cap = 4 * 1_048_576

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:exit, 0, out} =
                 Proc.watched(script, [], opts(ctx), "p", &Proc.collect(&1, &2, 30_000, cap))

        assert byte_size(out) <= cap + 8
        assert String.valid?(out)
        assert out =~ ~r/\A\{"type":"system","first":true\}\n/
        assert String.ends_with?(out, "\n{\"type\":\"result\",\"result\":\"done\"}\n")
        assert out =~ "\n\n"
      end)

    assert log =~ ~r/a turn's output was cut: \d+ bytes in the middle dropped/

    # under the cap: as collect/3 gives it
    small = Path.join(ctx.dir, "small.sh")
    File.write!(small, "#!/bin/sh\ncat\n")
    File.chmod!(small, 0o755)

    assert {:exit, 0, "the prompt"} =
             Proc.watched(small, [], opts(ctx), "the prompt", &Proc.collect(&1, &2, 5_000, cap))
  end

  test "the normal path: output and status as collect/3 gives them, files removed on return",
       ctx do
    script = Path.join(ctx.dir, "echo.sh")
    File.write!(script, "#!/bin/sh\ncat\necho oops >&2\nexit 3\n")
    File.chmod!(script, 0o755)
    test = self()

    assert {{:exit, 3, "the prompt"}, "oops\n"} =
             Proc.watched(script, [], opts(ctx), "the prompt", fn port, pid ->
               send(test, {:stdin, stdin_files(ctx)})
               {Proc.collect(port, pid, 5_000), File.read!(ctx.err)}
             end)

    assert_received {:stdin, [_]}
    # removed before watched/5 returns, not eventually
    assert stdin_files(ctx) == []
    refute File.exists?(ctx.err)
  end

  # Runs `start` in a process of its own; the program it starts through `Hub.Proc` ends before
  # the hub reads its process id, every time and not by luck. One helper process of this VM
  # (`erl_child_setup`) starts every port program. It is stopped first, so the process that
  # opens the port waits inside `open_port/2`. That process is suspended there, the helper goes
  # on, and the program runs to its end and its port closes. Only then does the process go on.
  defp ended_first(start) do
    test = self()

    # Never the VM: nothing could let it go on. `read` ends at the newline, and when this test's
    # process is gone: the helper always goes on.
    hold =
      ~S([ "$PPID" != "$1" ] || exit 9; kill -STOP $PPID && echo held; read line; kill -CONT $PPID)

    args = [:binary, :exit_status, args: ["-c", hold, "sh", System.pid()]]
    holder = Port.open({:spawn_executable, "/bin/sh"}, args)
    assert_receive {^holder, held}, child_wait_ms()

    assert held == {:data, "held\n"},
           "the holder said #{inspect(held)}, not \"held\"; exit status 9: this VM starts port " <>
             "programs itself, with no erl_child_setup between, and this test cannot stop it"

    job = spawn_link(fn -> send(test, {:result, start.()}) end)

    opener = await_child(fn -> Enum.find([job | watchers(job)], &opening_port?/1) end)
    :erlang.suspend_process(opener)
    # caught where it matters: before it has the port
    assert opening_port?(opener)

    Port.command(holder, "\n")
    assert_receive {^holder, {:exit_status, 0}}, child_wait_ms()

    port =
      await_child(fn ->
        {:messages, messages} = Process.info(opener, :messages)

        Enum.find_value(
          messages,
          &with({port, {:exit_status, _}} <- &1, do: port, else: (_ -> nil))
        )
      end)

    await_child(fn -> Port.info(port) == nil end)
    :erlang.resume_process(opener)

    assert_receive {:result, result}, child_wait_ms()
    result
  end

  defp opening_port?(pid),
    do: Process.info(pid, :current_function) == {:current_function, {:erlang, :open_port, 2}}

  @tag timeout: 6 * child_wait_ms()
  test "a turn that ends before its process id is read: status, output and stderr as ever",
       ctx do
    script = Path.join(ctx.dir, "echo.sh")
    File.write!(script, "#!/bin/sh\ncat\necho oops >&2\nexit 3\n")
    File.chmod!(script, 0o755)

    watched = fn ->
      Proc.watched(script, [], opts(ctx), "the prompt", fn port, pid ->
        {pid, Proc.collect(port, pid, 5_000), File.read!(ctx.err)}
      end)
    end

    assert ended_first(watched) == {nil, {:exit, 3, "the prompt"}, "oops\n"}
    assert stdin_files(ctx) == []
    refute File.exists?(ctx.err)

    # without the watcher
    alone = fn ->
      with {:ok, port, pid} <- Proc.spawn(script, [], opts(ctx)),
           do: {pid, Proc.collect(port, pid, 5_000), File.read!(ctx.err)}
    end

    assert ended_first(alone) == {nil, {:exit, 3, ""}, "oops\n"}
  end

  @tag timeout: 3 * child_wait_ms()
  test "kill_group/3 without a process id signals nothing and gives the output back" do
    test = self()

    killer =
      spawn_link(fn ->
        receive do: (:go -> :ok)

        port =
          Port.open({:spawn_executable, "/bin/echo"}, [:binary, :exit_status, args: ["late"]])

        # ended, with its messages here: the wait for it is not the kill's short grace
        await_child(fn -> Port.info(port) == nil end)
        send(test, {:left, IO.iodata_to_binary(Proc.kill_group(port, nil, ["early "]))})
      end)

    1 = :erlang.trace(killer, true, [:call])
    1 = :erlang.trace_pattern({System, :cmd, 3}, true, [])
    on_exit(fn -> :erlang.trace_pattern({System, :cmd, 3}, false, []) end)
    send(killer, :go)

    assert_receive {:left, "early late\n"}, child_wait_ms()
    # every trace message of the killer has arrived before this one
    delivered = :erlang.trace_delivered(killer)
    assert_receive {:trace_delivered, ^killer, ^delivered}, child_wait_ms()
    refute_received {:trace, ^killer, :call, _}
  end

  # No signal once the exit is reported: the leader is reaped and its pid could be reused.
  # As with collect/3 alone, a member the turn left running in its group is not touched.
  test "the normal path signals nothing after the exit, even with a member left running",
       ctx do
    script = Path.join(ctx.dir, "leave.sh")

    File.write!(script, """
    #!/bin/sh
    sleep 60 > /dev/null 2>&1 &
    echo "$$ $!" > "$1"
    """)

    File.chmod!(script, 0o755)

    assert {:exit, 0, ""} =
             Proc.watched(script, [ctx.pids], opts(ctx), "x", &Proc.collect(&1, &2, 5_000))

    [_leader, left] = started_pids(ctx)
    # watched/5 returned after the watcher ended, so any signal it sent has been sent
    # (on_exit KILLs the group)
    assert running?([left])
  end

  test "the timeout path: the caller's kill_group/3 ends the group, files removed", ctx do
    start_job(ctx, 1_000, [], true)
    assert_receive {:os_pid, _}, 5_000
    pids = started_pids(ctx)

    assert_receive {:result, {:timeout, out}}, 15_000
    assert out =~ "started"
    # the background sleep is reaped by init, not by the BEAM
    eventually(fn -> gone?(pids) end)
    assert stdin_files(ctx) == []
    refute File.exists?(ctx.err)
  end

  test "a callback that raises still ends the group and removes the files", ctx do
    test = self()

    assert_raise RuntimeError, "boom", fn ->
      Proc.watched(ctx.script, [ctx.pids], opts(ctx), "x", fn _port, pid ->
        send(test, {:os_pid, pid})
        _ = started_pids(ctx)
        raise "boom"
      end)
    end

    assert_received {:os_pid, _}
    pids = started_pids(ctx)
    eventually(fn -> gone?(pids) end)
    assert stdin_files(ctx) == []
    refute File.exists?(ctx.err)
  end

  test "a turn that cannot start returns the error and leaves no files", ctx do
    assert {:error, "runtime executable not found: " <> _} =
             Proc.watched(Path.join(ctx.dir, "missing"), [], opts(ctx), "x", fn _, _ ->
               flunk("started")
             end)

    assert stdin_files(ctx) == []
    refute File.exists?(ctx.err)
  end

  # A caller may use with_stdin/2, spawn/3 and collect/3 directly. Whether their
  # process is stopped when the job dies is an open decision, so that path is unchanged: its
  # group outlives a killed owner, and its stdin file stays.
  test "spawn/3 and collect/3 alone are unchanged: a killed owner leaves the group running",
       ctx do
    test = self()

    owner =
      spawn(fn ->
        Proc.with_stdin("x", fn stdin ->
          {:ok, port, pid} =
            Proc.spawn(ctx.script, [ctx.pids], Keyword.put(opts(ctx), :stdin_path, stdin))

          send(test, {:os_pid, pid})
          Proc.collect(port, pid, 60_000)
        end)
      end)

    assert_receive {:os_pid, leader}, 5_000
    pids = started_pids(ctx)
    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}

    # the watched path ends the group within 2 × the 100 ms test grace; 500 ms is ample
    Process.sleep(500)
    assert running?(pids)
    assert [_] = stdin_files(ctx)

    System.cmd("/bin/kill", ["-KILL", "--", "-#{leader}"], stderr_to_stdout: true)
    eventually(fn -> gone?(pids) end)
  end

  test "read_head: only the start of a file a turn wrote, and empty when there is none" do
    path =
      Path.join(
        System.tmp_dir!(),
        "hub-head-#{System.pid()}-#{System.unique_integer([:positive])}.err"
      )

    File.write!(path, String.duplicate("e", 5_000))
    on_exit(fn -> File.rm(path) end)

    assert byte_size(Hub.Proc.read_head(path, 1_024)) == 1_024
    assert Hub.Proc.read_head(path) == String.duplicate("e", 5_000)
    assert Hub.Proc.read_head(path <> ".none") == ""
  end

  @tag timeout: 2 * child_wait_ms()
  test "read_head: a link or a FIFO in the file's place is not read" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "hub-head-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    other = Path.join(dir, "other")
    File.write!(other, "another file's text")
    File.ln_s!(other, Path.join(dir, "link.err"))
    {_, 0} = System.cmd("/usr/bin/mkfifo", [Path.join(dir, "fifo.err")])

    assert Hub.Proc.read_head(Path.join(dir, "link.err")) == ""
    # an open of a FIFO waits for a writer: the task would never end, however long the wait
    task = Task.async(fn -> Hub.Proc.read_head(Path.join(dir, "fifo.err")) end)
    assert Task.yield(task, child_wait_ms()) == {:ok, ""}
  end
end
