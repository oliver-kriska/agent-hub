defmodule Hub.Stop do
  @moduledoc """
  Stop a running hub without Erlang distribution (the release runs without it, so
  `bin/hubd stop` has no node to call): find the process that holds the hub's socket open
  and send it SIGTERM, which shuts the BEAM down cleanly.

  The socket is the identity. On macOS `lsof PATH` lists the listener and its accepted
  connections, not clients. On Linux the kernel identifies the listener on connect, and
  a pidfd keeps the signal bound to that process even if its PID is reused.
  """

  @poll_ms 200

  # System tools by absolute path, as Hub.Proc calls them: a stop
  # must not depend on the caller's PATH (`env -i PATH=/usr/bin:/bin` has no lsof).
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
    inode = inode(socket)

    with {:ok, pid} <- hub_pid(socket),
         true <- (inode != nil and inode(socket) == inode) || {:error, :not_running},
         :ok <- terminate(:os.type(), pid, socket, inode, wait_ms) do
      remove_left(socket, inode)
      {:ok, pid}
    end
  end

  # Pin the PID before checking it again on a fresh connection. A process that
  # replaces the listener before the check fails it; one that reuses the PID
  # afterwards cannot receive the signal. Wait on the same descriptor for exit.
  # Perl is also used by pgrun. Use the system's syscall numbers, never a guessed
  # number or a fallback signal by PID when pidfds are unavailable.
  @linux_stop ~S"""
  use strict;
  use Socket qw(AF_UNIX SOCK_STREAM SOL_SOCKET SO_PEERCRED sockaddr_un);
  require 'syscall.ph';
  my ($pid, $path, $inode, $ms) = @ARGV;
  $pid =~ /\A([0-9]+)\z/ or die "invalid pid\n";
  my $fd = syscall(&SYS_pidfd_open(), int($1), 0);
  die "pidfd_open: $!\n" if $fd < 0;
  $path =~ /\A([^\0]{1,107})\z/ or die "invalid Linux socket path\n";
  $path = $1;
  alarm 2;
  socket(my $s, AF_UNIX, SOCK_STREAM, 0) or die "socket: $!\n";
  connect($s, sockaddr_un($path)) or die "connect: $!\n";
  alarm 0;
  my $cred = getsockopt($s, SOL_SOCKET, SO_PEERCRED) or die "SO_PEERCRED: $!\n";
  my ($peer, $uid) = unpack('iI', $cred);
  my @st = lstat($path);
  die "socket changed\n" unless $peer == $pid && $uid == $> && @st && -S _ && -O _ && $st[1] == $inode;
  syscall(&SYS_pidfd_send_signal(), $fd, 15, 0, 0) == 0 or die "pidfd_send_signal: $!\n";
  my $read = '';
  vec($read, $fd, 1) = 1;
  my $n = select($read, undef, undef, $ms / 1000);
  die "waiting for exit: $!\n" if $n < 0;
  exit($n ? 0 : 2);
  """

  # Where the caller's locale is not installed perl warns of it on stderr, and a hub that is
  # still running would read as a signal that failed.
  @perl_env [{"LC_ALL", "C"}, {"PERL_BADLANG", "0"}]

  defp terminate({:unix, :linux}, pid, socket, inode, wait_ms),
    do: linux_stop(Hub.AgentProc.system_tool("perl"), pid, socket, inode, wait_ms)

  defp terminate(_, pid, socket, inode, wait_ms) do
    case hub_pid(socket) do
      {:ok, ^pid} ->
        if inode(socket) == inode, do: signal(pid, wait_ms), else: {:error, :not_running}

      _ ->
        {:error, :not_running}
    end
  end

  @doc false
  # `perl`: the system's, or a test's stand-in
  def linux_stop(perl, pid, socket, inode, wait_ms) do
    args = ["-T", "-e", @linux_stop, "--", "#{pid}", socket, "#{inode}", "#{wait_ms}"]

    case cmd(perl, args, @perl_env) do
      {_, 0} -> :ok
      {"", 2} -> {:error, {:still_running, pid, wait_ms}}
      {out, _} -> {:error, {:kill_failed, pid, "perl (Linux pidfd): #{out}"}}
    end
  end

  defp signal(pid, wait_ms) do
    case cmd(Hub.AgentProc.system_tool("kill"), ["-TERM", Integer.to_string(pid)]) do
      {_, 0} ->
        if gone?(pid, System.monotonic_time(:millisecond) + wait_ms),
          do: :ok,
          else: {:error, {:still_running, pid, wait_ms}}

      {out, _} ->
        {:error, {:kill_failed, pid, out}}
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
         {:ok, pids} <- holders(:os.type(), socket) do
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
         {_, 0} <- cmd("/bin/sh", ["-c", ~S(test -S "$1" && test -O "$1"), "sh", socket]) do
      :ok
    else
      _ -> {:error, :no_socket}
    end
  end

  # A tool that cannot be run reads as a failed command, not a crash.
  defp cmd(tool, args, env \\ []) do
    System.cmd(tool, args, env: env, stderr_to_stdout: true)
  rescue
    e in ErlangError -> {"cannot run #{tool}: #{:file.format_error(e.original)}", 127}
  end

  defp holders({:unix, :linux}, socket) do
    case :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], 1_000) do
      {:ok, conn} ->
        pid = Hub.AgentProc.peer_pid(conn)
        :gen_tcp.close(conn)
        {:ok, List.wrap(pid)}

      {:error, _} ->
        {:error, :not_running}
    end
  end

  # `lsof -t PATH` prints one PID per line on stdout; it exits 1, printing none, when no
  # process has the path open. Its stderr is not read: only lines that are a PID count.
  defp holders(_, socket) do
    case System.cmd(@lsof, ["-t", "--", socket]) do
      {out, status} when status in [0, 1] ->
        pids = for line <- String.split(out), {pid, ""} <- [Integer.parse(line)], pid > 1, do: pid
        {:ok, Enum.uniq(pids)}

      {out, status} ->
        {:error, {:lsof_failed, "exit #{status} #{out}"}}
    end
  rescue
    e in ErlangError ->
      {:error, {:lsof_failed, "cannot run #{@lsof}: #{:file.format_error(e.original)}"}}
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
    case cmd(Hub.AgentProc.system_tool("kill"), ["-0", Integer.to_string(pid)]) do
      {_, 0} -> true
      {out, _} -> not (out =~ "No such process")
    end
  end
end
