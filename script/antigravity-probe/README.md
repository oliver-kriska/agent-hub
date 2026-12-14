# Antigravity probe

Before the hub can serve Antigravity conversations, a few facts about Antigravity are needed that only a run of the real program shows. These files find them without the hub. Nothing here is part of the hub or its release. They were written against the Antigravity CLI `agy` 1.5.25 and its bundled documentation; the wake test (P7 to P9) against 1.5.26's `agy agentapi --help`; the wait trials (P10 to P15) against 1.5.26 and the vendor's web pages on MCP servers, `/schedule` and headless mode (read 2026-12-08).

| | The question | A good answer |
| --- | --- | --- |
| P1 | What does one MCP server process serve? | One conversation |
| P2 | Does every MCP tool call carry its conversation's id? | Yes, a subagent's call included |
| P3 | Is that the id the conversation's hooks get as `conversationId`? | Yes, every call |
| P4 | What are the MCP server's ancestors called, and which Antigravity variables does it inherit? | A stable, recognisable name |
| P5 | Can a program the agent starts from its terminal (later, the `hub` client) learn its conversation? | Yes, from a variable |
| P6 | Does a message sent into a conversation that is not open start a turn? | Yes |
| P7 | Does an MCP server that `agy` starts have the language server's address and token? | Yes, so it can use `agentapi` |
| P8 | Is `agentapi send-message`, run by that server into its own conversation, accepted? | Yes |
| P9 | Does that message start a turn, also when the conversation is open and idle? | Yes, without anyone typing |
| P10 | How long may an MCP tool call run by default? | As the docs say: 3 minutes |
| P11 | Does the server entry's `timeoutSeconds` lift that limit? | Yes, 15 minutes and more |
| P12 | Does a tool call run as a background task start a turn of its own when it returns, after the turn that made it ended? | Yes |
| P13 | Does Antigravity's own timer (the control), and a background terminal command, do that? | Yes, both |
| P14 | Does `timeoutSeconds` -1 turn the limit off, as the page says a negative value does? | Not yet run |
| P15 | Is a background call cut at the default limit, and does the cut start model steps? | Not yet run |

## The short way: the CLI trials

You need `agy` on PATH, signed in, and Perl 5 (macOS ships it). Then:

```sh
sh run-cli-trials.sh ~/agy-probe
```

The folder must be empty or not exist yet. Its path may hold only letters, digits and `. _ - /`, and it must not be inside a git repository: Antigravity loads the `.agents/` files of every folder up to a repository's root. `sh run-cli-trials.sh --dry-run ~/agy-probe` writes the files and prints every command without starting `agy`.

The runner:

1. copies the probe files to `~/agy-probe/files`;
2. makes `~/agy-probe/probe-a` and `~/agy-probe/probe-b`, each with `.agents/mcp_config.json` (the probe's MCP server) and `.agents/hooks.json` (the probe's hook), with absolute paths;
3. runs these headless turns, each printed before it runs, each with `--print-timeout 180s` and an outer limit of 240 s:

   | Step | Where | What |
   | --- | --- | --- |
   | A1 | probe-a, new conversation A | the probe tool with note `A1` |
   | B1 | probe-a, new conversation B | note `B1` |
   | A2 | A again (`--conversation`) | note `A2` |
   | C1 | probe-b, new conversation C | note `C1` |
   | child1 | A | a subagent calls the probe with note `child1` |
   | E1 | A | the agent runs `probe-env.pl` in its terminal, with A's id |
   | D1 | probe-a, new conversation D | note `D1` |

4. runs `agy agentapi get-conversation-metadata` on A's id;
5. for P6, runs `agy agentapi send-message` to A's id, asking for note `W1`, and waits up to a minute for that call in the log. Both `agentapi` steps run without the five `ANTIGRAVITY_*` variables an agent's terminal has, as from an outside shell; the terminal probe (E1) logs whether those are set inside;
6. for P7 to P9, the wake test: three more turns on A, each asking for the probe call with a `wake`, so that the probe's MCP server itself sends one fixed message into A, the way the hub's server would. After each it waits up to a minute for the note that message asks for:

   | Step | `wake` | The server sends | Then waits for |
   | --- | --- | --- | --- |
   | S1 | `agent-now` | `send-message A …` at once, while the turn runs | `WAN` |
   | S2 | `user-now` | `send-message --as-user A …` at once | `WUN` |
   | S3 | `user-later` | `send-message --as-user A …` 20 s after the call, when this `agy -p` has most likely exited | `WUL` |

