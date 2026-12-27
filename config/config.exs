import Config

config :hub, ecto_repos: [Hub.Repo]

config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase
config :tzdata, :autoupdate, :disabled

config :hub, Hub.Repo,
  database: Path.expand("../var/hub_#{config_env()}.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal,
  busy_timeout: 10_000,
  # A busy pool makes a query wait instead of failing within a few seconds (DBConnection's
  # default), but not much longer than SQLite's own busy wait: a healthy connection is back
  # within that plus its work. The pool polls every queue_interval and drops checkouts older
  # than 2 x target once the previous poll saw a delay over target. Measured (calls 38, 40):
  # with every connection held, a queued query is dropped 10 to 15 s after it queued (20 to
  # 30 s with a 10 s interval); a 9.5 s stall drops nothing; under steady overload drops come
  # after about 10 s. The query timeout (30 s) counts queue, busy wait and work together, so
  # one database step takes at most 30 s, and its wait for a connection at most about 15 s.
  queue_target: 5_000,
  queue_interval: 2_500,
  timeout: 30_000,
  # BEGIN IMMEDIATE: a transaction takes the write lock up front, so "check for an active
  # run, then insert one" can't interleave with another writer (hub vs CLI).
  default_transaction_mode: :immediate

# Oban on SQLite (Lite engine). Deliberately NO Lifeline: OSS Lifeline rescues by time
# only and can duplicate a live thread turn. The hub's turn jobs are max_attempts: 1 and its
# boot reconcile owns orphan handling instead. Our own tables are the audit trail, so the
# pruner can clean Oban rows after 30 days.
config :hub, Oban,
  engine: Oban.Engines.Lite,
  repo: Hub.Repo,
  queues: [hub: 2],
  pruner: [max_age: {30, :days}]

config :hub,
  # :hub runs the hub and its queue. Mix tasks switch to :cli.
  role: :hub,
  amp_bin: "amp",
  codex_bin: "codex",
  # the hub's log file (`Hub.LogFile`)
  log_dir: Path.expand("../var/logs", __DIR__),
  hub_socket: Path.expand("../var/hub.sock", __DIR__)

# The hub (switchboard, lib/hub): agent-to-agent calls between attached sessions (bin/hub),
# Amp and Codex threads and other machines' hubs, in one SQLite file (hub_* tables).
config :hub, :hub,
  repo: Hub.Repo,
  max_hops: 3,
  call_ttl_s: 86_400,
  # Whether idle Claude Code sessions are reminded, once per request, of what they took and left
  # open, where nobody chose with `hub listen reminders on|off` (`Hub.idle_reminders/0`).
  idle_reminders: false,
  # A call to a session still not delivered after this long: its caller gets one
  # `undelivered` event (the call stays open).
  undelivered_after_s: 300,
  # Still not delivered this long after it was asked: its caller is told a second time (the
  # same `undelivered` event, with the callee's state now).
  undelivered_again_after_s: 7_200,
  # Still not delivered this long before its deadline: its caller is told a last time, for a
  # call whose deadline is more than `undelivered_last_min_life_s` after its ask.
  undelivered_last_before_s: 3_600,
  undelivered_last_min_life_s: 14_400,
  # Timed tries of a request nobody takes double from 10 s up to this; while something
  # listens for the name, 10 min at most for the first `listening_retry_short_s` after the ask.
  # An attach, a listener or an `inbox` of the callee still delivers at once.
  request_retry_cap_s: 3_600,
  listening_retry_short_s: 7_200,
  max_open_calls: 20,
  # The hub's own timer: expire overdue calls, retry deliveries and hand-backs.
  sweep: [enabled: true, interval_ms: 15_000],
  # With that timer, how often the agent processes that hold a session number and have no
  # connection are checked for an end no closing connection showed (`Hub.Numbers.sweep/0`);
  # 0: never.
  numbers_sweep_ms: 60_000,
  # Cross-machine via Rex, internal network only (see Hub.Peers). Off until configured, e.g.
  # rex: [enabled: true, endpoint: "unix:///Users/…/Library/Application Support/rex/server.sock"],
  # peers: [%{host: "air", rex: "https://air-rex.<tailnet>.ts.net", allow: %{"node" => "air"}}]
  #   `allow` binds the peer's host to the Rex principal it must arrive as; without it the
  #   peer can be called but cannot send to us. Hubs never relay.
  rex: [enabled: false],
  peers: []

config :logger, :default_formatter, format: "$time [$level] $message\n"

import_config "#{config_env()}.exs"
