defmodule Hub.Programs do
  @moduledoc """
  The programs this hub starts itself, for the thread endpoints registered with it: `amp` for
  an `amp_thread`, `codex` for a `codex_thread`. A turn looks its program up on the hub's own
  PATH, which is not your shell's when a service runs the hub: Homebrew's has no
  `~/.local/bin`. Without this, the first sign of that is a failed turn.

  `seen/0` is what the hub finds now: `hub.doctor` asks for it (the `held` reply) and shows it
  beside what it finds itself. `warnings/0` is for the log when the hub starts. Both only look the
  program up, as a turn does (`Hub.Proc.find/1`), and name it without its path.
  """
  import Ecto.Query

  # endpoint names in one line; the rest are counted
  @listed 5

  @doc """
  One row for each kind of thread the hub can run: the `program`, the variable that can name it
  by path (`env`; `by_path`: it does, and `file` is the name of the file there, which can be any),
  whether the hub found it, what it `needs` that the hub does not find (`node`, for a CLI
  installed with npm; else nil; `needs_by_path`: its first line gives that by its full path), and
  the `endpoints` that need it. String keys: the row goes over the socket as it is.
  """
  def seen do
    runtimes = Hub.Orphans.thread_runtimes()
    kinds = Enum.map(runtimes, & &1.kind())

    endpoints =
      from(e in Hub.Endpoint, where: e.kind in ^kinds, order_by: e.name, select: {e.kind, e.name})
      |> Hub.repo().all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for runtime <- runtimes do
      {bin, env} = runtime.program()
      by_path = String.contains?(bin, "/")
      program = Hub.Proc.find(bin)
      {needs, needs_by_path} = needs(program)

      %{
        "program" =>
          if(by_path, do: String.replace_suffix(runtime.kind(), "_thread", ""), else: bin),
        "file" => if(by_path, do: Path.basename(bin)),
        "env" => env,
        "by_path" => by_path,
        "found" => match?({:ok, _}, program),
        "needs" => needs,
        "needs_by_path" => needs_by_path,
        "endpoints" => Map.get(endpoints, runtime.kind(), [])
      }
    end
  end

  # What a script's first line starts it with, if the hub does not find that: `node` in
  # `#!/usr/bin/env node`, or the program at a full path (`true` beside it). Such a turn ends at
  # once. Any other first line says nothing. Read as bytes, which need be no text: only ASCII
  # white space ends a word (`\s` would also take a byte inside a letter), and a path that is
  # not UTF-8 cannot be looked up.
  defp needs({:ok, path}) do
    case File.open(path, [:read], &IO.binread(&1, 200)) do
      {:ok, "#!" <> _ = head} ->
        env = ~r{\A#![ \t]*/usr/bin/env[ \t]+(?:-S[ \t]+)?([a-zA-Z][a-zA-Z0-9_.+-]*)[ \t\r\n]}

        case Regex.run(env, head) do
          [_, program] -> {if(!System.find_executable(program), do: program), false}
          nil -> needs_by_path(Regex.run(~r{\A#![ \t]*(/[^ \t\r\n]+)[ \t\r\n]}, head))
        end

      _ ->
        {nil, false}
    end
  end

  defp needs(_not_found), do: {nil, false}

  defp needs_by_path([_, path]) do
    if not String.valid?(path) or match?({:ok, _}, Hub.Proc.find(path)),
      do: {nil, false},
      else: {Path.basename(path), true}
  end

  defp needs_by_path(nil), do: {nil, false}

  @doc "The `seen/0` rows whose endpoints cannot run a turn."
  def missing(rows) do
    for %{"endpoints" => [_ | _]} = row <- rows,
        row["found"] == false or is_binary(row["needs"]),
        do: row
  end

  # true with and without XDG_CONFIG_HOME, which this process cannot know of the user's shell
  @brew_env "~/.homebrew/services/agent-hub.env (if you set `XDG_CONFIG_HOME`: " <>
              "homebrew/services/agent-hub.env in that folder)"

  @doc "What to do about a `missing/1` row of a hub that `service` runs (`service/0`)."
  def fix(%{"by_path" => true, "found" => false, "env" => env}, service) do
    where = if service == "homebrew", do: " in #{@brew_env}"

    "set #{env}#{where} to the full path of a program that can be run, or take it out, and " <>
      restart(service)
  end

  # looked up again at every turn: nothing to restart
  def fix(%{"needs_by_path" => true, "program" => program, "needs" => needs}, _service),
    do: "install `#{program}` again, or the `#{needs}` that the first line of its file names"

  def fix(row, "homebrew"),
    do:
      "put the line `PATH=` with what `echo \"$PATH\"` prints in a shell where " <>
        "`#{row["needs"] || row["program"]}` runs into #{@brew_env}, and " <>
        "#{restart("homebrew")} (\"Or start it at login\" in the hub's Homebrew guide)"

  def fix(%{"needs" => needs}, _service) when is_binary(needs),
    do:
      "restart the hub, when no turn is running, with the folder of `#{needs}` on its PATH: " <>
        own_path()

  def fix(%{"program" => program, "env" => env}, service),
    do:
      "start the hub where `#{program}` runs, or set #{env} to its full path, and " <>
        "#{restart(service)}: " <> own_path()

  defp own_path,
    do: "a service has a PATH of its own (\"Where `codex` comes from\" in the hub's reference)"

  # a turn that runs is interrupted by a restart
  @doc false
  def restart("homebrew"),
    do: "run `brew services restart agent-hub` when no turn is running"

  def restart(_service), do: "restart the hub when no turn is running"

  @doc "\"homebrew\" when `brew services` runs this hub, else nil."
  # launchd gives a job its own label in this variable; the second is an older Homebrew's
  def service(label \\ System.get_env("XPC_SERVICE_NAME")),
    do: if(label in ["sh.brew.agent-hub", "homebrew.mxcl.agent-hub"], do: "homebrew")

  @doc "Up to #{@listed} names in a row, and how many more there are."
  def listed(names) do
    case Enum.split(names, @listed) do
      {names, []} -> Enum.join(names, ", ")
      {names, more} -> Enum.join(names, ", ") <> " and #{length(more)} more"
    end
  end

  @doc "Why a program that is there cannot be run: what its first line names by full path."
  def no_interpreter(needs),
    do: "the `#{needs}` its first line names by its path is not there or cannot be run"

  @doc """
  Where the program of a `seen/0` row comes from when a variable names it by a path: the
  variable, and the file's name where that is not the program's (a row holds no path). Else nil.
  """
  def named_by(%{"by_path" => true, "env" => env, "program" => program} = row) do
    file = row["file"]
    "where #{env} names it" <> if(file in [nil, program], do: "", else: ", the file `#{file}`")
  end

  def named_by(_row), do: nil

  defp not_found(%{"needs" => needs, "needs_by_path" => true} = row),
    do: "#{named(row)} cannot start: " <> no_interpreter(needs)

  defp not_found(%{"needs" => needs} = row) when is_binary(needs),
    do: "#{named(row)} needs `#{needs}`, which is not found on the hub's own PATH"

  defp not_found(%{"by_path" => true, "env" => env}),
    do: "what #{env} names is not there or cannot be run"

  defp not_found(%{"program" => program}), do: "`#{program}` is not found on the hub's own PATH"

  defp named(%{"program" => program} = row) do
    named = named_by(row)
    "`#{program}`" <> if(named, do: " (#{named})", else: "")
  end

  @doc "`{found, fix}` for each program that is missing now: `Hub.LogFile` logs it at the start."
  def warnings do
    for row <- missing(seen()) do
      {"#{not_found(row)}, so the hub cannot run a turn for " <> listed(row["endpoints"]),
       fix(row, service())}
    end
  end
end
