# Two tasks for the help check itself: one with a @shortdoc, one with nothing.
defmodule Mix.Tasks.HelpProbe do
  @moduledoc false
  @shortdoc "a probe task"
  use Hub.MixTask

  @impl true
  def run(argv), do: send(self(), {:ran, argv})
end

defmodule Mix.Tasks.HelpBare do
  @moduledoc false
  use Hub.MixTask

  @impl true
  def run(argv), do: send(self(), {:ran, argv})
end

defmodule Hub.MixTaskHelpTest do
  # `--help` (or `-h`) among a hub task's arguments, under mix: the task prints its help and
  # runs nothing (Hub.MixTask), as hubctl does itself (release_cli_test).
  use Hub.DataCase, async: false

  import ExUnit.CaptureIO

  # Arguments the task would act on without --help.
  defp cases do
    [
      {Mix.Tasks.Hub.Stop, ["--help"]},
      {Mix.Tasks.Hub.Stop, ["x", "-h"]}
    ]
  end

  test "a task that changes something prints its help for --help and changes nothing" do
    for {task, args} <- cases() do
      before = snapshot()
      out = capture_io(fn -> task.run(args) end)

      assert out == help_text(task), "#{inspect(task)} #{inspect(args)}"
      assert snapshot() == before, "#{inspect(task)} #{inspect(args)} changed the database"
    end
  end

  test "the stop task answers --help and -h, without starting anything" do
    {:ok, modules} = :application.get_key(:hub, :modules)

    tasks =
      for m <- modules,
          Mix.Task.task?(m),
          m == Mix.Tasks.Hub.Stop,
          do: m

    assert Mix.Tasks.Hub.Stop in tasks
    role = Application.get_env(:hub, :role)
    before = snapshot()

    for task <- tasks, flag <- ["--help", "-h"] do
      assert capture_io(fn -> task.run([flag]) end) == help_text(task), inspect(task)
    end

    assert snapshot() == before
    assert Application.get_env(:hub, :role) == role
  end

  test "without a moduledoc, the help is the command and its one line" do
    assert capture_io(fn -> Mix.Tasks.HelpProbe.run(["--help"]) end) ==
             "mix help_probe: a probe task\n"

    assert capture_io(fn -> Mix.Tasks.HelpBare.run(["-h"]) end) == "mix help_bare\n"
    refute_received {:ran, _}
  end

  test "other arguments, and -h or --help after --, reach the task's own run/1" do
    Mix.Tasks.HelpProbe.run(["5", "x"])
    assert_received {:ran, ["5", "x"]}

    Mix.Tasks.HelpProbe.run(["5", "--", "--help", "-h"])
    assert_received {:ran, ["5", "--", "--help", "-h"]}
  end

  defp help_text(task) do
    case Mix.Task.moduledoc(task) do
      doc when is_binary(doc) -> String.trim_trailing(doc) <> "\n"
      other -> flunk("#{inspect(task)} has no @moduledoc (#{inspect(other)})")
    end
  end

  # Every table's rows, Oban's queue among them.
  defp snapshot do
    %{rows: tables} =
      Repo.query!(
        "select name from sqlite_master where type = 'table' and name not like 'sqlite_%' order by name"
      )

    for [t] <- tables,
        into: %{},
        do: {t, Repo.query!(~s(select * from "#{t}" order by rowid)).rows}
  end
end
