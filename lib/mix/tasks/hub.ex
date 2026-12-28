defmodule Mix.Tasks.Hub.Endpoints do
  @shortdoc "List every endpoint the hub can reach (sessions, Amp threads, peers)"
  @moduledoc """
  usage: mix hub.endpoints

  Lists every name the hub can reach, one row each: sessions, Amp and Codex threads,
  and the names peer hubs report (it asks each peer hub over the network). Columns:
  name, kind, harness, host, online, last seen, description.

  It has no option of its own and changes nothing.
  """
  use Mix.Task

  @switches []
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: list(argv)
  end

  defp list(argv) do
    {_opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.endpoints")
    if args != [], do: Hub.CLI.usage_fail!(@moduledoc, "hub.endpoints")
    Hub.CLI.start_quiet!()

    Hub.directory()
    |> Enum.map(&row/1)
    |> Hub.CLI.table(~w(name kind harness host online last_seen description))
  end

  # A thread (Amp, Codex) is woken per request: "on request", or why it cannot be.
  defp online(%{woken: true, online: true}), do: "on request"
  defp online(%{woken: true} = e), do: "no: " <> (e[:offline_reason] || "cannot be woken")
  defp online(e), do: if(e[:online], do: "yes", else: "no")

  # A description is agent text: no terminal escapes.
  @doc false
  def row(e) do
    [
      e.name,
      e.kind,
      e[:harness],
      e.host,
      online(e),
      if(e[:never_attached], do: "never", else: e[:last_seen_at]),
      e[:description] && Hub.Thread.printable(e[:description])
    ]
  end
end

defmodule Mix.Tasks.Hub.Calls do
  @shortdoc "Recent hub calls"
  @moduledoc """
  usage: mix hub.calls [--limit N]

  Lists the hub's latest calls, newest first: id, from, to, hop, status, whether the answer
  was handed back (or the hub gave up), when it was asked, and the request's first 60
  characters.

    --limit N   how many calls (default 30)

  It changes nothing.
  """
  use Mix.Task

  @switches [limit: :integer]
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: list(argv)
  end

  defp list(argv) do
    {opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.calls")

    if args != [], do: Hub.CLI.usage_fail!(@moduledoc, "hub.calls")

    Hub.CLI.start_quiet!()

    Hub.recent_calls(opts[:limit] || 30)
    |> Enum.map(&row/1)
    |> Hub.CLI.table(~w(id from to hop status handed_back created request))
  end

  # The request is agent text: no terminal escapes.
  @doc false
  def row(c) do
    [
      c.id,
      c.from_name,
      c.to_name,
      c.hop,
      c.status,
      cond do
        c.answer_delivered_at -> "yes"
        Hub.gave_up?(c) -> "gave up"
        true -> nil
      end,
      c.inserted_at,
      c.body |> Hub.Thread.printable() |> String.slice(0, 60)
    ]
  end
end

defmodule Mix.Tasks.Hub.Call do
  @shortdoc "Show one hub call with its ledger"
  @moduledoc """
  usage: mix hub.call ID

  Prints one call (an id `hub.calls` lists, 12 or #12) as JSON, then its ledger: one line per event,
  oldest first, with its time, kind, sender and the start of its text.

  It has no option of its own and changes nothing.
  """
  use Mix.Task

  @switches []
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: show(argv)
  end

  defp show(argv) do
    {_opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.call")

    id =
      with [arg] <- args, {id, ""} <- Integer.parse(String.trim_leading(arg, "#")) do
        id
      else
        _ -> Hub.CLI.usage_fail!(@moduledoc, "hub.call")
      end

    Hub.CLI.start_quiet!()
    call = Hub.repo().get(Hub.Call, id) || Hub.CLI.fail!("no call #{id}")
    Hub.CLI.info(call_json(call))

    Enum.each(event_lines(call.id), &Hub.CLI.info/1)
  end

  @doc false
  def event_lines(id) do
    for e <- Hub.events(id), e.kind not in Hub.Timeline.diagnostic_kinds(), do: event_line(e)
  end

  # JSON escapes C0 controls but not C1 or bidi controls: the text fields go through printable.
  @doc false
  def call_json(call) do
    call
    |> Map.from_struct()
    |> Map.drop([:__meta__])
    |> Map.new(fn
      {k, v} when is_binary(v) -> {k, Hub.Thread.printable(v)}
      kv -> kv
    end)
    |> Jason.encode!(pretty: true)
  end

  # Event bodies are agent text (requests, reasons, a turn's error): no terminal escapes.
  @doc false
  def event_line(e) do
    body = e.body && e.body |> Hub.Thread.printable() |> String.slice(0, 200)
    "#{e.inserted_at}  #{e.kind}  #{e.sender_kind}/#{e.sender_principal}  #{body}"
  end
end

defmodule Mix.Tasks.Hub.RegisterAmp do
  @shortdoc "Register an Amp thread as a hub endpoint"
  @moduledoc """
  usage: mix hub.register_amp NAME T-… --cwd DIR [--description TEXT]

  Writes the endpoint NAME, an Amp thread (its id, T-…), to the hub's database, or makes the
  endpoint already named NAME into this one. Requests to NAME then start a headless turn in
  that thread, run in DIR; the turn's final text is the answer. The thread must not be open
  in an interactive Amp when a request arrives (Amp allows one executor per thread). There
  is no --dry-run; `mix hub.unregister NAME` takes it out.

    --cwd DIR            the folder the turns run in (required)
    --description TEXT   a line listed with NAME (`mix hub.endpoints`)
  """
  use Mix.Task

  @switches [cwd: :string, description: :string]
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: register(argv)
  end

  defp register(argv) do
    {opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.register_amp")

    [name, thread] =
      if length(args) == 2 and opts[:cwd],
        do: args,
        else: Hub.CLI.usage_fail!(@moduledoc, "hub.register_amp")

    Hub.CLI.start_quiet!(:info)

    case Hub.register(%{
           name: name,
           kind: "amp_thread",
           address: thread,
           cwd: opts[:cwd] && Path.expand(opts[:cwd]),
           harness: "amp",
           description: opts[:description]
         }) do
      {:ok, ep} -> Hub.CLI.info("registered #{ep.name} -> #{ep.address} in #{ep.cwd}")
      {:error, reason} -> Hub.CLI.fail!(reason)
    end
  end
end

defmodule Mix.Tasks.Hub.RegisterCodex do
  @shortdoc "Register a Codex session as a hub endpoint"
  @moduledoc """
  usage: mix hub.register_codex NAME SESSION_ID --cwd DIR [--sandbox read-only|workspace-write]
                                [--description TEXT] [--profile PROFILE]

  Writes the endpoint NAME, a Codex session, to the hub's database, or makes the endpoint
  already named NAME into this one. There is no --dry-run; `mix hub.unregister NAME` takes
  it out.

    --cwd DIR            the folder the turns run in (required)
    --sandbox MODE       read-only (the default) or workspace-write
    --profile PROFILE    run the turns with `codex exec --profile PROFILE` (below)
    --description TEXT   a line listed with NAME (`mix hub.endpoints`)

  Requests to NAME wake that Codex session with a headless turn (`codex exec resume`, run in
  DIR, an existing directory outside the release, with your own Codex configuration); its
  last message is the answer. Turns run in a read-only sandbox unless registered with
  `--sandbox workspace-write`. SESSION_ID is the id `codex exec --json` prints in
  `thread.started` (also shown by `codex resume`). One turn at a time: while the session runs
  a turn, a request waits and is retried.

  Turns run with the Codex config of the user running the hub, not with the flags the session
  was started with (a model, `--oss`, `--local-provider`). `--profile PROFILE` runs them with
  `codex exec --profile PROFILE`, which layers `CODEX_HOME/PROFILE.config.toml` over it: name
  the provider a local-model session uses there, or its turns run on your default provider.
  The file must be there when you register and before each turn (Codex itself would read a
  missing one as empty). We have not checked whether `codex exec resume` keeps a session's own
  provider without one.

  DIR need not be in a git repository: registering it is the decision that turns run there
  (the hub passes `--skip-git-repo-check`). Outside git, a `workspace-write` turn's changes
  have no undo, and a `workspace-write` DIR may not be at or above your home directory or
  Codex's (`CODEX_HOME`).
  """
  use Mix.Task

  @switches [cwd: :string, sandbox: :string, profile: :string, description: :string]
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: register(argv)
  end

  defp register(argv) do
    {opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.register_codex")

    # --cwd is required: the directory is the point of the registration (a default of the
    # current directory was the release itself when run as bin/hubctl)
    [name, session] =
      if length(args) == 2 and opts[:cwd],
        do: args,
        else: Hub.CLI.usage_fail!(@moduledoc, "hub.register_codex")

    # an empty one would be stored as none: the default config, not what was asked for
    if opts[:profile] == "", do: Hub.CLI.fail!("--profile needs a profile name")

    Hub.CLI.start_quiet!(:info)

    case Hub.register(attrs(name, session, opts)) do
      {:ok, ep} ->
        Hub.CLI.info(
          "registered #{ep.name} -> Codex #{ep.address} in #{ep.cwd} (#{ep.sandbox}, " <>
            config_note(ep.codex_profile) <> ")"
        )

      {:error, reason} ->
        Hub.CLI.fail!(reason)
    end
  end

  @doc false
  def attrs(name, session, opts) do
    %{
      name: name,
      kind: "codex_thread",
      address: session,
      cwd: Path.expand(opts[:cwd] || File.cwd!()),
      sandbox: opts[:sandbox] || "read-only",
      codex_profile: opts[:profile],
      harness: "codex",
      description: opts[:description]
    }
  end

  @doc "Which Codex config an endpoint's turns run with, for the registration line."
  def config_note(nil), do: "your default Codex config"
  def config_note(profile), do: "Codex profile #{profile}"
end

defmodule Mix.Tasks.Hub.RegisterSession do
  @shortdoc "Register a session name before its first attach, so requests to it wait"
  @moduledoc """
  usage: mix hub.register_session NAME [--description TEXT]

  Writes the session name NAME to the hub's database before any session attaches as it, so
  requests to NAME are kept until one does. The first attach claims the name and gets its
  secret, as for a name never seen before. A name that is there already is refused and
  nothing changes. There is no --dry-run; `mix hub.unregister NAME` takes it
  out.

    --description TEXT   a line listed with NAME (`mix hub.endpoints`)
  """
  use Mix.Task

  @switches [description: :string]
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: register(argv)
  end

  defp register(argv) do
    {opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.register_session")

    [name] =
      if length(args) == 1,
        do: args,
        else: Hub.CLI.usage_fail!(@moduledoc, "hub.register_session")

    Hub.CLI.start_quiet!(:info)

    case Hub.register_session(name, opts[:description]) do
      {:ok, ep} -> Hub.CLI.info("registered #{ep.name}; requests wait until it attaches")
      {:error, reason} -> Hub.CLI.fail!(reason)
    end
  end
end

defmodule Mix.Tasks.Hub.Unregister do
  @shortdoc "Remove a session, person, Amp thread or Codex thread endpoint"
  @moduledoc """
  usage: mix hub.unregister NAME

  Deletes the endpoint NAME from the hub's database. A person cannot be removed while
  questions to or from them are open. The ledger and local secret file stay in place.
  There is no --dry-run: `mix hub.endpoints` lists what is there.

  It has no option of its own.
  """
  use Mix.Task

  @switches []
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: unregister(argv)
  end

  defp unregister(argv) do
    {_opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.unregister")

    name =
      case args do
        [name] -> name
        _ -> Hub.CLI.usage_fail!(@moduledoc, "hub.unregister")
      end

    Hub.CLI.start_quiet!(:info)

    case Hub.unregister(name) do
      {:ok, _} -> Hub.CLI.info("removed #{name}")
      {:error, reason} -> Hub.CLI.fail!(reason)
    end
  end
end

defmodule Mix.Tasks.Hub.Thread do
  @shortdoc "Show one conversation through the hub as a tree (text, colour or inline image)"
  @moduledoc """
  usage: mix hub.thread CALL [--plain | --image | --svg PATH | --png PATH]

  Any call of the thread works (12 or #12); the tree starts at its root and shows every call
  made on its behalf and the answers. The tree quotes each answer as one short line; the text
  output then prints the given call's answer in full
  when the tree cut it short. Without an option: coloured text on a terminal, plain text when
  piped.

    --plain      plain text, on a terminal too
    --image      a picture drawn inline with the kitty graphics protocol (Rex, kitty,
                 Ghostty, WezTerm); needs rsvg-convert (brew install librsvg)
    --svg PATH   write the picture to PATH as SVG (e.g. for `rexshow add`)
    --png PATH   write it to PATH as PNG; needs rsvg-convert

  It changes nothing in the hub's database; --svg and --png write PATH, replacing a file
  that is there.
  """
  use Mix.Task
  alias Hub.Thread.Render

  @switches [plain: :boolean, image: :boolean, svg: :string, png: :string]
  @doc false
  def switches, do: @switches
  @doc "This task's help: its @moduledoc, in the caller's form (`Hub.CLI.for_caller/1`)."
  def help, do: Hub.CLI.for_caller(@moduledoc)

  @impl true
  def run(argv) do
    if Hub.CLI.help?(argv), do: Hub.CLI.info(help()), else: show(argv)
  end

  defp show(argv) do
    {opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.thread")

    id =
      with [arg] <- args, {id, ""} <- Integer.parse(String.trim_leading(arg, "#")) do
        id
      else
        _ -> Hub.CLI.usage_fail!(@moduledoc, "hub.thread")
      end

    # Debug query logs go to stdout and would corrupt the tree or the image escapes.
    Hub.CLI.start_quiet!()

    rows =
      case Hub.Thread.build(id) do
        {:ok, thread} -> Hub.Thread.rows(thread)
        {:error, reason} -> Hub.CLI.fail!(reason)
      end

    cond do
      opts[:svg] ->
        File.write!(opts[:svg], Render.svg(rows))
        Hub.CLI.info("wrote #{opts[:svg]}")

      opts[:png] ->
        File.write!(opts[:png], png!(rows))
        Hub.CLI.info("wrote #{opts[:png]}")

      opts[:image] ->
        svg = Render.svg(rows)
        [_, w] = Regex.run(~r/width="(\d+)"/, svg)

        cols =
          case :io.columns() do
            {:ok, c} -> c
            _ -> 120
          end

        cols = min(cols - 1, max(40, round(String.to_integer(w) / 8)))
        IO.binwrite(Render.kitty(png!(rows, svg), cols) <> "\n")

      true ->
        IO.write(Render.text(rows, ansi: !opts[:plain] and IO.ANSI.enabled?()))
        if full = Hub.Thread.full_answer(id), do: IO.write("\n" <> full)
    end
  end

  defp png!(rows, svg \\ nil) do
    case Render.png(svg || Render.svg(rows)) do
      {:ok, png} -> png
      {:error, reason} -> Hub.CLI.fail!(reason)
    end
  end
end
