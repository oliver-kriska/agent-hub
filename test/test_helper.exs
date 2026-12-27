# The suite runs hub clients; inside a Rex pane they would otherwise take that pane's name
# from rex-agents (HubRexName). Tests that want a pane set REX_BLOCK themselves.
System.delete_env("REX_BLOCK")
System.delete_env("REX_SERVER")
# Nor take a name from the folder for the agent that runs the suite (HubName): to the client,
# a turn the hub runs headless has no agent of its own. Tests that want an agent unset it.
System.put_env("HUB_HEADLESS_TURN", "1")
# CLAUDE_CONFIG_DIR may name the real folder: a client then takes one of the run's own
# (test/support/client_build.exs).
for var <- ~w(HUB_NAME CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID CLAUDE_CONFIG_DIR),
    do: System.delete_env(var)

# A BEAM the suite starts (`elixir hub.exs …` without bin/hub's ERL_CRASH_DUMP_SECONDS=0, a
# `mix run`) that dies writes erl_crash.dump into its working directory, for most the
# worktree: a hub client whose stderr reader has gone (its port closed in a test's teardown)
# dies at its next stderr line. There it would fail second_start_test and could hold a test
# name's secret. So every child dumps into a folder of this run's own, private, outside the
# worktree (a test that sets ERL_CRASH_DUMP itself keeps its value); one left at the end is
# named on stderr, for finding the test whose child died.
# A new folder (mkdir refuses one that exists, a link included), named not to be guessed.
dumps =
  Path.join(
    System.tmp_dir!(),
    "hub-test-dumps-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  )

File.mkdir!(dumps)
File.chmod!(dumps, 0o700)
System.put_env("ERL_CRASH_DUMP", Path.join(dumps, "erl_crash.dump"))

ExUnit.after_suite(fn _ ->
  if File.exists?(Path.join(dumps, "erl_crash.dump")),
    do:
      IO.puts(
        :stderr,
        "\na BEAM this run started died; its crash dump is kept in #{dumps} " <>
          "(yours alone; it can hold a test name's secret: remove it when done)"
      ),
    else: File.rm_rf(dumps)
end)

# The hub clients the tests start run the client script's modules compiled once, here, in a
# VM of its own (test/support/client_build.exs): compiling the script for each start was most
# of the suite's time. Tests that read or compile the script itself still use the file.
client = Path.join(Application.fetch_env!(:hub, :test_root), "client")
File.mkdir_p!(Path.join(client, "ebin"))

case System.cmd(
       "elixir",
       [
         Path.expand("support/client_build.exs", __DIR__),
         Path.expand("../priv/hub/hub.exs", __DIR__),
         Path.join(client, "ebin"),
         Path.join(client, "hub.exs")
       ],
       stderr_to_stdout: true
     ) do
  # it prints nothing when it works: anything else is a warning or an error, and stops the run
  {"", 0} -> :ok
  {out, _} -> raise "priv/hub/hub.exs did not compile cleanly (an error or a warning):\n" <> out
end

# assert_receive without a timeout of its own waits up to 1 s (ExUnit's default is 100 ms): on a
# loaded machine a message that comes after another process restarts or reconnects can take
# longer than 100 ms, and a passing assert_receive returns as soon as the message is there.
# refute_receive keeps its own 100 ms: a longer one would slow every test that passes.
# The ledger bench builds 50,000 calls: run it alone, `mix test --only ledger_bench`.
ExUnit.start(exclude: [:ledger_bench], assert_receive_timeout: 1_000)
# A separate writer cannot inherit a migration test's process-local dynamic repo.
# Hub.DataCase runs it only while a shared sandbox connection is available.
:ok = Supervisor.terminate_child(Hub.Supervisor, Hub.Timeline)
Ecto.Adapters.SQL.Sandbox.mode(Hub.Repo, :manual)
