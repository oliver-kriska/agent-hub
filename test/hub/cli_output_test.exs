defmodule Hub.CLIOutputTest do
  # A release started without a UTF-8 locale (env -i, a service manager) has a latin1
  # standard_io: IO.puts/1 printed "registered cx \\x{2192} Codex ..." there (call 58's live
  # check). Hub.CLI.puts/2 writes the UTF-8 bytes in either mode.
  use ExUnit.Case, async: true

  test "a latin1 device gets the UTF-8 bytes, not an escape" do
    {:ok, dev} = StringIO.open("", encoding: :latin1)
    Hub.CLI.puts(dev, "a \u2192 b")
    assert {_, "a \u2192 b\n"} = StringIO.contents(dev)
  end

  test "a unicode device gets the same text" do
    {:ok, dev} = StringIO.open("")
    Hub.CLI.puts(dev, "a \u2192 b")
    assert {_, "a \u2192 b\n"} = StringIO.contents(dev)
  end

  test "standard_io without a locale prints the bytes" do
    elixir = System.find_executable("elixir")
    erl = System.find_executable("erl")
    assert elixir && erl, "elixir and erl must be on PATH"
    ebin = Path.dirname(:code.which(Hub.CLI))

    path =
      Enum.join(Enum.uniq([Path.dirname(elixir), Path.dirname(erl), "/usr/bin", "/bin"]), ":")

    {out, 0} =
      System.cmd("/usr/bin/env", [
        "-i",
        "PATH=" <> path,
        "elixir",
        "-pa",
        ebin,
        "-e",
        ~s|IO.write(inspect(:io.getopts(:standard_io)[:encoding]) <> " "); | <>
          ~s|Hub.CLI.puts(:stdio, "a \\u2192 b")|
      ])

    # the child really had the latin1 standard_io the bug needs
    assert out == ":latin1 a \u2192 b\n"
  end

  # The words the tasks print themselves: string literals outside docs and comments.
  test "the tasks' own words are ASCII" do
    files =
      Path.wildcard(Path.expand("../../lib/mix/tasks/*.ex", __DIR__)) ++
        Enum.map(~w(cli.ex release_cli.ex), &Path.expand("../../lib/hub/" <> &1, __DIR__))

    assert length(files) > 3

    for file <- files do
      code =
        file
        |> File.read!()
        |> String.replace(~r/@(moduledoc|doc|shortdoc)\s+"""\n.*?\n\s*"""/s, "")
        |> String.replace(~r/@(moduledoc|doc|shortdoc)\s+"[^"\n]*"/, "")
        |> String.replace(~r/^\s*#.*$/m, "")

      for line <- String.split(code, "\n") do
        assert line =~ ~r/\A[\x00-\x7F]*\z/, "#{Path.basename(file)}: #{line}"
      end
    end
  end
end
