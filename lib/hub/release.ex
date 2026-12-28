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

  @backups 2
  @missing "** FILE NOT FOUND **"

  @doc """
  Run pending migrations for every repo, creating the database's directory if needed. On a
  first install that directory is the data directory (HUB_HOME, else the user-data
  directory): it is created 0700. The database itself is made 0600 as well (it holds run
  prompts, answers and call bodies), since a data directory made by hand may be readable by
  others: created empty 0600 before the first migration, and chmodded again afterwards.
  """
  @spec migrate() :: :ok
  def migrate do
    Application.load(:hub)

    for repo <- Application.fetch_env!(:hub, :ecto_repos) do
      db = repo.config() |> Keyword.fetch!(:database)
      db |> Path.dirname() |> mkdir_private!()
      private_db!(db)
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
      private_db!(db)
    end

    :ok
  end

  @doc """
  Migrate the database when a release hub starts, before the app's own users of it start.

  - Nothing pending: nothing is copied or written, nothing is said.
  - Pending migrations: first one consistent copy of the database beside it (SQLite
    `VACUUM INTO`, 0600), named by the build that last ran it
    (`hub.db.0.2.0-e6a6777.bak`; `schema-<newest migration>` before that was
    recorded). An older copy of that name is never overwritten: it moves to a name with its
    time (`hub.db.0.2.0-e6a6777.20261228-181101.bak`). After an attempt that stopped half way
    the older one is the clean copy: it stays, and none is made (`hub.db.upgrading` names it
    until an attempt has worked). Then the migrations run; once they have worked, only the
    newest #{@backups} such copies are kept (the one to go back to and the one before), and one
    line names those removed. The copy is logged too: a line before it is made and one naming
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
  - Only copies named as above are pruned; any other `hub.db.*.bak` is left alone.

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

    with :ok <- openable(db, build),
         :ok <- migrate_as(repo, db, build, paths) do
      private_db!(db)
      record_build(db, build, opts[:write_record] || (&write_record!/2))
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

  defp migrate_as(repo, db, build, paths) do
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

      cond do
        unknown != [] ->
          {:error,
           "the database #{db} has migration(s) #{Enum.join(unknown, ", ")} that this build " <>
             "(#{build}) does not have. If a newer version used it, start that version again, " <>
             "or #{way_back(db, build)}. If it is a database of " <>
             "chief from before the hub was a project of its own, bring its ledger into a " <>
             "new one instead: move its data folder (#{Path.dirname(db)}) aside, then run " <>
             "`hub import-ledger --from DIR` with DIR that folder, before this hub starts."}

        pending == [] ->
          finished(db, build)

        # a new database: nothing in it to keep, and one line instead of every migration's
        not Enum.any?(statuses, &match?({:up, _, _}, &1)) ->
          with :ok <- run_or_say(repo, pid, paths, db, build, pending, nil),
               # one left by the database that was here before
               :ok <- finished(db, build),
               do: Logger.info("hubd: created the database at #{db}")

        true ->
          applied = for {:up, version, _} <- statuses, do: version

          # older copies go only once the migration has worked: until then they may be
          # the way back
          with {:ok, copy, earlier} <- backup(repo, db, build, from(db, statuses), applied),
               :ok <- run_or_say(repo, pid, paths, db, build, earlier ++ pending, copy),
               :ok <- finished(db, build),
               do: prune_copies(db, copy)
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
  defp run_or_say(repo, pid, paths, db, build, pending, copy) do
    Ecto.Migrator.run(repo, paths, :up, all: true, dynamic_repo: pid, log: copy != nil && :info)
    :ok
  rescue
    e -> {:error, failed_line(repo, paths, db, build, pending, copy, e)}
  end

  # The failing migration is the first pending one still down. When the database cannot be
  # read back, or none is (what failed came after them), the line says what is known.
  defp failed_line(repo, paths, db, build, pending, copy, e) do
    statuses =
      try do
        Ecto.Migrator.migrations(repo, paths)
      rescue
        _ -> nil
      end

    case statuses &&
           Enum.split_with(Enum.sort(pending), &(&1 not in for({:down, v, _} <- statuses, do: v))) do
      {done, [failed | _]} ->
        name = Enum.find_value(statuses, fn {_, v, n} -> v == failed && n end)
        line("migration #{failed} (#{name}) of #{build} failed", db, done, copy, e)

      {done, []} ->
        line("migrating #{db} for #{build} failed after its migrations ran", db, done, copy, e)

      nil ->
        "migrating #{db} for #{build} failed: #{why(e)}; what was applied could not be read " <>
          "back#{if copy, do: "; the copy from before is #{copy}", else: ""}."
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

  defp line(what, db, done, copy, e) do
    changed =
      case done do
        [] -> "nothing in the database was changed"
        _ -> "migration(s) #{Enum.join(done, ", ")} were applied"
      end

    back =
      cond do
        copy == nil ->
          "no migration had run on it before: remove #{db} (with its -wal and -shm) to start over"

        done == [] ->
          "the version before can be started again; a copy from before is #{copy}"

        true ->
          "to start the version before again, first put back the copy from before, #{copy}, " <>
            "as #{db} (and remove its -wal and -shm)"
      end

    "#{what}: #{why(e)}; #{changed}; #{back}."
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

  # For a build older than the database: its own copy when there is one, since another of them
  # may be older still.
  defp way_back(db, build) do
    name = name_of(build)
    copy = "#{db}.#{name}.bak"

    if(name && File.regular?(copy),
      do:
        "put back the copy from before the upgrade, #{copy}, made #{made(copy)} (nothing later is in it),",
      else: "restore a copy from before the upgrade (one of #{db}.*.bak)"
    ) <> " as #{db} (and remove its -wal and -shm)"
  end

  defp schema(statuses) do
    newest =
      statuses
      |> Enum.filter(&match?({:up, _, _}, &1))
      |> Enum.map(&elem(&1, 1))
      |> Enum.max(fn -> 0 end)

    "schema-#{newest}"
  end

  # The names `from/2` gives, with the time a copy got when it was moved, and only those, are
  # pruned: another copy beside the database (a person's own `hub.db.mine.bak`) is never
  # counted or removed.
  defp ours?(from),
    do:
      Regex.match?(
        ~r/\A(schema-\d+|\d[A-Za-z0-9.+_]*(-[A-Za-z0-9.+_]+)*-[0-9a-f]{7})(\.\d{8}-\d{6}(-\d+)?)?\z/,
        from
      )

  defp copy_of?(db, file) do
    base = Path.basename(db) <> "."

    String.starts_with?(file, base) and String.ends_with?(file, ".bak") and
      ours?(file |> String.replace_prefix(base, "") |> String.replace_suffix(".bak", ""))
  end

  # The copy to go back to, made now unless an attempt stopped half way: `hub.db.upgrading` then
  # names the clean one, from before it, and the database has migrations that one lacks (no hub
  # has run on it since: the build before refuses it, this one had not started). With it come
  # those migrations: the version before starts only on the copy then.
  defp backup(repo, db, build, from, applied) do
    marked = marked_copy(db)

    case marked && look(marked, applied) do
      {:clean, since} ->
        keep(marked, since)

      {:unreadable, reason} ->
        {:error,
         "the database #{db} was not migrated for #{build}: #{marked}, the copy from before an " <>
           "upgrade that did not finish, cannot be read (#{reason}); nothing in the database was " <>
           "changed. Move that file somewhere else and keep it, then #{again()}."}

      _ ->
        copy(repo, db, "#{db}.#{from}.bak", applied)
    end
  rescue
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

  defp copy(repo, db, dest, applied) do
    with {:unreadable, reason} <- look(dest, applied), do: set_aside!(dest, reason)

    Logger.info(
      "hubd: copying the database (up to #{megabytes(db)} MB) to #{dest} before migrating; " <>
        "the hub is up once that is done"
    )

    # not inside the call: Logger skips its argument when info lines are off
    said = vacuum_into!(repo, db, dest, applied)
    Logger.info("hubd: " <> said)
    mark!(db, dest)
    {:ok, dest, []}
  end

  defp keep(copy, since) do
    Logger.info(
      "hubd: kept the copy of #{made(copy)}, #{copy}, and made no new one: an upgrade " <>
        "after it stopped half way"
    )

    {:ok, copy, since}
  end

  # Which copy is the one to go back to: written before the first migration of an upgrade, gone
  # once they have all worked. Without it nothing is migrated.
  defp mark!(db, copy) do
    {path, text} = {db <> ".upgrading", Path.basename(copy) <> "\n"}
    unless read_record(path) == {:ok, text}, do: write_record!(path, text)
  end

  defp marked_copy(db) do
    with {:ok, text} <- read_record(db <> ".upgrading"),
         name = String.trim(text),
         true <- copy_of?(db, name) do
      Path.join(Path.dirname(db), name)
    else
      _ -> nil
    end
  end

  # Left there, it would make the next upgrade take this one's copy for the clean one.
  defp finished(db, build) do
    path = db <> ".upgrading"

    case File.rm(path) do
      gone when gone in [:ok, {:error, :enoent}] ->
        :ok

      {:error, reason} ->
        {:error,
         "#{path} could not be removed (#{reason}). The database itself is ready for #{build}. " <>
           "Remove it, then #{again()}."}
    end
  end

  # After a migration that worked: the copies `from/2` names beyond the newest `@backups`
  # (the one made for this start always among them) are removed, and one line names them.
  # Housekeeping only: nothing here stops the start (the migration has been committed).
  defp prune_copies(db, kept) do
    # listed, not globbed: the data directory's path may hold glob characters
    dir = Path.dirname(db)

    removed =
      case File.ls(dir) do
        {:ok, files} -> files
        {:error, _} -> []
      end
      |> Enum.filter(&copy_of?(db, &1))
      |> Enum.map(&Path.join(dir, &1))
      |> Enum.reject(&(Path.basename(&1) == Path.basename(kept)))
      # a file only: a folder or a link of that name is someone else's
      |> Enum.filter(&match?({:ok, %File.Stat{type: :regular}}, File.lstat(&1)))
      # newest first; the name settles copies of the same second
      |> Enum.sort_by(&{mtime(&1), &1}, :desc)
      |> Enum.drop(@backups - 1)
      |> Enum.filter(&(remove_copy(&1) == :ok))

    if removed != [] do
      Logger.info(
        "hubd: removed #{length(removed)} older database " <>
          if(length(removed) == 1, do: "copy", else: "copies") <>
          " (#{@backups} are kept): " <> Enum.map_join(removed, ", ", &Path.basename/1)
      )
    end

    :ok
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> stat.mtime
      {:error, _} -> 0
    end
  end

  # a copy removed meanwhile (by hand) is fine; one that cannot be removed is said and left
  defp remove_copy(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :gone

      {:error, reason} ->
        Logger.warning("hubd: could not remove the older database copy #{path}: #{reason}")
        :kept
    end
  end

  # What is at a copy's name: `:none`, `{:clean, versions}` (it lacks these migrations, which
  # the database has, and has no other), `:other` (any other state of a ledger, maybe of another
  # one: a person can put one back or begin a new one), or `{:unreadable, reason}`.
  defp look(path, applied) do
    with true <- there?(path),
         {:ok, versions} <- versions_in(path) do
      case {applied -- versions, versions -- applied} do
        {[_ | _] = since, []} -> {:clean, since}
        _ -> :other
      end
    else
      false -> :none
      {:error, reason} -> {:unreadable, reason}
    end
  end

  defp there?(path), do: match?({:ok, _}, File.lstat(path))

  defp versions_in(path) do
    with {:ok, conn} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with {:ok, statement} <- Sqlite3.prepare(conn, "SELECT version FROM schema_migrations"),
             {:ok, rows} <- Sqlite3.fetch_all(conn, statement),
             :ok <- Sqlite3.release(conn, statement),
             do: {:ok, List.flatten(rows)}
      after
        Sqlite3.close(conn)
      end
    end
  end

  # Not a copy the hub can go back to, and not the hub's to remove: moved out of the way.
  defp set_aside!(path, reason) do
    aside = free("#{path}.unreadable-#{System.os_time(:second)}", "")
    File.rename!(path, aside)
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

  defp room(db),
    do: "the copy an upgrade makes needs up to #{megabytes(db)} MB beside the database"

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
  defp vacuum_into!(repo, db, dest, applied) do
    tmp =
      Path.join(Path.dirname(db), ".backup-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))

    File.mkdir!(tmp)

    try do
      File.chmod!(tmp, 0o700)
      copy = Path.join(tmp, "db")
      repo.query!("VACUUM INTO ?", [copy], timeout: :infinity)
      check!(copy, applied)
      File.chmod!(copy, 0o600)
      place!(copy, dest)
    after
      File.rm_rf!(tmp)
    end
  end

  # It opens, and holds the migrations the database had when this start looked: another start
  # may have migrated it since.
  defp check!(copy, applied) do
    case versions_in(copy) do
      {:ok, versions} ->
        if Enum.sort(versions) != Enum.sort(applied),
          do:
            raise(Exqlite.Error,
              message: "the database was migrated meanwhile (is another hub starting on it?)"
            )

      {:error, reason} ->
        raise Exqlite.Error, message: "the new copy cannot be read: #{reason}"
    end
  end

  # No ledger copy is ever overwritten: the one there moves to a name with its time, and a link
  # (unlike a rename) never replaces what is there. An upgrade tried again and again on a
  # database that did not change makes the same copy each time: one of them is enough.
  defp place!(copy, dest) do
    cond do
      not there?(dest) ->
        File.ln!(copy, dest)
        "copied the database to #{dest} before migrating"

      same?(copy, dest) ->
        "the copy of #{made(dest)}, #{dest}, is still the same as the database: no new one is kept"

      true ->
        moved = free(String.replace_suffix(dest, ".bak", made(dest, ".%Y%m%d-%H%M%S")), ".bak")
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
  defp same?(a, b) do
    File.stat!(a).size == File.stat!(b).size and
      [File.stream!(a, 1_048_576), File.stream!(b, 1_048_576)]
      |> Stream.zip_with(fn [x, y] -> x == y end)
      |> Enum.all?()
  rescue
    _ in [File.Error, IO.StreamError] -> false
  end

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
      File.write!(file, text, [:exclusive])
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
