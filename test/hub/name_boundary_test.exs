defmodule Hub.NameBoundaryTest do
  # The project's name is agent-hub since piece C of step 6: the data folder
  # ~/Library/Application Support/agent-hub, the archive folder ~/.local/agent-hub, the keg
  # Cellar/agent-hub and opt/agent-hub, the log folder var/log/agent-hub, the tarball
  # agent-hub-V-macos-arm64.tar.gz with agent-hub-V/ inside, the formula agent-hub.rb (class
  # AgentHub), the service homebrew.mxcl.agent-hub, setup's copy markers and the peers' Rex
  # action agent_hub. A branch that merges that piece late can keep an old one: a path under
  # .local/chief finds nothing and says so to no one. So none of the old forms is left in the
  # top folder's files or under bin/, lib/, config/, rel/, script/, test/, priv/, docs/ and
  # .github/, outside fixtures, the third-party notices and the exemptions below. Each exemption
  # is a line of data: where, which forms, why, and the piece that removes it.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @skip ~r{(^|/)fixtures?/|^rel/notices/}
  @name Regex.compile!(
          "(?:Application Support|\\.local|Cellar|opt|log)/chief(?![\\w-])|homebrew\\.mxcl\\.chief(?![\\w-])|" <>
            "(?:(?<![\\w.-])|(?<=\\\\A))chief-(?=[0-9$<\\[*#]|V(?![a-z])|VERSION|OLD\\b|\"\\$)|" <>
            "brew(?:\\s+services)?\\s+[a-z-]+(?:\\s+--?[a-z-]+)*\\s+chief(?![\\w-])|(?<![\\w-])chief\\.rb\\b|class Chief(?!\\w)|ChiefGh|" <>
            "basedir\\(:user_data, \"chief\"\\)|(?<![\\w.-])chief[_-]hub|(?<!\\w)Chief hub|\\.chief-hub-setup|" <>
            "Copied by chief hub\\.setup|chief-of-staff/chief(?![\\w-])|<tap>/chief(?![\\w-])|services/chief\\.env|github\\.com/[\\w.-]+/chief-of-staff(?![\\w-])|(?<![\\w./-])[\\w-]+/chief-of-staff/agent-hub|" <>
            "sh\\.brew\\.chief|(?:install of|reinstall) chief(?![\\w-])|not a chief link|chief\\s+release\\s+or\\s+checkout|" <>
            "\"chief/hub\\.sock\"|\\[\"\\.local\", \"chief\"|\"Application Support\", \"chief\"|Application\\\\ Support/chief|" <>
            "chief-(?:%s|\\{version\\}|v[0-9])"
        )

  # {path, forms, why, removed by}
  @exempt [
    {~r{^(lib/hub/ledger_import(\.ex$|/)|lib/mix/tasks/hub\.import_ledger\.ex$|test/hub/ledger_import(_test\.exs$|/))},
     ~r/./,
     "the ledger import describes the old install: its folders, its keg, its links, its markers",
     "none: they stay as long as the import"},
    {~r{^(script/release-trial\.sh|test/hub/release_trial_test\.exs)$},
     ~r{^(opt/chief|brew uninstall chief|\.local/chief)$},
     "--import-from's old-setup stage: the chief install it sets up, uninstalls and checks is gone",
     "piece D, with --import-from"},
    {~r{^docs/coming-from-chief\.md$}, ~r/./,
     "the reinstall as the user types it: it names the old install on purpose", "never"},
    {~r{^test/hub/name_boundary_test\.exs$}, ~r/./, "this test's own text", "never"}
  ]

  defp files do
    dirs =
      for dir <- ~w(bin lib config rel script test priv docs .github),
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

  test "no old project-name form is left outside the exemptions" do
    found = for {rel, text} <- files(), {n, name, line} <- scan(text), do: {rel, n, name, line}

    hits =
      for {rel, n, name, line} <- found,
          exemption(rel, name, line) == nil,
          do: "#{rel}:#{n}: #{name}"

    assert hits == [],
           "these still name the project chief (agent-hub now: its folders, keg, tarball, " <>
             "formula, service, markers and Rex action):\n" <> Enum.join(hits, "\n")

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
