defmodule Hub.EnvBoundaryTest do
  # The environment names are HUB_* since piece A of step 6 (CHIEF_HOME is HUB_HOME, and so on).
  # A branch that merges that piece late can keep an old one: System.get_env("CHIEF_HOME")
  # compiles and returns nil, and a shell line that sets it sets nothing anyone reads. So no
  # CHIEF_ name is left in the top folder's files or under bin/, lib/, config/, rel/, script/, test/,
  # priv/, docs/, Formula/ and .github/, outside fixtures, the third-party notices and the
  # exemptions below. Each exemption is a line of data: where, which names, why, and the piece
  # that removes it.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @skip ~r{(^|/)fixtures?/|^rel/notices/}
  # a \n or \t escape before the name counts as a boundary ("#!/bin/sh\nCHIEF_HOME=…"), and a
  # bare prefix is a name too (~w(CHIEF_ …), ~r/^CHIEF_.*_BIN$/)
  @name ~r/(?:(?<![A-Za-z0-9_])|(?<=\\[nt]))(?:RELEASE_)?CHIEF_[A-Z0-9_]*/

  # {path, names, why, removed by}
  @exempt [
    {~r/./, ~r/^CHIEF_GATE_/,
     "the gate's settings and lock: until main is retired, a gate on main and one on the " <>
       "extraction must keep excluding each other", "a commit of their own (the lock path)"},
    {~r{^(lib/hub/ledger_import(\.ex$|/)|lib/mix/tasks/hub\.import_ledger\.ex$|test/hub/ledger_import(_test\.exs$|/))},
     ~r/./,
     "the ledger import describes the old install: its data folder's variable, its stop command",
     "none: they stay as long as the import"},
    {~r{^script/release-trial\.sh$}, ~r/^CHIEF_(HOME|STABLE_ROOT|ARCHIVE)$/,
     "the chief build that --import-from CHIEF_ARCHIVE starts and imports from reads them",
     "piece D, with --import-from"},
    {~r{^(script/release-build\.sh|test/hub/release_build_test\.exs)$}, ~r/^CHIEF_ARCHIVE$/,
     "the placeholder of --import-from in the usage text (and the test reading it), not a variable",
     "piece D, with --import-from"},
    {~r{^test/hub/release_trial_test\.exs$}, ~r/^CHIEF_(HOME|STABLE_ROOT|ARCHIVE)$/,
     "the stand-in chief build of --import-from reads the old install's variables",
     "piece D, with --import-from"},
    {~r{^docs/coming-from-chief\.md$}, ~r/./,
     "the reinstall as the user types it: it names the old install on purpose", "never"},
    {~r{^test/hub/env_boundary_test\.exs$}, ~r/./, "this test's own text", "never"}
  ]

  defp files do
    dirs =
      for dir <- ~w(bin lib config rel script test priv docs Formula .github),
          path <- Path.wildcard(Path.join([@root, dir, "**", "*"]), match_dot: true),
          do: path

    top = Path.wildcard(Path.join(@root, "*"), match_dot: true)

    for path <- top ++ dirs,
        File.regular?(path),
        rel = Path.relative_to(path, @root),
        not Regex.match?(@skip, rel),
        text = File.read!(path),
        not String.contains?(text, <<0>>),
        do: {rel, text}
  end

  # the index of the exemption that covers a name in a file, or nil
  defp exemption(rel, name),
    do: Enum.find_index(@exempt, fn {path, names, _, _} -> rel =~ path and name =~ names end)

  test "no CHIEF_ name is left outside the exemptions" do
    found =
      for {rel, text} <- files(),
          {line, n} <- text |> String.split("\n") |> Enum.with_index(1),
          [name] <- Regex.scan(@name, line),
          do: {rel, n, name}

    hits = for {rel, n, name} <- found, exemption(rel, name) == nil, do: "#{rel}:#{n}: #{name}"

    assert hits == [],
           "these still name an environment variable CHIEF_* (it is HUB_* now: HUB_HOME, " <>
             "HUB_STABLE_ROOT, …):\n" <> Enum.join(hits, "\n")

    # an exemption nothing needs any more is stale: it goes, with the piece that removed it. One
    # whose path matches no file is not checked (a file that has yet to arrive, or is gone: the
    # piece that removes a file takes its line out). On purpose: docs/coming-from-chief.md
    # arrives with the docs text pass, and its exemption is checked from then on
    used = for {rel, _, name} <- found, e = exemption(rel, name), uniq: true, do: e
    rels = for {rel, _} <- files(), do: rel

    stale =
      for {{path, names, why, _}, i} <- Enum.with_index(@exempt),
          i not in used,
          Enum.any?(rels, &(&1 =~ path)),
          do: "#{inspect(path)} #{inspect(names)}: #{why}"

    assert stale == [], "exemptions that match nothing:\n" <> Enum.join(stale, "\n")
  end
end
