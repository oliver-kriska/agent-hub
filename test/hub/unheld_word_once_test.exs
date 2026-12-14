defmodule Hub.UnheldWordOnceTest do
  # One session that waits on its call with `ask --wait` (a client that hears `not_running`)
  # and also has a push listener (Claude Code's hook listener, an Amp plugin's `mcp --push`):
  # the word that its call is not running reaches that session once, as the ask's frame
  # (`Hub.Presence.takers/4`: the waiting ask's round first, as for an answer). Before that
  # it was also pushed: told twice.
  # not async: real processes, the hub's socket and Presence
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Event

  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()
  @kinds ~w(request answer cancelled note undelivered line held not_running)
  @wait 8

  setup do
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

  defp gone(agent, sock, name) do
    :gen_tcp.close(sock)
    kill(agent["pid"])
    eventually(fn -> not Hub.AgentProc.alive?("#{agent["pid"]}@#{agent["started"]}") end, 300)
    eventually(fn -> not Hub.Presence.online?(name) end, 300)
  end

  defp ask_waiting(sock, to, hears? \\ true) do
    line = %{
      "type" => "tool",
      "ref" => "w1",
      "name" => "ask",
      "args" => %{"to" => to, "request" => "q", "wait_seconds" => @wait}
    }

    send_line(sock, if(hears?, do: Map.put(line, "hears", ["not_running"]), else: line))

    %{"type" => "accepted", "ref" => "w1", "call_id" => id} = recv(sock)
    {id, System.monotonic_time(:millisecond) + @wait * 1000}
  end

  # every frame `sock` gets within `ms`, in order
  defp frames(sock, ms, acc \\ []) do
    case :gen_tcp.recv(sock, 0, ms) do
      {:ok, line} -> frames(sock, ms, [JSON.decode!(line) | acc])
      {:error, :timeout} -> Enum.reverse(acc)
    end
  end

  # the first word about call `id` that `sock` gets, however long a loaded hub takes, skipping
  # other frames
  defp word(sock, id, until \\ nil) do
    until = until || System.monotonic_time(:millisecond) + child_wait_ms()

    case :gen_tcp.recv(sock, 0, max(until - System.monotonic_time(:millisecond), 0)) do
      {:ok, line} ->
        case words([JSON.decode!(line)], id) do
          [word] -> word
          [] -> word(sock, id, until)
        end

      {:error, :timeout} ->
        flunk("no word about call #{id}")
    end
  end

  defp words(frames, id) do
    Enum.filter(frames, fn
      %{"type" => "not_running"} ->
        true

      %{"type" => "event", "meta" => %{"kind" => "not_running", "call_id" => c}} ->
        c == to_string(id)

      _ ->
        false
    end)
  end

  defp shown?(id),
    do:
      Hub.repo().exists?(
        from e in Event, where: e.call_id == ^id and e.kind == "not_running_shown"
      )

  test "an ask that hears the word and a push listener of the same session: told once" do
    a = live_agent("o-claude", "claude:O")
    {sa, %{"type" => "welcome", "name" => "o-claude"}} = attach_as(a)

    # the asking session: its push listener, and the `ask --wait` of its shell
    push =
      attach("asker-o", push: true, push_kinds: @kinds, session: "claude:Q", session_from: "hook")

    y = attach("asker-o", session: "claude:Q", session_from: "hook")
    {id, ends} = ask_waiting(y, "o-claude")
    gone(a, sa, "o-claude")
    Hub.tell_unheld()
    assert System.monotonic_time(:millisecond) < ends

    # the ask's frame; then no second word, to either
    assert %{"type" => "not_running", "ref" => "w1"} = word(y, id)
    assert words(frames(y, 1_500), id) == []
    assert words(frames(push, 1_500), id) == []
    assert eventually(fn -> shown?(id) end)
  end

  test "an ask that does not hear the word: the push listener is told, as before" do
    a = live_agent("p-claude", "claude:P")
    {sa, %{"type" => "welcome", "name" => "p-claude"}} = attach_as(a)

    push =
      attach("asker-p", push: true, push_kinds: @kinds, session: "claude:R", session_from: "hook")

    y = attach("asker-p", session: "claude:R", session_from: "hook")
    {id, ends} = ask_waiting(y, "p-claude", false)
    gone(a, sa, "p-claude")
    Hub.tell_unheld()
    assert System.monotonic_time(:millisecond) < ends

    # the push listener's event; then no second word, to either
    assert %{"type" => "event"} = word(push, id)
    assert words(frames(push, 1_500), id) == []
    assert words(frames(y, 1_500), id) == []
    assert eventually(fn -> shown?(id) end)
  end
end
