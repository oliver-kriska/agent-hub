defmodule Hub.Adapter.CodexThread do
  @moduledoc """
  A Codex session as an endpoint (`mix hub.register_codex NAME SESSION --cwd DIR`). A request
  wakes the session with a headless turn,
  `codex exec resume --json --skip-git-repo-check -c sandbox_mode=… SESSION -` run in the
  registered directory with the framed request on stdin, and the turn's last
  agent message is the answer. An answer to a call the session made goes to a waiting `hub`
  CLI call first, otherwise into a new turn. Turns follow `Hub.ThreadTurn`.

  The user's own Codex configuration applies: it is their session, with the hub's environment
  (its `CODEX_HOME`), not the flags the session was started with. An endpoint registered with
  `--profile NAME` runs `codex exec --profile NAME resume …`: Codex (0.171 and 0.174 read in
  their source) layers `CODEX_HOME/NAME.config.toml` over `config.toml`, under the `-c`
  overrides, so the sandbox mode below still wins. Anything else in the profile applies to
  the turns other agents ask for, as `config.toml` does (MCP servers, writable roots, network
  access): a profile for this is meant to name a provider and a model. Codex reads a profile file that is not there as
  empty, which would run the turn on the default config (a local model's thread on the
  default provider): the hub checks the file is there before each turn and fails the call
  with its own sentence when it is not. The sandbox is the
  endpoint's (`read-only` unless registered with `workspace-write`); the hub never asks for
  more, and never passes an approval or sandbox bypass. `--skip-git-repo-check`: registering
  DIR is the user's decision that turns run there, in a git repository or not (outside one, a
  `workspace-write` turn's changes have no undo). `--trust` is never passed: it would save
  trust for DIR in the user's Codex configuration.

  One turn at a time per session: a second `resume` exits 1 at once with "thread ID already
  has an active writer" on stderr. That is the busy case, retried later; if it stays busy the
  call fails with that reason. A known refusal before the turn starts (`@refusals`) fails the
  call with its own reason, and so does a known error event of a started turn (`@turn_errors`:
  Codex not logged in), whose text goes into the call's events. Any other failure fails the
  call with Codex's own error event when it printed one, else the exit status and the shape of stderr (its text can carry the
  turn's input or paths, and the answer goes to another agent); the stderr text itself is in
  the call's hub events (`codex_turn_failed`), for the person running the hub.
  """
  @behaviour Hub.Adapter
  @behaviour Hub.ThreadTurn.Runtime

  @impl true
  def deliver_request(call), do: enqueue(call, "request")

  # As for Amp: a waiting `hub` call takes the answer first, else a turn.
  @impl true
  def deliver_answer(call) do
    case Hub.Adapter.Session.offer_answer(call) do
      [] -> enqueue(call, "answer")
      :held -> Hub.Adapter.Session.held()
      _ -> :ok
    end
  end

  defp enqueue(call, mode), do: Hub.ThreadTurn.enqueue(__MODULE__, call, mode)

  # the runtime Hub.ThreadTurn runs turns with
  @impl Hub.ThreadTurn.Runtime
  def kind, do: "codex_thread"
  @impl Hub.ThreadTurn.Runtime
  def label, do: "Codex"
  @impl Hub.ThreadTurn.Runtime
  def via, do: "codex"
  @impl Hub.ThreadTurn.Runtime
  def worker, do: Hub.Workers.CodexTurn
  @impl Hub.ThreadTurn.Runtime
  def program, do: {Application.get_env(:hub, :codex_bin, "codex"), "HUB_CODEX_BIN"}

  @sandboxes ~w(read-only workspace-write)
  @doc "The sandbox modes an endpoint may run its turns in."
  def sandboxes, do: @sandboxes

  @doc """
  One turn. If the job dies first (its queue restarted while the hub runs), the watcher ends
  Codex's process group and removes both temp files: `Hub.Proc.watched/5`.
  """
  @impl Hub.ThreadTurn.Runtime
  def run(ep, prompt) do
    timeout = Hub.config()[:codex_turn_timeout_ms] || 1_800_000
    {bin, env} = program()

    case profile_check(ep.codex_profile) do
      :ok ->
        stderr =
          Path.join(System.tmp_dir!(), "hub-codex-#{System.pid()}-#{Ecto.UUID.generate()}.err")

        Hub.Proc.watched(bin, args(ep), [cd: ep.cwd, stderr_path: stderr], prompt, fn port, pid ->
          result = Hub.Proc.collect(port, pid, timeout, Hub.Proc.turn_output_max())

          errors = Hub.Proc.read_head(stderr)

          outcome(result, errors, timeout, ep.address)
        end)
        |> Hub.ThreadTurn.missing_cli(bin, env)

      {:error, :name} ->
        {:error,
         "the Codex profile this endpoint was registered with is not a profile name; " <>
           "the turn did not run (register it again with --profile)"}

      {:error, :missing} ->
        {:error,
         "the Codex profile this endpoint runs with is not in the Codex home of the user " <>
           "running the hub; the turn did not run, rather than run on the default Codex config"}
    end
  end

  @doc false
  def args(ep) do
    # the session id is a UUID (Hub.Endpoint), so it cannot read as an option
    sandbox = if ep.sandbox in @sandboxes, do: ep.sandbox, else: "read-only"

    ["exec"] ++
      profile_args(ep.codex_profile) ++
      ["resume", "--json", "--skip-git-repo-check", "-c", ~s(sandbox_mode="#{sandbox}")] ++
      [ep.address, "-"]
  end

  # `--profile` belongs to `codex exec`, not to its `resume` (not a global option there in
  # 0.171 or 0.174), so it goes before `resume`
  defp profile_args(nil), do: []

  defp profile_args(name) do
    if profile_name?(name),
      do: ["--profile", name],
      else: raise(ArgumentError, "not a Codex profile name")
  end

  # Codex's own rule for a `--profile` value (`ProfileV2Name`, codex-rs protocol
  # config_types.rs, 0.171 and 0.174): ASCII letters, digits, `_` and `-`. Narrower here: not
  # `-` first (never read as an option), at most 64.
  @profile ~r/\A[A-Za-z0-9_][A-Za-z0-9_-]{0,63}\z/

  @doc "Whether NAME is a Codex profile name the hub passes (`--profile NAME`)."
  def profile_name?(name), do: is_binary(name) and Regex.match?(@profile, name)

  @doc """
  Whether an endpoint's profile can be used: `:ok` for none (the default Codex config) or for
  a name whose file is in the Codex home of this process (`CODEX_HOME`, else `~/.codex`, as
  Codex finds it); else `{:error, :name}` or `{:error, :missing}`. A relative `CODEX_HOME` is
  `:missing`: Codex would read it from the turn's directory, not from here. Checked when an
  endpoint is saved and again before each turn; Codex reads the file a moment later.
  """
  def profile_check(nil), do: :ok

  def profile_check(name) do
    path = profile_name?(name) && profile_path(name)

    cond do
      not profile_name?(name) -> {:error, :name}
      is_binary(path) and File.regular?(path) -> :ok
      true -> {:error, :missing}
    end
  end

  @doc false
  def profile_path(name) do
    case System.get_env("CODEX_HOME") do
      dir when dir in [nil, ""] ->
        Path.join([System.user_home!(), ".codex", name <> ".config.toml"])

      dir ->
        if Path.type(dir) == :absolute, do: Path.join(dir, name <> ".config.toml")
    end
  end

  # `codex exec resume`'s refusal while another process runs a turn in the session
  @busy ~r/already has an active writer/

  @doc "Does this stderr say another turn is running in the session?"
  def busy?(stderr) when is_binary(stderr), do: Regex.match?(@busy, stderr)

  # Refusals Codex prints before a turn starts, in its own words (codex-cli 0.169.0), and how
  # the caller reads them. Anything else unknown keeps the stderr rule: its shape only.
  @refusals [
    # `--skip-git-repo-check` is always passed; a Codex that refuses anyway is another version
    {~r/^Not inside a trusted directory and --skip-git-repo-check was not specified/m,
     "Codex refused to run in a directory outside a git repository it trusts, although the " <>
       "hub passed --skip-git-repo-check"},
    # 0.171/0.174 (codex-rs config loader, read in the source): a `--profile` whose name
    # config.toml still has as a legacy `profile = "…"` or `[profiles.…]`
    {~r/--profile `[^`]*` cannot be used while .* contains legacy/,
     "Codex refused the endpoint's profile: config.toml still holds a legacy `profile` or " <>
       "`[profiles.…]` entry of that name, which must move into its own .config.toml"}
  ]

  # Errors of a started turn that Codex words for its own user, and how the caller reads them;
  # Codex's text goes into the call's events. Others ("You’ve hit your usage limit. …", an
  # expired or revoked refresh token) already say what to do and reach the caller as written.
  @turn_errors [
    # codex-cli 0.169.0 with no login: retries, then turn.failed with this text
    {~r/401 Unauthorized: Missing bearer or basic authentication/,
     "Codex is not logged in for the user running the hub; `codex login`, run as that " <>
       "user, fixes it"}
  ]

  @doc false
  def refusal(stderr) do
    Enum.find_value(@refusals, fn {re, reason} -> if Regex.match?(re, stderr), do: reason end)
  end

  @doc false
  def outcome(result, stderr, timeout, session) do
    case result do
      {:exit, 0, stdout} ->
        final_text(stdout)

      {:exit, code, stdout} ->
        cond do
          # the refusal comes before any turn starts: a turn that ran is never "busy"
          busy?(stderr) and not started?(stdout) ->
            {:busy, "Codex session #{session} is running another turn; wait for it to end"}

          error = error_text(stdout) ->
            turn_error("codex exited #{code}: ", error)

          # the stderr is Codex's own fixed text here, kept in the events all the same
          reason = not started?(stdout) && refusal(stderr) ->
            {:error, {:stderr, "codex exited #{code}: #{reason}", stderr}}

          true ->
            {:error, {:stderr, "codex exited #{code}#{shape(stderr)}", stderr}}
        end

      {:timeout, _} ->
        {:error, "Codex turn timed out after #{timeout} ms"}
    end
  end

  @doc """
  The answer of a finished `codex exec --json` turn: the last `agent_message` of the turn,
  once `turn.completed` was seen. A failed turn (`turn.failed`, an `error` event) gives
  Codex's error text, or for a known one (`@turn_errors`) the plain reason with that text.
  """
  def final_text(stdout) do
    events = events(stdout)
    types = Enum.map(events, & &1["type"])

    texts =
      for %{"type" => "item.completed", "item" => %{"type" => "agent_message", "text" => t}} <-
            events,
          is_binary(t),
          String.trim(t) != "",
          do: t

    # a finished turn with a message wins over an error event Codex printed on the way
    cond do
      "turn.completed" in types and texts != [] -> {:ok, List.last(texts)}
      error = error_text(stdout) -> turn_error("", error)
      "turn.completed" not in types -> {:error, "Codex ended without finishing the turn"}
      true -> {:error, "Codex turn produced no message"}
    end
  end

  # a known error in plain words, Codex's own text kept for the events; else Codex's text
  defp turn_error(prefix, error) do
    case Enum.find(@turn_errors, fn {re, _} -> Regex.match?(re, error) end) do
      {_, reason} -> {:error, {:stderr, prefix <> reason, error}}
      nil -> {:error, prefix <> error}
    end
  end

  defp started?(stdout),
    do: Enum.any?(events(stdout), &(&1["type"] in ["thread.started", "turn.started"]))

  # Codex's own error events (not anything the model wrote), first 300 bytes of the last one
  defp error_text(stdout) do
    stdout
    |> events()
    |> Enum.flat_map(fn
      %{"type" => "turn.failed", "error" => %{"message" => m}} when is_binary(m) -> [m]
      %{"type" => "error", "message" => m} when is_binary(m) -> [m]
      _ -> []
    end)
    |> List.last()
    |> case do
      nil -> nil
      m -> m |> Hub.Thread.printable() |> String.slice(0, 300)
    end
  end

  defp events(stdout) do
    for line <- String.split(stdout, "\n", trim: true),
        {:ok, %{} = e} <- [JSON.decode(line)],
        do: e
  end

  defp shape(""), do: " and printed nothing on stderr"

  defp shape(stderr) do
    lines = stderr |> String.split("\n", trim: true) |> length()
    " (stderr: #{lines} line(s), #{byte_size(stderr)} bytes, kept in the call's hub events)"
  end
end

defmodule Hub.Workers.CodexTurn do
  @moduledoc """
  Runs one headless turn in a registered Codex session for a hub call, by the rules of
  `Hub.ThreadTurn` (one turn per call, busy retries, orphans never re-run).
  """
  use Oban.Worker, queue: :hub, max_attempts: 1, unique: Hub.ThreadTurn.unique()

  @impl true
  def perform(job), do: Hub.ThreadTurn.perform(Hub.Adapter.CodexThread, job)

  @doc "On hub boot: see `Hub.ThreadTurn.reconcile_orphans/1`."
  def reconcile_orphans, do: Hub.ThreadTurn.reconcile_orphans(Hub.Adapter.CodexThread)
end
