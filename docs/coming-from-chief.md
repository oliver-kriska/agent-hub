# Coming from chief

agent-hub is chief's hub as a project of its own. The commands are renamed: `chief` is now
`hubd`, `chiefctl` is now `hubctl`, and the client is still `hub`. The `CHIEF_*` variables are
now `HUB_*` (`CHIEF_HOME` is `HUB_HOME`). The data folder is now
`~/Library/Application Support/agent-hub`, and the database in it is `hub.db`.

Moving over takes one reinstall. You stop the old hub, uninstall chief, install agent-hub,
import the old ledger from the old data folder into the new one, start the new hub and
restart your sessions. Your calls, hub names, held items, listen-off folders and setup
choices come with you.

The shell blocks have no `#` comments: zsh does not treat a pasted `#` as a comment.

## Before you start

- If you set `CHIEF_HOME`, give that folder to the import as `--from`. From now on, set
  `HUB_HOME` instead. Update your shell profile too.
- If you put a PATH in `~/.homebrew/services/chief.env`, put the same line in the file named
  after the new formula, `~/.homebrew/services/agent-hub.env`, before step 5.
- Keep the steps in this order: install, import, start. The import refuses to run while a hub
  answers on the new socket. It also refuses when the new data folder already has a database,
  and the first start makes one.
- Do not copy or rename `chief.db` into the new folder yourself. The new hub refuses to start
  on a database that still has chief's migrations. Its message names the way out: move that
  data folder aside, then run the import with `--from` that folder.

## 1. Stop the old hub

If chief runs as a Homebrew service:

```sh
brew services stop chief
```

If you started it in a terminal, stop it from a terminal with the same `CHIEF_HOME` (none,
if you never set it):

```sh
chief stop
```

## 2. Uninstall chief

```sh
brew uninstall chief
```

This removes the `chief`, `chiefctl` and `hub` commands. It leaves:

- the old data folder, `~/Library/Application Support/chief`, with your calls;
- the old service log in `$(brew --prefix)/var/log/chief`;
- `~/.local/chief`. chief's start made `~/.local/chief/current` there even for a Homebrew
  install, with a `stable-client/bin/hub` that pointed into the old install;
- links into the old install: `~/.claude/skills/hub`, `~/.gemini/config/skills/hub` and
  `~/.config/amp/plugins/hub-inbox.ts`.

The links, and the client under `~/.local/chief/current`, now lead nowhere. The import
removes the three links in step 4. Step 8 removes `~/.local/chief`.

From here until step 3, Claude Code's hub hooks fail, because they run
`/opt/homebrew/bin/hub` and that file is gone. Open sessions show a Stop hook error after each
turn. The errors stop once step 3 puts `hub` back.

## 3. Install agent-hub

```sh
brew update
brew tap oliver-kriska/agent-hub https://github.com/oliver-kriska/agent-hub.git
brew install oliver-kriska/agent-hub/agent-hub
```

Do not start the hub yet. The install puts `hubd`, `hubctl` and `hub` on your PATH.
`/opt/homebrew/bin/hub` exists again, so Claude Code hooks and MCP entries that name it work
again unchanged. Codex hooks and Antigravity entries that name it work again too.

With chief still installed (step 2 skipped), expect Homebrew to install agent-hub without
linking it: chief's `hub` is in the way, and the install should end with a link error. This
follows from how Homebrew links and was not tried on a real install. Then run
`brew uninstall chief` and `brew link agent-hub`, and go on with step 4.

