# Offline companion to release-trial.sh --from. No hub, listener or agent starts.
# Put the published 0.1.18 through 0.1.21 archives for this platform and their
# .sha256 files in DIR, then from the checkout:
#
#   script/test-lock.sh -- env MIX_ENV=test mix run --no-start script/rollback-trial.exs DIR
#
# These releases have identical migrations. The extra steps model a future upgrade.
# The archive's own code creates the database, calls, build record and old markers.
if Mix.env() != :test or Process.whereis(Hub.Application.Supervisor),
  do: raise("use MIX_ENV=test and --no-start")

{:ok, _} = Application.ensure_all_started(:ecto_sqlite3)
ExUnit.start(trace: true)

defmodule Hub.RollbackTrial do
  use ExUnit.Case, async: false
  alias Hub.{Release, Repo}

  @moduletag :capture_log
  @archives Path.expand(List.first(System.argv()) || raise("expected archive directory"))
  @base 29_990_101_000_000

  setup_all do
    Code.compiler_options(ignore_module_conflict: true)
    :ok
  end

  setup %{old: version} do
    root =
      Path.join(
        Application.fetch_env!(:hub, :test_root),
        "case-#{System.unique_integer([:positive])}"
      )

    home = Path.join(root, "home")
    data = Path.join(root, "data")
    rt = Path.join(root, "rt")
    for dir <- [home, data, rt], do: File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(root) end)

    System.put_env(%{
      "HOME" => home,
      "HUB_HOME" => data,
      "HUB_SOCKET" => Path.join(data, "hub.sock")
    })

    Application.put_env(:hub, :hub_socket, System.fetch_env!("HUB_SOCKET"))
    db = Path.join(data, "hub.db")

    [archive] = Path.wildcard(Path.join(@archives, "agent-hub-#{version}-*.tar.gz"))
    name = Path.basename(archive)
    {sum, 0} = System.cmd("shasum", ["-a", "256", name], cd: @archives)
    assert sum == File.read!(archive <> ".sha256")
    {_, 0} = System.cmd("tar", ["-xzf", archive, "--strip-components=1", "-C", rt])
    build = File.read!(Path.join(rt, "BUILD")) |> String.trim()
    assert String.starts_with?(build, "agent-hub #{version} (commit ")
    [shipped] = Path.wildcard(Path.join(rt, "lib/hub-*/priv/repo/migrations"))

    ctx = %{
      rt: rt,
      db: db,
      shipped: shipped,
      build: build,
      earlier: Path.join(root, "earlier.db")
    }

    archive_eval(ctx, """
    :ok = Hub.Release.migrate_at_start()
    {:ok, pid} = Hub.Repo.start_link(pool_size: 1)
    for n <- ["one", "two"], do: {:ok, _} = Hub.register_session(n)
    ask = fn body ->
      {:ok, _} = Hub.call(%{from: %{name: "one", kind: "session"}, to: "two", body: body}, dispatch: :none)
    end
    ask.("common call")
    Hub.Repo.query!("VACUUM INTO ?", [#{inspect(ctx.earlier)}])
    ask.("newest call")
    Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
    Supervisor.stop(pid)
    """)

    assert File.read!(db <> ".build") == build <> "\n"
    assert calls(ctx.earlier) == ["common call"]
    assert calls(db) == ["common call", "newest call"]
    assert copies(db) == []
    ctx
  end

  @tag old: "0.1.18"
  test "a rollback through 0.1.18 cannot cost the only copy of newer calls", c do
    fail_upgrade(c, 2)
    assert File.exists?(c.db <> ".upgrading")
    assert calls(c.db) in copies(c.db)
    restore(c.earlier, c.db)
    archive_eval(c, ":ok = Hub.Release.migrate_at_start()")
    refute File.exists?(c.db <> ".upgrading")

    assert :ok = upgrade(c, 2)
    assert ["common call", "newest call"] in copies(c.db)
    assert :ok = upgrade(c, 3)
    assert calls(c.db) == ["common call"]
    assert ["common call", "newest call"] in copies(c.db)
  end

  @tag old: "0.1.19"
  test "a separately migrated clone gets its own snapshot before retry", c do
    fork_history(c)
    interrupted_archive(c)
    assert :ok = upgrade(%{c | db: c.earlier}, 1)
    restore(c.earlier, c.db)

    # An older migration time would let the retry distinguish the two histories.
    [_, _, marked_at, build | _] = File.read!(c.db <> ".upgrading") |> String.split("\n")
    assert build == c.build

    [applied_at] =
      rows(c.db, "SELECT inserted_at FROM schema_migrations WHERE version = #{@base + 1}")

    assert applied_at >= marked_at

    line = fail_upgrade(c, 3)
    assert probes(c.db) == [1, 2]
    assert calls(c.db) == ["common call", "other branch"]
    backups = copies(c.db)
    assert ["common call", "newest call"] in backups
    assert calls(c.db) in backups, "missing other branch in #{inspect(backups)}; #{line}"
    assert line =~ "snapshot before this start: #{c.db}.schema-#{@base + 1}.bak"
    [original] = Path.wildcard(c.db <> ".0.1.19-*.bak")
    assert line =~ "earlier candidate: #{original}"
    assert line =~ "Restore only a copy that has your calls and opens with the older version"
  end

  @tag old: "0.1.20"
  test "a database-only restore after a partial manual upgrade is not a clean rollback", c do
    paths = steps(c, 2, :fail)

    archive_eval(c, """
    {:ok, pid} = Hub.Repo.start_link(pool_size: 1)
    try do
      Hub.Release.migrate_by_hand(Hub.Repo, db, #{inspect(paths)})
      raise "migration did not fail"
    rescue
      e in Exqlite.Error -> true = Exception.message(e) =~ "missing_trial_table"
    end
    Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
    Supervisor.stop(pid)
    """)

    assert String.starts_with?(File.read!(c.db <> ".upgrading"), "-\n-\n")
    # A restore of just the database in another folder leaves the marker behind.
    db = Path.join([Path.dirname(c.db), "restore", "hub.db"])
    File.mkdir!(Path.dirname(db))
    restore(c.db, db)
    assert probes(db) == [1]
    # Control: exactly the same partial state with the marker is handled safely.
    assert fail_upgrade(c, 3) =~
             "Restore only a copy that has your calls and opens with the older version"

    line = fail_upgrade(%{c | db: db}, 3)
    assert probes(db) == [1, 2]
    [partial] = Path.wildcard(db <> ".*.bak")
    assert probes(partial) == [1]
    restore(partial, c.db)

    refusal =
      archive_eval(c, "{:error, reason} = Hub.Release.migrate_at_start(); IO.puts(reason)")

    assert refusal =~ "migration(s) #{@base + 1}"
    assert line =~ "copy #{partial} to #{db}"
    assert line =~ "If that version refuses it, an earlier upgrade had already changed it"
    assert line =~ "#{db}.*.bak or #{db}.before-*"
  end

  @tag old: "0.1.21"
  test "a lone unfinished copy of a different history is not prescribed for restore", c do
    fork_history(c)
    interrupted_archive(c)
    restore(c.earlier, c.db)
    archive_eval(c, ":ok = Hub.Release.migrate_at_start()")
    [other] = Path.wildcard(c.db <> ".*.unfinished.bak")
    assert calls(other) == ["common call", "newest call"]
    manual(c)
    assert calls(c.db) == ["common call", "other branch"]

    line = refuse_older_schema(c)
    assert line =~ "migration(s) #{@base + 1}"
    assert line =~ "Rollback candidates: #{other}, made "
    assert line =~ "It may be from another ledger"
  end

  @tag old: "0.1.21"
  test "an uninterrupted two-step upgrade leaves one usable candidate", c do
    assert :ok = upgrade(c, 2)
    assert probes(c.db) == [1, 2]
    refute File.exists?(c.db <> ".upgrading")
    [copy] = Path.wildcard(c.db <> ".*.bak")
    assert probes(copy) == []
    assert calls(copy) == ["common call", "newest call"]
    assert refuse_older_schema(c) =~ "Rollback candidates: #{copy}, made "
    restore(copy, c.db)
    archive_eval(c, ":ok = Hub.Release.migrate_at_start()")
    assert calls(c.db) == ["common call", "newest call"]
  end

  # Today's refusal with the old build's migration set. The archive itself cannot change.
  defp refuse_older_schema(c) do
    assert {:error, line} =
             Release.migrate_at_start(Repo,
               database: c.db,
               build: c.build,
               migrations: [c.shipped]
             )

    assert line =~ "first check that the copy holds the calls you expect"
    assert line =~ "omits calls made after its copy time"
    line
  end

  @tag old: "0.1.18"
  test "manual success cannot make 0.1.18 recommend a database it refuses", c do
    manual(c)
    assert :ok = upgrade(c, 2)

    refusal =
      archive_eval(c, "{:error, reason} = Hub.Release.migrate_at_start(); IO.puts(reason)")

    assert refusal =~ "migration(s) #{@base + 1}"

    # Test the actual advice from the immutable old executable, not the format of .build.
    case Regex.run(~r/put back the copy from before the upgrade, (.+\.bak), made /, refusal) do
      nil ->
        assert refusal =~ "restore a copy from before the upgrade"

      [_, path] ->
        assert Path.dirname(path) == Path.dirname(c.db)
        restore(path, c.db)

        result =
          archive_eval(c, "IO.inspect(Hub.Release.migrate_at_start(), label: \"restored\")")

        assert result =~ "restored: :ok", "#{refusal}\n#{result}"
    end
  end

  defp archive_eval(c, code) do
    home = System.fetch_env!("HOME")

    guard = """
    Application.load(:hub)
    db = Path.join(System.fetch_env!("HUB_HOME"), "hub.db")
    ^db = Hub.Repo.config()[:database]
    true = Application.fetch_env!(:hub, :hub_socket) == System.fetch_env!("HUB_SOCKET")
    # Hub.call uses UTC for its rate limit. No tzdata process in this offline VM.
    Calendar.put_time_zone_database(Calendar.UTCOnlyTimeZoneDatabase)
    {:ok, _} = Application.ensure_all_started(:ecto_sqlite3)
    """

    args = [
      "-i",
      "HOME=#{home}",
      "TMPDIR=#{home}",
      "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
      "HUB_HOME=#{Path.dirname(c.db)}",
      "HUB_SOCKET=#{System.fetch_env!("HUB_SOCKET")}",
      Path.join(c.rt, "bin/hubd"),
      "eval",
      guard <> code
    ]

    {out, status} = System.cmd("env", args, cd: home, stderr_to_stdout: true)
    assert status == 0, out
    out
  end

  defp interrupted_archive(c) do
    paths = steps(c, 2, :fail)

    archive_eval(c, """
    {:error, reason} = Hub.Release.migrate_at_start(Hub.Repo, migrations: #{inspect(paths)})
    true = reason =~ "missing_trial_table"
    """)

    assert File.exists?(c.db <> ".upgrading")
    assert probes(c.db) == [1]
    assert copies(c.db) == [["common call", "newest call"]]
  end

  # Same original migration rows, call IDs and count, different requests.
  defp fork_history(c) do
    archive_eval(c, """
    {:ok, pid} = Hub.Repo.start_link(database: #{inspect(c.earlier)}, pool_size: 1)
    {:ok, _} = Hub.call(%{from: %{name: "one", kind: "session"}, to: "two", body: "other branch"}, dispatch: :none)
    Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
    Supervisor.stop(pid)
    """)

    assert rows(c.earlier, "SELECT id FROM hub_calls ORDER BY id") ==
             rows(c.db, "SELECT id FROM hub_calls ORDER BY id")
  end

  defp manual(c) do
    restore(c.db, c.db <> ".before-trial")
    {:ok, pid} = Repo.start_link(database: c.db, pool: DBConnection.ConnectionPool, pool_size: 1)

    try do
      Release.migrate_by_hand(Repo, c.db, steps(c, 1, :ok))
      Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
    after
      Supervisor.stop(pid)
    end

    assert probes(c.db) == [1]
  end

  defp fail_upgrade(c, n) do
    assert {:error, line} = upgrade(c, n, :fail)
    assert line =~ "missing_trial_table"
    line
  end

  defp upgrade(c, n, last \\ :ok) do
    Release.migrate_at_start(Repo, database: c.db, migrations: steps(c, n, last))
  end

  defp steps(c, n, last) do
    dir = Path.join(System.fetch_env!("HOME"), "steps-#{n}-#{last}")
    File.mkdir_p!(dir)

    for i <- 1..n do
      sql =
        if i == n and last == :fail,
          do: "SELECT * FROM missing_trial_table",
          else: "CREATE TABLE trial_#{i} (id INTEGER)"

      File.write!(Path.join(dir, "#{@base + i}_trial_#{i}.exs"), """
      defmodule Hub.Repo.Migrations.Trial#{i} do
        use Ecto.Migration
        def change, do: execute(#{inspect(sql)})
      end
      """)
    end

    [c.shipped, dir]
  end

  defp restore(source, db) do
    # A stopped repo can still have committed pages in its WAL. Read through SQLite.
    {:ok, conn} = Exqlite.Sqlite3.open(source, mode: :readonly)

    try do
      {:ok, bytes} = Exqlite.Sqlite3.serialize(conn)
      for suffix <- ["-wal", "-shm"], File.exists?(db <> suffix), do: File.rm!(db <> suffix)
      File.write!(db, bytes)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp copies(db), do: Enum.map(Path.wildcard(db <> ".*.bak"), &calls/1)
  defp calls(db), do: rows(db, "SELECT body FROM hub_calls ORDER BY id")

  defp probes(db),
    do:
      rows(
        db,
        "SELECT version - #{@base} FROM schema_migrations WHERE version > #{@base} ORDER BY version"
      )

  defp rows(db, sql) do
    {:ok, conn} = Exqlite.Sqlite3.open(db, mode: :readonly)

    try do
      {:ok, statement} = Exqlite.Sqlite3.prepare(conn, sql)
      {:ok, result} = Exqlite.Sqlite3.fetch_all(conn, statement)
      :ok = Exqlite.Sqlite3.release(conn, statement)
      List.flatten(result)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end
end
