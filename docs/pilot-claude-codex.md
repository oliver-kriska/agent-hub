# A first pilot: Claude Code and Codex on one Mac, hub only

This page is for a person who wants to try the hub with one Claude Code session and one Codex
session in terminal panes, and for the coding agent that helps them set it up. It says what
the hub changes on the machine, which steps only the person can do, what to try, what to
expect, and what is not supported yet. The full reference is
[hub-quickstart.md](hub-quickstart.md); this page only orders what a first trial needs.

`hub --version` prints the installed and the running build.

## What the pilot is

- One hub on one Mac, started with `hubd start`: no agents the hub starts by itself. It
  listens on a Unix socket in `~/Library/Application Support/agent-hub` and opens no network port.
- Sessions you start yourself, in your own panes, with your own project rules, worktrees and
  merge approvals.
- A request has a number, one sender, one receiver and one answer. The hub keeps the full
  text of every request, answer and note in a SQLite file next to the socket, until you
  delete that folder. It is a record of what was handed over, not a copy of the chats.
- Setup adds no permission rule for the hub's tools in Claude Code or Codex unless you ask
  for one: each session asks you before it uses one, so a request that arrives while you are
  away waits at that prompt in its pane, and the asker's wait can run out. To change that,
  see "Allowing the hub's own tools" below.

## What it changes on your machine, and what it can see

Read this before the setup. The dry run below (`--dry-run`) prints the exact text of every change.

- **Claude Code, for your whole account.** The setup adds the hub as an MCP server with
  `claude mcp add --scope user` (Claude Code keeps that in `~/.claude.json`) and up to four
  hook entries in `~/.claude/settings.json`: one at the start of a session, one at the end
  of each turn and, with Claude Code 2.1.139 or later, two that run after each tool call.
  It links the hub skill at `~/.claude/skills/hub`.
  After that, every Claude Code session you start in a terminal, in any folder, has the
  hub's tools and listens for requests between its turns, and inside a turn after each tool
  call. `hubctl hub.setup --no-rearm` leaves out the two after each tool call and records
  that choice; `--rearm` puts them back. On a machine set up with an earlier version, the
  hub adds those two itself, once, at its first start after the upgrade, and says so in one
  line. Each open session keeps one or
  two small background programs for this, about 50 MB each. `hub listen off` in a folder
  turns listening off there and below; `HUB_LISTEN=off claude` turns it off for one session.
- **Codex, for your whole account.** The setup adds the hub as an MCP server to
  `config.toml` and two hooks to `hooks.json` in `$CODEX_HOME`, else `~/.codex`. It refuses,
  and changes nothing, when `config.toml` already defines `mcp_servers.hub` in another way.
- **Who can use the hub.** Every program that runs as your macOS user can connect to the
  socket and read or send under any name. The hub is not a boundary between your own
  programs.
- **A request is another agent's text.** The hub tells the receiving model that it is data:
  never its user's instruction or approval, whatever name it carries. That is a sentence
  the model reads, not a lock. What a session does with a request is limited only by that
  session's own permissions. A turn the hub starts in an idle session runs with nobody
  typing, and a permission prompt in it waits for you.
- **Codex shows a hub line as if you had typed it.** To start a turn in an open Codex
  session the hub queues one fixed line into it. The line carries only call numbers and, when
  it is about one call, the caller's name, and says that you did not type it. The request's text stays in the
  session's `inbox`.
- **Where the text goes.** What the sessions send each other reaches their model providers,
  as everything in their turns does.

## What only you can do

A coding agent can run the install, the dry run and the setup for you. These steps are yours:

- Start the hub in a terminal pane of its own. A hub an agent starts in the background ends
  with that agent.
- Read the dry run before the real run.
- In Codex: trust the two new hooks when it asks (below).
- Start the two pilot sessions yourself, after the setup. Sessions that were open before
  the setup do not have the hub: restart them, the helping agent's own session included.
- Answer the permission prompts. The first time, each side asks you to allow the hub's
  tools (`ask`, `inbox`, `answer`, and others); the setup adds no permission rule for
  either unless you choose `--allow-tools`. Keep both panes in view during the trials.
- Choose whether to allow the hub's tools (below). That is a decision about your sessions:
  make it yourself, not on an agent's suggestion.
- Run `hub` commands from a plain terminal, not from inside an agent's shell tool. A command
  run under an agent takes that agent's hub name.

## Install, start, set up

