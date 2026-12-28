defmodule Hub.RenamedMailTest do
  # A conversation that comes back under another name (its folder name was taken meanwhile, or
  # it was given one) keeps its mail under the old name: its number alone opens nothing. The
  # hub says where the mail is and how to reach each call, and tells its askers the new name.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers, except: [ask: 3, ask: 4]
  import Ecto.Query
  alias Hub.{Call, Event}

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  # a live agent process, named by pid and start as the client names it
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

  # the session's own long-lived connection, under the folder name the hub gives it
  defp session(agent) do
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
      "session_from" => "hook",
      "role" => "listener"
    })

    %{"type" => "welcome", "name" => name} = welcome = recv(sock)
    if secret = welcome["secret"], do: Process.put({:hub_secret, name}, secret)
    {sock, name}
  end

  # one command in a shell of that session: `hub --as NAME ...`
  defp command(agent, name, tool, args) do
    sock =
      attach(name,
        harness: "claude",
        session: agent["session"],
        session_from: "env",
        session_agent: Map.take(agent, ["pid", "started"])
      )

    reply = call_tool(sock, tool, args)
    :gen_tcp.close(sock)
    reply
  end

  defp ask(sock, to, text) do
    {reply, false} = call_tool(sock, "ask", %{"to" => to, "request" => text})
    [_, id] = Regex.run(~r/call (\d+)/, reply)
    String.to_integer(id)
  end

  defp json(sock, tool) do
    {text, false} = call_tool(sock, tool, %{})
    JSON.decode!(text)
  end

  defp ids(box, list), do: for(c <- box[list] || [], do: c["call_id"])
  defp call(id), do: Hub.repo().get!(Call, id)

  defp count(id, kind),
    do:
      Hub.repo().aggregate(from(e in Event, where: e.call_id == ^id and e.kind == ^kind), :count)

  defp lines_to(name),
    do:
      Hub.repo().all(
        from c in Call, where: c.status == "said" and c.to_name == ^name, order_by: c.id
      )

  # the C and D of every case: C took a request and asked one, ended, and D holds its name
  defp taken_name do
    boss = attach("boss")
    c = live_agent("work-claude", "claude:C")
    {sc, "work-claude"} = session(c)
    request = ask(boss, "work-claude", "a request to C")
    assert ids(json(sc, "inbox"), "requests") == [request]
    asked = ask(sc, "boss", "a question of C")
    gone(c, sc, "work-claude")
    {_, false} = call_tool(boss, "answer", %{"call_id" => asked, "text" => "the answer to C"})

    d = live_agent("work-claude", "claude:D")
    {sd, "work-claude"} = session(d)
    # what the asker was told while C was away
    json(boss, "inbox")
    for_d = ask(boss, "work-claude", "a request to D")
    c = live_agent("work-claude", "claude:C")
    %{boss: boss, c: c, d: d, sd: sd, request: request, asked: asked, for_d: for_d}
  end

  test "its folder name taken: told once by inbox, each time by whoami; the commands named " <>
         "leave the other session's request alone" do
    %{c: c, sd: sd, request: request, asked: asked, for_d: for_d} = taken_name()
    {sc, "work-claude-2"} = session(c)

    said =
      "Under work-claude, a name this conversation had: 1 request to answer (call #{request}) and " <>
        "1 answer to a call of yours (call #{asked}). In a shell of this session, " <>
        "`hub --as work-claude status N` shows one and " <>
        "`hub --as work-claude answer N \"TEXT\"` answers one."

    assert json(sc, "whoami")["waiting_elsewhere"] == said
    assert %{"requests" => [], "answers" => [], "previous_session" => ^said} = json(sc, "inbox")
    refute said =~ "inbox" or said =~ "takeover"
    refute Map.has_key?(json(sc, "inbox"), "previous_session")
    assert json(sc, "whoami")["waiting_elsewhere"] == said

    # the answer: read once with the command, it is handed back
    {shown, false} = command(c, "work-claude", "status", %{"call_id" => asked})
    assert %{"answer" => "the answer to C"} = view = JSON.decode!(shown)
    refute Map.has_key?(view, "waiting")
    assert call(asked).answer_delivered_at
    refute json(sc, "whoami")["waiting_elsewhere"] =~ "answer to a call"

    # the request: the same, and what waits there for D is not named to C
    Hub.repo().update_all(from(x in Call, where: x.id == ^for_d),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -60, :second)]
    )

    {shown, false} = command(c, "work-claude", "status", %{"call_id" => request})
    assert JSON.decode!(shown)["request"] == "a request to C"

    {done, false} =
      command(c, "work-claude", "answer", %{"call_id" => request, "text" => "done"})

    assert done =~ "answer to call #{request} recorded"
    refute done =~ "Waiting for you"
    assert call(request).answer == "done"
    refute Map.has_key?(json(sc, "whoami"), "waiting_elsewhere")

    assert %Call{status: "pending", to_session: nil} = call(for_d)
    assert ids(json(sd, "inbox"), "requests") == [for_d]
  end

  test "below a sending command under the lost name: only what is bound to the session" do
    %{c: c, request: request, asked: asked, for_d: for_d} = taken_name()
    {_sc, "work-claude-2"} = session(c)
    ago = DateTime.add(DateTime.utc_now(), -60, :second)
    Hub.repo().update_all(from(x in Call, where: x.id == ^for_d), set: [inserted_at: ago])
    Hub.repo().update_all(from(x in Call, where: x.id == ^asked), set: [answered_at: ago])

    {done, false} =
      command(c, "work-claude", "answer", %{"call_id" => request, "text" => "done"})

    assert done =~
             "\nWaiting for you under work-claude: answers to your calls #{asked}. " <>
               "`hub --as work-claude status N` shows one."

    refute done =~ "#{for_d} from boss"
  end

  test "under its new name, answer and status say under which name the call is" do
    %{c: c, boss: boss, request: request, asked: asked, for_d: for_d} = taken_name()
    {sc, "work-claude-2"} = session(c)

    {text, true} = call_tool(sc, "answer", %{"call_id" => request, "text" => "done"})

    assert text ==
             "call #{request} is not addressed to work-claude-2: this conversation has it under " <>
               "work-claude. Answer it under that name: " <>
               "`hub --as work-claude answer #{request} \"TEXT\"`"

    for id <- [request, asked] do
      {text, true} = call_tool(sc, "status", %{"call_id" => id})

      assert text =~
               "this conversation has it under work-claude: `hub --as work-claude status #{id}`"
    end

    # another session's call is only refused
    {text, true} = call_tool(sc, "answer", %{"call_id" => for_d, "text" => "done"})
    assert text == "call #{for_d} is not addressed to you: boss sent it to work-claude"
    assert {"no call #{for_d} of yours", true} == call_tool(sc, "status", %{"call_id" => for_d})
    refute call(request).status == "answered"
    assert ids(json(boss, "inbox"), "answers") == []
  end

  test "the asker is told the new name once, in a quiet line" do
    %{c: c, boss: boss, request: request} = taken_name()
    {sc, "work-claude-2"} = session(c)
    assert eventually(fn -> match?([_], lines_to("boss")) end)

    assert %{"lines" => [line]} = json(boss, "inbox")
    assert line["from"] == "work-claude-2" and line["quiet"] == true

    assert line["text"] ==
             "From the hub, not written by work-claude-2: the session that has your call " <>
               "#{request} to work-claude runs as work-claude-2 now, by the session number its " <>
               "client gives. It keeps it and can still answer; do not send it again. To write " <>
               "to that session use work-claude-2: work-claude is another session's name now or " <>
               "nobody's, and a `note` on it does not reach it."

    # nothing moved, and a new connection of the session says nothing again
    assert %Call{status: "delivered", to_name: "work-claude"} = call(request)
    :gen_tcp.close(sc)
    {_sc, "work-claude-2"} = session(c)
    # the attach's own task holds the slot while it runs
    await_dispatches()
    :ok = Hub.renamed("work-claude-2", "claude:C")
    assert [_] = lines_to("boss")
    assert count(request, "renamed") == 1
  end

  test "given another name, with nobody under the old one: the same" do
    boss = attach("boss")
    agent = live_agent("work-claude", "claude:C")
    process = Map.take(agent, ["pid", "started"])
    of_c = [session: "claude:C", session_from: "hook", session_agent: process, role: "listener"]

    api = attach("api", of_c)
    [one, two] = for n <- 1..2, do: ask(boss, "api", "request #{n}")
    assert ids(json(api, "inbox"), "requests") == [one, two]
    :gen_tcp.close(api)
    assert eventually(fn -> Hub.Presence.names_of("claude:C") == [] end)

    web = attach("web", of_c)
    assert %{"previous_session" => said} = json(web, "inbox")

    assert said =~
             "Under api, a name this conversation had: 2 requests to answer (calls #{one}, #{two})."

    assert eventually(fn -> match?([_], lines_to("boss")) end)
    assert {_, false} = command(agent, "api", "answer", %{"call_id" => one, "text" => "done"})
    assert %{"lines" => [%{"text" => text}]} = json(boss, "inbox")

    assert text =~
             "the session that has your calls #{one}, #{two} to api runs as web now, by the " <>
               "session number its client gives. It keeps them"

    # with its first name back, the asker is not left with the other one
    :gen_tcp.close(web)
    assert eventually(fn -> Hub.Presence.names_of("claude:C") == [] end)
    _api = attach("api", of_c)
    assert eventually(fn -> length(lines_to("boss")) == 2 end)
    await_dispatches()
    :ok = Hub.renamed("api", "claude:C")
    assert %{"lines" => [%{"text" => text, "from" => "api"}]} = json(boss, "inbox")

    assert text ==
             "From the hub, not written by api: the session that has your call #{two} to api " <>
               "runs as api again, by the session number its client gives. Use that name to " <>
               "write to it."
  end

  test "a name the session is present under now is not another one, and one command under a " <>
         "name renames nobody" do
    boss = attach("boss")
    agent = live_agent("work-claude", "claude:C")
    process = Map.take(agent, ["pid", "started"])
    of_c = [session: "claude:C", session_from: "hook", session_agent: process, role: "listener"]

    api = attach("api", of_c)
    id = ask(boss, "api", "a request")
    assert ids(json(api, "inbox"), "requests") == [id]

    # both at once: api's own connection lists it
    web = attach("web", of_c)
    refute Map.has_key?(json(web, "inbox"), "previous_session")
    refute Map.has_key?(json(web, "whoami"), "waiting_elsewhere")

    await_dispatches()
    for sock <- [web, api], do: :gen_tcp.close(sock)
    assert eventually(fn -> Hub.Presence.names_of("claude:C") == [] end)
    assert {_, false} = command(agent, "other", "whoami", %{})
    # an attach's own task, had it started one, is over once the next one's work is
    await_dispatches()
    assert lines_to("boss") == []
    # nor does a name the session is not present under when the hub looks again
    :ok = Hub.renamed("web", "claude:C")
    assert lines_to("boss") == []
    assert count(id, "renamed") == 0
  end

  test "an answer counts as handed back only for its own session, once its inbox named it" do
    %{c: c, d: d, asked: asked} = taken_name()
    {sc, "work-claude-2"} = session(c)

    read = fn agent -> command(agent, "work-claude", "status", %{"call_id" => asked}) end
    assert {shown, false} = read.(c)
    assert JSON.decode!(shown)["answer"] == "the answer to C"
    refute call(asked).answer_delivered_at

    assert %{"previous_session" => _} = json(sc, "inbox")
    assert {_, false} = read.(d)
    refute call(asked).answer_delivered_at
    assert {_, false} = read.(c)
    assert call(asked).answer_delivered_at
    assert count(asked, "answer_delivered") == 1
  end

  test "an MCP server's attach tells the askers too; a child session has none of it" do
    boss = attach("boss")
    root = "antigravity:00000000-0000-4000-8000-00000000000a"
    child = "antigravity:00000000-0000-4000-8000-00000000000b"
    old = attach("old", session: root, session_from: "call")
    id = ask(boss, "old", "a request")
    assert ids(json(old, "inbox"), "requests") == [id]
    :gen_tcp.close(old)
    assert eventually(fn -> Hub.Presence.names_of(root) == [] end)

    _new = attach("new", session: root, session_from: "call", role: "mcp")
    assert eventually(fn -> match?([%{from_name: "new"}], lines_to("boss")) end)

    # the same call, had a child of that conversation taken it
    Hub.repo().update_all(from(x in Call, where: x.id == ^id), set: [to_session: child])
    assert [{:request, %{id: ^id}}] = Hub.elsewhere("new", child)
    _sub = attach("new", session: child, session_from: "call", session_root: root, role: "mcp")
    assert Hub.Numbers.child?(child)
    assert Hub.elsewhere("new", child) == []
    await_dispatches()
    assert [_] = lines_to("boss")
  end

  test "a wait ends with it once, and it is no mail to the hook that asks" do
    %{c: c} = taken_name()
    {sc, "work-claude-2"} = session(c)
    assert {false, _} = Hub.mail("claude:C")

    {text, false} = call_tool(sc, "inbox", %{"wait_seconds" => 5, "new_only" => true})
    assert JSON.decode!(text)["previous_session"] =~ "Under work-claude, a name this"
    {text, false} = call_tool(sc, "inbox", %{"wait_seconds" => 1, "new_only" => true})
    assert text == "nothing new"
  end

  test "an answer that came after it was listed is said again" do
    %{c: c, boss: boss, asked: asked} = taken_name()
    {sc, "work-claude-2"} = session(c)
    assert %{"previous_session" => _} = json(sc, "inbox")
    later = DateTime.add(DateTime.utc_now(), 1, :second)
    Hub.repo().update_all(from(x in Call, where: x.id == ^asked), set: [answered_at: later])
    assert %{"previous_session" => said} = json(sc, "inbox")
    assert said =~ "1 answer to a call of yours (call #{asked})" and not (said =~ "request")
    :gen_tcp.close(boss)
  end
end
