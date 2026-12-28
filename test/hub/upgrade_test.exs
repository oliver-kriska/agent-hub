defmodule Hub.UpgradeTest do
  # Hub.Upgrade with its effects (hold the queues, count running turns, stop) replaced by
  # messages to the test; checks are driven by hand (`:check`), the interval never fires.
  # Its info lines are what these tests read, and the suite logs warnings and up: the level
  # is global, so not async.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  setup do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  @running "agent-hub 0.1.0-pre.8 (commit aaaaaaa)"
  @installed "agent-hub 0.1.0-pre.9 (commit bbbbbbb)"

  # A release root with BUILD, and a version-free link to it (opt/agent-hub/libexec, `current`).
  defp install(dir, build) do
    root = Path.join(dir, "agent-hub-1")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "BUILD"), build <> "\n")
    stable = Path.join(dir, "current")
    File.ln_s!(root, stable)
    {root, stable}
  end

  defp watcher(root, stable, opts \\ []) do
    test = self()
    busy = :counters.new(1, [])
    :counters.put(busy, 1, Keyword.get(opts, :busy, 0))

    {:ok, pid} =
      Hub.Upgrade.start_link(
        Keyword.merge(
          [
            name: nil,
            root: root,
            stable_root: stable,
            build: @running,
            interval_ms: 3_600_000,
            restartable: true,
            auto: true,
            hold: fn -> send(test, :held) end,
            resume: fn -> send(test, :resumed) end,
            busy: fn -> :counters.get(busy, 1) end,
            stop: fn -> send(test, :stopped) end,
            # its own: the default one is what welcomes read
            status_key: status_key()
          ],
          Keyword.drop(opts, [:busy])
        )
      )

    {pid, busy}
  end

  # A key of the test's own, erased when it ends
  defp status_key do
    key = {__MODULE__, make_ref()}
    on_exit(fn -> :persistent_term.erase(key) end)
    key
  end

  # What it publishes for welcomes
  defp status(pid), do: Hub.Upgrade.status(:sys.get_state(pid).status_key)

  # One check, run to the end (the call returns after the :check message was handled).
  defp check(pid) do
    send(pid, :check)
    :sys.get_state(pid)
  end

  # A new build counts once two checks in a row read it; the second also holds the queues.
  defp seen(pid) do
    check(pid)
    check(pid)
  end

  test "watches nothing without a version-free root that is the running release", %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    assert Hub.Upgrade.start_link(name: nil, root: root, stable_root: nil) == :ignore
    assert Hub.Upgrade.start_link(name: nil, root: nil, stable_root: stable) == :ignore
    other = Path.join(dir, "other")
    File.mkdir_p!(other)
    assert Hub.Upgrade.start_link(name: nil, root: root, stable_root: other) == :ignore
  end

  test "the same build installed: nothing happens", %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, _} = watcher(root, stable)
    refute capture_log(fn -> seen(pid) end) =~ "hub:"
    refute_received :held
    refute_received :stopped
  end

  test "another build: seen on the second read, queues held, a stop with 75 once nothing runs, once",
       %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, busy} = watcher(root, stable, busy: 2)
    File.write!(Path.join(root, "BUILD"), @installed <> "\n")

    # one read is not enough: a BUILD being replaced is not acted on
    refute capture_log(fn -> check(pid) end) =~ "installed"
    refute_received :held

    log = capture_log(fn -> check(pid) end)
    assert log =~ "#{@installed} is installed; this hub runs #{@running}"
    assert log =~ "New callee turns wait, queued"
    assert_received :held
    refute_received :stopped

    # turns still running: waiting, no stop, no more holding
    refute capture_log(fn -> check(pid) end) =~ "hub:"
    refute_received :held
    refute_received :stopped

    :counters.put(busy, 1, 0)
    assert capture_log(fn -> check(pid) end) =~ "stopping so that #{@installed} starts (exit 75)"
    assert_received :stopped
    check(pid)
    refute_received :stopped
  end

  test "no room for the copy of the ledger: the hub stays up, says so, and stops once there is room",
       %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    room = start_supervised!({Agent, fn -> {:short, %{db: "/d/hub.db", needs: 60, has: 12}} end})

    {pid, busy} =
      watcher(root, stable, busy: 1, wait_limit_ms: 0, room: fn -> Agent.get(room, & &1) end)

    File.write!(Path.join(root, "BUILD"), @installed <> "\n")
    seen(pid)
    # turns first: the room is of no interest yet
    assert capture_log(fn -> check(pid) end) =~ "1 turn(s) started before"
    refute Map.has_key?(status(pid), "needs_room")

    # said at once, though another line was said just now
    :counters.put(busy, 1, 0)
    log = capture_log(fn -> check(pid) end)

    assert log =~
             "hub: #{@installed} is installed, but it copies the ledger before it migrates it, " <>
               "and the disk has no room for that: it needs up to 60 MB beside /d/hub.db, and " <>
               "12 MB are free. This hub, #{@running}, stays up and restarts onto it once there " <>
               "is room; callee turns wait queued until then"

    assert status(pid)["needs_room"] == %{"needs_mb" => 60, "has_mb" => 12}

    # then at most hourly, with the room of now for clients
    Agent.update(room, fn _ -> {:short, %{db: "/d/hub.db", needs: 60, has: 30}} end)
    refute capture_log(fn -> check(pid) end) =~ "hub:"
    assert status(pid)["needs_room"]["has_mb"] == 30
    refute_received :stopped
    refute_received :resumed

    Agent.update(room, fn _ -> :ok end)
    assert capture_log(fn -> check(pid) end) =~ "stopping so that #{@installed} starts (exit 75)"
    assert_received :stopped
    refute Map.has_key?(status(pid), "needs_room")
  end

  test "a look at the room that fails stops nothing: the installed build looks itself",
       %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    test = self()

    {pid, _} =
      watcher(root, stable,
        room: fn ->
          send(test, :looked)
          raise "no df"
        end
      )

    File.write!(Path.join(root, "BUILD"), @installed <> "\n")
    seen(pid)
    check(pid)
    assert_received :looked
    assert_received :stopped
  end

  test "no room, then the running build back: the queues run again, nothing more is said of it",
       %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    short = {:short, %{db: "/d/hub.db", needs: 60, has: 12}}
    {pid, _} = watcher(root, stable, room: fn -> short end)
    File.write!(Path.join(root, "BUILD"), @installed <> "\n")
    seen(pid)
    check(pid)
    File.write!(Path.join(root, "BUILD"), @running <> "\n")
    check(pid)
    assert_received :resumed
    assert status(pid) == %{"installed" => @running, "restarts" => "itself"}
  end

  test "a changing BUILD is read again until two reads agree", %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, _} = watcher(root, stable)
    File.write!(Path.join(root, "BUILD"), "agent-hub 0.1.0-pre")
    check(pid)
    File.write!(Path.join(root, "BUILD"), @installed)
    check(pid)
    refute_received :held
    check(pid)
    assert_received :held
    assert :sys.get_state(pid).installed == @installed
  end

  test "an unreadable or empty BUILD (an upgrade half done) is checked again later",
       %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, _} = watcher(root, stable)
    File.rm!(Path.join(root, "BUILD"))
    refute capture_log(fn -> seen(pid) end) =~ "hub:"
    File.write!(Path.join(root, "BUILD"), "\n")
    seen(pid)
    refute_received :held
    File.write!(Path.join(root, "BUILD"), @installed)
    seen(pid)
    assert_received :held
    check(pid)
    assert_received :stopped
  end

  test "the running build back in BUILD (a rollback) resumes the queues", %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, _} = watcher(root, stable, busy: 1)
    File.write!(Path.join(root, "BUILD"), @installed)
    seen(pid)
    assert_received :held

    File.write!(Path.join(root, "BUILD"), @running)
    assert capture_log(fn -> check(pid) end) =~ "#{@running} is installed again"
    assert_received :resumed
    assert %{installed: nil, held?: false} = :sys.get_state(pid)
    check(pid)
    refute_received :resumed
  end

  test "a hold or a count that fails (Oban not up) is tried again, the watcher stays",
       %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    test = self()
    tries = :counters.new(1, [])

    hold = fn ->
      :counters.add(tries, 1, 1)
      if :counters.get(tries, 1) == 1, do: exit(:noproc), else: send(test, :held)
    end

    {pid, _} = watcher(root, stable, hold: hold)
    File.write!(Path.join(root, "BUILD"), @installed)
    seen(pid)
    refute_received :held
    assert %{held?: false} = :sys.get_state(pid)
    check(pid)
    assert_received :held
    refute_received :stopped
    check(pid)
    assert_received :stopped
  end

  test "not restartable: held, and a restart line at most once per period", %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, _} = watcher(root, stable, restartable: false, repeat_ms: 3_600_000)
    File.write!(Path.join(root, "BUILD"), @installed)
    seen(pid)
    assert_received :held

    assert capture_log(fn -> check(pid) end) =~
             "#{@installed} is installed, but this hub still runs #{@running}: restart it"

    refute capture_log(fn -> check(pid) end) =~ "restart it"
    refute_received :stopped
  end

  test "the restart line comes again once the period is over", %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, _} = watcher(root, stable, restartable: false, repeat_ms: 0)
    File.write!(Path.join(root, "BUILD"), @installed)
    seen(pid)
    assert capture_log(fn -> check(pid) end) =~ "restart it"
    assert capture_log(fn -> check(pid) end) =~ "restart it"
  end

  test "HUB_AUTO_RESTART=0: no hold, no stop, only the line", %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, _} = watcher(root, stable, auto: false)
    File.write!(Path.join(root, "BUILD"), @installed)
    log = capture_log(fn -> seen(pid) end)
    assert log =~ "restart it to run the new version"
    refute log =~ "New callee turns wait"
    refute_received :held
    refute_received :stopped
  end

  test "a turn running past the limit is waited for, never killed, and said", %{tmp_dir: dir} do
    {root, stable} = install(dir, @running)
    {pid, busy} = watcher(root, stable, busy: 1, wait_limit_ms: 0, repeat_ms: 3_600_000)
    File.write!(Path.join(root, "BUILD"), @installed)
    seen(pid)

    assert capture_log(fn -> check(pid) end) =~ "1 turn(s) started before #{@installed}"
    refute capture_log(fn -> check(pid) end) =~ "turn(s) started"
    refute_received :stopped
    :counters.put(busy, 1, 0)
    check(pid)
    assert_received :stopped
  end

  describe "what it publishes for welcomes" do
    test "from the start: what BUILD says, and that this hub restarts by itself",
         %{tmp_dir: dir} do
      default = :persistent_term.get({Hub.Upgrade, :status}, :none)
      {root, stable} = install(dir, @running)
      {pid, busy} = watcher(root, stable, busy: 2)
      assert status(pid) == %{"installed" => @running, "restarts" => "itself"}

      # the new build at once (clients of it are told the hub is on its way), the turns it
      # waits for once it holds, and 0 when it stops
      File.write!(Path.join(root, "BUILD"), @installed)
      check(pid)
      assert status(pid) == %{"installed" => @installed, "restarts" => "itself"}
      # held on the second read; the turns counted from the next check
      check(pid)
      refute Map.has_key?(status(pid), "waiting_for")
      check(pid)
      assert status(pid)["waiting_for"] == 2
      :counters.put(busy, 1, 0)
      check(pid)
      assert_received :stopped
      assert status(pid)["waiting_for"] == 0

      # the default key is untouched
      assert :persistent_term.get({Hub.Upgrade, :status}, :none) == default
    end

    test "by hand when it cannot restart itself (not restartable, or auto restart off)",
         %{tmp_dir: dir} do
      {root, stable} = install(dir, @running)
      {pid, _} = watcher(root, stable, restartable: false)
      assert status(pid)["restarts"] == "by_hand"
      GenServer.stop(pid)
      {pid, _} = watcher(root, stable, auto: false)
      assert status(pid)["restarts"] == "by_hand"
    end

    test "an unreadable BUILD: nothing installed said, and the last build read kept",
         %{tmp_dir: dir} do
      {root, stable} = install(dir, @running)
      File.rm!(Path.join(root, "BUILD"))
      {pid, _} = watcher(root, stable)
      assert status(pid) == %{"installed" => nil, "restarts" => "itself"}

      File.write!(Path.join(root, "BUILD"), @installed)
      check(pid)
      File.rm!(Path.join(root, "BUILD"))
      check(pid)
      assert status(pid)["installed"] == @installed
    end

    test "a rollback: the running build again, waiting no longer said", %{tmp_dir: dir} do
      {root, stable} = install(dir, @running)
      {pid, _} = watcher(root, stable, busy: 1)
      File.write!(Path.join(root, "BUILD"), @installed)
      seen(pid)
      check(pid)
      assert status(pid)["waiting_for"] == 1
      File.write!(Path.join(root, "BUILD"), @running)
      check(pid)
      assert status(pid) == %{"installed" => @running, "restarts" => "itself"}
    end

    test "nothing watched, nothing published", %{tmp_dir: dir} do
      {root, _} = install(dir, @running)
      key = status_key()

      assert Hub.Upgrade.start_link(name: nil, root: root, stable_root: nil, status_key: key) ==
               :ignore

      assert Hub.Upgrade.status(key) == nil
    end
  end
end
