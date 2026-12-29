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

## The first limit you may meet: open files

Each connection is one open file. The hub had about 58 more open for itself. A hub keeps the limit
it was started with, and macOS gives a login service 256 unless it is told otherwise
(`launchctl limit maxfiles` shows it; in a shell, `ulimit -n`). The runs with 20 and 60 sessions had
that limit. The run with 200 sessions needed 351 files and was given 4,096.

With 256 files, 200 sessions did not all get in. The hub wrote `hub accept failed: :emfile` to its
terminal log and kept running, trying again every 100 ms, and the next stand-ins got no connection.
That trial stopped there, before any message was sent.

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
