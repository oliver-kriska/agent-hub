defmodule Mix.Tasks.Hub.Doctor do
  @shortdoc "Check the hub and each harness's hub setup, changing nothing"
  @moduledoc """
  usage: mix hub.doctor [--dir DIR] [--json]

  Checks the hub (its socket, an answer, its build against this install's, sessions at their
  wake cap), the caller's folder (whether listening is off there), and for Claude Code, Amp,
  Codex, OpenCode and Antigravity what `hub.setup` put in place: the skill or plugin link, the
  MCP server entry, the hooks, and for Antigravity whether the server and the hook agree about
  `--listen`. Each line is `ok`, `warn`, `fail` or `skipped` (a harness that is not
  installed or that the hub is not set up for, or what could not be looked at), what was
  found, and under a problem the command or step that fixes it.

    --dir DIR   the caller's folder (default: the working folder); `hub doctor` passes its
                own, since it starts this task from the install's folder
    --json      one object: {"ok": bool, "checks": [{"id", "status", "found", "fix"}]}, with
                ok false exactly when a check failed

  It changes nothing: no file, no link, no settings and no hub data; it asks the hub only the
  question `hub held` asks, and runs none of `claude`, `codex`, `opencode`, `agy` or `amp`.

  Exit status: 0 no check failed; 1 at least one failed; 2 a usage error (an unknown option,
  a stray argument, a --dir that is not a folder).
  """
  use Mix.Task

  @switches [dir: :string, json: :boolean]
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: check(argv)
  end

  defp check(argv) do
    opts = flags!(argv)
    Hub.CLI.load_config!()

    checks = Hub.Doctor.checks(Hub.Doctor.context(System.user_home!(), opts.dir))

    Hub.CLI.info(if opts.json, do: Hub.Doctor.json(checks), else: Hub.Doctor.text(checks))

    failed = Enum.count(checks, &(&1.status == :fail))
    if failed > 0, do: Hub.CLI.fail!("hub.doctor: #{failed} check(s) failed")
  end

  # The parsed flags, or a usage error (exit 2). Apart from `run/1` so that the refusals are
  # tested without a run that could reach the real home.
  @doc false
  def flags!(argv) do
    usage = "usage: #{Hub.CLI.command("hub.doctor")} [--dir DIR] [--json]"
    {opts, args, invalid} = OptionParser.parse(argv, strict: @switches)

    cond do
      invalid != [] ->
        Hub.CLI.usage!(
          "#{usage} (not an option here: #{Enum.map_join(invalid, " ", &elem(&1, 0))})"
        )

      args != [] ->
        Hub.CLI.usage!("#{usage} (no other argument: #{Enum.join(args, " ")})")

      true ->
        dir = Path.expand(opts[:dir] || File.cwd!())
        if not File.dir?(dir), do: Hub.CLI.usage!("#{usage} (#{dir} is not a folder)")
        %{dir: dir, json: opts[:json] == true}
    end
  end
end
