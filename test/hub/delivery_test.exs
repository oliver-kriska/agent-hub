defmodule Hub.DeliveryTest do
  # Answers must not get lost: give-up, failed pushes, concurrent closes, the hub's own sweep.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Test.FakePeerTransport
  alias Hub.Call

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    :ok
  end

  defp put_hub_env(extra) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, extra))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp call!(id), do: Hub.repo().get!(Call, id)

  # A request from alice to `worker@far`, an endpoint on a peer hub, not dispatched yet. The
  # fake transport's `responder` runs in the dispatcher's process when it delivers, and
  # stands for whatever the adapter meets there: so these tests reach the dispatcher through
  # a real adapter (`Hub.Adapter.Peer`). Anything but a request is accepted.
  defp ask_peer(responder, body \\ "x") do
    start_supervised!(FakePeerTransport)
    put_hub_env(peers: [%{host: "far", rex: "unix:///x.sock"}], peer_transport: FakePeerTransport)

    FakePeerTransport.respond_with(fn
      host, %{"op" => "request"} = payload -> responder.(host, payload)
      _host, _payload -> {:ok, %{"accepted" => true}}
    end)

    {:ok, call} =
      Hub.call(%{from: %{name: "alice", kind: "session"}, to: "worker@far", body: body},
        dispatch: :none
      )

    call
  end

  defp session_call(from, to, body \\ "q") do
    {:ok, _} = Hub.register(%{name: from, kind: "session"})
    {:ok, _} = Hub.register(%{name: to, kind: "session"})

    {:ok, call} =
      Hub.call(%{from: %{name: from, kind: "session"}, to: to, body: body}, dispatch: :none)

    call
  end

  # So that a lost delivery can be traced afterwards: the event says how it was taken (push,
  # a waiting `next`/`inbox`/`ask`, or a plain `inbox` read) and the taking client's harness.
  describe "delivered and answer_delivered say how the item was taken, and by which harness" do
    defp how(id, kind), do: for(e <- Hub.events(id), e.kind == kind, do: e.meta)
    defp idle, do: eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

    # `status`'s `delivery`: how and when, in words (nil: no such key)
    defp delivery(sock, id) do
      {text, false} = call_tool(sock, "status", %{"call_id" => id})
      JSON.decode!(text)["delivery"]
    end

    test "pushed" do
      pushed = session_call("alice", "pusher")
      p = attach("pusher", push: true, harness: "amp")
      assert %{"meta" => %{"kind" => "request"}} = await_event(p)
      eventually(fn -> how(pushed.id, "delivered") != [] end)
      assert how(pushed.id, "delivered") == [%{"how" => "push", "harness" => "amp"}]
      assert delivery(p, pushed.id) == "pushed to a channel, just now"
    end

    test "pushed to two connections of one name: the first one's, and how many took it" do
      p1 = attach("twice", push: true, harness: "amp")
      p2 = attach("twice", push: true, harness: "amp")
      idle()
      # sent once both are attached (an attach hands over what is pending at once)
      pushed = session_call("alice", "twice")
      assert :delivered = Hub.dispatch(pushed.id)
      assert %{"meta" => %{"kind" => "request"}} = await_event(p1)
      assert %{"meta" => %{"kind" => "request"}} = await_event(p2)
      eventually(fn -> how(pushed.id, "delivered") != [] end)

      assert how(pushed.id, "delivered") == [
               %{"how" => "push", "harness" => "amp", "connections" => 2}
             ]
    end

    test "taken by a waiting inbox" do
      w = attach("waiter", harness: "cli")
      idle()
      ref = tool(w, "inbox", %{"wait_seconds" => 30})
      await_waiting_conn("waiter")

      {:ok, waited} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "waiter", body: "q"},
          dispatch: :none
        )

      assert :delivered = Hub.dispatch(waited.id)
      assert {_, false} = await_result(w, ref)
      assert how(waited.id, "delivered") == [%{"how" => "waiting", "harness" => "cli"}]
      assert delivery(w, waited.id) == "taken by a waiting listener (next or a hook), just now"
    end

    test "read by a plain inbox, and a connection that gave no harness" do
      read = session_call("alice", "reader")
      r = attach("reader", harness: "codex")
      idle()
      assert how(read.id, "delivered") == []
      # not delivered yet: no key
      assert delivery(r, read.id) == nil
      assert {_, false} = call_tool(r, "inbox", %{})
      settled("reader")
      assert how(read.id, "delivered") == [%{"how" => "inbox", "harness" => "codex"}]
      assert delivery(r, read.id) == "listed in an inbox, just now"

      bare = session_call("alice", "bare")
      b = attach("bare", harness: nil)
      idle()
      assert {_, false} = call_tool(b, "inbox", %{})
      settled("bare")
      assert how(bare.id, "delivered") == [%{"how" => "inbox"}]
    end

    test "an answer read by a plain inbox" do
      call = session_call("alice", "bob")
      {:ok, _} = Hub.answer(call.id, "bob", "42", dispatch: :none)
      a = attach("alice", harness: "claude")
      idle()
      assert {_, false} = call_tool(a, "inbox", %{})
      settled("alice")
      assert how(call.id, "answer_delivered") == [%{"how" => "inbox", "harness" => "claude"}]
    end

    test "a custom harness named person_bridge still gets its answer by push" do
      caller = attach("asker", push: true, harness: "person_bridge")
      agent = attach("answerer", push: true, session: "amp:worker", session_from: "hook")
      assert {_, false} = call_tool(caller, "ask", %{"to" => "answerer", "request" => "q?"})
      assert %{"meta" => %{"kind" => "request", "call_id" => cid}} = await_event(agent)
      id = String.to_integer(cid)
      eventually(fn -> how(id, "delivered") != [] end)
      assert {_, false} = call_tool(agent, "answer", %{"call_id" => id, "text" => "42"})
      assert %{"meta" => %{"kind" => "answer", "call_id" => ^cid}} = await_event(caller)
    end

    test "an answer taken by the waiting ask" do
      a = attach("asker", harness: "claude")
      b = attach("answerer", push: true, harness: "amp")
      ref = tool(a, "ask", %{"to" => "answerer", "request" => "q?", "wait_seconds" => 10})
      assert %{"type" => "accepted", "ref" => ^ref} = recv(a)
      id = String.to_integer(await_event(b)["meta"]["call_id"])
      eventually(fn -> how(id, "delivered") != [] end)
      assert {_, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "42"})
      assert {answer, false} = await_result(a, ref)
      assert answer =~ "42"
      assert how(id, "delivered") == [%{"how" => "push", "harness" => "amp"}]
      # logged once the offer returns, after the waiting ask has its result
      eventually(fn -> how(id, "answer_delivered") != [] end)
      assert how(id, "answer_delivered") == [%{"how" => "waiting", "harness" => "claude"}]
      # still said once the call is answered, to either side
      assert delivery(a, id) == "pushed to a channel, just now"
      assert delivery(b, id) == "pushed to a channel, just now"
    end

    # The event's own time; an event from before `how` was recorded says only "delivered", and
    # the wait lines keep their old words for it.
    test "status says when, and an event without how says delivered; the wait lines say how" do
      old = session_call("alice", "old-ev")
      dated = session_call("alice", "dated")
      s = attach("alice")

      for {call, meta} <- [{old, %{}}, {dated, %{"how" => "inbox", "harness" => "codex"}}] do
        {1, _} =
          Hub.repo().update_all(from(c in Call, where: c.id == ^call.id),
            set: [status: "delivered", delivered_at: DateTime.utc_now()]
          )

        Hub.repo().insert!(%Hub.Event{
          call_id: call.id,
          kind: "delivered",
          sender_kind: "system",
          sender_principal: "dispatch",
          meta: meta,
          inserted_at: DateTime.add(DateTime.utc_now(), -200, :second)
        })
      end

      assert delivery(s, old.id) == "delivered, 3 min ago"
      assert delivery(s, dated.id) == "listed in an inbox, 3 min ago"
      # `status` and the other keys keep their values
      {text, false} = call_tool(s, "status", %{"call_id" => dated.id})
      assert %{"status" => "delivered", "call_id" => _, "to" => "dated"} = JSON.decode!(text)

      wait = &Hub.Tools.wait_timeout(%{type: :answer, call_id: &1}, nil)

      assert {:reply, text, false} = wait.(old.id)
      assert text =~ "no answer to call #{old.id} yet (status delivered). It is still open"
      assert {:reply, text, false} = wait.(dated.id)

      assert text =~
               "no answer to call #{dated.id} yet (status delivered, listed in an inbox). It is " <>
                 "still open"

      {text, nil} =
        Hub.Tools.answers_text(%{calls: %{old.id => "old-ev", dated.id => "dated"}, got: %{}})

      assert text =~ "call #{old.id} to old-ev: no answer yet (status delivered), still open"

      assert text =~
               "call #{dated.id} to dated: no answer yet (status delivered, listed in an inbox), " <>
                 "still open"
    end
  end

  test "after giving up, a pull-only caller still finds the answer in inbox" do
    call = session_call("alice", "bob")
    {:ok, _} = Hub.answer(call.id, "bob", "42", dispatch: :none)

    # alice is offline: hand-back retries, and gives up after 50 attempts
    Hub.repo().update_all(from(c in Call, where: c.id == ^call.id), set: [answer_attempts: 50])
    assert :undeliverable = Hub.dispatch(call.id)

    call = call!(call.id)
    assert Hub.gave_up?(call)
    assert call.answer_delivered_at == nil
    assert call.last_error =~ "gave up after 50 attempts"
    assert "answer_undeliverable" in Enum.map(Hub.events(call.id), & &1.kind)
    # nothing is scheduled any more
    assert Hub.sweep() |> Enum.all?(fn {id, _} -> id != call.id end)

    # alice comes back and reads her inbox: the answer is there, and now it is handed back
    a = attach("alice")
    assert {inbox, false} = call_tool(a, "inbox", %{})
    assert %{"answers" => [%{"call_id" => id, "answer" => "42"}]} = Jason.decode!(inbox)
    assert id == call.id
    # the connection marks the batch taken right after writing it
    eventually(fn -> call!(call.id).answer_delivered_at end)
  end

  test "attaching with push re-delivers an answer the hub had given up on" do
    call = session_call("alice", "bob")
    {:ok, _} = Hub.answer(call.id, "bob", "42", dispatch: :none)
    Hub.repo().update_all(from(c in Call, where: c.id == ^call.id), set: [answer_attempts: 50])
    assert :undeliverable = Hub.dispatch(call.id)

    a = attach("alice", push: true)
    assert %{"meta" => %{"kind" => "answer", "call_id" => cid}} = await_event(a)
    assert cid == to_string(call.id)
    eventually(fn -> call!(call.id).answer_delivered_at end)
  end

  test "a push whose socket write fails is not counted as delivered" do
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
    assert attach("bob", push: true)
    [{conn, _}] = Registry.lookup(Hub.Presence, "bob")

    # Swap the connection's socket for a closed one: the next write fails.
    {:ok, dead} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [:binary, active: false])

    :gen_tcp.close(dead)
    :sys.replace_state(conn, &%{&1 | sock: dead})

    {:ok, call} =
      Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "q"}, dispatch: :none)

    ref = Process.monitor(conn)
    assert :retry = Hub.dispatch(call.id)
    call = call!(call.id)
    assert call.status == "pending"
    assert call.last_error =~ "bob is not connected"

    # the connection ends, so bob no longer counts as online
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    eventually(fn -> not Hub.Presence.online?("bob") end)
  end

  test "a request refused while the call closed concurrently does not crash the dispatcher" do
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})

    # the caller gives up while the request is on its way, then the peer refuses it: the
    # dispatcher's "not delivered" close then finds the call already closed
    call =
      ask_peer(fn _host, %{"call_id" => id} ->
        {:ok, _} = Hub.cancel(id, "alice", "caller gave up meanwhile")
        {:ok, %{"accepted" => false, "error" => "it refuses"}}
      end)

    assert Hub.dispatch(call.id) in [:noop, :answer_delivered, :retry]
    call = call!(call.id)
    assert call.status == "cancelled"
    assert call.answer == "caller gave up meanwhile"
    assert "not_delivered" in Enum.map(Hub.events(call.id), & &1.kind)
  end

  test "answer hand-back retries end at the call's deadline" do
    call = session_call("alice", "bob")
    {:ok, _} = Hub.answer(call.id, "bob", "42", dispatch: :none)
    past = DateTime.add(DateTime.utc_now(), -5, :second)

    Hub.repo().update_all(from(c in Call, where: c.id == ^call.id),
      set: [deadline_at: past, answer_attempts: 4]
    )

    # alice is offline: before 5 attempts the deadline does not stop it, after that it does
    assert :retry = Hub.dispatch(call.id)
    Hub.repo().update_all(from(c in Call, where: c.id == ^call.id), set: [next_attempt_at: past])
    assert :undeliverable = Hub.dispatch(call.id)
    assert Hub.gave_up?(call!(call.id))
  end

  test "sweep expires overdue calls and hands them back in the same pass" do
    call = session_call("alice", "bob")
    past = DateTime.add(DateTime.utc_now(), -5, :second)
    Hub.repo().update_all(from(c in Call, where: c.id == ^call.id), set: [deadline_at: past])

    Hub.sweep()
    call = call!(call.id)
    assert call.status == "expired"
    # alice is offline: the hand-back was attempted right away (not on the next pass)
    assert call.answer_attempts == 1
  end

  test "the hub sweeps on its own timer" do
    call = session_call("alice", "bob")
    past = DateTime.add(DateTime.utc_now(), -5, :second)
    Hub.repo().update_all(from(c in Call, where: c.id == ^call.id), set: [deadline_at: past])
    assert call!(call.id).status == "pending"

    sweeper =
      start_supervised!(
        Supervisor.child_spec({Hub.Sweeper, interval_ms: 20}, restart: :temporary)
      )

    eventually(fn -> call!(call.id).status == "expired" end)
    # stopped between sweeps: a shutdown kill mid-sweep would drop the sandbox connection
    GenServer.stop(sweeper)
  end

  test "a sweeper survives a failing sweep" do
    put_hub_env(repo: :no_such_repo)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        pid = start_supervised!({Hub.Sweeper, interval_ms: 10})
        :erlang.trace(pid, true, [:receive])

        # a third :sweep arrives only after the second one was handled (and failed)
        for _ <- 1..3, do: assert_receive({:trace, ^pid, :receive, :sweep}, 5_000)
        :erlang.trace(pid, false, [:receive])
        assert Process.whereis(Hub.Sweeper) == pid
      end)

    # several sweeps ran and failed, all in the same process
    assert length(String.split(log, "hub sweep failed")) > 2
  end

  test "answer and cancel without a call id are refused plainly" do
    a = attach("alice")
    assert {"call_id is required (a number)", true} = call_tool(a, "answer", %{"text" => "x"})
    assert {"call_id is required (a number)", true} = call_tool(a, "cancel", %{})
  end

  test "the open-call limit and the size limit are enforced" do
    put_hub_env(max_open_calls: 2)
    {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
    a = attach("alice")
    assert {_, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "1"})
    assert {_, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "2"})

    assert {"too many open calls from alice (2); wait for answers first" <> _, true} =
             call_tool(a, "ask", %{"to" => "bob", "request" => "3"})

    put_hub_env(max_open_calls: 20)
    big = String.duplicate("x", 200_001)

    assert {"message too large" <> _, true} =
             call_tool(a, "ask", %{"to" => "bob", "request" => big})

    [first | _] = Hub.repo().all(from c in Call, where: c.from_name == "alice", order_by: c.id)
    b = attach("bob")

    assert {"message too large" <> _, true} =
             call_tool(b, "answer", %{"call_id" => first.id, "text" => big})
  end

  test "inbox hands out at most about 1 MB per reply; the rest waits for the next call" do
    {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
    body = String.duplicate("y", 199_000)

    for _ <- 1..6,
        do:
          {:ok, _} =
            Hub.call(%{from: %{name: "bob", kind: "session"}, to: "alice", body: body},
              dispatch: :none
            )

    a = attach("alice")
    assert {first, false} = call_tool(a, "inbox", %{})
    first = Jason.decode!(first)
    assert length(first["requests"]) == 5
    assert first["more"] == true
    assert first["note"] =~ "call `inbox` again"

    # open requests stay listed until answered; answering one makes room for the sixth
    [%{"call_id" => id} | _] = first["requests"]
    assert {_, false} = call_tool(a, "answer", %{"call_id" => id, "text" => "ok"})
    assert {second, false} = call_tool(a, "inbox", %{})
    second = Jason.decode!(second)
    assert length(second["requests"]) == 5
    refute second["more"]
  end

  # The test sandbox drops a checkout queued past 2 x queue_target at each queue_interval poll
  # (DBConnection's defaults: 100 ms, every 1 s); the real pool, after seconds of a busy pool.
  # Either way a tool call failed because the database was busy for a moment. 2.5 s covers two
  # polls at the defaults, so this fails every time without the repo's queue settings.
  test "a tool call waits out a database busy for two and a half seconds instead of failing" do
    call = session_call("alice", "bob")
    b = attach("bob")
    # bob's attach re-offers the request in the background; let that finish first
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    test = self()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # Something else holds the (shared, sandboxed) connection: a long transaction.
        holder =
          Task.async(fn ->
            Hub.repo().transaction(fn ->
              send(test, :holding)
              Process.sleep(2_500)
            end)
          end)

        assert_receive :holding
        send(test, {:answer, call_tool(b, "answer", %{"call_id" => call.id, "text" => "42"})})
        Task.await(holder)
      end)

    assert_received {:answer, {_, false}}
    # nothing was dropped on the way, not even the last_seen update
    refute log =~ "could not"
    refute log =~ "failed"
    assert call!(call.id).status == "answered"
  end

  # The connection's own database work (touching last_seen, marking an inbox reply taken, an
  # expired wait's inbox read) runs outside each tool's handling. A database error there must
  # fail that one reply, or only be logged, never take the connection (and every wait on it)
  # down. Temporary triggers and tables make SQLite refuse; they live on the sandbox's one
  # connection and are rolled back with the test.
  # Runs FUN with SQL `on` in force and `off` after, even if FUN fails (the sandbox rolls the
  # DDL back at the end of the test anyway).
  defp with_db(on, off, fun) do
    Hub.repo().query!(on)

    try do
      fun.()
    after
      Hub.repo().query!(off)
    end
  end

  defp refusing_updates(table, fun) do
    with_db(
      "CREATE TEMP TRIGGER refuse_#{table} BEFORE UPDATE ON #{table} " <>
        "BEGIN SELECT RAISE(ABORT, 'refused by the test'); END",
      "DROP TRIGGER temp.refuse_#{table}",
      fun
    )
  end

  # The connection has handled everything sent to it so far (its post-reply work included).
  defp settled(name) do
    [{conn, _}] = Registry.lookup(Hub.Presence, name)
    :sys.get_state(conn)
  end

  test "a database error in the connection's own bookkeeping fails one reply, the connection stays" do
    call = session_call("alice", "bob")
    id = call.id
    b = attach("bob")
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

    {results, log} =
      ExUnit.CaptureLog.with_log(fn ->
        # touching last_seen fails: logged, the call goes on
        touch = refusing_updates("hub_endpoints", fn -> call_tool(b, "whoami", %{}) end)

        # an async tool (agents) cannot read hub_endpoints (a temp table shadows it)
        agents =
          with_db(
            "CREATE TEMP TABLE hub_endpoints (id INTEGER)",
            "DROP TABLE temp.hub_endpoints",
            fn -> call_tool(b, "agents", %{}) end
          )

        # marking the reply taken fails: the reply still arrives
        first =
          refusing_updates("hub_calls", fn ->
            reply = call_tool(b, "inbox", %{})
            settled("bob")
            reply
          end)

        # still pending, so listed again; this time it is taken, and the next inbox waits
        again = call_tool(b, "inbox", %{})
        settled("bob")

        # an inbox wait expires while hub_calls cannot be read (a temp table shadows it)
        wait = tool(b, "inbox", %{"wait_seconds" => 1})
        await_waiting_conn("bob")

        expired =
          with_db("CREATE TEMP TABLE hub_calls (id INTEGER)", "DROP TABLE temp.hub_calls", fn ->
            await_result(b, wait)
          end)

        {touch, agents, first, again, expired}
      end)

    {touch, agents, first, again, expired} = results
    assert {whoami, false} = touch
    assert Jason.decode!(whoami)["name"] == "bob"
    assert log =~ "hub could not record last_seen for bob"
    assert agents == {"hub error handling agents; retry in a minute", true}
    assert log =~ "hub tool agents failed"
    assert {first, false} = first
    assert [%{"call_id" => ^id}] = Jason.decode!(first)["requests"]
    assert expired == {"hub error handling inbox; retry in a minute", true}
    assert log =~ "hub tool inbox failed"
    assert log =~ "hub could not mark an inbox reply as taken"

    # the failed mark left the request pending
    assert {again, false} = again
    assert [%{"call_id" => ^id, "status" => "pending"}] = Jason.decode!(again)["requests"]
    # and the same connection still works
    assert {_, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "42"})
    assert call!(id).status == "answered"
  end

  test "an error a busy database caused is marked retry; a refusal of the request is not" do
    b = attach("bob")

    busy =
      ExUnit.CaptureLog.with_log(fn ->
        with_db(
          "CREATE TEMP TABLE hub_endpoints (id INTEGER)",
          "DROP TABLE temp.hub_endpoints",
          fn ->
            ref = tool(b, "agents", %{})
            recv_result(b, ref)
          end
        )
      end)
      |> elem(0)

    assert %{
             "is_error" => true,
             "retry" => true,
             "text" => "hub error handling agents; retry in a minute"
           } =
             busy

    ref = tool(b, "answer", %{"text" => "x"})
    refused = recv_result(b, ref)
    assert refused["is_error"] == true
    refute Map.has_key?(refused, "retry")
  end

  defp recv_result(sock, ref) do
    case recv(sock) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> r
      _other -> recv_result(sock, ref)
    end
  end

  defp await_waiting_conn(name) do
    eventually(fn ->
      case Registry.lookup(Hub.Presence, name) do
        [{conn, _}] -> map_size(:sys.get_state(conn).waits) == 1
        _ -> false
      end
    end)
  end

  # A connection that waits on a busy database reaches an offer only after the dispatcher
  # gave up on it (counted as not delivered, retried). It must drop that offer then, or the
  # agent would get the request twice: once late, once from the retry.
  describe "an offer the connection reaches after its deadline" do
    setup do
      put_hub_env(offer_timeout_ms: 100)
      :ok
    end

    # Call ids of every event that arrives until the socket is quiet for a second.
    defp drain(sock, ids) do
      case recv(sock, 1_000) do
        %{"type" => "event", "meta" => %{"call_id" => id}} -> drain(sock, [id | ids])
        %{} -> drain(sock, ids)
        {:error, reason} when reason in [:timeout, :closed] -> ids
      end
    end

    defp later, do: DateTime.add(DateTime.utc_now(), 600, :second)

    # Holds the connection of `name` (as a database wait would) while `fun` runs.
    defp held(name, fun) do
      [{conn, _}] = Registry.lookup(Hub.Presence, name)
      :sys.suspend(conn)

      try do
        fun.()
      after
        :sys.resume(conn)

        try do
          :sys.get_state(conn)
        catch
          :exit, _ -> :ok
        end
      end
    end

    test "is not pushed late; the retry is the one delivery" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob", push: true)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "q"},
          dispatch: :none
        )

      assert :retry = held("bob", fn -> Hub.dispatch(call.id) end)
      assert {:error, :timeout} = recv(b, 300)
      assert call!(call.id).status == "pending"
      assert call!(call.id).last_error =~ "bob is not connected or did not take it in time"

      # the retry, without waiting out its backoff
      assert :delivered = Hub.dispatch(call.id, later())
      cid = to_string(call.id)
      assert %{"meta" => %{"kind" => "request", "call_id" => ^cid}} = await_event(b)
      assert {:error, :timeout} = recv(b, 300)
    end

    test "a stalled connection does not make the name's next connection drop it" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b1 = attach("bob", push: true)
      b2 = attach("bob", push: true)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "q"},
          dispatch: :none
        )

      # the connection offered first is the one held
      [{first, _}, {_second, _}] = Registry.lookup(Hub.Presence, "bob")
      :sys.suspend(first)

      try do
        assert Hub.Presence.offer("bob", Hub.Adapter.Session.request_event(call)) == 1
      after
        :sys.resume(first)
        :sys.get_state(first)
      end

      # the idle one pushed it; the stalled one dropped it as late
      cid = to_string(call.id)
      got = for sock <- [b1, b2], do: recv(sock, 300)
      assert [%{"meta" => %{"call_id" => ^cid}}] = Enum.filter(got, &is_map/1)
      assert [{:error, :timeout}] = Enum.reject(got, &is_map/1)
    end

    # The check passes in time, then the write itself blocks: the client is slow to read and
    # the socket's buffers are full. The caller must not count as "not delivered" an event the
    # client then gets, or the retry delivers it a second time.
    test "a write that starts in time but blocks is not delivered twice" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob", push: true)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      body = String.duplicate("x", 199_000)

      # bob reads nothing until a dispatch has been held 1.5 s by its write (longer than the old
      # 1 s grace, well short of the socket's 5 s send timeout), then everything. Timed from
      # that dispatch's start, not from a fixed point: a slow start of the dispatches would
      # otherwise eat into the 5 s.
      reader =
        Task.async(fn ->
          quiet = fn quiet ->
            receive do
              :dispatching -> quiet.(quiet)
            after
              1_500 -> :ok
            end
          end

          receive(do: (:dispatching -> quiet.(quiet)))
          drain(b, [])
        end)

      # big requests until one dispatch is held by a blocked write
      slow =
        Enum.reduce_while(1..60, nil, fn _, nil ->
          {:ok, call} =
            Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: body},
              dispatch: :none
            )

          send(reader.pid, :dispatching)
          {us, result} = :timer.tc(fn -> Hub.dispatch(call.id) end)
          if us >= 1_000_000, do: {:halt, {call.id, result}}, else: {:cont, nil}
        end)

      assert {slow_id, result} = slow || flunk("no dispatch was held 1 s by a blocked write")
      ids = Task.await(reader, 30_000)

      # counted as delivered, since bob got it; a retry would have sent it again
      assert result == :delivered
      assert Enum.frequencies(ids)[to_string(slow_id)] == 1
      assert Enum.all?(Enum.frequencies(ids), fn {_, n} -> n == 1 end)
    end

    test "does not end a waiting inbox late; the wait stays and takes the retry" do
      call = session_call("alice", "bob")
      b = attach("bob")
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      assert {_, false} = call_tool(b, "inbox", %{})
      settled("bob")

      ref = tool(b, "inbox", %{"wait_seconds" => 30})
      await_waiting_conn("bob")
      {:ok, _} = Hub.answer(call.id, "bob", "42", dispatch: :none)

      {:ok, ask} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "again"},
          dispatch: :none
        )

      assert :retry = held("bob", fn -> Hub.dispatch(ask.id) end)
      assert {:error, :timeout} = recv(b, 300)
      [{conn, _}] = Registry.lookup(Hub.Presence, "bob")
      assert map_size(:sys.get_state(conn).waits) == 1

      assert :delivered = Hub.dispatch(ask.id, later())
      assert {text, false} = await_result(b, ref)
      id = ask.id
      assert [%{"call_id" => ^id}] = Jason.decode!(text)["requests"]
    end

    test "is dropped when the wait's own database read runs past the deadline" do
      call = session_call("alice", "bob")
      b = attach("bob")
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      # take the pending request first, so the next inbox waits
      assert {_, false} = call_tool(b, "inbox", %{})
      settled("bob")
      ref = tool(b, "inbox", %{"wait_seconds" => 30})
      await_waiting_conn("bob")
      test = self()

      # The offer reaches the connection in time; its read of the call then waits on the
      # (shared, sandboxed) database connection, held elsewhere past the deadline.
      holder =
        Task.async(fn ->
          Hub.repo().transaction(fn ->
            send(test, :holding)
            Process.sleep(500)
          end)
        end)

      try do
        assert_receive :holding, 2_000
        assert Hub.Presence.offer("bob", Hub.Adapter.Session.request_event(call)) == 0
        Task.await(holder)
      after
        Task.shutdown(holder, :brutal_kill)
      end

      assert {:error, :timeout} = recv(b, 300)

      # the wait is still there and takes the next offer (with time to spare for its read)
      put_hub_env(offer_timeout_ms: 5_000)
      assert Hub.Presence.offer("bob", Hub.Adapter.Session.request_event(call)) == 1
      assert {text, false} = await_result(b, ref)
      id = call.id
      assert [%{"call_id" => ^id}] = Jason.decode!(text)["requests"]
    end
  end

  test "inbox answers are handed back only if the reply reached the client" do
    call = session_call("alice", "bob")
    {:ok, _} = Hub.answer(call.id, "bob", "42", dispatch: :none)
    a = attach("alice")
    [{conn, _}] = Registry.lookup(Hub.Presence, "alice")

    # The connection's next write fails (its socket is swapped for a closed one).
    {:ok, dead} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [:binary, active: false])

    :gen_tcp.close(dead)
    :sys.replace_state(conn, &%{&1 | sock: dead})

    ref = Process.monitor(conn)
    send_line(a, %{"type" => "tool", "ref" => "1", "name" => "inbox", "args" => %{}})
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    refute call!(call.id).answer_delivered_at

    # a reader that does get the reply takes it
    b = attach("alice")
    assert {inbox, false} = call_tool(b, "inbox", %{})
    assert %{"answers" => [%{"answer" => "42"}]} = Jason.decode!(inbox)
    # marked by the connection once the reply is written
    eventually(fn -> call!(call.id).answer_delivered_at != nil end)
  end

  test "an answer is marked handed back once, even if two readers race" do
    call = session_call("alice", "bob")
    {:ok, _} = Hub.answer(call.id, "bob", "42", dispatch: :none)
    batch = Hub.inbox("alice")
    :ok = Hub.taken(batch)
    :ok = Hub.taken(batch)

    assert ["answer_delivered"] =
             for(e <- Hub.events(call.id), e.kind == "answer_delivered", do: e.kind)
  end

  test "answers are listed before requests when a batch is cut" do
    {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
    big = String.duplicate("q", 199_000)

    {:ok, mine} =
      Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "small"},
        dispatch: :none
      )

    {:ok, _} = Hub.answer(mine.id, "bob", big, dispatch: :none)

    for _ <- 1..5,
        do:
          {:ok, _} =
            Hub.call(%{from: %{name: "bob", kind: "session"}, to: "alice", body: big},
              dispatch: :none
            )

    %{answers: [answer], requests: requests, more: true} = Hub.inbox("alice")
    assert answer.id == mine.id
    assert length(requests) == 4
  end

  test "orphaned hub jobs are reconciled once per boot, never on a restart of the hub tree" do
    put_hub_env(reconcile_on_boot: true)
    was = :persistent_term.get({Hub, :reconciled}, false)
    on_exit(fn -> :persistent_term.put({Hub, :reconciled}, was) end)

    {:ok, job} =
      Oban.insert(Hub.Workers.AmpTurn.new(%{call_id: 999_999, mode: "request", n: 0}))

    Hub.repo().update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])
    state = fn -> Hub.repo().get!(Oban.Job, job.id).state end

    # the tree restarts while Oban runs: an executing job is live, so it is left alone
    :persistent_term.put({Hub, :reconciled}, true)
    assert :ignore = Hub.Supervisor.reconcile()
    assert state.() == "executing"

    # the tree's init never reconciles, not even on a first start: its `:reconcile` child
    # does, once `Hub.Socket` listens (a second hub fails there first)
    :persistent_term.put({Hub, :reconciled}, false)
    assert {:ok, _} = Hub.Supervisor.init([])
    assert state.() == "executing"

    # first start in this VM, but the reconcile fails (the database is not there): not
    # marked done, so the next start tries again
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.put(old, :repo, :no_such_repo))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        try do
          assert :ignore = Hub.Supervisor.reconcile()
        after
          Application.put_env(:hub, :hub, old)
        end
      end)

    assert log =~ "hub reconcile failed"
    refute :persistent_term.get({Hub, :reconciled}, false)
    assert state.() == "executing"

    ExUnit.CaptureLog.capture_log(fn -> assert :ignore = Hub.Supervisor.reconcile() end)
    assert state.() == "discarded"
    assert :persistent_term.get({Hub, :reconciled}, false)
  end

  test "an adapter's invalid changeset becomes its errors, never its changes" do
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})

    call =
      ask_peer(
        fn _host, %{"body" => body} ->
          cs =
            Ecto.Changeset.change(%Hub.Call{}, body: body)
            |> Ecto.Changeset.add_error(:body, "is too long", count: 10)

          raise Ecto.InvalidChangesetError, action: :insert, changeset: cs
        end,
        "secret body"
      )

    assert :retry = Hub.dispatch(call.id)
    last_error = call!(call.id).last_error
    assert last_error == "invalid Call: body is too long"
    refute last_error =~ "secret body"
  end

  test "an adapter's exit keeps what failed and where, never the call's message" do
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})

    # what a timed-out GenServer call to a peer's Rex client exits with: its message, body
    # included
    call =
      ask_peer(
        fn _host, payload ->
          exit({:timeout, {GenServer, :call, [self(), {:perform, payload}, 5000]}})
        end,
        "secret body"
      )

    assert :retry = Hub.dispatch(call.id)
    assert call!(call.id).last_error == "exit: timeout in GenServer.call/3"

    assert Hub.exit_text({%RuntimeError{message: "secret body"}, []}) == "crashed: RuntimeError"
    assert Hub.exit_text({:shutdown, %{"body" => "secret body"}}) == "shutdown"
    assert Hub.exit_text({"secret body"}) == "abnormal exit"
  end

  test "mix hub.call prints event bodies without terminal escapes" do
    event = %Hub.Event{
      inserted_at: ~U[2026-11-12 10:00:00Z],
      kind: "answer_returned",
      sender_kind: "system",
      sender_principal: "dispatch",
      body: "blocked \e[2J\e]0;owned\a now"
    }

    line = Mix.Tasks.Hub.Call.event_line(event)
    refute line =~ "\e"
    refute line =~ "\a"
    assert line =~ "answer_returned  system/dispatch  blocked [2J]0;owned now"
  end

  # Each delivery reports itself to the test and returns what the test tells it: `@accepted`
  # delivers, `@busy` is retried.
  defp hold_delivery(_host, _payload) do
    send(:lease_test, {:delivering, self()})

    receive do
      {:go, result} -> result
    after
      5_000 -> {:error, %{code: "timeout", message: "test gave no result"}}
    end
  end

  @accepted {:ok, %{"accepted" => true}}
  @busy {:error, %{code: "timeout", message: "busy"}}

  test "a wake while a dispatcher holds the call does not deliver it twice; it re-arms after" do
    Process.register(self(), :lease_test)
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
    call = ask_peer(&hold_delivery/2)

    first = Task.async(fn -> Hub.dispatch(call.id) end)
    assert_receive {:delivering, holder}, 2_000
    holder_task = first.pid

    # the endpoint comes online while its delivery is in flight: no second delivery; the
    # holder's slot carries the wake instead
    Hub.wake("worker@far")
    assert [{_, ^holder_task, true, false}] = :ets.lookup(Hub.Leases, call.id)
    refute_receive {:delivering, _}, 300

    # the held delivery fails; the wake is honoured now, not after the backoff
    send(holder, {:go, @busy})
    assert :retry = Task.await(first)
    assert_receive {:delivering, again}, 2_000
    send(again, {:go, @accepted})
    eventually(fn -> call!(call.id).status == "delivered" end)
  end

  test "a slot left by a dispatcher that died does not hold the call back" do
    Process.register(self(), :lease_test)
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
    call = ask_peer(&hold_delivery/2)

    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    :ets.insert(Hub.Leases, {call.id, dead, false, false})

    # the wake clears the dead holder's slot and delivers now
    Hub.wake("worker@far")
    assert_receive {:delivering, holder}, 2_000
    send(holder, {:go, @accepted})
    eventually(fn -> call!(call.id).status == "delivered" end)
    eventually(fn -> :ets.lookup(Hub.Leases, call.id) == [] end)
  end

  test "terminal output of hub.calls, hub.endpoints and hub.call has no control characters" do
    nasty = "a\e[2J\u0085b\u202Ec"

    call = %Call{id: 1, from_name: "x", to_name: "y", hop: 1, status: "pending", body: nasty}
    assert List.last(Mix.Tasks.Hub.Calls.row(call)) == "a[2Jbc"

    endpoint = %{name: "n", kind: "session", host: "h", description: nasty}
    assert List.last(Mix.Tasks.Hub.Endpoints.row(endpoint)) == "a[2Jbc"

    json = Mix.Tasks.Hub.Call.call_json(%{call | answer: nasty, last_error: nasty})
    refute json =~ "\\u001b"
    refute json =~ "\u0085"
    refute json =~ "\u202E"
  end

  test "a request that cannot be delivered is handed back in the same dispatch" do
    a = attach("alice", push: true)

    call =
      ask_peer(fn _host, _payload -> {:ok, %{"accepted" => false, "error" => "refused"}} end)

    assert :answer_delivered = Hub.dispatch(call.id)
    assert %{status: "failed", answer: "not delivered: refused by far: refused"} = call!(call.id)
    assert %{"meta" => %{"kind" => "answer"}} = await_event(a)
    assert :ets.lookup(Hub.Leases, call.id) == []
  end

  test "an expired dispatch lease lets another dispatcher claim the call" do
    call = session_call("alice", "bob")
    now = DateTime.utc_now()

    # A dispatcher claimed it (lease 120 s) and died; nobody else may take it meanwhile.
    Hub.repo().update_all(from(c in Call, where: c.id == ^call.id),
      set: [next_attempt_at: DateTime.add(now, 120, :second)]
    )

    assert :noop = Hub.dispatch(call.id, now)
    # After the lease, the sweep (or anyone) claims it again.
    assert :retry = Hub.dispatch(call.id, DateTime.add(now, 121, :second))
    assert call!(call.id).attempts == 1
  end

  # Rows recorded before the hub lost a kind (`to_kind` or `from_kind` "agent", see
  # `Hub.Call`), written directly as they are in such a database: nothing is retried until
  # the deadline.
  describe "a call of a kind this hub no longer has" do
    defp old_row(attrs) do
      now = DateTime.utc_now()

      Hub.repo().insert!(
        struct(
          Call,
          Map.merge(
            %{
              body: "x",
              hop: 1,
              status: "pending",
              next_attempt_at: DateTime.add(now, -1, :second),
              deadline_at: DateTime.add(now, 3600, :second)
            },
            attrs
          )
        )
      )
    end

    defp hours_on, do: DateTime.add(DateTime.utc_now(), 7200, :second)

    test "a request to it fails once and is handed back to its caller" do
      a = attach("alice", push: true)

      call =
        old_row(%{from_name: "alice", from_kind: "session", to_name: "seo", to_kind: "agent"})

      assert :answer_delivered = Hub.dispatch(call.id)

      assert %{
               status: "failed",
               answer: "not delivered: no endpoint of this kind on this hub",
               next_attempt_at: nil
             } = call!(call.id)

      assert call!(call.id).answer_delivered_at
      assert %{"meta" => %{"kind" => "answer"}} = await_event(a)

      # no retry left: neither a dispatch nor a later sweep touches it again
      assert :noop = Hub.dispatch(call.id, hours_on())
      Hub.sweep(hours_on())
      kinds = Enum.map(Hub.events(call.id), & &1.kind)
      assert Enum.count(kinds, &(&1 == "not_delivered")) == 1
      assert Enum.count(kinds, &(&1 == "answer_delivered")) == 1
    end

    test "an answer owed to it settles at once" do
      now = DateTime.utc_now()

      call =
        old_row(%{
          from_name: "seo",
          from_kind: "agent",
          to_name: "bob",
          to_kind: "session",
          status: "answered",
          answer: "42",
          answer_from: "bob",
          answered_at: now
        })

      assert :answer_delivered = Hub.dispatch(call.id)
      call = call!(call.id)
      assert call.answer_delivered_at
      assert {call.answer_attempts, call.next_attempt_at} == {0, nil}
      refute Hub.gave_up?(call)

      assert :noop = Hub.dispatch(call.id, hours_on())
      Hub.sweep(hours_on())
      assert Enum.count(Hub.events(call.id), &(&1.kind == "answer_delivered")) == 1
    end
  end
end
