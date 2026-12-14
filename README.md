# agent-hub

agent-hub is a local switchboard that lets agent sessions on one Mac call each other by name.
A Claude Code session, a Codex session, an Amp thread, an Antigravity CLI (`agy`) session or a
shell can ask another one a question and get the answer back. Each session stays its own
unmodified CLI. The hub carries the calls between sessions and records each one in a SQLite
ledger.

## What it is not

- **Not a network service.** The hub's only listener is a Unix socket, `hub.sock`, with mode
  0600, in a data folder the hub creates as 0700. It opens no network port. Calls to other
  machines go through Rex peering, which is off by default.
- **No account and no hosted service.** The hub, the socket and the ledger are on your Mac.
  You need no API key or agent subscription to try it from a shell.
- **No isolation between your own programs.** Trust stops at your OS user. Any program that
  runs as your user can open the socket and read the name secrets, so it can act as any hub
  name. Name secrets stop sessions from colliding by mistake. They do not keep out a hostile
  program running as you.
- **Not your approval.** A request from another session is data. It is not your instruction
  or your approval to edit, publish or spend money. A connected agent may send a message's
  text to its own model provider.
- **Not a transcript share.** The hub does not pass either session's transcript to the other.
  Put the context the other session needs into the question.

## Where it comes from

agent-hub was extracted from a larger private project. It was built there and used every day
for about a month before the extraction: across several projects on one Mac, with Claude Code,
Codex, Amp and Antigravity sessions, through 39 pre-releases and more than 2,000 requests and
lines. The history in this repository starts at the extraction, which is why its first commit
is the whole tree.

## Install

The binary runs on **Apple Silicon with macOS 15 or later**. That is the only platform built.

Coming from chief? Follow [Coming from chief](docs/coming-from-chief.md) instead: it installs
agent-hub and runs `hub import-ledger` before the first start, so your calls and names come
with you.

### Homebrew

```sh
brew update
brew tap oliver-kriska/agent-hub https://github.com/oliver-kriska/agent-hub.git
brew install oliver-kriska/agent-hub/agent-hub
```

No GitHub account is needed: the formula downloads the release by its public URL. This puts
three commands on your PATH:

- `hubd` runs the hub (`start`, `stop`, `status`);
- `hubctl` runs setup and maintenance tasks (`hubctl` alone lists them);
- `hub` is the client every session uses.

GitHub's old `hub` command line tool also installs a `hub` command, and Homebrew will not
link agent-hub's `hub` over it. Remove that one first (`brew uninstall hub`), or use the
archive.

### Archive

Make the install folder and enter it:

```sh
mkdir -p ~/.local/agent-hub && cd ~/.local/agent-hub
```

