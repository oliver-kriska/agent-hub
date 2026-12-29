# Developing agent-hub

This page is for someone who changes the hub itself. It covers how to build and run it from
source, how to test it, what to check before a push, the guard tests, the rules that keep
older clients working, and how a release is cut. Each section names the files it rests on;
when this page and a file disagree, the file is right, and this page needs fixing.

To use the hub, start with the [README](../README.md) and the
[quick start](hub-quickstart.md) instead.

## Build and run from source

You need Erlang/OTP and Elixir 1.20. The project is built and tested on OTP 29 with Elixir
1.20.4. The release build pins the same versions (`MISE_ERLANG_VERSION`,
`MISE_ELIXIR_VERSION` in `script/release-build.sh`), and `.tool-versions` names them for `mise`
and `asdf`. The Amp and OpenCode plugin tests need `bun`.

```sh
mix deps.get
mix run --no-start -e "Hub.Release.migrate()"
```

The first `mix run` compiles the dependencies. On OTP 29 the `yamerl` dependency prints
warnings about a deprecated `catch`; they are harmless. Use the migrate step, not
`mix ecto.create`: it makes the data folder 0700 and the database 0600.

**Where a checkout keeps its data.** Without `HUB_HOME`, a checkout uses its own `var/`: the
database `var/hub_dev.db`, the socket `var/hub.sock`, the logs `var/logs/`
(`config/config.exs`). With `HUB_HOME` set, the database is `HUB_HOME/hub.db`, the socket
`HUB_HOME/hub.sock` and the logs `HUB_HOME/logs` (`config/runtime.exs`). Keep the path short:
macOS limits a unix socket path to 104 bytes.

**Use a throwaway data folder while you work.** There is one hub per socket, and the hub you
use every day has its own data folder. Never start a development build on that folder, and
never write to it. Give every command of a session the same throwaway `HUB_HOME`:

```sh
export HUB_HOME="$(mktemp -d /tmp/hub-dev.XXXXXX)"
mix run --no-start -e "Hub.Release.migrate()"
mix run --no-halt                      # the hub, in its own terminal
bin/hub --as me whoami                 # from another terminal, with the same HUB_HOME
mix hub.stop                           # stops the hub that answers on that socket
```

`bin/hub` in a checkout runs the client (`priv/hub/hub.exs` and its parts in
`priv/hub/client/`) on the `elixir` in your PATH. It finds the socket from `HUB_SOCKET`,
else `HUB_HOME`, else the checkout's `var/` (`bin/hub`).

**Listeners.** The hub listens on its unix socket only. A release runs without Erlang
distribution. Never start a node with `--sname` or `--name`, and open no TCP port for the hub.
Before and after a trial that starts a hub or a release, run `lsof -nP -iTCP -sTCP:LISTEN`, and
stop anything you started that is still listening.

**Agents in trials.** A test or trial never runs a real `claude`, `codex`, `amp` or `agy`,
and never touches your real home. The tests use stand-ins. `script/release-trial.sh` runs a
release under `env -i` with a throwaway home and data folder.

**A check by hand in a real harness.** Some things show only in a real `claude`, `codex`, `amp`
or `agy` session. Such a check is run by the person whose login it is, or on their yes after
they have seen the whole command line. Do not start the session with `--strict-mcp-config`, a
changed permission mode or changed allow rules: a check that passes only with everything else
switched off does not show the change in a real session. Where the session has to stay off the
installed hub (a throwaway hub), use a throwaway config folder or settings of the trial folder
alone, and write into the trial's note what the session ran with and what the trial therefore
does not show.

## Tests

The suite is ExUnit (`test/`) plus Bun tests for the Amp and OpenCode plugins
(`bun test test/amp test/opencode`). The tests use their own folder, database and socket under
`/tmp/hub-test-PID`, removed at the end (`config/test.exs`), so a test run never meets a
running hub.

Keep `Hub.DataCase` tests synchronous. Each partition shares one SQLite sandbox connection
so the next test starts only after the previous rollback finishes. With two connections, the
next sandbox can read before the rollback ends, then fail immediately with `SQLITE_BUSY` when
it tries to write. SQLite doesn't wait for the busy timeout on that upgrade. The running hub
uses five connections and starts write transactions with `BEGIN IMMEDIATE`.

