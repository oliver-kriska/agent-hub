defmodule Hub.Release do
  @moduledoc """
  Tasks for a built release, where Mix is not available:

      bin/hubd eval "Hub.Release.migrate()"

  A release hub also migrates when it starts (`migrate_at_start/2`, called by
  Hub.Application before anything uses the database), so after an upgrade nobody has to.
  `migrate/0` stays for a first install and by hand.
  """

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
    recorded). Then the migrations run; once they have worked, only the newest #{@backups}
    such copies are kept (this one and the one before), and one line names those removed.
    The copy is logged too: one line naming it, then the migrations' own lines. A new
    database gets one line naming it instead.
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
  names the next copy. Options: `:database`, `:build`, `:migrations` (paths; tests).
  """
  @spec migrate_at_start(module(), keyword()) :: :ok | {:error, String.t()}
  def migrate_at_start(repo \\ Hub.Repo, opts \\ []) do
    db = opts[:database] || Keyword.fetch!(repo.config(), :database)
    build = opts[:build] || Hub.Build.current()
    paths = opts[:migrations] || [Ecto.Migrator.migrations_path(repo)]
    db |> Path.dirname() |> mkdir_private!()
    private_db!(db)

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

    result =
      try do
        statuses = Ecto.Migrator.migrations(repo, paths)
        unknown = for {:up, version, @missing} <- statuses, do: version
        pending = for {:down, version, _} <- statuses, do: version

        cond do
          unknown != [] ->
            {:error,
             "the database #{db} has migration(s) #{Enum.join(unknown, ", ")} that this build " <>
               "(#{build}) does not have. If a newer version used it, start that version again, " <>
               "or restore a copy from before the upgrade (#{db}.*.bak). If it is a database of " <>
               "chief from before the hub was a project of its own, bring its ledger into a " <>
               "new one instead: move its data folder (#{Path.dirname(db)}) aside, then run " <>
               "`hub import-ledger --from DIR` with DIR that folder, before this hub starts."}

          pending == [] ->
            :ok

          # a new database: nothing in it to keep, and one line instead of every migration's
          not Enum.any?(statuses, &match?({:up, _, _}, &1)) ->
            with :ok <- run_or_say(repo, pid, paths, db, build, pending, nil),
                 do: Logger.info("hubd: created the database at #{db}")

          true ->
            copy = backup!(repo, db, from(db, statuses))
            Logger.info("hubd: copied the database to #{copy} before migrating")

            # older copies go only once the migration has worked: until then they may be
            # the way back
            with :ok <- run_or_say(repo, pid, paths, db, build, pending, copy),
                 do: prune_copies(db, copy)
        end
      after
        repo.put_dynamic_repo(previous)
        Supervisor.stop(pid)
      end

    if result == :ok do
      private_db!(db)
      record_build!(db, build)
    end

    result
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

  @doc "`hubd pid` on Linux: ask the kernel which process listens on the configured socket."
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
    case read_record(db <> ".build") do
      {:ok, build} ->
        with [_, version, commit] <-
               Regex.run(~r/\Aagent-hub (\S+) \(commit ([0-9a-f]{7})/, String.trim(build)),
             name = "#{version}-#{commit}",
             true <- ours?(name) do
          name
        else
          _ -> schema(statuses)
        end

      {:error, _} ->
        schema(statuses)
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

  # The names `from/2` gives, and only those, are pruned: another copy beside the database
  # (a person's own `hub.db.mine.bak`) is never counted or removed.
  defp ours?(from),
    do: Regex.match?(~r/\A(schema-\d+|\d[A-Za-z0-9.+_]*(-[A-Za-z0-9.+_]+)*-[0-9a-f]{7})\z/, from)

  # Made in a fresh 0700 directory and renamed into place: nobody else can open it meanwhile.
  # A copy of that name already there was made before an earlier attempt that did not end
  # (a migration that failed half way): it is the clean one and is kept.
  defp backup!(repo, db, from) do
    dest = "#{db}.#{from}.bak"
    unless File.exists?(dest), do: vacuum_into!(repo, db, dest)

    dest
  end

  # After a migration that worked: the copies `from/2` names beyond the newest `@backups`
  # (the one made for this start always among them) are removed, and one line names them.
  # Housekeeping only: nothing here stops the start (the migration has been committed).
  defp prune_copies(db, kept) do
    # listed, not globbed: the data directory's path may hold glob characters
    {dir, base} = {Path.dirname(db), Path.basename(db) <> "."}

    removed =
      case File.ls(dir) do
        {:ok, files} -> files
        {:error, _} -> []
      end
      |> Enum.filter(fn file ->
        String.starts_with?(file, base) and String.ends_with?(file, ".bak") and
          ours?(file |> String.replace_prefix(base, "") |> String.replace_suffix(".bak", ""))
      end)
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

  defp vacuum_into!(repo, db, dest) do
    tmp = Path.join(Path.dirname(db), ".backup-#{System.unique_integer([:positive])}")
    File.mkdir!(tmp)

    try do
      File.chmod!(tmp, 0o700)
      copy = Path.join(tmp, "db")
      repo.query!("VACUUM INTO ?", [copy])
      File.chmod!(copy, 0o600)
      File.rename!(copy, dest)
    after
      File.rm_rf!(tmp)
    end
  end

  # Written when it changes: a start with nothing new writes nothing.
  defp record_build!(db, build) do
    path = db <> ".build"

    unless read_record(path) == {:ok, build <> "\n"}, do: write_record!(path, build <> "\n")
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