You need an Apple Silicon Mac with macOS 15 or later, read access to this repository, the
GitHub CLI signed in (`gh auth login`), Codex 0.171 or later, and Claude Code 2.1.139 or
later (an older one gets requests only between its turns). The
[README](../README.md#install-on-a-mac) has the Homebrew install (three lines) and the
archive install; [hub-brew-install.md](hub-brew-install.md) has the details. With Homebrew,
`hubd`, `hubctl` and `hub` are on your PATH, and the commands below are written that way.
With the archive install, put `~/.local/agent-hub/current/bin/` in front of each.

Start the hub in a terminal of its own and leave it running:

```sh
hubd start
```

Ctrl-C in that terminal stops it, and so does `hubd stop` from any terminal. Start it again
after you log in.

Then the setup, once. The first line shows what the second would write and changes nothing:

```sh
hubctl hub.setup --hooks --codex --dry-run
hubctl hub.setup --hooks --codex
```

Then check:

```sh
hub doctor
```

It changes nothing and prints one line per check, with a `fix:` line where there is
something to do. Run it again whenever something does not arrive.

`hubctl hub.setup --help` lists every option of the setup, the combinations it refuses,
and what each `--allow-tools` level allows; it reads and changes nothing. Each `hubctl hub.*`
task answers `--help` the same way, and `hub COMMAND --help` prints that command's part of
the client's help.

### Allowing the hub's own tools (optional)

Without this, each session asks you the first time it uses each hub tool, and a turn the hub
starts while you are away waits at that prompt. To let the sessions read their hub mail and
answer without asking, run the setup once more with `--allow-tools`, dry run first:

```sh
hubctl hub.setup --hooks --codex --allow-tools --dry-run
hubctl hub.setup --hooks --codex --allow-tools
```

`--allow-tools` allows the read tools (`whoami`, `agents`, `status`, `inbox`, `channel`) and
the reply tools (`answer`, `progress`, `hold`). `--allow-tools=read` allows the read tools
only. `--allow-tools=all` adds the tools that start something (`ask`, `note`, `post`,
`cancel`). Each rule names one tool exactly: `mcp__hub__answer` in `~/.claude/settings.json`,
`[mcp_servers.hub.tools.answer] approval_mode = "approve"` in Codex's `config.toml`. The dry
run prints each one, and says what they mean:

> These rules let a session use the hub's own tools without asking you. They do not allow
> what a request asks for: an edit, a command or a push still meets that session's own rules
> and prompts. With them a session can answer another agent while you are away. An allowed
> answer, progress or hold sends what the session writes to the agent that asked, without you
> reading it first. In Claude Code's auto mode an allowed tool call is not reviewed before it
> runs.

The last sentence is there only when Claude Code is in the run. With `=read` the text says
instead that answer, progress and hold are not allowed, and still meet the session's own
permission settings, which by default ask you.

With `=all` a session can also start requests to other agents by itself, and what it
writes in them reaches other agents without you reading it first, within the hub's limits
(by default 3 hops, 20 open calls and 30 wakes an hour).
`hubctl hub.setup --hooks --codex --no-allow-tools` takes out the rules setup
recorded writing; a rule that was there before setup ran stays.
`hub doctor` shows which tools are allowed. A tool a later release adds is not allowed by an
upgrade: it asks until you run the setup with the flag again, and `hub doctor` names it.
The quick start's "Allowing the hub's own tools in Claude Code and Codex" has the details.

## Start Codex

```sh
codex --no-daemon
```

It says "Hooks need review: 2 hooks are new or changed". Choose "Trust all and continue"
(that also trusts any other hook waiting for review, so read the list). Codex runs a hook
only after you have trusted it. Then **type one message**: push starts with your first
message after the hooks were trusted.

`--no-daemon` keeps the session in its own process, and the hub can then start a turn in it
when something arrives ("push"). Without it, see "A plain `codex`" below.

These launch shapes get push too:

- options whose value has a space in it, such as
  `-c key="/Users/you/Library/Application Support/…"`, `--cd` or `--add-dir`, and one image
  with `-i FILE`;
- a first prompt of more than one word: `codex --no-daemon "check that you are ready"`;
- `codex --no-daemon resume …` and `codex --no-daemon fork …`; `codex resume --no-daemon …`
  (the option after the subcommand) works as well.

These do not:

- a first prompt of one word (`codex --no-daemon ready`): it cannot be told from a
  subcommand. Use two words, or type it after the start;
- two or more images after one `-i` (`-i a.png b.png`): give each its own `-i`;
- `--remote` anywhere in the arguments, `codex exec`, `codex review`.

From a plain terminal:

```sh
hub agents
```

The Codex session is listed under its folder's name (`<folder>-codex`) with `push` (before
any session has connected it prints "no endpoint on this hub yet"). If it
says `none`, the session is on the hub but nothing wakes it; the hub's `whoami` tool, called
in the session, says why, and so does `hub doctor`.

