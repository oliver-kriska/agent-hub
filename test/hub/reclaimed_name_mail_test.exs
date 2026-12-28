defmodule Hub.ReclaimedNameMailTest do
  # A folder name (`<folder>-claude`, `<folder>-codex`) is its session's, like a phone number:
  # when another session takes it, nothing left for the one before is handed over, and a
  # request to a folder name nobody holds is refused. Names given on purpose are roles and
  # keep their mail.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers, except: [ask: 3, ask: 4]
  import Ecto.Query
  alias Hub.{Call, Endpoint, Event}

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  # A live agent: a process of our own, named by pid and start as the client names it.
  defp live_agent(base, session \\ nil) do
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

  defp attach_as(agent, fields \\ %{}) do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(
      sock,
      Map.merge(%{"type" => "attach", "harness" => "claude", "agent" => agent}, fields)
    )

    {sock, recv(sock)}
  end

  defp ask(sock, to, text) do
    {reply, false} = call_tool(sock, "ask", %{"to" => to, "request" => text})
    [_, id] = Regex.run(~r/call (\d+)/, reply)
    String.to_integer(id)
  end

  defp ask_bound(sock, to, session, text) do
    {reply, false} =
      call_tool(sock, "ask", %{"to" => to, "request" => text, "session" => session})

    [_, id] = Regex.run(~r/call (\d+)/, reply)
    String.to_integer(id)
  end

  defp inbox(sock) do
    {text, false} = call_tool(sock, "inbox", %{})
    JSON.decode!(text)
  end

  defp status(sock, id) do
    {text, _} = call_tool(sock, "status", %{"call_id" => id})
    JSON.decode!(text)
  end

  defp events(id, kind),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == ^kind)

  test "asked while A holds the name, A gone before it took it, B takes the name: B gets " <>
         "nothing, the asker is told" do
    y = attach("asker-y")
    a = live_agent("p-claude", "claude:A")

    {sa, %{"type" => "welcome", "name" => "p-claude"}} =
      attach_as(a, %{"session" => "claude:A", "session_from" => "hook"})

    id = ask(y, "p-claude", "for session A")
    second = ask(y, "p-claude", "a second one")
    # bound to A's session at the ask: stays A's (`not_running` tells its asker), never B's
    bound = ask_bound(y, "p-claude", "claude:A", "for session A only")
    {_, false} = call_tool(y, "say", %{"to" => "p-claude", "text" => "a line for A"})

    gone(a, sa, "p-claude")

    # the time between: the call waits, and status says why and how it ends; not for one
    # bound at the ask
    assert %{"status" => "pending", "waiting" => waiting} = status(y, id)

    assert waiting =~
             "nothing holds p-claude now (its session ended): the call waits for that session to " <>
               "come back (a resume), fails when"

    refute status(y, bound)["waiting"] =~ "nothing holds"

    # a follow-up goes to the same callee, so it is refused the same way
    before = Hub.repo().aggregate(Call, :count)

    {text, true} =
      call_tool(y, "ask", %{"request" => "and also?", "re" => id})

    assert text =~ "nothing holds p-claude now"
    assert Hub.repo().aggregate(Call, :count) == before

    b = live_agent("p-claude", "claude:B")
    {sb, %{"type" => "welcome", "name" => "p-claude"}} = attach_as(b)

    # (no `lines` key when there are none)
    assert %{"requests" => []} = first = inbox(sb)
    refute first["lines"]

    for call <- [Hub.repo().get!(Call, id), Hub.repo().get!(Call, second)] do
      assert call.status == "failed"

      assert call.answer ==
               "not delivered: the session that held p-claude ended before it answered call " <>
                 "#{call.id}; p-claude is another session's now"
    end

    assert %Call{status: "pending", to_session: "claude:A"} = Hub.repo().get!(Call, bound)
    # bound at the ask: the reclaim leaves it, and its status does not say it fails then
    refute status(y, bound)["waiting"] =~ "nothing holds"

    assert %{"status" => "failed"} = status(y, id)

    # the asker gets the failure as an answer
    eventually(fn ->
      ids = for a <- inbox(y)["answers"] || [], a["status"] == "failed", do: a["call_id"]
      id in ids and second in ids
    end)

    # what is asked of B now is B's
    new = ask(y, "p-claude", "for session B")
    {_, false} = call_tool(y, "say", %{"to" => "p-claude", "text" => "a line for B"})
    box = inbox(sb)
    assert [%{"call_id" => ^new}] = box["requests"]
    assert [line] = box["lines"]
    assert inspect(line) =~ "a line for B"
  end

  test "a request to a folder name no session holds is refused, and nothing is stored" do
    y = attach("asker-y")
    a = live_agent("q-claude", "claude:A")
    {sa, %{"type" => "welcome", "name" => "q-claude"}} = attach_as(a)
    gone(a, sa, "q-claude")

    before = Hub.repo().aggregate(Call, :count)
    {text, true} = call_tool(y, "ask", %{"to" => "q-claude", "request" => "anyone?"})

    assert text =~
             "nothing holds q-claude now: a folder name lasts as long as its session; ask a " <>
               "named session, or ask again once a session holds q-claude"

    assert Hub.repo().aggregate(Call, :count) == before
    assert {:error, "nothing holds q-claude now" <> _} = Hub.check("asker-y", "q-claude")

    # a line, the same
    {text, true} = call_tool(y, "say", %{"to" => "q-claude", "text" => "anyone?"})
    assert text =~ "nothing holds q-claude now: a folder name lasts as long as its session"

    # several names, one of them unheld: none is asked
    attach("held-role")

    {text, true} =
      call_tool(y, "ask", %{"to" => ["held-role", "q-claude"], "request" => "anyone?"})

    assert text =~ "to q-claude: nothing holds q-claude now"
    assert text =~ "no call was opened"
    assert Hub.repo().aggregate(Call, :count) == before

    attach("also-held")
    names = ~w(held-role q-claude asker-y unknown-role also-held)
    {text, true} = call_tool(y, "say", %{"to" => names, "text" => "anyone?"})

    assert text =~ "to q-claude: nothing holds q-claude now"
    assert text =~ "no line was sent to anyone. Other available names: held-role,also-held"
    assert Hub.repo().aggregate(Call, :count) == before
  end

  test "a session between turns (its process alive, no connection) still holds its name" do
    y = attach("asker-y")
    a = live_agent("r-claude", "claude:A")
    {sa, %{"type" => "welcome", "name" => "r-claude"}} = attach_as(a)
    :gen_tcp.close(sa)
    eventually(fn -> not Hub.Presence.online?("r-claude") end)

    assert Hub.repo().get_by!(Endpoint, name: "r-claude").name_source == "folder"
    id = ask(y, "r-claude", "wait for me")
    assert Hub.repo().get!(Call, id).status == "pending"
    assert %{"waiting" => waiting} = status(y, id)
    refute waiting =~ "nothing holds"
  end

  test "the same session coming back (a reconnect, its hook re-arming) loses nothing" do
    y = attach("asker-y")
    a = live_agent("s-claude", "claude:A")
    {sa, %{"type" => "welcome", "name" => "s-claude"}} = attach_as(a)
    id = ask(y, "s-claude", "still yours")
    {_, false} = call_tool(y, "say", %{"to" => "s-claude", "text" => "a line, still yours"})
    :gen_tcp.close(sa)
    eventually(fn -> not Hub.Presence.online?("s-claude") end)

    {again, %{"type" => "welcome", "name" => "s-claude"}} = attach_as(a, %{"harness" => "cli"})
    box = inbox(again)
    caught_up(again)
    assert [%{"call_id" => ^id}] = box["requests"]
    assert [line] = box["lines"]
    assert inspect(line) =~ "a line, still yours"
    assert Hub.repo().get!(Call, id).status == "delivered"
  end

  test "an answer to a call the old session asked is not handed to the next one" do
    z = attach("callee-z")
    # no session number: its asks are bound to none
    a = live_agent("t-claude")
    {sa, %{"type" => "welcome", "name" => "t-claude"}} = attach_as(a)
    id = ask(sa, "callee-z", "what is 6 times 7?")
    {_, false} = call_tool(z, "answer", %{"call_id" => id, "text" => "42"})
    eventually(fn -> Hub.repo().get!(Call, id).status == "answered" end)
    gone(a, sa, "t-claude")

    b = live_agent("t-claude")
    {sb, %{"type" => "welcome", "name" => "t-claude"}} = attach_as(b)
    assert %{"answers" => []} = inbox(sb)
    assert [_] = events(id, "answer_dropped")
  end

  test "a call the old session asked and had no answer to is withdrawn; one with a number " <>
         "stays its own" do
    z = attach("callee-z")
    a = live_agent("v-claude")
    {sa, %{"type" => "welcome", "name" => "v-claude"}} = attach_as(a)
    open = ask(sa, "callee-z", "still thinking?")
    gone(a, sa, "v-claude")

    b = live_agent("v-claude")
    {sb, %{"type" => "welcome", "name" => "v-claude"}} = attach_as(b)
    assert %Call{status: "cancelled"} = call = Hub.repo().get!(Call, open)
    assert call.answer =~ "withdrawn: the session that asked it ended"
    assert {_, true} = call_tool(z, "answer", %{"call_id" => open, "text" => "too late"})
    assert %{"answers" => []} = inbox(sb)

    # an asker with a session number: its answer is bound to that number, not dropped
    c = live_agent("w-claude", "claude:C")

    {sc, %{"type" => "welcome", "name" => "w-claude"}} =
      attach_as(c, %{"session" => "claude:C", "session_from" => "hook"})

    numbered = ask(sc, "callee-z", "what is 6 times 7?")
    {_, false} = call_tool(z, "answer", %{"call_id" => numbered, "text" => "42"})
    eventually(fn -> Hub.repo().get!(Call, numbered).status == "answered" end)
    gone(c, sc, "w-claude")

    {_sd, %{"type" => "welcome", "name" => "w-claude"}} =
      attach_as(live_agent("w-claude", "claude:D"))

    assert events(numbered, "answer_dropped") == []
    assert Hub.repo().get!(Call, numbered).from_session == "claude:C"
  end

  test "how much a claim closed is counted, for the doctor and `hub stats`" do
    :ets.delete_all_objects(Hub.Stats.Reclaims)
    on_exit(fn -> :ets.delete_all_objects(Hub.Stats.Reclaims) end)
    # a name is listed from its 11th claim in an hour
    for _ <- 1..10, do: Hub.Stats.reclaim_logged("n-claude", false)
    counted = fn -> Enum.find(Hub.Stats.reclaimed_often(), &(&1.name == "n-claude")) end

    y = attach("asker-y")
    a = live_agent("n-claude")
    {sa, %{"type" => "welcome", "name" => "n-claude"}} = attach_as(a)
    # a request and a line for the first session, an open ask of its own and an answer to one
    ask(y, "n-claude", "for the first")
    {_, false} = call_tool(y, "say", %{"to" => "n-claude", "text" => "a line for the first"})
    ask(sa, "asker-y", "still thinking?")
    answered = ask(sa, "asker-y", "what is 6 times 7?")
    {_, false} = call_tool(y, "answer", %{"call_id" => answered, "text" => "42"})
    eventually(fn -> Hub.repo().get!(Call, answered).status == "answered" end)
    gone(a, sa, "n-claude")

    b = live_agent("n-claude")
    {sb, %{"type" => "welcome", "name" => "n-claude"}} = attach_as(b)
    assert %{last_hour: 11, closed: 4} = counted.()
    gone(b, sb, "n-claude")

    # nothing waited for this one
    {_sc, %{"type" => "welcome", "name" => "n-claude"}} = attach_as(live_agent("n-claude"))
    assert %{last_hour: 12, closed: 4} = counted.()
  end

  test "the same session in a new process (a resume) keeps all of it" do
    y = attach("asker-y")
    z = attach("callee-z")
    # its connections state no number (its claim names session S): everything to and from it
    # is bound to none
    a = live_agent("x-claude", "claude:S")
    {sa, %{"type" => "welcome", "name" => "x-claude"}} = attach_as(a)
    request = ask(y, "x-claude", "for session S")
    {_, false} = call_tool(y, "say", %{"to" => "x-claude", "text" => "a line for S"})
    answered = ask(sa, "callee-z", "what is 6 times 7?")
    open = ask(sa, "callee-z", "still thinking?")
    gone(a, sa, "x-claude")
    {_, false} = call_tool(z, "answer", %{"call_id" => answered, "text" => "42"})
    eventually(fn -> Hub.repo().get!(Call, answered).status == "answered" end)

    # `claude --resume`: the same session, a new process
    again = live_agent("x-claude", "claude:S")
    {sb, %{"type" => "welcome", "name" => "x-claude"}} = attach_as(again)
    assert Hub.repo().get!(Call, request).status == "pending"
    assert Hub.repo().get!(Call, open).status == "pending"
    box = inbox(sb)
    assert [%{"call_id" => ^request}] = box["requests"]
    assert [line] = box["lines"]
    assert inspect(line) =~ "a line for S"
    assert answered in Enum.map(box["answers"], & &1["call_id"])
    assert events(answered, "answer_dropped") == []
  end

  test "/clear, then a hub restart: the MCP server's start-up number is not taken back" do
    y = attach("asker-y")
    a = live_agent("rs-claude", "claude:A")
    # the MCP server states its environment's number (start), the hook after `/clear` the new one
    {mcp, %{"type" => "welcome", "name" => "rs-claude"}} =
      attach_as(a, %{"session" => "claude:A", "session_from" => "start"})

    {hook, %{"type" => "welcome"}} =
      attach_as(a, %{"session" => "claude:B", "session_from" => "hook"})

    assert Hub.repo().get_by!(Hub.Endpoint, name: "rs-claude").agent_session == "claude:B"

    # the restart: connections drop, what was kept in memory is gone
    :gen_tcp.close(mcp)
    :gen_tcp.close(hook)
    eventually(fn -> not Hub.Presence.online?("rs-claude") end)
    :ets.delete_all_objects(Hub.Numbers)

    # the MCP server is back first, with the number from before `/clear`
    {mcp2, %{"type" => "welcome", "name" => "rs-claude"}} =
      attach_as(a, %{"session" => "claude:A", "session_from" => "start"})

    assert Hub.Numbers.current(Hub.AgentProc.key(a)) == nil
    request = ask(y, "rs-claude", "in the gap")
    assert [%{"call_id" => ^request}] = inbox(mcp2)["requests"]
    assert Hub.repo().get!(Call, request).to_session == nil

    # then the hook with the session's own number: nothing it took in the gap is "not running"
    {_hook2, %{"type" => "welcome"}} =
      attach_as(a, %{"session" => "claude:B", "session_from" => "hook"})

    assert Hub.Numbers.current(Hub.AgentProc.key(a)) == "claude:B"
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    assert events(request, "not_running") == []
    refute Map.has_key?(status(y, request), "not_running")
  end

  test "a record behind the session (back to the first one while the hub was down): the hook sets it right" do
    a = live_agent("rb-claude", "claude:A")

    {mcp, %{"type" => "welcome", "name" => "rb-claude"}} =
      attach_as(a, %{"session" => "claude:A", "session_from" => "start"})

    {hook, _} = attach_as(a, %{"session" => "claude:B", "session_from" => "hook"})
    :gen_tcp.close(mcp)
    :gen_tcp.close(hook)
    eventually(fn -> not Hub.Presence.online?("rb-claude") end)
    :ets.delete_all_objects(Hub.Numbers)

    # an in-process `/resume` of A while the hub was down: the record still says B, so the
    # MCP server's start-up A is not taken; the hook's A is, and the record follows it
    {_mcp2, _} = attach_as(a, %{"session" => "claude:A", "session_from" => "start"})
    assert Hub.Numbers.current(Hub.AgentProc.key(a)) == nil
    {_hook2, _} = attach_as(a, %{"session" => "claude:A", "session_from" => "hook"})
    assert Hub.Numbers.current(Hub.AgentProc.key(a)) == "claude:A"
    assert Hub.repo().get_by!(Hub.Endpoint, name: "rb-claude").agent_session == "claude:A"
  end

  test "an MCP server alone (no hook): its start-up number counts as before" do
    a = live_agent("mo-claude", "claude:M")

    {_mcp, %{"type" => "welcome", "name" => "mo-claude"}} =
      attach_as(a, %{"session" => "claude:M", "session_from" => "start"})

    assert Hub.Numbers.current(Hub.AgentProc.key(a)) == "claude:M"
  end

  test "a reader without a number reads what is bound to its own session, not a predecessor's" do
    y = attach("asker-y")
    # an MCP server of an older client: no number; beside it the same session's hook, numbered
    a = live_agent("o-claude")
    {old, %{"type" => "welcome", "name" => "o-claude"}} = attach_as(a)

    {_hook, %{"type" => "welcome", "name" => "o-claude"}} =
      attach_as(a, %{"session" => "claude:N", "session_from" => "hook"})

    # it reads by its process's number, which the hook stated; not another session's
    bound = ask_bound(y, "o-claude", "claude:N", "for this session")
    other = bound_row("o-claude", "claude:other")
    assert [%{"call_id" => ^bound}] = inbox(old)["requests"]
    refute other.id == bound

    # a process that states no number at all: the session its claim named stands in
    k = live_agent("k-claude", "claude:K")
    {sk, %{"type" => "welcome", "name" => "k-claude"}} = attach_as(k)

    mine = bound_row("k-claude", "claude:K")
    theirs = bound_row("k-claude", "claude:other")
    assert [%{"call_id" => id}] = inbox(sk)["requests"]
    assert id == mine.id
    refute id == theirs.id
  end

  test "a name given on purpose keeps its mail for its next holder, as before" do
    y = attach("asker-y")
    named = attach("role-name")
    :gen_tcp.close(named)
    eventually(fn -> not Hub.Presence.online?("role-name") end)

    id = ask(y, "role-name", "for whoever holds the role")
    {_, false} = call_tool(y, "say", %{"to" => "role-name", "text" => "a line for the role"})

    back = attach("role-name")
    box = inbox(back)
    assert [%{"call_id" => ^id}] = box["requests"]
    assert [line] = box["lines"]
    assert inspect(line) =~ "a line for the role"
  end

  test "a Codex folder name follows the same rule" do
    y = attach("asker-y")
    a = live_agent("u-codex", "codex:A")
    {sa, %{"type" => "welcome", "name" => "u-codex"}} = attach_as(a, %{"harness" => "codex"})
    id = ask(y, "u-codex", "for the first Codex")
    gone(a, sa, "u-codex")

    b = live_agent("u-codex", "codex:B")
    {sb, %{"type" => "welcome", "name" => "u-codex"}} = attach_as(b, %{"harness" => "codex"})
    assert %{"requests" => []} = inbox(sb)
    assert Hub.repo().get!(Call, id).status == "failed"
    assert Hub.repo().get_by!(Endpoint, name: "u-codex").name_source == "folder"
  end

  # a request from asker-y to `to` bound to `session`, stored as an ask stores it: the session
  # need not be a live one
  defp bound_row(to, session) do
    Hub.repo().insert!(%Call{
      from_name: "asker-y",
      from_kind: "session",
      to_name: to,
      to_kind: "session",
      to_session: session,
      body: "for #{session}",
      deadline_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      status: "pending",
      hop: 1
    })
  end

  test "/clear, then a resume of the session after it (across a hub restart): its mail stays" do
    y = attach("asker-y")
    # a session S1 claims the name; after /clear its hook states S2 (the same agent process)
    a = live_agent("x-claude", "claude:S1")
    {sa, %{"type" => "welcome", "name" => "x-claude"}} = attach_as(a)

    {hook, %{"type" => "welcome", "name" => "x-claude"}} =
      attach_as(a, %{"session" => "claude:S2", "session_from" => "hook"})

    request = ask(y, "x-claude", "for the session after /clear")
    assert Hub.repo().get_by!(Hub.Endpoint, name: "x-claude").agent_session == "claude:S2"
    :gen_tcp.close(hook)
    gone(a, sa, "x-claude")
    # a hub restart forgets the numbers it kept in memory; the name's session is in the database
    :ets.delete_all_objects(Hub.Numbers)

    # `claude --resume` of S2: the same session as the one asked, in a new process
    {_sb, %{"type" => "welcome", "name" => name}} = attach_as(live_agent("x-claude", "claude:S2"))
    assert name == "x-claude"
    assert Hub.repo().get!(Call, request).status == "pending"
  end
end
