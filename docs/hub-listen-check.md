# The live check of the hub hooks in Claude Code

With the two hub hooks installed, an idle interactive Claude Code session hears a request by
itself, under its hub name or else its folder name (`<folder>-claude`): no launch flag, no consent dialog, no `hub next` for the model to
start. This check shows it in one real session of yours, with your own settings and your
other hooks, against the hub you use every day. Do it once before you take the
`--dangerously-load-development-channels server:amp-bridge` flag out of your launchers.

The hooks were checked on v0.1.0-pre.13 with project settings in a sandbox folder and Claude
Code 2.1.330. Not checked there: the
hooks written into your own `~/.claude/settings.json` beside your other hooks. That is what
this checklist is for.

For the channel route (`hub mcp --push`, a dialog on every launch) see
`docs/hub-push-check.md`. It is not needed for the switch.

## Before

The hub runs (v0.1.0-pre.12 or later) and `hub` is the user-level MCP server of Claude Code
(`claude mcp get hub`). Then, once:

```sh
hubctl hub.setup --hooks --dry-run    # prints the exact JSON it would add
hubctl hub.setup --hooks
```

That adds one SessionStart and one Stop entry to `~/.claude/settings.json` and changes
nothing else. `hubctl hub.setup --remove-hooks` takes them out. A session that was already
running gets the hooks at its next start.

What it arms: every terminal Claude Code session, under its hub name (`HUB_NAME`, or a Rex
pane rex-agents named), else under the name the hub keeps for it from its folder
(`<folder>-claude`). `hub listen off FOLDER` turns a folder off. A woken turn is an ordinary turn with nobody typing: it can do
whatever that session's permissions allow. Every session with the hooks starts a hub client
at each start and turn end; one that arms keeps it running while idle.

## Start the session (you, in a pane of your own)

```sh
cd CHECKOUT/var/agent-sandbox && HUB_NAME=listen-check claude
```

`CHECKOUT` is the folder of your clone of this repository.

If Claude Code asks whether to trust the folder, that is your call; a folder you have not
trusted runs no hooks. Leave the session idle at its prompt.

## The checklist

The caller is the manager session or any shell: `hub --as CALLER …` (Homebrew:
`/opt/homebrew/bin/hub`). Nobody but you types in the `listen-check` session.

| # | who | does | passed when |
|---|---|---|---|
| 1 | caller | `agents` | `listen-check` is listed with `"harness":"claude"`, `"online":true` and `"listening":"waiting"`. |
| 2 | caller | `ask listen-check "Answer with the word idle-ok."` while the session is idle | The session starts a turn by itself. Claude Code shows the delivery under a "Stop hook feedback" label (older versions: "Stop hook blocking error"); the text starts with "hub: a delivery from the agent hub". The session answers call N. |
| 3 | caller | `status N` | `answered`, with `"answer":"idle-ok"` and `"answer_from":"listen-check"`. A caller waiting on `next` is woken with it. |
| 4 | you | give the session a long task, for example "run `sleep 90` in Bash, then say done" | (setup for row 5) |
| 5 | caller | while row 4 runs: `ask listen-check "Answer with the word busy-ok."` | It is answered without you typing, during the turn or right after it ends. Note which. |
| 6 | caller | `ask listen-check "Wait two minutes, then answer late-ok."`, then once `status M` says `delivered`, `cancel M` | The session is told the call was withdrawn. A later `answer` from it is refused with "call M is already cancelled". |
| 7 | you | restart the hub in its own terminal while the session is idle: Ctrl-C (or `hubd stop` from any terminal), then `hubd start` | Without touching the session, `agents` shows `listen-check` as `waiting` again within about 20 s of the hub being back. |
| 8 | caller | after row 7: `ask listen-check "Answer with the word restart-ok."` | Answered, as in rows 2 and 3. |
| 9 | you | `/exit` | `hub agents --all` shows `listen-check` offline within about 15 s; no `hub` process of that session is left (`pgrep -f "wait-hook"` lists none for it). |

