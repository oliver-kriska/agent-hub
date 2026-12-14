defmodule Hub.FormulaEnvTest do
  # The formula's wrappers, its service and its test block set (or delete) environment
  # variables for the release. A name the build does not read is a setting that does nothing,
  # without a word: the template once passed the old names of the install root, the data folder
  # and the restart switch to a build that reads only the HUB_ names. So each name the template
  # sets or deletes must have a reader, and a reader is a read, not a mention:
  #   - in the start wrapper and the release's shell commands (rel/env.sh.eex, rel/overlays/bin/*):
  #     an expansion, $NAME or its braced form;
  #   - in the runtime config, lib/ and the client (config/runtime.exs, lib/**/*.ex,
  #     priv/hub/**/*.exs): System.get_env("NAME"…), System.fetch_env("NAME") or fetch_env!.
  # A name in a message or a comment is not a read. The names themselves are pinned: one that
  # leaves the template, or a new one, is a change this test sees.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # what the template sets: the wrappers', the service's (beyond its PATH), the test block's,
  # and what the test block deletes
  @wrappers ~w(HUB_STABLE_ROOT)
  @service []
  @test_sets ~w(HUB_HOME RELEASE_DISTRIBUTION HUB_AUTO_RESTART)
  @test_deletes ~w(HUB_SOCKET)

  defp read(path), do: File.read!(Path.join(@root, path))
  defp files(glob), do: @root |> Path.join(glob) |> Path.wildcard() |> Enum.sort()

  defp names(text, re),
    do: for([name] <- Regex.scan(re, text, capture: :all_but_first), uniq: true, do: name)

  defp lines(text, re),
    do: text |> String.split("\n") |> Enum.filter(&(&1 =~ re)) |> Enum.join("\n")

  # every line of these files but the comment lines
  defp code(paths) do
    for path <- paths,
        line <- String.split(File.read!(path), "\n"),
        not (line =~ ~r/^\s*#/),
        into: "",
        do: line <> "\n"
  end

  defp reads do
    shell = code([Path.join(@root, "rel/env.sh.eex") | files("rel/overlays/bin/*")])

    elixir =
      code(
        [Path.join(@root, "config/runtime.exs")] ++
          files("lib/**/*.ex") ++ files("priv/hub/**/*.exs")
      )

    MapSet.new(
      names(shell, ~r/\$\{?([A-Z][A-Z0-9_]*)/) ++
        names(elixir, ~r/System\.(?:get_env|fetch_env!?)\(\s*"([A-Z][A-Z0-9_]*)"/)
    )
  end

  test "the template sets the names this test knows, and the build reads each of them" do
    template = read("rel/make-formula.sh")

    assert names(lines(template, ~r/write_env_script/), ~r/\b([A-Z][A-Z0-9_]*):\s/) == @wrappers

    assert names(lines(template, ~r/environment_variables/), ~r/\b([A-Z][A-Z0-9_]*):\s/) --
             ["PATH"] == @service

    assert Enum.sort(names(template, ~r/ENV\["([A-Z][A-Z0-9_]*)"\]\s*=/)) == Enum.sort(@test_sets)
    assert names(template, ~r/ENV\.delete\("([A-Z][A-Z0-9_]*)"\)/) == @test_deletes

    reads = reads()
    unread = Enum.reject(@wrappers ++ @service ++ @test_sets ++ @test_deletes, &(&1 in reads))

    assert unread == [],
           "the formula sets or deletes variables the build does not read: " <>
             Enum.join(unread, ", ")
  end

  test "each wrapper runs its own command, with the install root the build expects" do
    template = read("rel/make-formula.sh")
    wrappers = Regex.scan(~r/^\s*\(bin\/"(\w+)"\)\.write_env_script (.*)$/m, template)

    assert Enum.map(wrappers, fn [_, command, _] -> command end) == ~w(hubd hubctl)

    for [line, command, rest] <- wrappers do
      assert rest == ~s(libexec/"bin/#{command}", HUB_STABLE_ROOT: opt_libexec), line
    end
  end
end
