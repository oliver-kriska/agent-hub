defmodule Hub.AgyWakeTest do
  # The hub's half of waking an idle Antigravity conversation (`Hub.agy_wake/1`): whatever
  # route wakes one in the end, each wake is counted against the session's wake cap
  # (`Hub.WakeCap`) as a waiting Claude Code or Codex session's batch is. Nothing calls it yet.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @kinds ~w(request answer cancelled note undelivered line held not_running)
  @a "0f3c1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"
  @process %{"pid" => 4_000_500, "started" => "Mon Jan  1 00:00:00 2001"}
  @window 60_000

  setup do
    stop_connections()
    on_exit(&stop_connections/0)

    :sys.replace_state(Hub.WakeCap, fn state ->
      for {{_, _}, %{timer: t}} <- state, is_reference(t), do: Process.cancel_timer(t)
      %{}
    end)

    :ets.delete_all_objects(Hub.Numbers)
    {:ok, _} = Hub.register(%{name: "boss", kind: "session"})
    :ok
  end

  defp n(id), do: "antigravity:" <> id

  defp cap(max) do
    old = Application.get_env(:hub, :hub)

    Application.put_env(
      :hub,
      :hub,
      Keyword.merge(old, max_wakes_per_hour: max, wake_window_ms: @window)
    )

    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  # a conversation that attached once, then closed its connection while its agy runs on
  defp idle_conversation do
    conv =
      attach("work-antigravity",
        harness: "antigravity",
        push_kinds: @kinds,
        session: n(@a),
        session_from: "call",
        session_agent: Map.put(@process, "thread", @a)
      )

    :gen_tcp.close(conv)
    assert eventually(fn -> Hub.Presence.names_of(n(@a)) == [] end)
  end

  defp send_call(body) do
    {:ok, c} =
      Hub.call(%{from: %{name: "boss", kind: "session"}, to: "work-antigravity", body: body},
        dispatch: :none
      )

    c
  end

  test "a wake per arrival, counted; nothing new is no wake; over the cap only the new is held, and agents shows it" do
    cap(2)
    idle_conversation()

    assert %{wake: false, why: :nothing} = Hub.agy_wake(n(@a))

    one = send_call("one")
    assert %{wake: true, token: t1, notice: nil} = Hub.agy_wake(n(@a))
    assert is_reference(t1)
    assert %{wake: false, why: :same} = Hub.agy_wake(n(@a))

    _two = send_call("two")
    assert %{wake: true, token: t2} = Hub.agy_wake(n(@a))
    assert is_reference(t2)

    three = send_call("three")
    assert %{wake: false, why: {:capped, free_in}} = Hub.agy_wake(n(@a))
    assert free_in > 0 and free_in <= @window

    assert [%{name: "work-antigravity", session: session, held: held}] =
             Hub.WakeCap.capped("work-antigravity")

    assert session == n(@a)
    assert held >= 1
    assert Hub.WakeCap.agents_fields()["work-antigravity"] =~ "session #{n(@a)}"
    assert Enum.any?(Hub.events(three.id), &(&1.kind == "wake_capped"))
    refute Enum.any?(Hub.events(one.id), &(&1.kind == "wake_capped"))

    # a wake not carried out goes back: the next ask may wake
    Hub.agy_wake_unused(n(@a), t2)
    assert eventually(fn -> match?(%{wake: true}, Hub.agy_wake(n(@a))) end)
  end

  test "only the session's own answer is new: a wake, uncounted, also over the cap" do
    cap(1)

    conv =
      attach("work-antigravity",
        harness: "antigravity",
        push_kinds: @kinds,
        session: n(@a),
        session_from: "call",
        session_agent: Map.put(@process, "thread", @a)
      )

    _peer = attach("peer")
    {text, false} = call_tool(conv, "ask", %{"to" => "peer", "request" => "ping"})
    [_, id] = Regex.run(~r/call (\d+)/, text)
    :gen_tcp.close(conv)
    assert eventually(fn -> Hub.Presence.names_of(n(@a)) == [] end)

    # the cap is spent by another name's request
    _req = send_call("one")
    assert %{wake: true, token: t} = Hub.agy_wake(n(@a))
    assert is_reference(t)

    {:ok, _} = Hub.answer(String.to_integer(id), "peer", "done")
    assert %{wake: true, token: nil} = Hub.agy_wake(n(@a))
  end

  test "over the cap, the session's own answer still wakes it, uncounted; what other names sent stays new" do
    cap(1)

    conv =
      attach("work-antigravity",
        harness: "antigravity",
        push_kinds: @kinds,
        session: n(@a),
        session_from: "call",
        session_agent: Map.put(@process, "thread", @a)
      )

    _peer = attach("peer")
    {text, false} = call_tool(conv, "ask", %{"to" => "peer", "request" => "ping"})
    [_, id] = Regex.run(~r/call (\d+)/, text)
    :gen_tcp.close(conv)
    assert eventually(fn -> Hub.Presence.names_of(n(@a)) == [] end)

    _one = send_call("one")
    assert %{wake: true, token: t} = Hub.agy_wake(n(@a))
    assert is_reference(t)

    # the cap is spent: a new request and the conversation's own answer arrive together
    two = send_call("two")
    {:ok, _} = Hub.answer(String.to_integer(id), "peer", "done")
    assert %{wake: true, token: nil} = Hub.agy_wake(n(@a))
    assert Enum.any?(Hub.events(two.id), &(&1.kind == "wake_capped"))

    # the request is still new: capped again, not :same
    assert %{wake: false, why: {:capped, _}} = Hub.agy_wake(n(@a))
  end

  test "an unused wake gives back only itself, once; an older one changes nothing" do
    cap(5)
    idle_conversation()
    _one = send_call("one")
    assert %{wake: true, token: t1} = Hub.agy_wake(n(@a))
    _two = send_call("two")
    assert %{wake: true, token: t2} = Hub.agy_wake(n(@a))

    # the older wake's token: the last record stays
    Hub.agy_wake_unused(n(@a), t1)
    assert %{wake: false, why: :same} = Hub.agy_wake(n(@a))

    # the last one's, twice: "two" is new again once, "one" stays woken for
    Hub.agy_wake_unused(n(@a), t2)
    Hub.agy_wake_unused(n(@a), t2)
    assert %{wake: true, token: t3} = Hub.agy_wake(n(@a))
    assert is_reference(t3)
    assert %{wake: false, why: :same} = Hub.agy_wake(n(@a))
  end

  test "the mark is the one mail gave before: a note's call left out, sorted as 2-tuples" do
    idle_conversation()
    req = send_call("one")
    {:ok, _} = Hub.dispatch(req.id, DateTime.add(DateTime.utc_now(), 86_000)) |> then(&{:ok, &1})
    {:ok, note} = Hub.note(req.id, %{name: "boss", kind: "session"}, "a detail")
    note_id = if is_map(note), do: note.id, else: note

    {true, mark} = Hub.mail(n(@a))
    ids = Enum.sort([{:request, req.id}, {:note, note_id}])

    expected =
      :crypto.hash(:sha256, :erlang.term_to_binary({n(@a), ids}))
      |> binary_part(0, 8)
      |> Base.encode16(case: :lower)

    assert mark == expected
    assert Hub.agy_wake(n(@a)).mark == expected
  end

  test "the cap off: a wake, nothing counted" do
    cap(0)
    idle_conversation()
    _c = send_call("one")
    assert %{wake: true, token: nil, undo: undo} = Hub.agy_wake(n(@a))
    assert Hub.WakeCap.capped("work-antigravity") == []

    # a wake that counted nothing goes back too: its item is new again
    assert %{wake: false, why: :same} = Hub.agy_wake(n(@a))
    Hub.agy_wake_unused(n(@a), undo)
    assert %{wake: true} = Hub.agy_wake(n(@a))
  end

  test "asked together (the hook and a held listen), one arrival wakes once" do
    # pins the outcome only: the test database's one shared connection already runs these one
    # after another, so the race the lock closes does not happen here
    idle_conversation()
    _c = send_call("one")

    wakes =
      1..8
      |> Enum.map(fn _ -> Task.async(fn -> Hub.agy_wake(n(@a)) end) end)
      |> Enum.map(&Task.await/1)
      |> Enum.count(& &1.wake)

    assert wakes == 1
  end

  # a busy database while the mark is written: the table gone stands in for it (the test's own
  # transaction brings it back)
  defp marks_table_gone,
    do: Hub.Repo.query!("ALTER TABLE hub_wake_marks RENAME TO hub_wake_marks_away")

  defp marks_table_back,
    do: Hub.Repo.query!("ALTER TABLE hub_wake_marks_away RENAME TO hub_wake_marks")

  test "a mark that cannot be written gives the counted wake back to the cap" do
    cap(2)
    idle_conversation()
    _one = send_call("one")
    assert %{wake: true} = Hub.agy_wake(n(@a))
    _two = send_call("two")

    marks_table_gone()
    assert_raise Exqlite.Error, fn -> Hub.agy_wake(n(@a)) end
    marks_table_back()

    # not counted: the second wake of two is still free
    assert %{wake: true, token: token} = Hub.agy_wake(n(@a))
    assert is_reference(token)
  end

  test "a wake undone while the database is busy: undone in memory, the cap's wake back, no crash" do
    cap(2)
    idle_conversation()
    _one = send_call("one")
    assert %{wake: true, undo: undo} = Hub.agy_wake(n(@a))

    marks_table_gone()
    assert :ok = Hub.agy_wake_unused(n(@a), undo, [])
    marks_table_back()

    assert Hub.Numbers.woke(n(@a)) == []
    assert %{wake: true} = Hub.agy_wake(n(@a))
    _two = send_call("two")
    assert %{wake: true} = Hub.agy_wake(n(@a))
  end
end