**Partitions.** The whole suite takes too long in one BEAM, so it runs as N partitions side
by side: `script/test-partitions.sh -n 5`. Each partition is `mix test --partitions N` with
its own `MIX_TEST_PARTITION`. With `script/test-partitions.times`, the slowest files are dealt
out first. `--failed` reruns only what failed in the last run. Each partition writes its log to
`tmp/test-partitions/`. (`script/test-partitions.sh`)

To refresh the weights without changing test concurrency, run the following from the root.
After a green run, compare the output with `script/test-partitions.times`. Replace the slow
rows and keep `*` for the other files. The formatter divides each partition's async time among
its concurrent modules in proportion to their elapsed time, including setup and cleanup.

```sh
script/test-lock.sh -- script/test-partitions.sh -n 5 -- --formatter=ExUnit.CLIFormatter --formatter=Hub.Test.PartitionTimes &&
  awk '$1 >= 10' tmp/test-partitions/weights-[1-5].txt | sort -rn
```

**Linux (experimental).** Run `script/test-linux.sh` for arm64 or
`LINUX_ARCH=x86_64 script/test-linux.sh` for x86_64 with Docker running.
It takes the test lock itself. It builds a Debian image with the pinned OTP,
Elixir and Bun versions, then runs the partitions and both plugin suites as a non-root user
without network access or host mounts. It copies the working versions of tracked files only:
stage new files first. The host's `deps/` and `_build/` stay out. The script prints failures
before removing the container, so redirect output to a file if you need the logs later.

Start **Actions → Linux → Run workflow** by hand to run the same suites on native Ubuntu
24.04 x86_64 and arm64 runners. Each architecture has two required jobs that can run in
parallel: `suite` runs Elixir and Bun; `package-and-guide` builds the archive twice with the
pinned Docker builder, installs it from the packaged guide and answers a call. Separate,
non-blocking jobs try the service with a real systemd user manager and report if none is available.

In a checkout the hub still uses `var/`. A release uses `HUB_HOME` when set, otherwise
`~/Library/Application Support/agent-hub` on macOS. On Linux the default is
`$XDG_DATA_HOME/agent-hub` for an absolute `XDG_DATA_HOME`, else `~/.local/share/agent-hub`.

On Linux, `mix hub.stop` and the local release commands `hubd pid` and `hubd stop` identify
the listener by connecting to `hub.sock` and reading `SO_PEERCRED`. They don't need `lsof`.
Stop opens a process descriptor (pidfd), checks the peer and socket again, then signals and
waits on that descriptor. If the kernel reuses the PID, the new process won't get the signal.
This needs Linux 5.3 or newer, permission to use `pidfd_open` and `pidfd_send_signal`, and
system Perl with `Socket` and `syscall.ph`. If unavailable, stop fails rather than signalling
by PID. On macOS, stop and `hubd pid` use `/usr/sbin/lsof` to find the listener.

For a small Linux image, install `procps` and `perl` (Debian package names). The clients read
arguments and working folders from `/proc` where possible. Without `lsof` there is no fallback
for an unreadable working folder. Automatic agent identification and session liveness checks
need `ps` for ancestry and start times. Use `--as NAME` for manual commands without it. To
run agent turns the hub needs Perl to set up the process group and `kill` to stop it.

