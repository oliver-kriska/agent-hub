defmodule Hub.Proc do
  @moduledoc """
  Spawns an agent turn as an OS process whose port is owned by the calling Erlang process
  (`spawn/3`) or by a watcher that relays its output to the caller (`watched/5`), collects its
  stdout, and enforces a hard timeout by killing the whole process group.

  ## How the kill works, and its limits

  `priv/bin/pgrun` makes the child a process-group leader (`setpgrp`), so on timeout the hub
  sends `SIGTERM` to `-pid` (the whole group), waits 3s, then `SIGKILL`s the group.
  Closing an Erlang Port alone would not kill anything.

  Limits (deliberately documented, not solved in iteration 1):
    * a grandchild that calls `setsid`/`setpgrp` itself leaves the group and survives;
    * if the process that owns the port dies, the port closes without a signal and the child
      keeps running until it finishes or writes to its closed stdout; its temp files stay.
      `watched/5` (Amp turns) ends the group in that case; `spawn/3` does not;
    * if the BEAM itself dies (SIGKILL, power loss) nothing kills the group; the child keeps
      running until it finishes or hits a broken stdout pipe;
    * `alive?/1` is `kill -0`, so a recycled pid after a long downtime can read as alive.
  """

  require Logger

  @term_grace_ms 3_000
  @kill_grace_ms 2_000

  @doc """
  Spawn `exe args` in `cd`. Returns `{:ok, port, os_pid}` or `{:error, reason}`.
  Stdin is `/dev/null` unless `:stdin_path` names a file owned by the caller.

  `os_pid` is nil when the program had ended before its id was read (a usage error on a busy
  machine). Its output and exit status are then in the caller's mailbox: `collect/3` returns
  them as for any other turn, and `kill_group/3` signals nothing.
  """
  def spawn(exe, args, opts) do
    cd = Keyword.fetch!(opts, :cd)
    stderr_path = Keyword.fetch!(opts, :stderr_path)
    stdin_path = Keyword.get(opts, :stdin_path)
    wrapper = Application.app_dir(:hub, "priv/bin/pgrun")

    with :ok <- wrapper_present(wrapper),
         true <-
           File.regular?(Hub.AgentProc.system_tool("kill")) ||
             {:error, "agent turns need kill in /bin or /usr/bin"},
         :ok <- reject_nul([exe, cd, stderr_path, wrapper | args] ++ List.wrap(stdin_path)),
         {:ok, exe_path} <- find(exe),
         :ok <- reject_nul([exe_path]),
         true <- File.dir?(cd) || {:error, "agent repo_path does not exist: #{cd}"} do
      File.mkdir_p!(Path.dirname(stderr_path))
      stdin_args = if stdin_path, do: ["--stdin", Path.expand(stdin_path)], else: []

      open_port(wrapper, cd, [stderr_path] ++ stdin_args ++ [exe_path | args])
    end
  end

  # An upgrade can delete the release a running hub was started from (`brew upgrade` removes
  # the old keg): the hub itself keeps running, every module loaded at boot, but it can no
  # longer start a child through its own files. Say so instead of `:enoent`.
  @doc false
  def wrapper_present(wrapper) do
    if File.regular?(wrapper),
      do: :ok,
      else:
        {:error,
         "this hub's release is gone (no #{wrapper}), most likely replaced by an upgrade: " <>
           "restart the hub to run the new one"}
  end

  # HUB_HEADLESS_TURN=1: every turn the hub runs is headless. The hub client and the
  # Amp plugin read it: no name of its own from the folder, no inbox turned on by itself (that
  # would attach a second name for every turn and could feed its own events back).
  defp open_port(wrapper, cd, args) do
    port =
      Port.open({:spawn_executable, wrapper}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        cd: cd,
        args: args,
        env: [{~c"HUB_HEADLESS_TURN", ~c"1"} | Hub.ChildEnv.port_env()]
      ])

    # nil: the program has ended and the port is closed. A port sends its output and the exit
    # status before it closes, so nothing of the turn is lost.
    os_pid = with {:os_pid, os_pid} <- Port.info(port, :os_pid), do: os_pid
    {:ok, port, os_pid}
  rescue
    error in [ErlangError, ArgumentError] ->
      {:error, "could not open runtime port: #{Exception.message(error)}"}
  end

  @doc """
  Run a callback with a temporary stdin file containing exactly `input`.
  The file is exclusively created, chmodded to 0600 before any input is written,
  and removed when the callback returns or raises. Input containing NUL is rejected.
  """
  def with_stdin(input, fun) when is_binary(input) and is_function(fun, 1) do
    with :ok <- reject_nul([input]) do
      path = Path.join(System.tmp_dir!(), "hub-stdin-#{System.pid()}-#{Ecto.UUID.generate()}")

      case File.open(path, [:write, :binary, :exclusive]) do
        {:ok, file} ->
          try do
            with :ok <- File.chmod(path, 0o600),
                 :ok <- IO.binwrite(file, input),
                 :ok <- File.close(file) do
              fun.(path)
            else
              {:error, reason} -> {:error, "could not prepare stdin file: #{inspect(reason)}"}
            end
          after
            File.close(file)
            File.rm(path)
          end

        {:error, reason} ->
          {:error, "could not create stdin file: #{inspect(reason)}"}
      end
    end
  end

  @doc """
  `with_stdin/2` and `spawn/3` for a caller that can be killed while the turn runs (an Oban
  job), then `fun.(port, os_pid)` in the caller, which collects as usual (`collect/3`); `os_pid`
  can be nil, as `spawn/3` says.

  A watcher process creates the stdin file, opens the port and relays every port message to
  the caller unchanged. It runs under `Hub.TaskSup`, is not linked to the caller, and monitors
  it. When the caller is done with the turn (`fun` returned or raised), when it dies, or when
  the supervisor stops the watcher, a group whose port is still open and has not reported its
  exit is ended by `kill_group/3`, the timeout's rule. Then the stdin file and `:stderr_path`
  are removed.

  No signal on a guess: the group is signalled only before its exit has reached the BEAM.
  The leader is reaped just before that report, so for that moment its pid is free, while a
  group with members left keeps its id; the timeout's own kill has the same gap.

  Returns `fun`'s result, or `{:error, reason}` if the turn did not start.
  """
  def watched(exe, args, opts, input, fun) when is_binary(input) and is_function(fun, 2) do
    caller = self()
    ref = make_ref()
    {watcher, mon} = start_watcher(fn -> watch(caller, ref, exe, args, opts, input) end)

    receive do
      {^ref, {:ok, port, os_pid}} ->
        try do
          fun.(port, os_pid)
        after
          send(watcher, {ref, :done})
          await_down(mon)
        end

      {^ref, {:error, _} = error} ->
        await_down(mon)
        error

      # raised by spawn/3 in the watcher: raised here, as an unwatched spawn would
      {^ref, {:raise, exception, stacktrace}} ->
        await_down(mon)
        reraise exception, stacktrace

      # the reason is not shown: it can carry the turn's input (the crash is logged)
      {:DOWN, ^mon, :process, _, _} ->
        {:error, "the process watcher stopped before the turn started"}
    end
  end

  # Hub.TaskSup outlives the job: the host stops Oban (and its jobs) before the hub tree, and
  # the shutdown time covers one kill_group/3. A bare process when the hub tree is not running.
  defp start_watcher(fun) do
    with sup when is_pid(sup) <- Process.whereis(Hub.TaskSup),
         {:ok, pid} <- Task.Supervisor.start_child(sup, fun, shutdown: grace_ms() + 5_000) do
      {pid, Process.monitor(pid)}
    else
      _ -> spawn_monitor(fun)
    end
  end

  # Bounded: the watcher's longest path is one kill_group/3.
  defp await_down(mon) do
    receive do
      {:DOWN, ^mon, :process, _, _} -> :ok
    after
      grace_ms() + 5_000 -> Process.demonitor(mon, [:flush])
    end
  end

  defp watch(caller, ref, exe, args, opts, input) do
    # a stop from the supervisor (or the port's own exit) arrives as a message: see relay/2
    Process.flag(:trap_exit, true)
    stderr_path = Keyword.fetch!(opts, :stderr_path)
    w = %{caller: caller, ref: ref, mon: Process.monitor(caller)}

    try do
      case with_stdin(input, &start(&1, w, {exe, args, opts})) do
        :done -> :ok
        {:error, _} = error -> send(caller, {ref, error})
      end
    after
      File.rm(stderr_path)
    end
  end

  defp start(stdin, w, {exe, args, opts}) do
    reply =
      try do
        __MODULE__.spawn(exe, args, Keyword.put(opts, :stdin_path, stdin))
      rescue
        exception -> {:raise, exception, __STACKTRACE__}
      end

    send(w.caller, {w.ref, reply})

    case reply do
      {:ok, port, os_pid} -> relay(Map.merge(w, %{port: port, os_pid: os_pid}), false)
      _ -> :done
    end
  end

  defp relay(%{port: port, ref: ref, mon: mon} = w, exited?) do
    receive do
      {^port, {:exit_status, _}} = msg ->
        send(w.caller, msg)
        relay(w, true)

      {^port, _} = msg ->
        send(w.caller, msg)
        relay(w, exited?)

      # the port's link: its exit is reported above, or the caller closed it
      {:EXIT, ^port, _} ->
        relay(w, exited?)

      {^ref, :done} ->
        finish(w, exited?)

      {:DOWN, ^mon, :process, _, _} ->
        finish(w, exited?)

      # the supervisor stops the watcher: the hub is stopping (Oban, and the job, already did)
      {:EXIT, _, _} ->
        finish(w, exited?)
    end
  end

  # A closed port means the caller already ran kill_group/3 (its timeout): never signal again.
  defp finish(%{port: port, os_pid: os_pid}, exited?) do
    exited? =
      exited? or
        receive do
          {^port, {:exit_status, _}} -> true
        after
          0 -> false
        end

    if not exited? and Port.info(port) != nil, do: kill_group(port, os_pid)
    :done
  end

  defp grace_ms do
    grace = Application.get_env(:hub, :process_kill_grace, [])
    Keyword.get(grace, :term_ms, @term_grace_ms) + Keyword.get(grace, :kill_ms, @kill_grace_ms)
  end

  defp reject_nul(values) do
    if Enum.any?(values, &(:binary.match(&1, <<0>>) != :nomatch)),
      do: {:error, "NUL bytes are not allowed in runtime input, executable, arguments or paths"},
      else: :ok
  end

  @doc """
  The program `exe` as a turn starts it, by its full path or by a name from this hub's PATH: a
  file that can be run. A folder, a file that is not executable and a path from some other
  folder are not found: a turn starts in its endpoint's folder, and could only fail there.
  """
  def find(exe) do
    # an empty or `.` entry of PATH gives a path from the hub's own folder
    case System.find_executable(exe) do
      "/" <> _ = path -> {:ok, path}
      _ -> {:error, "runtime executable not found: #{exe}"}
    end
  end

  @doc """
  The first `max` bytes of a file a turn wrote (its stderr), "" when there is none: a turn
  can write without end, and only its start is read. Only a regular file is read, not a link
  in its own place (the folders above it are the system's temp folder): the turn's own processes could put a FIFO there (an open that waits for a
  writer, holding the job) or a link to another file (its text then in the call's events).
  """
  def read_head(path, max \\ 1_048_576) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        case IO.binread(file, max) do
          # a cut can split a character: what is shown and kept stays valid text
          data when is_binary(data) -> String.replace_invalid(data)
          _ -> ""
        end
      after
        File.close(file)
      end
    else
      _ -> ""
    end
  end

  @doc """
  Collect stdout until exit or until `timeout_ms` elapses.
  Returns `{:exit, status, stdout}` or `{:timeout, stdout}` (process group killed).
  """
  def collect(port, os_pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    loop(port, os_pid, deadline, [])
  end

  defp loop(port, os_pid, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} -> loop(port, os_pid, deadline, [acc, data])
      {^port, {:exit_status, status}} -> {:exit, status, IO.iodata_to_binary(acc)}
    after
      remaining ->
        acc = kill_group(port, os_pid, acc)
        {:timeout, IO.iodata_to_binary(acc)}
    end
  end

  @doc "What a turn's stdout may hold in memory (`collect/4`): 16 MiB."
  def turn_output_max, do: 16 * 1024 * 1024

  @doc """
  `collect/3` returning at most `max` bytes (two more for the gap, and a few for a character
  a cut split), and holding at most about
  twice that while it runs: the first part and the last part of the
  output, cut at a line, with one empty line between them once the middle was dropped. A turn
  prints its result last (Amp's stream-json, Codex's jsonl), so the answer is kept while the
  tool output in between is not. A warning names the bytes dropped.
  """
  def collect(port, os_pid, timeout_ms, max) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    head = min(1_048_576, div(max, 4))

    capped(port, os_pid, deadline, %{
      head: [],
      hn: 0,
      hmax: head,
      tail: [],
      tn: 0,
      tmax: max - head,
      cut: 0
    })
  end

  defp capped(port, os_pid, deadline, st) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} -> capped(port, os_pid, deadline, keep(st, data))
      {^port, {:exit_status, status}} -> {:exit, status, kept(st)}
    after
      remaining -> {:timeout, kept(keep(st, kill_group(port, os_pid, [])))}
    end
  end

  defp keep(st, ""), do: st
  defp keep(st, []), do: st

  defp keep(%{hn: hn, hmax: hmax} = st, data) when hn < hmax do
    data = IO.iodata_to_binary(data)
    take = min(byte_size(data), hmax - hn)
    st = %{st | head: [st.head, binary_part(data, 0, take)], hn: hn + take}
    keep(st, binary_part(data, take, byte_size(data) - take))
  end

  defp keep(st, data) do
    st = %{st | tail: [st.tail, data], tn: st.tn + IO.iodata_length(data)}
    if st.tn > 2 * st.tmax, do: trim(st), else: st
  end

  # the last `tmax` bytes, from the start of a line
  defp trim(st) do
    tail = IO.iodata_to_binary(st.tail)
    from = st.tn - st.tmax

    # a line ending in the very last byte would leave nothing: then the plain byte cut
    from =
      case :binary.match(tail, "\n", scope: {from, st.tmax}) do
        {at, 1} when at + 1 < st.tn -> at + 1
        _ -> from
      end

    # a copy, so the whole tail before the trim is not kept alive by the part kept
    tail = :binary.copy(binary_part(tail, from, st.tn - from))
    %{st | tail: tail, tn: st.tn - from, cut: st.cut + from}
  end

  # trimmed at twice its share while it runs (each trim copies the tail), to its share at the end
  defp kept(%{tn: tn, tmax: tmax} = st) when tn > tmax, do: kept(trim(st))
  defp kept(%{cut: 0} = st), do: IO.iodata_to_binary([st.head, st.tail])

  defp kept(st) do
    Logger.warning("a turn's output was cut: #{st.cut} bytes in the middle dropped")
    # the byte cuts can split a character
    String.replace_invalid(IO.iodata_to_binary([st.head, "\n\n", st.tail]))
  end

  @doc "SIGTERM the process group, then SIGKILL after a grace period. Returns collected output."
  def kill_group(port, os_pid, acc \\ []) do
    grace = Application.get_env(:hub, :process_kill_grace, [])
    signal_group(os_pid, "TERM")

    acc =
      case await_exit(port, acc, Keyword.get(grace, :term_ms, @term_grace_ms)) do
        {:exited, acc} ->
          acc

        {:running, acc} ->
          signal_group(os_pid, "KILL")
          {_, acc} = await_exit(port, acc, Keyword.get(grace, :kill_ms, @kill_grace_ms))
          acc
      end

    # The leader may exit on TERM while group members ignore it: always finish with KILL
    # (harmless ESRCH on an empty group).
    signal_group(os_pid, "KILL")
    safe_close(port)
    acc
  end

  defp await_exit(port, acc, ms) do
    receive do
      {^port, {:data, data}} -> await_exit(port, [acc, data], ms)
      {^port, {:exit_status, _}} -> {:exited, acc}
    after
      ms -> {:running, acc}
    end
  end

  # the program ended before its id was read (`spawn/3`): no group to name, so no signal
  defp signal_group(nil, _sig), do: :ok

  defp signal_group(os_pid, sig) do
    System.cmd(Hub.AgentProc.system_tool("kill"), ["-#{sig}", "--", "-#{os_pid}"],
      stderr_to_stdout: true
    )
  end

  defp safe_close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  @doc "Is a process with this pid alive? (`kill -0`; see moduledoc for pid-reuse caveat)."
  def alive?(nil), do: false

  def alive?(os_pid) when is_integer(os_pid) do
    {_, code} =
      System.cmd(Hub.AgentProc.system_tool("kill"), ["-0", Integer.to_string(os_pid)],
        stderr_to_stdout: true
      )

    code == 0
  rescue
    # Missing kill is not proof that a turn ended.
    ErlangError -> true
  end
end
