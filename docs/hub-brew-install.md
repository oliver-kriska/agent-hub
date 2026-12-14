# The hub through Homebrew

Homebrew installs the release and upgrades it. You get three commands on your PATH:
- `hubd` runs the hub;
- `hubctl` runs maintenance tasks;
- `hub` is the client every session uses.

The data stays in `~/Library/Application Support/agent-hub` (the database `hub.db`, the socket
`hub.sock` and the name secrets in `hub/names/`). That is outside Homebrew's files, so upgrades and
uninstalls leave it alone. No client needs `HUB_SOCKET` or `HUB_HOME`.

**State (2026-11-17):** chief, this hub's earlier name, was in use with the real
`/opt/homebrew` from chief 0.1.0-pre.7. A plain `brew upgrade` (pre.7 to pre.8) killed the
running clients, which led to the changes in chief 0.1.0-pre.9 described under Upgrade. Those
were tested in a throwaway Homebrew and with a packaged build whose release folder was
deleted under it.

The shell blocks on this page have no `#` comments on purpose: macOS's zsh does not treat `#`
as a comment when you paste into it.

## What it needs

- **A Mac:** Apple Silicon, macOS 15 or newer. The release brings its own Erlang and Elixir.
- **An up-to-date Homebrew:** run `brew update` before installing. On macOS 15, Homebrew
  5.1.4 failed with `undefined method 'lock_or_wait'` even with the release already cached.
- **GitHub CLI:** `gh` from Homebrew (`$(brew --prefix)/bin/gh`), logged in (`gh auth login`)
  to an account that can read the repository. The repository is private, so the formula fetches the archive through `gh`.
  No token goes into the environment, a file or a command line. Homebrew then checks the
  archive's sha256 as usual.
- **The `hub` name on your PATH.** GitHub's old `hub` formula (`brew list hub`) installs
  `hub` too, and Homebrew refuses to install both. Remove it with `brew uninstall hub`, or give
  the client another name: `client=` in `rel/make-formula.sh`, then regenerate the formula.

## Install

```sh
brew update
brew tap oliver-kriska/agent-hub https://github.com/oliver-kriska/agent-hub.git
brew install oliver-kriska/agent-hub/agent-hub
```

The tap clones the repository to read `Formula/agent-hub.rb`. That file comes with the first
agent-hub release; before it, the install finds no formula. The install and each upgrade print
the data directory and the first steps. If the tap fails, check access through `gh` and Git
separately:

```sh
gh repo view oliver-kriska/agent-hub
git ls-remote https://github.com/oliver-kriska/agent-hub.git HEAD
```

If `gh` cannot see the repository, check that its signed-in account has private beta access.
If `gh` succeeds but Git fails, you can tell Git to use that login for github.com with
`gh auth setup-git --hostname github.com`, then retry the tap. Skip this if Git already works.

## Start and stop

Run `/opt/homebrew/bin/hubd start` in a terminal of its own. It runs the hub, as
`mix run --no-halt` does in a checkout.
- `hubd start --help` (or `-h`) says what it reads and starts nothing. It takes no other
  arguments: anything else after `start` (or `start_iex`, `daemon`, `daemon_iex`) is refused
  with one line.
- A start while a hub already answers on the socket stops at once with one line:
  `hubd: not starting: a hub is already listening on …`. It stops before it migrates,
  reconciles or changes anything, so the running hub's turns are untouched.

`hubd stop` from any terminal stops it with a clean shutdown. It finds the hub by its socket.

Check it:

```sh
hub --version
hub --as me agents
```

`hubd status` checks the same local socket as `hubd start`. It exits 0
if the hub answers and can read its ledger, or 1 if not. Run it with the same `HUB_HOME`
as at start; it ignores the client's `HUB_SOCKET` override. It takes no name and consumes no
messages.

Every session uses `hub` (or `/opt/homebrew/bin/hub`), with no `HUB_SOCKET`. After a move
from a checkout, that replaces the checkout's `bin/hub`.

