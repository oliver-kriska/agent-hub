defmodule Hub.LedgerImport do
  @moduledoc """
  Import the hub's ledger from an old data folder into this install's (`mix hub.import_ledger`):
  the database and the name secrets with what Claude Code hooks kept (`hub/names/`,
  `hub/held/`), the person's `hub listen off` list (`hub/listen-off/`), setup's record
  (`hub-setup.json`), with which this install's first start repeats the recorded setup by
  itself (`Hub.Setup.refresh/2`). Beside the imported database goes this build's record
  (`.build`), as its start writes it: after Normalize the copy is a database of this build; the
  old record only names the build that last ran the old database. Nothing else: the rest of a data folder is rebuilt, or belongs to
  processes of the old install (`left_out/1` lists what is there).

  The target comes from the running configuration, never from a folder name: the database is
  `Hub.Repo`'s `:database`, and `hub/` and the record sit next to `:hub_socket`, as the hub
  and its client keep them.

  The old folder is only read, and nothing in it changes, not even SQLite's side files:

  - a database with no `-wal` to fold in (a hub that stopped cleanly) is opened read-only as
    `immutable`: no lock, no `-wal` or `-shm` is made;
  - one whose `-wal` holds writes (a hub that ended without closing it) is opened read-only
    with `readonly_shm`, which reads the `-shm` and `-wal` beside it and writes neither;
  - a `-wal` with writes but no `-shm`, or a rollback `-journal` left by a write that never
    ended, is refused: SQLite would have to make or change files there to read it.

  From that connection SQLite's own `VACUUM INTO` writes one consistent copy (never a copy of
  the files of a WAL database), into a 0700 folder beside the target, checked
  (`integrity_check`, the same migrations and calls). `Hub.LedgerImport.Normalize` then makes
  that copy a new database of this build plus the hub's rows (chief proper's tables, retired
  migrations and Oban jobs out, this build's migrations run), checked again (`integrity_check`,
  the same calls), before it is renamed into place. No copy from before those migrations is
  kept: the old folder, which stays as it was, is that copy. A dry run cannot run that step;
  the real run refuses, before replacing anything, when it fails.

  An old database with a migration this build does not know is refused; chief proper's,
  retired from this build (`Hub.LedgerImport.Normalize.retired/0`), are known.

  Once the ledger is in place, what the old install left in the harnesses' configuration that
  a setup of another install would refuse is removed (this install's start or `hub.setup`
  writes its own; the one Codex table below is the only thing written): the hub skill links in `~/.claude/skills/` and
  `~/.gemini/config/skills/` and the Amp plugin link in `~/.config/amp/plugins/` when they
  point into the old install (a Homebrew keg or opt path of `chief`, an unpacked `chief-V`,
  or `~/.local/chief/`), there or not; the same skill and plugin as copies the old setup
  made (the skill folder with its marker file, the plugin with its first comment line); and
  the hub's table in Codex's `config.toml` when `--remove-codex` would take it
  (`Hub.Setup.CodexConfig.remove/1`) and it is the old install's: its command is under one of
  those places, or its `env_vars` names `CHIEF_HOME` and this build's does not. A link into
  this install is never the old one's. A table that runs this install's client but names
  `CHIEF_HOME` (a Homebrew install: the same `bin/hub` path before and after) is the old
  setup's table exactly: it is replaced in place by this build's, as setup replaces an
  earlier build's table, and Codex's tool approvals for it stay.

  What the old setup left that runs the old install's client (a `bin/hub` under one of those
  places) and that is not the import's to edit is named, with the lines that renew it: the
  hooks in Claude Code's settings, the MCP servers in `~/.claude.json` and Amp's settings,
  Codex's `hooks.json`, and Antigravity's `mcp_config.json` and `hooks.json`. The old name's
  places are known here only, so that setup itself can know only its own.
  """

  alias Exqlite.Sqlite3
  alias Hub.LedgerImport.Normalize

  # The old install's names: what it was called and kept on disk, whatever this install is
  # called. Each stays as it is; a rename of this install's own names skips these lines.
  # old install's name
  @old_name "chief"
  # old install's name
  @old_db "chief.db"
  # old install's name
  @old_env "CHIEF_HOME"
  # old install's name
  @old_stop "chief stop"
  # old install's name
  @old_mix_stop "mix chief.stop"
  # old install's name
  @old_copy_marker ".chief-hub-setup"
  # old install's name
  @old_copy_header "// Copied by chief hub.setup"
  # old install's name
  @old_codex_env ~w(HUB_NAME HUB_SOCKET CHIEF_HOME REX_BLOCK CODEX_HOME)

  @typedoc "One file to copy: its path under the copied folder, size, mode and mtime (posix)."
  @type entry :: %{
          rel: String.t(),
          size: non_neg_integer(),
          mode: non_neg_integer(),
          mtime: integer()
        }

  @doc """
  Check, and unless `dry_run: true` import, `from` (the old data folder) into this install.

  Options: `:force` (replace a database, secrets, held items, listen-off files or a setup
  record the target holds, keeping a copy of each first), `:dry_run`, and for tests
  `:database`, `:socket` (the target's; default: the app's config), `:home` and `:codex_home`
  (the harnesses' home; default: `HOME`, and `CODEX_HOME` else `~/.codex`, as setup reads
  them), `:claude_config_dir` and `:amp_settings_file` (default: `CLAUDE_CONFIG_DIR` and
  `AMP_SETTINGS_FILE`, as setup reads them), `:own_roots` (this install's roots: links into
  them are its own),
  `:codex_env_vars` (the `env_vars` this build writes), `:migrations` (folders of the
  migrations this build knows), `:brew_prefixes` (where a Homebrew service log of the old
  install may be; default `/opt/homebrew` and `/usr/local`) and `:stamp` (the name part of the
  copies `--force` keeps).

  Returns `{:ok, lines}` (what it did, or with `dry_run` would do), `{:refused, lines,
  reasons}` (nothing was written; `lines` say what it would have copied), `{:error, lines,
  why}` when the copy itself failed: the database is renamed into place last, so the target's
  database is then the one it held before (secrets or held items already copied stay), or
  `{:partial, lines, why}` when the ledger was imported but an old harness entry could not be
  removed (the import stands).
  """
  @spec run(Path.t(), keyword()) ::
          {:ok, [String.t()]}
          | {:refused, [String.t()], [String.t()]}
          | {:error, [String.t()], String.t()}
          | {:partial, [String.t()], String.t()}
  def run(from, opts \\ []), do: from |> plan(opts) |> run_plan()

  # The plan made by `plan/2`, refused, said (dry run) or imported. Apart for tests: what
  # changes between the plan and the import.
  @doc false
  def run_plan(plan) do
    lines = describe(plan)

    cond do
      plan.refusals != [] -> {:refused, lines, plan.refusals}
      plan.dry_run -> {:ok, lines ++ last_lines(plan) ++ ["dry run: nothing was written"]}
      true -> import!(plan, lines)
    end
  end

  # ------------------------------------------------------------ the plan (reads only)

  @doc false
  def plan(from, opts) do
    from = Path.expand(from)
    db = Keyword.get_lazy(opts, :database, fn -> Hub.Repo.config()[:database] end)

    socket =
      Keyword.get_lazy(opts, :socket, fn -> Application.fetch_env!(:hub, :hub_socket) end)

    db = Path.expand(db)
    socket = Path.expand(socket)
    to_hub = Path.join(Path.dirname(socket), "hub")
    home = Path.expand(opts[:home] || home())

    plan = %{
      from: from,
      to_db: db,
      to_socket: socket,
      to_hub: to_hub,
      home: home,
      codex_home: Path.expand(opts[:codex_home] || Hub.Setup.Codex.home(home)),
      own_roots: Keyword.get_lazy(opts, :own_roots, fn -> own_roots(home) end),
      codex_env_vars: opts[:codex_env_vars] || Hub.Setup.CodexConfig.env_vars(),
      claude_config_dir:
        Keyword.get_lazy(opts, :claude_config_dir, fn -> System.get_env("CLAUDE_CONFIG_DIR") end),
      amp_settings_file:
        Keyword.get_lazy(opts, :amp_settings_file, fn -> System.get_env("AMP_SETTINGS_FILE") end),
      force: opts[:force] == true,
      dry_run: opts[:dry_run] == true,
      stamp: opts[:stamp] || DateTime.utc_now() |> Calendar.strftime("%Y%m%dT%H%M%SZ"),
      migrations: opts[:migrations] || [Ecto.Migrator.migrations_path(Hub.Repo)],
      brew_prefixes: opts[:brew_prefixes] || ["/opt/homebrew", "/usr/local"],
      this_build: Keyword.get_lazy(opts, :build, &Hub.Build.current/0),
      db: nil,
      build: nil,
      names: nil,
      held: nil,
      listen_off: nil,
      setup: nil,
      harness: [],
      replaces: nil,
      left_out: [],
      leftovers: [],
      refusals: []
    }

    cond do
      not File.dir?(from) ->
        refuse(plan, "--from #{from} is not a folder: give the old install's data folder")

      overlap = overlap(from, [Path.dirname(db), Path.dirname(socket)]) ->
        refuse(
          plan,
          "--from #{from} is this install's own data folder, or one of them holds the " <>
            "other (#{overlap}): give the old install's data folder"
        )

      true ->
        plan
        |> check_hubs()
        |> read_db()
        |> check_target_db()
        |> read_build()
        |> read_tree(:names)
        |> read_tree(:held)
        |> read_tree(:listen_off)
        |> read_setup()
        |> Map.put(:left_out, left_out(from))
        |> Map.put(:leftovers, leftovers(Path.dirname(db)))
        |> then(&Map.put(&1, :harness, harness(&1)))
    end
  end

  # The harnesses' home as setup reads it; `HOME` first, so that a test can give another one.
  defp home do
    case System.get_env("HOME") do
      "/" <> _ = home -> home
      _ -> System.user_home!()
    end
  end

  # This install's own roots (its release and that release's version-free path, or the
  # checkout): a link or command into them is this install's, whatever its shape.
  defp own_roots(home) do
    case Hub.Release.root() do
      nil ->
        if Code.ensure_loaded?(Mix.Project) and Mix.Project.get(),
          do: [Path.dirname(Mix.Project.project_file())],
          else: []

      root ->
        Enum.reject([root, Hub.Setup.release_stable_root(root, home)], &is_nil/1)
    end
  end

  defp refuse(plan, why), do: %{plan | refusals: plan.refusals ++ [why]}

  # Whether `from` is one of `dirs` or under it, or one of them is under `from`: compared as
  # files (device and inode), so another spelling of the same folder (a link) counts too.
  defp overlap(from, dirs) do
    Enum.find(dirs, fn dir -> within?(dir, from) or within?(from, dir) end)
  end

  defp within?(path, dir) do
    case id(dir) do
      nil ->
        false

      want ->
        path
        |> Stream.iterate(&Path.dirname/1)
        |> Enum.reduce_while(nil, fn p, prev ->
          cond do
            p == prev -> {:halt, false}
            id(p) == want -> {:halt, true}
            true -> {:cont, p}
          end
        end)
    end
  end

  defp id(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory, major_device: dev, inode: inode}} -> {dev, inode}
      _ -> nil
    end
  end

  # A hub that answers on either socket could write while this copies, or after it (the new
  # one, over the copy). Any accepted connection counts as an answer (`Hub.Socket.live/1`).
  defp check_hubs(plan) do
    old = Path.join(plan.from, "hub.sock")

    plan
    |> refuse_if(
      Hub.Socket.live(old) != nil,
      "a hub answers on #{old}: stop the old install's hub first (its own `#{@old_stop}`, " <>
        "or `#{@old_env}=#{plan.from} #{@old_mix_stop}`), then try again"
    )
    |> refuse_if(
      Hub.Socket.live(plan.to_socket) != nil,
      "a hub answers on #{plan.to_socket} (this install's): the import goes before the new " <>
        "hub's first start (install, import, start). Stop it (`#{Hub.CLI.command("hub.stop")}`), " <>
        "run the import, then start it"
    )
  end

  defp refuse_if(plan, true, why), do: refuse(plan, why)
  defp refuse_if(plan, false, _why), do: plan

  defp read_db(plan) do
    db = Path.join(plan.from, @old_db)

    with {:ok, uri} <- read_uri(db),
         {:ok, info} <- read_info(db, uri) do
      known = Normalize.versions(plan.migrations)
      # chief proper's migrations, removed from this build: a released chief's database has
      # them, and normalization takes them out of the copy
      retired = Enum.filter(info.versions, &(&1 in Normalize.retired()))
      unknown = info.versions -- (known ++ Normalize.retired())

      %{
        plan
        | db:
            Map.merge(info, %{
              path: db,
              uri: uri,
              pending: length(known -- info.versions),
              retired: retired
            })
      }
      |> refuse_if(
        unknown != [],
        "#{db} has migration(s) #{Enum.join(unknown, ", ")} that this build does not know " <>
          "(a newer version wrote it): import it with that version, or a newer one"
      )
    else
      {:error, why} -> refuse(plan, why)
    end
  end

  # How to open the old database read-only so that nothing beside it is made or changed.
  defp read_uri(db) do
    db_size = size(db)
    wal = size(db <> "-wal")
    journal = size(db <> "-journal")

    cond do
      db_size == nil ->
        {:error, "no database at #{db}: is --from the old install's data folder?"}

      # Smaller than one page: no SQLite database. Opening it would read nothing, and SQLite
      # deletes a -wal beside an empty database file.
      db_size < 512 ->
        {:error,
         "#{db} is #{db_size} bytes, too small to be a database (a damaged or cut copy): " <>
           "nothing was read. Put back the old install's database, then try again"}

      journal not in [nil, 0] ->
        {:error,
         "#{db}-journal is left by a write that did not end: start the old install's hub " <>
           "once and stop it (SQLite rolls it back), then try again"}

      wal in [nil, 0] ->
        {:ok, uri(db, "mode=ro&immutable=1")}

      size(db <> "-shm") == nil ->
        {:error,
         "#{db}-wal holds writes not yet in the database, and #{db}-shm is missing: reading " <>
           "it would make files in the old folder. Start the old install's hub once and stop " <>
           "it (that folds them in), then try again"}

      true ->
        {:ok, uri(db, "mode=ro&readonly_shm=1")}
    end
  end

  defp uri(path, query),
    do: "file:" <> URI.encode(path, &(URI.char_unreserved?(&1) or &1 == ?/)) <> "?" <> query

  defp size(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> size
      _ -> nil
    end
  end

  defp read_info(db, uri) do
    with_db(uri, [mode: :readonly], fn conn ->
      tables = MapSet.new(column(conn, "SELECT name FROM sqlite_master WHERE type = 'table'"))

      if "schema_migrations" in tables do
        {:ok,
         %{
           size: size(db),
           versions: Enum.sort(column(conn, "SELECT version FROM schema_migrations")),
           calls: count(conn, tables, "hub_calls"),
           endpoints: count(conn, tables, "hub_endpoints")
         }}
      else
        {:error, "#{db} has no schema_migrations table: it is not a chief database"}
      end
    end)
    |> case do
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, {:sqlite, why}} -> {:error, "cannot read #{db}: #{why}"}
      ok -> ok
    end
  end

  defp count(conn, tables, table) do
    if table in tables, do: hd(column(conn, "SELECT count(*) FROM #{table}"))
  end

  defp check_target_db(plan) do
    db = plan.to_db
    strays = for side <- ["-wal", "-shm", "-journal"], size(db <> side) != nil, do: db <> side

    cond do
      # SQLite would read such a file as part of the new database, or delete it
      size(db) == nil and strays != [] ->
        refuse(
          plan,
          "#{Enum.join(strays, " and ")} " <>
            if(length(strays) == 1, do: "is", else: "are") <>
            " there but #{db} is not: it belongs to no database here. Put the database " <>
            "back, or remove it by hand, then try again (--force does not replace it)"
        )

      size(db) == nil ->
        plan

      # as on the old side: SQLite deletes a -wal beside a database file of no page, and
      # --force would open this one to keep a copy of it
      size(db) < 512 and size(db <> "-wal") not in [nil, 0] ->
        refuse(
          plan,
          "#{db} is #{size(db)} bytes, too small to be a database, and #{db}-wal beside it " <>
            "holds #{size(db <> "-wal")} bytes: opening it would delete that -wal. Put the " <>
            "database back, or move both away by hand, then try again (--force does not " <>
            "replace it)"
        )

      plan.force ->
        %{plan | replaces: unique("#{db}.before-import-#{plan.stamp}")}

      true ->
        refuse(
          plan,
          "this install already holds a database at #{db}: run the import before the new " <>
            "hub's first start, which makes one (install, import, start); --force keeps a " <>
            "copy of it (#{db}.before-import-#{plan.stamp}) and then replaces it"
        )
    end
  end

  defp unique(path), do: if(File.exists?(path), do: unique(path <> "-1"), else: path)

  # The folders an import makes beside the target's database (`.import-` and `rand/0`), still
  # there: an import was stopped before it could remove its copy. Only folders of the user's,
  # directly in `dir`. They are named, with an `rm -rf` line, and never removed here: nothing
  # keeps a second import from running at the same time, and its copy looks the same.
  defp leftovers(dir) do
    names =
      case File.ls(dir) do
        {:ok, names} -> Enum.filter(Enum.sort(names), &(&1 =~ ~r/\A\.import-[A-Za-z0-9_-]{12}\z/))
        {:error, _} -> []
      end

    # `id -u` runs only when there is one to check
    uid = if names != [], do: my_uid()

    for name <- names,
        path = Path.join(dir, name),
        uid != nil,
        match?({:ok, %File.Stat{type: :directory, uid: ^uid}}, File.lstat(path)),
        do: path
  end

  # `id -u`: Erlang has no getuid. nil when it cannot be read
  defp my_uid do
    case System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true) do
      {out, 0} ->
        case Integer.parse(String.trim(out)) do
          {uid, ""} -> uid
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ in ErlangError -> nil
  end

  # The build record beside the old database (`Hub.Release`: the build that last ran it) is
  # read to name that build. After Normalize the copy is a database of this build, made by this
  # build, so the record put beside it is this build's, written as the start writes it: no
  # start then reads an old install's record. A record the target holds goes aside with the
  # database it described: under --force beside the kept copy, else (no database there) as a
  # leftover.
  defp read_build(%{db: nil} = plan), do: plan

  defp read_build(plan) do
    src = plan.db.path <> ".build"
    dest = plan.to_db <> ".build"

    {old, skipped} =
      case Hub.Release.read_record(src) do
        {:ok, text} ->
          {String.trim(text), nil}

        {:error, :enoent} ->
          {nil, nil}

        {:error, reason} ->
          {nil,
           "the hub reads it only as a plain file of one link that no group or other user " <>
             "can write (#{:file.format_error(reason)})"}
      end

    aside =
      case File.lstat(dest) do
        {:error, :enoent} -> nil
        _ when is_binary(plan.replaces) -> unique(plan.replaces <> ".build")
        _ -> unique("#{dest}.before-import-#{plan.stamp}")
      end

    text = if is_binary(plan.this_build), do: plan.this_build <> "\n"

    %{
      plan
      | build: %{src: src, dest: dest, old: old, text: text, skipped: skipped, aside: aside}
    }
  end

  # The folders under hub/ that are copied, by key.
  @trees [names: "names", held: "held", listen_off: "listen-off"]

  defp folder(key), do: Keyword.fetch!(@trees, key)

  # names: the secrets, flat (a name never has `~` or a leading dot; those are a save's temp
  # files); held: the kept items, with `unshown/` below (a leading dot: a write's temp file);
  # listen_off: `hub listen off`'s list, flat (a leading dot: a write's temp file)
  defp read_tree(plan, key) do
    src = Path.join([plan.from, "hub", folder(key)])
    dest = Path.join(plan.to_hub, folder(key))
    {files, skipped} = list(src, "", key)

    conflicts =
      for f <- files,
          target = Path.join(dest, f.rel),
          File.exists?(target),
          File.read(target) != File.read(Path.join(src, f.rel)),
          do: target

    plan
    |> Map.put(key, %{src: src, dest: dest, files: files, skipped: skipped, conflicts: conflicts})
    |> refuse_if(
      conflicts != [] and not plan.force,
      "#{Enum.join(conflicts, ", ")} already there with other content: --force replaces " <>
        if(length(conflicts) == 1, do: "it", else: "them")
    )
  end

  defp list(dir, rel, key) do
    case File.ls(Path.join(dir, rel)) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce({[], []}, fn name, {files, skipped} ->
          r = if rel == "", do: name, else: Path.join(rel, name)

          temp? =
            String.starts_with?(name, ".") or (key == :names and String.contains?(name, "~"))

          case File.lstat(Path.join(dir, r), time: :posix) do
            _ when temp? ->
              {files, skipped ++ [{r, "a temp file"}]}

            {:ok, %File.Stat{type: :regular} = st} ->
              {files ++ [%{rel: r, size: st.size, mode: st.mode, mtime: st.mtime}], skipped}

            {:ok, %File.Stat{type: :directory}} when key == :held ->
              {more, more_skipped} = list(dir, r, key)
              {files ++ more, skipped ++ more_skipped}

            {:ok, %File.Stat{type: type}} ->
              {files, skipped ++ [{r, "not a plain file (#{type})"}]}

            {:error, reason} ->
              {files, skipped ++ [{r, "cannot read it (#{reason})"}]}
          end
        end)

      {:error, _} ->
        {[], []}
    end
  end

  @record "hub-setup.json"

  # Setup's record (`Hub.Setup`, beside the socket): copied as it is when the hub would
  # read it (a plain file of one link that no group or other user can write, a JSON object).
  defp read_setup(plan) do
    src = Path.join(plan.from, @record)
    dest = Path.join(Path.dirname(plan.to_socket), @record)

    setup = %{
      src: src,
      dest: dest,
      text: nil,
      record: nil,
      skipped: nil,
      same: false,
      replaces: nil
    }

    case File.lstat(src) do
      {:error, :enoent} ->
        %{plan | setup: setup}

      _ ->
        with {:ok, text} <- Hub.Release.read_record(src),
             {:ok, %{} = record} <- Jason.decode(text),
             nil <- foreign_setup(plan, record) do
          setup_conflict(plan, %{setup | text: text, record: record})
        else
          why when is_binary(why) ->
            %{plan | setup: %{setup | skipped: why}}

          {:ok, _} ->
            %{plan | setup: %{setup | skipped: "it is not setup's record (a JSON object)"}}

          {:error, %Jason.DecodeError{}} ->
            %{plan | setup: %{setup | skipped: "it is not setup's record (a JSON object)"}}

          {:error, reason} ->
            %{
              plan
              | setup: %{
                  setup
                  | skipped:
                      "the hub reads it only as a plain file of one link that no group or " <>
                        "other user can write (#{:file.format_error(reason)})"
                }
            }
        end
    end
  end

  # The record names the home setup's links go into ("home") and the Claude Code settings
  # file whose hooks the start refresh edits ("claude_settings"), and every hub start trusts
  # both (`Hub.Setup.refresh/2`). So it is copied only when both are this import's own: this
  # home, and the settings file setup would pick here. A folder someone else made, or one of
  # another account's, cannot send those writes elsewhere; `hub.setup` makes a new record.
  defp foreign_setup(plan, record) do
    settings = Hub.Setup.Hooks.settings_path(plan.home, plan.claude_config_dir)
    again = "run #{Hub.CLI.command("hub.setup")} after the import to set this home up"

    cond do
      Map.has_key?(record, "home") and not same_path?(record["home"], plan.home) ->
        "it was made for the home #{text(record["home"])}, not #{text(plan.home)}: #{again}"

      Map.has_key?(record, "claude_settings") and
          not same_path?(record["claude_settings"], settings) ->
        "its Claude Code settings file #{text(record["claude_settings"])} is not this home's " <>
          "(#{text(settings)}): #{again}"

      true ->
        nil
    end
  end

  # Compared as text, and the record's own text is what a start uses: `..` after a symlink leads
  # elsewhere on disk than `Path.expand/1` says, so a path with one is only itself.
  defp same_path?(path, path) when is_binary(path), do: true

  defp same_path?("/" <> _ = path, own) do
    ".." not in Path.split(path) and ".." not in Path.split(own) and
      Path.expand(path) == Path.expand(own)
  end

  defp same_path?(_path, _own), do: false

  defp setup_conflict(plan, setup) do
    case File.lstat(setup.dest) do
      {:error, :enoent} ->
        %{plan | setup: setup}

      _ ->
        cond do
          File.read(setup.dest) == {:ok, setup.text} ->
            %{plan | setup: %{setup | same: true}}

          plan.force ->
            keep = unique("#{setup.dest}.before-import-#{plan.stamp}")
            %{plan | setup: %{setup | replaces: keep}}

          true ->
            refuse(
              %{plan | setup: setup},
              "#{setup.dest} already there with other content: --force keeps a copy of it " <>
                "(#{setup.dest}.before-import-#{plan.stamp}) and then replaces it"
            )
        end
    end
  end

  @copied [@old_db, @old_db <> "-wal", @old_db <> "-shm", @old_db <> ".build", "hub", @record]
  @copied_hub ~w(names held listen-off)

  @doc """
  What `from` holds besides the ledger, which the import leaves where it is: names relative
  to `from`, folders with a trailing `/`.
  """
  @spec left_out(Path.t()) :: [String.t()]
  def left_out(from) do
    top =
      entries(from, "")
      |> Enum.reject(&(&1 in @copied or &1 in Enum.map(@copied, fn c -> c <> "/" end)))

    hub =
      entries(Path.join(from, "hub"), "hub/")
      |> Enum.reject(&(&1 in Enum.map(@copied_hub, fn c -> "hub/#{c}/" end)))

    top ++ hub
  end

  defp entries(dir, prefix) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- Enum.sort(names) do
          slash = if File.dir?(Path.join(dir, name)), do: "/", else: ""
          prefix <> name <> slash
        end

      {:error, _} ->
        []
    end
  end

  # ------------------------------------------------------------ the old install's harness entries

  # What the old install (`chief`) put into the harnesses that a setup of another install
  # refuses as "anything else". Its places: a Homebrew keg (Cellar/chief/V/libexec), its opt
  # path (opt/chief/libexec), an unpacked archive (chief-V) or the archive folder
  # (~/.local/chief/...).
  @old_skill "hub"
  @old_plugin "hub-inbox.ts"

  # Whether `root` has a shape of the old install's places: its keg, its opt path, an unpacked
  # release (`chief-V`: a version, then the end or a `-`, `+` or `.` suffix) or the archive
  # folder.
  defp old_shape?(plan, root) do
    archive = Path.join(plan.home, ".local/#{@old_name}")
    n = Regex.escape(@old_name)

    root =~ ~r{/Cellar/#{n}/[^/]+/libexec\z} or root =~ ~r{/opt/#{n}/libexec\z} or
      Path.basename(root) =~ ~r{\A#{n}-\d+\.\d+\.\d+([-+.].*)?\z} or
      String.starts_with?(root, archive <> "/")
  end

  # Whether `path` (a link's target, a command) lies under one of this install's roots: as
  # written (expanded), or once every link on the way is followed. Such a path is never the
  # old install's, whatever its shape.
  defp own_path?(plan, path) do
    path = Path.expand(path)
    real = real_path(path)

    Enum.any?(plan.own_roots, fn own ->
      own = Path.expand(own)
      under?(path, own) or under?(real, real_path(own))
    end)
  end

  defp under?(path, dir),
    do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  # `path` with each link on the way followed (as far as it is there; the rest as written).
  defp real_path(path), do: real_path(tl(Path.split(Path.expand(path))), "/", 0)

  defp real_path([], acc, _), do: acc
  defp real_path(rest, acc, n) when n > 40, do: Path.join([acc | rest])

  defp real_path([part | rest], acc, n) do
    next = Path.join(acc, part)

    case File.read_link(next) do
      {:ok, text} -> real_path(tl(Path.split(Path.expand(text, acc))) ++ rest, "/", n + 1)
      {:error, _} -> real_path(rest, next, n)
    end
  end

  # Each entry found, as `%{action: :remove | :leave, kind, what, path, why}`: the skill links,
  # the Amp plugin link, the Codex table. Reads only.
  defp harness(plan) do
    skill = [~r{\A(.+)/skills/#{@old_skill}/?\z}]

    plugin = [
      # a release of the old install, whose app was named as it was (lib/NAME-VSN)
      ~r{\A(.+)/lib/#{Regex.escape(@old_name)}-[^/]+/priv/amp/#{Regex.escape(@old_plugin)}\z},
      # elsewhere in an old place; a release's layout only by the pattern above, since a
      # release of another app there (lib/hub-VSN) is a build of this project
      ~r{\A(?!.*/lib/[^/]+/priv/amp/[^/]+\z)(.+)/amp/#{Regex.escape(@old_plugin)}\z}
    ]

    links = [
      {"Claude Code skill", Path.join([plan.home, ".claude/skills", @old_skill]), skill},
      {"Antigravity skill",
       Path.join([Hub.Setup.Antigravity.config_dir(plan.home), "skills", @old_skill]), skill},
      {"Amp plugin", Path.join([plan.home, ".config/amp/plugins", @old_plugin]), plugin}
    ]

    for({what, path, patterns} <- links, step = link_step(plan, what, path, patterns), do: step) ++
      List.wrap(codex_step(plan)) ++ client_steps(plan)
  end

  defp link_step(plan, what, path, patterns) do
    step = %{kind: :link, what: what, path: path}

    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} -> old_link_step(plan, step, patterns)
      {:ok, %File.Stat{type: type}} when type in [:directory, :regular] -> copy_step(step, type)
      other -> other_step(step, other)
    end
  end

  defp other_step(_step, {:error, :enoent}), do: nil

  defp other_step(step, {:ok, %File.Stat{type: type}}),
    do: Map.merge(step, %{action: :leave, why: "is a #{type}, not a link into the old install"})

  defp other_step(step, {:error, reason}),
    do:
      Map.merge(step, %{
        action: :leave,
        why: "cannot be checked (#{:file.format_error(reason)})"
      })

  # A copy the old setup made: the skill's folder holds its marker file, the plugin's copy
  # starts with its comment line. This build's setup marks its copies with its own name, so a
  # copy with the old mark is never this install's.
  defp copy_step(step, type) do
    if old_copy?(step.path, type) do
      mark = if type == :directory, do: "its #{@old_copy_marker} file", else: "its first line"

      Map.merge(step, %{
        kind: :copy,
        type: type,
        action: :remove,
        why: "a copy the old install's setup made (#{mark})"
      })
    else
      other_step(step, {:ok, %File.Stat{type: type}})
    end
  end

  defp old_copy?(path, :directory), do: File.regular?(Path.join(path, @old_copy_marker))

  defp old_copy?(path, :regular) do
    case File.open(path, [:read], &IO.read(&1, :line)) do
      {:ok, line} when is_binary(line) -> String.starts_with?(line, @old_copy_header)
      _ -> false
    end
  end

  defp old_link_step(plan, step, patterns) do
    path = step.path

    with {:ok, text} <- File.read_link(path) do
      target = Path.expand(text, Path.dirname(path))

      old? =
        not own_path?(plan, target) and
          Enum.any?(patterns, fn pattern ->
            case Regex.run(pattern, target) do
              [_, root] -> old_shape?(plan, root)
              nil -> false
            end
          end)

      if old? do
        there = if File.exists?(path), do: "", else: "; it leads nowhere"

        Map.merge(step, %{
          action: :remove,
          text: text,
          why: "a link to #{text(text)}, the old install's#{there}"
        })
      else
        Map.merge(step, %{action: :leave, why: "points to #{text(text)}, not the old install"})
      end
    else
      error -> other_step(step, error)
    end
  end

  # The hub's table in Codex's config.toml, when `--remove-codex` would take it out
  # (`Hub.Setup.CodexConfig.remove/1`: a client named hub run as `mcp`, no key of the user's) and
  # it is the old install's: `env_vars` naming the old variable that this build's list does
  # not, or its command under one of the old install's places. One that runs this install's
  # client and is the old setup's table exactly is replaced in place instead, its approvals kept.
  defp codex_step(plan) do
    path = Path.join(plan.codex_home, "config.toml")
    step = %{kind: :codex, what: "Codex MCP server", path: path}
    leave = fn why -> Map.merge(step, %{action: :leave, why: why}) end

    with nil <- Hub.Setup.Hooks.link_problem(path),
         {:ok, text} when is_binary(text) <- Hub.Setup.Hooks.read(path) do
      case Hub.Setup.CodexConfig.remove(text) do
        {:ok, _, nil} ->
          nil

        {:ok, removed, _shown} ->
          {command, env} = hub_table(text)

          case old_codex(plan, text, command, env, removed) do
            nil ->
              leave.(
                "[mcp_servers.hub] runs #{text(command)} with this build's env_vars, not the " <>
                  "old install"
              )

            {action, new, why} ->
              case Hub.Setup.Hooks.unwritable(path) do
                nil ->
                  Map.merge(step, %{action: action, old: text, new: new, why: why})

                {:error, problem} ->
                  leave.("[mcp_servers.hub] is the old install's, but " <> problem)
              end
          end

        {:left, why} ->
          leave.(why)

        {:error, why} ->
          leave.(why)
      end
    else
      {:ok, nil} -> nil
      {:error, why} -> leave.(why)
    end
  end

  # `{:remove | :replace, new_text, why}`, or nil: not the old install's.
  defp old_codex(plan, text, command, env, removed) do
    # a relative command would be judged against the cwd: only an absolute one is compared
    own = Path.type(command) == :absolute and own_path?(plan, command)

    under =
      case Regex.run(~r{\A(.+)/bin/hub\z}, command) do
        [_, root] -> old_shape?(plan, root)
        nil -> false
      end

    # no table this install writes names the old variable: one that does is the old setup's,
    # even when its command is this install's client (Homebrew's bin/hub is the same path)
    old_env? = @old_env in env and @old_env not in plan.codex_env_vars
    lists = "[mcp_servers.hub] lists #{@old_env} in env_vars, which this build does not"

    cond do
      old_env? and own ->
        case replaced_codex(text, command) do
          {:ok, new, what} ->
            {:replace, new,
             "#{lists}: the old install's table, for this install's client #{text(command)}; " <>
               "replaced in place by this build's (#{what}), Codex's tool approvals for it kept"}

          :error ->
            {:remove, removed, lists <> ": the old install's" <> approvals_go(text)}
        end

      own ->
        nil

      under ->
        {:remove, removed,
         "[mcp_servers.hub] runs #{text(command)}, the old install's" <> approvals_go(text)}

      old_env? ->
        {:remove, removed, lists <> ": the old install's" <> approvals_go(text)}

      true ->
        nil
    end
  end

  # The old setup's table, as an earlier build's for `Hub.Setup.CodexConfig.add/3`: replaced
  # from its header to its last key, a whole number of the user's as its timeout kept, every
  # other byte (Codex's approvals for it too) as it was. Only that table exactly: a value
  # edited by hand makes it someone else's, and the import removes it instead.
  defp replaced_codex(text, command) do
    earlier = [%{"args" => ["mcp", "--harness", "codex"], "env_vars" => @old_codex_env}]

    case Hub.Setup.CodexConfig.add(text, command, earlier) do
      {:ok, new, {:updated, what}} -> {:ok, new, what}
      _ -> :error
    end
  end

  defp approvals_go(text) do
    case Hub.Setup.CodexConfig.approvals(text) do
      0 -> ""
      n -> "; Codex's #{n} tool approval(s) for it go with it"
    end
  end

  # What the old setup wrote that runs the old install's client and is not the import's to
  # edit: Claude Code's and Amp's MCP servers are their own commands' to change, and a setup
  # of this install counts a hook or Antigravity entry of any client as the hub's, so it renews
  # one only once it is taken out. Each is named, with its lines; nothing here is written.
  defp client_steps(plan) do
    setup = Hub.CLI.command("hub.setup")
    agy = Hub.Setup.Antigravity.config_dir(plan.home)

    agy_again = agy_again(plan)

    [
      {"Claude Code hooks", Hub.Setup.Hooks.settings_path(plan.home, plan.claude_config_dir),
       &hook_clients(&1, :claude), "`#{setup} --remove-hooks`, then `#{setup} --hooks`"},
      {"Claude Code MCP server", Hub.Setup.Claude.config_path(plan.home, plan.claude_config_dir),
       &server_client(&1, "mcpServers"),
       "`#{Hub.Setup.Claude.line(Hub.Setup.Claude.remove_argv())}`, then `#{setup} --hooks`"},
      {"Amp MCP server", Hub.Setup.Amp.settings_path(plan.home, plan.amp_settings_file),
       &server_client(&1, "amp.mcpServers"),
       "`#{Hub.Setup.Amp.remove_line()}`, then the `amp mcp add` line that `#{setup}` prints"},
      {"Codex hooks", Path.join(plan.codex_home, "hooks.json"), &hook_clients(&1, :codex),
       "`#{setup} --remove-codex`, then `#{codex_again(plan)}`"},
      {"Antigravity MCP server", Path.join(agy, "mcp_config.json"),
       &server_client(&1, "mcpServers"), "`#{setup} --remove-antigravity`, then `#{agy_again}`"},
      {"Antigravity hook", Path.join(agy, "hooks.json"), &agy_hook_clients/1,
       "`#{setup} --remove-antigravity`, then `#{agy_again}`"}
    ]
    |> Enum.flat_map(fn {what, path, clients, again} ->
      with {:ok, text} when is_binary(text) <- Hub.Setup.Hooks.read(path),
           {:ok, %{} = doc} <- Jason.decode(text),
           [client | _] <- doc |> clients.() |> Enum.filter(&old_client?(plan, &1)) do
        [
          %{
            kind: :client,
            what: what,
            path: path,
            action: :leave,
            why:
              "runs #{text(client)}, the old install's client: once this install's hub has " <>
                "started, #{again}"
          }
        ]
      else
        _ -> []
      end
    end)
  end

  # `hub.setup --antigravity` with the choices the old setup recorded (listening, the rules)
  defp agy_again(plan) do
    "#{Hub.CLI.command("hub.setup")} --antigravity" <>
      if(recorded(plan, "antigravity_listen") == true, do: " --listen", else: "") <>
      if(match?([_ | _], recorded(plan, "allow_tools")), do: " --allow-tools", else: "")
  end

  # A client of the old install: `bin/hub` under one of its places, and not under this one's.
  defp old_client?(plan, command) do
    is_binary(command) and Path.type(command) == :absolute and
      case Regex.run(~r{\A(.+)/bin/hub\z}, command) do
        [_, root] -> old_shape?(plan, root) and not own_path?(plan, command)
        nil -> false
      end
  end

  # The client of each hook of the hub's in a hooks file (Claude Code's settings, Codex's
  # hooks.json): the exec form's command, else the command's first word.
  defp hook_clients(doc, kind) do
    for {_event, groups} <- map_at(doc, "hooks"),
        %{"hooks" => hooks} when is_list(hooks) <- List.wrap(groups),
        %{} = hook <- hooks,
        Hub.Setup.Hooks.ours?(hook, kind),
        uniq: true,
        do: hook_client(hook)
  end

  # Antigravity's hook named hub: event => handlers
  defp agy_hook_clients(doc) do
    for {_event, handlers} <- map_at(doc, "hub"),
        %{} = hook <- List.wrap(handlers),
        Hub.Setup.Hooks.ours?(hook, :antigravity),
        uniq: true,
        do: hook_client(hook)
  end

  defp server_client(doc, key) do
    case map_at(doc, key) do
      %{"hub" => %{"command" => command}} when is_binary(command) -> [command]
      _ -> []
    end
  end

  defp map_at(doc, key) do
    case doc[key] do
      %{} = map -> map
      _ -> %{}
    end
  end

  defp hook_client(%{"args" => _, "command" => command}), do: command

  defp hook_client(%{"command" => command}) do
    case String.trim_leading(command) do
      "'" <> rest -> rest |> String.split("' ", parts: 2) |> hd() |> String.replace(~S('\''), "'")
      ~S(") <> rest -> rest |> String.split(~S(" ), parts: 2) |> hd()
      plain -> plain |> String.split(~r/\s/, parts: 2) |> hd()
    end
  end

  # the command and env_vars of the hub's table (`Hub.Setup.CodexConfig.remove/1` found it ours)
  defp hub_table(text) do
    {:ok, stmts} = Hub.Setup.CodexConfig.scan(text)

    values =
      stmts
      |> Enum.drop_while(&(not match?(%{kind: :table, path: ["mcp_servers", "hub"]}, &1)))
      |> Enum.drop(1)
      |> Enum.take_while(&(&1.kind == :key))
      |> Map.new(&{&1.key, &1.value})

    command = with {:str, c} <- values["command"], do: c, else: (_ -> "")
    env = with {:arr, list} <- values["env_vars"], do: list, else: (_ -> [])
    {command, env}
  end

  # Removed (or, for a Codex table, replaced) after the ledger is in place, each checked again
  # right before: what fails is said, and the import stands. `{lines, failures}`, a failure as
  # `{step, why}`.
  defp clear_harness(plan) do
    plan.harness
    |> Enum.filter(&(&1.action in [:remove, :replace]))
    |> Enum.map(fn step ->
      done = if step.action == :replace, do: "replaced the old table in", else: "removed"

      case remove_entry(step) do
        :ok ->
          {"#{done} #{shown(step.path)} (#{step.what})", nil}

        {:error, why} ->
          {"not #{if step.action == :replace, do: "replaced", else: "removed"}: " <>
             "#{shown(step.path)} (#{step.what}): #{why}", {step, why}}
      end
    end)
    |> then(fn results ->
      {Enum.map(results, &elem(&1, 0)), for({_, failed} <- results, failed != nil, do: failed)}
    end)
  end

  # Each entry left, with the command that removes it by hand; and why not to import again.
  defp partial_why(plan, failed) do
    setup = Hub.CLI.command("hub.setup")

    Enum.map_join(failed, "; ", fn {step, why} ->
      by_hand =
        case step do
          %{kind: :link} -> "rm #{sh_quote(step.path)}"
          %{kind: :copy, type: :directory} -> "rm -rf #{sh_quote(step.path)}"
          %{kind: :copy} -> "rm #{sh_quote(step.path)}"
          %{kind: :codex} -> "`#{setup} --remove-codex`, then `#{codex_again(plan)}`"
        end

      "#{shown(step.path)} (#{step.what}): #{why}; remove it by hand: #{by_hand}"
    end) <>
      ". Do not run the import again with --force once this install's hub has started: it " <>
      "would put the old ledger back over the new one"
  end

  # `hub.setup --codex`, with `--allow-tools` in the form the old setup recorded for Codex
  # (its approvals go with a removed table, and this brings them back)
  defp codex_again(plan) do
    "#{Hub.CLI.command("hub.setup")} --codex" <> allow_flag(recorded(plan, "codex_allow"))
  end

  defp allow_flag(%{"tier" => "reply"}), do: " --allow-tools"
  defp allow_flag(%{"tier" => tier}) when tier in ["read", "all"], do: " --allow-tools=#{tier}"
  defp allow_flag(_), do: ""

  defp recorded(%{setup: %{record: %{} = record}}, key), do: record[key]
  defp recorded(_plan, _key), do: nil

  defp remove_entry(%{kind: :link, path: path, text: text}) do
    with {:ok, %File.Stat{type: :symlink}} <- File.lstat(path),
         {:ok, ^text} <- File.read_link(path) do
      case File.rm(path) do
        :ok -> :ok
        {:error, reason} -> {:error, "cannot remove it (#{:file.format_error(reason)})"}
      end
    else
      {:error, :enoent} -> :ok
      _ -> {:error, "it changed since the check and was left alone"}
    end
  end

  defp remove_entry(%{kind: :copy, path: path, type: type}) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: ^type}} ->
        if old_copy?(path, type), do: rm_copy(path, type), else: changed()

      {:error, :enoent} ->
        :ok

      _ ->
        changed()
    end
  end

  defp remove_entry(%{kind: :codex, path: path, old: old, new: new}) do
    with nil <- Hub.Setup.Hooks.link_problem(path) do
      if new == "" and not Hub.Setup.Hooks.link?(path),
        do: Hub.Setup.Hooks.delete(path, old, ""),
        else: Hub.Setup.Hooks.write(path, old, new)
    end
  end

  defp rm_copy(path, :regular) do
    case File.rm(path) do
      :ok -> :ok
      {:error, reason} -> {:error, "cannot remove it (#{:file.format_error(reason)})"}
    end
  end

  defp rm_copy(path, :directory) do
    case File.rm_rf(path) do
      {:ok, _} ->
        :ok

      {:error, reason, file} ->
        {:error, "cannot remove #{text(file)} in it (#{:file.format_error(reason)})"}
    end
  end

  defp changed, do: {:error, "it changed since the check and was left alone"}

  # ------------------------------------------------------------ what it says

  defp describe(plan) do
    head =
      "import the hub's ledger from #{plan.from} into this install" <>
        if(plan.dry_run, do: " (dry run: nothing is written)", else: "")

    [
      head,
      "  nothing of the old install may run during the import: no hub, and no task of a " <>
        "checkout install"
    ] ++
      db_lines(plan) ++
      leftover_lines(plan) ++
      build_lines(plan) ++
      tree_lines(plan, :names) ++
      tree_lines(plan, :held) ++
      tree_lines(plan, :listen_off) ++
      setup_lines(plan) ++ rest_lines(plan) ++ harness_lines(plan)
  end

  defp db_lines(%{db: nil}), do: []

  defp db_lines(%{db: db} = plan) do
    counts =
      [{db.calls, "calls"}, {db.endpoints, "endpoints"}]
      |> Enum.reject(&(elem(&1, 0) == nil))
      |> Enum.map(fn {n, what} -> "#{n} #{what}" end)

    how = if db.uri =~ "immutable=1", do: "", else: ", its -wal included"

    steps =
      [
        db.retired != [] &&
          "chief proper's tables, its #{length(db.retired)} retired migration(s) and its " <>
            "Oban jobs come out",
        case db.pending do
          0 -> "this build has no migration it lacks"
          n -> "#{n} migration(s) of this build run"
        end,
        "then it must be a new database of this build plus the hub's rows, or nothing is replaced"
      ]
      |> Enum.filter(&is_binary/1)

    [
      "  database  #{db.path} (#{db.size} bytes#{how}; " <>
        Enum.join(counts ++ ["#{length(db.versions)} migrations"], ", ") <> ")",
      "            -> #{plan.to_db}, copied by SQLite (VACUUM INTO) from a read-only connection",
      "            normalized on the copy, before anything is replaced: " <>
        Enum.join(steps, "; "),
      "            no copy from before those migrations is kept: the old folder, as it was, " <>
        "is then the only one"
    ] ++
      if(plan.dry_run,
        do: [
          "            dry run: it cannot check that normalization accepts the copy; the real " <>
            "run refuses, before it replaces anything, if it does not"
        ],
        else: []
      ) ++
      if plan.replaces,
        do: ["  replaces  #{plan.to_db}, kept first as #{plan.replaces}"],
        else: []
  end

  defp leftover_lines(plan) do
    for path <- plan.leftovers,
        do:
          "  leftover  #{path}: the copy of an import that was stopped before it ended; it " <>
            "stays (another import may be running), the rm -rf line below removes it"
  end

  defp build_lines(%{build: nil}), do: []

  defp build_lines(%{build: b}) do
    old =
      cond do
        b.old -> "#{b.src}: #{text(b.old)} last ran the old database"
        b.skipped -> "#{b.src} not read: #{b.skipped}"
        true -> "#{b.src}: none, so the build that last ran the old database is not known"
      end

    new =
      if b.text,
        do:
          "#{b.dest} (0600): this build's record (#{String.trim(b.text)}), as its start writes it",
        else: "no record beside the copy: this build's name could not be read"

    ["  build     " <> old, "            " <> new] ++
      if b.aside,
        do: ["            sets aside #{b.dest} (it described the database there) as #{b.aside}"],
        else: []
  end

  defp tree_lines(plan, key) do
    case plan[key] do
      nil ->
        []

      t ->
        bytes = t.files |> Enum.map(& &1.size) |> Enum.sum()

        modes =
          if key == :names, do: "files 0600", else: "files keep their mode, at most 0600"

        what =
          case t.files do
            [] ->
              "#{t.src}: nothing to copy"

            files ->
              "#{t.src}: #{length(files)} file(s), #{bytes} bytes -> #{t.dest} (folder 0700, #{modes})"
          end

        ["  #{String.pad_trailing(folder(key), 8)}  #{what}"] ++
          for(c <- t.conflicts, plan.force, do: "            replaces #{c}") ++
          for({rel, why} <- t.skipped, do: "            skipped #{Path.join(t.src, rel)}: #{why}")
    end
  end

  defp setup_lines(%{setup: nil}), do: []

  defp setup_lines(%{setup: %{skipped: why} = s}) when is_binary(why),
    do: ["  setup     skipped #{s.src}: #{why}"]

  defp setup_lines(%{setup: %{record: nil} = s}),
    do: ["  setup     #{s.src}: none (no setup was recorded there), nothing to copy"]

  defp setup_lines(%{setup: s} = plan) do
    r = s.record

    to =
      cond do
        s.same -> "#{s.dest} holds the same already"
        true -> "-> #{s.dest} (0600)"
      end

    ["  setup     #{s.src} (setup's record) #{to}"] ++
      if(s.replaces,
        do: ["            replaces #{s.dest}, kept first as #{s.replaces}"],
        else: []
      ) ++
      Enum.map(recorded_lines(r), &("            recorded: " <> &1)) ++
      Enum.map(first_start_lines(r, plan), &("            first start: " <> &1))
  end

  # The record's choices in words, each with its key; a key setup does not write is named.
  defp recorded_lines(r) do
    known =
      ~w(mode home claude_settings claude_version rearm rearm_added claude_allow codex_allow allow_tools antigravity_listen)

    [
      r["mode"] in ["link", "copy"] &&
        "the hub skill and the Amp plugin as #{if r["mode"] == "link", do: "links", else: "copies"} " <>
          "(mode), for the home #{text(r["home"])} (home)",
      is_binary(r["claude_settings"]) &&
        "Claude Code's hooks file #{text(r["claude_settings"])} (claude_settings)",
      is_binary(r["claude_version"]) &&
        "Claude Code #{text(r["claude_version"])} as setup read it (claude_version)",
      r["rearm"] == false && "re-arm off: the re-arm hook entries are not added (rearm)",
      is_binary(r["rearm_added"]) &&
        "the re-arm hook entries added to #{text(r["rearm_added"])} (rearm_added)",
      allow_line(r["claude_allow"], "Claude Code", "claude_allow"),
      allow_line(r["codex_allow"], "Codex", "codex_allow"),
      is_list(r["allow_tools"]) &&
        "agy's rules for the hub's tools: " <>
          if(r["allow_tools"] == [],
            do: "chosen, none written yet",
            else: Enum.map_join(r["allow_tools"], ", ", &text/1)
          ) <> " (allow_tools)",
      r["antigravity_listen"] == true && "Antigravity listens (antigravity_listen)"
    ]
    |> Enum.filter(&is_binary/1)
    |> Kernel.++(
      case Map.keys(r) -- known do
        [] -> []
        other -> ["#{Enum.map_join(Enum.sort(other), ", ", &text/1)} (copied as they are)"]
      end
    )
  end

  defp allow_line(%{"file" => file} = a, who, key) do
    wrote =
      case List.wrap(a["wrote"]) do
        [] -> ""
        list -> ": " <> Enum.map_join(list, ", ", &text/1)
      end

    "#{who}'s allow rules in #{text(file)}#{wrote} (#{key})"
  end

  defp allow_line(_, _who, _key), do: nil

  # What the start refresh (`Hub.Setup.refresh/2`) does with that record.
  defp first_start_lines(r, plan) do
    setup = Hub.CLI.command("hub.setup")
    settings = r["claude_settings"] || Path.join(plan.home, ".claude/settings.json")

    [
      r["mode"] in ["link", "copy"] &&
        "#{if r["mode"] == "link", do: "links", else: "copies"} the hub skill into " <>
          "~/.claude/skills and the Amp plugin into ~/.config/amp/plugins (where Claude Code " <>
          "and Amp are found), and renews the Antigravity skill link when one of this " <>
          "install's is there",
      is_list(r["allow_tools"]) && "allows agy any hub tool this release adds (allow_tools)",
      cond do
        r["rearm"] == false ->
          nil

        r["rearm_added"] == settings ->
          "no re-arm entries: recorded as added to #{text(settings)}"

        true ->
          "adds the re-arm hook entries to #{text(settings)} once, when the hub's " <>
            "SessionStart and Stop entries there run this install's client"
      end,
      "not the hooks, MCP servers, Codex's part or allow rules of Claude Code and Codex: " <>
        "`#{setup} --dry-run` after the start says what is left"
    ]
    |> Enum.filter(&is_binary/1)
  end

  # a value of the record as text, with no control character reaching the terminal
  defp text(v) when is_binary(v), do: String.replace(v, ~r/[\x00-\x1f\x7f]/, "?")
  defp text(v), do: v |> inspect() |> text()

  @left_out_why [
    process: "per process or session, dead after the restart every session needs",
    logs: "the old install's logs",
    socket: "the old hub's socket",
    copies: "the old database's copies; this install keeps its own",
    other: "not part of the ledger"
  ]

  defp rest_lines(%{left_out: []}), do: []

  defp rest_lines(plan) do
    groups = Enum.group_by(plan.left_out, &left_out_kind/1)

    lines =
      for {kind, why} <- @left_out_why,
          entries = groups[kind],
          entries != nil,
          do: "#{Enum.join(entries, ", ")}: #{why}"

    ["  left out  " <> hd(lines)] ++
      Enum.map(tl(lines), &("            " <> &1)) ++
      ["            (all of it stays in #{plan.from})"]
  end

  defp left_out_kind(entry) do
    name = String.trim_trailing(entry, "/")

    cond do
      name in ~w(hub/claude hub/codex hub/rearm hub/antigravity hub/listen) -> :process
      name == "logs" -> :logs
      name == "hub.sock" -> :socket
      String.starts_with?(name, @old_db <> ".") and String.ends_with?(name, ".bak") -> :copies
      true -> :other
    end
  end

  defp harness_lines(%{harness: []} = plan),
    do: [
      "  harness   nothing of the old install's in #{shown(plan.home)}/.claude/skills, " <>
        ".gemini/config/skills, .config/amp/plugins or #{shown(plan.codex_home)}/config.toml, " <>
        "and no client of its in the hooks and MCP servers setup wrote"
    ]

  defp harness_lines(plan) do
    setup = Hub.CLI.command("hub.setup")
    removes = Enum.filter(plan.harness, &(&1.action == :remove))

    next =
      for step <- removes, step.what in ["Antigravity skill", "Codex MCP server"] do
        if step.what == "Antigravity skill",
          do:
            "the first start does not make the Antigravity skill link again: `#{agy_again(plan)}` does",
          else: codex_next(plan)
      end

    [
      "  harness   what the old install left that a setup of this one would refuse, removed " <>
        "after the copy (never written here: the first start and `#{setup}` write this install's own)"
    ] ++
      for step <- plan.harness do
        case step.action do
          :remove -> "            remove #{shown(step.path)} (#{step.what}): #{step.why}"
          :replace -> "            replace #{shown(step.path)} (#{step.what}): #{step.why}"
          :leave -> "            left: #{shown(step.path)} (#{step.what}) #{step.why}"
        end
      end ++ Enum.map(next, &("            then: " <> &1))
  end

  # Codex's approvals for the hub's tools go with the table; `--allow-tools`, in the form the
  # old setup recorded, gives them again
  defp codex_next(plan) do
    case recorded(plan, "codex_allow") |> allow_flag() do
      "" ->
        "`#{codex_again(plan)}` adds this install's table (Codex asks about the hub's tools " <>
          "again: its approvals went with the old table)"

      flag ->
        "`#{codex_again(plan)}` adds this install's table and gives Codex's approvals for " <>
          "the hub's tools again (they went with the old table; `#{String.trim(flag)}` as the " <>
          "old setup recorded it)"
    end
  end

  defp shown(path), do: Hub.CLI.home(path)

  # What nothing of ours removes, with the command that does; and the order of the move.
  # A folder this install itself lives in (or under) is never given an `rm -rf` line: an
  # archive install of this build sits in ~/.local/chief too, and a Homebrew one named chief
  # logs to var/log/chief.
  defp last_lines(plan) do
    archive = Path.join(plan.home, ".local/#{@old_name}")
    n = Regex.escape(@old_name)
    brew_own? = Enum.any?(plan.own_roots, &(&1 =~ ~r{/(Cellar|opt)/#{n}(/|\z)}))
    others = Enum.filter(plan.left_out, &(left_out_kind(&1) == :other))

    data =
      cond do
        plan.from == plan.home or holds_own?(plan, plan.from) ->
          false

        others != [] ->
          "not named: #{sh_path(plan.from, plan.home)} also holds #{Enum.join(others, ", ")}, " <>
            "not part of the ledger"

        true ->
          "rm -rf #{sh_path(plan.from, plan.home)}"
      end

    # only a log folder that is there, named as it is (no `brew` run in a printed command)
    logs =
      for prefix <- plan.brew_prefixes,
          dir = Path.join(prefix, "var/log/#{@old_name}"),
          File.dir?(dir),
          do:
            {"the old log folder:    ", not brew_own?,
             "rm -rf #{sh_quote(dir)}  (Homebrew's service log)"}

    rm =
      [{"the old data folder:   ", data != false, data}] ++
        logs ++
        [
          {"the old archive folder:", not holds_own?(plan, archive),
           "rm -rf #{sh_path(archive, plan.home)}  (if there)"}
        ] ++
        for path <- plan.leftovers,
            do:
              {"a stopped import's copy:", true,
               "rm -rf #{sh_quote(path)}  (once no import runs)"}

    ["nothing of ours removes these; each goes with its command once you no longer need it:"] ++
      for {what, ok?, cmd} <- rm do
        if ok?, do: "  #{what} #{cmd}", else: "  #{what} not named: this install lives there too"
      end ++
      [
        if(plan.dry_run,
          do:
            "order: install, import, start: run this without --dry-run before this install's first start",
          else: "order: install, import, start: this install's hub can start now"
        )
      ]
  end

  # whether `dir` is one of this install's roots or holds one
  defp holds_own?(plan, dir) do
    dir = Path.expand(dir)

    Enum.any?(plan.own_roots, fn own ->
      own = Path.expand(own)
      own == dir or String.starts_with?(own, dir <> "/")
    end)
  end

  defp sh_path(path, home) do
    if String.starts_with?(path, home <> "/"),
      do: "~/" <> sh_quote(String.replace_prefix(path, home <> "/", "")),
      else: sh_quote(path)
  end

  defp sh_quote(s) do
    if s =~ ~r{\A[A-Za-z0-9_./@%+=:,-]+\z},
      do: s,
      else: "'" <> String.replace(s, "'", "'\\''") <> "'"
  end

  # ------------------------------------------------------------ the import

  defp import!(plan, lines) do
    dir = Path.dirname(plan.to_db)
    Hub.Release.mkdir_private!(dir)
    tmp = Path.join(dir, ".import-" <> rand())
    File.mkdir!(tmp)

    imported =
      try do
        File.chmod!(tmp, 0o700)
        copy = Path.join(tmp, "chief.db")
        :ok = vacuum_into(plan.db.uri, [mode: :readonly], copy, plan.db.path)
        File.chmod!(copy, 0o600)
        :ok = verify(copy, plan.db)

        # the copy, closed and whole, made a new database of this build plus the hub's rows,
        # here in the 0700 folder and before anything in the target is replaced; its versions
        # change, so only integrity and the calls are checked again
        report = normalize!(copy, plan, tmp)
        :ok = verify_normalized(copy, plan.db)
        File.chmod!(copy, 0o600)

        # a hub started since the plan was made would write into what is replaced below
        if (late = check_hubs(%{plan | refusals: []}).refusals) != [],
          do:
            raise(Enum.join(late, "; ") <> " (it started after the checks; nothing was replaced)")

        # and one started and stopped again may have made the database the plan found absent
        if plan.replaces == nil and Enum.any?(["", "-wal"], &(size(plan.to_db <> &1) != nil)),
          do:
            raise(
              "#{plan.to_db} is there now, made after the checks (a hub of this install " <>
                "started?): nothing was replaced. Run the import again to see what it holds"
            )

        # the imported database's build record, written while nothing is replaced yet
        record = Path.join(tmp, "build")
        if plan.build.text, do: Hub.Release.write_record!(record, plan.build.text)

        kept = if plan.replaces, do: keep_replaced(plan)
        kept_trees = for key <- Keyword.keys(@trees), do: keep_conflicts(plan, key)
        kept_setup = keep_setup(plan.setup)

        names = copy_tree(plan.names, fn _mode -> 0o600 end)
        held = copy_tree(plan.held, &Bitwise.band(&1, 0o600))
        listen_off = copy_tree(plan.listen_off, &Bitwise.band(&1, 0o600))
        setup = copy_setup(plan.setup)

        # a -wal or -shm left by the database replaced would be read as part of the new one
        for side <- ["-wal", "-shm", "-journal"],
            size(plan.to_db <> side) != nil,
            do: File.rm!(plan.to_db <> side)

        File.rename!(copy, plan.to_db)

        # the database is in place from here: what follows is said, not raised. The record of
        # the database replaced goes with it (only now: a rename that failed leaves both as
        # they were); the imported one's comes after it
        build_aside =
          if plan.build.aside && match?({:ok, _}, File.lstat(plan.build.dest)),
            do: File.rename(plan.build.dest, plan.build.aside)

        record_failed =
          case build_aside do
            {:error, why} ->
              "the build record that was there could not be set aside " <>
                "(#{:file.format_error(why)}): it stays as #{plan.build.dest}" <>
                if(plan.build.text, do: ", and the imported one was not put there", else: "")

            _ ->
              with true <- plan.build.text != nil,
                   {:error, why} <- File.rename(record, plan.build.dest) do
                "the build record could not be put beside it (#{:file.format_error(why)}): " <>
                  "the database has none"
              else
                _ -> nil
              end
          end

        {:ok,
         [
           "imported: #{plan.to_db} (#{plan.db.calls || 0} calls), #{names} name secret(s), " <>
             "#{held} held item(s), #{listen_off} listen-off file(s)" <>
             if(setup, do: ", setup's record", else: "") <>
             if(plan.build.text && record_failed == nil, do: ", the build record", else: ""),
           normalized_line(report)
         ] ++
           gone_lines(report) ++
           if(record_failed, do: [record_failed], else: []) ++
           if(kept, do: ["the database it replaced is kept as #{kept}"], else: []) ++
           if(build_aside == :ok,
             do: ["the build record that was there is kept as #{plan.build.aside}"],
             else: []
           ) ++
           for(k <- kept_trees, k != nil, do: "the files it replaced are kept in #{k}") ++
           if(kept_setup, do: ["the setup record it replaced is kept as #{kept_setup}"], else: [])}
      rescue
        e -> {:error, Exception.message(e)}
      after
        File.rm_rf(tmp)
      end

    case imported do
      {:error, why} ->
        {:error, lines, why}

      {:ok, done} ->
        # only once the ledger is in place; a failure here leaves the import as it is
        {cleared, failed} = clear_harness(plan)
        lines = lines ++ done ++ cleared ++ last_lines(plan)

        case failed do
          [] -> {:ok, lines}
          _ -> {:partial, lines, partial_why(plan, failed)}
        end
    end
  end

  # Normalize opens the copy through its own Hub.Repo, whose registry belongs to :ecto; a mix
  # task has only loaded the configuration. Its new database to compare with is made in `tmp`,
  # so that it goes with the copy. Anything but `{:ok, report}` raises, so that nothing is
  # replaced.
  defp normalize!(copy, plan, tmp) do
    start_repo_apps!()

    result =
      try do
        Normalize.run(copy, migrations: plan.migrations, tmp_dir: tmp)
      catch
        :exit, reason ->
          {:error, "normalizing the copy stopped: #{Exception.format_exit(reason)}"}
      end

    case result do
      {:ok, %{} = report} ->
        report

      # Normalize's advice to remove a half-done copy is the import's own step
      {:error, why} when is_binary(why) ->
        why = String.replace_suffix(why, "; " <> Normalize.half_done(), "")
        raise "#{why} (the import removes its copy); nothing was replaced"

      other ->
        raise "normalizing the copy of #{plan.db.path} gave #{inspect(other)}; nothing was " <>
                "replaced"
    end
  end

  defp start_repo_apps! do
    with {:ok, _} <- Application.ensure_all_started(:ecto_sql),
         {:ok, _} <- Hub.Repo.__adapter__().ensure_all_started(Hub.Repo.config(), :temporary) do
      :ok
    else
      {:error, why} ->
        raise "could not start what normalizing the copy needs (#{inspect(why)}); nothing " <>
                "was replaced"
    end
  end

  # what normalization did, from its report
  defp normalized_line(%{changed: false}),
    do: "normalized: the copy was a new database of this build already, nothing changed"

  defp normalized_line(r) do
    dropped = if r.dropped == [], do: "none", else: Enum.join(r.dropped, ", ")

    "normalized: chief proper's tables dropped: #{dropped}; retired migration versions " <>
      "removed: #{length(r.versions)}; Oban jobs of chief's queues removed: #{r.jobs}; " <>
      "migrations of this build run: #{length(r.migrated)}"
  end

  # rows of the hub naming the kind `agent` (chief's agents), which this hub no longer has
  defp gone_lines(%{gone_kind: %{calls: 0, endpoints: 0}}), do: []

  defp gone_lines(%{gone_kind: g}),
    do: [
      "kept: #{g.calls} call(s) and #{g.endpoints} endpoint(s) of the kind agent (chief's " <>
        "agents), which this hub no longer has: it shows them as gone"
    ]

  defp gone_lines(_report), do: []

  # setup's record, as read; true when written (nil: none, or the same already there)
  defp copy_setup(%{record: %{}, same: false, text: text, dest: dest}) do
    Hub.Release.mkdir_private!(Path.dirname(dest))
    Hub.Release.write_record!(dest, text)
    true
  end

  defp copy_setup(_setup), do: nil

  # the record --force replaces, kept as it is (0600) beside it; nil for none
  defp keep_setup(%{replaces: keep, dest: dest}) when is_binary(keep) do
    Hub.Release.write_record!(keep, File.read!(dest))
    keep
  end

  defp keep_setup(_setup), do: nil

  # The database the target holds, copied as it is before it is replaced (SQLite's copy too).
  defp keep_replaced(plan) do
    dir = Path.join(Path.dirname(plan.to_db), ".import-" <> rand())
    File.mkdir!(dir)

    try do
      File.chmod!(dir, 0o700)
      copy = Path.join(dir, "db")
      :ok = vacuum_into(plan.to_db, [], copy, plan.to_db)
      File.chmod!(copy, 0o600)
      File.rename!(copy, plan.replaces)
      plan.replaces
    after
      File.rm_rf(dir)
    end
  end

  # The name secrets, held items and listen-off files --force replaces, copied as they are (0600, in a 0700
  # folder) into hub/KEY.before-import-STAMP, outside the folder the hub reads; nil for none.
  defp keep_conflicts(plan, key) do
    case Map.fetch!(plan, key) do
      %{conflicts: [_ | _] = conflicts, dest: dest} ->
        keep = unique(Path.join(plan.to_hub, "#{folder(key)}.before-import-#{plan.stamp}"))

        for target <- conflicts do
          to = Path.join(keep, Path.relative_to(target, dest))
          Hub.Release.mkdir_private!(Path.dirname(to))
          File.chmod!(Path.dirname(to), 0o700)
          File.write!(to, "", [:exclusive])
          File.chmod!(to, 0o600)
          File.write!(to, File.read!(target))
        end

        File.chmod!(keep, 0o700)
        keep

      _ ->
        nil
    end
  end

  defp vacuum_into(source, open_opts, dest, shown) do
    with_db(source, open_opts, fn conn ->
      {:ok, stmt} = Sqlite3.prepare(conn, "VACUUM INTO ?1")

      try do
        :ok = Sqlite3.bind(stmt, [dest])

        case Sqlite3.step(conn, stmt) do
          :done -> :ok
          {:error, why} -> raise Exqlite.Error, message: why
        end
      after
        Sqlite3.release(conn, stmt)
      end
    end)
    |> case do
      :ok -> :ok
      {:error, {:sqlite, why}} -> raise "could not copy #{shown}: #{why}"
    end
  end

  defp verify(copy, db) do
    with_db(copy, [], fn conn ->
      tables = MapSet.new(column(conn, "SELECT name FROM sqlite_master WHERE type = 'table'"))

      cond do
        column(conn, "PRAGMA integrity_check") != ["ok"] ->
          raise "the copy of #{db.path} fails SQLite's integrity_check; nothing was replaced"

        Enum.sort(column(conn, "SELECT version FROM schema_migrations")) != db.versions or
            count(conn, tables, "hub_calls") != db.calls ->
          raise "the copy of #{db.path} does not hold what it does; nothing was replaced"

        true ->
          :ok
      end
    end)
    |> readable!()
  end

  # after normalization: whole, and the calls the old database holds (its versions changed)
  defp verify_normalized(copy, db) do
    with_db(copy, [], fn conn ->
      tables = MapSet.new(column(conn, "SELECT name FROM sqlite_master WHERE type = 'table'"))
      calls = count(conn, tables, "hub_calls") || 0

      cond do
        column(conn, "PRAGMA integrity_check") != ["ok"] ->
          raise "the normalized copy of #{db.path} fails SQLite's integrity_check; nothing " <>
                  "was replaced"

        calls != (db.calls || 0) ->
          raise "the normalized copy of #{db.path} holds #{calls} calls, not " <>
                  "#{db.calls || 0}; nothing was replaced"

        true ->
          :ok
      end
    end)
    |> readable!()
  end

  defp readable!(:ok), do: :ok

  defp readable!({:error, {:sqlite, why}}),
    do: raise("could not read the copy: #{why}; nothing was replaced")

  defp copy_tree(%{files: files, src: src, dest: dest}, mode) do
    Hub.Release.mkdir_private!(dest)
    File.chmod!(dest, 0o700)

    for f <- files do
      target = Path.join(dest, f.rel)
      parent = Path.dirname(target)
      Hub.Release.mkdir_private!(parent)
      File.chmod!(parent, 0o700)
      data = File.read!(Path.join(src, f.rel))
      tmp = Path.join(parent, "." <> rand())
      File.write!(tmp, "", [:exclusive])

      try do
        # written while 0600 (a held item may be 0400), then given its own mode
        File.chmod!(tmp, 0o600)
        File.write!(tmp, data)
        File.chmod!(tmp, mode.(f.mode))
        File.touch!(tmp, f.mtime)
        File.rename!(tmp, target)
      after
        File.rm(tmp)
      end
    end

    length(files)
  end

  defp rand, do: Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

  # ------------------------------------------------------------ SQLite

  defp with_db(path, open_opts, fun) do
    case Sqlite3.open(path, open_opts) do
      {:ok, conn} ->
        try do
          fun.(conn)
        rescue
          e in Exqlite.Error -> {:error, {:sqlite, Exception.message(e)}}
        after
          Sqlite3.close(conn)
        end

      {:error, why} ->
        {:error, {:sqlite, why}}
    end
  end

  defp column(conn, sql) do
    {:ok, stmt} =
      case Sqlite3.prepare(conn, sql) do
        {:ok, _} = ok -> ok
        {:error, why} -> raise Exqlite.Error, message: why
      end

    try do
      case Sqlite3.fetch_all(conn, stmt) do
        {:ok, rows} -> Enum.map(rows, &hd/1)
        {:error, why} -> raise Exqlite.Error, message: why
      end
    after
      Sqlite3.release(conn, stmt)
    end
  end
end
