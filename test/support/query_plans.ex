defmodule Hub.Test.QueryPlans do
  @moduledoc """
  The SQL an operation runs, and SQLite's plan for each statement (`EXPLAIN QUERY PLAN`).
  `capture/1` collects every query the repo runs while `fun` runs, from any process (the
  hub's connections and tasks too): run nothing else meanwhile.
  """

  @event [:hub, :repo, :query]

  @doc "Runs `fun`; returns `{result, [%{sql, params, ms}]}` in the order they ran."
  def capture(fun) do
    id = {__MODULE__, make_ref()}
    table = :ets.new(:query_capture, [:public, :duplicate_bag])

    :telemetry.attach(
      id,
      @event,
      fn _event, measures, meta, table ->
        ms = System.convert_time_unit(measures[:total_time] || 0, :native, :microsecond) / 1000
        :ets.insert(table, {System.unique_integer([:monotonic]), meta.query, meta.params, ms})
      end,
      table
    )

    try do
      result = fun.()

      queries =
        table
        |> :ets.tab2list()
        |> Enum.sort()
        |> Enum.map(fn {_, sql, params, ms} -> %{sql: sql, params: params, ms: ms} end)

      {result, queries}
    after
      :telemetry.detach(id)
      :ets.delete(table)
    end
  end

  @doc "The plan lines of one statement, run with its own parameters; raises if it cannot be explained."
  def plan(%{sql: sql, params: params}) do
    %{rows: rows} = Ecto.Adapters.SQL.query!(Hub.Repo, "EXPLAIN QUERY PLAN " <> sql, params)
    Enum.map(rows, &List.last/1)
  end

  @doc """
  Statements that read a whole hub table or a whole index of one: a plan line `SCAN <alias>`,
  with or without `USING [COVERING] INDEX` (SQLite before 3.36: `SCAN TABLE <table> AS <alias>`),
  for an alias the statement gives one of `tables` (`FROM "hub_calls" AS h0`).
  """
  def full_scans(queries, tables \\ ~w(hub_calls hub_events)) do
    for q <- queries,
        aliases = Map.new(Regex.scan(~r/"(\w+)" AS (\w+)/, q.sql), fn [_, t, a] -> {a, t} end),
        line <- plan(q),
        [_, a] <- [
          Regex.run(~r/^SCAN (?:TABLE \w+ AS )?(\w+)(?: USING (?:COVERING )?INDEX \w+)?$/, line)
        ],
        aliases[a] in tables,
        uniq: true,
        do: {aliases[a], q.sql}
  end
end
