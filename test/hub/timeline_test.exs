defmodule Hub.TimelineTest do
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @alice %{name: "alice", kind: "session"}

  defp ask do
    {:ok, c} = Hub.call(%{from: @alice, to: "bob", body: "private request"}, dispatch: :none)
    c
  end

  defp status(socket, id) do
    {text, false} = call_tool(socket, "status", %{"call_id" => id, "timeline" => true})
    refute text =~ "private"
    assert %{"call_id" => ^id, "timeline" => steps} = JSON.decode!(text)
    steps
  end

  defp cli(args) do
    System.cmd("elixir", [client(), "--socket", Hub.Socket.socket_path(), "--as", "alice" | args])
  end

  test "repeated failed writes drop whole batches and warn once without restarting the hub" do
    bob = attach("bob", push: true, ack: true)
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    c = ask()
    writer = Process.whereis(Hub.Timeline)
    hub = Process.whereis(Hub.Supervisor)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # Ecto rejects the second call id before SQLite sees either row.
        for _ <- 1..10 do
          Hub.Timeline.finish([{c.id, "12345678"}, {"private", "87654321"}], :ack)
        end

        eventually(fn -> Hub.Timeline.stats().pending == 0 end)
      end)

    assert Hub.Timeline.stats().dropped == 20
    assert length(Regex.scan(~r/could not record delivery history/, log)) == 1
    assert log =~ "Ecto.ChangeError"
    refute log =~ "private"
    assert Process.whereis(Hub.Timeline) == writer
    assert Process.whereis(Hub.Supervisor) == hub

    task = Task.async(fn -> Hub.dispatch(c.id) end)
    assert %{"ref" => ref} = await_event(bob)
    send_line(bob, %{"type" => "ack", "ref" => ref})
    assert Task.await(task) == :delivered
    eventually(fn -> Hub.Timeline.stats().pending == 0 end)
    assert Enum.map(status(bob, c.id), & &1["kind"]) == ~w(queued offered acknowledged delivered)
  end

  test "losing the writer spends no supervisor restarts and delivery still works" do
    hub = Process.whereis(Hub.Supervisor)
    writer = Process.whereis(Hub.Timeline)
    on_exit(fn -> Supervisor.start_child(hub, Hub.Timeline) end)
    Process.exit(writer, :kill)
    eventually(fn -> not List.keymember?(Supervisor.which_children(hub), Hub.Timeline, 0) end)

    bob = attach("bob", push: true)
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    c = ask()
    assert Hub.dispatch(c.id) == :delivered
    assert %{"type" => "event"} = await_event(bob)
    assert Enum.map(status(bob, c.id), & &1["kind"]) == ~w(queued delivered)
    assert Process.whereis(Hub.Supervisor) == hub
    refute Process.whereis(Hub.Timeline)
  end

  test "a stalled history writer drops excess rows without blocking delivery" do
    bob = attach("bob", push: true, ack: true)
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    c = ask()
    busy = ask()
    %{pending: 0, dropped: before} = Hub.Timeline.stats()
    :sys.suspend(Hub.Timeline)

    try do
      # Reserve by row, not by message. Reject the next whole batch when it won't fit.
      rows = List.duplicate({busy.id, "12345678"}, 255)
      Hub.Timeline.finish(rows, :ack)
      Hub.Timeline.finish(Enum.take(rows, 2), :ack)
      Hub.Timeline.retry(busy.id, "request", 10, "not_taken")
      assert Hub.Timeline.stats() == %{pending: 256, dropped: before + 2}

      task = Task.async(fn -> Hub.dispatch(c.id) end)
      assert %{"ref" => ref} = await_event(bob)
      send_line(bob, %{"type" => "ack", "ref" => ref})
      assert Task.await(task) == :delivered
      assert Hub.Timeline.stats() == %{pending: 256, dropped: before + 4}
    after
      :sys.resume(Hub.Timeline)
    end

    eventually(fn -> Hub.Timeline.stats().pending == 0 end)
    assert Enum.map(status(bob, c.id), & &1["kind"]) == ~w(queued delivered)
    assert length(Hub.events(busy.id)) == 257
  end

  test "mix hub.call keeps the call ledger free of timeline diagnostics" do
    attach("bob")
    c = ask()

    for kind <- ~w(offered acknowledged unconfirmed retry),
        do: Hub.log(c.id, kind, %{kind: "hub", principal: "dispatch"}, nil)

    assert [line] = Mix.Tasks.Hub.Call.event_lines(c.id)
    assert line =~ "request  session/alice  private request"
  end

  test "a refused push, retry and confirmed push distinguish bundled and later notes" do
    # Let the CLI claim the caller's name and keep its secret for the read-only commands.
    {_, 0} = cli(["inbox"])

    bob = attach("bob", push: true, ack: true, harness: "codex")
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    c = ask()
    {:ok, early} = Hub.note(c.id, @alice, "private early")
    first = Task.async(fn -> Hub.dispatch(c.id) end)
    assert %{"ref" => ref} = await_event(bob)
    send_line(bob, %{"type" => "ack", "ref" => ref, "taken" => false})
    assert Task.await(first) == :retry

    due = Repo.get!(Hub.Call, c.id).next_attempt_at
    second = Task.async(fn -> Hub.dispatch(c.id, due) end)
    assert %{"ref" => ref} = await_event(bob)
    eventually(fn -> Enum.count(Hub.events(c.id), &(&1.kind == "offered")) == 2 end)
    {:ok, late} = Hub.note(c.id, @alice, "private late")
    send_line(bob, %{"type" => "ack", "ref" => ref})
    assert %{"ref" => note_ref, "meta" => %{"kind" => "note"}} = await_event(bob)
    send_line(bob, %{"type" => "ack", "ref" => note_ref})
    assert Task.await(second) == :delivered
    {:ok, _} = Hub.answer(c.id, "bob", "private answer", dispatch: :none)

    # Make inbox win here. Otherwise its own attach can schedule an answer retry first.
    Hub.holding([c.id], fn ->
      {_, 0} = cli(["inbox"])
      eventually(fn -> Repo.get!(Hub.Call, c.id).answer_delivered_at != nil end)
    end)

    await_dispatches()
    eventually(fn -> Enum.any?(Hub.events(c.id), &(&1.meta["item"] == "answer")) end)
    events = Hub.events(c.id)
    steps = status(bob, c.id)

    assert Enum.map(steps, & &1["kind"]) ==
             ~w(queued note offered unconfirmed retry offered note acknowledged delivered note_shown offered acknowledged note_shown answered offered answer_delivered)

    assert Enum.map(steps, & &1["at"]) == Enum.sort(Enum.map(steps, & &1["at"]))
    assert Enum.at(steps, 3)["reason"] == "refused"
    assert Enum.at(steps, 4)["reason"] == "not_taken"
    assert Enum.at(steps, 4)["delay_s"] == 10
    assert Enum.at(steps, 7)["offer"] == Enum.at(steps, 5)["offer"]
    assert for(s <- steps, s["kind"] == "offered", do: s["via"]) == ~w(push push push inbox)

    assert for(s <- steps, s["kind"] == "note_shown", do: {s["note_id"], s["with"]}) ==
             [{early.id, "request"}, {late.id, "note"}]

    id = to_string(c.id)
    assert {out, 0} = cli(["status", id, "--timeline"])
    assert out =~ "unconfirmed"
    assert out =~ "note #{early.id} shown with request"
    assert out =~ "note #{late.id} shown separately"
    refute out =~ "private"
    assert {json, 0} = cli(["status", id, "--timeline", "--json"])
    assert JSON.decode!(json) == %{"call_id" => c.id, "timeline" => steps}
    assert {plain, 0} = cli(["status", id])
    refute Map.has_key?(JSON.decode!(plain), "timeline")
    assert JSON.decode!(plain)["answer"] == "private answer"
    assert Hub.events(c.id) == events
  end

  test "a plain attach can schedule an answer retry before inbox takes it" do
    bob = attach("bob")
    c = ask()
    {:ok, _} = Hub.answer(c.id, "bob", "private answer", dispatch: :none)

    # Let the attach's wake finish both rounds. There is no push or waiting ask.
    alice = attach("alice")
    await_dispatches()
    assert %{answer_attempts: 1, next_attempt_at: %DateTime{}} = Repo.get!(Hub.Call, c.id)
    {_, false} = call_tool(alice, "inbox", %{})
    {_, false} = call_tool(alice, "whoami", %{})
    await_dispatches()

    assert [
             %{"kind" => "answered"},
             %{"kind" => "retry", "item" => "answer", "delay_s" => 10, "reason" => "no_listener"},
             %{"kind" => "offered", "item" => "answer", "via" => "inbox"},
             %{"kind" => "answer_delivered"}
           ] = Enum.take(status(bob, c.id), -4)
  end

  test "an answer its caller's listener refused says not_taken, and waits as long" do
    bob = attach("bob")
    c = ask()
    {:ok, _} = Hub.answer(c.id, "bob", "private answer", dispatch: :none)

    # alice's push connection: it refuses every offer
    test = self()

    start_supervised!(
      {Task,
       fn ->
         Hub.Presence.register("alice", true, ~w(request answer))
         send(test, :registered)

         Stream.repeatedly(fn ->
           receive do: ({:"$gen_call", from, {:offer, _, _, _}} -> GenServer.reply(from, false))
         end)
         |> Stream.run()
       end}
    )

    assert_receive :registered, 5_000
    assert Hub.dispatch(c.id) == :retry

    assert %{"kind" => "retry", "item" => "answer", "delay_s" => 10, "reason" => "not_taken"} =
             List.last(status(bob, c.id))
  end

  for attempts <- [0, 50] do
    test "inbox wins over a late refusal after #{attempts} answer attempts" do
      bob = attach("bob")
      c = ask()
      {:ok, _} = Hub.answer(c.id, "bob", "private answer", dispatch: :none)

      Repo.update_all(from(a in Hub.Call, where: a.id == ^c.id),
        set: [answer_attempts: unquote(attempts)]
      )

      # A second connection delays its reply until the inbox has marked the answer.
      Hub.Presence.register("alice", false, [])
      alice = attach("alice")
      assert_receive {:"$gen_call", from, {:offer, _, _, :waiting}}, 5_000
      GenServer.reply(from, false)
      assert_receive {:"$gen_call", from, {:offer, _, _, {:session, _}}}, 5_000
      {_, false} = call_tool(alice, "inbox", %{})
      {_, false} = call_tool(alice, "whoami", %{})
      GenServer.reply(from, false)
      await_dispatches()

      assert %{
               answer_delivered_at: %DateTime{},
               next_attempt_at: nil,
               answer_attempts: unquote(attempts),
               last_error: nil
             } =
               Repo.get!(Hub.Call, c.id)

      assert Enum.map(status(bob, c.id), & &1["kind"]) ==
               ~w(queued answered offered answer_delivered)
    end
  end

  test "no listener, then a hook takes the request and the callee reports failure" do
    {:ok, bob} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(bob, %{
      "type" => "attach",
      "name" => "bob",
      "register" => true,
      "role" => "listener",
      "hook" => true
    })

    assert %{"type" => "welcome"} = recv(bob)
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    c = ask()
    assert Hub.dispatch(c.id) == :retry
    assert {_, false} = call_tool(bob, "inbox", %{"wait_seconds" => 10, "new_only" => true})
    assert {_, false} = call_tool(bob, "whoami", %{})
    {:ok, _} = Hub.answer(c.id, "bob", "private error", status: "failed", dispatch: :none)
    eventually(fn -> Hub.Timeline.stats().pending == 0 end)

    assert [
             %{"kind" => "queued"},
             %{"kind" => "retry", "reason" => "no_listener"},
             %{"kind" => "offered", "via" => "hook", "ack" => false},
             %{"kind" => "delivered", "via" => "hook"},
             %{"kind" => "failed", "reason" => "callee_failed"}
           ] = status(bob, c.id)
  end

  test "a partial inbox wait ack only confirms the notes and request shown" do
    bob = attach("bob")
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    shown = ask()
    missed = ask()
    {:ok, note} = Hub.note(shown.id, @alice, "private note")

    send_line(bob, %{
      "type" => "tool",
      "name" => "inbox",
      "ref" => "private",
      "args" => %{"wait_seconds" => 10},
      "ack" => true
    })

    assert {_, false} = await_result(bob, "private")
    send_line(bob, %{"type" => "ack", "ref" => "private", "shown" => [shown.id]})
    assert {_, false} = call_tool(bob, "whoami", %{})
    eventually(fn -> Hub.Timeline.stats().pending == 0 end)
    note_id = note.id

    assert [
             _,
             _,
             %{"via" => "listener", "note_ids" => [^note_id]},
             %{"kind" => "acknowledged"},
             %{"kind" => "delivered"},
             %{"kind" => "note_shown"}
           ] = status(bob, shown.id)

    assert [_, %{"kind" => "offered"}, %{"kind" => "unconfirmed", "reason" => "not_shown"}] =
             status(bob, missed.id)
  end

  test "a push connection that disconnects before its ack has not taken the call" do
    bob = attach("bob", push: true, ack: true)
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    c = ask()
    task = Task.async(fn -> Hub.dispatch(c.id) end)
    assert %{"ref" => _} = await_event(bob)
    :gen_tcp.close(bob)
    assert Task.await(task) == :retry
    eventually(fn -> Hub.Timeline.stats().pending == 0 end)

    assert [
             %{kind: "queued"},
             %{"offer" => offer, kind: "offered"},
             %{"offer" => offer, "reason" => "closed", kind: "unconfirmed"},
             %{kind: "retry"}
           ] = Hub.Timeline.read(c)
  end

  test "earlier calls keep their known steps and one gap, without free text or related ids" do
    bob = attach("bob")
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

    c =
      Repo.insert!(%Hub.Call{
        from_name: "alice",
        from_kind: "session",
        to_name: "bob",
        to_kind: "session",
        body: "private",
        deadline_at: DateTime.add(DateTime.utc_now(), 600)
      })

    sender = %{kind: "session", principal: "alice"}
    Hub.log(c.id, "request", sender, "private", %{parent_call_id: 999})
    Hub.log(c.id, "delivered", sender, nil, %{how: "waiting", session: "private"})
    Hub.log(c.id, "held", sender, "private")
    Hub.log(c.id, "retry", sender, "private", %{reason: "private", note_ids: ["private"]})
    steps = status(bob, c.id)

    assert Enum.map(steps, & &1["kind"]) ==
             ~w(earlier_steps_not_recorded queued delivered held retry)

    refute Enum.any?(steps, &Map.has_key?(&1, "parent_call_id"))
  end

  test "expiry, no other call, no other reader" do
    bob = attach("bob")
    other = attach("other")
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    c = ask()
    {:ok, _} = Hub.note(ask().id, @alice, "private other")
    Hub.sweep(DateTime.add(c.deadline_at, 1))

    assert Enum.any?(
             status(bob, c.id),
             &match?(%{"kind" => "expired", "reason" => "deadline"}, &1)
           )

    refute Enum.any?(status(bob, c.id), & &1["note_id"])

    assert {"no call #{c.id} of yours", true} ==
             call_tool(other, "status", %{"call_id" => c.id, "timeline" => true})
  end
end
