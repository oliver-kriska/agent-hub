defmodule Hub.McpReconnectTest do
  # An MCP server whose connection the hub closes before the welcome (the hub restarts, or the
  # client was held up on a loaded machine), or that the hub is too busy to take: it is not
  # refused, so it attaches again in 2 s, then every 30 s, and after a close at once for a tool
  # call. What was kept meanwhile goes to the hub once.
  #
  # The server's own timer may fire anywhere in a test on a slow machine. So a test answers
  # every attach that comes before a result (`result/3`), and one that must not attach counts
  # them against the time gone (`by_timer?/2`).
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [HubMcp, HubMcpRouted]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  @moduletag timeout: 8 * Hub.Test.Helpers.child_wait_ms()

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  test "only Amp shortens waits over 280 seconds and leaves the result intact" do
    hub = fake_hub("mcp-limit")
    port = mcp(hub, ["--harness", "amp"])
    sock = attach_line()
    send_line(sock, %{"type" => "welcome", "name" => "again", "status_wait" => true})

    # Answer at the wire rather than sleeping through the harness's five-minute limit.
    for {id, name, args, expected} <- [
          {8, "ask", %{"to" => "w", "request" => "q", "wait_seconds" => 600}, 280},
          {9, "inbox", %{"wait_seconds" => 600}, 280},
          {10, "status", %{"call_id" => 8, "wait_seconds" => 600}, 280},
          {1, "status", %{"call_id" => 8, "wait_seconds" => 281}, 280},
          {2, "ask", %{"to" => "w", "request" => "q", "wait_seconds" => 600}, 280},
          {3, "inbox", %{"wait_seconds" => " 310 "}, 280},
          {4, "inbox", %{"wait_seconds" => 280}, 280},
          {5, "status", %{"call_id" => 8, "wait_seconds" => 50}, 50},
          {6, "status", %{"call_id" => 8, "wait_seconds" => 310.5}, 310.5}
        ] do
      call(port, id, name, args)
      assert {:ok, line} = :gen_tcp.recv(sock, 0, child_wait_ms())
      assert %{"name" => ^name, "ref" => ref, "args" => sent} = JSON.decode!(line)
      assert sent == Map.put(args, "wait_seconds", expected)
      timed_out = id < 7
      text = JSON.encode!(%{"call_id" => 8, "timed_out" => timed_out})

      send_line(sock, %{
        "type" => "tool_result",
        "ref" => ref,
        "timed_out" => timed_out,
        "text" => text,
        "is_error" => false
      })

      assert {%{"isError" => false, "content" => [%{"text" => ^text} | notes]}, 0} =
               result(port, id, &close/1)

      if id in 1..3 do
        assert [%{"type" => "text", "text" => note}] = notes
        assert note =~ "Amp" and note =~ "300" and note =~ "280"

        if name == "inbox" do
          refute note =~ "call_id"
        else
          assert note =~ "still open" and note =~ "status" and note =~ "call_id"
        end
      else
        assert notes == []
      end

      if name in ["ask", "inbox"] do
        assert {:ok, ack} = :gen_tcp.recv(sock, 0, child_wait_ms())
        assert %{"type" => "ack", "ref" => ^ref} = JSON.decode!(ack)
      end
    end

    other = mcp(hub, ["--harness", "claude"])
    other_sock = welcome(attach_line())
    call(other, 7, "inbox", %{"wait_seconds" => 600})
    assert %{"args" => %{"wait_seconds" => 600}} = tool_line(other_sock)
    assert {%{"content" => [%{"text" => "ok"}]}, 0} = result(other, 7, &close/1)
  end

  test "the client limit after accepted names the call instead of suggesting a retry" do
    text = time_out_ask("bob", %{"call_id" => 41})
    assert text =~ "call 41 was sent"
    assert text =~ "check `status` with call_id 41"
  end

  test "the client limit names every accepted call and leaves held answers for the inbox" do
    text = time_out_ask(["bob", "carol", "dan"], %{"call_ids" => [41, 42, 43]})
    assert text =~ "calls 41, 42, 43 were sent"
    assert text =~ "check `status` with each call_id"
    assert text =~ "already shown"
    refute text =~ "held back"
  end

  defp time_out_ask(to, accepted) do
    conv = conversation(fake_hub("mcp-ask-limit"))
    sock = welcome(attach_line())
    call(conv, 1, "ask", %{"to" => to, "request" => "q", "wait_seconds" => 60})
    assert {:ok, line} = :gen_tcp.recv(sock, 0, child_wait_ms())
    assert %{"name" => "ask", "ref" => ref} = JSON.decode!(line)
    send_line(sock, Map.merge(accepted, %{"type" => "accepted", "ref" => ref}))

    if is_list(to) do
      send_line(sock, %{"type" => "answer", "ref" => ref, "text" => "already shown"})

      send_line(sock, %{
        "type" => "answer",
        "ref" => ref,
        "text" => "held back",
        "held_answer" => true
      })
    end

    # A later result on the same socket proves the server read `accepted` before the timer.
    call(conv, 2, "inbox", %{})
    assert %{"name" => "inbox"} = tool_line(sock)
    assert {%{"isError" => false}, 0} = result(conv, 2, &close/1)
    send(conv, {:call_over, ref})

    assert {%{"isError" => false, "content" => [%{"text" => text}]}, 0} =
             result(conv, 1, &close/1)

    assert text =~ "do not ask again"
    refute text =~ "may or may not"
    assert {:ok, unwait} = :gen_tcp.recv(sock, 0, child_wait_ms())
    assert %{"type" => "unwait", "ref" => ^ref} = JSON.decode!(unwait)
    text
  end

  test "closed before the welcome: again after 2 s, then not within 5 s, and at once for a tool call" do
    hub = fake_hub("mcp-again")
    port = mcp(hub)

    # nobody asks: the second attach comes by itself, after about 2 s. The one limit here that
    # is no child's wait: it must stay under the 30 s that a refusal waits
    # the time is taken before the close: a pause between the two then adds to it
    first = attach_line()
    closed = now()
    close(first)
    second = attach_line(25_000)
    assert now() - closed >= 1_500
    close(second)

    # closed again: not in 2 s any more
    refute_receive {:attach, _}, 5_000

    # a tool call tries at once; it says what happened, and that nothing was sent
    call(port, 2, "ask", %{"to" => "x", "request" => "first"})

    assert {%{"isError" => true, "content" => [%{"text" => text}]}, tries} =
             result(port, 2, &close/1)

    assert tries >= 1

    assert text =~
             "the hub is not reachable at #{hub}: no welcome from the hub (:closed); this call was not sent."

    refute text =~ "start it"

    # an answer is kept, as while no hub is there
    call(port, 3, "answer", %{"call_id" => 9, "text" => "kept"})

    assert {%{"isError" => false, "content" => [%{"text" => text}]}, tries} =
             result(port, 3, &close/1)

    assert tries >= 1
    assert text =~ "This server keeps it and sends it once the hub is back"

    # welcomed: the kept answer and this ask go, once each; the refused ask never does
    call(port, 4, "ask", %{"to" => "x", "request" => "second"})
    sock = welcome(attach_line())
    assert %{"name" => "answer", "args" => %{"text" => "kept"}} = tool_line(sock)
    assert %{"name" => "ask", "args" => %{"request" => "second"}} = tool_line(sock)
    assert {%{"isError" => false}, 0} = result(port, 4, &close/1)
    assert {:error, :timeout} = :gen_tcp.recv(sock, 0, 1_000)
  end

  test "a busy hub: again after 2 s, but not for a tool call, which gets what the hub said" do
    hub = fake_hub("mcp-busy")
    port = mcp(hub)
    busy = &reject(&1, %{"reason" => "hub error attaching; retry in a minute", "retry" => true})

    busy.(attach_line())
    second = attach_line(25_000)
    start = now()
    busy.(second)

    text =
      "the hub is not reachable at #{hub}: hub busy: hub error attaching; retry in a minute. " <>
        "This call was not sent; this server connects again by itself."

    call(port, 2, "ask", %{"to" => "x", "request" => "q"})
    assert {%{"isError" => true, "content" => [%{"text" => ^text}]}, a} = result(port, 2, busy)

    call(port, 3, "answer", %{"call_id" => 9, "text" => "kept"})
    assert {%{"isError" => false, "content" => [%{"text" => kept}]}, b} = result(port, 3, busy)
    assert kept =~ "This server keeps it and sends it once the hub is back"

    call(port, 4, "inbox", %{})
    assert {%{"isError" => true, "content" => [%{"text" => ^text}]}, c} = result(port, 4, busy)
    assert by_timer?(a + b + c, start)
  end

  test "a refusal is still a refusal: no attach at a tool call, and its reason is the result" do
    hub = fake_hub("mcp-refused")
    port = mcp(hub)
    refuse = &reject(&1, %{"reason" => "not now"})
    first = attach_line()
    start = now()
    refuse.(first)

    tries =
      for id <- 2..4 do
        call(port, id, "ask", %{"to" => "x", "request" => "q"})

        assert {%{"isError" => true, "content" => [%{"text" => "hub refused: not now"}]}, n} =
                 result(port, id, refuse)

        n
      end

    # nor after 2 s
    assert by_timer?(Enum.sum(tries) + attaches_within(4_000, refuse), start)
  end

  test "only a refused kept answer prevents idle retirement, until the next tool result" do
    for {kind, extra, note} <- [
          {:sent, %{}, "is sent now"},
          {:refused, %{}, "was NOT taken: too late"},
          {:local, %{"also" => [10]}, "was NOT taken: the running hub"}
        ] do
      conv = conversation(fake_hub("mcp-news-#{kind}"), true)
      close(attach_line())
      call(conv, 1, "answer", Map.merge(%{"call_id" => 9, "text" => "kept"}, extra))
      assert {%{"isError" => false}, _} = result(conv, 1, &close/1)

      send(conv, :poke)
      sock = welcome(attach_line())

      # The welcome lacks `also`: that refusal happens before the answer goes on the wire.
      if kind != :local do
        assert {:ok, line} = :gen_tcp.recv(sock, 0, child_wait_ms())
        assert %{"name" => "answer", "ref" => ref} = JSON.decode!(line)

        send_line(sock, %{
          "type" => "tool_result",
          "ref" => ref,
          "text" => "too late",
          "is_error" => kind == :refused
        })
      end

      # A push on the same socket proves the result was read without consuming its note.
      send_line(sock, %{"type" => "event", "content" => "sync", "meta" => %{}})
      assert_receive {^conv, {:data, {:eol, event}}}, child_wait_ms()
      assert JSON.decode!(event)["params"]["content"] == "sync"
      assert idle?(conv) == (kind == :sent)

      call(conv, 2, "inbox", %{})
      assert %{"name" => "inbox"} = tool_line(sock)
      assert {%{"content" => [%{"text" => text}]}, 0} = result(conv, 2, &close/1)
      assert text =~ "your answer to call 9"
      assert text =~ note
      assert idle?(conv)
    end
  end

  defp idle?(conv) do
    ref = make_ref()
    send(conv, {:idle?, self(), ref})
    assert_receive {^ref, idle}, child_wait_ms()
    if idle, do: send(conv, {:stay, ref})
    idle
  end

  # A conversation of Antigravity's MCP server (`--listen`), in this VM.
  test "a listen is kept through an early close: no result meanwhile, sent once when welcomed" do
    conv = conversation(fake_hub("mcp-listen-kept"))
    close(attach_line())

    call(conv, 5, "listen", %{})
    call(conv, 6, "ask", %{"to" => "x", "request" => "first"})
    assert {%{"isError" => true, "content" => [%{"text" => text}]}, _} = result(conv, 6, &close/1)
    assert text =~ "no welcome from the hub (:closed); this call was not sent."

    # its result is the hub's (`result/3` drops other ids: an earlier one would be missing here)
    call(conv, 7, "ask", %{"to" => "x", "request" => "second"})
    sock = welcome(attach_line())
    assert %{"name" => "listen"} = tool_line(sock)

    assert {%{"isError" => false, "content" => [%{"text" => "ok" <> _}]}, 0} =
             result(conv, 5, &close/1)

    assert %{"name" => "ask", "args" => %{"request" => "second"}} = tool_line(sock)
    assert {%{"isError" => false}, 0} = result(conv, 7, &close/1)
    assert {:error, :timeout} = :gen_tcp.recv(sock, 0, 1_000)
  end

  test "a listen refused for another reason than the name gives that reason, and may come again" do
    conv = conversation(fake_hub("mcp-listen-refused"))
    refuse = &reject(&1, %{"reason" => "not now"})
    close(attach_line())

    text =
      "listen did not start: hub refused: not now. Nothing waits now; do not call listen again on your own."

    # kept through the close, then refused with the attach that the next call makes
    call(conv, 5, "listen", %{})
    close(attach_line())
    call(conv, 6, "ask", %{"to" => "x", "request" => "q"})
    assert {%{"isError" => true, "content" => [%{"text" => ^text}]}, _} = result(conv, 5, refuse)

    # and one made while refused
    call(conv, 7, "listen", %{})
    assert {%{"isError" => true, "content" => [%{"text" => ^text}]}, _} = result(conv, 7, refuse)
  end

  # A hub at a path of its own: each connection's attach line is read and the socket given to
  # the test, which closes it or plays the hub.
  defp fake_hub(name) do
    path = Path.join(Path.dirname(Hub.Socket.socket_path()), name <> ".sock")
    File.rm(path)
    opts = [:binary, packet: :line, ifaddr: {:local, path}, active: false]
    {:ok, listen} = :gen_tcp.listen(0, opts)
    test = self()

    on_exit(fn ->
      :gen_tcp.close(listen)
      File.rm(path)
    end)

    spawn_link(fn -> accept(listen, test) end)
    path
  end

  defp accept(listen, test) do
    with {:ok, sock} <- :gen_tcp.accept(listen) do
      {:ok, line} = :gen_tcp.recv(sock, 0, child_wait_ms())
      %{"type" => "attach"} = JSON.decode!(line)
      :ok = :gen_tcp.controlling_process(sock, test)
      send(test, {:attach, sock})
      accept(listen, test)
    end
  end

  defp attach_line(ms \\ child_wait_ms()) do
    assert_receive {:attach, sock}, ms
    sock
  end

  defp close(sock), do: :gen_tcp.close(sock)

  defp reject(sock, fields) do
    send_line(sock, Map.put(fields, "type", "rejected"))
    close(sock)
  end

  defp welcome(sock) do
    send_line(sock, %{"type" => "welcome", "name" => "again"})
    sock
  end

  defp now, do: System.monotonic_time(:millisecond)

  # Whether the 30 s timer alone explains this many attaches since `start`, on any machine.
  defp by_timer?(attaches, start), do: attaches * 30_000 <= now() - start

  # How many attaches come within `ms`, each given to `fun`.
  defp attaches_within(ms, fun, n \\ 0) do
    stop = now() + ms

    receive do
      {:attach, sock} ->
        fun.(sock)
        attaches_within(max(stop - now(), 0), fun, n + 1)
    after
      ms -> n
    end
  end

  # the next tool line, answered
  defp tool_line(sock) do
    {:ok, line} = :gen_tcp.recv(sock, 0, child_wait_ms())
    %{"type" => "tool", "ref" => ref} = msg = JSON.decode!(line)
    send_line(sock, %{"type" => "tool_result", "ref" => ref, "text" => "ok", "is_error" => false})
    msg
  end

  defp mcp(socket, flags \\ []) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        env: [{~c"HUB_NAME", false}, {~c"REX_BLOCK", false}, {~c"REX_SESSION", false}],
        args: [@client, "mcp", "--as", "again", "--socket", socket] ++ flags
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    on_exit(fn ->
      System.cmd("/bin/kill", ["-TERM", "#{os_pid}"], stderr_to_stdout: true)

      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end)

    port
  end

  # One conversation's connection, as `HubMcpRouted` starts it; what it writes comes to the
  # test as a port's lines do.
  defp conversation(hub, push \\ false) do
    test = self()
    me = String.to_integer(System.pid())
    {:ok, started} = Hub.AgentProc.started_at(me)
    id = "0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0"

    opts = [
      harness: "antigravity",
      push: push,
      quiet: true,
      number: HubMcpRouted.number(%{pid: me, started: started}, id, id),
      secret: "a-secret",
      listen: true
    ]

    conv =
      spawn(fn ->
        conv = self()
        Process.group_leader(conv, spawn_link(fn -> lines_to(test, conv) end))
        plan = %{name: "again", source: "as", agent: nil}
        HubMcp.serve(HubMcp.init(hub, plan, opts))
      end)

    on_exit(fn -> Process.exit(conv, :kill) end)
    conv
  end

  defp lines_to(test, conv) do
    receive do
      {:io_request, from, ref, {:put_chars, :latin1, bytes}} ->
        line = String.trim_trailing(bytes, "\n")
        send(test, {conv, {:data, {:eol, line}}})
        send(from, {:io_reply, ref, :ok})

      {:io_request, from, ref, _} ->
        send(from, {:io_reply, ref, {:error, :enotsup}})
    end

    lines_to(test, conv)
  end

  defp call(server, id, tool, args) do
    params = %{"name" => tool, "arguments" => args}
    msg = %{"jsonrpc" => "2.0", "id" => id, "method" => "tools/call", "params" => params}
    line = JSON.encode!(msg) <> "\n"
    if is_port(server), do: Port.command(server, line), else: send(server, {:stdin, line})
  end

  # The result of call `id`, and how many attaches came before it, each given to `fun`. The
  # server ends the attach it makes for a call before it answers the call, so that one is
  # always counted.
  defp result(server, id, fun, n \\ 0) do
    receive do
      {:attach, sock} ->
        fun.(sock)
        result(server, id, fun, n + 1)

      {^server, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"id" => ^id, "result" => result}} -> {result, n}
          _ -> result(server, id, fun, n)
        end
    after
      child_wait_ms() -> flunk("no result for id #{id} from the MCP server")
    end
  end
end
