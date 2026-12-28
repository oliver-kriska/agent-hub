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

  # What the hub itself writes: a line from one session to another.
  defp say(db, body) do
    with_db(db, fn _ ->
      # known already after the first line
      for name <- ["one", "two"], do: Hub.register_session(name)
      {:ok, [_]} = Hub.say(%{from: %{name: "one", kind: "session"}, body: body}, ["two"])
    end)
  end

  defp said(db),
    do:
      with_db(db, fn _ ->
        Hub.Repo.query!("SELECT body FROM hub_calls ORDER BY id").rows |> List.flatten()
      end)

  @next "agent-hub 0.1.0-pre.10 (commit abcdef1)"
  @copy "hub.db.0.1.0-pre.9-9999999.bak"
  @good "create(table(:probe_ok))"
  @bad ~s|execute("SELECT * FROM no_such_table")|

  defp upgrade(db, extra) do
    with_info_log(fn ->
      Hub.Release.migrate_at_start(Hub.Repo,
        database: db,
        build: @next,
        migrations: migrations_with(Path.dirname(db), extra)
      )
    end)
  end

  test "an upgrade that changed nothing, then the version before again: the next one copies afresh",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    copy = Path.join(dir, @copy)
    assert migrate(db) == :ok
    say(db, "before the first upgrade")

    assert {{:error, _}, log} = upgrade(db, [{29_990_101_000_000, @bad}])
    assert log =~ "hubd: copied the database to #{copy} before migrating\n"
    File.touch!(copy, System.os_time(:second) - 9 * 86_400)
    made = File.stat!(copy, time: :local).mtime |> NaiveDateTime.from_erl!()

    # the version before runs on, as the line said it can
    assert migrate(db) == :ok
    say(db, "a week later")

    assert {:ok, log} = upgrade(db, [{29_990_101_000_000, @good}])

    # the older one keeps its place among the two, under a name with its time
    moved = "hub.db.0.1.0-pre.9-9999999." <> Calendar.strftime(made, "%Y%m%d-%H%M%S") <> ".bak"

    assert log =~
             "hubd: copied the database to #{copy} before migrating (the one of " <>
               Calendar.strftime(made, "%Y-%m-%d %H:%M") <> " is now #{moved})"

    assert baks(dir) == [moved, @copy]
    assert said(Path.join(dir, moved)) == ["before the first upgrade"]
    assert said(copy) == ["before the first upgrade", "a week later"]
    refute 29_990_101_000_000 in versions(copy)
  end

  test "gone back by copying the .bak: the next upgrade copies afresh", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    copy = Path.join(dir, @copy)
    assert migrate(db) == :ok
    say(db, "before the first upgrade")
    assert {:ok, _} = upgrade(db, [{29_990_101_000_000, @good}])

    assert {:error, line} = migrate(db)

    # its own copy by name: others beside it may be older
    at = File.stat!(copy, time: :local).mtime |> NaiveDateTime.from_erl!()
    at = Calendar.strftime(at, "%Y-%m-%d %H:%M")

    assert line =~
             "or put back the copy from before the upgrade, #{copy}, made #{at} (nothing later is " <>
               "in it), as #{db} (and remove its -wal and -shm). "

    put_back(copy, db)
    assert migrate(db) == :ok
    say(db, "after going back")

    assert {:ok, log} = upgrade(db, [{29_990_101_000_000, @good}])
    assert log =~ "copied the database to #{copy} before migrating (the one of "
    assert said(copy) == ["before the first upgrade", "after going back"]
  end

  # Every message in any copy beside the database, whatever the copy's name. Read-only: opened
  # as the repo opens it, a copy would get a new time, and the older ones go by their times.
  defp in_copies(dir) do
    Enum.flat_map(baks(dir), fn name ->
      path = Path.join(dir, name)
      time = File.stat!(path).mtime
      {:ok, conn} = Exqlite.Sqlite3.open(path, mode: :readonly)
      {:ok, bodies} = Exqlite.Sqlite3.prepare(conn, "SELECT body FROM hub_calls ORDER BY id")
      {:ok, rows} = Exqlite.Sqlite3.fetch_all(conn, bodies)
      :ok = Exqlite.Sqlite3.release(conn, bodies)
      :ok = Exqlite.Sqlite3.close(conn)
      assert File.stat!(path).mtime == time
      List.flatten(rows)
    end)
  end

  defp put_back(copy, db) do
    for path <- [db, db <> "-wal", db <> "-shm"], do: File.rm(path)
    File.cp!(copy, db)
  end

  test "the wrong, older copy put back after a stop half way: the clean copy is not lost",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    first = {29_990_101_000_000, @good}
    assert migrate(db) == :ok
    say(db, "in the first version")
    assert {:ok, _} = upgrade(db, [first])
    File.touch!(Path.join(dir, @copy), System.os_time(:second) - 21 * 86_400)
    say(db, "weeks in the second")

    third = "agent-hub 0.1.0-pre.11 (commit 1234567aaaa)"
    good = {29_990_102_000_000, "create(table(:probe_too))"}

    paths = migrations_with(dir, [first, good, {29_990_103_000_000, @bad}])
    opts = [database: db, build: third, migrations: paths]
    assert {:error, line} = Hub.Release.migrate_at_start(Hub.Repo, opts)
    clean = Path.join(dir, "hub.db.0.1.0-pre.10-abcdef1.bak")
    assert line =~ clean

    put_back(Path.join(dir, @copy), db)
    assert {:error, _} = Hub.Release.migrate_at_start(Hub.Repo, opts)
    assert "weeks in the second" in in_copies(dir)

    # nor by the upgrade that then works
    File.write!(hd(paths) <> "/29990103000000_probe_29990103000000.exs", """
    defmodule Hub.Repo.Migrations.Probe29990103000000 do
      use Ecto.Migration
      def change, do: create(table(:probe_three))
    end
    """)

    assert :ok = Hub.Release.migrate_at_start(Hub.Repo, opts)
    assert said(db) == ["in the first version"]
    assert "weeks in the second" in in_copies(dir)
  end

  test "a new ledger begun beside the only copy of the old one: that copy is not lost",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    say(db, "the old ledger")

    assert {{:error, _}, _} =
             upgrade(db, [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}])

    for path <- [db, db <> "-wal", db <> "-shm"], do: File.rm(path)
    assert migrate(db) == :ok
    say(db, "the new ledger")

    assert {:ok, _} =
             upgrade(db, [
               {29_990_101_000_000, @good},
               {29_990_102_000_000, "create(table(:probe_too))"}
             ])

    assert Enum.sort(in_copies(dir)) == ["the new ledger", "the old ledger"]
    assert said(Path.join(dir, @copy)) == ["the new ledger"]
  end

  test "an upgrade that stopped half way: its copy is the clean one, kept and said to be kept",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    copy = Path.join(dir, @copy)
    assert migrate(db) == :ok
    say(db, "before")

    assert {{:error, _}, _} =
             upgrade(db, [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}])

    # tried again as it is: the version before still needs the copy put back
    assert {{:error, line}, _} =
             upgrade(db, [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}])

    assert line =~ "migration 29990102000000 (probe_29990102000000) of "

    assert line =~
             "; migration(s) 29990101000000 were applied; to start the version before again, "

    File.touch!(copy, System.os_time(:second) - 9_000)
    made = File.stat!(copy, time: :local).mtime |> NaiveDateTime.from_erl!()

    # newer copies do not push it out either
    for n <- 1..3 do
      path = Path.join(dir, "hub.db.schema-#{n}.bak")
      File.write!(path, "newer")
      File.touch!(path, System.os_time(:second) - n * 100)
    end

    assert {:ok, log} =
             upgrade(db, [
               {29_990_101_000_000, @good},
               {29_990_102_000_000, "create(table(:probe_too))"}
             ])

    assert log =~
             "hubd: kept the copy of #{Calendar.strftime(made, "%Y-%m-%d %H:%M")}, #{copy}, " <>
               "and made no new one: an upgrade after it stopped half way"

    refute log =~ "copied the database"
    assert baks(dir) == [@copy, "hub.db.schema-1.bak"]
    assert said(copy) == ["before"]
    refute 29_990_101_000_000 in versions(copy)
    assert 29_990_102_000_000 in versions(db)
  end

  test "a file of the copy's name that is no copy is moved aside, not lost", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    copy = Path.join(dir, @copy)
    assert migrate(db) == :ok
    say(db, "before")
    File.write!(copy, "a person's own file")

    assert {:ok, log} = upgrade(db, [{29_990_101_000_000, @good}])
    assert [aside] = Path.wildcard(copy <> ".unreadable-*")

    assert log =~
             "hubd: #{copy} cannot be read as a copy (file is not a database): moved to #{aside}"

    assert File.read!(aside) == "a person's own file"
    assert log =~ "copied the database to #{copy} before migrating"
    assert said(copy) == ["before"]
  end

  # A page of the database that cannot be read stops `VACUUM INTO` in the middle, as a full disk
  # does (tried by hand on a small volume): SQLite's error, a copy begun.
  test "a copy that cannot be made: one line with what to do, the data as it was", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    say(db, "before")
    assert {{:error, _}, _} = upgrade(db, [{29_990_101_000_000, @bad}])
    say(db, "later")

    {offset, page} =
      with_db(db, fn _ ->
        Hub.Repo.query!("CREATE TABLE ballast (b)")
        Hub.Repo.query!("INSERT INTO ballast VALUES (randomblob(100))")

        [[root]] =
          Hub.Repo.query!("SELECT rootpage FROM sqlite_master WHERE name = 'ballast'").rows

        [[size]] = Hub.Repo.query!("PRAGMA page_size").rows
        # in the file itself, not in a -wal left for the next connection
        Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
        {(root - 1) * size, size}
      end)

    whole = overwrite(db, offset, String.duplicate(<<255>>, page))

    assert {{:error, line}, log} = upgrade(db, [{29_990_101_000_000, @good}])
    refute line =~ "\n"
    refute log =~ "copied the database"

    assert line =~
             "the database #{db} was not migrated for #{@next}, as no copy of it could be made " <>
               "ready first: database disk image is malformed; nothing in it was changed. If the disk " <>
               "is full, free some space (the copy an upgrade makes needs up to "

    assert line =~
             ~r/ [1-9]\d* MB beside the database\); then start the hub again\. A version that could start on it before still can\.\z/

    # the older copy is still there, nothing half made is, and the build before starts on it
    assert said(Path.join(dir, @copy)) == ["before"]
    assert dir |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".")) == []
    assert File.read!(db <> ".build") == @build <> "\n"
    refute 29_990_101_000_000 in versions(db)
    overwrite(db, offset, whole)
    assert migrate(db) == :ok
    assert said(db) == ["before", "later"]

    assert {:ok, _} = upgrade(db, [{29_990_101_000_000, @good}])
    assert said(Path.join(dir, @copy)) == ["before", "later"]
  end

  test "a file error at the copy is a line too, with the reason", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    # a copy's name longer than a file name can be
    long = "0.1.0-" <> String.duplicate("a", 250)
    assert migrate(db, "agent-hub #{long} (commit 9999999aaaa)") == :ok

    assert {{:error, line}, _} = upgrade(db, [{29_990_101_000_000, @good}])

    assert line =~
             "as no copy of it could be made ready first: file name too long; nothing in it was"

    assert dir |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".")) == []
    refute 29_990_101_000_000 in versions(db)
  end

  test "something there that cannot be read is moved aside, and the upgrade goes on",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    copy = Path.join(dir, @copy)
    assert migrate(db) == :ok
    say(db, "before")
    # what SQLite cannot open at all, for root too
    File.mkdir!(copy)

    assert {:ok, log} = upgrade(db, [{29_990_101_000_000, @good}])
    assert [aside] = Path.wildcard(copy <> ".unreadable-*")
    assert File.dir?(aside)
    assert log =~ "hubd: #{copy} cannot be read as a copy ("
    assert log =~ "): moved to #{aside}"
    assert said(copy) == ["before"]
  end

  test "the clean copy of a stopped upgrade is damaged: one line that says to move it, not migrated",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    copy = Path.join(dir, @copy)
    assert migrate(db) == :ok
    say(db, "before")
    steps = [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}]
    assert {{:error, _}, _} = upgrade(db, steps)
    File.write!(copy, "damaged")

    fixed = [{29_990_101_000_000, @good}, {29_990_102_000_000, "create(table(:probe_too))"}]
    assert {{:error, line}, _} = upgrade(db, fixed)
    refute line =~ "\n"

    assert line =~
             "was not migrated for #{@next}: #{copy}, the copy from before an upgrade that did " <>
               "not finish, cannot be read ("

    assert line =~
             "); nothing in the database was changed. Move that file somewhere else and keep it, " <>
               "then start the hub again."

    assert File.read!(copy) == "damaged"
    refute 29_990_102_000_000 in versions(db)

    # as the line says
    File.rename!(copy, Path.join(dir, "damaged"))
    assert {:ok, _} = upgrade(db, fixed)
    assert said(db) == ["before"]
  end

  test "the copy is made with info lines off too", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    say(db, "before")
    assert Logger.level() == :warning

    paths = migrations_with(dir, [{29_990_101_000_000, @good}])
    opts = [database: db, build: @next, migrations: paths]
    assert Hub.Release.migrate_at_start(Hub.Repo, opts) == :ok
    assert said(Path.join(dir, @copy)) == ["before"]
  end

  test "an upgrade tried again on an unchanged database keeps one copy, not one for each try",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    copy = Path.join(dir, @copy)
    assert migrate(db) == :ok
    say(db, "before")
    assert {{:error, _}, _} = upgrade(db, [{29_990_101_000_000, @bad}])
    assert {{:error, _}, log} = upgrade(db, [{29_990_101_000_000, @bad}])
    assert log =~ ", #{copy}, is still the same as the database: no new one is kept"
    assert baks(dir) == [@copy]
    assert said(copy) == ["before"]
  end

  test "a stop half way with no build record: the clean copy is known, said and kept",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    say(db, "before")
    clean = "hub.db.schema-#{db |> versions() |> Enum.max()}.bak"
    File.rm!(db <> ".build")
    last = {29_990_103_000_000, "create(table(:probe_three))"}
    too = {29_990_102_000_000, "create(table(:probe_too))"}

    assert {{:error, _}, _} =
             upgrade(db, [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}])

    assert File.read!(db <> ".upgrading") == clean <> "\n"

    # nothing more applied: the version before still needs the copy
    assert {{:error, line}, _} =
             upgrade(db, [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}])

    assert line =~ "first put back the copy from before, #{Path.join(dir, clean)}, as #{db}"

    assert {{:error, _}, _} =
             upgrade(db, [{29_990_101_000_000, @good}, too, {29_990_103_000_000, @bad}])

    assert {:ok, _} = upgrade(db, [{29_990_101_000_000, @good}, too, last])
    assert baks(dir) == [clean]
    assert said(Path.join(dir, clean)) == ["before"]
    refute 29_990_101_000_000 in versions(Path.join(dir, clean))
    refute File.exists?(db <> ".upgrading")
  end

  test "the clean copy cannot be named: nothing is migrated; the name left there: one line",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    marker = db <> ".upgrading"
    assert migrate(db) == :ok
    File.mkdir!(marker)

    assert {{:error, line}, _} = upgrade(db, [{29_990_101_000_000, @good}])
    assert line =~ "as no copy of it could be made ready first: "
    refute 29_990_101_000_000 in versions(db)

    assert {:error, line} = migrate(db)
    assert line =~ "#{marker} could not be removed ("

    assert line =~
             "The database itself is ready for #{@build}. Remove it, then start the hub again."

    File.rmdir!(marker)
    assert migrate(db) == :ok
  end

  # The new copy is changed as soon as SQLite has written it, as when another start migrates
  # the database between this one's look and its copy.
  test "a new copy that is not of the database looked at does not take the older one's place",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    copy = Path.join(dir, @copy)
    assert migrate(db) == :ok
    say(db, "before")
    assert {{:error, _}, _} = upgrade(db, [{29_990_101_000_000, @bad}])
    say(db, "later")
    id = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(id) end)

    :telemetry.attach(id, [:hub, :repo, :query], &__MODULE__.migrated_meanwhile/4, self())
    assert {{:error, line}, log} = upgrade(db, [{29_990_101_000_000, @good}])
    :telemetry.detach(id)
    assert_received :changed
    # said before the copy, with its size and place
    assert log =~
             ~r/hubd: copying the database \(up to [1-9]\d* MB\) to #{Regex.escape(copy)} before/

    assert line =~
             "ready first: the database was migrated meanwhile (is another hub starting on it?);"

    assert baks(dir) == [@copy]
    assert said(copy) == ["before"]
    assert dir |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".")) == []
    refute 29_990_101_000_000 in versions(db)
  end

  def migrated_meanwhile(_event, _took, %{query: "VACUUM INTO ?", params: [copy]}, test) do
    {:ok, conn} = Exqlite.Sqlite3.open(copy)

    :ok =
      Exqlite.Sqlite3.execute(conn, "INSERT INTO schema_migrations VALUES (29990101000000, NULL)")

    :ok = Exqlite.Sqlite3.close(conn)
    send(test, :changed)
  end

  def migrated_meanwhile(_event, _took, _query, _test), do: :ok

  # Writes BYTES at OFFSET and gives what was there.
  defp overwrite(path, offset, bytes) do
    {:ok, io} = :file.open(path, [:read, :write, :raw, :binary])
    {:ok, before} = :file.pread(io, offset, byte_size(bytes))
    :ok = :file.pwrite(io, offset, bytes)
    :ok = :file.close(io)
    before
  end

  test "a database that cannot be opened: SQLite's reason in one line, at once", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    File.write!(db, String.duplicate("not a database. ", 1_000))

    # under Homebrew's service the line names what starts that again
    service = System.get_env("XPC_SERVICE_NAME")

    on_exit(fn ->
      if service,
        do: System.put_env("XPC_SERVICE_NAME", service),
        else: System.delete_env("XPC_SERVICE_NAME")
    end)

    System.put_env("XPC_SERVICE_NAME", "sh.brew.agent-hub")

    assert {:error, line} = migrate(db)
    refute line =~ "\n"
    assert line =~ "); then run `brew services restart agent-hub`."

    assert line =~
             "the database #{db} could not be opened for #{@build}: file is not a database; " <>
               "nothing in it was changed. If the disk is full, free some space ("

    assert File.read!(db) == String.duplicate("not a database. ", 1_000)
    refute File.exists?(db <> ".build")
  end

  test "the copy has no time limit of the repo's", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok

    # enough for a copy to take longer than the limit below
    with_db(db, fn _ ->
      Hub.Repo.query!("CREATE TABLE ballast (b)")

      Hub.Repo.query!(
        "INSERT INTO ballast WITH RECURSIVE c(x) AS " <>
          "(SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20000) SELECT randomblob(1000) FROM c"
      )
    end)

    config = Application.fetch_env!(:hub, Hub.Repo)
    on_exit(fn -> Application.put_env(:hub, Hub.Repo, config) end)
    Application.put_env(:hub, Hub.Repo, Keyword.put(config, :timeout, 1))

    assert {:ok, log} = upgrade(db, [{29_990_101_000_000, @good}])
    assert log =~ "copied the database to "
  end

  test "a build record that cannot be written: the hub starts, and no older build names the next copy",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    record = db <> ".build"
    assert migrate(db) == :ok
    say(db, "before")
    paths = migrations_with(dir, [{29_990_101_000_000, @good}])

    full = fn path, _text ->
      raise File.Error, reason: :enospc, action: "make directory", path: path
    end

    assert {:ok, log} =
             with_info_log(fn ->
               Hub.Release.migrate_at_start(Hub.Repo,
                 database: db,
                 build: @next,
                 migrations: paths,
                 write_record: full
               )
             end)

    assert log =~ "hubd: could not write #{record} (no space left on device); the next start "
    refute File.exists?(record)
    say(db, "after the upgrade")

    # the next upgrade, before any start could write it: a copy of its own, with all there is
    assert {:ok, _} =
             upgrade(db, [
               {29_990_101_000_000, @good},
               {29_990_102_000_000, "create(table(:probe_too))"}
             ])

    assert baks(dir) == [@copy, "hub.db.schema-29990101000000.bak"]

    assert said(Path.join(dir, "hub.db.schema-29990101000000.bak")) ==
             ["before", "after the upgrade"]

    assert File.read!(record) == @next <> "\n"
  end

  test "a build record that can be neither written nor removed: one line", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    File.mkdir!(db <> ".build")
    assert {:error, line} = migrate(db)
    refute line =~ "\n"
    assert line =~ "#{db}.build could neither be written for #{@build} ("
    assert line =~ "The database itself is ready for this version."

    # put right, the next start goes on
    File.rmdir!(db <> ".build")
    assert migrate(db) == :ok
    assert File.read!(db <> ".build") == @build <> "\n"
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

    # this build has no copy of its own to name
    assert line =~
             "or restore a copy from before the upgrade (one of #{db}.*.bak) as #{db} " <>
               "(and remove its -wal and -shm)"

    assert versions(db) == before
    assert baks(dir) == []
    assert File.read!(db <> ".build") == @build <> "\n"
  end
end
