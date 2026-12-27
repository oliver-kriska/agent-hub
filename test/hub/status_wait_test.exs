defmodule Hub.StatusWaitTest do
  use Hub.DataCase, async: false
  import Ecto.Query

  import Hub.Test.Helpers,
    except: [call_tool: 3, await_result: 2, await_event: 1, eventually: 1, await_dispatches: 0]

  # a test may wait more than once
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  setup do
    alice = attach("status-watcher")
    bob = attach("status-worker", push: true)
    {_, false} = call_tool(alice, "ask", %{"to" => "status-worker", "request" => "review"})
    id = String.to_integer(await_event(bob)["meta"]["call_id"])
    eventually(fn -> Hub.repo().get!(Hub.Call, id).status == "delivered" end)
    %{alice: alice, bob: bob, id: id, args: %{"call_id" => id, "wait_seconds" => 60}}
  end

  # These steps take milliseconds on a calm machine. The limits are for a loaded one, and a
  # passing run waits for none of them.
  defp call_tool(sock, name, args), do: call_tool(sock, name, args, child_wait_ms())
  defp await_result(sock, ref), do: await_result(sock, ref, child_wait_ms())
  defp await_event(sock), do: await_event(sock, child_wait_ms())
  defp eventually(fun), do: await_child(fun)

  defp await_dispatches do
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    Hub.Test.Helpers.await_dispatches()
  end

  # Until `count` waits under `name` have read the call and the inbox and wait for something
  # new. Their Registry entry alone is there before the first read, so what a test does after
  # seeing only that can still be what the wait starts from.
  defp armed(name, count \\ 1) do
    eventually(fn ->
      Enum.count(Registry.lookup(Hub.Presence, {:status, name}), fn {pid, _} ->
        Process.info(pid, :current_function) ==
          {:current_function, {Hub.Tools, :status_change, 5}}
      end) == count
    end)
  end

  # a wait that goes on: its ref once it is armed
  defp start_wait(sock, args, name \\ "status-watcher") do
    ref = tool(sock, "status", args)
    armed(name)
    ref
  end

  defp finish_wait(sock, ref) do
    {text, false} = await_result(sock, ref)
    JSON.decode!(text)
  end

  # a wait that has something to return at once
  defp status(sock, args) do
    {text, false} = call_tool(sock, "status", args)
    JSON.decode!(text)
  end

  # Nothing so far ended this wait: it goes on, and then the watched call's answer ends it.
  # A 60 s wait that this event ends, so that a slow machine cannot end it first.
  defp assert_only_answer_ends(ctx, sock, ref) do
    assert {:error, :timeout} = recv(sock, 150)
    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => ctx.id, "text" => "approved"})
    reply = finish_wait(sock, ref)
    assert %{"answer" => "approved", "timed_out" => false} = reply
    refute reply["other_mail"]
  end

  # `happen` ends alice's wait as other mail; `event`, the same item offered again (a retry),
  # does not end the next one.
  defp assert_wakes_once(ctx, happen, event) do
    ref = start_wait(ctx.alice, ctx.args)
    happen.()
    reply = finish_wait(ctx.alice, ref)
    assert %{"other_mail" => true, "timed_out" => false, "status" => "delivered"} = reply
    refute reply["held"]
    # a hold reads as shown while it is offered: the next wait must find it in the inbox again
    await_dispatches()

    ref = start_wait(ctx.alice, ctx.args)
    Hub.Presence.offer("status-watcher", event.())
    assert_only_answer_ends(ctx, ctx.alice, ref)
  end

  test "unwait releases the ref but counts a stopping status task until it exits", ctx do
    for _ <- 1..63, do: tool(ctx.alice, "inbox", %{"wait_seconds" => 600})
    ref = start_wait(ctx.alice, ctx.args)
    [{pid, _}] = Registry.lookup(Hub.Presence, {:status, "status-watcher"})
    mon = Process.monitor(pid)
    # Hold it before it can act on :stop, without blocking a database checkout.
    :erlang.suspend_process(pid)

    try do
      send_line(ctx.alice, %{"type" => "unwait", "ref" => ref})
      tool(ctx.alice, "status", %{ctx.args | "call_id" => 0}, ref)
      assert {why, true} = await_result(ctx.alice, ref)
      assert why =~ "64 open waits"
    after
      :erlang.resume_process(pid)
    end

    assert_receive {:DOWN, ^mon, :process, ^pid, _}, child_wait_ms()

    eventually(fn ->
      {why, true} = call_tool(ctx.alice, "status", %{ctx.args | "call_id" => 0})
      why =~ "no call 0 of yours"
    end)
  end

  test "a read-only wait cannot return an answer after takeover", ctx do
    reader = attach("status-watcher", register: false)
    ref = start_wait(reader, ctx.args)
    next = attach("status-watcher", takeover: true)
    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => ctx.id, "text" => "private answer"})
    assert {why, true} = await_result(reader, ref)
    assert why =~ "taken over"
    refute why =~ "private answer"
    assert status(next, ctx.args)["answer"] == "private answer"
  end

  test "takeover ends a read-only wait while the watched call is still open", ctx do
    reader = attach("status-watcher", register: false)
    ref = start_wait(reader, %{ctx.args | "wait_seconds" => 600})
    attach("status-watcher", takeover: true)
    assert {why, true} = await_result(reader, ref)
    assert why =~ "taken over"
    call = %Hub.Call{to_kind: "session", to_name: "status-watcher"}
    eventually(fn -> Hub.Tools.callee(call).state != "status_wait" end)
  end

  defp one_wake(window_ms \\ 3_600_000) do
    old = Application.fetch_env!(:hub, :hub)

    Application.put_env(
      :hub,
      :hub,
      Keyword.merge(old,
        max_wakes_per_hour: 1,
        wake_window_ms: window_ms,
        wake_cap_timeout_ms: child_wait_ms()
      )
    )

    on_exit(fn ->
      Application.put_env(:hub, :hub, old)
      :sys.replace_state(Hub.WakeCap, &Map.delete(&1, {:name, "status-watcher"}))
    end)
  end

  test "a passive wait hears of another request without listening or taking it", ctx do
    one_wake()
    reader = attach("status-watcher", register: false)
    :gen_tcp.close(ctx.alice)
    eventually(fn -> not Hub.Presence.online?("status-watcher") end)
    ref = start_wait(reader, ctx.args)
    call = %Hub.Call{to_kind: "session", to_name: "status-watcher"}
    assert Hub.Presence.listening(call.to_name) == "none"
    assert %{state: "status_wait", sentence: sentence} = Hub.Tools.callee(call)
    assert sentence =~ "inbox"
    assert Hub.callee_state(call) =~ "status --wait"
    assert {:ok, _, _} = Hub.WakeCap.take({:name, call.to_name}, call.to_name)
    capped = Hub.Tools.callee(call, :status).sentence
    assert capped =~ "over its wake cap"
    assert capped =~ "signal"
    refute capped =~ "wait's own time ends"
    assert_only_answer_ends(ctx, reader, ref)
  end

  test "a status wait hears only other requests offered to its session", ctx do
    number = "claude:status-number-1"
    reader = attach("status-watcher", session: number, session_from: "hook", register: false)
    ref = start_wait(reader, ctx.args)
    call = %Hub.Call{to_kind: "session", to_name: "status-watcher", to_session: number}
    assert Hub.Tools.callee(call).state == "status_wait"

    for other <- [%{call | id: ctx.id}, %{call | to_session: "claude:status-number-2"}] do
      refute Hub.Tools.callee(other).state == "status_wait"
      refute Hub.callee_state(other) =~ "status --wait"
    end

    assert_only_answer_ends(ctx, reader, ref)
  end

  test "capped mail wakes the wait when a wake frees without another offer", ctx do
    {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => "queued"})
    await_dispatches()
    window = 1_000
    one_wake(window)
    earliest = System.monotonic_time(:millisecond) + window
    assert {:ok, _, _} = Hub.WakeCap.take({:name, "status-watcher"}, "status-watcher")

    assert %{"other_mail" => true, "timed_out" => false} = status(ctx.alice, ctx.args)
    assert System.monotonic_time(:millisecond) >= earliest
    assert [%{body: "queued"}] = Hub.inbox("status-watcher").lines
    assert_only_answer_ends(ctx, ctx.alice, start_wait(ctx.alice, ctx.args))
  end

  test "pending and live mail respect the cap, but an answer still wakes the wait", ctx do
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-worker", "request" => "other"})
    other = String.to_integer(await_event(ctx.bob)["meta"]["call_id"])
    eventually(fn -> Hub.repo().get!(Hub.Call, other).status == "delivered" end)
    one_wake()

    say = fn text ->
      {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => text})
    end

    say.("first")
    assert status(ctx.alice, ctx.args)["other_mail"]
    key = {:name, "status-watcher"}
    assert Map.has_key?(Hub.WakeCap.full([key]), key)
    say.("second")
    ref = start_wait(ctx.alice, ctx.args)
    say.("third")
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => other, "text" => "Other hold?"})
    eventually(fn -> match?([%{id: ^other}], Hub.inbox("status-watcher").held) end)
    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => other, "text" => "other answer"})
    assert finish_wait(ctx.alice, ref)["other_mail"]
    assert %{lines: [_, _, _], answers: [%{id: ^other}]} = Hub.inbox("status-watcher")
    assert_only_answer_ends(ctx, ctx.alice, start_wait(ctx.alice, ctx.args))
  end

  test "a full cap lets the watched hold start and end, but keeps other mail waiting", ctx do
    one_wake()
    assert {:ok, _, _} = Hub.WakeCap.take({:name, "status-watcher"}, "status-watcher")
    # The test must give up before the wait can return a hold at its deadline.
    args = %{ctx.args | "wait_seconds" => 600}
    ref = start_wait(ctx.alice, args)
    {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => "capped"})
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Hold?"})
    reply = finish_wait(ctx.alice, ref)
    assert %{"timed_out" => false, "held" => %{"question" => "Hold?"}} = reply
    refute reply["other_mail"]

    ref = start_wait(ctx.alice, args)
    {_, false} = call_tool(ctx.bob, "progress", %{"call_id" => ctx.id, "text" => "resumed"})
    reply = finish_wait(ctx.alice, ref)
    assert %{"timed_out" => false, "progress" => %{"text" => "resumed"}} = reply
    refute reply["held"]
    refute reply["other_mail"]

    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Again?"})

    assert %{"timed_out" => false, "held" => %{"question" => "Again?"}} =
             status(ctx.alice, args)
  end

  test "a read-only wait and its listener share one wake for the same request", ctx do
    one_wake()
    reader = attach("status-watcher", register: false)
    listener = tool(ctx.alice, "inbox", %{"wait_seconds" => 60})
    eventually(fn -> Registry.lookup(Hub.Presence, {:waiting, "status-watcher"}) != [] end)
    ref = start_wait(reader, ctx.args)

    {_, false} =
      call_tool(ctx.bob, "ask", %{"to" => "status-watcher", "request" => "another job"})

    assert {mail, false} = await_result(ctx.alice, listener)
    assert mail =~ "another job"
    assert {text, false} = await_result(reader, ref)

    assert %{"other_mail" => true, "timed_out" => false, "status" => "delivered"} =
             JSON.decode!(text)

    refute text =~ "another job"
    key = {:name, "status-watcher"}
    assert Map.has_key?(Hub.WakeCap.full([key]), key)

    ref = start_wait(reader, ctx.args)
    {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => "capped"})
    assert_only_answer_ends(ctx, reader, ref)
  end

  test "progress does not wake a wait, but a hold does, without marking the notice", ctx do
    ref = start_wait(ctx.alice, ctx.args)
    {_, false} = call_tool(ctx.bob, "progress", %{"call_id" => ctx.id, "text" => "checking"})
    assert {:error, :timeout} = recv(ctx.alice, 150)
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Publish?"})

    assert %{"timed_out" => false, "held" => %{"question" => "Publish?"}} =
             finish_wait(ctx.alice, ref)

    # a hold reads as shown while it is offered, until nobody took it
    await_dispatches()
    assert [held] = Hub.inbox("status-watcher").held

    # the same hold offered again, and its question replaced, are not a new hold
    ref = start_wait(ctx.alice, ctx.args)
    Hub.Presence.offer("status-watcher", Hub.Adapter.Session.held_event(held))
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Publish now?"})
    assert %{"held" => %{"question" => "Publish now?"}} = status(ctx.bob, %{"call_id" => ctx.id})
    assert {:error, :timeout} = recv(ctx.alice, 150)

    # the hold's end is; a wait that something before had ended would still show the hold
    {_, false} = call_tool(ctx.bob, "progress", %{"call_id" => ctx.id, "text" => "resuming"})
    reply = finish_wait(ctx.alice, ref)
    assert %{"timed_out" => false, "progress" => %{"text" => "resuming"}} = reply
    refute reply["held"]
  end

  test "an unseen hold returns once per session, then the wait hears the answer", ctx do
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Ship?"})
    reply = status(ctx.alice, ctx.args)
    assert %{"held" => %{"question" => "Ship?"}, "timed_out" => false} = reply
    refute reply["other_mail"]

    other = attach("status-watcher", session: "claude:held-3333", session_from: "hook")
    assert status(other, %{"call_id" => ctx.id})["held"]["question"] == "Ship?"

    waits = for sock <- [ctx.alice, other], do: {sock, tool(sock, "status", ctx.args)}
    armed("status-watcher", 2)
    for {sock, _} <- waits, do: assert({:error, :timeout} = recv(sock, 150))
    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => ctx.id, "text" => "shipped"})

    for {sock, ref} <- waits do
      assert %{"answer" => "shipped", "timed_out" => false} = finish_wait(sock, ref)
    end

    # A closed reply frees this call's reminders for both sessions.
    assert :ets.info(Hub.StatusReads, :size) == 0
  end

  test "at the reminder limit a wait ignores old mail and holds but hears live changes", ctx do
    now = DateTime.utc_now()
    for n <- 1..49_999, do: :ets.insert(Hub.StatusReads, {-n, true, now})
    on_exit(fn -> :ets.delete(Hub.Listened, :status_reads_full) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # The last slot goes to the plain read. It still works when new rows cannot fit.
        refute status(ctx.alice, %{"call_id" => ctx.id})["hint"]
        assert :ets.info(Hub.StatusReads, :size) == 50_000
        assert status(ctx.alice, %{"call_id" => ctx.id})["hint"]
        {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => "old"})
        await_dispatches()
        one_wake()
        args = %{ctx.args | "wait_seconds" => 1}
        assert %{"timed_out" => true} = status(ctx.alice, args)
        assert Hub.WakeCap.full([{:name, "status-watcher"}]) == %{}

        {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Ship?"})
        await_dispatches()
        assert %{"timed_out" => true, "held" => _} = status(ctx.alice, args)
        ref = start_wait(ctx.alice, ctx.args)
        {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => "new"})
        assert %{"other_mail" => true, "timed_out" => false} = finish_wait(ctx.alice, ref)
        assert :ets.info(Hub.StatusReads, :size) == 50_000
        assert_only_answer_ends(ctx, ctx.alice, start_wait(ctx.alice, ctx.args))
      end)

    assert length(Regex.scan(~r/status reminder limit/, log)) == 1
    assert :ets.info(Hub.StatusReads, :size) == 49_999
  end

  test "a hold ending after the last deadline check is a change, not a timeout", ctx do
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Ship?"})
    assert status(ctx.alice, ctx.args)["held"]
    ep = Hub.repo().get_by!(Hub.Endpoint, name: "status-watcher")
    barrier = make_ref()
    on_exit(fn -> :telemetry.detach(barrier) end)

    # With a zero budget the second hold read is the final check. Resume exactly after
    # SQLite returned that row and before the wait reads the whole call for its reply.
    :telemetry.attach(
      barrier,
      [:hub, :repo, :query],
      fn _, _, meta, waiter ->
        if self() == waiter and meta.source == "hub_calls" and
             match?({:ok, %{columns: ["held_at"]}}, meta.result) and
             Process.put(barrier, true) == true do
          :telemetry.detach(barrier)
          Hub.progress(ctx.id, %{name: "status-worker", kind: "session"}, "resumed")
        end
      end,
      self()
    )

    assert {:reply, text, false, _} = Hub.Tools.wait_status(ctx.id, 0, ep, self())
    assert %{"progress" => %{"text" => "resumed"}, "timed_out" => false} = JSON.decode!(text)
  end

  test "capped offers cannot postpone the row check that sees a hold end", ctx do
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Ship?"})
    assert status(ctx.alice, ctx.args)["held"]
    await_dispatches()
    one_wake()
    assert {:ok, _, _} = Hub.WakeCap.take({:name, "status-watcher"}, "status-watcher")
    ref = start_wait(ctx.alice, ctx.args)
    [{pid, _}] = Registry.lookup(Hub.Presence, {:status, "status-watcher"})

    # Keep the first signal in flight across the one-second row check. Queue a second
    # one and then a free wake: if the clock starts over it will report other mail.
    :sys.suspend(Hub.WakeCap)

    try do
      send(pid, {:other_mail, {"line", "81", nil}, nil})

      eventually(fn ->
        {:messages, messages} = Process.info(Process.whereis(Hub.WakeCap), :messages)
        Enum.any?(messages, &match?({:"$gen_call", {^pid, _}, {{:signal, _, _, _}, _, _, _}}, &1))
      end)

      {:ok, _} = Hub.progress(ctx.id, %{name: "status-worker", kind: "session"}, "resumed")
      send(pid, {:other_mail, {"line", "82", nil}, nil})
      send(pid, {:other_mail, {"answer", "83", "answered"}, nil})
      assert {:error, :timeout} = recv(ctx.alice, 1_010)
    after
      :sys.resume(Hub.WakeCap)
    end

    reply = finish_wait(ctx.alice, ref)
    assert %{"progress" => %{"text" => "resumed"}, "timed_out" => false} = reply
    refute reply["other_mail"]
  end

  test "a late answer between waits wakes again after the expiry was read", ctx do
    reader = attach("status-watcher", session: "claude:late-4444", session_from: "hook")
    {_, false} = call_tool(reader, "ask", %{"to" => "status-worker", "request" => "extra"})
    id = String.to_integer(await_event(ctx.bob)["meta"]["call_id"])
    eventually(fn -> Hub.repo().get!(Hub.Call, id).status == "delivered" end)

    Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^id),
      set: [deadline_at: DateTime.add(DateTime.utc_now(), -60)]
    )

    Hub.sweep()
    assert Hub.repo().get!(Hub.Call, id).status == "expired"
    assert status(reader, ctx.args)["other_mail"]
    {_, false} = call_tool(reader, "inbox", %{})
    eventually(fn -> Hub.repo().get!(Hub.Call, id).answer_delivered_at != nil end)

    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => id, "text" => "late"})
    assert status(reader, ctx.args)["other_mail"]
    {_, false} = call_tool(reader, "inbox", %{})
    eventually(fn -> Hub.repo().get!(Hub.Call, id).answer_delivered_at != nil end)
    assert status(reader, %{ctx.args | "wait_seconds" => 1})["timed_out"]
  end

  test "unread mail wakes once across reconnects, including mail between waits", ctx do
    say = fn text ->
      {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => text})
    end

    say.("first")
    assert status(ctx.alice, ctx.args)["other_mail"]

    # One session's wake must not hide the same unbound line from another session.
    other = attach("status-watcher", session: "claude:status-2222", session_from: "hook")
    assert status(other, ctx.args)["other_mail"]

    # A new connection of the first session knows that line: its wait goes on until the next.
    reader = attach("status-watcher", register: false)
    ref = start_wait(reader, ctx.args)
    say.("second")
    assert finish_wait(reader, ref)["other_mail"]
    say.("third")
    assert status(reader, ctx.args)["other_mail"]
    assert [first, _, _] = Hub.inbox("status-watcher").lines

    # all three unread and known; one of them offered again is no news
    ref = start_wait(reader, ctx.args)
    Hub.Presence.offer("status-watcher", Hub.Adapter.Session.line_event(first))
    assert_only_answer_ends(ctx, reader, ref)
  end

  test "quiet mail, a delivered request and cancelling another call do not interrupt", ctx do
    {_, false} = call_tool(ctx.bob, "ask", %{"to" => "status-watcher", "request" => "owed"})
    {_, false} = call_tool(ctx.alice, "inbox", %{})
    eventually(fn -> match?([%{status: "delivered"}], Hub.inbox("status-watcher").requests) end)

    {_, false} =
      call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => "FYI", "quiet" => true})

    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-worker", "request" => "withdraw"})
    other = await_event(ctx.bob)["meta"]["call_id"]

    eventually(fn ->
      Hub.repo().get!(Hub.Call, String.to_integer(other)).status == "delivered"
    end)

    reader = attach("status-watcher", register: false)
    ref = start_wait(reader, ctx.args)
    {_, false} = call_tool(ctx.alice, "cancel", %{"call_id" => other})
    assert_only_answer_ends(ctx, reader, ref)
  end

  test "an acknowledging listener and a wait both see the watched answer", ctx do
    reader = attach("status-watcher", register: false)

    send_line(ctx.alice, %{
      "type" => "tool",
      "name" => "inbox",
      "ack" => true,
      "ref" => "hook",
      "args" => %{"wait_seconds" => 60}
    })

    ref = start_wait(reader, ctx.args)
    eventually(fn -> Registry.lookup(Hub.Presence, {:waiting, "status-watcher"}) != [] end)

    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => ctx.id, "text" => "approved"})
    assert {mail, false} = await_result(ctx.alice, "hook")
    assert mail =~ "approved"
    assert finish_wait(reader, ref)["answer"] == "approved"
    assert is_nil(Hub.repo().get!(Hub.Call, ctx.id).answer_delivered_at)
    send_line(ctx.alice, %{"type" => "ack", "ref" => "hook"})
    eventually(fn -> Hub.repo().get!(Hub.Call, ctx.id).answer_delivered_at != nil end)
  end

  test "a wait finds an outcome even without a live offer", ctx do
    ref = start_wait(ctx.alice, ctx.args)
    {:ok, _} = Hub.answer(ctx.id, "status-worker", "blocked", status: "failed", dispatch: :none)

    assert %{"timed_out" => false, "status" => "failed", "answer" => "blocked"} =
             finish_wait(ctx.alice, ref)

    assert [_] = Hub.inbox("status-watcher").answers
  end

  test "only participants can wait, and a second read suggests waiting across connections", ctx do
    assert {why, true} = call_tool(attach("stranger"), "status", ctx.args)
    assert why =~ "no call #{ctx.id} of yours"
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-worker", "request" => "second"})
    ids = [ctx.id, await_event(ctx.bob)["meta"]["call_id"]]
    reader = attach("status-watcher", register: false)

    for who <- [ctx.alice, ctx.bob, ctx.bob, reader], id <- ids do
      {text, false} = call_tool(who, "status", %{"call_id" => id})
      hint = JSON.decode!(text)["hint"]

      if who == reader do
        assert hint =~ "hub --as status-watcher status #{id} --wait 50"
        assert hint =~ "wait_seconds: 50"
      else
        refute hint
      end
    end

    assert {_, false} = call_tool(ctx.alice, "status", %{"wait_seconds" => 0})

    for invalid <- [-1, "bad"] do
      assert {_, true} = call_tool(ctx.alice, "status", %{ctx.args | "wait_seconds" => invalid})
    end

    assert {_, true} = call_tool(ctx.alice, "status", %{"wait_seconds" => 60})
    assert {_, true} = call_tool(ctx.alice, "status", Map.put(ctx.args, "timeline", true))
  end

  test "mail an inbox read took is forgotten: the same answer back in the inbox wakes again",
       ctx do
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-worker", "request" => "extra"})
    id = String.to_integer(await_event(ctx.bob)["meta"]["call_id"])
    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => id, "text" => "done"})
    await_dispatches()
    assert status(ctx.alice, ctx.args)["other_mail"]

    # the connection marks what an inbox reply handed over before it takes the next request
    {_, false} = call_tool(ctx.alice, "inbox", %{})
    caught_up(ctx.alice, child_wait_ms())
    assert Hub.inbox("status-watcher").answers == []
    assert status(ctx.alice, %{ctx.args | "wait_seconds" => 1})["timed_out"]

    # as after a turn that failed: nothing is offered now, only the wait's inbox read can tell
    assert Hub.answer_not_taken(id, "the turn that took it failed")

    assert %{"other_mail" => true, "timed_out" => false} =
             status(ctx.alice, %{ctx.args | "wait_seconds" => 2})
  end

  test "progress and a new hold at once: a wait on a held call tells the new hold, once", ctx do
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Publish?"})
    assert status(ctx.alice, %{"call_id" => ctx.id})["held"]["question"] == "Publish?"

    ref = start_wait(ctx.alice, ctx.args)
    {_, false} = call_tool(ctx.bob, "progress", %{"call_id" => ctx.id, "text" => "resuming"})
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Delete too?"})
    reply = finish_wait(ctx.alice, ref)
    assert reply["timed_out"] == false

    # The wait looks at the call each second. On a slow machine it can look between the two
    # and return for the end of the first hold; then the next wait returns with the new one.
    reply = if reply["held"], do: reply, else: status(ctx.alice, ctx.args)
    assert %{"timed_out" => false, "held" => %{"question" => "Delete too?"}} = reply

    assert_only_answer_ends(ctx, ctx.alice, start_wait(ctx.alice, ctx.args))
  end

  test "the second undelivered notice of a call wakes a wait that knew the first", ctx do
    attach("status-absent")
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-absent", "request" => "ping"})
    id = Hub.repo().get_by!(Hub.Call, to_name: "status-absent").id
    # a sweep that meets a call its dispatch still holds stamps nothing
    await_dispatches()

    Hub.sweep(DateTime.add(DateTime.utc_now(), Hub.undelivered_after_s() + 1))
    assert status(ctx.alice, ctx.args)["other_mail"]

    again = fn ->
      Hub.sweep(DateTime.add(DateTime.utc_now(), Hub.undelivered_again_after_s() + 1))
    end

    assert_wakes_once(ctx, again, fn ->
      call = Hub.repo().get!(Hub.Call, id)
      assert %DateTime{} = call.still_undelivered_at
      Hub.Adapter.Session.undelivered_event(call)
    end)
  end

  test "each undelivered notice for the watched call is news about that call", ctx do
    attach("status-absent")
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-absent", "request" => "ping"})
    id = Hub.repo().get_by!(Hub.Call, to_name: "status-absent").id
    args = %{ctx.args | "call_id" => id}
    await_dispatches()

    Hub.sweep(DateTime.add(DateTime.utc_now(), Hub.undelivered_after_s() + 1))
    first = status(ctx.alice, args)
    assert %{"notice" => "undelivered", "timed_out" => false, "undelivered_at" => _} = first
    refute first["other_mail"]

    ref = start_wait(ctx.alice, args)
    Hub.sweep(DateTime.add(DateTime.utc_now(), Hub.undelivered_again_after_s() + 1))
    second = finish_wait(ctx.alice, ref)

    assert %{"notice" => "undelivered", "timed_out" => false, "still_undelivered_at" => _} =
             second

    refute second["other_mail"]
    assert [%{id: ^id}] = Hub.inbox("status-watcher").undelivered

    {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => "separate"})
    other = status(ctx.alice, args)
    assert other["other_mail"]
    refute other["notice"]
  end

  test "a note on a request the waiter has wakes a wait", ctx do
    {_, false} = call_tool(ctx.bob, "ask", %{"to" => "status-watcher", "request" => "owed"})
    {_, false} = call_tool(ctx.alice, "inbox", %{})
    id = Hub.repo().get_by!(Hub.Call, to_name: "status-watcher").id
    eventually(fn -> Hub.repo().get!(Hub.Call, id).status == "delivered" end)

    note = fn ->
      {_, false} = call_tool(ctx.bob, "note", %{"call_id" => id, "text" => "and this"})
    end

    assert_wakes_once(ctx, note, fn ->
      [note] = Hub.notes([id])
      Hub.Adapter.Session.note_event(Hub.repo().get!(Hub.Call, id), note)
    end)
  end

  test "a hold on another call wakes a wait as mail, not as the watched call's hold", ctx do
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-worker", "request" => "other"})
    id = String.to_integer(await_event(ctx.bob)["meta"]["call_id"])
    eventually(fn -> Hub.repo().get!(Hub.Call, id).status == "delivered" end)

    hold = fn ->
      {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => id, "text" => "Really?"})
    end

    assert_wakes_once(ctx, hold, fn ->
      Hub.Adapter.Session.held_event(Hub.repo().get!(Hub.Call, id))
    end)
  end

  test "a hold missing from inbox during a retry is still the same hold", ctx do
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-worker", "request" => "other"})
    id = String.to_integer(await_event(ctx.bob)["meta"]["call_id"])
    eventually(fn -> Hub.repo().get!(Hub.Call, id).status == "delivered" end)
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => id, "text" => "Really?"})
    await_dispatches()
    assert status(ctx.alice, ctx.args)["other_mail"]

    # Put the next wait between show_held's stamp and its offer.
    call = from c in Hub.Call, where: c.id == ^id
    Hub.repo().update_all(call, set: [held_shown_at: DateTime.utc_now()])
    assert Hub.inbox("status-watcher").held == []
    ref = start_wait(ctx.alice, ctx.args)
    Hub.Presence.offer("status-watcher", Hub.Adapter.Session.held_event(Hub.repo().one!(call)))
    Hub.repo().update_all(call, set: [held_shown_at: nil])
    assert {:error, :timeout} = recv(ctx.alice, 150)

    {_, false} = call_tool(ctx.bob, "progress", %{"call_id" => id, "text" => "resuming"})
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => id, "text" => "Another question?"})
    assert finish_wait(ctx.alice, ref)["other_mail"]
  end

  test "a call that expires during a wait ends it with that outcome", ctx do
    ref = start_wait(ctx.alice, ctx.args)

    Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^ctx.id),
      set: [deadline_at: DateTime.add(DateTime.utc_now(), -60)]
    )

    Hub.sweep()
    reply = finish_wait(ctx.alice, ref)
    assert %{"status" => "expired", "timed_out" => false} = reply
    refute reply["other_mail"]
  end

  test "more than 600 seconds are taken as 600, not refused", ctx do
    ep = Hub.repo().get_by!(Hub.Endpoint, name: "status-watcher")

    for {seconds, ms} <- [{599, 599_000}, {600, 600_000}, {601, 600_000}, {"86400", 600_000}] do
      args = %{ctx.args | "wait_seconds" => seconds}
      assert {:status_wait, ctx.id, ms} == Hub.Tools.handle("status", args, ep)
    end

    ref = start_wait(ctx.alice, %{ctx.args | "wait_seconds" => 86_400})
    assert_only_answer_ends(ctx, ctx.alice, ref)
  end

  # A session under a folder name; its connection states its number only with `session` in
  # `opts`. The process named is never alive, so the name is free once the connection is gone.
  defp folder_session(number, opts \\ []) do
    agent = %{
      "pid" => 4_000_000 + System.unique_integer([:positive]),
      "started" => "Thu Jan  1 00:00:00 1970",
      "base" => "status-folder",
      "session" => number
    }

    attach_welcome(nil, [agent: agent, harness: "claude", secret: nil] ++ opts)
  end

  test "a folder session ending before it takes the watched call is news about that call", ctx do
    {folder, %{"name" => name}} = folder_session("claude:status-ended-3")
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => name, "request" => "ping"})
    id = Hub.repo().get_by!(Hub.Call, to_name: name).id
    await_dispatches()
    ref = start_wait(ctx.alice, %{ctx.args | "call_id" => id})
    :gen_tcp.close(folder)
    eventually(fn -> not Hub.Presence.online?(name) end)
    Hub.tell_unheld()

    reply = finish_wait(ctx.alice, ref)
    assert %{"notice" => "not_running", "timed_out" => false, "status" => "pending"} = reply
    refute reply["other_mail"]
    assert [%{id: ^id}] = Hub.inbox("status-watcher").not_running
  end

  test "a folder session ending takes precedence over an unread undelivered notice", ctx do
    {folder, %{"name" => name}} = folder_session("claude:status-ended-5")
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => name, "request" => "ping"})
    id = Hub.repo().get_by!(Hub.Call, to_name: name).id
    await_dispatches()
    Hub.sweep(DateTime.add(DateTime.utc_now(), Hub.undelivered_after_s() + 1))
    :gen_tcp.close(folder)
    eventually(fn -> not Hub.Presence.online?(name) end)
    Hub.tell_unheld()

    assert %{undelivered: [%{id: ^id}], not_running: [%{id: ^id}]} = Hub.inbox("status-watcher")
    reply = status(ctx.alice, %{ctx.args | "call_id" => id})
    assert %{"notice" => "not_running", "undelivered_at" => _, "timed_out" => false} = reply
    refute reply["other_mail"]
  end

  test "an unavailable folder lookup does not break the sender's request" do
    Hub.Presence.watch_status("status-reader", nil, 1)
    call = %Hub.Call{id: 2, to_name: "status-reader", to_session: "claude:current"}
    assert Hub.Presence.status_watchers(call) == [nil]

    ExUnit.CaptureLog.capture_log(fn ->
      Hub.repo().query!("CREATE TEMP TABLE hub_endpoints (id INTEGER)")

      try do
        assert Hub.Presence.status_watchers(call) == []
      after
        Hub.repo().query!("DROP TABLE temp.hub_endpoints")
      end
    end)
  end

  test "an unnumbered folder wait hears an answer bound to the present session", ctx do
    number = "claude:status-present-4"
    {reader, %{"name" => name}} = folder_session(number)
    {_, false} = call_tool(reader, "ask", %{"to" => "status-worker", "request" => "watch"})
    watched = String.to_integer(await_event(ctx.bob)["meta"]["call_id"])
    from = %{name: name, kind: "session", session: number}
    {:ok, other} = Hub.call(%{from: from, to: "status-worker", body: "other"})
    assert other.from_session == number
    assert await_event(ctx.bob)["meta"]["call_id"] == to_string(other.id)

    ref = start_wait(reader, %{ctx.args | "call_id" => watched}, name)
    assert [{_, {nil, _}}] = Registry.lookup(Hub.Presence, {:status, name})
    call = %Hub.Call{to_kind: "session", to_name: name, to_session: number}
    assert %{state: "status_wait", sentence: sentence} = Hub.Tools.callee(call)
    assert sentence =~ "a connection with no session number"
    refute Hub.Tools.callee(%{call | to_session: "claude:other-1"}).state == "status_wait"
    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => other.id, "text" => "present"})
    assert finish_wait(reader, ref)["other_mail"]
    assert [%{from_session: ^number, answer: "present"}] = Hub.inbox(name).answers
  end

  test "an answer owed to a folder name's session before does not wake its new session's wait",
       ctx do
    # the first session asks, and ends before the answer
    number = "claude:status-first-1"

    {first, %{"name" => name}} =
      folder_session(number, session: number, session_from: "hook")

    {_, false} = call_tool(first, "ask", %{"to" => "status-worker", "request" => "old"})
    old = String.to_integer(await_event(ctx.bob)["meta"]["call_id"])
    assert Hub.repo().get!(Hub.Call, old).from_session == number
    :gen_tcp.close(first)
    eventually(fn -> not Hub.Presence.online?(name) end)

    # the next one takes the name, on a connection that states no number
    {next, %{"name" => ^name}} = folder_session("claude:status-next-2")
    {_, false} = call_tool(next, "ask", %{"to" => "status-worker", "request" => "new"})
    new = String.to_integer(await_event(ctx.bob)["meta"]["call_id"])
    eventually(fn -> Hub.repo().get!(Hub.Call, new).status == "delivered" end)

    ref = start_wait(next, %{"call_id" => new, "wait_seconds" => 60}, name)
    assert [{_, {nil, _}}] = Registry.lookup(Hub.Presence, {:status, name})
    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => old, "text" => "for the first"})
    # offered, and taken by nobody
    eventually(fn -> Hub.repo().get!(Hub.Call, old).answer_attempts > 0 end)

    # it is not in this session's inbox, so it is no mail of its own
    assert %{answers: [], previous: [], requests: [], lines: []} = Hub.inbox(name)
    assert_only_answer_ends(%{ctx | id: new}, next, ref)
  end
end
