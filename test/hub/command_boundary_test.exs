defmodule Hub.CommandBoundaryTest do
  # The release's names are the hub's since piece B of step 6: the release is hubd (bin/hubd), its
  # control command hubctl, the stop task hub.stop, the database hub.db, the BUILD line
  # "agent-hub V (commit C)", and the release's own messages start with "hubd:". A branch that
  # merges that piece late can keep an old one: a test that writes bin/chief passes and checks
  # nothing, a reader of "chief V (commit" reads no build. So none of the old forms is left in the
  # top folder's files or under bin/, lib/, config/, rel/, script/, test/, priv/, docs/, Formula/
  # and .github/, outside fixtures, the third-party notices and the exemptions below. Each
  # exemption is a line of data: where, which forms, why, and the piece that removes it.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @skip ~r{(^|/)fixtures?/|^rel/notices/}
  @verbs "start|stop|status|eval|remote|daemon|daemon_iex|start_iex|pid|version|rpc|restart"
  @name Regex.compile!(
          "chiefctl|(?<![\\w.-])bin/chief(?![\\w-])|(?<![\\w.])chief\\.stop\\b|Chief\\.Stop\\b|" <>
            "(?<![\\w.-])chief\\.db(?!\\w)|releases: \\[\\s*chief:|\\[:releases\\]\\[:chie[f]\\]|" <>
            "(?<![\\w./-])chief (?:#{@verbs})\\b|(?<![\\w./-])chief \\S+ \\(commit|" <>
            "(?<![\\w./-])chief:(?= )|`chief`|(?<![\\w./-])chief(?= --help| -h\\b| COMMAND)|" <>
            "(?<![\\w./-])chief(?= \\$RELEASE_COMMAND| %s\\b| #\\{command\\})|" <>
            "(?:\\\\A|\\^|startsWith\\(')chief |\"chief (?=#\\{|\\$\\()|handing over to chief\\b|" <>
            "\"bin\", \"chief\"|(?:command -v|which) chief\\b"
        )

  # {path, forms, why, removed by}
  @exempt [
    {~r{^(lib/hub/ledger_import(\.ex$|/)|lib/mix/tasks/hub\.import_ledger\.ex$|test/hub/ledger_import(_test\.exs$|/))},
     ~r/./, "the ledger import describes the old install: its database, its stop command",
     "none: they stay as long as the import"},
    {~r{^script/release-trial\.sh$},
     {:line,
      ~r/\bec chief (?:start|stop|eval)\b|"\$crt\/bin\/chief"|\$import_from holds no bin\/hub and bin\/chief|why="chief start ended without a socket"|"\$old_build" \| sed -n 's\/\^chief |\$old_data\/chief\.db|old\.stop: `chief stop`|old\.stop "chief stop|old\.setup: the chief build's own `chiefctl hub\.setup|\beco chiefctl hub\.setup --(?:hooks|antigravity)\b|ok old\.setup "chiefctl hub\.setup|old_names="\$crt\|\$copt\|chiefctl\|/},
     "--import-from starts the chief build it imports from: its commands, its bin/chief, its BUILD line",
     "piece D, with --import-from"},
    {~r{^test/hub/release_trial_test\.exs$},
     {:line,
      ~r/"\$from\/chief\.db"|String\.replace\("hub\.db", "chief\.db"\)|String\.replace\("hubctl", "chiefctl"\)|"chief stop: the chief hub gone"|"old-data changed: \.\/chief\.db"/},
     "the stand-in chief build of --import-from: its names, and the database the import reads",
     "piece D, with --import-from"},
    {~r{^test/hub/upgrade_path_test\.exs$},
     {:line, ~r/"chief #\{@version\} \(commit #\{@commit\}\)\\n"/},
     "the record a chief release left beside its database, which this build is started on",
     "never: the upgrade path starts from a chief release's database"},
    {~r{^docs/coming-from-chief\.md$}, ~r/./,
     "the reinstall as the user types it: it names the old install on purpose", "never"},
    {~r{^test/hub/app_boundary_test\.exs$}, ~r/^chief:$/,
     "step 5's guard: the keyword chief: in its comment and in its pattern for the old app file",
     "never"},
    {~r{^test/hub/command_boundary_test\.exs$}, ~r/./, "this test's own text", "never"}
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

  # each line by itself, then the text with its line breaks folded (a name split over two lines,
  # "brew uninstall" at a line's end and "chief" at the next one's start): a form found only
  # folded is reported as across a line break
  defp scan(text) do
    lines =
      for {line, n} <- text |> String.split("\n") |> Enum.with_index(1),
          [{at, len} | _] <- Regex.scan(@name, line, return: :index),
          do: {n, binary_part(line, at, len), {line, at, len}}

    seen = Enum.frequencies(for {_, name, _} <- lines, do: name)
    # a continuation's prefix goes too: # and -- comments, // and the * of a block comment, a
    # markdown quote's >
    folded =
      Regex.replace(~r{[ \t]*\n[ \t]*(?:(?:#|//|\*(?=[ \t])|>|--(?=[ \t]))[ \t]*)?}, text, " ")

    across = @name |> Regex.scan(folded) |> Enum.map(&hd/1) |> Enum.frequencies()

    extra =
      for {name, k} <- across,
          more = k - Map.get(seen, name, 0),
          more > 0,
          _ <- 1..more,
          do: {"across a line break", name, nil}

    lines ++ extra
  end

  # the index of the exemption that covers a form in a file, or nil
  defp exemption(rel, name, place) do
    Enum.find_index(@exempt, fn {path, forms, _, _} ->
      rel =~ path and covers?(forms, name, place)
    end)
  end

  # an exemption's forms: a pattern for the form found, or {:line, pattern}: a match of the
  # pattern in the form's line that holds the form, so that it covers that form and no other
  # one on the same line. A form found only across a line break has no place: no {:line, …}
  # covers it
  defp covers?({:line, _}, _name, nil), do: false

  defp covers?({:line, re}, _name, {line, at, len}) do
    re
    |> Regex.scan(line, return: :index)
    |> Enum.any?(fn [{s, l} | _] -> s <= at and at + len <= s + l end)
  end

  defp covers?(re, name, _place), do: name =~ re

  test "no old release form is left outside the exemptions" do
    found = for {rel, text} <- files(), {n, name, line} <- scan(text), do: {rel, n, name, line}

    hits =
      for {rel, n, name, line} <- found,
          exemption(rel, name, line) == nil,
          do: "#{rel}:#{n}: #{name}"

    assert hits == [],
           "these still name the old release (bin/hubd, hubctl, hub.stop, hub.db, " <>
             "\"agent-hub V (commit\", \"hubd:\" now):\n" <> Enum.join(hits, "\n")

    # an exemption nothing needs any more is stale: it goes, with the piece that removed it. One
    # whose path matches no file is not checked (a file that has yet to arrive, or is gone). On
    # purpose: docs/coming-from-chief.md arrives with the docs text pass, and its exemption is
    # checked from then on
    used = for {rel, _, name, line} <- found, e = exemption(rel, name, line), uniq: true, do: e
    rels = for {rel, _} <- files(), do: rel

    stale =
      for {{path, names, why, _}, i} <- Enum.with_index(@exempt),
          i not in used,
          Enum.any?(rels, &(&1 =~ path)),
          do: "#{inspect(path)} #{inspect(names)}: #{why}"

    assert stale == [], "exemptions that match nothing:\n" <> Enum.join(stale, "\n")
  end
end
