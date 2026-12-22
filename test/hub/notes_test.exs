defmodule Hub.NotesTest do
  # A caller adds to its own open call: delivered to the callee like the request, needing no
  # answer, visible to both sides and in the ledger.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Call

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    for n <- ~w(alice bob carol), do: {:ok, _} = Hub.register(%{name: n, kind: "session"})
    :ok
  end

  defp put_hub_env(extra) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, extra))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp alice, do: %{name: "alice", kind: "session", via: "test"}

  defp ask(body \\ "do the thing") do
    {:ok, call} = Hub.call(%{from: alice(), to: "bob", body: body}, dispatch: :none)
    call
  end

  defp call!(id), do: Hub.repo().get!(Call, id)
  defp shown(call_id), do: Enum.map(Hub.notes([call_id]), & &1.shown)

  defp take_note(sock, note, dispatch) do
    nid = to_string(note.id)
    assert %{"meta" => %{"kind" => "note", "note_id" => ^nid}, "ref" => ref} = await_event(sock)
    assert [%{id: id}] = Enum.reject(Hub.notes([note.call_id]), & &1.shown)
    assert id == note.id
    send_line(sock, %{"type" => "ack", "ref" => ref, "taken" => true})
    assert :delivered = Task.await(dispatch)
  end

  # Delivered, and the dispatch that delivered it (which shows the notes after) has finished.
  defp delivered(call_id) do
    eventually(fn -> call!(call_id).status == "delivered" end)
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
  end

  defp await_waiting(name) do
    eventually(fn ->
      case Registry.lookup(Hub.Presence, name) do
        [{conn, _}] -> map_size(:sys.get_state(conn).waits) == 1
        _ -> false
      end
    end)
  end

  describe "who may add one, and when" do
    test "only the caller, only while the call is open" do
      call = ask()

      for name <- ~w(bob carol) do
        assert {:error, reason} = Hub.note(call.id, %{name: name, kind: "session"}, "x")
        assert reason == "call #{call.id} is not yours: only its caller can add a note"
      end

      assert {:error, "the note is required"} = Hub.note(call.id, alice(), "  ")
      big = String.duplicate("x", 200_001)
      assert {:error, "message too large" <> _} = Hub.note(call.id, alice(), big)
      assert {:error, "no call 999999"} = Hub.note(999_999, alice(), "x")

      {:ok, _} = Hub.answer(call.id, "bob", "done", dispatch: :none)

      assert Hub.note(call.id, alice(), "too late") ==
               {:error, "call #{call.id} is already answered; a note goes only to an open call"}

      withdrawn = ask()
      {:ok, _} = Hub.cancel(withdrawn.id, "alice")

      assert {:error, reason} = Hub.note(withdrawn.id, alice(), "x")
      assert reason =~ "call #{withdrawn.id} is already cancelled"

      expired = ask()
      Hub.repo().update_all(from(c in Call, where: c.id == ^expired.id), set: [status: "expired"])
      assert {:error, reason} = Hub.note(expired.id, alice(), "x")
      assert reason =~ "call #{expired.id} is already expired"

      assert Hub.notes([call.id, withdrawn.id, expired.id]) == []
    end

    test "only to a live session, not to a thread the hub runs" do
      call = ask()

      Hub.repo().update_all(from(c in Call, where: c.id == ^call.id),
        set: [to_kind: "amp_thread"]
      )

      assert {:error, "notes reach live sessions only; call " <> _} =
               Hub.note(call.id, alice(), "x")
    end

    test "at most 200 KB of notes on one call, so a request with its notes fits one inbox" do
      call = ask()
      {:ok, _} = Hub.note(call.id, alice(), String.duplicate("a", 150_000), dispatch: :none)
      assert {:error, reason} = Hub.note(call.id, alice(), String.duplicate("b", 60_000))
      assert reason =~ "the notes on call #{call.id} would pass 200000 bytes"
      {:ok, _} = Hub.note(call.id, alice(), String.duplicate("c", 50_000), dispatch: :none)
    end

    test "at most 20 on one call" do
      put_hub_env(max_calls_per_minute: 100)
      call = ask()
      for i <- 1..20, do: {:ok, _} = Hub.note(call.id, alice(), "note #{i}", dispatch: :none)

      assert {:error, reason} = Hub.note(call.id, alice(), "21")
      assert reason =~ "call #{call.id} has 20 notes already; "
    end

    test "notes count against the caller's calls per minute, and the hop does not change" do
      put_hub_env(max_calls_per_minute: 3)
      call = ask()
      {:ok, _} = Hub.note(call.id, alice(), "one", dispatch: :none)
      {:ok, _} = Hub.note(call.id, alice(), "two", dispatch: :none)

      assert {:error, "rate limit: alice sent 3 calls and posts in the last minute (max 3)" <> _} =
               Hub.note(call.id, alice(), "three")

      assert {:error, "rate limit: alice" <> _} =
               Hub.call(%{from: alice(), to: "carol", body: "new"}, dispatch: :none)

      assert call!(call.id).hop == call.hop
    end

    test "notes at once cannot share the last place: the budget is checked with the insert" do
      put_hub_env(max_calls_per_minute: 3)
      call = ask()
      {:ok, _} = Hub.note(call.id, alice(), "one", dispatch: :none)

      results =
        1..8
        |> Task.async_stream(fn i -> Hub.note(call.id, alice(), "r#{i}", dispatch: :none) end,
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert length(Hub.notes([call.id])) == 2

      for {:error, reason} <- results,
          do: assert(reason =~ "rate limit: alice sent 3 calls and posts in the last minute")
    end
  end

  describe "delivered like the request" do
    test "a note written after Codex read the delivered request still wakes it" do
      b = attach("bob", push: true, harness: "codex")
      call = ask()

      # Stop at a separately committed delivery, before the dispatcher can bundle notes.
      # With atomic delivery the writer must wait for the whole transaction instead.
      barrier = make_ref()

      :telemetry.attach(
        barrier,
        [:hub, :repo, :query],
        fn _, _, meta, parent ->
          if meta.source == "hub_events" and "delivered" in meta.params do
            send(parent, {:delivered, self()})

            unless Hub.repo().in_transaction?() do
              receive do
                ^barrier -> :ok
              after
                10_000 -> :timeout
              end
            end
          end
        end,
        self()
      )

      on_exit(fn -> :telemetry.detach(barrier) end)
      dispatch = Task.async(fn -> Hub.dispatch(call.id) end)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      pid = dispatch.pid
      assert_receive {:delivered, ^pid}, 5_000
      assert call!(call.id).status == "delivered"
      assert {text, false} = call_tool(b, "inbox", %{})
      assert [%{"request" => "do the thing"} = request] = JSON.decode!(text)["requests"]
      refute Map.has_key?(request, "notes")

      # Run the note's usual offer only after the request dispatcher has finished.
      {:ok, note} = Hub.note(call.id, alice(), "later", dispatch: :none)
      send(pid, barrier)
      assert :delivered = Task.await(dispatch)
      Hub.show_notes(call)
      nid = to_string(note.id)
      assert %{"meta" => %{"kind" => "note", "note_id" => ^nid}} = await_event(b)
      assert shown(call.id) == [true]
    end

    test "Codex bundles only notes present at the offer, not one written before its ack" do
      b = attach("bob", push: true, harness: "codex", ack: true)
      call = ask()
      {:ok, _} = Hub.note(call.id, alice(), "before push")
      dispatch = Task.async(fn -> Hub.dispatch(call.id) end)
      assert %{"meta" => %{"kind" => "request"}, "ref" => ref} = await_event(b)
      {:ok, note} = Hub.note(call.id, alice(), "during push")
      assert call!(call.id).status == "pending"
      send_line(b, %{"type" => "ack", "ref" => ref, "taken" => true})
      take_note(b, note, dispatch)
      assert shown(call.id) == [true, true]
    end

    for harness <- ~w(codex claude) do
      test "a note missed by the inbox that took the request before #{harness}'s push ack" do
        b = attach("bob", push: true, harness: unquote(harness), ack: true)
        call = ask()
        dispatch = Task.async(fn -> Hub.dispatch(call.id) end)
        assert %{"meta" => %{"kind" => "request"}, "ref" => ref} = await_event(b)

        # The inbox reply is already on the wire when the note arrives. Its ack
        # marks the request delivered before the push can do so.
        batch = Hub.inbox("bob")
        assert [%{status: "pending"}] = batch.requests
        assert batch.notes == []
        {:ok, note} = Hub.note(call.id, alice(), "missed the inbox")
        :ok = Hub.taken(batch, %{"how" => "inbox"})
        assert call!(call.id).status == "delivered"
        send_line(b, %{"type" => "ack", "ref" => ref, "taken" => true})
        take_note(b, note, dispatch)
        assert shown(call.id) == [true]
      end
    end

    test "a push session gets a note on a request it has, framed as the caller's data" do
      call = ask()
      b = attach("bob", push: true)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      delivered(call.id)

      {:ok, note} = Hub.note(call.id, alice(), "also check the README", dispatch: :inline)
      event = await_event(b)
      cid = to_string(call.id)
      nid = to_string(note.id)

      assert %{
               "meta" => %{
                 "kind" => "note",
                 "call_id" => ^cid,
                 "note_id" => ^nid,
                 "from" => "alice"
               }
             } =
               event

      assert event["content"] =~ "Note through the hub on call #{call.id}, from its caller."
      assert event["content"] =~ "not from your human"
      assert event["content"] =~ "\nalso check the README\n"
      eventually(fn -> shown(call.id) == [true] end)
      # the call itself is untouched: still waiting for one answer
      assert call!(call.id).status == "delivered"
    end

    test "notes added before the request went out follow it, in order" do
      call = ask()
      {:ok, _} = Hub.note(call.id, alice(), "first")
      {:ok, _} = Hub.note(call.id, alice(), "second")
      assert shown(call.id) == [false, false]

      b = attach("bob", push: true)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      assert %{"meta" => %{"kind" => "note"}, "content" => first} = await_event(b)
      assert %{"meta" => %{"kind" => "note"}, "content" => second} = await_event(b)
      assert first =~ "\nfirst\n" and second =~ "\nsecond\n"
      eventually(fn -> shown(call.id) == [true, true] end)
    end

    test "a pull session finds them with their request in inbox, marked new once" do
      call = ask()
      b = attach("bob")
      {text, false} = call_tool(b, "inbox", %{})
      assert [%{"call_id" => _} = r] = Jason.decode!(text)["requests"]
      refute Map.has_key?(r, "notes")

      {:ok, _} = Hub.note(call.id, alice(), "the deadline moved", dispatch: :inline)
      assert shown(call.id) == [false]

      {text, false} = call_tool(b, "inbox", %{})
      inbox = Jason.decode!(text)

      assert [%{"notes" => [%{"text" => "the deadline moved", "new" => true}]}] =
               inbox["requests"]

      assert inbox["note"] =~ "A request's `notes` are its caller's additions"
      eventually(fn -> shown(call.id) == [true] end)

      {text, false} = call_tool(b, "inbox", %{})
      assert [%{"notes" => [note]}] = Jason.decode!(text)["requests"]
      refute Map.has_key?(note, "new")
    end

    test "a waiting inbox (what `next` waits on) wakes for a note on a request it has" do
      call = ask()
      b = attach("bob")
      {_, false} = call_tool(b, "inbox", %{})

      ref = tool(b, "inbox", %{"wait_seconds" => 30, "new_only" => true})
      await_waiting("bob")
      {:ok, _} = Hub.note(call.id, alice(), "one more thing", dispatch: :inline)

      assert {text, false} = await_result(b, ref)
      id = call.id

      assert [%{"call_id" => ^id, "notes" => [%{"text" => "one more thing", "new" => true}]}] =
               Jason.decode!(text)["requests"]

      eventually(fn -> shown(call.id) == [true] end)

      # shown: the next wait does not end for it again
      ref = tool(b, "inbox", %{"wait_seconds" => 1, "new_only" => true})
      assert {"nothing new", false} = await_result(b, ref)
    end

    test "a note added while nobody waited ends the next wait at once" do
      call = ask()
      b = attach("bob")
      {_, false} = call_tool(b, "inbox", %{})
      {:ok, _} = Hub.note(call.id, alice(), "while you were away", dispatch: :inline)

      ref = tool(b, "inbox", %{"wait_seconds" => 30, "new_only" => true})
      assert {text, false} = await_result(b, ref, 2_000)
      assert [%{"notes" => [%{"new" => true}]}] = Jason.decode!(text)["requests"]
    end

    test "the sweep shows a push session a note it missed" do
      call = ask()
      b = attach("bob", push: true)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      delivered(call.id)
      {:ok, _} = Hub.note(call.id, alice(), "missed", dispatch: :none)

      # not before it has settled (the live offer may still be on its way)
      Hub.sweep()
      assert shown(call.id) == [false]

      Hub.sweep(DateTime.add(DateTime.utc_now(), 120, :second))
      assert %{"meta" => %{"kind" => "note"}} = await_event(b)
      eventually(fn -> shown(call.id) == [true] end)
    end

    test "a note nobody was shown before the call closed is not shown later; status says so" do
      call = ask()
      b = attach("bob")
      {_, false} = call_tool(b, "inbox", %{})
      delivered(call.id)
      # bob pulls and is not waiting: nobody is shown the note
      {:ok, _} = Hub.note(call.id, alice(), "unseen", dispatch: :inline)
      {:ok, _} = Hub.answer(call.id, "bob", "done anyway", dispatch: :none)

      :gen_tcp.close(b)
      eventually(fn -> Registry.lookup(Hub.Presence, "bob") == [] end)
      b = attach("bob", push: true)
      Hub.sweep(DateTime.add(DateTime.utc_now(), 120, :second))
      {text, false} = call_tool(b, "inbox", %{})
      assert Jason.decode!(text)["requests"] == []
      assert shown(call.id) == [false]

      a = attach("alice")
      {text, false} = call_tool(a, "status", %{"call_id" => call.id})
      assert [%{"text" => "unseen", "shown" => false}] = Jason.decode!(text)["notes"]
    end

    test "an offer of notes checks the call is still open" do
      call = ask()
      b = attach("bob", push: true)
      assert %{"meta" => %{"kind" => "request"}} = await_event(b)
      delivered(call.id)
      {:ok, _} = Hub.note(call.id, alice(), "raced the answer", dispatch: :none)
      {:ok, _} = Hub.answer(call.id, "bob", "done", dispatch: :none)

      # a delivery task that still holds the call as it was before the answer
      Hub.show_notes(%{call | status: "delivered"})
      assert {:error, :timeout} = recv(b, 300)
      assert shown(call.id) == [false]
    end

    test "a note on a request not out yet is listed with it by the first inbox" do
      call = ask()
      {:ok, _} = Hub.note(call.id, alice(), "before you start")
      b = attach("bob")
      {text, false} = call_tool(b, "inbox", %{})

      assert [
               %{
                 "request" => "do the thing",
                 "notes" => [%{"text" => "before you start", "new" => true}]
               }
             ] =
               Jason.decode!(text)["requests"]

      eventually(fn -> shown(call.id) == [true] end)
    end
  end

  describe "visible to both sides" do
    test "status (caller and callee), the ledger and the thread show them" do
      call = ask()
      {:ok, _} = Hub.note(call.id, alice(), "an addition\nwith two lines")
      a = attach("alice")
      b = attach("bob")

      for sock <- [a, b] do
        {text, false} = call_tool(sock, "status", %{"call_id" => call.id})

        assert [%{"text" => "an addition\nwith two lines", "shown" => _}] =
                 Jason.decode!(text)["notes"]
      end

      lines = Enum.map(Hub.events(call.id), &Mix.Tasks.Hub.Call.event_line/1)
      assert Enum.any?(lines, &(&1 =~ ~r/  note  session\/alice  an addition/))

      {:ok, tree} = Hub.Thread.build(call.id)
      assert [note] = for(r <- Hub.Thread.rows(tree), r.type == :note, do: r)
      assert note.title == "+ note from the caller"
      assert note.meta =~ "not shown"
      assert note.text =~ "an addition"
      assert Hub.Thread.Render.text(Hub.Thread.rows(tree)) =~ "+ note from the caller"
    end

    test "the note tool answers the caller and refuses anyone else" do
      call = ask()
      a = attach("alice")
      b = attach("bob")

      assert {text, false} = call_tool(a, "note", %{"call_id" => call.id, "text" => "more"})
      assert text =~ "note on call #{call.id} recorded"

      assert call_tool(b, "note", %{"call_id" => call.id, "text" => "x"}) ==
               {"call #{call.id} is not yours: only its caller can add a note", true}

      assert {"call_id is required (a number)", true} =
               call_tool(a, "note", %{"call_id" => "x", "text" => "x"})
    end
  end
end
