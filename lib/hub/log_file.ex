defmodule Hub.LogFile do
  @moduledoc """
  The hub's log, also in a file: `logs/hub.log` in the data folder (`var/logs/` in a
  checkout), a filtered copy of the terminal or service log, each line with its date and time.

  - Kept to a bounded size: at 1,000,000 bytes the file is moved to `hub.log.0` (the older
    ones to `.1` and on) and a new one is started; 4 such older files are kept, so the
    folder holds at most about 5 MB of log. OTP's `logger_std_h` does the rotation.
  - Private: the `logs` folder is made 0700, and a data folder it has to make as well (the
    way `Hub.Release.mkdir_private!/1` makes it); the files are made 0600 at start and every
    ten minutes after (a rotation makes the new file with the umask).
  - No request's, answer's or note's text and no name's secret. Debug lines never reach the
    file (the handler's level is info; Ecto's debug lines carry a query's parameters). Info
    lines go in whole, with control characters made spaces, except from a module that may
    quote another side's text (`Hub.Rex.Client`, DBConnection). A notice or worse goes in
    whole only from a module whose lines carry paths, names, ids, counts and statuses only
    (`full_text/0`), or when the line itself is marked `plain: true` where it is written (its
    text the hub's own words with such values only); any other line, a crash report included, goes in as where and when (the
    module, function and line), its text left out: an error's message, `inspect` of a
    reason or a child's output may hold a request's or an answer's text. Paths (the data
    folder's, from `HUB_HOME` too) and process names do appear.
  - The filter fails closed: a line it cannot read goes in as "a line of the hub", and if
    OTP ever drops the filter, the handler (`filter_default: :stop`) writes nothing.
  - Once a day, just after local midnight, one line with the day's counts from `Hub.Stats`
    (requests and how they stand, lines, names connected and known). Counts only.

  Only a hub (`:role` `:hub`, a release or a checkout's `mix run`) writes it: a second
  start refused before it migrates, because a hub answers on the socket, never opens the file. `config :hub, hub_log: false` (tests) turns it off.
  """

  use GenServer
  require Logger

  @handler :agent_hub_log
  @file_name "hub.log"
  @max_bytes 1_000_000
  @archives 4

  @doc "The file's size limit in bytes, before it is moved aside."
  def max_bytes, do: @max_bytes

  @doc "How many moved-aside files are kept (`hub.log.0` to `hub.log.3`)."
  def archives, do: @archives

  @doc "The log file in `dir` (the configured `:log_dir` by default)."
  def path(dir \\ dir()), do: Path.join(dir, @file_name)

  defp dir, do: Application.get_env(:hub, :log_dir)

  @doc "The folder this hub keeps its log in, or nil when it writes none (`hub_log: false`)."
  def kept_in, do: if(Application.get_env(:hub, :hub_log, true), do: dir())

  @doc """
  Adds the file handler (see the moduledoc). `:ok`, also when it is off or the folder
  cannot be made (then one warning in the terminal or service log, and the hub starts without the file).
  Options: `:dir` (tests).
  """
  def attach(opts \\ []) do
    dir = Keyword.get(opts, :dir, dir())

    if is_binary(dir) and Keyword.get(opts, :enabled, Application.get_env(:hub, :hub_log, true)) do
      with :ok <- mkdir_private(dir),
           :ok <- File.chmod(dir, 0o700),
           :ok <- File.touch(path(dir)),
           :ok <- private_files(dir),
           _ <- :logger.remove_handler(@handler),
           :ok <- :logger.add_handler(@handler, :logger_std_h, handler_config(dir)) do
        :ok
      else
        error ->
          Logger.warning("hubd: no log file in #{dir}: #{inspect(error)}")
          :ok
      end
    else
      :ok
    end
  end

  # the folder, and every missing one above it (the data folder on a first start), made 0700
  defp mkdir_private(dir) do
    Hub.Release.mkdir_private!(dir)
  rescue
    e in File.Error -> {:error, e.reason}
  end

  @doc "Writes out what the file handler holds (before the VM halts); `:ok` without one."
  def flush do
    with {:ok, _} <- :logger.get_handler_config(@handler) do
      # the handler may go while it is called (the VM stopping): nothing to write then
      try do
        :logger_std_h.filesync(@handler)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @doc "Removes the file handler (tests)."
  def detach, do: :logger.remove_handler(@handler)

  defp handler_config(dir) do
    # the default handler's filters (no reports from other nodes, OTP's progress reports as there),
    # then this file's own (`text_filter/2`)
    filters =
      case :logger.get_handler_config(:default) do
        {:ok, %{filters: filters}} -> filters
        _ -> []
      end

    %{
      # info and above: a checkout logs at debug, and Ecto's debug lines carry a query's
      # parameters (a call's body among them)
      level: :info,
      # the filter dropped by OTP (it does so when a filter raises) means no line, not every
      # line whole
      filter_default: :stop,
      filters: filters ++ [text: {&__MODULE__.text_filter/2, nil}],
      config: %{
        file: String.to_charlist(path(dir)),
        max_no_bytes: @max_bytes,
        max_no_files: @archives
      },
      formatter:
        Logger.Formatter.new(
          format: "$date $time [$level] $message\n",
          colors: [enabled: false]
        )
    }
  end

  # Modules whose warning and error lines carry paths, names, ids, counts and statuses only
  # (read line by line on 2026-12-10). A module joins only when every such line of it does:
  # a line that interpolates an error's message, `inspect` of a reason or a value, or a
  # child's output may hold a request's or an answer's text. The match is on the module
  # itself: a module nested in one of these (a `Hub.Proc.Something`) is not on the list.
  @full_text [
    Hub.LogFile,
    Hub.GarbledHome,
    Hub.PrivateData,
    Hub.Release,
    Hub.Proc,
    Hub.Upgrade
  ]

  @doc "The modules whose notices, warnings and errors go to the file whole."
  def full_text, do: @full_text

  # Modules with info lines that may quote another side's text (a peer's close reason, an
  # error's message): those lines too go in as where and when.
  # DBConnection logs a message it did not expect (`inspect` of it) at info.
  @info_where_only [Hub.Rex.Client, DBConnection, DBConnection.Connection]

  @doc false
  # What the file keeps of a line (debug never reaches it: the handler's level is info):
  # info whole (the hub's info lines say what happened, with ids, names, counts and paths),
  # except from a module in `@info_where_only`; a notice or worse (OTP says why an
  # application exited at notice) whole only from a module in `@full_text`, or when the line
  # itself is marked `plain: true` where it is written; a crash report never. Any other line
  # goes in as where and when, its text left out.
  #
  # `plain: true` (a Logger option) is for a line of any module whose text
  # is the hub's own words with names, ids, counts and paths only: no error's message, no
  # `inspect` of a reason or a value, no other side's text (test/hub/log_file_test.exs reads
  # every marked call in lib/ for that).
  # A line this cannot read goes in as "a line of the hub": the filter does not raise on any
  # event OTP hands it (OTP would drop it; `filter_default: :stop` then writes nothing).
  def text_filter(%{level: level, meta: meta} = event, _arg) do
    whole? =
      not Map.has_key?(meta, :crash_reason) and not where_only?(meta) and
        (Logger.compare_levels(level, :notice) == :lt or full_text?(meta) or
           Map.get(meta, :plain) == true)

    if whole?, do: clean(event), else: masked(event, where(meta))
  rescue
    _ -> masked(event, "a line of the hub")
  catch
    _, _ -> masked(event, "a line of the hub")
  end

  defp masked(event, where),
    do: %{event | msg: {:string, where <> "; see the hub's terminal or service log"}}

  # a line in the file is one line: a newline or an escape sequence in a whole line's text
  # (a path, a process name) becomes a space. A format and its arguments (an Erlang call) is
  # formatted first; a report, whatever it holds, goes in as where and when.
  defp clean(%{msg: {:string, text}} = event), do: %{event | msg: {:string, one_line(text)}}

  defp clean(%{msg: {:report, _}, meta: meta} = event), do: masked(event, where(meta))

  defp clean(%{msg: {format, args}} = event) when is_list(args),
    do: %{event | msg: {:string, one_line(:io_lib.format(format, args))}}

  defp clean(event), do: event

  defp one_line(text),
    do: String.replace(IO.chardata_to_string(text), ~r/[\x00-\x08\x0a-\x1f\x7f]/, " ")

  defp full_text?(%{mfa: {module, _, _}}), do: module in @full_text
  defp full_text?(_meta), do: false

  defp where_only?(%{mfa: {module, _, _}}), do: module in @info_where_only
  defp where_only?(_meta), do: false

  # a crash: the process by its name where it has one (its mfa is OTP's own reporting code)
  defp where(%{crash_reason: reason} = meta) do
    who =
      case meta do
        %{registered_name: name} when is_atom(name) and name != [] -> inspect(name)
        _ -> origin(meta)
      end

    "a process crashed (#{kind(reason)}) in #{who}"
  end

  defp where(meta), do: "in #{origin(meta)}"

  defp origin(%{mfa: {m, f, a}} = meta) when is_atom(m) and is_atom(f) do
    line = if is_integer(meta[:line]), do: " line #{meta[:line]}", else: ""
    Exception.format_mfa(m, f, a) <> line
  end

  defp origin(%{registered_name: name}) when is_atom(name), do: inspect(name)
  defp origin(%{domain: [_ | _] = domain}), do: "a report of #{Enum.join(domain, ".")}"
  defp origin(_meta), do: "a process of the hub"

  defp kind({%{__exception__: true} = e, _stack}), do: inspect(e.__struct__)
  defp kind({{tag, _}, _stack}) when is_atom(tag), do: inspect(tag)
  defp kind({tag, _stack}) when is_atom(tag), do: inspect(tag)
  defp kind(_), do: "an error"

  @doc "Makes the log files in `dir` 0600 (the ones there now)."
  def private_files(dir \\ dir())

  def private_files(dir) when not is_binary(dir), do: :ok

  def private_files(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        for file <- files, file == @file_name or String.starts_with?(file, @file_name <> ".") do
          File.chmod(Path.join(dir, file), 0o600)
        end

        :ok

      {:error, _} ->
        :ok
    end
  end

  # -- the daily line ---------------------------------------------------------------------------

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # how often the log files are made 0600 again: a rotation makes the new file with the umask
  @private_ms 10 * 60 * 1000

  @impl true
  def init(opts) do
    send(self(), :private)
    send(self(), :session)
    {:ok, opts |> Map.new() |> schedule()}
  end

  @impl true
  def handle_info(:session, state) do
    # Once at startup, without holding up the hub for ps.
    case Hub.AgentProc.session_warning(String.to_integer(System.pid())) do
      {found, fix} -> Logger.warning("hub: #{found}; #{fix}")
      none when none in [nil, :unknown] -> :ok
    end

    programs()
    {:noreply, state}
  end

  def handle_info(:day, state) do
    # a timer counts real time: on the night clocks go back it comes an hour early, before
    # the day it is for; then it waits on to that day
    unless early?(state), do: count()
    {:noreply, schedule(state)}
  end

  def handle_info(:private, state) do
    private_files(Map.get(state, :dir) || dir())
    Process.send_after(self(), :private, @private_ms)
    {:noreply, state}
  end

  # the thread endpoints whose program the hub does not find: said before a turn fails
  defp programs do
    for {found, fix} <- Hub.Programs.warnings(), do: Logger.warning("hub: #{found}; #{fix}")
  rescue
    # the kind only, as below
    e ->
      Logger.warning(
        "hub: whether the thread endpoints' programs are there was not checked " <>
          "(#{inspect(e.__struct__)})"
      )
  catch
    :exit, _ ->
      Logger.warning(
        "hub: whether the thread endpoints' programs are there was not checked (an exit)"
      )
  end

  defp count do
    Logger.info(daily_line(Hub.Stats.summary(%{days: 1})))
  rescue
    # the kind only: an error's message is not for the file (`text_filter/2`)
    e ->
      Logger.warning(
        "hub: no daily line: the counts could not be read (#{inspect(e.__struct__)})"
      )
  catch
    :exit, _ -> Logger.warning("hub: no daily line: the counts could not be read (an exit)")
  end

  defp early?(%{target: target}), do: Date.compare(today(), target) == :lt
  defp early?(_state), do: false

  defp today, do: :calendar.local_time() |> elem(0) |> Date.from_erl!()

  defp schedule(%{every_ms: ms} = state) when is_integer(ms) do
    Process.send_after(self(), :day, ms)
    state
  end

  # five minutes past the next local midnight
  defp schedule(state) do
    target = Date.add(today(), 1)
    next = :calendar.datetime_to_gregorian_seconds({Date.to_erl(target), {0, 5, 0}})
    now = :calendar.datetime_to_gregorian_seconds(:calendar.local_time())
    Process.send_after(self(), :day, max(next - now, 60) * 1000)
    Map.put(state, :target, target)
  end

  @doc """
  The daily line from a `Hub.Stats.summary/1` of one day: counts only.
  """
  def daily_line(%{requests: r, lines: l, directory: d}) do
    "hub: the last day: #{r.total} requests (#{r.answered} answered, #{r.open} open, " <>
      "#{r.expired} expired, #{r.cancelled} cancelled, #{r.failed} failed), " <>
      "#{l.total} lines; #{d.connected} names connected of #{d.known} known"
  end
end
