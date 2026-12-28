defmodule Hub.AgentProc do
  @moduledoc """
  The agent process a hub name chosen from its folder belongs to, as the client names it:
  `PID@START`, START being `ps -o lstart=` in the C locale and UTC (the client's own time zone
  could differ from the hub's, and lstart prints local time). A pid can be reused; the pair
  cannot, so a key whose process has ended never matches a new process.

  One process that runs several sessions, each its own agent (the Amp desktop app's runner and
  its threads, an Antigravity `agy` and its conversations), keys each by its thread as well:
  `PID@START#THREAD`. The process's life is the part before `#`.
  """

  # An Amp thread id, OpenCode session id or Antigravity conversation UUID. To keep
  # the key within the 80 bytes `Hub.Tools` takes, a pid of 10
  # digits, the start's 24 characters and the two separators leave 44
  @thread ~r/\A(?:T-[A-Za-z0-9-]{1,40}|ses_[A-Za-z0-9]{1,40}|[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})\z/

  @doc """
  The key for a client's `agent` (pid and start, and its `thread` if it has one), or nil when
  either is missing or the thread is malformed.
  """
  def key(%{"pid" => pid, "started" => started} = agent)
      when is_integer(pid) and pid > 1 and is_binary(started) and started != "" do
    # a start with the key's separators in it would read as another process or a thread
    if String.contains?(started, ["@", "#"]), do: nil, else: key(pid, started, agent["thread"])
  end

  def key(_), do: nil

  defp key(pid, started, thread) do
    case thread do
      nil ->
        "#{pid}@#{started}"

      thread when is_binary(thread) ->
        if Regex.match?(@thread, thread), do: "#{pid}@#{started}##{thread}"

      _ ->
        nil
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc """
  When the process of `key` started, as a UTC `DateTime` (its START: `ps -o lstart=` in the C
  locale and UTC, such as `Tue Nov 24 20:58:03 2026`), or nil when the key has none that reads.
  """
  def started(key) when is_binary(key) do
    with [_pid, start] <-
           key |> String.split("#", parts: 2) |> hd() |> String.split("@", parts: 2),
         [_day, month, day, time, year] <- String.split(start),
         month when is_integer(month) <- Enum.find_index(@months, &(&1 == month)),
         {day, ""} <- Integer.parse(day),
         {year, ""} <- Integer.parse(year),
         {:ok, time} <- Time.from_iso8601(time),
         {:ok, date} <- Date.new(year, month + 1, day),
         {:ok, at} <- DateTime.new(date, time, "Etc/UTC") do
      at
    else
      _ -> nil
    end
  end

  def started(_key), do: nil

  @doc "The thread a key names (`PID@START#THREAD`), or nil."
  def thread(key) when is_binary(key) do
    case String.split(key, "#", parts: 2) do
      [_, thread] -> thread
      _ -> nil
    end
  end

  def thread(_), do: nil

  @doc "A PID and UTC start second for restart checks. Never persist an arbitrary client string."
  def identity(key) when is_binary(key) do
    with [pid, start] <- key |> String.split("#", parts: 2) |> hd() |> String.split("@", parts: 2),
         {pid, ""} when pid > 1 and pid <= 2_147_483_647 <- Integer.parse(pid),
         %DateTime{} = at <- started(key),
         true <-
           Enum.join(String.split(start), " ") == Calendar.strftime(at, "%a %b %-d %H:%M:%S %Y") do
      [pid, DateTime.to_unix(at)]
    else
      _ -> nil
    end
  end

  def identity(_), do: nil

  @doc "One bounded snapshot for the restart check. A failed or incomplete read proves nothing."
  def snapshot(result \\ list("pid=,lstart=")) do
    with {:ok, out} <- result,
         rows = String.split(out, "\n", trim: true),
         true <- Enum.any?(rows) do
      snapshot =
        Enum.reduce_while(rows, %{}, fn row, acc ->
          with [pid, start] <- String.split(String.trim(row), ~r/\s+/, parts: 2),
               {pid, ""} when pid >= 0 and not is_map_key(acc, pid) <- Integer.parse(pid),
               %DateTime{} = at <- started("#{pid}@#{start}") do
            {:cont, Map.put(acc, pid, DateTime.to_unix(at))}
          else
            _ -> {:halt, :error}
          end
        end)

      if is_map(snapshot) and Map.has_key?(snapshot, String.to_integer(System.pid())),
        do: snapshot,
        else: :error
    else
      _ -> :error
    end
  end

  @doc """
  Whether the process `key` names still runs. A key that cannot be checked (no `ps`) counts
  as running: a name is then left alone rather than given away.
  """
  def alive?(nil), do: false

  def alive?(key) when is_binary(key) do
    [process | _] = String.split(key, "#", parts: 2)

    with [pid, started] <- String.split(process, "@", parts: 2),
         {pid, ""} <- Integer.parse(pid) do
      case started_at(pid) do
        {:ok, now} -> now == started
        :gone -> false
        :unknown -> true
      end
    else
      _ -> false
    end
  end

  @doc "`ps -o lstart=` of `pid` in the C locale, UTC: `{:ok, start}`, `:gone` or `:unknown`."
  def started_at(pid) when is_integer(pid) do
    case System.cmd(ps(), ["-o", "lstart=", "-p", Integer.to_string(pid)],
           env: [{"LC_ALL", "C"}, {"TZ", "UTC"}],
           stderr_to_stdout: true
         ) do
      {out, 0} ->
        case String.trim(out) do
          "" -> :gone
          start -> {:ok, start |> String.split() |> Enum.join(" ")}
        end

      {_, 1} ->
        :gone

      _ ->
        :unknown
    end
  rescue
    _ -> :unknown
  end

  @doc """
  The pid of the process at the other end of local socket `sock`, or nil when it cannot be
  read. The client cannot state it. macOS LOCAL_PEERPID gives the last process that used the
  other end (for the hook's question, the process that connected and waits for the reply);
  Linux SO_PEERCRED gives the process that connected (or, from the client side, the process
  that called listen). Neither is a handle on the process: the pid is good only while
  that process lives, so it is checked while the asker
  waits for its reply. Only an answer of exactly the size each gives counts (another option
  number on an unusual Linux architecture answers in another size).
  """
  def peer_pid(sock) do
    case :os.type() do
      {:unix, :darwin} -> peer_pid(sock, 0, 2, 4)
      {:unix, :linux} -> peer_pid(sock, 1, 17, 12)
      _ -> nil
    end
  end

  defp peer_pid(sock, level, opt, size) do
    rest = size - 4

    case :inet.getopts(sock, [{:raw, level, opt, size}]) do
      {:ok, [{:raw, ^level, ^opt, <<pid::native-signed-32, _::binary-size(^rest)>>}]}
      when pid > 1 ->
        pid

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # how far up to look for an agent
  @steps 16
  # how long the one `ps` may run before it is killed
  @ps_ms 1_000

  @doc """
  A warning and remedy if the hub process runs under an agent, otherwise nil; `:unknown` when
  `ps` gave no list of the processes in `ms`.
  """
  def session_warning(pid, ms \\ @ps_ms) do
    with true <- is_integer(pid),
         {:ok, table} <- table(ms),
         {name, agent} <- agent_in(table, pid) do
      fix = "run the hub in its own terminal"

      fix =
        if :os.type() == {:unix, :darwin},
          do:
            fix <> ", or with Homebrew use `brew services start agent-hub` to start it at login",
          else: fix

      {"the hub runs inside an agent session (#{name}, PID #{agent}) and may stop when " <>
         "that session ends or its terminal app restarts", fix}
    else
      :error -> :unknown
      _ -> nil
    end
  end

  @doc false
  # Only a known executable name counts. A runtime like node, or a shell without a
  # terminal, tells us nothing on its own. Never read arguments or the environment.
  def agent_in(table, pid), do: agent_in(table, pid, @steps)

  defp agent_in(_table, _pid, 0), do: nil

  defp agent_in(table, pid, steps) do
    with {parent, _, _} when parent > 1 and parent != pid <- table[pid],
         {_, _, name} <- table[parent] do
      if name in ~w(claude codex amp opencode agy),
        do: {name, parent},
        else: agent_in(table, parent, steps - 1)
    else
      _ -> nil
    end
  end

  @doc """
  Whether agent process `process` (`PID@START`) is above `pid` within #{@steps} steps and calls
  itself `agy`, as one `ps` of this machine shows it (the hub runs outside any agent's
  sandbox): its parent chain, its start and its command's file name from the same snapshot.
  `:error` when it cannot be told (no pid, `ps` failed); a `ps` that runs longer than
  #{@ps_ms} ms is killed.

  "Calls itself `agy`" is what `ps` shows as the command (on macOS from the path it was started
  by, on Linux its comm), which any program of the same user can choose: this checks that the
  asker runs where it says, not who wrote the program above it.
  """
  def above?(pid, process) when is_integer(pid) and is_binary(process) do
    case table() do
      {:ok, table} -> above_in?(table, pid, process)
      :error -> :error
    end
  end

  def above?(_pid, _process), do: :error

  @doc false
  # `above?/2` on a snapshot: %{pid => {ppid, start, command's file name}}
  def above_in?(table, pid, process) when is_map(table) and is_binary(process) do
    with [target, started] <- String.split(process, "@", parts: 2),
         {target, ""} <- Integer.parse(target),
         true <- up(table, pid, target, @steps),
         {_ppid, ^started, "agy"} <- Map.get(table, target) do
      true
    else
      _ -> false
    end
  end

  defp up(_table, pid, pid, _steps), do: true
  defp up(_table, _pid, _target, 0), do: false

  defp up(table, pid, target, steps) do
    case Map.get(table, pid) do
      {parent, _start, _command} when parent > 0 and parent != pid ->
        up(table, parent, target, steps - 1)

      _ ->
        false
    end
  end

  # pid, ppid, the start (five words) and the command, last because it may hold spaces
  @row ~r/\A\s*(\d+)\s+(\d+)\s+(\S+\s+\S+\s+\d+\s+\S+\s+\d+)\s+(.+?)\s*\z/

  # every process with its parent, start and command's file name, from one `ps` (`-ww`: the
  # command is never cut to a width)
  defp table(ms \\ @ps_ms) do
    case run_ps(["-ww", "-A", "-o", "pid=,ppid=,lstart=,comm="], ms) do
      {:ok, out} ->
        table =
          for line <- String.split(out, "\n", trim: true),
              [_, pid, ppid, start, command] <- [Regex.run(@row, line)],
              into: %{},
              do:
                {String.to_integer(pid),
                 {String.to_integer(ppid), start |> String.split() |> Enum.join(" "),
                  Path.basename(command)}}

        {:ok, table}

      :error ->
        :error
    end
  rescue
    _ -> :error
  end

  @doc """
  What `ps` prints in `columns` for `select` (every process), whole lines: `{:ok, text}` or
  `:error`. With `args` among the columns the text can hold a prompt or a cookie of any
  program: for reading, never for output.
  """
  def list(columns, select \\ ["-A"], ms \\ @ps_ms) do
    run_ps(["-ww" | select] ++ ["-o", columns], ms)
  rescue
    _ -> :error
  end

  # one `ps` with `args`, in the C locale and UTC, killed after `ms`
  defp run_ps(args, ms) do
    port =
      Port.open({:spawn_executable, ps()}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args,
        env: [{~c"LC_ALL", ~c"C"}, {~c"TZ", ~c"UTC"}]
      ])

    read_ps(port, System.monotonic_time(:millisecond) + ms, [])
  end

  defp read_ps(port, deadline, acc) do
    receive do
      {^port, {:data, data}} -> read_ps(port, deadline, [acc | data])
      {^port, {:exit_status, 0}} -> {:ok, IO.iodata_to_binary(acc)}
      {^port, {:exit_status, _}} -> :error
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        kill(port)
        :error
    end
  end

  # a `ps` past its time: killed, so a hung one cannot pile up
  defp kill(port) do
    step(fn ->
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      System.cmd(system_tool("kill"), ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end)

    step(fn -> Port.close(port) end)
    flush(port)
  end

  defp step(fun) do
    fun.()
  catch
    _, _ -> :ok
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  @doc false
  def ps, do: executable("ps", ["/bin/ps", "/usr/bin/ps"], System.get_env("PATH"))

  @doc false
  # A signal must never run a replacement program from the caller's PATH.
  def system_tool(name), do: executable(name, ["/bin/#{name}", "/usr/bin/#{name}"], nil)

  @doc false
  # `name` from the fixed places first, else from PATH's absolute entries only, as a regular
  # executable file (as `Hub.Build` takes git): a relative entry ("." or "node_modules/.bin")
  # would run a program placed in the folder the hub was started from. None found: the first
  # fixed place, whose run then fails.
  def executable(name, fixed, path) do
    from_path =
      (path || "")
      |> String.split(":")
      |> Enum.filter(&(Path.type(&1) == :absolute))
      |> Enum.map(&Path.join(&1, name))

    Enum.find(fixed ++ from_path, &executable?/1) || hd(fixed)
  end

  defp executable?(bin) do
    match?(
      {:ok, %File.Stat{type: :regular, mode: m}} when Bitwise.band(m, 0o111) != 0,
      File.stat(bin)
    )
  end
end
