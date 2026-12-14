defmodule Hub.AskWaitWordTest do
  # A blocking `ask --wait` whose call is told not running (bound to a session that ended, or
  # to a folder name nothing holds now): a client that says it hears the word (`"hears":
  # ["not_running"]` on its tool line) gets one `not_running` frame mid-wait and goes on
  # waiting; the answer and the exit code are as before. One that does not say so (an older
  # client, the MCP server) gets nothing mid-wait, and `inbox` lists the notice as before.
  # not async: real processes, the hub's socket and Presence
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Event

  @client Hub.Test.Helpers.client()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  # an `ask` waits this long: well past a session's end and the check after it, under load
  @wait 8

  setup do
    # where `Hub.tell_unheld/0` starts among the names: the first, before and after
    :persistent_term.put({Hub, :unheld_after}, "")

    on_exit(fn ->
      stop_connections()
      :persistent_term.put({Hub, :unheld_after}, "")
    end)

    :ok
  end

  defp live_agent(base, session) do
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> kill(pid) end)
    {:ok, started} = Hub.AgentProc.started_at(pid)
    %{"pid" => pid, "started" => started, "base" => base, "session" => session}
  end

  defp kill(pid), do: System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true)

  defp gone(agent, sock, name) do
    :gen_tcp.close(sock)
    kill(agent["pid"])
    eventually(fn -> not Hub.AgentProc.alive?("#{agent["pid"]}@#{agent["started"]}") end, 300)
    eventually(fn -> not Hub.Presence.online?(name) end, 300)
  end

  defp attach_as(agent) do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(sock, %{
      "type" => "attach",
      "harness" => "claude",
      "agent" => agent,
      "session" => agent["session"],
      "session_from" => "hook"
    })

    {sock, recv(sock)}
  end

  # an `ask` that waits, from a client that hears the word or not; its call id (ids, to
  # several), and when its wait ends
  defp ask_waiting(sock, to, hears?) do
    line = %{
      "type" => "tool",
      "ref" => "w1",
      "name" => "ask",
      "args" => %{"to" => to, "request" => "q", "wait_seconds" => @wait}
    }

    send_line(sock, if(hears?, do: Map.put(line, "hears", ["not_running"]), else: line))
    ends = System.monotonic_time(:millisecond) + @wait * 1000

    case recv(sock) do
      %{"type" => "accepted", "ref" => "w1", "call_id" => id} -> {id, ends}
      %{"type" => "accepted", "ref" => "w1", "call_ids" => ids} -> {ids, ends}
    end
  end

  # the word was told while the wait was still open (else nothing here was tested)
  defp open?(ends), do: assert(System.monotonic_time(:millisecond) < ends)

  # the wait's own end: its result, nothing before it
  defp ended(sock),
    do: assert(%{"type" => "tool_result", "ref" => "w1"} = recv(sock, (@wait + 4) * 1000))

  defp shown?(id),
    do:
      Hub.repo().exists?(
        from e in Event, where: e.call_id == ^id and e.kind == "not_running_shown"
      )

  defp listed(sock) do
    {text, false} = call_tool(sock, "inbox", %{})
    Enum.map(JSON.decode!(text)["not_running"] || [], & &1["call_id"])
  end

  test "a folder name nothing holds now: one frame mid-wait, then the wait ends as before" do
    a = live_agent("w-claude", "claude:A")
    {sa, %{"type" => "welcome", "name" => "w-claude"}} = attach_as(a)
    y = attach("asker-w")
    {id, ends} = ask_waiting(y, "w-claude", true)
    gone(a, sa, "w-claude")
    Hub.tell_unheld()
    open?(ends)

    assert %{"type" => "not_running", "ref" => "w1", "text" => text} = recv(y)
    assert text =~ "Your call #{id} to w-claude: nothing holds w-claude now"
    # the wait goes on: its result comes at its end, the call still open
    assert %{"is_error" => false} = ended(y)
    assert Hub.repo().get!(Hub.Call, id).status == "pending"
    assert shown?(id)
    assert listed(y) == []
  end

  test "a session that took the call ends: the same frame, with the bound words" do
    a = live_agent("v-claude", "claude:V")
    {sa, %{"type" => "welcome", "name" => "v-claude"}} = attach_as(a)
    y = attach("asker-v")
    {id, ends} = ask_waiting(y, "v-claude", true)
    {_, false} = call_tool(sa, "inbox", %{})
    gone(a, sa, "v-claude")
    # the hub's minute check finds the process of the session the call is bound to gone
    Hub.Numbers.sweep()
    open?(ends)

    assert %{"type" => "not_running", "ref" => "w1", "text" => text} = recv(y, 6_000)
    assert text =~ "Your call #{id} to v-claude went to a session of v-claude that is not running"
    ended(y)
    assert shown?(id)
  end

  test "an ask of several: the word for the one not running, the wait goes on for all" do
    a = live_agent("m1-claude", "claude:M1")
    {sa, %{"type" => "welcome", "name" => "m1-claude"}} = attach_as(a)
    {_sb, %{"type" => "welcome"}} = attach_as(live_agent("m2-claude", "claude:M2"))
    y = attach("asker-m")
    {[one, two], ends} = ask_waiting(y, ["m1-claude", "m2-claude"], true)
    gone(a, sa, "m1-claude")
    Hub.tell_unheld()
    open?(ends)

    assert %{"type" => "not_running", "ref" => "w1", "text" => text} = recv(y)
    assert text =~ "Your call #{one} to m1-claude: nothing holds m1-claude now"
    ended(y)
    assert shown?(one)
    refute shown?(two)
  end

  test "a client that does not say it hears the word: nothing mid-wait, `inbox` lists it" do
    a = live_agent("u-claude", "claude:U")
    {sa, %{"type" => "welcome", "name" => "u-claude"}} = attach_as(a)
    y = attach("asker-u")
    {id, ends} = ask_waiting(y, "u-claude", false)
    gone(a, sa, "u-claude")
    Hub.tell_unheld()
    open?(ends)

    ended(y)
    refute shown?(id)
    assert listed(y) == [id]
  end

  test "the client: `ask --wait` prints the word once on stderr and exits as before" do
    a = live_agent("c-claude", "claude:C")
    {sa, %{"type" => "welcome", "name" => "c-claude"}} = attach_as(a)

    # its stderr in a file of its own, its stdout returned
    err =
      Path.join(
        System.tmp_dir!(),
        "ask-wait-word-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm(err) end)

    args =
      [@client, "--socket", Hub.Socket.socket_path(), "--as", "asker-c"] ++
        ["ask", "c-claude", "q", "--wait", "#{@wait}"]

    task =
      Task.async(fn ->
        System.cmd("sh", ["-c", ~s(exec elixir "$@" 2>"$ERR"), "sh" | args],
          env: [{"ERR", err}, {"HUB_LISTEN", nil}, {"HUB_NAME", nil}]
        )
      end)

    await_child(fn -> Hub.repo().exists?(from c in Hub.Call, where: c.from_name == "asker-c") end)

    id = Hub.repo().one!(from c in Hub.Call, where: c.from_name == "asker-c", select: c.id)
    gone(a, sa, "c-claude")
    Hub.tell_unheld()

    assert {out, 0} = Task.await(task, child_wait_ms())
    word = "hub: Your call #{id} to c-claude: nothing holds c-claude now"
    assert length(String.split(File.read!(err), word)) == 2
    refute out =~ "nothing holds"
  end
end
