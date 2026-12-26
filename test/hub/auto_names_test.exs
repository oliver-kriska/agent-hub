defmodule Hub.AutoNamesTest do
  # Names nobody typed (Hub.Tools.auto_attach): an attach with no name and the agent process
  # it runs in gets a name the hub chooses from the folder, kept for that agent.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Endpoint

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  # A live agent: a process of our own, named by pid and start as the client names it.
  defp live_agent(base, session \\ nil) do
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true) end)
    {:ok, started} = Hub.AgentProc.started_at(pid)
    agent(pid, started, base, session)
  end

  # An agent whose process is gone (no such pid and start).
  defp dead_agent(base, session \\ nil),
    do:
      agent(
        4_000_000 + System.unique_integer([:positive]),
        "Thu Jan  1 00:00:00 1970",
        base,
        session
      )

  defp agent(pid, started, base, session) do
    %{"pid" => pid, "started" => started, "base" => base, "session" => session}
    |> Map.reject(fn {_, v} -> is_nil(v) end)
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

  defp endpoint(name), do: Hub.repo().get_by!(Endpoint, name: name)

  defp whoami(sock) do
    {text, false} = call_tool(sock, "whoami", %{})
    JSON.decode!(text)
  end

  test "no name: the hub chooses the folder name, says so, and keeps it for that agent" do
    a = live_agent("proj-claude", "claude:S1")
    {sock, w} = attach_as(a)
    assert %{"type" => "welcome", "name" => "proj-claude", "source" => "folder"} = w
    assert is_binary(w["secret"])

    ep = endpoint("proj-claude")
    assert ep.name_source == "folder"
    assert ep.agent_key == "#{a["pid"]}@#{a["started"]}"
    assert ep.agent_session == "claude:S1"

    assert %{"name" => "proj-claude", "source" => "folder"} =
             whoami(sock)

    # the same agent again, on a new connection and with no secret (its MCP server after a
    # reconnect, a CLI command from its shell): the same name, no new secret
    :gen_tcp.close(sock)
    {_sock, again} = attach_as(a)
    assert %{"type" => "welcome", "name" => "proj-claude"} = again
    refute Map.has_key?(again, "secret")

    {_sock, look} = attach_as(a, %{"register" => false})
    assert look["name"] == "proj-claude"
  end

  test "a cli attach of the same agent (its wait hook, its shell) keeps the folder name's harness" do
    a = live_agent("proj-claude", "claude:S1")
    {_session, %{"type" => "welcome", "name" => "proj-claude"}} = attach_as(a)
    {_hook, %{"type" => "welcome", "name" => "proj-claude"}} = attach_as(a, %{"harness" => "cli"})
    assert endpoint("proj-claude").harness == "claude"

    # a folder name whose session is gone, reclaimed by a cli attach: the harness it had stays
    gone = dead_agent("old-claude")
    {s, %{"type" => "welcome", "name" => "old-claude"}} = attach_as(gone)
    :gen_tcp.close(s)
    eventually(fn -> not Hub.Presence.online?("old-claude") end)
    b = live_agent("old-claude")
    {_cli, %{"type" => "welcome", "name" => "old-claude"}} = attach_as(b, %{"harness" => "cli"})
    assert endpoint("old-claude").agent_key == "#{b["pid"]}@#{b["started"]}"
    assert endpoint("old-claude").harness == "claude"
  end

  test "a live session holds its name: the next agent in the folder gets -2, then -3" do
    {_s1, w1} = attach_as(live_agent("proj-claude"))
    {s2, w2} = attach_as(live_agent("proj-claude"))
    # held by a live agent process even with no connection
    :gen_tcp.close(s2)
    {_s3, w3} = attach_as(live_agent("proj-claude"))

    assert [w1["name"], w2["name"], w3["name"]] == [
             "proj-claude",
             "proj-claude-2",
             "proj-claude-3"
           ]
  end

  test "two agents attaching at the same moment never get the same name" do
    agents = for _ <- 1..6, do: live_agent("race-amp")

    names =
      agents
      |> Enum.map(fn a -> Task.async(fn -> attach_as(a) |> elem(1) end) end)
      |> Task.await_many(15_000)
      |> Enum.map(& &1["name"])

    assert Enum.sort(names) == Enum.sort(["race-amp" | for(n <- 2..6, do: "race-amp-#{n}")])
  end

  test "a folder name whose session is gone goes to the next agent, with a new secret" do
    {sock, w} = attach_as(dead_agent("old-codex"))
    old = endpoint("old-codex")
    :gen_tcp.close(sock)
    eventually(fn -> not Hub.Presence.online?("old-codex") end)

    b = live_agent("old-codex")
    {_sock, w2} = attach_as(b)
    assert w2["name"] == "old-codex"
    assert is_binary(w2["secret"]) and w2["secret"] != w["secret"]
    new = endpoint("old-codex")
    assert new.id == old.id
    assert new.agent_key == "#{b["pid"]}@#{b["started"]}"
  end

  test "names given with --as, HUB_NAME or by a pane are never taken" do
    sock = attach("given-claude")
    :gen_tcp.close(sock)
    eventually(fn -> not Hub.Presence.online?("given-claude") end)

    {_sock, w} = attach_as(dead_agent("given-claude"))
    assert w["name"] == "given-claude-2"
  end

  test "the session id brings back the name that session had, when nobody took it" do
    {s1, w1} = attach_as(dead_agent("proj-codex"))
    {s2, w2} = attach_as(dead_agent("proj-codex", "codex:T1"))
    assert {w1["name"], w2["name"]} == {"proj-codex", "proj-codex-2"}
    :gen_tcp.close(s1)
    :gen_tcp.close(s2)
    eventually(fn -> not Hub.Presence.online?("proj-codex-2") end)
    eventually(fn -> not Hub.Presence.online?("proj-codex") end)

    # both are free now; the restarted session T1 gets its own name back, not the first free
    {_s3, w3} = attach_as(live_agent("proj-codex", "codex:T1"))
    assert w3["name"] == "proj-codex-2"
    # and a new session without a past one gets the first free name
    {_s4, w4} = attach_as(live_agent("proj-codex", "codex:T9"))
    assert w4["name"] == "proj-codex"
  end

  test "/clear on the -2 session, then a resume of the session after it: it gets -2 back" do
    a = dead_agent("cl-claude", "claude:A1")
    b = dead_agent("cl-claude", "claude:B1")
    {sa, %{"name" => "cl-claude"}} = attach_as(a)
    {sb, %{"name" => "cl-claude-2"}} = attach_as(b)
    # its MCP server's start-up number (stale after a `/clear`) and another process's number
    # change nothing
    {stale, _} = attach_as(b, %{"session" => "claude:OLD", "session_from" => "start"})
    {other, _} = attach_as(a, %{"session" => "claude:A2", "session_from" => "hook"})
    assert endpoint("cl-claude-2").agent_session == "claude:B1"
    # its hook after `/clear`: the same process, a fresh number
    {hook, %{"name" => "cl-claude-2"}} =
      attach_as(b, %{"session" => "claude:B2", "session_from" => "hook"})

    assert endpoint("cl-claude-2").agent_session == "claude:B2"
    assert endpoint("cl-claude").agent_session == "claude:A2"
    for s <- [sa, sb, stale, other, hook], do: :gen_tcp.close(s)
    eventually(fn -> not Hub.Presence.online?("cl-claude") end)
    eventually(fn -> not Hub.Presence.online?("cl-claude-2") end)

    # `claude --resume` of B2 in a new process: its own name, not the first free one
    {_s, w} = attach_as(live_agent("cl-claude", "claude:B2"))
    assert w["name"] == "cl-claude-2"
  end

  test "one agent attaching several times at once (its MCP server and its shell) gets one name" do
    a = live_agent("same-claude")

    names =
      for(_ <- 1..6, do: Task.async(fn -> attach_as(a) |> elem(1) end))
      |> Task.await_many(15_000)
      |> Enum.map(& &1["name"])

    assert names == List.duplicate("same-claude", 6)

    assert Hub.repo().aggregate(from(e in Endpoint, where: like(e.name, "same-claude%")), :count) ==
             1
  end

  test "bound_only: refused until a name is bound; a pane's name is bound to its agent" do
    a = live_agent("pane-claude")
    {_sock, r} = attach_as(a, %{"bound_only" => true, "register" => false})
    assert %{"type" => "rejected", "reason" => "no name is bound to this agent yet"} = r

    {sock, w} = attach_as(a, %{"name" => "pane-7", "source" => "pane"})
    assert %{"type" => "welcome", "name" => "pane-7", "source" => "pane"} = w
    assert endpoint("pane-7").name_source == "pane"
    :gen_tcp.close(sock)

    {_sock, again} = attach_as(a, %{"bound_only" => true, "register" => false})
    assert %{"type" => "welcome", "name" => "pane-7"} = again
    # a pane's name is not given away as a folder name, live or not
    {_sock, other} = attach_as(dead_agent("pane-7"))
    assert other["name"] == "pane-7-2"
  end

  test "a folder name taken over with --as is a given name from then on" do
    a = live_agent("taken-claude")
    {sock, w} = attach_as(a)
    assert w["name"] == "taken-claude"
    :gen_tcp.close(sock)

    {_sock, t} =
      attach_as(nil, %{"name" => "taken-claude", "source" => "as", "takeover" => true})

    assert t["type"] == "welcome"
    assert endpoint("taken-claude").name_source == "as"
    # the agent that had it does not get it back by its process; it gets the next name
    {_sock, again} = attach_as(a)
    assert again["name"] == "taken-claude-2"
  end

  test "an attach the hub cannot store is refused with the reason, not retried as a race" do
    {_sock, r} = attach_as(live_agent("bad-claude"), %{"harness" => String.duplicate("x", 41)})
    assert %{"type" => "rejected", "reason" => "attach refused: harness" <> _} = r
  end

  test "a description too long to store is no reason to refuse a folder name: none is stored" do
    {_sock, w} =
      attach_as(live_agent("long-claude"), %{"description" => String.duplicate("x", 501)})

    assert %{"type" => "welcome", "name" => "long-claude"} = w
    assert endpoint("long-claude").description == nil
  end

  test "a pane's name taken over with --as: the agent it was bound to does not get it back" do
    a = live_agent("pane-claude")
    {sock, w} = attach_as(a, %{"name" => "pane-9", "source" => "pane"})
    assert w["name"] == "pane-9"
    :gen_tcp.close(sock)

    {_sock, t} = attach_as(nil, %{"name" => "pane-9", "source" => "as", "takeover" => true})
    assert t["type"] == "welcome"
    assert endpoint("pane-9").agent_key == nil

    {_sock, r} = attach_as(a, %{"bound_only" => true, "register" => false})
    assert r["reason"] == "no name is bound to this agent yet"
  end

  test "an agent named from its folder is not bound to a pane's name that shows up later" do
    a = live_agent("late-claude")
    {_sock, w} = attach_as(a)
    assert w["name"] == "late-claude"

    {_sock, p} = attach_as(a, %{"name" => "pane-late", "source" => "pane"})
    assert p["type"] == "welcome"
    assert endpoint("pane-late").agent_key == nil
    assert endpoint("late-claude").agent_key == "#{a["pid"]}@#{a["started"]}"

    {_sock, again} = attach_as(a, %{"bound_only" => true, "register" => false})
    assert again["name"] == "late-claude"
  end

  test "a harness started again and again in a folder: one reclaim logged, each other session's too" do
    claim = fn session ->
      {sock, %{"name" => "ev-antigravity"}} = attach_as(dead_agent("ev-antigravity", session))
      :gen_tcp.close(sock)
      eventually(fn -> not Hub.Presence.online?("ev-antigravity") end)
    end

    logged = fn ->
      Hub.repo().all(from e in Hub.Event, where: e.kind == "endpoint_reclaimed", select: e.meta)
    end

    :ets.delete_all_objects(Hub.Stats.Reclaims)
    for _ <- 1..4, do: claim.(nil)
    assert [%{"name" => "ev-antigravity"} = first] = logged.()
    refute Map.has_key?(first, "times")

    # a session, then another one: the name passed on, with the two claims not logged before
    claim.("antigravity:one")
    assert [_] = logged.()
    claim.("antigravity:two")
    assert [_, %{"times" => 4}] = logged.()
  end

  describe "a pane's name and its session (a restart of Rex or the machine)" do
    # `a` attached by its pane's name, then its connection and (a dead process) itself gone
    defp pane_gone(a, name, fields \\ %{}) do
      {sock, w} = attach_as(a, Map.merge(%{"name" => name, "source" => "pane"}, fields))
      assert %{"type" => "welcome", "name" => ^name} = w
      :gen_tcp.close(sock)
      eventually(fn -> not Hub.Presence.online?(name) end)
      w["secret"]
    end

    test "the resumed session gets it back by its number, its calls with it, and stays on it" do
      other = attach("pr-other")
      a = dead_agent("pr-claude", "claude:P1")

      {sock, %{"name" => "pr-pane-1", "secret" => old}} =
        attach_as(a, %{"name" => "pr-pane-1", "source" => "pane"})

      assert endpoint("pr-pane-1").agent_session == "claude:P1"
      {said, false} = call_tool(sock, "ask", %{"to" => "pr-other", "request" => "q"})
      [_, id] = Regex.run(~r/call (\d+)/, said)
      {said, false} = call_tool(other, "ask", %{"to" => "pr-pane-1", "request" => "r"})
      [_, owed] = Regex.run(~r/call (\d+)/, said)
      :gen_tcp.close(sock)
      eventually(fn -> not Hub.Presence.online?("pr-pane-1") end)

      # rex-agents has not published the pane yet: no name, the session's number
      b = live_agent("pr-claude", "claude:P1")
      {back, w} = attach_as(b)
      assert %{"name" => "pr-pane-1", "source" => "pane", "secret" => new} = w
      assert new != old

      for id <- [id, owed],
          do: assert(Hub.repo().get!(Hub.Call, String.to_integer(id)).status == "pending")

      {text, false} = call_tool(back, "inbox", %{})
      assert [%{"call_id" => got}] = JSON.decode!(text)["requests"]
      assert to_string(got) == owed

      # then the pane publishes the same name for this agent, or another one: still this one
      {_s, same} =
        attach_as(b, %{"name" => "pr-pane-1", "source" => "pane", "secret" => new})

      assert same["type"] == "welcome"
      {_s, _} = attach_as(b, %{"name" => "pr-pane-2", "source" => "pane"})
      {_s, held} = attach_as(b, %{"bound_only" => true, "register" => false})
      assert held["name"] == "pr-pane-1"
      assert endpoint("pr-pane-1").agent_key == "#{b["pid"]}@#{b["started"]}"
    end

    test "it follows /clear, and a start-up number from before it is not taken back" do
      a = live_agent("pc-claude", "claude:C1")
      secret = pane_gone(a, "pc-pane", %{"session" => "claude:C2", "session_from" => "hook"})
      assert endpoint("pc-pane").agent_session == "claude:C2"

      # a hub restart, then its MCP server with the number from before `/clear`
      :ets.delete_all_objects(Hub.Numbers)
      pane = %{"name" => "pc-pane", "source" => "pane", "secret" => secret}
      start = %{"session" => "claude:C1", "session_from" => "start"}
      {_s, %{"type" => "welcome"}} = attach_as(a, Map.merge(pane, start))
      assert endpoint("pc-pane").agent_session == "claude:C2"
      assert Hub.Numbers.current(Hub.AgentProc.key(a)) == nil
    end

    test "never while its process or another live agent has it" do
      # its old process still runs (no connection)
      pane_gone(live_agent("pl-claude", "claude:L1"), "pl-pane")
      {_s, w} = attach_as(live_agent("pl-claude", "claude:L1"))
      assert w["name"] == "pl-claude"

      # another agent came to the pane, with a session or (Amp) without: the name is its own
      for {name, session, i} <- [{"pl-pane-a", "claude:L9", 1}, {"pl-pane-b", nil, 2}] do
        secret = pane_gone(dead_agent("pl#{i}-claude", "claude:M#{i}"), name)
        next = %{"secret" => secret, "harness" => if(session, do: "claude", else: "amp")}
        pane_gone(dead_agent("pl-x", session), name, next)
        assert endpoint(name).agent_session == session
        {_s, w} = attach_as(live_agent("pl#{i}-claude", "claude:M#{i}"))
        assert w["name"] == "pl#{i}-claude"
      end
    end

    test "never when rex-agents lists it for another live agent, by a child, nor under --as" do
      pane_gone(dead_agent("pp-claude", "claude:S1"), "pp-pane")
      [live, gone] = [live_agent("pp-x"), dead_agent("pp-x")]

      {_s, w} =
        attach_as(live_agent("pp-claude", "claude:S1"), %{
          "published" => %{"pp-pane" => [live["pid"]]}
        })

      assert w["name"] == "pp-claude"

      # a subagent's session under it (its own number, its root's beside it)
      child = %{
        "session" => "claude:kid",
        "session_from" => "hook",
        "session_root" => "claude:S1"
      }

      {_s, w} = attach_as(live_agent("pp-claude", "claude:S1"), child)
      assert w["name"] == "pp-claude-2"

      # listed for a process that is gone (rex-agents' next save drops it): free
      {s, w} =
        attach_as(dead_agent("pp-claude", "claude:S1"), %{
          "published" => %{"pp-pane" => [gone["pid"]], "bad" => "x"}
        })

      assert w["name"] == "pp-pane"
      :gen_tcp.close(s)
      eventually(fn -> not Hub.Presence.online?("pp-pane") end)

      # another session runs under it with --as or HUB_NAME: a given name from then on; one
      # command under it changes nothing
      given = %{
        "name" => "pp-pane",
        "source" => "env",
        "secret" => w["secret"],
        "session" => "claude:S7",
        "session_from" => "start",
        "session_agent" => Map.take(live, ["pid", "started"])
      }

      {_s, %{"type" => "welcome"}} = attach_as(nil, given)
      assert endpoint("pp-pane").agent_session == "claude:S1"
      {s, %{"type" => "welcome"}} = attach_as(nil, Map.put(given, "role", "mcp"))
      assert endpoint("pp-pane").agent_session == nil
      :gen_tcp.close(s)
    end
  end

  test "whoami says where a given name came from" do
    {sock, w} = attach_as(nil, %{"name" => "typed", "source" => "as"})
    assert w["source"] == "as"
    assert whoami(sock)["source"] == "as"

    {_sock, w} = attach_as(nil, %{"name" => "no-source"})
    refute Map.has_key?(w, "source")
  end

  # The Amp desktop app's runner: one process, a session per thread. Its clients name the
  # thread; each thread is its own agent, with the runner's life.
  describe "one process, a name per thread" do
    test "each thread of the process gets its own name, kept for that thread; whoami says it" do
      runner = live_agent("proj-amp-11111111")
      t1 = Map.merge(runner, %{"thread" => "T-aaaa-11111111", "session" => "amp:T-aaaa-11111111"})

      t2 =
        Map.merge(runner, %{
          "thread" => "T-bbbb-22222222",
          "session" => "amp:T-bbbb-22222222",
          "base" => "proj-amp-22222222"
        })

      {s1, w1} = attach_as(t1, %{"harness" => "amp"})
      {s2, w2} = attach_as(t2, %{"harness" => "amp"})
      assert {w1["name"], w2["name"]} == {"proj-amp-11111111", "proj-amp-22222222"}

      ep = endpoint("proj-amp-11111111")
      assert ep.agent_key == "#{runner["pid"]}@#{runner["started"]}#T-aaaa-11111111"
      assert ep.agent_session == "amp:T-aaaa-11111111"
      assert %{"thread" => "T-aaaa-11111111", "source" => "folder"} = whoami(s1)
      assert whoami(s2)["thread"] == "T-bbbb-22222222"

      # the thread's shell command (its base from the shell's folder): the thread's name
      {_s, again} =
        attach_as(Map.put(t2, "base", "elsewhere-amp-22222222"), %{"register" => false})

      assert again["name"] == "proj-amp-22222222"
      refute Map.has_key?(again, "secret")

      # the runner alive: the first thread's name is not free for another agent
      :gen_tcp.close(s1)
      eventually(fn -> not Hub.Presence.online?("proj-amp-11111111") end)
      {_s, other} = attach_as(live_agent("proj-amp-11111111"), %{"harness" => "amp"})
      assert other["name"] == "proj-amp-11111111-2"
    end

    test "a thread's welcome says whether anything listens for its name; no other welcome does" do
      runner = live_agent("proj-amp-44444444")
      t = Map.merge(runner, %{"thread" => "T-dddd-44444444", "session" => "amp:T-dddd-44444444"})

      # its shell's command, nothing listening (an older plugin listens under the folder's name)
      {_s, w} = attach_as(t, %{"harness" => "cli"})
      assert w["listening"] == "none"

      # its plugin's client takes pushed requests: then it is heard
      {_s, _} = attach_as(t, %{"harness" => "amp", "push" => true, "push_kinds" => ["request"]})
      {_s, w2} = attach_as(t, %{"harness" => "cli", "register" => false})
      assert w2["listening"] == "push"

      # no thread (a Claude Code session's shell): nothing said
      {_s, w3} = attach_as(live_agent("proj-claude"))
      refute Map.has_key?(w3, "listening")
    end

    test "a thread of a process that is gone: its name is free again" do
      gone = dead_agent("proj-amp-33333333")
      {s, _} = attach_as(Map.put(gone, "thread", "T-cccc-33333333"), %{"harness" => "amp"})
      :gen_tcp.close(s)
      eventually(fn -> not Hub.Presence.online?("proj-amp-33333333") end)

      {_s, w} = attach_as(live_agent("proj-amp-33333333"), %{"harness" => "amp"})
      assert w["name"] == "proj-amp-33333333"
    end

    test "no thread: as before, and whoami says none; a malformed thread is no agent" do
      a = live_agent("proj-claude")
      {sock, _} = attach_as(a)
      refute Map.has_key?(whoami(sock), "thread")
      assert endpoint("proj-claude").agent_key == "#{a["pid"]}@#{a["started"]}"

      {_s, w} = attach_as(Map.put(a, "thread", "../x"))
      assert w["type"] == "rejected"

      # a start that carries the key's separators reads as no agent, not as a thread's
      assert Hub.AgentProc.key(%{"pid" => 2, "started" => "x#T-1"}) == nil
      assert Hub.AgentProc.key(%{"pid" => 2, "started" => "x@y"}) == nil
      # the longest thread id fits the 80 bytes an agent key may have
      long = "T-" <> String.duplicate("a", 40)
      assert byte_size(Hub.AgentProc.key(Map.put(a, "thread", long))) <= 80
      assert Hub.AgentProc.key(Map.put(a, "thread", long <> "a")) == nil
    end
  end

  test "no name and no agent is refused as before" do
    {_sock, r} = attach_as(nil)
    assert %{"type" => "rejected", "reason" => "attach needs a name" <> _} = r

    {_sock, r} = attach_as(%{"pid" => 1, "started" => "x", "base" => "b"})
    assert r["type"] == "rejected"
  end
end