If you use the archive instead, unpack it into `~/.local/agent-hub` as the
[README](../README.md#archive) shows, and do not start it.

## 4. Import the ledger

The import reads the old data folder and writes into the new one. First the dry run. It
writes nothing:

```sh
hub import-ledger --from "$HOME/Library/Application Support/chief" --dry-run
```

`hub import-ledger` runs the install's `hubctl hub.import_ledger` with the same options; use
either.

It prints:

- the old database, with its size and its number of calls, endpoints and migrations, and how
  the import makes it a database of this build;
- the build record: the old one is only read, and this build writes its own;
- the name secrets, held items and listen-off folders it would copy;
- the setup record, the choices recorded in it, and what the first start will do with them;
- what it leaves behind, and why;
- which old links and which Codex table it would remove;
- the `rm` commands for the old folders (step 8);
- the order to follow: install, import, start.

If it would refuse, it lists the reasons and exits 1. When the dry run looks right, run the
import:

```sh
hub import-ledger --from "$HOME/Library/Application Support/chief"
```

It never writes to the old folder. It copies these items:

| From the old folder | To the new one |
| --- | --- |
| `chief.db` (SQLite copies it from a read-only connection, then checks the copy) | `hub.db` |
| `hub/names/` (name secrets) | `hub/names/` (folder 0700, files 0600) |
| `hub/held/` (what Claude Code hooks kept) | `hub/held/` |
| `hub/listen-off/` (your `hub listen off` folders) | `hub/listen-off/` |
| `hub-setup.json` (setup's record) | `hub-setup.json` |

Before the copy goes in place, the import makes it a database of this build:

- it drops chief proper's tables (agents, runs, turns, jobs, messages and the rest);
- it removes their migration versions and the Oban jobs of chief's queues;
- it runs this build's migrations;
- it checks the result again.

The calls, names and answers stay as they were. The new hub's first start then has nothing
to migrate, and keeps no copy. The old folder, unchanged, is your copy from before. If that
step fails, for example on a table or index of your own in the old database, the import stops
and replaces nothing. The dry run cannot run this step.

It leaves behind per-session state, logs, the old socket and the old upgrade copies
(`chief.db.*.bak`), and anything else in the old folder. chief's own `outbox/` and `turns/`
are there too, and are not part of the hub.

After the copy, it deals with what the old install left in your agents' configuration that
a setup of the new one would refuse. It writes no new entries there. It removes:

- the skill `~/.claude/skills/hub` and `~/.gemini/config/skills/hub`, when it is a link into
  the old install or a copy chief's setup made (a folder holding `.chief-hub-setup`);
- the Amp plugin `~/.config/amp/plugins/hub-inbox.ts`, when it is a link into the old install
  or a copy whose first line is `// Copied by chief hub.setup`.

Codex's `[mcp_servers.hub]` table in `config.toml` is chief's when its `env_vars` lists
`CHIEF_HOME` (chief's setup always listed it) or its command is under the old install:

- With Homebrew, its command is `$(brew --prefix)/bin/hub`, which is now the new client. The
  import rewrites that table's `env_vars` line in place (`HUB_HOME` for `CHIEF_HOME`) and
  changes nothing else, so Codex's approvals of the hub's tools stay.
- When its command is under the old install, or you edited the table by hand, the import
  removes it. The plan says how many tool approvals go with it, and gives the setup line that
  writes the table again with them (step 6).

Other entries that still run the old install's client are named, each with the lines that
renew it: Claude Code's hooks and MCP server, Amp's MCP server, Codex's hooks, and
Antigravity's MCP server and hook. This happens when the old client was not
`$(brew --prefix)/bin/hub`, for example with an archive install. The import does not edit
those files. Anything else there stays as it is.

It refuses, and writes nothing, when:

- a hub answers on the old socket or on the new one (stop it first);
- the new data folder already holds a database, or a name secret, held item, listen-off file
  or `hub-setup.json` with other content. `--force` replaces them and keeps a copy of each
  first: `hub.db.before-import-STAMP`, `hub/names.before-import-STAMP/` and the like;
- the old folder has no `chief.db`, or a database with no migrations table, or one with a
  migration this build does not know;
- the old database has a leftover `-journal`, or a `-wal` holding writes with no `-shm`
  beside it (reading it would write into the old folder);
- `--from` is not a folder, or is the new data folder, holds it or sits inside it.

An import stopped part way (Ctrl-C, a crash) can leave its copy behind, in a folder named
`.import-` and 12 letters beside the new database. The next run, dry or not, names each such
folder with its `rm -rf` line. It does not remove them itself, because another import may be
running.

Exit status: 0 imported (with `--dry-run`: it would import); 1 refused, the copy failed, or an
old entry could not be removed (the import itself stands); 2 a usage error.

## 5. Start agent-hub

```sh
brew services start agent-hub
```

Or run `hubd start` in a terminal of its own. Do not use both.

The first start repeats the setup in the copied record:

- it links the hub skill into `~/.claude/skills` when Claude Code is found, and the Amp
  plugin into `~/.config/amp/plugins` when Amp is found;
- it adds Claude Code's re-arm hook entries once, when Claude Code is 2.1.139 or later and
  the hub's SessionStart and Stop entries run the new client, unless the record says they
  were added already or turned off;
- if you allowed `agy` the hub's tools, it allows any tool this release adds.

It does not write the SessionStart and Stop hooks, MCP servers, Codex's part, or the allow
rules of Claude Code and Codex. It does not make the Antigravity skill link again either.

## 6. Set up what the start does not

Preview with the options you used before, for example:

```sh
hub setup --hooks --codex --allow-tools --dry-run
```

Then run the same line without `--dry-run`. `hub setup` runs the install's
`hubctl hub.setup` with the same options. What applies to you:

- **Codex:** with Homebrew, the import already brought chief's table up to date, and this
  line finds it in place. If the import removed the table instead, this line writes it
  again. Give `--allow-tools` in the form the import's plan named, since Codex's approvals
  went with the old table. If `hub doctor` still warns about Codex's table, and the setup
  refuses it as defined differently, take it out and write it again:

  ```sh
  hub setup --remove-codex
  hub setup --codex --allow-tools
  ```

  `--remove-codex` also takes out Codex's hub hooks; `--codex` writes them again.
- **Antigravity CLI:** if the import removed `~/.gemini/config/skills/hub`, run:

  ```sh
  hub setup --antigravity
  ```

- **Claude Code:** entries that name `/opt/homebrew/bin/hub` need nothing. If one names the
  old install's own path (`…/opt/chief/libexec/bin/hub` or `~/.local/chief/current/bin/hub`),
  the import's plan named it with the lines that renew it.
- **Anything else the plan named:** run the lines it gave, after this install's hub has
  started.

Then check everything:

```sh
hub doctor
```

It changes nothing. It prints a `fix:` line under each check that needs one.

## 7. Restart your sessions

Each open session still runs the old install's MCP server or plugin. Restart them:

- Claude Code: quit and start it again;
- Codex: quit and start it again as `codex --no-daemon`;
- Antigravity CLI: quit open `agy` sessions and start them again;
- Amp: run "plugins: reload" from the command palette, or quit and reopen Amp.

## 8. Remove the leftovers

Nothing removes these for you. Remove them only once the new hub has your calls
(`hub agents`, `hubctl hub.calls`).

The import's last lines name the old service log, the old archive folder and a stopped
import's copy, each with its command. It names the old data folder with its command only when
the folder holds nothing but what the import knows. chief kept its own `outbox/` and `turns/`
there, so for a folder chief used, the import names those instead and leaves the command to
you:

```sh
rm -rf ~/'Library/Application Support/chief'
```

The old service log:

```sh
rm -rf "$(brew --prefix)/var/log/chief"
```

The old archive folder, with the client link chief's start made there:

```sh
rm -rf ~/.local/chief
```

`brew tap` still lists chief's tap; untap it when nothing else comes from it. Check your shell
aliases and profile for `chief`, `chiefctl` and `CHIEF_` too.

## What this was tried on

The import ran from the two published chief archives, 0.1.0-pre.39 and 0.1.0-pre.35, into a
build of agent-hub, in a throwaway home. The old install's own hub made the calls, names,
notes and lines. After the import, every one read back from the new hub. The old folder was
the same, entry by entry. The database had exactly this build's migrations and none of
chief's tables, and the first start copied nothing.

A real setup was then moved this way, from chief 0.1.0-pre.39 installed with Homebrew to
agent-hub 0.1.0-pre.40, with chief uninstalled first: 2,285 calls, 226 endpoints and 224 name
files. The old database still had its `-wal` file, with the `-shm` beside it, and the import
read it. Afterwards an old call read back from the new hub and `hub doctor` reported no
failure. Claude Code's hooks and allow rules needed nothing, Codex kept its tool approvals and
its trust of the hub's hooks, and the first start added no re-arm entries again. One setup step
was left, the line the import's plan named for the Antigravity skill link.

Not tried on a real install: the link error with chief still installed (step 3), a move from
Homebrew to the archive, and `brew services` for the new hub.