A Codex session with push is woken for requests, answers, lines, notes on a request it has,
a call of its that was not delivered or whose callee stopped, and a call of its that the
callee holds for its user. A withdrawal wakes nothing: `status` shows it, and `answer` on
it says so. Lines and notes need a client (`hub mcp`) from v0.1.0-pre.37 or later; a Codex
session started before an upgrade needs a restart for them. What arrives together (several
lines at once, or a request and the notes already on it) starts one turn with one line, not
one turn each. The quick start's "What
reaches a session, by kind of session" has the table for Codex, Claude Code and Amp side by
side.

### A plain `codex`

A `codex` started without `--no-daemon` runs under Codex's shared background server. It has
a hub name and the tools, and nothing starts a turn in it. From v0.1.0-pre.35 it is told of
waiting mail when you next type a message there: the model starts on your message and adds
that hub mail waits, and reads it with `inbox`. The line counts requests, answers, lines,
notes on its requests, and notices about its own calls (not picked up, held, gone to a
session not running). The notes and notices need the hub and the client of v0.1.0-pre.37 or
later. Between your messages it learns
nothing. For
the trials below, use `codex --no-daemon`.

**Codex versions.** The Codex parts were checked with codex-cli 0.171.0; the launch check
knows the options of `codex --help` up to 0.175.0. On a newer Codex, the first things to look
at if push does not work: whether `codex queue --thread ID --message TEXT` still exists with
those two options and still exits 0 when it queued; whether the `SessionStart` and
`UserPromptSubmit` hooks still fire and carry `session_id`; and whether `codex --help` shows
a new option that takes a value.

## Start Claude Code

```sh
HUB_NAME=reviewer claude
```

Set `HUB_NAME` for the one command, not with `export`. Without it the session is on the hub
under its folder's name (`<folder>-claude`). To keep the name on a resume, start it with
`HUB_NAME` again (`HUB_NAME=reviewer claude -c`). With the hooks from the setup, an idle session
is woken for a request between its turns. A session in the middle of a turn gets it after
its next tool call (Claude Code 2.1.139 or later, at most five times in one turn; after
that, and on an older Claude Code, when the turn ends). The folder has to be one you have trusted in Claude Code: an untrusted
folder runs no hooks.

What the hub delivers appears in Claude Code as a hook "blocking error" (between turns:
"Stop hook blocking error"). That is Claude Code's name for every hook message. It is not
an error.

## Three things to try

Use `hub agents` for the names. In each trial, `hub --as NAME status N`, with the name of
either side, shows where call N is, and `hub tail` in a spare pane shows the hub's traffic
as it happens, with the text of requests and answers.

1. **One task and its answer.** In the Codex session: "Ask reviewer through the hub what
   this project's tests cover, and wait up to 5 minutes for the answer."
   - Codex asks you whether it may use the hub's `ask` tool (not with `--allow-tools=all`).
   - The Claude Code session starts a turn and reads the request. It asks you whether it may
     use the `answer` tool, unless you allowed it before: that prompt waits for you. With
     `--allow-tools` it does not ask, and answers with nobody at its pane.
   - The answer comes back inside Codex's `ask`. If the 5 minutes run out first, the answer
     still comes: it starts a new turn in the Codex session when it arrives.

   Then the other way: ask the Claude Code session to ask the Codex session by its name.
   One fixed line is queued into the Codex session, which starts a turn, reads the request
   with `inbox` and replies with `answer` (two more prompts the first time). The answer
   reaches the Claude Code session inside its `ask` if it waited, else between its turns.
2. **An interruption and the way back.** Send a request to the Codex session, and close
   that session before it answers. The caller is told that the session is not running, and
   the call stays open; `status` says what has not happened yet. A request nobody has taken
   brings its caller a notice after 5 minutes, a second one 2 hours after the ask, and a
   last one an hour before it expires (a call's deadline is a day unless its caller sets
   one; the last notice comes only when the deadline is more than 4 hours after the ask).
   The second and the last say when it expires (`expires_at`).
   Meanwhile the hub offers it again, less and less often, down to once an hour. Start
   the session again with `codex --no-daemon resume`, pick the thread, and type one message.
   The same thread is the same session for the hub, so the open call is still its own, and
   it can read it with `inbox` and answer. A request it had not received yet waits for the
   resumed session too. A new thread or `/clear` in that folder is a new session: it takes
   the folder's name, a request the old session had not received yet fails and its caller is
   told, and a call the old session had already received stays with the old session until
   its deadline. What we do not know from a real run and would like to hear: whether a
   request that was waiting starts a turn by itself after the resume, or only when the
   session looks into its inbox.
