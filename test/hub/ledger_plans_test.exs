defmodule Hub.LedgerPlansTest do
  # What runs on the hub's timer and on every `agents` and `inbox` reads a hub table through
  # an index, never whole: a later change that loses an index (or a query that no longer fits
  # one) fails here. SQLite's plans do not depend on the rows here (no ANALYZE): a small
  # ledger gives the plans a large one gets. Times on a large one: ledger_bench_test.exs.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Test.QueryPlans

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  test "the sweep, agents and inbox read no hub table whole" do
    caller = attach("lp-caller")
    bob = attach("lp-bob")
    # a push connection that takes lines: the sweep then looks for the loud lines it missed
    _pusher = attach("lp-push", push: true, push_kinds: ~w(request line not_running))
    for _ <- 1..3, do: call_tool(caller, "ask", %{"to" => "lp-bob", "request" => "x"})
    call_tool(caller, "say", %{"to" => "lp-bob", "text" => "a line"})
    call_tool(caller, "say", %{"to" => "lp-push", "text" => "a quiet line", "quiet" => true})

    for {name, fun} <- [
          sweep: fn -> Hub.sweep(DateTime.add(DateTime.utc_now(), 7_300, :second)) end,
          agents: fn -> call_tool(caller, "agents", %{}) end,
          inbox: fn -> call_tool(caller, "inbox", %{}) end,
          asked: fn -> call_tool(bob, "asked", %{}) end,
          status: fn -> call_tool(caller, "status", %{}) end,
          status_overdue: fn -> call_tool(caller, "status", %{"overdue_minutes" => 1}) end,
          # once a day: the folder names to forget, each checked for open calls on an index
          prune: fn ->
            Hub.prune_endpoints(DateTime.add(DateTime.utc_now(), 40 * 86_400, :second))
          end
        ] do
      {_, queries} = QueryPlans.capture(fun)
      assert queries != [], "#{name} ran no query"
      assert QueryPlans.full_scans(queries) == [], "#{name} reads a hub table whole"
    end
  end

  test "restart checks select open calls and read only their events by call id" do
    Hub.repo().insert!(%Hub.Call{
      from_name: "lp-a",
      from_kind: "session",
      to_name: "lp-b",
      to_kind: "session",
      to_session: "claude:lp-missing",
      body: "x",
      deadline_at: DateTime.add(DateTime.utc_now(), 600)
    })

    {0, queries} = QueryPlans.capture(fn -> Hub.recover_sessions(DateTime.utc_now(), 0) end)
    assert QueryPlans.full_scans(queries) == []

    assert Enum.any?(queries, fn query ->
             query.sql =~ "session_process" and
               Enum.any?(QueryPlans.plan(query), &(&1 =~ "USING INDEX hub_events_call_id_index"))
           end)
  end

  test "status reads progress for the 20 listed calls in one query and counts the rest on an index" do
    caller = attach("lp-many")
    now = DateTime.utc_now()

    for n <- 1..21 do
      call =
        Hub.repo().insert!(%Hub.Call{
          from_name: "lp-many",
          from_kind: "session",
          to_name: "lp-else",
          to_kind: "session",
          body: "x",
          status: "pending",
          deadline_at: DateTime.add(now, 3_600, :second)
        })

      {:ok, _} = Hub.progress(call.id, %{name: "lp-else", kind: "session"}, "step #{n}")
    end

    {{json, false}, queries} = QueryPlans.capture(fn -> call_tool(caller, "status", %{}) end)
    assert %{"open_more" => 1, "open_calls" => calls} = Jason.decode!(json)
    assert Enum.map(calls, & &1["progress"]["text"]) == Enum.map(21..2//-1, &"step #{&1}")

    assert [preview] =
             Enum.filter(
               queries,
               &(&1.sql =~ "hub_events" and &1.sql =~ "body" and &1.sql =~ "progress")
             )

    assert Enum.any?(QueryPlans.plan(preview), &(&1 =~ "USING INDEX hub_events_call_id_index"))
    assert Enum.any?(queries, &(&1.sql =~ ~r/SELECT count/i))
    assert QueryPlans.full_scans(queries) == []
  end

  test "what `ask` and `status` read of a callee whose listener took something: its last ask and answers, by index" do
    caller = attach("lp-turn-me")
    _callee = attach("lp-turn")
    for _ <- 1..3, do: call_tool(caller, "ask", %{"to" => "lp-turn", "request" => "x"})
    # its last wait took something: when it was last active is read
    Hub.Presence.wait_began("lp-turn", nil)
    Hub.Presence.wait_ended("lp-turn", nil, "delivered")

    plans = fn call ->
      {callee, queries} = QueryPlans.capture(fn -> Hub.Tools.callee(call) end)
      assert %{state: "listener_ended"} = callee
      assert queries != []
      assert QueryPlans.full_scans(queries) == []
      Enum.map_join(queries, "\n", &Enum.join(QueryPlans.plan(&1), "\n"))
    end

    by_name = plans.(%Hub.Call{to_kind: "session", to_name: "lp-turn"})
    assert by_name =~ "hub_calls_from_name_inserted_at_index"
    assert by_name =~ "hub_calls_to_name_status_index"
    refute by_name =~ "TEMP B-TREE"
  end

  test "status counts the requests not taken yet on an index" do
    caller = attach("lp-asker")
    callee = attach("lp-callee")
    for _ <- 1..3, do: call_tool(caller, "ask", %{"to" => "lp-callee", "request" => "x"})

    {{json, false}, queries} = QueryPlans.capture(fn -> call_tool(callee, "status", %{}) end)
    assert Jason.decode!(json)["inbox_waiting"] == 3

    assert Enum.any?(
             queries,
             &(&1.sql =~ ~r/SELECT count/i and (&1.sql =~ "'pending'" or "pending" in &1.params))
           )

    assert QueryPlans.full_scans(queries) == []
  end

  test "full_scans finds a whole-table read and a whole-index read, and passes a lookup" do
    whole = %{sql: ~s[SELECT h0."id" FROM "hub_calls" AS h0 WHERE h0."body" = ?], params: ["x"]}

    index =
      %{
        sql: ~s[SELECT h0."to_name", count(*) FROM "hub_calls" AS h0 GROUP BY h0."to_name"],
        params: []
      }

    lookup = %{sql: ~s[SELECT h0."id" FROM "hub_calls" AS h0 WHERE h0."id" = ?], params: [1]}

    assert [{"hub_calls", _}] = QueryPlans.full_scans([whole])
    assert [{"hub_calls", _}] = QueryPlans.full_scans([index])
    assert QueryPlans.full_scans([lookup]) == []
  end

  test "the index each of four hot queries uses" do
    caller = attach("lp-hot")
    {_, sweep} = QueryPlans.capture(fn -> Hub.sweep(DateTime.utc_now()) end)
    {_, agents} = QueryPlans.capture(fn -> call_tool(caller, "agents", %{}) end)
    {_, stats} = QueryPlans.capture(fn -> Hub.Stats.summary(%{days: 7}) end)

    plan_of = fn queries, pattern ->
      q =
        Enum.find(queries, &(&1.sql =~ pattern)) || flunk("no query matches #{inspect(pattern)}")

      Enum.join(QueryPlans.plan(q), "\n")
    end

    # the sweep's expiry, every 15 s
    assert plan_of.(sweep, ~r/"deadline_at" < \?/) =~ "hub_calls_status_answer_delivered_at_index"
    # the answers each name has not been handed, on every agents
    assert plan_of.(agents, ~r/GROUP BY h0."from_name"/) =~
             "hub_calls_status_answer_delivered_at_index"

    # the notes not shown: from the delivered calls, then their notes by call
    notes = plan_of.(agents, ~r/'note_shown'.*GROUP BY/s)

    assert notes =~
             ~r/^SEARCH h0 USING (COVERING )?INDEX hub_calls_status_answer_delivered_at_index/

    assert notes =~ "SEARCH h1 USING INDEX hub_events_call_id_index"

    # hub stats: the calls of its window
    assert plan_of.(stats, ~r/WHERE \(h0."inserted_at" >= \?\)$/) =~ "hub_calls_inserted_at_index"
  end
end
