defmodule Hub.UsageHelpTest do
  # `hub COMMAND --help`: the header's entries for that command and the lines for every
  # command; `hub --help` (or a command no entry names): the whole list.
  use ExUnit.Case, async: true

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    [_title, _ | rest] = File.read!(@script) |> String.split("\n")
    %{lines: Enum.take_while(rest, &(&1 != "#"))}
  end

  test "every command has its own entry, shorter than the whole list", %{lines: lines} do
    # the commands main/1 checks, and every command an entry of the header names
    named =
      lines
      |> Enum.filter(&String.starts_with?(&1, "#   hub.exs "))
      |> Enum.flat_map(&HubCli.usage_commands/1)

    assert "codex-hook" in named and "mcp" in named and "tail" in named

    for command <- Enum.uniq(HubCli.commands() ++ ["listen"] ++ named) do
      mine = HubCli.usage_lines(lines, command)
      assert mine != lines, command
      assert Enum.any?(mine, &(command in HubCli.usage_commands(&1))), command
      # the lines for every command come along
      assert Enum.any?(mine, &String.starts_with?(&1, "#   exit status:")), command
      assert List.last(mine) == "#   `hub --help` lists every command"
      # and the entries that name no command
      assert Enum.any?(mine, &String.starts_with?(&1, "#   hub.exs --help | -h")), command
      assert Enum.any?(mine, &String.starts_with?(&1, "#   hub.exs --version")), command
    end
  end

  test "an entry naming two commands answers for both; one command's entries are all there",
       %{lines: lines} do
    for command <- ["agents", "whoami"],
        do:
          assert(
            Enum.at(HubCli.usage_lines(lines, command), 0) =~
              "agents [--all] [--block ID] [--json] | whoami"
          )

    # its own entries (the ones naming no command, --version and --help, come along too)
    status =
      HubCli.usage_lines(lines, "status")
      |> Enum.filter(&String.starts_with?(&1, "#   hub.exs "))
      |> Enum.filter(&("status" in HubCli.usage_commands(&1)))

    assert length(status) == 2
    assert Enum.any?(status, &(&1 =~ "cancel CALL_ID | status CALL_ID"))
    assert Enum.any?(status, &(&1 =~ "status [--overdue MIN]"))

    ask = HubCli.usage_lines(lines, "ask")
    assert Enum.any?(ask, &(&1 =~ "--session S: bound to that running session"))
    refute Enum.any?(ask, &(&1 =~ "inbox [--wait SECONDS]"))
  end

  test "a release's bin/hub (HUB_INVOKED_AS): the entries name the command it was called by",
       %{lines: lines} do
    agents = HubCli.usage_lines(lines, "agents")
    assert HubCli.called_as(agents, nil) == agents

    for {invoked, name} <- [{"/opt/homebrew/bin/hub", "hub"}, {"", "hub"}, {"/x/bin/h2", "h2"}] do
      named = HubCli.called_as(agents, invoked)
      assert hd(named) == "#   #{name} [--as NAME] agents [--all] [--block ID] [--json] | whoami"
      refute Enum.any?(named, &String.starts_with?(&1, "#   hub.exs "))
      assert length(named) == length(agents)
    end
  end

  test "no command, or one no entry names: the whole list", %{lines: lines} do
    assert HubCli.usage_lines(lines, nil) == lines
    assert HubCli.usage_lines(lines, "nosuch") == lines
    assert HubCli.usage_commands("#   hub.exs --version   (this client's build)") == []
  end
end
