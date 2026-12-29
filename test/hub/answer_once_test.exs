defmodule Hub.AnswerOnceTest do
  # One connection waits on its own call (`ask`, `await`) and reads its `inbox` beside it: the
  # answer goes to the wait and is not listed by that connection's inbox too, whatever order its
  # lines and the hub's offer reach it in. The order is forced: the connection is suspended
  # while they queue in its mailbox. A wait that ends without the answer leaves it to the inbox.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Call

  setup ctx do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    a = attach("asker", ctx[:caller] || [])
    b = attach("worker")

    line(a, "ask", "ask", %{"to" => "worker", "request" => "q", "wait_seconds" => 60})
    assert %{"type" => "accepted", "ref" => "ask", "call_id" => id} = recv(a)
    await_dispatches()
    [{conn, _}] = Registry.lookup(Hub.Presence, "asker")
    %{a: a, b: b, conn: conn, id: id}
  end

  defp line(sock, ref, name, args, extra \\ %{}) do
    msg = %{"type" => "tool", "ref" => ref, "name" => name, "args" => args, "ack" => true}
    send_line(sock, Map.merge(msg, extra))
  end

  defp ack(sock, ref), do: send_line(sock, %{"type" => "ack", "ref" => ref})

  # `fun` runs while the connection takes nothing: what comes to it queues in that order
  defp suspended(conn, fun) do
    :sys.suspend(conn)

    try do
      fun.()
    after
      :sys.resume(conn)
    end
  end

  defp queued(conn, match) do
    eventually(fn ->
      {:messages, messages} = Process.info(conn, :messages)
      Enum.any?(messages, match)
    end)
  end

  defp line_queued(conn), do: queued(conn, &match?({:tcp, _, _}, &1))

  defp answer_queued(b, conn, id) do
    assert {_, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "forty-two"})

    queued(
      conn,
      &match?({:"$gen_call", _, {:offer, %{"meta" => %{"kind" => "answer"}}, _, :waiting}}, &1)
    )
  end

  # every result up to the one of `last`, each confirmed as its client does: the refs of those
  # that show the answer
  defp shown_in(sock, last, seen \\ []) do
    case recv(sock) do
      %{"type" => "tool_result", "ref" => ref, "text" => text} ->
        ack(sock, ref)
        seen = if text =~ "forty-two", do: seen ++ [ref], else: seen
        if ref == last, do: seen, else: shown_in(sock, last, seen)

      # an `ask` to several shows each answer in a line of its own before its result
      %{"type" => "answer", "ref" => ref, "text" => text} ->
        seen = if text =~ "forty-two", do: seen ++ [ref], else: seen
        shown_in(sock, last, seen)

      %{"type" => _} ->
        shown_in(sock, last, seen)
    end
  end

  # what shows it from here on, up to a call sent now
  defp shown_now(sock) do
    ref = tool(sock, "whoami", %{})
    shown_in(sock, ref)
  end

  defp marks(id) do
    await_dispatches()
    for e <- Hub.events(id), e.kind == "answer_delivered", do: e.meta["how"]
  end

  defp offers(id) do
    await_dispatches()
    for e <- Hub.events(id), e.kind == "offered", e.meta["item"] == "answer", do: e.meta["offer"]
  end

  defp marked?(id), do: not is_nil(Hub.repo().get!(Call, id).answer_delivered_at)

  # closed with nobody told, the next try far off: as after an offer that was missed, or for a
  # client that comes back after a restart
  defp closed_unoffered(id) do
    now = DateTime.utc_now()

    Hub.repo().get!(Call, id)
    |> Ecto.Changeset.change(
      status: "answered",
      answer: "forty-two",
      answered_at: now,
      next_attempt_at: DateTime.add(now, 600, :second)
    )
    |> Hub.repo().update!()
  end

  test "both waits installed before the answer: only the ask gives it", c do
    line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
    caught_up(c.a)
    assert {_, false} = call_tool(c.b, "answer", %{"call_id" => c.id, "text" => "forty-two"})
    assert shown_in(c.a, "ask") ++ shown_now(c.a) == ["ask"]
    assert marks(c.id) == ["waiting"]
    assert [_] = offers(c.id)
  end

  for {what, args, extra} <- [
        {"an inbox that waits", %{"wait_seconds" => 60}, %{}},
        {"the front session's inbox", %{"wait_seconds" => 60}, %{"front" => true}},
        {"an inbox that does not wait", %{}, %{}}
      ] do
    test "#{what}, read between the answer and its offer: only the ask gives it", c do
      suspended(c.conn, fn ->
        line(c.a, "inbox", "inbox", unquote(Macro.escape(args)), unquote(Macro.escape(extra)))
        line_queued(c.conn)
        answer_queued(c.b, c.conn, c.id)
      end)

      assert shown_in(c.a, "ask") ++ shown_now(c.a) == ["ask"]
      assert marks(c.id) == ["waiting"]
      assert [_] = offers(c.id)
    end
  end

  test "an inbox wait's own timer, between the answer and its offer: only the ask gives it", c do
    line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
    caught_up(c.a)

    suspended(c.conn, fn ->
      send(c.conn, {:wait_expired, "inbox"})
      answer_queued(c.b, c.conn, c.id)
    end)

    assert shown_in(c.a, "ask") ++ shown_now(c.a) == ["ask"]
    assert marks(c.id) == ["waiting"]
  end

  test "an ask to several: an answer read between it and its offer goes to the ask only", c do
    send_line(c.a, %{"type" => "unwait", "ref" => "ask"})
    other = attach("other")
    args = %{"to" => ["worker", "other"], "request" => "both", "wait_seconds" => 60}
    line(c.a, "several", "ask", args, %{"hold" => true})
    assert %{"type" => "accepted", "ref" => "several", "call_ids" => ids} = recv(c.a)
    await_dispatches()
    [id] = for i <- ids, Hub.repo().get!(Call, i).to_name == "worker", do: i
    [other_id] = ids -- [id]

    suspended(c.conn, fn ->
      line(c.a, "inbox", "inbox", %{})
      line_queued(c.conn)
      answer_queued(c.b, c.conn, id)
    end)

    assert shown_in(c.a, "inbox") == []
    assert {_, false} = call_tool(other, "answer", %{"call_id" => other_id, "text" => "too"})
    assert shown_in(c.a, "several") ++ shown_now(c.a) == ["several"]
    eventually(fn -> marked?(id) and marked?(other_id) end)
    assert marks(id) == ["waiting"]
  end

  describe "the ask ends without the answer its inbox passed over" do
    test "given up (`unwait`): the waiting inbox gets it", c do
      suspended(c.conn, fn ->
        line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
        line_queued(c.conn)
        answer_queued(c.b, c.conn, c.id)
      end)

      # the ask has it, unconfirmed, and is then given up
      assert %{"ref" => "ask", "text" => text} = recv(c.a)
      assert text =~ "forty-two"
      refute marked?(c.id)
      send_line(c.a, %{"type" => "unwait", "ref" => "ask"})
      assert shown_in(c.a, "inbox") == ["inbox"]
      eventually(fn -> marked?(c.id) end)
    end

    test "its time runs out first: the waiting inbox gets it", c do
      suspended(c.conn, fn ->
        line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
        line_queued(c.conn)
        send(c.conn, {:wait_expired, "ask"})
        answer_queued(c.b, c.conn, c.id)
      end)

      assert shown_in(c.a, "inbox") == ["inbox"]
      eventually(fn -> marked?(c.id) end)
      assert [_] = offers(c.id)
    end

    test "its time runs out first, with no wait beside it: the next inbox lists it", c do
      suspended(c.conn, fn ->
        line(c.a, "inbox", "inbox", %{})
        line_queued(c.conn)
        send(c.conn, {:wait_expired, "ask"})
        answer_queued(c.b, c.conn, c.id)
      end)

      assert shown_in(c.a, "ask") == []
      await_dispatches()
      refute marked?(c.id)
      line(c.a, "next", "inbox", %{})
      assert shown_in(c.a, "next") == ["next"]
      eventually(fn -> marked?(c.id) end)
    end

    test "its connection ends: the session's next connection lists it", c do
      suspended(c.conn, fn ->
        line(c.a, "inbox", "inbox", %{})
        line_queued(c.conn)
        answer_queued(c.b, c.conn, c.id)
      end)

      assert %{"ref" => "inbox", "text" => text} = recv(c.a)
      refute text =~ "forty-two"
      assert %{"ref" => "ask"} = recv(c.a)
      :gen_tcp.close(c.a)
      eventually(fn -> not Hub.Presence.online?("asker") end)
      await_dispatches()
      refute marked?(c.id)
      assert {text, false} = call_tool(attach("asker"), "inbox", %{})
      assert text =~ "forty-two"
    end
  end

  # not held back until the next try: an inbox that passes it over has it offered now
  test "an answer whose offer was missed: read past by the inbox, the ask gets it at once", c do
    closed_unoffered(c.id)
    line(c.a, "inbox", "inbox", %{})
    assert shown_in(c.a, "ask") ++ shown_now(c.a) == ["ask"]
    assert marks(c.id) == ["waiting"]
  end

  describe "the ask has the answer, and the hub has not marked it yet" do
    setup c do
      assert {_, false} = call_tool(c.b, "answer", %{"call_id" => c.id, "text" => "forty-two"})
      assert %{"ref" => "ask", "text" => text} = recv(c.a)
      assert text =~ "forty-two"
      refute marked?(c.id)
      :ok
    end

    test "not confirmed: the inbox does not list it; given up then, it does", c do
      line(c.a, "one", "inbox", %{})
      assert shown_in(c.a, "one") == []
      send_line(c.a, %{"type" => "unwait", "ref" => "ask"})
      line(c.a, "two", "inbox", %{})
      assert shown_in(c.a, "two") == ["two"]
      eventually(fn -> marked?(c.id) end)
    end

    test "`status` does not send the session to its inbox for it", c do
      {text, false} = call_tool(c.a, "status", %{})
      refute text =~ "answers_waiting"
    end

    test "never confirmed: its offer runs out, and the inbox lists it", c do
      %{acks: %{"ask" => {:offer, from, _, _, _, _}}} = :sys.get_state(c.conn)
      send(c.conn, {:offer_expired, "ask", from})
      line(c.a, "one", "inbox", %{})
      assert shown_in(c.a, "one") == ["one"]
      eventually(fn -> marked?(c.id) end)
    end

    test "confirmed, its mark still to be written: the inbox does not list it", c do
      # the dispatcher that offered it, stopped before it writes the mark
      %{acks: %{"ask" => {:offer, {dispatcher, _}, _, _, _, _}}} = :sys.get_state(c.conn)
      true = :erlang.suspend_process(dispatcher)

      try do
        ack(c.a, "ask")
        line(c.a, "one", "inbox", %{})
        assert shown_in(c.a, "one") == []
        refute marked?(c.id)
      after
        :erlang.resume_process(dispatcher)
      end

      assert marks(c.id) == ["waiting"]
    end
  end

  test "an ask to several that holds nothing: its mark still to be written, the inbox does not list it",
       c do
    send_line(c.a, %{"type" => "unwait", "ref" => "ask"})
    attach("other")
    args = %{"to" => ["worker", "other"], "request" => "both", "wait_seconds" => 60}
    line(c.a, "several", "ask", args)
    assert %{"type" => "accepted", "ref" => "several", "call_ids" => ids} = recv(c.a)
    await_dispatches()
    [id] = for i <- ids, Hub.repo().get!(Call, i).to_name == "worker", do: i

    dispatcher =
      suspended(c.conn, fn ->
        answer_queued(c.b, c.conn, id)
        {:messages, messages} = Process.info(c.conn, :messages)
        [pid] = for {:"$gen_call", {pid, _}, {:offer, _, _, :waiting}} <- messages, do: pid
        true = :erlang.suspend_process(pid)
        pid
      end)

    try do
      line(c.a, "inbox", "inbox", %{})
      assert shown_in(c.a, "inbox") == ["several"]
      refute marked?(id)
    after
      :erlang.resume_process(dispatcher)
    end

    assert marks(id) == ["waiting"]
  end

  # the client waits again on its call after a restart, and the call has closed
  describe "an await that hands back a closed call, not confirmed yet" do
    setup c do
      send_line(c.a, %{"type" => "unwait", "ref" => "ask"})
      caught_up(c.a)
      :ok
    end

    defp awaited(sock, id, ref \\ "await") do
      line(sock, ref, "await", %{"call_id" => id, "wait_seconds" => 60})
      assert %{"ref" => ^ref, "text" => text} = recv(sock)
      assert text =~ "forty-two"
    end

    # the client has not read what came before, more than its socket takes: the write of the
    # await's result blocks, and the connection's process with it
    defp awaited_slowly(c) do
      closed_unoffered(c.id)
      unread = %{"type" => "event", "content" => String.duplicate("x", 1_000_000)}
      :ok = send_line(:sys.get_state(c.conn).sock, unread)
      line(c.a, "await", "await", %{"call_id" => c.id, "wait_seconds" => 60})

      eventually(fn ->
        {:current_stacktrace, stack} = Process.info(c.conn, :current_stacktrace)
        Enum.any?(stack, &match?({:prim_inet, :send, _, _}, &1))
      end)
    end

    test "its result still being written: another connection's inbox does not list it", c do
      other = attach("asker")
      await_dispatches()
      awaited_slowly(c)
      {text, false} = call_tool(other, "inbox", %{})
      refute text =~ "forty-two"
      assert shown_in(c.a, "await") == ["await"]
      eventually(fn -> marked?(c.id) end)
    end

    test "its result not written: another connection's inbox that waits gets it at once", c do
      other = attach("asker")
      line(other, "inbox", "inbox", %{"wait_seconds" => 60})
      caught_up(other)
      await_dispatches()
      awaited_slowly(c)
      :gen_tcp.close(c.a)
      assert shown_in(other, "inbox") == ["inbox"]
      eventually(fn -> marked?(c.id) end)
    end

    test "shown by two results: one given up, the other still holds it", c do
      closed_unoffered(c.id)
      awaited(c.a, c.id)
      awaited(c.a, c.id, "again")
      line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
      caught_up(c.a)
      send_line(c.a, %{"type" => "unwait", "ref" => "await"})
      caught_up(c.a)
      assert Hub.held_answer?(c.id)
      await_dispatches()
      assert shown_now(c.a) == []
      send_line(c.a, %{"type" => "unwait", "ref" => "again"})
      assert shown_in(c.a, "inbox") == ["inbox"]
      eventually(fn -> marked?(c.id) end)
    end

    test "the inbox does not list it; given up then, it does", c do
      closed_unoffered(c.id)
      awaited(c.a, c.id)
      line(c.a, "one", "inbox", %{})
      assert shown_in(c.a, "one") == []
      send_line(c.a, %{"type" => "unwait", "ref" => "await"})
      line(c.a, "two", "inbox", %{})
      assert shown_in(c.a, "two") == ["two"]
      eventually(fn -> marked?(c.id) end)
    end

    test "given up: an inbox that waits already gets it at once", c do
      closed_unoffered(c.id)
      awaited(c.a, c.id)
      line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
      caught_up(c.a)
      send_line(c.a, %{"type" => "unwait", "ref" => "await"})
      assert shown_in(c.a, "inbox") == ["inbox"]
      eventually(fn -> marked?(c.id) end)
    end

    test "never confirmed: an inbox that waits already gets it when its time is over", c do
      closed_unoffered(c.id)
      awaited(c.a, c.id)
      line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
      caught_up(c.a)
      # its timer's message, sent here; the timer itself: answers_ack_test.exs
      %{acks: %{"await" => {:batch, %{result_token: token}, _}}} = :sys.get_state(c.conn)
      send(c.conn, {:offer_expired, "await", token})
      assert shown_in(c.a, "inbox") == ["inbox"]
      eventually(fn -> marked?(c.id) end)
    end

    @tag caller: [session: "claude:late-4444", session_from: "hook"]
    test "confirming an expiry immediately releases the late answer it held back", c do
      {_, false} = call_tool(c.b, "inbox", %{})

      Hub.repo().get!(Call, c.id)
      |> Ecto.Changeset.change(deadline_at: DateTime.add(DateTime.utc_now(), -60))
      |> Hub.repo().update!()

      Hub.sweep()
      await_dispatches()
      line(c.a, "await", "await", %{"call_id" => c.id, "wait_seconds" => 60})
      assert %{"ref" => "await", "status" => "expired"} = recv(c.a)
      line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
      caught_up(c.a)
      assert {_, false} = call_tool(c.b, "answer", %{"call_id" => c.id, "text" => "forty-two"})
      await_dispatches()
      assert Hub.repo().get!(Call, c.id).status == "answered"
      assert Hub.held_answer?(c.id)
      ack(c.a, "await")
      assert shown_in(c.a, "inbox") == ["inbox"]
      assert marks(c.id) == ["waiting"]
    end

    test "a second round queued behind the await's confirmation does not push again", c do
      :gen_tcp.close(c.a)
      eventually(fn -> not Hub.Presence.online?("asker") end)
      a = attach("asker", push: true)
      await_dispatches()
      [{conn, _}] = Registry.lookup(Hub.Presence, "asker")
      event = c.id |> closed_unoffered() |> Hub.Adapter.Session.answer_event()
      awaited(a, c.id)

      offer =
        suspended(conn, fn ->
          ack(a, "await")
          line_queued(conn)
          deadline = System.monotonic_time(:millisecond) + 5000

          task =
            Task.async(fn -> GenServer.call(conn, {:offer, event, deadline, {:session, nil}}) end)

          queued(conn, &match?({:"$gen_call", _, {:offer, _, _, _}}, &1))
          task
        end)

      Task.await(offer)
      assert marked?(c.id)
      refute_pushed(a)
    end

    # what the hub does between an answer's two rounds is the test's: the await comes there
    test "the offer's second round reaches an inbox that waits: not given", c do
      event = c.id |> closed_unoffered() |> Hub.Adapter.Session.answer_event()

      between = fn ->
        awaited(c.a, c.id)
        line(c.a, "inbox", "inbox", %{"wait_seconds" => 60})
        caught_up(c.a)
        true
      end

      assert Hub.Presence.takers("asker", event, between) == :held
      ack(c.a, "await")
      assert shown_now(c.a) == []
      eventually(fn -> marked?(c.id) end)
      assert marks(c.id) == ["waiting"]
    end

    test "the offer's second round reaches a push: not given", c do
      :gen_tcp.close(c.a)
      eventually(fn -> not Hub.Presence.online?("asker") end)
      a = attach("asker", push: true)
      await_dispatches()
      event = c.id |> closed_unoffered() |> Hub.Adapter.Session.answer_event()

      between = fn ->
        awaited(a, c.id)
        true
      end

      assert Hub.Presence.takers("asker", event, between) == :held
      ack(a, "await")
      refute_pushed(a)
    end
  end

  defp refute_pushed(sock) do
    ref = tool(sock, "whoami", %{})
    assert %{"type" => "tool_result", "ref" => ^ref} = recv(sock)
  end
end
