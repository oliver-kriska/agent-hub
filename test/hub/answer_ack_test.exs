defmodule Hub.AnswerAckTest do
  # An answer to an `ask` that waits on one call (`:answer`) is taken once the client confirms
  # it showed it (`ack`), as a request to a waiting `inbox` is: an answer written to a wait the
  # client then gives up (`unwait`, a closed stdout) stays unmarked and the next `inbox` lists
  # it. A client that does not confirm (an older one) is marked at the write, as before.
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

  test "a cancelled ask whose answer was written before the unwait: given back, listed by inbox" do
    w = attach("w")
    bob = attach("bob")

    send_line(w, %{
      "type" => "tool",
      "ref" => "a1",
      "name" => "ask",
      "args" => %{"to" => "bob", "request" => "q1", "wait_seconds" => 60},
      "ack" => true
    })

    assert %{"type" => "accepted", "ref" => "a1", "call_id" => id} = recv(w)
    answer = Task.async(fn -> call_tool(bob, "answer", %{"call_id" => id, "text" => "ans1"}) end)
    assert %{"type" => "tool_result", "ref" => "a1", "text" => text} = recv(w)
    assert text =~ "ans1"
    assert is_nil(Hub.repo().get!(Call, id).answer_delivered_at)
    assert acks("w") == 1

    send_line(w, %{"type" => "unwait", "ref" => "a1"})
    eventually(fn -> acks("w") == 0 end)
    assert {_, false} = Task.await(answer)
    assert is_nil(Hub.repo().get!(Call, id).answer_delivered_at)

    {listed, false} = call_tool(w, "inbox", %{})
    assert listed =~ "ans1"
    eventually(fn -> Hub.repo().get!(Call, id).answer_delivered_at != nil end)
  end

  test "the connection closes while an answer is held: given back, listed by the next inbox" do
    w = attach("w")
    bob = attach("bob")

    send_line(w, %{
      "type" => "tool",
      "ref" => "a7",
      "name" => "ask",
      "args" => %{"to" => "bob", "request" => "q7", "wait_seconds" => 60},
      "ack" => true
    })

    assert %{"type" => "accepted", "ref" => "a7", "call_id" => id} = recv(w)
    answer = Task.async(fn -> call_tool(bob, "answer", %{"call_id" => id, "text" => "ans7"}) end)
    assert %{"type" => "tool_result", "ref" => "a7"} = recv(w)
    assert acks("w") == 1

    :gen_tcp.close(w)
    assert {_, false} = Task.await(answer)
    eventually(fn -> not Hub.Presence.online?("w") end)
    assert is_nil(Hub.repo().get!(Call, id).answer_delivered_at)

    {listed, false} = call_tool(attach("w"), "inbox", %{})
    assert listed =~ "ans7"
  end

  describe "await (the wait on the same call after a reconnect)" do
    test "on an open call: the answer is held until the ack" do
      w = attach("w")
      bob = attach("bob")
      {_, false} = call_tool(w, "ask", %{"to" => "bob", "request" => "q8"})
      call = Hub.repo().get_by!(Call, from_name: "w", body: "q8")
      args = %{"call_id" => call.id, "wait_seconds" => 30}

      send_line(w, %{
        "type" => "tool",
        "ref" => "await",
        "name" => "await",
        "args" => args,
        "ack" => true
      })

      assert %{"type" => "accepted", "ref" => "await"} = recv(w)
      eventually(fn -> waits("w") == 1 end)
      assert [%{type: :answer, ack: true}] = conn_waits("w")

      answer =
        Task.async(fn -> call_tool(bob, "answer", %{"call_id" => call.id, "text" => "ans8"}) end)

      assert %{"type" => "tool_result", "ref" => "await", "text" => text} = recv(w)
      assert text =~ "ans8"
      assert acks("w") == 1
      assert is_nil(Hub.repo().get!(Call, call.id).answer_delivered_at)

      send_line(w, %{"type" => "ack", "ref" => "await"})
      assert {_, false} = Task.await(answer)
      eventually(fn -> Hub.repo().get!(Call, call.id).answer_delivered_at != nil end)
    end

    # the hub came back after the call closed (answered before the crash, or while the client
    # was away): the outcome is written at once, and still marked only at the ack
    test "on a closed call: held until the ack; a close gives it back to the inbox" do
      w = attach("w")
      bob = attach("bob")
      {_, false} = call_tool(w, "ask", %{"to" => "bob", "request" => "q9"})
      call = Hub.repo().get_by!(Call, from_name: "w", body: "q9")
      {_, false} = call_tool(bob, "answer", %{"call_id" => call.id, "text" => "ans9"})
      assert is_nil(Hub.repo().get!(Call, call.id).answer_delivered_at)

      args = %{"call_id" => call.id, "wait_seconds" => 30}

      send_line(w, %{
        "type" => "tool",
        "ref" => "await",
        "name" => "await",
        "args" => args,
        "ack" => true
      })

      assert %{"type" => "tool_result", "ref" => "await", "text" => text} = recv(w)
      assert text =~ "ans9"
      assert acks("w") == 1
      assert is_nil(Hub.repo().get!(Call, call.id).answer_delivered_at)

      :gen_tcp.close(w)
      eventually(fn -> not Hub.Presence.online?("w") end)
      assert is_nil(Hub.repo().get!(Call, call.id).answer_delivered_at)

      w = attach("w")

      send_line(w, %{
        "type" => "tool",
        "ref" => "await",
        "name" => "await",
        "args" => args,
        "ack" => true
      })

      assert %{"type" => "tool_result", "ref" => "await"} = recv(w)
      send_line(w, %{"type" => "ack", "ref" => "await"})
      eventually(fn -> Hub.repo().get!(Call, call.id).answer_delivered_at != nil end)
    end

    test "an MCP ask kept across a dropped connection waits again asking to confirm" do
      port = mcp("mcp-k")
      attach("bob")

      rpc(port, 3, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => "bob", "request" => "q10", "wait_seconds" => 60}
      })

      await_child(fn -> waits("mcp-k") == 1 end)
      call = Hub.repo().get_by!(Call, from_name: "mcp-k", body: "q10")
      # the server has read `accepted` (written before the wait was recorded) before the drop:
      # a later call's result comes on the same connection after it, and the server handles
      # what it reads in order
      rpc(port, 4, "tools/call", %{"name" => "whoami", "arguments" => %{}})
      assert %{"result" => %{"isError" => false}} = await_line(port, 4)
      stop_connections()
      eventually(fn -> not Hub.Presence.online?("mcp-k") end, 300)

      # it attaches again by itself (a 2 s timer) and waits on the same call with `await`
      await_attach(fn -> waits("mcp-k") == 1 end)
      assert [%{type: :answer, ack: true}] = conn_waits("mcp-k")
      bob = attach("bob")
      {_, false} = call_tool(bob, "answer", %{"call_id" => call.id, "text" => "ans10"})

      assert %{"content" => [%{"text" => text}]} = await_line(port, 3)["result"]
      assert text =~ "ans10"
      eventually(fn -> Hub.repo().get!(Call, call.id).answer_delivered_at != nil end)
      eventually(fn -> acks("mcp-k") == 0 end)
    end
  end

  test "an MCP ask that waits asks to confirm, and confirms once its result is written" do
    port = mcp("mcp-a")
    bob = attach("bob")

    rpc(port, 2, "tools/call", %{
      "name" => "ask",
      "arguments" => %{"to" => "bob", "request" => "q2", "wait_seconds" => 60}
    })

    await_child(fn -> waits("mcp-a") == 1 end)
    assert [%{ack: true}] = conn_waits("mcp-a")
    call = Hub.repo().get_by!(Call, from_name: "mcp-a", body: "q2")
    {_, false} = call_tool(bob, "answer", %{"call_id" => call.id, "text" => "ans2"})

    assert %{"content" => [%{"text" => text}]} = await_line(port, 2)["result"]
    assert text =~ "ans2"
    eventually(fn -> Hub.repo().get!(Call, call.id).answer_delivered_at != nil end)
    eventually(fn -> acks("mcp-a") == 0 end)
  end

  test "an ask --wait whose stdout is closed leaves the answer for the inbox" do
    bob = attach("bob")
    # the reader of the pipe is gone before the answer comes: printing it fails
    line =
      "elixir #{@client} --socket #{Hub.Socket.socket_path()} --as asker-c ask bob q3 --wait 30 | true"

    task = Task.async(fn -> System.cmd("/bin/sh", ["-c", line], stderr_to_stdout: true) end)

    await_child(fn -> waits("asker-c") == 1 end)
    call = Hub.repo().get_by!(Call, from_name: "asker-c", body: "q3")
    {_, false} = call_tool(bob, "answer", %{"call_id" => call.id, "text" => "ans3"})
    Task.await(task, @start_ms)

    eventually(fn -> not Hub.Presence.online?("asker-c") end)
    assert is_nil(Hub.repo().get!(Call, call.id).answer_delivered_at)
    {out, 0} = hub(["--as", "asker-c", "inbox"])
    assert out =~ "ans3"
  end

  test "an ask --wait that prints its answer confirms it" do
    bob = attach("bob")
    task = Task.async(fn -> hub(["--as", "asker-d", "ask", "bob", "q4", "--wait", "30"]) end)

    await_child(fn -> waits("asker-d") == 1 end)
    assert [%{ack: true}] = conn_waits("asker-d")
    call = Hub.repo().get_by!(Call, from_name: "asker-d", body: "q4")
    {_, false} = call_tool(bob, "answer", %{"call_id" => call.id, "text" => "ans4"})

    assert {out, 0} = Task.await(task, @start_ms)
    assert out =~ "ans4"
    eventually(fn -> Hub.repo().get!(Call, call.id).answer_delivered_at != nil end)
  end

  describe "an older side" do
    test "a client that does not ask to confirm is marked at the write" do
      w = attach("w")
      bob = attach("bob")

      send_line(w, %{
        "type" => "tool",
        "ref" => "a5",
        "name" => "ask",
        "args" => %{"to" => "bob", "request" => "q5", "wait_seconds" => 60}
      })

      assert %{"type" => "accepted", "ref" => "a5", "call_id" => id} = recv(w)
      assert [wait] = conn_waits("w")
      refute wait[:ack]
      {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "ans5"})
      assert %{"type" => "tool_result", "ref" => "a5"} = recv(w)
      eventually(fn -> Hub.repo().get!(Call, id).answer_delivered_at != nil end)
      assert acks("w") == 0
    end

    # a hub that knows nothing of confirming answers: it writes the result and never reads
    # what follows; the client prints the answer and ends as before
    test "ask --wait against a hub that does not hold answers prints and exits 0" do
      path =
        Path.join(
          System.tmp_dir!(),
          "aa-#{System.pid()}-#{System.unique_integer([:positive])}.sock"
        )

      on_exit(fn -> File.rm(path) end)

      {:ok, l} =
        :gen_tcp.listen(0, [:binary, packet: :line, active: false, ifaddr: {:local, path}])

      task =
        Task.async(fn ->
          System.cmd(
            "elixir",
            [@client, "--socket", path, "--as", "old-a", "ask", "bob", "q6", "--wait", "30"],
            stderr_to_stdout: true,
            env: [{"HUB_LISTEN", nil}]
          )
        end)

      {:ok, s} = :gen_tcp.accept(l, @start_ms)
      {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())
      :ok = :gen_tcp.send(s, JSON.encode!(%{"type" => "welcome", "name" => "old-a"}) <> "\n")
      assert %{"name" => "ask", "ref" => ref, "ack" => true} = tool_line(s)

      result = %{"type" => "tool_result", "ref" => ref, "text" => "ans6", "is_error" => false}
      :ok = :gen_tcp.send(s, JSON.encode!(result) <> "\n")

      assert {out, 0} = Task.await(task, @start_ms)
      assert out =~ "ans6"
      :gen_tcp.close(s)
      :gen_tcp.close(l)
    end
  end

  # the client's tool line, after whatever it sends first
  defp tool_line(s) do
    {:ok, line} = :gen_tcp.recv(s, 0, child_wait_ms())

    case JSON.decode!(line) do
      %{"type" => "tool"} = tool -> tool
      _ -> tool_line(s)
    end
  end

  defp hub(args),
    do:
      System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path() | args],
        stderr_to_stdout: true,
        env: [{"HUB_LISTEN", nil}]
      )

  defp mcp(name) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        env: [{~c"HUB_NAME", false}, {~c"REX_BLOCK", false}, {~c"REX_SESSION", false}],
        args: [@client, "mcp", "--as", name, "--socket", Hub.Socket.socket_path()]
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

    rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})
    await_line(port, 1, @start_ms)
    await_attach(fn -> Hub.Presence.online?(name) end)
    port
  end

  defp rpc(port, id, method, params) do
    msg = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
    Port.command(port, JSON.encode!(msg) <> "\n")
  end

  defp waits(name), do: length(conn_waits(name))
  defp conn_waits(name), do: conn_state(name, :waits, %{}) |> Map.values()
  defp acks(name), do: map_size(conn_state(name, :acks, %{}))

  defp conn_state(name, key, none) do
    case Registry.lookup(Hub.Presence, name) do
      [{conn, _}] -> Map.fetch!(:sys.get_state(conn), key)
      _ -> none
    end
  end

  defp await_line(port, id, timeout \\ child_wait_ms()) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"id" => ^id} = msg} -> msg
          _ -> await_line(port, id, timeout)
        end
    after
      timeout -> flunk("no line for id #{id} from the MCP server")
    end
  end
end
