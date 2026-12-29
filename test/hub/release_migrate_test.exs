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

  test "without a recorded build the copy is named by the schema; older copies stay",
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

    assert baks(dir) == Enum.sort(for v <- [1, 2, 3, previous], do: "hub.db.schema-#{v}.bak")
    refute log =~ "hubd: removed"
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

    # the older one stays under a name with its time
    moved = "hub.db.0.1.0-pre.9-9999999." <> Calendar.strftime(made, "%Y%m%d-%H%M%S") <> ".bak"

    assert log =~
             "hubd: copied the database to #{copy} before migrating (the one of " <>
               Calendar.strftime(made, "%Y-%m-%d %H:%M") <> " is now #{moved})"

    assert baks(dir) == [moved, @copy]
    assert said(Path.join(dir, moved)) == ["before the first upgrade"]
    assert said(copy) == ["before the first upgrade", "a week later"]
    refute 29_990_101_000_000 in versions(copy)

    # both are of the version before: both are named, the newest first
    assert {:error, line} = migrate(db)
    times = for path <- [copy, Path.join(dir, moved)], do: "#{path}, made #{day_and_time(path)}"

    assert line =~ "Rollback candidates: " <> Enum.join(times, "; ") <> ". To go back"
  end

  defp day_and_time(path) do
    File.stat!(path, time: :local).mtime
    |> NaiveDateTime.from_erl!()
    |> Calendar.strftime("%Y-%m-%d %H:%M")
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

    assert line =~ "Rollback candidates: #{copy}, made #{at}. To go back"

    put_back(copy, db)
    assert migrate(db) == :ok
    say(db, "after going back")

    assert {:ok, log} = upgrade(db, [{29_990_101_000_000, @good}])
    assert log =~ "copied the database to #{copy} before migrating (the one of "
    assert said(copy) == ["before the first upgrade", "after going back"]
  end

  test "gone back and upgraded again with nothing said between: one copy is enough",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    say(db, "before")
    assert {:ok, _} = upgrade(db, [{29_990_101_000_000, @good}])
    put_back(Path.join(dir, @copy), db)
    # the version before runs on it again
    assert migrate(db) == :ok
    assert {:ok, log} = upgrade(db, [{29_990_101_000_000, @good}])
    assert log =~ "is still the same as the database: no new one is kept"
    assert baks(dir) == [@copy]
  end

  # Two successful upgrades, each a day after the last.
  defp two_more_upgrades(db) do
    dir = Path.dirname(db)

    for n <- 4..5 do
      for name <- baks(dir), path = Path.join(dir, name) do
        File.touch!(path, File.stat!(path, time: :posix).mtime - 86_400)
      end

      version = 29_990_100_000_000 + n * 1_000_000
      paths = migrations_with(dir, [{version, "create(table(:probe_#{n}))"}])
      build = "agent-hub 0.1.0-pre.2#{n} (commit #{n}234567aaaa)"
      opts = [database: db, build: build, migrations: paths]
      assert Hub.Release.migrate_at_start(Hub.Repo, opts) == :ok
      say(db, "with #{n}")
    end
  end

  # As if DB's migrations had been applied on that day: ledgers made in one test would else
  # have the same times.
  defp applied_on(db, day) do
    with_db(db, fn _ ->
      Hub.Repo.query!("UPDATE schema_migrations SET inserted_at = ?", ["#{day}T10:00:00"])
    end)
  end

  # A ledger that an upgrade left half way (one migration applied, one that fails), and what
  # makes the same upgrade work.
  defp half_way(db) do
    assert migrate(db) == :ok
    applied_on(db, "2026-01-01")
    say(db, "before")
    steps = [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}]
    assert {{:error, _}, _} = upgrade(db, steps)
    [{29_990_101_000_000, @good}, {29_990_102_000_000, "create(table(:probe_too))"}]
  end

  @unfinished ~r/\Ahub\.db\.0\.1\.0-pre\.9-9999999\.\d{8}-\d{6}\.unfinished\.bak\z/

  # Another ledger, further on: it has both of those migrations.
  defp another(dir) do
    db = Path.join([dir, "another", "hub.db"])
    assert migrate(db) == :ok
    say(db, "another ledger")

    assert {:ok, _} =
             upgrade(db, [
               {29_990_101_000_000, @good},
               {29_990_102_000_000, "create(table(:probe_too))"}
             ])

    applied_on(db, "2026-06-01")
    # all of it in the one file
    with_db(db, fn _ -> Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)") end)
    db
  end

  test "another ledger in the place of one stopped half way: each has its copy, for good",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    put_back(another(dir), db)

    last = {29_990_103_000_000, "create(table(:probe_three))"}
    assert {:ok, log} = upgrade(db, fixed ++ [last])

    assert [_, kept] =
             Regex.run(~r/may be the only one of its ledger: it is kept as (\S+), /, log)

    assert Path.basename(kept) =~ @unfinished
    assert log =~ "and the hub never removes it"
    # not named for the build before, which could not start on it
    assert said(Path.join(dir, "hub.db.schema-29990102000000.bak")) == ["another ledger"]

    two_more_upgrades(db)
    assert said(kept) == ["before"]
  end

  test "another ledger with nothing to migrate: the copy of the one before stays too",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    put_back(another(dir), db)

    assert {:ok, log} = upgrade(db, fixed)
    refute log =~ "copied the database"
    assert log =~ "may be the only one of its ledger: it is kept as "
    refute File.exists?(db <> ".upgrading")

    two_more_upgrades(db)
    assert "before" in in_copies(dir)
  end

  test "the clean copy of a stopped upgrade is gone: no other is called the way back",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    copy = Path.join(dir, @copy)
    File.rename!(copy, Path.join(dir, "moved"))
    half = Path.join(dir, "hub.db.schema-29990101000000.bak")

    steps = [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}]

    # each time it is tried
    for _ <- 1..2 do
      assert {{:error, line}, log} = upgrade(db, steps)
      assert log =~ "hubd: #{copy}, the copy from before an upgrade that did not finish, is gone "

      assert line =~
               "; migration(s) 29990101000000 were applied; snapshot before this start: #{half}"

      assert line =~ "the earlier copy at #{copy} is gone or was replaced. Restore only a copy"

      assert baks(dir) == [Path.basename(half)]
    end

    # put back, it is a candidate again
    File.rename!(Path.join(dir, "moved"), copy)
    assert {{:error, line}, _} = upgrade(db, steps)
    assert line =~ "earlier candidate: #{copy}"
    File.rm!(copy)

    assert {:ok, _} = upgrade(db, fixed)

    # nor by the version before, not even under the name of its own copy
    File.cp!(half, copy)
    assert {:error, line} = migrate(db)
    assert line =~ "Look for copies from before the upgrade at #{db}.*.bak"
    refute line =~ "Rollback candidates:"
  end

  test "a marker that cannot be read: said, and no copy is called the way back",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    # as a power cut may leave it
    File.write!(db <> ".upgrading", "")

    # and after a try more, when it can be read again
    for {steps, newest} <- [
          {fixed ++ [{29_990_103_000_000, @bad}], 29_990_101_000_000},
          {fixed ++ [{29_990_103_000_000, @bad}], 29_990_102_000_000}
        ] do
      assert {{:error, line}, log} = upgrade(db, steps)
      half = Path.join(dir, "hub.db.schema-#{newest}.bak")

      if newest == 29_990_101_000_000,
        do: assert(log =~ "hubd: #{db}.upgrading cannot be read (not as the hub writes it), so ")

      assert line =~ "snapshot before this start: #{half}; look for earlier copies at #{db}.*.bak"
    end

    assert said(Path.join(dir, @copy)) == ["before"]
  end

  test "after a marker that cannot be read, an upgrade that works removes no copy",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    File.write!(db <> ".upgrading", "")
    File.touch!(Path.join(dir, @copy), System.os_time(:second) - 86_400)
    assert {{:error, _}, _} = upgrade(db, fixed ++ [{29_990_103_000_000, @bad}])

    assert {:ok, log} =
             upgrade(db, fixed ++ [{29_990_103_000_000, "create(table(:probe_three))"}])

    refute log =~ "hubd: removed"
    assert length(baks(dir)) == 3
    assert said(Path.join(dir, @copy)) == ["before"]
    refute File.exists?(db <> ".upgrading")
  end

  test "a marker in a form this version does not know: it stays, until an upgrade migrates",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    clean = Path.join(dir, @copy)
    put_back(clean, db)
    File.write!(db <> ".upgrading", "form 2\n#{@copy}\n")

    # the version before, as a person starts it again
    assert {:ok, log} = with_info_log(fn -> migrate(db) end)
    assert log =~ "hubd: #{db}.upgrading cannot be read (not as the hub writes it) and stays: "
    assert File.read!(db <> ".upgrading") == "form 2\n#{@copy}\n"
    assert baks(dir) == [@copy]

    assert {:ok, _} = upgrade(db, fixed)
    refute File.exists?(db <> ".upgrading")
    assert said(clean) == ["before"]
  end

  defp by_hand(db, extra) do
    paths = migrations_with(Path.dirname(db), extra)

    with_db(db, fn pid ->
      Hub.Release.migrate_by_hand(Hub.Repo, db, paths, dynamic_repo: pid, log: false)
    end)
  end

  test "only a manual schema change retires the running build's label", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    by_hand(db, [])
    assert File.read!(db <> ".build") == @build <> "\n"
    assert_raise Exqlite.Error, fn -> by_hand(db, [{29_990_101_000_000, @bad}]) end
    assert File.read!(db <> ".build") == @build <> "\n"

    first = {29_990_101_000_000, @good}
    by_hand(db, [first])
    refute File.exists?(db <> ".build")
    refute File.exists?(db <> ".upgrading")
    assert {:ok, _} = upgrade(db, [first, {29_990_102_000_000, "create(table(:probe_too))"}])
    assert baks(dir) == ["hub.db.schema-29990101000000.bak"]
    assert File.read!(db <> ".build") == @next <> "\n"
  end

  test "a manual failure still reports the migration error if the label cannot be removed", %{
    tmp_dir: dir
  } do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    File.rm!(db <> ".build")
    File.mkdir!(db <> ".build")
    first = {29_990_101_000_000, @good}

    assert_raise Exqlite.Error, ~r/no_such_table/, fn ->
      by_hand(db, [first, {29_990_102_000_000, @bad}])
    end

    assert File.exists?(db <> ".upgrading")

    e =
      assert_raise File.Error, fn ->
        by_hand(db, [first, {29_990_102_000_000, "create(table(:probe_too))"}])
      end

    assert Exception.message(e) =~ "already migrated"
    assert Exception.message(e) =~ db <> ".build"
    assert 29_990_102_000_000 in versions(db)
    assert File.exists?(db <> ".upgrading")
  end

  test "stopped half way by hand: the next start calls no copy the way back", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    by_hand(db, [])
    refute File.exists?(db <> ".upgrading")
    assert migrate(db) == :ok
    first = {29_990_101_000_000, @good}

    assert_raise Exqlite.Error, fn -> by_hand(db, [first, {29_990_102_000_000, @bad}]) end
    refute File.exists?(db <> ".build")
    assert ["-", "-" | _] = File.read!(db <> ".upgrading") |> String.split("\n")

    fixed = [first, {29_990_102_000_000, "create(table(:probe_too))"}]
    assert {{:error, line}, _} = upgrade(db, fixed ++ [{29_990_103_000_000, @bad}])
    assert line =~ "look for earlier copies at #{db}.*.bak"
    refute line =~ "first put back"

    by_hand(db, fixed ++ [{29_990_103_000_000, "create(table(:probe_three))"}])
    refute File.exists?(db <> ".upgrading")
    assert 29_990_103_000_000 in versions(db)
  end

  test "by hand after a start that stopped half way: the earlier candidate is still known",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    say(db, "after the first attempt")
    marker = File.read!(db <> ".upgrading")
    more = {29_990_103_000_000, @bad}
    assert_raise Exqlite.Error, fn -> by_hand(db, fixed ++ [more]) end
    assert File.read!(db <> ".upgrading") == marker
    assert {{:error, line}, _} = upgrade(db, fixed ++ [more])
    assert line =~ "earlier candidate: #{Path.join(dir, @copy)}"

    # another state put back first: that copy may be the only one of its calls
    put_back(another(dir), db)
    by_hand(db, fixed ++ [{29_990_103_000_000, "create(table(:probe_three))"}])
    refute File.exists?(db <> ".upgrading")
    assert [original, retry] = Enum.filter(baks(dir), &String.ends_with?(&1, ".unfinished.bak"))
    assert original =~ @unfinished
    assert said(Path.join(dir, original)) == ["before"]
    assert said(Path.join(dir, retry)) == ["before", "after the first attempt"]
  end

  test "a one-line marker from 0.1.18 preserves the old copy without prescribing it", %{
    tmp_dir: dir
  } do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    File.write!(db <> ".upgrading", @copy <> "\n")
    say(db, "later")
    assert {{:error, line}, _} = upgrade(db, fixed ++ [{29_990_103_000_000, @bad}])
    assert line =~ "look for earlier copies"
    assert said(Path.join(dir, @copy)) == ["before"]
    assert said(db <> ".schema-29990101000000.bak") == ["before", "later"]
  end

  test "the build record is gone after a stop half way: both snapshots stay",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    File.rm!(db <> ".build")

    assert {{:error, line}, log} = upgrade(db, fixed ++ [{29_990_103_000_000, @bad}])
    assert log =~ "kept the earlier candidate #{Path.join(dir, @copy)}"
    assert line =~ "earlier candidate: #{Path.join(dir, @copy)}"
    assert baks(dir) == [@copy, "hub.db.schema-29990101000000.bak"]
  end

  # a folder has no second name to be linked to
  test "a copy that cannot get a name of its own: the line names the file", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    copy = Path.join(dir, @copy)
    put_back(another(dir), db)
    File.rm!(copy)
    File.mkdir!(copy)

    named =
      "#{copy}, a copy that may be the only one of its ledger, could not be given a name of its own ("

    assert {{:error, line}, _} = upgrade(db, fixed)
    assert line =~ named
    assert line =~ "Move it somewhere else and keep it, then start the hub again. The database "

    last = {29_990_103_000_000, "create(table(:probe_three))"}
    assert {{:error, line}, _} = upgrade(db, fixed ++ [last])
    assert line =~ "was not migrated for #{@next}, and nothing in it was changed: " <> named
    refute 29_990_103_000_000 in versions(db)
    assert File.exists?(db <> ".upgrading")
  end

  # The clean copy holds the newest calls, and a person puts back the one before it.
  test "an older copy with the same migrations put back: the clean copy is not lost",
       %{tmp_dir: dir} do
    for {again, n} <- [{:upgrade, 1}, {:version_before, 2}] do
      db = Path.join([dir, "#{n}", "hub.db"])
      assert migrate(db) == :ok
      older = Path.join([dir, "#{n}", "hub.db.mine.bak"])
      with_db(db, fn _ -> Hub.Repo.query!("VACUUM INTO ?", [older]) end)
      fixed = half_way(db)
      # the times half_way/1 gave the ledger
      applied_on(older, "2026-01-01")
      put_back(older, db)

      if again == :version_before do
        assert {:ok, log} = with_info_log(fn -> migrate(db) end)
        assert log =~ "may be the only one of its ledger: it is kept as "
      end

      assert {:ok, _} = upgrade(db, fixed)
      two_more_upgrades(db)
      assert [kept] = Enum.filter(baks(Path.dirname(db)), &(&1 =~ @unfinished))
      assert said(Path.join(Path.dirname(db), kept)) == ["before"]
    end
  end

  test "an upgrade that changed nothing leaves no marker: its copy is one like any other",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    say(db, "before")
    assert {{:error, _}, _} = upgrade(db, [{29_990_101_000_000, @bad}])
    refute File.exists?(db <> ".upgrading")
    assert baks(dir) == [@copy]
  end

  test "another file at the clean copy's name is kept too, and not called clean",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    copy = Path.join(dir, @copy)
    File.cp!(another(dir), copy)

    assert {{:error, line}, _} = upgrade(db, fixed ++ [{29_990_103_000_000, @bad}])
    assert line =~ "the earlier copy at #{copy} is gone or was replaced"
    assert [kept] = Enum.filter(baks(dir), &(&1 =~ @unfinished))
    assert said(Path.join(dir, kept)) == ["another ledger"]
  end

  test "the clean copy gone, then another ledger: the copy made since is not lost",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    File.rm!(Path.join(dir, @copy))
    steps = [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}]
    assert {{:error, _}, _} = upgrade(db, steps)

    put_back(another(dir), db)
    assert {:ok, _} = upgrade(db, fixed)
    two_more_upgrades(db)
    assert "before" in in_copies(dir)
  end

  test "another ledger, further on than the stopped upgrade: no copy is called the way back",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    put_back(another(dir), db)

    more = [{29_990_103_000_000, "create(table(:probe_three))"}, {29_990_104_000_000, @bad}]
    assert {{:error, line}, _} = upgrade(db, fixed ++ more)

    assert line =~ "migration(s) 29990103000000 were applied; snapshot before this start: "
    assert line =~ "look for earlier copies at #{db}.*.bak"
    assert [kept] = Enum.filter(baks(dir), &(&1 =~ @unfinished))
    assert said(Path.join(dir, kept)) == ["before"]
  end

  test "no clean copy known, and another state put back: the copy made since is kept",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    half_way(db)
    with_db(db, fn _ -> Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)") end)
    older = Path.join(dir, "older")
    File.cp!(db, older)
    with_db(older, fn _ -> Hub.Repo.query!("DELETE FROM hub_calls") end)
    with_db(older, fn _ -> Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)") end)
    File.write!(db <> ".upgrading", "")

    steps = [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}]
    assert {{:error, _}, _} = upgrade(db, steps)
    put_back(older, db)
    assert {{:error, _}, _} = upgrade(db, steps)
    assert [kept] = Enum.filter(baks(dir), &(&1 =~ ~r/schema-29990101000000\..*unfinished/))
    assert said(Path.join(dir, kept)) == ["before"]
  end

  # Upgraded, gone back and worked on, stopped half way, then the upgraded one put back.
  test "the finished upgrade put back over a stopped one: the calls made between are not lost",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = [{29_990_101_000_000, @good}, {29_990_102_000_000, "create(table(:probe_too))"}]
    assert migrate(db) == :ok
    assert {:ok, _} = upgrade(db, fixed)
    applied_on(db, "2026-01-01")
    with_db(db, fn _ -> Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)") end)
    upgraded = Path.join(dir, "upgraded")
    File.cp!(db, upgraded)

    put_back(Path.join(dir, @copy), db)
    applied_on(db, "2026-01-01")
    assert migrate(db) == :ok
    say(db, "after going back")
    steps = [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}]
    assert {{:error, _}, _} = upgrade(db, steps)

    put_back(upgraded, db)
    assert {:ok, _} = upgrade(db, fixed)
    two_more_upgrades(db)
    assert "after going back" in in_copies(dir)
  end

  # Migrations applied before the marker was written: not this upgrade's (or the clock moved).
  test "a later state put back over a stopped upgrade: it gets a copy, none is called clean",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    applied_on(db, "2026-01-01")
    assert {:ok, _} = upgrade(db, [{29_990_101_000_000, @good}])
    say(db, "after the first upgrade")

    with_db(db, fn _ ->
      Hub.Repo.query!(
        "UPDATE schema_migrations SET inserted_at = '2026-02-01T10:00:00' WHERE version > 29990000000000"
      )

      Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
    end)

    later = Path.join(dir, "later")
    File.cp!(db, later)
    put_back(Path.join(dir, @copy), db)
    assert migrate(db) == :ok
    steps = [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}]
    assert {{:error, _}, _} = upgrade(db, steps)

    put_back(later, db)
    assert {{:error, line}, _} = upgrade(db, steps)
    half = Path.join(dir, "hub.db.schema-29990101000000.bak")

    assert line =~ "; nothing in the database was changed; snapshot before this start: #{half}"
    assert line =~ "look for earlier copies at #{db}.*.bak or #{db}.before-*"
    refute line =~ "a copy from before is"

    assert said(half) == ["after the first upgrade"]
    # what was there instead may be the only one with calls made after going back
    assert Enum.any?(baks(dir), &(&1 =~ @unfinished))
  end

  test "a hub ran on it since, one that knows no marker: the next upgrade copies afresh",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    fixed = half_way(db)
    # a version with just the first of the two
    File.write!(db <> ".build", "agent-hub 0.1.0-pre.12 (commit 2222222aaaa)\n")
    say(db, "in that version")

    assert {:ok, _} = upgrade(db, fixed)

    assert said(Path.join(dir, "hub.db.0.1.0-pre.12-2222222.bak")) ==
             ["before", "in that version"]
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

    # nor by the ones after it
    two_more_upgrades(db)
    assert "weeks in the second" in in_copies(dir)
  end

  test "a new ledger begun beside the only copy of the old one: that copy is not lost",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    applied_on(db, "2026-01-01")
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

    two_more_upgrades(db)
    assert "the old ledger" in in_copies(dir)
  end

  test "an upgrade that stopped half way: unchanged retries reuse the second snapshot",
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

    assert line =~ "; migration(s) 29990101000000 were applied; snapshot before this start: "
    assert line =~ "earlier candidate: #{copy}"

    File.touch!(copy, System.os_time(:second) - 9_000)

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

    assert log =~ "kept the earlier candidate #{copy}"
    assert log =~ "is still the same as the database: no new one is kept"

    assert baks(dir) == [
             @copy,
             "hub.db.schema-1.bak",
             "hub.db.schema-2.bak",
             "hub.db.schema-29990101000000.bak",
             "hub.db.schema-3.bak"
           ]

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
             ~r/ [1-9]\d* MB beside the database; older copies, .*\.bak, can go to another disk\); then start the hub again\. A version that could start on it before still can\.\z/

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

  test "a lower-numbered migration leaves the earlier schema name for the clean copy",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    assert {:ok, _} = upgrade(db, [{29_990_102_000_000, @good}])
    File.rm!(db <> ".build")
    say(db, "before")
    clean = "hub.db.schema-29990102000000.bak"
    steps = [{29_990_101_000_000, "create(table(:earlier))"}, {29_990_103_000_000, @bad}]
    assert {{:error, _}, _} = upgrade(db, steps)
    say(db, "after")

    for _ <- 1..2 do
      assert {{:error, line}, _} = upgrade(db, steps)
      assert [^clean, retry | _] = String.split(File.read!(db <> ".upgrading"), "\n")
      assert retry != clean

      assert line =~
               "snapshot before this start: #{Path.join(dir, retry)}; earlier candidate: #{Path.join(dir, clean)}"
    end

    assert length(baks(dir)) == 3
    assert "after" in in_copies(dir)
    say(db, "later")
    assert {{:error, _}, _} = upgrade(db, steps)
    assert length(baks(dir)) == 4
    assert Enum.all?(baks(dir), &Hub.Release.backup_name?/1)
    [^clean, retry | _] = String.split(File.read!(db <> ".upgrading"), "\n")
    assert said(Path.join(dir, retry)) == ["before", "after", "later"]
    assert said(Path.join(dir, clean)) == ["before"]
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

    # the copy, none since, when, the build recorded then, and what was applied
    assert [^clean, "-", at, "-" | applied] =
             File.read!(db <> ".upgrading") |> String.split("\n", trim: true)

    assert {:ok, _} = NaiveDateTime.from_iso8601(at)
    assert length(applied) == length(versions(Path.join(dir, clean)))
    assert Enum.all?(applied, &(&1 =~ ~r/\A\d+ \d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\z/))

    # nothing more applied: the version before still needs the copy
    assert {{:error, line}, _} =
             upgrade(db, [{29_990_101_000_000, @good}, {29_990_102_000_000, @bad}])

    assert line =~ "earlier candidate: #{Path.join(dir, clean)}"

    assert {{:error, _}, _} =
             upgrade(db, [{29_990_101_000_000, @good}, too, {29_990_103_000_000, @bad}])

    assert {:ok, _} = upgrade(db, [{29_990_101_000_000, @good}, too, last])

    assert baks(dir) == [
             clean,
             "hub.db.schema-29990101000000.bak",
             "hub.db.schema-29990102000000.bak"
           ]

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
    refute line =~ "\n"

    assert line =~
             "the database #{db} was not migrated for #{@next}: #{marker}, which records the " <>
               "upgrade, could not be written ("

    assert line =~ "If something else has that name, move it away; "
    refute 29_990_101_000_000 in versions(db)

    # nothing to migrate: it is in nobody's way
    assert {:ok, log} = with_info_log(fn -> migrate(db) end)
    assert log =~ "hubd: #{marker} cannot be read (invalid argument) and stays: "
    assert File.dir?(marker)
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
    # what can make room
    File.write!(Path.join(dir, "hub.db.schema-1.bak"), "old")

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

    assert line =~
             " MB beside the database; older copies, #{db}.*.bak, can go to another disk); " <>
               "then run `brew services restart agent-hub`."

    assert line =~
             "the database #{db} could not be opened for #{@build}: file is not a database; " <>
               "nothing in it was changed. If the disk is full, free some space ("

    assert File.read!(db) == String.duplicate("not a database. ", 1_000)
    refute File.exists?(db <> ".build")
  end

  test "the copy has no time limit of the repo's", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok

    # far more than the small reads around the copy need, on a slow machine too
    limit = 2_000
    config = Application.fetch_env!(:hub, Hub.Repo)
    on_exit(fn -> Application.put_env(:hub, Hub.Repo, config) end)
    Application.put_env(:hub, Hub.Repo, Keyword.put(config, :timeout, limit))

    id = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(id) end)
    :telemetry.attach(id, [:hub, :repo, :query], &__MODULE__.slow_copy/4, {id, limit})

    assert {:ok, log} = upgrade(db, [{29_990_101_000_000, @good}])
    assert_received :copy_waited
    assert log =~ "copied the database to "
  end

  # The copy takes longer than the limit, however fast the machine: once the start has looked
  # at the database, something else has its only connection until the copy has waited that long.
  # The limit counts the wait for a connection too.
  def slow_copy(_event, _took, %{query: "SELECT version, inserted_at " <> _}, {id, limit}) do
    :telemetry.detach(id)
    start = self()
    repo = Hub.Repo.get_dynamic_repo()

    spawn(fn ->
      Hub.Repo.put_dynamic_repo(repo)

      Hub.Repo.checkout(
        fn ->
          send(start, :connection_taken)
          await_queued(Ecto.Adapter.lookup_meta(repo).pid)
          Process.sleep(limit + 1)
          send(start, :copy_waited)
        end,
        timeout: :infinity
      )
    end)

    assert_receive :connection_taken, 10_000
  end

  def slow_copy(_event, _took, _query, _config), do: :ok

  defp await_queued(pool) do
    if Enum.all?(DBConnection.get_connection_metrics(pool), &(&1.checkout_queue_length == 0)) do
      Process.sleep(5)
      await_queued(pool)
    end
  end

  test "a stop just after recording the build leaves the marker and the original copy intact",
       %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    assert migrate(db) == :ok
    paths = migrations_with(dir, [{29_990_101_000_000, @good}])

    stop = fn path, text ->
      Hub.Release.write_record!(path, text)
      throw(:stopped)
    end

    assert catch_throw(
             Hub.Release.migrate_at_start(Hub.Repo,
               database: db,
               build: @next,
               migrations: paths,
               write_record: stop
             )
           ) == :stopped

    assert File.exists?(db <> ".upgrading")
    assert File.read!(db <> ".build") == @next <> "\n"
    assert {:ok, _} = upgrade(db, [{29_990_102_000_000, "create(table(:another))"}])
    refute File.exists?(db <> ".upgrading")
    refute 29_990_101_000_000 in versions(Path.join(dir, @copy))
    assert 29_990_101_000_000 in versions(db <> ".0.1.0-pre.10-abcdef1.bak")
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
             "; nothing in the database was changed; a version that could start on it before " <>
               "still can; a copy from before is #{copy}."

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

    assert line =~ "to run the previous version again, move #{db} and its -wal and -shm"
    assert line =~ "copy #{Path.join(dir, @copy)} to #{db}, then start that version"
    assert line =~ "as it was just before this start, with all its calls"
    assert line =~ "If that version refuses it"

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

  test "both earlier builds' copies and a person's own .bak are left", %{tmp_dir: dir} do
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
             "hub.db.0.1.0-pre.5-aaaaaaa.bak",
             "hub.db.0.1.0-pre.6-bbbbbbb.bak",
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
    assert line =~ "Look for copies from before the upgrade at #{db}.*.bak or #{db}.before-*"
    assert line =~ "copy the chosen file to #{db}, then start this version again"

    assert versions(db) == before
    assert baks(dir) == []
    assert File.read!(db <> ".build") == @build <> "\n"
  end
end
