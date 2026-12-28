defmodule Hub.UnheldNameWordTest do
  # A request to a folder name, asked while a session held it and bound to no session: when
  # that session ends before taking it, nothing holds the name. The asker is told once, and
  # nothing about the call changes: a resume of that session takes it, another session that
  # takes the name fails it, else its deadline does.
  # not async: real processes, the hub's socket and Presence, and call tracing
  use Hub.DataCase, async: false

  import Hub.Test.Helpers, except: [ask: 3, ask: 4]
  import Ecto.Query
  alias Hub.{Call, Event}

  setup do
    # where `Hub.tell_unheld/0` starts among the names: the first, before and after
    :persistent_term.put({Hub, :unheld_after}, "")

    on_exit(fn ->
      stop_connections()
      :persistent_term.put({Hub, :unheld_after}, "")
    end)

    :ok
  end

  # A live agent: a process of our own, named by pid and start as the client names it.
  defp live_agent(base, session) do
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> kill(pid) end)
    {:ok, started} = Hub.AgentProc.started_at(pid)

    %{"pid" => pid, "started" => started, "base" => base, "session" => session}
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp kill(pid), do: System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true)

  # The agent's process ends (the session closed) and its connection with it.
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

    send_line(
      sock,
      %{
        "type" => "attach",
        "harness" => "claude",
        "agent" => agent,
        "session" => agent["session"],
        "session_from" => if(agent["session"], do: "hook")
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)
    )

    {sock, recv(sock)}
  end

  defp ask(sock, to, text, fields \\ %{}) do
    {reply, false} = call_tool(sock, "ask", Map.merge(%{"to" => to, "request" => text}, fields))
    [_, id] = Regex.run(~r/call (\d+)/, reply)
    String.to_integer(id)
  end

  defp inbox(sock) do
    {text, false} = call_tool(sock, "inbox", %{})
    JSON.decode!(text)
  end

  defp told(id),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == "not_running")

  # a session that held `name`, two requests asked of it, and its end before it took them
  defp ended_with_two(y, name \\ "p-claude", session \\ "claude:A") do
    a = live_agent(name, session)
    {sa, %{"type" => "welcome", "name" => ^name}} = attach_as(a)
    one = ask(y, name, "for session A")
    two = ask(y, name, "a second one")
    gone(a, sa, name)
    {one, two}
  end

  test "nothing holds the name: the asker is told once, live and in its inbox; the call stays" do
    y = attach("asker-y", push: true, push_kinds: ["not_running"])
    {one, two} = ended_with_two(y)
    before = Hub.repo().get!(Call, one)
    assert Hub.unheld_calls?()

    Hub.tell_unheld()

    for id <- [one, two] do
      assert %{"meta" => %{"kind" => "not_running", "call_id" => cid}, "content" => text} =
               recv(y)

      assert cid == to_string(id)

      assert text =~
               "Your call #{id} to p-claude: nothing holds p-claude now (its session ended): " <>
                 "call #{id} waits for that session to come back (a resume), fails when " <>
                 "another session takes the name, else at its deadline."
    end

    # once: a second check tells nothing, and has nothing left to look at
    Hub.tell_unheld()
    refute Hub.unheld_calls?()
    assert [%Event{}] = told(one)
    assert [%Event{}] = told(two)

    # nothing about the calls changes
    now = Hub.repo().get!(Call, one)
    assert now.deadline_at == before.deadline_at
    assert now.next_attempt_at == before.next_attempt_at

    for id <- [one, two] do
      assert %Call{status: "pending", to_session: nil} = Hub.repo().get!(Call, id)
    end
  end

  test "the numbers check tells it, with no number held" do
    y = attach("asker-y")
    {one, two} = ended_with_two(y)
    # numbers other tests left (the table lives as long as the hub)
    :ets.delete_all_objects(Hub.Numbers)
    refute Hub.Numbers.any?()

    start_supervised!({Hub.Sweeper, interval_ms: 3_600_000, numbers_ms: 100, oban: nil})
    assert eventually(fn -> told(one) != [] and told(two) != [] end)
  end

  test "a session whose process still runs (no connection, between turns) is not told" do
    y = attach("asker-y")
    a = live_agent("p-claude", "claude:A")
    {sa, %{"name" => "p-claude"}} = attach_as(a)
    id = ask(y, "p-claude", "for session A")
    :gen_tcp.close(sa)
    eventually(fn -> not Hub.Presence.online?("p-claude") end, 300)

    Hub.tell_unheld()
    assert told(id) == []
    assert Hub.unheld_calls?()
  end

  test "the inbox lists it with why; a resume of that session takes the call" do
    y = attach("asker-y")
    {one, two} = ended_with_two(y)
    Hub.tell_unheld()

    assert %{"not_running" => [%{"call_id" => ^one, "why" => why}, %{"call_id" => ^two}]} =
             inbox(y)

    assert why =~ "nothing holds p-claude now (its session ended): call #{one} waits"

    # the same session again (`claude --resume`): its name, and the requests asked of it
    {sa, %{"type" => "welcome", "name" => "p-claude"}} =
      attach_as(live_agent("p-claude", "claude:A"))

    assert %{"requests" => requests} = inbox(sa)
    assert Enum.map(requests, & &1["call_id"]) |> Enum.sort() == [one, two]

    # The hub records delivery after writing the inbox reply but before reading this socket again.
    for id <- [one, two] do
      assert {text, false} = call_tool(sa, "status", %{"call_id" => id})
      assert %{"call_id" => ^id, "status" => "delivered"} = JSON.decode!(text)
    end
  end

  test "told before its asker looked, held again since: the inbox leaves it out" do
    y = attach("asker-y")
    {one, _two} = ended_with_two(y)
    Hub.tell_unheld()
    {_sa, _} = attach_as(live_agent("p-claude", "claude:A"))
    eventually(fn -> Hub.Presence.online?("p-claude") end, 300)
    assert told(one) != []
    refute Map.has_key?(inbox(y), "not_running")
  end

  test "status keeps a resumable request and drops the warning when the name returns" do
    y = attach("asker-y")
    {one, _} = ended_with_two(y)
    Hub.tell_unheld()
    {text, false} = call_tool(y, "status", %{})
    first = Enum.find(JSON.decode!(text)["overdue"], &(&1["call_id"] == one))
    assert first["not_running"] =~ "nothing holds p-claude now"
    assert first["not_running"] =~ "a resume"
    refute first["not_running"] =~ "cancel"

    {_sa, %{"name" => "p-claude"}} = attach_as(live_agent("p-claude", "claude:A"))
    {text, false} = call_tool(y, "status", %{})
    assert JSON.decode!(text)["overdue"] == []
  end

  test "a resumed session takes the request then exits: a new notice even after a late inbox ack" do
    y = attach("asker-y")
    {one, two} = ended_with_two(y)
    Hub.tell_unheld()
    assert %{not_running: [first, second]} = Hub.inbox("asker-y")
    Hub.taken(%{requests: [], answers: [], not_running: [first]})

    a = live_agent("p-claude", "claude:A")
    {sa, %{"name" => "p-claude"}} = attach_as(a)
    assert %{"requests" => [_, _]} = inbox(sa)
    assert eventually(fn -> Hub.repo().get!(Call, two).to_session == "claude:A" end)
    gone(a, sa, "p-claude")
    Hub.Numbers.sweep()
    assert eventually(fn -> length(told(two)) == 2 end)
    Hub.taken(%{requests: [], answers: [], not_running: [second]})

    assert %{"not_running" => items} = inbox(y)
    assert Enum.map(items, & &1["call_id"]) == [one, two]
    refute Enum.any?(items, & &1["why"])
    refute inbox(y)["not_running"]
    {text, false} = call_tool(y, "status", %{"call_id" => one})
    latest = Enum.max_by(told(one), & &1.id)
    assert JSON.decode!(text)["not_running_since"] == DateTime.to_iso8601(latest.inserted_at)
  end

  test "the caller gets all three reminders if the resumed name does not take the call" do
    y = attach("asker-y")
    {one, _} = ended_with_two(y)
    Hub.tell_unheld()
    {_sa, %{"name" => "p-claude"}} = attach_as(live_agent("p-claude", "claude:A"))
    # A sweep skips a request while the attach's dispatch holds its slot.
    await_dispatches()
    now = DateTime.utc_now()

    for {seconds, field} <- [
          {301, :undelivered_at},
          {7202, :still_undelivered_at},
          {82801, :last_undelivered_at}
        ] do
      Hub.sweep(DateTime.add(now, seconds))
      assert Map.fetch!(Hub.repo().get!(Call, one), field)
    end
  end

  test "the sweep offers a missed notice once to a returning push listener" do
    y = attach("asker-y")
    {one, two} = ended_with_two(y)
    Hub.tell_unheld()
    {_, false} = call_tool(y, "cancel", %{"call_id" => two})
    :gen_tcp.close(y)
    push = attach("asker-y", push: true, push_kinds: ["not_running"])
    Hub.sweep()
    assert %{"meta" => %{"kind" => "not_running", "call_id" => id}} = recv(push, 1000)
    assert id == to_string(one)
    Hub.sweep()
    assert {:error, :timeout} = recv(push, 100)
    refute inbox(push)["not_running"]
  end

  test "one liveness check per name, however many calls wait for it" do
    y = attach("asker-y")
    {one, two} = ended_with_two(y)
    {three, four} = ended_with_two(y, "q-claude", "claude:Q")

    # the checks `Hub.tell_unheld/0` makes, counted by a tracer of this process
    me = self()
    counter = spawn(fn -> count_checks(me, 0) end)
    on_exit(fn -> Process.exit(counter, :kill) end)
    assert Code.ensure_loaded?(Hub.AgentProc)
    assert :erlang.trace_pattern({Hub.AgentProc, :alive?, 1}, true, [:local]) == 1
    :erlang.trace(self(), true, [:call, {:tracer, counter}])

    try do
      Hub.tell_unheld()
    after
      :erlang.trace(self(), false, [:call])
      :erlang.trace_pattern({Hub.AgentProc, :alive?, 1}, false, [:local])
    end

    # every trace message is with the counter before it is asked
    ref = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _, ^ref}, 1000
    send(counter, :done)
    assert_receive {:checks, 2}, 1000
    assert Enum.all?([one, two, three, four], &(told(&1) != []))
  end

  defp count_checks(to, n) do
    receive do
      {:trace, _, :call, {Hub.AgentProc, :alive?, _}} -> count_checks(to, n + 1)
      :done -> send(to, {:checks, n})
    end
  end

  # `n` open requests to `name`, bound to no session, written directly (the oldest ids)
  defp open_requests(name, n) do
    now = DateTime.utc_now()

    row = %{
      from_name: "asker-z",
      from_kind: "session",
      to_name: name,
      to_kind: "session",
      body: "x",
      hop: 1,
      status: "pending",
      deadline_at: DateTime.add(now, 3600, :second),
      inserted_at: now,
      updated_at: now
    }

    {^n, _} = Hub.repo().insert_all(Call, List.duplicate(row, n))
  end

  defp held_name(name) do
    {_sa, %{"name" => ^name}} = attach_as(live_agent(name, "claude:#{name}"))
  end

  test "requests to held names, however many and however old, do not hide an unheld one" do
    y = attach("asker-y")
    # 200 rows were the whole window when it was taken by id: the call after them waited
    held_name("held-claude")
    open_requests("held-claude", 200)
    assert Hub.unheld_calls?()
    {one, two} = ended_with_two(y)

    Hub.tell_unheld()
    assert told(one) != [] and told(two) != []
    assert Hub.repo().aggregate(from(e in Event, where: e.kind == "not_running"), :count) == 2
  end

  test "the names a run looks at are bounded; the next run goes on after the last one" do
    y = attach("asker-y")
    held_name("a-claude")
    open_requests("a-claude", 1)
    {one, _two} = ended_with_two(y)

    # one name a run: a-claude (held) first, then p-claude (nothing holds it)
    Hub.tell_unheld(1)
    assert told(one) == []
    Hub.tell_unheld(1)
    assert told(one) != []
  end

  test "a run that fills its 200 rows keeps its place: the next tells the rest, then goes on" do
    y = attach("asker-y")
    {one, _two} = ended_with_two(y)
    open_requests("p-claude", 199)
    {three, _four} = ended_with_two(y, "q-claude", "claude:Q")

    count = fn ->
      Hub.repo().aggregate(from(e in Event, where: e.kind == "not_running"), :count)
    end

    # one name a run: p-claude's oldest 200 of 201, and the place stays at p-claude
    Hub.tell_unheld(1)
    assert told(one) != [] and count.() == 200
    assert :persistent_term.get({Hub, :unheld_after}) == ""
    # its last one, and on past it
    Hub.tell_unheld(1)
    assert count.() == 201 and told(three) == []
    Hub.tell_unheld(1)
    assert told(three) != []
  end

  test "a run that reaches the last name goes on from the first, and the next starts there" do
    y = attach("asker-y")
    held_name("a-claude")
    open_requests("a-claude", 1)
    {one, _two} = ended_with_two(y)

    # after every name: the run starts over at the first and sees both
    :persistent_term.put({Hub, :unheld_after}, "zz")
    Hub.tell_unheld(5)
    assert told(one) != []
    # fewer than a run's bound left: the next run starts at the first
    assert :persistent_term.get({Hub, :unheld_after}) == ""

    # a full page: the next run goes on after its last name
    Hub.tell_unheld(1)
    assert :persistent_term.get({Hub, :unheld_after}) == "a-claude"
  end

  test "not for a call bound to a session or a name given on purpose; a held one is kept" do
    y = attach("asker-y")

    # bound to a session at the ask: `Hub.not_running/2` tells that one, with its own words
    b = live_agent("bound-claude", "claude:B")
    {sb, %{"name" => "bound-claude"}} = attach_as(b)
    bound = ask(y, "bound-claude", "for B only", %{"session" => "claude:B"})
    gone(b, sb, "bound-claude")

    # a name given on purpose, offline
    role = attach("role-r")
    :gen_tcp.close(role)
    eventually(fn -> not Hub.Presence.online?("role-r") end, 300)
    named = ask(y, "role-r", "for the role")

    refute Hub.unheld_calls?()
    Hub.tell_unheld()
    assert told(named) == []
    assert Enum.all?(told(bound), &(&1.body =~ "is not running: its process ended"))

    for item <- Map.get(inbox(y), "not_running", []) do
      assert item["call_id"] == bound
      refute Map.has_key?(item, "why")
    end

    # held: its session runs; looked at each minute, as it may end before it takes the call
    a = live_agent("held-claude", "claude:H")
    {_sa, %{"name" => "held-claude"}} = attach_as(a)
    held = ask(y, "held-claude", "for a running session")
    assert Hub.unheld_calls?()
    Hub.tell_unheld()
    assert told(held) == []
  end
end
