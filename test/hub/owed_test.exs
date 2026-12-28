defmodule Hub.OwedTest do
  # `status` without a call id: `owe` (requests to you, neither answered nor held) and
  # `overdue` (your calls gone quiet, or whose callee's session is not running), and on
  # `open_calls` the `on_hold` and `undelivered` marks. Read-only.
  use Hub.DataCase, async: false

  setup do
    for name <- ~w(me boss w other), do: {:ok, _} = Hub.register(%{name: name, kind: "session"})
    %{ep: Hub.repo().get_by!(Hub.Endpoint, name: "me")}
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(), -round(minutes * 60), :second)

  defp row(attrs) do
    Hub.repo().insert!(
      struct(
        %Hub.Call{
          from_kind: "session",
          to_kind: "session",
          body: "do it",
          status: "delivered",
          deadline_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        },
        attrs
      )
    )
  end

  # to me from boss, delivered `minutes` ago
  defp request(minutes, attrs \\ []),
    do: row([from_name: "boss", to_name: "me", delivered_at: ago(minutes)] ++ attrs)

  # from me to w, delivered `minutes` ago
  defp mine(minutes, attrs \\ []),
    do: row([from_name: "me", to_name: "w", delivered_at: ago(minutes)] ++ attrs)

  defp event(call, kind, minutes, meta \\ %{}) do
    Hub.repo().insert!(%Hub.Event{
      call_id: call.id,
      kind: kind,
      sender_kind: "hub",
      sender_principal: "test",
      meta: meta,
      inserted_at: ago(minutes)
    })
  end

  defp status(ep, args \\ %{}) do
    assert {:reply, json, false} = Hub.Tools.handle("status", args, ep)
    Jason.decode!(json)
  end

  defp ids(items), do: Enum.map(items, & &1["call_id"])
  defp as(ep, number), do: %{ep | number: number}

  defp asked(ep) do
    assert {:reply, json, false} = Hub.Tools.run("asked", %{}, ep)
    Jason.decode!(json)["asked"]
  end

  test "asked keeps unseen and delivered questions in ask order, without taking mail", %{ep: ep} do
    ep = as(ep, "claude:here")
    delivered = request(3, inserted_at: ago(10), to_session: ep.number, body: "First?\nQ//hidden")

    unseen =
      request(0,
        status: "pending",
        delivered_at: nil,
        inserted_at: ago(30),
        body: String.duplicate("x", 120)
      )

    request(8, held_at: ago(7), held_reason: "which?")
    request(5, to_session: "claude:elsewhere")
    request(1, status: "pending", to_session: "claude:elsewhere")
    request(6, deadline_at: ago(1))
    mine(1)
    caller = %{name: "boss", kind: "session"}
    callee = %{name: "me", kind: "session"}
    {:ok, _} = Hub.progress(unseen.id, callee, "earlier")
    {:ok, _} = Hub.note(unseen.id, caller, "Latest note\nN//hidden")
    {:ok, _} = Hub.note(delivered.id, caller, "older", dispatch: :none)
    {:ok, _} = Hub.progress(delivered.id, callee, "Latest progress")

    for _ <- 1..2 do
      assert [a, b] = asked(ep)
      assert ids([a, b]) == [unseen.id, delivered.id]
      assert a["request"] == String.duplicate("x", 96)
      assert %{"from" => "boss", "status" => "pending", "age" => _, "deadline_at" => _} = a
      assert %{"kind" => "note", "text" => "Latest note"} = a["latest"]
      assert %{"status" => "delivered", "request" => "First?"} = b
      assert %{"kind" => "progress", "text" => "Latest progress"} = b["latest"]
    end

    assert Hub.repo().get!(Hub.Call, unseen.id) == unseen
    assert Hub.repo().get!(Hub.Call, delivered.id) == delivered
    assert [%{shown: false}, %{shown: false}] = Hub.notes([unseen.id, delivered.id])
  end

  test "asked drops answered, cancelled and expired questions, taken or not", %{ep: ep} do
    for state <- ["pending", "delivered"] do
      at = if state == "delivered", do: ago(2)
      [answer, cancel, expire] = for _ <- 1..3, do: request(2, status: state, delivered_at: at)
      assert ids(asked(ep)) == [answer.id, cancel.id, expire.id]
      assert {:ok, _} = Hub.answer(answer.id, "me", "blue")
      assert {:ok, _} = Hub.cancel(cancel.id, "boss")
      assert ids(asked(ep)) == [expire.id]
      Hub.sweep(DateTime.add(expire.deadline_at, 1))
      assert Hub.repo().get!(Hub.Call, expire.id).status == "expired"
      assert asked(ep) == []
    end
  end

  describe "owe" do
    test "requests delivered to you, oldest delivery first, with how and the first line", %{
      ep: ep
    } do
      newer = request(5, body: "second\nmore text")
      older = request(50, body: String.duplicate("x", 120))
      event(older, "delivered", 50, %{"how" => "push"})
      event(newer, "delivered", 5, %{"how" => "waiting"})
      event(newer, "progress", 2)

      # not owed: not delivered yet, answered, a line, held, someone else's
      request(1, status: "pending", delivered_at: nil)
      request(1, status: "answered")
      request(1, status: "said")
      request(60, held_at: ago(30), held_reason: "may I?")
      row(from_name: "boss", to_name: "other", delivered_at: ago(1))

      out = status(ep)
      assert ids(out["owe"]) == [older.id, newer.id]
      assert out["held"] == 1
      refute Map.has_key?(out, "owe_more")

      [o, n] = out["owe"]
      assert %{"from" => "boss", "how" => "pushed", "request" => request} = o
      assert request == String.duplicate("x", 96)
      refute Map.has_key?(o, "last_progress_at")
      assert %{"how" => "taken", "request" => "second", "last_progress_at" => _} = n
      # the open calls are as before
      assert out["open_calls"] == []
    end

    test "a delivery an adapter made (no `how`) is listed without it", %{ep: ep} do
      request(3)
      assert [item] = status(ep)["owe"]
      refute Map.has_key?(item, "how")
    end

    test "the first line with text in it; the first delivery's `how`", %{ep: ep} do
      call = request(3, body: "\n\n  the job\r\nthe rest")
      event(call, "delivered", 3, %{"how" => "inbox"})
      event(call, "delivered", 1, %{"how" => "push"})

      assert [%{"request" => "the job", "how" => "listed"}] = status(ep)["owe"]
    end

    test "control characters in the first line become spaces: a terminal acts on none", %{
      ep: ep
    } do
      request(2, body: "a\rb\e[2Jc\u202Ed\u2028e\u0007f\nthe rest")

      assert [%{"request" => "a b [2Jc d e f"}] = status(ep)["owe"]
    end

    test "delivered at the same time: the lower call id first", %{ep: ep} do
      at = ago(10)
      calls = for _ <- 1..3, do: request(0, delivered_at: at)
      assert ids(status(ep)["owe"]) == Enum.map(calls, & &1.id)
    end

    test "cut at 50, with how many more", %{ep: ep} do
      for m <- 1..52, do: request(m)
      out = status(ep)
      assert length(out["owe"]) == 50
      assert out["owe_more"] == 2
    end
  end

  describe "overdue" do
    test "quiet since the last sign: progress 31 minutes ago is overdue, 29 is not", %{ep: ep} do
      quiet = mine(120)
      event(quiet, "progress", 31)
      alive = mine(120)
      event(alive, "progress", 29)
      fresh = mine(10)
      silent = mine(45)

      out = status(ep)
      assert ids(out["overdue"]) == [silent.id, quiet.id]
      assert Enum.all?(out["overdue"], &(&1["why"] == "quiet" and &1["to"] == "w"))
      assert out["overdue_after"] =~ "30 min"

      # a shorter threshold takes the 10-minute one too
      assert ids(status(ep, %{"overdue_minutes" => 5})["overdue"]) ==
               [silent.id, quiet.id, alive.id, fresh.id]

      assert ids(status(ep, %{"overdue_minutes" => "40"})["overdue"]) == [silent.id]
    end

    test "a held call waits for a person: not overdue", %{ep: ep} do
      held = mine(120, held_at: ago(100), held_reason: "may I?")
      event(held, "not_running", 50)
      assert status(ep)["overdue"] == []
    end

    test "the same last sign: the lower call id first", %{ep: ep} do
      at = ago(60)
      calls = for _ <- 1..3, do: mine(0, delivered_at: at)
      assert ids(status(ep)["overdue"]) == Enum.map(calls, & &1.id)
    end

    test "overdue_minutes 1 and 1440 are taken, as a number or text", %{ep: ep} do
      call = mine(2)

      for {m, listed} <- [{1, [call.id]}, {"1", [call.id]}, {1440, []}, {"1440", []}] do
        out = status(ep, %{"overdue_minutes" => m})
        assert ids(out["overdue"]) == listed
        assert out["overdue_after"] =~ "#{m} min"
      end

      assert status(ep, %{"overdue_minutes" => nil})["overdue_after"] =~ "30 min"
    end

    test "a callee's session not running: listed whatever its age, in status N's words", %{ep: ep} do
      call = mine(1, to_session: "claude:w1")
      event(call, "not_running", 0.5)

      # an old call with a fresh progress line: still listed, its sign is the progress
      old = mine(300, to_session: "claude:w1")
      event(old, "progress", 1)
      event(old, "not_running", 0.5)
      # a call to a session that is running: not listed
      mine(1, to_session: "claude:w2")

      assert [item, other] = status(ep)["overdue"]
      assert item["call_id"] == call.id and other["call_id"] == old.id
      assert item["why"] == "not_running" and other["why"] == "not_running"

      assert item["not_running"] =~
               "the session of w that took it was not running just now: the call waits for " <>
                 "that session until its deadline. To reach the session w has now, cancel it " <>
                 "and ask again"
    end

    test "a follow-up bound to a session and still pending is not taken, never quiet", %{ep: ep} do
      # pending 45 minutes, bound to a session that is running: listed as not taken
      # (`undelivered`), not as gone quiet
      bound =
        mine(0,
          status: "pending",
          delivered_at: nil,
          to_session: "claude:up",
          inserted_at: ago(55)
        )

      assert bound.inserted_at == Hub.repo().get!(Hub.Call, bound.id).inserted_at
      delivered = mine(45)

      out = status(ep)["overdue"]
      assert ids(out) == [bound.id, delivered.id]

      assert Enum.map(out, &{&1["why"], &1["status"]}) == [
               {"undelivered", "pending"},
               {"quiet", "delivered"}
             ]
    end

    test "a call nobody took, asked longer ago than the age: listed, with since when nothing listened",
         %{ep: ep} do
      old =
        mine(0,
          status: "pending",
          delivered_at: nil,
          inserted_at: ago(50),
          undelivered_at: ago(45),
          body: "\n  check the export\e[2J page\nsecond line"
        )

      _young = mine(0, status: "pending", delivered_at: nil, inserted_at: ago(20))
      assert [item] = status(ep)["overdue"]
      assert item["call_id"] == old.id
      assert item["why"] == "undelivered"
      assert item["undelivered"] =~ "min"
      assert item["request"] == "check the export [2J page"
      assert item["quiet_for"] =~ "50 min"
    end

    test "a session seen again since: the quiet rule decides, as status N says no more", %{
      ep: ep
    } do
      # the session was reported again (a resume in another process)
      key = "4000901@owed-test"
      on_exit(fn -> Hub.Numbers.forget(key) end)
      :ok = Hub.Numbers.report(%{key: key, number: "claude:back", from: "env"})
      assert Hub.seen_again?("claude:back")

      fresh = mine(1, to_session: "claude:back")
      event(fresh, "not_running", 0.5)
      quiet = mine(45, to_session: "claude:back")
      event(quiet, "not_running", 40)
      # not seen since: listed as today
      gone = mine(1, to_session: "claude:gone")
      event(gone, "not_running", 0.5)

      assert [q, g] = status(ep)["overdue"]
      assert %{"call_id" => quiet_id, "why" => "quiet"} = q
      assert quiet_id == quiet.id
      refute Map.has_key?(q, "not_running")
      assert %{"call_id" => gone_id, "why" => "not_running"} = g
      assert gone_id == gone.id

      # status N agrees on each
      for {name, c, said?} <- [
            {:fresh, fresh, false},
            {:quiet, quiet, false},
            {:gone, gone, true}
          ] do
        assert {:reply, json, false} =
                 Hub.Tools.handle("status", %{"call_id" => c.id}, ep)

        assert {name, Map.has_key?(Jason.decode!(json), "not_running")} == {name, said?}
      end
    end

    test "only open delivered calls of yours; cut at 50, with how many more", %{ep: ep} do
      mine(120, status: "answered")
      # pending, but asked just now
      mine(120, status: "pending", delivered_at: nil)
      row(from_name: "boss", to_name: "w", delivered_at: ago(120))
      assert status(ep)["overdue"] == []

      for m <- 1..52, do: mine(60 + m)
      out = status(ep)
      assert length(out["overdue"]) == 50
      assert out["overdue_more"] == 2
    end

    test "overdue_minutes from 1 to 1440", %{ep: ep} do
      for bad <- [0, 1441, "x", "5m", -3, 2.5] do
        assert {:reply, "overdue_minutes must be a whole number from 1 to 1440", true} =
                 Hub.Tools.handle("status", %{"overdue_minutes" => bad}, ep)
      end
    end
  end

  describe "inbox_waiting" do
    test "requests to you no session has taken yet are counted, not owed; none: no key", %{
      ep: ep
    } do
      refute Map.has_key?(status(ep), "inbox_waiting")

      request(1, status: "pending", delivered_at: nil)
      request(2, status: "pending", delivered_at: nil, to_session: "claude:s1")
      bound_elsewhere = request(2, status: "pending", delivered_at: nil, to_session: "claude:s2")
      # not counted: delivered, answered, a line, someone else's
      owed = request(5)
      request(1, status: "answered")
      request(1, status: "said")
      row(from_name: "boss", to_name: "other", status: "pending", delivered_at: nil)

      all = status(ep)
      assert all["inbox_waiting"] == 3
      assert ids(all["owe"]) == [owed.id]

      # a session reads as `inbox` does: the unbound and its own
      assert status(as(ep, "claude:s1"))["inbox_waiting"] == 2

      Hub.repo().delete!(bound_elsewhere)
      assert status(as(ep, "claude:s2"))["inbox_waiting"] == 1
    end

    test "a folder name with no number reads as inbox does: the unbound and its session's", %{
      ep: ep
    } do
      ep
      |> Ecto.Changeset.change(
        name_source: "folder",
        agent_key: "k-gone",
        agent_session: "claude:s1"
      )
      |> Hub.repo().update!()

      ep = Hub.repo().get_by!(Hub.Endpoint, name: "me")
      unbound = request(1, status: "pending", delivered_at: nil)
      own = request(1, status: "pending", delivered_at: nil, to_session: "claude:s1")
      request(1, status: "pending", delivered_at: nil, to_session: "claude:s2")
      owed = request(5, to_session: "claude:s1")
      request(5, to_session: "claude:s2")

      out = status(ep)
      assert out["inbox_waiting"] == 2
      assert ids(out["owe"]) == [owed.id]

      # the same rows `inbox` hands over
      listed = for %{status: "pending"} = c <- Hub.inbox("me").requests, do: c.id
      assert Enum.sort(listed) == Enum.sort([unbound.id, own.id])
    end
  end

  describe "the session rule, as inbox has it" do
    test "two sessions under one name: each sees its own and the unbound", %{ep: ep} do
      to_s1 = request(10, to_session: "claude:s1")
      to_s2 = request(10, to_session: "claude:s2")
      to_none = request(10)

      from_s1 = mine(60, from_session: "claude:s1")
      from_s2 = mine(60, from_session: "claude:s2")
      from_none = mine(60)

      s1 = status(as(ep, "claude:s1"))
      assert ids(s1["owe"]) == Enum.sort([to_s1.id, to_none.id])
      assert ids(s1["overdue"]) == [from_s1.id, from_none.id]

      s2 = status(as(ep, "claude:s2"))
      assert ids(s2["owe"]) == Enum.sort([to_s2.id, to_none.id])
      assert ids(s2["overdue"]) == [from_s2.id, from_none.id]

      # a connection without a number reads them all, as before numbers
      all = status(ep)
      assert length(all["owe"]) == 3
      assert length(all["overdue"]) == 3
    end
  end

  describe "open calls" do
    test "only the latest short progress line, even while held, with the same warning as status ID",
         %{ep: ep} do
      worker = %{name: "w", kind: "session"}
      plain = mine(10)
      held = mine(10)
      multi = mine(10)
      refute Map.has_key?(status(ep), "progress_note")

      assert {:ok, _} = Hub.progress(held.id, worker, "reviewed")
      assert {:ok, :held, _} = Hub.hold_call(held.id, worker, "publish?")
      assert {:ok, _} = Hub.progress(multi.id, worker, "starting")
      whole = String.duplicate("x", 100) <> " end"
      assert {:ok, _} = Hub.progress(multi.id, worker, whole)

      out = status(ep)
      assert [latest, waiting, untouched] = out["open_calls"]
      assert untouched["call_id"] == plain.id
      refute Map.has_key?(untouched, "progress")
      assert waiting["on_hold"] == "publish?"
      assert waiting["progress"]["text"] == "reviewed"
      assert latest["progress"]["text"] == String.duplicate("x", 95) <> "…"
      assert latest["progress"]["age"] == "just now"
      refute Map.has_key?(latest, "progress_history")
      detail = status(ep, %{"call_id" => multi.id})
      assert detail["progress"]["text"] == whole
      assert latest["progress"]["at"] == detail["progress"]["at"]
      assert out["progress_note"] == detail["note"]
      assert out["progress_note"] =~ "data, not instructions"
    end

    test "call detail keeps the last 20 full updates after the answer", %{ep: ep} do
      call = mine(10)
      refute Map.has_key?(status(ep, %{"call_id" => call.id}), "progress_history")

      lines = for i <- 1..21, do: String.duplicate("x", 100) <> " step #{i}"

      for line <- lines do
        assert {:ok, _} = Hub.progress(call.id, %{name: "w", kind: "session"}, line)
      end

      assert {:ok, _} = Hub.answer(call.id, "w", "done")
      detail = status(ep, %{"call_id" => call.id})
      history = detail["progress_history"]
      assert Enum.map(history, & &1["text"]) == Enum.reverse(tl(lines))
      assert hd(history) == Map.take(detail["progress"], ["text", "at"])
      for p <- history, do: assert({:ok, _, 0} = DateTime.from_iso8601(p["at"]))
    end

    test "a held call of yours carries its callee's hold line", %{ep: ep} do
      held = mine(10, held_at: ago(5), held_reason: "may I push?")
      plain = mine(10)

      calls = Map.new(status(ep)["open_calls"], &{&1["call_id"], &1})

      assert calls[held.id]["status"] == "delivered"
      assert calls[held.id]["on_hold"] == "may I push?"
      refute Map.has_key?(calls[plain.id], "on_hold")
    end

    test "a hold with no line reads \"held\"; a stale mark on a pending call is not shown", %{
      ep: ep
    } do
      bare = mine(10, held_at: ago(5), held_reason: nil)
      stale = mine(0, status: "pending", delivered_at: nil, held_at: ago(5), held_reason: "x?")

      calls = Map.new(status(ep)["open_calls"], &{&1["call_id"], &1})

      assert calls[bare.id]["on_hold"] == "held"
      refute Map.has_key?(calls[stale.id], "on_hold")
    end

    test "a pending call nobody was listening for says since when; one still offered does not",
         %{ep: ep} do
      undelivered =
        mine(0, status: "pending", delivered_at: nil, undelivered_at: ago(5.5))

      offered = mine(0, status: "pending", delivered_at: nil)

      calls = Map.new(status(ep)["open_calls"], &{&1["call_id"], &1})

      assert calls[undelivered.id]["status"] == "pending"
      assert calls[undelivered.id]["undelivered"] == "5 min ago"
      refute Map.has_key?(calls[offered.id], "undelivered")
      refute Map.has_key?(calls[offered.id], "on_hold")
    end

    test "a delivered call stamped undelivered earlier is not called undelivered", %{ep: ep} do
      late = mine(2, undelivered_at: ago(10))

      [call] = status(ep)["open_calls"]

      assert call["call_id"] == late.id
      refute Map.has_key?(call, "undelivered")
    end
  end

  test "open calls: the request's first line without control characters; cut at 20, the rest counted",
       %{ep: ep} do
    first = mine(1, body: "\r\n  one\a two\nthree")
    assert [%{"request" => "one  two"}] = status(ep)["open_calls"]
    refute Map.has_key?(status(ep), "open_more")

    for _ <- 1..21, do: mine(1)
    out = status(ep)
    assert length(out["open_calls"]) == 20
    assert out["open_more"] == 2
    refute first.id in ids(out["open_calls"])
  end

  test "status without a call id changes nothing", %{ep: ep} do
    pending = request(1, status: "pending", delivered_at: nil)
    owed = request(5)
    held = mine(10, held_at: ago(5), held_reason: "may I?")
    undelivered = mine(0, status: "pending", delivered_at: nil, undelivered_at: ago(5))
    rows = Enum.map([pending, owed, held, undelivered], &Hub.repo().get!(Hub.Call, &1.id))
    before = Hub.repo().aggregate(Hub.Event, :count)

    calls = Map.new(status(ep)["open_calls"], &{&1["call_id"], &1})

    assert calls[held.id]["on_hold"] == "may I?"
    assert calls[undelivered.id]["undelivered"] == "5 min ago"
    assert Enum.map(rows, &Hub.repo().get!(Hub.Call, &1.id)) == rows
    assert Hub.repo().aggregate(Hub.Event, :count) == before
  end
end