7. prints the report, the ids of the conversations it made, and the command that deletes them.

It stops at the first step that fails, and says why and where the step's output is (`~/agy-probe/out`). The two `agentapi` steps and the waits of the wake test are the exception: their failure is itself an answer. It still prints the report and the ids made so far.

**Permissions.** In print mode, a tool that needs an approval it cannot get is soft-denied: the turn goes on, exits 0, and names the tool on stderr. So the runner passes `--settings ~/agy-probe/files/settings.json`, which is for these runs only and never saved. It allows exactly two things, the probe's own tool (`mcp(probe/probe)`) and the one command `/usr/bin/perl …/files/probe-env.pl`, and it lists the two project folders under `trustedWorkspaces`. Nothing else changes, and `--dangerously-skip-permissions` is never used. If the `--settings` file does not take effect in your version, a step stops with "no line with note …" and its `.err` file names the denied tool. Then run that trial interactively (below) instead.

**Trust.** `~/.gemini/antigravity-cli/settings.json` keeps `trustedWorkspaces`: "Folders you chose to trust when the CLI asked." The docs do not say what an untrusted folder leaves out, and nothing about trust in print mode. The runner passes the two folders as trusted in `--settings`. If a step stops because no MCP process started (no `"start"` line in the log), start `agy` once interactively in `probe-a` and in `probe-b` and accept the trust question. Then take the two entries out of `trustedWorkspaces` again when you are done.

## The interactive part

Headless runs start a new `agy` for every turn, so they cannot show what one running `agy` does with several chats. Run this by hand, after the runner, so that the files are in place:

```sh
cd ~/agy-probe/probe-a && agy --settings ~/agy-probe/files/settings.json
```

1. Ask: "Call the probe tool with note I1."
2. Type `/new` (or `/clear`) to start a new conversation in the same program, and ask for note `I2`.
3. Type `/resume`, pick the first conversation (or `/resume <its id>`), and ask for note `I3`.
4. Leave with `/exit`.

Then read the report again (below). One marker for I1, I2 and I3 means one MCP process serves several conversations of one `agy`. A new marker after `/new` or `/resume` means one process per conversation.

### Waking an open, idle conversation (P7 to P9)

A headless run cannot show this: its conversation ends with its turn. Run it by hand, after the runner, in a fresh `agy` (the probe server sends each kind of message once per process):

```sh
cd ~/agy-probe/probe-a && agy --settings ~/agy-probe/files/settings.json
```

1. Ask: "Call the probe tool with note IW1 and wake agent-later. Do nothing else." When the turn has ended, type nothing for one minute. Write down whether a new turn starts by itself about 20 seconds later, what it shows as the message (and as whose), and whether it calls the probe tool with note `WAL`.
2. Ask: "Call the probe tool with note IW2 and wake user-later. Do nothing else." Again type nothing for a minute, and write down the same (note `WUL`).
3. Only if step 1 or 2 started a turn: `/exit`, start `agy` again with the same command, and ask: "Call the probe tool with note IW3 and wake user-later. Do nothing else." When the turn has ended, start typing a line, slowly, and do not press Enter until a minute has passed. Write down what happened to the text you were typing when the message came.
4. Leave with `/exit`.

Then read the report again. P7 says whether the interactive `agy`'s server had the address and token (its process is the one with notes `IW1`, `IW2`); P8 what `send-message` answered; P9 whether a turn followed. What you wrote down is the rest of the answer: the log cannot see the screen.

### The same in the App

Open `~/agy-probe/probe-a` as a project in the Antigravity App. Ask for note `I4` in a chat, start a new chat and ask for `I5`, go back to the first and ask for `I6`. The App may not read a workspace's `.agents/mcp_config.json`: if no tool call reaches the log, write that down, because it is an answer too. The App may ask before the probe tool runs; allow it once, for that chat only.

## How long a call may wait, and what wakes an idle conversation (P10 to P15)

