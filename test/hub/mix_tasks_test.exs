defmodule Hub.MixTasksTest do
  # Every mix task starts the app quietly: in a dev checkout the logger prints debug SQL lines
  # on stdout before a task's output otherwise. Read-only tasks use `start_quiet!()`, tasks
  # that change something `start_quiet!(:info)`.
  use ExUnit.Case, async: true

  @tasks Path.wildcard(Path.expand("../../lib/mix/tasks/**/*.ex", __DIR__))

  test "no mix task starts the app with the noisy Hub.CLI.start!/0" do
    offenders =
      for path <- @tasks,
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line =~ ~r/\bstart!\s*\(/ or line =~ ~s[Mix.Task.run("app.start")],
          do: "#{Path.basename(path)}:#{n}"

    assert offenders == []
  end

  test "tasks print and stop only through Hub.CLI, so they also run from a release" do
    # bin/hubctl runs these modules in a release, which has no Mix.
    offenders =
      for path <- [Path.expand("../../lib/hub/cli.ex", __DIR__) | @tasks],
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line =~ ~r/Mix\.(shell\(\)|raise\()/,
          not String.contains?(line, "if(mix?()"),
          do: "#{Path.basename(path)}:#{n}"

    assert offenders == []
  end

  test "every hub task starts quietly" do
    hub = Path.expand("../../lib/mix/tasks/hub.ex", __DIR__)
    assert hub in @tasks
    source = File.read!(hub)
    tasks = length(Regex.scan(~r/^defmodule Mix\.Tasks\.Hub\./m, source))
    assert tasks > 0
    assert length(Regex.scan(~r/Hub\.CLI\.start_quiet!\(/, source)) == tasks
  end

  test "register_session refuses bad arguments before starting anything" do
    for args <- [[], ["a", "b"]] do
      assert_raise Mix.Error, ~r/mix hub.register_session NAME/, fn ->
        Mix.Tasks.Hub.RegisterSession.run(args)
      end
    end
  end
end
