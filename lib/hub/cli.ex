defmodule Hub.CLI do
  @moduledoc false
  # Shared helpers for the mix tasks. Tasks start the app in the :cli role: Repo + an
  # insert-only Oban. The running hub (`mix run --no-halt`) executes the work.
  #
  # The same task modules run from a release (`bin/hubctl`, Hub.ReleaseCLI), which has no
  # Mix: tasks print with info/1 and stop with fail!/1, never Mix.shell/Mix.raise directly.

  defmodule Error do
    @moduledoc false
    # A task's refusal when run from a release; Hub.ReleaseCLI prints it and exits with
    # `status` (1, or 2 for a usage error of a task that says so: `usage!/1`).
    defexception [:message, status: 1]
  end

  @doc "Print one line of a task's output: Mix's shell under mix, stdout from a release."
  def info(text), do: if(mix?(), do: Mix.shell().info(text), else: puts(:stdio, text))

  @doc """
  A line to `device` as UTF-8 bytes. The release's own flag file makes standard_io UTF-8 in any
  locale (rel/vm.args.eex). One started with another file (RELEASE_VM_ARGS) and no UTF-8 locale
  has a latin1 one, where `IO.puts/2` would print `\\x{2192}` for a character beyond latin1; the
  bytes are right in either terminal.
  """
  def puts(device, text) do
    # `:stdio` and `:stderr` are Elixir's names; `:io` knows `:standard_io`/`:standard_error`
    case :io.getopts(io_device(device)) do
      opts when is_list(opts) and opts != [] ->
        if opts[:encoding] == :unicode,
          do: IO.puts(device, text),
          else: IO.binwrite(device, [text, ?\n])

      _ ->
        IO.puts(device, text)
    end
  end

  defp io_device(:stdio), do: :standard_io
  defp io_device(:stderr), do: :standard_error
  defp io_device(device), do: device

  @doc """
  Stop a task with a message: `Mix.raise/1` under mix, `Hub.CLI.Error` from a release, where
  the message names the release's command instead of `mix` (`release_form/1`).
  """
  @spec fail!(String.t()) :: no_return()
  def fail!(m), do: if(mix?(), do: Mix.raise(mix_text(m)), else: raise(Error, release_form(m)))

  @doc """
  Stop a task over its arguments (an unknown option, a stray argument) with exit status 2, for
  a task whose caller tells that from a refusal (`hub.doctor`); `fail!/1` otherwise.
  """
  @spec usage!(String.t()) :: no_return()
  def usage!(m),
    do: if(mix?(), do: Mix.raise(mix_text(m), exit_status: 2), else: raise(usage_error(m)))

  defp usage_error(m), do: %Error{message: release_form(m), status: 2}

  # Mix prints "** (Mix) MESSAGE"
  defp mix_text(message), do: after_prefix(message, "** (Mix) ")

  @doc """
  `message` for printing after `prefix` on its first line: the indented lines of its first
  block (a usage line's continuation) move right by the prefix, so they line up under it.
  """
  @spec after_prefix(String.t(), String.t()) :: String.t()
  def after_prefix(message, prefix) do
    [first | rest] = String.split(message, "\n")
    {block, after_block} = Enum.split_while(rest, &(String.trim(&1) != ""))
    pad = String.duplicate(" ", String.length(prefix))
    shifted = Enum.map(block, &if(String.starts_with?(&1, " "), do: pad <> &1, else: &1))
    Enum.join([first | shifted] ++ after_block, "\n")
  end

  # `mix hub.x` in a text a task prints (a usage block from @moduledoc, a hint)
  @mix_task ~r/\bmix (hub(?:\.[a-z_]+)+)/

  @doc """
  `text` with every `mix TASK` written as the release runs it (`hubctl TASK`).
  Lines under a rewritten one that are indented past where its command starts (the rest of a
  usage block) move right by as much, so they still line up; a blank line ends the block.
  """
  @spec release_form(String.t()) :: String.t()
  def release_form(text) do
    {lines, _shift} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(nil, fn line, shift ->
        case Regex.run(@mix_task, line, return: :index) do
          [{at, _} | _] ->
            new = Regex.replace(@mix_task, line, fn _, task -> form(:release, task) end)
            # the column of the first command, in characters; its arguments move by this much
            col = String.length(binary_part(line, 0, at))
            {new, {col, String.length(release_command()) - String.length("mix")}}

          nil ->
            continuation(line, shift)
        end
      end)

    Enum.join(lines, "\n")
  end

  defp continuation(line, nil), do: {line, nil}

  defp continuation(line, {col, by} = shift) do
    indent = String.length(line) - String.length(String.trim_leading(line, " "))

    cond do
      String.trim(line) == "" -> {line, nil}
      indent > col -> {String.duplicate(" ", by) <> line, shift}
      true -> {line, shift}
    end
  end

  defp mix?, do: Application.get_env(:hub, :cli_via) != :release

  # The release's command for the tasks (rel/overlays/bin/hubctl). Final: clients look for it
  # beside them by this name (HubControl in priv/hub/client/doctor.exs), and every text that
  # names it comes from here.
  @release_command "hubctl"

  @doc "The release's command that runs the tasks (`#{@release_command} TASK [ARGS]`)."
  def release_command, do: @release_command

  @doc """
  How a person runs `task` (a task name such as `"hub.calls"`) where this text is made:
  `mix hub.calls` from a checkout, `#{@release_command} hub.calls` from the release,
  which takes the same task names and arguments (`Hub.ReleaseCLI`). Both a task run by
  `#{@release_command}` and a hub started from the release name the release's form, so the
  hints the hub writes tell a release's user what they can run.
  """
  @spec command(String.t()) :: String.t()
  def command(task), do: form(if(via_release?(), do: :release, else: :mix), task)

  @doc """
  Both forms of `command/1` for `task`. For code that reads a stored text, which a checkout's
  hub or the release's may have written on the same database (a delivery body re-sent later).
  """
  @spec command_forms(String.t()) :: [String.t()]
  def command_forms(task), do: [form(:mix, task), form(:release, task)]

  defp form(:mix, task), do: "mix #{task}"
  defp form(:release, task), do: "#{@release_command} #{task}"

  @doc "Is this text made under `#{@release_command}`, or in a hub started from the release?"
  @spec via_release?() :: boolean()
  def via_release?,
    do: Application.get_env(:hub, :cli_via) == :release or Hub.Release.root() != nil

  @doc "Load the app's config (runtime.exs included) for a task that does not start the app."
  def load_config!, do: if(mix?(), do: Mix.Task.run("app.config"))

  # Start only the CLI tree. The role must be set before :hub boots, otherwise the hub
  # tree (reconciler!) would start inside a mix task. A release has loaded its config at boot.
  def start! do
    if List.keymember?(Application.started_applications(), :hub, 0),
      do:
        fail!(
          "the hub is already started; #{Hub.CLI.command("hub.*")} tasks must start it in the :cli role"
        )

    if mix?(), do: Mix.Task.run("app.config")
    Application.put_env(:hub, :role, :cli)
    {:ok, _} = Application.ensure_all_started(:hub)
  end

  @doc """
  `start!/0` without the dev logger's debug query lines on stdout (they would corrupt
  `--json` output and bury short confirmations). Warnings and errors still print; a task that
  changes something passes `:info`, so a line such as the leftover processes a cancel ended
  prints too.
  """
  def start_quiet!(level \\ :warning) do
    # Never looser than configured (tests run at :warning).
    current = Logger.level()

    Logger.configure(
      level: if(Logger.compare_levels(level, current) == :lt, do: current, else: level)
    )

    start!()
  end

  @doc """
  Whether `argv` asks for a task's help: `--help` or `-h` anywhere before a `--` (after
  it, the task's own text). A task that answers it checks this before its parser (which would
  refuse them) and runs nothing else: each hub task itself, the others through
  `Hub.MixTask`, and `hubctl` for every task.
  """
  def help?(argv),
    do: argv |> Enum.take_while(&(&1 != "--")) |> Enum.any?(&(&1 in ["--help", "-h"]))

  @doc """
  Refuse a task's arguments with its usage block (`doc`, its @moduledoc, up to the first blank
  line) and where its help is. Written with `mix TASK`; from a release, `fail!/1` gives both
  lines in the release's form.
  """
  @spec usage_fail!(String.t(), String.t()) :: no_return()
  def usage_fail!(doc, task) do
    [usage | _] = String.split(doc, "\n\n", parts: 2)
    fail!(usage <> "\nsee mix #{task} --help")
  end

  @doc """
  A task's text as its caller runs it: as written (`mix TASK`) under mix, in the release's
  form from a release (`release_form/1`). For a help that is the task's @moduledoc.
  """
  def for_caller(text), do: if(mix?(), do: text, else: release_form(text))

  @doc """
  `argv` parsed against `switches` (and `--inline`), or a refusal naming what it could not
  take. With `help: task` (a task that answers `--help`) the refusal ends with that command.
  """
  def parse!(argv, switches \\ [], opts \\ []) do
    {parsed, args, invalid} = OptionParser.parse(argv, strict: [inline: :boolean] ++ switches)

    if invalid != [] do
      case opts[:help] do
        nil -> fail!("invalid options: #{inspect(invalid)}")
        task -> fail!("#{task}: #{invalid_text(invalid)}; see #{command(task)} --help")
      end
    end

    {parsed, args}
  end

  # the hub client's words (`hub --help`): an unknown flag, or a known one with a value it
  # does not take (`--dry-run=yes`)
  defp invalid_text(invalid) do
    "unknown or malformed option(s): " <>
      Enum.map_join(invalid, ", ", fn {o, v} -> if v, do: "#{o}=#{v}", else: o end)
  end

  def table(rows, headers) do
    rows = [headers | Enum.map(rows, fn r -> Enum.map(r, &to_string_cell/1) end)]

    widths =
      rows
      |> Enum.zip_with(& &1)
      |> Enum.map(fn col -> col |> Enum.map(&String.length/1) |> Enum.max() end)

    Enum.each(rows, fn r ->
      r
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {c, w} -> String.pad_trailing(c, w) end)
      |> info()
    end)
  end

  defp to_string_cell(nil), do: "-"
  defp to_string_cell({_whole, nil}), do: "-"
  # Printed whole: a path or ref someone will open or paste (F12). The last column, so the
  # table stays aligned however long it is.
  defp to_string_cell({:full, v}), do: v |> to_string() |> String.replace("\n", " ")
  defp to_string_cell({:path, v}), do: v |> to_string() |> home()
  defp to_string_cell(%DateTime{} = d), do: Calendar.strftime(d, "%Y-%m-%d %H:%M")

  defp to_string_cell(v) when is_binary(v),
    do: v |> String.replace("\n", " ") |> String.slice(0, 60)

  defp to_string_cell(v), do: to_string(v)

  @doc "A path with the home directory shown as `~`."
  def home(path) do
    home = System.user_home!()

    cond do
      path == home -> "~"
      String.starts_with?(path, home <> "/") -> "~" <> String.replace_prefix(path, home, "")
      true -> path
    end
  end
end
