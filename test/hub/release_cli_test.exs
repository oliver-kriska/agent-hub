defmodule Hub.ReleaseCLITest do
  # bin/hubctl (a release has no Mix) runs the mix task modules through Hub.ReleaseCLI.
  # :cli_via is global app env: async: false.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  setup do
    on_exit(fn ->
      Application.delete_env(:hub, :cli_via)
      # main/1 adds it for its one-command VM; not left in this one
      :logger.remove_primary_filter(:hub_closed_stdout)
    end)
  end

  test "every mix task is reachable, under the name mix gives it" do
    tasks = Hub.ReleaseCLI.tasks()

    # Exactly the tasks Mix itself finds in this app (11 today), under the same names.
    Mix.Task.load_all()

    mix_tasks =
      for module <- Mix.Task.all_modules(),
          :application.get_application(module) == {:ok, :hub},
          into: %{},
          do: {Mix.Task.task_name(module), module}

    assert tasks == mix_tasks
    assert map_size(tasks) >= 11

    for name <- ~w(hub.stop hub.calls hub.call hub.register_amp hub.register_session hub.thread),
        do: assert(Map.has_key?(tasks, name), name)
  end

  test "no arguments lists the tasks with their short docs" do
    out = capture_io(fn -> assert Hub.ReleaseCLI.main([]) == 0 end)
    assert out =~ "usage: hubctl TASK [ARGS]"
    assert out =~ ~r/hub\.stop\s+Stop the running hub/
    assert out =~ ~r/hub\.calls\s+Recent hub calls/
  end

  test "output nobody reads any more ends it with 141 and nothing said; other errors propagate" do
    # a closed stdout: the io server is gone and :io.put_chars(:standard_io, …) fails with
    # :terminated, as for `hubctl … | head`
    gone = spawn(fn -> :ok end)
    ref = Process.monitor(gone)
    assert_receive {:DOWN, ^ref, _, _, _}
    leader = Process.group_leader()
    Process.group_leader(self(), gone)

    try do
      assert Hub.ReleaseCLI.main([]) == 141
    after
      Process.group_leader(self(), leader)
    end

    # an :io failure on another device, or another error, is not that: it propagates
    {e, st} =
      try do
        :io.put_chars(gone, "x")
      rescue
        e -> {e, __STACKTRACE__}
      end

    refute Hub.ReleaseCLI.stdout_closed?(e, st)

    assert Hub.ReleaseCLI.stdout_closed?(%ErlangError{original: :terminated}, [
             {:io, :put_chars, [:standard_io, "x"], []}
           ])

    refute Hub.ReleaseCLI.stdout_closed?(%ErlangError{original: :terminated}, [
             {:gen, :call, [:standard_io, :x], []}
           ])

    refute Hub.ReleaseCLI.stdout_closed?(%ErlangError{original: :badarg}, [
             {:io, :put_chars, [:standard_io, "x"], []}
           ])
  end

  test "a closed stdout says nothing on stderr either: the tty writer's :epipe is dropped" do
    event = %{
      level: :error,
      msg: {~c"Writer crashed (~p)", [:epipe]},
      meta: %{mfa: {:user_drv, :server, 3}}
    }

    assert Hub.ReleaseCLI.closed_stdout_log(event, nil) == :stop

    for other <- [
          %{event | msg: {~c"Writer crashed (~p)", [:eio]}},
          %{event | msg: {~c"Reader crashed (~p)", [:epipe]}},
          %{event | meta: %{mfa: {Other.Server, :run, 1}}},
          %{level: :error, msg: {:string, "Writer crashed (:epipe)"}, meta: %{}}
        ],
        do: assert(Hub.ReleaseCLI.closed_stdout_log(other, nil) == :ignore, inspect(other))

    # OTP's own wording (user_drv): should it change, the control below fails, and the
    # pattern in Hub.ReleaseCLI.closed_stdout_log/2 follows it.
    # End to end, in a fresh VM whose reader is gone before it writes (`| true`), each given
    # time to log before it halts: without the filter the VM says so on stderr; through
    # main/1 nothing, with 141.
    write = "try do Enum.each(1..100_000, &IO.puts/1) rescue _ -> :ok end"
    {err, _} = closed_reader_vm("#{write}; Process.sleep(500); System.halt(0)")
    assert err =~ "Writer crashed (:epipe)"

    {err, status} =
      closed_reader_vm("s = Hub.ReleaseCLI.main([]); Process.sleep(500); System.halt(s)")

    assert status == 141
    refute err =~ "Writer crashed"
    refute err =~ "Failed to write log message"
  end

  defp closed_reader_vm(code) do
    dir =
      Path.join(
        Application.fetch_env!(:hub, :test_root),
        "release-cli-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    err = Path.join(dir, "err")
    status = Path.join(dir, "status")
    run = ~S({ mix run --no-start --no-compile -e "$1" 2>"$2"; echo $? >"$3"; } | true)

    {_, 0} =
      System.cmd("sh", ["-c", run, "sh", code, err, status], env: [{"MIX_ENV", "test"}])

    {File.read!(err), status |> File.read!() |> String.trim() |> String.to_integer()}
  end

  test "an unknown task exits 1 with the list on stderr" do
    err = capture_io(:stderr, fn -> assert Hub.ReleaseCLI.main(["hub.nope"]) == 1 end)
    assert err =~ ~s(unknown task "hub.nope")
    assert err =~ "hub.calls"
  end

  test "TASK --help (or -h) alone exits 0 and never runs the task" do
    # its own help (hub.setup), else its line from the list. Run, each would have refused,
    # crashed (an id that is no integer) or used the database (this test checks none out).
    for {name, module} <- Hub.ReleaseCLI.tasks(), flag <- ["--help", "-h"] do
      out = capture_io(fn -> assert Hub.ReleaseCLI.main([name, flag]) == 0 end)

      if function_exported?(module, :help, 0),
        do: assert(out == module.help() <> "\n", name),
        else: assert(out =~ ~r/\Ahubctl #{Regex.escape(name)}: \S/, name)
    end

    # the one with its own help takes that branch
    assert function_exported?(Mix.Tasks.Hub.Setup, :help, 0)
  end

  # A run that `cancel` or `resolve` would end took `--help` for its reason or note: anywhere
  # among a task's arguments it asks for the help, as a hub task reads it, and runs nothing.
  test "TASK ... --help anywhere prints the task's help and never runs it" do
    for {args, name} <- [
          {["hub.call", "7", "--help"], "hub.call"},
          {["hub.call", "7", "-h"], "hub.call"},
          {["hub.unregister", "--help", "someone"], "hub.unregister"},
          {["hub.calls", "--help", "x"], "hub.calls"},
          {["hub.stop", "x", "-h"], "hub.stop"}
        ] do
      help = capture_io(fn -> assert Hub.ReleaseCLI.main([name, "--help"]) == 0 end)
      out = capture_io(fn -> assert Hub.ReleaseCLI.main(args) == 0, inspect(args) end)
      assert out == help, inspect(args)
    end

    # after `--` it is text, the task's to read: here a refusal, as for any argument
    # hub.calls does not take
    err =
      capture_io(:stderr, fn ->
        assert Hub.ReleaseCLI.main(["hub.calls", "--", "-h"]) == 1
      end)

    assert err =~ "usage: hubctl hub.calls"
    refute Hub.CLI.help?(["7", "--", "--help"])
    assert Hub.CLI.help?(["7", "--help", "--", "x"])

    # a hub task: its own help, as before
    out =
      capture_io(fn -> assert Hub.ReleaseCLI.main(["hub.setup", "--hooks", "--help"]) == 0 end)

    assert out == Mix.Tasks.Hub.Setup.help() <> "\n"
  end

  test "each hub task's help from a release names hubctl, never mix; so does a refusal" do
    for {name, _module} <- Hub.ReleaseCLI.tasks(), String.starts_with?(name, "hub.") do
      out = capture_io(fn -> assert Hub.ReleaseCLI.main([name, "--help"]) == 0 end)
      assert out =~ ~r/\Ausage: hubctl #{Regex.escape(name)}\b/, name
      refute out =~ ~r/\bmix hub\./, name
    end

    err = capture_io(:stderr, fn -> assert Hub.ReleaseCLI.main(["hub.unregister"]) == 1 end)

    assert err ==
             "** (hubctl) usage: hubctl hub.unregister NAME\nsee hubctl hub.unregister --help\n"
  end

  test "hub.setup --help from a release: its own help, in the release's form; an unknown option names it" do
    for flag <- ["--help", "-h"] do
      out = capture_io(fn -> assert Hub.ReleaseCLI.main(["hub.setup", flag]) == 0 end)
      assert out == Mix.Tasks.Hub.Setup.help() <> "\n"
      assert out =~ ~r/\Ausage: hubctl hub.setup /
      refute out =~ "mix hub.setup"
    end

    err =
      capture_io(:stderr, fn -> assert Hub.ReleaseCLI.main(["hub.setup", "--bogus"]) == 1 end)

    assert err ==
             "** (hubctl) hub.setup: unknown or malformed option(s): --bogus; " <>
               "see hubctl hub.setup --help\n"
  end

  test "a task's refusal prints its message and exits 1, without Mix" do
    err =
      capture_io(:stderr, fn ->
        assert Hub.ReleaseCLI.main(["hub.calls", "extra"]) == 1
      end)

    assert err ==
             "** (hubctl) usage: hubctl hub.calls [--limit N]\nsee hubctl hub.calls --help\n"
  end

  test "task output goes to stdout from a release" do
    Application.put_env(:hub, :cli_via, :release)
    out = capture_io(fn -> Hub.CLI.table([[1, "a"]], ~w(id name)) end)
    assert out == "id  name\n1   a   \n"
  end

  test "under mix, refusals stay Mix errors" do
    assert_raise Mix.Error, "usage: mix hub.calls [--limit N]\nsee mix hub.calls --help", fn ->
      Mix.Tasks.Hub.Calls.run(["extra"])
    end
  end

  test "a usage line names the command the task was started with" do
    assert_raise Mix.Error, "usage: mix hub.unregister NAME\nsee mix hub.unregister --help", fn ->
      Mix.Task.rerun("hub.unregister", [])
    end

    err = capture_io(:stderr, fn -> assert Hub.ReleaseCLI.main(["hub.unregister"]) == 1 end)

    assert err ==
             "** (hubctl) usage: hubctl hub.unregister NAME\nsee hubctl hub.unregister --help\n"
  end

  test "a usage block from a release names hubctl, its continuation lined up under the prefix" do
    err =
      capture_io(:stderr, fn ->
        assert Hub.ReleaseCLI.main(["hub.register_codex", "x"]) == 1
      end)

    [first, second | _] = String.split(err, "\n")

    assert first =~
             ~r/^\*\* \(hubctl\) usage: hubctl hub\.register_codex NAME SESSION_ID --cwd DIR/

    assert column(second, "[--description TEXT]") == column(first, "NAME")
    refute err =~ "mix "

    # the same block under mix, lined up under Mix's prefix
    Application.delete_env(:hub, :cli_via)
    error = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.RegisterCodex.run(["x"]) end
    [first, second | _] = String.split("** (Mix) " <> error.message, "\n")
    assert first =~ "** (Mix) usage: mix hub.register_codex NAME"
    assert column(second, "[--description TEXT]") == column(first, "NAME")
  end

  # Every task's refusal goes through Hub.CLI.fail!/1 (Hub.MixTasksTest), which applies
  # release_form/1; this checks the usage texts the tasks keep in their @moduledoc.
  test "no task's usage text names mix once it is in the release's form" do
    checked =
      for {name, module} <- Hub.ReleaseCLI.tasks(),
          {"en", doc} <- [doc(module)] do
        text = Hub.CLI.release_form(doc)
        refute text =~ ~r/\bmix hub/, name
        if doc =~ "mix #{name}", do: assert(text =~ "hubctl #{name}", name)
        name
      end

    # the rest keep no usage text in their docs (their usage lines use Hub.CLI.command/1)
    hidden =
      for {name, module} <- Hub.ReleaseCLI.tasks(),
          {:docs_v1, _, _, _, doc, _, _} = Code.fetch_docs(module),
          doc in [:none, :hidden],
          do: name

    assert length(checked) + length(hidden) == map_size(Hub.ReleaseCLI.tasks())
    assert length(checked) >= 10
  end

  test "release_form/1 moves only the lines of a rewritten usage block" do
    text = """
    see `mix hub.reply` or
        mix hub.thread <call> [--plain]
                       [--png PATH]
      an indented note under it

    → mix hub.call <id>, then mix hub.thread <call>
                   [--plain]

    →→→ mix hub.call <id>
            [--plain]

    unrelated
                       indented after a blank line\
    """

    assert Hub.CLI.release_form(text) == """
           see `hubctl hub.reply` or
               hubctl hub.thread <call> [--plain]
                                 [--png PATH]
             an indented note under it

           → hubctl hub.call <id>, then hubctl hub.thread <call>
                             [--plain]

           →→→ hubctl hub.call <id>
                      [--plain]

           unrelated
                              indented after a blank line\
           """
  end

  defp column(line, text), do: line |> :binary.match(text) |> elem(0)

  defp doc(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, %{"en" => doc}, _, _} -> {"en", doc}
      _ -> nil
    end
  end

  test "a hub started from the release names the release's command in what it writes" do
    assert Hub.CLI.command("hub.cancel 7") == "mix hub.cancel 7"
    previous = System.get_env("RELEASE_ROOT")
    System.put_env("RELEASE_ROOT", to_string(:code.root_dir()))

    on_exit(fn ->
      if previous,
        do: System.put_env("RELEASE_ROOT", previous),
        else: System.delete_env("RELEASE_ROOT")
    end)

    assert Hub.CLI.command("hub.cancel 7") == "hubctl hub.cancel 7"
  end

  test "a task runs end to end through the dispatcher in the :cli role" do
    # A fresh VM: CLI.start!/0 cannot run in the test VM.
    dir =
      Path.join(
        Application.fetch_env!(:hub, :test_root),
        "release-cli-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    script = """
    Mix.Task.run("app.config")
    config = Application.fetch_env!(:hub, Hub.Repo)
    Application.put_env(:hub, Hub.Repo,
      Keyword.merge(config, database: #{inspect(Path.join(dir, "task.db"))}, pool: DBConnection.ConnectionPool, pool_size: 1))
    {:ok, _} = Application.ensure_all_started(:ecto_sqlite3)
    {:ok, _} = Application.ensure_all_started(:tzdata)
    {:ok, pid} = Hub.Repo.start_link()
    Ecto.Migrator.run(Hub.Repo, "priv/repo/migrations", :up, all: true, log: false)
    Supervisor.stop(pid)
    0 = Hub.ReleaseCLI.main(["hub.register_session", "held"])
    %{kind: "session"} = Hub.Repo.get_by!(Hub.Endpoint, name: "held")
    :cli = Application.fetch_env!(:hub, :role)
    nil = Process.whereis(Hub.Socket)
    """

    {output, status} =
      System.cmd("mix", ["run", "--no-start", "--no-compile", "-e", script],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "registered held; requests wait until it attaches"
  end
end
