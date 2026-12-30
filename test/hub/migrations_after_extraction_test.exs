defmodule Hub.MigrationsAfterExtractionTest do
  # The hub's migrations without chief proper's (their versions: the import's,
  # `Hub.LedgerImport.Normalize.retired/0`). A database made before (all 32 migrations, as
  # test/fixtures/migrations_before_extraction holds them: the same code under module names of
  # their own) is refused at the start, unchanged, with the way out: the ledger import, which
  # brings its hub rows into a new database. A new database gets the hub's and Oban's tables
  # only. Databases of their own, never a real data folder; migrations compile again in this
  # VM, so module conflicts are ignored and it is not async.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  @before_extraction Path.expand("../fixtures/migrations_before_extraction", __DIR__)
  @after_extraction [20_261_230_190_000]
  @build "agent-hub 0.1.0-pre.39 (commit 9999999aaaa)"
  @missing "** FILE NOT FOUND **"

  # what a new database has, besides schema_migrations
  @hub_tables ~w(hub_calls hub_endpoints hub_events hub_wake_marks)
  @new_tables @hub_tables ++ ~w(oban_jobs)

  # chief proper's tables, as the 14 retired migrations (and hub.exs's alters) left them
  @chief_tables ~w(agents channel_sessions deliveries jobs messages runs schedule_slots
                   slack_receipts turns)

  setup do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)
    level = Logger.level()

    on_exit(fn ->
      Code.compiler_options(ignore_module_conflict: previous)
      Logger.configure(level: level)
    end)
  end

  test "the fixture is the 32 migrations as they were, and the tree keeps 18 of them" do
    fixture = versions_in(@before_extraction)
    tree = versions_in(Ecto.Migrator.migrations_path(Hub.Repo))
    retired = Hub.LedgerImport.Normalize.retired()
    {retained, added} = Enum.split_with(tree, &(&1 in fixture))

    assert length(fixture) == 32 and length(retained) == 18 and length(retired) == 14
    assert Enum.sort(retained ++ retired) == fixture
    assert added == @after_extraction
    assert MapSet.disjoint?(MapSet.new(tree), MapSet.new(retired))
  end

  test "a database of all 32 migrations: the start refuses it, names the import, and changes nothing",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")

    before =
      with_db(db, fn pid ->
        Ecto.Migrator.run(Hub.Repo, @before_extraction, :up,
          all: true,
          dynamic_repo: pid,
          log: false
        )

        fill()
        %{versions: versions(), counts: counts(), schema: schema()}
      end)

    assert length(before.versions) == 32
    File.write!(db <> ".build", "agent-hub 0.1.0-pre.38 (commit 1234567aaaa)\n")

    # Ecto sees the 14 as applied with no file, the 18 as applied, and only later ones pending.
    statuses = with_db(db, fn _ -> Ecto.Migrator.migrations(Hub.Repo) end)
    retired = Hub.LedgerImport.Normalize.retired()

    assert Enum.sort(for {:up, v, @missing} <- statuses, do: v) == Enum.sort(retired)
    assert length(for {:up, _, name} <- statuses, name != @missing, do: name) == 18
    assert for({:down, v, _} <- statuses, do: v) == @after_extraction

    # the start: one line naming chief's versions and the import, nothing run or copied
    {result, log} = with_info_log(fn -> migrate(db) end)
    assert {:error, line} = result
    assert line =~ "the database #{db} has migration(s) "
    for v <- retired, do: assert(line =~ Integer.to_string(v))
    assert line =~ "If a newer version used it, start that version again"
    assert line =~ "If it is a database of chief from before the hub was a project of its own"
    assert line =~ "`hub import-ledger --from DIR`"
    refute log =~ "== Running"
    refute log =~ "copied the database"

    # nothing copied, nothing run, nothing written: the build record is the old one
    assert dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".bak")) == []
    assert File.read!(db <> ".build") == "agent-hub 0.1.0-pre.38 (commit 1234567aaaa)\n"

    with_db(db, fn _ ->
      assert versions() == before.versions
      assert counts() == before.counts
      assert schema() == before.schema
      assert hub_rows() == expected_hub_rows()
    end)
  end

  test "the hub's tables reach no chief table: no foreign key, no trigger, either way",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")

    with_db(db, fn pid ->
      Ecto.Migrator.run(Hub.Repo, @before_extraction, :up,
        all: true,
        dynamic_repo: pid,
        log: false
      )

      assert Enum.sort(tables()) == Enum.sort(@new_tables ++ @chief_tables)

      # a hub table's foreign keys name hub tables only, and no chief table's names one
      for table <- tables(), {_from, to} <- foreign_keys(table) do
        assert String.starts_with?(table, "hub_") == String.starts_with?(to, "hub_"),
               "#{table} -> #{to}"
      end

      assert foreign_keys("hub_calls") == [{"parent_call_id", "hub_calls"}]

      # triggers: the hub's two on hub_events, naming no other table; chief's name no hub table
      for [name, table, sql] <- triggers() do
        if String.starts_with?(table, "hub_") do
          assert name in ~w(hub_events_no_update hub_events_no_delete)
          for other <- @chief_tables, do: refute(sql =~ ~r/\b#{other}\b/, "#{name}: #{other}")
        else
          refute sql =~ "hub_", name
        end
      end
    end)
  end

  test "a new database gets the hub's and Oban's tables only", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    {result, log} = with_info_log(fn -> migrate(db) end)
    assert result == :ok
    assert log =~ "hubd: created the database at #{db}"

    with_db(db, fn _ ->
      assert Enum.sort(tables()) == Enum.sort(@new_tables)

      assert Enum.sort(versions()) ==
               Enum.sort(versions_in(Ecto.Migrator.migrations_path(Hub.Repo)))

      assert [[0, _, "re_call_id"]] = q("PRAGMA index_info('hub_calls_re_call_id_index')")

      assert triggers() |> Enum.map(&hd/1) |> Enum.sort() ==
               ~w(hub_events_no_delete hub_events_no_update)

      for table <- tables(), {_from, to} <- foreign_keys(table), do: assert(to == "hub_calls")
    end)
  end

  # -- rows ------------------------------------------------------------------------------------

  # a few hub rows as a hub writes them, and one row in a chief table
  defp fill do
    at = "2026-12-10T10:00:00.000000Z"

    Hub.Repo.query!(
      "INSERT INTO hub_endpoints (name, kind, harness, inserted_at, updated_at) VALUES (?1, 'session', 'claude', ?2, ?2), (?3, 'session', 'codex', ?2, ?2)",
      ["kept-a", at, "kept-b"]
    )

    for {status, i} <- Enum.with_index(~w(answered pending said)) do
      Hub.Repo.query!(
        "INSERT INTO hub_calls (from_name, from_kind, to_name, to_kind, body, status, deadline_at, inserted_at, updated_at) VALUES ('kept-a', 'session', 'kept-b', 'session', ?1, ?2, ?3, ?3, ?3)",
        ["body #{i}", status, at]
      )
    end

    Hub.Repo.query!(
      "INSERT INTO hub_events (call_id, kind, body, inserted_at) VALUES (1, 'asked', 'body 0', ?1)",
      [at]
    )

    Hub.Repo.query!(
      "INSERT INTO agents (name, repo_path, inserted_at, updated_at) VALUES ('old-agent', '/tmp/old', ?1, ?1)",
      [at]
    )
  end

  defp expected_hub_rows,
    do: %{
      endpoints: [["kept-a", "session"], ["kept-b", "session"]],
      calls: [["body 0", "answered"], ["body 1", "pending"], ["body 2", "said"]],
      events: [["asked", "body 0"]]
    }

  defp hub_rows,
    do: %{
      endpoints: q("SELECT name, kind FROM hub_endpoints ORDER BY name"),
      calls: q("SELECT body, status FROM hub_calls ORDER BY id"),
      events: q("SELECT kind, body FROM hub_events ORDER BY id")
    }

  # -- the database ----------------------------------------------------------------------------

  defp migrate(db),
    do: Hub.Release.migrate_at_start(Hub.Repo, database: db, build: @build)

  defp versions_in(path) do
    versions =
      for file <- File.ls!(path),
          [_, v] <- [Regex.run(~r/\A(\d{14})_.*\.exs\z/, file)],
          do: String.to_integer(v)

    Enum.sort(versions)
  end

  defp q(sql), do: Hub.Repo.query!(sql).rows

  defp versions, do: q("SELECT version FROM schema_migrations ORDER BY version") |> List.flatten()

  defp tables,
    do:
      q(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'schema_migrations'"
      )
      |> List.flatten()

  defp triggers, do: q("SELECT name, tbl_name, sql FROM sqlite_master WHERE type = 'trigger'")

  defp foreign_keys(table) do
    %{columns: names, rows: rows} = Hub.Repo.query!(~s[PRAGMA foreign_key_list("#{table}")])
    for row <- rows, m = Map.new(Enum.zip(names, row)), do: {m["from"], m["table"]}
  end

  defp counts, do: Map.new(tables(), &{&1, q(~s[SELECT count(*) FROM "#{&1}"]) |> hd() |> hd()})

  defp schema,
    do: q("SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")

  defp with_info_log(fun) do
    Logger.configure(level: :info)
    ExUnit.CaptureLog.with_log(fun)
  end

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
end
