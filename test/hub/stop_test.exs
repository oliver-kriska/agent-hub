defmodule Hub.StopTest do
  use ExUnit.Case, async: true

  # A short directory: a unix socket path is limited to 104 bytes on macOS.
  setup do
    dir = Path.join("/tmp", "hs-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{sock: Path.join(dir, "hub.sock")}
  end

  test "stops the process listening on the socket, not a client connected to it", %{sock: sock} do
    listener = start_listener(sock)
    client = start_client(sock)

    # With the client connected, the socket's only holder is the listener (several would be
    # {:several, pids}). The client then ends by itself when its peer goes away.
    assert {:ok, ^listener} = Hub.Stop.hub_pid(sock)
    refute client == listener
    assert {0, "#{listener}\n"} == ExUnit.CaptureIO.with_io(fn -> Hub.Release.hub_pid(sock) end)
    assert {:ok, ^listener} = Hub.Stop.stop(sock, 5_000)
    # The port's child can be a zombie briefly after the pidfd reports exit.
    wait_until(fn -> not alive?(listener) end)
    # the file it left is gone too
    refute File.exists?(sock)
    assert {:error, :no_socket} = Hub.Stop.stop(sock, 5_000)
  end

  test "the accepted socket identifies the client process", %{sock: sock} do
    {:ok, listener} =
      :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(sock)}, active: false)

    client = start_client(sock)
    {:ok, conn} = :gen_tcp.accept(listener, 2_000)
    assert Hub.AgentProc.peer_pid(conn) == client
    :gen_tcp.close(conn)
    :gen_tcp.close(listener)
  end

  test "remove_left: the file the stopped hub held, only when nothing answers on it", %{
    sock: sock
  } do
    # a socket file nothing listens on, as a stopped hub leaves it
    {:ok, l} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(sock)})
    :ok = :gen_tcp.close(l)
    {:ok, %File.Stat{inode: inode}} = File.lstat(sock)

    # another inode (a hub bound a new file since) or none read: left alone
    assert :ok = Hub.Stop.remove_left(sock, inode + 1)
    assert :ok = Hub.Stop.remove_left(sock, nil)
    assert File.exists?(sock)

    assert :ok = Hub.Stop.remove_left(sock, inode)
    refute File.exists?(sock)
    assert :ok = Hub.Stop.remove_left(sock, inode)

    # the same file while something answers on it: left alone
    # (a listener in this BEAM: it stays up after the probe's connection, as a hub does)
    {:ok, l} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(sock)})
    {:ok, %File.Stat{inode: live}} = File.lstat(sock)
    assert :ok = Hub.Stop.remove_left(sock, live)
    assert File.exists?(sock)
    :ok = :gen_tcp.close(l)

    # not a socket: left alone
    File.rm!(sock)
    File.write!(sock, "")
    {:ok, %File.Stat{inode: plain}} = File.lstat(sock)
    assert :ok = Hub.Stop.remove_left(sock, plain)
    assert File.exists?(sock)
  end

  test "a process that ignores SIGTERM: reported, not killed harder", %{sock: sock} do
    listener = start_listener(sock, "IGNORE")
    assert {:error, {:still_running, ^listener, 400}} = Hub.Stop.stop(sock, 400)
    assert alive?(listener)
  end

  # A perl that cannot set the caller's locale warns on stderr, and the stop tells "still
  # running" by exit 2 with nothing said. The stand-in is the system's perl under a locale this
  # machine does not have, unless the stop gives it one; Linux also runs the stop's own script.
  test "Linux: a caller's locale that is not installed adds nothing to what the stop reads", %{
    sock: sock
  } do
    listener = start_listener(sock, "IGNORE")
    {:ok, %File.Stat{inode: inode}} = File.lstat(sock)
    script = if :os.type() == {:unix, :linux}, do: ~S("$@"), else: "-e 'exit 2'"
    perl = Path.join(Path.dirname(sock), "perl")

    File.write!(perl, """
    #!/bin/sh
    [ "${LC_ALL:-}" = C ] || LC_ALL=xx_XX.UTF-8
    export LC_ALL
    exec /usr/bin/perl #{script}
    """)

    File.chmod!(perl, 0o755)

    assert Hub.Stop.linux_stop(perl, listener, sock, inode, 400) ==
             {:error, {:still_running, listener, 400}}

    assert alive?(listener)
  end

  test "no socket file, or a file that is not a socket: nothing to stop", %{sock: sock} do
    assert {:error, :no_socket} = Hub.Stop.stop(sock, 1_000)
    File.write!(sock, "")
    assert {:error, :no_socket} = Hub.Stop.stop(sock, 1_000)
  end

  test "a FIFO or a symlink in the socket's place is not a socket", %{sock: sock} do
    {_, 0} = System.cmd("mkfifo", [sock])
    assert {:error, :no_socket} = Hub.Stop.hub_pid(sock)
    File.rm!(sock)

    real = sock <> ".real"
    start_listener(real)
    File.ln_s!(real, sock)
    assert {:error, :no_socket} = Hub.Stop.hub_pid(sock)
  end

  test "a socket left by an earlier run (no process has it open)", %{sock: sock} do
    {:ok, l} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(sock)})
    :ok = :gen_tcp.close(l)
    assert {:ok, %File.Stat{type: :other}} = File.lstat(sock)
    assert {:error, :not_running} = Hub.Stop.hub_pid(sock)
  end

  test "never this BEAM itself", %{sock: sock} do
    {:ok, l} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(sock)})
    on_exit(fn -> :gen_tcp.close(l) end)

    if :os.type() == {:unix, :linux} do
      {:ok, peer} = :gen_tcp.connect({:local, sock}, 0, [:binary, active: false])
      assert Hub.AgentProc.peer_pid(peer) == String.to_integer(System.pid())
      :gen_tcp.close(peer)
    else
      {out, 0} = System.cmd("/usr/sbin/lsof", ["-t", "--", sock])
      assert System.pid() in String.split(out)
    end

    assert {:error, :not_running} = Hub.Stop.hub_pid(sock)
  end

  test "each error names the socket or the process" do
    sock = "/x/hub.sock"
    assert Hub.Stop.describe(:no_socket, sock) =~ sock
    assert Hub.Stop.describe(:not_running, sock) =~ sock
    assert Hub.Stop.describe({:several, [11, 12]}, sock) =~ "11, 12"
    assert Hub.Stop.describe({:still_running, 7, 30_000}, sock) =~ "PID 7"
    assert Hub.Stop.describe({:still_running, 7, 30_000}, sock) =~ "30 s"
    assert Hub.Stop.describe({:kill_failed, 7, "nope\n"}, sock) =~ "PID 7"
    assert Hub.Stop.describe({:lsof_failed, "exit 2 bad\n"}, sock) =~ "exit 2 bad"
  end

  # Like the hub, stay listening through multiple probes, keeping clients connected.
  defp start_listener(sock, term \\ "DEFAULT") do
    child(
      sock,
      ~S"""
      $SIG{TERM} = $ARGV[1];
      my $l = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 10) or die $!;
      $| = 1; print "ready\n";
      while (my $c = $l->accept) { push @clients, $c; }
      """,
      term
    )
  end

  # A session's `bin/hub` holds a connection to the socket; it must not count as the hub.
  defp start_client(sock) do
    child(
      sock,
      ~S"""
      my $c = IO::Socket::UNIX->new(Peer => $ARGV[0]) or die $!;
      $| = 1; print "ready\n";
      sysread($c, my $data, 1);
      """,
      ""
    )
  end

  defp child(sock, code, term) do
    port =
      Port.open(
        {:spawn_executable, System.find_executable("perl")},
        [:binary, args: ["-MIO::Socket::UNIX", "-e", code, "--", sock, term]]
      )

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> if alive?(pid), do: System.cmd("kill", ["-KILL", "#{pid}"]) end)
    assert_receive {^port, {:data, "ready\n"}}, 5_000
    pid
  end

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true))

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("timed out")

      true ->
        Process.sleep(50)
        wait_until(fun, tries - 1)
    end
  end
end
