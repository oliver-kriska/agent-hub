defmodule Hub.SocketTest do
  # The hub socket itself: file mode, the hello deadline, bad and oversized lines, and
  # several connections claiming one name.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    :ok
  end

  defp put_hub_env(extra) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, extra))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  test "a socket path the OS cannot take stops the listener with the reason, not a crash" do
    assert Hub.Socket.path_error(Hub.Socket.socket_path()) == nil
    long = Path.join(System.tmp_dir!(), String.duplicate("x", 120) <> "/hub.sock")
    old = Application.get_env(:hub, :hub_socket)
    Application.put_env(:hub, :hub_socket, long)

    on_exit(fn ->
      Application.put_env(:hub, :hub_socket, old)
      File.rm_rf(Path.dirname(long))
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:stop, {:socket_path_too_long, why}} = Hub.Socket.init([])
        assert why =~ "socket path too long (#{byte_size(long)} bytes, limit 10"
      end)

    assert log =~ "hub: cannot listen: socket path too long"
    refute File.exists?(Path.dirname(long))
  end

  defp raw do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    sock
  end

  test "a second hub start refuses while this one answers, and keeps its socket and sessions" do
    path = Hub.Socket.socket_path()
    a = attach("alice")
    {:ok, before} = File.stat(path)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:stop, {:listen_failed, why}} = Hub.Socket.init([])
        assert why =~ "a hub is already listening on #{path}"
      end)

    assert log =~ "hub: cannot listen: a hub is already listening on #{path}"
    assert {:ok, %File.Stat{inode: inode}} = File.stat(path)
    assert inode == before.inode
    assert {whoami, false} = call_tool(a, "whoami", %{})
    assert Jason.decode!(whoami)["name"] == "alice"
    assert {_, false} = call_tool(attach("bob"), "whoami", %{})
  end

  test "release status needs a hub reply and does not register a name or write an event", %{
    tmp_dir: dir
  } do
    path = Hub.Socket.socket_path()
    counts = fn -> {Repo.aggregate(Hub.Endpoint, :count), Repo.aggregate(Hub.Event, :count)} end
    before = counts.()
    assert {0, up} = ExUnit.CaptureIO.with_io(fn -> Hub.Release.hub_status() end)
    assert up =~ path
    assert counts.() == before

    other = Path.join(dir, "other.sock")

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ifaddr: {:local, other}, packet: :line, active: false])

    peer =
      Task.async(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        {:ok, _} = :gen_tcp.recv(sock, 0, 5_000)
        :ok = :gen_tcp.send(sock, ~s({"type":"not_a_hub","message":"private peer text"}\n))
        :gen_tcp.close(sock)
      end)

    assert {1, down} =
             ExUnit.CaptureIO.with_io(:stderr, fn -> Hub.Release.hub_status(other) end)

    assert down =~ other
    refute down =~ "private peer text"
    Task.await(peer)
    :gen_tcp.close(listener)
  end

  test "a socket file nobody answers on (a dead hub's) is replaced" do
    path = Path.join(Path.dirname(Hub.Socket.socket_path()), "stale.sock")
    File.rm(path)
    on_exit(fn -> File.rm(path) end)
    {:ok, dead} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}])
    :gen_tcp.close(dead)
    assert File.exists?(path)

    assert {:ok, lsock} = Hub.Socket.open(path)
    assert {:ok, client} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    assert {:ok, _} = :gen_tcp.accept(lsock, 1_000)
    :gen_tcp.close(client)
    :gen_tcp.close(lsock)
  end

  test "a path that is not a socket is not taken and not removed" do
    base = Path.dirname(Hub.Socket.socket_path())
    file = Path.join(base, "notsock-file")
    dir = Path.join(base, "notsock-dir")
    File.write!(file, "x")
    File.mkdir_p!(dir)

    on_exit(fn ->
      File.rm(file)
      File.rm_rf(dir)
    end)

    assert {:error, why} = Hub.Socket.open(file)
    assert why == "#{file} is not a socket (regular); left in place"
    assert File.read!(file) == "x"

    assert {:error, why} = Hub.Socket.open(dir)
    assert why == "#{dir} is not a socket (directory); left in place"
    assert File.dir?(dir)
  end

  test "stopping removes the socket file only while it is still this hub's" do
    path = Hub.Socket.socket_path()
    other = Path.join(Path.dirname(path), "own.sock")
    on_exit(fn -> File.rm(other) end)
    {:ok, %File.Stat{inode: live}} = File.lstat(path)

    {:ok, lsock} = Hub.Socket.open(other)
    {:ok, %File.Stat{inode: mine}} = File.lstat(other)
    Application.put_env(:hub, :hub_socket, other)
    on_exit(fn -> Application.put_env(:hub, :hub_socket, path) end)

    Hub.Socket.terminate(:shutdown, %{lsock: lsock, inode: live})
    assert File.exists?(other)

    Hub.Socket.terminate(:shutdown, %{lsock: lsock, inode: mine})
    refute File.exists?(other)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "the hub creates its socket directory, hub and hub/names as 0700; an existing one keeps its mode" do
    base = Path.join(Path.dirname(Hub.Socket.socket_path()), "fresh")
    on_exit(fn -> File.rm_rf(base) end)
    File.mkdir_p!(base)
    File.chmod!(base, 0o755)
    path = Path.join([base, "a", "b", "h.sock"])

    {:ok, lsock} = Hub.Socket.open(path)
    :gen_tcp.close(lsock)

    for dir <- ["a", "a/b", "a/b/hub", "a/b/hub/names"],
        do: assert(mode(Path.join(base, dir)) == 0o700, dir)

    assert mode(base) == 0o755
  end

  test "a socket directory that cannot be created is a reason, not a crash" do
    file = Path.join(Path.dirname(Hub.Socket.socket_path()), "plain-file")
    File.write!(file, "")
    on_exit(fn -> File.rm(file) end)

    assert {:error, "cannot create " <> why} = Hub.Socket.open(Path.join([file, "x", "h.sock"]))
    assert why =~ ":enotdir"
  end

  test "a hub under a writable folder starts and names the fix in one warning line" do
    path = Hub.Socket.socket_path()
    dir = Path.join(Path.dirname(path), "it's open")
    other = Path.join(dir, "private/h.sock")
    on_exit(fn -> File.rm_rf(dir) end)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o775)
    on_exit(fn -> Application.put_env(:hub, :hub_socket, path) end)
    Application.put_env(:hub, :hub_socket, other)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, state} = Hub.Socket.init([])
        Hub.Socket.terminate(:shutdown, state)
      end)

    assert [line] =
             log
             |> String.split("\n", trim: true)
             |> Enum.filter(&(&1 =~ "untrusted socket"))

    assert line =~ "untrusted socket: #{dir} is writable by group or others"
    assert line =~ "run `chmod go-w '#{Path.dirname(path)}/it'\\''s open'`"
    assert mode(dir) == 0o775
    assert mode(Path.dirname(other)) == 0o700
  end

  test "startup checks a linked parent even before setup creates the socket folder" do
    base = Path.join(Path.dirname(Hub.Socket.socket_path()), "linked")
    dir = Path.join(base, "open")
    link = Path.join(base, "link")
    on_exit(fn -> File.rm_rf(base) end)
    File.mkdir_p!(Path.join(dir, "private"))
    File.ln_s!("open/private", link)
    path = Path.join(link, "missing/h.sock")
    uid = File.stat!(dir).uid

    File.chmod!(dir, 0o775)
    assert Hub.Socket.writable_parent(path, uid) =~ "chmod go-w"
    refute Hub.Socket.writable_parent(path, uid + 1) =~ "chmod"
    # File.chmod!/2 drops the sticky bit.
    assert {_, 0} = System.cmd("chmod", ["1777", dir])
    assert Hub.Socket.writable_parent(path, uid) == nil
  end

  test "open_dirs names a directory writable by group or others, or owned by someone else" do
    path = Path.join(Path.dirname(Hub.Socket.socket_path()), "dirs/h.sock")
    dir = Path.dirname(path)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, lsock} = Hub.Socket.open(path)
    :gen_tcp.close(lsock)
    %File.Stat{uid: me} = File.stat!(dir)

    assert Hub.Socket.open_dirs(path, me) == nil
    File.chmod!(dir, 0o720)
    assert Hub.Socket.open_dirs(path, me) =~ "#{dir} (720)"
    File.chmod!(dir, 0o702)
    assert Hub.Socket.open_dirs(path, me) =~ "#{dir} (702)"
    File.chmod!(dir, 0o700)
    # root's directories are always allowed, so this needs a user that is neither
    if me != 0, do: assert(Hub.Socket.open_dirs(path, me + 1) =~ "#{dir} (700)")
  end

  test "the socket file is readable and writable by this OS user only" do
    {:ok, %File.Stat{mode: mode}} = File.stat(Hub.Socket.socket_path())
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "silent connections all close but only one log line goes out per minute" do
    put_hub_env(hello_timeout_ms: 100)

    # A reconnect test may already have let an attach time out in this VM.
    :sys.replace_state(Hub.Socket, fn state ->
      if state.silent_timer, do: Process.cancel_timer(state.silent_timer)
      %{state | silent_timer: nil, silent_count: 0}
    end)

    Logger.put_module_level(Hub.Socket, :info)
    on_exit(fn -> Logger.delete_module_level(Hub.Socket) end)

    log =
      ExUnit.CaptureLog.capture_log([format: "$level $message"], fn ->
        for sock <- [raw(), raw(), raw()] do
          assert {:error, :closed} = :gen_tcp.recv(sock, 0, child_wait_ms())
        end

        :sys.get_state(Hub.Socket)
      end)

    assert log =~ "info hub: closed a connection that sent no attach within 100 ms"
    assert length(Regex.scan(~r/sent no attach/, log)) == 1

    if :os.type() in [{:unix, :darwin}, {:unix, :linux}] and System.pid() != "1",
      do: assert(log =~ " (client PID #{System.pid()})"),
      else: refute(log =~ " (client PID")

    # Fire the minute timer without sleeping, then let the next quiet minute elapse.
    minute = fn ->
      %{silent_timer: ref} = :sys.get_state(Hub.Socket)
      assert Process.cancel_timer(ref) in 1..60_000
      send(Hub.Socket, {:timeout, ref, :silent})
      :sys.get_state(Hub.Socket)
    end

    summary = ExUnit.CaptureLog.capture_log(minute)
    assert summary =~ "2 more connections"
    if log =~ "client PID", do: assert(summary =~ "client PID #{System.pid()}")
    assert ExUnit.CaptureLog.capture_log(minute) == ""
  end

  test "before attach: garbage is ignored, any other message is refused" do
    sock = raw()
    :ok = :gen_tcp.send(sock, "not json\n[1,2]\n\"str\"\n")
    :ok = :gen_tcp.send(sock, ~s({"type":"tool","ref":"1","name":"agents"}\n))
    assert %{"type" => "rejected", "reason" => "hello or attach first"} = recv(sock)
    assert {:error, :closed} = :gen_tcp.recv(sock, 0, 2_000)
  end

  test "after attach: bad lines are ignored and the connection keeps working" do
    a = attach("alice")
    :ok = :gen_tcp.send(a, "not json\n{\"no\":\"type\"}\n42\n")
    assert {whoami, false} = call_tool(a, "whoami", %{})
    assert Jason.decode!(whoami)["name"] == "alice"
  end

  test "a tool name that is not a string: an error reply, the connection kept; names logged as one clean line" do
    sock = attach("odd-tools")

    assert {text, true} = call_tool(sock, %{"a" => 1}, %{})
    assert text =~ "hub error handling %{"

    assert {_, false} = call_tool(sock, "whoami", %{})
    assert Hub.Conn.tool_name("a\nb\u202Ec") == "a?b?c"
    assert Hub.Conn.tool_name(String.duplicate("n", 100)) == String.duplicate("n", 64)
  end

  test "one connection holds at most 64 open waits; a wait past them is refused, other tools go on" do
    sock = attach("many-waits")
    refs = for _ <- 1..64, do: tool(sock, "inbox", %{"wait_seconds" => 60})

    assert {text, true} = call_tool(sock, "inbox", %{"wait_seconds" => 60})
    assert text =~ "inbox refused: this connection already holds 64 open waits"

    assert {text, true} =
             call_tool(sock, "ask", %{"to" => "nobody", "request" => "x", "wait_seconds" => 60})

    assert text =~ "ask refused: this connection already holds 64 open waits"
    assert {_, false} = call_tool(sock, "whoami", %{})
    # an inbox that does not wait holds nothing: not refused
    assert {text, false} = call_tool(sock, "inbox", %{})
    refute text =~ "refused"

    # one ended: a wait is taken again
    send_line(sock, %{"type" => "unwait", "ref" => hd(refs)})
    assert {text, false} = call_tool(sock, "inbox", %{"wait_seconds" => 1})
    refute text =~ "refused"
  end

  test "one connection has at most 16 `agents` calls being answered; the count comes down" do
    sock = attach("many-agents")
    assert {_, false} = call_tool(sock, "whoami", %{})
    [{_, conn, _, _}] = DynamicSupervisor.which_children(Hub.ConnSup)

    assert {_, false} = call_tool(sock, "agents", %{})
    assert :sys.get_state(conn).async == %{}

    busy = fn n -> Map.new(1..n, &{&1, make_ref()}) end
    :sys.replace_state(conn, &%{&1 | async: busy.(16)})
    assert {text, true} = call_tool(sock, "agents", %{})
    assert text =~ "agents refused: this connection already has 16 `agents` calls being answered"

    :sys.replace_state(conn, &%{&1 | async: busy.(15)})
    assert {_, false} = call_tool(sock, "agents", %{})
    assert map_size(:sys.get_state(conn).async) == 15
  end

  test "a line over 1 MB is dropped with an error, and nothing is recorded" do
    {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
    a = attach("alice")
    big = String.duplicate("x", 1_500_000)

    line =
      Jason.encode!(%{
        "type" => "tool",
        "ref" => "9",
        "name" => "ask",
        "args" => %{"to" => "bob", "request" => big}
      })

    :ok = :gen_tcp.send(a, [line, "\n"])
    assert %{"type" => "error", "reason" => "line too long" <> _} = recv(a, 10_000)
    assert {_, false} = call_tool(a, "whoami", %{})
    assert Hub.repo().aggregate(Hub.Call, :count) == 0
  end

  # Names are claimed, not owned (an open question): every pushing connection
  # of a name sees its requests, and the first answer wins.
  test "two connections with one name both get a request; only the first answer counts" do
    s1 = attach("twin", push: true)
    s2 = attach("twin", push: true)
    a = attach("alice")

    {_, false} = call_tool(a, "ask", %{"to" => "twin", "request" => "who?"})
    %{"meta" => %{"call_id" => id}} = await_event(s1)
    %{"meta" => %{"call_id" => ^id}} = await_event(s2)

    assert {_, false} = call_tool(s1, "answer", %{"call_id" => id, "text" => "me"})
    assert {refused, true} = call_tool(s2, "answer", %{"call_id" => id, "text" => "no, me"})
    assert refused =~ "answered"
    assert Hub.repo().get!(Hub.Call, String.to_integer(id)).answer == "me"
  end
end
