# How much one hub takes

One hub held 200 stand-in sessions and about 34 messages a second on one Mac, with a restart in
the middle. No message was lost and no request reached two sessions. This page says what was run,
the numbers, and what was not tried. The numbers are from one run of each size: read them as an
example, not as a promise.

## What was run

- Hub 0.1.22 for macOS arm64, from its release archive, in an empty data folder of its own.
- One Mac with an Apple M4 Pro (14 cores) and 64 GB of memory. The Mac had other work too.
- Stand-in sessions, not agents. They speak the clients' protocol to the hub over its socket and send
  each other requests, answers, notes, cancels and lines at a steady rate. About half keep a second
  connection open, as a session with a hook does.
- Half way through, the hub is stopped and started again, and every stand-in reconnects.
- The limit on wakes per hour was off. With its default of 30, the hub would hold back most of
  these messages.

Afterwards the trial compares the hub's ledger with what each stand-in sent and received.

## What held

In all four runs:

- Every request and line was in the ledger once, and every request ended: answered, cancelled or expired.
- No request was shown to two sessions.
- Every request that was delivered was shown, every line was shown, and every answer went to the
  session that asked.
- No process of the hub crashed, and it opened no network port.

A line goes to a name. If two sessions share it and both are listening, both can see the line.
If only one takes it, the hub does not replay it to the other when it listens later. The trial
counts the line as delivered as soon as either session sees it.

The hub delivers at least once, and a few items were shown twice to the same session: once by its
wait and once by its hook, or again after the restart. The table counts them.

| | 20 sessions | 60 sessions | 200 sessions | 60 sessions, longer |
|---|---|---|---|---|
| Length of the load | 3 min | 3 min | 3 min | 10 min |
| Connections, at one moment | 30 | 89 | 293 | 88 |
| Requests | 190 | 658 | 2,120 | 2,061 |
| Lines | 151 | 413 | 1,439 | 1,494 |
| Messages sent a second[^sent] | 3.3 | 10.5 | 33.6 | 10.0 |
| Delivery to a session that listens: median | 9 ms | 6 ms | 4 ms | 5 ms |
| the same: 95 of 100 within | 18 ms | 15 ms | 13 ms | 14 ms |
| the same: slowest | 27 ms | 400 ms | 352 ms | 407 ms |
| Restart: until the hub listens again | 0.9 s | 0.9 s | 0.9 s | 0.9 s |
| Restart: until every session is back | 2.1 s | 2.1 s | 4.1 s | 2.2 s |
| Hub memory, highest seen | 172 MB | 190 MB | 304 MB | 193 MB |
| Hub processor time, of one core | 9–10% | 19–22% | 52–59% | 17–18% |
| Files the hub had open, connections included | 88 | 147 | 351 | 146 |
| Data folder's ledger at the end | 5.1 MB | 7.4 MB | 14.9 MB | 14.5 MB |
| Items shown twice to one session | 0 | 4 | 8 | 4 |

[^sent]: Requests, lines, notes and answers, before the restart. The delivery times are from before
    the restart too. While the hub restarts, a message waits for it: the slowest took 4.4 seconds.

A session that only looks between its turns gets a message when it looks, so its times depend on
the session and are not in the table.

The trial samples the hub process's resident memory as reported by `ps` about once a second.
The table shows the highest sample. The drop in memory seen in two runs did not recur in a
follow-up run. Its cause is unknown.

## The first limit you may meet: open files

Each connection takes one open file. The hub had about 58 more open for itself. In the 0.1.22
trials the macOS login service's limit of 256 was enough for 20 and 60 sessions. With that limit,
200 sessions could not all connect. The run that finished used up to 351 files out of 4,096.

`hubd start` now tries to raise its own soft limit to 4,096 before the runtime starts. That leaves
room for bursts of connections well above the 351 measured here. It keeps a higher limit, stops
at the hard limit and starts with what it has if the change fails. This works the same in a
terminal, under Homebrew and in the Linux user service. The usual systemd defaults are 1,024
soft and 524,288 hard, so the unit needs no `LimitNOFILE` override.

Check `hub doctor` for the running hub's count and limit. `hub.open_files` warns at 80% so there
is still room to connect and check. If the hub runs out, a new connection may get no answer.
The hub writes the limit and connection count to `logs/hub.log` once and retries every 100 ms.
Close unused sessions, or give the hub a higher limit and restart it.

## What was not tried

- Several machines. Everything ran on one.
- Real agents, their hooks and their programs, which share the machine with the hub.
- Days of running. The longest load was 10 minutes.
- A full disk, or a data folder that is already large.
- More than 200 sessions, and how a hub at its file limit treats the sessions it already has.
- Linux, and a slower or smaller Mac.

## Run it yourself

From a checkout, with the archive of the release you want to measure:

```sh
script/load-trial.sh --sessions 60 --rate 6 --files 256 agent-hub-0.1.22-macos-arm64.tar.gz
```

It takes about five minutes. The hub runs in a temporary folder with its own socket, so your installed
hub is not touched. The last lines are the numbers above, and exit 0 means that every check held.
The other runs used `--sessions 20 --rate 2`, `--sessions 200 --rate 20 --files 4096`, and
`--sessions 60 --rate 6 --time 600 --files 256`, with the seeds 11, 12, 13 and 14 in the order of the
table. Another run chooses the same messages with the same `--seed`, but the timing is your machine's.
More about the trial is in [Developing agent-hub](developing.md#a-load-trial-of-the-hub).
