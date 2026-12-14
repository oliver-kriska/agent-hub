defmodule Hub.Setup.Claude do
  @moduledoc """
  Claude Code's user-scope MCP entry for the hub, which `hub.setup --hooks` adds, so that
  Claude Code takes one setup step. It runs Claude Code's own command, which writes Claude
  Code's own file:

      claude mcp add --scope user hub -- <client> mcp --harness claude

  First it reads that file (`~/.claude.json`, where Claude Code keeps user-scope servers, or
  `.claude.json` in `CLAUDE_CONFIG_DIR`) to see what is there:

  - no server named `hub`: the command runs (a dry run prints it and runs nothing);
  - a `hub` that runs this client with these arguments: nothing to do;
  - a `hub` that runs anything else: left alone and named, with the command that takes it out;
  - no `claude` on PATH, or a file it cannot read: nothing runs, and the line to run by hand is
    printed.

  `--remove-hooks` leaves the entry: whoever removes the hooks may still want the hub's tools.
  When one is there, it says so and prints the line that removes it (`stays_line/1`).

  Only this setup command runs `claude`, and only when asked: the hub and its clients never
  do. Of what is there, only the command's path is printed, without control characters: an
  MCP entry can hold tokens in its arguments and environment.
  """

  @args ["mcp", "--harness", "claude"]
  # the line itself is printed after the setup, with the other steps left to do
  @by_hand "Run the claude line below yourself."

  @doc "Where Claude Code keeps user-scope MCP servers: `.claude.json` in `home`, or in `config_dir`."
  def config_path(home, config_dir \\ System.get_env("CLAUDE_CONFIG_DIR")) do
    case config_dir do
      dir when dir in [nil, ""] -> Path.join(home, ".claude.json")
      dir -> Path.join(Path.expand(dir), ".claude.json")
    end
  end

  def add_argv(client), do: ["mcp", "add", "--scope", "user", "hub", "--", client | @args]
  def remove_argv, do: ["mcp", "remove", "--scope", "user", "hub"]

  @doc "The command as a person would type it."
  def line(argv), do: Enum.map_join(["claude" | argv], " ", &sh_quote/1)

  @doc "What `--remove-hooks` says about the entry it leaves: nil when there is none."
  def stays_line(opts) do
    case status(opts.claude_json, opts.client) do
      {:ok, :absent} ->
        nil

      _there_or_unreadable ->
        "mcp:    #{Hub.CLI.home(opts.claude_json)}: Claude Code's hub MCP server stays " <>
          "(--remove-hooks takes the hooks only). To remove it too: #{line(remove_argv())}"
    end
  end

  @doc """
  What `path` holds under the name `hub`: `{:ok, :absent | :same | {:ours, command} |
  {:other, command}}` (`:ours`: one this setup writes, from another client path) or
  `{:error, why}`.
  """
  def status(path, client) do
    with {:ok, text} <- Hub.Setup.Hooks.read(path),
         {:ok, json} <- decode(text || "{}") do
      case json do
        %{"mcpServers" => %{"hub" => %{} = entry}} -> {:ok, compare(entry, client)}
        %{"mcpServers" => %{"hub" => _}} -> {:ok, {:other, "something that is not a server"}}
        _ -> {:ok, :absent}
      end
    end
  end

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, %{} = json} -> {:ok, json}
      _ -> {:error, "it is not the JSON Claude Code writes"}
    end
  end

  # :same and {:ours, _} only for what `claude mcp add` writes from `add_argv/1`: anything a
  # user added (arguments, an environment, headers) makes the entry theirs; both are left by
  # an add all the same, only :same counts as done
  defp compare(%{"command" => command} = entry, client) when is_binary(command) do
    plain? =
      entry["args"] == @args and entry["env"] in [nil, %{}] and
        Map.keys(entry) -- ["type", "command", "args", "env"] == [] and
        entry["type"] in [nil, "stdio"]

    cond do
      plain? and command == client -> :same
      plain? and command =~ ~r{(\A|/)hub\z} -> {:ours, command}
      true -> {:other, command}
    end
  end

  defp compare(_entry, _client), do: {:other, "no command"}

  @doc """
  The step for the add: `{:run, argv}`, `:nothing` (`:same`), `{:leave, command}` or
  `{:manual, why}` (no `claude`, or the file cannot be read).
  """
  def plan(opts) do
    argv = add_argv(opts.client)

    case status(opts.claude_json, opts.client) do
      {:ok, :absent} -> runnable(opts, argv)
      {:ok, :same} -> :nothing
      {:ok, {_, command}} -> {:leave, command}
      {:error, why} -> {:manual, "#{Hub.CLI.home(opts.claude_json)}: #{why}"}
    end
  end

  defp runnable(%{claude: nil}, _argv), do: {:manual, "claude is not on PATH"}
  defp runnable(_opts, argv), do: {:run, argv}

  @doc "Describe the optional MCP registration during a refused setup, without running the CLI."
  def preview(opts) do
    where = Hub.CLI.home(opts.claude_json)

    "mcp:    " <>
      case plan(opts) do
        {:run, _} -> "#{where}: would register the hub with claude mcp add"
        :nothing -> "#{where}: the hub's MCP server is there already"
        {:leave, _} -> "#{where}: another server is named hub; would leave it alone"
        {:manual, why} -> "#{why}: no registration planned"
      end
  end

  @doc """
  Carry out the step (nothing on a dry run) and say what happened, in one line; `done?` is
  whether the entry is now as asked, so the text after need not repeat the command.
  """
  def carry_out(step, opts) do
    pad = String.pad_trailing("mcp:", 8)
    where = Hub.CLI.home(opts.claude_json)

    case step do
      {:run, argv} when opts.dry_run ->
        {"#{pad}#{where}: would run #{line(argv)} (claude at #{Hub.CLI.home(opts.claude)})", true}

      {:run, argv} ->
        case cmd(opts.claude, argv) do
          {_out, 0} ->
            {"#{pad}#{where}: the hub's MCP server added for every Claude Code session " <>
               "(ran #{line(argv)})", true}

          {out, code} ->
            {"#{pad}#{line(argv)} failed (exit #{code}): #{first_line(out)}. #{@by_hand}", false}
        end

      :nothing ->
        {"#{pad}#{where}: the hub's MCP server is there already", true}

      {:leave, command} ->
        {"#{pad}#{where}: an MCP server named hub is there already and runs #{command_label(command)}: " <>
           "left alone. To use this one: #{line(remove_argv())}, then run this again.", true}

      {:manual, why} ->
        {"#{pad}#{why}: nothing run. #{@by_hand}", false}
    end
  end

  defp command_label(command) do
    shown = command |> clean() |> String.replace("\n", "?")

    if shown == command and Path.type(command) == :absolute and
         not String.contains?(command, "${") do
      case File.stat(command) do
        {:ok, _} -> "#{shown} (path exists)"
        {:error, :enoent} -> "#{shown} (file missing)"
        {:error, _} -> "#{shown} (could not be checked)"
      end
    else
      shown
    end
  end

  # a claude that cannot be run (removed since it was found, not executable) is a failed step
  defp cmd(claude, argv) do
    System.cmd(claude, argv, stderr_to_stdout: true)
  rescue
    e in ErlangError -> {"cannot run #{clean(claude)} (#{inspect(e.original)})", 127}
  end

  defp first_line(out) do
    case out |> clean() |> String.trim() |> String.split("\n", parts: 2) do
      [""] -> "no output"
      [first | _] -> String.slice(first, 0, 200)
    end
  end

  # what came from a file or a program, without what could move a terminal's cursor
  defp clean(text) do
    text
    |> String.replace_invalid("?")
    |> String.replace(~r/(?!\n)[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "?")
  end

  defp sh_quote(s) do
    if s =~ ~r{\A[A-Za-z0-9_./-]+\z},
      do: s,
      else: "'" <> String.replace(s, "'", ~S('\'')) <> "'"
  end
end