### Or start it at login

`brew services start agent-hub` starts the hub now and at every login, with no
terminal of its own:
- What runs: `/opt/homebrew/opt/agent-hub/bin/hubd start`.
  - The PATH is `/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin`.
  - The job is `~/Library/LaunchAgents/sh.brew.agent-hub.plist`, written by `brew services`
    (`homebrew.mxcl.agent-hub.plist` with an older Homebrew).
- Upgrades work as in a terminal: the hub hands over to the new version itself.
- The log, output and errors together, is `/opt/homebrew/var/log/agent-hub/hub.log`. Nothing
  rotates it.
- How to stop it:
  - `hubd stop` stops it until the next login. launchd does not restart it because it
    exited.
  - `brew services stop agent-hub` stops it and takes it out of login.
  - `brew services restart agent-hub` starts it again.
- Not both: run the hub this way or in a terminal, never the two together.
  - If a hub is already answering on the same socket, a second start exits 1 with
    `hubd: not starting: a hub is already listening on …`.
  - A login start that finds a terminal's hub ends there and is not tried again.
  - To move a terminal hub to this way: `hubd stop` from another terminal with the same
    `HUB_HOME`, then `brew services restart agent-hub`.
- A hub that only connects sessions needs no other PATH. One that runs Amp or Codex thread
  endpoints must find `amp` or `codex` and, for a CLI installed with npm, `node`.
  - Only if the PATH above misses them: put the line `PATH=<what echo $PATH prints>` in
    `~/.homebrew/services/agent-hub.env` (`$XDG_CONFIG_HOME/homebrew/services/agent-hub.env` if you
    set `XDG_CONFIG_HOME`).
  - Then run `brew services restart agent-hub`.

## Claude Code and Amp

One MCP entry for every session, with no `env` and no `--as`. Each session takes its name from
`HUB_NAME` in the environment it starts in:

```sh
claude mcp add --scope user hub -- /opt/homebrew/bin/hub mcp --harness claude
amp mcp add hub -- /opt/homebrew/bin/hub mcp --harness amp
HUB_NAME=reviewer claude
```

`hubctl hub.setup --hooks` runs the first line for you.

- Set `HUB_NAME` per command, not with `export`. A second session started from an exported
  shell takes the same name.
- `/opt/homebrew/bin/hub` stays the same across upgrades: Homebrew points it at the new
  version.

**The skill and the Amp plugin** are files inside the release. Link them once, and every
upgrade updates them:

```sh
hubctl hub.setup --dry-run
hubctl hub.setup
```

It does what these lines would, and no more: it adds no MCP entry and changes no settings.
At the end it prints the two `mcp add` commands above, which it does not run.

```sh
mkdir -p ~/.claude/skills ~/.config/amp/plugins
ln -s /opt/homebrew/opt/agent-hub/libexec/skills/hub ~/.claude/skills/hub
ln -s /opt/homebrew/opt/agent-hub/libexec/amp/hub-inbox.ts ~/.config/amp/plugins/hub-inbox.ts
```

- `opt/agent-hub` is Homebrew's version-free path to the installed version. The formula's
  `hubctl` passes it to the task, which uses it only when it is the running version.
