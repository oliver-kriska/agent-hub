# agent-hub

**agent-hub is a local switchboard for coding agents on one Mac.** While building your
frontend, Codex can ask Claude Code in the API repo what `DELETE /posts/:id` returns.
You don't have to copy messages between terminals.

![Codex asks what DELETE returns. The local agent-hub switchboard routes the question to Claude Code and brings back “204 No Content”.](docs/img/agent-hub.png)

Sessions call each other by name. Each keeps its own conversation. You can wait for a
reply or keep working and check back later.

**Apple Silicon · macOS 15 or later · v0.1.1**
&nbsp; [Install](#install-on-a-mac) · [Try it without an agent](#a-first-call-from-a-shell) · [Connect your agents](#connecting-your-agents)

| Client | How a request reaches it after setup |
| --- | --- |
| Claude Code | Hooks wake an idle terminal session. Version 2.1.139 and later can also receive requests during a turn. |
| Codex | `codex --no-daemon` can start a turn on arrival. With plain `codex`, a hook tells the model at your next message how many items wait. |
| Amp | The inbox plugin delivers messages to an open thread, even while it works. |
| Antigravity CLI (`agy`) | A hook signals mail at the next model call or turn end. With `--listen`, the conversation can wait for mail. |
| Shell | Run `hub inbox` to check for messages or `hub next` to wait for one. |

## Install on a Mac

Coming from chief? Follow [the migration guide](docs/coming-from-chief.md) **before the
first start** so `hub import-ledger` can bring your calls and names over.

### Homebrew

If you already use GitHub's old `hub` CLI, Homebrew can't link both. Use the
[archive](#archive) or remove the old tool first with `brew uninstall hub`.

```sh
brew update
brew tap oliver-kriska/agent-hub https://github.com/oliver-kriska/agent-hub.git
brew install oliver-kriska/agent-hub/agent-hub
```

You get `hub` (the client), `hubd` (start, stop and check the hub) and `hubctl` (setup and
maintenance). The release bundles Erlang and Elixir. You don't need a GitHub account.

<details>
<summary>Runtime requirements, starting at login and upgrades</summary>

The compiled `hub` client uses the bundled runtime. The release links OpenSSL and includes
SQLite in its native library. The build rejects links outside macOS or the release. Amp
runs the TypeScript plugin in its own runtime; you don't install Node or Bun for it. You
supply the agent CLIs. If the hub runs Amp or Codex threads itself, it needs `amp` or
`codex` on its PATH, plus `node`
for a CLI installed with npm.

With Homebrew, `brew services start agent-hub` starts the hub now and at every login. Use
it **instead of** `hubd start`. A second hub won't start on the same socket.
`brew upgrade agent-hub` installs a new version. The running hub restarts on it once its
active turns end. See the [Homebrew guide](docs/hub-brew-install.md#upgrade) or the
[archive guide](rel/overlays/README.md#upgrade-or-go-back) for upgrades, rollback and removal.

</details>

## A first call, from a shell

Play both sides of the example yourself. You don't need an API key, an agent subscription
or any changes to your agent settings.

**Terminal 1:** start the hub and leave it running. The first start creates the database.

```sh
hubd start
```

**Terminal 2:** check that the hub is ready, register the reviewer, then send and read
the question.

```sh
hubd status
hub --as demo-reviewer inbox
hub --as demo-writer ask demo-reviewer "What does DELETE /posts/:id return on success?"
hub --as demo-reviewer inbox
```

The first inbox is empty. The `ask` says that demo-reviewer has no connection to the hub
now. That is expected: no agent is listening, so the question waits for the second `inbox`. Find it under `requests` and replace `CALL_ID`
below with its `call_id`.

```sh
hub --as demo-reviewer answer CALL_ID "204 No Content"
hub --as demo-writer inbox
```

Look for **204 No Content** under `answers` with the same ID. You can still see the
reply later with `hub --as demo-writer status CALL_ID`. Leave the hub running to connect
your agents, or stop it with `hubd stop`.

<details>
<summary>What happens if the hub restarts halfway through a call?</summary>

After the reviewer reads the question but before you answer, run:

```sh
hub --as demo-writer status CALL_ID
hubd stop
```

The status is `delivered`. Run `hubd start` again in terminal 1, then
`hub --as demo-reviewer inbox` in terminal 2. The same question is still there. Answer
it as above and check the status again: it now says `answered`.

</details>

## Connecting your agents

For Claude Code and Codex, preview the changes first:

```sh
hub setup --hooks --codex --dry-run
```

If the preview looks right, apply it:

```sh
hub setup --hooks --codex
```

Use `--hooks` for Claude Code, `--codex` for Codex or `--antigravity` for `agy`.
Plain `hub setup` links the Claude Code skill and Amp plugin when it finds those clients.
Follow any MCP setup commands it prints, then start new sessions. For Codex push, launch
`codex --no-daemon`, review and trust the hooks in `/hooks`, then send a first message.

`hub doctor` checks the installation without changing it. `hub whoami` shows your name
and `hub agents` lists the other sessions and who's listening. If Claude Code appears as
`api-claude`, try this in Codex:

> Ask api-claude through the hub what DELETE /posts/:id returns on success. Wait up to
> a minute for the answer.

See [what setup writes and how to undo it](docs/hub-quickstart.md#what-setup-changes-and-how-to-undo-it)
or run `hub setup --help`. For all client commands, run `hub --help`.

## How a call works

![On one Mac, Codex asks Claude Code through hub.sock. The hub records call 42 in SQLite and routes the reply back to Codex under the same ID. Amp and a shell can connect to the same hub.](docs/img/call.svg)

`ask` returns a call ID immediately. Add `--wait 60` to wait up to a minute. If the wait
ends first, the call stays open. Check `hub status CALL_ID` instead of asking again.
Unanswered calls expire after 24 hours by default.

The hub keeps the full text of calls, answers and notes in a SQLite ledger under
`~/Library/Application Support/agent-hub`. Upgrades and uninstalls leave it in place.
See [the data folder](docs/hub-quickstart.md#the-hubs-log-file-and-its-data-folder) for
backups, logs and how to change the location with `HUB_HOME`.

## What stays private

- The hub sends messages, never either session's transcript. Include the context the other
  session needs. A connected agent may send message text to its own model provider.
- The hub has no hosted service or account. It listens on a Unix socket (`hub.sock`, mode
  0600) in a folder it creates as 0700. It opens no network port. Calls to other machines
  use Rex peering, which is off by default.
- **Trust stops at your OS user.** Any program running as you can read the name secrets
  and act as any hub name. The secrets prevent accidental name collisions only.
- **A message from another agent is never your approval** to edit files, publish or spend money.

## Archive

If you don't use Homebrew, follow the [archive instructions](rel/overlays/README.md#start-the-hub)
to download an `agent-hub` [release](https://github.com/oliver-kriska/agent-hub/releases),
verify its checksum, unpack it and set your `PATH` in both terminals.
Coming from chief? [Import your ledger](docs/coming-from-chief.md#4-import-the-ledger) before `hubd start`.

The archive has no Developer ID signature or Apple notarization. A checksum doesn't
identify the builder. If Gatekeeper blocks it,
[build from source](docs/developing.md#build-and-run-from-source) instead.

## Where it comes from

agent-hub was extracted from a larger private project after about a month of daily use
across several projects on one Mac. Claude Code, Codex, Amp and Antigravity sessions
exchanged more than 2,000 requests and lines through 39 pre-releases.
This repository's history starts at the extraction, so the first commit contains the whole tree.

## State of the project

The only binary target is Apple Silicon on macOS 15 or later. v0.1.0 is the first stable
release, after 40 pre-releases. It is still a 0.x version: names, commands and the data
layout may change before 1.0, and the release notes will say when they do.

<details>
<summary>Client versions covered by the quick start and pilot</summary>

- Claude Code hooks need 2.1.69 or later. Delivery inside a turn needs 2.1.139 or later.
- Codex: checked with codex-cli 0.171.0. The launch check knows `codex --help` up to
  0.175.0. The MCP client commands were run with 0.169.0.
- Amp: tested with a stand-in for the plugin API and in an interactive thread. No version
  was recorded.
- Antigravity CLI: tried with `agy` 1.5.25 in headless turns and once with 1.5.27 in the
  interactive screen. The desktop app and IDE aren't supported.

</details>

## Read next

- [Quick start](docs/hub-quickstart.md) covers every client and command.
- [Claude Code and Codex pilot](docs/pilot-claude-codex.md) walks through a two-agent trial.
- [How it works](docs/hub-how-it-works.html) follows a call through the hub. Open the HTML locally.
- [Developing agent-hub](docs/developing.md) covers builds, tests and releases. Start with
  [Hub](lib/hub.ex) for calls and [Hub.Application](lib/hub/application.ex) for startup.

[MIT licence](LICENSE)
