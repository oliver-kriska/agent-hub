defmodule Hub.AskReplyTest do
  # What an asker is told of its callee at `ask` and by `status` (`Hub.Tools.callee/2`): a
  # state and one sentence, the sentence on the `warning` channel any client prints, the state
  # and times as `callee`.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Call

  @start "Mon Jan  1 00:00:00 2001"

  setup do
    stop_connections()
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  # a connection of `name` that counts as session `number` of agent process `pid`
  defp session(name, number, pid, opts \\ []) do
    attach(
      name,
      [
        session: number,
        session_from: "hook",
        session_agent: %{"pid" => pid, "started" => @start}
      ] ++ opts
    )
  end

  defp ask_bound(sock, to, number, text \\ "please look") do
    ref = tool(sock, "ask", %{"to" => to, "request" => text, "session" => number})
    full(sock, ref)
  end

  defp cap(max, window_ms \\ 3_600_000) do
    old = Application.get_env(:hub, :hub)

    Application.put_env(
      :hub,
      :hub,
      Keyword.merge(old, max_wakes_per_hour: max, wake_window_ms: window_ms)
    )

    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp expire(name, ref) do
    [{conn, _} | _] = Registry.lookup(Hub.Presence, name)
    send(conn, {:wait_expired, ref})
  end

  defp ask_to(sock, to, text \\ "please look") do
    ref = tool(sock, "ask", %{"to" => to, "request" => text})
    r = full(sock, ref)
    [_, id] = Regex.run(~r/call (\d+)/, r["text"])
    Map.put(r, "id", String.to_integer(id))
  end

  defp full(sock, ref) do
    case recv(sock) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> r
      {:error, reason} -> flunk("no result for #{ref}: #{inspect(reason)}")
      _ -> full(sock, ref)
    end
  end

  defp accepted(sock, ref) do
    case recv(sock) do
      %{"type" => "accepted", "ref" => ^ref} = a -> a
      {:error, reason} -> flunk("no accepted for #{ref}: #{inspect(reason)}")
      _ -> accepted(sock, ref)
    end
  end

  defp wait_in(sock, name) do
    ref = tool(sock, "inbox", %{"wait_seconds" => 30})
    # A previous result can reach the socket before its registration disappears.
    eventually(fn ->
      Registry.lookup(Hub.Presence, {:waiting, name}) |> List.keymember?(ref, 1)
    end)

    ref
  end

  # `agents`' entry for `name`, and `whoami` as `sock` reads itself
  defp listed(sock, name) do
    {text, false} = call_tool(sock, "agents", %{})
    Enum.find(JSON.decode!(text)["endpoints"], &(&1["name"] == name))
  end

  defp whoami(sock) do
    {text, false} = call_tool(sock, "whoami", %{})
    JSON.decode!(text)
  end

  test "waiting: at ask, this goes to it now; in status, it has not taken it yet" do
    callee = attach("ar-wait")
    me = attach("ar-me1")
    ref = wait_in(callee, "ar-wait")

    r = ask_to(me, "ar-wait")
    assert r["warning"] == "ar-wait is waiting: this goes to it now."
    assert %{"name" => "ar-wait", "state" => "waiting", "listener_since" => _} = r["callee"]
    assert full(callee, ref)["text"] =~ "please look"
    eventually(fn -> Hub.repo().get!(Call, r["id"]).status == "delivered" end)

    # a request still open while it waits again (`status` asks only for those)
    wait_in(callee, "ar-wait")
    call = %Call{to_kind: "session", to_name: "ar-wait"}

    assert %{state: "waiting", sentence: "ar-wait is waiting but has not taken this yet."} =
             Hub.Tools.callee(call, :status)

    _push = attach("ar-push", push: true)

    assert %{state: "push", sentence: "ar-push takes requests by push but has not taken " <> _} =
             Hub.Tools.callee(%Call{to_kind: "session", to_name: "ar-push"}, :status)

    assert %{sentence: "ar-push takes requests by push: this goes to it now."} =
             Hub.Tools.callee(%Call{to_kind: "session", to_name: "ar-push"})
  end

  test "over its wake cap: held until a wake frees, not \"goes to it now\"" do
    cap(2)
    callee = attach("ar-cap")
    me = attach("ar-me10")
    for _ <- 1..2, do: assert({:ok, _, _} = Hub.WakeCap.take({:name, "ar-cap"}, "ar-cap"))
    # its wait is still held: the cap only keeps what it takes
    wait_in(callee, "ar-cap")

    # beside a listener of the name not over a cap, which takes it: no cap to tell of
    other = session("ar-cap", "claude:cap-2", 4_300_001)
    tool(other, "inbox", %{"wait_seconds" => 30})
    eventually(fn -> length(Hub.Presence.reach("ar-cap", nil).by) == 2 end)
    assert %{state: "waiting"} = Hub.Tools.callee(%Call{to_kind: "session", to_name: "ar-cap"})
    :gen_tcp.close(other)
    eventually(fn -> Hub.Presence.reach("ar-cap", nil).by == [nil] end)
    # that session's agent process still runs (it may take this at its turn's end) unless it
    # is over its cap too
    for _ <- 1..2,
        do: assert({:ok, _, _} = Hub.WakeCap.take({:session, "claude:cap-2"}, "ar-cap"))

    r = ask_to(me, "ar-cap")
    assert %{"state" => "wake_cap", "held_until" => until} = r["callee"]
    {:ok, until, 0} = DateTime.from_iso8601(until)
    clock = Calendar.strftime(until, "%H:%M")

    assert r["warning"] ==
             "ar-cap is over its wake cap (2 wakes in a rolling hour): this is held until a " <>
               "wake frees, about #{clock} UTC."

    {json, false} = call_tool(me, "status", %{"call_id" => r["id"]})
    assert %{"callee" => %{"state" => "wake_cap"}} = JSON.decode!(json)
  end

  test "over its wake cap with nothing listening: the cap is said, not its turn's end" do
    # a window of 4 s: the two wakes taken now free 4 s from now
    cap(2, 4_000)
    callee = attach("ar-capx")
    me = attach("ar-mex")
    for _ <- 1..2, do: assert({:ok, _, _} = Hub.WakeCap.take({:name, "ar-capx"}, "ar-capx"))

    r = ask_to(me, "ar-capx", "first look")
    assert %{"state" => "no_listener", "held_until" => until} = r["callee"]
    {:ok, until, 0} = DateTime.from_iso8601(until)
    clock = Calendar.strftime(until, "%H:%M")

    assert r["warning"] =~ "This hub has seen no listener of ar-capx ("

    assert r["warning"] =~
             ". It is over its wake cap (2 wakes in a rolling hour): a wake frees about " <>
               "#{clock} UTC. A plain `inbox` read takes this at once; `inbox --wait` also " <>
               "takes it at timeout, but a hook or `next` waits on."

    refute r["warning"] =~ "turn's end"

    # a wait shorter than the cap: it gets the request when its own time ends
    t0 = System.monotonic_time(:millisecond)
    ref = tool(callee, "inbox", %{"wait_seconds" => 1})
    assert full(callee, ref)["text"] =~ "first look"
    assert System.monotonic_time(:millisecond) - t0 >= 900
    # a wait that hands something over at its own timer took it, as one that ends at an
    # arrival does (one with nothing to hand over ends as "timeout")
    eventually(fn -> Hub.Presence.listened("ar-capx", nil)[:ended] == "delivered" end)

    # its listener took that: said so, then the cap, still no turn's end
    r = ask_to(me, "ar-capx", "second look")

    assert %{
             "state" => "listener_ended",
             "listener_ended" => "delivered",
             "last_active_at" => _,
             "held_until" => _
           } = r["callee"]

    assert r["warning"] =~
             ~r/^The last listener of ar-capx took something .* and nothing listens now\. It is over its wake cap/

    refute r["warning"] =~ "turn's end"

    # a wait longer than the cap: held, then it gets the request once a wake frees, not at
    # its own 30 s
    t1 = System.monotonic_time(:millisecond)
    ref = tool(callee, "inbox", %{"wait_seconds" => 30})
    assert full(callee, ref)["text"] =~ "second look"
    held = System.monotonic_time(:millisecond) - t1
    assert held >= 1_000 and held < 10_000
  end

  test "a listener of the name over its cap, another session not: that one may take it first" do
    cap(2)
    me = attach("ar-me6")
    capped = session("ar-six", "claude:six-a", 4_300_061)

    for _ <- 1..2,
        do: assert({:ok, _, _} = Hub.WakeCap.take({:session, "claude:six-a"}, "ar-six"))

    wait_in(capped, "ar-six")
    _free = session("ar-six", "claude:six-b", 4_300_062)

    r = ask_to(me, "ar-six")
    assert %{"state" => "wake_cap", "held_until" => until} = r["callee"]
    {:ok, until, 0} = DateTime.from_iso8601(until)
    clock = Calendar.strftime(until, "%H:%M")

    assert r["warning"] ==
             "A listener of ar-six is over its wake cap (2 wakes in a rolling hour) until " <>
               "about #{clock} UTC; another session of ar-six may take this earlier, at its " <>
               "next `inbox` read or its turn's end."

    # the other session over its cap too: held until a wake frees
    for _ <- 1..2,
        do: assert({:ok, _, _} = Hub.WakeCap.take({:session, "claude:six-b"}, "ar-six"))

    call = %Call{to_kind: "session", to_name: "ar-six"}
    assert %{state: "wake_cap", sentence: sentence} = Hub.Tools.callee(call)
    assert sentence =~ "ar-six is over its wake cap (2 wakes in a rolling hour): this is held"
  end

  test "its last listener took something: said so, not that a turn runs; last active then" do
    callee = attach("ar-turn")
    me = attach("ar-me2")
    ref = wait_in(callee, "ar-turn")
    ask_to(me, "ar-turn", "first")
    assert full(callee, ref)["text"] =~ "first"
    eventually(fn -> Hub.Presence.listened("ar-turn", nil)[:ended] == "delivered" end)

    r = ask_to(me, "ar-turn", "second")

    assert r["warning"] ==
             "The last listener of ar-turn took something just now and nothing listens now: " <>
               "it hears of this when it waits again (with the hub hooks listening, at its turn's end), " <>
               "or at its next `inbox` read."

    assert %{
             "state" => "listener_ended",
             "listener_ended" => "delivered",
             "listener_ended_at" => ended,
             "last_active_at" => active
           } = r["callee"]

    assert active == ended

    # status says the same while it is not delivered
    {json, false} = call_tool(me, "status", %{"call_id" => r["id"]})

    assert %{"callee" => %{"state" => "listener_ended", "sentence" => sentence}} =
             JSON.decode!(json)

    assert sentence =~ "The last listener of ar-turn took something "
  end

  test "its listener's connection went while it waited (a hook whose turn began)" do
    hook = attach("ar-hook")
    _mcp = attach("ar-hook")
    me = attach("ar-me3")
    wait_in(hook, "ar-hook")
    :gen_tcp.close(hook)
    eventually(fn -> Hub.Presence.listened("ar-hook", nil)[:ended] == "closed" end)

    r = ask_to(me, "ar-hook")
    assert %{"state" => "listener_ended", "listener_ended" => "closed"} = r["callee"]
    assert r["warning"] =~ "The last listener of ar-hook closed just now and nothing listens now"
  end

  test "a wait that found something at once and handed it over took something" do
    callee = attach("ar-quick")
    me = attach("ar-me8")
    ask_to(me, "ar-quick", "waiting already")
    # no wait held yet: no listener
    assert Hub.Presence.listened("ar-quick", nil) == nil

    ref = tool(callee, "inbox", %{"wait_seconds" => 30})
    assert full(callee, ref)["text"] =~ "waiting already"
    eventually(fn -> Hub.Presence.listened("ar-quick", nil)[:ended] == "delivered" end)

    r = ask_to(me, "ar-quick", "next")
    assert %{"state" => "listener_ended", "listener_ended" => "delivered"} = r["callee"]
  end

  test "a push over its cap beside a waiting listener that is not: that one takes it" do
    cap(1)
    _push = session("ar-cap2", "claude:cp-1", 4_300_041, push: true)
    assert {:ok, _, _} = Hub.WakeCap.take({:session, "claude:cp-1"}, "ar-cap2")
    waiter = session("ar-cap2", "claude:cp-2", 4_300_042)
    # the name reads "push" throughout: wait for the waiting one to be there
    tool(waiter, "inbox", %{"wait_seconds" => 30})
    eventually(fn -> length(Hub.Presence.reach("ar-cap2", nil).listeners) == 2 end)
    call = %Call{to_kind: "session", to_name: "ar-cap2"}
    assert %{state: "push"} = Hub.Tools.callee(call)

    :gen_tcp.close(waiter)
    eventually(fn -> Hub.Presence.reach("ar-cap2", nil).listeners == ["claude:cp-1"] end)
    assert %{state: "wake_cap", held_until: %DateTime{}} = Hub.Tools.callee(call)
  end

  test "a wait that ended on its own timer, or was given up: no turn known, it had a listener" do
    callee = attach("ar-timer")
    me = attach("ar-me4")
    ref = wait_in(callee, "ar-timer")
    # its timer fires now, not after its 30 s
    expire("ar-timer", ref)
    assert %{"timed_out" => true, "text" => "inbox is empty"} = full(callee, ref)
    eventually(fn -> Hub.Presence.listened("ar-timer", nil)[:ended] == "timeout" end)

    r = ask_to(me, "ar-timer")
    ended = Hub.Presence.listened("ar-timer", nil).ended_at

    assert r["warning"] ==
             "ar-timer had a listener until #{Calendar.strftime(ended, "%H:%M")} UTC and has " <>
               "none now: it sees this at its next `inbox` read or when it listens again."

    assert %{"state" => "listener_ended", "listener_ended" => "timeout"} = r["callee"]
    refute Map.has_key?(r["callee"], "last_active_at")

    # the client gives up its wait (MCP `notifications/cancelled`)
    other = attach("ar-cancel")
    ref = wait_in(other, "ar-cancel")
    send_line(other, %{"type" => "unwait", "ref" => ref})
    eventually(fn -> Hub.Presence.listened("ar-cancel", nil)[:ended] == "cancelled" end)

    r = ask_to(me, "ar-cancel")
    assert %{"state" => "listener_ended", "listener_ended" => "cancelled"} = r["callee"]
    assert r["warning"] =~ "ar-cancel had a listener until "
  end

  test "an answer is activity: last active is when it answered" do
    callee = attach("ar-ans")
    me = attach("ar-me9")
    # its wait took a request, and it answered that after
    ref = wait_in(callee, "ar-ans")
    first = ask_to(me, "ar-ans", "a question")
    assert full(callee, ref)["text"] =~ "a question"
    eventually(fn -> Hub.Presence.listened("ar-ans", nil)[:ended] == "delivered" end)
    {_, false} = call_tool(callee, "answer", %{"call_id" => first["id"], "text" => "done"})
    answered_at = Hub.repo().get!(Call, first["id"]).answered_at

    r = ask_to(me, "ar-ans", "next")
    assert %{"state" => "listener_ended", "last_active_at" => at} = r["callee"]
    assert at == DateTime.to_iso8601(answered_at)
  end

  test "a numbered session's ended listener: bound or not; with no connection, while its process runs" do
    me = attach("ar-me11")
    # its MCP server beside its hook's listener, which ends as the turn begins
    _mcp = session("ar-num", "claude:num-1", 4_300_011)
    hook = session("ar-num", "claude:num-1", 4_300_011)
    wait_in(hook, "ar-num")
    :gen_tcp.close(hook)
    eventually(fn -> Hub.Presence.listened("ar-num", "claude:num-1")[:ended] == "closed" end)

    assert %{"state" => "listener_ended"} = ask_to(me, "ar-num")["callee"]

    r = ask_bound(me, "ar-num", "claude:num-1")
    assert %{"state" => "listener_ended", "session" => "claude:num-1"} = r["callee"]
    assert r["warning"] =~ ~r/\AThe last listener of ar-num's session \S+ closed just now and/

    # a session with only the hook: no connection while its turn runs; its process does
    hooked = session("ar-hookonly", "claude:hook-1", 4_300_012)
    wait_in(hooked, "ar-hookonly")
    :gen_tcp.close(hooked)

    eventually(fn ->
      Hub.Presence.listened("ar-hookonly", "claude:hook-1")[:ended] == "closed" and
        not Hub.Presence.online?("ar-hookonly")
    end)

    assert Hub.Numbers.current?("claude:hook-1")
    assert %{"state" => "listener_ended"} = ask_to(me, "ar-hookonly")["callee"]

    # beside a connection of the name with no number (a person's shell): the same
    shell = attach("ar-hookonly", harness: "cli")
    assert %{"state" => "listener_ended"} = ask_to(me, "ar-hookonly")["callee"]
    :gen_tcp.close(shell)
    eventually(fn -> not Hub.Presence.online?("ar-hookonly") end)

    # its process gone: no connection, nothing known of a turn
    :ets.delete_all_objects(Hub.Numbers)
    r = ask_to(me, "ar-hookonly")
    assert %{"state" => "offline"} = r["callee"]

    assert r["warning"] =~
             "ar-hookonly has no connection to the hub now: this waits in its inbox until it " <>
               "connects and looks. ar-hookonly was last seen "
  end

  test "a bound call: a connection with no number takes it; another session's listener does not" do
    me = attach("ar-me12")
    _bound = session("ar-bd", "claude:bd-1", 4_300_021)
    other = session("ar-bd", "claude:bd-2", 4_300_022)
    wait_in(other, "ar-bd")

    r = ask_bound(me, "ar-bd", "claude:bd-1")
    assert %{"state" => "no_listener"} = r["callee"]

    assert r["warning"] =~
             ~r/ Another session of ar-bd listens; it does not take what is for session \S+\.\z/

    # a push connection with no number beside it is offered what is bound
    _shell = attach("ar-bd", push: true)
    eventually(fn -> Hub.Presence.listening_in("ar-bd", "claude:bd-1") == "push" end)
    call = %Call{to_kind: "session", to_name: "ar-bd", to_session: "claude:bd-1"}

    assert %{state: "push", sentence: "ar-bd (a connection with no session number, which " <> _} =
             Hub.Tools.callee(call)
  end

  test "a child session's wait does not count for a call to the name" do
    me = attach("ar-me13")
    child = session("ar-kid", "claude:kid-1", 4_300_031)
    now = System.system_time(:millisecond)
    :ets.insert(Hub.Numbers, {{:child, "claude:kid-1"}, true, nil, now})
    wait_in(child, "ar-kid")

    assert Hub.Presence.reach("ar-kid", nil).listening == "none"
    assert %{"state" => "no_listener"} = ask_to(me, "ar-kid")["callee"]

    # `agents` and `hub stats` read the name as the ask does: a request to it waits unheard
    assert listed(me, "ar-kid")["listening"] == "none"
    assert %{name: "ar-kid", waiting: 1} in Hub.Stats.summary().unheard.names
    # the child itself reads what is bound to it: its own wait
    assert whoami(child)["listening"] == "waiting"
  end

  test "a holder's wait alone is no listener; the usual case is as before" do
    me = attach("ar-me16")
    holder = attach("ar-hold", holder: true)
    wait_in(holder, "ar-hold")

    assert listed(me, "ar-hold")["listening"] == "none"
    assert %{"state" => "no_listener"} = ask_to(me, "ar-hold")["callee"]

    # beside a holder, a plain wait counts as ever
    _holder = attach("ar-usual", holder: true)
    plain = attach("ar-usual")
    wait_in(plain, "ar-usual")
    eventually(fn -> Hub.Presence.listening("ar-usual") == "waiting" end)
    assert listed(me, "ar-usual")["listening"] == "waiting"
    assert whoami(plain)["listening"] == "waiting"
    assert %{"state" => "waiting"} = ask_to(me, "ar-usual")["callee"]
  end

  test "an Antigravity conversation whose agy has gone reads as offline" do
    {:ok, _} = Hub.register(%{name: "ar-agy", kind: "session"})
    call = %Call{to_kind: "session", to_name: "ar-agy", to_session: "antigravity:gone-1"}
    refute Hub.Numbers.current?("antigravity:gone-1")
    assert %{state: "offline"} = Hub.Tools.callee(call)
  end

  test "the sweep forgets a session's waits after a while, and keeps newer ones" do
    Hub.Presence.wait_began("ar-sweep", nil)
    Hub.Presence.wait_ended("ar-sweep", nil, "delivered")
    Hub.Presence.sweep_listened(3600)
    assert %{ended: "delivered"} = Hub.Presence.listened("ar-sweep", nil)

    Hub.Presence.sweep_listened(-1)
    assert Hub.Presence.listened("ar-sweep", nil) == nil
  end

  test "no wait seen by this hub: since it started; offline: no connection" do
    _plain = attach("ar-plain")
    me = attach("ar-me5")

    r = ask_to(me, "ar-plain")
    assert %{"state" => "no_listener"} = r["callee"]
    refute Map.has_key?(r["callee"], "listener_since")

    since = Calendar.strftime(Hub.Presence.listened_since(), "%H:%M")

    assert r["warning"] ==
             "This hub has seen no listener of ar-plain (since it started at #{since} UTC): it " <>
               "sees this at its next `inbox` read, or at its turn's end if its hub hooks listen."

    {json, false} = call_tool(me, "status", %{"call_id" => r["id"]})
    assert %{"callee" => %{"state" => "no_listener"}} = JSON.decode!(json)

    # a call to the name, with waits known only of a session not here now: those here now
    Hub.Presence.wait_began("ar-plain", "claude:ar-plain-left")
    Hub.Presence.wait_ended("ar-plain", "claude:ar-plain-left", "delivered")
    r = ask_to(me, "ar-plain")
    assert %{"state" => "no_listener"} = r["callee"]

    assert r["warning"] =~
             "This hub has seen no listener of ar-plain's sessions here now (since it started at "

    {:ok, _} = Hub.register(%{name: "ar-gone", kind: "session"})
    r = ask_to(me, "ar-gone")
    assert %{"state" => "offline"} = r["callee"]
    assert r["warning"] =~ "ar-gone has no connection to the hub now: this waits in its inbox"
  end

  test "status has no callee once the request is delivered" do
    callee = attach("ar-done")
    me = attach("ar-me6")
    ref = wait_in(callee, "ar-done")
    r = ask_to(me, "ar-done")
    full(callee, ref)
    eventually(fn -> Hub.repo().get!(Call, r["id"]).status == "delivered" end)

    {json, false} = call_tool(me, "status", %{"call_id" => r["id"]})
    refute Map.has_key?(JSON.decode!(json), "callee")
  end

  test "to several: one sentence each, all in the warning, a callee each" do
    callee = attach("ar-many-a")
    _b = attach("ar-many-b")
    me = attach("ar-me7")
    wait_in(callee, "ar-many-a")

    ref = tool(me, "ask", %{"to" => ["ar-many-a", "ar-many-b"], "request" => "both"})
    r = full(me, ref)
    assert r["warning"] =~ "ar-many-a is waiting: this goes to it now."
    assert r["warning"] =~ "This hub has seen no listener of ar-many-b ("

    assert [%{"state" => "waiting", "call_id" => a}, %{"state" => "no_listener", "call_id" => b}] =
             r["callees"]

    assert r["text"] =~ "#{a}" and r["text"] =~ "#{b}"
  end

  test "a thread the hub runs, asked as any asker asks it; an old call to a kind gone, as nothing" do
    {:ok, _} =
      Hub.register(%{
        name: "ar-thread",
        kind: "amp_thread",
        address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f2",
        cwd: System.tmp_dir!()
      })

    {:ok, call} =
      Hub.call(
        %{
          from: %{name: "ar-me14", kind: "session", via: "session", session: nil},
          to: "ar-thread",
          body: "x",
          deadline_s: 600
        },
        dispatch: :none
      )

    assert call.to_kind == "amp_thread"

    assert %{
             state: "thread",
             sentence: "ar-thread is a thread the hub runs: the hub starts a turn of it for this."
           } = Hub.Tools.callee(call)

    # its last turn found no CLI: said, as `agents` says it
    call
    |> Ecto.Changeset.change(
      status: "failed",
      answer: "the Amp turn failed: amp was not found on the hub's PATH",
      answer_via: "amp",
      answered_at: DateTime.utc_now()
    )
    |> Hub.repo().update!()

    assert %{state: "thread", sentence: sentence} = Hub.Tools.callee(call)

    assert sentence ==
             "ar-thread is a thread the hub runs: the hub starts a turn of it for this, though " <>
               "Amp's CLI was not found on the hub's PATH at the last turn (call #{call.id})."

    # a call recorded before the hub lost its `agent` kind (see `Hub.Call`)
    assert Hub.Tools.callee(%Call{to_kind: "agent", to_name: "t-agent"}) == nil
  end

  test "the client can tell a wait ran out without reading the wording of an ask or status" do
    me = attach("ar-timed")
    attach("ar-first")
    attach("ar-second")

    for to <- ["ar-first", ["ar-first", "ar-second"]] do
      ref = tool(me, "ask", %{"to" => to, "request" => "w", "wait_seconds" => 30})
      accepted = accepted(me, ref)
      expire("ar-timed", ref)
      assert %{"timed_out" => true} = full(me, ref)

      if id = accepted["call_id"] do
        ref = tool(me, "status", %{"call_id" => id, "wait_seconds" => 1})
        assert %{"timed_out" => true} = full(me, ref)
      end
    end
  end

  test "a waited ask: callee on `accepted`; the sentence in its warning only when nothing listens" do
    callee = attach("ar-wa")
    me = attach("ar-me15")
    first = wait_in(callee, "ar-wa")

    ref = tool(me, "ask", %{"to" => "ar-wa", "request" => "w", "wait_seconds" => 30})
    accepted = accepted(me, ref)
    assert %{"callee" => %{"state" => "waiting"}} = accepted
    refute Map.has_key?(accepted, "warning")
    id = accepted["call_id"]
    assert [%{"call_id" => ^id}] = JSON.decode!(full(callee, first)["text"])["requests"]
    eventually(fn -> Hub.repo().get!(Call, id).status == "delivered" end)

    _deaf = attach("ar-wa-deaf")
    ref = tool(me, "ask", %{"to" => "ar-wa-deaf", "request" => "w", "wait_seconds" => 30})
    accepted = accepted(me, ref)
    assert %{"callee" => %{"state" => "no_listener"}, "warning" => warning} = accepted
    assert warning =~ "This hub has seen no listener of ar-wa-deaf ("

    # to both, with ar-wa waiting again: only ar-wa-deaf's sentence
    wait_in(callee, "ar-wa")

    ref =
      tool(me, "ask", %{"to" => ["ar-wa", "ar-wa-deaf"], "request" => "w", "wait_seconds" => 30})

    accepted = accepted(me, ref)

    assert [
             %{"call_id" => _, "name" => "ar-wa", "state" => "waiting"},
             %{"name" => "ar-wa-deaf", "state" => "no_listener"}
           ] = accepted["callees"]

    assert accepted["warning"] =~ "This hub has seen no listener of ar-wa-deaf ("
    refute accepted["warning"] =~ "ar-wa is waiting"
  end
end