- A link that is already right is left alone; one of its own to another version is replaced.
  Anything else at either place (a directory, a file, someone else's link) stays, nothing
  changes and it exits 1; `--force` replaces it. `--remove` takes away only its own links.
- `--copy` copies instead of linking, in case Claude Code or Amp do not follow links. Run it
  again after every upgrade then.
- The plugin is at `amp/hub-inbox.ts` from v0.1.0-pre.7. Every release also
  has it under `libexec/lib/hub-*/priv/amp/`, a path that changes with each version.
- The plugin uses the client of the release it sits in before looking elsewhere. It finds it
  through the symlink, so it names the versioned Cellar path. In Amp in a terminal it restarts
  itself after an upgrade (from v0.1.0-pre.17); in the desktop app, reload it (below).
- Not checked yet: that Claude Code and Amp follow these symlinks.

## Upgrade

```sh
brew upgrade oliver-kriska/agent-hub/agent-hub
```

Nothing else. A hub started with `hubd start` notices the new version
and restarts itself on it. In this order:
1. **Homebrew** installs the new version and deletes the old version's files at once.
2. **The running hub** keeps working from memory. Calls between sessions still go through:
   requests, answers and notes.
3. **It notices the new version.** From then on it starts no new turn of a callee (Codex,
   Amp): every turn queue is paused. Those wait in the ledger.
4. **It waits** for the turns already running to end, then exits with status 75. That can take
   as long as the longest running turn.
5. **`hubd start`** (the wrapper the hub runs under, in the same pane and the same process
   tree) prints `hubd: handing over to agent-hub <new version> (commit …)` and starts the new
   version.
6. **The new version** migrates when it starts. When it has migrations to run on an existing
   database, it first copies the database beside it. If `hubctl hub.setup` was run once, it
   then links any new skill or Amp plugin file the same way. Then the queued turns run.

How long: the hub reads the installed build every 30 seconds and acts on two reads that agree,
so it notices the upgrade within about a minute. The restart then follows the end of the
last running turn by up to 30 seconds and takes about a second. In a test with a turn running
for 100 seconds:
- the new version was noticed 40 seconds after `brew upgrade` ended;
- it was running at 101 seconds, migrated, with the new skill and plugin linked;
- the queued turn ran a second later.

**Running clients keep working:** every session's `hub mcp`, a waiting `hub next`, and
`ask --wait` or `inbox --wait`. They load everything they need before they wait, and they
reconnect once the new hub is up. Until their session restarts, they run the old client
code. That is fine: the wire stays compatible. `hub mcp` says once on stderr that it differs
(`hub whoami`, `hub agents` and `hub --version` say it too; `next` and `--wait` do not).

**If the warning says “restart nothing yet”,** the hub may not have checked its install
since Homebrew changed the link. Wait a minute, then run `hub --version` using the same client
path and socket. If the same warning returns, check which `hub` your PATH, hooks and MCP entry
select. If the builds match, nothing needs restarting unless you want an already-running
client to load the new code.

Once the hub has seen the new client's build in its install, the advice is more specific:

```text
hub: the running hub is agent-hub 0.2.0 (commit …), this client is agent-hub 0.3.0 (commit …), the installed build: restart nothing, the hub restarts onto it by itself within about 2 minutes
```

When the hub reports turns it started that still run, the time reads "once the 2 turn(s) it
started have ended" instead. A hub that does not restart by itself (`HUB_AUTO_RESTART=0`,
or started without `hubd start`'s restart) gets "restart the hub to run it (it does not
restart by itself)". A hub so old that it reports no build gets no line. A hub that gives
its build but no install report (one not started by the version-free path, or one started
from a checkout) gets the line as before:

```text
hub: the running hub is agent-hub 0.3.0 (commit …), this client is agent-hub 0.2.0 (commit …): restart whichever was not restarted after the upgrade (the hub, or this client)
```

**New commands run the new version.** `/opt/homebrew/bin/hub` and the `opt` path follow the
upgrade, also in a shell that has `hub` cached. A client started by the old version's own
path (`…/Cellar/agent-hub/<old>/…`) cannot start again: "No such file or directory". Should a
running client still need a file it no longer has, it stops with one line saying its release
is gone, and exits 1.