These need no change to your Antigravity setup and no hub: a second runner, `run-wait-trials.sh`, makes three projects in its own empty folder, each with its own `.agents/mcp_config.json`, and one `.agents/hooks.json` with the probe's `Stop` hook (it changes nothing and logs `fullyIdle`: whether a waiting background call keeps the end of a turn from being fully idle), and allows the probe tool and one terminal command (`/bin/sleep 45`) for its runs only, through `--settings`. It takes about 30 minutes, most of it waiting (T900 alone is 15). Run it from a folder outside any git repository:

```sh
sh run-wait-trials.sh --dry-run ~/agy-wait     # writes the files, prints the commands, runs nothing
rm -rf ~/agy-wait
sh run-wait-trials.sh ~/agy-wait               # all steps
sh run-wait-trials.sh ~/agy-wait2 K WB WR      # or some of them: T60 T300 T900 K WB WR
```

| Step | Project | What runs | It shows |
| --- | --- | --- | --- |
| T60, T300 | `wait-default` | one `agy -p` turn whose probe call holds 60 or 300 seconds | P10: the call that outlasts the limit is cancelled, or left, and the output names the limit |
| T900 | `wait-long` (`"timeoutSeconds": 1200`) | the same, holding 900 seconds | P11 |
| K | `wait-default` | a stream-json session: the agent sets a 30-second timer with its `schedule` tool, whose prompt asks for note `K2` | P13: the control, a wake the docs promise |
| WB | `wait-bg` (also `"tools": {"probe": {"background": "always"}}`) | a stream-json session: a probe call that holds 60 seconds as a background task, then note `WB2` | P12 |
| WR | `wait-default` | a stream-json session: `/bin/sleep 45` as a background terminal command, then note `WR2` | P13 |
| TU | `wait-off` (`"timeoutSeconds": -1`) | one `agy -p` turn whose probe call holds 240 seconds | P14: whether -1 is taken and the call lives past 3 minutes |
| WBC | `wait-bgd` (`"tools": {"probe": {"background": "always"}}`, default limits) | a stream-json session: a probe call that holds 300 seconds as a background task, then note `WBC2` when it returns or fails | P15: whether the background call is cut at 3 minutes, and whether the cut starts model steps |

