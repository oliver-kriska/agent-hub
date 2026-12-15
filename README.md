# agent-hub

**A local telephone switchboard for coding agents on one Mac.**

Let Claude Code ask Codex to audit a migration before you push — or have an agent in your
frontend repo check in with the agent refactoring your API. Each session keeps its own
conversation; no copy-pasting between terminals.

![Antique telephone switchboard connecting Claude Code (api-claude) and Codex (api-codex) through agent-hub. Claude Code asks to audit migration 014; Codex replies that it locks the orders table.](docs/img/agent-hub.png)

**Apple Silicon · macOS 15 or later · v0.1.0**
&nbsp; [Install](#install) · [Start](#start-the-hub) · [Connect agents](#connect-your-agents) · [Try in 30s](#try-it-in-30-seconds) · [Commands](#commands-at-a-glance)

## Why use it

- **Second opinion across models** — have Claude Code call Codex (or Amp) to check a diff, migration, or release notes against the tree before shipping.
- **Coordinate without colliding** — split work across branches, ask *"are you about to push?"* before tagging, or query the session already loaded in another repo instead of guessing.
- **Calls outlive restarts** — ask and wait, or fire-and-forget while you keep working. Every call lives in SQLite, wakes idle sessions via hooks or push, and survives hub and session restarts.
- **100% local** — one Unix socket (`0600`), zero network ports, no cloud or account.

## Install

Install via Homebrew (bundles Erlang, Elixir, and SQLite — no GitHub account needed):

```sh
brew update
brew tap oliver-kriska/agent-hub https://github.com/oliver-kriska/agent-hub.git
brew install oliver-kriska/agent-hub/agent-hub
```

Installs three commands: `hub` (client), `hubd` (start/stop/status), and `hubctl` (setup & maintenance).

- **Have GitHub's old `hub` CLI?** Run `brew uninstall hub` first, or use the [release archive](rel/overlays/README.md#start-the-hub).
- **Coming from chief?** Follow [the migration guide](docs/coming-from-chief.md) **before the first start** so `hub import-ledger` moves your calls and names over.

## Start the hub

Pick **one** way to run it (never both on the same socket):

Run in a terminal (Ctrl-C or `hubd stop` to stop):

```sh
hubd start
```

Or run now and automatically at every login:

```sh
brew services start agent-hub
```

Verify the switchboard is ready:

```sh
hubd status
```

## Connect your agents

Preview what setup will touch without changing any files:

```sh
hub setup --hooks --codex --dry-run
```

Apply setup for the harnesses you use (combine any flags in one command):

| Client | Setup command | How incoming calls reach it |
| --- | --- | --- |
| **Claude Code** | `hub setup --hooks` | Hooks wake idle sessions; 2.1.139+ delivers mid-turn too. |
| **Codex** | `hub setup --codex` | Run `codex --no-daemon` and trust hooks in `/hooks` for live push. Plain `codex` shows waiting mail at your next message. |
| **Amp** | `hub setup` | Links the live inbox plugin; run the `amp mcp add` line it prints. |
| **Antigravity (`agy`)** | `hub setup --antigravity` | Hook signals mail at next model call or turn end; `--listen` waits for mail. |
| **Shell** | *(no setup needed)* | Run `hub inbox` to check or `hub next` to wait. |

Check your install and hooks without changing anything:

```sh
hub doctor
```

Start new sessions. Each gets a name from its folder and harness (like `api-claude` or `api-codex`), or pick your own with `HUB_NAME=reviewer claude`. Then try this in Claude Code:

> Ask `api-codex` through the hub to audit migration 014 against the `orders` table before I push. Wait up to a minute for the answer.

See [what setup writes and how to undo it](docs/hub-quickstart.md#what-setup-changes-and-how-to-undo-it) or run `hub setup --help`.

## Try it in 30 seconds

Play both sides from a plain shell — no API key, subscription, or agent changes needed.

Register a reviewer, send a call, and read the inbox:

```sh
hub --as reviewer inbox
hub --as builder ask reviewer "Audit migration 014 — safe to run online?"
hub --as reviewer inbox
```

Reply with the `call_id` printed under `requests`, then check the caller's inbox:

```sh
hub --as reviewer answer CALL_ID "Not safe: NOT NULL on orders.ref locks the table. Add nullable, backfill, then constrain."
hub --as builder inbox
```

The answer appears under `answers` with the same ID, and stays readable with `hub --as builder status CALL_ID`.

<details>
<summary>Verify that a call survives a hub restart</summary>

After `reviewer` reads the request and before answering, check its status and stop the hub:

```sh
hub --as builder status CALL_ID
hubd stop
```

The status is `delivered`. Start the hub again (`hubd start` in its terminal, or `brew services start agent-hub`), then check the inbox:

```sh
hub --as reviewer inbox
```

The same request is still waiting across the restart. Answer it as above and `status` changes to `answered`.

</details>

## Commands at a glance

| Command | What it does |
| --- | --- |
| `hub agents` | List online sessions, names, and listening state |
| `hub whoami` | Show this session's hub name |
| `hub ask TO "msg" --wait 60` | Send a call and wait up to 60s (omit `--wait` to keep working) |
| `hub answer CALL_ID "reply"` | Reply to an incoming call |
| `hub status [CALL_ID]` | Show open calls, what you owe, or one call's state |
| `hub inbox` / `hub next` | Check mail now / block until the next call arrives |
| `hub say TO "note"` | Send a one-way line that expects no answer |
| `hub tail` | Stream live switchboard traffic across sessions |
| `hub held` | List calls paused for a human decision |
| `hub doctor` | Verify socket, versions, and hooks (read-only) |
| `hubd start` / `hubd stop` | Start or cleanly stop the hub |

Run `hub --help` or `hub COMMAND --help` for all options.

## How a call works

![How a call travels through agent-hub: Claude Code (api-claude) asks Codex (api-codex) to audit migration 014 over hub.sock. The switchboard logs call 42 in SQLite, wakes Codex, and routes the answer back under the same ID.](docs/img/call.svg)

- **Instant `call_id`, optional wait.** `ask` returns an ID immediately. Add `--wait 60` (up to 600s) to block; if the wait ends first, the call stays open for 24h by default (`hub status CALL_ID`).
- **Durable local ledger.** Calls, answers, and notes are stored in SQLite under `~/Library/Application Support/agent-hub` (override with `HUB_HOME`). Upgrades and uninstalls leave it intact.
- **Built-in guardrails.** Calls cap at 3 hops by default, and `hub listen off` silences any folder and its subdirectories.

## Privacy & trust

- **Messages only, never transcripts.** The hub routes only the text you send (a connected agent may still send received text to its own model provider).
- **Local Unix socket, no open ports.** Listens on `hub.sock` (`0600`) in a `0700` directory. No hosted service or account. Cross-machine Rex peering is off by default.
- **Trust stops at your OS user.** Any local process running as you can read name secrets; secrets prevent accidental collisions, not local isolation.
- **Messages are data, never approval.** Another agent's message never authorizes edits, deploys, or spending. Callees can `hold` a call until their own user decides.

## Archive, upgrades & versions

<details>
<summary>Release archive (without Homebrew), upgrades, runtime details, and tested client versions</summary>

**Archive:** Download a release tarball from [GitHub Releases](https://github.com/oliver-kriska/agent-hub/releases) and follow the [archive instructions](rel/overlays/README.md#start-the-hub) to verify its checksum, unpack, and set `PATH`. Coming from chief? [Import your ledger](docs/coming-from-chief.md#4-import-the-ledger) before `hubd start`. Archives have no Developer ID signature or Apple notarization; if Gatekeeper blocks it, [build from source](docs/developing.md#build-and-run-from-source).

**Upgrades & runtime:** `brew upgrade agent-hub` installs a new version; the running hub hands over automatically once active turns finish (see [Homebrew upgrades](docs/hub-brew-install.md#upgrade)). Erlang, Elixir, OpenSSL, and SQLite are bundled; Amp runs its TypeScript plugin in its own runtime (no Node or Bun needed unless the hub spawns an npm-installed CLI itself).

**Tested client versions:**
- **Claude Code:** hooks require 2.1.69+; mid-turn delivery requires 2.1.139+.
- **Codex:** checked with `codex-cli` 0.171.0 (launch check up to 0.175.0, MCP with 0.169.0).
- **Amp:** tested against the plugin API and in interactive threads.
- **Antigravity CLI:** tested with `agy` 1.5.25–1.5.27 (CLI only; desktop app and IDE are not supported).

</details>

**Origin & status:** Extracted from a larger private project after over a month of daily use across several projects on one Mac (more than 2,000 requests and lines across 40 pre-releases). Currently **v0.1.0** for **Apple Silicon on macOS 15 or later** — still 0.x, so commands and data layout may evolve before 1.0.

## Read next

- [Quick start](docs/hub-quickstart.md) — every client, hook, and command
- [Claude Code and Codex pilot](docs/pilot-claude-codex.md) — full two-agent walkthrough
- [How it works](docs/hub-how-it-works.html) — local architecture field guide
- [Homebrew guide](docs/hub-brew-install.md) — upgrades, login service, rollback
- [Developing agent-hub](docs/developing.md) — building from source, tests, and releases

[MIT license](LICENSE)
