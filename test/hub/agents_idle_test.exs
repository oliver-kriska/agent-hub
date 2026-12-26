defmodule Hub.AgentsIdleTest do
  # `agents` names since when an online session has had nothing to do (`idle_since`): the
  # time of its last answer, while it has taken no request since and has none open or held.
  # One query for all names, on the (to_name, status) index. And the person's table: the
  # LAST SEEN cell of such a session says for how long.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  alias Hub.Call

  @compile {:no_warn_undefined, [AgentList]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    :ok
  end

  defp row(name, opts \\ []) do
    Hub.directory_json(Keyword.put_new(opts, :all, true))
    |> Jason.decode!()
    |> Map.fetch!("endpoints")
    |> Enum.find(&(&1["name"] == name))
  end

  # `asker` asks ai-w (`worker`, pushed), the worker takes it: the call id
  defp ask_taken(asker, worker, text \\ "a piece") do
    {_, false} = call_tool(asker, "ask", %{"to" => "ai-w", "request" => text})
    await_request(worker)["meta"]["call_id"]
  end

  # the next request pushed to it, past lines and notes (at most 5 of them)
  defp await_request(worker, left \\ 5) do
    case await_event(worker) do
      %{"meta" => %{"kind" => "request"}} = event -> event
      other when left > 0 -> if is_map(other), do: await_request(worker, left - 1), else: other
    end
  end

  defp answer(worker, id) do
    {_, false} = call_tool(worker, "answer", %{"call_id" => id, "text" => "done"})
    Hub.repo().get!(Call, id).answered_at
  end

  test "idle from its last answer until it takes the next request" do
    worker = attach("ai-w", push: true)
    asker = attach("ai-m")

    # never answered anything: not idle
    refute Map.has_key?(row("ai-w"), "idle_since")

    id = ask_taken(asker, worker)
    refute Map.has_key?(row("ai-w"), "idle_since")

    answered = answer(worker, id)
    assert row("ai-w")["idle_since"] == DateTime.to_iso8601(answered)

    # a line to it changes nothing
    {_, false} = call_tool(asker, "say", %{"to" => "ai-w", "text" => "main moved"})
    assert row("ai-w")["idle_since"] == DateTime.to_iso8601(answered)

    # a new request, not taken yet: open, so not idle; taken: not idle; answered: idle again
    id2 = ask_taken(asker, worker, "the next piece")
    refute Map.has_key?(row("ai-w"), "idle_since")
    answered2 = answer(worker, id2)
    assert row("ai-w")["idle_since"] == DateTime.to_iso8601(answered2)

    # the asker never answered anything
    refute Map.has_key?(row("ai-m"), "idle_since")
  end

  test "not idle while a request waits for it, is held, or was taken after its last answer" do
    worker = attach("ai-w", push: true)
    asker = attach("ai-m")
    answer(worker, ask_taken(asker, worker))
    assert row("ai-w")["idle_since"]

    # held for its person's decision: open
    held = ask_taken(asker, worker, "hold this")
    {_, false} = call_tool(worker, "hold", %{"call_id" => held, "text" => "asking my user"})
    assert %Call{status: "delivered", held_at: %DateTime{}} = Hub.repo().get!(Call, held)
    refute Map.has_key?(row("ai-w"), "idle_since")

    # cancelled by its asker while the worker had it: taken after the last answer
    {_, false} = call_tool(asker, "cancel", %{"call_id" => held})
    assert Hub.repo().get!(Call, held).status == "cancelled"
    refute Map.has_key?(row("ai-w"), "idle_since")

    # waiting undelivered: open
    answer(worker, ask_taken(asker, worker, "one more"))
    assert row("ai-w")["idle_since"]

    Hub.repo().insert!(%Call{
      from_name: "ai-m",
      from_kind: "session",
      to_name: "ai-w",
      to_kind: "session",
      body: "queued",
      status: "pending",
      deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    })

    refute Map.has_key?(row("ai-w"), "idle_since")
  end

  test "only an answer counts: a call that expired, failed or was cancelled unread is none" do
    _quiet = attach("ai-q")
    _worker = attach("ai-w")
    now = DateTime.utc_now()

    # every close stamps answered_at; none of these was answered, and none was taken
    for status <- ~w(expired failed cancelled) do
      Hub.repo().insert!(%Call{
        from_name: "ai-m",
        from_kind: "session",
        to_name: "ai-q",
        to_kind: "session",
        body: status,
        status: status,
        answered_at: now,
        deadline_at: now
      })
    end

    refute Map.has_key?(row("ai-q"), "idle_since")

    # an answered one, then a later close of an untaken one: idle from the answer
    before = DateTime.add(now, -600, :second)

    Hub.repo().insert!(%Call{
      from_name: "ai-m",
      from_kind: "session",
      to_name: "ai-w",
      to_kind: "session",
      body: "done before",
      status: "answered",
      delivered_at: DateTime.add(before, -60, :second),
      answered_at: before,
      deadline_at: now
    })

    Hub.repo().insert!(%Call{
      from_name: "ai-m",
      from_kind: "session",
      to_name: "ai-w",
      to_kind: "session",
      body: "expired unread",
      status: "expired",
      answered_at: now,
      deadline_at: now
    })

    assert {:ok, at, _} = DateTime.from_iso8601(row("ai-w")["idle_since"])
    assert DateTime.compare(at, before) == :eq
  end

  test "never for an offline session, nor in what a peer gets" do
    worker = attach("ai-w", push: true)
    asker = attach("ai-m")
    answer(worker, ask_taken(asker, worker))
    assert row("ai-w")["idle_since"]
    refute Map.has_key?(row("ai-w", local_only: true), "idle_since")

    :gen_tcp.close(worker)
    eventually(fn -> row("ai-w")["online"] == false end)
    refute Map.has_key?(row("ai-w"), "idle_since")
  end

  test "a call bound to a session that ended keeps nothing busy and waits for no one" do
    worker = attach("ai-w", push: true, session: "claude:ai-live", session_from: "hook")
    asker = attach("ai-m")
    answered = answer(worker, ask_taken(asker, worker))
    assert row("ai-w")["idle_since"] == DateTime.to_iso8601(answered)

    bound = fn session, status ->
      Hub.repo().insert!(%Call{
        from_name: "ai-m",
        from_kind: "session",
        to_name: "ai-w",
        to_kind: "session",
        to_session: session,
        body: "for one session",
        status: status,
        delivered_at: if(status == "delivered", do: DateTime.utc_now()),
        deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
      })
    end

    # a request bound to a session of ai-w that ended (no connection, no process): no one's
    # here; nor an answer to an ask that session made and never took
    gone = bound.("claude:ai-gone", "pending")
    _taken = bound.("claude:ai-gone", "delivered")

    Hub.repo().insert!(%Call{
      from_name: "ai-w",
      from_kind: "session",
      from_session: "claude:ai-gone",
      to_name: "ai-m",
      to_kind: "session",
      body: "asked by the ended session",
      status: "answered",
      answered_at: DateTime.utc_now(),
      deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    })

    assert row("ai-w")["idle_since"] == DateTime.to_iso8601(answered)
    refute Map.has_key?(row("ai-w"), "waiting")
    refute Map.has_key?(Hub.waiting(), "ai-w")

    # an answer of a session that ended is not the one's here: the name passed on
    later = DateTime.add(answered, 1, :second)

    Hub.repo().insert!(%Call{
      from_name: "ai-m",
      from_kind: "session",
      to_name: "ai-w",
      to_kind: "session",
      to_session: "claude:ai-gone",
      body: "answered by the ended session",
      status: "answered",
      answered_at: later,
      deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    })

    assert row("ai-w")["idle_since"] == DateTime.to_iso8601(answered)

    # one bound to the session here, and one bound to no session: busy, and waiting
    Hub.repo().delete!(gone)
    live = bound.("claude:ai-live", "pending")
    refute Map.has_key?(row("ai-w"), "idle_since")
    assert Hub.waiting()["ai-w"] == 1
    Hub.repo().delete!(live)
    _unbound = bound.(nil, "pending")
    refute Map.has_key?(row("ai-w"), "idle_since")
    assert Hub.waiting()["ai-w"] == 1
  end

  test "one query for every listed name, on the (to_name, status) index" do
    assert Hub.idle_since([]) == %{}

    {sql, params} =
      Ecto.Adapters.SQL.to_sql(:all, Hub.repo(), Hub.idle_query(["a", "b", "c"]))

    %{rows: plan} = Ecto.Adapters.SQL.query!(Hub.repo(), "EXPLAIN QUERY PLAN " <> sql, params)
    plan = Enum.map_join(plan, "\n", &List.last/1)

    assert plan =~ "USING INDEX hub_calls_to_name_status_index"
    refute plan =~ ~r/SCAN hub_calls(?! USING)/
  end

  test "the table says for how long an online session has been idle" do
    now = ~U[2026-12-10 12:00:00Z]

    text =
      AgentList.text(
        JSON.encode!(%{
          "endpoints" => [
            %{
              "name" => "w",
              "kind" => "session",
              "harness" => "claude",
              "listening" => "push",
              "online" => true,
              "idle_since" => "2026-12-10T11:34:10Z"
            },
            %{"name" => "b", "kind" => "session", "harness" => "codex", "online" => true}
          ],
          "host" => "h"
        }),
        now
      )

    assert text =~ ~r/\nw +claude +push +- +- +online, idle 25 min\n/
    assert text =~ ~r/\nb +codex .* online$/m
  end
end