A stream-json session (`agy --input-format stream-json --output-format stream-json`) gets one prompt, and its input stays open for two to three minutes after it, so a turn the session starts by itself, with no second prompt, can run and call the probe. In the run of 2026-12-08 (agy 1.5.26) such a turn did not show as a second `result` event: each of the three sessions gave one `result`. So the report does not count results; it takes the first Stop hook line of the session's conversation as the first turn's end (assumed: a Stop hook runs at a turn's end, as the hooks page says). `probe-stream.pl` runs the session and logs when each event came and its name only. The report puts the times side by side: when the first turn ended, when the model's steps (`step_update` events) stopped and started again, when the call or command came back, when the follow-up note was called, and when that turn ended. A session whose results are all ERRORs (a quota error, say), with no Stop logged and no call, reads "not tried", not "no". If the control K shows no turn of its own either, stream-json mode does not show this, and only the interactive check below can answer P12 and P13.

### By hand: a waiting call in an open `agy`

After the runner, in a fresh `agy` in `~/agy-wait/wait-bg`:

```sh
cd ~/agy-wait/wait-bg && agy --settings ~/agy-wait/files/settings.json
```

1. Ask: "Call the probe tool with note IW4 and hold 120. Do nothing else." While it waits, try to type a line and press Enter. Write down whether you could type, whether the line was taken at once, queued, or refused, and whether a turn started by itself when the call came back.
2. `/exit`, start `agy` again in `~/agy-wait/wait-default`, and ask: "Call the probe tool with note IW5 and hold 120. Do nothing else." Write down the same: here the call holds the turn.
3. Leave with `/exit`.

## Read the report

```sh
perl ~/agy-probe/files/probe-report.pl ~/agy-probe/files/probe.jsonl
```

It lists each MCP process (its marker), the calls and their ids, the hooks, the terminal probe's lines and the runner's steps, and ends with one line per question, `P1` to `P9`. The wait trials have their own report, one line each for `P10` to `P13`: `perl ~/agy-wait/files/probe-wait-report.pl ~/agy-wait/files/probe.jsonl` (the runner prints it at its end). Send that output, with `agy --version` and the macOS version. A result holds only for the surface (CLI or App) and the version tested.

## What is logged, and what never is

- **MCP lines** (`probe-mcp.pl`):
  - per process, a random marker, the pid and parent pid, the program names of up to four ancestors (names only: no folder, no argument), and the working folder;
  - the **names** of the environment variables that look like Antigravity's (`ANTIGRAVITY|AGY|GEMINI|CONVERSATION|CASCADE|SESSION|WORKSPACE|PROJECT`), and which of them hold a value shaped like a UUID;
  - for each of `ANTIGRAVITY_CONVERSATION_ID`, `ANTIGRAVITY_PROJECT_ID`, `ANTIGRAVITY_AGENTAPI_EXE`, `ANTIGRAVITY_LS_ADDRESS` and `ANTIGRAVITY_CSRF_TOKEN` (names found in the `agy` binary), whether it is set;
  - whether `PROBE_SENTINEL` and `PROBE_SHELL_SENTINEL` are set (yes or no);
  - at `initialize`, the client's name and version, the protocol version, and the names of the capabilities it offers a server (for example `elicitation`, `sampling`, `roots`), names only;
  - per message, the method;
  - per tool call, the keys of `_meta`, the conversation id and root conversation id from the `_meta` keys ending in `conversation_id` and `root_conversation_id` (with the key's name: the vendor's web page named `antigravity.google/conversation_id`, the bundled docs document no key for ordinary calls), whether `_meta` has keys ending in `conversation_id`, `root_conversation_id`, `parent_conversation_id`, `agent_name` and `artifacts_dir` (the parent id as a value too, the agent name only if it is one short word, the artifacts folder never), the tool's name, the `note` argument if it is one short word, and the names of the variables whose value equals the call's id.
- **Wake lines** (`probe-mcp.pl`, only for a call with `wake`): the variant's name (anything else the agent passes as `wake` is logged as `(not a variant)`), the conversation id it was sent to (the call's own, from `_meta`), whether `agentapi` was found through `ANTIGRAVITY_AGENTAPI_EXE` or as `agy` on `PATH`, when it was sent, its exit code or the signal that ended it, an outcome word (`accepted`, `no address`, `token refused`, `refused`, `timed out`, `killed`, `could not start`, `could not fork`, `no agentapi`), the length of its output and, if that is a JSON object, the names of its keys (a name that is not plain letters and `_` as `(odd key)`). Of an `"error"` text, its words only if they are plain: letters and a few marks, no digit, colon or slash (so no port, path or URL), and no word longer than 12 letters except the names of the five variables above (so a token of letters only is not logged). Otherwise only its length. A plain host name without a port would pass that rule. A call whose `wake` is not sent logs why (a variant sent once already, a call that a wake message asked for, no conversation id).
- **Hook lines** (`probe-hook.pl`): the event, `conversationId`, `cwd`, the tool call's id and tool name, the names of the input's keys, the names of the hook's variables whose value equals `conversationId`, and whether each of the five `ANTIGRAVITY_*` variables is set. For `Stop`, also `fullyIdle` and `continuationActive` (true or false; anything else as its shape) and `terminationReason` (a plain word).
- **Terminal lines** (`probe-env.pl`): the ancestors' program names, the working folder, the note, the variable names and the five `ANTIGRAVITY_*` variables as above, and, given an id, the names of the variables that hold it.
- **Hold lines** (`probe-mcp.pl`, only for a call with `hold`): the note, the seconds asked for (anything but whole seconds from 1 to 1800 as `(not 1 to 1800)`, and then the call is answered at once), when the hold started, and how it ended: answered, cancelled by the client (`notifications/cancelled` for that request), left when the client closed the server's input, left when the server itself ended, could not fork, or could not write the answer; with the seconds held. At most four calls hold at once; another is answered at once, and its line says it was not held. Per `notifications/cancelled`, whether it named a call that was holding.
- **Stream lines** (`probe-stream.pl`): per event of a stream-json session, when it came and its name; for a step its type, state and tool name, and whether the tool reported an error (not the error); for a result its status, turn count and conversation id; the conversation id of `init`. Never a response, a tool's parameters or output: those are only in the session's own raw file, `out/STEP.ndjson`, as the runner's outputs are.
- **Runner lines:** each step's name, whether it went well, and its exit code; for a wait step, when it started, the turn's status, and whether `agy`'s output names a time limit (the words "timed out after", nothing else of it).
- **Never logged:** a variable's value (`ANTIGRAVITY_CSRF_TOKEN` and `ANTIGRAVITY_LS_ADDRESS` are logged by name only; the wake test passes them on to `agentapi` in its environment and writes them nowhere), `agentapi`'s output beyond what the wake line above says, prompt text (`lastUserInput`), transcript paths, tool arguments other than `note`, and any response text. Of the tool's arguments, only `note` (one short word) and `wake` (a variant's name) are logged.

