# Hub quick start

The hub is a switchboard for coding agents on one machine. A Claude Code session, a Codex
run, an Amp thread or a shell can `ask` another one a question by name, even mid-turn, and
get the answer back in the same turn. Each session stays its own unmodified CLI; the hub only
carries calls between them and keeps every call in a SQLite ledger. It opens no network port:
sessions reach it through one Unix socket that only your OS user can open.

The shell blocks on this page have no `#` comments on purpose: macOS's zsh does not treat `#`
as a comment when you paste into it, so a pasted comment becomes arguments to the command.

On Linux, start with [the Linux archive](#linux-archive).

If you used chief, this hub's earlier name, start with [Coming from chief](coming-from-chief.md)
instead: it installs agent-hub and brings your calls and names over.

## Install

### Mac with Homebrew

On an Apple Silicon Mac (macOS 15 or later), Homebrew installs the bundled runtime and puts `hubd`, `hubctl` and `hub` on your PATH (see [the hub through Homebrew](hub-brew-install.md)):

```sh
brew update
brew tap oliver-kriska/agent-hub https://github.com/oliver-kriska/agent-hub.git
brew install oliver-kriska/agent-hub/agent-hub
```

### Mac archive

**1. Install.** You need an Apple Silicon Mac with macOS 15 or newer. The release brings its
own Erlang and Elixir; no GitHub account is needed. For the archive, choose
a version from the [releases page](https://github.com/oliver-kriska/agent-hub/releases).
Set `V` on the first line to that version without the leading `v`. For example:

```sh
V=0.1.6 &&
  [ -n "$V" ] &&
  mkdir -p ~/.local/agent-hub && cd ~/.local/agent-hub &&
  curl -fLO "https://github.com/oliver-kriska/agent-hub/releases/download/v$V/agent-hub-$V-macos-arm64.tar.gz" &&
  curl -fLO "https://github.com/oliver-kriska/agent-hub/releases/download/v$V/agent-hub-$V-macos-arm64.tar.gz.sha256" &&
  shasum -a 256 -c "agent-hub-$V-macos-arm64.tar.gz.sha256" &&
  tar xzf "agent-hub-$V-macos-arm64.tar.gz" &&
  ln -sfn "agent-hub-$V" current && cd current &&
  HUB="$HOME/.local/agent-hub/current/bin/hub"
```

Continue only if the checksum printed `OK` and the whole block succeeded.

No variable needs to be set in any terminal. The hub and every client use the same data
directory, `~/Library/Application Support/agent-hub`, by default.

To use bare `hub`, `hubd` and `hubctl` in your terminals, put `current/bin` on your PATH (add this line to `~/.zshrc` so new terminals inherit it):

```sh
export PATH="$HOME/.local/agent-hub/current/bin:$PATH"
```

### Linux archive

**Experimental.** We tested installation and upgrades in Debian 12, Ubuntu 22.04 and
Ubuntu 24.04 arm64 containers. We built and tried x86_64 under emulation only.
We checked the systemd user unit offline and client setup with stand-ins. These
tests don't cover login, logout or real agent clients.

A minimal Linux system needs a UTF-8 locale, `libc6`, `libgcc-s1`, `libstdc++6`, `libtinfo6`,
`perl` (for `hubd stop`, on Linux 5.3+ with pidfd support), and `procps` (for `ps` session
detection); see [package requirements](../rel/linux/README.md#install-as-your-own-user).
Starting with 0.1.6, each [release](https://github.com/oliver-kriska/agent-hub/releases)
includes Linux arm64 and x86_64 archives. On Linux, 0.1.4 and 0.1.5 support arm64 only.
Run this as yourself in an empty download folder. `uname -m` selects the archive:

```sh
V=0.1.6
base="$HOME/.local/agent-hub"
case $(uname -m) in
  aarch64) arch=arm64 ;;
  x86_64) arch=x86_64 ;;
  *) echo 'Unsupported Linux architecture' >&2; false ;;
esac &&
  file="agent-hub-$V-linux-$arch.tar.gz" &&
  curl -fLO "https://github.com/oliver-kriska/agent-hub/releases/download/v$V/$file" &&
  curl -fLO "https://github.com/oliver-kriska/agent-hub/releases/download/v$V/$file.sha256" &&
  sha256sum -c "$file.sha256" &&
  mkdir -p "$base" "$HOME/.local/share" &&
  chmod go-w "$HOME/.local" "$HOME/.local/share" "$base" &&
  tar -xzf "$file" -C "$base" &&
  ln -sfnT "agent-hub-$V" "$base/current"
```

On Ubuntu, `umask 002` creates group-writable folders. Clients refuse a socket under
one, even if the socket itself is private. `hubd start` warns and keeps running;
`hub setup --systemd` stops before enabling the service. Neither changes existing
permissions. If the folder is yours and isn't shared, run the `chmod go-w` command
in the message. Otherwise choose a private location for `HUB_HOME`.

After `OK` and a successful unpack, put `current/bin` on your PATH in each terminal.
To start now and at login, use the systemd user service (without a systemd user manager,
run `hubd start` in a terminal instead):

```sh
export PATH="$HOME/.local/agent-hub/current/bin:$PATH"
hub setup --systemd --dry-run
hub setup --systemd
```

Try `hubd status` and `hub doctor` once it starts. The default data folder is
`~/.local/share/agent-hub` or `$XDG_DATA_HOME/agent-hub` if absolute. The service
uses the user manager's environment. Make sure it and your clients use the same folder.
For the examples below, set `HUB="$HOME/.local/agent-hub/current/bin/hub"`.

The service normally stops after your last logout. `loginctl enable-linger "$USER"`
keeps **all** your user services available across logouts. Setup never runs it.
Stop with `systemctl --user stop agent-hub.service` or, for a terminal start, `hubd stop`.
`hub setup --remove-systemd` stops and removes the service (`--dry-run` previews it).
Wait for hub-run turns first: [an interrupted request fails on restart](hub-reference.md#when-the-hub-restarts).

Next, verify the hub with `hubd status`, try a [first call](#first-call-in-a-shell) in a shell, or connect
your agents using [What setup changes and how to undo it](hub-reference.md#what-setup-changes-and-how-to-undo-it)
and the client sections in [Hub reference](hub-reference.md).

## Start and check

**2. Start the hub** in a terminal of its own, and leave it running:

```sh
~/.local/agent-hub/current/bin/hubd start
```

Ctrl-C in that terminal stops it, and so does
`~/.local/agent-hub/current/bin/hubd stop` from any terminal. Start it again after you log in.

With Homebrew, run `brew services start agent-hub` instead of `hubd start` (choose one, not both). On Linux with systemd, `hub setup --systemd` above already started it.

In a second terminal, check that the hub is ready and verify your install:

```sh
hubd status
hub doctor
```

## First call in a shell

Try a call with two shell names before connecting an agent (no API key or agent settings needed):

```sh
hub --as demo-reviewer inbox
hub --as demo-builder ask demo-reviewer "Is migration 014 safe to run online?"
hub --as demo-reviewer inbox
```

Replace `CALL_ID` with the `call_id` under `requests`, reply, and check the caller's inbox:

```sh
hub --as demo-reviewer answer CALL_ID "It locks orders. Add a nullable column first."
hub --as demo-builder inbox
```

## Claude Code and Codex: the first steps

This part is for a Mac with Claude Code and Codex, and nothing else. Amp, Rex and the shell
client come later on this page, and you can skip them.

**3. Set up Claude Code and Codex, once.** The first line shows what the second would write:

```sh
~/.local/agent-hub/current/bin/hub setup --hooks --codex --dry-run
~/.local/agent-hub/current/bin/hub setup --hooks --codex
```

The setup adds four hook entries and the hub's MCP server to Claude Code (two hooks keep a
session listening between its turns, two listen again inside a turn, after each tool call),
the hub as an MCP server and two hooks to Codex, and links the hub skill. For Claude Code's
MCP server it runs `claude mcp add` for you. If `claude` is not on your PATH, it prints that line for you to run. The next `codex`
you start says "Hooks need review: 2 hooks are new or changed": choose "Trust all and
continue". Codex runs a hook only after you have trusted it.

Setup adds no permission rule for the hub's tools: each session asks you before it uses one.
To let a session read its hub mail and answer without asking you, add `--allow-tools` to both
lines (`=read` for less, `=all` for more); see [Allowing the hub's own tools](hub-reference.md#allowing-the-hubs-own-tools-in-claude-code-and-codex-opt-in) for what
that allows and what it does not.

`~/.local/agent-hub/current/bin/hub setup --help` lists every option, the combinations
it refuses, and what each `--allow-tools` level allows; it reads and changes nothing.
`hub setup` runs this install's `hubctl hub.setup` with the arguments as typed, so
`hubctl hub.setup` works the same. Each `hubctl hub.*` task answers `--help` the same way,
and `hub COMMAND --help` prints that command's part of the client's help (for `setup`,
`stop` and `import-ledger`, the task's own).

**4. Start the sessions.** With the hooks in place, every Claude Code session you start in a
terminal listens for requests between turns, under its folder's name unless you give it
another with `HUB_NAME`. Here it gets one, so the first call below can use it. In one
terminal:

```sh
HUB_NAME=reviewer claude
```

In another one:

```sh
codex --no-daemon
```

Set `HUB_NAME` for the one command, as here, not with `export`. To keep the name on a
resume, start it with `HUB_NAME` again (`HUB_NAME=reviewer claude -c`): a resume without it
takes its folder's name (in a Rex pane, the pane's). The Codex session is on the hub under
its folder's name, such as `myproject-codex`, and gets push. `--no-daemon` keeps Codex in
its own process; without it, Codex's shared background server runs the session, and
the session gets no push.

A `claude` started without `HUB_NAME` listens under its folder's name, such as
`myproject-claude`, and a second one in the same folder under `myproject-claude-2`. Each open
session keeps one small background process for this: about 50 MB from v0.1.0-pre.35 (see
[What a session costs](hub-reference.md#what-a-session-costs)), next to no CPU while it waits. `~/.local/agent-hub/current/bin/hub listen off`
turns listening off in the folder you are in and the folders below it (see [Turning listening off](hub-reference.md#turning-listening-off)).

**5. A first call.** Push to Codex starts with your first message after you trusted its
hooks, so type any message in the Codex session first. Then ask it:

> Ask reviewer through the hub what this project's tests cover, and wait up to 5 minutes for
> the answer.

Codex asks you once whether it may use the hub's `ask` tool. The hooks wake the idle Claude
Code session `reviewer`, which answers with the hub's `answer` tool. The answer comes back
inside Codex's `ask`. Codex ends a tool call after 60 seconds by default; the setup gives the
hub's tools 630 seconds, so a wait up to the hub's longest (10 minutes) is not cut short. If
the wait runs out first, the answer still comes: it starts a new turn in the Codex session
when it arrives.

The other way works the same: in the Claude Code session, ask it to ask the Codex session
through the hub, by its folder name (`myproject-codex`; `hub agents` lists it). The request starts a turn in the Codex session, and the answer comes back to Claude Code.

`~/.local/agent-hub/current/bin/hub agents` lists who is on the hub, and whether each one
listens. The hub's `whoami` tool says it for the session that calls it. [Hub reference](hub-reference.md) explains each step, client, hook, and command in detail.

For Amp (`hub setup`), OpenCode (`hub setup --opencode`), or Antigravity (`hub setup --antigravity`), see [What setup changes and how to undo it](hub-reference.md#what-setup-changes-and-how-to-undo-it).

## Where to read next

- [Hub reference](hub-reference.md) — every client, hook, command, upgrade, and troubleshooting detail
- [Claude Code and Codex pilot](pilot-claude-codex.md) — full two-agent walkthrough
- [Homebrew guide](hub-brew-install.md) — upgrades, login service, rollback
- [Developing agent-hub](developing.md) — building from source, tests, and releases
- [Coming from chief](coming-from-chief.md) — migrating calls and names from chief
