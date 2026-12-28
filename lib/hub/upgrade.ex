defmodule Hub.Upgrade do
  @moduledoc """
  Notices that another build was installed under the hub (`brew upgrade`, a repointed
  `current`) and gets the new one running, with nobody doing anything.

  It watches `$HUB_STABLE_ROOT/BUILD`, the version-free root of the install, every 30 s and
  compares it with the build this hub started as (`Hub.Build`). The root is trusted only when
  it was the running release at start; otherwise (a checkout, a release started from
  elsewhere) nothing is watched.

  When the installed build differs:

  1. Once two checks in a row read the same new build, one log line names it. From then on
     the hub starts no new callee turn (Codex, Amp): every Oban queue is paused, because the
     files a new turn needs may be gone.
     Their jobs stay queued, and calls that arrive meanwhile are recorded and queued as usual.
     The running build back in BUILD (a rollback) resumes the queues.
  2. Once nothing it started is still running, the hub stops in an orderly way with exit
     status 75 (`System.stop/1`): the start wrapper (which sets `HUB_RESTARTABLE=1`) then
     starts the installed version, which runs what was queued. The new hub compares against
     its own build, so it does not stop again.
     Not without room for the copy of the ledger that a build with new migrations makes first
     (`Hub.Upgrade.Room`): it would refuse to start. This hub then stays up, says so at most
     hourly, and looks again at each check.
  3. Without `HUB_RESTARTABLE=1`, it says instead that a restart is needed, at most hourly.
     A turn still running after 15 minutes is not killed: the hub says what it waits for, at
     most hourly, and stops once it ends.

  `HUB_AUTO_RESTART=0` turns all of it off except the hourly line: queues keep running and
  the hub stays up.

  What it knows is published for `welcome` (`status/0`): the build BUILD names, whether this
  hub restarts onto it by itself, and how many turns it waits for. A client of the new build
  then says the hub is on its way rather than asking for a restart.
  """
  use GenServer
  require Logger

  @status_key {__MODULE__, :status}
  @interval 30_000
  @wait_limit 15 * 60_000
  @repeat 60 * 60_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc false
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  For `welcome` (`"upgrade"`): `%{"installed" => build | nil, "restarts" => "itself" |
  "by_hand"}`, with `"waiting_for"` (turns still running, 0 once none is) from the first count
  of the turns on a held hub, and `"needs_room"` (`%{"needs_mb" => n, "has_mb" => n}`) while
  the disk has no room for the copy of the ledger the build makes first; `nil`
  when nothing is watched (a checkout, a release started from elsewhere): no stable root, no
  restart by itself. `:hub, upgrade_status:` in config overrides it, for tests.
  """
  def status(key \\ @status_key),
    do: Keyword.get_lazy(Hub.config(), :upgrade_status, fn -> :persistent_term.get(key, nil) end)

  @impl true
  def init(opts) do
    opts = Keyword.merge(Hub.config()[:upgrade] || [], opts)
    stable = Keyword.get_lazy(opts, :stable_root, fn -> System.get_env("HUB_STABLE_ROOT") end)

    root = Keyword.get_lazy(opts, :root, &Hub.Endpoint.release_root/0)

    if stable not in [nil, ""] and root != nil and same_dir?(stable, root) do
      state = %{
        stable: stable,
        running: Keyword.get_lazy(opts, :build, &Hub.Build.current/0),
        interval: opts[:interval_ms] || @interval,
        wait_limit: opts[:wait_limit_ms] || @wait_limit,
        repeat: opts[:repeat_ms] || @repeat,
        restartable?:
          Keyword.get_lazy(opts, :restartable, fn ->
            System.get_env("HUB_RESTARTABLE") == "1"
          end),
        auto?: Keyword.get_lazy(opts, :auto, fn -> System.get_env("HUB_AUTO_RESTART") != "0" end),
        hold: opts[:hold] || (&hold_queues/0),
        busy: opts[:busy] || (&running_jobs/0),
        resume: opts[:resume] || (&resume_queues/0),
        room: opts[:room] || fn -> Hub.Upgrade.Room.check(stable) end,
        stop: opts[:stop] || fn -> System.stop(75) end,
        candidate: nil,
        installed: nil,
        held?: false,
        since: nil,
        said: nil,
        stopping?: false,
        status_key: opts[:status_key] || @status_key,
        build_read: nil,
        waiting: nil,
        short: nil,
        published: nil
      }

      # noted for clients only: a new build is still judged by two checks in a row
      state = publish(%{state | build_read: read_file(state)})
      schedule(state)
      {:ok, state}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:check, state) do
    state = state |> read_build() |> act() |> publish()
    schedule(state)
    {:noreply, state}
  end

  defp schedule(state), do: Process.send_after(self(), :check, state.interval)

  # BUILD is read on every check. A build counts as installed once two reads in a row agree
  # (a file being replaced is not acted on); unreadable or empty means "look again later".
  # The running build back in place (a rollback) undoes the hold.
  defp read_build(state) do
    case read_file(state) do
      nil ->
        state

      build ->
        state = %{state | build_read: build}

        cond do
          build == state.running -> back(state)
          build == state.installed -> state
          build == state.candidate -> seen(state, build)
          true -> %{state | candidate: build}
        end
    end
  end

  defp read_file(state) do
    case File.read(Path.join(state.stable, "BUILD")) do
      {:ok, text} -> if (build = String.trim(text)) != "", do: build
      {:error, _} -> nil
    end
  end

  defp back(%{installed: nil} = state), do: %{state | candidate: nil}

  defp back(state) do
    if state.held?, do: guarded(state.resume)
    Logger.info("hub: #{state.running} is installed again; callee turns run again")

    %{
      state
      | candidate: nil,
        installed: nil,
        held?: false,
        since: nil,
        said: nil,
        waiting: nil,
        short: nil
    }
  end

  defp seen(state, build) do
    Logger.info(
      "hub: #{build} is installed; this hub runs #{state.running}" <>
        if(state.auto?,
          do: ". New callee turns wait, queued, until the installed build runs",
          else: ""
        )
    )

    %{state | candidate: nil, installed: build, since: now()}
  end

  defp act(%{installed: nil} = state), do: state
  defp act(%{stopping?: true} = state), do: state
  defp act(%{auto?: false} = state), do: say(state, restart_line(state))

  # Held first; what runs is counted from the next check on (a pause reaches each queue
  # asynchronously). A hold that fails (Oban not up) is tried again next time.
  defp act(%{held?: false} = state),
    do: %{state | held?: guarded(state.hold) != :error}

  defp act(state) do
    case guarded(state.busy) do
      :error ->
        state

      n ->
        waited(%{state | waiting: n}, n)
    end
  end

  defp waited(state, n) do
    case n do
      0 when state.restartable? ->
        case guarded(state.room) do
          {:short, short} -> no_room(state, short)
          _ -> stop(%{state | short: nil})
        end

      0 ->
        say(state, restart_line(state))

      n ->
        if now() - state.since >= state.wait_limit,
          do:
            say(
              state,
              "hub: #{n} turn(s) started before #{state.installed} was installed are still " <>
                "running; nothing is killed, the hub restarts when they end"
            ),
          else: state
    end
  end

  defp stop(state) do
    Logger.info("hub: nothing is running; stopping so that #{state.installed} starts (exit 75)")
    state.stop.()
    %{state | stopping?: true}
  end

  # said at once the first time, whatever was said before
  defp no_room(state, %{db: db, needs: needs, has: has} = short) do
    say(
      %{state | short: short, said: if(state.short, do: state.said)},
      "hub: #{state.installed} is installed, but it copies the ledger before it migrates it, and " <>
        "the disk has no room for that: it needs up to #{needs} MB beside #{db}, and #{has} MB are " <>
        "free. This hub, #{state.running}, stays up and restarts onto it once there is room; " <>
        "callee turns wait queued until then"
    )
  end

  # Only a change is written: every write of a persistent term costs a global GC. Never
  # erased: a restart under the supervisor writes it again in init (nothing published yet),
  # and the hub's own restart onto a new build ends the VM with it.
  defp publish(%{status_key: key} = state) do
    status =
      put_waiting(
        %{
          "installed" => state.build_read,
          "restarts" => if(state.auto? and state.restartable?, do: "itself", else: "by_hand")
        },
        state.waiting
      )
      |> put_short(state.short)

    if status != state.published, do: :persistent_term.put(key, status)
    %{state | published: status}
  end

  defp put_waiting(status, nil), do: status
  defp put_waiting(status, n), do: Map.put(status, "waiting_for", n)

  defp put_short(status, nil), do: status

  defp put_short(status, short),
    do: Map.put(status, "needs_room", %{"needs_mb" => short.needs, "has_mb" => short.has})

  defp guarded(fun) do
    fun.()
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp restart_line(state),
    do:
      "hub: #{state.installed} is installed, but this hub still runs #{state.running}: " <>
        "restart it to run the new version" <>
        if(state.auto?, do: " (callee turns wait queued until then)", else: "")

  # At most once per `repeat`.
  defp say(%{said: said} = state, line) do
    if said == nil or now() - said >= state.repeat do
      Logger.warning(line)
      %{state | said: now()}
    else
      state
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp same_dir?(a, b) do
    with {:ok, sa} <- File.stat(a), {:ok, sb} <- File.stat(b) do
      {sa.major_device, sa.minor_device, sa.inode} == {sb.major_device, sb.minor_device, sb.inode}
    else
      _ -> false
    end
  end

  defp hold_queues, do: Oban.pause_all_queues(Oban)
  defp resume_queues, do: Oban.resume_all_queues(Oban)

  # Jobs this node is executing, over every queue (paused queues still report them).
  defp running_jobs do
    Oban |> Oban.check_all_queues() |> Enum.map(&length(&1.running)) |> Enum.sum()
  end
end
