defmodule Hub.MixTask do
  @moduledoc """
  `use Hub.MixTask` in a hub Mix task, in place of `use Mix.Task`. `--help` (or `-h`)
  anywhere among the task's arguments before a `--` then prints its help and runs nothing
  (`Hub.CLI.help?/1`), under `mix` as under `hubctl`. Without it, a task would take
  `--help` for one of its own arguments, or refuse it.

  The check wraps the task's own `run/1` (all its clauses; a task must define one), so a task
  needs no line of its own for it, and a new task has it from the `use` line.
  """

  defmacro __using__(_opts) do
    quote do
      use Mix.Task
      @before_compile Hub.MixTask
    end
  end

  defmacro __before_compile__(_env) do
    quote do
      defoverridable run: 1

      @impl Mix.Task
      def run(argv) do
        if Hub.CLI.help?(argv), do: Hub.MixTask.help(__MODULE__), else: super(argv)
      end
    end
  end

  @doc """
  Print `module`'s help: its @moduledoc (what `mix help TASK` shows), else its command and
  @shortdoc. Mix's own functions: `hubctl` answers `--help` itself before a task runs.
  """
  @spec help(module()) :: :ok
  def help(module) do
    case Mix.Task.moduledoc(module) do
      doc when is_binary(doc) and doc != "" ->
        Hub.CLI.info(String.trim_trailing(doc))

      _ ->
        command = Hub.CLI.command(Mix.Task.task_name(module))

        case Mix.Task.shortdoc(module) do
          nil -> Hub.CLI.info(command)
          line -> Hub.CLI.info("#{command}: #{line}")
        end
    end
  end
end
