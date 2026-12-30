defmodule Hub.UpgradePathTest do
  # A database as an earlier release left it comes up under this one through the ledger import.
  # Each is built by running the migrations as they were before the hub became a project of its
  # own (test/fixtures/migrations_before_extraction, chief proper's included; their code is what
  # shipped: the test on `@shipped` below) up to that release's newest one, and filled with
  # synthetic rows in every table it had. Started as it is (`Hub.Release.migrate_at_start/2`,
  # with this tree's migrations), it is refused, unchanged, with the import named. Then the
  # import's way: its normalization (`Hub.LedgerImport.Normalize.run/2`, which the import runs
  # on its copy), and the start, with nothing left to run. Then: only this tree's migrations
  # are recorded, no row of the hub's was lost or changed, the columns added since hold their
  # defaults, the database is what a new one is (tables, columns, indexes; chief's are gone),
  # and the hub's own reads and its sweep work on it. A database of its own per test, never a
  # real data folder; migrations compile again in this VM, so module conflicts are ignored and
  # it is not async.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  # each release's build line and newest migration (`git show TAG:priv/repo/migrations`);
  # pre.30 to pre.35 ship the same 29 migrations, so pre.35 stands for them all
  @releases [
    {"0.1.0-pre.35", "01ba3471e964", 20_261_208_120_000},
    {"0.1.0-pre.20", "5d7737682737", 20_261_128_100_000},
    {"0.1.0-pre.11", "4638fe8523a2", 20_261_120_120_000}
  ]

  @hub_tables ~w(hub_calls hub_events hub_endpoints hub_wake_marks)
  @before_extraction Path.expand("../fixtures/migrations_before_extraction", __DIR__)
  @statuses ~w(pending delivered answered expired cancelled failed said)

  setup do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)
    on_exit(fn -> Code.compiler_options(ignore_module_conflict: previous) end)
  end

  for {version, commit, newest} <- @releases do
    @version version
    @commit commit
    @newest newest

    test "a database of #{version} is migrated to the head with its rows and the hub reads it",
         %{tmp_dir: dir} do
      db = Path.join(dir, "hub.db")
      now = DateTime.utc_now()
      Process.put(:up_version, @version)

      before =
        with_db(db, fn pid ->
          Ecto.Migrator.run(Hub.Repo, @before_extraction, :up,
            to: @newest,
            dynamic_repo: pid,
            log: false
          )

          fill(now)
          columns = Map.new(tables(), &{&1, columns(&1)})

          %{
            counts: counts(),
            columns: columns,
            rows: Map.new(columns, fn {t, c} -> {t, rows(t, c)} end)
          }
        end)

      assert before.counts["hub_calls"] >= 280 and before.counts["hub_events"] >= 200

      # as a hub of that release left it: its build recorded
      File.write!(db <> ".build", "chief #{@version} (commit #{@commit})\n")

      # started as it is: refused, with the import named; nothing copied or changed
      assert {:error, line} = migrate(db)
      assert line =~ "`hub import-ledger --from DIR`"
      assert baks(dir) == []
      assert File.read!(db <> ".build") == "chief #{@version} (commit #{@commit})\n"
      assert with_db(db, fn _ -> counts() end) == before.counts

      # the import's way: its normalization, then the start, which has nothing to run or copy
      assert {:ok, %{changed: true}} = Hub.LedgerImport.Normalize.run(db)
      assert :ok = migrate(db)
      assert :ok = migrate(db)
      assert baks(dir) == []

      fresh = Path.join(dir, "fresh.db")

      head =
        with_db(fresh, fn pid ->
          migrate_all(pid)
          schema()
        end)

      with_db(db, fn _ ->
        # only this tree's migrations are recorded: every one ran, chief proper's are gone
        files =
          for path <- Path.wildcard(Ecto.Migrator.migrations_path(Hub.Repo) <> "/*.exs"),
              do: path |> Path.basename() |> String.slice(0, 14) |> String.to_integer()

        assert Enum.sort(versions()) == Enum.sort(files)

        # no row of the hub's lost, and every value in the columns that were there is as it was
        hub = Map.take(before.columns, @hub_tables)
        assert Map.take(counts(), Map.keys(hub)) == Map.take(before.counts, Map.keys(hub))

        for {table, old} <- hub,
            do: assert(rows(table, old) == before.rows[table], "#{table}: values changed")

        # the columns added since hold their defaults in every row that was there
        for {table, old} <- hub,
            col <- columns(table) -- old,
            do: assert(off_default(table, col) == 0, "#{table}.#{col["name"]} is not its default")

        # the database is what a new one is (tables, columns, indexes): chief's tables are gone
        now_schema = schema()
        assert now_schema.tables == head.tables
        assert now_schema.indexes == head.indexes

        # the hub's own reads and its sweep
        assert {entries, _} = Hub.listing(all: true)
        assert length(entries) >= 40
        assert is_map(Hub.waiting())
        assert is_list(Hub.sweep(now))
        stats = Hub.Stats.summary(%{days: 90, now: now})
        assert stats.requests.total == Enum.count(statuses(), &(&1 != "said"))
        assert stats.lines.total == Enum.count(statuses(), &(&1 == "said"))

        # a wake mark in the term format of pre.29 to pre.32 reads as no mark; a JSON one reads
        if @newest >= 20_261_208_120_000 do
          assert Hub.Numbers.woke("up-#{@version}-term") == []
          assert Hub.Numbers.woke("up-#{@version}-json") == [{:request, 7}]
        end
      end)
    end
  end

  # -- the rows ----------------------------------------------------------------------------------

  # The old databases above are built from the fixture's migration files, so they are what
  # those releases built only while the files they shipped stay as they were. Each one's code
  # (its comments and layout left out, and the fixture's module names read as the shipped
  # ones), as shipped by v0.1.0-pre.11, pre.20 and pre.35 and checked against
  # `git show TAG:priv/repo/migrations/FILE` when this list was written.
  @shipped [
    {"20261106000000_create_oban.exs", "c3eae599b304da2b"},
    {"20261106000100_create_chief_tables.exs", "665ba58fb381bec6"},
    {"20261107000000_channel_runtime.exs", "593682008c244195"},
    {"20261107000100_usage_backoff.exs", "b5a24ce132fecfcf"},
    {"20261107000200_observation_and_pending_slots.exs", "2b7a034d0a0edaaa"},
    {"20261107000300_slack_delivery_and_receipts.exs", "ed30713cb9956788"},
    {"20261107000400_slack_review_safety.exs", "b71c2f4a1e56a1fd"},
    {"20261107000500_background_sessions.exs", "67271cedaf2b407d"},
    {"20261107000600_native_usage_wait.exs", "bdb5c1b047f827b6"},
    {"20261107000700_reply_open_question.exs", "ec42f563ac703b49"},
    {"20261112000000_hub.exs", "d6215214dca46e01"},
    {"20261112150000_add_agent_guard.exs", "b96c9cd0b247b190"},
    {"20261112160000_add_run_block_kind.exs", "1c31465dfc2b153b"},
    {"20261112170000_hub_endpoint_secret.exs", "34b35cb197498369"},
    {"20261112180000_hub_rate_indexes.exs", "9849aa48e44e6ea8"},
    {"20261112190000_add_agent_workspace.exs", "0e06149a15bb1460"},
    {"20261112200000_add_turn_os_pid_at.exs", "4210908df617d5bf"},
    {"20261112210000_add_channel_session_leftovers.exs", "d9375a856343def3"},
    {"20261116120000_add_hub_endpoint_sandbox.exs", "6b98f18926c2f0a0"},
    {"20261120120000_add_hub_endpoint_agent.exs", "c643b090122d4b45"},
    {"20261120180000_add_hub_call_undelivered_at.exs", "75e2406fe57559b1"},
    {"20261121120000_add_hub_call_held.exs", "0b71ae7073975005"},
    {"20261121200000_add_hub_event_channel.exs", "0d003863b63b80db"},
    {"20261123120000_add_hub_endpoint_project.exs", "905f331e453baba7"},
    {"20261124120000_add_hub_call_sessions.exs", "4d6d3315f8f534bd"},
    {"20261124200000_add_hub_call_re.exs", "c333a39d57d29aaf"},
    {"20261128100000_index_hub_call_parent.exs", "763de0641ebfd3d4"},
    {"20261206120000_add_hub_endpoint_codex_profile.exs", "adb3d52e6430311c"},
    {"20261208120000_create_hub_wake_marks.exs", "482f3faf1ec773e8"}
  ]

  test "the migrations the releases above shipped are unchanged in code" do
    for {file, hash} <- @shipped do
      assert code_hash(Path.join(@before_extraction, file)) == hash,
             "#{file} changed since it shipped: a released database ran the old code. Add a " <>
               "new migration instead (and keep this list as it is)."
    end
  end

  # This tree keeps the hub's migrations as they were, under the module prefix
  # Hub.Repo.Migrations (a database records a migration's version only, not its module), but
  # for hub.exs: it no longer alters chief's agents and runs (a database made before has those
  # columns; a new one has neither table). Any other change is a new migration. hub.exs's code
  # as it is here, and with its module name read as the shipped prefix's.
  @hub_exs {"20261112000000_hub.exs", "054db1db99f1a1f4", "a3fa6aaa95e0babc"}

  test "the 18 retained migrations match the fixture but for the module prefix and hub.exs's alters of chief's tables" do
    dir = Ecto.Migrator.migrations_path(Hub.Repo)
    {hub_exs, as_is, as_shipped} = @hub_exs

    files = dir |> Path.join("*.exs") |> Path.wildcard() |> Enum.map(&Path.basename/1)
    fixture = File.ls!(@before_extraction)
    retained = Enum.filter(files, &(&1 in fixture))
    assert length(retained) == 18

    for file <- files do
      assert File.read!(Path.join(dir, file)) =~ ~r/^defmodule Hub\.Repo\.Migrations\.\w+ do$/m,
             file
    end

    for file <- retained, file != hub_exs do
      assert code_hash(Path.join(dir, file)) == code_hash(Path.join(@before_extraction, file)),
             file
    end

    assert code_hash(Path.join(dir, hub_exs), :as_is) == as_is
    assert code_hash(Path.join(dir, hub_exs)) == as_shipped
  end

  # The code of a migration file, comments and layout left out; its module name read as the
  # shipped prefix's (Chief.Repo.Migrations) unless `:as_is`.
  defp code_hash(path, how \\ :as_shipped) do
    path
    |> File.read!()
    |> then(fn code ->
      if how == :as_is,
        do: code,
        else:
          String.replace(
            code,
            ~r/\b(Chief\.Repo\.BeforeExtraction|Hub\.Repo\.Migrations)\./,
            "Chief.Repo.Migrations."
          )
    end)
    |> Code.string_to_quoted!()
    |> Macro.prewalk(&Macro.update_meta(&1, fn _ -> [] end))
    |> Macro.to_string()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  # Synthetic rows: the hub's tables as a hub fills them (calls in each status, lines, notes,
  # holds, deliveries, posts, names, wake marks), every other table ten rows of its own, parents
  # before children.
  defp fill(now) do
    tables = tables()
    if "hub_endpoints" in tables, do: endpoints(now)
    if "hub_calls" in tables, do: calls(now)
    if "hub_events" in tables, do: events(now)
    if "hub_wake_marks" in tables, do: wake_marks(now)

    for table <- by_parents(tables -- @hub_tables), n = 10, i <- 1..n, do: insert(table, %{}, i)
  end

  defp endpoints(now) do
    for i <- 1..50 do
      insert(
        "hub_endpoints",
        %{
          "name" => "up-#{i}",
          "kind" => Enum.at(~w(session session session amp_thread codex_thread), rem(i, 5)),
          "harness" => Enum.at(~w(claude codex amp antigravity cli), rem(i, 5)),
          "cwd" => "/tmp/up-#{i}",
          "last_seen_at" => at(now, -i * 3600),
          "secret_hash" => if(rem(i, 2) == 0, do: "hash-#{i}"),
          "agent_key" => if(rem(i, 3) == 0, do: "claude:#{i}"),
          "agent_session" => if(rem(i, 3) == 0, do: "s-#{i}"),
          "name_source" => if(rem(i, 3) == 0, do: "folder"),
          "sandbox" => if(rem(i, 5) == 4, do: "read-only"),
          "project" => "/tmp/up",
          "inserted_at" => at(now, -86_400),
          "updated_at" => at(now, -i * 3600)
        },
        i
      )
    end
  end

  # 280 calls, 40 of each status, asked over the last two days; open ones only between
  # sessions (an open call to a thread or an agent would start a turn when swept)
  defp calls(now) do
    for i <- 1..280 do
      status = Enum.at(@statuses, rem(i, 7))
      asked = -i * 600
      closed? = status in ~w(answered expired cancelled failed)

      to_kind =
        if closed? and rem(i, 4) == 0,
          do: Enum.at(~w(amp_thread codex_thread agent), rem(i, 3)),
          else: "session"

      insert(
        "hub_calls",
        %{
          "from_name" => "up-#{rem(i, 10) + 1}",
          "from_kind" => "session",
          "to_name" => "up-#{rem(i, 20) + 11}",
          "to_kind" => to_kind,
          "body" => "request #{i}",
          "status" => status,
          "hop" => 1,
          "parent_call_id" => if(i > 10 and rem(i, 9) == 0, do: i - 7),
          "answer" => if(closed?, do: "answer #{i}"),
          "answer_from" => if(closed?, do: "up-#{rem(i, 20) + 11}"),
          "delivered_at" => if(status not in ~w(pending said), do: at(now, asked + 5)),
          "answered_at" => if(closed?, do: at(now, asked + 60)),
          "answer_delivered_at" => if(closed? and rem(i, 3) != 0, do: at(now, asked + 62)),
          "attempts" => rem(i, 13),
          "deadline_at" => at(now, asked + 86_400),
          "undelivered_at" =>
            if(status == "pending" and rem(i, 2) == 0, do: at(now, asked + 300)),
          "held_at" => if(status == "delivered" and rem(i, 2) == 0, do: at(now, asked + 30)),
          "held_reason" => if(status == "delivered" and rem(i, 2) == 0, do: "ask the user"),
          "from_session" => if(rem(i, 5) == 0, do: "s-#{i}"),
          "to_session" => if(rem(i, 6) == 0, do: "s-#{i + 1}"),
          "re_call_id" => if(rem(i, 11) == 0, do: i - 1),
          "replaces" => rem(i, 11) == 0,
          "origin_host" => if(rem(i, 10) == 0, do: "peer"),
          "origin_call_id" => if(rem(i, 10) == 0, do: i),
          "inserted_at" => at(now, asked),
          "updated_at" => at(now, asked + 62)
        },
        i
      )
    end
  end

  # what the hub logs on calls: deliveries, notes and their showing, lines shown, holds, and
  # channel posts (no call)
  defp events(now) do
    kinds = ~w(delivered note note_shown line_shown held answered posted)

    for i <- 1..210 do
      kind = Enum.at(kinds, rem(i, 7))
      posted? = kind == "posted"

      insert(
        "hub_events",
        %{
          "call_id" => if(not posted?, do: rem(i, 280) + 1),
          "kind" => kind,
          "sender_kind" => "session",
          "sender_principal" => "up-#{rem(i, 10) + 1}",
          "sender_via" => "session",
          "body" => if(kind in ~w(note posted), do: "text #{i}"),
          "meta" => Jason.encode!(%{"how" => "push", "harness" => "claude", "note_id" => i}),
          "channel" => if(posted?, do: "up"),
          "inserted_at" => at(now, -i * 300)
        },
        i
      )
    end
  end

  defp wake_marks(now) do
    ms = DateTime.to_unix(now, :millisecond)

    for {number, ids} <-
          [
            {"up-#{version()}-term", :erlang.term_to_binary([{:request, 7}])},
            {"up-#{version()}-json", ~s([["request",7]])}
          ] ++ for(i <- 1..18, do: {"up-mark-#{i}", ~s([["line",#{i}]])}) do
      Hub.Repo.query!("INSERT INTO hub_wake_marks (number, ids, at) VALUES (?, ?, ?)", [
        number,
        ids,
        ms
      ])
    end
  end

  defp version, do: Process.get(:up_version)

  # A row of `table`: the given values for its columns (others left out), and for each NOT NULL
  # column without a default that is not given, a value of its own (`i` keeps unique ones
  # unique); a column that refers to another table takes one of its rows.
  defp insert(table, given, i) do
    parents = Map.new(foreign_keys(table))

    row =
      for col <- columns(table),
          name = col["name"],
          not (col["pk"] == 1 and col["type"] == "INTEGER"),
          value = value(col, given, parents, table, i),
          value != :skip,
          not (is_nil(value) and col["notnull"] == 1),
          do: {name, value}

    {names, values} = Enum.unzip(row)
    marks = Enum.map_join(values, ", ", fn _ -> "?" end)
    cols = Enum.map_join(names, ", ", &~s("#{&1}"))
    # as Ecto stores a boolean: a raw query would bind `true` as the text "true"
    values = Enum.map(values, &if(is_boolean(&1), do: if(&1, do: 1, else: 0), else: &1))
    Hub.Repo.query!(~s[INSERT INTO "#{table}" (#{cols}) VALUES (#{marks})], values)
  end

  defp value(%{"name" => name} = col, given, parents, table, i) do
    cond do
      Map.has_key?(given, name) -> given[name]
      Map.has_key?(parents, name) and col["notnull"] == 1 -> parent_id(parents[name], i)
      col["notnull"] == 1 and is_nil(col["dflt_value"]) -> synthetic(col, table, i)
      true -> :skip
    end
  end

  defp synthetic(%{"name" => name, "type" => type}, table, i) do
    type = String.upcase(type || "")

    cond do
      String.ends_with?(name, "_at") ->
        DateTime.utc_now() |> DateTime.add(i, :second) |> DateTime.to_iso8601()

      type =~ "INT" ->
        i

      type =~ "BOOL" ->
        0

      type =~ ~r/REAL|NUMERIC|DECIMAL|FLOAT/ ->
        i * 1.5

      type =~ ~r/BLOB|BINARY/ ->
        <<i::32>>

      true ->
        "#{table}-#{name}-#{i}"
    end
  end

  defp parent_id(table, i) do
    %{rows: ids} = Hub.Repo.query!(~s[SELECT id FROM "#{table}" ORDER BY id])
    ids |> List.flatten() |> Enum.at(rem(i - 1, length(ids)))
  end

  # the tables in an order where each comes after those it refers to (not counting itself)
  defp by_parents(tables), do: by_parents(tables, [])
  defp by_parents([], done), do: Enum.reverse(done)

  defp by_parents(left, done) do
    {ready, rest} =
      Enum.split_with(left, fn t ->
        foreign_keys(t)
        |> Enum.map(&elem(&1, 1))
        |> Enum.reject(&(&1 == t))
        |> Enum.all?(&(&1 in done or &1 not in left))
      end)

    if ready == [], do: raise("tables refer to each other: #{inspect(left)}")
    by_parents(rest, Enum.reverse(ready) ++ done)
  end

  # -- reading the database ----------------------------------------------------------------------

  defp tables do
    Hub.Repo.query!(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'schema_migrations' ORDER BY name"
    ).rows
    |> List.flatten()
  end

  defp columns(table) do
    %{columns: names, rows: rows} = Hub.Repo.query!(~s[PRAGMA table_info("#{table}")])
    Enum.map(rows, &(names |> Enum.zip(&1) |> Map.new() |> Map.delete("cid")))
  end

  defp foreign_keys(table) do
    %{columns: names, rows: rows} = Hub.Repo.query!(~s[PRAGMA foreign_key_list("#{table}")])
    for row <- rows, m = Map.new(Enum.zip(names, row)), do: {m["from"], m["table"]}
  end

  defp counts do
    Map.new(tables(), fn t ->
      {t, Hub.Repo.query!(~s[SELECT count(*) FROM "#{t}"]).rows |> hd() |> hd()}
    end)
  end

  defp statuses, do: Hub.Repo.query!("SELECT status FROM hub_calls").rows |> List.flatten()

  defp off_default(table, %{"name" => name, "dflt_value" => dflt}) do
    Hub.Repo.query!(
      ~s[SELECT count(*) FROM "#{table}" WHERE NOT ("#{name}" IS #{dflt || "NULL"})]
    ).rows
    |> hd()
    |> hd()
  end

  # tables with their columns, and every index with its definition (as SQLite keeps it)
  defp schema do
    indexes =
      Hub.Repo.query!(
        "SELECT name, tbl_name, sql FROM sqlite_master WHERE type = 'index' ORDER BY name"
      ).rows

    %{tables: Map.new(tables(), &{&1, columns(&1)}), indexes: indexes}
  end

  defp versions,
    do: Hub.Repo.query!("SELECT version FROM schema_migrations").rows |> List.flatten()

  # -- the database ------------------------------------------------------------------------------

  # every row's values in these columns, sorted (the order a table returns them in is not fixed)
  defp rows(table, columns) do
    cols = Enum.map_join(columns, ", ", &~s("#{&1["name"]}"))
    %{rows: rows} = Hub.Repo.query!(~s[SELECT #{cols} FROM "#{table}"])
    Enum.sort(rows)
  end

  defp migrate(db),
    do:
      Hub.Release.migrate_at_start(Hub.Repo,
        database: db,
        build: "agent-hub 0.1.0-pre.37 (commit 9999999aaaa)"
      )

  defp migrate_all(pid),
    do: Ecto.Migrator.run(Hub.Repo, :up, all: true, dynamic_repo: pid, log: false)

  defp baks(dir),
    do: dir |> Path.join("*.bak") |> Path.wildcard() |> Enum.map(&Path.basename/1) |> Enum.sort()

  defp with_db(db, fun) do
    {:ok, pid} =
      Hub.Repo.start_link(
        name: nil,
        database: db,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        log: false
      )

    previous = Hub.Repo.put_dynamic_repo(pid)

    try do
      fun.(pid)
    after
      Hub.Repo.put_dynamic_repo(previous)
      Supervisor.stop(pid)
    end
  end

  defp at(now, s), do: now |> DateTime.add(s, :second) |> DateTime.to_iso8601()
end
