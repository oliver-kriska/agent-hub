defmodule Hub.LedgerBenchTest do
  # The ledger at the size an outside user's reaches (nothing prunes it): 50,000 calls,
  # 200,000 events, 300 endpoints, 20 open calls, one name with 2,000 calls. Times what runs on
  # the timer and on every agents, inbox, attach and delivery, plus `hub stats --days 7`, and
  # writes each statement's plan. Not part of the suite: `mix test --only ledger_bench`;
  # LEDGER_BENCH_OUT names the report file (default: printed).
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Test.QueryPlans
  alias Hub.{Call, Endpoint, Event}

  @moduletag :ledger_bench
  @moduletag timeout: :infinity

  @calls 50_000
  @events 200_000
  @endpoints 300
  @big "big-caller"
  @runs 5
  # the indexes of 20261210150000_index_hub_calls_status_and_time, as SQL, to time building them
  @new_indexes [
    {"hub_calls_status_answer_delivered_at_index", "hub_calls (status, answer_delivered_at)"},
    {"hub_calls_inserted_at_index", "hub_calls (inserted_at)"}
  ]

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  test "the ledger's queries at size" do
    big = attach(@big)
    live = attach("bench-live", push: true)
    {build_ms, _} = :timer.tc(fn -> build() end, :millisecond)

    # what the migration costs on this ledger; LEDGER_BENCH_WITHOUT=1 then measures without them
    drop_indexes()
    {index_ms, _} = :timer.tc(fn -> create_indexes() end, :millisecond)
    if System.get_env("LEDGER_BENCH_WITHOUT") == "1", do: drop_indexes()

    ops = [
      {"sweep (every 15 s)", fn -> Hub.sweep(DateTime.utc_now()) end},
      {"numbers sweep (every 60 s)", fn -> Hub.Numbers.sweep() end},
      {"agents, a caller with 2,000 calls", fn -> call_tool(big, "agents", %{}) end},
      {"inbox, the same caller", fn -> call_tool(big, "inbox", %{}) end},
      {"attach (with its wake)",
       fn ->
         s = attach(@big)
         :gen_tcp.close(s)
       end},
      {"ask and delivery to a push listener",
       fn ->
         {text, false} = call_tool(big, "ask", %{"to" => "bench-live", "request" => "ping"})
         [_, id] = Regex.run(~r/call (\d+)/, text)
         id = String.to_integer(id)
         assert %{} = recv(live)
         eventually(fn -> Hub.repo().get!(Call, id).status == "delivered" end)
         {_, false} = call_tool(live, "answer", %{"call_id" => id, "text" => "ok"})
       end},
      {"status of one call", fn -> call_tool(big, "status", %{"call_id" => 1}) end},
      {"hub stats --days 7", fn -> Hub.Stats.summary(%{days: 7}) end}
    ]

    rows =
      for {name, fun} <- ops do
        fun.()
        {_, queries} = QueryPlans.capture(fun)
        times = for _ <- 1..@runs, do: elem(:timer.tc(fun, :microsecond), 0) / 1000
        {name, median(times), queries}
      end

    report = render(build_ms, index_ms, rows)

    case System.get_env("LEDGER_BENCH_OUT") do
      nil -> IO.puts(report)
      path -> File.write!(path, report)
    end
  end

  defp median(list), do: list |> Enum.sort() |> Enum.at(div(length(list), 2)) |> Float.round(1)

  defp drop_indexes,
    do: for({name, _} <- @new_indexes, do: Hub.repo().query!("DROP INDEX IF EXISTS #{name}"))

  defp create_indexes,
    do: for({name, on} <- @new_indexes, do: Hub.repo().query!("CREATE INDEX #{name} ON #{on}"))

  defp render(build_ms, index_ms, rows) do
    distinct =
      for {name, _, qs} <- rows, q <- qs, reduce: %{} do
        acc ->
          Map.update(acc, q.sql, {q, [name], q.ms}, fn {q0, ns, t} ->
            {q0, Enum.uniq(ns ++ [name]), t + q.ms}
          end)
      end

    head =
      "ledger: #{@calls} calls, #{@events} events, #{@endpoints} endpoints (built in #{build_ms} ms; the two indexes built in #{index_ms} ms)\n" <>
        "indexes of 20261210150000: #{if System.get_env("LEDGER_BENCH_WITHOUT") == "1", do: "dropped", else: "present"}\n\n" <>
        "| operation | median ms | statements |\n|---|---:|---:|\n" <>
        Enum.map_join(rows, "\n", fn {n, ms, qs} -> "| #{n} | #{ms} | #{length(qs)} |" end)

    body =
      distinct
      |> Enum.sort_by(fn {_, {_, _, t}} -> -t end)
      |> Enum.map_join("\n\n", fn {sql, {q, names, t}} ->
        "### #{Float.round(t, 2)} ms in one capture: #{Enum.join(names, "; ")}\n" <>
          "    " <>
          String.slice(sql, 0, 900) <>
          "\n" <>
          Enum.map_join(QueryPlans.plan(q), "\n", &("    plan: " <> &1))
      end)

    head <> "\n\n## Statements, slowest first\n\n" <> body <> "\n"
  end

  # -- the synthetic ledger ----------------------------------------------------------------

  defp build do
    now = DateTime.utc_now()
    :rand.seed(:exsss, {1, 2, 3})
    names = for i <- 1..(@endpoints - 2), do: "ep-#{i}"
    harnesses = ~w(claude claude claude amp codex)

    names
    |> Enum.map(fn n ->
      %{
        name: n,
        kind: "session",
        harness: Enum.random(harnesses),
        last_seen_at: DateTime.add(now, -:rand.uniform(60 * 86_400), :second),
        inserted_at: now,
        updated_at: now
      }
    end)
    |> chunks(fn rows -> Hub.repo().insert_all(Endpoint, rows) end)

    body = String.duplicate("a request of ordinary length. ", 27)
    answer = String.duplicate("an answer of ordinary length. ", 20)
    span = 90 * 86_400

    calls =
      for i <- 1..@calls do
        at = DateTime.add(now, -(span - div(span * i, @calls)), :second)
        big? = rem(i, 25) == 0
        {from, to} = pair(names, big?, i)
        open = @calls - i < 20

        status =
          cond do
            open ->
              if rem(i, 2) == 0, do: "pending", else: "delivered"

            rem(i, 4) == 0 ->
              "said"

            true ->
              Enum.random(
                ~w(answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered answered expired cancelled failed)
              )
          end

        closed? = status in ~w(answered expired cancelled failed)

        %{
          from_name: from,
          from_kind: "session",
          to_name: to,
          to_kind: "session",
          body: body,
          status: status,
          answer: if(status == "answered", do: answer),
          delivered_at: if(status in ~w(answered delivered), do: DateTime.add(at, 3, :second)),
          answered_at: if(closed?, do: DateTime.add(at, 60, :second)),
          answer_delivered_at: if(closed?, do: DateTime.add(at, 62, :second)),
          attempts: if(status == "pending", do: 3, else: 0),
          next_attempt_at: if(status == "pending", do: DateTime.add(now, 600, :second)),
          deadline_at: DateTime.add(at, 86_400, :second),
          inserted_at: at,
          updated_at: at
        }
      end

    chunks(calls, fn rows -> Hub.repo().insert_all(Call, rows) end)

    ids = Hub.repo().all(from c in Call, order_by: c.id, select: {c.id, c.status, c.inserted_at})
    events(ids, now)
  end

  # who calls whom: one name in every 25th call, the rest spread over the endpoints
  defp pair(_names, true, i), do: if(rem(i, 2) == 0, do: {@big, "ep-1"}, else: {"ep-2", @big})
  defp pair(names, false, _i), do: {Enum.random(names), Enum.random(names)}

  defp events(ids, _now) do
    base =
      Enum.flat_map(ids, fn {id, status, at} ->
        kinds =
          case status do
            "said" -> ~w(line line_shown)
            "answered" -> ~w(request delivered answered answer_delivered)
            "pending" -> ~w(request)
            "delivered" -> ~w(request delivered)
            other -> ["request", other]
          end

        Enum.with_index(kinds, fn k, n -> event(id, k, DateTime.add(at, n * 5, :second)) end)
      end)

    extra =
      for n <- 1..max(@events - length(base), 0) do
        {id, _, at} = Enum.at(ids, rem(n * 7919, length(ids)))

        event(
          id,
          Enum.random(~w(progress progress note note_shown)),
          DateTime.add(at, 30, :second)
        )
      end

    chunks(base ++ extra, fn rows -> Hub.repo().insert_all(Event, rows) end)
  end

  defp event(id, kind, at),
    do: %{
      call_id: id,
      kind: kind,
      sender_kind: "session",
      sender_principal: "bench",
      body: if(kind in ~w(progress note), do: "a progress line of ordinary length"),
      inserted_at: at
    }

  defp chunks(rows, fun), do: rows |> Enum.chunk_every(1_000) |> Enum.each(fun)
end