**What only a reload does.** Amp loads a changed plugin only when the plugin is reloaded
or its process starts again. From v0.1.0-pre.17, in Amp in a terminal, the plugin exits by
itself at a turn's end once the hub runs the upgrade, and Amp starts the new version's
(see [Upgrading in the quick start](hub-quickstart.md#upgrading); `HUB_AMP_SELF_RESTART=0`
turns it off). In the desktop app, and from an older plugin, run `plugins: reload`. Until
then its "answer with:" line names the old Cellar path. A request's `answer_with` names
`/opt/homebrew/bin/hub`, so it stays right.

**Turning it off.** Start the hub with `HUB_AUTO_RESTART=0 hubd start`: it runs as before
and keeps running the old version after an upgrade. It logs once, then at most hourly:

```text
hub: agent-hub <new> (commit …) is installed, but this hub still runs agent-hub <old> (commit …): restart it to run the new version
```

Until you restart it, calls between sessions go through, but a callee turn fails with "this
hub's release is gone …: restart the hub to run the new one". Restart it with `hubd stop`,
then `hubd start`. The new version migrates when it starts. The automatic restart also
needs the hub to have been started by the version-free path: `hubd` or
`/opt/homebrew/bin/hubd`, not a `Cellar/agent-hub/<version>` path, and by `hubd start`, not
`hubd daemon` or `hubd start_iex`. A hub started any other way does not restart itself. It
logs the restart line hourly, and holds callee turns until you restart it.

`hubd start` is now a small shell with the hub as its child. Ctrl-C in the pane and `hubd
stop` stop the hub as before. TERM or HUP sent to that shell's PID is passed on to the hub as
TERM, and the shell waits for the hub to stop. Ctrl-C in a terminal keeps its usual BREAK
handling.

**If the new version fails at once** (within 15 seconds), the wrapper does not start it
again. It prints this line and ends with that status:

```text
hubd: the version started by the handover exited N after S s; not restarting it
```

The hub then stays down. A migration that failed is rolled back, the copy made before it is
beside `hub.db` (`hub.db.<old version>-<commit>.bak`), and the failure's crash dump is in the data
directory. To go back, see below.

**Crash dumps.** Only the hub writes a crash dump: `hubd start` (and `start_iex`,
`daemon`, `daemon_iex`) puts it in the data directory, which it makes 0700 if it is missing.
The dump holds names' secrets and the emulator writes it readable by the file's group
(staff), so it goes there only while that directory is yours alone (mode 700, no ACL). A
data directory made by `hubd start` or its migrate always is. One you made yourself and left
open to others gets no dump, and the hub says so when it starts: `chmod 700` it (and remove
any ACL) to get one. Nothing to do at an upgrade, and an existing dump is left as it is. The
`hub` client never writes one (it would hold the name's secret), and
neither do one-shot commands: `hubctl` tasks, `hubd eval`, `hubd stop`.
A `hubctl` task whose reader goes away (`hubctl hub.calls | head -1`) ends quietly with
status 141. `ERL_CRASH_DUMP_SECONDS` set by you is kept. The agents the hub starts do not
inherit the hub's setting.

**The files the refresh reads.** Every release has its skills under `skills/` (one directory
each, today `skills/hub`) and its Amp plugin files under `amp/` (`amp/*.ts`, today
`amp/hub-inbox.ts`). That layout stays the same across versions. A skill or plugin file a
later version adds is linked at its first start. Starting the hub leaves live links to
another install or checkout alone. To switch them to Homebrew, run its `hubctl hub.setup`.

**To go back:** use the database copy and install the archive of the old version as in the
[rollback instructions](hub-quickstart.md#going-back). `brew switch` no longer exists, and after an upgrade the old
version is gone from the Cellar.

## Uninstall

Stop your hub. If you started it at login, run `brew services stop agent-hub` first. If you ran `hub.setup`, first follow the [agent cleanup steps](../rel/overlays/README.md#uninstall-without-deleting-your-calls) while `hubctl` is still installed. Skip cleanup for integrations you did not add. Then remove the private formula and tap:

```sh
brew uninstall oliver-kriska/agent-hub/agent-hub
brew untap oliver-kriska/agent-hub
```

The data directory stays. Uninstalling and reinstalling the formula does not reset your calls.

## Making the formula (for each release)

For a tag, `script/release-build.sh TAG` does the build, the staging below and a trial of the archive in one command, and prints the publishing steps for you to run. The steps below are the same ones by hand.

To rehearse a private release before tagging it, set `V` to the exact version printed by
`rel/package.sh`, including the commit suffix for an untagged build. Stage the formula beside
the archive:

```sh
archive="_build/package/agent-hub-$V-macos-arm64.tar.gz"
formula="_build/package/agent-hub.rb"
rel/make-formula.sh --private "$archive" > "$formula.new" &&
  mv "$formula.new" "$formula"
```

This checks the archive's `.sha256`, `BUILD`, first-call guide and notices before emitting
the formula. It needs no `gh` login and leaves `Formula/agent-hub.rb` alone.

To test the install, put the staged `agent-hub.rb` in a disposable tap's `Formula/` directory.
Use that test prefix's `brew` and a separate cache for every step. The formula still names
the real private URL, so copy the archive to the path printed by
`brew --cache --build-from-source <tap>/agent-hub` before running `brew install <tap>/agent-hub`
and `brew test <tap>/agent-hub`. If `--cache` refuses to load the formula, review it and trust
just that formula with `brew trust --formula <tap>/agent-hub` in the test environment. The
private downloader requires `bin/gh` in that prefix even when the archive is cached.

After the private release is published, from a checkout with its tag:

```sh
rel/make-formula.sh
git add Formula/agent-hub.rb
```

`rel/make-formula.sh` reads the sha256 from the published release's own `.sha256` file.
If you staged the same archive, `cmp _build/package/agent-hub.rb Formula/agent-hub.rb` should report
no difference. Then commit the formula. `rel/make-formula.sh --check` works offline: it
checks that the formula matches the generator and that no newer tag exists. `brew update`
then brings the new formula to every tap.

### Staging a public binary without publishing the source repository

The commands under **Install** above still use the private tap. For a public release, the
archive can live in a separate public GitHub releases repository and the formula in a
public tap. Neither needs a copy of this checkout or its Git history. Homebrew downloads
the public asset directly and verifies its checksum; the person installing agent-hub needs no
GitHub login or `gh`.

From a clean release build, set `RELEASE_REPO` to the public `OWNER/REPO` chosen to host
the binaries and `V` to the archive version. Stage the formula locally:

```sh
archive="_build/package/agent-hub-$V-macos-arm64.tar.gz"
formula="_build/package/agent-hub.rb"
rel/make-formula.sh --public "$RELEASE_REPO" "$archive" > "$formula.new" &&
  mv "$formula.new" "$formula"
```

This checks the archive against its adjacent `.sha256`, validates the version and commit in
`BUILD`, and requires both the first-call guide and the third-party notices index. Only a
successful run replaces the staged `agent-hub.rb`. It doesn't change the private formula,
publish a release, or edit a tap.
Working from an untagged candidate rehearses the same steps without claiming a stable version.

For the public tag, rebuild and stage again rather than renaming a candidate. Review the
archive contents (including the readable client scripts, plugin and migrations), third-party
notices and agent-hub's own distribution terms before publishing. `rel/package.sh` and
`--public` do **not** sign or notarize the release. For public distribution, sign the native
code with Developer ID, submit it to Apple's notary service, and verify a quarantined
download on a clean Mac with Gatekeeper enabled. Generate the checksum and formula from
the final signed bytes, not the unsigned rehearsal.

Use the [first-call guide](../rel/overlays/README.md) for the release page. Publish only
the approved package and its checksum as release assets, not the checkout, logs or test
ledger. Before adding `agent-hub.rb` to the public tap, download both assets from the final tag
without credentials, compare the digest with the staged formula, and check
`shasum -a 256 -c` against the downloaded bytes. Then test the tap from a fresh prefix
with `brew install`, `brew test` and the guide's first call.