A value that does not look like an id or a name is logged as its shape only, for example `(odd: string, 40 chars)`.

The hook changes nothing in the conversation. It answers `{}` to every event and always exits 0, also when it cannot write the log. Under 1.5.25's `hooks.md`, `{}` leaves `SessionStart`, `PreInvocation`, `PostInvocation`, `PostToolUse` and `Stop` as they were. `PreToolUse` is not registered: its `decision` is required, `"allow"` approves the call outright and `"ask"` prompts, so it has no answer that changes nothing. The tool events are seen through `PostToolUse`, which carries the same `toolCall.id`.

The runners' own outputs (`~/agy-probe/out/*.json`, `*.err`; for the wait trials `~/agy-wait/out/*.json`, `*.err` and `*.ndjson`, the whole stream-json sessions with responses and tool parameters and outputs) hold the agent's answers to the test prompts, and `agy`'s own log files (`out/*.agy.log`, through `--log-file`) may hold anything `agy` logs: prompts, tool arguments, perhaps addresses or tokens. Nobody has read one yet. They stay in the folder; only the report is meant to be sent.

The wake test sends only the line `Probe wake test: call the probe tool with note WAN. Do nothing else.` (with its variant's note: `WAN`, `WUN`, `WAL` or `WUL`), only to the conversation whose call asked for it, and each variant at most once per server process. A call with the note a wake message asks for (`WAN`, `WUN`, `WAL`, `WUL`) never sends one itself, so a woken turn cannot start a chain, in this process or another. Whatever the agent passes, the server sends nothing else. The message is sent from a detached process of the server's own, which lives at most about 52 seconds: 20 s of waiting, at most 30 s for `agentapi`, then TERM and, 2 s later, KILL to `agentapi`'s whole process group. Then it exits; the runner's minute of waiting outlasts it.

`probe-env.pl` writes only to the `probe.jsonl` beside it, and only when that file exists. The rule that lets the agent run it matches a command prefix, so the agent chooses any further words, and none of them can name a file to write.

## Take it out again

1. Delete the test conversations with the command each runner printed (`agy conversations clean --dry-run ID …` shows them first; without `--dry-run` it asks before it deletes), and the App's test chats from its history.
2. If you accepted a trust question for `probe-a` or `probe-b`, or answered "always allow" for the probe, take those entries out of `trustedWorkspaces` and `permissions` in `~/.gemini/antigravity-cli/settings.json` (the same for the wait trials' `wait-default`, `wait-long`, `wait-bg`, `wait-off` and `wait-bgd`).
3. Delete `~/agy-probe` and `~/agy-wait`.

The probe and the runners write nothing else and save no setting. `agy` itself keeps the conversations and its own state under `~/.gemini`, as for any session (step 1 removes the conversations). In the interactive part, an "always allow" answer or an accepted trust question is saved to `~/.gemini/antigravity-cli/settings.json` (step 2).

Every `agy` the runners start runs under `probe-limit.pl`, in a process group of its own: past its limit the group gets TERM and, 5 s later, KILL. (`agy` is a Go program and ignores SIGALRM, so an `alarm` cannot stop it.)

## The files

| File | What it does |
| --- | --- |
| `run-cli-trials.sh` | Sets up the scratch folder and runs the headless trials. |
| `probe-mcp.pl` | An MCP server with one tool, `probe`, that logs one line per message. |
| `probe-hook.pl` | A hook command that logs one line per hook event. |
| `probe-env.pl` | The terminal probe: the agent runs it from its terminal tool. |
| `probe-common.pl` | The ancestor and environment checks the three share. |
| `probe-report.pl` | Reads the log and prints the answers. |
| `run-wait-trials.sh` | Sets up its own scratch folder and runs the wait trials (P10 to P15). |
| `probe-stream.pl` | Runs one stream-json session for the wait trials and logs its events. |
| `probe-wait-report.pl` | Reads the wait trials' log and prints P10 to P15. |
| `probe-limit.pl` | Runs a command with a time limit that holds for a Go program too. |