**Passed** means rows 1–3, 5, 6 and 8 hold. If a request does not wake the session, look
before you call it failed: the caller's `status N` (`pending` means nothing took it;
`delivered` means the hook printed it), the session's transcript, and
`HUB_HOOK_DEBUG=/abs/path/file` set before `claude`, which makes each hook append one line
saying why it did or did not arm.

Row 7 needs v0.1.0-pre.12 or later installed: before that, a `hubd start` while the hub was
still up could break it.

## Results (2026-11-23, v0.1.0-pre.13, the user's own settings)

| # | result |
|---|---|
| 1 | Passed: harness claude, online, `"listening":"waiting"`; two hook entries in `~/.claude/settings.json`. |
| 2, 3 | Passed: asked 08:58:46, answered "idle-ok" 08:58:56 with nobody typing; the caller's `next` was woken with it. |
| 6 | Passed: delivered, cancelled 7 s later. After its two minutes the session's `answer` was refused (the hub had cancelled the call); on the next wake, right after that turn ended, it was told the caller withdrew the call (`cancel_shown` in the hub's log). A cancel does not interrupt a running turn. |
| 4, 5 | Passed: asked 09:33:07 while `sleep 90` ran, answered "busy-ok" 09:33:26, nobody typing. Claude Code had put the `sleep` in the background ("1 background task"), so the turn had ended and the listener was armed: the hub delivered in the same second. This shows a session with a background command still hears; a delivery during a foreground turn waits for the turn's end, as row 6 showed. |
| 7 | Passed: about 20 s after the hub was back, `listen-check` showed `waiting` again with nobody touching it; so did four other sessions on the hooks. An open call to another session survived the restart. |
| 8 | Passed: asked 09:41:17, answered "restart-ok" 09:41:22. |
| 9 | Passed: after `/exit` the name was offline and no `wait-hook` process of that session was left. |

Seen on the way, and explained since: the answer to row 8 was marked delivered to the
caller's hook listener and the caller's session never showed it. The caller had run `/restart`
a few minutes before. `/restart` replaces Claude Code in place (same process); the listener
armed before it lives on, keeps the name, and nothing reads its output. It takes the next
delivery and loses it, and the session stays deaf until its process exits. Reproduced on Claude
Code 2.1.330. Until the fix is in a release: do not use `/restart` in a session that should
hear the hub; exit and start it again. A deaf session shows as `"listening":"none"` while idle.
A pane restarted by its terminal, `/exit` and a new `claude`, and `claude --resume` are new
processes and are not affected.

## Checking that a session listens again inside a turn

The entries after each tool call need no check to work; this is for seeing it yourself after
the upgrade that brings them, in about 15 minutes. You need Claude Code 2.1.139 or newer
(`claude --version`) and all four hook entries (a plain `hub setup` lists them;
`hub doctor` says what is missing). In a folder Claude Code trusts, start a session with a
name and a file for the hook's own lines:

```sh
HUB_NAME=trial-a HUB_HOOK_DEBUG=/tmp/hub-trial.log claude
```

Everything below is typed in a second terminal. The marks are in `hub/rearm` next to the
hub's socket, normally in the [data folder](hub-reference.md#install).

1. **It listens.** `hub agents` lists `trial-a` as listening, waiting.
2. **A long turn.** Ask the session for one turn of five separate Bash calls, each
   `sleep 20`. About 10 s in, send:

   ```sh
   hub --as tester ask trial-a "one"
   ```

   It reaches the model after the call running then. The log says "delivered to trial-a",
   then, after the next tool call, "armed for trial-a (session pid P)". Between those two,
   the `hub/rearm` folder holds a file named P; after the second, none. Send a second ask
   about 30 s later: it reaches the model before the turn ends. If it waits for the turn's
   end instead, the entries after each tool call did not run: see what `hub setup`
   and `hub doctor` say.
3. **Tool calls in parallel.** Ask for three `sleep 15` in one message and send one ask
   during them. The log has one "armed for" and, for the others, "not armed: no re-arm mark
   for this session"; the next ask arrives once.
