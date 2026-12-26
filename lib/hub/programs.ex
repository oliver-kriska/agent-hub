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
  by path (`env`; `by_path`: it does), whether the hub found it, and the `endpoints` that need
  it. String keys: the row goes over the socket as it is.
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

      %{
        "program" => Path.basename(bin),
        "env" => env,
        "by_path" => String.contains?(bin, "/"),
        "found" => match?({:ok, _}, Hub.Proc.find(bin)),
        "endpoints" => Map.get(endpoints, runtime.kind(), [])
      }
    end
  end

  @doc "The `seen/0` rows whose endpoints cannot run a turn."
  def missing(rows),
    do: for(%{"found" => false, "endpoints" => [_ | _]} = row <- rows, do: row)

  @doc "What to do about a `missing/1` row of a hub that `service` runs (`service/0`)."
  def fix(%{"by_path" => true, "program" => program, "env" => env}, _service),
    do:
      "set #{env} to the full path of `#{program}`, or " <>
        "take it out, and restart the hub"

  def fix(_row, "homebrew"),
    do:
      "put the line `PATH=` with what `echo $PATH` prints in your shell into " <>
        "~/.homebrew/services/agent-hub.env (\"Or start it at login\" in " <>
        "docs/hub-brew-install.md), then run `brew services restart agent-hub`"

  def fix(%{"program" => program, "env" => env}, _service),
    do:
      "start the hub where `#{program}` runs, or set #{env} to its full path, and restart the " <>
        "hub (a service has a PATH of its own: \"Where `codex` comes from\" in " <>
        "docs/hub-reference.md)"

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

  defp not_found(%{"by_path" => true, "env" => env}), do: "the file #{env} names is not there"
  defp not_found(%{"program" => program}), do: "`#{program}` is not found on the hub's own PATH"

  @doc "`{found, fix}` for each program that is missing now: `Hub.LogFile` logs it at the start."
  def warnings do
    for row <- missing(seen()) do
      {"#{not_found(row)}, so the hub cannot run a turn for " <> listed(row["endpoints"]),
       fix(row, service())}
    end
  end
end
