defmodule Hub.Supervisor do
  @moduledoc """
  The hub's own process tree, started by its host application as one child: presence,
  async dispatch tasks, socket connections, the socket listener, the sweeper and (when
  configured) Rex peering. Nothing here depends on the host's scheduler: the hub drives its
  own retries, hand-backs and expiry.

  The host must start this tree before Oban: on the first start in a VM it reconciles hub
  jobs a dead hub left `executing`, which is safe only while no Oban queue runs them. It
  does so only once `Hub.Socket` listens: a second hub started while one runs (two starts in
  the same moment get past the host's early probe) fails at the listen and never reaches the
  reconcile, so it cannot fail the live hub's running turns.
  Known limit: if that reconcile fails (it is logged), it is retried on the next start of
  this tree, and that start may be a restart while Oban runs, when an `executing` hub job
  can be live. It then fails that job's call (request) or hands its answer back again.
  """
  use Supervisor
  require Logger

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    # before the socket opens: every welcome says which build is running
    Hub.Build.remember()
    sweep = Keyword.get(Hub.config(), :sweep, [])

    # Calls a dispatcher in this BEAM is working on (see `Hub.dispatch/2`). Owned by this
    # supervisor, so it lives as long as the tree.
    if :ets.whereis(Hub.Leases) == :undefined,
      do: :ets.new(Hub.Leases, [:named_table, :public, :set])

    # each agent process's current session number (`Hub.Numbers`), for as long as the tree
    Hub.Numbers.create_table()
    # when each session's waits began and ended (`Hub.Presence.listened/2`)
    Hub.Presence.create_listened_table()
    # how often each name was taken again (`Hub.Stats.reclaim_logged/2`)
    Hub.Stats.create_table()

    children =
      [
        Hub.Presence,
        # how often other names have woken each listening session (in memory)
        Hub.WakeCap,
        Hub.Timeline,
        {Task.Supervisor, name: Hub.TaskSup},
        # answers an `ask` to several holds until its result is shown (`Hub.held_answer?/1`)
        {Registry, keys: :unique, name: Hub.HeldAnswers},
        {DynamicSupervisor, name: Hub.ConnSup, strategy: :one_for_one},
        Hub.Socket,
        # only now that the socket is this hub's
        %{id: :reconcile, start: {__MODULE__, :reconcile, []}, restart: :temporary},
        Hub.Slack,
        # watches for another build installed under a release hub; nothing otherwise
        Hub.Upgrade
      ] ++
        if(Keyword.get(sweep, :enabled, true), do: [{Hub.Sweeper, sweep}], else: []) ++
        if(Hub.Peers.enabled?(), do: [Hub.Peers], else: [])

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc false
  # A child that does its work while the tree starts and then is not a process.
  def reconcile do
    reconcile_once()
    :ignore
  end

  # Hub jobs a dead hub left `executing`, once per VM and before the host starts Oban (this
  # tree is started first): a restart of this tree while Oban runs must not touch live jobs.
  # Marked done only once it succeeded: a failure (SQLite busy) is tried on the next start.
  defp reconcile_once do
    if Keyword.get(Hub.config(), :reconcile_on_boot, true) and
         not :persistent_term.get({Hub, :reconciled}, false) do
      try do
        for runtime <- Hub.Orphans.thread_runtimes() do
          n = Hub.ThreadTurn.reconcile_orphans(runtime)

          if n > 0,
            do:
              Logger.warning("hub: #{n} orphaned #{runtime.label()} turn job(s) reconciled",
                plain: true
              )
        end

        :persistent_term.put({Hub, :reconciled}, true)
      rescue
        e -> Logger.error("hub reconcile failed: " <> Exception.message(e))
      catch
        # a child of this tree now: an exit (a database timeout) is logged, not a failed start
        :exit, why -> Logger.error("hub reconcile failed: " <> inspect(why))
      end
    end
  end
end

