import Config

# Keep the Unix socket path short on macOS and give every test VM its own state.
test_root = Path.join("/tmp", "hub-test-#{System.pid()}")
File.mkdir_p!(test_root)
# the client trusts a socket only in directories others cannot change, whatever the umask
File.chmod!(test_root, 0o700)

# Register before ExUnit's exit hook, and also cover --no-start subprocesses.
System.at_exit(fn _ ->
  Application.stop(:hub)
  File.rm_rf!(test_root)
end)

config :hub, Hub.Repo,
  database: Path.join(test_root, "hub.db"),
  pool: Ecto.Adapters.SQL.Sandbox,
  # All DataCase tests share one connection per test and run synchronously. The
  # sandbox owner exits before its proxy finishes ROLLBACK. Reusing that connection
  # makes the next deferred BEGIN wait: otherwise its first read can turn into a
  # write while the old writer still holds the lock, bypassing busy_timeout.
  pool_size: 1

config :hub, Oban, testing: :manual

config :hub,
  slack_network: false,
  test_root: test_root,
  process_kill_grace: [term_ms: 100, kill_ms: 100],
  amp_bin: Path.expand("../test/support/fake_amp.sh", __DIR__),
  # no log file from the test VM's own start; Hub.LogFile's tests attach one in a tmp dir
  hub_log: false,
  log_dir: Path.join(test_root, "logs"),
  hub_socket: Path.join(test_root, "hub.sock")

config :logger, level: :warning

# Partitions side by side (`mix test --partitions N`, script/test-partitions.sh) would all write
# one `--failed` list, the last to end overwriting the others': each keeps its own.
if partition = System.get_env("MIX_TEST_PARTITION") do
  config :ex_unit,
    failures_manifest_path:
      Path.join(Mix.Project.manifest_path(), ".mix_test_failures.p#{partition}")
end

# Tests call Hub.sweep/1 themselves; a timer would race the SQL sandbox.
# A session's end is checked a moment after its last connection closes (`Hub.Numbers`); a test's
# connections close at its end, so the tests that need it turn it on.
config :hub, :hub,
  sweep: [enabled: false],
  # the wake cap is off here (tests reuse names within the hour): test/hub/wake_cap_test.exs
  # turns it on
  max_wakes_per_hour: 0,
  # a test's reminder does not wait for the one of the test before
  idle_reminder_gap_ms: 0,
  # a listener on a loaded machine still says what it saw before `say --if-idle` replies
  idle_told_ms: 15_000,
  reconcile_on_boot: false,
  tail_poll_ms: 100,
  gone_check_ms: false,
  # a session under a new name: its askers are told at once, not a minute later
  renamed_after_ms: 0
