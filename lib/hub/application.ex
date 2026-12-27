defmodule Hub.Application do
  @moduledoc """
  Two roles:

    * `:hub` (`mix run --no-halt`, `iex -S mix`, a release's start): the Repo,
      `Hub.Supervisor` (presence, socket, dispatch, the hub's sweep with its orphaned-Amp-turn
      check and its boot reconcile) and Oban running the `:hub` queue (Amp and Codex thread
      turns).
    * `:cli` (mix tasks): Repo + an Oban instance that can only insert. It must never run
      queues (the CLI process would exit mid-turn).
  """
  use Application

  @impl true
  def start(_type, _args) do
    role = Application.get_env(:hub, :role, :hub)

    # A second hub start (by mistake) stops here, before it migrates, reconciles or remembers
    # anything: a live hub answers on the socket.
    # Only the early exit: two starts in the same moment both get past it, and the listen in
    # `Hub.Socket` decides; the loser has reconciled nothing (`Hub.Supervisor` reconciles once
    # the socket is its own) and ends with one line below. It may have migrated (a release of
    # a newer build) and opened the database by then: that window is left.
    if role == :hub, do: refuse_if_live()

    # The log also in a file in the data folder (`Hub.LogFile`): from here, so the migration's
    # lines are in it too, and only for the hub that runs (a second start has stopped above).
    if role == :hub, do: Hub.LogFile.attach()

    # A release hub migrates before anything uses the database. A checkout's `mix run` does
    # not: there the developer migrates (`mix ecto.migrate`), and a database migrated from one
    # branch would refuse to start on another.
    release_hub? = role == :hub and Hub.Release.root() != nil
    if release_hub?, do: migrate_or_refuse()

    # What `hub.setup` linked, kept current (new skills or plugin files of this build); off
    # the boot path, and a failure is a log line.
    # Only an installed release refreshes what hub.setup made: its links point at the stable
    # root, and a checkout's hub refreshing too would point them at the checkout and back.
    refresh = if release_hub?, do: [{Task, &Hub.Setup.refresh/0}], else: []

    # the hub's data is its user's alone (`Hub.PrivateData`), before the Repo opens it: a
    # release has migrated by now, a checkout's database was made by `mix ecto.create`, and
    # SQLite makes `-wal` and `-shm` with the database's own mode
    Hub.PrivateData.make_private()

    case Supervisor.start_link(children(role) ++ refresh,
           strategy: :one_for_one,
           name: Hub.Application.Supervisor
         ) do
      {:error, reason} = error ->
        if why = listen_refusal(reason), do: refuse(why)
        error

      # Hub.Socket listens in its init: with the tree up, the hub takes connections.
      started ->
        if release_hub? do
          Hub.Release.say_up()
          Hub.GarbledHome.say()
        end

        started
    end
  end

  # Before the tree ends: the last line of a hub that was asked to stop. A start in the log with
  # no such line before it follows a crash, a kill or a power loss.
  @impl true
  def prep_stop(state) do
    if Application.get_env(:hub, :role, :hub) == :hub and Hub.Release.root() != nil do
      Hub.Release.say_stopping()
      Hub.LogFile.flush()
    end

    state
  end

  defp refuse_if_live do
    with path when is_binary(path) <- Application.get_env(:hub, :hub_socket),
         why when is_binary(why) <- Hub.Socket.live(path) do
      refuse(why)
    end
  end

  # One line for the person starting the hub, no crash report and no dump.
  defp refuse(why) do
    IO.puts(:stderr, "hubd: not starting: " <> why)
    # the log file's buffered lines before the VM goes (the refusal itself is on stderr only)
    Hub.LogFile.flush()
    System.halt(1)
  end

  # The socket's own refusal, wherever it sits in a start failure.
  @doc false
  def listen_refusal({tag, why})
      when tag in [:listen_failed, :socket_path_too_long] and is_binary(why),
      do: why

  def listen_refusal(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.find_value(&listen_refusal/1)

  def listen_refusal(_), do: nil

  # A refusal is one line for the person starting the hub, not a crash report.
  defp migrate_or_refuse do
    case Hub.Release.migrate_at_start() do
      :ok ->
        :ok

      {:error, line} ->
        refuse(line)
    end
  end

  @doc false
  def children(:cli) do
    oban = Application.fetch_env!(:hub, Oban)

    [
      Hub.Repo,
      {Oban, Keyword.merge(oban, queues: false, plugins: false, stager: false, pruner: false)}
    ]
  end

  def children(:hub),
    do: [Hub.Repo, Hub.Supervisor, {Oban, Application.fetch_env!(:hub, Oban)}] ++ daily_line()

  # the day's counts in the log once a day (`Hub.LogFile`), where the log has its file
  defp daily_line,
    do: if(Application.get_env(:hub, :hub_log, true), do: [Hub.LogFile], else: [])
end
