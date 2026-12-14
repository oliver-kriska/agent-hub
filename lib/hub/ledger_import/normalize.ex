defmodule Hub.LedgerImport.Normalize do
  @moduledoc """
  Makes a copy of an older install's database what a new database of this build is, plus the
  hub's rows. It is for the ledger import, and only for a copy: never a database a hub runs on.

  A database made before the hub became a project of its own also holds chief proper's tables
  (agents, jobs, runs, turns and the rest, with their indexes and triggers), the versions of
  chief's 14 migrations in schema_migrations, and Oban jobs of chief's queues. `run/2` takes
  all of that out in one transaction, runs this build's migrations the copy has not had, and
  runs VACUUM. Then it compares the copy with a new database it makes in a folder of its own:
  the same tables, columns, foreign keys, indexes and triggers; schema_migrations holding this
  build's versions only; and every row of the hub's tables, and of Oban jobs outside chief's
  queues, as it was. A difference is `{:error, line}` naming it; the caller then removes the
  copy.

  It first only reads: on a read-only connection that sets no journal mode, it decides whether to
  refuse and what to change. Refused, the database file untouched: no plain file at the path, no
  SQLite header, no schema_migrations table, a version that is neither this build's nor one of
  chief's (a newer build made it), a migrations folder it cannot read. A copy that is a new
  database already, with nothing to run, is compared on that connection and left byte for byte.
  (A copy already in WAL mode may get a -wal and -shm beside it, which SQLite makes to read it.)

  For the caller: the copy is a file of its own that nothing else opens while this runs (one
  made by SQLite's backup or `VACUUM INTO` holds everything, with no -wal beside it). Only a copy
  it changes is opened for writing, with one connection (WAL, as the hub does), and ends with a
  checkpoint, so the file holds everything: a -wal or -shm left beside it is empty and may go.
  No query here has a time limit (VACUUM rewrites the whole file); a lock held by another
  process still ends it after the repo's busy timeout. Set the file's mode afterwards
  (`Hub.Release.private_db!/1`). The :ecto application must be running (its registry holds the
  repo this opens on the copy).

  Rows of the hub that name a kind this hub no longer has (`agent`: calls to and from chief's
  agents) stay; `Hub.Adapter.Gone` reads them. The result counts them.
  """

  alias Hub.Repo

  # chief proper's migrations: they left this tree when the hub became a project of its own
  @retired [
    20_261_106_000_100,
    20_261_107_000_000,
    20_261_107_000_100,
    20_261_107_000_200,
    20_261_107_000_300,
    20_261_107_000_400,
    20_261_107_000_500,
    20_261_107_000_600,
    20_261_107_000_700,
    20_261_112_150_000,
    20_261_112_160_000,
    20_261_112_190_000,
    20_261_112_200_000,
    20_261_112_210_000
  ]

  # what those migrations made, and chief's Oban queues (the hub's is `hub`)
  @chief_tables ~w(agents channel_sessions deliveries jobs messages runs schedule_slots
                   slack_receipts turns)
  @chief_queues ~w(turns delivery)

  @doc "The versions of chief proper's migrations."
  @spec retired() :: [pos_integer()]
  def retired, do: @retired

  @doc """
  The versions of the migration files in `folders` (`VERSION_name.exs`), sorted: with
  `retired/0`, every version a copy may hold.
  """
  @spec versions([Path.t()]) :: [pos_integer()]
  def versions(folders) do
    folders
    |> Enum.flat_map(fn folder ->
      for file <- File.ls!(folder),
          [_, v] <- [Regex.run(~r/\A(\d+)_.*\.exs\z/, file)],
          do: String.to_integer(v)
    end)
    |> Enum.sort()
  end

  @doc "The tables chief proper's migrations made."
  @spec chief_tables() :: [String.t()]
  def chief_tables, do: @chief_tables

  @doc """
  Normalize the database copy at `path` (see the moduledoc). `{:ok, report}`: `changed` (false:
  the file was not written), `dropped` (chief's tables), `versions` (the retired versions
  removed), `jobs` (chief's Oban jobs removed), `migrated` (this build's migrations run) and
  `gone_kind` (the hub's rows naming the kind `agent`). Options: `:migrations`, the migration
  folders, as `Ecto.Migrator.run/4` takes them (default: this build's); `:tmp_dir`, the folder
  in which it makes the new database it compares with, in a folder of its own that it removes
  (default: `System.tmp_dir!/0`).
  """
  @spec run(Path.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(path, opts \\ []) do
    migrations = List.wrap(opts[:migrations] || Ecto.Migrator.migrations_path(Repo))
    tmp = opts[:tmp_dir] || System.tmp_dir!()

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        if sqlite?(path),
          do: check(path, migrations, tmp),
          else: {:error, "#{path} is not an SQLite database; nothing was changed"}

      {:ok, %File.Stat{type: type}} ->
        {:error, "#{path} is a #{type}, not a database file; nothing was changed"}

      {:error, why} ->
        {:error, "no database at #{path} (#{:file.format_error(why)}); nothing was changed"}
    end
  end

  # SQLite's own header: opening anything else would only fail later, and slowly
  defp sqlite?(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 16)) do
      {:ok, "SQLite format 3" <> <<0>>} -> true
      _ -> false
    end
  end

  # Read-only: refused, unchanged (compared there), or what to change, then changed on a
  # connection that writes.
  defp check(path, migrations, tmp) do
    case read_only(path, migrations, tmp) do
      {:change, plan} -> write(path, plan, migrations, tmp)
      other -> other
    end
  end

  # each step's failure in its own words: the copy is blamed only where reading it failed
  defp read_only(path, migrations, tmp) do
    with_db(path, :read, fn _pid ->
      with {:ok, have} <- read(path),
           {:ok, all} <- folders(migrations),
           :ok <- known(path, have, all) do
        look(path, have, all, migrations, tmp)
      end
    end)
  rescue
    e ->
      {:error,
       "#{path} cannot be read as a database (#{Exception.message(e)}); nothing was changed"}
  catch
    :exit, why ->
      {:error, "#{path} cannot be read as a database (#{inspect(why)}); nothing was changed"}
  end

  # a failure here may come after the change began (closing the connection): never "nothing
  # was changed"
  defp write(path, plan, migrations, tmp) do
    with_db(path, :write, &normalize(path, &1, plan, migrations, tmp))
  rescue
    e -> {:error, half_done(path, Exception.message(e))}
  catch
    :exit, why -> {:error, half_done(path, inspect(why))}
  end

  # the end of the text when a change failed part way
  @half_done "it may be half done: remove this copy"

  @doc """
  The clause that ends the text of a change that failed part way (`it may be half done: remove
  this copy`), for a caller that removes the copy itself and says so in its own words.
  """
  @spec half_done() :: String.t()
  def half_done, do: @half_done

  defp half_done(path, why), do: "normalizing #{path} failed: #{why}; #{@half_done}"

  # nothing to change: the comparison, on the read-only connection
  defp unchanged(path, migrations, tmp, plan) do
    finish(path, migrations, tmp, plan, false)
  rescue
    e -> {:error, compare_failed(path, Exception.message(e))}
  catch
    :exit, why -> {:error, compare_failed(path, inspect(why))}
  end

  defp compare_failed(path, why),
    do: "comparing #{path} with a new database failed (#{why}); nothing was changed"

  defp read(path) do
    if "schema_migrations" in tables() do
      {:ok, q("SELECT version FROM schema_migrations ORDER BY version") |> List.flatten()}
    else
      {:error, "#{path} has no schema_migrations table: not a hub database; nothing was changed"}
    end
  end

  defp folders(migrations) do
    {:ok, versions(migrations)}
  rescue
    e in File.Error ->
      {:error, "the migrations cannot be read (#{Exception.message(e)}); nothing was changed"}
  end

  defp known(path, have, all) do
    case have -- (all ++ @retired) do
      [] ->
        :ok

      unknown ->
        {:error,
         "#{path} has migration(s) #{Enum.join(unknown, ", ")} that this build does not know: " <>
           "a newer version made it; nothing was changed"}
    end
  end

  # what to change, read on the read-only connection; with nothing to change, the comparison
  defp look(path, have, all, migrations, tmp) do
    tables = tables()

    jobs =
      if "oban_jobs" in tables,
        do: one("SELECT count(*) FROM oban_jobs WHERE #{chief_jobs()}"),
        else: 0

    plan = %{
      dropped: Enum.filter(@chief_tables, &(&1 in tables)),
      versions: Enum.filter(have, &(&1 in @retired)),
      jobs: jobs,
      migrated: all -- have,
      before: hub_rows(tables)
    }

    if plan.dropped == [] and plan.versions == [] and jobs == 0 and plan.migrated == [],
      do: unchanged(path, migrations, tmp, plan),
      else: {:change, plan}
  end

  defp normalize(path, pid, plan, migrations, tmp) do
    {:ok, _} =
      Repo.transaction(
        fn ->
          drop(plan.dropped)

          for v <- plan.versions,
              do: Repo.query!("DELETE FROM schema_migrations WHERE version = ?", [v])

          if plan.jobs > 0, do: Repo.query!("DELETE FROM oban_jobs WHERE #{chief_jobs()}")
        end,
        timeout: :infinity
      )

    if plan.migrated != [], do: migrate(pid, migrations)
    Repo.query!("VACUUM", [], timeout: :infinity)
    # everything in the file itself: a -wal left beside it is empty
    Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)", [], timeout: :infinity)

    finish(path, migrations, tmp, plan, true)
  rescue
    e -> {:error, half_done(path, Exception.message(e))}
  end

  defp finish(path, migrations, tmp, plan, changed) do
    with :ok <- compare(path, migrations, tmp, plan.before) do
      {:ok,
       plan
       |> Map.take([:dropped, :versions, :jobs, :migrated])
       |> Map.merge(%{changed: changed, gone_kind: gone_kind()})}
    end
  end

  defp chief_jobs, do: "queue IN (#{Enum.map_join(@chief_queues, ", ", &"'#{&1}'")})"

  # each table once no other one left refers to it (a table referring to itself is dropped all
  # the same); a table's triggers first, by name
  defp drop([]), do: :ok

  defp drop(left) do
    {free, held} =
      Enum.split_with(left, fn t ->
        not Enum.any?(left -- [t], &(t in Enum.map(foreign_keys(&1), fn {_, to} -> to end)))
      end)

    if free == [], do: raise("chief's tables #{Enum.join(left, ", ")} refer to each other")

    for t <- free do
      for [trigger] <-
            q("SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = ?", [t]),
          do: Repo.query!("DROP TRIGGER #{ident(trigger)}")

      Repo.query!("DROP TABLE #{ident(t)}")
    end

    drop(held)
  end

  defp migrate(pid, migrations) do
    quietly(fn ->
      Ecto.Migrator.run(Repo, migrations, :up, all: true, dynamic_repo: pid, log: false)
    end)
  end

  # migrations compile into modules; a second run in one VM redefines them
  defp quietly(fun) do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)

    try do
      fun.()
    after
      Code.compiler_options(ignore_module_conflict: previous)
    end
  end

  # -- the comparison --------------------------------------------------------------------------

  defp compare(path, migrations, tmp, before) do
    got = %{
      schema: schema(),
      versions: q("SELECT version FROM schema_migrations") |> List.flatten() |> Enum.sort()
    }

    want = fresh(migrations, tmp)
    rows = hub_rows(tables(), before)

    diffs =
      schema_diffs(got.schema, want.schema) ++
        if(got.versions == want.versions,
          do: [],
          else: [
            "schema_migrations: #{inspect(got.versions -- want.versions)} more, #{inspect(want.versions -- got.versions)} missing"
          ]
        ) ++
        for {table, old} <- before, rows[table] != old, do: "#{table}: its rows changed"

    case diffs do
      [] ->
        :ok

      _ ->
        {:error, "#{path} is not a new database with the hub's rows: " <> Enum.join(diffs, "; ")}
    end
  end

  defp schema_diffs(got, want) do
    names = Enum.sort(Enum.uniq(Map.keys(got) ++ Map.keys(want)))

    for name <- names, got[name] != want[name] do
      cond do
        is_nil(want[name]) -> "#{name} is there, a new database has none"
        is_nil(got[name]) -> "#{name} is missing"
        true -> "#{name} differs"
      end
    end
  end

  # a new database of this build, in a folder of its own: its schema and versions
  defp fresh(migrations, tmp) do
    dir =
      Path.join(
        tmp,
        "hub-normalize-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)

    try do
      with_db(Path.join(dir, "new.db"), :write, fn pid ->
        migrate(pid, migrations)

        %{
          schema: schema(),
          versions: q("SELECT version FROM schema_migrations") |> List.flatten() |> Enum.sort()
        }
      end)
    after
      # not rm_rf!: a failure to remove must not replace what went wrong inside
      File.rm_rf(dir)
    end
  end

  # every table, index and trigger (SQLite's own bookkeeping left out): a table by its columns
  # and foreign keys, an index by its table, columns and definition, a trigger by its text;
  # the text with its spacing and quoting evened out (builds of the adapter wrote it apart)
  defp schema do
    for [type, name, table, sql] <-
          q(
            "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE name != 'sqlite_sequence' AND name NOT LIKE 'sqlite_stat%'"
          ),
        into: %{} do
      shape =
        case type do
          "table" -> {columns(name), Enum.sort(foreign_keys(name))}
          "index" -> {table, index_columns(name), even(sql)}
          _ -> {table, even(sql)}
        end

      {"#{type} #{name}", shape}
    end
  end

  defp even(nil), do: nil

  defp even(sql),
    do: sql |> String.replace(~s("), "") |> String.replace(~r/\s+/, " ") |> String.trim()

  defp index_columns(index),
    do: q("PRAGMA index_info(#{ident(index)})") |> Enum.map(fn [_, _, name] -> name end)

  defp columns(table) do
    %{columns: names, rows: rows} = Repo.query!("PRAGMA table_info(#{ident(table)})")
    Enum.map(rows, &(names |> Enum.zip(&1) |> Map.new() |> Map.delete("cid")))
  end

  defp foreign_keys(table) do
    %{columns: names, rows: rows} = Repo.query!("PRAGMA foreign_key_list(#{ident(table)})")
    for row <- rows, m = Map.new(Enum.zip(names, row)), do: {m["from"], m["table"]}
  end

  # the hub's rows: every hub_ table's, and Oban's outside chief's queues, in the columns they
  # had (a migration run since may have added some); with `before`, in its tables and columns
  defp hub_rows(tables) do
    for t <- tables, String.starts_with?(t, "hub_") or t == "oban_jobs", into: %{} do
      cols = Enum.map(columns(t), & &1["name"])
      {t, {cols, rows(t, cols)}}
    end
  end

  defp hub_rows(tables, before) do
    for {t, {cols, _}} <- before, into: %{}, do: {t, if(t in tables, do: {cols, rows(t, cols)})}
  end

  defp rows(t, cols) do
    where = if t == "oban_jobs", do: " WHERE NOT (#{chief_jobs()})", else: ""
    q("SELECT #{Enum.map_join(cols, ", ", &ident/1)} FROM #{ident(t)}#{where}") |> Enum.sort()
  end

  defp gone_kind do
    tables = tables()

    %{
      endpoints:
        if("hub_endpoints" in tables,
          do: one("SELECT count(*) FROM hub_endpoints WHERE kind = 'agent'"),
          else: 0
        ),
      calls:
        if("hub_calls" in tables,
          do:
            one("SELECT count(*) FROM hub_calls WHERE from_kind = 'agent' OR to_kind = 'agent'"),
          else: 0
        )
    }
  end

  # -- the database ----------------------------------------------------------------------------

  # a name read from the copy, as one SQL identifier
  defp ident(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  defp tables,
    do:
      q("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
      |> List.flatten()

  defp q(sql, params \\ []), do: Repo.query!(sql, params).rows
  defp one(sql), do: sql |> q() |> hd() |> hd()

  # its own instance on the file, one connection, as `Hub.Release.migrate_at_start/2` opens one,
  # with no time limit. :read: read-only, and no journal mode set (setting WAL writes the header)
  defp with_db(db, how, fun) do
    access = if how == :read, do: [mode: :readonly, journal_mode: nil], else: []

    {:ok, pid} =
      Repo.start_link(
        [
          name: nil,
          database: db,
          pool: DBConnection.ConnectionPool,
          pool_size: 1,
          timeout: :infinity,
          log: false
        ] ++ access
      )

    previous = Repo.put_dynamic_repo(pid)

    try do
      fun.(pid)
    after
      Repo.put_dynamic_repo(previous)
      Supervisor.stop(pid)
    end
  end
end
