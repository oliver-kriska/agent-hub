defmodule Hub.McpCancelWaitTest do
  # A tool call the MCP client cancels (`notifications/cancelled`, the person pressed Esc) while
  # it waits at the hub: the client drops a late result, so the hub must not hand that wait
  # anything. The server ends the wait at the hub and answers nothing for the cancelled id;
  # what arrives afterwards stays where the next listener finds it.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Call

  @client Hub.Test.Helpers.client()
  @start_ms Hub.Test.Helpers.child_wait_ms()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  test "an inbox wait cancelled by the client takes nothing: the request stays pending for the next wait" do
    port = mcp("mcp-c")
    bob = attach("bob")

    rpc(port, 2, "tools/call", %{"name" => "inbox", "arguments" => %{"wait_seconds" => 60}})
    await_child(fn -> waits("mcp-c") == 1 end)
    cancel(port, 2)
    settle(port, "mcp-c")

    {_, false} = call_tool(bob, "ask", %{"to" => "mcp-c", "request" => "r1"})
    call = Hub.repo().get_by!(Call, from_name: "bob", body: "r1")

    # nothing for the cancelled id, and nothing marked
    refute_line(port, 2)
    assert Hub.repo().get!(Call, call.id).status == "pending"

    # the next wait counts it as new and gets it at once; shown, it is delivered
    rpc(port, 3, "tools/call", %{"name" => "inbox", "arguments" => %{"wait_seconds" => 30}})

    assert %{"isError" => false, "content" => [%{"text" => text}]} =
             await_line(port, 3, child_wait_ms())["result"]

    assert text =~ "r1"
    eventually(fn -> Hub.repo().get!(Call, call.id).status == "delivered" end)
  end

  test "an ask's wait cancelled by the client takes nothing: its answer stays for the inbox" do
    port = mcp("mcp-c")
    bob = attach("bob")

    rpc(port, 4, "tools/call", %{
      "name" => "ask",
      "arguments" => %{"to" => "bob", "request" => "q1", "wait_seconds" => 60}
    })

    await_child(fn -> waits("mcp-c") == 1 end)
    call = Hub.repo().get_by!(Call, from_name: "mcp-c", body: "q1")
    cancel(port, 4)
    settle(port, "mcp-c")

    {_, false} = call_tool(bob, "answer", %{"call_id" => call.id, "text" => "a1"})

    refute_line(port, 4)
    assert is_nil(Hub.repo().get!(Call, call.id).answer_delivered_at)

    rpc(port, 5, "tools/call", %{"name" => "inbox", "arguments" => %{}})

    assert %{"isError" => false, "content" => [%{"text" => text}]} =
             await_line(port, 5, child_wait_ms())["result"]

    assert text =~ "a1"
    eventually(fn -> Hub.repo().get!(Call, call.id).answer_delivered_at != nil end)
  end

  test "status can be interrupted, then wait for the same answer without taking it" do
    port = mcp("mcp-status")
    bob = attach("bob", push: true)

    rpc(port, 2, "tools/call", %{
      "name" => "ask",
      "arguments" => %{"to" => "bob", "request" => "q"}
    })

    assert await_line(port, 2, child_wait_ms())["result"]["isError"] == false
    id = String.to_integer(await_event(bob, child_wait_ms())["meta"]["call_id"])
    await_child(fn -> Hub.repo().get!(Call, id).status == "delivered" end)
    params = %{"name" => "status", "arguments" => %{"call_id" => id, "wait_seconds" => 60}}
    rpc(port, 3, "tools/call", params)
    await_child(fn -> waits("mcp-status") == 1 end)
    cancel(port, 3)
    settle(port, "mcp-status")
    rpc(port, 4, "tools/call", params)
    await_child(fn -> waits("mcp-status") == 1 end)
    {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "ready"})

    assert %{"isError" => false, "content" => [%{"text" => text}]} =
             await_line(port, 4, child_wait_ms())["result"]

    assert %{"status" => "answered", "answer" => "ready", "timed_out" => false} =
             JSON.decode!(text)

    assert [%Call{id: ^id}] = Hub.inbox("mcp-status").answers
    refute_line(port, 3)
  end

  test "a wait not cancelled is confirmed after its result is written: shown once, then marked" do
    port = mcp("mcp-c")
    bob = attach("bob")

    rpc(port, 6, "tools/call", %{"name" => "inbox", "arguments" => %{"wait_seconds" => 60}})
    await_child(fn -> waits("mcp-c") == 1 end)
    {_, false} = call_tool(bob, "ask", %{"to" => "mcp-c", "request" => "r2"})

    assert %{"content" => [%{"text" => text}]} = await_line(port, 6, child_wait_ms())["result"]
    assert text =~ "r2"
    call = Hub.repo().get_by!(Call, from_name: "bob", body: "r2")
    eventually(fn -> Hub.repo().get!(Call, call.id).status == "delivered" end)
    eventually(fn -> acks("mcp-c") == 0 end)
  end

  test "a cancel that races the write: an inbox result written and not confirmed is put back" do
    w = attach("w")
    bob = attach("bob")

    send_line(w, %{
      "type" => "tool",
      "ref" => "i1",
      "name" => "inbox",
      "args" => %{"wait_seconds" => 60},
      "ack" => true
    })

    eventually(fn -> waits("w") == 1 end)

    {_, false} = call_tool(bob, "ask", %{"to" => "w", "request" => "r3"})
    assert %{"type" => "tool_result", "ref" => "i1", "text" => text} = recv(w)
    assert text =~ "r3"
    call = Hub.repo().get_by!(Call, from_name: "bob", body: "r3")
    assert Hub.repo().get!(Call, call.id).status == "pending"

    send_line(w, %{"type" => "unwait", "ref" => "i1"})
    eventually(fn -> acks("w") == 0 end)
    # a late confirmation of the given-up ref takes nothing
    send_line(w, %{"type" => "ack", "ref" => "i1"})
    assert Hub.repo().get!(Call, call.id).status == "pending"

    # put back: the next wait counts it as new and gets it at once
    send_line(w, %{
      "type" => "tool",
      "ref" => "i2",
      "name" => "inbox",
      "args" => %{"wait_seconds" => 30}
    })

    assert %{"type" => "tool_result", "ref" => "i2", "text" => again} = recv(w)
    assert again =~ "r3"
  end

  describe "a send to the hub that fails (not too large)" do
    # The shape the server relies on: on a connection the hub closed, a send fails (`:closed`,
    # or `:einval` on macOS) and the close follows as a message in any case.
    test "a send after the peer closed fails, and the close follows" do
      path = stand_in_path()

      {:ok, l} =
        :gen_tcp.listen(0, [:binary, packet: :line, active: false, ifaddr: {:local, path}])

      {:ok, c} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false])
      {:ok, s} = :gen_tcp.accept(l)
      :ok = :inet.setopts(c, active: true)
      :ok = :gen_tcp.close(s)

      assert {:error, why} = :gen_tcp.send(c, "x\n")
      assert why in [:closed, :einval, :epipe]
      assert_receive {:tcp_closed, ^c}, 1_000
    end

    # Such a call is recorded as pending, as one the hub has; the close then ends it as a lost
    # call: one error result for its id, none later (the hub never had it).
    test "the tool call gets one error result at the close, and nothing later" do
      path = stand_in_path()

      {:ok, l} =
        :gen_tcp.listen(0, [:binary, packet: :line, active: false, ifaddr: {:local, path}])

      port = mcp_at("mcp-s", path)
      rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})
      {:ok, s} = :gen_tcp.accept(l, @start_ms)
      {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())
      :ok = :gen_tcp.send(s, JSON.encode!(%{"type" => "welcome", "name" => "mcp-s"}) <> "\n")
      await_line(port, 1, @start_ms)

      # the hub goes away as the call is made: the send fails, or the line is never answered,
      # or the server already saw the close (then nothing was sent); no hub to reconnect to
      :ok = :gen_tcp.close(l)
      :ok = :gen_tcp.close(s)
      rpc(port, 7, "tools/call", %{"name" => "agents", "arguments" => %{}})

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               await_line(port, 7, child_wait_ms())["result"]

      assert text =~ "hub"
      refute_line(port, 7)
    end
  end

  # A hub that takes the line and never answers (hung): the call ends with one error after the
  # server's own limit, and the hub is told to let it go; `listen` has no such limit.
  test "a call the hub never answers ends with an error after the limit" do
    path = stand_in_path()

    {:ok, l} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ifaddr: {:local, path}])

    port = mcp_at("mcp-s", path, [{~c"HUB_CALL_MS", ~c"300"}])
    rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})
    {:ok, s} = :gen_tcp.accept(l, @start_ms)
    {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())
    :ok = :gen_tcp.send(s, JSON.encode!(%{"type" => "welcome", "name" => "mcp-s"}) <> "\n")
    await_line(port, 1, @start_ms)

    rpc(port, 7, "tools/call", %{"name" => "agents", "arguments" => %{}})
    {:ok, tool} = :gen_tcp.recv(s, 0, child_wait_ms())
    assert %{"type" => "tool", "name" => "agents", "ref" => ref} = JSON.decode!(tool)

    assert %{"isError" => true, "content" => [%{"text" => text}]} =
             await_line(port, 7, child_wait_ms())["result"]

    assert text =~ "did not answer this call in time"
    {:ok, unwait} = :gen_tcp.recv(s, 0, child_wait_ms())
    assert %{"type" => "unwait", "ref" => ^ref} = JSON.decode!(unwait)

    # a late result for it is dropped: nothing more for that id
    :ok =
      :gen_tcp.send(
        s,
        JSON.encode!(%{
          "type" => "tool_result",
          "ref" => ref,
          "text" => "late",
          "is_error" => false
        }) <>
          "\n"
      )

    refute_line(port, 7)
    :gen_tcp.close(s)
    :gen_tcp.close(l)
  end

  test "an ask to several whose hub connection is lost leaves out the answer the hub held; it comes again" do
    port = mcp("mcp-c")
    bob = attach("bob")
    _carol = attach("carol")
    args = %{"to" => ["bob", "carol"], "request" => "q20", "wait_seconds" => 60}
    rpc(port, 20, "tools/call", %{"name" => "ask", "arguments" => args})
    eventually(fn -> waits("mcp-c") == 1 end)
    b = Hub.repo().get_by!(Call, from_name: "mcp-c", to_name: "bob", body: "q20").id
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    eventually(fn -> Hub.held_answer?(b) end)

    # the hub's side ends as in a restart: no terminate, so nothing is let go or marked
    [{conn, _}] = Registry.lookup(Hub.Presence, "mcp-c")
    Process.exit(conn, :kill)

    assert %{"content" => [%{"text" => text}]} = await_line(port, 20)["result"]
    assert text =~ "the hub went away"
    assert text =~ "do not ask again"
    # only the new text has these; the old one named `status` too
    assert text =~ "read `inbox` for answers"
    assert text =~ "check `status` with each call_id"
    refute text =~ "stay open unless answered above"
    refute text =~ "ans-b"
    assert is_nil(Hub.repo().get!(Call, b).answer_delivered_at)

    # back, its attach offers the answer again: pushed to it, or listed by the next inbox
    await_attach(fn ->
      match?([{pid, _}] when pid != conn, Registry.lookup(Hub.Presence, "mcp-c"))
    end)

    rpc(port, 21, "tools/call", %{"name" => "inbox", "arguments" => %{}})
    assert %{"content" => [%{"text" => listed}]} = await_line(port, 21)["result"]
    assert listed =~ "ans-b"
  end

  test "an ask to several taken over by another session: its error result keeps the held answer" do
    port = mcp("mcp-t")
    bob = attach("bob")
    _carol = attach("carol")
    args = %{"to" => ["bob", "carol"], "request" => "q22", "wait_seconds" => 60}
    rpc(port, 22, "tools/call", %{"name" => "ask", "arguments" => args})
    eventually(fn -> waits("mcp-t") == 1 end)
    b = Hub.repo().get_by!(Call, from_name: "mcp-t", to_name: "bob", body: "q22").id
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    eventually(fn -> Hub.held_answer?(b) end)

    attach("mcp-t", takeover: true)
    assert %{"isError" => true, "content" => [%{"text" => text}]} = await_line(port, 22)["result"]
    assert text =~ "taken over" and text =~ "ans-b"
    eventually(fn -> Hub.repo().get!(Call, b).answer_delivered_at != nil end)
  end

  defp mcp(name) do
    port = mcp_at(name, Hub.Socket.socket_path())
    rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})
    await_line(port, 1, @start_ms)
    await_attach(fn -> Hub.Presence.online?(name) end)
    port
  end

  defp mcp_at(name, socket, env \\ []) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        env: [{~c"HUB_NAME", false}, {~c"REX_BLOCK", false}, {~c"REX_SESSION", false} | env],
        args: [@client, "mcp", "--as", name, "--socket", socket]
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

  defp rpc(port, id, method, params),
    do: send_json(port, %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})

  defp cancel(port, id) do
    Process.put(:cancelled, [id | Process.get(:cancelled, [])])
    params = %{"requestId" => id, "reason" => "the person pressed Esc"}

    send_json(port, %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => params
    })
  end

  defp send_json(port, msg), do: Port.command(port, JSON.encode!(msg) <> "\n")

  # The server handles its input in order: a ping answered means the cancel before it was
  # handled; then the hub's wait ends once it reads the server's line.
  defp settle(port, name) do
    rpc(port, 99, "ping", %{})
    await_line(port, 99, child_wait_ms())
    eventually(fn -> waits(name) == 0 end)
  end

  defp waits(name), do: conn_state(name, :waits)
  defp acks(name), do: conn_state(name, :acks)

  defp conn_state(name, key) do
    case Registry.lookup(Hub.Presence, name) do
      [{conn, _}] -> map_size(Map.fetch!(:sys.get_state(conn), key))
      _ -> -1
    end
  end

  defp await_line(port, id, timeout \\ 10_000) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"id" => ^id} = msg} ->
            msg

          {:ok, %{"id" => other} = msg} ->
            if other in Process.get(:cancelled, []),
              do: flunk("a result for the cancelled id #{other}: #{inspect(msg)}")

            await_line(port, id, timeout)

          _ ->
            await_line(port, id, timeout)
        end
    after
      timeout -> flunk("no line for id #{id} from the MCP server")
    end
  end

  defp refute_line(port, id) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"id" => ^id} = msg} ->
            flunk("a result for the cancelled id #{id}: #{inspect(msg)}")

          _ ->
            refute_line(port, id)
        end
    after
      1_000 -> :ok
    end
  end
end
