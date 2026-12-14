defmodule Hub.UndeliveredTest do
  # A call nobody picks up is visible (plan item A) and a deadline the caller sets (item B).
  # The incident of 2026-11-20: a session online with only an MCP connection that does not
  # push, so `agents` said online while nothing there heard a request for 40 minutes.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.{Call, Event}

  # what a push connection that renders every kind declares (the Amp plugin from pre.12)
  @all_kinds ~w(request answer cancelled note undelivered)

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp listening(name) do
    Hub.directory()
    |> Enum.find(&(&1.name == name))
    |> Map.fetch!(:listening)
  end

  # the sweep as it runs this long after now
  defp sweep_after(s), do: Hub.sweep(DateTime.add(DateTime.utc_now(), s, :second))

  defp events(id, kind),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == ^kind)

  # Returns once the ask's own dispatch (a task started after its reply) has run and let go of
  # the call: a sweep that meets the call held stamps nothing (the next sweep does), so a test
  # that sweeps or stamps right after asking would race it. A free slot alone is also what the
  # call shows before the task has claimed it.
  defp ask!(sock, to, extra \\ %{}) do
    ref = tool(sock, "ask", Map.merge(%{"to" => to, "request" => "ping"}, extra))
    reply = recv_result(sock, ref)
    [_, id] = Regex.run(~r/call (\d+)/, reply["text"])
    id = String.to_integer(id)
    # tries 20 ms apart: 10 s
    eventually(fn -> dispatched?(id) and :ets.lookup(Hub.Leases, id) == [] end, 500)
    {id, reply}
  end

  # The dispatch ran: to a session it either delivers (push or a waiting `next`: no longer
  # pending) or retries (nothing listening: attempts 1). It writes the row while it holds the
  # slot, so the row is read before the slot.
  defp dispatched?(id) do
    call = Hub.repo().get!(Call, id)
    call.status != "pending" or call.attempts > 0
  end

  defp recv_result(sock, ref) do
    case recv(sock) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> r
      _ -> recv_result(sock, ref)
    end
  end

  describe "listening in agents" do
    test "push, waiting, none for sessions; hub for the endpoints the hub runs itself" do
      {:ok, _} = Hub.register_session("never-came")
      _quiet = attach("quiet")
      _pushy = attach("pushy", push: true)
      waiter = attach("waiter")

      {:ok, _} =
        Hub.register(%{
          name: "amp-t",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f2",
          cwd: System.tmp_dir!()
        })

      assert listening("never-came") == "none"
      # the incident: online, but an MCP server without push hears nothing
      assert listening("quiet") == "none"
      assert Enum.find(Hub.directory(), &(&1.name == "quiet")).online == true
      assert listening("pushy") == "push"
      assert listening("amp-t") == "hub"

      # `next` / `inbox --wait`: waiting while the wait lasts, none once it returned
      assert listening("waiter") == "none"
      ref = tool(waiter, "inbox", %{"wait_seconds" => 30, "new_only" => true})
      eventually(fn -> listening("waiter") == "waiting" end)
      {_id, _} = ask!(attach("asker-w"), "waiter")
      assert %{"type" => "tool_result", "ref" => ^ref} = recv_result(waiter, ref)
      eventually(fn -> listening("waiter") == "none" end)

      # a wait that times out ends the same way
      ref = tool(waiter, "inbox", %{"wait_seconds" => 1, "new_only" => true})
      eventually(fn -> listening("waiter") == "waiting" end)
      recv_result(waiter, ref)
      eventually(fn -> listening("waiter") == "none" end)
    end

    test "an ask waiting for its own answer is not listening for requests" do
      a = attach("asks-and-waits")
      _b = attach("busy-b", push: true)
      tool(a, "ask", %{"to" => "busy-b", "request" => "x", "wait_seconds" => 30})
      eventually(fn -> Hub.repo().aggregate(Call, :count) == 1 end)
      assert listening("asks-and-waits") == "none"
    end
  end

  describe "the incident replayed" do
    test "ask warns at once, and after the time the caller gets exactly one undelivered event" do
      _bob = attach("bob")
      caller = attach("caller", push: true, push_kinds: @all_kinds)

      {id, reply} = ask!(caller, "bob")
      assert reply["is_error"] == false

      assert reply["warning"] =~ "This hub has seen no listener of bob (since it started at "

      # still sent
      assert Hub.repo().get!(Call, id).status == "pending"

      # before the time: nothing
      sweep_after(200)
      assert events(id, "undelivered") == []

      sweep_after(301)
      assert [ledger] = events(id, "undelivered")
      assert ledger.body =~ "not delivered to bob after 300 s; listening there now: none"

      event = await_event(caller)
      assert %{"kind" => "undelivered", "call_id" => cid, "to" => "bob"} = event["meta"]
      assert cid == to_string(id)
      assert event["content"] =~ "Your call #{id} to bob has not been delivered after 5 min"
      assert event["content"] =~ "Do not send it again"
      assert [_] = events(id, "undelivered_shown")

      # once per call: later sweeps say nothing more, and the call stays open
      sweep_after(400)
      sweep_after(4000)
      assert [_] = events(id, "undelivered")
      assert {:error, :timeout} = recv(caller, 300)
      assert %Call{status: "pending", undelivered_at: %DateTime{}} = Hub.repo().get!(Call, id)
    end

    test "the first notice after an outage says the time that passed, not the usual 5 min" do
      _bob = attach("bob-late")
      caller = attach("caller-late", push: true, push_kinds: @all_kinds)
      {id, _} = ask!(caller, "bob-late")

      # the first sweep in an hour (the hub was away meanwhile)
      sweep_after(3_600)
      event = await_event(caller)
      assert event["meta"]["call_id"] == to_string(id)

      assert event["content"] =~
               ~r/Your call #{id} to bob-late has not been delivered after 60 min \(as of \d\d:\d\d UTC\):/

      refute event["content"] =~ "after 5 min"
    end

    test "a call delivered before the time gives no event" do
      bob = attach("bob-reads")
      caller = attach("caller-2", push: true, push_kinds: @all_kinds)
      {id, _} = ask!(caller, "bob-reads")
      {_text, false} = call_tool(bob, "inbox", %{})
      eventually(fn -> Hub.repo().get!(Call, id).status == "delivered" end)

      sweep_after(301)
      assert events(id, "undelivered") == []
      assert events(id, "undelivered_shown") == []
      assert {:error, :timeout} = recv(caller, 300)
    end

    test "a session that pushes or waits: the note says it has it now, and nothing more" do
      _p = attach("push-bob", push: true)
      w = attach("wait-bob")
      caller = attach("caller-3")

      {_, reply} = ask!(caller, "push-bob")
      assert reply["warning"] == "push-bob takes requests by push: this goes to it now."

      tool(w, "inbox", %{"wait_seconds" => 30, "new_only" => true})
      eventually(fn -> listening("wait-bob") == "waiting" end)
      {_, reply} = ask!(caller, "wait-bob")
      assert reply["warning"] == "wait-bob is waiting: this goes to it now."
    end

    test "ask --wait carries the warning on its accepted line" do
      _bob = attach("bob-w")
      caller = attach("caller-w")
      tool(caller, "ask", %{"to" => "bob-w", "request" => "x", "wait_seconds" => 5}, "1")
      assert %{"type" => "accepted", "call_id" => _id, "warning" => w} = recv(caller)
      assert w =~ "This hub has seen no listener of bob-w ("
    end
  end

  describe "the undelivered event reaches the caller like an answer" do
    test "a caller with nothing connected finds it in inbox, once" do
      _bob = attach("bob-i")
      caller = attach("caller-i")
      {id, _} = ask!(caller, "bob-i")
      sweep_after(301)

      {text, false} = call_tool(caller, "inbox", %{})
      body = JSON.decode!(text)
      assert [%{"call_id" => ^id, "to" => "bob-i", "status" => "pending"}] = body["undelivered"]
      assert body["note"] =~ "Do not send it again"

      {text, false} = call_tool(caller, "inbox", %{})
      refute Map.has_key?(JSON.decode!(text), "undelivered")
    end

    test "a caller's waiting next gets it" do
      _bob = attach("bob-n")
      caller = attach("caller-n")
      {id, _} = ask!(caller, "bob-n")
      ref = tool(caller, "inbox", %{"wait_seconds" => 30, "new_only" => true})
      eventually(fn -> listening("caller-n") == "waiting" end)
      sweep_after(301)

      %{"text" => text} = recv_result(caller, ref)
      assert [%{"call_id" => ^id}] = JSON.decode!(text)["undelivered"]
      assert [_] = events(id, "undelivered_shown")
    end

    test "not for calls to endpoints the hub runs itself" do
      {:ok, _} =
        Hub.register(%{
          name: "amp-x",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f3",
          cwd: System.tmp_dir!()
        })

      call =
        Hub.repo().insert!(%Call{
          from_name: "someone",
          from_kind: "session",
          to_name: "amp-x",
          to_kind: "amp_thread",
          body: "x",
          deadline_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
        })

      sweep_after(301)
      assert events(call.id, "undelivered") == []
      assert Hub.repo().get!(Call, call.id).undelivered_at == nil
    end
  end

  # The Amp plugin of pre.11 turns its thread's inbox off at a kind of event it does not know,
  # and a thread keeps that plugin across an upgrade: a push connection gets only the kinds it
  # declared, and one that declares none (every client of pre.11) the four it was built for.
  describe "push kinds" do
    test "a push connection that declares none gets no undelivered push; inbox still has it" do
      _bob = attach("bob-old")
      {caller, welcome} = attach_welcome("caller-old", push: true)
      assert welcome["push_kinds"] == ~w(request answer cancelled note)
      # it still takes requests
      assert listening("caller-old") == "push"

      {id, _} = ask!(caller, "bob-old")
      sweep_after(301)
      assert [_] = events(id, "undelivered")
      # not pushed, and not counted as shown: later sweeps keep it for a connection that takes it
      assert {:error, :timeout} = recv(caller, 300)
      assert events(id, "undelivered_shown") == []
      sweep_after(400)
      assert {:error, :timeout} = recv(caller, 300)

      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      assert {:ok, _, _} = DateTime.from_iso8601(JSON.decode!(text)["undelivered_at"])
      {text, false} = call_tool(caller, "inbox", %{})
      assert [%{"call_id" => ^id}] = JSON.decode!(text)["undelivered"]
    end

    test "the four old kinds still reach push connections that declare none" do
      bob = attach("bob-four", push: true)
      caller = attach("caller-four", push: true)

      {id, _} = ask!(caller, "bob-four")
      assert %{"meta" => %{"kind" => "request"}} = await_event(bob)
      {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "also this"})
      assert %{"meta" => %{"kind" => "note"}} = await_event(bob)
      {_text, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "done"})
      assert %{"meta" => %{"kind" => "answer"}} = await_event(caller)

      {id, _} = ask!(caller, "bob-four")
      assert %{"meta" => %{"kind" => "request"}} = await_event(bob)
      {_, false} = call_tool(caller, "cancel", %{"call_id" => id})
      assert %{"meta" => %{"kind" => "cancelled"}} = await_event(bob)
    end

    test "a kind left out of the list is not pushed, not shown, and stays in inbox" do
      bob = attach("bob-req", push: true, push_kinds: ["request"])
      caller = attach("caller-req", push: true)
      carol = attach("carol-req", push: true)

      {id, _} = ask!(caller, "bob-req")
      assert %{"meta" => %{"kind" => "request"}} = await_event(bob)
      {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "also this"})
      {id2, _} = ask!(caller, "bob-req")
      assert %{"meta" => %{"kind" => "request"}} = await_event(bob)
      {_, false} = call_tool(caller, "cancel", %{"call_id" => id2})
      # bob's own call: the answer is not pushed to him
      {mine, _} = ask!(bob, "carol-req")
      assert %{"meta" => %{"kind" => "request"}} = await_event(carol)
      {_, false} = call_tool(carol, "answer", %{"call_id" => mine, "text" => "yes"})

      assert {:error, :timeout} = recv(bob, 500)
      kinds = fn id -> Enum.map(Hub.events(id), & &1.kind) end
      refute "note_shown" in kinds.(id)
      refute "cancel_shown" in kinds.(id2)
      assert Hub.repo().get!(Call, mine).answer_delivered_at == nil

      {text, false} = call_tool(bob, "inbox", %{})
      body = JSON.decode!(text)
      assert [%{"call_id" => ^id, "notes" => [%{"text" => "also this"}]}] = body["requests"]
      assert [%{"call_id" => ^id2}] = body["cancelled"]
      assert [%{"call_id" => ^mine, "answer" => "yes"}] = body["answers"]
    end

    test "a notice kept from an old-shape connection reaches one that declares it" do
      _bob = attach("bob-later")
      old = attach("caller-later", push: true)
      {id, _} = ask!(old, "bob-later")
      sweep_after(301)
      assert {:error, :timeout} = recv(old, 300)

      new = attach("caller-later", push: true, push_kinds: @all_kinds)
      refute match?({:rejected, _}, new)
      sweep_after(302)
      assert %{"meta" => %{"kind" => "undelivered"}} = await_event(new)
      assert [_] = events(id, "undelivered_shown")
      assert {:error, :timeout} = recv(old, 300)
    end

    test "unknown kinds are ignored, not refused; non-strings too" do
      {_sock, welcome} =
        attach_welcome("future", push: true, push_kinds: @all_kinds ++ ["hologram", 7])

      assert welcome["type"] == "welcome"
      assert welcome["push_kinds"] == @all_kinds

      {_sock, welcome} = attach_welcome("odd", push: true, push_kinds: "undelivered")
      assert welcome["push_kinds"] == ~w(request answer cancelled note)

      # duplicates once, in the hub's order; an empty list takes nothing pushed
      {_sock, welcome} = attach_welcome("dup", push: true, push_kinds: ~w(note request note))
      assert welcome["push_kinds"] == ~w(request note)
      {sock, welcome} = attach_welcome("empty", push: true, push_kinds: [])
      assert welcome["push_kinds"] == []
      assert listening("empty") == "none"
      # and the connection works
      {_, false} = call_tool(sock, "inbox", %{})
    end

    test "a connection that takes no requests is not listening for them; no push, no list" do
      _n = attach("notices-only", push: true, push_kinds: ["undelivered"])
      assert listening("notices-only") == "none"

      {_sock, welcome} = attach_welcome("plain", push_kinds: @all_kinds)
      refute Map.has_key?(welcome, "push_kinds")
      assert listening("plain") == "none"
    end
  end

  describe "races" do
    test "two sweeps at once give one event" do
      _bob = attach("bob-r")
      caller = attach("caller-r")
      {id, _} = ask!(caller, "bob-r")
      later = DateTime.add(DateTime.utc_now(), 301, :second)

      1..4
      |> Enum.map(fn _ -> Task.async(fn -> Hub.sweep(later) end) end)
      |> Task.await_many(15_000)

      assert [_] = events(id, "undelivered")
    end

    test "a stamp after another stamped the call does nothing" do
      _bob = attach("bob-twice")
      caller = attach("caller-twice")
      {id, _} = ask!(caller, "bob-twice")
      now = DateTime.utc_now()
      assert Hub.stamp_undelivered(id, now) == 1
      assert Hub.stamp_undelivered(id, DateTime.add(now, 5, :second)) == 0
      assert Hub.repo().get!(Call, id).undelivered_at == now
    end

    test "an inbox reply holds the slots of the pending requests it hands over" do
      bob = attach("bob-h")
      caller = attach("caller-h")
      {id, _} = ask!(caller, "bob-h")
      [{conn, _}] = Registry.lookup(Hub.Presence, "bob-h")
      :erlang.trace_pattern({Hub, :holding, 2}, true, [:local])
      :erlang.trace(conn, true, [:call])

      try do
        {_text, false} = call_tool(bob, "inbox", %{})
        assert_receive {:trace, ^conn, :call, {Hub, :holding, [[^id], _fun]}}, 2_000
      after
        :erlang.trace(conn, false, [:call])
        :erlang.trace_pattern({Hub, :holding, 2}, false, [:local])
      end
    end

    test "a sweep while a delivery holds the call gives none, and none once it was delivered" do
      bob = attach("bob-d")
      caller = attach("caller-d")
      {id, _} = ask!(caller, "bob-d")

      # a dispatcher (or an inbox reply) is writing the request now
      Hub.holding([id], fn ->
        # the sweep is its own process, as in the hub
        Task.async(fn -> sweep_after(301) end) |> Task.await(15_000)
        assert events(id, "undelivered") == []
        {_text, false} = call_tool(bob, "inbox", %{})
      end)

      eventually(fn -> Hub.repo().get!(Call, id).status == "delivered" end)
      sweep_after(301)
      assert events(id, "undelivered") == []
    end
  end

  describe "status" do
    test "a pending call to a session says whether anything is listening, and when the caller was told" do
      _bob = attach("bob-s")
      caller = attach("caller-s")
      {id, _} = ask!(caller, "bob-s")

      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      view = JSON.decode!(text)
      assert view["listening"] == "none"
      refute Map.has_key?(view, "undelivered_at")
      assert view["deadline_in"] =~ ~r/\A(24 h 0|23 h 59) min\z/
      assert {:ok, _, _} = DateTime.from_iso8601(view["deadline_at"])

      sweep_after(301)
      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      assert {:ok, _, _} = DateTime.from_iso8601(JSON.decode!(text)["undelivered_at"])
    end
  end

  describe "a deadline the caller sets" do
    test "deadline_s from 60 s to the maximum; the default stays 24 h; expiry as before" do
      _bob = attach("bob-dl", push: true)
      caller = attach("caller-dl")

      {id, _} = ask!(caller, "bob-dl", %{"deadline_s" => 7200})
      call = Hub.repo().get!(Call, id)
      assert_in_delta DateTime.diff(call.deadline_at, call.inserted_at), 7200, 2
      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      assert JSON.decode!(text)["deadline_in"] =~ ~r/\A(1 h 59|2 h 0) min\z/

      {id, _} = ask!(caller, "bob-dl")
      call = Hub.repo().get!(Call, id)
      assert_in_delta DateTime.diff(call.deadline_at, call.inserted_at), 86_400, 2

      for bad <- [59, 86_401, "soon"] do
        {text, true} =
          call_tool(caller, "ask", %{"to" => "bob-dl", "request" => "x", "deadline_s" => bad})

        assert text =~ ~r/deadline/
      end

      # expiry behaves as today
      {id, _} = ask!(caller, "bob-dl", %{"deadline_s" => 60})
      sweep_after(61)
      assert %Call{status: "expired"} = Hub.repo().get!(Call, id)
    end
  end
end
