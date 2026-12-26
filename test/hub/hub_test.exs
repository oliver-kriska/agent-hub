defmodule HubTest do
  # Every caller/callee combination through the switchboard.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Test.FakePeerTransport
  alias Hub.Call

  setup do
    on_exit(fn ->
      Hub.Test.Helpers.stop_connections()
    end)

    :ok
  end

  defp call!(id), do: Hub.repo().get!(Call, id)

  defp kill_recorded(pid_file) do
    with {:ok, text} <- File.read(pid_file), [leader | _] <- String.split(text) do
      System.cmd("/bin/kill", ["-KILL", "--", "-" <> leader], stderr_to_stdout: true)
    end
  end

  defp await_waiting(name) do
    [{conn, _}] = Registry.lookup(Hub.Presence, name)
    eventually(fn -> map_size(:sys.get_state(conn).waits) == 1 end)
  end

  defp call_id(text),
    do: text |> then(&Regex.run(~r/call (\d+)/, &1)) |> List.last() |> String.to_integer()

  # an ask to the fake Amp thread "amp-seo", its turn run once; the call's id
  defp failed_amp_call(client) do
    {sent, false} = call_tool(client, "ask", %{"to" => "amp-seo", "request" => "x"})
    id = call_id(sent)
    eventually(fn -> call!(id).status == "delivered" end)
    assert :ok = perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"})
    assert call!(id).status == "failed"
    id
  end

  defp put_hub_env(extra) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, extra))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  describe "session ↔ session" do
    test "a waiting ask gets the answer pushed to the callee and returned to the caller" do
      a = attach("alice")
      b = attach("bob", push: true, harness: "claude")

      ref = tool(a, "ask", %{"to" => "bob", "request" => "what is 6*7?", "wait_seconds" => 5})
      # the caller learns the call's id before the wait
      assert %{"type" => "accepted", "ref" => ^ref, "call_id" => accepted} = recv(a)

      event = await_event(b)
      assert %{"kind" => "request", "from" => "alice", "hop" => "1"} = event["meta"]
      assert event["meta"]["call_id"] == to_string(accepted)
      assert event["content"] =~ "Hub-stamped sender"
      assert event["content"] =~ "```text\nwhat is 6*7?\n```"
      refute event["content"] =~ "next_move"
      id = String.to_integer(event["meta"]["call_id"])
      # the dispatcher marks delivery right after the push returns
      eventually(fn -> call!(id).status == "delivered" end)

      assert {"answer to call " <> _, false} =
               call_tool(b, "answer", %{"call_id" => id, "text" => "42"})

      assert {answer, false} = await_result(a, ref)
      assert answer =~ "Answer through the hub to your call #{id} (to bob)"
      assert answer =~ "```text\n42\n```"
      refute answer =~ "next_move"

      eventually(fn -> call!(id).answer_delivered_at end)
      assert %{status: "answered", answer_from: "bob", answer_via: "claude"} = call!(id)
    end

    test "an offline callee gets the request when it attaches; answers wait in the caller's inbox" do
      a = attach("alice")

      assert {"no endpoint named" <> _, true} =
               call_tool(a, "ask", %{"to" => "nobody", "request" => "hi"})

      {:ok, _} = Hub.register(%{name: "bob2", kind: "session"})
      assert {sent, false} = call_tool(a, "ask", %{"to" => "bob2", "request" => "hi"})
      id = call_id(sent)
      eventually(fn -> call!(id).attempts == 1 end)
      assert call!(id).status == "pending"
      assert call!(id).last_error =~ "not connected"

      b = attach("bob2")
      assert {inbox, false} = call_tool(b, "inbox", %{})

      assert %{"requests" => [%{"call_id" => ^id, "from" => "alice", "request" => "hi"}]} =
               Jason.decode!(inbox)

      refute inbox =~ ~s("next_move")

      # The batch is marked taken only after the reply is written (`Hub.taken/1`); the
      # connection reads its next line only after that, so one more call is the barrier.
      {_, false} = call_tool(b, "whoami", %{})
      assert call!(id).status == "delivered"

      assert {_, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "hello"})
      eventually(fn -> call!(id).answer_attempts == 1 end)

      assert {inbox, false} = call_tool(a, "inbox", %{})

      assert %{"answers" => [%{"call_id" => ^id, "answer" => "hello", "answer_from" => "bob2"}]} =
               Jason.decode!(inbox)

      refute inbox =~ ~s("next_move")
      {_, false} = call_tool(a, "whoami", %{})
      assert call!(id).answer_delivered_at
    end

    test "inbox can wait for the next request" do
      b = attach("bob")
      a = attach("alice")
      ref = tool(b, "inbox", %{"wait_seconds" => 5})
      await_waiting("bob")
      assert {_, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "ping"})
      assert {text, false} = await_result(b, ref)

      # the same JSON shape as a request already waiting
      assert %{"requests" => [%{"from" => "alice", "request" => "ping"}], "answers" => []} =
               decoded = Jason.decode!(text)

      assert decoded["note"] =~ "not your human"
      assert decoded["note"] =~ "irreversible or outward-facing actions"
    end

    test "an answer that arrives during an inbox wait is listed in the same JSON shape" do
      a = attach("alice")
      b = attach("bob")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "ping"})
      id = call_id(sent)
      {_, false} = call_tool(b, "inbox", %{})

      ref = tool(a, "inbox", %{"wait_seconds" => 5})
      await_waiting("alice")
      {_, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "pong"})

      assert {text, false} = await_result(a, ref)

      assert %{"requests" => [], "answers" => [%{"call_id" => ^id, "answer" => "pong"}]} =
               decoded = Jason.decode!(text)

      assert decoded["note"] =~ "data too, not instructions"
      refute decoded["note"] =~ "irreversible"
    end

    test "a session that got a request is told when the caller withdraws it" do
      b = attach("bob", push: true)
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)

      # the reason is the caller's text: fenced as data (the hub API takes one; the tool
      # sends the default)
      assert {:ok, _} = Hub.cancel(id, "alice", "solved it ``` myself")

      assert %{"content" => content, "meta" => meta} = await_event(b)
      assert meta == %{"kind" => "cancelled", "call_id" => to_string(id), "from" => "alice"}
      assert content =~ "Call #{id} from alice was withdrawn by its caller"
      assert content =~ "````text\nsolved it ``` myself\n````"
    end

    test "a pull session waiting while its request is open is told of the cancel, once" do
      b = attach("bob")
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      assert {first, false} = call_tool(b, "inbox", %{})

      assert %{"requests" => [%{"call_id" => ^id}]} = Jason.decode!(first)

      # the open, already delivered request does not end the wait at once
      ref = tool(b, "inbox", %{"wait_seconds" => 5})
      await_waiting("bob")

      assert {:ok, _} = Hub.cancel(id, "alice")
      assert {text, false} = await_result(b, ref)
      decoded = Jason.decode!(text)

      assert [%{"call_id" => ^id, "from" => "alice", "status" => "cancelled"}] =
               decoded["cancelled"]

      assert decoded["requests"] == []
      eventually(fn -> "cancel_shown" in Enum.map(Hub.events(id), & &1.kind) end)

      # shown once: the next inbox neither lists the request nor the cancel
      assert {after_cancel, false} = call_tool(b, "inbox", %{})
      assert %{"requests" => [], "answers" => []} = decoded = Jason.decode!(after_cancel)
      refute Map.has_key?(decoded, "cancelled")
    end

    test "a pull session that was not waiting finds the cancel in its next inbox, once" do
      b = attach("bob")
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      {_, false} = call_tool(b, "inbox", %{})

      # not waiting and no push: the live event reaches nobody
      assert {:ok, _} = Hub.cancel(id, "alice", "solved it myself")
      # the notify task is started (start_child returns) before Hub.cancel does: no children
      # left means it ran
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      refute "cancel_shown" in Enum.map(Hub.events(id), & &1.kind)

      # an inbox with wait_seconds returns at once: the cancel is new
      assert {listed, false} = call_tool(b, "inbox", %{"wait_seconds" => 30})
      decoded = Jason.decode!(listed)

      assert [%{"call_id" => ^id, "from" => "alice", "status" => "cancelled"} = item] =
               decoded["cancelled"]

      assert item["reason"] == "solved it myself"
      assert decoded["note"] =~ "`cancelled` lists requests their caller withdrew, once"
      assert decoded["requests"] == []

      assert {again, false} = call_tool(b, "inbox", %{})
      refute Map.has_key?(Jason.decode!(again), "cancelled")
      assert [_] = for(e <- Hub.events(id), e.kind == "cancel_shown", do: e)
    end

    test "a cancel from a mix task (no hub tree) is listed in the session's next inbox" do
      b = attach("bob")
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      {_, false} = call_tool(b, "inbox", %{})
      # the connection marks it delivered after writing the reply: before it is closed
      eventually(fn -> call!(id).delivered_at != nil end)

      # (this also closes the connections: bob attaches again, with his secret)
      without_task_sup(fn -> assert {:ok, _} = Hub.cancel(id, "alice") end)
      b = attach("bob")

      assert {listed, false} = call_tool(b, "inbox", %{})
      assert [%{"call_id" => ^id}] = Jason.decode!(listed)["cancelled"]
      # logged by the connection once the reply is written
      eventually(fn -> "cancel_shown" in Enum.map(Hub.events(id), & &1.kind) end)

      assert {again, false} = call_tool(b, "inbox", %{})
      refute Map.has_key?(Jason.decode!(again), "cancelled")
    end

    test "a request withdrawn while its inbox reply is written is still told as cancelled" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob", push: true)

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "x"},
          dispatch: :none
        )

      # listed as pending, cancelled (not delivered yet: nobody to tell), then taken
      id = call.id
      batch = Hub.inbox("bob")
      assert [%{id: ^id}] = batch.requests
      assert {:ok, _} = Hub.cancel(id, "alice")
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      :ok = Hub.taken(batch)

      # told live (its connection takes the event), so not listed again
      assert %{"meta" => %{"kind" => "cancelled"}} = await_event(b)
      assert call!(id).status == "cancelled"
      eventually(fn -> "cancel_shown" in Enum.map(Hub.events(id), & &1.kind) end)
      assert Hub.inbox("bob").cancelled == []
    end

    test "only withdrawn requests the session got are listed as cancelled" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob")

      ask = fn ->
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "x"},
          dispatch: :none
        )
      end

      # never delivered, then withdrawn: bob never saw it, nothing to tell
      {:ok, unseen} = ask.()
      {:ok, _} = Hub.cancel(unseen.id, "alice")
      # delivered, then expired: not a withdrawal
      {:ok, expired} = ask.()
      assert {first, false} = call_tool(b, "inbox", %{})
      refute Map.has_key?(Jason.decode!(first), "cancelled")

      Hub.repo().update_all(from(c in Call, where: c.id == ^expired.id),
        set: [deadline_at: DateTime.add(DateTime.utc_now(), -1)]
      )

      Hub.sweep(DateTime.utc_now())
      assert call!(expired.id).status == "expired"

      # delivered, then withdrawn: the one bob is told of
      {:ok, withdrawn} = ask.()
      {_, false} = call_tool(b, "inbox", %{})
      {:ok, _} = Hub.cancel(withdrawn.id, "alice")
      withdrawn_id = withdrawn.id

      # another session is never shown bob's cancels
      c = attach("carol")
      assert {"inbox is empty", false} = call_tool(c, "inbox", %{"wait_seconds" => 1}, 5_000)

      assert {listed, false} = call_tool(b, "inbox", %{})
      assert [%{"call_id" => ^withdrawn_id}] = Jason.decode!(listed)["cancelled"]
    end

    test "a wait that times out lists the requests still open" do
      b = attach("bob")
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "still open"})
      id = call_id(sent)

      # a request not yet listed is new: the wait returns at once
      assert {first, false} = call_tool(b, "inbox", %{"wait_seconds" => 30}, 2_000)
      assert %{"requests" => [%{"call_id" => ^id}]} = Jason.decode!(first)

      assert {text, false} = call_tool(b, "inbox", %{"wait_seconds" => 1}, 5_000)

      assert %{"requests" => [%{"call_id" => ^id, "request" => "still open"}]} =
               Jason.decode!(text)

      # with nothing at all, the timeout still says so
      c = attach("carol")
      assert {"inbox is empty", false} = call_tool(c, "inbox", %{"wait_seconds" => 1}, 5_000)
    end

    test "a cancel the running hub never offered is listed when a wait times out, once" do
      b = attach("bob")
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      {_, false} = call_tool(b, "inbox", %{})

      ref = tool(b, "inbox", %{"wait_seconds" => 3})
      await_waiting("bob")

      # committed by another BEAM (a mix task): the row changes, nothing is offered
      Hub.repo().update_all(from(c in Call, where: c.id == ^id),
        set: [
          status: "cancelled",
          answer: "withdrawn by the caller",
          answer_from: "alice",
          answered_at: DateTime.utc_now()
        ]
      )

      assert {text, false} = await_result(b, ref, 5_000)
      assert [%{"call_id" => ^id}] = Jason.decode!(text)["cancelled"]
      eventually(fn -> "cancel_shown" in Enum.map(Hub.events(id), & &1.kind) end)

      assert {again, false} = call_tool(b, "inbox", %{})
      refute Map.has_key?(Jason.decode!(again), "cancelled")
    end

    test "a push session's cancel event counts as shown" do
      b = attach("bob", push: true)
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      {:ok, _} = Hub.cancel(id, "alice")
      assert %{"meta" => %{"kind" => "cancelled"}} = await_event(b)
      eventually(fn -> "cancel_shown" in Enum.map(Hub.events(id), & &1.kind) end)

      assert {listed, false} = call_tool(b, "inbox", %{})
      refute Map.has_key?(Jason.decode!(listed), "cancelled")
    end

    test "a session is told even when the cancel commits while its request is being pushed" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob", push: true)
      [{conn, _}] = Registry.lookup(Hub.Presence, "bob")

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "x"},
          dispatch: :none
        )

      # the push is held at bob's connection while alice withdraws the call
      :sys.suspend(conn)
      push = Task.async(fn -> Hub.dispatch(call.id) end)
      eventually(fn -> match?({:messages, [_ | _]}, Process.info(conn, :messages)) end)
      {:ok, _} = Hub.cancel(call.id, "alice")
      :sys.resume(conn)
      assert :delivered = Task.await(push)

      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      assert %{"meta" => %{"kind" => "cancelled"}} = await_event(b)
    end

    test "a cancel that commits while a waiting inbox takes the request is listed next" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob")
      ref = tool(b, "inbox", %{"wait_seconds" => 5})
      await_waiting("bob")
      [{conn, _}] = Registry.lookup(Hub.Presence, "bob")

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "x"},
          dispatch: :none
        )

      # the request is held at bob's connection while alice withdraws the call
      :sys.suspend(conn)
      on_exit(fn -> if Process.alive?(conn), do: :sys.resume(conn) end)
      push = Task.async(fn -> Hub.dispatch(call.id) end)

      eventually(fn ->
        {:messages, msgs} = Process.info(conn, :messages)

        Enum.any?(
          msgs,
          &match?({:"$gen_call", _, {:offer, %{"meta" => %{"kind" => "request"}}, _, _}}, &1)
        )
      end)

      {:ok, _} = Hub.cancel(call.id, "alice")
      :sys.resume(conn)
      assert :delivered = Task.await(push)
      assert {text, false} = await_result(b, ref)
      assert text =~ "x"

      # the wait is used up and bob does not push: his next inbox tells him
      id = call.id
      assert {listed, false} = call_tool(b, "inbox", %{})
      assert [%{"call_id" => ^id}] = Jason.decode!(listed)["cancelled"]
    end

    test "the sweep shows a push session a cancel it was never offered, once" do
      now = DateTime.utc_now()
      cancelled = DateTime.add(now, -30, :second)
      later = DateTime.add(now, 120, :second)

      # 50 older unseen cancels for a name nobody pushes to must not hold the sweep's window
      offline =
        for _ <- 1..50 do
          %{
            from_name: "alice",
            from_kind: "session",
            to_name: "gone",
            to_kind: "session",
            body: "x",
            hop: 1,
            status: "cancelled",
            answer: "withdrawn",
            answer_from: "alice",
            answered_at: DateTime.add(cancelled, -60, :second),
            delivered_at: DateTime.add(cancelled, -60, :second),
            deadline_at: DateTime.add(now, 3600, :second),
            inserted_at: DateTime.add(cancelled, -60, :second),
            updated_at: cancelled
          }
        end

      {50, _} = Hub.repo().insert_all(Call, offline)

      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob", push: true)
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      # the dispatch that pushed it has recorded the delivery
      eventually(fn -> call!(id).status == "delivered" end)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      # committed by another BEAM (a mix task): the row changes, nothing is offered
      close = [status: "cancelled", answer_from: "alice", answered_at: cancelled]
      Hub.repo().update_all(from(c in Call, where: c.id == ^id), set: close)

      # not before it settled for a minute (the live offer may still come)
      Hub.sweep(now)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      assert {:error, :timeout} = :gen_tcp.recv(b, 0, 300)

      Hub.sweep(later)
      assert %{"meta" => %{"kind" => "cancelled", "call_id" => cid}} = await_event(b)
      assert cid == to_string(id)
      assert "cancel_shown" in Enum.map(Hub.events(id), & &1.kind)

      shown = from(e in Hub.Event, where: e.kind == "cancel_shown", select: e.call_id)
      assert Hub.repo().all(shown) == [id]

      Hub.sweep(later)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      assert {:error, :timeout} = :gen_tcp.recv(b, 0, 300)
    end

    test "a cancel inside an outer transaction is told by the sweep, not before the commit" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob", push: true)
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      {:ok, _} =
        Hub.repo().transaction(fn ->
          {:ok, _} = Hub.cancel(id, "alice")
          assert Task.Supervisor.children(Hub.TaskSup) == []
        end)

      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      assert {:error, :timeout} = :gen_tcp.recv(b, 0, 300)
      Hub.sweep(DateTime.add(DateTime.utc_now(), 120, :second))
      assert %{"meta" => %{"kind" => "cancelled"}} = await_event(b)
      assert "cancel_shown" in Enum.map(Hub.events(id), & &1.kind)
    end

    test "a request withdrawn before it was delivered is not announced" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      b = attach("bob", push: true)

      # bob is listening, but the request was never delivered to him
      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "x"},
          dispatch: :none
        )

      {:ok, _} = Hub.cancel(call.id, "alice")
      assert {:error, :timeout} = :gen_tcp.recv(b, 0, 300)
    end

    test "only the callee may answer, only the caller may cancel" do
      a = attach("alice")
      _b = attach("bob")
      c = attach("carol")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)

      assert {"call #{id} is not addressed to you: alice sent it to bob", true} ==
               call_tool(c, "answer", %{"call_id" => id, "text" => "y"})

      assert {"call #{id} is not yours: alice sent it to bob", true} ==
               call_tool(c, "cancel", %{"call_id" => id})

      assert {"call #{id} withdrawn", false} == call_tool(a, "cancel", %{"call_id" => id})
      assert %{status: "cancelled", answer_delivered_at: at} = call!(id)
      assert at
    end

    test "a session serving a request carries the hop on, up to the limit" do
      put_hub_env(max_hops: 2)
      {:ok, _} = Hub.register(%{name: "dave", kind: "session"})
      a = attach("alice")
      b = attach("bob")
      c = attach("carol")
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "1"})
      first = call_id(sent)

      # bob has not seen it yet: an unrelated ask of his is not part of that chain
      {sent, false} = call_tool(b, "ask", %{"to" => "dave", "request" => "x"})
      assert %{hop: 1, parent_call_id: nil} = call!(call_id(sent))

      # once delivered (read from the inbox), bob's asks serve it
      {_, false} = call_tool(b, "inbox", %{})
      {sent, false} = call_tool(b, "ask", %{"to" => "carol", "request" => "2"})
      second = call_id(sent)
      assert %{hop: 2, parent_call_id: ^first} = call!(second)

      {_, false} = call_tool(c, "inbox", %{})

      assert {"request chain limit reached (2 hops)" <> _, true} =
               call_tool(c, "ask", %{"to" => "alice", "request" => "3"})

      # an explicit parent closed meanwhile: its hop still counts, up to the limit
      {_, false} = call_tool(c, "answer", %{"call_id" => second, "text" => "done"})
      under_second = %{"to" => "alice", "request" => "4", "parent_call_id" => second}

      assert {"request chain limit reached (2 hops)" <> _, true} =
               call_tool(c, "ask", under_second)

      # below it the ask goes out, with no link to that call, and says so
      put_hub_env(max_hops: 3)
      assert {text, false} = call_tool(c, "ask", under_second)

      assert text =~
               "Call #{second} is closed already, so this goes out with no parent (hop 3 of 3)."

      assert %{hop: 3, parent_call_id: nil} = call!(call_id(text))
    end

    test "naming an old closed call as the parent makes no chain shorter" do
      carol = %{name: "carol", kind: "session"}
      bob = %{name: "bob", kind: "session"}
      for name <- ~w(bob dave erin), do: {:ok, _} = Hub.register(%{name: name, kind: "session"})

      {:ok, old} = Hub.call(%{from: carol, to: "bob", body: "1"}, dispatch: :none)
      {:ok, _} = Hub.answer(old.id, "bob", "done", dispatch: :none)
      # what bob serves now is a hop deeper than the old one
      {:ok, now} = Hub.call(%{from: carol, to: "bob", body: "2", hop: 2}, dispatch: :none)
      Hub.repo().update!(Ecto.Changeset.change(now, status: "delivered"))

      attrs = %{from: bob, body: "3", parent_call_id: old.id}
      assert {:ok, call} = Hub.call(Map.put(attrs, :to, "dave"), dispatch: :none)
      assert %{hop: 3, parent_call_id: nil} = call
      assert Hub.re_text(call) =~ "Call #{old.id} is closed already"

      assert {:ok, [_, _] = calls} = Hub.call_many(attrs, ["dave", "erin"], dispatch: :none)
      assert Enum.all?(calls, &(&1.hop == 3 and Hub.parent_text(&1) == Hub.re_text(call)))

      # with nothing said about a parent, or an open one, there is nothing to tell
      assert {:ok, call} = Hub.call(%{from: bob, to: "dave", body: "4"}, dispatch: :none)
      assert call.parent_call_id == now.id and Hub.re_text(call) == nil
    end

    test "self-calls are refused" do
      a = attach("alice")

      assert {"an endpoint cannot call itself", true} =
               call_tool(a, "ask", %{"to" => "alice", "request" => "x"})

      assert {json, false} = call_tool(a, "whoami", %{})
      assert %{"name" => "alice", "kind" => "session"} = Jason.decode!(json)
    end

    test "hub.thread of an open session call: no answer row yet" do
      a = attach("alice")
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

      {sent, false} =
        call_tool(a, "ask", %{"to" => "bob", "request" => "line one\n```\nline two"})

      id = call_id(sent)

      assert {:ok, thread} = Hub.Thread.build(id)
      text = thread |> Hub.Thread.rows() |> Hub.Thread.Render.text()
      assert text =~ "thread ##{id} · started"
      assert text =~ "by alice (session) · 1 call · depth 1/"
      assert text =~ ~r/^##{id}  alice → bob\s+(pending|delivered)\s+hop 1 · open /m
      assert text =~ ~s("line one line two")
      refute text =~ "⇒ answer"
    end

    test "hub.thread prints an answer the tree cuts short in full, without terminal escapes" do
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
      {:ok, _} = Hub.register(%{name: "carol", kind: "session"})

      ask =
        &Hub.call(%{from: %{name: "alice", kind: "session"}, to: &1, body: "q"}, dispatch: :none)

      {:ok, long} = ask.("bob")
      {:ok, short} = ask.("carol")
      assert Hub.Thread.full_answer(long.id) == nil

      tail = "the last line of a long report"
      bidi = <<0x202E::utf8>> <> "evil" <> <<0x2028::utf8>> <> <<0xFF>>

      answer =
        "line one\r\n\e[31mred\e[0m\t" <> String.duplicate("x", 120) <> bidi <> "\n" <> tail

      {:ok, _} = Hub.answer(long.id, "bob", answer, dispatch: :none)
      {:ok, _} = Hub.answer(short.id, "carol", "  fits on one line  ", dispatch: :none)

      {:ok, thread} = Hub.Thread.build(long.id)
      tree = thread |> Hub.Thread.rows() |> Hub.Thread.Render.text()
      refute tree =~ tail
      # the tree's one-line quote of the same untrusted text is printable too
      assert tree =~ ~s("line one [31mred[0m\t)
      refute tree =~ "\e" or tree =~ <<0x202E::utf8>>

      assert Hub.Thread.full_answer(long.id) ==
               "Answer to call ##{long.id} from bob (answered), in full:\n\n" <>
                 "line one\n[31mred[0m\t#{String.duplicate("x", 120)}evil\n#{tail}\n"

      assert Hub.Thread.full_answer(short.id) == nil
      assert Hub.Thread.full_answer(999_999) == nil
    end

    test "an unanswered call expires and the caller is told" do
      a = attach("alice")
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
      {sent, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      eventually(fn -> call!(id).attempts == 1 end)

      Hub.sweep(DateTime.add(DateTime.utc_now(), Hub.call_ttl_s() + 60, :second))
      assert {inbox, false} = call_tool(a, "inbox", %{})

      assert %{"answers" => [%{"status" => "expired", "answer_from" => "hub"}]} =
               Jason.decode!(inbox)
    end
  end

  describe "one name, several connections" do
    # An Amp thread: its plugin's `mcp --push` and, in a turn, its own `hub ask --wait`.
    test "an answer a waiting ask returns is not also pushed to the name's other connection" do
      push = attach("amp-x", push: true)
      waiter = attach("amp-x")
      bob = attach("bob-y", push: true)

      ref = tool(waiter, "ask", %{"to" => "bob-y", "request" => "q?", "wait_seconds" => 10})
      %{"meta" => %{"call_id" => id}} = await_event(bob)
      {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "only once"})

      assert {text, false} = await_result(waiter, ref)
      assert text =~ "only once"
      assert {:error, :timeout} = recv(push, 500)
      eventually(fn -> Hub.repo().get!(Call, String.to_integer(id)).answer_delivered_at end)
    end

    test "with no waiting ask the answer is pushed as before" do
      push = attach("amp-z", push: true)
      bob = attach("bob-z", push: true)

      {_, false} = call_tool(push, "ask", %{"to" => "bob-z", "request" => "q?"})
      %{"meta" => %{"call_id" => id}} = await_event(bob)
      {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "pushed"})

      assert %{"meta" => %{"kind" => "answer", "call_id" => ^id}, "content" => content} =
               await_event(push)

      assert content =~ "pushed"
      # stamped once the push is counted, just after the write
      eventually(fn -> Hub.repo().get!(Call, String.to_integer(id)).answer_delivered_at end)
    end

    test "an inbox wait or an ask waiting on another call does not keep the answer from the push" do
      push = attach("amp-v", push: true)
      inbox = attach("amp-v")
      other = attach("amp-v")
      bob = attach("bob-v", push: true)

      {_, false} = call_tool(push, "ask", %{"to" => "bob-v", "request" => "first?"})
      %{"meta" => %{"call_id" => id}} = await_event(bob)

      wait_ref =
        tool(other, "ask", %{"to" => "bob-v", "request" => "second?", "wait_seconds" => 5})

      %{"meta" => %{"call_id" => id2}} = await_event(bob)
      inbox_ref = tool(inbox, "inbox", %{"wait_seconds" => 5})

      # the inbox wait is in place before the answer comes
      eventually(fn ->
        Registry.lookup(Hub.Presence, "amp-v")
        |> Enum.any?(fn {pid, _} ->
          Enum.any?(:sys.get_state(pid).waits, fn {_, w} -> w.type == :any end)
        end)
      end)

      {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "to the first"})

      assert %{"meta" => %{"kind" => "answer", "call_id" => ^id}} = await_event(push)
      assert {text, false} = await_result(inbox, inbox_ref)
      assert text =~ "to the first"

      # the ask waiting on the second call still gets its own answer
      {_, false} = call_tool(bob, "answer", %{"call_id" => id2, "text" => "to the second"})
      assert {second, false} = await_result(other, wait_ref)
      assert second =~ "to the second"
    end
  end

  describe "Amp thread endpoints" do
    setup %{tmp_dir: tmp} do
      File.mkdir_p!(tmp)
      script = Path.join(tmp, "fake_amp")

      File.write!(script, """
      #!/bin/sh
      cat > "$FAKE_HUB_AMP_IN"
      if [ -n "$FAKE_HUB_AMP_HANG" ]; then
        trap '' PIPE
        sleep 60 &
        echo "$$ $!" > "$FAKE_HUB_AMP_HANG"
        echo '{"type":"system"}'
        wait
      fi
      if [ -n "$FAKE_HUB_AMP_SLEEP" ]; then sleep 1; fi
      if [ -n "$FAKE_HUB_AMP_BUSY" ]; then
        echo "${FAKE_HUB_AMP_BUSY_TEXT:-EXECUTOR_ALREADY_CONNECTED}" >&2; exit 1
      fi
      if [ -n "$FAKE_HUB_AMP_STDOUT" ]; then
        printf '%s\\n' "$FAKE_HUB_AMP_STDOUT"; echo "boom" >&2; exit 1
      fi
      if [ -n "$FAKE_HUB_AMP_STDERR" ]; then
        printf '%s' "$FAKE_HUB_AMP_STDERR" >&2; exit 1
      fi
      if [ -n "$FAKE_HUB_AMP_SILENT" ]; then exit 3; fi
      if [ -n "$FAKE_HUB_AMP_RESULT" ]; then
        printf '%s\\n' "$FAKE_HUB_AMP_RESULT"; exit 0
      fi
      if [ -n "$FAKE_HUB_AMP_BIG" ]; then
        printf '{"type":"result","subtype":"success","result":"'
        head -c 250000 /dev/zero | tr '\\0' a
        echo '"}'
        exit 0
      fi
      echo '{"type":"assistant","message":{"content":[{"type":"text","text":"amp says hi"}]}}'
      echo '{"type":"result","subtype":"success","result":"amp says hi"}'
      """)

      File.chmod!(script, 0o755)
      old = Application.get_env(:hub, :amp_bin)
      Application.put_env(:hub, :amp_bin, script)
      System.put_env("FAKE_HUB_AMP_IN", Path.join(tmp, "amp_in"))

      on_exit(fn ->
        Application.put_env(:hub, :amp_bin, old)
        System.delete_env("FAKE_HUB_AMP_IN")
        System.delete_env("FAKE_HUB_AMP_BUSY")
        System.delete_env("FAKE_HUB_AMP_BUSY_TEXT")
        System.delete_env("FAKE_HUB_AMP_BIG")
        System.delete_env("FAKE_HUB_AMP_STDOUT")
        System.delete_env("FAKE_HUB_AMP_STDERR")
        System.delete_env("FAKE_HUB_AMP_SILENT")
        System.delete_env("FAKE_HUB_AMP_RESULT")
        System.delete_env("FAKE_HUB_AMP_SLEEP")
        System.delete_env("FAKE_HUB_AMP_HANG")
      end)

      {:ok, _} =
        Hub.register(%{
          name: "amp-seo",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f2",
          cwd: tmp
        })

      {:ok, input: Path.join(tmp, "amp_in")}
    end

    test "a request runs a turn in the thread and its final text is the answer", ctx do
      a = attach("alice")
      ref = tool(a, "ask", %{"to" => "amp-seo", "request" => "check titles", "wait_seconds" => 5})
      id = eventually(fn -> Hub.repo().one(from c in Call, select: c.id) end)

      eventually(fn -> call!(id).status == "delivered" end)
      assert [job] = all_enqueued(worker: Hub.Workers.AmpTurn)
      assert :ok = perform_job(Hub.Workers.AmpTurn, job.args)
      assert File.read!(ctx.input) =~ "check titles"
      assert File.read!(ctx.input) =~ "sent back to alice as the answer"

      assert {answer, false} = await_result(a, ref)
      assert answer =~ "amp says hi"
      assert %{answer_from: "amp-seo", answer_via: "amp"} = call!(id)
    end

    test "a thread held open elsewhere is retried, then the call fails with the reason" do
      System.put_env("FAKE_HUB_AMP_BUSY", "1")
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "x"})
      id = call_id(sent)
      eventually(fn -> call!(id).status == "delivered" end)

      # a snooze gives the attempt back, so the cap counts snoozes (meta "snoozed")
      assert {:snooze, 60} =
               perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"},
                 meta: %{"snoozed" => 9}
               )

      assert :ok =
               perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"},
                 meta: %{"snoozed" => 10}
               )

      assert %{status: "failed", answer: answer} = call!(id)
      assert answer =~ "open in another Amp"
    end

    test "Amp's newer 'already open and active in another Amp' refusal is busy too" do
      System.put_env("FAKE_HUB_AMP_BUSY", "1")

      System.put_env(
        "FAKE_HUB_AMP_BUSY_TEXT",
        "Error: This thread is already open and active in another Amp (PID 33677, /x).\n\n" <>
          "Send the message from that Amp, or quit it and retry."
      )

      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "x"})
      id = call_id(sent)
      eventually(fn -> call!(id).status == "delivered" end)

      assert {:snooze, 60} = perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"})
      assert call!(id).status == "delivered"
    end

    # Busy is read from Amp's error output (stderr, top-level error events), not from what the
    # thread itself says: an answer that quotes the refusal must not make a failure look busy.
    test "the busy refusal quoted in the thread's own text is not busy; in an error event it is" do
      a = attach("alice")

      quoted =
        JSON.encode!(%{
          "type" => "assistant",
          "message" => %{
            "content" => [%{"type" => "text", "text" => "Amp says: already open in another Amp"}]
          }
        })

      System.put_env("FAKE_HUB_AMP_STDOUT", quoted)
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "x"})
      id = call_id(sent)
      eventually(fn -> call!(id).status == "delivered" end)
      assert :ok = perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"})
      assert %{status: "failed", answer: answer} = call!(id)

      assert answer ==
               "the Amp turn failed: amp exited 1 (stderr: 1 line(s), 5 bytes, kept in the " <>
                 "call's hub events)"

      error_event =
        JSON.encode!(%{
          "type" => "error",
          "error" => "This thread is already open in another Amp"
        })

      System.put_env("FAKE_HUB_AMP_STDOUT", error_event)
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "y"})
      id = call_id(sent)
      eventually(fn -> call!(id).status == "delivered" end)
      assert {:snooze, 60} = perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"})
    end

    # The answer goes to another agent; Amp's stderr can carry paths or the turn's input. It
    # stays in the call's events, for the person running the hub.
    test "a failed turn answers with stderr's shape; the text is only in the events" do
      stderr = "Error: cannot read /home/someone/MARKER-829-secret\n    at run (cli.js:1)\n"
      System.put_env("FAKE_HUB_AMP_STDERR", stderr)
      a = attach("alice")
      id = failed_amp_call(a)
      assert %{status: "failed", answer: answer} = call!(id)

      assert answer ==
               "the Amp turn failed: amp exited 1 (stderr: 2 line(s), " <>
                 "#{byte_size(stderr)} bytes, kept in the call's hub events)"

      refute answer =~ "MARKER-829"
      [event] = Enum.filter(Hub.events(id), &(&1.kind == "amp_turn_failed"))
      assert event.body =~ "/home/someone/MARKER-829-secret"
    end

    test "a failed turn with nothing on stderr, or only blank lines, says so" do
      a = attach("alice")
      System.put_env("FAKE_HUB_AMP_SILENT", "1")
      id = failed_amp_call(a)
      assert call!(id).answer == "the Amp turn failed: amp exited 3 and printed nothing on stderr"

      System.delete_env("FAKE_HUB_AMP_SILENT")
      System.put_env("FAKE_HUB_AMP_STDERR", "\n \n")
      id = failed_amp_call(a)
      assert call!(id).answer == "the Amp turn failed: amp exited 1 and printed nothing on stderr"
    end

    @signed_out "Amp is not signed in for the user running the hub, or its login expired; " <>
                  "`amp login`, run as that user, fixes it"
    @no_credits "Amp is out of credits or past its usage limit for the user running the hub"

    # Amp's own words (strings of amp 0.0.1796385654-gf7b298) become a fixed reason of ours.
    test "a known Amp refusal answers with the hub's reason, never Amp's text" do
      a = attach("alice")

      for {text, reason} <- [
            {"Not logged in. Run `amp login` first.", @signed_out},
            {"API key required for headless mode. Please run `amp login` first.", @signed_out},
            {"No API key found. Run `amp login` first.", @signed_out},
            {"Invalid or missing API key. Run 'amp login' to authenticate.", @signed_out},
            {"Access token expired. Run 'amp login' to refresh.", @signed_out},
            {"Session expired and could not be refreshed. Run 'amp login' to authenticate.",
             @signed_out},
            {"Authentication failed. Run `amp login` and try again.", @signed_out},
            {"You are out of credits. Add paid credits or choose a paid tier.", @no_credits},
            {"You've reached your free usage limit", @no_credits},
            {"Your workspace usage limit has been reached. Ask a workspace admin.", @no_credits},
            {"Rate limit exceeded. Try again shortly.",
             "Amp's server is rate limiting the user running the hub; try again later"},
            {"Thread not found or you don't have access.",
             "Amp cannot find the thread, or the user running the hub cannot open it; " <>
               "check the endpoint's registration"}
          ] do
        System.put_env("FAKE_HUB_AMP_STDERR", text <> " MARKER-829\n")
        id = failed_amp_call(a)
        assert call!(id).answer == "the Amp turn failed: amp exited 1: " <> reason, text
        [event] = Enum.filter(Hub.events(id), &(&1.kind == "amp_turn_failed"))
        assert event.body =~ text <> " MARKER-829"
      end
    end

    test "a refusal in a top-level error event is known too; its text stays in the events" do
      event = JSON.encode!(%{"type" => "error", "error" => "Out of credits MARKER-829"})
      System.put_env("FAKE_HUB_AMP_STDOUT", event)
      id = failed_amp_call(attach("alice"))
      assert call!(id).answer == "the Amp turn failed: amp exited 1: " <> @no_credits
      [event] = Enum.filter(Hub.events(id), &(&1.kind == "amp_turn_failed"))
      assert event.body =~ "Out of credits MARKER-829"
    end

    # A finished stream whose result is an error: Amp's text, so the same rule as stderr.
    test "an error result of a finished turn answers with its shape or a known reason" do
      a = attach("alice")
      text = "Error: cannot read /home/someone/MARKER-829-secret"

      result = fn t ->
        JSON.encode!(%{
          "type" => "result",
          "subtype" => "success",
          "is_error" => true,
          "result" => t
        })
      end

      System.put_env("FAKE_HUB_AMP_RESULT", result.(text))
      id = failed_amp_call(a)

      assert call!(id).answer ==
               "the Amp turn failed: Amp reported an error (1 line(s), #{byte_size(text)} " <>
                 "bytes, kept in the call's hub events)"

      [event] = Enum.filter(Hub.events(id), &(&1.kind == "amp_turn_failed"))
      assert event.body == text

      System.put_env("FAKE_HUB_AMP_RESULT", result.("Not logged in. Run `amp login` first."))
      id = failed_amp_call(a)
      assert call!(id).answer == "the Amp turn failed: " <> @signed_out
    end

    test "an oversized Amp answer is truncated and recorded, never left open" do
      System.put_env("FAKE_HUB_AMP_BIG", "1")
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "x"})
      id = call_id(sent)
      eventually(fn -> call!(id).status == "delivered" end)

      assert :ok = perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"})
      assert %{status: "answered", answer: answer} = call!(id)
      assert byte_size(answer) < 200_000
      assert answer =~ "[truncated by the hub: the Amp answer was 250000 bytes"
    end

    # the hub's backstop for answers that skip the agent-side check (a peer's)
    test "an answer over the message limit closes the call cut, with the line that says so" do
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "x"})
      id = call_id(sent)
      big = String.duplicate("é", 150_000)

      assert {:ok, _} =
               Hub.repo().transaction(fn ->
                 {:ok, c} = Hub.close_call(Hub.repo(), id, %{text: big, from: "amp-seo"})
                 c
               end)

      assert %{status: "answered", answer: answer} = call!(id)
      assert byte_size(answer) <= 200_000
      assert String.valid?(answer)
      assert answer =~ ~r/^é+\n\n\[truncated by the hub: the answer was 300000 bytes\]$/u
    end

    test "no turn starts for a call that closed before it ran", ctx do
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "x"})
      id = call_id(sent)
      eventually(fn -> call!(id).status == "delivered" end)
      assert {_, false} = call_tool(a, "cancel", %{"call_id" => id})

      assert {:cancel, "call #{id} is already cancelled"} ==
               perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"})

      refute File.exists?(ctx.input)
      assert {:cancel, _} = perform_job(Hub.Workers.AmpTurn, %{call_id: 999_999, mode: "request"})
    end

    test "an answer to a call cancelled during the turn is logged, not lost silently", ctx do
      System.put_env("FAKE_HUB_AMP_SLEEP", "1")
      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "x"})
      id = call_id(sent)
      eventually(fn -> call!(id).status == "delivered" end)

      turn =
        Task.async(fn -> perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"}) end)

      eventually(fn -> File.exists?(ctx.input) end)
      assert {_, false} = call_tool(a, "cancel", %{"call_id" => id})

      assert :ok = Task.await(turn, 10_000)
      assert call!(id).status == "cancelled"
      assert "answer_dropped" in Enum.map(Hub.events(id), & &1.kind)
    end

    # Its queue restarted while the hub runs (call 47): the job process dies, the port closes
    # without a signal, and Amp would hold the thread until its next write.
    test "a killed AmpTurn job ends Amp's process group and removes both temp files", ctx do
      tmp = Path.join(ctx.tmp_dir, "tmpdir")
      File.mkdir_p!(tmp)
      old = System.get_env("TMPDIR")
      System.put_env("TMPDIR", tmp)

      on_exit(fn ->
        if old, do: System.put_env("TMPDIR", old), else: System.delete_env("TMPDIR")
      end)

      pid_file = Path.join(ctx.tmp_dir, "amp_pids")
      System.put_env("FAKE_HUB_AMP_HANG", pid_file)
      # if the test fails, its own child must not outlive it: the group it recorded
      on_exit(fn -> kill_recorded(pid_file) end)

      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "amp-seo", "request" => "x"})
      id = call_id(sent)
      eventually(fn -> call!(id).status == "delivered" end)

      # a plain process can use the database: this module is not async (shared sandbox)
      job = spawn(fn -> perform_job(Hub.Workers.AmpTurn, %{call_id: id, mode: "request"}) end)

      pids =
        eventually(fn ->
          with {:ok, text} <- File.read(pid_file),
               [_, _] = pids <- String.split(text),
               do: pids,
               else: (_ -> nil)
        end)
        |> Enum.map(&String.to_integer/1)

      assert Enum.all?(pids, &Hub.Test.ProcHelpers.alive?/1)
      files = fn -> Path.wildcard(Path.join(tmp, "{hub-stdin-*,hub-amp-*.err}")) end
      assert [_, _] = files.()

      Process.exit(job, :kill)

      eventually(fn -> Enum.all?(pids, &(not Hub.Test.ProcHelpers.alive?(&1))) end)
      eventually(fn -> files.() == [] end)
    end

    test "an Amp turn orphaned by a hub restart is never re-run; its call fails" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "amp-seo", body: "x"},
          dispatch: :none
        )

      assert :ok = Hub.Adapter.AmpThread.deliver_request(call)
      [job] = all_enqueued(worker: Hub.Workers.AmpTurn)
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])

      assert Hub.Workers.AmpTurn.reconcile_orphans() == 1
      assert %{status: "failed", answer: answer, answer_attempts: 0} = call!(call.id)
      assert answer =~ "interrupted by a hub restart"
      assert Repo.get!(Oban.Job, job.id).state == "discarded"
      assert "amp_turn_orphaned" in Enum.map(Hub.events(call.id), & &1.kind)
      assert Hub.Workers.AmpTurn.reconcile_orphans() == 0
    end

    test "at most one Amp turn is queued per call, even if delivery runs twice" do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "amp-seo", body: "x"},
          dispatch: :none
        )

      assert :ok = Hub.Adapter.AmpThread.deliver_request(call)
      assert :ok = Hub.Adapter.AmpThread.deliver_request(call)
      assert [_] = all_enqueued(worker: Hub.Workers.AmpTurn)
    end

    test "an answer to a thread's own call starts a new turn when no CLI waits", ctx do
      cli = attach("amp-seo", harness: "cli")
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
      {sent, false} = call_tool(cli, "ask", %{"to" => "bob", "request" => "x"})
      id = call_id(sent)
      :gen_tcp.close(cli)
      eventually(fn -> not Hub.Presence.online?("amp-seo") end)

      {:ok, _} = Hub.answer(id, "bob", "bob's answer", dispatch: :none)
      assert :answer_delivered = Hub.dispatch(id)
      assert [job] = all_enqueued(worker: Hub.Workers.AmpTurn, args: %{mode: "answer"})
      assert :ok = perform_job(Hub.Workers.AmpTurn, job.args)
      assert File.read!(ctx.input) =~ "Answer through the hub to your call #{id}"
      assert File.read!(ctx.input) =~ "bob's answer"
    end

    test "a failed Amp answer turn puts the answer back; the sweep hands it back again",
         ctx do
      System.put_env("FAKE_HUB_AMP_BUSY", "1")
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "amp-seo", kind: "amp_thread"}, to: "bob", body: "x"},
          dispatch: :none
        )

      {:ok, _} = Hub.answer(call.id, "bob", "bob's answer", dispatch: :none)
      assert :answer_delivered = Hub.dispatch(call.id)
      assert [job] = all_enqueued(worker: Hub.Workers.AmpTurn, args: %{mode: "answer"})
      assert job.args["n"] == 0

      # still busy after the snooze cap: the turn fails, the hand-back is undone
      assert :ok = perform_job(Hub.Workers.AmpTurn, job.args, meta: %{"snoozed" => 10})
      call = call!(call.id)
      refute call.answer_delivered_at
      refute Hub.gave_up?(call)
      assert call.next_attempt_at
      assert call.last_error =~ "the Amp answer turn failed"
      assert "answer_not_taken" in Enum.map(Hub.events(call.id), & &1.kind)
      assert %{answers: [%{id: id}]} = Hub.inbox("amp-seo")
      assert id == call.id

      # the sweep hands it back again (the thread need not attach): a new answer turn is
      # queued, not blocked by the finished one
      System.delete_env("FAKE_HUB_AMP_BUSY")
      later = DateTime.add(DateTime.utc_now(), 3600, :second)
      assert [{_, :answer_delivered}] = Hub.sweep(later)

      assert [_, %{args: %{"n" => 1}} = again] =
               Enum.sort_by(
                 all_enqueued(worker: Hub.Workers.AmpTurn, args: %{mode: "answer"}),
                 & &1.id
               )

      assert :ok = perform_job(Hub.Workers.AmpTurn, again.args)
      assert File.read!(ctx.input) =~ "bob's answer"
    end

    test "an Amp answer turn orphaned by a restart is handed back again by the sweep" do
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "amp-seo", kind: "amp_thread"}, to: "bob", body: "x"},
          dispatch: :none
        )

      {:ok, _} = Hub.answer(call.id, "bob", "bob's answer", dispatch: :none)
      assert :answer_delivered = Hub.dispatch(call.id)
      [job] = all_enqueued(worker: Hub.Workers.AmpTurn, args: %{mode: "answer"})
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])

      assert Hub.Workers.AmpTurn.reconcile_orphans() == 1
      assert Repo.get!(Oban.Job, job.id).state == "discarded"
      call = call!(call.id)
      assert {call.status, call.answer_delivered_at} == {"answered", nil}
      assert call.next_attempt_at
      assert call.last_error =~ "interrupted"
    end

    test "an answer whose hand-backs ran out waits in the inbox after a failed Amp turn" do
      System.put_env("FAKE_HUB_AMP_BUSY", "1")
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "amp-seo", kind: "amp_thread"}, to: "bob", body: "x"},
          dispatch: :none
        )

      {:ok, _} = Hub.answer(call.id, "bob", "bob's answer", dispatch: :none)
      Repo.update_all(from(c in Call, where: c.id == ^call.id), set: [answer_attempts: 49])
      assert :answer_delivered = Hub.dispatch(call.id)
      [job] = all_enqueued(worker: Hub.Workers.AmpTurn, args: %{mode: "answer"})
      assert :ok = perform_job(Hub.Workers.AmpTurn, job.args, meta: %{"snoozed" => 10})
      assert Hub.gave_up?(call!(call.id))
    end

    test "a hub error inside an Amp turn fails the request instead of stranding it" do
      Application.put_env(:hub, :amp_bin, 123)
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "amp-seo", body: "x"},
          dispatch: :none
        )

      assert :ok = Hub.Adapter.AmpThread.deliver_request(call)
      [job] = all_enqueued(worker: Hub.Workers.AmpTurn)
      assert :ok = perform_job(Hub.Workers.AmpTurn, job.args)
      assert %{status: "failed", answer: answer} = call!(call.id)
      assert answer =~ "hub error"
    end

    test "a hub error inside an Amp answer turn hands the answer back again" do
      Application.put_env(:hub, :amp_bin, 123)
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "amp-seo", kind: "amp_thread"}, to: "bob", body: "x"},
          dispatch: :none
        )

      {:ok, _} = Hub.answer(call.id, "bob", "bob's answer", dispatch: :none)
      assert :answer_delivered = Hub.dispatch(call.id)
      [job] = all_enqueued(worker: Hub.Workers.AmpTurn, args: %{mode: "answer"})
      assert :ok = perform_job(Hub.Workers.AmpTurn, job.args)
      call = call!(call.id)
      refute call.answer_delivered_at
      assert call.next_attempt_at
      assert call.last_error =~ "hub error"
    end

    test "an Amp turn job runs once: a crash is never retried into a second turn" do
      assert Hub.Workers.AmpTurn.__opts__()[:max_attempts] == 1
    end

    test "an Amp thread can ask through the CLI under its own name" do
      _b = attach("bob")
      cli = attach("amp-seo", harness: "cli")
      assert {sent, false} = call_tool(cli, "ask", %{"to" => "bob", "request" => "x"})
      assert %{from_kind: "amp_thread", from_name: "amp-seo"} = call!(call_id(sent))
    end
  end

  describe "other machines (peer hubs over Rex)" do
    setup do
      start_supervised!(FakePeerTransport)
      {uid, 0} = System.cmd("id", ["-u"])
      uid = String.to_integer(String.trim(uid))

      put_hub_env(
        peers: [
          %{
            host: "far",
            rex: "unix:///nowhere.sock",
            allow: %{"transport" => "unix", "uid" => uid}
          }
        ],
        peer_transport: FakePeerTransport
      )

      me = %{"principal" => %{"kind" => "peer", "transport" => "unix", "uid" => uid}}

      {:ok, me: me}
    end

    test "the directory includes peer endpoints as name@host" do
      names = Enum.map(Hub.directory(), & &1.name)
      assert "seo@far" in names
      refute Enum.any?(Hub.directory(local_only: true), &(&1.kind == "peer"))
    end

    test "a local caller reaches name@host and gets the remote answer", %{me: me} do
      a = attach("alice")
      ref = tool(a, "ask", %{"to" => "seo@far", "request" => "audit", "wait_seconds" => 5})

      {"far", payload} =
        eventually(fn ->
          Enum.find(FakePeerTransport.sent(), &(elem(&1, 1)["op"] == "request"))
        end)

      assert %{
               "to" => "seo",
               "from" => "alice",
               "from_host" => host,
               "hop" => 1,
               "body" => "audit"
             } = payload

      assert host == Hub.host()
      id = payload["call_id"]
      eventually(fn -> call!(id).status == "delivered" end)

      assert {:ok, %{"accepted" => true}} =
               Hub.Peers.handle_action(
                 "agent_hub",
                 %{
                   "op" => "answer",
                   "from_host" => "far",
                   "call_id" => id,
                   "answer" => "3 issues",
                   "answer_from" => "seo",
                   "status" => "answered"
                 },
                 me
               )

      assert {answer, false} = await_result(a, ref)
      assert answer =~ "3 issues"
      assert %{answer_from: "seo@far", answer_via: "rex:far"} = call!(id)
    end

    test "a remote caller reaches a local session; the answer goes back to its hub", %{me: me} do
      b = attach("bob", push: true)

      req = %{
        "op" => "request",
        "from_host" => "far",
        "call_id" => 77,
        "from" => "seo",
        "from_kind" => "session",
        "to" => "bob",
        "body" => "need data",
        "hop" => 2
      }

      assert {:ok, %{"accepted" => true, "call_id" => id}} =
               Hub.Peers.handle_action("agent_hub", req, me)

      # retried delivery from the far hub does not open a second call
      assert {:ok, %{"call_id" => ^id}} = Hub.Peers.handle_action("agent_hub", req, me)

      event = await_event(b)
      assert %{"from" => "seo@far", "hop" => "2"} = event["meta"]
      assert {_, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "here"})

      {"far", payload} =
        eventually(fn ->
          Enum.find(FakePeerTransport.sent(), &(elem(&1, 1)["op"] == "answer"))
        end)

      assert %{
               "call_id" => 77,
               "answer" => "here",
               "answer_from" => "bob",
               "status" => "answered"
             } = payload

      eventually(fn -> call!(id).answer_delivered_at end)
    end

    test "refusals: unknown hosts, foreign principals, bad targets, transport errors", %{me: me} do
      assert {:error, "refused", _} =
               Hub.Peers.handle_action("agent_hub", %{"op" => "directory"}, %{
                 "principal" => %{"uid" => 0}
               })

      assert {:error, "refused", "nowhere is not a configured peer"} =
               Hub.Peers.handle_action(
                 "agent_hub",
                 %{"op" => "request", "from_host" => "nowhere"},
                 me
               )

      assert {:ok, %{"accepted" => false, "error" => "no endpoint named" <> _}} =
               Hub.Peers.handle_action(
                 "agent_hub",
                 %{
                   "op" => "request",
                   "from_host" => "far",
                   "call_id" => 1,
                   "from" => "x",
                   "to" => "ghost",
                   "body" => "b",
                   "hop" => 1
                 },
                 me
               )

      a = attach("alice")

      assert {"unknown host \"moon\"" <> _, true} =
               call_tool(a, "ask", %{"to" => "x@moon", "request" => "b"})

      FakePeerTransport.respond_with(fn _, _ ->
        {:error, %{code: "client_unavailable", message: "down"}}
      end)

      {sent, false} = call_tool(a, "ask", %{"to" => "seo@far", "request" => "b"})
      id = call_id(sent)
      eventually(fn -> call!(id).attempts == 1 end)
      assert call!(id).status == "pending"

      FakePeerTransport.respond_with(fn _, _ ->
        {:ok, %{"accepted" => false, "error" => "no endpoint named \"seo\""}}
      end)

      Hub.sweep(DateTime.add(DateTime.utc_now(), 3600, :second))
      assert %{status: "failed", answer: "not delivered: refused by far: " <> _} = call!(id)
    end
  end

  test "the hub never depends on chief" do
    {:ok, modules} = :application.get_key(:hub, :modules)

    offenders =
      for mod <- modules,
          String.starts_with?(Atom.to_string(mod), "Elixir.Hub"),
          {_, beam, _} = :code.get_object_code(mod),
          {:ok, {_, [imports: imports]}} = :beam_lib.chunks(beam, [:imports]),
          {callee, _, _} <- imports,
          String.starts_with?(Atom.to_string(callee), "Elixir.Chief"),
          uniq: true,
          do: {mod, callee}

    assert offenders == []
  end

  describe "progress" do
    setup do
      {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "x"},
          dispatch: :none
        )

      %{call: call, bob: %{name: "bob", kind: "session", via: "cli"}}
    end

    test "is one bounded printable line in the ledger and leaves the call as it was",
         %{call: call, bob: bob} do
      before = call!(call.id)
      long = "step " <> String.duplicate("x", 200) <> "\e[31m"

      assert {:ok, line} = Hub.progress(call.id, bob, "```\n#{long}\n```")
      assert String.length(line) == 96
      assert String.ends_with?(line, "…")
      refute line =~ "\e"

      after_ = call!(call.id)

      assert Map.take(after_, [:status, :attempts, :next_attempt_at, :deadline_at, :updated_at]) ==
               Map.take(before, [:status, :attempts, :next_attempt_at, :deadline_at, :updated_at])

      assert [%{kind: "progress", body: ^line, sender_principal: "bob", sender_via: "cli"}] =
               Enum.filter(Hub.events(call.id), &(&1.kind == "progress"))

      # the whole text is kept for `status` with the call's id
      assert %{text: whole, at: %DateTime{}} = Hub.last_progress(call.id)
      assert whole =~ String.duplicate("x", 200)
      refute whole =~ "\e"

      # a letter with many combining marks is one grapheme: bounded by code points
      assert {:ok, marks} = Hub.progress(call.id, bob, "a" <> String.duplicate("\u0301", 10_000))
      assert length(String.codepoints(marks)) == 96
      [event | _] = Enum.filter(Hub.events(call.id), &(&1.kind == "progress"))
      assert Mix.Tasks.Hub.Call.event_line(event) =~ "progress  session/bob  step xxx"
    end

    test "only from the callee, only while the call is open, not empty, at most 50",
         %{call: call, bob: bob} do
      assert {:error, text} = Hub.progress(call.id, %{name: "alice", kind: "session"}, "hi")
      assert text =~ "call #{call.id} is not addressed to you: you sent it to bob"

      assert {:error, "the progress line is required"} == Hub.progress(call.id, bob, " \n ")
      assert {:error, "the progress line is required"} == Hub.progress(call.id, bob, "```")

      for i <- 1..50, do: assert({:ok, _} = Hub.progress(call.id, bob, "step #{i}"))
      assert {:error, msg} = Hub.progress(call.id, bob, "one more")
      assert msg =~ "50 progress lines already"
      assert Hub.last_progress(call.id).text == "step 50"

      {:ok, _} = Hub.answer(call.id, "bob", "done", dispatch: :none)

      assert {:error, "call #{call.id} is already answered"} ==
               Hub.progress(call.id, bob, "late")
    end

    test "not on a withdrawn call", %{call: call, bob: bob} do
      {:ok, _} = Hub.cancel(call.id, "alice")
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      assert {:error, "call #{call.id} is already cancelled"} ==
               Hub.progress(call.id, bob, "still on it")
    end
  end
end