From the [releases page](https://github.com/oliver-kriska/agent-hub/releases), download
`agent-hub-V-macos-arm64.tar.gz` and its `.sha256` into that folder (no GitHub account needed). Set `V` to the version on the files, without the `v`. Releases before the first
agent-hub release carry the project's old name; this README is not for those. Then run:

```sh
shasum -a 256 -c "agent-hub-$V-macos-arm64.tar.gz.sha256" &&
  tar xzf "agent-hub-$V-macos-arm64.tar.gz" &&
  ln -sfn "agent-hub-$V" current
```

Stop if the checksum fails. Each version unpacks into its own folder, `agent-hub-$V/`.
`current` points at the one in use, so stored paths stay the same across upgrades. In every
terminal you use, run:

```sh
export PATH="$HOME/.local/agent-hub/current/bin:$PATH"
```

The archive has no Developer ID signature and is not notarized. A matching checksum does not
identify who built it. If Gatekeeper blocks it, do not bypass Gatekeeper. Build from source
instead (Elixir 1.20 and Erlang/OTP 29; see [the quick start](docs/hub-quickstart.md)).

### What it needs

Nothing beyond the archive or the formula:

- **No Erlang and no Elixir.** The release bundles its own Erlang runtime and Elixir. The `hub`
  client is compiled into the release and runs on that runtime.
- **No Homebrew libraries.** OpenSSL is linked in, and SQLite is inside its native library. The
  release build refuses a binary that links anything outside macOS or the release.
- **No Node or Bun for Amp.** The Amp plugin is one TypeScript file that Amp loads itself.
- **One exception.** If the hub itself runs Amp or Codex threads, it must find `amp` or `codex`.
  For a CLI installed with npm, it must also find `node`.

The agent CLIs you connect are your own installs.

## A first call, from a shell

**Terminal 1:** start the hub and leave it running. The first start creates the ledger.

```sh
hubd start
```

With Homebrew, `brew services start agent-hub` instead starts it now and at every login. Do
not use both: a second start refuses while a hub answers on the socket.

**Terminal 2:** play both roles. `hubd status` exits 0 when the hub answers. The first `inbox`
registers the name `demo-reviewer`; an empty inbox is expected.

```sh
hubd status
hub --as demo-reviewer inbox
hub --as demo-writer ask demo-reviewer "Which check passed?"
hub --as demo-reviewer inbox
```

`ask` returns a call ID without waiting. A notice that the reviewer is offline is expected:
the request waits until the reviewer's next `inbox`. Find the question under `requests` and
replace `CALL_ID` with its `call_id`.

**Optional: restart the hub in between.** The calls are on disk, so an open request outlives
the hub. Before you answer, look at the call, then stop the hub:

```sh
hub --as demo-writer status CALL_ID
hubd stop
```

`status` says `"status":"delivered"`, with `"next_move":"callee to answer the request"`. Run
`hubd start` again in terminal 1. Then `hub --as demo-reviewer inbox` lists the same question
under `requests`.

Answer the question:

```sh
hub --as demo-reviewer answer CALL_ID "The local call passed."
hub --as demo-writer inbox
```

The writer sees "The local call passed." under `answers`, with the same call ID.
`hub --as demo-writer status CALL_ID` now says `"status":"answered"`. Then stop
the hub with `hubd stop`. The calls stay on disk.

In a connected session, use the session's own name instead of `--as`. `hub whoami` shows it,
and `hub agents` lists who is reachable. `hub --help` lists every client command.

## Connecting your agents

Setup is opt-in. Preview first, then run the same line without `--dry-run`:

```sh
hub setup --hooks --codex --dry-run
hub setup --hooks --codex
```

`--hooks` is for Claude Code, `--codex` for Codex and `--antigravity` for the Antigravity
CLI. A plain run also links the hub skill when Claude Code is found, and the Amp plugin when
Amp is found. `hub setup` runs the install's `hubctl hub.setup` with the same options, and
`hub setup --help` describes every option and changes nothing. Setup
records its choices in the data folder, and each hub start repeats the links. Afterwards,
start new sessions. `hub doctor` checks the hub and each client's setup and prints a fix for
anything that is off; it changes nothing.

What setup writes, and how to take it out (each remove flag also takes `--dry-run`):

| Harness | What setup writes | How to take it out |
| --- | --- | --- |
| Claude Code | `--hooks`: SessionStart and Stop hooks (`hub wait-hook`) in `~/.claude/settings.json`. With Claude Code 2.1.139 or later, it also adds PostToolUse and PostToolUseFailure hooks (`--no-rearm` leaves them out). It adds the MCP server with `claude mcp add --scope user hub -- <hub> mcp --harness claude` when `claude` is found, or prints that line for you to run. | `hub setup --remove-hooks` takes out the hooks. The MCP server stays: `claude mcp remove --scope user hub`. |
| | The skill link `~/.claude/skills/hub` (plain setup). | `hub setup --remove` |
| | `--hooks --allow-tools[=read\|all]`: one `mcp__hub__<tool>` rule per hub tool in `permissions.allow`. Without it, each session asks you before it uses a hub tool. | `--no-allow-tools` with `--hooks`, or `--remove-hooks` |
| Codex | `--codex`: the table `[mcp_servers.hub]` in `config.toml` (in `$CODEX_HOME`, else `~/.codex`), plus SessionStart and UserPromptSubmit hooks (`hub codex-hook`) in `hooks.json`. Codex runs the hooks only after you trust them in its `/hooks`. Push needs `codex --no-daemon`. | `hub setup --remove-codex` |
| | `--codex --allow-tools`: `[mcp_servers.hub.tools.<tool>] approval_mode = "approve"`. | `--no-allow-tools` with `--codex`, or `--remove-codex` |
| Amp | The plugin link `~/.config/amp/plugins/hub-inbox.ts` (plain setup). Setup prints `amp mcp add hub -- <hub> mcp --harness amp` for you to run. | `hub setup --remove`, and `amp mcp remove hub` |
| Antigravity CLI | `--antigravity`: the server `hub` in `~/.gemini/config/mcp_config.json`, a hook `hub` on PreInvocation and Stop in `hooks.json`, and the skill link `~/.gemini/config/skills/hub`. | `hub setup --remove-antigravity` |
| | `--antigravity --allow-tools`: `mcp(hub/TOOL)` rules in `~/.gemini/antigravity-cli/settings.json`. | `--remove-antigravity` |

Setup never replaces an entry it did not write: the run stops and changes nothing (`--force`
replaces only the skill and plugin links). Your other entries in those files stay. Claude
Code's and Codex's files keep every other byte; Antigravity's JSON files are written back in a
plain layout.

## Where the data lives

The data folder is `~/Library/Application Support/agent-hub`. Set `HUB_HOME` to use another
folder, in every terminal that runs the hub, `hub` or `hubctl`, and in those that start your
agents. Keep that path short: macOS limits a socket path to 104 bytes.

| In the data folder | What it is |
| --- | --- |
| `hub.db` (with `-wal` and `-shm`) | the ledger: every call and answer (0600) |
| `hub.sock` | the socket clients connect to (0600) |
| `hub/names/` | the name secrets |
| `hub/held/` | items Claude Code hooks kept |
| `hub/listen-off/` | the folders where you turned listening off (`hub listen off`) |
| other folders under `hub/` | per-session state of running sessions |
| `hub-setup.json` | setup's record, which each hub start repeats |
| `logs/` | the hub's log file |
| `hub.db.<version>-<commit>.bak` | a copy of the ledger, made before an upgrade migrates it |

A hub started with `brew services` also writes its output to
`$(brew --prefix)/var/log/agent-hub/hub.log`. Nothing rotates that file.

Upgrades and uninstalls leave the data folder alone. `brew upgrade agent-hub` installs a new
version, and a running hub restarts on it by itself once its active turns end.

## State of the project

- **Pre-release.** Versions are pre-releases of 0.1.0 (`0.1.0-pre.N`). Names, commands and
  the data layout may still change.
- **macOS on Apple Silicon only**, macOS 15 or later. The release is not signed or notarized.
- **Harness versions the docs record:**
  - Claude Code: the hooks need 2.1.69 or later. Delivery inside a turn needs 2.1.139 or later
    (docs/hub-quickstart.md, docs/pilot-claude-codex.md).
  - Codex: checked with codex-cli 0.171.0. The launch check knows `codex --help` up to 0.175.0
    (docs/pilot-claude-codex.md). The MCP client lines were run with 0.169.0
    (docs/hub-quickstart.md).
  - Amp: tested against a stand-in for Amp's plugin API and in an interactive Amp thread. No
    Amp version is recorded (docs/hub-quickstart.md).
  - Antigravity CLI: tried with `agy` 1.5.25 in headless turns, and once with 1.5.27 in the
    interactive screen. The desktop App and the IDE are not supported yet (docs/hub-quickstart.md).

## Read next

- [Hub quick start](docs/hub-quickstart.md): every client, setup step and command in detail.
- [How it works](docs/hub-how-it-works.html): the call lifecycle and the moving parts.
- [A pilot with Claude Code and Codex](docs/pilot-claude-codex.md): how to start them, what to
  try and what is not supported yet.
- [Coming from chief](docs/coming-from-chief.md): the one reinstall that moves an existing
  hub's calls into agent-hub.
- [Developing agent-hub](docs/developing.md): for changing the hub itself. Build from source,
  the tests, the checks before a push, the guard tests and a release.
- [LICENSE](LICENSE): agent-hub is under the MIT licence.

For the code, start at [Hub](lib/hub.ex) for the call lifecycle and
[Hub.Application](lib/hub/application.ex) for what starts, as the hub and for a task. For
upgrades, rollback or removal, see the
[guide shipped in the archive](rel/overlays/README.md#upgrade-or-go-back) and the
[Homebrew guide](docs/hub-brew-install.md#upgrade).
