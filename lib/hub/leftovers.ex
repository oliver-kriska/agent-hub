defmodule Hub.Leftovers do
  @moduledoc """
  Client runtimes of a hub release that outlived the agent that started them. Up to 0.1.11 an
  `antigravity-hook` whose output `agy` had closed already never ended; such a process stays
  until the machine restarts, and an upgrade does not end it. `hub.doctor` names them
  (`hub.leftovers`); nothing here ends a process.

  A leftover is a process that is all of these:
  - a release's client: `erts-V/bin/beam.smp` started with the launcher's own script
    (`HubCli.main`, rel/overlays/bin/hub), of any version and in any folder. The hub itself
    (`hubd start`) has no such script, and a source checkout's client is not recognised;
  - this user's, started more than a minute ago;
  - without the process that started it: its parent is the system's own process that takes
    orphans (launchd, init, on Linux a user's systemd, a container's init). Process 1 alone
    says nothing: in a container it can be the agent;
  - a command that only an agent runs, and only as its own child: `antigravity-hook`,
    `codex-hook`, `opencode-hook` (done in seconds), `mcp` and `opencode-listen` (they talk to
    the agent over their input and output).

  Not named, because it can be meant: any command a person can start detached (`tail`, `next`,
  `inbox`, an `ask` that waits), and one whose command line starts with an option. Nor
  `wait-hook`: it looks for its session itself and ends when that is gone.
  """

  @commands ~w(antigravity-hook codex-hook opencode-hook opencode-listen mcp)
  @min_age 60
  @takers ~w(launchd systemd init tini docker-init dumb-init)

  # pid, parent, user, age, and the command line, last because it holds spaces
  @row ~r/\A\s*(\d+)\s+(\d+)\s+(\d+)\s+([\d:-]+)\s+(.+)\z/s
  # The runtime's own path, in the folder it names as its root: a folder can hold spaces, and a
  # shell or an editor can have the whole line among its arguments.
  @runtime ~r{\A(/.+?)/erts-[^/]+/bin/beam(?:\.smp)?\s.*?\s-root \1 -}s
  @main "HubCli.main(System.argv())"

  @doc "The columns `find/2` reads, for `ps -o`."
  def columns, do: "pid=,ppid=,uid=,etime=,args="

  @doc """
  The leftovers of user `uid` in what `ps` printed (`columns/0`, one process a line), oldest
  first: `%{pid, command, version, age}`, the age in seconds, the version nil when not read. A
  command line can hold a prompt or a cookie: nothing else of it is returned.
  """
  def find(text, uid) do
    lines = String.split(text, "\n", trim: true)
    # a machine has thousands of processes: only the few lines that matter are read whole
    rows = for line <- lines, String.contains?(line, @main), row = row(line), do: row
    parents = MapSet.new(rows, & &1.ppid)

    takers =
      for line <- lines, pid(line) in parents, row = row(line), taker?(row.args), do: row.pid

    for %{uid: ^uid, age: age} = row when age > @min_age <- rows,
        row.ppid in takers,
        {command, version} <- client(row.args) do
      %{pid: row.pid, command: command, version: version, age: age}
    end
    |> Enum.sort_by(&{-&1.age, &1.pid})
  end

  defp pid(line) do
    case line |> String.trim_leading() |> Integer.parse() do
      {pid, _} -> pid
      :error -> nil
    end
  end

  defp row(line) do
    with [_, pid, ppid, uid, etime, args] <- Regex.run(@row, line),
         age when is_integer(age) <- seconds(etime) do
      %{
        pid: String.to_integer(pid),
        ppid: String.to_integer(ppid),
        uid: String.to_integer(uid),
        age: age,
        args: args
      }
    else
      _ -> nil
    end
  end

  # `[[DAYS-]HOURS:]MINUTES:SECONDS`
  defp seconds(etime) do
    case Regex.run(~r/\A(?:(?:(\d+)-)?(\d+):)?(\d+):(\d+)\z/, etime) do
      [_ | parts] ->
        [d, h, m, s] = Enum.map(parts, &if(&1 == "", do: 0, else: String.to_integer(&1)))
        ((d * 24 + h) * 60 + m) * 60 + s

      nil ->
        nil
    end
  end

  defp taker?(args) do
    [program | _] = String.split(args, ~r/\s/, parts: 2)
    Path.basename(program) in @takers
  end

  # `[{command, version}]` of a release's client that runs one of `@commands`, else `[]`. The
  # command is the word after the launcher's script, which ends in ` end)` and a line break
  # (`ps` prints it as `\012`, `?` or a space). The first ` -- ` after it: a later one is in the
  # command's own text.
  defp client(args) do
    with [_, root] <- Regex.run(@runtime, args),
         [_, rest] <- String.split(args, @main, parts: 2),
         [_, word] <- Regex.run(~r/\A[^-]{0,20} -- ([a-z][a-z-]*)(?:\s|\z)/, rest),
         true <- word in @commands do
      [{word, version(args, root)}]
    else
      _ -> []
    end
  end

  defp version(args, root) do
    with [_, rest] <- String.split(args, " -config #{root}/releases/", parts: 2),
         [version] <- Regex.run(~r/\A\d[0-9A-Za-z.+-]*(?=\/)/, rest) do
      version
    else
      _ -> nil
    end
  end
end
