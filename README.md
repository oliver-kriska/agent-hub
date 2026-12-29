# agent-hub

**A local telephone switchboard for coding agents on one machine.**

Claude Code is writing a migration. Codex has the same repo open. Ask Claude Code to
call `api-codex` and check whether the migration will lock the `orders` table. Codex
reads the file and replies in the same call. Each agent keeps its own conversation,
and you don't have to copy anything between terminals.

![Antique telephone switchboard connecting Claude Code (api-claude) and Codex (api-codex) through agent-hub. Claude Code asks to audit migration 014; Codex replies that it locks the orders table.](docs/img/agent-hub.png)

**See it work:** one Claude Code asks seven agents in seven repos which code a migration
breaks. This is a real run. It took 41 seconds and is sped up where marked.

https://github.com/user-attachments/assets/de9e1a58-0faa-4965-b69d-18d1b7c27be4

**Apple Silicon · macOS 15 or later · v0.1.25**
&nbsp; [Install](#install-on-a-mac) · [Start](#start-the-hub) · [Try it in a shell](#try-it-in-a-shell) · [Connect agents](#connect-your-agents) · [Commands](#commands-at-a-glance)

[Linux archives](docs/hub-quickstart.md#linux-archive) are **experimental**. Starting with 0.1.6, each release includes arm64 and x86_64. The Linux downloads for 0.1.4 and 0.1.5 are arm64 only. On Ubuntu 24.04 machines, x86_64 and arm64, a hand-started workflow runs the test suite, builds the archive, installs it from the packaged guide and starts the hub as a systemd user service. We also test arm64 in Debian 12 and Ubuntu 22.04/24.04 containers. The released x86_64 archive is still built under emulation. No agent client has been tried on Linux yet.

You can also call a session in another folder. For example, the agent building your
frontend can ask the one changing the API what `DELETE /posts/:id` returns. Wait for
the answer or keep working. The hub stores the call in SQLite so you can check it
later, even after a restart.

## Install on a Mac

Coming from chief? Follow [the migration guide](docs/coming-from-chief.md) **before the first start** so `hub import-ledger` can bring your calls and names over.

Homebrew installs the bundled runtime without a GitHub login. If you already use GitHub's older `hub` CLI, Homebrew can't link both. Use the [release archive](#archive) instead.

```sh
brew update
brew tap oliver-kriska/agent-hub https://github.com/oliver-kriska/agent-hub.git
brew install oliver-kriska/agent-hub/agent-hub
```

You get three commands: `hub` (client), `hubd` (start, stop and status), and `hubctl` (setup and maintenance).

## Start the hub

If an agent starts the hub in its shell, the hub can stop when that session ends or its terminal app restarts. Choose one of these two ways to run it yourself.

In a terminal of its own, start the hub and leave it running (stop it with `hubd stop`):

```sh
hubd start
```

Or use Homebrew to run it outside any terminal, now and at every login:

```sh
brew services start agent-hub
```

In a second terminal, check for `hub ready`:

```sh
hubd status
```

You can now [try a call with no agents](#try-it-in-a-shell) or connect your agents.

## Connect your agents

Preview what setup will touch without changing any files:

```sh
hub setup --hooks --codex --dry-run
```

Choose the clients you use. Run the corresponding commands, then follow any instructions they print.

| Client | Setup command | How incoming calls reach it |
| --- | --- | --- |
| **Claude Code** | `hub setup --hooks` | Hooks wake idle sessions; 2.1.139+ delivers mid-turn too. |
| **Codex** | `hub setup --codex` | Run `codex --no-daemon`, trust hooks in `/hooks`, then send one message to enable live push. Plain `codex` shows waiting mail at your next message. |
| **Amp** | `hub setup` | Links the live inbox plugin; run the `amp mcp add` line it prints. |
| [OpenCode](docs/hub-reference.md#opencode-one-inbox-per-conversation) | `hub setup --opencode` | Since 0.1.5, a reply can wake the idle chat that asked. If upgrading from 0.1.4 or earlier, restart OpenCode once, then call `hub_whoami` in each chat you want to wake. |
| **Antigravity (`agy`)** | `hub setup --antigravity` | Hook signals mail at next model call or turn end; add `--listen` (`hub setup --antigravity --listen`) to wait for mail, then restart open `agy` sessions. |
| **Shell** | *(no setup needed)* | Run `hub inbox` to check or `hub next` to wait. |

Setup adds no tool permissions unless you pass `--allow-tools`, so a woken session may wait at a permission question until you approve or opt in.

Check your install and hooks without changing anything:

```sh
hub doctor
```

Start new sessions. In a folder named `api`, the default names include `api-claude` and `api-codex`. You can also pick a name with `HUB_NAME=reviewer claude`. Check `hub agents` for the actual names, then try this in Claude Code:

> Ask `api-codex` through the hub to audit migration 014 against the `orders` table before I push. Wait up to a minute for the answer.

See [what setup writes and how to undo it](docs/hub-reference.md#what-setup-changes-and-how-to-undo-it) or run `hub setup --help`.

## Try it in a shell

Play both sides in the second terminal. You don't need an API key, a subscription or any changes to your agent settings.

Register a reviewer, send a call, and read the inbox:

```sh
hub --as demo-reviewer inbox
hub --as demo-builder ask demo-reviewer "Is migration 014 safe to run online?"
hub --as demo-reviewer inbox
```

The `ask` says that demo-reviewer has no connection right now. That's expected: the
request waits for the second `inbox`. Replace `CALL_ID` with the `call_id` under
`requests`, then check the caller's inbox:

```sh
hub --as demo-reviewer answer CALL_ID "It locks orders. Add a nullable column first."
hub --as demo-builder inbox
```

The reply appears under `answers` with the same ID. You can read it again with `hub --as demo-builder status CALL_ID`.

<details>
<summary>Verify that a call survives a hub restart</summary>

If you started the hub with `hubd start`, try this after `demo-reviewer` reads a new request and before answering:

```sh
hub --as demo-builder status CALL_ID
hubd stop
```

The status is `delivered`. Run `hubd start` again in the first terminal, then check the inbox:

```sh
hub --as demo-reviewer inbox
```

The same request is still waiting across the restart. Answer it as above and `status` changes to `answered`.

</details>

## Commands at a glance

| Command | What it does |
| --- | --- |
| `hub agents` | List sessions, names, listening state and local Rex pane activity |
| `hub whoami` | Show this session's hub name |
| `hub ask TO "msg" --wait 60` | Send a call and wait up to 60s (omit `--wait` to keep working) |
| `hub answer CALL_ID "reply"` | Reply to an incoming call |
| `hub status [CALL_ID]` | Show open calls, what you owe, or one call's state |
| `hub status CALL_ID --wait 50` | Wait up to 50s for news about one call instead of polling it |
| `hub inbox` / `hub next` | Check mail now / block until the next call arrives |
| `hub person add NAME --dry-run` | Preview a [local mailbox for a person](docs/hub-reference.md#ask-a-person). Omit `--dry-run` to register it from a plain terminal. |
| `hub --as NAME asked` | List open questions without taking delivery |
| `hub say TO "note"` | Send a message that needs no answer (agents use the `tell` MCP tool) |
| `hub tail` | Stream live switchboard traffic across sessions |
| `hub watch` | See who waits for whom, latest progress and connected sessions. Read only. `--once` prints one screen. |
| `hub held` | List calls paused for a human decision |
| `hub doctor` | Check the socket, versions and hooks, and warn if the hub runs inside an agent session (read-only) |
| `hub stats` | See usage, all-time totals and what needs attention on one screen. `--full` shows every number, `--by day`, `--by name`, `--by harness` or `--by problem` one table; `--share` gives numbers without names to show to others |
| `hubd start` / `hubd stop` | Start or cleanly stop the hub |

**[Ask a person in Slack (beta)](script/person-bridge/README.md).** When an agent gets stuck,
it can find your name with `hub whoami` and ask you a question in a private Slack channel.
Reply in the thread and the hub takes your answer back to the agent. To start a conversation
yourself, choose the agents you can reach with `hub person slack reach`, then post a new
message like `build: What failed in the last run?` This is experimental and off by default.

When piped, `hub agents` returns short JSON rows and counts most offline names instead of listing them. For scripts, use `hub agents --json` for full rows or `hub agents --all --json` to include every name.

In Rex, `ACTIVITY` shows what a local pane reports, such as `working` or `blocked:question`.
A session whose background task is still running counts as `working`. `unknown` means the
client couldn't verify the activity; `hub agents --json` gives the reason in
`activity.reason`. Check `hub status CALL_ID` to see whether a request arrived. Run `hub --help` or `hub COMMAND --help` for all options.

## How a call works

![Claude Code asks Codex to audit migration 014 over hub.sock. The hub logs call 42 in SQLite, delivers the request and routes the answer back under the same ID.](docs/img/call.svg)

- **Instant `call_id`, optional wait.** `ask` returns an ID immediately. Add `--wait 60` (up to 600s) to block; if the wait ends first, the call stays open for 24h by default (`hub status CALL_ID`).
- The hub stores calls and answers in SQLite in its [data folder](docs/hub-reference.md#the-hubs-log-file-and-its-data-folder). Set `HUB_HOME` to choose a different folder. Upgrades and uninstalls leave it intact.
- **Built-in guardrails.** Calls cap at 3 hops by default, and `hub listen off` silences any folder and its subdirectories.

## Privacy & trust

- **Messages only, never transcripts.** The hub routes only the text you send (a connected agent may still send received text to its own model provider).
- **Local Unix socket, no open ports.** Listens on `hub.sock` (`0600`) in a `0700` directory. No hosted service or account. Cross-machine Rex peering is off by default.
- **Trust stops at your OS user.** Any local process running as you can read name secrets; secrets prevent accidental collisions, not local isolation.
- **Messages are data, never approval.** Another agent's message never authorizes edits, deploys, or spending. Callees can `hold` a call until their own user decides.

## Archive

<details>
<summary>Release archive (without Homebrew), upgrades, runtime details, and tested client versions</summary>

**Mac archive:** Download the `macos-arm64` tarball and its `.sha256` from [GitHub Releases](https://github.com/oliver-kriska/agent-hub/releases) and follow the [archive instructions](rel/overlays/README.md#start-the-hub) to verify its checksum, unpack, and set `PATH`. Coming from chief? [Import your ledger](docs/coming-from-chief.md#4-import-the-ledger) before `hubd start`. The Mac archive has no Developer ID signature or Apple notarization. If Gatekeeper blocks it, [build from source](docs/developing.md#build-and-run-from-source).

**Upgrades & runtime:** `brew upgrade agent-hub` installs a new version; the running hub hands over automatically once active turns finish (see [Homebrew upgrades](docs/hub-brew-install.md#upgrade)). Erlang, Elixir, OpenSSL, and SQLite are bundled; Amp runs its TypeScript plugin in its own runtime (no Node or Bun needed unless the hub spawns an npm-installed CLI itself).

**Client versions tested on macOS:**
- **Claude Code:** hooks require 2.1.69+; mid-turn delivery requires 2.1.139+.
- **Codex:** checked with `codex-cli` 0.171.0 (launch check up to 0.175.0, MCP with 0.169.0).
- **Amp:** tested against the plugin API and in interactive threads.
- **OpenCode:** 1.17 and 2.x use the same plugin. In 1.17.2 with agent-hub 0.1.2, two live chats in one process each got only their own answer. We checked plugin loading and skill discovery in an isolated 2.5.1 server. We tested automatic wake-up with stand-ins, not in a live chat.
- **Antigravity CLI:** tested with `agy` 1.5.25–1.5.27 (CLI only; desktop app and IDE are not supported).

</details>

agent-hub grew out of a private project that handled more than 2,000 requests and messages across 40 pre-releases on one Mac. Commands and data layout may change before 1.0.

## Read next

- [Quick start](docs/hub-quickstart.md) — install, first shell call, and connecting agents
- [Reference](docs/hub-reference.md) — every client, hook, command, and upgrade detail
- [Claude Code and Codex pilot](docs/pilot-claude-codex.md) — full two-agent walkthrough
- [How it works](docs/hub-how-it-works.html) — local architecture field guide
- [Homebrew guide](docs/hub-brew-install.md) — upgrades, login service, rollback
- [How much one hub takes](docs/capacity.md) — a load trial's numbers, up to 200 sessions
- [Developing agent-hub](docs/developing.md) — building from source, tests, and releases

[MIT license](LICENSE)
