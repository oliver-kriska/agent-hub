defmodule Hub.StuckRequestsTest do
  # A request nobody takes: its timed tries back off (to 1 h), while anything that changes
  # for the callee still delivers at once; and its caller is told a second time, and a last
  # time an hour before it expires.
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

  defp sweep_after(s), do: Hub.sweep(DateTime.add(DateTime.utc_now(), s, :second))

  defp events(id, kind),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == ^kind)

  # returns once the ask's own dispatch ran and let go of the call (see undelivered_test)
  defp ask!(sock, to) do
    ref = tool(sock, "ask", %{"to" => to, "request" => "ping"})
    reply = recv_result(sock, ref)
    [_, id] = Regex.run(~r/call (\d+)/, reply["text"])
    id = String.to_integer(id)

    eventually(
      fn ->
        c = Hub.repo().get!(Call, id)
        (c.status != "pending" or c.attempts > 0) and :ets.lookup(Hub.Leases, id) == []
      end,
      500
    )

    id
  end

  defp recv_result(sock, ref) do
    case recv(sock) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> r
      _ -> recv_result(sock, ref)
    end
  end

  # nothing more comes: the offers run in tasks, so wait for them to end first
  defp quiet(sock) do
    assert eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    assert {:error, :timeout} = recv(sock, 300)
  end

  defp inbox(sock) do
    {text, false} = call_tool(sock, "inbox", %{})
    JSON.decode!(text)
  end

  # the call as if it had been tried `n` times, its next timed try `in_s` from now
  defp tried(id, n, in_s) do
    Hub.repo().update_all(from(c in Call, where: c.id == ^id),
      set: [attempts: n, next_attempt_at: DateTime.add(DateTime.utc_now(), in_s, :second)]
    )
  end

  describe "timed tries back off" do
    test "doubling from 10 s to the one-hour cap; answers keep their own" do
      assert Enum.map(1..11, &Hub.request_backoff/1) ==
               [10, 20, 40, 80, 160, 320, 640, 1280, 2560, 3600, 3600]

      assert Hub.request_backoff(10_000) == 3600
      assert Hub.request_retry_cap_s() == 3600

      session = %Call{to_kind: "session", to_name: "rd-nobody"}
      assert Hub.retry_delay(session, :attempts, 20) == 3600
      assert Hub.retry_delay(session, :answer_attempts, 20) == 600
      assert Hub.retry_delay(%Call{to_kind: "amp_thread", to_name: "t"}, :attempts, 20) == 600

      # something listens for the name: 10 min at most for the first 2 h after the ask (a
      # missed offer), then the same hour as for nobody (a name that listens and never takes)
      _push = attach("rd-push", push: true, session: "claude:other-2", session_from: "env")
      eventually(fn -> Hub.Presence.numbers("rd-push") == ["claude:other-2"] end)
      ago = &DateTime.add(DateTime.utc_now(), -&1, :second)
      listened = %Call{session | to_name: "rd-push"}
      assert Hub.retry_delay(listened, :attempts, 20) == 600
      assert Hub.retry_delay(%Call{listened | inserted_at: ago.(7_000)}, :attempts, 20) == 600
      assert Hub.retry_delay(%Call{listened | inserted_at: ago.(7_300)}, :attempts, 20) == 3600
      assert Hub.retry_delay(%Call{listened | inserted_at: ago.(7_300)}, :attempts, 3) == 40

      # bound to a session: what listens there, not the name's push in another
      bound = %Call{listened | to_session: "claude:elsewhere-1"}
      assert Hub.retry_delay(bound, :attempts, 20) == 3600
      # one with no number is offered what is bound: it listens there
      _shell = attach("rd-push", push: true)
      eventually(fn -> Hub.Presence.listening_in("rd-push", "claude:elsewhere-1") == "push" end)
      assert Hub.retry_delay(bound, :attempts, 20) == 600

      # a day of tries against a name that listens and takes nothing: 39, not 144
      tries =
        Stream.iterate({1, 0}, fn {n, t} ->
          at = %Call{listened | inserted_at: ago.(t)}
          {n + 1, t + Hub.retry_delay(at, :attempts, n)}
        end)
        |> Enum.take_while(fn {_, t} -> t < 86_400 end)

      assert length(tries) in 36..42
    end

    test "a request nobody takes is tried next after the backoff of its count" do
      _bob = attach("rq-bob")
      me = attach("rq-me")
      id = ask!(me, "rq-bob")

      first = Hub.repo().get!(Call, id)
      assert first.attempts == 1
      # two reads of the clock in one update: the gap can be a second short
      assert DateTime.diff(first.next_attempt_at, first.updated_at) in 9..10

      # the tenth try: due now, nobody takes it, the next is an hour on
      tried(id, 9, -1)
      Hub.sweep(DateTime.utc_now())
      call = Hub.repo().get!(Call, id)
      assert call.status == "pending" and call.attempts == 10
      assert DateTime.diff(call.next_attempt_at, call.updated_at) in 3599..3600
    end

    test "a listener of the callee that appears gets it at once, whatever the backoff" do
      _bob = attach("rq-late")
      me = attach("rq-me2")
      id = ask!(me, "rq-late")
      tried(id, 20, 1800)

      push = attach("rq-late", push: true)
      assert %{"meta" => %{"kind" => "request"}} = recv(push)
      assert eventually(fn -> Hub.repo().get!(Call, id).status == "delivered" end)
    end

    test "a waiting next of the callee gets it at once, whatever the backoff" do
      bob = attach("rq-next")
      me = attach("rq-me4")
      id = ask!(me, "rq-next")
      tried(id, 20, 1800)

      ref = tool(bob, "inbox", %{"wait_seconds" => 30, "new_only" => true})
      %{"text" => text} = recv_result(bob, ref)
      assert [%{"call_id" => ^id}] = JSON.decode!(text)["requests"]
    end

    test "the callee's inbox lists it, whatever the backoff" do
      bob = attach("rq-inbox")
      me = attach("rq-me3")
      id = ask!(me, "rq-inbox")
      tried(id, 20, 1800)

      assert [%{"call_id" => ^id}] = inbox(bob)["requests"]
    end
  end

  describe "the second notice" do
    test "a pushed caller is told a second time, with the callee's state now" do
      # bob listens for every kind but requests: a notice offered to it would show
      bob = attach("sn-bob", push: true, push_kinds: ~w(answer cancelled note undelivered))
      caller = attach("sn-caller", push: true, push_kinds: @all_kinds)
      id = ask!(caller, "sn-bob")

      sweep_after(301)
      assert await_event(caller)["meta"]["kind"] == "undelivered"

      # not before its time
      sweep_after(7_000)
      assert events(id, "undelivered_again") == []
      quiet(caller)

      sweep_after(7_201)
      assert [ledger] = events(id, "undelivered_again")
      assert ledger.body =~ "still not delivered to sn-bob after 2 h"
      assert ledger.body =~ "sn-bob is online with nothing listening"

      event = await_event(caller)
      # the kind every client that shows the first notice already renders
      assert %{"kind" => "undelivered", "call_id" => cid, "to" => "sn-bob", "notice" => "again"} =
               event["meta"]

      assert cid == to_string(id)

      assert event["content"] =~
               "A second notice from the hub, for your information"

      assert event["content"] =~
               "your call #{id} to sn-bob has still not been delivered after 2 h"

      assert event["content"] =~ "sn-bob is online with nothing listening"
      assert event["content"] =~ "`status #{id}` shows it; you can cancel it or leave it"
      assert event["content"] =~ "Sending it again would not reach that session sooner"
      refute event["content"] =~ "Do not"
      assert event["content"] =~ ~r/stays open until \d{4}-\d\d-\d\d \d\d:\d\d UTC/
      assert [_] = events(id, "undelivered_again_shown")

      # once: later sweeps say nothing more, a stamp again does nothing, the call stays open
      sweep_after(8_000)
      sweep_after(20_000)
      assert [_] = events(id, "undelivered_again")
      assert Hub.stamp_undelivered_again(id, DateTime.utc_now()) == 0
      quiet(caller)

      assert %Call{status: "pending", still_undelivered_at: %DateTime{}} =
               Hub.repo().get!(Call, id)

      # the callee is told nothing new
      quiet(bob)
    end

    test "a caller with nothing connected finds it in inbox, once, after the first" do
      _bob = attach("sn-bob-i")
      caller = attach("sn-caller-i")
      id = ask!(caller, "sn-bob-i")

      sweep_after(301)
      assert [%{"call_id" => ^id} = first] = inbox(caller)["undelivered"]
      refute Map.has_key?(first, "still_undelivered_at")
      refute Map.has_key?(first, "callee_now")
      refute Map.has_key?(first, "expires_at")
      refute Map.has_key?(inbox(caller), "undelivered")

      sweep_after(7_201)
      body = inbox(caller)
      assert [%{"call_id" => ^id} = again] = body["undelivered"]
      assert again["callee_now"] != nil
      assert again["callee_now"] == "online with nothing listening"
      assert is_binary(again["still_undelivered_at"]) and is_binary(again["expires_at"])
      assert body["note"] =~ "is the second notice, one with `last_undelivered_at` the last"
      refute Map.has_key?(inbox(caller), "undelivered")
      assert [_] = events(id, "undelivered_again_shown")

      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      assert is_binary(JSON.decode!(text)["still_undelivered_at"])
    end

    test "the last notice without a second (the hub was away then) says when the call expires" do
      _bob = attach("sn-bob-l")
      caller = attach("sn-caller-l")
      id = ask!(caller, "sn-bob-l")
      sweep_after(301)
      assert [%{"call_id" => ^id}] = inbox(caller)["undelivered"]

      Hub.repo().update_all(from(c in Call, where: c.id == ^id),
        set: [last_undelivered_at: DateTime.utc_now()]
      )

      assert [%{"call_id" => ^id} = last] = inbox(caller)["undelivered"]
      refute Map.has_key?(last, "still_undelivered_at")
      deadline = Hub.repo().get!(Call, id).deadline_at
      assert last["expires_at"] == DateTime.to_iso8601(deadline)
      assert is_binary(last["last_undelivered_at"])
      assert last["callee_now"] == "online with nothing listening"

      # the last notice says `status ID` shows it: so it does
      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      assert JSON.decode!(text)["last_undelivered_at"] == last["last_undelivered_at"]
    end

    test "a caller's waiting next gets it" do
      _bob = attach("sn-bob-n")
      caller = attach("sn-caller-n")
      id = ask!(caller, "sn-bob-n")
      sweep_after(301)
      assert [_] = inbox(caller)["undelivered"]

      ref = tool(caller, "inbox", %{"wait_seconds" => 30, "new_only" => true})
      eventually(fn -> Hub.Presence.listening("sn-caller-n") == "waiting" end)
      sweep_after(7_201)

      %{"text" => text} = recv_result(caller, ref)
      assert [%{"call_id" => ^id, "callee_now" => now}] = JSON.decode!(text)["undelivered"]
      assert is_binary(now)
      assert [_] = events(id, "undelivered_again_shown")
    end

    test "a push connection of an old client that names no kinds: inbox still has it" do
      _bob = attach("sn-bob-old")
      caller = attach("sn-caller-old", push: true)
      id = ask!(caller, "sn-bob-old")
      sweep_after(301)
      sweep_after(7_201)
      quiet(caller)
      # one item: the second, which says all the first did
      assert [%{"call_id" => ^id, "still_undelivered_at" => _}] = inbox(caller)["undelivered"]
    end

    test "after a long stop the two notices come at their gap, not in one sweep" do
      {:ok, _} = Hub.register_session("sn-off")
      caller = attach("sn-caller-o", push: true, push_kinds: @all_kinds)
      id = ask!(caller, "sn-off")

      # the hub was away for 2 h: its first sweep tells the first notice only
      sweep_after(7_201)
      assert await_event(caller)["meta"] |> Map.has_key?("notice") == false
      assert events(id, "undelivered_again") == []
      quiet(caller)

      # 1 h 55 min after the first notice, the second
      sweep_after(7_201 + 6_900)
      assert %{"notice" => "again"} = await_event(caller)["meta"]
      assert [ledger] = events(id, "undelivered_again")
      assert ledger.body =~ "sn-off is offline"
    end

    test "never for a line, a hub-run endpoint, a call told not_running, a held call, or an old one" do
      now = DateTime.utc_now()
      ago = &DateTime.add(now, -&1, :second)
      first = ago.(7_200)

      row = fn attrs ->
        Hub.repo().insert!(
          struct(
            %Call{
              from_name: "nv-caller",
              from_kind: "session",
              to_name: "nv-bob",
              to_kind: "session",
              body: "x",
              status: "pending",
              inserted_at: ago.(7_500),
              undelivered_at: first,
              deadline_at: DateTime.add(now, 3_600, :second)
            },
            attrs
          )
        )
      end

      control = row.(%{})
      line = row.(status: "said")
      endpoint = row.(to_kind: "amp_thread")
      held = row.(status: "delivered", delivered_at: first, held_at: first)
      gone = row.(to_session: "nv-not-running")

      Hub.repo().insert!(%Event{
        call_id: gone.id,
        kind: "not_running",
        sender_kind: "hub",
        sender_principal: "test",
        inserted_at: first
      })

      # the first notice 5 h ago, as for a call still open when this hub was upgraded
      old = row.(inserted_at: ago.(18_300), undelivered_at: ago.(18_000))

      Hub.sweep(now)

      stamped? = &(Hub.repo().get!(Call, &1.id).still_undelivered_at != nil)
      assert stamped?.(control)
      refute Enum.any?([line, endpoint, held, gone, old], stamped?)
    end

    test "never for a call that was cancelled or delivered" do
      _bob = attach("sn-bob-c")
      caller = attach("sn-caller-c")
      gone = ask!(caller, "sn-bob-c")
      sweep_after(301)
      {_, false} = call_tool(caller, "cancel", %{"call_id" => gone})

      _ = attach("sn-bob-d")
      taken = ask!(caller, "sn-bob-d")
      sweep_after(301)
      push = attach("sn-bob-d", push: true)
      assert %{} = recv(push)
      assert eventually(fn -> Hub.repo().get!(Call, taken).status == "delivered" end)

      sweep_after(7_201)
      assert events(gone, "undelivered_again") == []
      assert events(taken, "undelivered_again") == []
    end

    test "the callee's state: the session a bound call went to, else the name" do
      _bob = attach("cs-bob", session: "claude:cs-other", session_from: "hook")
      bound = %Call{to_name: "cs-bob", to_session: "not-this-one"}

      assert Hub.callee_state(bound) ==
               "connected only in sessions other than the one the call went to"

      assert Hub.callee_state(%Call{to_name: "cs-bob"}) == "online with nothing listening"
      assert Hub.callee_state(%Call{to_name: "cs-gone", to_session: "x"}) == "offline"

      # read over the connections the call is offered to, as `status ID` reads them
      # (`Hub.Presence.reach/2`): a connection with no number takes a bound call too
      plain = attach("cs-bob")
      assert Hub.callee_state(bound) == "online with nothing listening"
      tool(plain, "inbox", %{"wait_seconds" => 30})
      eventually(fn -> Hub.Presence.listening_in("cs-bob", "not-this-one") == "waiting" end)
      assert Hub.callee_state(bound) == "listening but not taking it"
      :gen_tcp.close(plain)

      # a child session's wait is not offered a call to the name: nothing listens for it
      kid = attach("cs-kid", session: "claude:cs-kid", session_from: "hook")

      :ets.insert(
        Hub.Numbers,
        {{:child, "claude:cs-kid"}, true, nil, System.system_time(:millisecond)}
      )

      tool(kid, "inbox", %{"wait_seconds" => 30})
      # what is bound to the child reaches its wait (an unbound call does not)
      eventually(fn -> Hub.Presence.listening_in("cs-kid", "claude:cs-kid") == "waiting" end)
      assert Hub.callee_state(%Call{to_name: "cs-kid"}) == "online with nothing listening"
    end

    test "its wake-mark tag reads back, so a session's stored mark survives it" do
      ids = [{:undelivered_again, 5}]
      assert Hub.Numbers.stored_ids(Hub.Numbers.mark_json(ids)) == ids
    end
  end

  describe "the last notice" do
    test "a pushed caller is told a last time an hour before the deadline, once, loud" do
      bob = attach("ln-bob", push: true, push_kinds: ~w(answer cancelled note undelivered))
      caller = attach("ln-caller", push: true, push_kinds: @all_kinds)
      id = ask!(caller, "ln-bob")

      sweep_after(301)
      assert await_event(caller)["meta"]["kind"] == "undelivered"

      # not before its time (and the second notice's window is long past: none)
      sweep_after(86_400 - 3_700)
      assert events(id, "undelivered_last") == []
      quiet(caller)

      sweep_after(86_400 - 3_000)
      assert [ledger] = events(id, "undelivered_last")
      assert ledger.body =~ "still not delivered to ln-bob after"
      assert ledger.body =~ "The call expires at"

      event = await_event(caller)
      assert %{"kind" => "undelivered", "call_id" => cid, "notice" => "last"} = event["meta"]
      assert cid == to_string(id)
      assert event["content"] =~ "A last notice from the hub: your call #{id} to ln-bob"
      assert event["content"] =~ "ln-bob is online with nothing listening"
      assert event["content"] =~ ~r/It expires at \d{4}-\d\d-\d\d \d\d:\d\d UTC, within the hour/
      assert event["content"] =~ "cancel it (`cancel #{id}`)"
      assert [_] = events(id, "undelivered_last_shown")

      # once
      sweep_after(86_400 - 2_000)
      assert [_] = events(id, "undelivered_last")
      assert Hub.stamp_undelivered_last(id, DateTime.utc_now()) == 0
      quiet(caller)

      assert %Call{status: "pending", last_undelivered_at: %DateTime{}} =
               Hub.repo().get!(Call, id)

      quiet(bob)
    end

    test "never two notices in one sweep: a hub away most of a day gives the first, then the last" do
      {:ok, _} = Hub.register_session("ln-off")
      caller = attach("ln-caller-o", push: true, push_kinds: @all_kinds)
      id = ask!(caller, "ln-off")

      sweep_after(86_400 - 3_000)
      refute Map.has_key?(await_event(caller)["meta"], "notice")
      assert events(id, "undelivered_last") == []
      quiet(caller)

      sweep_after(86_400 - 2_985)
      assert %{"notice" => "last"} = await_event(caller)["meta"]
      assert [_] = events(id, "undelivered_last")
    end

    test "a caller with nothing connected finds it in inbox, once" do
      _bob = attach("ln-bob-i")
      caller = attach("ln-caller-i")
      id = ask!(caller, "ln-bob-i")

      sweep_after(301)
      assert [%{"call_id" => ^id}] = inbox(caller)["undelivered"]

      sweep_after(86_400 - 3_000)
      assert [%{"call_id" => ^id}] = inbox(caller)["undelivered"]
      refute Map.has_key?(inbox(caller), "undelivered")
      assert [_] = events(id, "undelivered_last_shown")
    end

    test "never for a short call, one without its first notice, a line, a hub-run endpoint, a held call, one told not_running, or one not due" do
      now = DateTime.utc_now()
      at = &DateTime.add(now, &1, :second)

      row = fn attrs ->
        Hub.repo().insert!(
          struct(
            %Call{
              from_name: "nl-caller",
              from_kind: "session",
              to_name: "nl-bob",
              to_kind: "session",
              body: "x",
              status: "pending",
              inserted_at: at.(-80_000),
              undelivered_at: at.(-79_700),
              deadline_at: at.(1_800)
            },
            attrs
          )
        )
      end

      control = row.(%{})
      short = row.(inserted_at: at.(-12_000), undelivered_at: at.(-11_700))
      # its first notice comes in this sweep: never the last in the same one
      no_first = row.(undelivered_at: nil, inserted_at: at.(-80_000))
      line = row.(status: "said")
      endpoint = row.(to_kind: "amp_thread")
      held = row.(status: "delivered", delivered_at: at.(-70_000), held_at: at.(-70_000))
      gone = row.(to_session: "nl-not-running")
      later = row.(deadline_at: at.(7_200))

      Hub.repo().insert!(%Event{
        call_id: gone.id,
        kind: "not_running",
        sender_kind: "hub",
        sender_principal: "test",
        inserted_at: at.(-79_000)
      })

      Hub.sweep(now)

      stamped? = &(Hub.repo().get!(Call, &1.id).last_undelivered_at != nil)
      assert stamped?.(control)
      refute Enum.any?([short, no_first, line, endpoint, held, gone, later], stamped?)
      assert Hub.repo().get!(Call, no_first.id).undelivered_at != nil
    end

    test "after the first and the second, the last says the whole wait" do
      _bob = attach("ln-bob-3")
      caller = attach("ln-caller-3", push: true, push_kinds: @all_kinds)
      id = ask!(caller, "ln-bob-3")

      sweep_after(301)
      refute Map.has_key?(await_event(caller)["meta"], "notice")
      sweep_after(7_201)
      assert %{"notice" => "again"} = await_event(caller)["meta"]

      sweep_after(86_400 - 3_000)
      event = await_event(caller)
      assert %{"notice" => "last"} = event["meta"]
      assert event["content"] =~ ~r/has still not been delivered after 23 h \d+ min/
      assert [ledger] = events(id, "undelivered_last")
      assert ledger.body =~ ~r/after 23 h \d+ min/

      # all three stamped, each shown once; inbox lists nothing more
      assert %Call{
               undelivered_at: %DateTime{},
               still_undelivered_at: %DateTime{},
               last_undelivered_at: %DateTime{}
             } =
               Hub.repo().get!(Call, id)

      for kind <- ~w(undelivered_shown undelivered_again_shown undelivered_last_shown),
          do: assert([_] = events(id, kind))

      refute Map.has_key?(inbox(caller), "undelivered")
    end

    test "its wake-mark tag reads back" do
      ids = [{:undelivered, 4}, {:undelivered_again, 5}, {:undelivered_last, 6}]
      assert Hub.Numbers.stored_ids(Hub.Numbers.mark_json(ids)) == ids
    end
  end
end
