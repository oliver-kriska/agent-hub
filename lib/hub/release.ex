defmodule Hub.Release do
  @moduledoc """
  Tasks for a built release, where Mix is not available:

      bin/hubd eval "Hub.Release.migrate()"

  A release hub also migrates when it starts (`migrate_at_start/2`, called by
  Hub.Application before anything uses the database), so after an upgrade nobody has to.
  `migrate/0` stays for a first install and by hand.
  """

  alias Exqlite.Sqlite3

  require Logger

  @missing "** FILE NOT FOUND **"

  defmodule NotKept do
    @moduledoc false
    # a copy that must not be lost, and could not get a name of its own
    defexception [:path, :reason]

    def message(e),
      do:
        "#{e.path}, a copy that may be the only one of its ledger, could not be given a name of " <>
          "its own (#{e.reason}). Move it somewhere else and keep it"
  end

  @doc """
  Run pending migrations for every repo, creating the database's directory if needed. On a
  first install that directory is the data directory (HUB_HOME, else the user-data
  directory): it is created 0700. The database itself is made 0600 as well (it holds run
  prompts, answers and call bodies), since a data directory made by hand may be readable by
  others: created empty 0600 before the first migration, and chmodded again afterwards.

  It makes no copy. While it migrates a database that is not new, `hub.db.upgrading` says that
  no clean copy is known: stopped half way, the next start calls none the way back. A schema
  change, even a partial one, clears `hub.db.build` until a release starts on the new schema.
  """
  @spec migrate() :: :ok
  def migrate do
    Application.load(:hub)

    for repo <- Application.fetch_env!(:hub, :ecto_repos) do
      db = repo.config() |> Keyword.fetch!(:database)
      db |> Path.dirname() |> mkdir_private!()
      private_db!(db)

      {:ok, _, _} =
        Ecto.Migrator.with_repo(
          repo,
          &migrate_by_hand(&1, db, [Ecto.Migrator.migrations_path(&1)])
        )

      private_db!(db)
    end

    :ok
  end

  @doc false
  def migrate_by_hand(repo, db, paths, opts \\ []) do
    statuses = Ecto.Migrator.migrations(repo, paths)
    upgrading? = List.keymember?(statuses, :up, 0) and List.keymember?(statuses, :down, 0)
    build = Hub.Build.current()
    if upgrading?, do: done!(mark_by_hand(repo, db, build))

    # Only a normal start checks for unknown migrations. Neither the old build nor this
    # migrator is known to run on the changed database. Forget the label before the marker.
    applied =
      try do
        Ecto.Migrator.run(repo, paths, :up, [all: true] ++ opts)
      rescue
        e ->
          # Earlier migrations may have committed. Keep the marker and the original error
          # even if the database cannot be read back or the label cannot be removed.
          pending = for {:down, v, _} <- statuses, do: v

          with {:ok, rows} <- rows_in(db),
               true <- Enum.any?(versions(rows), &(&1 in pending)) do
            File.rm(db <> ".build")
          end

          reraise e, __STACKTRACE__
      end

    if applied != [] do
      case File.rm(db <> ".build") do
        gone when gone in [:ok, {:error, :enoent}] ->
          :ok

        {:error, reason} ->
          raise File.Error,
            reason: reason,
            action: "remove stale build record (database already migrated)",
            path: db <> ".build"
      end
    end

    if upgrading?, do: done!(finished(db, build, fn -> rows_of(repo) end)), else: applied
  end

  defp done!(:ok), do: :ok
  defp done!({:error, line}), do: raise(line)

  # A marker of this very database stays while the database holds a part of that upgrade: it may
  # name the clean copy. With nothing applied since, the database may be another state of the
  # ledger (`state/3`): the copy is then kept under a name of its own.
  defp mark_by_hand(repo, db, build) do
    fresh = unmarked(repo, db)

    with {:ok, marked} <- marker(db),
         state when state != :over <- state(marked, fresh.rows, db) do
      if state in [:apart, :later] do
        Enum.each(copies(marked), &leave_out!/1)
        mark(db, build, fresh)
      else
        :ok
      end
    else
      _ -> mark(db, build, fresh)
    end
  end

  @doc """
  Migrate the database when a release hub starts, before the app's own users of it start.

  - Nothing pending: nothing is copied or written, nothing is said (but for a marker left by an
    upgrade that stopped: it goes, and the copies it names are kept, see below; one that
    cannot be read stays).
  - Pending migrations: first one consistent copy of the database beside it (SQLite
    `VACUUM INTO`, 0600), named by the build that last ran it
    (`hub.db.0.2.0-e6a6777.bak`; `schema-<newest migration>` before that was
    recorded). An older copy of that name is never overwritten: it moves to a name with its
    time (`hub.db.0.2.0-e6a6777.20261228-181101.bak`). After an attempt that stopped half way,
    the next start keeps the earlier copy and snapshots the current database as
    `hub.db.schema-<newest migration>.bak`. Even when the migration rows match the record in
    `hub.db.upgrading`, the calls can differ. No older copy is deleted: it may be the only
    one with a call that was lost in a restore. The log has a line before copying and one naming
    it, made or kept, then the migrations' own lines. A new database gets one line naming it
    instead.
  - A copy that cannot be made (a full disk), or a database that cannot be opened:
    `{:error, line}` with what to do; the database is as it was, and so are the older copies.
    So too when the clean copy of a stopped upgrade cannot be read. Any other file of the
    copy's name that cannot be read is moved aside, and the upgrade goes on.
  - A migration in the database that this build does not have: `{:error, line}`, one line
    for the person starting the hub, and nothing is changed. A newer version used it, or it
    is a database of chief from before the hub was a project of its own (chief proper's
    migrations): the line names both ways out, that version or a copy from before, and the
    ledger import (`hub import-ledger --from DIR`), which brings such a database's hub rows
    into a new one.
  - A migration that fails: `{:error, line}` naming it, what was applied before it (it is
    rolled back itself), where the copy is and how to go back to the version before.
  - Each copy `hub.db.upgrading` names is set aside when the database is another one, or
    another state of it, by then: it may be the only one of its ledger, and gets
    a name of its own (`hub.db.<build>.<date>-<time>.unfinished.bak`). Where that cannot be
    done: `{:error, line}`.

  On success the running build is recorded beside the database (`hub.db.build`), which
  names the next copy. Where it cannot be written, the older record goes and the start goes
  on: the next copy is then named by the schema. Options: `:database`, `:build`,
  `:migrations` (paths) and `:write_record` (tests).
  """
  @spec migrate_at_start(module(), keyword()) :: :ok | {:error, String.t()}
  def migrate_at_start(repo \\ Hub.Repo, opts \\ []) do
    db = opts[:database] || Keyword.fetch!(repo.config(), :database)
    build = opts[:build] || Hub.Build.current()
    paths = opts[:migrations] || [Ecto.Migrator.migrations_path(repo)]
    db |> Path.dirname() |> mkdir_private!()
    private_db!(db)

    with :ok <- openable(db, build) do
      migrate_as(repo, db, build, paths, opts[:write_record] || (&write_record!/2))
    end
  end

  # SQLite's own reason when it cannot open the database: a disk with no room left even for the
  # -wal and -shm. The repo's pool would retry for 12 s and then say that it is too busy.
  defp openable(db, build) do
    with {:ok, conn} <- Sqlite3.open(db) do
      try do
        # as the repo opens it
        with :ok <- Sqlite3.execute(conn, "PRAGMA busy_timeout = 10000"),
             :ok <- Sqlite3.execute(conn, "PRAGMA journal_mode = wal"),
             do: Sqlite3.execute(conn, "SELECT count(*) FROM sqlite_master")
      after
        Sqlite3.close(conn)
      end
    end
    |> case do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         "the database #{db} could not be opened for #{build}: #{reason}; nothing in it was " <>
           "changed. If the disk is full, free some space (#{room(db)}); then #{again()}."}
    end
  end

  defp migrate_as(repo, db, build, paths, write) do
    # Its own instance, not the app's Hub.Repo (not started yet; in tests, sandboxed).
    {:ok, pid} =
      repo.start_link(
        name: nil,
        database: db,
        pool: DBConnection.ConnectionPool,
        # one connection: two opening a new SQLite file at once collide ("database is locked")
        pool_size: 1,
        log: false
      )

    previous = repo.put_dynamic_repo(pid)

    try do
      statuses = Ecto.Migrator.migrations(repo, paths)
      unknown = for {:up, version, @missing} <- statuses, do: version
      pending = for {:down, version, _} <- statuses, do: version

      # A stop after removing the marker must never leave the old build naming the new schema.
      finish = fn rows ->
        private_db!(db)
        with :ok <- record_build(db, build, write), do: finished(db, build, rows)
      end

      cond do
        unknown != [] ->
          {:error,
           "the database #{db} has migration(s) #{Enum.join(unknown, ", ")} that this build " <>
             "(#{build}) does not have. If a newer version used it, start that version again. " <>
             "#{way_back(db, build, statuses)}. If it is a database of " <>
             "chief from before the hub was a project of its own, bring its ledger into a " <>
             "new one instead: move its data folder (#{Path.dirname(db)}) aside, then run " <>
             "`hub import-ledger --from DIR` with DIR that folder, before this hub starts."}

        pending == [] ->
          finish.(fn -> rows_of(repo) end)

        # a new database: nothing in it to keep, and one line instead of every migration's
        not Enum.any?(statuses, &match?({:up, _, _}, &1)) ->
          with :ok <- run_or_say(repo, pid, paths, db, build, pending, nil),
               # one left by the database that was here before: this one has none of its rows
               :ok <- finish.(fn -> [] end),
               do: Logger.info("hubd: created the database at #{db}")

        true ->
          with {:ok, way, earlier} <- backup(repo, db, build, statuses),
               :ok <- run_or_say(repo, pid, paths, db, build, earlier ++ pending, way),
               do: finish.(fn -> rows_of(repo) end)
      end
    after
      repo.put_dynamic_repo(previous)
      Supervisor.stop(pid)
    end
  end

  @doc "Logs that the hub is up: Hub.Application calls it once its tree (the socket) is up."
  def say_up(root \\ root()) do
    hubd = Hub.Setup.release_hubd(root, System.user_home())

    Logger.info(
      "hubd: the hub is up on #{Hub.Socket.socket_path()} (#{Hub.Build.current()}); " <>
        "stop it with `#{hubd} stop`"
    )
  end

  @doc """
  Logs that the hub ends in order (a signal, `hubd stop`, an upgrade, the machine going down),
  after `up_ms` ms: Hub.Application calls it before its tree stops.
  """
  def say_stopping(up_ms \\ elem(:erlang.statistics(:wall_clock), 0)) do
    minutes = div(up_ms, 60_000)

    Logger.info(
      "hubd: the hub was asked to stop, after #{div(minutes, 60)} h #{rem(minutes, 60)} min up"
    )
  end

  @doc "`hubd pid`: print the PID listening on the configured socket."
  def hub_pid(socket \\ Hub.Socket.socket_path()) do
    case Hub.Stop.hub_pid(socket) do
      {:ok, pid} ->
        IO.puts(pid)
        0

      {:error, reason} ->
        IO.puts(:stderr, "hubd: " <> Hub.Stop.describe(reason, socket))
        1
    end
  end

  @doc "`hubd status`: exit 0 only if the local hub answers and can read its ledger."
  @spec hub_status(Path.t()) :: 0 | 1
  def hub_status(socket \\ Hub.Socket.socket_path()) do
    with nil <- Hub.Socket.path_error(socket),
         :ok <- probe_hub(socket) do
      IO.puts("hubd: hub ready at #{socket}")
      0
    else
      error ->
        why =
          case error do
            {:error, :closed} -> "listener closed without a hub reply"
            {:error, :timeout} -> "timed out waiting for the hub"
            {:error, reason} -> :inet.format_error(reason)
            :unexpected_reply -> "unexpected reply from the listener"
            why when is_binary(why) -> "socket path too long; use a shorter HUB_HOME"
          end

        IO.puts(:stderr, "hubd: hub not ready at #{socket}: #{why}")
        1
    end
  end

  # Unlike an attach, a zero-line tail takes no identity and never consumes an inbox item.
  # Its greeting comes after the first ledger read, including on hubs older than this CLI.
  defp probe_hub(path) do
    timeout = 2_000
    opts = [:binary, packet: :line, active: false, packet_size: 16_384, send_timeout: timeout]

    with {:ok, sock} <- :gen_tcp.connect({:local, path}, 0, opts, timeout) do
      try do
        with :ok <- :gen_tcp.send(sock, ~s({"type":"tail","n":0,"follow":false}\n)),
             {:ok, line} <- :gen_tcp.recv(sock, 0, timeout) do
          case String.ends_with?(line, "\n") && JSON.decode(line) do
            {:ok, %{"type" => "tail_welcome", "last_id" => id}} when is_integer(id) and id >= 0 ->
              :ok

            _ ->
              :unexpected_reply
          end
        end
      after
        :gen_tcp.close(sock)
      end
    end
  end

  # Each migration runs in its own transaction: one that fails is rolled back, and those
  # before it stay. Which ones those are is read back from the database, not assumed.
  # `way`: `backup/4`'s, nil for a new database.
  defp run_or_say(repo, pid, paths, db, build, pending, way) do
    Ecto.Migrator.run(repo, paths, :up, all: true, dynamic_repo: pid, log: way != nil && :info)
    :ok
  rescue
    e -> {:error, failed_line(repo, paths, db, build, pending, way, e)}
  end

  # The failing migration is the first pending one still down. When the database cannot be
  # read back, or none is (what failed came after them), the line says what is known.
  defp failed_line(repo, paths, db, build, pending, way, e) do
    statuses =
      try do
        Ecto.Migrator.migrations(repo, paths)
      rescue
        _ -> nil
      end

    case statuses &&
           Enum.split_with(Enum.sort(pending), &(&1 not in for({:down, v, _} <- statuses, do: v))) do
      {done, [failed | _]} ->
        # as it was: a version from before may go on, and no copy is the only one. Not after a
        # lock: another start may be at these migrations
        if done == [] and match?({:clean, _}, way) and not (why(e) =~ ~r/busy|locked|timeout/i),
          do: File.rm(db <> ".upgrading")

        name = Enum.find_value(statuses, fn {_, v, n} -> v == failed && n end)
        line("migration #{failed} (#{name}) of #{build} failed", db, done, way, e)

      {done, []} ->
        line("migrating #{db} for #{build} failed after its migrations ran", db, done, way, e)

      nil ->
        "migrating #{db} for #{build} failed: #{why(e)}; what was applied could not be read " <>
          "back#{if way, do: "; #{snapshot(way, db)}"}."
    end
  end

  # a file error's reason alone: with a long path before it, the cut below would lose it
  defp why(%error{reason: reason}) when error in [File.Error, File.RenameError, File.LinkError],
    do: reason |> :file.format_error() |> to_string()

  defp why(e),
    do:
      e
      |> Exception.message()
      |> String.split("\n", trim: true)
      |> List.first("")
      |> String.slice(0, 200)

  defp line(what, db, done, way, e) do
    changed =
      case done do
        [] -> "nothing in the database was changed"
        _ -> "migration(s) #{Enum.join(done, ", ")} were applied"
      end

    back =
      case {way, done} do
        {nil, _} ->
          "no migration had run on it before: remove #{db} (with its -wal and -shm) to start over"

        # not "the version before can": an upgrade by hand may have stopped half way before this
        {{:clean, copy}, []} ->
          "a version that could start on it before still can; a copy from before is #{copy}"

        {{:clean, copy}, _} ->
          "to run the previous version again, move #{db} and its -wal and -shm to another " <>
            "folder, copy #{copy} to #{db}, then start that version. The copy is the database " <>
            "as it was just before this start, with all its calls. If that version refuses it, " <>
            "an earlier upgrade had already changed it: look at #{db}.*.bak or #{db}.before-*"

        _ ->
          snapshot(way, db)
      end

    "#{what}: #{why(e)}; #{changed}; #{back}."
  end

  defp snapshot({how, copy}, db) do
    earlier =
      case how do
        {:retry, path} -> "; earlier candidate: #{path}"
        {:late, path} -> "; the earlier copy at #{path} is gone or was replaced"
        :unsure -> "; look for earlier copies at #{db}.*.bak or #{db}.before-*"
        :clean -> ""
      end

    "snapshot before this start: #{copy}#{earlier}. " <>
      "Restore only a copy that has your calls and opens with the older version. " <>
      "Move #{db} and its -wal and -shm to another folder before restoring"
  end

  # The build that last ran the database, as a file-name part; else its newest migration.
  defp from(db, statuses) do
    with {:ok, build} <- read_record(db <> ".build"),
         name when is_binary(name) <- name_of(build) do
      name
    else
      _ -> schema(statuses)
    end
  end

  defp name_of(build) do
    with [_, version, commit] <-
           Regex.run(~r/\Aagent-hub (\S+) \(commit ([0-9a-f]{7})/, String.trim(build)),
         name = "#{version}-#{commit}",
         true <- ours?(name) do
      name
    else
      _ -> nil
    end
  end

  # Known migrations do not prove which ledger a copy belongs to, even with only one match.
  defp way_back(db, build, statuses) do
    known = for {_, version, name} <- statuses, name != @missing, do: version

    mine =
      for path <- copies_of(db, name_of(build)),
          {:ok, rows} <- [rows_in(path)],
          versions(rows) -- known == [],
          do: path

    candidates =
      case mine do
        [] -> "Look for copies from before the upgrade at #{db}.*.bak or #{db}.before-*"
        _ -> "Rollback candidates: " <> Enum.map_join(mine, "; ", &"#{&1}, made #{made(&1)}")
      end

    "#{candidates}. To go back to before the upgrade on this version, first check that the " <>
      "copy holds the calls you expect. It may be from another ledger and omits calls made " <>
      "after its copy time. Move #{db} and its -wal and -shm to another folder, copy the " <>
      "chosen file to #{db}, then start this version again"
  end

  # The copies named for a build, the newest first.
  defp copies_of(_db, nil), do: []

  defp copies_of(db, name) do
    for file <- beside(db),
        String.starts_with?(file, "#{Path.basename(db)}.#{name}."),
        String.ends_with?(file, ".bak"),
        path = Path.join(Path.dirname(db), file),
        File.regular?(path) do
      path
    end
    |> Enum.sort_by(&{mtime(&1), &1}, :desc)
  end

  # listed, not globbed: the data directory's path may hold glob characters
  defp beside(db) do
    case db |> Path.dirname() |> File.ls() do
      {:ok, files} -> files
      {:error, _} -> []
    end
  end

  defp schema(statuses) do
    newest =
      statuses
      |> Enum.filter(&match?({:up, _, _}, &1))
      |> Enum.map(&elem(&1, 1))
      |> Enum.max(fn -> 0 end)

    "schema-#{newest}"
  end

  # The names `from/2` gives, with the time a copy got when it was moved.
  defp ours?(from),
    do:
      Regex.match?(
        ~r/\A(schema-\d+|\d[A-Za-z0-9.+_]*(-[A-Za-z0-9.+_]+)*-[0-9a-f]{7})(\.\d{8}-\d{6}(-\d+)?)?\z/,
        from
      )

  @doc false
  def backup_name?(file),
    do: copy_of?("hub.db", String.replace_suffix(file, ".unfinished.bak", ".bak"))

  defp copy_of?(db, file) do
    base = Path.basename(db) <> "."

    String.starts_with?(file, base) and String.ends_with?(file, ".bak") and
      ours?(file |> String.replace_prefix(base, "") |> String.replace_suffix(".bak", ""))
  end

  # `{:ok, {way, copy}, earlier}`: the snapshot at this start and migrations already applied.
  # `way` says what we know of an earlier attempt: none recorded (:clean), a marked copy
  # ({:retry, path}), a missing or replaced one ({:late, path}), or :unsure.
  defp backup(repo, db, build, statuses) do
    %{rows: rows} = fresh = unmarked(repo, db)
    dest = "#{db}.#{from(db, statuses)}.bak"
    # a name that says what it holds, whichever build made it
    by_schema = "#{db}.#{schema(statuses)}.bak"

    case marker(db) do
      :none ->
        copy(repo, db, build, dest, fresh, [])

      {:error, reason} ->
        Logger.warning(
          "hubd: #{db}.upgrading cannot be read (#{reason}), so it is not known whether an " <>
            "upgrade stopped half way"
        )

        as_it_is(repo, db, build, fresh, by_schema, rows, [], :unsure)

      {:ok, marked} ->
        case state(marked, rows, db) do
          :halfway -> go_on(repo, db, build, marked, by_schema, rows)
          :over -> copy(repo, db, build, dest, fresh, [])
          :apart -> copy(repo, db, build, dest, fresh, copies(marked))
          :later -> later(repo, db, build, marked, by_schema, fresh)
          :unsure -> as_it_is(repo, db, build, marked, by_schema, rows, copies(marked), :unsure)
        end
    end
  rescue
    e in NotKept ->
      {:error,
       "the database #{db} was not migrated for #{build}, and nothing in it was changed: " <>
         "#{Exception.message(e)}, then #{again()}."}

    e in [
      DBConnection.ConnectionError,
      Exqlite.Error,
      File.Error,
      File.RenameError,
      File.LinkError
    ] ->
      {:error,
       "the database #{db} was not migrated for #{build}, as no copy of it could be made " <>
         "ready first: #{why(e)}; nothing in it was changed. If the disk is full, free some space " <>
         "(#{room(db)}); then #{again()}. A version that could start on it before still can."}
  end

  # A clean copy. `apart`: copies that may be of another ledger or state than the database.
  defp copy(repo, db, build, dest, fresh, apart) do
    aside(dest)
    announce(db, dest)
    # not inside the call: Logger skips its argument when info lines are off
    said = vacuum_into!(repo, db, dest, fresh.rows, dest in apart)
    Logger.info("hubd: " <> said)
    Enum.each(apart -- [dest], &leave_out!/1)
    with :ok <- mark(db, build, %{fresh | copy: dest}), do: {:ok, {:clean, dest}, []}
  end

  # What a marker says of the database now. The time is taken before the look: what another
  # start applies after it is then never older than the marker, however long the copy takes.
  defp unmarked(repo, db) do
    at = now()
    %{copy: nil, late: nil, at: at, build: recorded(db), rows: rows_of(repo)}
  end

  defp later(repo, db, build, marked, dest, fresh) do
    # before the marker is written anew: a start that ends in between finds them named still
    Enum.each(copies(marked) -- [dest], &leave_out!/1)
    as_it_is(repo, db, build, fresh, dest, fresh.rows, copies(marked), :unsure)
  end

  # A copy of a database that may hold a part of an upgrade: kept, and not called clean.
  defp as_it_is(repo, db, build, marked, dest, rows, apart, way) do
    # An out-of-order migration doesn't advance the highest version. Leave the clean
    # name alone and compare subsequent retries against the same dated snapshot.
    dest =
      if dest == marked.copy do
        prefix = String.replace_suffix(dest, ".bak", ".")

        if marked.late != dest and String.starts_with?(marked.late || "", prefix),
          do: marked.late,
          else: free(prefix <> made(db, "%Y%m%d-%H%M%S"), ".bak")
      else
        dest
      end

    aside(dest)
    announce(db, dest)
    said = vacuum_into!(repo, db, dest, rows, dest in apart)
    Logger.info("hubd: " <> said)

    with :ok <- mark(db, build, %{marked | late: dest}),
         do: {:ok, {way, dest}, versions(rows -- marked.rows)}
  end

  defp aside(dest) do
    with true <- there?(dest), {:error, reason} <- rows_in(dest), do: set_aside!(dest, reason)
  end

  defp announce(db, dest) do
    Logger.info(
      "hubd: copying the database (up to #{megabytes(db)} MB) to #{dest} before migrating; " <>
        "the hub is up once that is done"
    )
  end

  # The database holds migrations of an upgrade that has not finished.
  defp go_on(repo, db, build, marked, by_schema, rows) do
    case there?(marked.copy) && rows_in(marked.copy) do
      {:ok, found} when found == marked.rows ->
        # A clone can share every marked migration and still have different calls.
        Logger.info("hubd: kept the earlier candidate #{marked.copy} after an unfinished upgrade")
        as_it_is(repo, db, build, marked, by_schema, rows, copies(marked), {:retry, marked.copy})

      {:error, reason} ->
        {:error,
         "the database #{db} was not migrated for #{build}: #{marked.copy}, the copy from before " <>
           "an upgrade that did not finish, cannot be read (#{reason}); nothing in the database " <>
           "was changed. Move that file somewhere else and keep it, then #{again()}."}

      # moved away, or another copy in its place
      other ->
        Logger.warning(
          "hubd: #{marked.copy}, the copy from before an upgrade that did not finish, is gone " <>
            "or was replaced"
        )

        if other, do: leave_out!(marked.copy)
        as_it_is(repo, db, build, marked, by_schema, rows, copies(marked), {:late, marked.copy})
    end
  end

  # Whose marker it is. A database keeps its rows of schema_migrations, each with the time it
  # was applied. `:apart`: another ledger, or a state from before the upgrade (put back, and
  # maybe not from the marked copy). `:later`: one of these too, with migrations more than the
  # marker has, so it may not be one the version before starts on. `:over`: a hub has run on the
  # database since, one that knows no marker (a build record that is gone does not say so).
  # `:unsure`: no clean copy is known.
  defp state(marked, rows, db) do
    since = rows -- marked.rows

    cond do
      not went_on?(marked, rows) and versions(rows) -- versions(marked.rows) != [] -> :later
      not went_on?(marked, rows) -> :apart
      marked.copy != nil and since == [] -> :apart
      recorded(db) not in ["-", marked.build] -> :over
      marked.copy == nil -> :unsure
      true -> :halfway
    end
  end

  # What it has more than the marker says was applied after that was written. Older ones are not
  # the upgrade's: a later state put back (or a clock that moved).
  defp went_on?(marked, rows) do
    marked.rows -- rows == [] and
      Enum.all?(rows -- marked.rows, fn {_, at} -> at >= marked.at end)
  end

  defp copies(marked), do: Enum.reject([marked.copy, marked.late], &is_nil/1)

  # the build record's line, "-" without one
  defp recorded(db) do
    with {:ok, text} <- read_record(db <> ".build"),
         [build | _] <- String.split(text, "\n", trim: true) do
      build
    else
      _ -> "-"
    end
  end

  # `hub.db.upgrading`: the earlier candidate and what the database was then.
  # Written before the first migration of an upgrade, gone once they have all worked. Without it
  # nothing is migrated. A line each: the clean copy's name ("-": not known); a copy made since
  # ("-": none); the time (UTC, as Ecto's rows have it); the build recorded then; and each
  # migration applied then, its version and time.
  defp mark(db, build, marked) do
    [copy, late] = for path <- [marked.copy, marked.late], do: Path.basename(path || "-")
    applied = Enum.map(marked.rows, fn {version, time} -> "#{version} #{time}" end)
    text = Enum.map_join([copy, late, marked.at, marked.build | applied], &(&1 <> "\n"))
    write_record!(db <> ".upgrading", text)
  rescue
    e in [File.Error, File.RenameError] ->
      {:error,
       "the database #{db} was not migrated for #{build}: #{db}.upgrading, which records the " <>
         "upgrade, could not be written (#{why(e)}); nothing in the database was changed. " <>
         "If something else has that name, move it away; if the disk is full, free some space; " <>
         "then #{again()}."}
  end

  defp now, do: NaiveDateTime.utc_now(:second) |> NaiveDateTime.to_iso8601()

  defp marker(db) do
    with {:ok, text} <- read_record(db <> ".upgrading"),
         [copy, late, at, build | [_ | _] = applied] <- String.split(text, "\n", trim: true),
         true <- Enum.all?([copy, late], &(&1 == "-" or copy_of?(db, &1))),
         {:ok, _} <- NaiveDateTime.from_iso8601(at),
         rows = Enum.map(applied, &marked_row/1),
         false <- nil in rows do
      [copy, late] =
        for name <- [copy, late], do: if(name != "-", do: Path.join(Path.dirname(db), name))

      {:ok, %{copy: copy, late: late, at: at, build: build, rows: rows}}
    else
      {:error, :enoent} -> :none
      {:error, reason} when reason != :invalid_format -> {:error, :file.format_error(reason)}
      _ -> {:error, "not as the hub writes it"}
    end
  end

  defp marked_row(line) do
    with [version, time] <- String.split(line, " ", parts: 2),
         {version, ""} <- Integer.parse(version) do
      {version, time}
    else
      _ -> nil
    end
  end

  # Left there, the marker would make the next upgrade take this one's copy for the clean one.
  # Its copies get their own names first, unless the database (`rows`: what it has) went on from
  # them: they may be the only ones of what was there before a person replaced it. One that
  # cannot be read stays, as a later version may write it in another form.
  defp finished(db, build, rows) do
    path = db <> ".upgrading"

    case marker(db) do
      :none ->
        :ok

      {:ok, marked} ->
        rows = rows.()

        if not went_on?(marked, rows) or rows -- marked.rows == [],
          do: Enum.each(copies(marked), &leave_out!/1)

        unmark(path, build)

      {:error, reason} ->
        Logger.warning(
          "hubd: #{path} cannot be read (#{reason}) and stays: a newer version may have written " <>
            "it, for an upgrade that stopped half way. The next upgrade that migrates replaces it"
        )
    end
  rescue
    e in NotKept ->
      {:error,
       "#{Exception.message(e)}, then #{again()}. The database itself is ready for #{build}."}

    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      {:error,
       "what #{db} has applied could not be read (#{why(e)}), so #{db}.upgrading stays. The " <>
         "database itself is ready for #{build}; #{again()}."}
  end

  defp unmark(path, build) do
    case File.rm(path) do
      gone when gone in [:ok, {:error, :enoent}] ->
        :ok

      {:error, reason} ->
        {:error,
         "#{path} could not be removed (#{reason}). The database itself is ready for #{build}. " <>
           "Remove it, then #{again()}."}
    end
  end

  # A distinct name for a copy that may be the only one of its ledger.
  defp leave_out!(path) do
    if there?(path) do
      moved = unfinished(path)
      move!(path, moved)

      Logger.warning(
        "hubd: #{path}, a copy from an upgrade that never finished, may be the only one of its " <>
          "ledger: it is kept as #{moved}, and the hub never removes it. Delete it once you know " <>
          "that you do not need it"
      )
    end
  rescue
    e in [File.Error, File.RenameError, File.LinkError] ->
      reraise NotKept, [path: path, reason: why(e)], __STACKTRACE__
  end

  defp unfinished(path), do: dated(path, ".unfinished.bak")

  defp dated(path, suffix) do
    base = String.replace(path, ~r/(\.\d{8}-\d{6}(-\d+)?)?\.bak\z/, "")
    free(base <> made(path, ".%Y%m%d-%H%M%S"), suffix)
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> stat.mtime
      {:error, _} -> 0
    end
  end

  defp there?(path), do: match?({:ok, _}, File.lstat(path))

  # What a database has applied: `{version, time}` for each migration, by version.
  @applied "SELECT version, inserted_at FROM schema_migrations ORDER BY version"

  defp rows_of(repo), do: rows(repo.query!(@applied).rows)

  defp rows_in(path) do
    with {:ok, conn} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with {:ok, statement} <- Sqlite3.prepare(conn, @applied),
             {:ok, rows} <- Sqlite3.fetch_all(conn, statement),
             :ok <- Sqlite3.release(conn, statement),
             do: {:ok, rows(rows)}
      after
        Sqlite3.close(conn)
      end
    end
  end

  defp rows(rows), do: for([version, time] <- rows, do: {version, time || "-"})
  defp versions(rows), do: Enum.map(rows, &elem(&1, 0))

  # Not a copy the hub can go back to, and not the hub's to remove: moved out of the way.
  defp set_aside!(path, reason) do
    aside = free("#{path}.unreadable-#{System.os_time(:second)}", "")
    # Reserve the name before renaming over it. Linking then unlinking the source risks
    # removing a fresh copy another start put there between the two operations.
    regular? = File.lstat!(path).type == :regular
    if regular?, do: File.write!(aside, "", [:exclusive])

    try do
      File.rename!(path, aside)
    rescue
      e in File.RenameError ->
        if regular?, do: File.rm(aside)
        reraise e, __STACKTRACE__
    end

    Logger.warning("hubd: #{path} cannot be read as a copy (#{reason}): moved to #{aside}")
  end

  # A name nothing has yet: BASE, BASE-2 and so on, before SUFFIX.
  defp free(base, suffix) do
    [base]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{base}-#{&1}"))
    |> Stream.map(&(&1 <> suffix))
    |> Enum.find(&(not there?(&1)))
  end

  defp made(path, format \\ "%Y-%m-%d %H:%M") do
    File.stat!(path, time: :local).mtime
    |> NaiveDateTime.from_erl!()
    |> Calendar.strftime(format)
  end

  defp room(db) do
    # not while one of them is the clean copy of an unfinished upgrade
    spare? = marker(db) == :none and Enum.any?(beside(db), &copy_of?(db, &1))

    "the copy an upgrade makes needs up to #{megabytes(db)} MB beside the database" <>
      if(spare?, do: "; older copies, #{db}.*.bak, can go to another disk", else: "")
  end

  # The copy is at most as large as the database with its -wal.
  defp megabytes(db) do
    bytes =
      for path <- [db, db <> "-wal"], {:ok, %File.Stat{size: size}} <- [File.stat(path)], do: size

    ceil(Enum.sum(bytes) / 1_000_000)
  end

  # What a person runs once the cause is gone: nothing starts the hub again by itself.
  defp again do
    root = root()

    cond do
      Hub.Programs.service() == "homebrew" -> "run `brew services restart agent-hub`"
      root -> "run #{Hub.Setup.release_start_command(root, System.user_home())}"
      true -> "start the hub again"
    end
  end

  # Made in a fresh 0700 directory, looked into, then put in place: nobody else can open it
  # meanwhile. No time limit of the repo's: a large ledger on a slow disk takes longer. Gives
  # what the log says.
  defp vacuum_into!(repo, db, dest, rows, apart?) do
    tmp =
      Path.join(Path.dirname(db), ".backup-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))

    File.mkdir!(tmp)

    try do
      File.chmod!(tmp, 0o700)
      copy = Path.join(tmp, "db")
      repo.query!("VACUUM INTO ?", [copy], timeout: :infinity)
      check!(copy, rows)
      File.chmod!(copy, 0o600)
      place!(copy, dest, apart?)
    after
      File.rm_rf!(tmp)
    end
  end

  # It opens, and holds the migrations the database had when this start looked: another start
  # may have migrated it since.
  defp check!(copy, applied) do
    case rows_in(copy) do
      {:ok, ^applied} ->
        :ok

      {:ok, _} ->
        raise Exqlite.Error,
          message: "the database was migrated meanwhile (is another hub starting on it?)"

      {:error, reason} ->
        raise Exqlite.Error, message: "the new copy cannot be read: #{reason}"
    end
  end

  # No ledger copy is ever overwritten: the one there moves to a name with its time, and a link
  # (unlike a rename) never replaces what is there. An upgrade tried again and again on a
  # database that did not change makes the same copy each time: one of them is enough.
  defp place!(copy, dest, apart?) do
    cond do
      not there?(dest) ->
        File.ln!(copy, dest)
        "copied the database to #{dest} before migrating"

      same?(copy, dest) ->
        "the copy of #{made(dest)}, #{dest}, is still the same as the database: no new one is kept"

      apart? ->
        leave_out!(dest)
        File.ln!(copy, dest)
        "copied the database to #{dest} before migrating"

      true ->
        moved = dated(dest, ".bak")
        move!(dest, moved)
        File.ln!(copy, dest)

        "copied the database to #{dest} before migrating (the one of #{made(moved)} is now " <>
          "#{Path.basename(moved)})"
    end
  end

  # Linked, then removed: a rename would replace what another start has just put there. A link a
  # person made is moved itself.
  defp move!(from, to) do
    if File.lstat!(from).type == :symlink do
      File.rename!(from, to)
    else
      File.ln!(from, to)
      File.rm!(from)
    end
  end

  # One that cannot be read to its end is not the same: it is moved, and the upgrade goes on.
  # A copy put back and copied again differs only in the counters of SQLite's header.
  defp same?(a, b) do
    File.stat!(a).size == File.stat!(b).size and
      [File.stream!(a, 1_048_576), File.stream!(b, 1_048_576)]
      |> Stream.zip()
      |> Stream.with_index()
      |> Enum.all?(fn {{x, y}, n} -> x == y or (n == 0 and uncounted(x) == uncounted(y)) end)
  rescue
    _ in [File.Error, IO.StreamError] -> false
  end

  # without the change counter, the schema cookie, and the counter and SQLite version of the
  # last write (bytes 24, 40, 92 and 96, 4 each: sqlite.org/fileformat2.html)
  defp uncounted(
         <<a::binary-size(24), _::32, b::binary-size(12), _::32, c::binary-size(48), _::64,
           rest::binary>>
       ),
       do: {a, b, c, rest}

  defp uncounted(short), do: short

  # Written when it changes: a start with nothing new writes nothing. It only names the next
  # copy, so the hub starts without it (a full disk), but never beside an older build's: that
  # would give the next copy a wrong name.
  defp record_build(db, build, write) do
    path = db <> ".build"
    unless read_record(path) == {:ok, build <> "\n"}, do: write.(path, build <> "\n")
    :ok
  rescue
    e in [File.Error, File.RenameError] -> unrecorded(db <> ".build", build, e)
  end

  defp unrecorded(path, build, e) do
    case File.rm(path) do
      gone when gone in [:ok, {:error, :enoent}] ->
        Logger.warning(
          "hubd: could not write #{path} (#{why(e)}); the next start tries again, and until " <>
            "then a copy before an upgrade is named by the database's schema"
        )

      {:error, reason} ->
        {:error,
         "#{path} could neither be written for #{build} (#{why(e)}) nor removed (#{reason}). " <>
           "The database itself is ready for this version. Put that right, then #{again()}."}
    end
  end

  @doc false
  def read_record(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, links: 1, mode: m}} when Bitwise.band(m, 0o022) == 0 ->
        File.read(path)

      {:ok, _} ->
        {:error, :einval}

      error ->
        error
    end
  end

  # Both release records are generated files. Replace the entry, never write or chmod its target.
  @doc false
  def write_record!(path, text) do
    dir =
      Path.join(
        Path.dirname(path),
        ".hub-record-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(dir)

    try do
      File.chmod!(dir, 0o700)
      file = Path.join(dir, "record")
      # on the disk before it has its name: a marker must not be empty after a power cut
      File.write!(file, text, [:exclusive, :sync])
      File.chmod!(file, 0o600)
      File.rename!(file, path)
    after
      File.rm_rf!(dir)
    end
  end

  @doc """
  Make the SQLite database at `db` 0600, with its `-wal`, `-shm` and `-journal` files when
  present (an earlier start may have left them with the umask's mode; new ones get the main
  file's mode from SQLite). A missing database is created empty, which SQLite opens as a new
  database: inside a fresh 0700 directory, then hard-linked into place, so nobody else can
  open it before it is 0600. Only plain files with one link are chmodded; a symlink or hard
  link planted at one of these paths stops migrate instead. A `-wal`, `-shm` or `-journal`
  file with no link left is being removed by SQLite as a connection closes: it counts as gone.
  `lstat` is a seam for tests.
  """
  @spec private_db!(Path.t(), (Path.t() -> {:ok, File.Stat.t()} | {:error, atom()})) :: :ok
  def private_db!(db, lstat \\ &File.lstat/1) do
    unless File.exists?(db), do: create_private!(db)
    chmod_private!(db, lstat.(db), false)

    Enum.each(
      [db <> "-wal", db <> "-shm", db <> "-journal"],
      &chmod_private!(&1, lstat.(&1), true)
    )
  end

  defp create_private!(db) do
    tmp = Path.join(Path.dirname(db), ".new-db-#{System.unique_integer([:positive])}")
    File.mkdir!(tmp)

    try do
      File.chmod!(tmp, 0o700)
      file = Path.join(tmp, "db")
      File.write!(file, "", [:exclusive])
      File.chmod!(file, 0o600)

      # A hard link never replaces an existing file: if another process created the
      # database meanwhile, theirs stays and is chmodded next.
      case File.ln(file, db) do
        :ok ->
          :ok

        {:error, :eexist} ->
          :ok

        {:error, reason} ->
          raise File.LinkError, reason: reason, action: "link", existing: file, new: db
      end
    after
      File.rm_rf!(tmp)
    end
  end

  defp chmod_private!(path, lstat, sidecar?) do
    case lstat do
      {:ok, %File.Stat{type: :regular, links: 1}} ->
        chmod_present!(path)

      # SQLite unlinking it as its connection closes (just after migrate stops its repo)
      {:ok, %File.Stat{type: :regular, links: 0}} when sidecar? ->
        :ok

      {:ok, %File.Stat{type: type, links: links}} ->
        raise File.Error,
          reason: :eperm,
          action: "make private (not a plain file: #{type}, #{links} links)",
          path: path

      # -wal/-shm come and go with the hub's connections.
      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        raise File.Error, reason: reason, action: "check", path: path
    end
  end

  # Gone between the check and the chmod (a connection closing): nothing left to protect.
  defp chmod_present!(path) do
    case File.chmod(path, 0o600) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "change mode for", path: path
    end
  end

  @doc """
  Create `dir` and any missing parents 0700. A directory that already exists is left as it
  is: only what this creates is chmodded (the hub's rule for its socket directory, Hub.Socket).
  """
  @spec mkdir_private!(Path.t()) :: :ok
  def mkdir_private!(dir) do
    dir = Path.expand(dir)
    # A dangling symlink counts as missing here, and then mkdir_p! raises (:eexist) before
    # anything is chmodded.
    missing = dir |> Stream.iterate(&Path.dirname/1) |> Enum.take_while(&(not File.exists?(&1)))

    File.mkdir_p!(dir)
    Enum.each(missing, &File.chmod!(&1, 0o700))
  end

  @doc """
  This release's root, or nil when not running as a release. RELEASE_ROOT alone is not
  enough: processes the hub starts inherit it (config/runtime.exs makes the same check).
  """
  @spec root() :: String.t() | nil
  def root do
    root = System.get_env("RELEASE_ROOT")

    if root not in [nil, ""] and Path.expand(root) == to_string(:code.root_dir()),
      do: Path.expand(root)
  end
end