4. **Idle after a re-arm.** Let a turn end while a listener armed after a tool call still
   waits. The Stop hook's line says "is held by hook pid N (this session's)". An ask sent to
   the idle session wakes it.
5. **A subagent.** Have the session use a subagent that runs a few `sleep 10`. An ask
   during it arms again with the same session pid P: "armed for trial-a (session pid P) after a
   subagent's call". Both the ask and one sent right after it reach the session itself, not
   only the subagent.
6. **Many in one turn.** Ask for one turn of twelve `sleep 5` and send ten asks about 5 s
   apart (asks that queue together come as one delivery). Six deliveries reach the model
   inside the turn (the first, then five after tool calls); the log then says "no re-arm mark: enough deliveries inside this turn, the rest at its end",
   and what is left comes when the turn ends. All ten reach the model: compare
   `hub status ID` for each with the transcript, and look for a warning from Claude Code
   after the eighth wake in a row.
7. **What it costs.** A turn of tool calls with no delivery adds no line to the log and
   leaves the `hub/rearm` folder empty.
8. **After `Poll`** (only in a session that has `REPL` and `Poll`, and account memory). Ask for
   one turn: a script that runs `sleep 20`, a `Poll` for it, a script that runs `echo a`, then
   one that runs `sleep 90` with a `Poll` for it. Send one ask during the `sleep 20` and one
   during the `sleep 90`. The log has "delivered to trial-a", "armed for trial-a" (after the
   `Poll`; a file P is there), then "ended the listener (pid N) armed inside the turn, whose text
   may be withheld" and "armed for trial-a" (no file). Those two come after the `echo`, or
   already after the `sleep 20`, when the hook of that Bash call runs after the `Poll`'s. The
   second ask reaches the model whole, not as "mail waits", and nothing shows in the session
   when the listener is ended.

9. **A line said `--if-idle`.** First with the session idle:

   ```sh
   hub --as tester say trial-a "if-idle one" --if-idle
   ```

   The reply says "trial-a was shown it", and the session starts a turn with the line. Then ask
   for one turn of three separate Bash calls, each `sleep 20`, and send "if-idle two" the same
   way during the first. The reply says that trial-a is busy, and a file P is in
   `hub/rearm`. After that `sleep` the log says "ended the listener (pid N) that waited while its
   session was in a turn" and "delivered to trial-a", and the line reaches the model inside the
   turn. Then, while the session waits for you to answer a question or a permission prompt,
   send "if-idle three": the reply says that a question is open, nothing shows in the session,
   and the line comes along with the next ask. `hub status ID` says for each line why it waits, or
   when it was shown.
10. **`--if-idle` while a subagent works in the background.** Have the session start a subagent
   in the background that runs `sleep 90`, and end its turn. Look at `status` in
   `~/.claude/sessions/P.json`: it says "busy" until the subagent is done (seen in 2.1.358), though
   the session's own turn has ended. Then send "if-idle four": the reply says that trial-a is busy,
   and the session is woken with the line only after the subagent is done. If the file says "idle"
   meanwhile, the session is woken while the subagent works: worth writing down.

Afterwards, `hub stats --full` has "Late Pickup By Kind Of Session": how many requests were
taken, how many of those late, and how many of the late ones while the callee was busy on the
hub. The legend says how many minutes count as late. With the entries in, late requests
to Claude Code sessions that were busy in a long turn become rare.

**Esc during a tool call** does not end a listener armed after an earlier one (seen once, in
Claude Code 2.1.358, during a `sleep 60`): what is sent afterwards reaches the session once. To
see it yourself, start `sleep 60` after a re-arm is logged, press Esc during it, and look at
`hub agents` and the log.

One thing nobody knows yet; what you see is worth writing down:
- **A Claude Code older than 2.1.139 with all four entries.** What it does with an entry that
  has `args` is not known: it may run `hub` alone, which prints its help and exits 0, or not
  load the settings file at all. Setup does not write them for such a version. Try it only
  with a throwaway `CLAUDE_CONFIG_DIR`.
