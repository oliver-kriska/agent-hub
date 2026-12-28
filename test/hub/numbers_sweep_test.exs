defmodule Hub.NumbersSweepTest do
  # The slow sweep for session ends no closing connection shows (`Hub.Numbers.sweep/0`, run by
  # `Hub.Sweeper` every `:numbers_sweep_ms`): a process that exited long after its last
  # connection closed, or one that had no connection at its end.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.{Call, Event}

  @kinds ~w(request answer cancelled note undelivered line held not_running)
  @a "T-0000000a-0000-4000-8000-00000000000a"
  @b "T-0000000b-0000-4000-8000-00000000000b"

  setup do
    # numbers are kept in memory for the hub's life, beyond one test's calls
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    # and none left for the next file
    on_exit(fn -> :ets.delete_all_objects(Hub.Numbers) end)
    :ok
  end

  # an agent process that is not running (no process has that pid with that start)
  defp dead(pid), do: %{"pid" => pid, "started" => "Mon Jan  1 00:00:00 2001"}

  defp key(agent), do: Hub.AgentProc.key(agent)

  # A process that runs until the test kills it: its pid, its agent and its key. Killed at the
  # end only while it is that process still (a pid can be reused).
  defp sleeper do
    port = Port.open({:spawn_executable, System.find_executable("sleep")}, args: ["600"])
    {:os_pid, os} = Port.info(port, :os_pid)
    {:ok, started} = Hub.AgentProc.started_at(os)
    process = %{"pid" => os, "started" => started}
    key = Hub.AgentProc.key(process)

    on_exit(fn ->
      if Hub.AgentProc.alive?(key),
        do: System.cmd("kill", [to_string(os)], stderr_to_stdout: true)
    end)

    {os, process, key}
  end

  # a fresh number reported for agent process `key` (a hook's or a command's report)
  defp report!(key, number),
    do: :ok = Hub.Numbers.report(%{key: key, number: number, from: "hook"})

  # A request to `name`, delivered to a connection of session `number` (with `opts`, such as
  # its agent), whose connection then closes. With no gone check in the tests' config, the
  # close tells nothing: that is the case the sweep is for.
  defp held!(caller, name, number, opts \\ []) do
    taker =
      attach(name,
        push: true,
        push_kinds: @kinds,
        session: number,
        session_from: "hook",
        session_agent: opts[:agent]
      )

    {reply, false} = call_tool(caller, "ask", %{"to" => name, "request" => "ping"})
    [_, id] = Regex.run(~r/call (\d+)/, reply)
    id = String.to_integer(id)
    delivered!(id)
    assert call(id).to_session == number
    :gen_tcp.close(taker)
    assert eventually(fn -> not Hub.Presence.serving?(number) end)
    id
  end

  defp call(id), do: Hub.repo().get!(Call, id)
  defp delivered!(id), do: assert(eventually(fn -> call(id).status == "delivered" end))

  defp told(id),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == "not_running")

  # every task the hub started has run (a gone check, a sweep, an offer)
  defp settled!, do: eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

  # A sweeper of this test only: its calls' sweep never runs (an hour), its numbers' every
  # `ms`. The tests' config starts none.
  defp sweeper!(ms, opts \\ []) do
    start_supervised!({Hub.Sweeper, [interval_ms: 3_600_000, numbers_ms: ms, oban: nil] ++ opts})
  end

  describe "the first numbers check after a restart" do
    test "a bound session that died while down is told once without restoring ownership" do
      caller = attach("caller")
      number = "amp:" <> @a
      agent = Map.put(dead(4_000_933), "thread", @a)
      id = held!(caller, "given", number, agent: agent)
      settled!()
      :ets.delete_all_objects(Hub.Numbers)

      sweeper!(150, reconnect_ms: 0)
      assert eventually(fn -> length(told(id)) == 1 end)
      assert %Call{status: "delivered", to_session: ^number} = call(id)
      refute Hub.Numbers.current?(number)
      refute Hub.Numbers.ended?(number)
      assert {status, false} = call_tool(caller, "status", %{"call_id" => id})
      assert Jason.decode!(status)["not_running"] =~ "recorded process"
      assert {all, false} = call_tool(caller, "status", %{})
      assert [%{"process_ended" => true, "call_id" => ^id}] = Jason.decode!(all)["overdue"]
      assert {text, false} = call_tool(caller, "inbox", %{})
      assert [%{"call_id" => ^id, "process_ended" => true}] = Jason.decode!(text)["not_running"]
      caught_up(caller)
      assert {again, false} = call_tool(caller, "inbox", %{})
      assert Jason.decode!(again)["not_running"] in [nil, []]

      {_, live, _} = sleeper()
      back = attach("given", session: number, session_from: "plugin", session_agent: live)
      assert {status, false} = call_tool(caller, "status", %{"call_id" => id})
      refute Jason.decode!(status)["not_running"]
      assert {_, false} = call_tool(back, "answer", %{"call_id" => id, "text" => "back"})
      assert call(id).answer == "back"
    end

    test "a pending ask explicitly bound to a reused pid is covered too" do
      caller = attach("caller")
      number = "claude:chosen"
      agent = dead(String.to_integer(System.pid()))
      callee = attach("given", session: number, session_from: "hook", session_agent: agent)

      {reply, false} =
        call_tool(caller, "ask", %{"to" => "given", "session" => number, "request" => "wait"})

      [_, id] = Regex.run(~r/call (\d+)/, reply)
      id = String.to_integer(id)
      :gen_tcp.close(callee)
      assert eventually(fn -> not Hub.Presence.serving?(number) end)
      settled!()
      :ets.delete_all_objects(Hub.Numbers)

      sweeper!(150, reconnect_ms: 0)
      assert eventually(fn -> length(told(id)) == 1 end)
      assert %Call{status: "pending", to_session: ^number} = call(id)

      # A listener that missed the first offer gets the same process-only wording.
      settled!()
      push = attach("caller", push: true, push_kinds: ["not_running"])
      Hub.sweep()
      assert %{"meta" => %{"notice" => "restart"}, "content" => text} = recv(push, 1000)
      assert text =~ "recorded process"
      assert Hub.inbox("caller").not_running == []
    end

    test "a slow reconnect or a resume under another name outweighs an old dead process" do
      caller = attach("caller")
      {_pid, live, _key} = sleeper()
      slow = held!(caller, "slow", "claude:slow", agent: live)
      resumed = held!(caller, "first", "claude:resume", agent: dead(4_000_934))
      {_, replacement, _} = sleeper()

      other =
        attach("second",
          session: "claude:resume",
          session_from: "hook",
          session_agent: replacement
        )

      :gen_tcp.close(other)
      assert eventually(fn -> not Hub.Presence.serving?("claude:resume") end)
      unknown = held!(caller, "unknown", "claude:unknown")

      invalid =
        held!(caller, "invalid", "claude:invalid", agent: %{"pid" => 45, "started" => "bad"})

      gone = held!(caller, "gone", "claude:gone", agent: dead(4_000_935))
      settled!()
      :ets.delete_all_objects(Hub.Numbers)

      sweeper!(150, reconnect_ms: 0)
      assert eventually(fn -> length(told(gone)) == 1 end)
      for id <- [slow, resumed, unknown, invalid], do: assert(told(id) == [])

      rows = Hub.Tail.after_id(%{call: resumed, name: nil}, 0, Hub.Tail.last_id())
      assert Enum.any?(rows, &(&1["kind"] == "delivered"))
      refute Enum.any?(rows, &(&1["kind"] == "session_process" or &1["meta"]["bound_processes"]))
    end

    test "old calls require the exact session on a folder or pane, never just its name" do
      for {name, source, session} <- [
            {"old", "folder", "claude:old"},
            {"pane", "pane", "claude:pane"},
            {"resumed", "folder", "claude:resumed"},
            {"changed", "folder", "claude:new"},
            {"given", "as", "claude:given"}
          ] do
        Hub.repo().insert!(%Hub.Endpoint{
          name: name,
          kind: "session",
          name_source: source,
          agent_session: session,
          agent_key: key(dead(4_000_936))
        })

        Hub.repo().insert!(%Call{
          from_name: "caller",
          from_kind: "session",
          to_kind: "session",
          to_name: name,
          to_session: "claude:" <> name,
          status: "delivered",
          body: "wait",
          deadline_at: DateTime.add(DateTime.utc_now(), 600)
        })
      end

      {_, _, live} = sleeper()

      Hub.repo().insert!(%Hub.Endpoint{
        name: "alias",
        kind: "session",
        name_source: "pane",
        agent_session: "claude:resumed",
        agent_key: live
      })

      Hub.recover_sessions(DateTime.utc_now(), 0)
      assert ["old", "pane"] == Enum.map(Hub.inbox("caller").not_running, & &1.to_name)
    end
  end

  describe "the sweep tells the ends no closing connection showed" do
    test "a numbered key whose process is dead and never had a connection is told within one sweep" do
      caller = attach("caller")
      gone = key(dead(4_000_901))
      # the session's number came from its hooks; the connection that took the request stated
      # it with no agent key, so the process's key never had a connection
      report!(gone, "claude:s1")
      id = held!(caller, "callee", "claude:s1")
      refute Hub.Presence.agent_present?(gone)
      settled!()
      assert told(id) == []

      sweeper!(100)
      assert eventually(fn -> length(told(id)) == 1 end)
      assert call(id).status == "delivered"
      assert Hub.Numbers.ended?("claude:s1")
      assert Hub.Numbers.current(gone) == nil
      assert {text, false} = call_tool(caller, "inbox", %{})
      assert [notice] = Jason.decode!(text)["not_running"]
      refute Map.has_key?(notice, "process_ended")
    end

    test "a slow exit (alive at the gone check, dead later) is told at the next sweep" do
      {os, process, slow} = sleeper()
      caller = attach("caller")
      id = held!(caller, "callee", "claude:slow", agent: process)

      # the check a closing connection makes (`closed/1` runs it `gone_check_ms` later),
      # while the process still runs: nothing told, the number kept
      Hub.Numbers.gone(slow)
      settled!()
      assert told(id) == []
      assert Hub.Numbers.current(slow) == "claude:slow"

      System.cmd("kill", [to_string(os)])
      assert eventually(fn -> not Hub.AgentProc.alive?(slow) end)
      sweeper!(100)
      assert eventually(fn -> length(told(id)) == 1 end)
      assert Hub.Numbers.ended?("claude:slow")
    end

    test "a live process without a connection is left alone over several sweeps" do
      {_os, process, live} = sleeper()
      caller = attach("caller")
      id = held!(caller, "callee", "claude:between", agent: process)

      for _ <- 1..3, do: assert(Hub.Numbers.sweep() == 1)
      settled!()
      assert told(id) == []
      refute Hub.Numbers.ended?("claude:between")
      assert Hub.Numbers.current(live) == "claude:between"
    end

    test "a process with a connection of any of its keys is not checked" do
      caller = attach("caller")
      process = dead(4_000_902)
      # thread a's connection stays; thread b's closed (its process is not running: a check
      # would end it)
      a = Map.put(process, "thread", @a)
      b = Map.put(process, "thread", @b)
      id = held!(caller, "site-amp-b", "amp:" <> @b, agent: b)

      _open =
        attach("site-amp-a",
          push: true,
          push_kinds: @kinds,
          session: "amp:" <> @a,
          session_from: "plugin",
          session_agent: a
        )

      assert eventually(fn -> Hub.Presence.agent_present?(key(a)) end)
      assert Hub.Numbers.sweep() == 0
      settled!()
      assert told(id) == []
      assert Hub.Numbers.current(key(b)) == "amp:" <> @b
    end

    test "a pid now used by another process is not taken for the old one (PID@START)" do
      caller = attach("caller")
      # this test's own OS process, with a start that is not its own: the key's process ended
      # and its pid was given to another
      reused = %{
        "pid" => String.to_integer(System.pid()),
        "started" => "Mon Jan  1 00:00:00 2001"
      }

      assert {:ok, _} = Hub.AgentProc.started_at(reused["pid"])
      id = held!(caller, "callee", "claude:old-pid", agent: reused)

      # the sweep tells in its own process: told once it returns
      assert Hub.Numbers.sweep() == 1
      assert length(told(id)) == 1
      assert Hub.Numbers.ended?("claude:old-pid")
    end

    test "one notice only: a sweep after gone/1 ran, and a second sweep, say nothing more" do
      caller = attach("caller")
      agent = dead(4_000_903)
      id = held!(caller, "callee", "claude:once", agent: agent)

      Hub.Numbers.gone(key(agent))
      assert length(told(id)) == 1
      assert Hub.Numbers.ended?("claude:once")
      # its keys are forgotten: nothing left to check
      assert Hub.Numbers.sweep() == 0

      other = dead(4_000_904)
      two = held!(caller, "callee2", "claude:twice", agent: other)
      assert Hub.Numbers.sweep() == 1
      assert Hub.Numbers.sweep() == 0
      settled!()
      assert length(told(id)) == 1 and length(told(two)) == 1
    end
  end

  describe "an end that could not be told is tried again" do
    test "calls not read (a database error): the entry stays, the next sweep tells, once" do
      caller = attach("caller")
      agent = dead(4_000_907)
      id = held!(caller, "callee", "claude:busy", agent: agent)

      # every read of the calls owed a notice fails: a temporary table (on the sandbox's one
      # connection, gone with the test) shadows the calls with no such columns
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Hub.repo().query!("CREATE TEMP TABLE hub_calls (id INTEGER)")

          try do
            assert Hub.Numbers.sweep() == 1
          after
            Hub.repo().query!("DROP TABLE temp.hub_calls")
          end
        end)

      assert log =~ "ended session claude:busy not read"
      assert told(id) == []
      refute Hub.Numbers.ended?("claude:busy")
      assert Hub.Numbers.current(key(agent)) == "claude:busy"

      # the next sweep reads them: told once, the entry gone, nothing left to check
      assert Hub.Numbers.sweep() == 1
      assert length(told(id)) == 1
      assert Hub.Numbers.ended?("claude:busy")
      assert Hub.Numbers.sweep() == 0
    end

    test "a retry of an end already told tells nothing more (the ledger is read again)" do
      caller = attach("caller")
      agent = dead(4_000_908)
      id = held!(caller, "callee", "claude:again", agent: agent)
      assert Hub.Numbers.sweep() == 1
      assert length(told(id)) == 1

      # the entry back as a put-back would leave it, its end tried again
      report!(key(agent), "claude:again")
      assert Hub.Numbers.sweep() == 1
      settled!()
      assert length(told(id)) == 1
      assert Hub.Numbers.ended?("claude:again")
    end
  end

  describe "the sweeper's timer" do
    test "numbers_ms 0 (or false) starts no timer" do
      caller = attach("caller")
      id = held!(caller, "callee", "claude:off", agent: dead(4_000_905))

      for off <- [0, false] do
        # nothing told by a timer that does not run (the check itself would tell: below)
        pid = start_supervised!({Hub.Sweeper, interval_ms: 3_600_000, numbers_ms: off, oban: nil})
        assert :sys.get_state(pid).numbers == nil
        # a stray tick does nothing either
        send(pid, :numbers)
        assert :sys.get_state(pid).numbers_check == nil
        stop_supervised!(Hub.Sweeper)
      end

      # the key would be told by a check: the timers above made none
      assert told(id) == []
      assert Hub.Numbers.sweep() == 1
      assert length(told(id)) == 1
    end

    test "with no number held a tick starts no check; with one it does" do
      pid = sweeper!(3_600_000)
      # every request the task supervisor gets is traced to this test
      sup = Process.whereis(Hub.TaskSup)
      :erlang.trace(sup, true, [:receive])
      on_exit(fn -> if Process.alive?(sup), do: :erlang.trace(sup, false, [:receive]) end)

      # a check starts within the tick (a call to the task supervisor), so it has been asked
      # for, or not, once the state read after the tick returns
      send(pid, :numbers)
      :sys.get_state(pid)
      refute check_started?(sup)

      report!(key(dead(4_000_906)), "claude:any")
      send(pid, :numbers)
      :sys.get_state(pid)
      assert check_started?(sup)
      settled!()
    end
  end

  describe "a check that does not return" do
    test "is stopped after 3 intervals and logged; the next tick starts a fresh one" do
      report!(key(dead(4_000_909)), "claude:hung")
      me = self()

      # a check that never returns (a `ps` that hangs)
      hung = fn ->
        send(me, {:check, self()})
        Process.sleep(:infinity)
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          start_supervised!(
            {Hub.Sweeper, interval_ms: 3_600_000, numbers_ms: 50, oban: nil, numbers_fun: hung}
          )

          assert_receive {:check, first}, 1_000
          # a failing run leaves no hung task behind for the next tests' waits
          on_exit(fn -> Process.exit(first, :kill) end)
          assert_receive {:check, second}, 2_000
          on_exit(fn -> Process.exit(second, :kill) end)
          refute first == second
          refute Process.alive?(first)
          stop_supervised!(Hub.Sweeper)
          Process.exit(second, :kill)
        end)

      assert log =~ "a check running for 150 ms or more is stopped"
    end
  end

  # whether the task supervisor was asked to start a task (traced messages received so far;
  # `Task.Supervisor.start_child/2` calls it with `{:start_task, …}`)
  defp check_started?(sup) do
    receive do
      {:trace, ^sup, :receive, {:"$gen_call", _, request}}
      when is_tuple(request) and elem(request, 0) == :start_task ->
        flush_traces(sup)
        true

      {:trace, ^sup, :receive, _} ->
        check_started?(sup)
    after
      0 -> false
    end
  end

  defp flush_traces(sup) do
    receive do
      {:trace, ^sup, :receive, _} -> flush_traces(sup)
    after
      0 -> :ok
    end
  end
end
