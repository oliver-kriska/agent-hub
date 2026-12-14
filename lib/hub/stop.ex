defmodule Hub.Stop do
  @moduledoc """
  Stop a running hub without Erlang distribution (the release runs without it, so
  `bin/hubd stop` has no node to call): find the process that holds the hub's socket open
  and send it SIGTERM, which shuts the BEAM down cleanly.

  The socket is the identity. Only the hub binds it (a second hub refuses to start on a live
  socket), and `lsof PATH` lists the processes that have that path open as a socket: the
  hub's listener and the connections it accepted. A client's end of a connection is not
  listed under the path. So no pid file is needed, nothing goes stale after a crash, and a
  `mix run` hub is found the same way as a release.
  """

  @poll_ms 200

  # System tools by absolute path, as Hub.Proc calls them: a stop
  # must not depend on the caller's PATH (`env -i PATH=/usr/bin:/bin` has no lsof).
  @kill "/bin/kill"
  @test "/bin/test"
  @lsof "/usr/sbin/lsof"

  @type error ::
          :no_socket
          | :not_running
          | {:several, [pos_integer()]}
          | {:still_running, pos_integer(), pos_integer()}
          | {:lsof_failed, String.t()}
          | {:kill_failed, pos_integer(), String.t()}

  @doc """
  Stop the hub listening on `socket`. Waits up to `wait_ms` for its process to end, then
  removes the socket file that process left (`remove_left/2`). Returns the PID it stopped.
  """
  @spec stop(Path.t(), non_neg_integer()) :: {:ok, pos_integer()} | {:error, error()}
  def stop(socket, wait_ms \\ 30_000) do
    with {:ok, pid} <- hub_pid(socket) do
      inode = inode(socket)

      case cmd(@kill, ["-TERM", Integer.to_string(pid)]) do
        {_, 0} ->
          deadline = System.monotonic_time(:millisecond) + wait_ms

          if gone?(pid, deadline) do
            remove_left(socket, inode)
            {:ok, pid}
          else
            {:error, {:still_running, pid, wait_ms}}
          end

        {out, _} ->
          {:error, {:kill_failed, pid, out}}
      end
    end
  end

  @doc """
  Removes `socket` when it is still the file whose inode was `inode` (read before the stop)
  and nothing answers on it. A SIGTERM shutdown leaves the hub's socket file behind (its
  `Hub.Socket.terminate/2` does not run then), and a client would then read `:econnrefused`
  where no hub is meant. A hub started since has bound a new file (another inode), or
  answers: left alone. Only a hub that replaces the file between the inode check and the
  unlink, in the same microseconds, is not caught: the window `Hub.Socket.open/1` accepts too.
  """
  @spec remove_left(Path.t(), non_neg_integer() | nil) :: :ok
  def remove_left(socket, inode) do
    with false <- answers?(socket),
         {:ok, %File.Stat{type: :other, inode: ^inode}} <- File.lstat(socket) do
      File.rm(socket)
    end

    :ok
  end

  defp inode(socket) do
    case File.lstat(socket) do
      {:ok, %File.Stat{inode: inode}} -> inode
      _ -> nil
    end
  end

  # Only a refused connection says nobody listens; anything else may be a hub (or cannot be
  # told), and the file stays.
  defp answers?(socket) do
    case :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], 1_000) do
      {:ok, conn} ->
        :gen_tcp.close(conn)
        true

      {:error, :econnrefused} ->
        false

      {:error, _} ->
        true
    end
  end

  @doc "The OS PID of the process listening on `socket` (never this BEAM's own)."
  @spec hub_pid(Path.t()) :: {:ok, pos_integer()} | {:error, error()}
  def hub_pid(socket) do
    with :ok <- socket_file(socket),
         {:ok, pids} <- holders(socket) do
      case pids -- [String.to_integer(System.pid())] do
        [] -> {:error, :not_running}
        [pid] -> {:ok, pid}
        several -> {:error, {:several, several}}
      end
    end
  end

  @doc "A line for a person, for each error of `stop/2`."
  @spec describe(error(), Path.t()) :: String.t()
  def describe(:no_socket, socket),
    do: "no hub socket at #{socket}: no hub runs on this HUB_HOME"

  def describe(:not_running, socket),
    do:
      "could not identify a process for #{socket}; nothing was stopped. " <>
        "If the hub is running, use the same data directory path it started with, including any symlinks."

  def describe({:several, pids}, socket),
    do:
      "several processes have #{socket} open (#{Enum.join(pids, ", ")}); not stopping any, check them with ps"

  def describe({:still_running, pid, wait_ms}, _socket),
    do:
      "sent SIGTERM to the hub (PID #{pid}), but it is still running after #{div(wait_ms, 1000)} s"

  def describe({:lsof_failed, out}, _socket), do: "lsof failed: #{String.trim(out)}"

  def describe({:kill_failed, pid, out}, _socket),
    do: "could not signal the hub (PID #{pid}): #{String.trim(out)}"

  # A socket (not a FIFO, which Erlang's file info also calls :other), not a symlink, and
  # owned by the user running the stop: the hub's own socket is 0600 in HUB_HOME.
  defp socket_file(socket) do
    with {:ok, %File.Stat{type: :other}} <- File.lstat(socket),
         true <- test?("-S", socket) and test?("-O", socket) do
      :ok
    else
      _ -> {:error, :no_socket}
    end
  end

  defp test?(flag, path), do: match?({_, 0}, cmd(@test, [flag, path]))

  # A tool that cannot be run reads as a failed command, not a crash.
  defp cmd(tool, args) do
    System.cmd(tool, args, stderr_to_stdout: true)
  rescue
    e in ErlangError -> {"#{tool}: #{Exception.message(e)}", 127}
  end

  # `lsof -t PATH` prints one PID per line on stdout; it exits 1, printing none, when no
  # process has the path open. Its stderr is not read: only lines that are a PID count.
  defp holders(socket) do
    case System.cmd(@lsof, ["-t", "--", socket]) do
      {out, status} when status in [0, 1] ->
        pids = for line <- String.split(out), {pid, ""} <- [Integer.parse(line)], do: pid
        {:ok, Enum.uniq(pids)}

      {out, status} ->
        {:error, {:lsof_failed, "exit #{status} #{out}"}}
    end
  rescue
    e in ErlangError -> {:error, {:lsof_failed, "#{@lsof}: #{Exception.message(e)}"}}
  end

  defp gone?(pid, deadline) do
    cond do
      not alive?(pid) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(@poll_ms)
        gone?(pid, deadline)
    end
  end

  # `kill -0` fails with "No such process" once it has gone; any other failure (not
  # permitted) means it still exists.
  defp alive?(pid) do
    case cmd(@kill, ["-0", Integer.to_string(pid)]) do
      {_, 0} -> true
      {out, _} -> not (out =~ "No such process")
    end
  end
end
