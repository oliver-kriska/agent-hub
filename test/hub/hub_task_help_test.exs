defmodule Hub.HubTaskHelpTest do
  # The hub's own tasks answer --help (and -h) with their @moduledoc: a usage line, a line per
  # option, what they change. No database here (ExUnit.Case, no sandbox): a task that ran
  # instead of printing its help would fail on the Repo.
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  @tasks %{
    "hub.doctor" => Mix.Tasks.Hub.Doctor,
    "hub.calls" => Mix.Tasks.Hub.Calls,
    "hub.call" => Mix.Tasks.Hub.Call,
    "hub.endpoints" => Mix.Tasks.Hub.Endpoints,
    "hub.import_ledger" => Mix.Tasks.Hub.ImportLedger,
    "hub.unregister" => Mix.Tasks.Hub.Unregister,
    "hub.thread" => Mix.Tasks.Hub.Thread,
    "hub.register_amp" => Mix.Tasks.Hub.RegisterAmp,
    "hub.register_codex" => Mix.Tasks.Hub.RegisterCodex,
    "hub.register_session" => Mix.Tasks.Hub.RegisterSession,
    "hub.stop" => Mix.Tasks.Hub.Stop
  }

  defp flag(key), do: "--" <> String.replace(Atom.to_string(key), "_", "-")

  test "each hub task a person runs has a help, and so does every hub task" do
    for {name, module} <- Hub.ReleaseCLI.tasks(),
        String.starts_with?(name, "hub."),
        do: assert(function_exported?(module, :help, 0), name)

    for {_name, module} <- @tasks, do: assert(function_exported?(module, :switches, 0))

    # this list is every hub task but hub.setup (its own test): a new one is checked here too
    hub = for {name, _} <- Hub.ReleaseCLI.tasks(), String.starts_with?(name, "hub."), do: name
    assert Enum.sort(Map.keys(@tasks)) == Enum.sort(hub -- ["hub.setup"])
  end

  test "--help and -h print the help, before the option check, and run nothing" do
    for {name, module} <- @tasks, argv <- [["--help"], ["-h"], ["--bogus", "--help"]] do
      out = capture_io(fn -> module.run(argv) end)
      assert out == module.help() <> "\n", "#{name} #{inspect(argv)}"
      assert out =~ ~r/\Ausage: mix #{Regex.escape(name)}\b/, name
    end
  end

  test "every option the parser takes has its line, and every option line parses" do
    for {name, module} <- @tasks do
      help = module.help()

      for {key, _type} <- module.switches(),
          do: assert(help =~ ~r/^  #{flag(key)}\b/m, "#{name} #{flag(key)}")

      keys = Enum.map(module.switches(), fn {key, _} -> flag(key) end)

      # and the parser takes it (a value for the options that have one)
      for [_, option] <- Regex.scan(~r/^  (--[a-z-]+)/m, help) do
        assert option in keys, "#{name} #{option}"

        argv =
          if module.switches()[
               String.to_atom(String.replace(String.trim_leading(option, "--"), "-", "_"))
             ] == :boolean, do: [option], else: [option, "1"]

        assert {_, _, []} = OptionParser.parse(argv, strict: module.switches()),
               "#{name} #{option}"
      end
    end
  end

  test "a task that writes says what, and that there is no --dry-run" do
    for name <- ~w(hub.register_amp hub.register_codex hub.register_session hub.unregister) do
      help = @tasks[name].help()
      assert help =~ ~r/the hub's\s+database/, name
      assert help =~ "no --dry-run", name
    end

    for name <- ~w(hub.calls hub.call hub.endpoints hub.doctor),
        do: assert(@tasks[name].help() =~ "changes nothing", name)

    assert Mix.Tasks.Hub.Doctor.help() =~
             "Exit status: 0 no check failed; 1 at least one failed; 2 a usage error"
  end

  test "a refusal names the usage and --help; wrong arguments stop before the database" do
    e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Calls.run(["--bogus"]) end

    assert e.message ==
             "hub.calls: unknown or malformed option(s): --bogus; see mix hub.calls --help"

    # the usage block, then where the help is
    for {name, argv} <- [
          {"hub.calls", ["extra"]},
          {"hub.call", []},
          {"hub.call", ["abc"]},
          {"hub.call", ["12abc"]},
          {"hub.endpoints", ["extra"]},
          {"hub.unregister", []},
          {"hub.unregister", ["a", "b"]},
          {"hub.thread", []},
          {"hub.thread", ["x"]},
          {"hub.thread", ["#abc"]},
          {"hub.register_amp", ["n"]},
          {"hub.register_amp", ["n", "T-x"]},
          {"hub.register_codex", ["x"]},
          {"hub.register_session", []},
          {"hub.register_session", ["a", "b"]},
          {"hub.stop", ["extra"]}
        ] do
      e = assert_raise Mix.Error, fn -> @tasks[name].run(argv) end
      assert e.message =~ ~r/\Ausage: mix #{Regex.escape(name)}\b/, "#{name} #{inspect(argv)}"
      assert e.message =~ ~r/\nsee mix #{Regex.escape(name)} --help\z/, "#{name} #{inspect(argv)}"
    end
  end
end
