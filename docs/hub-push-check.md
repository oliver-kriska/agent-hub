# The live check of `--push` in Claude Code

> For everyday sessions the route is the hub hooks, not `--push`: no flag and no dialog. Their
> check is `docs/hub-listen-check.md`. This page stays for the channel route. The socket
> below is a Homebrew install's; for another hub, name its socket.

`bin/hub mcp --push` delivers hub requests to a Claude Code session as channel events.
Until now only a test MCP client has driven it. A real session needs development channels,
and Claude Code shows a consent dialog for them on every launch. That dialog is yours alone:
no agent may accept it for you.

`script/hub-push-check.sh` starts that session for you:
- in `var/agent-sandbox`;
- as your normal Claude Code, with your own settings, MCP servers, hooks and permission mode,
  plus the hub as one more MCP server in push mode, from a temporary `--mcp-config` file. A
  check that passes only with everything else switched off would not tell you that push
  works in the sessions you use;
- with no Claude settings file written;
- attached to the hub you name, under a name used only for this check (`push-check` by
  default).

## Start it (you, in a pane of your own)

From a checkout, against the hub you run:

```sh
HUB_SOCKET="$HOME/Library/Application Support/agent-hub/hub.sock" script/hub-push-check.sh --dry-run
HUB_SOCKET="$HOME/Library/Application Support/agent-hub/hub.sock" script/hub-push-check.sh
```

- **The dry run** checks everything and stops before Claude starts. It checks that the client
  is there, that the socket is a socket, that the sandbox exists, that `claude` is on your
  PATH, that `push-check` is not online already, and that `~/.claude.json` and the
  `.mcp.json` files have no MCP server named `hub` (it would clash). A `local`-scope entry
  is not checked; if you use that scope, run `claude mcp get hub` first. Then it prints the configuration and the
  command line.
- **The second line** starts Claude:
  `claude --mcp-config FILE --dangerously-load-development-channels server:hub`.
- **What Claude may ask:**
  - Accept "Loading development channels" ("I am using this for local development").
  - If it asks whether to trust `var/agent-sandbox`, trusting it is your call. Claude Code
    remembers that choice in `~/.claude.json`; the script itself writes no settings.
  - The hub's tools are approved the way your settings say. If they ask, the first `answer`
    waits for you; approving it once is part of what your normal sessions would show. "Don't
    ask again" writes that rule into your settings, which is your choice.
  - Your permission mode, allow rules and hooks apply. A pushed request starts a turn that can
    do whatever they allow without asking. Keep the session idle between checklist rows, and
    exit it when you are done.
- **Another name:** pass it as the last argument. The source client needs the checkout's
  Erlang (mise), which is why the session starts inside the checkout.

## The checklist

The caller can be the manager session or any shell, as `CALLER`:
`$HUB --as CALLER …`, with `HUB_SOCKET` set to the same socket.

| # | who | does | passed when |
|---|---|---|---|
| 1 | caller | `agents` | `push-check` is listed, with `"harness":"claude"` and `"online":true`. |
| 2 | caller | `ask push-check "Answer with the word idle-ok."` while the session is idle (no `--wait`) | A `<channel source="hub" kind="request" call_id="N" from="CALLER" hop="1">` event appears (hop 1 from a shell caller) in the session without you typing. The session takes a turn by itself and calls `answer` with call id N. |
| 3 | caller | `status N`, or its waiter or `inbox` | The status is `answered`, with `"answer":"idle-ok"` and `"answer_from":"push-check"`. A caller waiting on `next` is woken with it. |
| 4 | you | give the session a long task, for example "run `sleep 90` in Bash, then say done" | (setup for row 5) |
| 5 | caller | while row 4 runs: `ask push-check "Answer with the word busy-ok."` | The event is shown during the turn or right after it ends. Either way it is answered without you typing. Note which one happened. |
| 6 | caller | `ask push-check "Wait two minutes, then answer late-ok."`, then once the event is shown, `cancel M` | A `kind="cancelled"` event for call M arrives ("withdrawn by its caller … no longer accepted"). A later `answer` from the session is refused with "call M is already cancelled". |
| 7 | manager | restart the live hub by its usual procedure, while the session is idle | During the gap, a hub tool call in the session says "the hub is not reachable … this call was not sent". Without touching the session, `agents` shows `push-check` online again within about 20 s of the hub being back. |
| 8 | caller | after row 7: `ask push-check "Answer with the word restart-ok."` | It arrives as an event and comes back answered, as in rows 2 and 3. |
| 9 | you | `/exit` | The script removes its temporary configuration. `hub agents --all` shows `push-check` offline. |

**Passed** means rows 1–3, 5, 6 and 8 hold.
- Row 5 passes either way. Record whether the event arrived during the turn or after it.
- If an event does not show up, look before you call it failed:
  - in the caller's `status N`: `delivered` means the hub handed it to the session;
  - in the session's transcript;
  - in `mix hub.call N` in the hub's checkout.

## Checked without the dialog (2026-11-16)

Checked:
- **Flags:** `--mcp-config` is in `claude --help` (2.1.325). `--dangerously-load-development-channels server:NAME` is not
  listed there.
- **The command line:** `--mcp-config` takes several values, so nothing that is not a flag may
  follow it.
- **The script against a scratch hub:**
  - each refusal (no socket, a bad name, a name already online);
  - the dry-run output;
  - the configuration is valid JSON, 0600, and removed when the script exits.
- **The configured MCP server, driven by a test client from inside the checkout:**
  - `initialize` returned `"experimental":{"claude/channel":{}}`;
  - `agents` showed it online;
  - a request came out as `notifications/claude/channel`, and its `answer` reached the caller;
  - a cancel came out as a `cancelled` event, and the answer after it was refused;
  - after the hub was stopped and started again, it was online 1 s after the hub was back,
    and the next request was delivered and answered.
- **Erlang:** run from `/tmp`, the source client fails with "No version is set for shim: erl".
  In `var/agent-sandbox`, mise resolves Erlang 29.0.5.

Not checked: anything inside a real Claude Code session, which is what this checklist is for.
