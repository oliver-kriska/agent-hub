defmodule Mix.Tasks.Hub.ImportLedger do
  @shortdoc "Copy the hub's ledger from an old data folder into this install"
  @moduledoc """
  usage: mix hub.import_ledger --from DIR [--dry-run] [--force]

  Copies the hub's ledger from an old install's data folder into this install's (the database
  and folders this install's configuration names): the database (`chief.db`, by SQLite's own
  copy from a read-only connection), the name secrets (`hub/names/`, folder 0700, files 0600),
  what Claude Code hooks kept (`hub/held/`), the `hub listen off` list (`hub/listen-off/`)
  and setup's record (`hub-setup.json`): this install's first start then repeats the
  recorded setup by itself. Nothing else; the old folder is only read, and nothing in it
  changes. Before it is put in place, the copy is made a new database of this build plus the
  hub's rows: chief proper's tables, retired migrations and Oban jobs come out, this build's
  migrations run, and it is checked; when that fails, nothing is replaced. No copy from before
  those migrations is kept: the old folder, as it was, is then the only one. --dry-run cannot
  run that step. The order is: install, import, start.

  After the copy it removes what the old install left in the harnesses that a setup of this
  one would refuse (the first start and `hub.setup` write this install's own): the hub skill links (`~/.claude/skills/hub`,
  `~/.gemini/config/skills/hub`) and the Amp plugin link (`~/.config/amp/plugins/hub-inbox.ts`)
  when they point into the old install, the same skill and plugin as copies the old setup
  marked, and the old install's `[mcp_servers.hub]` in Codex's `config.toml`. A table of the
  old setup's that runs this install's client (Homebrew's `bin/hub`) is replaced in place by
  this build's instead, and Codex keeps its tool approvals for it. Hooks and MCP servers that
  run the old install's client (Claude Code's, Amp's, Codex's hooks, Antigravity's) are not
  the import's to edit: each is named with the lines that renew it once this install's hub has
  started. Anything else there is left, and named.

    --from DIR   the old install's data folder (it holds chief.db and hub/)
    --dry-run    say what it would copy, remove and refuse, and write nothing
    --force      replace a database this install already holds, keeping a copy of it first
                 (beside it, its name with .before-import-STAMP); also replaces secrets,
                 held items, listen-off files or a setup record of the same name with
                 other content, keeping a copy of each

  Nothing of the old install may run during the import: no hub, and no task of a checkout
  install. It refuses, writing nothing, when a hub answers on the old folder's socket or on
  this install's (stop it first), when this install already holds a database or other files
  of the same name (without --force), a -wal, -shm or -journal with no database, or a
  database too small to be one with a -wal that holds data (with --force too), when the old
  database is too small to be one or has a migration this build does not know, or when --from
  is not a folder or is this install's own. This build's record is put
  beside the imported database (the old `chief.db.build` only names the build that last ran
  it); one this install holds is set aside with its database.

  When an old harness entry could not be removed, the message names the command that removes
  it. Do not run the import again with --force once this install's hub has started: it would
  put the old ledger back over the new one.

  Exit status: 0 imported (or, with --dry-run, it would import); 1 refused, the copy failed,
  or an old harness entry could not be removed (the import stands); 2 a usage error (an
  unknown option, a stray argument, no --from).
  """
  use Mix.Task

  @switches [from: :string, dry_run: :boolean, force: :boolean]
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: import_ledger(argv)
  end

  defp import_ledger(argv) do
    opts = flags!(argv)
    Hub.CLI.load_config!()

    case Hub.LedgerImport.run(opts.from, dry_run: opts.dry_run, force: opts.force) do
      {:ok, lines} ->
        Enum.each(lines, &Hub.CLI.info/1)

      {:refused, lines, reasons} ->
        Enum.each(lines, &Hub.CLI.info/1)

        Hub.CLI.fail!(
          "hub.import_ledger: " <>
            if(opts.dry_run, do: "it would refuse", else: "refused, nothing was written") <>
            ":\n" <> Enum.map_join(reasons, "\n", &("  - " <> &1))
        )

      {:error, lines, why} ->
        Enum.each(lines, &Hub.CLI.info/1)
        Hub.CLI.fail!("hub.import_ledger: the import failed: #{why}")

      {:partial, lines, why} ->
        Enum.each(lines, &Hub.CLI.info/1)

        Hub.CLI.fail!(
          "hub.import_ledger: the ledger was imported, but an old harness entry was not " <>
            "removed: #{why}"
        )
    end
  end

  # The parsed flags, or a usage error (exit 2), before any configuration is read.
  @doc false
  def flags!(argv) do
    usage = "usage: #{Hub.CLI.command("hub.import_ledger")} --from DIR [--dry-run] [--force]"
    {opts, args, invalid} = OptionParser.parse(argv, strict: @switches)

    cond do
      invalid != [] ->
        Hub.CLI.usage!(
          "#{usage} (not an option here: #{Enum.map_join(invalid, " ", &elem(&1, 0))})"
        )

      args != [] ->
        Hub.CLI.usage!("#{usage} (no other argument: #{Enum.join(args, " ")})")

      opts[:from] in [nil, ""] ->
        Hub.CLI.usage!("#{usage} (--from DIR is needed: the old install's data folder)")

      true ->
        %{from: opts[:from], dry_run: opts[:dry_run] == true, force: opts[:force] == true}
    end
  end
end
