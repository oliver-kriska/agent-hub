defmodule Hub.ReleaseMigrateTest do
  # Hub.Release.migrate_at_start/2 against databases of its own (not the sandboxed test one).
  # Each migration run compiles the migration files again: in one VM that would warn about
  # redefined modules (a hub start runs them once). The compiler option is global: not async.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup do
    # with_info_log raises the level; a test killed meanwhile gets it back here too
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)
    on_exit(fn -> Code.compiler_options(ignore_module_conflict: previous) end)
  end

  @build "agent-hub 0.1.0-pre.9 (commit 9999999aaaa)"

  defp migrate(db, build \\ @build),
    do: Hub.Release.migrate_at_start(Hub.Repo, database: db, build: build)

  # A database migrated up to (not including) the newest migration, as an older version left it.
  defp one_behind(db) do
    with_db(db, fn pid ->
      [newest, previous | _] =
        Ecto.Migrator.migrations(Hub.Repo) |> Enum.map(&elem(&1, 1)) |> Enum.sort(:desc)

      Ecto.Migrator.run(Hub.Repo, :up, to: previous, dynamic_repo: pid, log: false)
      newest
    end)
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

  defp versions(db),
    do:
      with_db(db, fn _ ->
        Hub.Repo.query!("SELECT version FROM schema_migrations").rows |> List.flatten()
      end)

  # Info lines are what a hub's terminal shows; the test config logs only warnings (the
  # module is not async, and :capture_log keeps the lines off the console).
  defp with_info_log(fun) do
    previous = Logger.level()
    Logger.configure(level: :info)

    try do
      ExUnit.CaptureLog.with_log(fun)
    after
      Logger.configure(level: previous)
    end
  end

  # This VM's hub is up (the app started it): the line's socket, taken whole from the line,
  # takes a connection.
  # A release at a path that is no version-free one: its own bin/hubd (sh-quoted when needed).
  test "the hub's up line names the socket that answers, the build and how to stop it" do
    assert {:ok, ending} =
             with_info_log(fn -> Hub.Release.say_stopping(3 * 3_600_000 + 300_000) end)

    assert ending =~ "hubd: the hub was asked to stop, after 3 h 5 min up"

    assert {:ok, log} = with_info_log(fn -> Hub.Release.say_up("/no/such/agent-hub-9") end)
    build = Regex.escape(Hub.Build.current())
    stop = Regex.escape("; stop it with `/no/such/agent-hub-9/bin/hubd stop`")

    assert [_, socket] = Regex.run(~r/hubd: the hub is up on (.+) \(#{build}\)#{stop}\n/, log)

    assert socket == Hub.Socket.socket_path()
    assert {:ok, conn} = :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], 1_000)
    :gen_tcp.close(conn)
  end

  defp baks(dir),
    do: dir |> Path.join("*.bak") |> Path.wildcard() |> Enum.map(&Path.basename/1) |> Enum.sort()

  test "a new database is migrated with no copy; the build is recorded; nothing pending does nothing",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert {:ok, log} = with_info_log(fn -> migrate(db) end)
    # one line naming the new ledger, not every migration's
    assert log =~ "hubd: created the database at #{db}"
    refute log =~ "== Running"
    refute log =~ "copied the database"
    assert baks(dir) == []
    assert File.read!(db <> ".build") == @build <> "\n"
    assert File.stat!(db).mode |> Bitwise.band(0o777) == 0o600

    # nothing pending: nothing said
    assert {:ok, log} = with_info_log(fn -> migrate(db) end)
    refute log =~ ~r/hubd: (created|copied)|== Running/
    assert baks(dir) == []

    # A linked build stamp isn't this database's record, even with the same contents.
    stamp = db <> ".build"
    File.rename!(stamp, stamp <> ".saved")
    File.ln_s!(stamp <> ".saved", stamp)
    assert :ok = migrate(db)
    assert File.lstat!(stamp).type == :regular
    assert File.read!(stamp <> ".saved") == @build <> "\n"
  end

  test "pending migrations: one copy named by the build that last ran it, then migrated",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    newest = one_behind(db)
    File.write!(db <> ".build", "agent-hub 0.1.0-pre.8 (commit e6a6777cdab2)\n")

    assert {:ok, log} = with_info_log(fn -> migrate(db) end)
    assert baks(dir) == ["hub.db.0.1.0-pre.8-e6a6777.bak"]
    copy = Path.join(dir, "hub.db.0.1.0-pre.8-e6a6777.bak")
    # the copy is named, and the migration's own lines stay
    assert log =~ "hubd: copied the database to #{copy} before migrating"
    assert log =~ ~r/copied the database to .* before migrating.*== Running #{newest}/s
    refute log =~ "created the database"
    assert File.stat!(copy).mode |> Bitwise.band(0o777) == 0o600
    # the copy is the database before: without the newest migration
    refute newest in versions(copy)
    assert newest in versions(db)
    assert File.read!(db <> ".build") == @build <> "\n"
  end

  test "without a recorded build the copy is named by the schema; only the newest two stay, and the removed ones are named",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    one_behind(db)
    previous = versions(db) |> Enum.max()

    for {name, age} <- [{"schema-1", 400}, {"schema-2", 300}, {"schema-3", 200}] do
      path = Path.join(dir, "hub.db.#{name}.bak")
      File.write!(path, "old")
      File.touch!(path, System.os_time(:second) - age)
    end

    {_, log} = with_info_log(fn -> assert migrate(db) == :ok end)

    assert baks(dir) == Enum.sort(["hub.db.schema-#{previous}.bak", "hub.db.schema-3.bak"])

    assert log =~
             "hubd: removed 2 older database copies (2 are kept): " <>
               "hub.db.schema-2.bak, hub.db.schema-1.bak"
  end

  test "a migration that fails removes no copy: the older ones may be the way back",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok

    for {name, age} <- [{"schema-1", 400}, {"schema-2", 300}] do
      path = Path.join(dir, "hub.db.#{name}.bak")
      File.write!(path, "old")
      File.touch!(path, System.os_time(:second) - age)
    end

    paths =
      migrations_with(dir, [{29_990_101_000_000, ~s|execute("SELECT * FROM no_such_table")|}])

    {result, log} =
      with_info_log(fn ->
        Hub.Release.migrate_at_start(Hub.Repo, database: db, migrations: paths)
      end)

    assert {:error, _line} = result
    refute log =~ "removed"

    assert baks(dir) ==
             Enum.sort([
               "hub.db.0.1.0-pre.9-9999999.bak",
               "hub.db.schema-1.bak",
               "hub.db.schema-2.bak"
             ])
  end

  test "a copy already made by an attempt that did not end is kept, not overwritten",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    one_behind(db)
    File.write!(db <> ".build", "agent-hub 0.1.0-pre.8 (commit e6a6777cdab2)\n")
    copy = Path.join(dir, "hub.db.0.1.0-pre.8-e6a6777.bak")
    File.write!(copy, "the clean one")

    assert migrate(db) == :ok
    assert File.read!(copy) == "the clean one"
  end

  # The app's migrations plus EXTRA ({version, body of change/0}) in a directory of their own.
  defp migrations_with(dir, extra) do
    path = Path.join(dir, "migrations")
    File.mkdir_p!(path)

    for file <- File.ls!(Ecto.Migrator.migrations_path(Hub.Repo)),
        do:
          File.cp!(
            Path.join(Ecto.Migrator.migrations_path(Hub.Repo), file),
            Path.join(path, file)
          )

    for {version, body} <- extra do
      File.write!(Path.join(path, "#{version}_probe_#{version}.exs"), """
      defmodule Hub.Repo.Migrations.Probe#{version} do
        use Ecto.Migration
        def change, do: #{body}
      end
      """)
    end

    [path]
  end

  test "a migration that fails: one line naming it; nothing changed; where the copy is",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    before = versions(db)

    paths =
      migrations_with(dir, [{29_990_101_000_000, ~s|execute("SELECT * FROM no_such_table")|}])

    assert {:error, line} =
             Hub.Release.migrate_at_start(Hub.Repo,
               database: db,
               build: "agent-hub 0.1.0-pre.10 (commit abcdef1)",
               migrations: paths
             )

    refute line =~ "\n"
    copy = Path.join(dir, "hub.db.0.1.0-pre.9-9999999.bak")

    assert line =~
             "migration 29990101000000 (probe_29990101000000) of agent-hub 0.1.0-pre.10 (commit abcdef1) failed: "

    assert line =~ "no such table: no_such_table"

    assert line =~
             "; nothing in the database was changed; the version before can be started again; a copy from before is #{copy}."

    assert versions(db) == before
    assert File.exists?(copy)
    assert File.read!(db <> ".build") == @build <> "\n"
  end

  test "a migration that fails after one that ran: both said, and how to go back",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok

    paths =
      migrations_with(dir, [
        {29_990_101_000_000, "create(table(:probe_ok))"},
        {29_990_102_000_000, ~s|execute("SELECT * FROM no_such_table")|}
      ])

    assert {:error, line} =
             Hub.Release.migrate_at_start(Hub.Repo, database: db, migrations: paths)

    assert line =~ "migration 29990102000000 (probe_29990102000000) of "
    refute line =~ "\n"
    assert line =~ "; migration(s) 29990101000000 were applied; "

    assert line =~
             "to start the version before again, first put back the copy from before, " <>
               Path.join(dir, "hub.db.0.1.0-pre.9-9999999.bak") <>
               ", as #{db} (and remove its -wal and -shm)."

    assert File.read!(db <> ".build") == @build <> "\n"
    assert 29_990_101_000_000 in versions(db)
    refute 29_990_102_000_000 in versions(db)
  end

  test "a new database whose migration fails: no copy, nothing recorded, start over",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")

    paths =
      migrations_with(dir, [{29_990_101_000_000, ~s|execute("SELECT * FROM no_such_table")|}])

    assert {{:error, line}, log} =
             with_info_log(fn ->
               Hub.Release.migrate_at_start(Hub.Repo, database: db, migrations: paths)
             end)

    refute log =~ "created the database"
    refute line =~ "\n"
    assert line =~ "migration 29990101000000 (probe_29990101000000) of "

    assert line =~
             "; no migration had run on it before: remove #{db} (with its -wal and -shm) to start over."

    assert baks(dir) == []
    refute File.exists?(db <> ".build")
  end

  # A failure's line says nothing else was changed: true only while each migration runs in
  # its own transaction (ecto_sqlite3 runs DDL in one; @disable_ddl_transaction opts out).
  test "every migration runs in a transaction" do
    path = Ecto.Migrator.migrations_path(Hub.Repo)

    for file <- File.ls!(path),
        do: refute(File.read!(Path.join(path, file)) =~ "disable_ddl_transaction", file)
  end

  test "a copy kept from an earlier attempt is not pruned, however old", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    one_behind(db)
    File.write!(db <> ".build", "agent-hub 0.1.0-pre.8 (commit e6a6777cdab2)\n")
    kept = Path.join(dir, "hub.db.0.1.0-pre.8-e6a6777.bak")
    File.write!(kept, "the clean one")
    File.touch!(kept, System.os_time(:second) - 9_000)

    for n <- 1..3 do
      path = Path.join(dir, "hub.db.schema-#{n}.bak")
      File.write!(path, "newer")
      File.touch!(path, System.os_time(:second) - n * 100)
    end

    assert migrate(db) == :ok
    assert File.read!(kept) == "the clean one"
    assert baks(dir) == ["hub.db.0.1.0-pre.8-e6a6777.bak", "hub.db.schema-1.bak"]
  end

  test "only copies this code names are pruned; a person's own .bak is left", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    one_behind(db)
    File.write!(db <> ".build", "agent-hub 0.1.0-pre.8 (commit e6a6777cdab2)\n")

    for {name, age} <- [
          {"mine", 900},
          {"before-the-move", 800},
          {"0.1.0-pre.5-aaaaaaa", 400},
          {"0.1.0-pre.6-bbbbbbb", 300},
          {"schema-20260101000000", 200}
        ] do
      path = Path.join(dir, "hub.db.#{name}.bak")
      File.write!(path, "old")
      File.touch!(path, System.os_time(:second) - age)
    end

    # near misses, another database's copy and the crash dump: never touched, however old
    others = [
      "hub.db.schema-1.bak.old",
      "hub.db.0.1.0-pre.4-ccccccc.bak~",
      "other.db.schema-1.bak",
      "erl_crash.dump"
    ]

    for name <- others do
      File.write!(Path.join(dir, name), "x")
      File.touch!(Path.join(dir, name), System.os_time(:second) - 9_000)
    end

    # a link with a copy's name is someone else's too
    File.ln_s!("hub.db.mine.bak", Path.join(dir, "hub.db.0.1.0-pre.2-eeeeeee.bak"))

    # a folder with a copy's name is someone else's: left, and the start goes on
    File.mkdir!(Path.join(dir, "hub.db.0.1.0-pre.3-ddddddd.bak"))

    File.touch!(
      Path.join(dir, "hub.db.0.1.0-pre.3-ddddddd.bak"),
      System.os_time(:second) - 9_000
    )

    assert migrate(db) == :ok

    assert baks(dir) --
             [
               "other.db.schema-1.bak",
               "hub.db.0.1.0-pre.3-ddddddd.bak",
               "hub.db.0.1.0-pre.2-eeeeeee.bak"
             ] == [
             "hub.db.0.1.0-pre.8-e6a6777.bak",
             "hub.db.before-the-move.bak",
             "hub.db.mine.bak",
             "hub.db.schema-20260101000000.bak"
           ]

    for name <- others, do: assert(File.exists?(Path.join(dir, name)), name)
  end

  test "a build record not in the hub's own form names the copy by the schema", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    one_behind(db)
    previous = versions(db) |> Enum.max()
    File.write!(db <> ".build", "something else\n")
    assert migrate(db) == :ok
    assert baks(dir) == ["hub.db.schema-#{previous}.bak"]

    # a version that is not a file-name part (here a path) is not used either
    File.rm!(Path.join(dir, "hub.db.schema-#{previous}.bak"))
    one_behind(Path.join(dir, "second.db"))
    db = Path.join(dir, "second.db")
    File.write!(db <> ".build", "agent-hub ../../x (commit abcdef1)\n")
    assert migrate(db) == :ok
    assert baks(dir) == ["second.db.schema-#{previous}.bak"]
  end

  test "a migration this build does not have: one line, nothing changed", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok

    with_db(db, fn _ ->
      Hub.Repo.query!("INSERT INTO schema_migrations (version) VALUES (29991231000000)")
    end)

    before = versions(db)

    assert {:error, line} = migrate(db, "agent-hub 0.1.0-pre.1 (commit 1111111)")
    refute line =~ "\n"

    assert line =~
             "has migration(s) 29991231000000 that this build (agent-hub 0.1.0-pre.1 (commit 1111111)) does not have"

    assert versions(db) == before
    assert baks(dir) == []
    assert File.read!(db <> ".build") == @build <> "\n"
  end
end
