defmodule Hub.ListenLocks do
  @moduledoc """
  Clears what dead listeners left in `hub/listen/` beside the socket. The client writes the
  files (`HubListen` in priv/hub/client/claude_code.exs): one lock per listener, `NAME` or
  `NAME@SESSION`, holding its `pid` and `started` (`ps -o lstart=`). A listener stopped by a
  signal leaves its locks, and a client clears only those of the name it listens for itself,
  so the locks of a name nobody takes again stay.

  A leftover stops nobody: every reader compares the pid and its start, so a pid the system
  gave to another process does not make it live. It costs a `ps` each time that name listens.
  """
  require Logger

  # untouched this long, so that no client is in the middle of taking or clearing it
  @quiet_s 3600
  # `ps` can give one process's start a second apart (Linux)
  @same_start_s 60

  @doc """
  Removes the files whose process has certainly ended: its pid is free, or another process
  started later has it. What cannot be read, or a `ps` that fails, removes nothing. Run by
  `Hub.Sweeper`. Returns the count.
  """
  def prune(dir \\ dir(), now \\ System.os_time(:second)) do
    # read before `ps`: whoever wrote what is read here was running by then, or has ended
    with [_ | _] = locks <- locks(dir, now - @quiet_s),
         %{} = running <- running() do
      n =
        Enum.count(locks, fn {path, text, lock} -> gone?(lock, running) and clear(path, text) end)

      if n > 0, do: Logger.info("hub: removed #{n} lock file(s) of listeners that have ended")
      n
    else
      _ -> 0
    end
  end

  defp dir, do: Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "listen"])

  defp locks(dir, before) do
    with {:ok, names} <- File.ls(dir) do
      for name <- names,
          path = Path.join(dir, name),
          match?(
            {:ok, %{type: :regular, ctime: at}} when at < before,
            File.lstat(path, time: :posix)
          ),
          {:ok, text} <- [File.read(path)],
          {:ok, %{"pid" => pid, "started" => started}} when is_integer(pid) and is_binary(started) <-
            [JSON.decode(text)],
          at = Hub.AgentProc.started("#{pid}@#{started}"),
          do: {path, text, {pid, at}}
    end
  end

  # every process's start by pid; nil unless this one's own is there
  defp running do
    env = [{"LC_ALL", "C"}, {"TZ", "UTC"}]

    with {out, 0} <- System.cmd(Hub.AgentProc.ps(), ["-axo", "pid=,lstart="], env: env) do
      all =
        for line <- String.split(out, "\n"),
            [pid | start] <- [String.split(line)],
            into: %{},
            do: {pid, Hub.AgentProc.started("#{pid}@#{Enum.join(start, " ")}")}

      if all[System.pid()], do: all
    end
  rescue
    _ -> nil
  end

  defp gone?({pid, at}, running) do
    case Map.fetch(running, Integer.to_string(pid)) do
      {:ok, nil} -> false
      {:ok, now} -> abs(DateTime.diff(now, at)) > @same_start_s
      :error -> true
    end
  end

  # as the client clears a stale lock: renamed aside first, and put back when it is not the
  # one that was read (a listener took the name in between)
  defp clear(path, text) do
    aside = path <> "~stale-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with {:ok, ^text} <- File.read(path),
         :ok <- File.rename(path, aside) do
      same? = File.read(aside) == {:ok, text}
      unless same?, do: File.ln(aside, path)
      File.rm(aside)
      same?
    else
      _ -> false
    end
  end
end
