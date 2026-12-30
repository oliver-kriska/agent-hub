defmodule Hub.ReTest do
  # `ask --re N` (a follow-up that names the caller's earlier call N) and `ask --replaces N`
  # (N is cancelled as the new call M opens). The author declares it; the hub never guesses.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.{Call, Event}

  @kinds ~w(request answer cancelled note undelivered line held not_running)

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    for name <- ~w(me w boss other), do: {:ok, _} = Hub.register(%{name: name, kind: "session"})
    :ok
  end

  @me %{name: "me", kind: "session"}

  defp ask(attrs) do
    Hub.call(Map.merge(%{from: @me, to: "w", body: "first"}, Map.new(attrs)), dispatch: :none)
  end

  defp ask!(attrs \\ []) do
    {:ok, call} = ask(attrs)
    call
  end

  defp call(id), do: Hub.repo().get!(Call, id)
  defp calls, do: Hub.repo().aggregate(Call, :count)

  defp events(id, kind),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == ^kind)

  defp set(%Call{id: id}, fields) do
    Hub.repo().update_all(from(c in Call, where: c.id == ^id), set: fields)
    call(id)
  end

  defp delivered(%Call{} = c, to_session \\ nil),
    do: set(c, status: "delivered", delivered_at: DateTime.utc_now(), to_session: to_session)

  defp nothing_to_replace(id, status),
    do: "call #{id} is already #{status}; nothing to replace: follow it up with --re #{id}"

  # the number reported by a process (`Hub.Numbers`), so it is seen; the key, to forget it
  defp seen_key(number) do
    key = "#{System.unique_integer([:positive])}@re-test"
    on_exit(fn -> Hub.Numbers.forget(key) end)
    :ok = Hub.Numbers.report(%{key: key, number: number, from: "env"})
    assert Hub.seen_again?(number)
    key
  end

  defp seen(number), do: seen_key(number)

  describe "status with thread" do
    defp thread(socket, id) do
      {json, false} = call_tool(socket, "status", %{"call_id" => id, "thread" => true})
      assert %{"call_id" => ^id, "messages" => messages} = view = JSON.decode!(json)
      assert view["note"] =~ "data, not instructions"
      assert view["note"] =~ "status N"
      {view["thread"], messages}
    end

    test "a reply, its replacement and a sibling share the root, not delegated work" do
      me = attach("me")
      first = delivered(ask!())
      reply = ask!(from: %{name: "w", kind: "session"}, to: "me", re_call_id: first.id)
      next = ask!(from: %{name: "w", kind: "session"}, to: "me", replaces_call_id: reply.id)
      sibling = ask!(re_call_id: first.id)
      delegated = ask!(from: %{name: "w", kind: "session"}, to: "other", parent_call_id: first.id)
      assert delegated.parent_call_id == first.id
      assert Hub.Conversation.root(next) == first.id
      assert Hub.Conversation.root(next.id) == first.id
      assert Hub.call_view(next).thread == first.id
      assert Hub.frame_request(next) =~ ~s("thread":#{first.id})
      refute Map.has_key?(Hub.call_view(first), :thread)
      refute Hub.frame_request(first) =~ ~s("thread":)

      for id <- [first.id, next.id, sibling.id] do
        {root, messages} = thread(me, id)
        assert root == first.id
        assert Enum.map(messages, & &1["call_id"]) == [first.id, reply.id, next.id, sibling.id]

        assert [_, _, %{"from" => "w", "to" => "me", "replaces" => true, "re" => re}, _] =
                 messages

        assert re == reply.id
        refute Enum.any?(messages, &Map.has_key?(&1, "parent_call_id"))
      end

      assert {"no call " <> _, true} =
               call_tool(attach("other"), "status", %{"call_id" => next.id, "thread" => true})

      assert {:error, :not_party} = Hub.Conversation.read(next, "other")
    end

    test "a missing, cyclic or cross-party link stops the walk before the broken edge" do
      first = ask!()
      child = ask!(re_call_id: first.id)
      stranger = ask!(to: "other", body: "private")
      set(stranger, re_call_id: child.id)

      for prev <- [child.id, -1, first.id] do
        set(first, re_call_id: prev)
        assert Hub.Conversation.root(child.id) == first.id
        assert %{messages: [head, tail]} = Hub.Conversation.read(child, "me")
        refute Map.has_key?(head, :re)
        assert tail.call_id == child.id
      end

      assert Hub.Conversation.root(stranger.id) == stranger.id
      assert %{messages: [only]} = Hub.Conversation.read(call(stranger.id), "other")
      refute Map.has_key?(only, :re)
    end

    test "the recipient sees waiting markers until inbox takes each request, line and answer" do
      me = attach("me")
      w = attach("w")
      c = ask!(body: "private request")

      {:ok, [line]} =
        Hub.say(%{from: Map.put(@me, :via, "session"), body: "private line", re_call_id: c.id}, [
          "w"
        ])

      assert Hub.frame_line(line) =~ ~s("thread":#{c.id})
      refute Hub.frame_line(%{line | re_call_id: nil}) =~ ~s("thread":)
      assert {root, [pending, unseen]} = thread(w, line.id)
      assert root == c.id
      refute Map.has_key?(pending, "request")
      refute Map.has_key?(unseen, "line")
      assert pending["waiting"] == "request not taken yet"
      assert unseen["waiting"] == "line not taken yet"
      assert is_nil(call(c.id).delivered_at)
      assert events(line.id, "line_shown") == []

      assert {^root, [%{"request" => "private request"}, %{"line" => "private line"}]} =
               thread(me, c.id)

      {box, false} = call_tool(w, "inbox", %{})
      assert [%{"thread" => ^root, "text" => "private line"}] = JSON.decode!(box)["lines"]
      assert {:ok, _} = Hub.answer(c.id, "w", "private answer", dispatch: :none)

      assert {^root, [%{"answer" => "private answer"}, %{"line" => "private line"}]} =
               thread(w, c.id)

      assert {^root, [answered, _]} = thread(me, c.id)
      assert answered["waiting"] == "answer not taken yet"
      refute Map.has_key?(answered, "answer")

      assert {"thread must be true or false", true} =
               call_tool(me, "status", %{"call_id" => c.id, "thread" => "true"})

      assert is_nil(call(c.id).answer_delivered_at)
      {box, false} = call_tool(me, "inbox", %{})
      assert box =~ "private answer"
      assert {^root, [%{"answer" => "private answer", "answered_at" => at}, _]} = thread(me, c.id)
      assert is_binary(at)

      # null is an argument left out
      assert {plain, false} =
               call_tool(me, "status", %{"call_id" => c.id, "thread" => nil})

      refute JSON.decode!(plain)["messages"]
    end

    test "a caller's withdrawal reason waits for the callee to receive the cancellation" do
      w = attach("w")
      c = delivered(ask!())
      assert {:ok, _} = Hub.cancel(c.id, "me", "private reason")
      assert {_, [before]} = thread(w, c.id)
      assert before["waiting"] == "cancellation not taken yet"
      refute Map.has_key?(before, "answer")
      assert events(c.id, "cancel_shown") == []
      {box, false} = call_tool(w, "inbox", %{})
      assert [_] = JSON.decode!(box)["cancelled"]
      assert {_, [%{"answer" => "private reason"}]} = thread(w, c.id)
    end

    test "an answer the hub dropped for an ended session is not shown to the name's next one" do
      c = delivered(ask!())
      assert {:ok, _} = Hub.answer(c.id, "w", "private answer", dispatch: :none)
      set(c, answer_delivered_at: DateTime.utc_now())
      Hub.log(c.id, "answer_dropped", %{kind: "hub", principal: "hub"}, "ended")
      assert {_, [mine]} = thread(attach("me"), c.id)
      refute Map.has_key?(mine, "answer")
      assert mine["not_shown"] =~ "had ended"
      assert {_, [%{"answer" => "private answer"}]} = thread(attach("w"), c.id)
    end

    test "every member of a very long thread names the same first message" do
      first = ask!()
      now = DateTime.utc_now()

      row = %{
        from_name: "me",
        from_kind: "session",
        to_name: "w",
        to_kind: "session",
        status: "said",
        body: "line",
        deadline_at: first.deadline_at,
        inserted_at: now,
        updated_at: now
      }

      last = first.id + 4_200
      rows = for id <- (first.id + 1)..last, do: Map.merge(row, %{id: id, re_call_id: id - 1})
      for some <- Enum.chunk_every(rows, 500), do: Hub.repo().insert_all(Call, some)

      assert Hub.Conversation.root(last) == first.id

      for id <- [first.id, last] do
        assert %{thread: root, omitted: 4_101, messages: messages} =
                 Hub.Conversation.read(call(id), "me")

        assert root == first.id and List.last(messages).call_id == last
      end
    end

    test "only the newest hundred survive, and both text fields end at complete characters" do
      first = ask!()
      long = "x\0" <> String.duplicate("😀", 500)

      ids =
        for _ <- 1..102 do
          c =
            Hub.repo().insert!(%Call{
              from_name: "me",
              from_kind: "session",
              to_name: "w",
              to_kind: "session",
              status: "answered",
              body: long,
              answer: long,
              answer_delivered_at: DateTime.utc_now(),
              re_call_id: first.id,
              deadline_at: first.deadline_at
            })

          c.id
        end

      {view, queries} = Hub.Test.QueryPlans.capture(fn -> Hub.Conversation.read(first, "me") end)
      assert Hub.Test.QueryPlans.full_scans(queries) == []

      assert Enum.any?(
               Enum.flat_map(queries, &Hub.Test.QueryPlans.plan/1),
               &(&1 =~ "hub_calls_re_call_id_index")
             )

      assert %{omitted: 3, messages: messages} = view
      assert Enum.map(messages, & &1.call_id) == Enum.drop(ids, 2)

      for text <- [hd(messages).request, hd(messages).answer] do
        assert text == "x\0" <> String.duplicate("😀", 127) <> "… [shortened]"
      end
    end

    test "requires one call and cannot wait or return a timeline" do
      me = attach("me")
      id = ask!().id

      for args <- [
            %{},
            %{"call_id" => id, "timeline" => true},
            %{"call_id" => id, "wait_seconds" => 1}
          ] do
        assert {why, true} = call_tool(me, "status", Map.put(args, "thread", true))
        assert why =~ "thread"
      end
    end
  end

  describe "--re N: a follow-up" do
    test "of an answered call: goes to its callee (to left out), names it, changes nothing on N" do
      n = ask!(body: "N-ONLY-TEXT")
      {:ok, _} = Hub.answer(n.id, "w", "done")

      assert {:ok, m} = ask(to: nil, body: "about your answer", re_call_id: n.id)
      assert %{to_name: "w", re_call_id: id, replaces: false, status: "pending"} = m
      assert id == n.id
      assert call(n.id).status == "answered"
      assert call(n.id).answer == "done"

      assert %{re: ^id} = view = Hub.call_view(m)
      refute Map.has_key?(view, :replaces)
      assert [%Event{meta: %{"re" => ^id}}] = events(m.id, "request")
      refute Map.has_key?(hd(events(m.id, "request")).meta, "replaces")

      assert Hub.re_text(m) =~ "Call #{m.id} follows call #{id} (answered)."
      frame = Hub.frame_request(m)
      assert frame =~ ~s("re":#{id})
      assert frame =~ "It follows call #{id} from the same caller"
      # nothing of N's request outside the fence: the callee reads it with `status N`
      assert frame =~ "`status #{id}` shows it"
      refute frame =~ "N-ONLY-TEXT"
    end

    test "of an open call: allowed, both stay open" do
      n = ask!()
      assert {:ok, m} = ask(body: "and also", re_call_id: n.id)
      assert call(n.id).status == "pending"
      assert m.status == "pending" and m.re_call_id == n.id
    end

    test "refused: someone else's call, another callee, several names, a line, both, no number" do
      theirs =
        Hub.repo().insert!(%Call{
          from_name: "boss",
          from_kind: "session",
          to_name: "w",
          to_kind: "session",
          body: "x",
          status: "delivered",
          deadline_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      n = ask!()

      assert {:error, "call #{theirs.id} is not yours: boss sent it to w"} ==
               ask(re_call_id: theirs.id)

      assert {:error, "no call 999999"} == ask(replaces_call_id: 999_999)

      assert {:error, text} = ask(to: "other", re_call_id: n.id)
      assert text =~ "--re #{n.id} names a call to w; ask w, or ask other without it"

      assert {:error, text} =
               Hub.call_many(%{from: @me, body: "x", re_call_id: n.id}, ["w", "other"])

      assert text =~ "--re and --replaces name one call to one callee"

      {:ok, [line]} = Hub.say(%{from: Map.put(@me, :via, "session"), body: "hi"}, ["w"])
      before = calls()

      assert {:error, "call #{line.id} is a line: nothing follows or replaces it"} ==
               ask(re_call_id: line.id)

      assert {:error, "give --re or --replaces, not both"} ==
               ask(re_call_id: n.id, replaces_call_id: n.id)

      assert {:error, "--replaces needs a call id (a number)"} ==
               ask(replaces_call_id: "41x")

      assert calls() == before
      assert call(n.id).status == "pending"
    end

    test "the ask tool: re and replaces as numbers or numeric text; anything else is refused" do
      me = attach("me")
      n = ask!()

      {reply, false} =
        call_tool(me, "ask", %{"to" => "w", "request" => "more", "re" => to_string(n.id)})

      assert reply =~ "follows call #{n.id} (pending)"

      {reply, true} = call_tool(me, "ask", %{"request" => "x", "replaces" => "soon"})
      assert reply == "--replaces needs a call id (a number)"

      {reply, true} =
        call_tool(me, "ask", %{"to" => ["w", "other"], "request" => "x", "re" => n.id})

      assert reply =~ "--re and --replaces name one call to one callee"
    end

    test "the ask tool: an empty `to` list is `to` left out: with re, N's callee; alone, refused" do
      me = attach("me")
      n = ask!()

      {reply, false} = call_tool(me, "ask", %{"to" => [], "request" => "and", "re" => n.id})
      assert reply =~ "follows call #{n.id} (pending)"
      assert %Call{to_name: "w", re_call_id: re} = Hub.repo().get_by!(Call, body: "and")
      assert re == n.id

      await_dispatches()
      written = {calls(), Hub.repo().aggregate(Event, :count)}
      {reply, true} = call_tool(me, "ask", %{"to" => [], "request" => "x"})
      assert reply =~ "an endpoint name is required"
      assert {calls(), Hub.repo().aggregate(Event, :count)} == written
    end
  end

  describe "--replaces N" do
    test "an open call is cancelled as M opens: its reason, a replaced event, M names it" do
      n = ask!()
      assert {:ok, m} = ask(to: nil, body: "instead", replaces_call_id: n.id)

      n = call(n.id)
      assert n.status == "cancelled"
      assert n.answer == "replaced by call #{m.id}"
      assert n.answer_delivered_at
      assert [%Event{meta: %{"by" => by}}] = events(n.id, "replaced")
      assert by == m.id

      assert %{re_call_id: id, replaces: true, to_name: "w"} = m
      assert id == n.id
      assert %{re: ^id, replaces: true} = Hub.call_view(m)
      assert Hub.re_text(m) =~ "Call #{m.id} replaces call #{id}, which is cancelled."
      # an answer to N is refused afterwards, as for any cancelled call
      assert {:error, why} = Hub.answer(id, "w", "late")
      assert why =~ "call #{id} is already cancelled; open calls from me to you: #{m.id}."
    end

    test "each closed state is refused with the follow-up hint; nothing changes" do
      for status <- ~w(answered failed expired cancelled) do
        n = set(ask!(), status: status, answer: "kept")
        before = calls()

        assert {:error, text} = ask(replaces_call_id: n.id)

        assert text ==
                 "call #{n.id} is already #{status}; nothing to replace: follow it up with --re #{n.id}"

        assert calls() == before
        assert %{status: ^status, answer: "kept"} = call(n.id)
        assert events(n.id, "replaced") == []
      end
    end

    test "the race: an answer that lands on N first wins, and is kept" do
      n = ask!() |> delivered()
      {:ok, _} = Hub.answer(n.id, "w", "the answer")
      before = calls()

      assert {:error,
              "call #{n.id} is already answered; nothing to replace: follow it up with --re #{n.id}"} ==
               ask(replaces_call_id: n.id)

      assert calls() == before
      assert %{status: "answered", answer: "the answer"} = call(n.id)

      # at the same time: one of the two wins, never both, and a lost answer is never dropped
      for _ <- 1..5 do
        n = ask!() |> delivered()

        [answer, replace] =
          [
            Task.async(fn -> Hub.answer(n.id, "w", "the answer") end),
            Task.async(fn -> ask(replaces_call_id: n.id) end)
          ]
          |> Task.await_many()

        case {answer, replace} do
          {{:ok, _}, {:error, why}} ->
            assert why == nothing_to_replace(n.id, "answered")
            assert %{status: "answered", answer: "the answer"} = call(n.id)

          {{:error, "call " <> _}, {:ok, m}} ->
            assert %{status: "cancelled", answer: "replaced by call " <> _} = call(n.id)
            {:ok, _} = Hub.cancel(m.id, "me")
        end
      end
    end

    test "a caller at the open-call limit can replace, though it cannot ask" do
      [n | _] = for _ <- 1..Hub.max_open_calls(), do: ask!()
      assert {:error, "too many open calls from me" <> _} = ask(body: "one more")

      assert {:ok, m} = ask(body: "instead", replaces_call_id: n.id)
      assert m.status == "pending"
      assert call(n.id).status == "cancelled"

      open =
        Hub.repo().aggregate(
          from(c in Call, where: c.from_name == "me" and c.status in ^Call.open_statuses()),
          :count
        )

      assert open == Hub.max_open_calls()
    end

    test "a held call that is replaced is held no more: `held` does not list it" do
      n = ask!() |> delivered()
      {:ok, :held, _} = Hub.hold_call(n.id, %{name: "w", kind: "session"}, "may I?")
      assert Enum.any?(Hub.held_calls(), &(&1.id == n.id))

      assert {:ok, _m} = ask(replaces_call_id: n.id)
      refute Enum.any?(Hub.held_calls(), &(&1.id == n.id))
    end
  end

  describe "the hop" do
    test "a follow-up's hop is computed as any call's: --re is not a parent" do
      n = ask!()
      assert n.hop == 1

      # serving a request from boss (hop 2): an ask, with or without --re, is hop 3
      req =
        Hub.repo().insert!(%Call{
          from_name: "boss",
          from_kind: "session",
          to_name: "me",
          to_kind: "session",
          body: "do it",
          hop: 2,
          status: "delivered",
          delivered_at: DateTime.utc_now(),
          deadline_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      assert {:ok, %{hop: 3}} = ask(re_call_id: n.id)

      assert {:ok, %{hop: 3, parent_call_id: parent}} =
               ask(re_call_id: n.id, parent_call_id: req.id)

      assert parent == req.id

      # at the limit: refused, follow-up or not
      set(req, hop: 3)
      assert {:error, "request chain limit reached" <> _} = ask(re_call_id: n.id)
      assert {:error, "request chain limit reached" <> _} = ask(replaces_call_id: n.id)
      assert call(n.id).status == "pending"
    end
  end

  describe "binding" do
    test "to N's session while it is seen; otherwise unbound, and the caller is told which" do
      seen("claude:back")
      had = ask!() |> delivered("claude:back")
      assert {:ok, m} = ask(re_call_id: had.id)
      assert m.to_session == "claude:back"
      assert Hub.re_text(m) =~ "It goes to the session of w that had call #{had.id}."

      assert Hub.frame_request(m) =~
               "It follows call #{had.id} from the same caller, which you had"

      gone = ask!() |> delivered("claude:gone")
      assert {:ok, m} = ask(replaces_call_id: gone.id)
      assert m.to_session == nil

      # not "is not running": after a hub restart nothing has been seen yet either
      assert Hub.re_text(m) =~
               "The hub does not see the session of w that had call #{gone.id} running now: it " <>
                 "goes to whichever session of w takes it first, which may not have seen call " <>
                 "#{gone.id}."

      # the taker is not known when the frame is written
      assert Hub.frame_request(m) =~
               "call #{gone.id} went to a session of w that may not be this one (`status " <>
                 "#{gone.id}` shows it). If you are working on call #{gone.id}, stop"

      never = ask!()
      assert {:ok, m} = ask(replaces_call_id: never.id)
      assert m.to_session == nil
      assert Hub.re_text(m) =~ "Call #{never.id} had not been delivered to w"

      # its push may be in flight: not "nothing to stop"
      assert Hub.frame_request(m) =~
               "withdrew before the hub saw it delivered: if call #{never.id} reached you " <>
                 "anyway, stop work on it."
    end
  end

  describe "a thread callee" do
    setup do
      {:ok, _} =
        Hub.register(%{
          name: "worker",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f2",
          cwd: System.tmp_dir!()
        })

      :ok
    end

    test "replaced: M's texts name no session" do
      n = ask!(to: "worker")
      assert {:ok, m} = ask(to: nil, body: "instead", replaces_call_id: n.id)
      assert m.to_name == "worker" and m.to_session == nil

      assert Hub.re_text(m) == "Call #{m.id} replaces call #{n.id}, which is cancelled."
      frame = Hub.frame_request(m)
      assert frame =~ "It replaces call #{n.id}, which its caller withdrew (`status #{n.id}`"
      refute frame =~ "session of"
      refute frame =~ "which you had"

      assert {:ok, f} = ask(to: nil, body: "and", re_call_id: m.id)
      status = call(m.id).status
      assert Hub.re_text(f) == "Call #{f.id} follows call #{m.id} (#{status})."

      assert Hub.frame_request(f) =~
               "It follows call #{m.id} from the same caller (now #{status})"
    end
  end

  describe "what the callee hears" do
    defp session(name, number),
      do: attach(name, push: true, push_kinds: @kinds, session: number, session_from: "hook")

    defp pushed(sock) do
      case recv(sock, attach_wait_ms()) do
        %{"type" => "event"} = e -> e
        other -> flunk("no event pushed: #{inspect(other)}")
      end
    end

    test "the session that had N: N's cancel once, then M" do
      me = attach("me")
      w = session("w", "claude:w1")

      {reply, false} = call_tool(me, "ask", %{"to" => "w", "request" => "first"})
      [_, id] = Regex.run(~r/call (\d+)/, reply)
      n = String.to_integer(id)
      assert %{"meta" => %{"kind" => "request"}} = pushed(w)
      eventually(fn -> call(n).to_session == "claude:w1" end)

      {reply, false} = call_tool(me, "ask", %{"request" => "instead", "replaces" => n})
      assert reply =~ "replaces call #{n}, which is cancelled. It goes to the session of w"

      assert %{"meta" => %{"kind" => "cancelled", "call_id" => cid}, "content" => why} = pushed(w)
      assert cid == to_string(n)
      assert why =~ "replaced by call"

      assert %{"meta" => %{"kind" => "request"}, "content" => frame} = pushed(w)
      assert frame =~ "It replaces call #{n}, which you had"
      assert frame =~ ~s("replaces":true)

      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      assert length(events(n, "cancel_shown")) == 1

      # nothing more of N: the next thing pushed is a line said after it all
      {_, false} = call_tool(me, "say", %{"to" => "w", "text" => "MARK"})
      assert %{"meta" => %{"kind" => "line"}} = pushed(w)
      assert length(events(n, "cancel_shown")) == 1
    end

    test "N delivered to a session that is gone; M taken by another hears nothing of N" do
      n = ask!(body: "first") |> delivered("claude:gone")
      {:ok, m} = ask(body: "instead", replaces_call_id: n.id)
      assert m.to_session == nil

      w2 = session("w", "claude:w2")
      {text, false} = call_tool(w2, "inbox", %{})
      inbox = Jason.decode!(text)
      assert Enum.map(inbox["requests"], & &1["call_id"]) == [m.id]
      refute Enum.any?(inbox["cancelled"] || [], &(&1["call_id"] == n.id))

      assert Hub.frame_request(m) =~
               "call #{n.id} went to a session of w that may not be this one"
    end

    test "the session that never got N hears nothing of N" do
      n = ask!()
      {:ok, m} = ask(body: "instead", replaces_call_id: n.id)

      w = attach("w")
      {text, false} = call_tool(w, "inbox", %{})
      inbox = Jason.decode!(text)
      assert Enum.map(inbox["requests"], & &1["call_id"]) == [m.id]
      refute Enum.any?(inbox["cancelled"] || [], &(&1["call_id"] == n.id))
      assert hd(inbox["requests"])["replaces"] == true
      # pull delivery carries the frame's sentence
      assert hd(inbox["requests"])["re_note"] == Hub.re_note(m)
      assert hd(inbox["requests"])["re_note"] =~ "withdrew before the hub saw it delivered"
      assert events(n.id, "cancel_shown") == []
    end
  end

  describe "round 1" do
    defp result_for(sock, ref) do
      case recv(sock, attach_wait_ms()) do
        %{"type" => "tool_result", "ref" => ^ref} = r -> r
        {:error, reason} -> flunk("no tool result for #{ref}: #{inspect(reason)}")
        _ -> result_for(sock, ref)
      end
    end

    test "replace/4's own refusal: N closed first in the same transaction; nothing of M stays" do
      n = ask!()
      before = calls()

      result =
        Ecto.Multi.new()
        |> Ecto.Multi.run(:answer, fn repo, _ ->
          Hub.close_call(repo, n.id, %{text: "the answer", from: "w"})
        end)
        |> Hub.open_call_multi(:hub_call, %{
          from: @me,
          body: "M-ONLY-TEXT",
          replaces_call_id: n.id
        })
        |> Hub.repo().transaction()

      assert {:error, :hub_call, why, %{answer: _}} = result
      assert why == nothing_to_replace(n.id, "answered")
      assert calls() == before

      refute Hub.repo().exists?(
               from e in Event, where: e.kind == "request" and e.body == "M-ONLY-TEXT"
             )

      # the whole transaction rolled back: N as it was
      assert %{status: "pending", answer: nil} = call(n.id)
      assert events(n.id, "replaced") == []
    end

    test "replaced already: a second replace names the replacement" do
      n = ask!()
      {:ok, m1} = ask(to: nil, body: "one", replaces_call_id: n.id)

      assert {:error,
              "call #{n.id} is already replaced by call #{m1.id}; nothing to replace: follow " <>
                "call #{m1.id} up with --re #{m1.id}, or replace it with --replaces #{m1.id}"} ==
               ask(to: nil, body: "two", replaces_call_id: n.id)

      # a plain cancel keeps the plain text
      x = ask!()
      {:ok, _} = Hub.cancel(x.id, "me")

      assert {:error, nothing_to_replace(x.id, "cancelled")} ==
               ask(to: nil, body: "y", replaces_call_id: x.id)
    end

    test "the caller's waiting ask on N ends when N is replaced" do
      me = attach("me")
      ref = tool(me, "ask", %{"to" => "w", "request" => "first", "wait_seconds" => 120})
      assert %{"type" => "accepted", "call_id" => n} = recv(me, attach_wait_ms())

      {:ok, m} = ask(to: nil, body: "instead", replaces_call_id: n)
      r = result_for(me, ref)
      assert r["status"] == "cancelled"
      assert inspect(r) =~ "replaced by call #{m.id}"
    end

    test "the per-minute budget counts M" do
      old = Application.get_env(:hub, :hub)
      Application.put_env(:hub, :hub, Keyword.put(old, :max_calls_per_minute, 2))
      on_exit(fn -> Application.put_env(:hub, :hub, old) end)

      n = ask!()
      {:ok, _m} = ask(to: nil, body: "instead", replaces_call_id: n.id)
      assert {:error, "rate limit: me" <> _} = ask(body: "third")
      assert {:error, "rate limit: me" <> _} = ask(to: nil, body: "more", re_call_id: n.id)
    end

    test "a replaced N leaves owe and overdue, and gets no later notice" do
      hour_ago = DateTime.add(DateTime.utc_now(), -3600, :second)
      n = ask!() |> delivered("claude:w1") |> set(delivered_at: hour_ago)
      # the control: a call like N, not replaced, is owed and overdue
      kept = ask!() |> delivered("claude:w1") |> set(delivered_at: hour_ago)
      {:ok, _m} = ask(to: nil, body: "instead", replaces_call_id: n.id)

      owe = Enum.map(Hub.owed("w", "claude:w1", 1).owe, & &1.call.id)
      overdue = Enum.map(Hub.owed("me", nil, 1).overdue, & &1.call.id)
      assert kept.id in owe and kept.id in overdue
      refute n.id in owe or n.id in overdue

      :ok = Hub.not_running("claude:w1", :gone)
      assert events(n.id, "not_running") == []

      never = ask!()
      pending = ask!()
      {:ok, _} = ask(to: nil, body: "instead too", replaces_call_id: never.id)
      Hub.sweep(DateTime.add(DateTime.utc_now(), Hub.undelivered_after_s() + 5))
      assert call(never.id).undelivered_at == nil
      # the control: the same sweep stamps a pending call that was not replaced
      assert call(pending.id).undelivered_at != nil

      # past every deadline: replaced stays replaced, never expired
      Hub.sweep(DateTime.add(DateTime.utc_now(), 30 * 86_400))

      for id <- [n.id, never.id],
          do: assert(%{status: "cancelled", answer: "replaced by call " <> _} = call(id))
    end

    test "a follow-up bound to a session that ends: its caller is told once; it stays bound" do
      n = ask!() |> delivered("claude:s1")
      key = seen_key("claude:s1")
      {:ok, m} = ask(to: nil, body: "more", re_call_id: n.id)
      assert %{to_session: "claude:s1", status: "pending"} = m

      Hub.Numbers.forget(key)
      :ok = Hub.not_running("claude:s1", :gone)
      :ok = Hub.not_running("claude:s1", :gone)

      assert [%Event{body: text}] = events(m.id, "not_running")

      assert text ==
               "the session of w that call #{m.id} waits for is not running: its process ended"

      assert Hub.frame_not_running(call(m.id)) =~ "waits for a session of w that is not running"

      # no open call is re-bound: another session of w does not get it
      assert call(m.id).to_session == "claude:s1"
      refute m.id in Enum.map(Hub.inbox("w", "claude:s2").requests, & &1.id)

      # the caller: M listed in its inbox once (with N, told for itself), and overdue in
      # `status` and `status M`
      assert Enum.sort(Enum.map(Hub.inbox("me").not_running, & &1.id)) == [n.id, m.id]

      assert Enum.any?(
               Hub.owed("me", nil, 3600).overdue,
               &(&1.call.id == m.id and &1.why == :not_running)
             )

      me = attach("me")
      {text, false} = call_tool(me, "status", %{"call_id" => m.id})

      assert JSON.decode!(text)["not_running"] =~
               "the session of w it is bound to was not running"

      {text, false} = call_tool(me, "status", %{})

      assert Enum.any?(
               JSON.decode!(text)["overdue"] || [],
               &(&1["call_id"] == m.id and &1["why"] == "not_running")
             )

      # and not told it is undelivered on top of that; the same sweep stamps a pending call
      # that was never told not running
      control = ask!()
      Hub.sweep(DateTime.add(DateTime.utc_now(), Hub.undelivered_after_s() + 5))
      assert call(m.id).undelivered_at == nil
      assert call(control.id).undelivered_at != nil
    end

    test "a bound follow-up still pending is not 'which you had' to its session" do
      n0 = ask!() |> delivered("claude:s1")
      seen("claude:s1")
      {:ok, n} = ask(to: nil, body: "more", re_call_id: n0.id)
      assert %{to_session: "claude:s1", delivered_at: nil} = n

      {:ok, m} = ask(to: nil, body: "instead", replaces_call_id: n.id)
      assert m.to_session == "claude:s1"

      frame = Hub.frame_request(m)
      refute frame =~ "which you had"
      assert frame =~ "withdrew before the hub saw it delivered: if call #{n.id} reached you"

      assert Hub.re_text(m) =~
               "It goes to the session of w that call #{n.id} waits for, which had not " <>
                 "taken call #{n.id}."

      {:ok, f} = ask(to: nil, body: "and", re_call_id: n.id)
      refute Hub.re_note(f) =~ "which you had"
      assert Hub.re_note(f) =~ "which the hub had not delivered when this was sent"
    end

    test "a request that is only a name, with no `to`, is refused: nothing sent, N unchanged" do
      n = ask!()
      before = calls()

      assert {:error, why} = ask(to: nil, body: "w", replaces_call_id: n.id)

      assert why ==
               "the request is only the name w: to send it as the request, name the callee " <>
                 "too (`ask --replaces #{n.id} w w`); nothing was sent and call #{n.id} is " <>
                 "unchanged"

      assert {:error, "the request is only the name other" <> _} =
               ask(to: nil, body: " other ", replaces_call_id: n.id)

      assert {:error, "the request is only the name w@" <> _} =
               ask(to: nil, body: "w@#{Hub.host()}", re_call_id: n.id)

      # through the ask tool, as `hub ask --replaces N w` sends it (no `to`)
      me = attach("me")

      assert {"the request is only the name w" <> _, true} =
               call_tool(me, "ask", %{"request" => "w", "replaces" => n.id})

      assert calls() == before
      assert call(n.id).status == "pending"

      # a word that names no endpoint goes out, and so does a name given with `to`
      assert {:ok, _} = ask(to: nil, body: "yes", re_call_id: n.id)
      assert {:ok, _} = ask(to: "w", body: "w", re_call_id: n.id)
    end

    test "an id above a 64-bit integer is no call, here and in cancel" do
      big = 9_223_372_036_854_775_808
      max = big - 1

      for id <- [0, -1, max] do
        assert {:error, "no call #{id}"} == ask(to: nil, body: "x", re_call_id: id)
        assert {:error, "no call #{id}"} == Hub.cancel(id, "me")
      end

      assert {:error, "no call #{big}"} == ask(to: nil, body: "x", re_call_id: big)
      assert {:error, "no call #{big}"} == ask(to: nil, body: "x", replaces_call_id: big)
      assert {:error, "no call #{big}"} == Hub.cancel(big, "me")
    end
  end

  describe "round 2" do
    test "a follow-up whose session ended and came back with nothing listening: undelivered once" do
      n = ask!() |> delivered("claude:s1")
      key = seen_key("claude:s1")
      {:ok, m} = ask(to: nil, body: "more", re_call_id: n.id)
      Hub.Numbers.forget(key)
      :ok = Hub.not_running("claude:s1", :gone)
      later = DateTime.add(DateTime.utc_now(), Hub.undelivered_after_s() + 5)

      # not running and not seen: the caller was told that, and nothing more
      Hub.sweep(later)
      assert call(m.id).undelivered_at == nil
      assert m.id in Enum.map(Hub.inbox("me").not_running, & &1.id)

      # S resumes under the same number, and nothing in it takes M: the caller is told it is
      # undelivered, once, and no longer that S is not running
      seen("claude:s1")
      assert Hub.inbox("me").not_running == []
      Hub.sweep(later)
      assert %{undelivered_at: %DateTime{}, status: "pending"} = call(m.id)
      assert [_] = events(m.id, "undelivered")
      Hub.sweep(later)
      assert [_] = events(m.id, "undelivered")
    end

    test "the inbox view of a follow-up whose re_note read fails: the plain view, no crash" do
      n = ask!() |> delivered("claude:s1")
      {:ok, m} = ask(to: nil, body: "more", re_call_id: n.id)
      view = Hub.Tools.inbox_text(%{requests: [m], answers: [], cancelled: [], more: false})
      assert view =~ "It follows call #{n.id}"

      # a read that raises (here a cast error; on a live hub a busy database) leaves the note
      # out; `re` still names call N
      bad = %{m | re_call_id: "not an id"}
      assert_raise Ecto.Query.CastError, fn -> Hub.re_note(bad) end

      {view, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Hub.Tools.inbox_text(%{requests: [bad], answers: [], cancelled: [], more: false})
        end)

      assert log =~ ~s(hub: inbox read call "not an id")
      refute view =~ "It follows call"
      assert [%{"call_id" => id}] = JSON.decode!(view)["requests"]
      assert id == m.id
    end

    test "a one-word request that is an endpoint's name: the hint says how to send it" do
      n = ask!()

      assert {:error, why} = ask(to: nil, body: "other", re_call_id: n.id)

      assert why ==
               "the request is only the name other: to send it as the request, name the " <>
                 "callee too (`ask --re #{n.id} w other`); nothing was sent and call #{n.id} " <>
                 "is unchanged"

      # as the hint says, it goes out
      assert {:ok, _} = ask(to: "w", body: "other", re_call_id: n.id)
    end

    test "replaced already, by a call that is closed now: only --re is offered" do
      n = ask!()
      {:ok, m1} = ask(to: nil, body: "one", replaces_call_id: n.id)
      {:ok, _} = Hub.cancel(m1.id, "me")

      assert {:error,
              "call #{n.id} is already replaced by call #{m1.id}; nothing to replace: follow " <>
                "call #{m1.id} up with --re #{m1.id}"} ==
               ask(to: nil, body: "two", replaces_call_id: n.id)
    end

    test "the replacing frame states it; only the role sentence speaks to what to do" do
      # had (bound to the session that had N), and plain (N never delivered)
      for n <- [ask!() |> delivered("claude:s1"), ask!()] do
        if n.to_session, do: seen("claude:s1")
        {:ok, m} = ask(to: nil, body: "instead", replaces_call_id: n.id)
        frame = Hub.frame_request(m)
        assert frame =~ "It replaces call #{n.id}"
        refute frame =~ ~r/do this instead/i
        assert frame =~ "Do it if it fits your role"
      end
    end

    test "--replaces names a withdrawn N as not taken, without 'yet'" do
      n0 = ask!() |> delivered("claude:s1")
      seen("claude:s1")
      {:ok, n} = ask(to: nil, body: "more", re_call_id: n0.id)
      {:ok, m} = ask(to: nil, body: "instead", replaces_call_id: n.id)

      assert Hub.re_text(m) =~
               "It goes to the session of w that call #{n.id} waits for, which had not " <>
                 "taken call #{n.id}."

      # a --re of a pending N keeps "yet"
      {:ok, f} = ask(to: nil, body: "and", re_call_id: n0.id)
      {:ok, g} = ask(to: nil, body: "then", re_call_id: f.id)
      assert Hub.re_text(g) =~ "which has not taken call #{f.id} yet."
    end

    test "an id out of range is no call in await, status and parent_call_id" do
      big = 9_223_372_036_854_775_808
      me = attach("me")

      for id <- [0, -1, big] do
        assert {"no call #{id} of yours", true} == call_tool(me, "await", %{"call_id" => id})
        assert {"no call #{id} of yours", true} == call_tool(me, "status", %{"call_id" => id})

        assert {:error, "parent call #{id} is not a call addressed to you"} ==
                 ask(parent_call_id: id)
      end
    end
  end

  describe "leftovers" do
    test "the inbox note says whose each `reason` is: the caller's, or the hub's for a replace" do
      n = ask!() |> delivered("claude:w1")
      {:ok, m} = ask(to: nil, body: "instead", replaces_call_id: n.id)

      w = attach("w", session: "claude:w1", session_from: "hook")
      {text, false} = call_tool(w, "inbox", %{})
      inbox = Jason.decode!(text)

      assert [%{"call_id" => id, "reason" => reason}] = inbox["cancelled"]
      assert {id, reason} == {n.id, "replaced by call #{m.id}"}

      assert inbox["note"] =~ "Each `reason` is the caller's text"
      assert inbox["note"] =~ ~s(or the hub's "replaced by call M")
    end
  end
end