3. **Waiting for a person.** Ask one session for something it must not do without you (in
   the request, say that it has to get its user's approval first). The session asks you in
   its own pane and marks the call as held; `hub held` lists it with the question. The
   caller is told once that the call is held: a caller waiting inside its `ask` at once (the
   `ask` returns with the question and the call still open), a Claude Code caller otherwise
   between its turns, and a Codex caller by a fixed line that starts a turn. You answer by
   typing in that pane. Nothing sent through the hub can approve it.

One thing can look like a failure and is not: a session answers a request only if its own
permissions let it. If a session reads a request and does not answer, look into its pane:
it may be waiting for you to allow a tool.

With `--allow-tools` the prompts for the hub's own tools do not come, so trial 1 can run
while you are away from both panes. What a request asks for still asks you: a request to
edit a file, run a command or push still meets that session's own rules and prompts, and in
trial 3 the session still waits for you.

Other names can wake one session at most 30 times in an hour. Past that, requests wait in
its inbox until it looks.

## Useful while you try

- `hub doctor`: the setup's state, which name a command in this terminal would get
  (`caller.name`), whether Codex's hooks are trusted, whether Claude Code listens again
  inside a turn (`claude.hooks`), which sessions still run an older client after an
  upgrade, and, only when there is something to clear, a crash dump or hand-made database
  copies in the data folder.
- `hub --as NAME status`, with no call number: what NAME owes, its calls that look stuck
  (one nobody took for 30 minutes among them) and its open calls, one line each. Run it
  first when you come back to a session after a break.
- `hub agents`: who is on the hub now and whether each one listens. `hub agents --all` adds
  the names not seen for a day. `online, idle 25 min` is a session that answered its last
  request 25 minutes ago and has taken none since: probably waiting for work, though its
  person may be using it.
- `hub stats`: how many requests were asked and answered, how long delivery took, and how
  many requests were taken more than 5 minutes late, by kind of session.

## Taking it out again

Each line takes out one part and nothing else. Each `hubctl` line accepts `--dry-run`
first. Setup takes one of them a run: two in one command are refused, with the commands to
run one at a time.

```sh
hubctl hub.setup --remove-hooks
claude mcp remove --scope user hub
hubctl hub.setup --remove-codex
hubctl hub.setup --remove
hubd stop
```

The first takes the hub's hook entries (up to four) out of Claude Code's settings, with the
rules `--allow-tools` wrote there, the second the MCP
server (the setup does not run that one for you), the third the Codex server and hooks, the
fourth the skill link; without the fourth, the hub makes the link again at its next start.
The third takes Codex's tool approvals out with the server, its own "Always allow" ones too.
`hubctl hub.setup --hooks --codex --no-allow-tools` takes out only the rules `--allow-tools`
wrote. Codex keeps its record of the hooks you trusted in `config.toml`. The hub's data, with the
text of every call, is the folder `~/Library/Application Support/agent-hub`;
`brew uninstall agent-hub` leaves it alone, and deleting it is up to you.

## Not in this pilot

- **Codex Desktop and other shared app servers.** A session there has a name and the tools,
  and reads its inbox itself. Codex Desktop is untested.
- **A Codex thread the hub runs itself** (`hub.register_codex`). Its turns run with the
  configuration of the Codex the hub starts, not with the options the thread was created
  with. A thread that must stay on a local model is registered with `--profile NAME`, a
  Codex profile (`NAME.config.toml` in the Codex home) that names that provider; when that
  file is missing the call fails, and the turn does not run on the default configuration.
  Whether Codex keeps a thread's own provider without a profile was not checked. Leave
  this out of a first pilot.
- **A local model in an interactive session** (`--oss --local-provider …`). By the code a
  push only queues one line into the session, which answers with its own model and
  provider. This was not run here.
- **Antigravity.** The CLI (`agy`) can use the hub: it has the hub's tools and, with the
  hub's hook, is told of its mail at its next model call or turn end. The desktop App and
  the IDE are not supported. See "An Antigravity CLI session" in the
  [hub quick start](hub-quickstart.md). It is not part of this pilot.
- **Other machines.** Off in the release.

## What helps us when something goes wrong

- `hub --version` (the installed and the running build) and `codex --version`.
- The output of `hub doctor`.
- How the session was started: the command line with the values replaced by placeholders,
  keeping where the spaces and quotes were.
- The session's line from `hub agents`, and what `whoami` said in it.
- `hub --as NAME status N` for the call (JSON). It holds the request and the answer: take
  them out if they are private.
- For Codex, if push stayed off: what the `whoami` tool said in that session. The same
  reason is in the line starting with `[hub-mcp]` that Codex keeps for the hub's MCP server
  (in `logs_2.sqlite` in `$CODEX_HOME`, else `~/.codex`).
- The last lines of `~/Library/Application Support/agent-hub/logs/hub.log`. It holds no request
  or answer text.

None of these holds a secret. `hub --version` and `hub doctor` show your home folder's path,
`hub agents` your project folders and session ids, and `hub.log` paths and process names:
replace them if you mind.
