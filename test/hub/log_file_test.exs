defmodule Hub.LogFileTest do
  # The hub's log in a file (`Hub.LogFile`): one logger handler for the whole VM, so not async.
  use Hub.DataCase, async: false

  require Logger

  @moduletag :tmp_dir

  setup do
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Hub.LogFile.detach()
      Logger.configure(level: level)
    end)
  end

  defp read(dir) do
    :ok = :logger_std_h.filesync(:agent_hub_log)
    File.read!(Hub.LogFile.path(dir))
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "the log in logs/hub.log: a private folder and file, each line with its date and time",
       %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    assert Hub.LogFile.attach(dir: dir, enabled: true) == :ok
    assert mode(dir) == 0o700
    assert mode(Hub.LogFile.path(dir)) == 0o600

    ExUnit.CaptureLog.capture_log(fn ->
      Logger.configure(level: :debug)
      Logger.debug("QUERY INSERT INTO hub_calls ... [\"SECRET-BODY\"]")
      Logger.configure(level: :info)
      Logger.info("hubd: the hub is up on /x/hub.sock")
    end)

    # debug lines stay out of the file (a checkout's SQL with its parameters)
    refute read(dir) =~ "SECRET-BODY"

    assert read(dir) =~
             ~r/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} \[info\] hubd: the hub is up on \/x\/hub\.sock$/m
  end

  test "a warning from a module that may put a message's text in it: where and when only",
       %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    Hub.LogFile.attach(dir: dir, enabled: true)

    ExUnit.CaptureLog.capture_log(fn ->
      Logger.warning("hub: showing line 7 failed: no match of right hand side value: SECRET-TEXT")
    end)

    text = read(dir)
    refute text =~ "SECRET-TEXT"

    assert text =~
             ~r/\[warning\] in Hub\.LogFileTest\..+ line \d+; see the hub's terminal or service log$/m
  end

  test "a line marked plain where it is written goes in whole, whatever its module",
       %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    Hub.LogFile.attach(dir: dir, enabled: true)

    ExUnit.CaptureLog.capture_log(fn ->
      Logger.warning("hub: the welcome for some-name did not reach the client", plain: true)
      Logger.warning("hub: the same words, SECRET-TEXT, not marked")
    end)

    text = read(dir)
    assert text =~ ~r/\[warning\] hub: the welcome for some-name did not reach the client$/m
    # the same line unmarked, from the same module: its place only
    refute text =~ "SECRET-TEXT"

    assert text =~
             ~r/\[warning\] in Hub\.LogFileTest\..+; see the hub's terminal or service log$/m
  end

  test "file exhaustion reaches the log once across retries, without connection text", %{
    tmp_dir: tmp
  } do
    Hub.LogFile.attach(dir: tmp, enabled: true)

    for result <- [:econnaborted, :emfile, :econnaborted, :emfile, :closed],
        do: send(self(), {:accept, result})

    accept = fn _ -> receive do: ({:accept, result} -> {:error, result}) end

    ExUnit.CaptureLog.capture_log(fn ->
      Hub.Socket.accept_loop(:no_socket, self(), accept)
    end)

    assert [line] = read(tmp) |> String.split("\n") |> Enum.filter(&(&1 =~ "hub accept failed"))

    assert line =~
             ~r/:emfile, hub out of open files \(hub limit \d+, \d+ connections\); close unused sessions/
  end

  # The words of a marked line are the hub's own. Every Logger call in lib/ whose options hold
  # `plain` is read from the module's syntax tree: its options must be a literal `plain: true`,
  # and its message only literal text joined with the values below, each read where it is
  # made: names (`[A-Za-z0-9._-]`), ids, counts, the push kinds, fixed reasons for a lost
  # welcome or file exhaustion, data folder paths. Any other value (a call, `inspect`, an error's message)
  # fails until it is read and added here.
  @plain_values [
    "n",
    "limit",
    "connections",
    "@accept_pause_ms",
    "runtime.label()",
    "3 * ms",
    "took",
    "state.interval",
    "offered",
    "number",
    "wait_ms",
    "@marks_max",
    "state.ep.name",
    ~s(meta["kind"]),
    ~s(meta["call_id"]),
    "name",
    "why"
  ]

  test "every line marked plain in lib/ joins the hub's words with known values only" do
    root = Path.expand("../..", __DIR__)

    calls =
      for path <- Path.wildcard(Path.join(root, "lib/**/*.ex")),
          call <- marked_calls(File.read!(path)),
          do: {Path.relative_to(path, root), call}

    # the lines marked on 2026-12-29; one more or one fewer moves this
    assert length(calls) == 12, inspect(calls, pretty: true)

    for {path, {opts, message}} <- calls do
      assert opts == [plain: true], "#{path}: the mark is not a literal plain: true"

      for v <- values(message),
          do: assert(v in @plain_values, "#{path}: a line marked plain holds #{v}")
    end
  end

  defp marked_calls(source) do
    {_, calls} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        {{:., _, [{:__aliases__, _, [:Logger]}, _level]}, _, [message, opts]} = ast, acc
        when is_list(opts) ->
          if Keyword.keyword?(opts) and Keyword.has_key?(opts, :plain),
            do: {ast, [{opts, message} | acc]},
            else: {ast, acc}

        ast, acc ->
          {ast, acc}
      end)

    calls
  end

  # the values a message joins into its literal text, as source; a literal adds none
  defp values(text) when is_binary(text), do: []
  defp values({:<>, _, [a, b]}), do: values(a) ++ values(b)

  defp values({:<<>>, _, parts}) do
    Enum.flat_map(parts, fn
      text when is_binary(text) -> []
      {:"::", _, [{{:., _, [Kernel, :to_string]}, _, [v]}, _]} -> [Macro.to_string(v)]
      other -> [Macro.to_string(other)]
    end)
  end

  defp values(other), do: [Macro.to_string(other)]

  test "what the file keeps of a line" do
    line = fn level, meta, text ->
      %{level: level, meta: meta, msg: {:string, text}}
      |> Hub.LogFile.text_filter(nil)
      |> Map.fetch!(:msg)
    end

    # info whole; a warning whole from a module of paths and counts only
    assert line.(:info, %{mfa: {Hub.Socket, :f, 1}}, "a") == {:string, "a"}

    # an info line that may quote a peer's text: where only
    assert line.(:info, %{mfa: {Hub.Rex.Client, :closed, 2}, line: 3}, "SECRET") ==
             {:string, "in Hub.Rex.Client.closed/2 line 3; see the hub's terminal or service log"}

    assert line.(:warning, %{mfa: {Hub.Release, :f, 1}}, "b") == {:string, "b"}

    # a line marked plain where it is written: whole from any module; only `true` marks it
    assert line.(:warning, %{mfa: {Hub.Socket, :f, 1}, plain: true}, "c") == {:string, "c"}

    assert line.(:error, %{mfa: {Hub.Socket, :f, 1}, line: 4, plain: "true"}, "SECRET") ==
             {:string, "in Hub.Socket.f/1 line 4; see the hub's terminal or service log"}

    # any other warning or error: where, never its text
    assert line.(:error, %{mfa: {Hub, :show, 2}, line: 9}, "SECRET") ==
             {:string, "in Hub.show/2 line 9; see the hub's terminal or service log"}

    # a crash report: which process and the kind of its error, not its message or state
    crash = %{crash_reason: {%RuntimeError{message: "SECRET"}, []}, registered_name: Hub.Presence}

    assert line.(:error, crash, "SECRET state") ==
             {:string,
              "a process crashed (RuntimeError) in Hub.Presence; see the hub's terminal or service log"}

    # OTP's crash report: its mfa is OTP's reporting code, the process is named
    crash = Map.put(crash, :mfa, {:gen_server, :error_info, 8})

    assert line.(:error, crash, "SECRET") ==
             {:string,
              "a process crashed (RuntimeError) in Hub.Presence; see the hub's terminal or service log"}

    # a crash is never whole, whichever module or mark; a notice (why an application exited)
    # as a warning
    assert line.(:error, %{crash_reason: {:boom, []}, mfa: {Hub.Socket, :f, 1}, plain: true}, "X") ==
             {:string,
              "a process crashed (:boom) in Hub.Socket.f/1; see the hub's terminal or service log"}

    assert line.(:error, %{crash_reason: {:boom, []}, mfa: {Hub.Release, :f, 1}}, "SECRET") ==
             {:string,
              "a process crashed (:boom) in Hub.Release.f/1; see the hub's terminal or service log"}

    assert line.(:notice, %{mfa: {:application_controller, :info_exited, 3}}, "SECRET") ==
             {:string,
              "in :application_controller.info_exited/3; see the hub's terminal or service log"}

    assert line.(:error, %{domain: [:otp, :sasl]}, "SECRET") ==
             {:string, "in a report of otp.sasl; see the hub's terminal or service log"}
  end

  test "bounded: at #{Hub.LogFile.max_bytes()} bytes the file moves aside, #{Hub.LogFile.archives()} such kept",
       %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    Hub.LogFile.attach(dir: dir, enabled: true)
    filler = String.duplicate("x", 1_000)

    # OTP's overload protection drops lines past 500 a second and past a queue of 200: off
    # here, and a wait every 100 lines, so all of them are written
    :ok =
      :logger.update_handler_config(:agent_hub_log, :config, %{burst_limit_enable: false})

    ExUnit.CaptureLog.capture_log(fn ->
      for i <- 1..div(Hub.LogFile.max_bytes() * (Hub.LogFile.archives() + 2), 1_000) do
        Logger.info("#{i} #{filler}")
        if rem(i, 100) == 0, do: :logger_std_h.filesync(:agent_hub_log)
      end
    end)

    read(dir)
    files = dir |> File.ls!() |> Enum.sort()
    assert files == ["hub.log" | for(n <- 0..(Hub.LogFile.archives() - 1), do: "hub.log.#{n}")]

    assert Enum.all?(
             files,
             &(File.stat!(Path.join(dir, &1)).size <= Hub.LogFile.max_bytes() + 2_000)
           )

    # moved aside at the size, not before
    assert File.stat!(Path.join(dir, "hub.log.0")).size >= Hub.LogFile.max_bytes() - 2_000

    # the files made by a rotation are made 0600 again within ten minutes (the folder is 0700)
    Hub.LogFile.private_files(dir)
    assert Enum.all?(files, &(mode(Path.join(dir, &1)) == 0o600))
  end

  test "off: no handler, no folder", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    assert Hub.LogFile.attach(dir: dir, enabled: false) == :ok
    refute File.exists?(dir)
    assert {:error, _} = :logger.get_handler_config(:agent_hub_log)
  end

  test "the daily line: the day's counts from Hub.Stats, no text", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    Hub.LogFile.attach(dir: dir, enabled: true)

    summary = %{
      requests: %{total: 12, answered: 9, open: 2, expired: 1, cancelled: 0, failed: 0},
      lines: %{total: 3},
      directory: %{connected: 4, known: 17}
    }

    assert Hub.LogFile.daily_line(summary) ==
             "hub: the last day: 12 requests (9 answered, 2 open, 1 expired, 0 cancelled, " <>
               "0 failed), 3 lines; 4 names connected of 17 known"

    # the process: at its time, the line from this hub's own ledger, and the files made private
    # again (a file a rotation made with the umask)
    File.chmod!(Hub.LogFile.path(dir), 0o644)

    ExUnit.CaptureLog.capture_log(fn ->
      start_supervised!({Hub.LogFile, every_ms: 50, dir: dir})
      Hub.Test.Helpers.eventually(fn -> read(dir) =~ "hub: the last day: " end)
    end)

    assert read(dir) =~ ~r/\[info\] hub: the last day: \d+ requests \(\d+ answered/
    assert mode(Hub.LogFile.path(dir)) == 0o600
  end

  test "the filter fails closed: a line it cannot read goes in as where-only; no filter, no line",
       %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    Hub.LogFile.attach(dir: dir, enabled: true)
    {:ok, config} = :logger.get_handler_config(:agent_hub_log)
    assert config.filter_default == :stop

    ExUnit.CaptureLog.capture_log(fn ->
      # an arity Exception.format_mfa cannot print
      :logger.warning(~c"SECRET-ONE", %{mfa: {Some.Module, :f, :bad}})
      Logger.warning("SECRET-TWO")
    end)

    text = read(dir)
    refute text =~ "SECRET"
    assert text =~ ~r/\[warning\] a line of the hub; see the hub's terminal or service log$/m
    # the filter is still there: the next line was read
    assert text =~
             ~r/\[warning\] in Hub\.LogFileTest\..+; see the hub's terminal or service log$/m

    assert {:ok, %{filters: filters}} = :logger.get_handler_config(:agent_hub_log)
    assert Keyword.has_key?(filters, :text)
  end

  test "a data folder it has to make is made 0700, every missing level", %{tmp_dir: tmp} do
    dir = Path.join([tmp, "new", "data", "logs"])
    assert Hub.LogFile.attach(dir: dir, enabled: true) == :ok

    for d <- [Path.join(tmp, "new"), Path.join([tmp, "new", "data"]), dir],
        do: assert(mode(d) == 0o700, d)
  end

  test "a real crash goes in as the process and the kind of error, never its text",
       %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    Hub.LogFile.attach(dir: dir, enabled: true)

    defmodule Crasher do
      use GenServer
      def init(_), do: {:ok, nil}
      def handle_cast(:boom, _), do: raise("SECRET-CRASH")
    end

    ExUnit.CaptureLog.capture_log(fn ->
      {:ok, pid} = GenServer.start(Crasher, nil, name: :hub_log_test_crasher)
      ref = Process.monitor(pid)
      GenServer.cast(pid, :boom)
      assert_receive {:DOWN, ^ref, _, _, _}
      Logger.flush()
    end)

    text = read(dir)
    refute text =~ "SECRET"

    assert text =~
             "a process crashed (RuntimeError) in :hub_log_test_crasher; see the hub's terminal or service log"
  end

  test "a whole line stays one line: control characters become spaces", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "logs")
    Hub.LogFile.attach(dir: dir, enabled: true)

    ExUnit.CaptureLog.capture_log(fn ->
      Logger.info("leftover /a\nforged\e[31m/path")
      # an Erlang call's format and arguments; a report
      :logger.info(~c"from ~s", [~c"erl\nang"])
      :logger.info(%{secret: "SECRET-REPORT"})
    end)

    text = read(dir)
    assert text =~ "[info] leftover /a forged [31m/path\n"
    assert text =~ "[info] from erl ang\n"
    refute text =~ "\e"
    refute text =~ "SECRET"
  end

  test "DBConnection's info lines are where-only; private_files without a folder does nothing" do
    event = %{
      level: :info,
      meta: %{mfa: {DBConnection.Connection, :handle_info, 2}},
      msg: {:string, "missed message: SECRET"}
    }

    assert {:string,
            "in DBConnection.Connection.handle_info/2; see the hub's terminal or service log"} =
             Hub.LogFile.text_filter(event, nil).msg

    assert Hub.LogFile.private_files(nil) == :ok
  end
end
