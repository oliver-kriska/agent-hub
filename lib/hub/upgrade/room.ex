defmodule Hub.Upgrade.Room do
  @moduledoc """
  Room for the copy of the ledger that an installed release makes before it migrates
  (`Hub.Release.migrate_at_start/2`), looked at by the hub still running (`Hub.Upgrade`).
  Without that room the new hub would refuse to start, after this one had stopped for it.
  """

  # df answers from what the kernel knows; one on a file system that hangs must not hold up the
  # upgrade, nor the look at a rollback
  @df_ms 5_000

  # for what the migrations themselves write, and what else the disk takes meanwhile
  @spare_mb 20

  @doc """
  `:ok`, or `{:short, %{db: path, needs: mb, has: mb}}`: the release at ROOT has migrations that
  the database lacks, and the disk has no room for the copy. `:ok` too when that cannot be told:
  the new hub looks for itself. Options, for tests: `:database`, `:applied` (its migrations),
  `:df` (what `df -Pk DIR` prints).
  """
  @spec check(Path.t(), keyword()) ::
          :ok | {:short, %{db: Path.t(), needs: pos_integer(), has: non_neg_integer()}}
  def check(root, opts \\ []) do
    db = Keyword.get_lazy(opts, :database, fn -> Hub.Repo.config()[:database] end)

    with [_ | _] = theirs <- migrations(root),
         [_ | _] <- theirs -- Keyword.get_lazy(opts, :applied, &applied/0),
         needs = megabytes(db) + @spare_mb,
         has when is_integer(has) <- free(db, opts[:df] || (&df/1)),
         true <- has < needs do
      {:short, %{db: db, needs: needs, has: has}}
    else
      _ -> :ok
    end
  end

  # The versions in the release's own files. Listed, not globbed: a path may hold glob characters.
  defp migrations(root) do
    lib = Path.join(root, "lib")

    for "hub-" <> _ = app <- ls(lib),
        file <- ls(Path.join([lib, app, "priv", "repo", "migrations"])),
        String.ends_with?(file, ".exs"),
        {version, "_" <> _} <- [Integer.parse(file)],
        do: version
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, files} -> files
      {:error, _} -> []
    end
  end

  defp applied,
    do: Hub.Repo.query!("SELECT version FROM schema_migrations").rows |> List.flatten()

  # the copy is at most as large as the database with its -wal
  defp megabytes(db) do
    bytes =
      for path <- [db, db <> "-wal"], {:ok, %File.Stat{size: size}} <- [File.stat(path)], do: size

    ceil(Enum.sum(bytes) / 1_000_000)
  end

  # In POSIX's form the available blocks come before the use in percent. A file system's name
  # and the place it is mounted at may hold spaces.
  defp free(db, df) do
    with text when is_binary(text) <- df.(Path.dirname(db)),
         [_, blocks] <- Regex.run(~r/\s\d+\s+\d+\s+(-?\d+)\s+(?:\d+%|-)\s+\/[^\n]*\n*\z/, text) do
      blocks |> String.to_integer() |> max(0) |> Kernel.*(1024) |> div(1_000_000)
    end
  end

  defp df(dir) do
    run = fn ->
      System.cmd(Hub.AgentProc.system_tool("df"), ["-Pk", dir],
        env: [{"LC_ALL", "C"}],
        stderr_to_stdout: true
      )
    end

    task = Task.Supervisor.async_nolink(Hub.TaskSup, run)

    case Task.yield(task, @df_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {text, 0}} -> text
      _ -> nil
    end
  end
end