defmodule Hub.Sweeper do
  @moduledoc """
  Runs `Hub.sweep/2` on a timer (`sweep: [interval_ms: 15_000]`): expire overdue calls,
  retry due deliveries and hand-backs. Releasing lines bound to absent sessions and checking
  pre-start bindings wait a minute for clients to reconnect. Before each pass it reconciles thread turn jobs
  (Amp, Codex) orphaned while the hub kept running (`Hub.Orphans.sweep_thread_turns/2`), so the same tick
  delivers their answers. A failing step is logged and retried on the next tick; it never
  takes anything else down with it.

  A pass of the calls' sweep that takes longer than its interval logs one warning with how long
  it took and how many items it offered (`Hub.Presence.offered/0`), at most one a minute: the
  hub's retries and repeated notices were late by about that long (whose, it does not know).

  10 minutes after its start and once a day (`:prune_endpoints_ms`) it forgets the folder names of
  sessions not seen for 90 days (`Hub.prune_endpoints/0`, `Hub.prune_after_days/0`) and removes
  the lock files of listeners that have ended (`Hub.ListenLocks`).

  Every `:numbers_sweep_ms` (one minute; 0 or false: never) it also checks the agent
  processes that have a session number and no connection (`Hub.Numbers.sweep/0`), in a task:
  the `ps` it makes per process never holds up the calls' sweep, and a tick while the last
  check still runs starts none. The same task tells the callers of requests bound to no
  session whose folder name nothing holds now (`Hub.tell_unheld/0`, one `ps` per name,
  at most 50 names a run). It also checks up to 200 bound requests from before startup
  against one process snapshot (`Hub.recover_sessions/2`). With no number held and no
  requests of either kind it starts nothing. A
  check still running after 3 intervals (a `ps` that hangs) is killed and logged, and the
  next tick starts a fresh one; the hung `ps` itself may stay (its port closes with the task, nothing reaps it).
  A check killed in a hung `ps` loses nothing: the entry is forgotten only after its `ps`.
  One killed between forgetting an entry and putting it back (a slow check, not a hung one)
  can lose that one entry.
  """
  use GenServer
  require Logger

  # the first prune after a start: sessions of a restart attach again first
  @prune_first_ms 10 * 60 * 1000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, 15_000)
    Process.send_after(self(), :sweep, interval)

    # A saved line may already be old enough to release, but session numbers start empty.
    free_after = System.monotonic_time(:millisecond) + Keyword.get(opts, :reconnect_ms, 60_000)

    sweep = fn ->
      Hub.sweep(DateTime.utc_now(), settled: System.monotonic_time(:millisecond) >= free_after)
    end

    numbers =
      Keyword.get_lazy(opts, :numbers_ms, fn ->
        Keyword.get(Hub.config(), :numbers_sweep_ms, 60_000)
      end)

    numbers = if is_integer(numbers) and numbers > 0, do: numbers
    if numbers, do: Process.send_after(self(), :numbers, numbers)
    started = DateTime.utc_now()

    # folder names unseen for a month (`Hub.prune_endpoints/0`): once the sessions of a
    # restart had time to attach again, then once a day (a test hook, not a setting)
    prune =
      Keyword.get_lazy(opts, :prune_ms, fn ->
        Keyword.get(Hub.config(), :prune_endpoints_ms, 86_400_000)
      end)

    if is_integer(prune) and prune > 0,
      do: Process.send_after(self(), {:prune, prune}, min(prune, @prune_first_ms))

    {:ok,
     %{
       interval: interval,
       # what a pass runs (tests: a slow one), and when the last slow pass was logged
       sweep_fun: Keyword.get(opts, :sweep_fun, sweep),
       slow_logged: nil,
       oban: Keyword.get(opts, :oban, Oban),
       orphans: %{},
       numbers: numbers,
       started: started,
       free_after: free_after,
       restart_cursor: 0,
       # the running check: `{monitor, pid, started at (monotonic ms)}`, or nil
       numbers_check: nil,
       # what a check runs (tests: one that never returns)
       numbers_fun:
         Keyword.get(opts, :numbers_fun, fn ->
           # a failed sweep of the numbers still tells (and is logged by `guarded/3`)
           try do
             Hub.Numbers.sweep()
           after
             Hub.tell_unheld()
             # what sessions' waits were, kept a day (`Hub.Presence.listened/2`)
             Hub.Presence.sweep_listened(86_400)
           end
         end)
     }}
  end

  @impl true
  def handle_info(:sweep, state) do
    orphans =
      guarded("orphan sweep", state.orphans, fn ->
        Hub.Orphans.sweep_thread_turns(state.orphans, state.oban)
      end)

    started = System.monotonic_time(:millisecond)
    Hub.Presence.offered()
    guarded("sweep", nil, state.sweep_fun)

    state =
      slow_line(state, System.monotonic_time(:millisecond) - started, Hub.Presence.offered())

    Process.send_after(self(), :sweep, state.interval)
    {:noreply, %{state | orphans: orphans}}
  end

  def handle_info(:numbers, %{numbers: ms} = state) when is_integer(ms) do
    Process.send_after(self(), :numbers, ms)

    case state.numbers_check do
      nil ->
        {:noreply, %{state | numbers_check: check_numbers(state)}}

      {_ref, pid, at} ->
        # its `:DOWN` clears the slot; the tick after that starts a fresh check
        if System.monotonic_time(:millisecond) - at >= 3 * ms do
          Logger.warning(
            "hub numbers sweep: a check running for #{3 * ms} ms or more is stopped " <>
              "(a `ps` that hangs may stay); the next tick starts another",
            plain: true
          )

          Process.exit(pid, :kill)
        end

        {:noreply, state}
    end
  end

  def handle_info({:prune, ms} = msg, state) do
    # in a task: it runs one `ps` per old row (`Hub.AgentProc.alive?/1`)
    Task.Supervisor.start_child(Hub.TaskSup, fn ->
      guarded("endpoint prune", nil, &Hub.prune_endpoints/0)
      guarded("listener lock prune", nil, &Hub.ListenLocks.prune/0)
    end)

    Process.send_after(self(), msg, ms)
    {:noreply, state}
  end

  def handle_info({:restart_cursor, cursor}, state),
    do: {:noreply, %{state | restart_cursor: cursor}}

  def handle_info({:DOWN, ref, :process, _, _}, %{numbers_check: {ref, _, _}} = state),
    do: {:noreply, %{state | numbers_check: nil}}

  def handle_info(_other, state), do: {:noreply, state}

  # the running check, or nil when there is nothing to check (or no task supervisor)
  defp check_numbers(%{numbers_fun: fun, started: started, restart_cursor: cursor} = state) do
    owner = self()
    settled = System.monotonic_time(:millisecond) >= state.free_after

    with true <-
           Hub.Numbers.any?() or Hub.unheld_calls?() or (settled and Hub.restart_calls?(started)),
         {:ok, pid} <-
           Task.Supervisor.start_child(Hub.TaskSup, fn ->
             guarded("numbers sweep", nil, fun)

             if settled do
               guarded("restart notices", nil, fn ->
                 send(owner, {:restart_cursor, Hub.recover_sessions(started, cursor)})
               end)
             end
           end) do
      {Process.monitor(pid), pid, System.monotonic_time(:millisecond)}
    else
      _ -> nil
    end
  rescue
    # the database, read here for `Hub.unheld_calls?/0`: the next tick tries again
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.warning("hub numbers sweep: not started: " <> Exception.message(e))
      nil
  catch
    :exit, _ -> nil
  end

  # A pass longer than its interval made the hub's retries and repeated notices late by about
  # that long. Whose they were, and why it was slow, it does not know. One line, at most one a
  # minute, so a stalled hub does not fill its log.
  defp slow_line(state, took, offered) do
    now = System.monotonic_time(:millisecond)

    if took > state.interval and (is_nil(state.slow_logged) or now - state.slow_logged >= 60_000) do
      Logger.warning(
        "hub: the sweep took #{took} ms (it runs every #{state.interval} ms) and offered " <>
          "#{offered} items: the hub's retries and repeated notices were late by about that long",
        plain: true
      )

      %{state | slow_logged: now}
    else
      state
    end
  end

  defp guarded(what, fallback, fun) do
    fun.()
  rescue
    e ->
      Logger.error("hub #{what} failed: " <> Exception.message(e))
      fallback
  catch
    :exit, reason ->
      Logger.error("hub #{what} exited: #{inspect(reason)}")
      fallback
  end
end
