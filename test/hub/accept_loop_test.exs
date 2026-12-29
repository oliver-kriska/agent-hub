defmodule Hub.AcceptLoopTest do
  # The listener (`Hub.Socket`) and its accept loop: a client that connects and goes at once,
  # or a connection the loop cannot hand over, must not take the socket down for everyone.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp connect do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    sock
  end

  test "clients that connect and close at once leave the listener as it was" do
    listener = Process.whereis(Hub.Socket)
    ref = Process.monitor(listener)

    # fewer than the listen backlog (128): past it macOS refuses the connect itself
    for _ <- 1..100 do
      sock = connect()
      :gen_tcp.close(sock)
    end

    # one that sends half a line and goes
    sock = connect()
    :gen_tcp.send(sock, ~s({"type":"hel))
    :gen_tcp.close(sock)

    refute_receive {:DOWN, ^ref, _, _, _}, 300
    assert Process.whereis(Hub.Socket) == listener
    assert is_port(attach("after-the-flood"))
  end

  test "a connection that cannot be handed over is closed, and nothing is left of it" do
    # a socket this process does not own: `controlling_process` refuses it. It comes from a
    # listener of the test's own, not the hub's: the hub's would start a Conn for the other
    # end, at a moment of its own, and that one is not what this test is about.
    {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(lsock)
    parent = self()

    owner =
      spawn(fn ->
        {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
        send(parent, {:sock, sock})
        receive do: (:done -> :ok)
      end)

    assert_receive {:sock, sock}
    before = DynamicSupervisor.which_children(Hub.ConnSup)
    assert {:error, :not_owner} = Hub.Socket.hand_over(sock)
    # closed, and the process started for it is gone (another test's Conn may have ended
    # meanwhile: nothing new is what counts)
    assert Port.info(sock) == nil
    assert DynamicSupervisor.which_children(Hub.ConnSup) -- before == []
    send(owner, :done)
    :gen_tcp.close(lsock)
  end

  test "a failed accept is tried again after a pause, not at once; :closed ends the loop" do
    test = self()
    results = :counters.new(1, [])

    accept = fn _lsock ->
      n = :counters.get(results, 1)
      :counters.add(results, 1, 1)
      send(test, {:tried, System.monotonic_time(:millisecond)})
      if n < 3, do: {:error, :emfile}, else: {:error, :closed}
    end

    started = System.monotonic_time(:millisecond)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Hub.Socket.accept_loop(:no_socket, test, accept) == :ok
      end)

    # said once, not at every try
    assert length(String.split(log, "hub accept failed: :emfile")) == 2
    tries = for _ <- 1..4, do: assert_received({:tried, _})
    assert length(tries) == 4
    # three pauses between four tries
    assert System.monotonic_time(:millisecond) - started >= 300
  end

  test "file exhaustion still warns and retries while the connection supervisor is down" do
    supervisor = Process.whereis(Hub.ConnSup)
    Process.unregister(Hub.ConnSup)

    try do
      for result <- [:enfile, :closed], do: send(self(), {:accept, result})
      accept = fn _ -> receive do: ({:accept, result} -> {:error, result}) end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Hub.Socket.accept_loop(:no_socket, self(), accept) == :ok
        end)

      assert log =~ ":enfile, system out of open files"
      assert log =~ "unknown connections"
    after
      Process.register(supervisor, Hub.ConnSup)
    end
  end

  test "a tool call under a ref still open is refused; the open one goes on" do
    caller = attach("waiter")
    ref = tool(caller, "inbox", %{"wait_seconds" => 30})
    # the wait is registered before the second line is read (one connection, in order)
    {text, true} = await_result(caller, tool(caller, "whoami", %{}, ref))
    assert text =~ ~s(whoami refused: ref "#{ref}" is still open on this connection)

    # the first still waits, and is answered when something comes
    other = attach("someone")
    {_, false} = call_tool(other, "say", %{"to" => "waiter", "text" => "HELLO"})
    assert {reply, false} = await_result(caller, ref)
    assert reply =~ "HELLO"
  end
end
