defmodule Hub.Slack.Store do
  @moduledoc false
  alias Exqlite.Sqlite3, as: SQL

  # Provision once, never CREATE on recovery. One private directory per installation.
  def create(dir, binding) do
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "bridge.db")
    File.write!(path, "", [:exclusive])
    File.chmod!(path, 0o600)
    {:ok, db} = SQL.open(path, mode: :readwrite)

    try do
      :ok =
        SQL.execute(db, """
        CREATE TABLE route(binding TEXT PRIMARY KEY NOT NULL, epoch INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE roots(thread INTEGER PRIMARY KEY, ts TEXT UNIQUE NOT NULL, display TEXT, changed TEXT,
          scanned TEXT, gap INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE turns(id INTEGER PRIMARY KEY, thread INTEGER NOT NULL, revision INTEGER NOT NULL,
          ref TEXT UNIQUE NOT NULL, post TEXT UNIQUE NOT NULL, ts TEXT UNIQUE, label TEXT,
          handoff TEXT, state TEXT, UNIQUE(thread,label));
        CREATE TABLE messages(message TEXT PRIMARY KEY NOT NULL, event TEXT UNIQUE NOT NULL,
          root TEXT NOT NULL, operation TEXT UNIQUE NOT NULL, frame TEXT, receipt TEXT, retry TEXT);
        """)

      query(db, "INSERT INTO route(binding) VALUES(?)", [binding])
      path
    after
      SQL.close(db)
    end
  end

  # SQLite holds the OS file lock between transactions in exclusive locking mode.
  # Nothing else opens the store, even for diagnostics, until this process exits.
  def own(path, binding, run) do
    case SQL.open(path, mode: :readwrite) do
      {:error, _} ->
        {:error, :store}

      {:ok, db} ->
        try do
          ensure_ok(SQL.set_busy_timeout(db, 0))
          acquire = "PRAGMA locking_mode=EXCLUSIVE; PRAGMA synchronous=FULL; BEGIN EXCLUSIVE"

          case SQL.execute(db, acquire) do
            :ok ->
              with [["ok"]] <- query(db, "PRAGMA quick_check", []),
                   [[^binding, epoch]] <- query(db, "SELECT binding,epoch FROM route", []) do
                # Additive tables also work with an existing 0.1.25 enrollment.
                ensure_ok(
                  SQL.execute(db, """
                  CREATE TABLE IF NOT EXISTS starts(ts TEXT PRIMARY KEY, event TEXT UNIQUE NOT NULL,
                    ref TEXT UNIQUE NOT NULL, fingerprint TEXT NOT NULL, reason TEXT);
                  CREATE TABLE IF NOT EXISTS notices(root TEXT NOT NULL, kind TEXT NOT NULL,
                    post TEXT UNIQUE NOT NULL, ts TEXT, PRIMARY KEY(root,kind));
                  UPDATE route SET epoch=epoch+1; COMMIT
                  """)
                )

                run.(%{db: db, epoch: epoch + 1, owner: self()})
              else
                _ -> {:error, :store}
              end

            {:error, "database is locked"} ->
              {:error, :busy}

            {:error, _} ->
              {:error, :store}
          end
        catch
          :throw, {:stop, reason} -> {:error, reason}
        after
          SQL.close(db)
        end
    end
  end

  def check(%{owner: owner, db: db, epoch: epoch}) do
    unless self() == owner and query(db, "SELECT epoch FROM route", []) == [[epoch]],
      do: throw({:stop, :stale})
  end

  def sql(s, statement, params \\ []) do
    check(s)
    query(s.db, statement, params)
  end

  defp query(db, statement, params) do
    stmt = ensure_ok(SQL.prepare(db, statement))

    try do
      ensure_ok(SQL.bind(stmt, params))
      ensure_ok(SQL.fetch_all(db, stmt))
    after
      SQL.release(db, stmt)
    end
  end

  defp ensure_ok(:ok), do: :ok
  defp ensure_ok({:ok, value}), do: value
  defp ensure_ok({:error, _}), do: throw({:stop, :store})
end
