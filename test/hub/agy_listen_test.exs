defmodule Hub.AgyListenTest do
  # `listen`: an Antigravity conversation's tool call that the hub holds until it would wake
  # that conversation (`Hub.agy_wake/1`: once per arrival, the wake cap, its own answers
  # uncounted), then one result that says to read `inbox`. Never an empty return on a timer.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @kinds ~w(request answer cancelled note undelivered line held not_running)
  @a "0f3c1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"
  @process %{"pid" => 4_000_500, "started" => "Mon Jan  1 00:00:00 2001"}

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

  defp config(opts) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, opts))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  # The wake window of `name`'s cap ends now: its wakes are moved back one window, and the
  # cap's own timer for the entry fires at once (the message `Hub.WakeCap` sends itself when a
  # wake may be free). The window itself stays long: with a window of a few ms, a prune drops
  # the entry and what it holds (not seen for two windows) before the listen's note is built.
  defp end_window(name) do
    window = Hub.WakeCap.window_ms()

    :sys.replace_state(Hub.WakeCap, fn state ->
      Map.new(state, fn
        {key, %{name: ^name} = e} ->
          {key, %{e | wakes: Enum.map(e.wakes, &%{&1 | at: &1.at - window})}}

        other ->
          other
      end)
    end)

    {key, %{tag: tag}} =
      Enum.find(:sys.get_state(Hub.WakeCap), fn {_key, e} -> is_map(e) and e[:name] == name end)

    send(Hub.WakeCap, {:free, key, tag})
  end

  defp conversation(id \\ @a) do
    attach("work-antigravity",
      harness: "antigravity",
      push_kinds: @kinds,
      session: n(id),
      session_from: "call",
      session_agent: Map.put(@process, "thread", id),
      listen: true
    )
  end

  @b "1a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d"
  @c "2b3c4d5e-6f7a-4b2c-9d3e-4f5a6b7c8d9e"

  defp to_session(id), do: Hub.Repo.get!(Hub.Call, id).to_session

  test "OpenCode wakes once for the asking chat's answer even at the cap; quiet lines and children never wake" do
    config(max_wakes_per_hour: 1, wake_window_ms: 60_000)
    name = "work-opencode"
    a = "opencode:ses_A"
    b = "opencode:ses_B"
    boss = attach("manager")
    chat = attach(name, harness: "opencode", session: a, session_from: "plugin", role: "listener")

    child =
      attach(name,
        harness: "opencode",
        session: "opencode:ses_child",
        session_root: a,
        session_from: "plugin"
      )

    assert {_, true} = call_tool(child, "listen", %{})
    {_, false} = call_tool(boss, "say", %{"to" => name, "text" => "quiet", "quiet" => true})
    tool(chat, "listen", %{})
    nothing_yet(chat)
    {_, false} = call_tool(boss, "ask", %{"to" => name, "request" => "first"})
    assert %{"ready" => true} = recv(chat)
    {inbox, false} = call_tool(child, "inbox", %{})
    refute inbox =~ "first"
    tool(chat, "listen", %{"confirm" => true})
    assert %{"woke" => true} = recv(chat)

    assert [%{to_session: ^a, status: "pending"}] =
             Enum.filter(Hub.repo().all(Hub.Call), &(&1.status == "pending"))

    sibling =
      attach(name, harness: "opencode", session: b, session_from: "plugin", role: "listener")

    tool(sibling, "listen", %{})
    {_, false} = call_tool(boss, "ask", %{"to" => name, "session" => a, "request" => "second"})
    tool(chat, "listen", %{"confirm" => true})
    assert eventually(fn -> Hub.WakeCap.capped(name) != [] end)
    nothing_yet(chat)
    {_, false} = call_tool(chat, "ask", %{"to" => "manager", "request" => "ping"})
    [%{id: id}] = Enum.filter(Hub.repo().all(Hub.Call), &(&1.from_session == a))
    {_, false} = call_tool(boss, "answer", %{"call_id" => id, "text" => "pong"})
    assert %{"ready" => true} = recv(chat)
    tool(chat, "listen", %{"confirm" => true})
    assert %{"woke" => true} = recv(chat)
    nothing_yet(sibling)
    assert {:answer, id} in Hub.Numbers.woke(a)
    :ets.delete(Hub.Numbers, {:woke, a})
    assert {:answer, id} in Hub.Numbers.woke(a)
    tool(chat, "listen", %{"confirm" => true})
    nothing_yet(chat)
    end_window(name)
    # A held wait has its own timer in the connection, separate from the push timer.
    [{pid, {_, ref}}] = Hub.Presence.listens(a)
    send(pid, {:wake_cap_free, ref})
    assert %{"ready" => true} = recv(chat)
    tool(chat, "listen", %{"confirm" => true})
    assert %{"woke" => true} = recv(chat)
  end

  defp send_call(body, dispatch \\ :inline) do
    {:ok, c} =
      Hub.call(%{from: %{name: "boss", kind: "session"}, to: "work-antigravity", body: body},
        dispatch: dispatch
      )

    c
  end

  # the hook's question
  defp mail do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(sock, %{"type" => "mail", "session" => n(@a)})
    reply = recv(sock)
    :gen_tcp.close(sock)
    reply
  end

  defp nothing_yet(sock), do: assert({:error, :timeout} = recv(sock, 300))

  # the conversations whose listen returned, waiting until one did (as long as a loaded hub
  # may take); then nothing more for the others
  defp woken(convs, tries \\ 200) do
    case for({id, sock} <- convs, %{"type" => "tool_result"} <- [recv(sock, 25)], do: id) do
      [] when tries > 0 ->
        woken(convs, tries - 1)

      woken ->
        for {id, sock} <- convs, id not in woken, do: nothing_yet(sock)
        woken
    end
  end

  # each conversation's `listen` is held by the hub
  defp all_listening(convs),
    do:
      eventually(fn -> Enum.all?(convs, fn {id, _} -> Hub.Presence.listening_for?(n(id)) end) end)

  test "held while nothing is new; one result at a new request, which stays in inbox; listening meanwhile" do
    conv = conversation()
    assert %{"listening" => false} = mail()

    ref = tool(conv, "listen", %{})
    nothing_yet(conv)
    assert eventually(fn -> mail()["listening"] == true end)

    assert [%{number: "antigravity:" <> _, listening: "waiting"}] =
             Hub.Presence.sessions("work-antigravity").sessions

    call = send_call("one")

    assert %{"type" => "tool_result", "ref" => ^ref, "is_error" => false, "woke" => true} =
             reply = recv(conv)

    assert reply["text"] =~ "call `inbox` to read it"
    # not taken: `inbox` shows it
    {text, false} = call_tool(conv, "inbox", %{})
    assert text =~ "\"call_id\":#{call.id}"
    assert mail()["listening"] == false
  end

  test "once per arrival, shared with the hook's wake: what woke the conversation does not wake it again" do
    conv = conversation()
    _one = send_call("one")

    # the hook woke it for the first already
    assert %{wake: true} = Hub.agy_wake(n(@a))
    _ref = tool(conv, "listen", %{})
    nothing_yet(conv)

    # a second arrival wakes the listen, and the hook then finds nothing new
    _two = send_call("two")
    assert %{"type" => "tool_result", "woke" => true} = recv(conv)
    assert %{wake: false, why: :same} = Hub.agy_wake(n(@a))
  end

  # A window the test ends itself (`end_window/1`), not one that ends by the clock: at a high
  # load a short window was over before the cap was looked at.
  test "over the cap the listen waits on, and returns when a wake frees" do
    config(max_wakes_per_hour: 1, wake_window_ms: 60_000)
    conv = conversation()

    _one = send_call("one")
    _ref = tool(conv, "listen", %{})
    assert %{"type" => "tool_result", "woke" => true} = recv(conv)

    _ref = tool(conv, "listen", %{})
    _two = send_call("two")
    assert eventually(fn -> Hub.WakeCap.capped("work-antigravity") != [] end)
    nothing_yet(conv)

    end_window("work-antigravity")
    assert %{"type" => "tool_result", "woke" => true} = reply = recv(conv, 3_000)
    assert reply["text"] =~ "held by this session's wake cap"
  end

  test "a newer listen of the conversation ends the older one as a failure; unwait ends it with nothing" do
    conv = conversation()
    old = tool(conv, "listen", %{})
    assert eventually(fn -> mail()["listening"] end)
    new = tool(conv, "listen", %{})

    assert %{"type" => "tool_result", "ref" => ^old, "is_error" => true} = reply = recv(conv)
    assert reply["text"] =~ "replaced"
    assert reply["text"] =~ "Do not call `listen` again."
    nothing_yet(conv)
    assert mail()["listening"] == true

    send_line(conv, %{"type" => "unwait", "ref" => new})
    assert eventually(fn -> mail()["listening"] == false end)
    _one = send_call("one")
    nothing_yet(conv)
  end

  test "no ack: a result written is a wake given; an unwait after it gives nothing back, and the hook still reminds" do
    conv = conversation()
    ref = tool(conv, "listen", %{})
    assert eventually(fn -> mail()["listening"] end)
    _one = send_call("one")
    assert %{"type" => "tool_result", "ref" => ^ref, "woke" => true} = recv(conv)
    before = mail()

    # the client had cancelled as the result went out: its unwait comes after
    send_line(conv, %{"type" => "unwait", "ref" => ref})
    _again = tool(conv, "listen", %{})
    assert eventually(fn -> mail()["listening"] end)

    # chosen: lost rather than double. Not woken again for the same mail ...
    nothing_yet(conv)
    assert %{wake: false, why: :same} = Hub.agy_wake(n(@a))
    # ... while the hook's question still has it unread, under the mark it had: the next
    # turn's hook reminds of it
    assert %{"new" => true, "mark" => mark} = mail()
    assert mark == before["mark"]
  end

  test "what no offer brings is found by the listen's own look" do
    # only the interval differs from the 30 s default (`listen_poll_ms`, read when the listen
    # starts): the same timer, `{:listen_tick, ref}` handler and `listen_check` at any interval
    config(listen_poll_ms: 100)
    conv = conversation()
    _ref = tool(conv, "listen", %{})
    nothing_yet(conv)

    # stored, offered to nobody
    _one = send_call("one", :none)
    assert %{"type" => "tool_result", "woke" => true} = recv(conv, 2_000)
  end

  test "after a hub restart a listen does not return for mail the conversation was told of" do
    conv = conversation()
    _one = send_call("one")
    _ref = tool(conv, "listen", %{})
    assert %{"type" => "tool_result", "woke" => true} = recv(conv)

    # a restart: what the hub kept in memory is gone, the database stays
    :ets.delete_all_objects(Hub.Numbers)
    _ref = tool(conv, "listen", %{})
    nothing_yet(conv)

    # what comes after it still wakes the conversation
    _two = send_call("two")
    assert %{"type" => "tool_result", "woke" => true} = recv(conv)
  end

  test "a wake given back after a restart reads back what was before it" do
    conv = conversation()
    one = send_call("one")
    assert %{wake: true} = Hub.agy_wake(n(@a))
    :ets.delete_all_objects(Hub.Numbers)
    _two = send_call("two")
    assert %{wake: true, undo: undo} = Hub.agy_wake(n(@a))
    Hub.agy_wake_unused(n(@a), undo)

    # back to the record from before the restart, kept: only the first is marked, the second
    # is new again
    :ets.delete_all_objects(Hub.Numbers)
    assert [{:request, id}] = Hub.Numbers.woke(n(@a))
    assert id == one.id
    assert %{wake: true} = Hub.agy_wake(n(@a))
    assert %{wake: false, why: :same} = Hub.agy_wake(n(@a))
    :gen_tcp.close(conv)
  end

  test "two connections of one conversation (two agy, or a re-sent listen) both stay held; one arrival wakes one" do
    one = conversation()
    two = conversation()
    _r1 = tool(one, "listen", %{})
    _r2 = tool(two, "listen", %{})
    nothing_yet(one)
    nothing_yet(two)

    _c = send_call("one")
    assert [woken] = woken([{:one, one}, {:two, two}])

    # the other waits on, and the next arrival wakes it
    other = if woken == :one, do: two, else: one
    nothing_yet(other)
    assert %{"listening" => true} = mail()
    _d = send_call("two")
    assert %{"type" => "tool_result", "woke" => true} = recv(other)
  end

  describe "one conversation per item: what came to the name unbound" do
    test "three listening conversations, one request: one wakes, and the request is bound to it" do
      convs = for id <- [@a, @b, @c], do: {id, conversation(id)}
      for {_id, sock} <- convs, do: tool(sock, "listen", %{})
      all_listening(convs)

      c = send_call("one")
      assert [woken] = woken(convs)
      assert to_session(c.id) == n(woken)

      # the conversation woken reads it in its inbox; the others have nothing for it
      for {id, _sock} <- convs, id != woken do
        assert %{wake: false, why: :nothing} = Hub.agy_wake(n(id))
        refute Enum.any?(Hub.inbox("work-antigravity", n(id)).requests, &(&1.id == c.id))
      end

      assert Enum.any?(Hub.inbox("work-antigravity", n(woken)).requests, &(&1.id == c.id))
    end

    test "a line the same; a reader with no number still sees it" do
      # a line is offered to push connections only: a held listen finds it at its own look
      config(listen_poll_ms: 100)
      convs = for id <- [@a, @b, @c], do: {id, conversation(id)}
      for {_id, sock} <- convs, do: tool(sock, "listen", %{})
      all_listening(convs)

      {:ok, [line]} =
        Hub.say(%{from: %{name: "boss", kind: "session"}, body: "fyi"}, ["work-antigravity"])

      assert [woken] = woken(convs)
      assert to_session(line.id) == n(woken)

      for {id, _sock} <- convs,
          id != woken,
          do: assert(Hub.inbox("work-antigravity", n(id)).lines == [])

      assert [%{id: id}] = Hub.inbox("work-antigravity", n(woken)).lines
      assert id == line.id
      assert [%{id: ^id}] = Hub.inbox("work-antigravity").lines
    end

    test "over its cap a conversation gives its claim back, and another's listen wakes for it at once" do
      config(max_wakes_per_hour: 1, wake_window_ms: 60_000)
      _a = conversation(@a)
      b = conversation(@b)

      one = send_call("one", :none)
      assert %{wake: true, claimed: [id]} = Hub.agy_wake(n(@a))
      assert id == one.id

      # @b listens: the first is @a's; nothing for @b
      _ref = tool(b, "listen", %{})
      nothing_yet(b)

      # @a is over its cap now: it claims the second, is not woken, and gives it back
      two = send_call("two", :none)
      assert %{wake: false, why: {:capped, _}} = Hub.agy_wake(n(@a))
      assert %{"type" => "tool_result", "woke" => true} = recv(b, 1_000)
      assert to_session(two.id) == n(@b)
    end

    test "the hook's question claims nothing: the request stays unbound" do
      _conv = conversation()
      c = send_call("one")
      assert %{"new" => true} = mail()
      assert to_session(c.id) == nil
    end

    test "after restart only a retained pending wake claim gets an end notice" do
      a = conversation()
      one = send_call("one", :none)
      assert %{wake: true, undo: undo, claimed: [id]} = Hub.agy_wake(n(@a))
      assert id == one.id
      Hub.agy_wake_unused(n(@a), undo, [id])
      assert to_session(id) == nil
      :gen_tcp.close(a)
      assert eventually(fn -> not Hub.Presence.serving?(n(@a)) end)
      :ets.delete_all_objects(Hub.Numbers)
      Hub.recover_sessions(DateTime.utc_now(), 0)
      assert Hub.inbox("boss").not_running == []

      b = conversation(@b)
      assert %{wake: true, claimed: [^id]} = Hub.agy_wake(n(@b))
      :gen_tcp.close(b)
      assert eventually(fn -> not Hub.Presence.serving?(n(@b)) end)
      :ets.delete_all_objects(Hub.Numbers)
      Hub.recover_sessions(DateTime.utc_now(), 0)
      assert [%{id: ^id, status: "pending", restart_notice: true}] = Hub.inbox("boss").not_running
      assert Hub.unseen_notices(["boss"]) == %{"boss" => 1}

      # A hook report is evidence of a return even before a new listener attaches.
      Hub.Numbers.seen(n(@b), Hub.AgentProc.key(@process))
      assert Hub.inbox("boss").not_running == []
      assert Hub.unseen_notices(["boss"]) == %{}
      assert to_session(id) == n(@b)
    end

    test "a wake given back unbinds what it claimed, and another conversation's listen then wakes for it" do
      config(listen_poll_ms: 100)
      _a = conversation(@a)
      b = conversation(@b)
      c = send_call("one", :none)

      # @a's listen claims it (as if its result could not be written, its wake is given back)
      assert %{wake: true, undo: undo, claimed: [id]} = Hub.agy_wake(n(@a))
      assert id == c.id and to_session(c.id) == n(@a)

      _ref = tool(b, "listen", %{})
      nothing_yet(b)

      Hub.agy_wake_unused(n(@a), undo, [id])
      assert to_session(c.id) == nil
      assert %{"type" => "tool_result", "woke" => true} = recv(b)
      assert to_session(c.id) == n(@b)
    end
  end

  test "a connection without an Antigravity conversation number is refused" do
    plain = attach("plain")
    assert {text, true} = call_tool(plain, "listen", %{})
    assert text =~ "listen is for an Antigravity conversation"
  end
end
