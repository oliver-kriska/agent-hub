defmodule Hub.AnswersAckTest do
  # An `ask` to several names that confirms (`ack`) holds each answer it wrote unmarked
  # (`:held`) until the client says it showed the result: the set is taken at that `ack`. An
  # `unwait` or a closed connection before it leaves them unmarked and offers them again at
  # once, so the hook's waiter, push or `inbox` shows them. Without `ack`, marked at the write.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Call

  @client Hub.Test.Helpers.client()
  @start_ms Hub.Test.Helpers.child_wait_ms()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()
  @held "held by its caller's waiting ask until its result is shown"

  setup do
    on_exit(&stop_connections/0)
    bob = attach("bob")
    carol = attach("carol")
    %{bob: bob, carol: carol}
  end

  test "both answers held until the result's ack; a retry meanwhile writes no second line",
       %{bob: bob, carol: carol} do
    w = attach("w")
    {b, c} = ask_two(w, "a1", "q1")

    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "ref" => "a1", "call_id" => ^b} = recv(w)
    assert unmarked?(b)
    eventually(fn -> last_error(b) == @held end)

    # the retry a minute later: the wait still has it, so it is held again and not written
    attempts = Hub.repo().get!(Call, b).answer_attempts
    eventually(fn -> retry_now(b) == :retry end)
    assert {:error, :timeout} = recv(w, 300)
    assert unmarked?(b)
    assert Hub.repo().get!(Call, b).answer_attempts == attempts

    {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
    assert %{"type" => "answer", "call_id" => ^c} = recv(w)
    assert %{"type" => "tool_result", "ref" => "a1", "text" => text} = recv(w)
    # the result names each call and how it stands; the answers came as their own lines
    assert text =~ "call #{b} to bob: answered" and text =~ "call #{c} to carol: answered"
    assert unmarked?(b) and unmarked?(c)
    assert acks("w") == 1

    # a retry between the result and its ack: held by the result's batch, no second line (once
    # carol's dispatcher let go of the call: until then a retry finds it busy)
    eventually(fn -> last_error(c) == @held end)
    eventually(fn -> retry_now(c) == :retry end)
    assert {:error, :timeout} = recv(w, 300)
    assert last_error(c) == @held

    send_line(w, %{"type" => "ack", "ref" => "a1"})
    eventually(fn -> not unmarked?(b) and not unmarked?(c) end)
    assert acks("w") == 0
    for id <- [b, c], do: assert_held_history(id, :ack)
  end

  test "a held retry never runs out of attempts: past 50 and the deadline it is held again",
       %{bob: bob} do
    w = attach("w")
    {b, _c} = ask_two(w, "a11", "q11")
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b} = recv(w)
    eventually(fn -> last_error(b) == @held end)

    past = DateTime.add(DateTime.utc_now(), -3600, :second)

    Hub.repo().update_all(from(x in Call, where: x.id == ^b),
      set: [answer_attempts: 50, deadline_at: past]
    )

    eventually(fn -> retry_now(b) == :retry end)
    call = Hub.repo().get!(Call, b)
    assert call.last_error == @held and call.next_attempt_at != nil
    assert unmarked?(b)
  end

  test "an inbox on another connection meanwhile lists nothing; the result's ack marks both",
       %{bob: bob, carol: carol} do
    w = attach("w")
    {b, c} = ask_two(w, "a12", "q12")
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b} = recv(w)
    eventually(fn -> Hub.held_answer?(b) end)

    {listed, false} = call_tool(attach("w"), "inbox", %{})
    refute listed =~ "ans-b"
    assert unmarked?(b)

    {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
    assert %{"type" => "answer", "call_id" => ^c} = recv(w)
    assert %{"type" => "tool_result", "ref" => "a12"} = recv(w)
    refute elem(call_tool(attach("w"), "inbox", %{}), 0) =~ "ans-"
    send_line(w, %{"type" => "ack", "ref" => "a12"})
    eventually(fn -> not unmarked?(b) and not unmarked?(c) end)
    assert acks("w") == 0
  end

  # the hook's listener (`hub wait-hook`): an `inbox` wait with `ack` that starts again at
  # its end ("nothing new"), every 600 s, here every second
  test "a hook listener's turn-over during the held ask shows nothing; after the release each once",
       %{bob: bob, carol: carol} do
    w = attach("w")
    {b, c} = ask_two(w, "a15", "q15")
    hook = attach("w")

    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b} = recv(w)
    eventually(fn -> Hub.held_answer?(b) end)

    # a wait that starts, ends with nothing, and starts again, with the answer still held
    h1 = hook_wait(hook, 1)
    assert {text, false} = await_result(hook, h1)
    refute text =~ "ans-b"
    h2 = hook_wait(hook, 1)
    assert {text, false} = await_result(hook, h2)
    refute text =~ "ans-b"
    assert unmarked?(b)

    # Esc: the ask lets it go, and the hook's next wait shows it, once
    send_line(w, %{"type" => "unwait", "ref" => "a15"})
    h3 = hook_wait(hook, 10)
    assert {text, false} = await_result(hook, h3)
    assert text =~ "ans-b"
    send_line(hook, %{"type" => "ack", "ref" => h3})
    eventually(fn -> not unmarked?(b) end)

    {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
    h4 = hook_wait(hook, 10)
    assert {text, false} = await_result(hook, h4)
    assert text =~ "ans-c" and not (text =~ "ans-b")
    send_line(hook, %{"type" => "ack", "ref" => h4})
    eventually(fn -> not unmarked?(c) end)
  end

  test "a result never confirmed lets its answers go (the timer, shortened here)",
       %{bob: bob, carol: carol} do
    config = Hub.config()
    Application.put_env(:hub, :hub, Keyword.put(config, :result_ack_ms, 300))
    on_exit(fn -> Application.put_env(:hub, :hub, config) end)
    w = attach("w")
    {b, c} = ask_two(w, "a16", "q16")
    push = attach("w", push: true)
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
    assert %{"type" => "answer"} = recv(w)
    assert %{"type" => "answer"} = recv(w)
    assert %{"type" => "tool_result", "ref" => "a16"} = recv(w)

    assert Enum.sort(events(push)) == Enum.sort([b, c])
    eventually(fn -> not unmarked?(b) and not unmarked?(c) end)
    assert acks("w") == 0
    for id <- [b, c], do: assert_held_history(id, :timeout)
  end

  defp assert_held_history(id, outcome) do
    eventually(fn -> Hub.Timeline.stats().pending == 0 end)
    steps = Hub.Timeline.read(Repo.get!(Call, id))

    assert [%{"offer" => ref, "ack" => true}] =
             Enum.filter(
               steps,
               &(&1.kind == "offered" and &1["via"] == "listener" and &1["item"] == "answer")
             )

    case outcome do
      :ack ->
        assert [%{kind: "offered"}, %{kind: "acknowledged"}] =
                 Enum.filter(steps, &(&1["offer"] == ref))

        assert %{kind: "answer_delivered", via: "listener"} = List.last(steps)

      :timeout ->
        assert [%{kind: "offered"}, %{"reason" => "timeout", kind: "unconfirmed"}] =
                 Enum.filter(steps, &(&1["offer"] == ref))

        assert %{kind: "answer_delivered", via: "push"} = List.last(steps)
    end
  end

  # The first result's timer must be handled while the second result with its ref is held:
  # w's connection is traced to see when that timer arrives. A run where it came too early
  # (a slow machine) proves nothing and is tried again with a longer timer.
  test "a completed result's expiry cannot release the next result using that ref",
       %{bob: bob, carol: carol} do
    config = Hub.config()
    on_exit(fn -> Application.put_env(:hub, :hub, config) end)
    w = attach("w")
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    # the trace ends with this process at the latest
    :erlang.trace(conn, true, [:receive])
    ctx = %{w: w, conn: conn, bob: bob, carol: carol, config: config}
    proved = Enum.find_value([1_000, 2_000, 4_000, 8_000], &reuse_after_expiry(ctx, &1))
    :erlang.trace(conn, false, [:receive])
    assert proved == :proved, "each run's first timer came too early to prove anything"
  end

  test "a holder too busy to answer: a retry is held without offering, so push is not offered it",
       %{bob: bob} do
    w = attach("w")
    {b, _c} = ask_two(w, "a17", "q17")
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b} = recv(w)
    eventually(fn -> Hub.held_answer?(b) end)
    eventually(fn -> last_error(b) == @held end)
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    push = attach("w", push: true)

    :sys.suspend(conn)

    try do
      # held without offering it: offered, the suspended holder would time out and the second
      # round give it to push (the attach's own wake may hold the slot first: then :noop)
      eventually(fn -> retry_now(b) == :retry end)
      assert {:error, :timeout} = recv(push, 300)
      assert last_error(b) == @held
      assert unmarked?(b)
    after
      :sys.resume(conn)
    end
  end

  test "a refused attach ends its connection quietly (no state to let go)" do
    _w = attach("w")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        before = DynamicSupervisor.count_children(Hub.ConnSup).active
        assert {:rejected, _} = attach("w", secret: "not-the-secret")
        eventually(fn -> DynamicSupervisor.count_children(Hub.ConnSup).active < before + 1 end)
      end)

    refute log =~ "BadMapError"
    refute log =~ "terminating"
  end

  test "status says the answer is held by the waiting ask", %{bob: bob} do
    w = attach("w")
    {b, _c} = ask_two(w, "a2", "q2")
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b} = recv(w)
    eventually(fn -> last_error(b) == @held end)

    {text, false} = call_tool(attach("w"), "status", %{"call_id" => b})
    assert %{"waiting" => waiting} = JSON.decode!(text)
    assert waiting =~ "is not handed back to w yet"
    assert waiting =~ @held
  end

  describe "the Esc case: what was held goes to the name's other listeners at once" do
    test "unwait after the first answer: push shows it once; the second goes the same way",
         %{bob: bob, carol: carol} do
      w = attach("w")
      {b, c} = ask_two(w, "a3", "q3")
      push = attach("w", push: true)

      {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
      assert %{"type" => "answer", "call_id" => ^b} = recv(w)
      # held: no second round, so the push listener beside it is not offered it
      assert {:error, :timeout} = recv(push, 300)

      send_line(w, %{"type" => "unwait", "ref" => "a3"})
      assert [^b] = events(push)
      eventually(fn -> not unmarked?(b) end)

      {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
      assert [^c] = events(push)
      eventually(fn -> not unmarked?(c) end)
    end

    test "the connection ends after the result, before its ack: both offered again at once",
         %{bob: bob, carol: carol} do
      w = attach("w")
      {b, c} = ask_two(w, "a4", "q4")
      push = attach("w", push: true)

      {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
      {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
      assert %{"type" => "answer"} = recv(w)
      assert %{"type" => "answer"} = recv(w)
      assert %{"type" => "tool_result", "ref" => "a4"} = recv(w)
      assert acks("w") >= 1
      assert unmarked?(b) and unmarked?(c)

      :gen_tcp.close(w)
      assert Enum.sort(events(push)) == Enum.sort([b, c])
      eventually(fn -> not unmarked?(b) and not unmarked?(c) end)
    end

    test "unwait after the result, before its ack: both offered again at once",
         %{bob: bob, carol: carol} do
      w = attach("w")
      {b, c} = ask_two(w, "a13", "q13")
      push = attach("w", push: true)

      {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
      {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
      assert %{"type" => "answer"} = recv(w)
      assert %{"type" => "answer"} = recv(w)
      assert %{"type" => "tool_result", "ref" => "a13"} = recv(w)

      send_line(w, %{"type" => "unwait", "ref" => "a13"})
      assert Enum.sort(events(push)) == Enum.sort([b, c])
      eventually(fn -> not unmarked?(b) and not unmarked?(c) end)
      assert acks("w") == 0
    end

    # two sessions, each with its number: the answer is the asking session's, so its error
    # result keeps the line, and the client's ack of that result marks it
    test "a takeover: the old session's result keeps what the ask held, marked at its ack",
         %{bob: bob} do
      {w, b, c} = held_then_taken_over(bob, "a14")
      assert unmarked?(b) and Hub.held_answer?(b)

      send_line(w, %{"type" => "ack", "ref" => "a14"})
      # the ack marks, then unregisters: wait for the second
      eventually(fn -> not Hub.held_answer?(b) end)
      refute unmarked?(b)
      assert unmarked?(c)
    end

    # an Esc the takeover's result overtook: the client dropped the ref, so it shows nothing
    # and sends no ack; the answer is let go unmarked, not marked and shown to nobody
    test "a takeover overtaking an unwait: the held answer is let go, unmarked", %{bob: bob} do
      {w, b, _c} = held_then_taken_over(bob, "a15")
      send_line(w, %{"type" => "unwait", "ref" => "a15"})
      eventually(fn -> not Hub.held_answer?(b) end)
      assert unmarked?(b)
    end

    test "a takeover after the result was written: the ack on the old connection still marks",
         %{bob: bob, carol: carol} do
      w = attach("w", session: "claude:ack-s1", session_from: "hook")
      {b, c} = ask_two(w, "a16", "q16")
      {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
      {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
      assert %{"type" => "answer"} = recv(w)
      assert %{"type" => "answer"} = recv(w)
      assert %{"type" => "tool_result", "ref" => "a16"} = recv(w)

      [{old, _}] = Registry.lookup(Hub.Presence, "w")
      attach("w", takeover: true, session: "claude:ack-s2", session_from: "hook")
      eventually(fn -> :sys.get_state(old).taken_over end)
      assert unmarked?(b) and unmarked?(c) and Hub.held_answer?(b)

      send_line(w, %{"type" => "ack", "ref" => "a16"})
      eventually(fn -> not Hub.held_answer?(b) and not Hub.held_answer?(c) end)
      refute unmarked?(b) or unmarked?(c)
    end

    # the old client has not read what came before, more than its socket takes: the write of its
    # error result blocks, and fails when it closes
    test "a takeover whose result cannot be written: the new holder's inbox gets the answer at once",
         %{bob: bob} do
      w = attach("w")
      {b, _c} = ask_two(w, "a17", "q17")
      {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
      assert %{"type" => "answer", "call_id" => ^b} = recv(w)
      await_dispatches()
      [{old, _}] = Registry.lookup(Hub.Presence, "w")
      unread = %{"type" => "event", "content" => String.duplicate("x", 1_000_000)}
      :ok = send_line(:sys.get_state(old).sock, unread)

      new = attach("w", takeover: true)

      eventually(fn ->
        {:current_stacktrace, stack} = Process.info(old, :current_stacktrace)
        Enum.any?(stack, &match?({:prim_inet, :send, _, _}, &1))
      end)

      ref = tool(new, "inbox", %{"wait_seconds" => 60})
      eventually(fn -> waits("w") == 1 end)
      await_dispatches()
      assert unmarked?(b) and Hub.held_answer?(b)

      :gen_tcp.close(w)
      {listed, false} = await_result(new, ref)
      assert listed =~ "ans-b"
      eventually(fn -> not unmarked?(b) end)
    end

    test "a takeover while a hook's wait (ack, holding nothing) waits: its result, nothing kept" do
      w = attach("w")
      ref = hook_wait(w, 30)
      eventually(fn -> waits("w") == 1 end)

      attach("w", takeover: true)
      assert %{"type" => "tool_result", "ref" => ^ref, "is_error" => true} = line = recv(w)
      refute Map.has_key?(line, "kept")
    end

    test "the connection ends mid-wait: the held answer is listed by the next inbox",
         %{bob: bob} do
      w = attach("w")
      {b, _c} = ask_two(w, "a5", "q5")
      {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
      assert %{"type" => "answer", "call_id" => ^b} = recv(w)

      :gen_tcp.close(w)
      eventually(fn -> not Hub.Presence.online?("w") end)
      assert unmarked?(b)

      {listed, false} = call_tool(attach("w"), "inbox", %{})
      assert listed =~ "ans-b"
    end
  end

  test "the wait ends with one answer of two: that one is marked at the ack, the other later",
       %{bob: bob, carol: carol} do
    w = attach("w")
    {b, c} = ask_two(w, "a6", "q6")
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b} = recv(w)

    # its wait's time is up (the timer's message, sent now)
    [{conn, _}] = Registry.lookup(Hub.Presence, "w")
    send(conn, {:wait_expired, "a6"})
    assert %{"type" => "tool_result", "ref" => "a6", "text" => text} = recv(w)
    assert text =~ "call #{b} to bob: answered" and text =~ "call #{c} to carol: no answer yet"
    assert unmarked?(b)
    assert acks("w") == 1

    send_line(w, %{"type" => "ack", "ref" => "a6"})
    eventually(fn -> not unmarked?(b) end)

    # no wait has it now: the normal way, the next inbox
    {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
    {listed, false} = call_tool(w, "inbox", %{})
    assert listed =~ "ans-c"
    refute listed =~ "ans-b"
  end

  test "a second connection waiting on one of the calls takes it beside the held ask",
       %{bob: bob} do
    w = attach("w")
    {b, _c} = ask_two(w, "a7", "q7")
    other = attach("w")
    ref = tool(other, "await", %{"call_id" => b, "wait_seconds" => 30})
    assert %{"type" => "accepted", "ref" => ^ref} = recv(other)
    eventually(fn -> waits("w") == 2 end)

    # the first round's list holds `:held` and the await's take: taken, so it is marked
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b} = recv(w)
    assert {text, false} = await_result(other, ref)
    assert text =~ "ans-b"
    eventually(fn -> not unmarked?(b) end)
  end

  for kind <- ["codex_thread", "amp_thread"] do
    test "a hub-run #{kind}'s ask to several: held, marked at the result's ack",
         %{bob: bob, carol: carol} do
      w = attach("w")
      {b, c} = ask_two(w, "a8", "q8")

      Hub.repo().update_all(from(x in Call, where: x.id in ^[b, c]),
        set: [from_kind: unquote(kind)]
      )

      {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
      assert %{"type" => "answer", "call_id" => ^b} = recv(w)
      eventually(fn -> last_error(b) == @held end)
      assert unmarked?(b)

      {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
      assert %{"type" => "answer", "call_id" => ^c} = recv(w)
      assert %{"type" => "tool_result", "ref" => "a8"} = recv(w)
      assert unmarked?(b) and unmarked?(c)

      send_line(w, %{"type" => "ack", "ref" => "a8"})
      eventually(fn -> not unmarked?(b) and not unmarked?(c) end)
    end
  end

  test "without ack: each answer marked at its write, as before", %{bob: bob} do
    w = attach("w")
    {b, _c} = ask_two(w, "a9", "q9", 60, false)
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b} = recv(w)
    eventually(fn -> not unmarked?(b) end)
  end

  # it prints each answer as it comes, so the line is its showing: marked at the write
  test "ask a,b --wait in a shell holds nothing", %{bob: bob, carol: carol} do
    task =
      Task.async(fn ->
        System.cmd(
          "elixir",
          [
            @client,
            "--socket",
            Hub.Socket.socket_path(),
            "--as",
            "asker-e",
            "ask",
            "bob,carol",
            "q10",
            "--wait",
            "30"
          ],
          stderr_to_stdout: true
        )
      end)

    await_child(fn -> waits("asker-e") == 1 end)
    assert [%{type: :answers} = wait] = conn_waits("asker-e")
    refute wait[:ack]
    b = Hub.repo().get_by!(Call, from_name: "asker-e", to_name: "bob").id
    c = Hub.repo().get_by!(Call, from_name: "asker-e", to_name: "carol").id

    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    eventually(fn -> not unmarked?(b) end)
    {_, false} = call_tool(carol, "answer", %{"call_id" => c, "text" => "ans-c"})
    assert {out, 0} = Task.await(task, @start_ms)
    assert out =~ "ans-b" and out =~ "ans-c"
    eventually(fn -> not unmarked?(b) and not unmarked?(c) end)
  end

  # an ask to two from session s1, b's answer held, then s2 takes the name: the error result
  defp held_then_taken_over(bob, ref) do
    w = attach("w", session: "claude:ack-s1", session_from: "hook")
    {b, c} = ask_two(w, ref, "q-" <> ref)
    {_, false} = call_tool(bob, "answer", %{"call_id" => b, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^b, "held_answer" => true} = recv(w)

    attach("w", push: true, takeover: true, session: "claude:ack-s2", session_from: "hook")
    assert %{"ref" => ^ref, "is_error" => true, "kept" => true, "text" => text} = recv(w)
    assert text =~ "taken over"
    {w, b, c}
  end

  # One run of the test above, the first result's ack timer set to `ms`: :proved, or nil when
  # that timer came before the second result was held (or before the first was confirmed).
  defp reuse_after_expiry(ctx, ms) do
    ref = "reused-#{ms}"
    with_ack_ms(ctx.config, ms)
    first = answered_ask(ctx, ref, "first #{ms}")
    send_line(ctx.w, %{"type" => "ack", "ref" => ref})

    if confirmed_before_expiry?(ctx.conn, ref, first, ms + 5_000) do
      with_ack_ms(ctx.config, 60_000)
      {b, c} = answered_ask(ctx, ref, "second #{ms}")
      # the second result is held once its write was handled: the first timer must come after
      _ = :sys.get_state(ctx.conn)
      proved = if not take_expiry?(ctx.conn, ref, 0), do: still_held(ctx, ref, ms, {b, c})

      send_line(ctx.w, %{"type" => "ack", "ref" => ref})
      eventually(fn -> not unmarked?(b) and not unmarked?(c) end)
      proved
    end
  end

  # the first result's timer comes and is handled; the second result's answers stay held
  defp still_held(ctx, ref, ms, {b, c}) do
    assert take_expiry?(ctx.conn, ref, ms + 5_000)
    _ = :sys.get_state(ctx.conn)
    {inbox, false} = call_tool(attach("w"), "inbox", %{})
    listed = for a <- JSON.decode!(inbox)["answers"] || [], do: a["call_id"]
    refute b in listed or c in listed
    assert unmarked?(b) and unmarked?(c)
    :proved
  end

  defp with_ack_ms(config, ms),
    do: Application.put_env(:hub, :hub, Keyword.put(config, :result_ack_ms, ms))

  defp answered_ask(ctx, ref, q) do
    {b, c} = ask_two(ctx.w, ref, q)
    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => b, "text" => "from bob"})
    {_, false} = call_tool(ctx.carol, "answer", %{"call_id" => c, "text" => "from carol"})
    assert %{"type" => "answer"} = recv(ctx.w)
    assert %{"type" => "answer"} = recv(ctx.w)
    assert %{"type" => "tool_result", "ref" => ^ref} = recv(ctx.w)
    {b, c}
  end

  # true once both are marked; false when the result's timer reached the connection first
  # (it may have let them go, and a second result could prove nothing). The timer comes
  # within `ms` in any case.
  defp confirmed_before_expiry?(conn, ref, {b, c}, ms) do
    cond do
      not unmarked?(b) and not unmarked?(c) -> true
      take_expiry?(conn, ref, 20) -> false
      ms > 0 -> confirmed_before_expiry?(conn, ref, {b, c}, ms - 20)
      true -> flunk("neither the ack nor the result's timer reached the connection")
    end
  end

  # Takes the trace of the result timer for `ref` reaching the connection, within `ms`: the
  # old handler's `{:offer_expired, ref}` or the new `{:offer_expired, ref, token}`.
  defp take_expiry?(conn, ref, ms) do
    trace_ref = :erlang.trace_delivered(conn)
    assert_receive {:trace_delivered, ^conn, ^trace_ref}, 5_000

    receive do
      {:trace, ^conn, :receive, {:offer_expired, ^ref}} -> true
      {:trace, ^conn, :receive, {:offer_expired, ^ref, _}} -> true
    after
      ms -> false
    end
  end

  defp ask_two(w, ref, q, wait \\ 60, ack \\ true) do
    send_line(w, %{
      "type" => "tool",
      "ref" => ref,
      "name" => "ask",
      "args" => %{"to" => ["bob", "carol"], "request" => q, "wait_seconds" => wait},
      "ack" => ack,
      "hold" => ack
    })

    assert %{"type" => "accepted", "ref" => ^ref, "call_ids" => [_, _]} = recv(w)
    b = Hub.repo().get_by!(Call, from_name: "w", to_name: "bob", body: q).id
    c = Hub.repo().get_by!(Call, from_name: "w", to_name: "carol", body: q).id
    {b, c}
  end

  # the call ids of the answer events a push listener got (the first within 5 s: the
  # offer again runs in a task) until it was quiet for a second
  defp events(push, acc \\ []) do
    case recv(push, if(acc == [], do: 5_000, else: 1_000)) do
      %{"type" => "event", "meta" => %{"kind" => "answer", "call_id" => id}} ->
        events(push, [String.to_integer(to_string(id)) | acc])

      %{"type" => "event"} ->
        events(push, acc)

      {:error, :timeout} ->
        Enum.reverse(acc)
    end
  end

  # an `inbox` wait as the hook's listener sends it, with `ack`
  defp hook_wait(sock, seconds) do
    ref = "h#{System.unique_integer([:positive])}"
    args = %{"wait_seconds" => seconds}

    send_line(sock, %{
      "type" => "tool",
      "ref" => ref,
      "name" => "inbox",
      "args" => args,
      "ack" => true
    })

    ref
  end

  # the retry a minute later, now: past the held answer's `next_attempt_at`
  defp retry_now(id), do: Hub.dispatch(id, DateTime.add(DateTime.utc_now(), 61, :second))

  defp unmarked?(id), do: is_nil(Hub.repo().get!(Call, id).answer_delivered_at)
  defp last_error(id), do: Hub.repo().get!(Call, id).last_error

  defp waits(name), do: length(conn_waits(name))
  defp acks(name), do: conn_states(name, :acks) |> Enum.map(&map_size/1) |> Enum.sum()

  defp conn_waits(name),
    do: conn_states(name, :waits) |> Enum.flat_map(&Map.values/1)

  defp conn_states(name, key) do
    for {conn, _} <- Registry.lookup(Hub.Presence, name),
        do: Map.fetch!(:sys.get_state(conn), key)
  end
end
