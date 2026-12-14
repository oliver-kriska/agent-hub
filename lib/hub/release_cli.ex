defmodule Hub.ReleaseCLI do
  @moduledoc """
  The mix tasks from a release, which has no Mix: `bin/hubctl TASK [ARGS]` runs the same
  task module as `mix TASK [ARGS]` in a checkout, with the same arguments and output
  (`bin/hubctl hub.calls --limit 5`).

  `rel/overlays/bin/hubctl` runs this through `bin/hubd eval` on the release's own Erlang
  and Elixir, with its config (HUB_HOME, else the user-data directory) and no Erlang
  distribution. Each task starts what it starts under mix. Most start the app in the `:cli`
  role (Repo and an insert-only Oban): they work on the database the running hub uses, never
  through a remote shell. Some only load the config; `hub.import_ledger` then starts Ecto's
  apps alone, for the copy it normalizes.

  The tasks are found from the app's own modules, so a new `Mix.Tasks.Hub.*` task is
  available here without a second list.
  """

  @doc """
  Run `TASK ARGS`; returns the exit status (the overlay script halts with it). `--help` (or
  `-h`) anywhere among the arguments before a `--` prints the task's help and exits 0 without
  running it (`Hub.CLI.help?/1`). A task's refusal exits 1 with its message (2 for a usage error a task marks so, `Hub.CLI.usage!/1`). Output nobody reads any more (a closed stdout) ends it
  with 141 and nothing said, on stdout or stderr. Any other exception propagates, and `bin/hubd eval` prints it
  and exits 1. Sets `:cli_via` to `:release` for the rest of this VM's life, which
  is one command.
  """
  @spec main([String.t()]) :: 0 | 1 | 2 | 141
  def main(argv) do
    Application.put_env(:hub, :cli_via, :release)
    quiet_closed_stdout()

    try do
      case argv do
        [] -> usage(:stdio, 0)
        [help] when help in ["help", "--help", "-h"] -> usage(:stdio, 0)
        [name | args] -> run(name, args)
      end
    rescue
      # The reader of the output went away (`hubctl … | head`): end quietly, with the
      # status a shell gives a command killed by SIGPIPE. Saying so on stderr could fail the
      # same way (`2>&1`), and an exception left to `bin/hubd eval` would end the VM during
      # its boot.
      e in ErlangError ->
        if stdout_closed?(e, __STACKTRACE__), do: 141, else: reraise(e, __STACKTRACE__)
    end
  end

  @doc "Task name to module, named as Mix names them (`hub.setup`)."
  @spec tasks() :: %{String.t() => module()}
  def tasks do
    Application.load(:hub)
    {:ok, modules} = :application.get_key(:hub, :modules)

    # Modules load on demand in a release: load before asking for run/1.
    for module <- modules,
        String.starts_with?(Atom.to_string(module), "Elixir.Mix.Tasks."),
        ["Mix", "Tasks" | parts] = Module.split(module),
        Code.ensure_loaded?(module) and function_exported?(module, :run, 1),
        into: %{},
        do: {Enum.map_join(parts, ".", &Macro.underscore/1), module}
  end

  defp run(name, args) do
    case Map.fetch(tasks(), name) do
      # anywhere in its arguments, as each hub task reads it (`Hub.CLI.help?/1`)
      {:ok, module} ->
        if Hub.CLI.help?(args), do: task_help(name, module), else: run_task(module, args)

      :error ->
        IO.puts(:stderr, "unknown task #{inspect(name)}")
        usage(:stderr, 1)
    end
  end

  defp run_task(module, args) do
    try do
      module.run(args)
      0
    rescue
      e in Hub.CLI.Error ->
        prefix = "** (#{Hub.CLI.release_command()}) "
        Hub.CLI.puts(:stderr, prefix <> Hub.CLI.after_prefix(e.message, prefix))
        e.status
    end
  end

  # `--help` (or `-h`) anywhere among a task's arguments: never the task itself, which would
  # take it for an argument (a call id, a name, a file to read) or refuse it. A release has no
  # docs (`mix release` strips them), so a task's own `help/0` when it has one (`hub.setup`),
  # else its line from the list.
  defp task_help(name, module) do
    text =
      if function_exported?(module, :help, 0),
        do: module.help(),
        else:
          "#{Hub.CLI.release_command()} #{name}: #{shortdoc(module, "(no description)")}\n" <>
            "(no further help for this task yet; #{Hub.CLI.release_command()} alone lists them all)"

    Hub.CLI.puts(:stdio, text)
    0
  end

  @doc false
  # stdout's io server gone: what a write to a closed pipe looks like in the BEAM
  def stdout_closed?(%ErlangError{original: :terminated}, [
        {:io, :put_chars, [:standard_io | _], _} | _
      ]),
      do: true

  def stdout_closed?(_e, _stacktrace), do: false

  @doc false
  # The same closed pipe, as the VM's own tty writer meets it: it stops with :epipe and logs
  # "Writer crashed (:epipe)", which the default handler, finding stdout gone, writes to stderr
  # after "Failed to write log message to stdout, trying stderr". For this VM (one command)
  # that one event is dropped; any other log event is written as before.
  def quiet_closed_stdout do
    _ = :logger.add_primary_filter(:hub_closed_stdout, {&__MODULE__.closed_stdout_log/2, nil})
    :ok
  end

  @doc false
  def closed_stdout_log(
        %{msg: {~c"Writer crashed (~p)", [:epipe]}, meta: %{mfa: {:user_drv, _, _}}},
        _extra
      ),
      do: :stop

  def closed_stdout_log(_event, _extra), do: :ignore

  defp usage(device, status) do
    tasks = tasks() |> Enum.sort()
    width = tasks |> Enum.map(fn {name, _} -> String.length(name) end) |> Enum.max(fn -> 0 end)

    IO.puts(
      device,
      "usage: #{Hub.CLI.release_command()} TASK [ARGS]   (the same tasks and arguments as mix)\n"
    )

    for {name, module} <- tasks,
        do: IO.puts(device, "  #{String.pad_trailing(name, width)}  #{shortdoc(module)}")

    status
  end

  # `use Mix.Task` persists @shortdoc as a module attribute.
  defp shortdoc(module, none \\ "") do
    case module.__info__(:attributes)[:shortdoc] do
      [doc | _] -> doc
      _ -> none
    end
  end
end
