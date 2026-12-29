defmodule Hub.WakeCapTest do
  # How often other names may wake one listening session (`Hub.WakeCap`): counted per session
  # at the hub's hand-over, held over the cap (never dropped), handed over as the window rolls.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Call

  @kinds ~w(request answer cancelled note undelivered line held not_running)
  @window 60_000

  setup do
    stop_connections()
    on_exit(&stop_connections/0)

    :sys.replace_state(Hub.WakeCap, fn state ->
      for {{_, _}, %{timer: t}} <- state, is_reference(t), do: Process.cancel_timer(t)
      %{}
    end)

    :ets.delete_all_objects(Hub.Numbers)
    for name <- ~w(boss b2 b3 w), do: {:ok, _} = Hub.register(%{name: name, kind: "session"})
    :ok
  end

  # The counter's half second (`wake_cap_timeout_ms`) is too short for a busy machine: past it, a
  # wake is not counted. Only the test of that limit keeps it.
  defp cap(max, window_ms \\ @window, timeout_ms \\ 60_000) do
    old = Application.get_env(:hub, :hub)

    Application.put_env(
      :hub,
      :hub,
      Keyword.merge(old,
        max_wakes_per_hour: max,
        wake_window_ms: window_ms,
        wake_cap_timeout_ms: timeout_ms
      )
    )

    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp send_call(from, body \\ "job") do
    {:ok, c} =
      Hub.call(%{from: %{name: from, kind: "session"}, to: "w", body: body}, dispatch: :none)

    c
  end

  # offered now, whatever its retry time
  defp offer(%Call{id: id}), do: Hub.dispatch(id, DateTime.add(DateTime.utc_now(), 86_000))

  defp wait(sock), do: tool(sock, "inbox", %{"wait_seconds" => 30, "new_only" => true})

  # a wait with nothing to take yet, once the hub has it: an offer sent before that finds nobody
  # listening, so the cap has nothing to hold until the wait reads the inbox itself
  defp waiting(sock) do
    ref = wait(sock)
    caught_up(sock)
    ref
  end

  defp got(sock, ref, timeout \\ 5_000) do
    {text, false} = await_result(sock, ref, timeout)
    JSON.decode!(text)
  end

  defp ids(box, list \\ "requests"), do: Enum.map(box[list] || [], & &1["call_id"])
  defp call!(id), do: Hub.repo().get!(Call, id)
  defp kinds(id), do: Enum.map(Hub.events(id), & &1.kind)
  defp entry(key), do: Map.get(:sys.get_state(Hub.WakeCap), key)
  defp wakes(key), do: length((entry(key) || %{wakes: []}).wakes)
  defp held_ids(key), do: (entry(key) || %{held: MapSet.new()}).held

  # every wake left the window, without waiting for it
  defp age,
    do:
      :sys.replace_state(
        Hub.WakeCap,
        &Map.new(&1, fn
          {{_, _} = k, e} -> {k, %{e | wakes: []}}
          other -> other
        end)
      )

  # only the oldest wake of `key` left the window: a rolling window frees one wake
  defp age_oldest(key) do
    :sys.replace_state(Hub.WakeCap, fn state ->
      Map.update!(state, key, fn %{wakes: [oldest | rest]} = e ->
        %{e | wakes: [%{oldest | at: oldest.at - @window} | rest]}
      end)
    end)
  end

  # the counter's own push timer for `key` fires (it is armed: `armed/1`, or `disarm/1`ed)
  defp fire(key), do: send(Hub.WakeCap, {:free, key, entry(key).tag})

  defp armed(key) do
    %{timer: timer} = entry(key)
    assert is_reference(timer)
    Process.read_timer(timer)
  end

  defp idle, do: eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

  # the drain the counter started for `key` last has ended
  defp drained(key) do
    pid = eventually_value(fn -> entry(key).drain end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
  end

  defp eventually_value(fun) do
    eventually(fn -> fun.() != nil end)
    fun.()
  end

  # another line like `line`, not shown yet, bound to session `number` (nil: to none)
  defp line_copy(line, number),
    do: Hub.repo().insert!(Ecto.put_meta(%{line | id: nil, to_session: number}, state: :built))

  # a delivered copy of `call` bound to session `number`, with a settled note not shown yet
  defp noted_copy(call, number) do
    copy =
      Hub.repo().insert!(
        Ecto.put_meta(%{call | id: nil, status: "delivered", to_session: number}, state: :built)
      )

    Hub.repo().insert!(%Hub.Event{
      call_id: copy.id,
      kind: "note",
      sender_kind: "session",
      sender_principal: "boss",
      body: "any update?",
      meta: %{"to" => "w"},
      inserted_at: DateTime.add(DateTime.utc_now(), -120, :second)
    })

    copy
  end

  defp capped_events(id), do: Enum.count(kinds(id), &(&1 == "wake_capped"))

  # logged once: seen, then still once after the log tasks ran
  defp once(id) do
    eventually(fn -> capped_events(id) >= 1 end)
    idle()
    assert capped_events(id) == 1
  end

  # the counter's retry timer for `key` is stopped, so only the test fires it
  defp disarm(key) do
    :sys.replace_state(Hub.WakeCap, fn state ->
      Map.update!(state, key, fn %{timer: t} = e ->
        if is_reference(t), do: Process.cancel_timer(t)
        %{e | timer: nil, tag: nil}
      end)
    end)
  end

  defp owner_events,
    do:
      Hub.repo().all(
        from e in Hub.Event, where: e.kind == "wake_cap_reached", select: e.body, order_by: e.id
      )

  defp pushed_id(sock) do
    assert %{"meta" => %{"call_id" => id}} = event = await_event(sock)
    {String.to_integer(to_string(id)), event}
  end

  # a push connection of "w" that counts as session `number`
  defp session(number),
    do: attach("w", push: true, push_kinds: @kinds, session: number, session_from: "hook")

  defp numbers, do: Hub.Presence.numbers("w")

  # one wake by an offer to an open wait
  defp woken(w, from) do
    ref = wait(w)
    c = send_call(from)
    offer(c)
    assert ids(got(w, ref)) == [c.id]
    # answered, so later batches list only what is new
    {:ok, _} = Hub.answer(c.id, "w", "done", dispatch: :none)
    c
  end

  test "the default is 30 a rolling hour, on; 0 turns it off" do
    assert Hub.WakeCap.default() == 30
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.delete(old, :max_wakes_per_hour))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
    assert Hub.WakeCap.limit() == 30
    Application.put_env(:hub, :hub, Keyword.delete(old, :wake_window_ms))
    assert Hub.WakeCap.window_ms() == 3_600_000

    cap(0)
    w = attach("w")
    for _ <- 1..4, do: woken(w, "boss")
    assert :sys.get_state(Hub.WakeCap) == %{}
  end

  test "HUB_MAX_WAKES_PER_HOUR sets it for the hub; a bad or negative value keeps the default" do
    read = fn value ->
      System.put_env("HUB_MAX_WAKES_PER_HOUR", value)

      try do
        Config.Reader.read!("config/runtime.exs", env: :dev)[:hub][:hub][:max_wakes_per_hour]
      after
        System.delete_env("HUB_MAX_WAKES_PER_HOUR")
      end
    end

    assert read.("7") == 7
    assert read.("0") == 0

    for bad <- ["lots", "-1"] do
      assert ExUnit.CaptureIO.capture_io(:stderr, fn -> assert read.(bad) == nil end) =~
               "must be a whole number"
    end
  end

  test "the window rolls: when the oldest wake leaves it, one wake is free, not all" do
    cap(2)
    key = {:name, "w"}
    assert {:ok, _, nil} = Hub.WakeCap.take(key, "w")
    assert {:ok, _, nil} = Hub.WakeCap.take(key, "w")
    assert {:capped, free_in} = Hub.WakeCap.take(key, "w")
    assert free_in in (@window - 5_000)..@window

    age_oldest(key)
    assert {:ok, _, nil} = Hub.WakeCap.take(key, "w")
    # the second wake is still in the window: capped again (a fixed window would be open)
    assert {:capped, _} = Hub.WakeCap.take(key, "w")
    assert wakes(key) == 2
  end

  test "senders that loop are capped together: the item past the cap stays pending, listed by inbox" do
    cap(2)
    w = attach("w")
    woken(w, "boss")
    woken(w, "b2")

    ref = waiting(w)
    held = send_call("b3", "third")
    offer(held)
    # not taken (held in the offer itself): the wait goes on, the request stays pending and
    # unbound
    assert held_ids({:name, "w"}) == MapSet.new([held.id])
    assert %Call{status: "pending", delivered_at: nil, to_session: nil} = call!(held.id)

    # a plain inbox (another connection of the name, inside a turn) lists it, uncounted
    plain = attach("w")
    {text, false} = call_tool(plain, "inbox", %{})
    assert held.id in ids(JSON.decode!(text))
    assert wakes({:name, "w"}) == 2

    # the caller can see what happened, from the call: in the past tense, nothing promised
    eventually(fn -> capped_events(held.id) == 1 end)
    b3 = attach("b3")
    {status, false} = call_tool(b3, "status", %{"call_id" => held.id})
    said = JSON.decode!(status)["wake_cap"]

    assert said =~
             ~r/^held at \d\d:\d\d UTC by w's wake cap \(2 wakes in a rolling hour\); a wake was due to free at about \d\d:\d\d UTC/

    refute said =~ "stays open"

    # once per call, however often it is held again; the owner once for the window
    offer(held)
    {:ok, _} = Hub.note(held.id, %{name: "b3", kind: "session"}, "and one more")
    later = send_call("boss", "fourth")
    offer(later)
    once(later.id)
    assert capped_events(held.id) == 1
    assert [owner] = owner_events()

    assert owner =~
             ~r/^w reached its wake cap \(2 wakes in a rolling hour, counted since the hub started\) at \d\d:\d\d UTC/

    :gen_tcp.close(w)
    _ = ref
  end

  test "a cap timer does not wake again for a request a plain inbox already took" do
    cap(1)
    opts = [session: "claude:one", session_from: "hook"]
    w = attach("w", opts)
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    plain = attach("w", opts)
    await_dispatches()
    key = {:session, "claude:one"}
    assert {:ok, _, _} = Hub.WakeCap.take(key, "w")
    ref = waiting(w)
    held = send_call("boss")
    offer(held)
    assert held_ids(key) == MapSet.new([held.id])
    {text, false} = call_tool(plain, "inbox", %{})
    assert ids(JSON.decode!(text)) == [held.id]
    caught_up(plain)
    assert call!(held.id).status == "delivered"

    age()
    send(conn, {:wake_cap_free, ref})
    assert Map.has_key?(:sys.get_state(conn).waits, ref)
    assert wakes(key) == 0
    assert {:error, :timeout} = recv(w, 0)
  end

  test "a sibling wait that missed the last wake does not hold the delivered request again" do
    cap(1)
    key = {:session, "claude:one"}
    opts = [session: "claude:one", session_from: "hook"]
    slow = attach("w", opts)
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    fast = attach("w", opts)
    await_dispatches()
    ref = waiting(slow)
    other = waiting(fast)
    Hub.WakeCap.held(key, "w", [999_999], :sync)

    # Leave the slow wait's immediate batch read queued until its sibling marks the request.
    :sys.replace_state(conn, &put_in(&1.waits[ref][:cap_timer], :now))
    job = send_call("boss")
    event = Hub.Adapter.Session.request_event(job)
    [{sibling, _}] = Enum.reject(Registry.lookup(Hub.Presence, "w"), &(elem(&1, 0) == conn))
    refute Hub.Presence.offer_to(conn, event)
    refute Hub.Presence.offer_to(sibling, event)
    assert ids(got(fast, other)) == [job.id]
    caught_up(fast)
    assert call!(job.id).status == "delivered"
    assert wakes(key) == 1

    send(conn, {:wake_cap_free, ref})
    caught_up(slow)
    assert held_ids(key) == MapSet.new()
    assert capped_events(job.id) == 0
    age()
    send(conn, {:wake_cap_free, ref})
    assert Map.has_key?(:sys.get_state(conn).waits, ref)
    assert wakes(key) == 0
    assert {:error, :timeout} = recv(slow, 0)
  end

  for mixed? <- [true, false] do
    test "an expired batch returns its wake #{if mixed?, do: "on close with a line left", else: "immediately when empty"}" do
      cap(1)
      key = {:session, "claude:one"}
      w = attach("w", session: "claude:one", session_from: "hook")
      [{conn, _}] = Registry.lookup(Hub.Presence, "w")
      await_dispatches()
      job = send_call("boss")

      if unquote(mixed?) do
        boss = attach("boss")
        {_, false} = call_tool(boss, "say", %{"to" => "w", "text" => "news", "quiet" => true})
      end

      send_line(w, %{
        "type" => "tool",
        "ref" => "batch",
        "name" => "inbox",
        "args" => %{"wait_seconds" => 30},
        "ack" => true
      })

      box = got(w, "batch")
      assert ids(box) == [job.id]
      assert Map.has_key?(box, "lines") == unquote(mixed?)
      assert wakes(key) == 1
      {:batch, %{inbox_token: token}, _} = :sys.get_state(conn).acks["batch"]
      send(conn, {:offer_expired, "batch", token})
      caught_up(w)
      assert wakes(key) == unquote(if mixed?, do: 1, else: 0)
      :gen_tcp.close(w)
      eventually(fn -> Registry.lookup(Hub.Presence, "w") == [] and wakes(key) == 0 end)
      assert call!(job.id).status == "pending"
    end
  end

  test "a wait already open gets the held batch from its own cap timer, with no new offer" do
    cap(1)
    w = attach("w")
    woken(w, "boss")

    ref = wait(w)
    a = send_call("b2", "a")
    b = send_call("b3", "b")
    offer(a)
    offer(b)
    eventually(fn -> held_ids({:name, "w"}) == MapSet.new([a.id, b.id]) end)

    # the connection's timer is armed for when the oldest wake leaves the window
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    eventually(fn -> is_reference(:sys.get_state(conn).waits[ref][:cap_timer]) end)
    %{cap_timer: timer} = :sys.get_state(conn).waits[ref]
    assert Process.read_timer(timer) in (@window - 5_000)..(@window + 1)

    # it fires: nothing else is sent, and both go over as one batch
    age()
    send(conn, {:wake_cap_free, ref})
    box = got(w, ref)
    assert ids(box) == [a.id, b.id]

    assert box["wake_cap"] =~
             ~r/^2 calls were held by this session's wake cap \(1 wakes in a rolling hour\) from \d\d:\d\d to \d\d:\d\d UTC$/

    eventually(fn -> call!(b.id).status == "delivered" end)
    assert wakes({:name, "w"}) == 1
  end

  test "a wait started after the window gets everything held as one batch, counted once" do
    cap(1)
    w = attach("w")
    woken(w, "boss")

    # held at a wait's start (nothing offered: no one was waiting when they came)
    a = send_call("b2", "a")
    b = send_call("b3", "b")
    ref = wait(w)
    eventually(fn -> held_ids({:name, "w"}) == MapSet.new([a.id, b.id]) end)
    :gen_tcp.close(w)
    eventually(fn -> Registry.lookup(Hub.Presence, "w") == [] end)

    age()
    w = attach("w")
    box = got(w, wait(w))
    assert ids(box) == [a.id, b.id]
    assert box["wake_cap"] =~ "2 calls were held"
    assert wakes({:name, "w"}) == 1

    # the notice comes once: the next batch has none
    c = send_call("boss")
    age()
    box = got(w, wait(w))
    assert ids(box) == [a.id, b.id, c.id]
    refute Map.has_key?(box, "wake_cap")
    _ = ref
  end

  test "an answer to the session's own ask is never held, and carries nothing the cap holds" do
    cap(1)
    w = attach("w")
    woken(w, "boss")

    {:ok, mine} =
      Hub.call(%{from: %{name: "w", kind: "session"}, to: "boss", body: "q"}, dispatch: :none)

    # over the cap, an answer offered to the open wait goes out alone, uncounted; the request
    # the cap holds stays held, counted when it comes
    ref = waiting(w)
    held = send_call("b2", "held")
    offer(held)
    assert held_ids({:name, "w"}) == MapSet.new([held.id])
    {:ok, _} = Hub.answer(mine.id, "boss", "yes", dispatch: :inline)
    box = got(w, ref)
    assert ids(box, "answers") == [mine.id]
    assert ids(box) == []
    assert box["wake_cap"] =~ "1 call of other names stays held by this session's wake cap"
    assert wakes({:name, "w"}) == 1
    assert held_ids({:name, "w"}) == MapSet.new([held.id])

    # an answer waiting at a wait's start: the same
    {:ok, mine2} =
      Hub.call(%{from: %{name: "w", kind: "session"}, to: "boss", body: "q2"}, dispatch: :none)

    {:ok, _} = Hub.answer(mine2.id, "boss", "no", dispatch: :none)
    box = got(w, wait(w))
    assert ids(box, "answers") == [mine2.id]
    assert ids(box) == []
    assert held_ids({:name, "w"}) == MapSet.new([held.id])

    # once a wake is free, the held request comes, counted
    age()
    box = got(w, wait(w))
    assert ids(box) == [held.id]
    assert box["wake_cap"] =~ "1 call was held"
    assert wakes({:name, "w"}) == 1
  end

  test "two capped sessions that answer and ask back do not wake each other past the cap" do
    cap(1)
    {:ok, _} = Hub.register(%{name: "v", kind: "session"})
    w = attach("w")
    v = attach("v")
    woken(w, "boss")

    ref = wait(v)

    {:ok, first} =
      Hub.call(%{from: %{name: "boss", kind: "session"}, to: "v", body: "x"}, dispatch: :none)

    offer(first)
    assert ids(got(v, ref)) == [first.id]
    {:ok, _} = Hub.answer(first.id, "v", "done", dispatch: :none)

    # both over the cap; w asked v earlier
    {:ok, q30} =
      Hub.call(%{from: %{name: "w", kind: "session"}, to: "v", body: "q30"}, dispatch: :none)

    {:ok, q29} =
      Hub.call(%{from: %{name: "v", kind: "session"}, to: "w", body: "q29"}, dispatch: :none)

    ref_w = waiting(w)
    ref_v = waiting(v)

    # v's turn: it asks w back, then answers q30; w's wake (the answer, its own) leaves q31 held
    {:ok, q31} =
      Hub.call(%{from: %{name: "v", kind: "session"}, to: "w", body: "q31"}, dispatch: :none)

    offer(q31)
    assert q31.id in held_ids({:name, "w"})
    {:ok, _} = Hub.answer(q30.id, "v", "yes", dispatch: :inline)
    box = got(w, ref_w)
    assert ids(box, "answers") == [q30.id]
    assert ids(box) == []
    assert q31.id in held_ids({:name, "w"})

    # w's turn: it answers q29, v's own: v's wake carries the answer and nothing w could ask
    {:ok, q32} =
      Hub.call(%{from: %{name: "w", kind: "session"}, to: "v", body: "q32"}, dispatch: :none)

    offer(q32)
    assert q32.id in held_ids({:name, "v"})
    {:ok, _} = Hub.answer(q29.id, "w", "yes", dispatch: :inline)
    box = got(v, ref_v)
    assert ids(box, "answers") == [q29.id]
    assert ids(box) == []

    # neither spent a wake; both requests wait for one
    assert wakes({:name, "w"}) == 1
    assert wakes({:name, "v"}) == 1
    assert call!(q31.id).status == "pending"
    assert call!(q32.id).status == "pending"
  end

  test "when a wake frees, a new item does not take it ahead of the held: one batch carries both" do
    cap(1)
    w = attach("w")
    woken(w, "boss")

    ref = wait(w)
    held = send_call("b2", "held")
    offer(held)
    # The offer can beat the wait's socket read. Then the wait holds the pending call
    # when it reads the inbox, so let it do that before freeing the wake.
    eventually(fn -> held_ids({:name, "w"}) == MapSet.new([held.id]) end)

    age()
    new = send_call("b3", "new")
    offer(new)
    box = got(w, ref)
    assert ids(box) == [held.id, new.id]
    assert box["wake_cap"] =~ "1 call was held"
    assert wakes({:name, "w"}) == 1
  end

  test "notes, lines and cancels count; undelivered and not_running do not" do
    for k <- ~w(request cancelled note line held), do: assert(Hub.WakeCap.counted?(k))

    for k <- ~w(answer undelivered not_running progress posted),
        do: refute(Hub.WakeCap.counted?(k))

    cap(1)
    w = attach("w")
    ref = wait(w)
    job = send_call("boss")
    offer(job)
    assert ids(got(w, ref)) == [job.id]

    ref = wait(w)
    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])
    Hub.show_lines([line])
    eventually(fn -> held_ids({:name, "w"}) == MapSet.new([line.id]) end)
    eventually(fn -> "wake_capped" in kinds(line.id) end)
    refute "line_shown" in kinds(line.id)
    :gen_tcp.close(w)
    _ = ref
  end

  test "push: the counter's own timer releases what it held, oldest first, the first with a line" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds)
    a = send_call("boss", "a")
    offer(a)
    assert {id, _} = pushed_id(p)
    assert id == a.id

    # refused over the cap: held (in the offer itself), and pending
    b = send_call("b2", "b")
    c = send_call("b3", "c")
    offer(b)
    offer(c)
    assert held_ids(key) == MapSet.new([b.id, c.id])
    assert call!(b.id).status == "pending"
    assert armed(key) in (@window - 5_000)..(@window + 1)

    # the timer fires once a wake is free: no offer from the test; the drain offers the held
    # requests one by one, oldest first, so b takes the wake and c is held again
    age()
    fire(key)
    assert {id, event} = pushed_id(p)
    assert id == b.id

    assert event["content"] =~
             ~r/^Hub: 2 calls were held by this session's wake cap \(1 wakes in a rolling hour\) since \d\d:\d\d UTC; this is one of them, and `inbox` lists the others still open\.\n\n/

    # the count goes in the meta only to a Codex push (other push clients key on the meta)
    refute Map.has_key?(event["meta"], "wake_cap_held")

    eventually(fn -> held_ids(key) == MapSet.new([c.id]) end)
    assert call!(c.id).status == "pending"
  end

  test "push to a Codex session: the first item after a hold has the count in its meta too" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds, harness: "codex")
    offer(send_call("boss", "a"))
    assert {_, first} = pushed_id(p)
    refute Map.has_key?(first["meta"], "wake_cap_held")

    b = send_call("b2", "b")
    c = send_call("b3", "c")
    offer(b)
    offer(c)
    assert held_ids(key) == MapSet.new([b.id, c.id])

    age()
    fire(key)
    assert {id, event} = pushed_id(p)
    assert id == b.id
    assert event["meta"]["wake_cap_held"] == 2
    assert event["content"] =~ ~r/^Hub: 2 calls were held by this session's wake cap/
  end

  test "a passive wake leaves the held notice for the push, even if the push retries" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds, harness: "codex")
    job = send_call("boss")
    other = send_call("b2")
    item = {"request", job.id, nil}
    assert {:ok, _, _} = Hub.WakeCap.take(key, "w")

    # The status wait takes nothing. Only an actual delivery attempt records a hold.
    assert {:capped, _} = Hub.WakeCap.signal("w", nil, [item])
    assert Hub.WakeCap.capped("w") == []
    refute "wake_capped" in kinds(job.id)
    offer(job)
    offer(other)
    age()
    assert {:ok, _, nil} = Hub.WakeCap.signal("w", nil, [item])
    assert %{held: 2} = Hub.WakeCap.held_now(key)

    # An unsuccessful write restores the notice, never the slot used by status.
    assert {:ok, token, %{held: 2}} = Hub.WakeCap.take(key, "w", item)
    Hub.WakeCap.give_back(key, token)
    assert %{held: 2} = Hub.WakeCap.held_now(key)
    assert {:capped, _} = Hub.WakeCap.take(key, "w", {"request", other.id, nil})

    offer(job)
    assert {id, event} = pushed_id(p)
    assert id == job.id
    assert event["content"] =~ "2 calls were held"
    assert event["meta"]["wake_cap_held"] == 2
    assert wakes(key) == 1
    assert held_ids(key) == MapSet.new([other.id])
    assert :already = Hub.WakeCap.take(key, "w", item)
  end

  test "push: a new item that comes as a wake frees takes it; the held one waits for the next" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds)
    offer(send_call("boss", "a"))
    assert {_, _} = pushed_id(p)
    old = send_call("b2", "old")
    offer(old)
    assert held_ids(key) == MapSet.new([old.id])

    # the wake frees, and a new request comes before the counter's timer fires: nothing
    # makes it wait behind the held one
    disarm(key)
    age()
    new = send_call("b3", "new")
    offer(new)
    assert {id, event} = pushed_id(p)
    assert id == new.id
    # it is not one of the held: no line about them
    refute event["content"] =~ "held by this session's wake cap"
    assert held_ids(key) == MapSet.new([old.id])

    # the timer fires with the window full again: armed for the next free wake, no drain
    fire(key)
    eventually(fn -> is_reference(entry(key).timer) end)
    assert armed(key) in (@window - 5_000)..(@window + 1)
    idle()
    assert call!(old.id).status == "pending"

    # and when that wake frees, the held one goes
    age()
    fire(key)
    assert {id, _} = pushed_id(p)
    assert id == old.id
  end

  test "push: a later note on a counted call is a wake of its own, held over the cap" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds)
    job = send_call("boss", "a")
    offer(job)
    assert {id, _} = pushed_id(p)
    assert id == job.id
    assert call!(job.id).status == "delivered"

    # the note is offered at once (`Hub.show_notes/1`); the window is full: held, not shown
    {:ok, _} = Hub.note(job.id, %{name: "boss", kind: "session"}, "any update?")
    eventually(fn -> held_ids(key) == MapSet.new([job.id]) end)
    refute "note_shown" in kinds(job.id)
    assert wakes(key) == 1
  end

  test "one note to two connections of one session costs one wake, the request before it another" do
    cap(5)
    p1 = session("claude:same")
    p2 = session("claude:same")
    eventually(fn -> length(Registry.lookup(Hub.Presence, "w")) == 2 end)
    [n] = numbers()

    job = send_call("boss")
    offer(job)
    assert {id, _} = pushed_id(p1)
    assert {^id, _} = pushed_id(p2)

    {:ok, _} = Hub.note(job.id, %{name: "boss", kind: "session"}, "more")
    assert %{"meta" => %{"kind" => "note"}} = await_event(p1)
    assert %{"meta" => %{"kind" => "note"}} = await_event(p2)
    assert wakes({:session, n}) == 2
  end

  test "push: the drain re-offers a held line, not only requests" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds)
    offer(send_call("boss", "a"))
    assert {_, _} = pushed_id(p)

    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])
    Hub.show_lines([line])
    eventually(fn -> held_ids(key) == MapSet.new([line.id]) end)
    refute "line_shown" in kinds(line.id)

    age()
    fire(key)
    assert %{"meta" => %{"kind" => "line", "call_id" => id}} = await_event(p)
    assert to_string(id) == to_string(line.id)
    eventually(fn -> "line_shown" in kinds(line.id) end)
  end

  test "the drain skips a kind a sweep is re-offering (never waits), and its retry shows it once" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds)
    offer(send_call("boss", "a"))
    assert {_, _} = pushed_id(p)
    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])
    Hub.show_lines([line])
    eventually(fn -> held_ids(key) == MapSet.new([line.id]) end)

    # a sweep's re-offer of lines runs (this test holds its lock)
    lock = {{Hub, :show_missed, :lines}, self()}
    true = :global.set_lock(lock, [node()])
    on_exit(fn -> :global.del_lock(lock, [node()]) end)
    age()
    fire(key)
    drained(key)
    refute "line_shown" in kinds(line.id)
    assert held_ids(key) == MapSet.new([line.id])

    # the sweep is done; the drain's retry offers it
    :global.del_lock(lock, [node()])
    fire(key)
    assert %{"meta" => %{"kind" => "line"}} = await_event(p)
    drained(key)
    idle()
    assert Enum.count(kinds(line.id), &(&1 == "line_shown")) == 1
  end

  test "the sweep skips a kind a drain is re-offering, and the next sweep shows it once" do
    p = attach("w", push: true, push_kinds: @kinds)
    idle()
    # said, not offered yet (`say/2` alone does not offer it)
    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])

    # a drain's re-offer of lines runs (this test holds its lock)
    lock = {{Hub, :show_missed, :lines}, self()}
    true = :global.set_lock(lock, [node()])
    on_exit(fn -> :global.del_lock(lock, [node()]) end)
    # from another process: the lock is this test process's, and taking it again here would pass
    Task.await(Task.async(fn -> Hub.sweep() end), 15_000)
    refute "line_shown" in kinds(line.id)

    :global.del_lock(lock, [node()])
    Hub.sweep()
    assert {id, %{"meta" => %{"kind" => "line"}}} = pushed_id(p)
    assert id == line.id
    assert Enum.count(kinds(line.id), &(&1 == "line_shown")) == 1
  end

  test "the sweep's pass leaves a capped session's items to its drain: others' do not wait" do
    cap(1)
    {:ok, _} = Hub.register(%{name: "v", kind: "session"})
    p = attach("w", push: true, push_kinds: @kinds)
    offer(send_call("boss", "a"))
    assert {_, _} = pushed_id(p)

    # w is capped, with more lines unshown than one pass takes, all older than v's
    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])
    Hub.show_lines([line])
    eventually(fn -> held_ids({:name, "w"}) == MapSet.new([line.id]) end)

    for _ <- 1..50,
        do: Hub.repo().insert!(Ecto.put_meta(%{line | id: nil}, state: :built))

    v = attach("v", push: true, push_kinds: @kinds)
    {:ok, [for_v]} = Hub.say(%{from: %{name: "b3", kind: "session"}, body: "for v"}, ["v"])

    Hub.sweep()
    assert {id, %{"meta" => %{"kind" => "line"}}} = pushed_id(v)
    assert id == for_v.id
    refute "line_shown" in kinds(line.id)
  end

  test "the sweep's pass leaves a capped session number's lines to its drain, not its name's" do
    cap(1)
    s1 = session("claude:one")
    s2 = session("claude:two")
    eventually(fn -> length(numbers()) == 2 end)
    [n1, n2] = numbers()
    {capped, free} = if n1 =~ "one", do: {n1, n2}, else: {n2, n1}
    free_sock = if free =~ "two", do: s2, else: s1
    assert {:ok, _, _} = Hub.WakeCap.take({:session, capped}, "w")
    assert {:first, _} = Hub.WakeCap.held({:session, capped}, "w", [0], :sync)

    # more lines about the capped session's calls than one pass takes, all older than the
    # free session's
    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])
    line = Hub.repo().update!(Ecto.Changeset.change(line, to_session: capped))
    for _ <- 1..50, do: line_copy(line, capped)
    mine = line_copy(line, free)

    Hub.sweep()
    assert {id, %{"meta" => %{"kind" => "line"}}} = pushed_id(free_sock)
    assert id == mine.id
    refute "line_shown" in kinds(line.id)
  end

  test "the sweep's pass knows a capped session by its number, whatever name it has now" do
    cap(1)
    opts = [push: true, push_kinds: @kinds]
    attach("v", opts ++ [session: "claude:one", session_from: "hook"])
    other = attach("z", opts)
    eventually(fn -> length(Hub.Presence.numbers("v")) == 1 end)
    [number] = Hub.Presence.numbers("v")

    # capped while the session was called "w"
    assert {:ok, _, _} = Hub.WakeCap.take({:session, number}, "w")
    assert {:first, _} = Hub.WakeCap.held({:session, number}, "w", [0], :sync)

    # more lines to its new name than one pass takes, all older than the other session's
    from = %{name: "b2", kind: "session"}
    {:ok, [line]} = Hub.say(%{from: from, body: "fyi"}, ["v"])
    line = Hub.repo().update!(Ecto.Changeset.change(line, to_session: nil))
    for _ <- 1..50, do: line_copy(line, nil)
    mine = Hub.repo().insert!(Ecto.put_meta(%{line | id: nil, to_name: "z"}, state: :built))

    Hub.sweep()
    assert {id, %{"meta" => %{"kind" => "line"}}} = pushed_id(other)
    assert id == mine.id
    refute "line_shown" in kinds(line.id)
  end

  test "lines bound to a session without a push connection do not fill the sweep's pass" do
    s1 = session("claude:one")
    eventually(fn -> length(numbers()) == 1 end)
    [here] = numbers()
    away = String.replace(here, "one", "two")

    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])
    line = Hub.repo().update!(Ecto.Changeset.change(line, to_session: away))
    for _ <- 1..50, do: line_copy(line, away)
    mine = line_copy(line, here)
    by_name = line_copy(line, nil)

    Hub.sweep()
    assert {id, _} = pushed_id(s1)
    assert id == mine.id
    assert {id, _} = pushed_id(s1)
    assert id == by_name.id
    refute "line_shown" in kinds(line.id)

    # they stay for that session, oldest first
    s2 = session("claude:two")
    eventually(fn -> length(numbers()) == 2 end)
    Hub.sweep()
    assert {id, _} = pushed_id(s2)
    assert id == line.id
  end

  test "nor lines bound to an absent session of a name whose unnumbered connection is capped" do
    cap(1)
    attach("w", push: true, push_kinds: @kinds)
    s1 = session("claude:one")
    eventually(fn -> length(numbers()) == 1 end)
    [here] = numbers()
    away = String.replace(here, "one", "two")
    assert {:ok, _, _} = Hub.WakeCap.take({:name, "w"}, "w")
    assert {:first, _} = Hub.WakeCap.held({:name, "w"}, "w", [0], :sync)

    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])
    line = Hub.repo().update!(Ecto.Changeset.change(line, to_session: away))
    for _ <- 1..50, do: line_copy(line, away)
    mine = line_copy(line, here)

    Hub.sweep()
    assert {id, _} = pushed_id(s1)
    assert id == mine.id
  end

  test "nor lines bound to a session that pushes under another name now" do
    {:ok, _} = Hub.register(%{name: "v", kind: "session"})
    s1 = session("claude:one")
    eventually(fn -> length(numbers()) == 1 end)
    [here] = numbers()

    attach("v", push: true, push_kinds: @kinds, session: "claude:two", session_from: "hook")
    eventually(fn -> length(Hub.Presence.numbers("v")) == 1 end)
    [moved] = Hub.Presence.numbers("v")

    {:ok, [line]} = Hub.say(%{from: %{name: "b2", kind: "session"}, body: "fyi"}, ["w"])
    line = Hub.repo().update!(Ecto.Changeset.change(line, to_session: moved))
    for _ <- 1..50, do: line_copy(line, moved)
    mine = line_copy(line, here)

    Hub.sweep()
    assert {id, _} = pushed_id(s1)
    assert id == mine.id
  end

  test "the sweep's pass leaves a capped session number's notes to its drain, not its name's" do
    cap(1)
    s1 = session("claude:one")
    s2 = session("claude:two")
    eventually(fn -> length(numbers()) == 2 end)
    [n1, n2] = numbers()
    {capped, free} = if n1 =~ "one", do: {n1, n2}, else: {n2, n1}
    free_sock = if free =~ "two", do: s2, else: s1
    assert {:ok, _, _} = Hub.WakeCap.take({:session, capped}, "w")
    assert {:first, _} = Hub.WakeCap.held({:session, capped}, "w", [0], :sync)

    # a settled note on each of more calls than one pass takes (`limit: 50`), all bound to
    # the capped session and older than the free session's (copies: they skip the rate limit)
    template = send_call("boss")
    for _ <- 1..50, do: noted_copy(template, capped)
    mine = noted_copy(template, free)

    Hub.sweep()
    assert {id, %{"meta" => %{"kind" => "note"}}} = pushed_id(free_sock)
    assert id == mine.id
  end

  test "push: the drain re-offers a held note once it settled, as the sweep does" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds)
    job = send_call("boss", "a")
    offer(job)
    assert {_, _} = pushed_id(p)
    # a note written over a minute ago, not shown, and held while the window is full
    Hub.repo().insert!(%Hub.Event{
      call_id: job.id,
      kind: "note",
      sender_kind: "session",
      sender_principal: "boss",
      body: "any update?",
      meta: %{"to" => "w"},
      inserted_at: DateTime.add(DateTime.utc_now(), -120, :second)
    })

    assert {:first, _} = Hub.WakeCap.held(key, "w", [job.id], :sync)
    age()
    fire(key)
    assert %{"meta" => %{"kind" => "note", "call_id" => id}} = await_event(p)
    assert id == to_string(job.id)
    eventually(fn -> "note_shown" in kinds(job.id) end)
  end

  test "a drain still running is not joined by a second one; its timer retries" do
    cap(1)
    key = {:name, "w"}
    attach("w", push: true, push_kinds: @kinds)
    assert {:first, _} = Hub.WakeCap.held(key, "w", [1], :sync)
    busy = spawn_link(fn -> Process.sleep(:infinity) end)
    :sys.replace_state(Hub.WakeCap, &Map.update!(&1, key, fn e -> Map.put(e, :drain, busy) end))
    fire(key)
    assert entry(key).drain == busy
    assert is_integer(armed(key))
  end

  test "a failed write gives the wake back: a push, and a wait's reply" do
    cap(1)
    key = {:name, "w"}
    {:ok, dead} = :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [:binary])
    :gen_tcp.close(dead)

    w = attach("w")
    _ref = wait(w)
    eventually(fn -> Hub.Presence.listening("w") == "waiting" end)
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    :sys.replace_state(conn, &%{&1 | sock: dead})
    job = send_call("b2")
    event = Hub.Adapter.Session.request_event(job)
    deadline = System.monotonic_time(:millisecond) + 5_000
    refute GenServer.call(conn, {:offer, event, deadline, nil}, 10_000)
    eventually(fn -> entry(key) != nil and entry(key).wakes == [] end)
    :gen_tcp.close(w)
    eventually(fn -> Registry.lookup(Hub.Presence, "w") == [] end)
    # nothing pending for the push connection to be woken with when it attaches
    {:ok, _} = Hub.cancel(job.id, "b2")

    attach("w", push: true, push_kinds: @kinds)
    [{push, _}] = Registry.lookup(Hub.Presence, "w")
    :sys.replace_state(push, &%{&1 | sock: dead})
    event = Hub.Adapter.Session.request_event(send_call("boss"))
    deadline = System.monotonic_time(:millisecond) + 5_000
    refute GenServer.call(push, {:offer, event, deadline, nil}, 10_000)
    assert wakes(key) == 0
  end

  test "push: calls that closed or went elsewhere leave what is held" do
    cap(1)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds)
    a = send_call("boss", "a")
    offer(a)
    assert {_, _} = pushed_id(p)

    b = send_call("b2", "b")
    c = send_call("b3", "c")
    offer(b)
    offer(c)
    assert held_ids(key) == MapSet.new([b.id, c.id])
    {:ok, _} = Hub.cancel(b.id, "b2")

    age()
    fire(key)
    # b was withdrawn (its cancel is nothing to show: never delivered); c goes
    assert {id, _} = pushed_id(p)
    assert id == c.id
    eventually(fn -> held_ids(key) == MapSet.new() end)
    assert Hub.WakeCap.capped() == []
  end

  test "a wait that times out carries what the cap held, uncounted: the session's own timer" do
    cap(1)
    w = attach("w")
    woken(w, "boss")
    held = send_call("b2")
    ref = tool(w, "inbox", %{"wait_seconds" => 1})
    eventually(fn -> held_ids({:name, "w"}) == MapSet.new([held.id]) end)

    box = got(w, ref)
    assert held.id in ids(box)
    assert box["wake_cap"] =~ "1 call was held"
    assert wakes({:name, "w"}) == 1
    assert held_ids({:name, "w"}) == MapSet.new()
  end

  test "what is held is forgotten after two windows with nothing taken or held for it" do
    cap(1)
    now = System.monotonic_time(:millisecond)

    entry =
      &%{
        name: &1,
        wakes: [],
        held: MapSet.new([1]),
        since: DateTime.utc_now(),
        told_at: nil,
        reached_at: nil,
        seen_at: &2,
        timer: nil,
        tag: nil,
        retry: 0
      }

    # seen a moment over two windows ago, and a moment under
    :sys.replace_state(Hub.WakeCap, fn _ ->
      %{
        {:name, "gone"} => entry.("gone", now - 2 * @window - 1_000),
        {:name, "w"} => entry.("w", now - 2 * @window + 5_000)
      }
    end)

    assert Hub.WakeCap.capped() == []
    assert Map.keys(:sys.get_state(Hub.WakeCap)) == [{:name, "w"}]
  end

  test "a wake not used goes back by its token, with what its take changed; one counted already is not counted" do
    cap(2)
    key = {:session, "claude:g"}
    one = {"request", 1, nil}
    assert {:ok, t1, nil} = Hub.WakeCap.take(key, "w", one)
    assert {:ok, t2, nil} = Hub.WakeCap.take(key, "w", {"request", 2, nil})
    assert :already = Hub.WakeCap.take(key, "w", one)
    # another item of call 1 is not the same item
    assert {:capped, _} = Hub.WakeCap.take(key, "w", {"note", 1, "9"})

    # the write of 2 failed: its wake goes back, and the note takes it
    Hub.WakeCap.give_back(key, t2)
    assert {:ok, _, nil} = Hub.WakeCap.take(key, "w", {"note", 1, "9"})
    assert Enum.map(entry(key).wakes, & &1.item) == [one, {"note", 1, "9"}]

    # a batch's wake goes back by its own token, not another's
    Hub.WakeCap.give_back(key, t1)
    assert {:ok, batch, nil} = Hub.WakeCap.take(key, "w")
    assert {:capped, _} = Hub.WakeCap.take(key, "w")
    Hub.WakeCap.give_back(key, batch)
    Hub.WakeCap.give_back(key, make_ref())
    Hub.WakeCap.give_back(key, nil)
    assert Enum.map(entry(key).wakes, & &1.item) == [{"note", 1, "9"}]
  end

  test "a wake given back puts its item back among the held, and the line about them is owed again" do
    cap(1)
    key = {:name, "w"}
    assert {:ok, _, _} = Hub.WakeCap.take(key, "w")
    assert {:first, _} = Hub.WakeCap.held(key, "w", [7, 8], :sync)
    age()

    assert {:ok, token, %{held: 2, pushed: true}} =
             Hub.WakeCap.take(key, "w", {"request", 7, nil})

    assert held_ids(key) == MapSet.new([8])
    Hub.WakeCap.give_back(key, token)
    eventually(fn -> held_ids(key) == MapSet.new([7, 8]) end)
    assert {:ok, _, %{held: 2}} = Hub.WakeCap.take(key, "w", {"request", 7, nil})
  end

  test "a joined item's wake goes back alone: not held again, and the line about the held not owed again" do
    cap(1)
    key = {:name, "w"}
    assert {:ok, _, _} = Hub.WakeCap.take(key, "w")
    assert {:first, _} = Hub.WakeCap.held(key, "w", [7, 8], :sync)
    age()

    assert {:ok, token, %{held: 2, pushed: true}} =
             Hub.WakeCap.take(key, "w", {"request", 7, nil})

    # taken and told in another item's turn (a joined Codex push): the wake goes back, the
    # rest stays as the take left it
    Hub.WakeCap.give_back_wake(key, token)
    eventually(fn -> wakes(key) == 0 end)
    assert held_ids(key) == MapSet.new([8])

    # the wake is free again, and the next item is not told the held line a second time
    assert {:ok, _, nil} = Hub.WakeCap.take(key, "w", {"request", 8, nil})
    Hub.WakeCap.give_back_wake(key, nil)
    Hub.WakeCap.give_back_wake(key, make_ref())
    assert wakes(key) == 1
  end

  test "a push confirmed as joined (a Codex turn told it with others): its wake back, its held line said once" do
    cap(1)
    key = {:name, "w"}
    # a Codex session's push carries the held count in its meta (`held_meta/3`)
    sock = attach("w", push: true, push_kinds: @kinds, ack: true, harness: "codex")
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    job = send_call("boss")
    other = send_call("boss2")
    assert {:ok, _, _} = Hub.WakeCap.take(key, "w")
    assert {:first, _} = Hub.WakeCap.held(key, "w", [job.id, other.id], :sync)
    age()

    event = Hub.Adapter.Session.request_event(job)
    deadline = System.monotonic_time(:millisecond) + 5_000
    offer = Task.async(fn -> GenServer.call(conn, {:offer, event, deadline, nil}, 6_000) end)

    # the first push after the hold carries what the cap held; the client confirms it as
    # joined to another item's turn
    pushed = await_event(sock)
    assert pushed["meta"]["wake_cap_held"] == 2
    send_line(sock, %{"type" => "ack", "ref" => pushed["ref"], "joined" => true})
    assert %{"how" => "push"} = Task.await(offer, 6_000)

    # its wake is back, alone: the call is not held again, and the line about the held was
    # said, so the other held call is not told it again
    eventually(fn -> wakes(key) == 0 end)
    assert held_ids(key) == MapSet.new([other.id])
    assert {:ok, _, nil} = Hub.WakeCap.take(key, "w", {"request", other.id, nil})
  end

  test "a pushed item late after its wake was counted gives it back" do
    cap(1)
    key = {:name, "w"}
    attach("w", push: true, push_kinds: @kinds)
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    job = send_call("boss")
    event = Hub.Adapter.Session.request_event(job)

    # the counter answers after the offer's deadline, well inside its own timeout (5 s here,
    # so a slow machine still takes this path: past it, the take would count nothing)
    Application.put_env(
      :hub,
      :hub,
      Keyword.put(Application.get_env(:hub, :hub), :wake_cap_timeout_ms, 5_000)
    )

    counter = Process.whereis(Hub.WakeCap)
    :sys.suspend(counter)
    on_exit(fn -> if Process.alive?(counter), do: :sys.resume(counter) end)
    # a second: the connection checks it before it asks the counter, even on a loaded machine
    deadline = System.monotonic_time(:millisecond) + 1_000

    # once the connection's take waits on the counter and the deadline passed
    spawn_link(fn ->
      eventually(fn -> {:message_queue_len, 0} != Process.info(counter, :message_queue_len) end)
      Process.sleep(max(deadline - System.monotonic_time(:millisecond) + 20, 0))
      :sys.resume(counter)
    end)

    refute GenServer.call(conn, {:offer, event, deadline, nil}, 5_000)

    eventually(fn -> entry(key) != nil and entry(key).wakes == [] end)
    assert {:ok, _, _} = Hub.WakeCap.take(key, "w")
  end

  # a wait's confirmation later than its offerer waits: counted as not taken there and offered
  # again, so the wake it took goes back
  test "a confirmation later than the offerer's wait gives its wake back" do
    cap(1)
    key = {:name, "w"}
    sock = attach("w")
    since = DateTime.utc_now() |> DateTime.to_iso8601()
    args = %{"wait_seconds" => 30, "since" => since, "new_only" => true}

    send_line(sock, %{
      "type" => "tool",
      "ref" => "late",
      "name" => "inbox",
      "args" => args,
      "ack" => true
    })

    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    eventually(fn -> map_size(:sys.get_state(conn).waits) == 1 end)

    event = Hub.Adapter.Session.request_event(send_call("boss"))
    deadline = System.monotonic_time(:millisecond) + 1_000
    catch_exit(GenServer.call(conn, {:offer, event, deadline, nil}, 300))
    assert {_text, false} = await_result(sock, "late", 5_000)
    assert wakes(key) == 1

    # the let-go timer (`hold_offer/3`) fires once the offerer stops waiting (the offer's
    # deadline, the send timeout and a second): the entry gone, the wake back
    eventually(fn -> map_size(:sys.get_state(conn).acks) == 0 and wakes(key) == 0 end, 800)

    Process.sleep(
      max(
        deadline + Hub.Conn.send_timeout_ms() + 1_100 - System.monotonic_time(:millisecond),
        0
      )
    )

    # a late ack after it changes nothing: no entry comes back, no wake is taken
    send_line(sock, %{"type" => "ack", "ref" => "late"})
    {_, false} = call_tool(sock, "whoami", %{})
    assert map_size(:sys.get_state(conn).acks) == 0 and wakes(key) == 0
  end

  test "timers: a message not from the entry's timer changes nothing; one that fired is kept; a hold with a wake free never arms sooner than a retry" do
    cap(1)
    key = {:name, "w"}
    assert {:first, _} = Hub.WakeCap.held(key, "w", [1], :sync)

    # a hold with a wake free (none counted): no 1 ms timer
    assert armed(key) >= 1_000

    # a timer that is no longer the entry's (released, replaced) fired late
    %{timer: timer, tag: tag} = entry(key)
    send(Hub.WakeCap, {:free, key, make_ref()})
    assert %{timer: ^timer, tag: ^tag} = entry(key)

    # the entry's timer fires while the counter is busy, and a hold comes before its message
    pid = Process.whereis(Hub.WakeCap)
    :sys.suspend(pid)
    on_exit(fn -> if Process.alive?(pid), do: :sys.resume(pid) end)
    hold = Task.async(fn -> Hub.WakeCap.held(key, "w", [2], :sync) end)
    eventually(fn -> {:message_queue_len, 0} != Process.info(pid, :message_queue_len) end)

    :sys.replace_state(pid, fn state ->
      Map.update!(state, key, fn e ->
        Process.cancel_timer(e.timer)
        %{e | timer: Process.send_after(pid, {:free, key, e.tag}, 0)}
      end)
    end)

    eventually(fn ->
      {:messages, msgs} = Process.info(pid, :messages)
      Enum.any?(msgs, &match?({:free, ^key, _}, &1))
    end)

    :sys.resume(pid)
    Task.await(hold)

    # the hold kept the timer that fired; its message came and found no push connection
    assert %{timer: nil, tag: nil} = entry(key)
    assert held_ids(key) == MapSet.new([1, 2])
  end

  test "a counter call its caller gave up on changes nothing" do
    cap(1)
    key = {:name, "w"}
    gone = System.monotonic_time(:millisecond) - 1

    assert :late =
             GenServer.call(
               Hub.WakeCap,
               {{:take, key, "w", nil}, 1, Hub.WakeCap.window_ms(), gone}
             )

    assert :late =
             GenServer.call(
               Hub.WakeCap,
               {{:hold, key, "w", [1], true}, 1, Hub.WakeCap.window_ms(), gone}
             )

    assert entry(key) == nil
    assert {:ok, _, _} = Hub.WakeCap.take(key, "w")
  end

  test "a timer that fires once the cap is off is spent: the next hold arms anew" do
    cap(1)
    key = {:name, "w"}
    assert {:first, _} = Hub.WakeCap.held(key, "w", [1], :sync)
    %{tag: tag} = entry(key)

    Application.put_env(
      :hub,
      :hub,
      Keyword.put(Application.get_env(:hub, :hub), :max_wakes_per_hour, 0)
    )

    send(Hub.WakeCap, {:free, key, tag})
    assert %{timer: nil, tag: nil} = :sys.get_state(Hub.WakeCap)[key]

    Application.put_env(
      :hub,
      :hub,
      Keyword.put(Application.get_env(:hub, :hub), :max_wakes_per_hour, 1)
    )

    assert {:first, _} = Hub.WakeCap.held(key, "w", [2], :sync)
    assert armed(key) > 0
  end

  test "a hold another session's take ended tells nobody, and a later real hold still tells" do
    cap(1)
    job = send_call("boss")

    assert {_, _, {[id], _, _, _} = told} =
             Hub.WakeCap.held({:session, "a"}, "w", [job.id], :defer)

    assert id == job.id
    # the round ended with another session taking it: `tell/1` is never called
    idle()
    assert capped_events(job.id) == 0

    assert {:first, _} = Hub.WakeCap.held({:session, "b"}, "w", [job.id], :sync)
    assert capped_events(job.id) == 1
    # and a deferred tell after it does not log twice
    Hub.WakeCap.tell([told])
    idle()
    assert capped_events(job.id) == 1
  end

  test "real timers: a short window drains what was held, one per free wake, then stops" do
    # 2 s: the three offers below fit in it on a loaded machine, so b and c are held
    cap(1, 2_000)
    key = {:name, "w"}
    p = attach("w", push: true, push_kinds: @kinds)
    a = send_call("boss", "a")
    b = send_call("b2", "b")
    c = send_call("b3", "c")
    offer(a)
    assert {_, _} = pushed_id(p)
    offer(b)
    offer(c)
    assert held_ids(key) == MapSet.new([b.id, c.id])
    # nothing from the test: the counter's timers carry them, oldest first
    assert {id, _} = pushed_id(p)
    assert id == b.id
    assert {id, _} = pushed_id(p)
    assert id == c.id
    # nothing held and no timer left: the entry stops, and goes once its wakes leave the window
    eventually(
      fn ->
        case entry(key) do
          nil -> true
          e -> e.held == MapSet.new() and e.timer == nil
        end
      end,
      200
    )
  end

  test "a cap per session number; a connection without one counts under its name" do
    cap(1)
    assert Hub.WakeCap.key(%{name: "w", number_key: nil, number: "s1"}) == {:session, "s1"}
    assert Hub.WakeCap.key(%{name: "w"}) == {:name, "w"}
    assert {:ok, _, _} = Hub.WakeCap.take({:session, "s1"}, "w")
    assert {:capped, _} = Hub.WakeCap.take({:session, "s1"}, "w")
    assert {:ok, _, _} = Hub.WakeCap.take({:session, "s2"}, "w")
    assert {:ok, _, _} = Hub.WakeCap.take({:name, "w"}, "w")
  end

  test "two sessions of one name: the capped one does not take a request, the other does" do
    cap(1)
    s1 = session("claude:one")
    s2 = session("claude:two")
    eventually(fn -> length(numbers()) == 2 end)
    [n1, n2] = numbers()
    {capped, free} = if n1 =~ "one", do: {n1, n2}, else: {n2, n1}
    {free_sock, capped_sock} = if free =~ "two", do: {s2, s1}, else: {s1, s2}
    assert {:ok, _, _} = Hub.WakeCap.take({:session, capped}, "w")

    job = send_call("boss")
    offer(job)
    assert {id, _} = pushed_id(free_sock)
    assert id == job.id
    assert held_ids({:session, capped}) == MapSet.new([job.id])
    assert %Call{to_session: ^free} = call!(job.id)
    _ = capped_sock
    assert wakes({:session, free}) == 1
    # the other session took it in the same round: the sender is told of no hold
    idle()
    assert capped_events(job.id) == 0
  end

  test "a held set and a free wake: one unbound request reaches one of two waiting sessions" do
    cap(5)
    a = attach("w", session: "claude:one", session_from: "hook")
    b = attach("w", session: "claude:two", session_from: "hook")
    eventually(fn -> length(numbers()) == 2 end)
    # each session's cap holds a call no longer there (a plain `inbox` took it, or it closed),
    # with a wake free: a wait alone takes what comes as a batch
    for n <- numbers(), do: Hub.WakeCap.held({:session, n}, "w", [999_999], :sync)
    ra = wait(a)
    rb = wait(b)
    eventually(fn -> length(Hub.Presence.reach("w", nil).listeners) == 2 end)

    c = send_call("boss")
    offer(c)

    got =
      for {sock, ref} <- [{a, ra}, {b, rb}],
          {text, false} <- [await_result(sock, ref, 2_000)],
          do: ids(JSON.decode!(text))

    assert got == [[c.id]]
    assert %Call{status: "delivered", to_session: taker} = call!(c.id)
    assert taker in numbers()
  end

  test "a request taken on its own beside a held set says what stays held" do
    cap(5)
    a = attach("w", session: "claude:one", session_from: "hook")
    b = attach("w", session: "claude:two", session_from: "hook")
    eventually(fn -> length(numbers()) == 2 end)
    for n <- numbers(), do: Hub.WakeCap.held({:session, n}, "w", [999_999], :sync)
    ra = wait(a)
    rb = wait(b)
    eventually(fn -> length(Hub.Presence.reach("w", nil).listeners) == 2 end)

    c = send_call("boss")
    offer(c)

    [box] =
      for {sock, ref} <- [{a, ra}, {b, rb}],
          {text, false} <- [await_result(sock, ref, 2_000)],
          do: JSON.decode!(text)

    assert ids(box) == [c.id]

    assert box["wake_cap"] =~
             ~r/\A1 call held by this session's wake cap \(5 wakes in a rolling hour\) since \d\d:\d\d UTC is still held: they come with this session's next wait once a wake is free, and `inbox` lists them now\z/

    # still held, for the next batch
    taker = call!(c.id).to_session
    assert held_ids({:session, taker}) == MapSet.new([999_999])
  end

  test "a second wait of the same session: each goes with its batch, and the held set is let go" do
    cap(5)
    hook = attach("w", session: "claude:one", session_from: "hook")
    mcp = attach("w", session: "claude:one", session_from: "hook")
    eventually(fn -> length(Registry.lookup(Hub.Presence, "w")) == 2 end)
    assert [one] = numbers()
    Hub.WakeCap.held({:session, one}, "w", [999_999], :sync)
    refs = [{hook, wait(hook)}, {mcp, wait(mcp)}]
    eventually(fn -> length(Registry.lookup(Hub.Presence, {:waiting, "w"})) == 2 end)

    c = send_call("boss")
    offer(c)

    # each connection of a session is handed what the session is: both show it, by the batch
    for {sock, ref} <- refs, do: assert(c.id in ids(got(sock, ref)))
    assert held_ids({:session, one}) == MapSet.new()
  end

  test "a waiting listener beside idle connections (an MCP server without push): the batch, as before" do
    cap(5)
    hook = attach("w", session: "claude:one", session_from: "hook")
    # the same session's MCP server, and another session's, neither listening
    _mcp = attach("w", session: "claude:one", session_from: "hook")
    _other = attach("w", session: "claude:two", session_from: "hook")
    eventually(fn -> length(Registry.lookup(Hub.Presence, "w")) == 3 end)
    one = Enum.find(numbers(), &(&1 =~ "one"))
    Hub.WakeCap.held({:session, one}, "w", [999_999], :sync)
    ref = wait(hook)
    eventually(fn -> Hub.Presence.listening("w") == "waiting" end)

    c = send_call("boss")
    offer(c)
    box = got(hook, ref)
    assert ids(box) == [c.id]
    refute Map.has_key?(box, "wake_cap")
    # the batch's path: the cap let go of what it held
    assert held_ids({:session, one}) == MapSet.new()
  end

  test "one of two waiting sessions holds items: one unbound request reaches one of them" do
    cap(5)
    a = attach("w", session: "claude:one", session_from: "hook")
    b = attach("w", session: "claude:two", session_from: "hook")
    eventually(fn -> length(numbers()) == 2 end)
    one = Enum.find(numbers(), &(&1 =~ "one"))
    Hub.WakeCap.held({:session, one}, "w", [999_999], :sync)
    ra = wait(a)
    rb = wait(b)
    eventually(fn -> length(Hub.Presence.reach("w", nil).listeners) == 2 end)

    c = send_call("boss")
    offer(c)

    got =
      for {sock, ref} <- [{a, ra}, {b, rb}],
          {text, false} <- [await_result(sock, ref, 2_000)],
          do: ids(JSON.decode!(text))

    assert got == [[c.id]]
  end

  test "a held set and a free wake: a request to a session alone goes with its batch" do
    cap(5)
    a = attach("w", session: "claude:one", session_from: "hook")
    eventually(fn -> length(numbers()) == 1 end)
    [n] = numbers()
    Hub.WakeCap.held({:session, n}, "w", [999_999], :sync)
    ref = wait(a)
    eventually(fn -> Hub.Presence.listening("w") == "waiting" end)

    c = send_call("boss")
    offer(c)
    assert ids(got(a, ref)) == [c.id]
    eventually(fn -> call!(c.id).status == "delivered" end)
    assert %Call{status: "delivered", to_session: ^n} = call!(c.id)
    # the batch's path: the cap let go of what it held
    assert held_ids({:session, n}) == MapSet.new()
  end

  test "one item to two connections of one session costs one wake" do
    cap(5)
    p1 = session("claude:same")
    p2 = session("claude:same")
    eventually(fn -> length(Registry.lookup(Hub.Presence, "w")) == 2 end)
    [n] = numbers()

    job = send_call("boss")
    offer(job)
    assert {id, _} = pushed_id(p1)
    assert {^id, _} = pushed_id(p2)
    assert wakes({:session, n}) == 1
  end

  test "the sender is told once per call, the owner once per session per window" do
    cap(1)
    s1 = session("claude:one")
    s2 = session("claude:two")
    eventually(fn -> length(numbers()) == 2 end)
    for n <- numbers(), do: assert({:ok, _, _} = Hub.WakeCap.take({:session, n}, "w"))

    # both sessions hold the same unbound request at once
    job = send_call("boss")
    offer(job)
    for n <- numbers(), do: assert(held_ids({:session, n}) == MapSet.new([job.id]))
    _ = s1
    once(job.id)
    eventually(fn -> length(owner_events()) == 2 end)

    # more held in the same window: no new owner event, one sender event per new call
    other = send_call("b2")
    offer(other)
    once(other.id)
    assert length(owner_events()) == 2
    _ = s2
  end

  test "a counter that does not answer holds nothing: the item goes out, the connection lives" do
    cap(1, @window, 500)
    p = attach("w", push: true, push_kinds: @kinds)
    :sys.suspend(Hub.WakeCap)
    on_exit(fn -> if Process.whereis(Hub.WakeCap), do: :sys.resume(Hub.WakeCap) end)

    a = send_call("boss", "a")
    offer(a)
    assert {id, _} = pushed_id(p)
    assert id == a.id
    # a hold asked meanwhile looks again in a while, not at once
    assert {:again, 5_000} = Hub.WakeCap.held({:name, "w"}, "w", [a.id], :sync)
    :sys.resume(Hub.WakeCap)

    # the connection lived through it, and answers
    assert [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    assert Process.alive?(conn)
    {text, false} = call_tool(p, "whoami", %{})
    assert JSON.decode!(text)["name"] == "w"
  end

  test "the undelivered notice cites the cap only while it holds, and always who listens" do
    cap(1)
    w = attach("w")
    woken(w, "boss")
    ref = waiting(w)
    held = send_call("b2")
    offer(held)
    once(held.id)

    Hub.sweep(DateTime.add(DateTime.utc_now(), 400))
    [undelivered] = for e <- Hub.events(held.id), e.kind == "undelivered", do: e.body

    assert undelivered =~
             ~r/^not delivered to w after 300 s; a session of w is over its wake cap now \(what other names send it waits for a wake to free, about \d\d:\d\d UTC\); listening there now: waiting\. The call stays open\.$/

    # no longer capped: a call undelivered now says only who listens
    :gen_tcp.close(w)
    stop_connections()
    age()
    later = send_call("b3")
    Hub.sweep(DateTime.add(DateTime.utc_now(), 400))
    [undelivered] = for e <- Hub.events(later.id), e.kind == "undelivered", do: e.body
    refute undelivered =~ "wake cap"
    assert undelivered =~ "listening there now: none"

    # an expired call keeps what happened to it, in the past tense
    Hub.sweep(DateTime.add(DateTime.utc_now(), 90_000))
    assert call!(held.id).status == "expired"
    b2 = attach("b2")
    {status, false} = call_tool(b2, "status", %{"call_id" => held.id})
    assert JSON.decode!(status)["wake_cap"] =~ ~r/^held at \d\d:\d\d UTC by w's wake cap/
    _ = ref
  end

  test "agents and hub held show the queue to this hub's own, apart from holds; peers never" do
    cap(1)
    w = attach("w")
    woken(w, "boss")
    ref = waiting(w)
    held = send_call("b2")
    offer(held)

    row = Enum.find(Hub.directory(), &(&1.name == "w"))

    assert row.wake_cap =~
             ~r/^1 held; a wake frees at about \d\d:\d\d UTC \(1 wakes in a rolling hour, counted since the hub started\)$/

    refute Map.has_key?(row, :held)

    # what a peer hub is given: no wake cap, as no `waiting`
    peer = Enum.find(Hub.directory(local_only: true), &(&1.name == "w"))
    refute Map.has_key?(peer, :wake_cap)

    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(sock, %{"type" => "held"})

    assert %{"calls" => [], "wake_capped" => [%{"name" => "w", "held" => 1, "session" => nil}]} =
             recv(sock)

    # the person's `hub held`: nothing held, and the queue in its own block
    {out, 0} =
      System.cmd(
        "elixir",
        [
          Hub.Test.Helpers.client(),
          "--socket",
          Hub.Socket.socket_path(),
          "held"
        ],
        stderr_to_stdout: true
      )

    assert out =~ "nothing is held for a person on this hub now\n\nQueued by a session's wake cap"
    assert out =~ ~r/\n  w: 1 item\(s\); a wake frees at about /
    :gen_tcp.close(sock)

    :gen_tcp.close(w)
    _ = {ref, held}
  end
end
