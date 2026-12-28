defmodule Hub.LedgerImportTest do
  # Hub.LedgerImport (`mix hub.import_ledger`) between two throwaway data folders: an old one
  # built here (a migrated database, secrets, held items, the listen-off list, setup's record
  # and the rest of a data folder) and a new one given as the target's database and socket,
  # with a throwaway home for the harnesses' files. Never the real home, never a real hub (a
  # listening socket stands in for one).
  # The old database is what a released chief makes: all 32 migrations of
  # test/fixtures/migrations_before_extraction, chief proper's 14 retired ones included. One
  # test has a database of this build's 18 only. The migrations are compiled once more for the
  # template databases: not async (the compiler option is global; Hub.ReleaseMigrateTest does
  # the same).
  use ExUnit.Case, async: false

  alias Hub.LedgerImport
  alias Hub.LedgerImport.Normalize

  # HubCli comes from the client compiled in setup_all, after this module
  @compile {:no_warn_undefined, [HubCli]}
  alias Exqlite.Sqlite3

  @moduletag :capture_log
  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @secret "s3cret-of-alice"
  @before_extraction Path.expand("../fixtures/migrations_before_extraction", __DIR__)
  # the old install's app, as its releases name their folder (lib/NAME-VSN)
  @old_app "chief"

  setup_all do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)
    Hub.Test.Helpers.compile_client!(@script)

    # short: a unix socket path is limited to 104 bytes on macOS
    root = Path.join("/tmp", "hi-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    template = Path.join(root, "template.db")
    template18 = Path.join(root, "template18.db")

    for {db, migrations} <- [{template, @before_extraction}, {template18, nil}] do
      with_repo(db, fn pid ->
        if migrations,
          do:
            Ecto.Migrator.run(Hub.Repo, migrations, :up, all: true, dynamic_repo: pid, log: false),
          else: Ecto.Migrator.run(Hub.Repo, :up, all: true, dynamic_repo: pid, log: false)

        # all in the main file: the pool may close its connection only after this returns
        Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
      end)
    end

    Code.compiler_options(ignore_module_conflict: previous)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, template: template, template18: template18}
  end

  setup %{root: root, template: template} do
    base = Path.join(root, "#{System.unique_integer([:positive])}")
    old = Path.join(base, "old")
    new = Path.join(base, "new")
    home = Path.join(base, "home")
    File.mkdir_p!(old)
    File.mkdir_p!(home)
    File.chmod!(base, 0o700)
    File.chmod!(old, 0o700)
    old_folder!(old, template, home)
    # a Homebrew prefix of its own: the real ones' log folders are never looked at
    harness = [
      home: home,
      codex_home: Path.join(home, ".codex"),
      # setup's variables for these files, never the real ones
      claude_config_dir: nil,
      amp_settings_file: nil,
      own_roots: [],
      brew_prefixes: [Path.join(base, "brew")],
      # this build's name, as the start writes it beside the database
      build: "agent-hub 0.2.0-pre.1 (commit abcdef1)"
    ]

    %{
      old: old,
      new: new,
      base: base,
      home: home,
      harness: harness,
      opts: [database: Path.join(new, "chief.db"), socket: Path.join(new, "hub.sock")] ++ harness
    }
  end

  # setup's record as the old install left it, made for the import's own home
  defp record(home),
    do: %{
      "mode" => "link",
      "home" => home,
      "claude_settings" => Path.join(home, ".claude/settings.json"),
      "claude_version" => "2.1.140",
      "allow_tools" => ["agents", "ask"],
      "antigravity_listen" => true
    }

  # An old data folder as an install leaves it: the database (one session name owned by a
  # secret, one call), the secrets, held items, and what the import leaves out.
  defp old_folder!(old, template, home) do
    db = Path.join(old, "chief.db")
    File.cp!(template, db)
    File.chmod!(db, 0o600)

    sql!(db, [
      "INSERT INTO hub_endpoints (name, kind, secret_hash, inserted_at, updated_at) VALUES " <>
        "('alice', 'session', '#{hash(@secret)}', '2026-12-01T00:00:00.000000Z', " <>
        "'2026-12-01T00:00:00.000000Z')",
      "INSERT INTO hub_calls (from_name, from_kind, to_name, to_kind, body, deadline_at, " <>
        "inserted_at, updated_at) VALUES ('alice', 'session', 'bob', 'session', 'hello', " <>
        "'2026-12-02T00:00:00.000000Z', '2026-12-01T00:00:00.000000Z', '2026-12-01T00:00:00.000000Z')"
    ])

    write!(Path.join([old, "hub", "names", "alice"]), @secret <> "\n", 0o600)
    write!(Path.join([old, "hub", "names", "bob"]), "s3cret-of-bob\n", 0o600)
    # an unfinished save's temp file
    write!(Path.join([old, "hub", "names", "alice~x1"]), "half", 0o600)
    write!(Path.join([old, "hub", "held", "alice~20261201"]), ~s({"answers":[]}), 0o400)
    write!(Path.join([old, "hub", "held", "unshown", "bob~20261130"]), "cut text", 0o600)
    write!(Path.join([old, "hub", "held", ".tmpwrite"]), "", 0o600)
    write!(Path.join([old, "hub", "claude", "4242"]), ~s({"session":"x"}), 0o600)
    write!(Path.join([old, "hub", "codex", "4343"]), ~s({"thread":"t"}), 0o600)
    write!(Path.join([old, "hub", "rearm", "4242"]), "{}", 0o600)
    write!(Path.join([old, "hub", "listen", "alice"]), "", 0o600)
    write!(Path.join([old, "hub", "listen-off", "folders"]), "/srv/work/x\n", 0o640)
    write!(Path.join([old, "hub", "listen-off", ".folders~x1"]), "half", 0o600)
    write!(Path.join(old, "hub-setup.json"), Jason.encode!(record(home)) <> "\n", 0o600)
    write!(Path.join([old, "logs", "hub.log"]), "a line\n", 0o600)
    write!(Path.join(old, "chief.db.build"), "chief 0.1.0-pre.9 (commit 9999999)\n", 0o600)
    write!(Path.join(old, "chief.db.0.1.0-pre.8-e6a6777.bak"), "old copy", 0o600)
    write!(Path.join(old, "notes.txt"), "mine", 0o600)

    for dir <- ["hub", "hub/names", "hub/held", "hub/held/unshown", "hub/listen-off", "logs"],
        do: File.chmod!(Path.join(old, dir), 0o700)

    # the socket a stopped hub leaves: a file nothing answers on
    stale = Path.join(old, "hub.sock")
    {:ok, l} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(stale)})
    :ok = :gen_tcp.close(l)
  end

  defp write!(path, text, mode) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    File.chmod!(path, mode)
  end

  defp hash(secret), do: :crypto.hash(:sha256, secret) |> Base.encode16(case: :lower)

  defp sql!(db, statements) do
    {:ok, conn} = Sqlite3.open(db)
    for s <- statements, do: :ok = Sqlite3.execute(conn, s)
    :ok = Sqlite3.close(conn)
  end

  # read-write: a read-only connection to a WAL database leaves a -wal and -shm behind
  defp rows(db, sql) do
    {:ok, conn} = Sqlite3.open(db)
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    :ok = Sqlite3.close(conn)
    rows
  end

  defp with_repo(db, fun) do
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

  # Every entry under `dir` (and `dir` itself): kind, size, mode, mtime, ctime, inode and the
  # bytes of each file. Equal before and after: nothing was made, removed or changed there.
  defp snapshot(dir) do
    paths = [dir | Path.wildcard(Path.join(dir, "**"), match_dot: true)]

    for path <- paths, into: %{} do
      {:ok, st} = File.lstat(path, time: :posix)
      bytes = if st.type == :regular, do: :crypto.hash(:sha256, File.read!(path))

      {Path.relative_to(path, dir),
       {st.type, st.size, st.mode, st.mtime, st.ctime, st.inode, bytes}}
    end
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp listen!(path) do
    {:ok, l} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(path)}, active: false)
    on_exit(fn -> :gen_tcp.close(l) end)
    l
  end

  test "the data-folder table names the release paths and every persistent import target",
       %{old: old, new: new, harness: harness} do
    previous = System.get_env("HUB_HOME")

    on_exit(fn ->
      if previous, do: System.put_env("HUB_HOME", previous), else: System.delete_env("HUB_HOME")
    end)

    System.put_env("HUB_HOME", new)

    config =
      Config.Reader.read!(Path.expand("../../config/runtime.exs", __DIR__), env: :prod)[:hub]

    assert Path.dirname(config[Hub.Repo][:database]) == new
    assert Path.dirname(config[:hub_socket]) == new
    opts = [database: config[Hub.Repo][:database], socket: config[:hub_socket]] ++ harness
    plan = LedgerImport.plan(old, opts)
    assert plan.refusals == []

    # The import knows both the build stamp beside the ledger and the trees under hub/.
    targets =
      for {_, %{dest: dest} = item} <- plan,
          do: dest <> if(Map.has_key?(item, :files), do: "/", else: "")

    # the marker of an unfinished upgrade (Hub.Release): never brought along, but there to meet
    marker = plan.to_db <> ".upgrading"
    paths = [plan.to_db, marker, plan.to_socket, config[:log_dir] <> "/" | targets]
    names = Enum.map(paths, &String.replace_prefix(&1, new <> "/", ""))

    # Only literal first-column paths, not per-session state or the <build> backup pattern.
    reference = File.read!(Path.expand("../../docs/hub-reference.md", __DIR__))
    [_, table] = Regex.run(~r/\| In the data folder \|.*?\n(.*?)\n\n/s, reference)
    documented = for [_, name] <- Regex.scan(~r/^\| `([^`<>]+)`/m, table), do: name
    assert Enum.sort(documented) == Enum.sort(names)
  end

  test "copies the database, the secrets and the held items, and leaves the old folder as it was",
       %{old: old, new: new, home: home, opts: opts, template18: template18} do
    before = snapshot(old)
    assert {:ok, lines} = LedgerImport.run(old, opts)
    assert snapshot(old) == before

    db = Path.join(new, "chief.db")
    assert rows(db, "SELECT name, secret_hash FROM hub_endpoints") == [["alice", hash(@secret)]]

    assert rows(db, "SELECT from_name, to_name, body FROM hub_calls") == [
             ["alice", "bob", "hello"]
           ]

    assert rows(db, "PRAGMA integrity_check") == [["ok"]]
    assert mode(db) == 0o600
    # a released chief's database, normalized: chief proper's retired migrations and tables
    # are out, its versions are this build's
    assert rows(db, "SELECT version FROM schema_migrations ORDER BY version") ==
             rows(template18, "SELECT version FROM schema_migrations ORDER BY version")

    assert rows(db, "SELECT count(*) FROM sqlite_master WHERE name = 'agents'") == [[0]]

    # this build's record beside the imported database (0600), not the old one's
    assert File.read!(db <> ".build") == "agent-hub 0.2.0-pre.1 (commit abcdef1)\n"
    assert mode(db <> ".build") == 0o600

    names = Path.join([new, "hub", "names"])
    held = Path.join([new, "hub", "held"])
    assert File.ls!(names) |> Enum.sort() == ["alice", "bob"]
    assert File.read!(Path.join(names, "alice")) == @secret <> "\n"
    assert File.ls!(held) |> Enum.sort() == ["alice~20261201", "unshown"]
    assert File.read!(Path.join([held, "unshown", "bob~20261130"])) == "cut text"

    for dir <- [Path.join(new, "hub"), names, held, Path.join(held, "unshown")],
        do: assert(mode(dir) == 0o700, dir)

    for f <- ["alice", "bob"], do: assert(mode(Path.join(names, f)) == 0o600)
    # a held item keeps its mode (at most 0600) and its time
    assert mode(Path.join(held, "alice~20261201")) == 0o400

    assert File.stat!(Path.join(held, "alice~20261201"), time: :posix).mtime ==
             File.stat!(Path.join([old, "hub", "held", "alice~20261201"]), time: :posix).mtime

    # the listen-off list: the folder 0700, its file at most 0600, the temp file left
    listen_off = Path.join([new, "hub", "listen-off"])
    assert File.ls!(listen_off) == ["folders"]
    assert File.read!(Path.join(listen_off, "folders")) == "/srv/work/x\n"
    assert mode(listen_off) == 0o700
    assert mode(Path.join(listen_off, "folders")) == 0o600

    # setup's record as it was, 0600, beside the socket
    record = Path.join(new, "hub-setup.json")
    assert Jason.decode!(File.read!(record)) == record(home)
    assert mode(record) == 0o600

    # nothing else: no logs, no per-process files, no socket, no copies
    assert File.ls!(new) |> Enum.sort() == ["chief.db", "chief.db.build", "hub", "hub-setup.json"]
    assert File.ls!(Path.join(new, "hub")) |> Enum.sort() == ["held", "listen-off", "names"]

    text = Enum.join(lines, "\n")

    assert Enum.at(lines, 1) ==
             "  nothing of the old install may run during the import: no hub, and no task of " <>
               "a checkout install"

    assert text =~ "  database  #{old}/chief.db ("
    assert text =~ "1 calls, 1 endpoints, 32 migrations)"

    assert text =~
             "  build     #{old}/chief.db.build: chief 0.1.0-pre.9 (commit 9999999) last ran " <>
               "the old database\n            #{db}.build (0600): this build's record " <>
               "(agent-hub 0.2.0-pre.1 (commit abcdef1)), as its start writes it"

    assert text =~ "-> #{db}, copied by SQLite (VACUUM INTO) from a read-only connection"

    assert text =~
             "            normalized on the copy, before anything is replaced: chief proper's " <>
               "tables, its 14 retired migration(s) and its Oban jobs come out; this build has " <>
               "no migration it lacks; then it must be a new database of this build plus the " <>
               "hub's rows, or nothing is replaced\n" <>
               "            no copy from before those migrations is kept: the old folder, as " <>
               "it was, is then the only one\n"

    refute text =~ "next start"
    refute text =~ "dry run: it cannot check"
    assert text =~ "#{old}/hub/names: 2 file(s)"
    assert text =~ "skipped #{old}/hub/names/alice~x1: a temp file"
    assert text =~ "#{old}/hub/held: 2 file(s)"
    assert text =~ "  listen-off  #{old}/hub/listen-off: 1 file(s), "
    assert text =~ "skipped #{old}/hub/listen-off/.folders~x1: a temp file"
    assert text =~ "  setup     #{old}/hub-setup.json (setup's record) -> #{record} (0600)"

    assert text =~
             "left out  hub/claude/, hub/codex/, hub/listen/, hub/rearm/: per process or " <>
               "session, dead after the restart every session needs\n" <>
               "            logs/: the old install's logs\n" <>
               "            hub.sock: the old hub's socket\n" <>
               "            chief.db.0.1.0-pre.8-e6a6777.bak: the old database's copies; " <>
               "this install keeps its own\n" <>
               "            notes.txt: not part of the ledger\n" <>
               "            (all of it stays in #{old})"

    assert text =~
             "imported: #{db} (1 calls), 2 name secret(s), 2 held item(s), " <>
               "1 listen-off file(s), setup's record, the build record\n" <>
               "normalized: chief proper's tables dropped: "

    assert text =~
             "; retired migration versions removed: 14; Oban jobs of chief's queues removed: 0; " <>
               "migrations of this build run: 0\n"

    # no call or endpoint names chief's agents
    refute text =~ "of the kind agent"

    assert List.last(lines) == "order: install, import, start: this install's hub can start now"
  end

  test "a secret the import copied attaches as its name on the imported ledger",
       %{old: old, new: new, opts: opts} do
    assert {:ok, _} = LedgerImport.run(old, opts)

    # what the client sends: it reads the secret from next to the target's socket, with its own
    # checks (a plain 0600 file of this user, in a private folder)
    sent = HubCli.read_secret(opts[:socket], "alice")
    assert sent == @secret

    # what the hub checks it against: the name's row in the imported ledger
    with_repo(Path.join(new, "chief.db"), fn _pid ->
      assert {:ok, ep, %{authenticated: true}} =
               Hub.Tools.attach(%{"name" => "alice", "secret" => sent, "register" => false})

      assert ep.name == "alice"

      assert {:ok, _, %{authenticated: false}} =
               Hub.Tools.attach(%{"name" => "alice", "secret" => "other", "register" => false})
    end)
  end

  test "a database of this build's 18 migrations only imports as well",
       %{old: old, new: new, opts: opts, template18: template18} do
    db = Path.join(old, "chief.db")
    File.cp!(template18, db)

    sql!(db, [
      "INSERT INTO hub_endpoints (name, kind, inserted_at, updated_at) VALUES " <>
        "('erin', 'session', '2026-12-01T00:00:00.000000Z', '2026-12-01T00:00:00.000000Z')"
    ])

    assert {:ok, lines} = LedgerImport.run(old, opts)
    text = Enum.join(lines, "\n")
    assert text =~ "0 calls, 1 endpoints, 18 migrations)"

    assert text =~
             "normalized on the copy, before anything is replaced: this build has no migration " <>
               "it lacks; then it must be"

    assert "normalized: the copy was a new database of this build already, nothing changed" in lines
    assert rows(Path.join(new, "chief.db"), "SELECT name FROM hub_endpoints") == [["erin"]]
  end

  test "an old database without this build's newest migration: the import runs it",
       %{base: base, new: new, opts: opts, template18: template18} do
    newest = List.last(Normalize.versions([Ecto.Migrator.migrations_path(Hub.Repo)]))
    fixture = Normalize.versions([@before_extraction])
    assert newest == List.last(fixture)
    before = fixture |> Enum.filter(&(&1 < newest)) |> List.last()

    # the fixture's migrations up to the one before this build's newest
    template = Path.join(base, "template31.db")
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)

    try do
      with_repo(template, fn pid ->
        Ecto.Migrator.run(Hub.Repo, @before_extraction, :up,
          to: before,
          dynamic_repo: pid,
          log: false
        )

        Hub.Repo.query!("PRAGMA wal_checkpoint(TRUNCATE)")
      end)
    after
      Code.compiler_options(ignore_module_conflict: previous)
    end

    old = Path.join(base, "old31")
    File.mkdir_p!(old)
    File.chmod!(old, 0o700)
    old_folder!(old, template, Path.join(base, "home"))

    assert {:ok, lines} = LedgerImport.run(old, opts)
    text = Enum.join(lines, "\n")
    assert text =~ "1 calls, 1 endpoints, 31 migrations)"
    assert text =~ "1 migration(s) of this build run"
    assert Enum.any?(lines, &String.ends_with?(&1, "; migrations of this build run: 1"))

    db = Path.join(new, "chief.db")

    assert rows(db, "SELECT version FROM schema_migrations ORDER BY version") ==
             rows(template18, "SELECT version FROM schema_migrations ORDER BY version")

    assert rows(db, "SELECT from_name, to_name, body FROM hub_calls") == [
             ["alice", "bob", "hello"]
           ]
  end

  test "a copy normalization refuses (an index of the person's own): nothing replaced or left",
       %{old: old, new: new, opts: opts} do
    sql!(Path.join(old, "chief.db"), ["CREATE INDEX mine ON hub_calls(to_name)"])
    before = snapshot(old)

    assert {:error, _lines, why} = LedgerImport.run(old, opts)
    assert why =~ "index mine is there, a new database has none"
    assert why =~ "(the import removes its copy); nothing was replaced"
    refute File.exists?(Path.join(new, "chief.db"))
    # no .import-* folder, nothing else either
    assert File.ls!(new) == []
    assert snapshot(old) == before
  end

  test "a normalization that fails part way: the import's own words, not Normalize's advice",
       %{old: old, new: new, opts: opts, template18: template18} do
    db = Path.join(old, "chief.db")
    File.cp!(template18, db)

    # two of chief's tables that refer to each other: neither can be dropped first
    sql!(db, [
      "CREATE TABLE agents (id INTEGER PRIMARY KEY, job_id INTEGER REFERENCES jobs(id))",
      "CREATE TABLE jobs (id INTEGER PRIMARY KEY, agent_id INTEGER REFERENCES agents(id))"
    ])

    assert {:error, _lines, why} = LedgerImport.run(old, opts)

    assert why =~
             "failed: chief's tables agents, jobs refer to each other (the import removes " <>
               "its copy); nothing was replaced"

    refute why =~ "remove this copy"
    assert File.ls!(new) == []
  end

  test "a stopped import's copy in the target's folder is named with an rm line and stays",
       %{old: old, new: new, opts: opts} do
    stale = Path.join(new, ".import-Stale-copy_1")
    write!(Path.join(stale, "chief.db"), "half", 0o600)
    # not the import's pattern: never named
    write!(Path.join([new, ".import-x", "chief.db"]), "mine", 0o600)
    rm = "  a stopped import's copy: rm -rf #{stale}  (once no import runs)"

    assert {:ok, lines} = LedgerImport.run(old, opts ++ [dry_run: true])

    assert Enum.any?(
             lines,
             &String.starts_with?(&1, "  leftover  #{stale}: the copy of an import")
           )

    assert rm in lines
    refute Enum.join(lines, "\n") =~ ".import-x"
    assert File.read!(Path.join(stale, "chief.db")) == "half"

    # the real run names it too, and leaves it: another import may be running
    assert {:ok, lines} = LedgerImport.run(old, opts)
    assert rm in lines
    assert File.read!(Path.join(stale, "chief.db")) == "half"

    # its own copy is gone; the two folders it found stay
    assert new |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".import-")) |> Enum.sort() ==
             [".import-Stale-copy_1", ".import-x"]
  end

  test "--dry-run says what it would copy and writes nothing",
       %{old: old, new: new, home: home, opts: opts} do
    before = snapshot(old)
    assert {:ok, lines} = LedgerImport.run(old, opts ++ [dry_run: true])
    assert snapshot(old) == before
    refute File.exists?(new)

    text = Enum.join(lines, "\n")

    assert hd(lines) ==
             "import the hub's ledger from #{old} into this install (dry run: nothing is written)"

    assert text =~ "-> #{new}/chief.db"

    assert text =~
             "            dry run: it cannot check that normalization accepts the copy; the real " <>
               "run refuses, before it replaces anything, if it does not\n"

    assert text =~ "#{old}/hub/names: 2 file(s), "
    assert text =~ "-> #{new}/hub/names (folder 0700, files 0600)"
    assert text =~ "#{old}/hub/held: 2 file(s), "

    # the record's choices in words, and what the first start does with them
    assert text =~
             "recorded: the hub skill and the Amp plugin as links (mode), for the home #{home} (home)"

    assert text =~
             "recorded: Claude Code's hooks file #{home}/.claude/settings.json (claude_settings)"

    assert text =~ "recorded: agy's rules for the hub's tools: agents, ask (allow_tools)"
    assert text =~ "recorded: Antigravity listens (antigravity_listen)"
    assert text =~ "first start: links the hub skill into ~/.claude/skills"
    assert text =~ "first start: allows agy any hub tool this release adds (allow_tools)"

    assert text =~
             "first start: adds the re-arm hook entries to #{home}/.claude/settings.json once"

    assert text =~ "first start: not the hooks, MCP servers, Codex's part or allow rules"

    # the old folder holds a file of the person's: no rm line for it; no Homebrew log folder
    assert Enum.take(lines, -5) == [
             "nothing of ours removes these; each goes with its command once you no longer need it:",
             "  the old data folder:    not named: #{old} also holds notes.txt, not part of the ledger",
             "  the old archive folder: rm -rf ~/.local/chief  (if there)",
             "order: install, import, start: run this without --dry-run before this install's first start",
             "dry run: nothing was written"
           ]

    # and what it would refuse, still writing nothing
    listen!(Path.join(old, "hub.sock") |> tap(&File.rm!/1))
    assert {:refused, lines, [why]} = LedgerImport.run(old, opts ++ [dry_run: true])
    assert Enum.join(lines, "\n") =~ "#{old}/hub/names: 2 file(s), "
    assert why =~ "a hub answers on #{old}/hub.sock"
    refute File.exists?(new)
  end

  test "writes the old database's -wal in too, reading it without changing a file there",
       %{old: old, new: new, opts: opts, root: root} do
    # a hub that ended without closing the database: its last write only in the -wal
    stage = Path.join(root, "stage-#{System.unique_integer([:positive])}")
    File.mkdir_p!(stage)
    File.cp!(Path.join(old, "chief.db"), Path.join(stage, "chief.db"))
    {:ok, conn} = Sqlite3.open(Path.join(stage, "chief.db"))

    :ok =
      Sqlite3.execute(
        conn,
        "INSERT INTO hub_endpoints (name, kind, inserted_at, updated_at) VALUES " <>
          "('carol', 'session', '2026-12-03T00:00:00.000000Z', '2026-12-03T00:00:00.000000Z')"
      )

    for f <- ["chief.db", "chief.db-wal", "chief.db-shm"],
        do: File.cp!(Path.join(stage, f), Path.join(old, f))

    :ok = Sqlite3.close(conn)
    assert File.stat!(Path.join(old, "chief.db-wal")).size > 0

    before = snapshot(old)
    assert {:ok, lines} = LedgerImport.run(old, opts)
    assert snapshot(old) == before
    assert Enum.join(lines, "\n") =~ "bytes, its -wal included;"

    assert rows(Path.join(new, "chief.db"), "SELECT name FROM hub_endpoints ORDER BY name") ==
             [["alice"], ["carol"]]

    # a -wal with writes but no -shm: SQLite would make one there to read it
    File.rm!(Path.join(old, "chief.db-shm"))
    before = snapshot(old)
    assert {:refused, _, [why]} = LedgerImport.run(old, opts ++ [force: true])
    assert why =~ "#{old}/chief.db-wal holds writes not yet in the database"
    assert why =~ "Start the old install's hub once and stop it"
    assert snapshot(old) == before
  end

  # Links as the old install's setup made them, in the throwaway home: the Claude Code skill
  # into its opt path (gone: it leads nowhere), the Antigravity skill into its keg (still
  # there), and an Amp plugin link of someone else's.
  defp old_links!(home, base) do
    opt = Path.join(base, "brew/opt/chief/libexec")
    keg = Path.join(base, "brew/Cellar/chief/0.1.0-pre.25/libexec")
    File.mkdir_p!(Path.join(keg, "skills/hub"))

    links = %{
      claude: {Path.join(home, ".claude/skills/hub"), Path.join(opt, "skills/hub")},
      antigravity: {Path.join(home, ".gemini/config/skills/hub"), Path.join(keg, "skills/hub")},
      amp:
        {Path.join(home, ".config/amp/plugins/hub-inbox.ts"),
         Path.join(base, "elsewhere/amp/hub-inbox.ts")}
    }

    for {_, {link, target}} <- links do
      File.mkdir_p!(Path.dirname(link))
      :ok = File.ln_s(target, link)
    end

    Map.put(links, :opt, opt)
  end

  # a table as setup writes it (`Hub.Setup.CodexConfig`, and the old install's before it)
  defp codex_table(command, env_vars, extra \\ "") do
    """
    model = "o3"

    [mcp_servers.hub]
    command = #{Jason.encode!(command)}
    args = ["mcp", "--harness", "codex"]
    env_vars = [#{Enum.map_join(env_vars, ", ", &Jason.encode!/1)}]
    tool_timeout_sec = 630
    #{extra}
    [mcp_servers.hub.tools.ask]
    approval_mode = "approve"
    """
  end

  defp codex!(home, text) do
    path = Path.join(home, ".codex/config.toml")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    File.chmod!(path, 0o600)
    path
  end

  defp link?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp json!(path, map), do: write!(path, Jason.encode!(map, pretty: true) <> "\n", 0o600)

  describe "the old install's harness entries" do
    test "--dry-run names each; the import removes the old install's after the copy and leaves the rest",
         %{old: old, new: new, base: base, home: home, opts: opts} do
      links = old_links!(home, base)
      {claude, claude_to} = links.claude
      {agy, agy_to} = links.antigravity
      {amp, amp_to} = links.amp
      command = Path.join(links.opt, "bin/hub")
      config = codex!(home, codex_table(command, Hub.Setup.CodexConfig.env_vars()))
      table = File.read!(config)
      home_before = snapshot(home)

      assert {:ok, lines} = LedgerImport.run(old, opts ++ [dry_run: true])
      text = Enum.join(lines, "\n")
      # the home as it was, the Codex file byte for byte
      assert snapshot(home) == home_before
      assert File.read!(config) == table

      assert text =~
               "  harness   what the old install left that a setup of this one would refuse, " <>
                 "removed after the copy"

      assert text =~
               "            remove #{claude} (Claude Code skill): a link to #{claude_to}, " <>
                 "the old install's; it leads nowhere\n"

      assert text =~
               "            remove #{agy} (Antigravity skill): a link to #{agy_to}, the old " <>
                 "install's\n"

      assert text =~
               "            left: #{amp} (Amp plugin) points to #{amp_to}, not the old install\n"

      assert text =~
               "            remove #{config} (Codex MCP server): [mcp_servers.hub] runs " <>
                 "#{command}, the old install's; Codex's 1 tool approval(s) for it go with it\n"

      assert text =~ "then: the first start does not make the Antigravity skill link again: `"
      assert text =~ "--codex` adds this install's table"
      refute File.exists?(new)
      assert Enum.all?([claude, agy, amp], &link?/1)

      assert {:ok, lines} = LedgerImport.run(old, opts)
      text = Enum.join(lines, "\n")
      assert text =~ "imported: #{new}/chief.db"
      assert text =~ "removed #{claude} (Claude Code skill)"
      assert text =~ "removed #{agy} (Antigravity skill)"
      assert text =~ "removed #{config} (Codex MCP server)"
      refute link?(claude)
      refute link?(agy)
      # what it pointed at is not touched
      assert File.dir?(agy_to)
      assert File.read_link!(amp) == amp_to
      # the table and Codex's approval for it go; the rest of the file stays
      assert File.read!(config) == ~s(model = "o3"\n)
    end

    test "nothing is removed when the import is refused",
         %{old: old, new: new, base: base, home: home, opts: opts, template: template} do
      links = old_links!(home, base)
      File.mkdir_p!(new)
      File.cp!(template, Path.join(new, "chief.db"))
      table = codex_table(Path.join(links.opt, "bin/hub"), Hub.Setup.CodexConfig.env_vars())
      config = codex!(home, table)

      assert {:refused, lines, [_]} = LedgerImport.run(old, opts)
      assert Enum.join(lines, "\n") =~ "remove #{elem(links.claude, 0)} (Claude Code skill)"
      assert link?(elem(links.claude, 0))
      assert link?(elem(links.antigravity, 0))
      assert File.read!(config) == table
    end

    test "a Codex table is the old install's by its command's place or by CHIEF_HOME alone",
         %{old: old, home: home, opts: opts} do
      config = Path.join(home, ".codex/config.toml")
      env = Hub.Setup.CodexConfig.env_vars()
      dry = opts ++ [dry_run: true]

      # a client elsewhere, this build's env_vars: not the old install's
      codex!(home, codex_table("/usr/local/bin/hub", env))
      assert {:ok, lines} = LedgerImport.run(old, dry)

      assert Enum.join(lines, "\n") =~
               "left: #{config} (Codex MCP server) [mcp_servers.hub] runs /usr/local/bin/hub " <>
                 "with this build's env_vars, not the old install"

      # this build's env_vars no longer name CHIEF_HOME: a table that does is the old install's
      codex!(
        home,
        codex_table("/usr/local/bin/hub", ~w(HUB_NAME HUB_SOCKET CHIEF_HOME REX_BLOCK CODEX_HOME))
      )

      assert {:ok, lines} = LedgerImport.run(old, dry)

      assert Enum.join(lines, "\n") =~
               "remove #{config} (Codex MCP server): [mcp_servers.hub] lists CHIEF_HOME in " <>
                 "env_vars, which this build does not: the old install's"

      # a command reaches the terminal with no control character, left or removed
      codex!(home, codex_table("/usr/local\e[31m/bin/hub", env))
      assert {:ok, lines} = LedgerImport.run(old, dry)
      text = Enum.join(lines, "\n")
      assert text =~ "[mcp_servers.hub] runs /usr/local?[31m/bin/hub with this build's env_vars"
      refute text =~ "\e"

      codex!(home, codex_table("/x\e[31m/opt/chief/libexec/bin/hub", env))
      assert {:ok, lines} = LedgerImport.run(old, dry)
      text = Enum.join(lines, "\n")

      assert text =~
               "remove #{config} (Codex MCP server): [mcp_servers.hub] runs " <>
                 "/x?[31m/opt/chief/libexec/bin/hub, the old install's"

      refute text =~ "\e"

      # a key of the user's: `--remove-codex` leaves it, and so does this
      codex!(home, codex_table("/usr/local/bin/hub", env, ~s(env = { TOKEN = "x" }\n)))
      assert {:ok, lines} = LedgerImport.run(old, dry)

      assert Enum.join(lines, "\n") =~
               "left: #{config} (Codex MCP server) [mcp_servers.hub] there has keys"
    end

    test "a link into this install is its own, whatever its shape",
         %{old: old, base: base, home: home, opts: opts} do
      links = old_links!(home, base)
      {claude, claude_to} = links.claude
      own = Keyword.put(opts, :own_roots, [links.opt])
      File.mkdir_p!(claude_to)

      assert {:ok, lines} = LedgerImport.run(old, own ++ [dry_run: true])

      assert Enum.join(lines, "\n") =~
               "left: #{claude} (Claude Code skill) points to #{claude_to}, not the old install"
    end

    test "chief-N is the old install's only with a version; a link into this install by any root is its own",
         %{old: old, base: base, home: home, opts: opts} do
      claude = Path.join(home, ".claude/skills/hub")
      File.mkdir_p!(Path.dirname(claude))
      dry = opts ++ [dry_run: true]

      said = fn opts ->
        assert {:ok, lines} = LedgerImport.run(old, opts)
        Enum.join(lines, "\n")
      end

      # a second clone named chief-2: no version, not an unpacked release
      clone = Path.join(base, "src/chief-2/skills/hub")
      :ok = File.ln_s(clone, claude)

      assert said.(dry) =~
               "left: #{claude} (Claude Code skill) points to #{clone}, not the old install"

      # an unpacked release, the link's text relative to its own folder
      File.rm!(claude)
      rel = "../../../src/chief-0.1.0-pre.25/skills/hub"
      :ok = File.ln_s(rel, claude)

      assert said.(dry) =~
               "remove #{claude} (Claude Code skill): a link to #{rel}, the old install's; " <>
                 "it leads nowhere"

      # a real file there is left
      File.rm!(claude)
      File.write!(claude, "mine")

      assert said.(dry) =~
               "left: #{claude} (Claude Code skill) is a regular, not a link into the old install"

      # a link's text reaches the terminal with no control character
      File.rm!(claude)
      :ok = File.ln_s(Path.join(base, "x\e[31m"), claude)
      assert said.(dry) =~ "points to #{base}/x?[31m, not the old install"

      # the Amp plugin deep in an archive install: a release of the old install (its app
      # named as it was) is removed, unless its target lies under an own root, as written or
      # through a link to that root
      archive = Path.join(home, ".local/chief/current")
      amp = Path.join(home, ".config/amp/plugins/hub-inbox.ts")
      amp_to = Path.join(archive, "lib/#{@old_app}-0.1.0/priv/amp/hub-inbox.ts")
      File.mkdir_p!(Path.dirname(amp))
      :ok = File.ln_s(amp_to, amp)
      File.mkdir_p!(archive)
      stable = Path.join(base, "stable")
      :ok = File.ln_s(archive, stable)

      for own <- [archive, stable] do
        assert said.(Keyword.put(dry, :own_roots, [own])) =~
                 "left: #{amp} (Amp plugin) points to #{amp_to}, not the old install"
      end

      assert said.(dry) =~ "remove #{amp} (Amp plugin): a link to #{amp_to}, the old install's"

      # a release of this project's app (lib/hub-VSN) there is a new build's, never the old
      # install's, even with no own root
      File.rm!(amp)
      hub_to = Path.join(archive, "lib/hub-0.2.0/priv/amp/hub-inbox.ts")
      :ok = File.ln_s(hub_to, amp)
      assert said.(dry) =~ "left: #{amp} (Amp plugin) points to #{hub_to}, not the old install"
    end

    test "a folder this install lives in gets no rm line; a table it wrote is never the old one's",
         %{old: old, base: base, home: home, opts: opts} do
      File.mkdir_p!(Path.join(base, "brew/var/log/chief"))
      archive_root = Path.join([home, ".local", "chief", "chief-9.9.9"])
      brew_root = "/opt/homebrew/Cellar/chief/9.9.9/libexec"
      own = Keyword.put(opts, :own_roots, [archive_root, brew_root])

      codex!(
        home,
        codex_table(Path.join(archive_root, "bin/hub"), Hub.Setup.CodexConfig.env_vars(), "")
      )

      assert {:ok, lines} = LedgerImport.run(old, own ++ [dry_run: true])
      text = Enum.join(lines, "\n")

      assert text =~ "  the old archive folder: not named: this install lives there too"
      assert text =~ "  the old log folder:     not named: this install lives there too"
      refute text =~ "rm -rf ~/.local/chief"
      refute text =~ "(Codex MCP server): [mcp_servers.hub]"
    end

    test "an old Codex table that runs this install's client is replaced in place, its approvals kept",
         %{old: old, base: base, home: home, opts: opts} do
      # Homebrew: the old setup's table names PREFIX/bin/hub, which this install's is now
      root = Path.join(base, "brew/opt/agent/libexec")
      command = Path.join(root, "bin/hub")
      own = Keyword.put(opts, :own_roots, [root])
      old_env = ~w(HUB_NAME HUB_SOCKET CHIEF_HOME REX_BLOCK CODEX_HOME)
      config = codex!(home, codex_table(command, old_env))
      before = File.read!(config)

      assert {:ok, lines} = LedgerImport.run(old, own ++ [dry_run: true])
      text = Enum.join(lines, "\n")
      assert File.read!(config) == before

      assert text =~
               "            replace #{config} (Codex MCP server): [mcp_servers.hub] lists " <>
                 "CHIEF_HOME in env_vars, which this build does not: the old install's table, " <>
                 "for this install's client #{command}; replaced in place by this build's " <>
                 "(env_vars gains HUB_HOME, XDG_DATA_HOME and loses CHIEF_HOME), Codex's tool approvals for " <>
                 "it kept\n"

      refute text =~ "--codex` adds this install's table"

      assert {:ok, lines} = LedgerImport.run(old, own)
      assert Enum.join(lines, "\n") =~ "replaced the old table in #{config} (Codex MCP server)"
      # this build's table where the old one was; the approval and the rest as they were
      assert File.read!(config) == codex_table(command, Hub.Setup.CodexConfig.env_vars())
      assert Hub.Setup.CodexConfig.status(File.read!(config), command) == {:ok, :same}
    end

    test "an old Codex table edited by hand is removed with its approvals, and --allow-tools as recorded brings them back",
         %{old: old, base: base, home: home, opts: opts} do
      root = Path.join(base, "brew/opt/agent/libexec")
      command = Path.join(root, "bin/hub")
      own = Keyword.put(opts, :own_roots, [root])
      config = codex!(home, codex_table(command, ~w(HUB_NAME CHIEF_HOME)))
      setup = Hub.CLI.command("hub.setup")

      record =
        Map.put(record(home), "codex_allow", %{
          "file" => config,
          "tier" => "reply",
          "tools" => Hub.Setup.Allow.tools(:reply),
          "wrote" => Hub.Setup.Allow.tools(:reply)
        })

      File.write!(Path.join(old, "hub-setup.json"), Jason.encode!(record) <> "\n")

      assert {:ok, lines} = LedgerImport.run(old, own ++ [dry_run: true])
      text = Enum.join(lines, "\n")

      assert text =~
               "            remove #{config} (Codex MCP server): [mcp_servers.hub] lists " <>
                 "CHIEF_HOME in env_vars, which this build does not: the old install's; " <>
                 "Codex's 1 tool approval(s) for it go with it\n"

      assert text =~
               "            then: `#{setup} --codex --allow-tools` adds this install's table " <>
                 "and gives Codex's approvals for the hub's tools again (they went with the " <>
                 "old table; `--allow-tools` as the old setup recorded it)"

      assert {:ok, _} = LedgerImport.run(old, own)
      assert File.read!(config) == ~s(model = "o3"\n)
    end

    test "copies the old setup made go: the skill folder by its marker, the plugin by its first line",
         %{old: old, home: home, opts: opts} do
      claude = Path.join(home, ".claude/skills/hub")
      agy = Path.join(home, ".gemini/config/skills/hub")
      amp = Path.join(home, ".config/amp/plugins/hub-inbox.ts")
      write!(Path.join(claude, "SKILL.md"), "the skill\n", 0o644)
      write!(Path.join(claude, ".chief-hub-setup"), "copied from /x/skills/hub\n", 0o644)
      # a folder of the person's own, and this build's copy: no old marker
      write!(Path.join(agy, "SKILL.md"), "mine\n", 0o644)
      write!(Path.join(agy, ".agent-hub-setup"), "copied from /y/skills/hub\n", 0o644)

      write!(
        amp,
        "// Copied by chief hub.setup from /x/amp/hub-inbox.ts; run it again after an upgrade.\n" <>
          "export default {}\n",
        0o644
      )

      assert {:ok, lines} = LedgerImport.run(old, opts ++ [dry_run: true])
      text = Enum.join(lines, "\n")

      assert text =~
               "            remove #{claude} (Claude Code skill): a copy the old install's setup " <>
                 "made (its .chief-hub-setup file)\n"

      assert text =~
               "            left: #{agy} (Antigravity skill) is a directory, not a link into " <>
                 "the old install\n"

      assert text =~
               "            remove #{amp} (Amp plugin): a copy the old install's setup made " <>
                 "(its first line)\n"

      assert File.dir?(claude) and File.regular?(amp)

      assert {:ok, lines} = LedgerImport.run(old, opts)
      text = Enum.join(lines, "\n")
      assert text =~ "removed #{claude} (Claude Code skill)"
      assert text =~ "removed #{amp} (Amp plugin)"
      refute File.exists?(claude)
      refute File.exists?(amp)
      assert File.read!(Path.join(agy, "SKILL.md")) == "mine\n"
    end

    test "a copy that changed since the check is left, with the line that removes it",
         %{old: old, home: home, opts: opts} do
      claude = Path.join(home, ".claude/skills/hub")
      marker = Path.join(claude, ".chief-hub-setup")
      write!(marker, "copied from /x/skills/hub\n", 0o644)
      plan = LedgerImport.plan(old, opts)
      File.rm!(marker)

      assert {:partial, _, why} = LedgerImport.run_plan(plan)

      assert why =~
               "#{claude} (Claude Code skill): it changed since the check and was left alone; " <>
                 "remove it by hand: rm -rf #{claude}."

      assert File.dir?(claude)
    end

    test "the old install's client in hooks and MCP servers is named with the lines that renew it",
         %{old: old, home: home, opts: opts} do
      # an archive install: the old setup named the client by ~/.local/chief/current
      client = Path.join(home, ".local/chief/current/bin/hub")
      setup = Hub.CLI.command("hub.setup")
      settings = Path.join(home, ".claude/settings.json")
      claude_json = Path.join(home, ".claude.json")
      amp = Path.join(home, ".config/amp/settings.json")
      codex_hooks = Path.join(home, ".codex/hooks.json")
      agy_mcp = Path.join(home, ".gemini/config/mcp_config.json")
      agy_hooks = Path.join(home, ".gemini/config/hooks.json")

      group = fn hook -> [%{"hooks" => [Map.put(hook, "type", "command")]}] end

      json!(settings, %{
        "hooks" => %{
          "SessionStart" => group.(%{"command" => "#{client} wait-hook"}),
          "PostToolUse" => group.(%{"command" => client, "args" => ["wait-hook", "--rearm"]}),
          # a hook of the person's that runs another client: not the old install's
          "Stop" => group.(%{"command" => "/usr/local/bin/hub wait-hook"})
        }
      })

      json!(claude_json, %{
        "mcpServers" => %{
          "hub" => %{"type" => "stdio", "command" => client, "args" => ~w(mcp --harness claude)}
        }
      })

      json!(amp, %{
        "amp.mcpServers" => %{"hub" => %{"command" => client, "args" => ~w(mcp --harness amp)}}
      })

      json!(codex_hooks, %{
        "hooks" => %{"SessionStart" => group.(%{"command" => "'#{client}' codex-hook"})}
      })

      json!(agy_mcp, %{
        "mcpServers" => %{
          "hub" => %{"command" => client, "args" => ~w(mcp --harness antigravity --listen)}
        }
      })

      json!(agy_hooks, %{
        "hub" => %{"Stop" => [%{"command" => "#{client} antigravity-hook --listen"}]}
      })

      home_before = snapshot(home)
      assert {:ok, lines} = LedgerImport.run(old, opts ++ [dry_run: true])
      text = Enum.join(lines, "\n")
      runs = "runs #{client}, the old install's client: once this install's hub has started, "

      for {path, what, again} <- [
            {settings, "Claude Code hooks", "`#{setup} --remove-hooks`, then `#{setup} --hooks`"},
            {claude_json, "Claude Code MCP server",
             "`claude mcp remove --scope user hub`, then `#{setup} --hooks`"},
            {amp, "Amp MCP server",
             "`amp mcp remove hub`, then the `amp mcp add` line that `#{setup}` prints"},
            {codex_hooks, "Codex hooks", "`#{setup} --remove-codex`, then `#{setup} --codex`"},
            {agy_mcp, "Antigravity MCP server",
             "`#{setup} --remove-antigravity`, then `#{setup} --antigravity --listen --allow-tools`"},
            {agy_hooks, "Antigravity hook",
             "`#{setup} --remove-antigravity`, then `#{setup} --antigravity --listen --allow-tools`"}
          ] do
        assert text =~ "            left: #{path} (#{what}) #{runs}#{again}\n"
      end

      refute text =~ "/usr/local/bin/hub"

      # nothing of these is the import's to write, in a real run too
      assert {:ok, _} = LedgerImport.run(old, opts)
      assert snapshot(home) == home_before

      # an install of this build that lives there names its own client: none of them is named
      own = Keyword.put(opts, :own_roots, [Path.join(home, ".local/chief/current")])
      assert {:ok, lines} = LedgerImport.run(old, own ++ [dry_run: true, force: true])
      refute Enum.join(lines, "\n") =~ "the old install's client"
    end

    test "a link it cannot remove is said, and the import stands",
         %{old: old, new: new, base: base, home: home, opts: opts} do
      links = old_links!(home, base)
      skills = Path.dirname(elem(links.claude, 0))
      File.chmod!(skills, 0o500)
      on_exit(fn -> File.chmod(skills, 0o700) end)

      assert {:partial, lines, why} = LedgerImport.run(old, opts)
      assert why =~ "#{elem(links.claude, 0)} (Claude Code skill): cannot remove it"
      assert why =~ "; remove it by hand: rm #{elem(links.claude, 0)}."

      assert String.ends_with?(
               why,
               ". Do not run the import again with --force once this install's hub has " <>
                 "started: it would put the old ledger back over the new one"
             )

      assert Enum.join(lines, "\n") =~ "not removed: #{elem(links.claude, 0)} (Claude Code skill)"
      assert Enum.join(lines, "\n") =~ "removed #{elem(links.antigravity, 0)} (Antigravity skill)"
      assert rows(Path.join(new, "chief.db"), "SELECT name FROM hub_endpoints") == [["alice"]]
    end

    test "an old Codex table it could not remove is named with the commands that remove it",
         %{old: old, home: home, opts: opts} do
      config =
        codex!(
          home,
          codex_table("/x/opt/chief/libexec/bin/hub", Hub.Setup.CodexConfig.env_vars())
        )

      plan = LedgerImport.plan(old, opts)
      # changed between the plan and the removal: left alone
      File.write!(config, File.read!(config) <> "# mine\n")
      setup = Hub.CLI.command("hub.setup")

      assert {:partial, _, why} = LedgerImport.run_plan(plan)

      assert why ==
               "#{config} (Codex MCP server): it changed while this ran and was left alone; run " <>
                 "the command again; remove it by hand: `#{setup} --remove-codex`, then " <>
                 "`#{setup} --codex`. Do not run the import again with --force once this " <>
                 "install's hub has started: it would put the old ledger back over the new one"
    end
  end

  describe "the build record" do
    test "none in the old folder: the target's goes aside, this build's comes in; --force keeps it with the database",
         %{old: old, new: new, opts: opts} do
      db = Path.join(new, "chief.db")
      File.rm!(Path.join(old, "chief.db.build"))
      write!(db <> ".build", "chief 0.2.0 (commit 2222222)\n", 0o600)

      # no database there: a leftover record
      assert {:ok, lines} = LedgerImport.run(old, opts ++ [dry_run: true, stamp: "STAMP"])
      text = Enum.join(lines, "\n")

      assert text =~
               "  build     #{old}/chief.db.build: none, so the build that last ran the old " <>
                 "database is not known"

      assert text =~
               "            sets aside #{db}.build (it described the database there) as " <>
                 "#{db}.build.before-import-STAMP"

      assert File.ls!(new) == ["chief.db.build"]

      assert {:ok, lines} = LedgerImport.run(old, opts ++ [stamp: "STAMP"])
      assert "the build record that was there is kept as #{db}.build.before-import-STAMP" in lines
      # with no old record, this build's record is put there all the same
      assert File.read!(db <> ".build") == "agent-hub 0.2.0-pre.1 (commit abcdef1)\n"
      assert File.read!(db <> ".build.before-import-STAMP") == "chief 0.2.0 (commit 2222222)\n"

      # --force: the record goes with the database it described; this build's comes in
      write!(db <> ".build", "chief 0.3.0 (commit 3333333)\n", 0o600)
      write!(Path.join(old, "chief.db.build"), "chief 0.1.0-pre.9 (commit 9999999)\n", 0o600)
      assert {:ok, lines} = LedgerImport.run(old, opts ++ [force: true, stamp: "F"])
      kept = "#{db}.before-import-F"

      assert Enum.join(lines, "\n") =~
               "sets aside #{db}.build (it described the database there) as #{kept}.build"

      assert "the database it replaced is kept as #{kept}" in lines
      assert "the build record that was there is kept as #{kept}.build" in lines
      assert File.read!(kept <> ".build") == "chief 0.3.0 (commit 3333333)\n"
      assert File.read!(db <> ".build") == "agent-hub 0.2.0-pre.1 (commit abcdef1)\n"
      assert mode(db <> ".build") == 0o600
    end

    test "a database rename that fails leaves the target's record beside its database",
         %{old: old, new: new, opts: opts} do
      db = Path.join(new, "chief.db")
      # a folder with a file in it where the database goes: the rename into place fails
      write!(Path.join(db, "x"), "mine", 0o600)
      write!(db <> ".build", "chief 0.2.0 (commit 2222222)\n", 0o600)

      assert {:error, _, why} = LedgerImport.run(old, opts ++ [stamp: "STAMP"])
      assert why =~ "could not rename"
      assert File.read!(db <> ".build") == "chief 0.2.0 (commit 2222222)\n"
      refute File.exists?(db <> ".build.before-import-STAMP")
      assert File.read!(Path.join(db, "x")) == "mine"
    end

    test "a target record gone between the plan and the run is no failure",
         %{old: old, new: new, opts: opts} do
      db = Path.join(new, "chief.db")
      write!(db <> ".build", "chief 0.2.0 (commit 2222222)\n", 0o600)
      write!(Path.join(old, "chief.db.build"), "chief 0.1.0-pre.9 (commit 9999999)\n", 0o600)
      plan = LedgerImport.plan(old, opts ++ [stamp: "STAMP"])
      File.rm!(db <> ".build")

      assert {:ok, lines} = LedgerImport.run_plan(plan)
      refute Enum.any?(lines, &(&1 =~ "the build record that was there"))
      refute File.exists?(db <> ".build.before-import-STAMP")
      assert File.read!(db <> ".build") == "agent-hub 0.2.0-pre.1 (commit abcdef1)\n"
      assert Enum.any?(lines, &(&1 =~ "imported: " and &1 =~ ", the build record"))
    end
  end

  describe "the commands it prints" do
    test "a Homebrew log folder only when there, as it is; --from quoted for the shell",
         %{old: old, base: base, opts: opts} do
      File.rm!(Path.join(old, "notes.txt"))
      odd = Path.join(base, "it's old")
      File.rename!(old, odd)
      logs = Path.join(base, "brew/var/log/chief")
      File.mkdir_p!(logs)

      assert {:ok, lines} = LedgerImport.run(odd, opts ++ [dry_run: true])
      quoted = "'#{base}/it'\\''s old'"
      assert "  the old data folder:    rm -rf #{quoted}" in lines
      assert "  the old log folder:     rm -rf #{logs}  (Homebrew's service log)" in lines
      refute Enum.join(lines, "\n") =~ "brew --prefix"
      # the shell reads the quoted path back as it is
      assert System.cmd("sh", ["-c", "printf %s " <> quoted]) == {odd, 0}
    end
  end

  describe "setup's record" do
    test "one already there with other content is refused; --force keeps it, then replaces it",
         %{old: old, new: new, home: home, opts: opts} do
      record = Path.join(new, "hub-setup.json")
      write!(record, ~s({"mode":"copy","home":"/home/bob"}\n), 0o600)

      assert {:refused, _, [why]} = LedgerImport.run(old, opts ++ [stamp: "STAMP"])

      assert why ==
               "#{record} already there with other content: --force keeps a copy of it " <>
                 "(#{record}.before-import-STAMP) and then replaces it"

      assert {:ok, lines} = LedgerImport.run(old, opts ++ [force: true, stamp: "STAMP"])
      kept = "#{record}.before-import-STAMP"
      text = Enum.join(lines, "\n")
      assert text =~ "replaces #{record}, kept first as #{kept}"
      assert text =~ "the setup record it replaced is kept as #{kept}"
      assert File.read!(kept) == ~s({"mode":"copy","home":"/home/bob"}\n)
      assert mode(kept) == 0o600
      assert Jason.decode!(File.read!(record)) == record(home)

      # the same record again: nothing to copy, nothing refused
      File.rm!(Path.join(new, "chief.db"))
      assert {:ok, lines} = LedgerImport.run(old, opts ++ [dry_run: true])
      assert Enum.join(lines, "\n") =~ "(setup's record) #{record} holds the same already"
    end

    test "one the hub would not read is skipped, and said", %{old: old, new: new, opts: opts} do
      File.chmod!(Path.join(old, "hub-setup.json"), 0o666)
      assert {:ok, lines} = LedgerImport.run(old, opts)

      assert Enum.join(lines, "\n") =~
               "setup     skipped #{old}/hub-setup.json: the hub reads it only as a plain file"

      refute File.exists?(Path.join(new, "hub-setup.json"))
    end

    # every hub start trusts the record's home (where it links) and settings file (whose
    # hooks it edits): one made for another home or settings file is not copied
    test "one made for another home, or another settings file, is skipped, and said",
         %{old: old, new: new, home: home, opts: opts} do
      src = Path.join(old, "hub-setup.json")
      own = Path.join(home, ".claude/settings.json")

      for {change, why} <- [
            {%{"home" => "/home/mallory"},
             "it was made for the home /home/mallory, not #{home}: run "},
            {%{"home" => "relative/home"}, "it was made for the home relative/home, not #{home}"},
            {%{"home" => 42}, "it was made for the home 42, not #{home}"},
            {%{"home" => home <> "/../" <> Path.basename(home) <> "-x"},
             "it was made for the home #{home}/../#{Path.basename(home)}-x, not #{home}"},
            # by its text this home, on disk the folder above the link's target
            {%{"home" => home <> "/link/.."},
             "it was made for the home #{home}/link/.., not #{home}: run "},
            {%{"claude_settings" => home <> "/link/../.claude/settings.json"},
             "its Claude Code settings file #{home}/link/../.claude/settings.json is not this home's"},
            {%{"claude_settings" => "/etc/x.json"},
             "its Claude Code settings file /etc/x.json is not this home's (#{own}): run "},
            {%{"claude_settings" => "/home/mallory/.claude/settings.json"},
             "its Claude Code settings file /home/mallory/.claude/settings.json is not this home's"}
          ] do
        File.write!(src, Jason.encode!(Map.merge(record(home), change)) <> "\n")
        File.rm_rf!(new)
        assert {:ok, lines} = LedgerImport.run(old, opts)
        text = Enum.join(lines, "\n")
        assert text =~ "setup     skipped #{src}: " <> why, inspect(change)
        assert text =~ "after the import to set this home up", inspect(change)
        refute File.exists?(Path.join(new, "hub-setup.json")), inspect(change)
      end

      # the same home written another way (a trailing slash, a dot) is this one
      File.write!(src, Jason.encode!(Map.merge(record(home), %{"home" => home <> "/./"})) <> "\n")
      File.rm_rf!(new)
      assert {:ok, _} = LedgerImport.run(old, opts)
      assert File.exists?(Path.join(new, "hub-setup.json"))

      # a record without either key is copied as it is
      File.write!(src, ~s({"rearm":false}\n))
      File.rm_rf!(new)
      assert {:ok, _} = LedgerImport.run(old, opts)
      assert File.read!(Path.join(new, "hub-setup.json")) == ~s({"rearm":false}\n)

      # with CLAUDE_CONFIG_DIR set, this home's settings file is the one in there
      cfg = Path.join(home, "cfg")
      settings = %{"claude_settings" => Path.join(cfg, "settings.json")}
      File.write!(src, Jason.encode!(Map.merge(record(home), settings)) <> "\n")
      File.rm_rf!(new)
      assert {:ok, _} = LedgerImport.run(old, Keyword.put(opts, :claude_config_dir, cfg))
      assert File.exists?(Path.join(new, "hub-setup.json"))
    end
  end

  describe "refuses, writing nothing" do
    test "when a hub answers on the old folder's socket or on the target's",
         %{old: old, new: new, opts: opts} do
      File.rm!(Path.join(old, "hub.sock"))
      listen!(Path.join(old, "hub.sock"))
      assert {:refused, _, [why]} = LedgerImport.run(old, opts)
      assert why =~ "a hub answers on #{old}/hub.sock: stop the old install's hub first"
      assert why =~ "`CHIEF_HOME=#{old} mix chief.stop`"
      refute File.exists?(new)

      File.mkdir_p!(new)
      File.chmod!(new, 0o700)
      listen!(opts[:socket])
      assert {:refused, _, [_, why]} = LedgerImport.run(old, opts)

      assert why =~
               "a hub answers on #{new}/hub.sock (this install's): the import goes before the " <>
                 "new hub's first start (install, import, start). Stop it (`#{Hub.CLI.command("hub.stop")}`)"

      assert File.ls!(new) == ["hub.sock"]
    end

    test "when the target holds a database; --force keeps a copy of it, then replaces it",
         %{old: old, new: new, opts: opts, template: template} do
      db = Path.join(new, "chief.db")
      File.mkdir_p!(new)
      File.cp!(template, db)

      sql!(db, [
        "INSERT INTO hub_endpoints (name, kind, inserted_at, updated_at) VALUES " <>
          "('dave', 'session', '2026-12-04T00:00:00.000000Z', '2026-12-04T00:00:00.000000Z')"
      ])

      before = snapshot(new)
      assert {:refused, _, [why]} = LedgerImport.run(old, opts ++ [stamp: "STAMP"])

      assert why ==
               "this install already holds a database at #{db}: run the import before the " <>
                 "new hub's first start, which makes one (install, import, start); --force " <>
                 "keeps a copy of it (#{db}.before-import-STAMP) and then replaces it"

      assert snapshot(new) == before

      assert {:ok, lines} = LedgerImport.run(old, opts ++ [force: true, stamp: "STAMP"])
      kept = "#{db}.before-import-STAMP"
      assert Enum.join(lines, "\n") =~ "replaces  #{db}, kept first as #{kept}"
      assert "the database it replaced is kept as #{kept}" in lines
      assert rows(kept, "SELECT name FROM hub_endpoints") == [["dave"]]
      assert mode(kept) == 0o600
      assert rows(db, "SELECT name FROM hub_endpoints") == [["alice"]]
      refute File.exists?(db <> "-wal")
    end

    test "when a secret is already there with other content; --force keeps it, then replaces it",
         %{old: old, new: new, opts: opts} do
      names = Path.join([new, "hub", "names"])
      File.mkdir_p!(names)
      File.write!(Path.join(names, "bob"), "another secret\n")
      File.chmod!(Path.join(names, "bob"), 0o600)

      assert {:refused, _, [why]} = LedgerImport.run(old, opts ++ [stamp: "STAMP"])
      assert why =~ "#{names}/bob already there with other content: --force replaces it"
      assert File.read!(Path.join(names, "bob")) == "another secret\n"

      assert {:ok, lines} = LedgerImport.run(old, opts ++ [force: true, stamp: "STAMP"])
      keep = Path.join([new, "hub", "names.before-import-STAMP"])
      assert "the files it replaced are kept in #{keep}" in lines
      assert File.read!(Path.join(keep, "bob")) == "another secret\n"
      assert mode(keep) == 0o700
      assert mode(Path.join(keep, "bob")) == 0o600
      assert File.read!(Path.join(names, "bob")) == "s3cret-of-bob\n"
    end

    test "when the old database is under 512 bytes: its -wal stays",
         %{old: old, new: new, opts: opts} do
      db = Path.join(old, "chief.db")
      File.write!(db, "")
      write!(db <> "-wal", String.duplicate("w", 4096), 0o600)
      write!(db <> "-shm", String.duplicate("s", 32_768), 0o600)
      before = snapshot(old)

      for extra <- [[dry_run: true], []] do
        assert {:refused, _, [why]} = LedgerImport.run(old, opts ++ extra)
        assert why =~ "#{db} is 0 bytes, too small to be a database"
        assert File.exists?(db <> "-wal")
        assert snapshot(old) == before
      end

      refute File.exists?(new)
    end

    test "when the old database has a rollback -journal left", %{old: old, new: new, opts: opts} do
      db = Path.join(old, "chief.db")
      write!(db <> "-journal", "half a write", 0o600)
      before = snapshot(old)

      assert {:refused, _, [why]} = LedgerImport.run(old, opts)
      assert why =~ "#{db}-journal is left by a write that did not end"
      assert snapshot(old) == before
      refute File.exists?(new)
    end

    test "when the target holds a -wal, -shm or -journal and no database, --force or not",
         %{old: old, new: new, opts: opts} do
      db = Path.join(new, "chief.db")

      for side <- ["-wal", "-shm", "-journal"], extra <- [[], [force: true]] do
        File.rm_rf!(new)
        write!(db <> side, "left", 0o600)

        assert {:refused, _, [why]} = LedgerImport.run(old, opts ++ extra)

        assert why ==
                 "#{db}#{side} is there but #{db} is not: it belongs to no database here. Put " <>
                   "the database back, or remove it by hand, then try again (--force does not " <>
                   "replace it)"

        assert File.ls!(new) == ["chief.db" <> side]
        assert File.read!(db <> side) == "left"
      end
    end

    test "when the target database is under 512 bytes and its -wal holds data, --force or not",
         %{old: old, new: new, opts: opts} do
      db = Path.join(new, "chief.db")
      write!(db, "", 0o600)
      write!(db <> "-wal", String.duplicate("w", 4096), 0o600)
      before = snapshot(new)

      for extra <- [[], [force: true], [force: true, dry_run: true]] do
        assert {:refused, _, [why]} = LedgerImport.run(old, opts ++ extra)

        assert why ==
                 "#{db} is 0 bytes, too small to be a database, and #{db}-wal beside it holds " <>
                   "4096 bytes: opening it would delete that -wal. Put the database back, or " <>
                   "move both away by hand, then try again (--force does not replace it)"

        assert snapshot(new) == before
      end
    end

    test "when a database appears in the target after the plan: nothing is replaced",
         %{old: old, new: new, opts: opts, template18: template18} do
      plan = LedgerImport.plan(old, opts)
      assert plan.refusals == []

      db = Path.join(new, "chief.db")
      File.mkdir_p!(new)
      File.chmod!(new, 0o700)
      File.cp!(template18, db)

      sql!(db, [
        "INSERT INTO hub_endpoints (name, kind, inserted_at, updated_at) VALUES " <>
          "('frank', 'session', '2026-12-04T00:00:00.000000Z', '2026-12-04T00:00:00.000000Z')"
      ])

      assert {:error, _, why} = LedgerImport.run_plan(plan)
      assert why =~ "#{db} is there now, made after the checks"
      assert why =~ "nothing was replaced"
      assert rows(db, "SELECT name FROM hub_endpoints") == [["frank"]]
      assert File.ls!(new) == ["chief.db"]
    end

    test "when the old database has a migration this build does not know",
         %{old: old, new: new, opts: opts} do
      sql!(Path.join(old, "chief.db"), [
        "INSERT INTO schema_migrations (version, inserted_at) VALUES (99991231000000, '2026-12-05')"
      ])

      assert {:refused, _, [why]} = LedgerImport.run(old, opts)

      assert why =~
               "#{old}/chief.db has migration(s) 99991231000000 that this build does not know"

      refute File.exists?(new)
    end

    test "when --from is not a folder, is the target's, or holds it", %{
      old: old,
      new: new,
      opts: opts,
      harness: harness
    } do
      missing = Path.join(old, "nope")
      assert {:refused, _, [why]} = LedgerImport.run(missing, opts)
      assert why == "--from #{missing} is not a folder: give the old install's data folder"

      assert {:refused, _, [why]} = LedgerImport.run(Path.join(old, "chief.db"), opts)
      assert why =~ "is not a folder"

      # the target's own folder, by another spelling (a link to it)
      link = Path.join(Path.dirname(old), "link")
      :ok = File.ln_s(old, link)

      assert {:refused, _, [why]} =
               LedgerImport.run(
                 link,
                 [database: Path.join(old, "chief.db"), socket: opts[:socket]] ++ harness
               )

      assert why =~ "is this install's own data folder, or one of them holds the other"

      # a target inside the old folder
      inside =
        [
          database: Path.join([old, "new", "chief.db"]),
          socket: Path.join([old, "new", "hub.sock"])
        ] ++ harness

      assert {:refused, _, [why]} = LedgerImport.run(old, inside)
      assert why =~ "or one of them holds the other"
      refute File.exists?(Path.join(old, "new"))
      refute File.exists?(new)

      # the old folder inside the target's
      inner = Path.join(new, "old")
      File.mkdir_p!(inner)
      assert {:refused, _, [why]} = LedgerImport.run(inner, opts)
      assert why =~ "or one of them holds the other (#{new})"
      assert File.ls!(new) == ["old"]
    end
  end

  describe "mix hub.import_ledger" do
    alias Mix.Tasks.Hub.ImportLedger

    test "no --from, a stray argument or an unknown option is a usage error (exit 2)" do
      for argv <- [[], ["x"], ["--from", "/x", "y"], ["--bogus"]] do
        e = assert_raise Mix.Error, fn -> ImportLedger.run(argv) end
        assert e.mix == 2, inspect(argv)
        assert e.message =~ "usage: mix hub.import_ledger --from DIR [--dry-run] [--force]"
      end
    end

    # The target from the configuration: this test VM's database and socket, where its own hub
    # answers. A dry run is refused for both, and writes nothing.
    test "takes the target from the configuration", %{old: old, home: home} do
      socket = Application.fetch_env!(:hub, :hub_socket)
      db = Hub.Repo.config()[:database]
      before = snapshot(old)

      # the harnesses' home from the environment, as setup reads it: a throwaway one
      saved = for k <- ["HOME", "CODEX_HOME"], into: %{}, do: {k, System.get_env(k)}
      System.put_env("HOME", home)
      System.put_env("CODEX_HOME", Path.join(home, ".codex"))

      on_exit(fn ->
        for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
      end)

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          e = assert_raise Mix.Error, fn -> ImportLedger.run(["--from", old, "--dry-run"]) end
          assert e.message =~ "hub.import_ledger: it would refuse:\n"
          assert e.message =~ "a hub answers on #{socket} (this install's)"
          assert e.message =~ "this install already holds a database at #{db}"
        end)

      assert out =~ "-> #{db}, copied by SQLite"
      assert out =~ "harness   nothing of the old install's in #{home}/.claude/skills"
      assert snapshot(old) == before
    end

    # As a person runs it: `mix hub.import_ledger` in a VM of its own, which has only loaded
    # the configuration (the app is not started), so normalization starts what it needs. The
    # target is that VM's own test folder (config/test.exs: /tmp/hub-test-PID, removed when
    # it ends), read back in the same VM by `mix run --no-start` after the task. The harnesses'
    # home is the throwaway one; Erlang, Elixir, MIX_HOME and HEX_HOME are this VM's.
    @tag timeout: 300_000
    test "runs in a VM of its own with the app not started; the calls are in the target",
         %{old: old, base: base, home: home, template18: template18} do
      script = ~S"""
      db = Hub.Repo.config()[:database]
      {:ok, conn} = Exqlite.Sqlite3.open(db)

      q = fn sql ->
        {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, sql)
        {:ok, rows} = Exqlite.Sqlite3.fetch_all(conn, stmt)
        :ok = Exqlite.Sqlite3.release(conn, stmt)
        rows
      end

      started = Enum.map(Application.started_applications(), &elem(&1, 0))
      IO.puts("HUB_STARTED #{:hub in started}")
      IO.puts("TARGET #{db}")
      IO.puts("CALLS #{inspect(q.("SELECT from_name, to_name, body FROM hub_calls"))}")
      IO.puts("VERSIONS #{inspect(q.("SELECT version FROM schema_migrations ORDER BY version"))}")
      IO.puts("AGENTS #{inspect(q.("SELECT count(*) FROM sqlite_master WHERE name = 'agents'"))}")
      :ok = Exqlite.Sqlite3.close(conn)
      """

      elixir_bin = Path.expand("../../bin", Application.app_dir(:elixir))
      erlang_bin = Path.join(:code.root_dir(), "bin")

      env =
        [
          {"MIX_ENV", "test"},
          {"HOME", home},
          {"CODEX_HOME", Path.join(home, ".codex")},
          {"MIX_HOME", Mix.Utils.mix_home()},
          {"HEX_HOME", System.get_env("HEX_HOME") || Path.join(System.user_home!(), ".hex")},
          {"PATH", Enum.join([elixir_bin, erlang_bin, System.get_env("PATH")], ":")},
          {"ERL_CRASH_DUMP", Path.join(base, "erl_crash.dump")},
          # this run's own build and deps, so the child finds them up to date and only reads
          {"MIX_BUILD_PATH", Mix.Project.build_path()},
          {"MIX_DEPS_PATH", Mix.Project.deps_path()}
          | Enum.map(
              ~w(RELEASE_ROOT CHIEF_HOME HUB_HOME HUB_SOCKET HUB_NAME CHIEF_STABLE_ROOT
                 HUB_STABLE_ROOT HUB_INNER_RUN REX_LIVE REX_SERVER REX_BLOCK MIX_TARGET),
              &{&1, nil}
            )
        ]

      before = snapshot(old)

      {out, status} =
        System.cmd(
          Path.join(elixir_bin, "mix"),
          ["do", "hub.import_ledger", "--from", old, "+"] ++
            ["run", "--no-start", "--no-compile", "-e", script],
          cd: Path.expand("../..", __DIR__),
          env: env,
          stderr_to_stdout: true
        )

      assert status == 0, out
      assert out =~ "\nnormalized: chief proper's tables dropped: "
      assert out =~ "\nHUB_STARTED false\n"
      assert [_, target] = Regex.run(~r/^TARGET (.+)$/m, out), out
      assert target =~ ~r{\A/tmp/hub-test-\d+/hub\.db\z}
      refute target == Hub.Repo.config()[:database]
      assert out =~ ~s(\nCALLS [["alice", "bob", "hello"]]\n)
      versions = rows(template18, "SELECT version FROM schema_migrations ORDER BY version")
      assert out =~ "\nVERSIONS #{inspect(versions)}\n"
      assert out =~ "\nAGENTS [[0]]\n"
      assert snapshot(old) == before
      # that VM's test folder, the target with it, went when it ended
      refute File.exists?(Path.dirname(target))
    end
  end
end