The archive tests use `bsdtar` for the header checks and the platform's `/usr/bin/true`
for the native inventory. This runner tests source changes. To try an unpacked release,
see [the Linux archive](#linux-archive) below.

**One test run at a time, through `script/test-lock.sh`.** Many tests measure time: how long a
wait lasts, when a timer fires. On a loaded machine they fail even though nothing is broken.
Two suites at once load the machine that way, and two partitioned runs with the same N also
write over each other's logs and failure lists. So every run goes through one lock file
(`script/gate-lock.sh`):

```sh
script/test-lock.sh --who NAME --what "what runs" -m 15m -- mix test test/hub/x_test.exs
```

- A run lasts at most 15 minutes (`-m`). At its end time the command is stopped (exit 124).
- While a gate or another run holds the lock, it refuses with exit 2 and says whose lock it is.
  With `--wait-max TIME` it waits for the lock and takes it when it is free.
- When a gate starts, a running focused run is stopped (exit 125).
- Each `--who` name pauses for as long as its last run took, at least one minute and at
  most 15 minutes. Time waiting for the lock doesn't count. `--gap TIME` overrides the
  pause before this run. A refusal names the time to try again. A previous run with no
  recorded duration still costs a 15-minute pause.
- A lock whose holder is gone, or one over 60 minutes old, is replaced.

A refusal means "not now", not a failure. Make your last edit before you start a run, and
don't commit in the same worktree while it runs: a test that builds from the tree sees the
change.

**Tests that pin a text.** Some tests fail on purpose when a text changes, so that someone
reads the change:

- `test/hub/setup/allow_test.exs` pins the MCP tool descriptions, the listen tool, the MCP
  instructions and Codex's addition (`@texts_sha256`). Change one of them and you update the
  hash in the same commit, with a line in its comment saying what changed.
- `test/hub/ledger_plans_test.exs` checks that what runs on the hub's timer and on every
  `agents` and `inbox` reads a hub table through an index, never whole. Run it when you change
  one of those queries.

## Before a push

Run `script/worker-check.sh`. It works on your diff against the merge-base with a base branch
(`--base REF`, default `origin/main` as of your last fetch; it fetches nothing). In a
repository with no `origin/main` yet, give `--base` a branch or commit that exists. It
checks:

- **format:** `mix format --check-formatted` on the whole tree. Run plain `mix format` first.
  Never give `mix format` a file outside the formatter's inputs (`.formatter.exs`), such as
  `priv/hub/hub.exs`: it rewrites the whole file.
- **compile:** `MIX_ENV=test mix compile --warnings-as-errors`.
- **client:** `script/hub-client-check.sh`, when the diff touches `priv/hub/`. It compiles the
  client as the release does. A warning counts: in the client it would land in every hook's
  output.
- **shell:** `sh -n`, and `shellcheck -x -S warning` when installed, on each changed script.
- **names:** your added lines hold no login name, no home path and no match of the local names
  file (one extended regex a line, kept in the repository's `.git/info/worker-check-names`,
  never in the tree). `script/names-check.sh` runs the same check on the whole tracked tree.
- **secrets:** `script/secrets-scan.sh`, gitleaks on the tracked tree with `.gitleaks.toml`.
  Without gitleaks it says so and passes.
- **main:** the base is an ancestor of HEAD; merge it first.

Then it prints one `script/test-lock.sh` line with the test files your diff must run, each
with its reason: the changed tests, the tests that name a changed module, and the guards a
changed path needs. `--run` runs that line. (`script/worker-check.sh`)

A branch is never force-pushed. If you have to rebase a pushed branch, push it under a new
name.

## The gate

The gate is every check, once, on one commit, before it is merged to `main`:
`script/gate.sh COMMIT`, in a clean checkout at that commit.

1. It takes the lock. Behind a focused run it waits.
2. It waits until the 1-minute and 5-minute load averages are both under 12 (`--load`), at
   most 20 minutes (`--wait-max`). Then it runs anyway and says so, or with `--give-up` exits 2.
   Over a load of 60 (`--load-hard`) it never runs: it waits for the load to fall, at most 30
   minutes, and then exits 2. At that load a run measures only the machine.
3. It runs the format check, the compile with `--force --warnings-as-errors`, the whole suite
   in partitions (the failures once more if any failed), `bun test test/amp test/opencode`, the formula
   check (`rel/make-formula.sh --check`), the names and secrets checks, and checks that the
   head and the worktree did not change.
4. It lists the TCP listeners and the install folder before and after, and prints what
   changed.

Exit 0 is green, and 1 is red. Exit 3 means some tests failed but passed when rerun: the gate
names them, and a person decides. Exit 2 means the gate did not start. (`script/gate.sh`)

## The guard tests

The hub was taken out of a larger project, and then renamed in steps: the OTP application,
the environment names, the release's commands, the project's name, and the internal names.
A branch that merges late can bring an old name back, and an old name usually fails without
a word: `System.get_env` of an old variable returns nil, and a path under an old folder finds
nothing. The guard tests keep the old names out:

| Test | What it keeps out |
|---|---|
| `test/hub/boundary_test.exs` | a module of the old project named anywhere under `lib/` |
| `test/hub/app_boundary_test.exs` | the old OTP application name |
| `test/hub/env_boundary_test.exs` | the old environment variable names (all are `HUB_*` now) |
| `test/hub/command_boundary_test.exs` | the release's old commands, database name and build line |
| `test/hub/name_boundary_test.exs` | the old project name in folders, the archive, the formula, the service |
| `test/hub/word_boundary_test.exs` | the old name as a word, in any case, in any file's name or text |
| `test/hub/formula_env_test.exs` | a variable the formula sets that nothing in the build reads |

**An exemption is a line of data.** Each guard has an `@exempt` list. An entry names where
(a path pattern), which forms (a pattern for the form, or `{:line, pattern}` for the line it
is on), why it is allowed, and what will remove it. Some places must keep an old name: the
ledger import, which reads an old install, and the page that walks a user through that move.

To add one honestly:

- **Cover only what must stay.** Anchor the pattern on the text of that line, not on the
  whole file. In `command_boundary_test.exs`, a `{:line, pattern}` covers a form only where a
  match of the pattern holds the form itself, so a second old name on the same line is still
  caught.
- **Say why in words a stranger understands, and say what removes it** (a later change, or
  "never" when it is part of what the code does).
- **Don't add an exemption to make a test pass.** First see whether the line can say what the
  thing is, without the old name.

An exemption that covers nothing any more fails the test as stale. It goes in the same commit
as the change that made it stale.

## Rules that keep older clients working

**The wire only grows.** A session keeps its `hub mcp` or listener running across an
upgrade: the hub restarts, its clients don't. So a hub must serve the clients of earlier
releases. Message types and fields are only added, never removed, renamed or given another
meaning. `test/hub/wire_compat_test.exs` pins what an older client sends and reads, byte for
byte. (`lib/hub/socket.ex`, its moduledoc)

**Session numbers.** A number is `<harness>:<session id>` (`claude:…`, `codex:…`, `amp:…`,
`antigravity:…`, `opencode:ses_…`): one per agent session, kept across compaction and resume, new after Claude
Code's `/clear` or a new Codex thread. A client states its number when it attaches, with where
it took it from (a hook's input, the environment, the harness's plugin, the tool call, or the
environment the process started with, which can be stale after `/clear`). The first delivery
of a request binds the call to the session that took it. Everything later on that call goes
to that session only, not to another session under the same name. An end with no number is
reached by its name. (`lib/hub/numbers.ex`; `test/hub/session_numbers_test.exs`)

**The wake cap.** Other names may wake one listening session at most 30 times in a rolling
hour (`HUB_MAX_WAKES_PER_HOUR`; 0 turns it off). A wake is one hand-over: one reply to a
waiting `inbox` or `next`, however many items it carries, or one pushed event. A `status`
wait also counts when other names' mail wakes it, except for a hold on the watched call. Only what
others start counts; answers to the session's own calls are never counted or held. Over the
cap nothing is dropped or refused: the items wait in the inbox and are handed over when the
window rolls. The sender is told once per call, the owner once per session and window, and
the receiving session once per hold. The count lives in memory: a hub restart forgets it. (`lib/hub/wake_cap.ex`;
`test/hub/wake_cap_test.exs`)

**The idle reminder.** Off as built (`idle_reminders` in config/config.exs); `hub listen reminders
on|off` writes the user's choice beside the listen-off list. Where it is on, the hook's listener
sends how long its session has sat idle (`idle_s`) with each wait, or `idle: "unknown"`, read from
Claude Code's undocumented `sessions/PID.json` (`HubIdle`); where it is off, that file is
opened only for an if-idle line (below). With nothing new for that session, the hub names the requests bound to it that it left
open, once each and without their text (`Hub.still_open/3`, event `reminded`, written when the
listener confirms), as one wake, at most one in 10 s over all sessions. A client that sends no
`idle_s` gets none, and an older hub ignores it. (`test/hub/idle_reminder_test.exs`)

**An if-idle line** (`hub say --if-idle`, `tell` with `if_idle`) is stored as a quiet line with one
more mark, so a sweep, an older hub or an older listener can only treat it as quiet. Its text leaves
the hub on evidence alone. A Claude Code hook's listener says with each wait that it can look
(`if_idle: "ask"`); when a line waits, the hub ends that wait with one fixed sentence, the listener
reads `sessions/PID.json`, and its next wait says what it saw. "idle" gets the line, as one wake;
"turn" gets it with no wake counted, and only a listener armed by a shown tool call of the main
conversation says that, in the 3 s after the call (the file says "busy" for a background subagent
too, so it cannot tell that the turn still runs); any other word gets nothing, and is what the
sender and `status` are told. The listener looks again before it prints. When the session has
changed, or the 3 s are over, it confirms nothing (`shown: []`): the line stays with the hub, and
the wake is given back. Until it confirms, no `inbox` and no other delivery lists the line.
A listener that finds its session in a turn leaves a mark for the hook of the next tool call,
which takes over from it. Every other client sends no such word, and its lines stay quiet.
(`Hub.Tools`, `idle_line/4`; `WaitHook`; `test/hub/if_idle_line_test.exs` and "a line said
--if-idle" in `test/hub/wait_hook_test.exs`)

**The hook's fast path.** In a Claude Code session, `hub wait-hook --rearm` runs after every
tool call, and has work only after the session's listener delivered something, while one is
armed that can only say that mail waits (after a tool whose hook text Claude Code may withhold),
or while one has an if-idle line for the running turn; the listener leaves a mark for that. The release's `bin/hub` looks for that mark first, with shell builtins
only. With no mark it starts nothing, which takes about 5 ms instead of a runtime's 150. When
it does start the client, it starts the runtime directly, without the release's start
scripts, and with tables and schedulers sized for a client. Anything not as expected goes the
long way. (`rel/overlays/bin/hub`, its comments; a checkout's `bin/hub` looks for the mark the
same way, then runs the client on your `elixir`)

**Clients that outlive an upgrade.** The release starts `Hub.ClientStart` directly, skipping
evaluation of the daemon's `runtime.exs` and the launcher's script. Keep its socket choice in
step with `config/runtime.exs` (`hub_client_build_test.exs`). Before a long wait, `HubCli.preload/0`
loads the four applications' modules except for named compiler and tooling modules. New modules
are included by default. `test/hub/client_preload_test.exs` checks the client's BEAM imports against
what a fresh VM actually loaded and cuts its code path before the first attach. Exercise new
delivery paths there too. Wrap work spawned during a wait in `HubCli.child/1`: Erlang's
undefined-call handler is per process. If the old keg is gone and a runtime module is missing,
the client names the module on stderr and exits instead of leaving a dead connection behind.
The Stop hook exits 0 before printing a delivery or mail notice and 2 afterward, so it wakes the session
only when there is mail to show. The macOS release trial moves the clients' release away
while `next`, MCP and the Stop hook wait, then checks that each gets its full request.

## How the hub fares in real sessions

`script/hub-analysis.exs` reads the ledger and the hub's log by default. Only `--projects DIR`
adds Claude Code transcripts. To check what the model saw, give the transcript folder for this
checkout (replace the example folder with its actual name):

```sh
mix run --no-start script/hub-analysis.exs --since 2026-12-01 --until 2026-12-02 \
  --projects "$HOME/.claude/projects/-work-agent-hub"
```

- It opens the installed ledger in place, read-only. Use `--db FILE` for a test ledger. It
  never asks the running hub, and starts none. The ledger and log show refusals, names that
  say another harness than their session's, and what a changed name left behind.
- With transcripts: hook deliveries shown to the model and those Claude Code withheld from it
  ("output withheld"), by the event that armed the listener; how long until a withheld call id
  came up again in the transcript, and which never did.
  They also show polling with `status` and `inbox`, errors from the hub and limits met.
- `--session` filters by session id, its start or a hub name. It does not enable transcript
  reading. `--json` keeps the same fields; without transcripts, the transcript lists are empty
  and only `limits.in_ledger` measures refusals.
- It prints counts, ids, names, times and the hub's own error texts, never a message's text.
- The records it looks for are Claude Code's own and may change with a version. Many
  deliveries under `no wake` are the sign of it.

**What you read stays on the machine.** The ledger and the transcripts on a machine also hold
the work of other projects. Reading them to see how the hub fares is fine, with the script or
without it, in the sessions of every project. What you learn there never goes into this
repository, neither quoted nor retold: not into code, tests, fixtures, docs, commit messages,
issues or release notes. Here, write counts and what the hub itself did; what a session was
about, and the names of other projects, people and paths, stay out. Never copy the installed
ledger. A folder containing `.jsonl` files selects those files alone. Otherwise the script
looks one level down, so `--projects ~/.claude/projects` selects all projects. Before opening
transcripts it prints the file and project counts on stderr. It searches tool inputs and
message text for tool names, hub commands, deliveries, call ids and the hub's error texts. The
script's own output has hub names, session ids and call ids in it: look before you share it.

## A load trial of the hub

`script/load-trial.sh` starts a hub of its own from this checkout, or from a release archive, in a
private folder with a private socket. Stand-in sessions under invented names speak the clients'
protocol to it, send each other requests, notes, cancels and lines at a steady rate, and
reconnect as the clients do when the hub is restarted in the middle. No agent program runs.

```sh
script/test-lock.sh --who NAME --what "load trial" -m 10m -- script/load-trial.sh
script/load-trial.sh --sessions 8 --rate 4 --time 14 --no-expire   # a tiny one, about half a minute
```

- Afterwards it compares the ledger with what each stand-in sent and received, and prints a line
  for each invariant, with the calls that broke it in order of time. It exits 0 only when all held,
  1 when one broke, and 2 when it could not start.
- What came more than once is counted by its cause. `--eager` makes the sessions that wait in the
  foreground wait again in the millisecond they confirmed, and some are then shown an item again:
  the hub marks an item only after the confirmation, and a line once every session it was offered
  to has answered. No shipped client does that: `hub next` and the wait hook end with what they
  print, and an agent's next call comes later.
- It prints delivery times and rates before, during and after the restart, the hub's memory,
  processor time and open files, and the stand-ins' own processor time. The numbers are of one
  machine and of stand-ins that never think for long: compare them with another run on the same
  machine only. `--files N` sets the inherited soft limit before startup. The checkout applies
  the same open-file rule as `hubd start`; an archive runs its own wrapper. Measured sizes are
  in [How much one hub takes](capacity.md).
- It does not run the shipped clients, a harness or its hooks, several machines, threads the hub
  runs, or the wake cap (off unless `--wake-cap` sets it).
- A broken invariant is a finding about the hub or the trial. Read its case before changing a check.
- The suite does not run a trial (it needs the dev build and half a minute at the least).
  `test/script/load_trial_test.exs` breaks each check once with made-up facts.

## What the logs may hold

The hub writes its log to `logs/hub.log` in the data folder, rotated at 1,000,000 bytes, with
4 older files kept. The folder is 0700 and the files are 0600. (`lib/hub/log_file.ex`)

- **Never** a request's, answer's or note's text, and never a name's secret.
- Debug lines never reach the file: Ecto's debug lines carry a query's parameters.
- A notice or worse goes in whole only from a module whose lines carry paths, names, ids,
  counts and statuses only, or when the line is marked `plain: true` where it is written. Any
  other such line, a crash report included, goes in as where and when only (module, function,
  line): an error's text may quote a request.
- The filter fails closed: a line it cannot read goes in as "a line of the hub".
- Paths, hub names and process names may appear.

The same holds for anything else you write: no token in a command line, a prompt or a log
line. A client never writes a crash dump (`bin/hub`): it would hold the name's secret, in
whatever folder the session works in.

## A release

Starting with 0.1.6, build **three archives from one annotated tag**: macOS arm64,
Linux arm64 and Linux x86_64. Run the builds one at a time in the same checkout.
After all three pass their trials, publish six files: each `.tar.gz` and its `.sha256`.

`script/release-build.sh TAG` builds and tries the macOS archive. It never publishes,
pushes, tags or installs anything. (`script/release-build.sh`)

1. It refuses unless TAG is annotated, is in `origin/main` as last fetched, and `origin` is
   the GitHub repository that `rel/make-formula.sh` names in `repo=` at that tag.
2. It waits while a gate runs.
3. It clones the tag into `/tmp/release-build-VERSION`, always the same path: the build's
   path stays in the code, so only a build in the same path gives the same archive, byte for
   byte. Then `MIX_ENV=prod mix deps.get --only prod` and `MIX_ENV=prod sh rel/package.sh`.
4. It stages the Homebrew formula from the archive (`rel/make-formula.sh --public ARCHIVE`):
   the formula downloads the release asset by its public URL, so an install needs no GitHub
   login. `--private ARCHIVE` is the form for a private fork.
5. It runs `script/release-trial.sh` on the archive: unpacked in a throwaway folder, run under
   `env -i` with a throwaway home and data folder, and refused if its socket would be
   anywhere else. `--from OLDER_ARCHIVE` adds the upgrade from that release.

The Mac script prints the `gh release create` command for all six files. It expects the
Mac files in its output folder and the [Linux builds](#linux-archive) in `_build/package/`.
Build those before pushing the tag and publishing. Then commit the formula and try the
plain download and `brew install` without a login.

### Linux archive

With Docker running on the Mac and no test or gate in progress, use the **same annotated
tag** as the Mac build. Keep the previous Linux archive and its `.sha256` together.
Use an older archive of the same architecture. The default is arm64.

```sh
script/release-linux.sh --from /path/to/agent-hub-OLD-linux-arm64.tar.gz TAG
LINUX_ARCH=x86_64 script/release-linux.sh --from /path/to/agent-hub-OLD-linux-x86_64.tar.gz TAG
```

For the first rehearsal, run `script/release-linux.sh HEAD` on an earlier commit with the
Linux builder. Then pass that archive to `--from` on the new commit. `HEAD` builds committed
files only, including on a local branch. Without `--from` the upgrade check is skipped.
The script writes `agent-hub-VERSION-linux-ARCH.tar.gz` and its `.sha256` to `_build/package/`
only after both builds match and the trials pass. Nothing is published or installed. To repeat
only the trials, run `script/release-linux-trial.sh --from OLD_ARCHIVE NEW_ARCHIVE` with
the same `LINUX_ARCH`. Docker calls x86_64 `linux/amd64`. On an arm64 Docker host, the
scripts pass `+JMsingle true` to the emulated VM. The packager rejects that flag in an
archive. Run on native hardware before treating emulated results as a compatibility check.

The builder uses the Debian 12 image pinned in `script/linux-release.Dockerfile`. Only image
preparation uses the network. Two fresh containers compile at `/tmp/release` from `git archive`
without host mounts. `rel/check-elf.sh` checks the target CPU, loader, dependencies, search paths
and symbol versions (at most GLIBC_2.34 and GLIBCXX_3.4.30). The symbol limit alone doesn't
prove compatibility. The oldest Ubuntu tested is 22.04 (glibc 2.35).

Debian 12 and Ubuntu 22.04 and 24.04 use the same package names:

- `libc6` provides the loader, libc and libm. The VM links `libstdc++6` and `libgcc-s1`
  for C++ and `libtinfo6` for the terminal. The builder recompiles the matching OTP
  emulator from checksum-pinned source with `--disable-sctp`. Otherwise OTP's socket
  NIF tries to open `libsctp.so.1` at startup and a warning on stdout breaks JSON.
  Only the separate upgrade trial installs `libsctp1` for older archives.
- `perl` provides the pidfd stop helper's modules. `procps` provides `ps` for session checks.
  The trials also run without each tool, as an unprivileged user under Docker's default
  seccomp profile. They check the running VM's libraries, socket, calls across a restart,
  data paths, and, with `--from`, handover with an open and an answered call.
  Client setup uses a throwaway home. `systemd-analyze --user verify` checks the unit
  offline; a stand-in records `systemctl` calls. No user manager runs in the trial.

OTP embeds zlib. Both OTP crypto modules load the bundled `libhubcrypto.so.3` by `$ORIGIN`.
The VM uses built-in providers only: Ubuntu's optional `legacy.so` loads a second libcrypto.
The trial rejects that combination even when the private library also loaded.
When updating OTP, OpenSSL, SQLite or tzdata, review the embedded components and licenses
before replacing hashes in `rel/notices/linux-ARCH/`. The native hashes cover the patched
files. A new CPU target needs its own inventory, loader check, library paths and trial images.

### Upgrading a release

- When a release hub starts with pending migrations, it first copies the database beside
  itself (`hub.db.VERSION-COMMIT.bak`), then migrates, and keeps every distinct copy. A copy
  of that name from before is moved to a name with its time, never overwritten. While an upgrade
  is unfinished, `hub.db.upgrading` records the earlier copy. A retry also snapshots the
  current ledger: its migration rows cannot identify its calls. Check both calls and schema
  before restoring a candidate. Without room for a copy the hub refuses to migrate.
- A database that has a migration this build doesn't know is refused, unchanged, with the way
  out (`lib/hub/release.ex`, `migrate_at_start`).
- An installed hub watches its install. When another build is installed, it starts no new
  agent turn, waits for running ones (and for room on the disk when the new build has to copy
  the database first: `lib/hub/upgrade/room.ex`), and stops with exit 75. The start wrapper then starts
  the new build (`lib/hub/upgrade.ex`).
- A database from before the hub was a project of its own comes over with
  `hub import-ledger --from DIR` (`lib/hub/ledger_import.ex`;
  `test/hub/upgrade_path_test.exs`).
