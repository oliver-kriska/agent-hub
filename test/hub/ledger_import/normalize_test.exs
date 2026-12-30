defmodule Hub.LedgerImport.NormalizeTest do
  # Hub.LedgerImport.Normalize on databases of their own, built from the migrations as they were
  # before the hub became a project of its own (test/fixtures/migrations_before_extraction).
  # Migrations compile again in this VM, so module conflicts are ignored and it is not async.
  use ExUnit.Case, async: false

  alias Hub.LedgerImport.Normalize

  @moduletag :tmp_dir
  @moduletag :capture_log

  @before_extraction Path.expand("../../fixtures/migrations_before_extraction", __DIR__)
  @after_extraction [20_261_230_190_000]
  @hub_tables ~w(hub_calls hub_endpoints hub_events hub_wake_marks)

  setup do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)
    on_exit(fn -> Code.compiler_options(ignore_module_conflict: previous) end)
  end

  test "a database of all 32 migrations comes out a new database with the hub's rows",
       %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    hub = old(db, :all)
    new = new_db(Path.join(dir, "new.db"))

    assert {:ok, report} = Normalize.run(db)
    assert report.changed
    assert Enum.sort(report.dropped) == Enum.sort(Normalize.chief_tables())
    assert report.versions == Normalize.retired()
    assert report.jobs == 2
    assert report.migrated == @after_extraction
    assert report.gone_kind == %{endpoints: 0, calls: 1}

    with_db(db, fn _ ->
      assert shape() == new
      assert hub_rows() == hub
      assert q("SELECT queue FROM oban_jobs") == [["hub"]]
    end)

    # the file holds everything: a -wal beside it is empty
    case File.stat(db <> "-wal") do
      {:ok, %{size: size}} -> assert size == 0
      {:error, :enoent} -> :ok
    end

    # again: nothing to do, nothing written
    bytes = File.read!(db)
    assert {:ok, %{changed: false}} = Normalize.run(db)
    assert File.read!(db) == bytes
  end

  test "an older one (pre.35's 29 migrations): chief's parts out, the hub's migrations since run",
       %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    hub = old(db, 20_261_208_120_000)
    new = new_db(Path.join(dir, "new.db"))

    assert {:ok, report} = Normalize.run(db)

    assert report.migrated ==
             [20_261_210_120_000, 20_261_210_150_000, 20_261_211_090_000] ++ @after_extraction

    assert report.versions == Normalize.retired()

    with_db(db, fn _ ->
      assert shape() == new
      # the rows as they were, in the columns they had
      for {table, {cols, rows}} <- hub, do: assert(rows(table, cols) == rows, table)
    end)
  end

  test "a new database is left as it is, byte for byte", %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    new_db(db)

    with_db(db, fn _ ->
      Hub.Repo.query!(
        "INSERT INTO hub_endpoints (name, kind, inserted_at, updated_at) VALUES ('n', 'session', '2026-12-10T10:00:00Z', '2026-12-10T10:00:00Z')"
      )
    end)

    bytes = File.read!(db)
    assert {:ok, report} = Normalize.run(db)
    refute report.changed
    assert report.dropped == [] and report.versions == [] and report.migrated == []
    assert File.read!(db) == bytes
  end

  test "a version this build does not know: refused, the copy untouched", %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    old(db, :all)

    with_db(db, fn _ ->
      Hub.Repo.query!("INSERT INTO schema_migrations (version) VALUES (29991231000000)")
    end)

    bytes = File.read!(db)
    assert {:error, line} = Normalize.run(db)

    assert line ==
             "#{db} has migration(s) 29991231000000 that this build does not know: a newer version made it; nothing was changed"

    assert File.read!(db) == bytes
  end

  test "no file, a folder, a file that is no database, a database with no schema_migrations: refused",
       %{tmp_dir: dir} do
    missing = Path.join(dir, "none.db")
    assert {:error, line} = Normalize.run(missing)
    assert line =~ "no database at #{missing}"
    refute File.exists?(missing)

    assert {:error, line} = Normalize.run(dir)
    assert line =~ "is a directory, not a database file"

    text = Path.join(dir, "text.db")
    File.write!(text, String.duplicate("not sqlite ", 200))
    assert {:error, line} = Normalize.run(text)
    assert line =~ "is not an SQLite database"
    assert File.read!(text) == String.duplicate("not sqlite ", 200)

    bare = Path.join(dir, "bare.db")
    with_db(bare, fn _ -> Hub.Repo.query!("CREATE TABLE t (x INTEGER)") end)
    bytes = File.read!(bare)
    assert {:error, line} = Normalize.run(bare)
    assert line =~ "has no schema_migrations table"
    assert File.read!(bare) == bytes
  end

  # The import's copy is made by VACUUM INTO: a file in rollback mode, nothing beside it. Read
  # without a journal mode set, a refused or unchanged one stays so, header bytes included.
  test "a copy made by VACUUM INTO, refused or unchanged: byte for byte, nothing made beside it",
       %{tmp_dir: dir} do
    newer = Path.join(dir, "newer.db")
    old(newer, :all)

    with_db(newer, fn _ ->
      Hub.Repo.query!("INSERT INTO schema_migrations (version) VALUES (29991231000000)")
    end)

    new = Path.join(dir, "new.db")
    new_db(new)

    for {from, expect} <- [{newer, :refused}, {new, :unchanged}] do
      copy = Path.join(dir, "copy-#{expect}.db")
      with_db(from, fn _ -> Hub.Repo.query!("VACUUM INTO '#{copy}'") end)
      bytes = File.read!(copy)
      # rollback mode: header bytes 18 and 19 are 1
      assert binary_part(bytes, 18, 2) == <<1, 1>>

      result = Normalize.run(copy)

      case expect do
        :refused ->
          assert {:error, line} = result
          assert line =~ "has migration(s) 29991231000000 that this build does not know"

        :unchanged ->
          assert {:ok, %{changed: false}} = result
      end

      assert File.read!(copy) == bytes, "#{expect}"
      for side <- ["-wal", "-shm", "-journal"], do: refute(File.exists?(copy <> side), side)
    end
  end

  test "nothing to change, but the new database to compare with cannot be made: said so, the copy untouched",
       %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    new_db(db)
    bytes = File.read!(db)

    # the same versions, one of whose migrations fails when the new database is made
    broken = Path.join(dir, "broken")
    File.cp_r!(Ecto.Migrator.migrations_path(Hub.Repo), broken)
    [last | _] = broken |> File.ls!() |> Enum.sort(:desc)
    File.write!(Path.join(broken, last), ~s[raise "a migration that fails"\n])

    assert {:error, line} = Normalize.run(db, migrations: [broken])
    assert line =~ "comparing #{db} with a new database failed"
    assert line =~ "nothing was changed"
    assert File.read!(db) == bytes
  end

  test "a migrations folder it cannot read: refused, nothing changed", %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    old(db, :all)
    bytes = File.read!(db)
    gone = Path.join(dir, "no-migrations")

    assert {:error, line} = Normalize.run(db, migrations: [gone])
    assert line =~ "the migrations cannot be read"
    assert line =~ "nothing was changed"
    assert File.read!(db) == bytes
  end

  test ":tmp_dir: the new database to compare with is made there, and nothing stays",
       %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    old(db, :all)
    tmp = Path.join(dir, "tmp")
    File.mkdir_p!(tmp)

    assert {:ok, %{changed: true}} = Normalize.run(db, tmp_dir: tmp)
    assert File.ls!(tmp) == []

    # a folder that is not there: the comparison cannot make its database there
    new = Path.join(dir, "new.db")
    new_db(new)
    gone = Path.join(dir, "no-tmp")
    assert {:error, line} = Normalize.run(new, tmp_dir: gone)
    assert line =~ gone
    assert line =~ "nothing was changed"
    refute File.exists?(gone)
  end

  test "without :tmp_dir the new database to compare with is made in the system's, and goes",
       %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    new_db(db)
    tmp = Path.join(dir, "system-tmp")
    File.mkdir_p!(tmp)
    previous = System.get_env("TMPDIR")
    System.put_env("TMPDIR", tmp)

    try do
      assert System.tmp_dir!() == tmp
      assert {:ok, %{changed: false}} = Normalize.run(db)
      assert File.ls!(tmp) == []
    after
      if previous, do: System.put_env("TMPDIR", previous), else: System.delete_env("TMPDIR")
    end
  end

  test "names read from the copy go into SQL quoted: a trigger with a quote in its name",
       %{tmp_dir: dir} do
    db = Path.join(dir, "copy.db")
    old(db, :all)

    with_db(db, fn _ ->
      Hub.Repo.query!(~s[CREATE TRIGGER "say ""no""" AFTER INSERT ON jobs BEGIN SELECT 1; END])
    end)

    assert {:ok, %{changed: true}} = Normalize.run(db)
  end

  test "versions/1 reads the folders as the migrator does, and takes several",
       %{tmp_dir: dir} do
    tree = Ecto.Migrator.migrations_path(Hub.Repo)
    assert Normalize.versions([tree]) == versions_in(tree)

    extra = Path.join(dir, "extra")
    File.mkdir_p!(extra)
    File.write!(Path.join(extra, "29991231000000_later.exs"), "")
    File.write!(Path.join(extra, "README.md"), "")

    assert Normalize.versions([tree, extra]) == versions_in(tree) ++ [29_991_231_000_000]
  end

  test "its list of chief's versions and tables is the fixture's", %{tmp_dir: dir} do
    tree = versions_in(Ecto.Migrator.migrations_path(Hub.Repo))

    assert Enum.sort(tree ++ Normalize.retired()) ==
             versions_in(@before_extraction) ++ @after_extraction

    with_db(Path.join(dir, "old.db"), fn pid ->
      Ecto.Migrator.run(Hub.Repo, @before_extraction, :up,
        all: true,
        dynamic_repo: pid,
        log: false
      )

      chief = tables() -- (@hub_tables ++ ~w(oban_jobs schema_migrations))
      assert Enum.sort(chief) == Enum.sort(Normalize.chief_tables())
    end)
  end

  # -- databases -------------------------------------------------------------------------------

  # An old install's database up to `to`: the hub's rows (one call to a chief agent among them),
  # a row in each of chief's tables, Oban jobs of the hub's queue and of chief's two. Returns
  # the hub's rows (and the hub's Oban job) by table, with their columns.
  defp old(db, to) do
    with_db(db, fn pid ->
      opts = if to == :all, do: [all: true], else: [to: to]

      Ecto.Migrator.run(
        Hub.Repo,
        @before_extraction,
        :up,
        opts ++ [dynamic_repo: pid, log: false]
      )

      at = "2026-12-10T10:00:00.000000Z"

      for {name, kind} <- [{"kept-a", "session"}, {"kept-b", "codex_thread"}],
          do: insert("hub_endpoints", %{"name" => name, "kind" => kind}, 1)

      for {to, kind, i} <- [
            {"kept-b", "session", 1},
            {"kept-a", "session", 2},
            {"old-agent", "agent", 3}
          ] do
        insert(
          "hub_calls",
          %{
            "from_name" => "kept-a",
            "from_kind" => "session",
            "to_name" => to,
            "to_kind" => kind,
            "body" => "body #{i}",
            "deadline_at" => at
          },
          i
        )
      end

      insert("hub_events", %{"call_id" => 1, "kind" => "delivered"}, 1)

      Hub.Repo.query!("INSERT INTO hub_wake_marks (number, ids, at) VALUES ('n-1', '[]', 1)")

      for table <- by_parents(Normalize.chief_tables()),
          i <- 1..2,
          do: insert(table, %{}, i)

      for {queue, worker, i} <- [
            {"hub", "Hub.Adapter.CodexThread.Turn", 1},
            {"turns", "Chief.Workers.TurnWorker", 2},
            {"delivery", "Chief.Workers.DeliveryWorker", 3}
          ],
          do:
            insert(
              "oban_jobs",
              %{"queue" => queue, "worker" => worker, "args" => "{}", "state" => "available"},
              i
            )

      hub_rows()
    end)
  end

  defp new_db(db) do
    with_db(db, fn pid ->
      Ecto.Migrator.run(Hub.Repo, :up, all: true, dynamic_repo: pid, log: false)
      shape()
    end)
  end

  # what a database is made of: tables with their columns, every index and trigger
  defp shape do
    for [type, name, sql] <-
          q(
            "SELECT type, name, sql FROM sqlite_master WHERE name != 'sqlite_sequence' ORDER BY name"
          ),
        into: %{} do
      {{type, name}, if(type == "table", do: columns(name), else: sql)}
    end
  end

  defp hub_rows do
    for t <- tables(), t in @hub_tables or t == "oban_jobs", into: %{} do
      cols = Enum.map(columns(t), & &1["name"])
      {t, {cols, rows(t, cols)}}
    end
    |> Map.update("oban_jobs", nil, fn {cols, rows} ->
      {cols, Enum.filter(rows, &("hub" in &1))}
    end)
  end

  defp rows(t, cols) do
    rows = q(~s[SELECT #{Enum.map_join(cols, ", ", &~s("#{&1}"))} FROM "#{t}"]) |> Enum.sort()
    if t == "oban_jobs", do: Enum.filter(rows, &("hub" in &1)), else: rows
  end

  defp versions_in(path) do
    versions =
      for file <- File.ls!(path),
          [_, v] <- [Regex.run(~r/\A(\d{14})_.*\.exs\z/, file)],
          do: String.to_integer(v)

    Enum.sort(versions)
  end

  # A row of `table`: the given values, and for each NOT NULL column without a default that is
  # not given, a value of its own; a column that refers to another table takes its first row
  # (as upgrade_path_test fills one).
  defp insert(table, given, i) do
    parents = Map.new(foreign_keys(table))

    row =
      for col <- columns(table),
          name = col["name"],
          not (col["pk"] == 1 and col["type"] == "INTEGER"),
          value = value(col, given, parents, table, i),
          value != :skip,
          do: {name, value}

    {names, values} = Enum.unzip(row)
    marks = Enum.map_join(values, ", ", fn _ -> "?" end)
    cols = Enum.map_join(names, ", ", &~s("#{&1}"))
    Hub.Repo.query!(~s[INSERT INTO "#{table}" (#{cols}) VALUES (#{marks})], values)
  end

  defp value(%{"name" => name} = col, given, parents, table, i) do
    cond do
      Map.has_key?(given, name) -> given[name]
      Map.has_key?(parents, name) and col["notnull"] == 1 -> 1
      col["notnull"] == 1 and is_nil(col["dflt_value"]) -> synthetic(col, table, i)
      true -> :skip
    end
  end

  defp synthetic(%{"name" => name, "type" => type}, table, i) do
    type = String.upcase(type || "")

    cond do
      String.ends_with?(name, "_at") -> "2026-12-10T10:00:0#{i}.000000Z"
      type =~ "INT" -> i
      type =~ "BOOL" -> 0
      type =~ ~r/REAL|NUMERIC|DECIMAL|FLOAT/ -> i * 1.5
      type =~ ~r/BLOB|BINARY/ -> <<i::32>>
      true -> "#{table}-#{name}-#{i}"
    end
  end

  # the tables in an order where each comes after those it refers to (not counting itself)
  defp by_parents(tables), do: by_parents(tables, [])
  defp by_parents([], done), do: Enum.reverse(done)

  defp by_parents(left, done) do
    {ready, rest} =
      Enum.split_with(left, fn t ->
        Enum.all?(foreign_keys(t), fn {_, parent} -> parent == t or parent not in left end)
      end)

    by_parents(rest, Enum.reverse(ready) ++ done)
  end

  defp q(sql), do: Hub.Repo.query!(sql).rows

  defp tables,
    do:
      q("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
      |> List.flatten()

  defp columns(table) do
    %{columns: names, rows: rows} = Hub.Repo.query!(~s[PRAGMA table_info("#{table}")])
    Enum.map(rows, &(names |> Enum.zip(&1) |> Map.new() |> Map.delete("cid")))
  end

  defp foreign_keys(table) do
    %{columns: names, rows: rows} = Hub.Repo.query!(~s[PRAGMA foreign_key_list("#{table}")])
    for row <- rows, m = Map.new(Enum.zip(names, row)), do: {m["from"], m["table"]}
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
      result = fun.(pid)
      # the file holds everything once this closes: its bytes are the database
      Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
      result
    after
      Hub.Repo.put_dynamic_repo(previous)
      Supervisor.stop(pid)
    end
  end
end
