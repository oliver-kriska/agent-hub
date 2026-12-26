defmodule Hub.SessionNumbersTest do
  # Numbers on calls (`Hub.Numbers`): a call's two ends are sessions, not only names. The two
  # cases of 2026-11-23: call 216 (a request pushed into two sessions under one name) and call
  # 221 (an answer pushed into a session that never asked). Plain connections that send
  # numbers stand in for the clients.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.{Call, Event}

  @kinds ~w(request answer cancelled note undelivered line held not_running)

  setup do
    # numbers are kept in memory for the hub's life, beyond one test's calls
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  # a push connection of `name` that counts as session `number` (of agent process `key`)
  defp session(name, number, opts \\ []) do
    attach(
      name,
      [
        push: Keyword.get(opts, :push, true),
        push_kinds: @kinds,
        session: number,
        session_from: Keyword.get(opts, :from, "hook"),
        session_agent: opts[:agent]
      ]
      |> Keyword.merge(Keyword.drop(opts, [:push, :from, :agent]))
    )
  end

  defp agent(pid), do: %{"pid" => pid, "started" => "Mon Jan  1 00:00:00 2001"}

  defp ask!(sock, to, text \\ "ping") do
    {reply, false} = call_tool(sock, "ask", %{"to" => to, "request" => text})
    [_, id] = Regex.run(~r/call (\d+)/, reply)
    {String.to_integer(id), reply}
  end

  defp call(id), do: Hub.repo().get!(Call, id)

  # whether the caller's `status` of call `id` says its session is not running
  defp not_running?(sock, id) do
    {text, false} = call_tool(sock, "status", %{"call_id" => id})
    Map.has_key?(Jason.decode!(text), "not_running")
  end

  defp events(id, kind),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == ^kind)

  # the next pushed event of `kind` within `ms`, or nil
  defp pushed(sock, kind, ms \\ 3_000) do
    case recv(sock, ms) do
      %{"type" => "event", "meta" => %{"kind" => ^kind}} = e -> e
      %{"type" => "event"} -> pushed(sock, kind, ms)
      _ -> nil
    end
  end

  # the next event pushed to `sock`, whatever its kind
  defp next_event(sock) do
    case recv(sock, 3_000) do
      %{"type" => "event"} = e -> e
      other -> flunk("no event pushed: #{inspect(other)}")
    end
  end

  # A line said to `name` by `by`, once everything before it has been offered: each push
  # connection of `name` that gets nothing else first has its next event this line. Proves
  # that nothing was pushed to it before, without waiting for nothing to come.
  defp mark(by, name) do
    {_, false} = call_tool(by, "say", %{"to" => name, "text" => "MARK"})
    :ok
  end

  defp marked?(sock), do: next_event(sock)["meta"]["kind"] == "line"

  defp shown!(id, kind), do: eventually(fn -> events(id, kind) != [] end)

  # every offer the hub started in a task has run (an answer, a line, a cancel are offered
  # from tasks): what was not pushed by now was not offered to that connection
  defp settled!, do: eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

  defp key(agent), do: Hub.AgentProc.key(agent)

  # how long a start-up claim waits for the number's lock, for this test
  defp claim_wait(ms) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.put(old, :claim_wait_ms, ms))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  # a process waiting for a claim lock (`Hub.Numbers.claiming/2`)
  defp waiting?(pid) do
    case Process.info(pid, :current_function) do
      {:current_function, {Process, :sleep, 1}} -> true
      {:current_function, {Hub.Numbers, :lock, 3}} -> true
      _ -> false
    end
  end

  # this test VM: an agent process that is alive, so the gone check finds it running
  defp live_agent do
    pid = String.to_integer(System.pid())
    {:ok, started} = Hub.AgentProc.started_at(pid)
    %{"pid" => pid, "started" => started}
  end

  defp delivered!(id), do: eventually(fn -> call(id).status == "delivered" end)

  defp inbox(sock, args \\ %{}) do
    {text, _} = call_tool(sock, "inbox", args)
    Jason.decode!(text)
  end

  defp ids(list), do: Enum.map(list || [], & &1["call_id"])

  describe "call 216: a request reaches one session" do
    test "two sessions under one name: one gets it, and its note and cancel; a third never" do
      caller = attach("caller")
      s1 = session("callee", "claude:s1")
      s2 = session("callee", "claude:s2")

      {id, _} = ask!(caller, "callee")
      delivered!(id)

      bound = call(id).to_session
      assert bound in ["claude:s1", "claude:s2"]
      {got, other} = if bound == "claude:s1", do: {s1, s2}, else: {s2, s1}

      assert pushed(got, "request")["meta"]["call_id"] == to_string(id)
      [delivered] = events(id, "delivered")
      assert delivered.meta["session"] == bound
      refute Map.has_key?(delivered.meta, "connections")

      s3 = session("callee", "claude:s3")
      {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "more"})
      assert pushed(got, "note")
      shown!(id, "note_shown")

      assert ids(inbox(other)["requests"]) == []
      assert ids(inbox(s3)["requests"]) == []
      assert ids(inbox(got)["requests"]) == [id]

      {_, false} = call_tool(caller, "cancel", %{"call_id" => id})
      assert pushed(got, "cancelled")
      shown!(id, "cancel_shown")

      # neither the request, the note nor the cancel came before this line
      mark(caller, "callee")
      assert marked?(other)
      assert marked?(s3)
    end

    test "a connection without a number still gets an unbound request beside the session" do
      caller = attach("caller")
      s1 = session("callee", "claude:s1")
      plain = attach("callee", push: true, push_kinds: @kinds)

      {id, _} = ask!(caller, "callee")
      delivered!(id)

      assert call(id).to_session == "claude:s1"
      assert pushed(s1, "request")
      assert pushed(plain, "request")
    end
  end

  describe "call 221: an answer reaches the session that asked" do
    test "pushed only to the asker's session; another session's inbox does not list it" do
      s1 = session("asker", "claude:s1")
      s2 = session("asker", "claude:s2")
      callee = attach("callee", push: true, push_kinds: @kinds)

      {id, _} = ask!(s1, "callee")
      assert call(id).from_session == "claude:s1"
      assert pushed(callee, "request")
      {_, false} = call_tool(callee, "answer", %{"call_id" => id, "text" => "42"})

      assert pushed(s1, "answer")["meta"]["call_id"] == to_string(id)
      shown!(id, "answer_delivered")
      mark(callee, "asker")
      assert marked?(s2)
      assert ids(inbox(s2)["answers"]) == []
    end

    test "an inbox wait of another session does not take it; the asker's inbox lists it" do
      # Neither pushes: an answer reaches them only through a wait. The other session alone
      # waits, so without numbers its wait would take the answer.
      s1 = session("asker", "claude:s1", push: false)
      s2 = session("asker", "claude:s2", push: false)
      callee = attach("callee", push: true, push_kinds: @kinds)

      {id, _} = ask!(s1, "callee")
      assert pushed(callee, "request")
      ref2 = tool(s2, "inbox", %{"wait_seconds" => 2, "new_only" => true})
      eventually(fn -> Hub.Presence.listening("asker") == "waiting" end)
      {_, false} = call_tool(callee, "answer", %{"call_id" => id, "text" => "42"})

      {waited, _} = await_result(s2, ref2, 5_000)
      refute waited =~ "42"
      assert call(id).answer_delivered_at == nil
      assert ids(inbox(s1)["answers"]) == [id]
    end

    test "an ask's own wait gets its answer whatever number its connection counts as now" do
      key = agent(4_000_050)
      asker = session("asker", "claude:a1", agent: key, push: false)
      callee = attach("callee", push: true, push_kinds: @kinds)

      ref = tool(asker, "ask", %{"to" => "callee", "request" => "q", "wait_seconds" => 10})
      id = String.to_integer(pushed(callee, "request")["meta"]["call_id"])
      assert call(id).from_session == "claude:a1"

      # its process reports another session meanwhile: the waiting connection counts as it
      _hook = session("asker", "claude:a2", agent: key, push: false)
      assert Hub.Presence.numbers("asker") == ["claude:a2"]

      {_, false} = call_tool(callee, "answer", %{"call_id" => id, "text" => "42"})
      {text, _} = await_result(asker, ref, 10_000)
      assert text =~ "42"
    end

    test "an ask to several names stamps the asker's number on each call" do
      asker = session("asker", "claude:m1")
      w1 = attach("w1", push: true, push_kinds: @kinds)
      w2 = attach("w2", push: true, push_kinds: @kinds)

      {_, false} = call_tool(asker, "ask", %{"to" => ["w1", "w2"], "request" => "both"})

      for w <- [w1, w2] do
        id = String.to_integer(pushed(w, "request")["meta"]["call_id"])
        assert call(id).from_session == "claude:m1"
        {_, false} = call_tool(w, "answer", %{"call_id" => id, "text" => "ok"})
        assert pushed(asker, "answer")["meta"]["call_id"] == to_string(id)
      end
    end
  end

  describe "regression guard: connections without numbers" do
    test "a request and its answer go to every connection of the name, as before numbers" do
      a1 = attach("asker", push: true, push_kinds: @kinds)
      a2 = attach("asker", push: true, push_kinds: @kinds)
      c1 = attach("callee", push: true, push_kinds: @kinds)
      c2 = attach("callee", push: true, push_kinds: @kinds)

      {id, _} = ask!(a1, "callee")
      delivered!(id)
      r1 = pushed(c1, "request")
      r2 = pushed(c2, "request")
      assert r1 == r2 and r1["meta"]["call_id"] == to_string(id)

      [delivered] = events(id, "delivered")
      assert delivered.meta["connections"] == 2
      refute Map.has_key?(delivered.meta, "session")
      assert %{from_session: nil, to_session: nil} = call(id)

      {_, false} = call_tool(c1, "answer", %{"call_id" => id, "text" => "42"})
      # the asking connection is offered it too: an answer is not skipped for its sender
      e1 = pushed(a1, "answer")
      e2 = pushed(a2, "answer")
      assert e1 == e2 and e1["meta"]["call_id"] == to_string(id)
    end

    test "a call with no numbers on it (as every call made before them) reaches numbered sessions" do
      plain = attach("caller")
      gone = attach("callee")
      :gen_tcp.close(gone)
      eventually(fn -> not Hub.Presence.online?("callee") end)
      {id, _} = ask!(plain, "callee")
      :gen_tcp.close(plain)
      assert %{from_session: nil, to_session: nil} = call(id)

      asker = session("caller", "claude:x")
      callee = session("callee", "claude:c")
      assert pushed(callee, "request")["meta"]["call_id"] == to_string(id)
      {_, false} = call_tool(callee, "answer", %{"call_id" => id, "text" => "42"})
      assert pushed(asker, "answer")["meta"]["call_id"] == to_string(id)
    end

    # Mixed: a name with numbered sessions and connections without a number. One with no
    # number is reached by the name, as before numbers: it gets what is bound to another
    # session of its name too. A numbered session of another number gets none of it.
    test "mixed names: a connection without a number gets the bound note, cancel and answer" do
      s1 = session("asker", "claude:c1")
      plain_a = attach("asker", push: true, push_kinds: @kinds)
      n1 = session("callee", "claude:n1")
      plain_c = attach("callee", push: true, push_kinds: @kinds)

      {a, _} = ask!(s1, "callee", "first")
      {b, _} = ask!(s1, "callee", "second")
      for id <- [a, b], do: shown!(id, "delivered")
      assert %{from_session: "claude:c1", to_session: "claude:n1"} = call(a)
      assert %{to_session: "claude:n1"} = call(b)

      for sock <- [n1, plain_c] do
        got = for _ <- 1..2, do: pushed(sock, "request")["meta"]["call_id"]
        assert Enum.sort(got) == Enum.sort([to_string(a), to_string(b)])
      end

      # a session of each name with another number comes after
      s2 = session("asker", "claude:c2")
      n2 = session("callee", "claude:n2")

      {_, false} = call_tool(s1, "note", %{"call_id" => a, "text" => "more"})
      assert pushed(n1, "note")["meta"]["call_id"] == to_string(a)
      assert pushed(plain_c, "note")["meta"]["call_id"] == to_string(a)
      shown!(a, "note_shown")

      {_, false} = call_tool(s1, "cancel", %{"call_id" => b})
      assert pushed(n1, "cancelled")["meta"]["call_id"] == to_string(b)
      assert pushed(plain_c, "cancelled")["meta"]["call_id"] == to_string(b)
      shown!(b, "cancel_shown")

      {_, false} = call_tool(n1, "answer", %{"call_id" => a, "text" => "42"})
      assert pushed(s1, "answer")["meta"]["call_id"] == to_string(a)
      assert pushed(plain_a, "answer")["meta"]["call_id"] == to_string(a)
      shown!(a, "answer_delivered")

      mark(s1, "callee")
      assert marked?(n2)
      mark(plain_c, "asker")
      assert marked?(s2)
    end

    test "mixed names, the 221 wait: a wait without a number takes the answer, another session's not" do
      s1 = session("asker", "claude:a1", push: false)
      s2 = session("asker", "claude:a2", push: false)
      plain = attach("asker")
      callee = attach("callee", push: true, push_kinds: @kinds)

      {id, _} = ask!(s1, "callee")
      assert pushed(callee, "request")
      ref2 = tool(s2, "inbox", %{"wait_seconds" => 3, "new_only" => true})
      ref = tool(plain, "inbox", %{"wait_seconds" => 10, "new_only" => true})
      eventually(fn -> waiting_count("asker") == 2 end)
      {_, false} = call_tool(callee, "answer", %{"call_id" => id, "text" => "42"})

      {text, _} = await_result(plain, ref, 10_000)
      assert ids(Jason.decode!(text)["answers"]) == [id]
      {waited, _} = await_result(s2, ref2, 5_000)
      refute waited =~ "42"
    end
  end

  describe "one current number per agent process" do
    test "a fresh report moves only the connections of its own agent process" do
      _a = session("callee", "claude:a", agent: agent(4_000_010), from: "env")
      _b = session("callee", "claude:b", agent: agent(4_000_011), from: "env")
      assert Enum.sort(Hub.Presence.numbers("callee")) == ["claude:a", "claude:b"]

      _hook = session("callee", "claude:a2", agent: agent(4_000_010), push: false)
      assert Enum.sort(Hub.Presence.numbers("callee")) == ["claude:a2", "claude:b"]

      # a stale start-up report does not move it back
      _late = session("callee", "claude:a", agent: agent(4_000_010), from: "start")

      assert Enum.sort(Hub.Presence.numbers("callee")) == ["claude:a2", "claude:b"]
    end

    test "another start-up number of a process that has one moves nothing" do
      mcp_key = agent(4_000_020)
      _mcp = session("callee", "claude:old", agent: mcp_key, from: "start")
      assert Hub.Numbers.current(key(mcp_key)) == "claude:old"
      assert Hub.Numbers.current_from(key(mcp_key)) == "start"

      # another start-up number of its process (a `hub next` with the same environment after a
      # /clear the hub did not see) moves nothing: the first stays
      _again = session("callee", "claude:other", agent: mcp_key, from: "start")
      assert Hub.Numbers.current(key(mcp_key)) == "claude:old"
      refute Hub.Numbers.ended?("claude:old")
    end

    test "a bad number is none: no session, nothing stamped" do
      _sink = attach("sink")

      for bad <- ["claude:no such", "other:1", "claude:", String.duplicate("a", 300), 5] do
        sock = session("odd", bad, agent: agent(4_000_022))
        {text, false} = call_tool(sock, "whoami", %{})
        refute Map.has_key?(Jason.decode!(text), "session")
        {id, _} = ask!(sock, "sink")
        assert call(id).from_session == nil
        :gen_tcp.close(sock)
      end

      assert Hub.Numbers.current(key(agent(4_000_022))) == nil

      # a source the hub does not know is a start-up one: provisional
      sock = session("odd", "claude:fine", agent: agent(4_000_024), from: "rumour")
      {text, false} = call_tool(sock, "whoami", %{})
      assert %{"session" => "claude:fine", "session_from" => "start"} = Jason.decode!(text)
      assert Hub.Numbers.current_from(key(agent(4_000_024))) == "start"

      # an agent key over 80 bytes is none: the number is the connection's own, moving nothing
      long = %{"pid" => 4_000_023, "started" => String.duplicate("x", 80)}
      sock = session("odd", "claude:long", agent: long)
      assert Hub.Numbers.current(key(long)) == nil
      {text, false} = call_tool(sock, "whoami", %{})
      assert %{"session" => "claude:long"} = Jason.decode!(text)
    end
  end

  # Call 311: a session with the MCP entry and no hook. Its MCP server states its start-up
  # number (`start`); the hub counts it while nothing fresher is known.
  describe "a start-up number while nothing fresher is known" do
    test "an MCP ask before any shell command is stamped; its answer goes to that session only" do
      op = attach("op", push: true, push_kinds: @kinds)
      m1 = session("pa", "claude:m1", agent: agent(4_000_310), from: "start")
      m2 = session("pa", "claude:m2", agent: agent(4_000_311), from: "start")

      {text, false} = call_tool(m1, "whoami", %{})
      assert %{"session" => "claude:m1", "session_from" => "start"} = Jason.decode!(text)

      {id, _} = ask!(m1, "op")
      assert pushed(op, "request")["meta"]["call_id"] == to_string(id)
      assert call(id).from_session == "claude:m1"

      {_, false} = call_tool(op, "answer", %{"call_id" => id, "text" => "42"})
      assert pushed(m1, "answer")["meta"]["call_id"] == to_string(id)
      # the second session of the label got nothing before the mark
      mark(op, "pa")
      assert marked?(m2)
      assert ids(inbox(m2)["answers"]) == []
    end

    test "/clear without a hook: the number stays with its process, and what is bound reaches it" do
      op = attach("op")
      key = agent(4_000_312)
      mcp = session("pa", "claude:c1", agent: key, from: "start")
      {req, _} = ask!(op, "pa")
      delivered!(req)
      assert pushed(mcp, "request")
      assert call(req).to_session == "claude:c1"

      # after /clear nothing fresh comes; a reconnect states the same start-up number
      :gen_tcp.close(mcp)
      await_attach(fn -> not Hub.Presence.serving?("claude:c1") end)
      back = session("pa", "claude:c1", agent: key, from: "start")
      assert Hub.Numbers.current(key(key)) == "claude:c1"
      assert Hub.Numbers.current_from(key(key)) == "start"
      {_, false} = call_tool(op, "note", %{"call_id" => req, "text" => "more"})
      assert pushed(back, "note")["meta"]["call_id"] == to_string(req)
      refute Hub.Numbers.ended?("claude:c1")
    end

    test "its hook's report of the same number changes nothing" do
      caller = attach("caller", push: true, push_kinds: @kinds)
      key = agent(4_000_313)
      mcp = session("callee", "claude:h1", agent: key, from: "start")
      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(mcp, "request")
      before = call(id)

      _hook = session("callee", "claude:h1", agent: key, push: false)
      assert Hub.Numbers.current(key(key)) == "claude:h1"
      assert Hub.Numbers.current_from(key(key)) == "hook"
      {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "more"})
      assert pushed(mcp, "note")["meta"]["call_id"] == to_string(id)
      settled!()
      assert events(id, "not_running") == []
      assert Map.drop(call(id), [:updated_at]) == Map.drop(before, [:updated_at])
    end

    test "its hook's report of another number moves it and tells the caller" do
      caller = attach("caller", push: true, push_kinds: @kinds)
      key = agent(4_000_314)
      mcp = session("callee", "claude:v1", agent: key, from: "start")
      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(mcp, "request")
      assert call(id).to_session == "claude:v1"

      _hook = session("callee", "claude:v2", agent: key, push: false)
      assert pushed(caller, "not_running")["meta"]["call_id"] == to_string(id)
      assert Hub.Numbers.ended?("claude:v1")
      assert Hub.Numbers.current(key(key)) == "claude:v2"
    end

    test "a fresh report of the number from another process takes it; the first is reached by name" do
      op = attach("op")
      a_key = agent(4_000_315)
      a = session("pa", "claude:r1", agent: a_key, from: "start")
      assert Hub.Numbers.current(key(a_key)) == "claude:r1"
      {id, _} = ask!(op, "pa")
      delivered!(id)
      assert pushed(a, "request")["meta"]["call_id"] == to_string(id)
      assert call(id).to_session == "claude:r1"

      # the session resumed in another process, with a hook there: what is bound to the
      # number goes there now; the first, number-less again, is offered it as any connection
      # without a number is (as before numbers)
      b = session("pa", "claude:r1", agent: agent(4_000_316), push: true, push_kinds: @kinds)
      assert Hub.Numbers.current(key(a_key)) == nil
      {text, false} = call_tool(a, "whoami", %{})
      refute Map.has_key?(Jason.decode!(text), "session")

      {_, false} = call_tool(op, "note", %{"call_id" => id, "text" => "more"})
      assert pushed(b, "note")["meta"]["call_id"] == to_string(id)
      assert pushed(a, "note")["meta"]["call_id"] == to_string(id)

      # a start-up number another process holds fresh is not taken
      c_key = agent(4_000_317)
      _c = session("pa", "claude:r1", agent: c_key, from: "start")
      assert Hub.Numbers.current(key(c_key)) == nil
    end

    test "a start-up number held by another process stays with the first" do
      a_key = agent(4_000_318)
      b_key = agent(4_000_319)
      _a = session("pa", "claude:f1", agent: a_key, from: "start")
      _b = session("pa", "claude:f1", agent: b_key, from: "start")
      assert Hub.Numbers.current(key(a_key)) == "claude:f1"
      assert Hub.Numbers.current(key(b_key)) == nil
    end

    test "a number the session moved on from is not taken; one whose process is gone is (a resume)" do
      key = agent(4_000_320)
      _old = session("pa", "claude:x1", agent: key, push: false)
      _new = session("pa", "claude:x2", agent: key, push: false)
      eventually(fn -> Hub.Numbers.ended?("claude:x1") end)

      stale_key = agent(4_000_321)
      _stale = session("pa", "claude:x1", agent: stale_key, from: "start")
      assert Hub.Numbers.current(key(stale_key)) == nil
      assert Hub.Numbers.ended?("claude:x1")

      # a process that is gone: its number ended `:gone`; a new process with that session id
      # (a resume after a restart) takes it, and it runs again
      gone_key = agent(4_000_322)
      gone = session("pa", "claude:g1", agent: gone_key, push: false)
      :gen_tcp.close(gone)
      await_attach(fn -> not Hub.Presence.serving?("claude:g1") end)
      Hub.Numbers.gone(key(gone_key))
      assert Hub.Numbers.ended?("claude:g1")

      resumed_key = agent(4_000_323)
      _resumed = session("pa", "claude:g1", agent: resumed_key, from: "start")
      assert Hub.Numbers.current(key(resumed_key)) == "claude:g1"
      refute Hub.Numbers.ended?("claude:g1")
    end

    test "a session moving on from a number: a start-up claim of it that came meanwhile goes" do
      # a claim between the move and its end mark (`Hub.not_running/2` writes the mark)
      claim_key = agent(4_000_325)
      _claim = session("pa", "claude:mv1", agent: claim_key, from: "start")
      assert Hub.Numbers.current(key(claim_key)) == "claude:mv1"

      Hub.Numbers.ended("claude:mv1", :moved)
      assert Hub.Numbers.current(key(claim_key)) == nil
      refute Hub.Numbers.current?("claude:mv1")

      # the control: a process gone keeps nobody from it (a resume takes it)
      _again = session("pa", "claude:mv2", agent: agent(4_000_326), from: "start")
      Hub.Numbers.ended("claude:mv2", :gone)
      assert Hub.Numbers.current(key(agent(4_000_326))) == "claude:mv2"
    end

    test "start-up claims of one number at once: one process holds it" do
      for round <- 1..20 do
        number = "claude:race-#{round}"

        1..16
        |> Enum.map(fn i ->
          k = key(agent(4_100_000 + round * 100 + i))
          Task.async(fn -> Hub.Numbers.report(%{key: k, start: number}) end)
        end)
        |> Task.await_many()

        holders = :ets.match(Hub.Numbers, {:"$1", number, :_, :_})
        assert length(holders) == 1, "round #{round}: #{inspect(holders)}"
      end
    end

    test "two claims at once: the second waits for the first's check and insert, then is refused" do
      a = key(agent(4_000_330))
      b = key(agent(4_000_331))
      n = "claude:lk1"

      # A waits as long as the test holds the lock: it cannot give up meanwhile
      claim_wait(60_000)

      task =
        Hub.Numbers.claiming(n, fn ->
          # B inside its claim: checked, not inserted yet
          refute Hub.Numbers.current?(n)
          task = Task.async(fn -> Hub.Numbers.report(%{key: a, start: n}) end)
          # A cannot check before B has inserted: it waits for the number's lock
          eventually(fn -> waiting?(task.pid) end)
          Hub.Numbers.keep_claim(b, n)
          task
        end)

      assert Task.await(task) == :ok
      assert Hub.Numbers.current(b) == n
      assert Hub.Numbers.current(a) == nil
    end

    test "a claim lock whose holder died is taken over at once" do
      n = "claude:dl1"
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, _}
      :ets.insert(Hub.Numbers, {{:claim, n}, dead, nil, nil})

      a = key(agent(4_000_338))
      Hub.Numbers.report(%{key: a, start: n})
      assert Hub.Numbers.current(a) == n
      assert :ets.lookup(Hub.Numbers, {:claim, n}) == []
    end

    test "a claim that waits too long for the number's lock is dropped, said in the log" do
      claim_wait(0)
      n = "claude:gu1"
      a = key(agent(4_000_339))

      # the lock is held (here, by this process) for longer than the claim waits
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Hub.Numbers.claiming(n, fn ->
            Hub.Numbers.report(%{key: a, start: n})
            # the holder's lock is still its own once the claim has given up
            send(self(), {:lock, :ets.lookup(Hub.Numbers, {:claim, n})})
          end)
        end)

      assert log =~ "a start-up claim of #{n} was dropped"
      assert Hub.Numbers.current(a) == nil
      me = self()
      assert_received {:lock, [{{:claim, ^n}, ^me, nil, nil}]}
      # and freed when the holder is done
      assert :ets.lookup(Hub.Numbers, {:claim, n}) == []
    end

    test "a fresh report between a claim's check and its insert: the claim goes" do
      a = key(agent(4_000_332))
      b = key(agent(4_000_333))
      n = "claude:fr1"

      # A checked (nothing held), then B reports it fresh, then A inserts
      refute Hub.Numbers.current?(n)
      assert Hub.Numbers.report(%{key: b, number: n, from: "hook"}) == :ok
      Hub.Numbers.keep_claim(a, n)
      assert {Hub.Numbers.current(b), Hub.Numbers.current(a)} == {n, nil}
    end

    test "a move marks the old number before report returns: a claim right after is refused" do
      k = key(agent(4_000_334))
      assert Hub.Numbers.report(%{key: k, number: "claude:sm1", from: "hook"}) == :ok

      assert Hub.Numbers.report(%{key: k, number: "claude:sm2", from: "hook"}) ==
               {:moved, "claude:sm1"}

      # no `Hub.not_running/2` has run: the mark is report's own
      assert Hub.Numbers.ended?("claude:sm1")

      stale = key(agent(4_000_335))
      Hub.Numbers.report(%{key: stale, start: "claude:sm1"})
      assert Hub.Numbers.current(stale) == nil
    end

    test "a move from a number another process holds fresh (a resume there) marks nothing" do
      k = key(agent(4_000_336))
      there = key(agent(4_000_337))
      assert Hub.Numbers.report(%{key: k, number: "claude:rs1", from: "hook"}) == :ok
      assert Hub.Numbers.report(%{key: there, number: "claude:rs1", from: "hook"}) == :ok

      assert Hub.Numbers.report(%{key: k, number: "claude:rs2", from: "hook"}) ==
               {:moved, "claude:rs1"}

      refute Hub.Numbers.ended?("claude:rs1")
      assert Hub.Numbers.current(there) == "claude:rs1"
    end

    test "a process that ends with only a start-up number tells the calls bound to it" do
      caller = attach("caller", push: true, push_kinds: @kinds)
      key = agent(4_000_324)
      mcp = session("callee", "claude:e1", agent: key, from: "start")
      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(mcp, "request")
      assert call(id).to_session == "claude:e1"

      # what the gone check (off in the tests' config) runs once its last connection closed
      :gen_tcp.close(mcp)
      await_attach(fn -> not Hub.Presence.serving?("claude:e1") end)
      Hub.Numbers.gone(key(key))
      assert pushed(caller, "not_running")["meta"]["call_id"] == to_string(id)
      assert Hub.Numbers.ended?("claude:e1")
    end
  end

  describe "not running (3a)" do
    test "a process that moves to another session: the asker is told once, the call stays" do
      caller = attach("caller", push: true, push_kinds: @kinds)
      key = agent(4_000_001)
      mcp = session("callee", "claude:old", agent: key, from: "start")
      _hook = session("callee", "claude:old", agent: key, push: false)

      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(mcp, "request")
      before = call(id)
      assert before.to_session == "claude:old"

      # its hook reports the session after /clear: the MCP server above counts as it too
      _hook = session("callee", "claude:new", agent: key, push: false)

      notice = pushed(caller, "not_running")
      assert notice["meta"]["call_id"] == to_string(id)
      assert notice["content"] =~ "not running"
      shown!(id, "not_running_shown")
      assert Hub.Numbers.ended?("claude:old")

      # told once: another sign says nothing more
      Hub.not_running("claude:old", :gone)
      mark(mcp, "caller")
      assert marked?(caller)
      assert length(events(id, "not_running")) == 1

      # no call closed or marked: the row is as it was
      after_ = call(id)
      assert Map.drop(after_, [:updated_at]) == Map.drop(before, [:updated_at])
    end

    test "an end of a number that is some process's current one marks nothing and tells nothing" do
      caller = attach("caller")
      key = agent(4_000_007)
      callee = session("callee", "claude:r1", agent: key)
      {id, _} = ask!(caller, "callee")
      delivered!(id)
      :gen_tcp.close(callee)
      eventually(fn -> not Hub.Presence.serving?("claude:r1") end)

      # resumed: a fresh report of the number is in, though no connection has it now (a hook
      # session between turns); a late sign of its end changes nothing
      assert Hub.Numbers.current(key(key)) == "claude:r1"
      Hub.not_running("claude:r1", :moved)
      refute Hub.Numbers.ended?("claude:r1")
      assert events(id, "not_running") == []
    end

    test "a process that is gone: told once, listed in inbox when not taken live" do
      # after the closed connection has left presence
      config = Application.get_env(:hub, :hub)
      Application.put_env(:hub, :hub, Keyword.put(config, :gone_check_ms, 200))
      on_exit(fn -> Application.put_env(:hub, :hub, config) end)

      caller = attach("caller")
      gone = session("callee", "claude:s1", agent: agent(4_000_002))

      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(gone, "request")
      :gen_tcp.close(gone)

      # a 200 ms timer, a `ps` and a database write
      eventually(fn -> events(id, "not_running") != [] end, 500)
      assert call(id).status == "delivered"

      listed = inbox(caller)
      assert ids(listed["not_running"]) == [id]
      assert listed["note"] =~ "`not_running`"
      assert ids(inbox(caller)["not_running"]) == []
    end

    # Pushed once and not listed again, so `status` keeps it until the session is seen again: a session
    # whose wake or append failed after the hub wrote it (Codex, the Amp plugin) finds it there.
    test "`status` says the session is not running, after the push, until the call closes" do
      caller = attach("caller", push: true, push_kinds: @kinds)
      key = agent(4_000_040)
      mcp = session("callee", "claude:st-old", agent: key, from: "start")
      _hook = session("callee", "claude:st-old", agent: key, push: false)

      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(mcp, "request")
      {before, false} = call_tool(caller, "status", %{"call_id" => id})
      refute Jason.decode!(before)["not_running"]

      _hook = session("callee", "claude:st-new", agent: key, push: false)
      assert pushed(caller, "not_running")
      shown!(id, "not_running_shown")
      assert ids(inbox(caller)["not_running"]) == []

      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      status = Jason.decode!(text)
      assert status["status"] == "delivered"

      assert status["not_running"] =~
               ~r/^the session of callee that took it was not running (just now|.* ago): the call waits for that session until its deadline\. To reach the session callee has now, cancel it and ask again$/

      assert status["not_running_since"]

      # the callee's own `status` does not give it the caller's advice
      {text, false} = call_tool(mcp, "status", %{"call_id" => id})
      refute Jason.decode!(text)["not_running"]

      # the session, resumed, answers: nothing more to say
      {_, false} = call_tool(mcp, "answer", %{"call_id" => id, "text" => "late"})
      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      refute Jason.decode!(text)["not_running"]
    end

    # Said while the hub last knew the session as not running and has not seen it since.
    test "`status` stops saying it once the number is seen again, and not after a hub restart" do
      caller = attach("caller", push: true, push_kinds: @kinds)
      key = agent(4_000_043)
      mcp = session("callee", "claude:rs-old", agent: key, from: "start")
      hook = session("callee", "claude:rs-old", agent: key, push: false)

      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(mcp, "request")

      moved = session("callee", "claude:rs-new", agent: key, push: false)
      assert pushed(caller, "not_running")
      assert not_running?(caller, id)

      # a hub restart: no connection of the callee's, nothing in the numbers' table, the
      # ledger kept: nothing seen since, still said
      Enum.each([mcp, hook, moved], &:gen_tcp.close/1)
      eventually(fn -> not Hub.Presence.serving?("claude:rs-new") end)
      :ets.delete_all_objects(Hub.Numbers)
      assert not_running?(caller, id)
      assert call(id).status == "delivered"

      # the session resumed in another process: its number reported again, said no more
      _resumed = session("callee", "claude:rs-old", agent: agent(4_000_044), push: false)
      eventually(fn -> Hub.Numbers.current?("claude:rs-old") end)
      refute not_running?(caller, id)
    end

    # A held call stays `delivered`: its caller is told as well (the docs said otherwise).
    test "a held call's caller is told too" do
      caller = attach("caller", push: true, push_kinds: @kinds)
      key = agent(4_000_041)
      mcp = session("callee", "claude:h-old", agent: key, from: "start")
      _hook = session("callee", "claude:h-old", agent: key, push: false)

      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(mcp, "request")
      {_, false} = call_tool(mcp, "hold", %{"call_id" => id, "text" => "approve it?"})
      assert pushed(caller, "held")

      _hook = session("callee", "claude:h-new", agent: key, push: false)
      assert pushed(caller, "not_running")["meta"]["call_id"] == to_string(id)
    end

    # The Amp plugin before this kind named seven: it is not pushed there (that plugin stops at
    # a kind it does not know), and `inbox` lists it once instead.
    test "a push connection that does not name not_running gets it listed, not pushed" do
      seven = ~w(request answer cancelled note undelivered line held)
      caller = attach("caller", push: true, push_kinds: seven)
      key = agent(4_000_042)
      mcp = session("callee", "claude:k-old", agent: key, from: "start")
      _hook = session("callee", "claude:k-old", agent: key, push: false)

      {id, _} = ask!(caller, "callee")
      delivered!(id)
      assert pushed(mcp, "request")

      _hook = session("callee", "claude:k-new", agent: key, push: false)
      eventually(fn -> events(id, "not_running") != [] end, 1_000)
      settled!()
      assert pushed(caller, "not_running", 500) == nil
      assert events(id, "not_running_shown") == []

      assert ids(inbox(caller)["not_running"]) == [id]
      assert ids(inbox(caller)["not_running"]) == []
    end

    test "answers owed to the previous session stay with it; the new one gets one line" do
      old_key = agent(4_000_003)
      old = session("asker", "claude:old", agent: old_key)
      callee = attach("callee", push: true, push_kinds: @kinds)
      {id, _} = ask!(old, "callee")
      assert pushed(callee, "request")
      :gen_tcp.close(old)
      eventually(fn -> not Hub.Presence.serving?("claude:old") end)
      # the positive sign: its process is gone (the check `closed/1` runs a moment later)
      Hub.Numbers.gone(key(old_key))
      assert Hub.Numbers.ended?("claude:old")

      new = session("asker", "claude:new", agent: agent(4_000_004))
      {_, false} = call_tool(callee, "answer", %{"call_id" => id, "text" => "42"})

      listed = inbox(new)
      assert ids(listed["answers"]) == []

      assert listed["previous_session"] ==
               "answers owed to an ended session of this label: #{id} (`status N`)"

      refute Map.has_key?(inbox(new), "previous_session")
      settled!()
      assert call(id).answer_delivered_at == nil
      mark(callee, "asker")
      assert marked?(new)

      {status, false} = call_tool(new, "status", %{"call_id" => id})
      assert status =~ "42"

      # the previous session comes back (a resume): its answer reaches it, and it runs again
      back = session("asker", "claude:old", agent: old_key)
      assert pushed(back, "answer")["meta"]["call_id"] == to_string(id)
      refute Hub.Numbers.ended?("claude:old")
    end

    test "a late answer is listed again to the new session, which was told of the expiry" do
      old_key = agent(4_000_050)
      old = session("asker", "claude:old", agent: old_key)
      callee = attach("callee", push: true, push_kinds: @kinds)
      {id, _} = ask!(old, "callee")
      delivered!(id)
      :gen_tcp.close(old)
      eventually(fn -> not Hub.Presence.serving?("claude:old") end)
      Hub.Numbers.gone(key(old_key))

      past = DateTime.add(DateTime.utc_now(), -60, :second)
      Hub.repo().update_all(from(c in Call, where: c.id == ^id), set: [deadline_at: past])
      Hub.sweep()
      assert call(id).status == "expired"

      new = session("asker", "claude:new", agent: agent(4_000_051))
      line = "answers owed to an ended session of this label: #{id} (`status N`)"
      assert inbox(new)["previous_session"] == line
      refute Map.has_key?(inbox(new), "previous_session")

      {_, false} = call_tool(callee, "answer", %{"call_id" => id, "text" => "42"})
      assert inbox(new)["previous_session"] == line
      refute Map.has_key?(inbox(new), "previous_session")
    end

    test "an ask to a name with a new session says the earlier calls stayed behind" do
      caller = attach("caller")
      s1_key = agent(4_000_005)
      s1 = session("callee", "claude:s1", agent: s1_key)
      {id, _} = ask!(caller, "callee")
      delivered!(id)
      :gen_tcp.close(s1)
      eventually(fn -> not Hub.Presence.serving?("claude:s1") end)
      Hub.Numbers.gone(key(s1_key))

      _s2 = session("callee", "claude:s2")
      ref = tool(caller, "ask", %{"to" => "callee", "request" => "again"})
      %{"type" => "tool_result", "ref" => ^ref, "warning" => warning} = recv(caller)

      # where the callee stands, then that the earlier calls stayed behind
      assert warning ==
               "callee takes requests by push: this goes to it now. " <>
                 "callee has a new session since your call #{id}; it stayed with the previous " <>
                 "one (`status N` shows each)."
    end

    # Only a positive sign (moved, gone) makes a session "previous". One with no connection
    # now (between two hook listeners, in the middle of a turn) has not ended.
    test "two live sessions of one name, one with no connection: nothing is said" do
      a1 = session("asker", "claude:a1", agent: agent(4_000_030))
      callee = session("callee", "claude:c1", agent: agent(4_000_032))
      caller = attach("caller")

      {mine, _} = ask!(a1, "callee", "mine")
      {theirs, _} = ask!(caller, "callee", "theirs")
      for id <- [mine, theirs], do: shown!(id, "delivered")
      :gen_tcp.close(a1)
      :gen_tcp.close(callee)
      eventually(fn -> not Hub.Presence.online?("callee") end)
      eventually(fn -> not Hub.Presence.serving?("claude:a1") end)

      a2 = session("asker", "claude:a2", agent: agent(4_000_031))
      c2 = session("callee", "claude:c2", agent: agent(4_000_033))
      {_, false} = call_tool(c2, "answer", %{"call_id" => mine, "text" => "42"})
      refute Map.has_key?(inbox(a2), "previous_session")

      ref = tool(caller, "ask", %{"to" => "callee", "request" => "again"})
      reply = recv(caller)
      assert %{"type" => "tool_result", "ref" => ^ref} = reply
      # where the callee stands, and nothing about the session before
      assert reply["warning"] == reply["callee"]["sentence"]
    end

    test "a given name after /clear and a hub restart: its MCP server states the hook's number, nothing is 'not running'" do
      caller = session("caller", "claude:k9", agent: agent(4_000_090))
      key = agent(4_000_091)
      # after `/clear`: the hook states n1, the MCP server's environment still names n0
      hook = session("given", "claude:n1", agent: key, push: false)
      mcp = session("given", "claude:n0", agent: key, from: "start")

      # the restart: connections drop, what was kept in memory is gone
      :gen_tcp.close(hook)
      :gen_tcp.close(mcp)
      eventually(fn -> not Hub.Presence.online?("given") end)
      :ets.delete_all_objects(Hub.Numbers)

      # the MCP server is back first and states the number its hook recorded (ClaudeNumber)
      mcp2 = session("given", "claude:n1", agent: key, from: "start")
      {id, _} = ask!(caller, "given", "in the gap")
      assert pushed(mcp2, "request")["meta"]["call_id"] == to_string(id)
      delivered!(id)
      assert call(id).to_session == "claude:n1"

      # then the hook with the same number: no move, so nothing it took reads as not running
      _hook2 = session("given", "claude:n1", agent: key, push: false)
      settled!()
      assert events(id, "not_running") == []
      refute not_running?(caller, id)
    end

    test "after a hub restart (no numbers known) bound calls still reach their sessions" do
      caller_key = agent(4_000_034)
      callee_key = agent(4_000_035)
      caller = session("caller", "claude:k1", agent: caller_key)
      # the MCP server's start-up number is not the session's (it was started before /clear)
      mcp = session("callee", "claude:n0", agent: callee_key, from: "start")
      hook = session("callee", "claude:n1", agent: callee_key, push: false)

      {id, _} = ask!(caller, "callee", "first")
      {open, _} = ask!(caller, "callee", "second")
      for c <- [id, open], do: shown!(c, "delivered")
      assert %{from_session: "claude:k1", to_session: "claude:n1"} = call(id)
      assert call(open).to_session == "claude:n1"

      # the restart: what was kept in memory is gone, the calls and connections stay
      :ets.delete_all_objects(Hub.Numbers)

      # the MCP server's start-up number counts for nothing now: it is reached by the name
      {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "more"})
      assert pushed(mcp, "note")["meta"]["call_id"] == to_string(id)
      {_, false} = call_tool(hook, "answer", %{"call_id" => id, "text" => "42"})
      assert pushed(caller, "answer")["meta"]["call_id"] == to_string(id)

      # the session that has the open call goes, another one comes: with an end known the ask
      # says the call stayed behind; after a restart nothing is known, and nothing is said
      :gen_tcp.close(mcp)
      :gen_tcp.close(hook)
      eventually(fn -> not Hub.Presence.online?("callee") end)
      _n2 = session("callee", "claude:n2", agent: agent(4_000_036))
      Hub.Numbers.ended("claude:n1", :gone)
      assert Hub.stayed_behind("caller", "callee") == [open]
      :ets.delete_all_objects(Hub.Numbers)
      assert Hub.stayed_behind("caller", "callee") == []
    end
  end

  describe "a session with hooks and no channel (--as, a hook listener, shell asks)" do
    # The manager's own setup: its Stop-hook listener waits with `inbox --wait`, and a fresh
    # shell connection per command, all of one session and one agent process (alive: this
    # VM, so the gone check finds it running). Between them no connection of the session
    # exists, and another session of the same name is online meanwhile.
    test "a request and an answer that come while it has no connection reach it next turn" do
      config = Application.get_env(:hub, :hub)
      Application.put_env(:hub, :hub, Keyword.put(config, :gone_check_ms, 200))
      on_exit(fn -> Application.put_env(:hub, :hub, config) end)

      key = live_agent()
      other = session("boss", "claude:b2", agent: agent(4_000_040), push: false)
      worker = attach("worker", push: true, push_kinds: @kinds)

      for turn <- 1..2 do
        # a shell command asks, and ends: no connection of the session is left
        shell = session("boss", "claude:b1", agent: key, from: "env", push: false)
        {id, _} = ask!(shell, "worker", "task #{turn}")
        :gen_tcp.close(shell)
        eventually(fn -> not Hub.Presence.serving?("claude:b1") end, 500)
        # what the gone check runs: the process runs, so nothing
        Hub.Numbers.gone(key(key))

        # the answer, and a request back, come meanwhile
        assert pushed(worker, "request")["meta"]["call_id"] == to_string(id)
        {_, false} = call_tool(worker, "answer", %{"call_id" => id, "text" => "done #{turn}"})
        {back, _} = ask!(worker, "boss", "question #{turn}")

        # the turn ends: the hook listener finds both
        hook = session("boss", "claude:b1", agent: key, from: "hook", push: false)
        box = inbox(hook, %{"wait_seconds" => 5, "new_only" => true})
        assert ids(box["answers"]) == [id]
        assert ids(box["requests"]) == [back]
        # bound once the reply is written (`Hub.taken/2`), just after the reply arrives here
        assert eventually(fn -> call(back).to_session == "claude:b1" end, 500)
        :gen_tcp.close(hook)

        # a shell command answers it
        shell = session("boss", "claude:b1", agent: key, from: "env", push: false)
        {_, false} = call_tool(shell, "answer", %{"call_id" => back, "text" => "yes"})
        assert pushed(worker, "answer")["meta"]["call_id"] == to_string(back)
        :gen_tcp.close(shell)
      end

      # the last close has left presence, and the gone checks have run (each finds the
      # process running)
      eventually(fn -> not Hub.Presence.serving?("claude:b1") end, 500)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end, 500)
      refute Hub.Numbers.ended?("claude:b1")
      assert Hub.Numbers.current(key(key)) == "claude:b1"
      listed = inbox(other)
      assert ids(listed["answers"]) == [] and ids(listed["requests"]) == []
      refute Map.has_key?(listed, "previous_session")
    end
  end

  describe "whoami" do
    test "says the number and where it came from" do
      sock = session("me", "claude:w1", agent: agent(4_000_006), from: "env")
      {text, false} = call_tool(sock, "whoami", %{})
      assert %{"session" => "claude:w1", "session_from" => "env"} = Jason.decode!(text)

      plain = attach("plain")
      {text, false} = call_tool(plain, "whoami", %{})
      refute Map.has_key?(Jason.decode!(text), "session")
    end
  end

  # connections of `name` holding an inbox or ask wait
  defp waiting_count(name) do
    Registry.lookup(Hub.Presence, name)
    |> Enum.count(fn {conn, _} ->
      try do
        map_size(:sys.get_state(conn).waits) > 0
      catch
        :exit, _ -> false
      end
    end)
  end

  describe "the implicit parent follows the session (call 257)" do
    # the call `asker`'s next ask opens, and its hop and parent
    defp parent_of!(asker) do
      {id, _} = ask!(asker, "op")
      %{hop: hop, parent_call_id: parent} = call(id)
      {hop, parent}
    end

    # a request from `op` to pa, taken by `taker` (its connection's number becomes to_session)
    defp taken!(op, taker) do
      {id, _} = ask!(op, "pa")
      delivered!(id)
      assert pushed(taker, "request")["meta"]["call_id"] == to_string(id)
      id
    end

    test "two sessions under one label: only the one that took the request asks on its behalf" do
      # the live trial of call 256: call 2 from the second session was a child of call 1
      op = attach("op")
      s1 = session("pa", "claude:s1")
      req = taken!(op, s1)
      assert call(req).to_session == "claude:s1"
      s2 = session("pa", "claude:s2")

      assert parent_of!(s2) == {1, nil}
      assert parent_of!(s1) == {2, req}
    end

    test "after /clear the new number's ask has no parent; the request stays bound to the old" do
      # as Claude Code runs: the MCP server's own number is a start-up one, its hook's counts
      op = attach("op")
      key = agent(4_000_257)
      mcp = session("pa", "claude:old", agent: key, from: "start")
      _hook = session("pa", "claude:old", agent: key, push: false)
      req = taken!(op, mcp)
      assert call(req).to_session == "claude:old"

      # its hook reports the session after /clear: the MCP server counts as it too
      _hook = session("pa", "claude:new", agent: key, push: false)
      eventually(fn -> Hub.Numbers.ended?("claude:old") end)

      {id, _} = ask!(mcp, "op")
      assert %{from_session: "claude:new", hop: 1, parent_call_id: nil} = call(id)
      assert call(req).to_session == "claude:old"
    end

    test "regression guard: a number-less asker takes any delivered request of its label" do
      op = attach("op")
      plain = attach("pa", push: true, push_kinds: @kinds)
      unbound = taken!(op, plain)
      assert call(unbound).to_session == nil
      assert parent_of!(plain) == {2, unbound}
    end

    test "regression guard: a number-less asker serves a request bound to a session too" do
      op = attach("op")
      s1 = session("pa", "claude:s1")
      bound = taken!(op, s1)
      plain = attach("pa")

      assert parent_of!(plain) == {2, bound}
    end

    test "regression guard: an explicit parent bound to another session of the label is accepted" do
      # authority stays by name: any session of the label may answer it, so it may serve it too
      op = attach("op")
      s1 = session("pa", "claude:s1")
      req = taken!(op, s1)
      s2 = session("pa", "claude:s2")

      {reply, false} =
        call_tool(s2, "ask", %{"to" => "op", "request" => "ping", "parent_call_id" => req})

      [_, id] = Regex.run(~r/call (\d+)/, reply)
      assert %{hop: 2, parent_call_id: ^req} = call(String.to_integer(id))
    end

    test "an asker with a start-up number counts as it; once another process takes it, as none" do
      op = attach("op")
      s1 = session("pa", "claude:s1")
      bound = taken!(op, s1)
      started = session("pa", "claude:p", agent: agent(4_000_258), from: "start", push: false)

      # its own number while nothing fresher is known (call 311): not s1's request
      {id, _} = ask!(started, "op")
      assert %{from_session: "claude:p", hop: 1, parent_call_id: nil} = call(id)

      # a fresh report of that number from another process: number-less again
      _elsewhere = session("pa", "claude:p", agent: agent(4_000_259), push: false)
      {id, _} = ask!(started, "op")
      assert %{from_session: nil, hop: 2, parent_call_id: ^bound} = call(id)
    end

    test "a request taken with no number is not served by a numbered asker" do
      op = attach("op")
      plain = attach("pa", push: true, push_kinds: @kinds)
      unbound = taken!(op, plain)
      numbered = session("pa", "claude:n")

      assert parent_of!(numbered) == {1, nil}
      assert parent_of!(plain) == {2, unbound}
    end

    test "a request bound to N and a deeper unbound one under one name: N's ask takes N's" do
      op = attach("op")
      plain = attach("pa", push: true, push_kinds: @kinds)
      bound = taken!(op, plain)
      deeper = taken!(op, plain)

      # Set directly (a number-less taker and a bound one in turn would need two clients):
      # N's request at hop 1, the unbound one at hop 2, both within the hop limit (3), so
      # the number-less ask below lands on the limit itself.
      assert Hub.max_hops() == 3
      Hub.repo().update_all(from(c in Call, where: c.id == ^bound), set: [to_session: "claude:n"])
      Hub.repo().update_all(from(c in Call, where: c.id == ^deeper), set: [hop: 2])
      numbered = session("pa", "claude:n")

      assert parent_of!(numbered) == {2, bound}
      assert parent_of!(plain) == {3, deeper}
    end
  end
end
