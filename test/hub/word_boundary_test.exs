defmodule Hub.WordBoundaryTest do
  # The hub was taken out of a project called chief, and since step 6 nothing of it is called
  # that any more: the environment names are HUB_* (piece A), the commands hubd and hubctl (B),
  # the project agent-hub (C), and the internal names (shell variables, functions, atoms,
  # temporary files, the checkout's database) say what the thing is (D). A branch that merges
  # late can bring the word back in a variable, a file name or a sentence. So the word, in any
  # case, is in no file's name or text (tracked, or new and not ignored) outside the exemptions
  # below. Each exemption is a line of data: where, which lines, why, and the piece that
  # removes it; one that covers nothing is stale and fails too.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @word ~r/chief/i

  # {path, lines, why, removed by}; a file's name counts as a line of its own
  @exempt [
    {~r{^(lib/hub/ledger_import(\.ex$|/)|lib/mix/tasks/hub\.import_ledger\.ex$|test/hub/ledger_import(_test\.exs$|/)|docs/coming-from-chief\.md$)},
     ~r/./, "the ledger import and the page on coming from chief name the old install on purpose",
     "the ledger import's removal"},
    {~r/./, ~r/CHIEF_GATE_|chief-gate\.lock/,
     "the gate's settings and lock file, shared with main until main is retired",
     "a commit of its own: the gate's rename"},
    {~r{^(test/fixtures|rel/notices)/}, ~r/./,
     "copies: the migrations from before the extraction, the third-party notices", "never"},
    {~r{^(docs/hub-quickstart\.md|docs/hub-reference\.md|docs/hub-brew-install\.md|README\.md|rel/overlays/README\.md)$},
     ~r/Coming from chief|Used chief before|this hub's earlier name|chief 0\.1\.0-pre\.|which are chief's|tested with chief|database of chief from before|chief proper's migrations/,
     "the way in for chief's users, chief's own history in its name, and the start's refusal as it reads",
     "never"},
    {~r{^\.claude/}, ~r/./, "the sessions' plans, research and notes: not part of the product",
     "the move to the hub's own repository"},
    {~r{^test/hub/((word|name|command|env|app)_)?boundary_test\.exs$|^test/hub/hub_only_test\.exs$},
     ~r/./, "the guards that keep the old names out name them", "never"},
    {~r{^test/hub/hub_test\.exs$}, ~r/never depends on chief|"Elixir\.Chief"/,
     "the check that the hub calls no module of the old project", "never"},
    {~r{^(priv/repo/migrations/20261112000000_hub\.exs|test/hub/(upgrade_path|migrations_after_extraction)_test\.exs)$},
     ~r/./,
     "the old project's migrations and tables, which a database from before the extraction has",
     "never"},
    {~r{^(lib/hub/release\.ex|script/worker-check\.sh)$},
     ~r/chief proper|chief from before the hub was a project of its own/,
     "the same migrations, and the start's refusal of a database of chief from before", "never"},
    {~r{^(script/release-(trial|build)\.sh|test/hub/release_(trial|build)_test\.exs)$},
     ~r/opt\/chief|\.local\/chief|brew uninstall[ ]chief|coming-from-chief|CHIEF[_](ARCHIVE|HOME|STABLE_ROOT)|chief (install|release|build|hub|client|archive|stop|start|proper)|chief's queues|rt-chief|ec chief|bin\/chief|\^chief|:"chief"|chief\.db|chief[c]tl|"chief ?"\)|chief_archive|chief database|chief's retired/,
     "the chief build of --import-from; goes with piece D",
     "the ledger import's removal, with --import-from"}
  ]

  # {path, text}: every file git knows of, tracked or new and not ignored; text is nil for a
  # binary file (its name is still checked) or one gone while this runs
  defp files do
    {out, 0} =
      System.cmd("git", ~w(ls-files -z --cached --others --exclude-standard),
        cd: @root,
        env: [{"GIT_DIR", nil}, {"GIT_INDEX_FILE", nil}, {"GIT_WORK_TREE", nil}]
      )

    for rel <- String.split(out, <<0>>, trim: true),
        path = Path.join(@root, rel),
        File.regular?(path) do
      case File.read(path) do
        {:ok, text} -> {rel, if(String.contains?(text, <<0>>), do: nil, else: text)}
        {:error, _} -> {rel, nil}
      end
    end
  end

  # the index of the exemption that covers a line of a file, or nil
  defp exemption(rel, line),
    do: Enum.find_index(@exempt, fn {path, lines, _, _} -> rel =~ path and line =~ lines end)

  test "the word chief is nowhere outside the exemptions" do
    files = files()

    found =
      for {rel, text} <- files,
          {line, n} <- [
            {rel, 0} | if(text, do: text |> String.split("\n") |> Enum.with_index(1), else: [])
          ],
          line =~ @word,
          do: {rel, n, line}

    hits =
      for {rel, n, line} <- found,
          exemption(rel, line) == nil,
          do: "#{rel}:#{n}: #{String.slice(String.trim(line), 0, 120)}"

    assert hits == [],
           "these still say chief (name the thing by what it is: the release, the hub, the " <>
             "install, the root; line 0 is the file's name):\n" <> Enum.join(hits, "\n")

    # an exemption nothing needs any more is stale: it goes, with the piece that removed it. One
    # whose path matches no file is not checked (a file that has yet to arrive, or is gone)
    used = for {rel, _, line} <- found, e = exemption(rel, line), uniq: true, do: e

    stale =
      for {{path, lines, why, _}, i} <- Enum.with_index(@exempt),
          i not in used,
          Enum.any?(files, fn {rel, _} -> rel =~ path end),
          do: "#{inspect(path)} #{inspect(lines)}: #{why}"

    assert stale == [], "exemptions that cover nothing:\n" <> Enum.join(stale, "\n")
  end
end
