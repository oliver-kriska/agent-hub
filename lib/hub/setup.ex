defmodule Hub.Setup do
  require Logger

  @moduledoc """
  The work of `hub.setup`: put every skill the release ships into `~/.claude/skills/` (today
  `hub`) and every Amp plugin file into `~/.config/amp/plugins/` (today `hub-inbox.ts`), as
  links into a release or a checkout (or, with `--copy`, as copies). Nothing else in the
  home directory is written. The skills, and Claude Code's lines in the text after, only when
  Claude Code is there (its folder, `~/.claude` or `CLAUDE_CONFIG_DIR`, or `claude` on
  PATH); the Amp plugin, and Amp's lines, only when Amp is there (`~/.config/amp`, or `amp`
  on PATH): every run says which it found, so a machine without one gets nothing of it from
  this command. A run records the choice in the data directory, and
  `refresh/1` repeats it at every hub start.

  A destination is one of:
  - nothing: the link (or copy) is made, with its parent directory;
  - ours and right: left as it is, and said so;
  - ours and out of date: replaced. A link is ours when it points at the skill or plugin
    inside a release or checkout of this hub, or at such a path that no longer exists where a
    release used to be (a Homebrew keg, `opt/agent-hub/libexec`, an unpacked `agent-hub-<version>`,
    or this home's archive link at `~/.local/agent-hub/current`).
    A copy is ours when this module made it (a marker file in the skill's copy, a first
    comment line in the plugin's copy);
  - anything else: not touched, and the run changes nothing; `--force` replaces it.

  The plan for every destination is made first, and `hub.setup` writes nothing when one
  refuses (the refresh at start leaves that one alone and does the rest).

  Claude Code's hook entries for `hub wait-hook` (`Hub.Setup.Hooks`) are opt-in: a plain run
  only says whether they are in Claude Code's settings, `hooks: :add` (`--hooks`) adds them,
  and the hub's user-scope MCP server through `claude mcp add` (`Hub.Setup.Claude`), as part
  of the usual setup (the settings are written first, before any link or copy, so a
  refused write changes nothing), `hooks: :remove` (`--remove-hooks`) takes them out and
  does nothing else: it says the MCP server stays, when there is one, with the line that
  removes it. A settings file its owner cannot write is refused, on a dry run too. The
  refresh at start never adds the first two (SessionStart, Stop). Where both are there and
  run this install's client, it adds the re-arm entries after each tool call (PostToolUse,
  PostToolUseFailure) once per install, in the settings file `--hooks` recorded, when
  `claude --version` reads 2.1.139 or newer (`refresh/2`). `--hooks` adds them under the same
  version rule, `rearm: true` (`--rearm`) whatever the version; either records the add
  (`rearm_added`), after which the refresh leaves the file alone. `rearm: false`
  (`--no-rearm`, `hooks: :rearm_off` without `--hooks`) takes those two out and records the
  choice; neither `--hooks` nor the refresh adds them again until `--rearm`.

  Codex's part (`Hub.Setup.Codex`) is opt-in the same way: a plain run says whether it is
  in Codex's home (nothing when there is no Codex home), `codex: :add` (`--codex`) adds the
  MCP server to `config.toml` and the hooks to `hooks.json` as part of the usual setup,
  written before any link, and `codex: :remove` (`--remove-codex`) takes them out and does
  nothing else. Neither is part of the record.

  The permission rules for the hub's own tools in Claude Code and Codex (`Hub.Setup.Allow`)
  come only with `claude_allow:` (`--hooks --allow-tools[=…]`) or `codex_allow:`
  (`--codex --allow-tools[=…]`): `:read`, `:reply`, `:all`, or `:off` (`--no-allow-tools`).
  Each is written after its harness's own change to the same file, and recorded
  (`claude_allow`, `codex_allow`) with the rules setup wrote; `hooks: :remove` takes the
  recorded Claude Code rules out too. The refresh at start never writes them.

  Antigravity's part (`Hub.Setup.Antigravity`) is opt-in too, in `~/.gemini/config/`: a
  plain run says whether the MCP server is there (nothing without that folder),
  `antigravity: :add` (`--antigravity`) adds it, written before any link, and links the hub
  skill into `~/.gemini/config/skills/` as one more item; `antigravity: :remove`
  (`--remove-antigravity`) takes out the server, the hook and that link, and does nothing
  else. The files are not part of the record. The link is renewed at start, like the others,
  once it is there.

  OpenCode (`--opencode`) gets the inbox plugin, the skill and a local MCP server. Only
  `--allow-tools` adds permissions. `--remove-opencode` removes that server, rules we
  recorded writing, and the two links. The refresh never changes OpenCode's config.
  """

  alias Hub.Setup.OpenCode

  @copy_marker ".agent-hub-setup"
  @copy_header "// Copied by agent-hub hub.setup"

  @record "hub-setup.json"

  # (tests may add `data_dir:`, where the record goes, and `settings:`, Claude Code's file)
  @type opts :: %{
          home: String.t(),
          kind: :release | :checkout,
          root: String.t(),
          link_root: String.t(),
          stable?: boolean(),
          client: String.t(),
          mode: :link | :copy | :remove,
          force: boolean(),
          dry_run: boolean(),
          command: String.t(),
          hooks: nil | :add | :remove | :rearm_off,
          codex: nil | :add | :remove,
          codex_home: String.t(),
          opencode: nil | :add | :remove,
          opencode_config: String.t(),
          opencode_allow: nil | :read | :reply | :all | :off,
          antigravity: nil | :add | :remove,
          claude_allow: nil | :read | :reply | :all | :off,
          codex_allow: nil | :read | :reply | :all | :off,
          antigravity_config: String.t(),
          amp: String.t() | nil,
          claude: String.t() | nil,
          claude_json: String.t(),
          amp_settings: String.t()
        }

  @doc """
  The path that stays the same across upgrades for the release at `root`: the first of
  `candidates` that is the same directory as `root` (links followed), or nil.
  """
  @spec stable_root(String.t(), [String.t() | nil]) :: String.t() | nil
  def stable_root(root, candidates) do
    Enum.find(candidates, &(present?(&1) and same_file?(&1, root)))
  end

  @doc """
  The version-free path of the release at `root` for a user whose home is `home`: Homebrew's
  opt path (which its wrappers pass as `HUB_STABLE_ROOT`) or `~/.local/agent-hub/current`, when
  that is this release; else nil. `env` stands for `HUB_STABLE_ROOT`.
  """
  @spec release_stable_root(String.t(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def release_stable_root(root, home, env \\ System.get_env("HUB_STABLE_ROOT")),
    do: stable_root(root, [env, home && Path.join(home, ".local/agent-hub/current")])

  @doc """
  The command that starts the hub of the release at `root`, as the hub client names it: from
  the version-free path (Homebrew's `bin/hubd` wrapper for its opt path), else the release's
  own `bin/hubd`.
  """
  @spec release_start_command(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def release_start_command(root, home, env \\ System.get_env("HUB_STABLE_ROOT")) do
    hubd = release_hubd(root, home, env)
    "`#{hubd} start`"
  end

  @doc "The `bin/hubd` a person types for the release at `root` (as above), sh-quoted."
  @spec release_hubd(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def release_hubd(root, home, env \\ System.get_env("HUB_STABLE_ROOT")) do
    stable = release_stable_root(root, home, env)

    wrapper =
      stable && stable =~ ~r{/opt/agent-hub/libexec\z} && Path.expand("../../../bin/hubd", stable)

    hubd =
      if wrapper && File.regular?(wrapper),
        do: wrapper,
        else: Path.join(stable || root, "bin/hubd")

    sh_quote(hubd)
  end

  @doc "Whether `a` and `b` are the same file or directory, links followed (sh's `-ef`)."
  @spec same_file?(String.t(), String.t()) :: boolean()
  def same_file?(a, b) do
    with {:ok, sa} <- File.stat(a), {:ok, sb} <- File.stat(b) do
      {sa.major_device, sa.minor_device, sa.inode} == {sb.major_device, sb.minor_device, sb.inode}
    else
      _ -> false
    end
  end

  @doc """
  Run it: print what is done (or, with `dry_run`, what would be done) for each destination,
  then the next steps. Fails through `Hub.CLI.fail!/1`, writing nothing, when a destination
  holds something that is not ours and `force` is off.
  """
  @spec run(opts()) :: :ok
  def run(opts) do
    opts = defaults(opts)

    # a removal flag does that one thing and nothing else
    removal = Enum.find([:hooks, :codex, :antigravity, :opencode], &(opts[&1] == :remove))
    # without Claude Code's version: read only once nothing refuses the run (`settle_hooks/2`)
    hooks = if removal in [nil, :hooks], do: hooks_plan(Map.put(opts, :version_later, true))
    codex = if removal in [nil, :codex], do: codex_plan(opts), else: :none
    antigravity = if removal in [nil, :antigravity], do: antigravity_plan(opts), else: :none

    run(opts, removal, hooks, codex, antigravity)
  end

  @doc """
  `opts` with what a run fills in when it is missing: the files of each harness, Amp found or
  not, and the listening choice (this run's, else the recorded one, else the entry's). Reads,
  writes nothing;
  `hub.doctor` (`Hub.Doctor`) starts from it too.
  """
  def defaults(opts) do
    opts
    |> Map.put_new(:hooks, nil)
    |> Map.put_new(:codex, nil)
    |> Map.put_new(:opencode, nil)
    |> Map.put_new(:opencode_allow, nil)
    |> Map.put_new_lazy(:opencode_config, fn -> OpenCode.config_dir(opts.home, nil) end)
    |> Map.put_new_lazy(:settings, fn -> Hub.Setup.Hooks.settings_path(opts.home) end)
    |> Map.put_new_lazy(:codex_home, fn -> Hub.Setup.Codex.home(opts.home) end)
    |> Map.put_new(:antigravity, nil)
    |> Map.put_new_lazy(:antigravity_config, fn ->
      Hub.Setup.Antigravity.config_dir(opts.home)
    end)
    |> Map.put_new(:antigravity_allow, false)
    |> Map.put_new(:claude_allow, nil)
    |> Map.put_new(:codex_allow, nil)
    |> Map.put_new_lazy(:antigravity_cli, fn -> Hub.Setup.Antigravity.cli_dir(opts.home) end)
    |> listen_choice()
    |> rearm_choice()
    |> Map.put_new_lazy(:amp, fn -> find_amp(opts.home) end)
    |> Map.put_new_lazy(:claude_code, fn ->
      settings = Map.get(opts, :settings) || Hub.Setup.Hooks.settings_path(opts.home)
      find_claude_code(claude_dirs(opts.home, settings))
    end)
    # `claude` runs only when the caller found it (`context/3`)
    |> Map.put_new(:claude, nil)
    |> Map.put_new_lazy(:claude_json, fn -> Hub.Setup.Claude.config_path(opts.home) end)
    |> Map.put_new_lazy(:amp_settings, fn -> Hub.Setup.Amp.settings_path(opts.home) end)
  end

  defp run(opts, removal, hooks, codex, antigravity) do
    plan =
      case removal do
        nil ->
          Enum.map(items(opts), &plan_item(&1, opts))

        :antigravity ->
          remove = %{opts | mode: :remove}
          for item <- antigravity_items(remove), do: plan_item(item, remove)

        :opencode ->
          remove = %{opts | mode: :remove}
          for item <- opencode_items(remove), do: plan_item(item, remove)

        _ ->
          nil
      end

    claude_allow = claude_allow_plan(opts, hooks)
    codex_allow = codex_allow_plan(opts, codex)
    opencode = opencode_plan(opts)
    check_plans!(opts, plan, hooks, codex, antigravity, opencode, [claude_allow, codex_allow])
    hooks = settle_hooks(opts, hooks)
    claude_allow = settle_allow(opts, hooks, claude_allow)
    # the choice goes before its rules do: a run that stops halfway leaves none to re-add
    if opts.antigravity == :remove and not opts.dry_run, do: forget_allow!(opts)
    written = write_hooks(opts, hooks)
    written = write_allow(opts, claude_allow, :claude_allow, written)
    opts = Map.put(opts, :hooks_now, hooks_now(opts, hooks))
    codex_drop = codex_drop(opts, codex)
    write_codex(opts, codex, written)
    written = written ++ changed_paths(opts, codex)
    written = write_allow(opts, codex_allow, :codex_allow, written)

    if codex_drop != nil and not opts.dry_run,
      do: put_record!(opts, "codex_allow", nil)

    write_antigravity(opts, antigravity, written)
    written = written ++ changed_paths(opts, antigravity)
    written = write_allow(opts, opencode, :opencode_allow, written)

    # the links this run makes, replaces or takes out
    relinked =
      for {_name, step} <- plan || [],
          elem(step, 0) in [:make, :replace, :remove],
          do: step_path(step)

    opencode_linked? = Enum.any?(relinked, &under?(&1, opts.opencode_config))

    cond do
      opts.hooks == :remove ->
        if not opts.dry_run and match?({:change, _, _, [_ | _]}, hooks),
          do: forget_rearm_added!(opts)

        run_hooks(hooks, opts)
        Enum.each(allow_lines(claude_allow, opts), &Hub.CLI.info/1)
        Hub.CLI.info(if(opts.dry_run, do: "dry run: nothing changed", else: "done"))
        if line = Hub.Setup.Claude.stays_line(opts), do: Hub.CLI.info(line)

      opts.codex == :remove ->
        {lines, [last]} = Enum.split(Hub.Setup.Codex.report(opts, codex), -1)
        Enum.each(lines ++ codex_drop_lines(codex_drop, opts) ++ [last], &Hub.CLI.info/1)

      opts.antigravity == :remove ->
        carry_out(plan, opts, written)
        Enum.each(Hub.Setup.Antigravity.report(opts, antigravity), &Hub.CLI.info/1)

      opts.opencode == :remove ->
        carry_out(plan, opts, written)
        Enum.each(OpenCode.report(opencode, opts, opencode_linked?), &Hub.CLI.info/1)
        Hub.CLI.info(if(opts.dry_run, do: "dry run: nothing changed", else: "done"))

      true ->
        carry_out(plan, opts, written)

        unless opts.mode == :remove do
          Hub.CLI.info(claude_line(opts))
          Hub.CLI.info(amp_line(opts))
        end

        unless opts.dry_run, do: record!(opts, antigravity)

        run_hooks(hooks, opts)
        mcp = if opts.hooks == :add, do: Hub.Setup.Claude.plan(opts)
        mcp_done? = mcp != nil and mcp_step(mcp, opts)
        Enum.each(allow_lines(claude_allow, opts), &Hub.CLI.info/1)
        Enum.each(Hub.Setup.Codex.report(opts, codex), &Hub.CLI.info/1)
        Enum.each(allow_lines(codex_allow, opts), &Hub.CLI.info/1)
        Enum.each(OpenCode.report(opencode, opts, opencode_linked?), &Hub.CLI.info/1)

        choices = for {:ok, p} <- [claude_allow, codex_allow, opencode], p.choice != nil, do: p

        Enum.each(
          Hub.Setup.Allow.closing(choices, opts),
          &Hub.CLI.info/1
        )

        if opts.mode == :remove do
          report_kept(opts, antigravity)
        else
          Enum.each(Hub.Setup.Antigravity.report(opts, antigravity), &Hub.CLI.info/1)
        end

        # Claude Code's and Amp's: Antigravity's report names its own restart
        changed? =
          Enum.any?(relinked, fn path ->
            not under?(path, opts.antigravity_config) and not under?(path, opts.opencode_config)
          end) or
            match?({:change, _, _, [_ | _]}, hooks) or match?({:run, _}, mcp) or
            match?({:ok, %{action: :write}}, claude_allow)

        Hub.CLI.info(after_text(Map.merge(opts, %{mcp_done?: mcp_done?, changed?: changed?})))
    end

    :ok
  end

  # Codex's files name the client by path from now on, as the hooks do.
  defp codex_plan(%{codex: :add} = opts) do
    with :ok <- stable_client(opts), do: Hub.Setup.Codex.plan(opts)
  end

  defp codex_plan(%{codex: nil} = opts) do
    Hub.Setup.Codex.plan(opts)
  rescue
    # a plain run only reports, and never fails over Codex
    e -> {:status, {:error, Exception.message(e)}, {:error, Exception.message(e)}}
  end

  defp codex_plan(opts), do: Hub.Setup.Codex.plan(opts)

  defp write_codex(opts, codex, written) do
    with {:error, why} <- Hub.Setup.Codex.write(opts, codex, written),
         do: Hub.CLI.fail!("stopped: #{why}")
  end

  # Antigravity's files name the client by path, as Codex's do.
  defp antigravity_plan(%{antigravity: :add} = opts) do
    with :ok <- stable_client(opts), do: Hub.Setup.Antigravity.plan(opts)
  end

  defp antigravity_plan(%{antigravity: nil} = opts) do
    Hub.Setup.Antigravity.plan(opts)
  rescue
    # a plain run only reports, and never fails over Antigravity
    e -> {:status, {:error, Exception.message(e)}, {:ok, :absent}}
  end

  defp antigravity_plan(opts), do: Hub.Setup.Antigravity.plan(opts)

  defp write_antigravity(opts, antigravity, written) do
    with {:error, why} <- Hub.Setup.Antigravity.write(opts, antigravity, written),
         do: Hub.CLI.fail!("stopped: #{why}")
  end

  # the files a Codex or Antigravity plan writes, for a later step's error text
  defp changed_paths(%{dry_run: true}, _plan), do: []

  defp changed_paths(_opts, {:change, changes}),
    do: for(c <- changes, c.action != :none, do: c.path)

  defp changed_paths(_opts, _plan), do: []

  defp opencode_plan(%{opencode: nil}), do: nil

  defp opencode_plan(opts) do
    with :ok <- if(opts.opencode == :add, do: stable_client(opts), else: :ok) do
      OpenCode.plan(opts, record(opts[:data_dir] || data_dir())["opencode_allow"])
    end
  end

  defp under?(path, dir), do: String.starts_with?(path, dir <> "/")

  defp check_plans!(opts, plan, hooks, codex, antigravity, opencode, allows) do
    blocked = for {:blocked, why} <- [hooks, codex, antigravity, opencode], uniq: true, do: why
    allow_errors = for {:error, why} <- [opencode | allows], do: why

    settings =
      for {:error, why} <- [hooks],
          opts.hooks != nil,
          do: "#{Hub.CLI.home(opts.settings)}: #{why}"

    codex_errors =
      for {:refused, reasons, _} <- [codex, antigravity], reason <- reasons, do: reason

    items =
      for {_, {:refuse, dest, what}} <- plan || [], do: "#{Hub.CLI.home(dest)} holds #{what}"

    unchecked =
      for {_, {:unchecked, dest, why}} <- plan || [],
          do: "#{Hub.CLI.home(dest)} #{why}; nothing changed there"

    item_errors =
      unchecked ++
        if items == [],
          do: [],
          else: [
            Enum.join(items, "; ") <>
              ", not a link of this hub's. Move it away, or run #{opts.command} again with --force to replace it."
          ]

    case blocked ++ settings ++ codex_errors ++ allow_errors ++ item_errors do
      [] ->
        :ok

      reasons ->
        if plan && opts.antigravity != :remove && opts.opencode != :remove,
          do: show_items(plan, %{opts | dry_run: true})

        preview_hooks(opts, hooks)
        Enum.each(Hub.Setup.Codex.preview(opts, codex), &Hub.CLI.info/1)
        Enum.each(Hub.Setup.Antigravity.preview(opts, antigravity), &Hub.CLI.info/1)
        Enum.each(OpenCode.report(opencode, %{opts | dry_run: true}), &Hub.CLI.info/1)

        for {:ok, allow} <- allows,
            line <- Hub.Setup.Allow.report(allow, %{opts | dry_run: true}),
            do: Hub.CLI.info(line)

        Hub.CLI.fail!("changed nothing: " <> Enum.join(reasons, "\n"))
    end
  end

  # Each step carried out, then said: a line says what was done, and a step that fails stops
  # the run, naming what was changed before it.
  defp carry_out(plan, opts, written) do
    Enum.reduce(plan, written, fn {name, step}, done ->
      if message = not opts.dry_run && apply_or_say(step) do
        Hub.CLI.fail!(
          "stopped: #{name}: #{message}" <>
            if(done == [],
              do: "",
              else: " (already changed: #{Enum.map_join(done, ", ", &Hub.CLI.home/1)})"
            )
        )
      end

      Hub.CLI.info(describe(name, step, opts))
      if elem(step, 0) in [:make, :replace, :remove], do: done ++ [step_path(step)], else: done
    end)
  end

  defp step_path({:make, _mode, dest, _source}), do: dest
  defp step_path({:replace, _mode, dest, _source, _what}), do: dest
  defp step_path({:remove, dest, _what}), do: dest

  defp show_items(plan, opts) do
    for {name, step} <- plan, do: Hub.CLI.info(describe(name, step, opts))
    unless opts.mode == :remove, do: Hub.CLI.info(amp_line(opts))
  end

  defp preview_hooks(opts, hooks) do
    summary =
      case hooks do
        {:blocked, _} ->
          "not planned without a version-free client"

        {:status, _, []} ->
          "no hub hooks installed"

        {:status, _, events} ->
          "installed: #{Enum.join(events, ", ")}"

        {:error, why} when opts.hooks == nil ->
          "cannot tell whether the hub hooks are there: #{why}"

        {:change, _, _, []} ->
          "no change needed"

        {:change, _, _, events} ->
          verb =
            cond do
              opts.hooks == :rearm_off -> "remove"
              opts.hooks == :add and opts[:rearm_wanted] == false -> "change"
              true -> opts.hooks
            end

          "would #{verb} #{Enum.join(events, ", ")}"

        _ ->
          nil
      end

    if summary, do: Hub.CLI.info("hooks:  #{Hub.CLI.home(opts.settings)}: #{summary}")

    case {opts.hooks, hooks} do
      {:add, {:blocked, _}} -> Hub.CLI.info("mcp:    not planned without a version-free client")
      {:add, _} -> Hub.CLI.info(Hub.Setup.Claude.preview(opts))
      {:remove, _} -> if line = Hub.Setup.Claude.stays_line(opts), do: Hub.CLI.info(line)
      _ -> :ok
    end
  end

  # `claude` on PATH, by an absolute path only: a relative PATH entry (`.`) would run one
  # from whatever folder this runs in
  defp find_claude do
    case System.find_executable("claude") do
      "/" <> _ = path -> path
      _ -> nil
    end
  end

  # Claude Code's MCP server, with the hooks: true when it is now as asked
  defp mcp_step(mcp, opts) do
    {line, done?} = Hub.Setup.Claude.carry_out(mcp, opts)
    Hub.CLI.info(line)
    done?
  end

  # -- Claude Code hooks ------------------------------------------------------------------

  # {:status, text, installed} for a plain run; {:change, old_text, new_text, events} for an add or a
  # removal (events empty: nothing to do); {:error, why}
  # A link that points nowhere, or at what is not this user's file, is refused as for Codex's
  # and Antigravity's files (`Hub.Setup.Hooks.link_problem/1`).
  defp hooks_plan(%{hooks: nil} = opts) do
    with nil <- Hub.Setup.Hooks.link_problem(opts.settings),
         {:ok, text} <- Hub.Setup.Hooks.read(opts.settings),
         {:ok, present} <- Hub.Setup.Hooks.installed(text),
         do: {:status, text, present}
  end

  # The re-arm entries only where Claude Code runs them (`rearm_state/1`) or `--rearm` asks;
  # with `--no-rearm` those there are taken out. Nothing is added for a Claude Code older than
  # `asyncRewake` (`wake_state/1`), `--rearm` included: it would run each entry as a blocking
  # hook. One whose version is not read gets the first two, as before the version mattered.
  # The events are those changed, added or removed. A file it could not write all four to is
  # refused, as before the version mattered. Claude Code's version is read last, only when
  # something would be added, and not at all with `version_later` (`run/1`: then
  # `settle_hooks/2` after every refusal).
  defp hooks_plan(%{hooks: :add} = opts) do
    first_two = Hub.Setup.Hooks.events() -- Hub.Setup.Hooks.rearm_events()
    later? = opts[:version_later] == true

    with :ok <- stable_client(opts),
         nil <- Hub.Setup.Hooks.link_problem(opts.settings),
         {:ok, text} <- Hub.Setup.Hooks.read(opts.settings),
         {:ok, base, changes} <- add_plan(text, opts, first_two),
         {:ok, full, more} <- add_plan(text, opts, nil),
         nil <- writable(opts, more) do
      {new, events} =
        if more != changes and
             (opts[:rearm] == true or (not later? and rearm_state(opts) == :ok)),
           do: {full, more},
           else: {base, changes}

      if not later? and adds?(text, new) and match?({:old, _}, wake_state(opts)) do
        with {:ok, kept, removed} <- add_plan(text, opts, []), do: {:change, text, kept, removed}
      else
        {:change, text, new, events}
      end
    end
  end

  # `--no-rearm` alone: the re-arm entries out, the first two as they are
  defp hooks_plan(%{hooks: :rearm_off} = opts) do
    with nil <- Hub.Setup.Hooks.link_problem(opts.settings),
         {:ok, text} <- Hub.Setup.Hooks.read(opts.settings),
         {:ok, new, removed} <-
           Hub.Setup.Hooks.remove(text, :claude, Hub.Setup.Hooks.rearm_events()),
         nil <- writable(opts, removed),
         do: {:change, text, new, removed}
  end

  defp hooks_plan(%{hooks: :remove} = opts) do
    with nil <- Hub.Setup.Hooks.link_problem(opts.settings),
         {:ok, text} <- Hub.Setup.Hooks.read(opts.settings),
         {:ok, new, removed} <- Hub.Setup.Hooks.remove(text),
         nil <- writable(opts, removed),
         do: {:change, text, new, removed}
  end

  # A change this writer cannot make (another user's file, a read-only one, a folder this user
  # cannot write) is refused, on a dry run too, and before anything is written.
  # the plan again, now reading Claude Code's version, once nothing refused the run; a file
  # that changed in between keeps the plan already checked
  defp settle_hooks(%{hooks: :add} = opts, {:change, _, _, _} = hooks) do
    case hooks_plan(opts) do
      {:change, _, _, _} = settled -> settled
      _ -> hooks
    end
  end

  defp settle_hooks(_opts, hooks), do: hooks

  # whether `new` holds an entry of ours `old` does not
  defp adds?(old, new) do
    {:ok, before} = Hub.Setup.Hooks.installed(old)
    {:ok, now} = Hub.Setup.Hooks.installed(new)
    now -- before != []
  end

  defp add_plan(text, opts, only) do
    with {:ok, new, added} <- Hub.Setup.Hooks.add(text, opts.client, :claude, only),
         {:ok, new, removed} <-
           if(opts.rearm_wanted,
             do: {:ok, new, []},
             else: Hub.Setup.Hooks.remove(new, :claude, Hub.Setup.Hooks.rearm_events())
           ),
         do: {:ok, new, added ++ removed}
  end

  defp writable(_opts, []), do: nil
  defp writable(opts, _events), do: Hub.Setup.Hooks.unwritable(opts.settings)

  # The hook runs the client by path in every session from now on: a path into one version
  # of the release would break at the next upgrade.
  defp stable_client(%{kind: :release, stable?: false, root: root, client: client} = opts) do
    if String.starts_with?(client, root <> "/") do
      flags =
        for flag <- [:hooks, :codex, :antigravity, :opencode], opts[flag] == :add, do: "--#{flag}"

      {:blocked,
       "the hub client here is #{client}, a path that changes with each version; " <>
         "run #{opts.command} #{Enum.join(flags, " ")} from the installed hubctl (Homebrew's, or ~/.local/agent-hub/current)"}
    else
      :ok
    end
  end

  defp stable_client(_), do: :ok

  defp run_hooks(hooks, opts) do
    where = Hub.CLI.home(opts.settings)
    pad = String.pad_trailing("hooks:", 8)
    events = &Enum.join(&1, ", ")
    would = fn done, would -> if opts.dry_run, do: would, else: done end

    wake = if opts.hooks == :add and match?({:change, _, _, _}, hooks), do: wake_state(opts)

    case {opts.hooks, hooks} do
      {nil, {:error, why}} ->
        Hub.CLI.info("#{pad}#{where}: cannot tell whether the hub hooks are there: #{why}")

      # an older Claude Code than `asyncRewake`: nothing added (`hooks_plan/1`), and why
      {:add, {:change, _old, new, removed}} when is_tuple(wake) ->
        {:old, version} = wake

        if removed != [],
          do:
            Hub.CLI.info(
              "#{pad}#{where}: #{would.("removed", "would remove")} the hub hook from #{events.(removed)}"
            )

        {:ok, present} = Hub.Setup.Hooks.installed(new)

        Hub.CLI.info(
          if present == [],
            do:
              "#{pad}#{where}: no hub hooks added: #{wake_old(version)}; upgrade Claude Code, " <>
                "then #{opts.command} --hooks.",
            else:
              "#{pad}#{where}: the hub hooks on #{events.(present)}: #{wake_old(version)}; " <>
                "upgrade Claude Code, or #{opts.command} --remove-hooks takes them out."
        )

      {nil, {:status, _, []}} ->
        Hub.CLI.info(
          "#{pad}#{where}: the Claude Code hooks are not installed. #{opts.command} --hooks " <>
            "adds them: every interactive session then listens between turns, under its hub " <>
            "name or its folder name, and wakes when something arrives for it."
        )

      {nil, {:status, text, present}} ->
        status = "#{pad}#{where}: the Claude Code hooks are there (#{events.(present)})"
        report_hook_paths(text, opts, status)

        case Hub.Setup.Hooks.events() -- present do
          [] ->
            :ok

          missing ->
            why =
              if missing -- Hub.Setup.Hooks.rearm_events() != [] do
                "#{opts.command} --hooks adds them."
              else
                state = rearm_state(opts)

                if state == :ok,
                  do: rearm_missing(opts),
                  else: rearm_left_out(opts, state) <> "."
              end

            Hub.CLI.info("#{pad}not on #{events.(missing)}: #{why}")
        end

      {:add, {:change, old, _, []}} ->
        Hub.CLI.info("#{pad}#{where}: the Claude Code hooks are there already.")
        report_hook_paths(old, opts)
        wake_line(wake, old, pad)
        rearm_line(opts, old, pad)

      {:add, {:change, old, new, _}} ->
        {:ok, before} = Hub.Setup.Hooks.installed(old)
        {:ok, now} = Hub.Setup.Hooks.installed(new)

        # one entry per form: the listener's (SessionStart, Stop), the re-arm one after a tool call
        (now -- before)
        |> Enum.group_by(&(&1 in Hub.Setup.Hooks.rearm_events()))
        |> Enum.sort_by(fn {rearm?, _} -> rearm? end)
        |> Enum.each(fn {_, [first | _] = group} ->
          Hub.CLI.info("#{pad}#{where}: #{would.("added", "would add")} to #{events.(group)}:")
          entry = Hub.Setup.Hooks.entry_for(first, opts.client)
          Hub.CLI.info(indent(Jason.encode!(entry, pretty: true)))
        end)

        if (removed = before -- now) != [],
          do:
            Hub.CLI.info(
              "#{pad}#{where}: #{would.("removed", "would remove")} the hub hook from #{events.(removed)}"
            )

        report_hook_paths(old, opts)
        wake_line(wake, new, pad)
        rearm_line(opts, new, pad)

      {:rearm_off, {:change, _, _, removed}} ->
        took =
          if removed == [],
            do: "no re-arm hook entries there",
            else: "#{would.("removed", "would remove")} the hub hook from #{events.(removed)}"

        Hub.CLI.info(
          "#{pad}#{where}: #{took}; #{would.("recorded", "would record")}: neither " <>
            "#{opts.command} --hooks nor the hub at start adds them again, until " <>
            "#{opts.command} --hooks --rearm."
        )

      {:remove, {:change, _, _, []}} ->
        Hub.CLI.info("#{pad}#{where}: no hub hooks there")

      {:remove, {:change, _old, _new, removed}} ->
        Hub.CLI.info(
          "#{pad}#{where}: #{would.("removed", "would remove")} the hub hook from #{events.(removed)}"
        )
    end
  end

  # the first two there with a Claude Code whose version was not read: what they need
  defp wake_line(:unknown, text, pad) do
    {:ok, present} = Hub.Setup.Hooks.installed(text)
    on = present -- Hub.Setup.Hooks.rearm_events()

    if on != [],
      do:
        Hub.CLI.info(
          "#{pad}on #{Enum.join(on, ", ")}: Claude Code's version could not be read " <>
            "(`claude --version`); these entries need #{Hub.Setup.Hooks.wake_min()} or newer " <>
            "(`asyncRewake`): an older one runs them as blocking hooks."
        )
  end

  defp wake_line(_wake, _text, _pad), do: :ok

  @doc false
  # what our entries do under a Claude Code older than `asyncRewake` (setup and doctor)
  def wake_old(version),
    do:
      "Claude Code #{version} is older than #{Hub.Setup.Hooks.wake_min()}, which they need " <>
        "(`asyncRewake`): it drops that key and runs each as a blocking hook, so a session's " <>
        "start (SessionStart) and the end of each turn (Stop) wait as long as the listener does"

  # the re-arm entries left out by this run, and why
  defp rearm_line(opts, text, pad) do
    {:ok, present} = Hub.Setup.Hooks.installed(text)
    line = &Hub.CLI.info("#{pad}#{&1}")

    cond do
      Hub.Setup.Hooks.rearm_events() -- present != [] ->
        case rearm_state(opts) do
          :ok ->
            with {_, why} <- Hub.Setup.Hooks.unwritable(opts.settings),
                 do: line.("not after each tool call: #{why}")

          state ->
            line.("not after each tool call: #{rearm_left_out(opts, state)}.")
        end

      opts[:rearm] == true ->
        line.(
          "after each tool call: as --rearm asks; these entries need Claude Code " <>
            "#{Hub.Setup.Hooks.rearm_min()} or newer (`args`)."
        )

      true ->
        case rearm_state(opts) do
          {:old, version} ->
            line.(
              "after each tool call: Claude Code #{version} is older than " <>
                "#{Hub.Setup.Hooks.rearm_min()}, which these entries need (`args`): it runs the " <>
                "client there without them, and no listening again inside a turn; upgrade " <>
                "Claude Code, or #{opts.command} --no-rearm takes them out."
            )

          :unknown ->
            line.(
              "after each tool call: Claude Code's version could not be read " <>
                "(`claude --version`); these entries need #{Hub.Setup.Hooks.rearm_min()} or newer."
            )

          _ ->
            :ok
        end
    end
  end

  defp report_hook_paths(text, opts, plain_status \\ nil) do
    lines =
      for {event, path} <- Hub.Setup.Hooks.literal_paths(text),
          path != opts.client and not same_file?(path, opts.client) do
        state =
          case File.stat(path) do
            {:ok, _} -> "file present"
            {:error, :enoent} -> "file missing; no session can listen through that hook"
            {:error, _} -> "could not be checked"
          end

        "#{event} in #{Hub.CLI.home(opts.settings)} runs #{inspect(path)}: #{state}. " <>
          "If you meant this install, change only this path to #{inspect(opts.client)}."
      end

    suffix = if lines == [], do: "; #{opts.command} --remove-hooks takes them out.", else: "."
    if plain_status, do: Hub.CLI.info(plain_status <> suffix)
    Enum.each(if(lines == [], do: [listening(opts)], else: lines), &Hub.CLI.info/1)
  end

  # The listener's hooks without the one after each tool call (installed before it existed): a
  # delivery inside a turn ends the listener until the turn ends. Doctor says the same.
  @doc false
  def rearm_missing(opts),
    do:
      "a session that gets something from the hub inside a turn hears nothing more until " <>
        "that turn ends. #{opts.command} --hooks adds the hook after each tool call, which arms " <>
        "the listener again (about 5 ms per tool call, in the background)."

  # Where a person with the hooks installed first learns that every interactive session
  # listens (an upgrade takes no step): this command's next run, and its --hooks.
  # The client by its path: an install from the archive puts no `hub` on PATH.
  defp listening(opts),
    do:
      "Every interactive Claude Code session listens, under its hub name or else its folder " <>
        "name (<folder>-claude, -2 beside a live session): one small background process per " <>
        "open session, about 50 MB of memory (its footprint; less as ps shows it once idle), next to no " <>
        "CPU while it waits. #{opts.client} listen off FOLDER turns a folder off, " <>
        "HUB_LISTEN=off one session."

  # Returns the paths actually written; a refused write fails the run.
  defp write_hooks(%{dry_run: true}, _hooks), do: []

  defp write_hooks(opts, {:change, old, new, [_ | _]}) when opts.hooks != nil do
    # the link checked again right before the write
    case Hub.Setup.Hooks.link_problem(opts.settings) ||
           Hub.Setup.Hooks.write(opts.settings, old, new) do
      :ok ->
        [opts.settings]

      {:error, why} ->
        Hub.CLI.fail!("changed nothing: #{Hub.CLI.home(opts.settings)}: #{why}")
    end
  end

  defp write_hooks(_opts, _hooks), do: []

  # the settings text after this run's `--hooks` (written, or there already); nil otherwise
  defp hooks_now(%{dry_run: false, hooks: :add}, {:change, _old, new, _}), do: new
  defp hooks_now(_opts, _hooks), do: nil

  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1))

  # -- --allow-tools for Claude Code and Codex (`Hub.Setup.Allow`) ---------------------------

  # Claude Code's rules: with `--hooks` and a choice (`--allow-tools[=…]`, `--no-allow-tools`),
  # or with `--remove-hooks` when a choice is recorded; from the text the hooks' change leaves.
  # Only this run's settings file is edited; a choice recorded for another file is named in a
  # note. nil: nothing to do or say.
  defp claude_allow_plan(opts, hooks) do
    {record, extra} = allow_record(opts, :claude, opts.settings)

    choice =
      case opts.hooks do
        :add -> opts[:claude_allow]
        :remove when extra.prior != nil -> :off
        _ -> nil
      end

    with true <- choice != nil,
         {:change, _, new, _} <- hooks do
      case allow_plan(:claude, opts.settings, {:ok, new}, choice, record, extra) do
        # the rules cannot be taken out, the hooks still go
        {:error, why} when opts.hooks == :remove -> {:note, left_behind(why, record, extra, opts)}
        planned -> planned
      end
    else
      _ -> nil
    end
  end

  # the lines of a removal whose rules cannot be taken out: the record stays as it is
  defp left_behind(why, record, extra, opts) do
    rules = List.wrap(record && record["wrote"])

    left =
      if rules == [],
        do: "; nothing --allow-tools wrote is taken out",
        else:
          "; the rules --allow-tools wrote there stay (#{Enum.join(rules, ", ")}), and so " <>
            "does the record of them"

    others =
      for {:other, _, _} = note <- extra.notes,
          do:
            "allow:  #{Hub.CLI.home(opts.settings)}: " <>
              Hub.Setup.Allow.note_text(:claude, note, opts, false)

    ["allow:  #{why}#{left}" | others]
  end

  # Codex's approvals: with `--codex` and a choice, from the text the Codex change leaves
  defp codex_allow_plan(%{codex: :add} = opts, {:change, changes}) do
    {record, extra} = allow_record(opts, :codex, Hub.Setup.Codex.config_path(opts))

    case opts[:codex_allow] do
      nil ->
        nil

      choice ->
        path = Hub.Setup.Codex.config_path(opts)

        base =
          case Enum.find(changes, &(&1.path == path)) do
            %{new: new} -> {:ok, new}
            nil -> read_other(path)
          end

        allow_plan(:codex, path, base, choice, record, extra)
    end
  end

  defp codex_allow_plan(_opts, _codex), do: nil

  # `extra`: the record as read (`prior`, put back when a write fails) and what of it was
  # ignored (`notes`)
  defp allow_plan(harness, path, base, choice, record, extra) do
    with {:ok, text} <- base,
         {:ok, plan} <- Hub.Setup.Allow.plan(harness, path, text, choice, record),
         nil <- if(plan.action == :write, do: Hub.Setup.Hooks.unwritable(path)) do
      {:ok, Map.merge(plan, extra)}
    else
      {:error, why} -> {:error, prefixed(path, why)}
    end
  end

  defp prefixed(path, why) do
    where = Hub.CLI.home(path) <> ": "
    if String.starts_with?(why, where), do: why, else: where <> why
  end

  # this run's config.toml when the Codex change leaves it as it is
  defp read_other(path) do
    with nil <- Hub.Setup.Hooks.link_problem(path), do: Hub.Setup.Hooks.read(path)
  end

  # the plan again on the settings text `settle_hooks/2` settled on; nothing is written yet
  defp settle_allow(opts, hooks, {:ok, _} = allow) when opts.hooks == :add do
    case claude_allow_plan(opts, hooks) do
      {:error, why} -> Hub.CLI.fail!("changed nothing: " <> why)
      nil -> allow
      settled -> settled
    end
  end

  defp settle_allow(_opts, _hooks, allow), do: allow

  # The record first covers every rule the write may leave (a run that stops halfway leaves
  # none unrecorded), then says what the file holds now; a write that fails changed nothing,
  # and the record as it was is put back. Returns the paths written so far.
  defp write_allow(%{dry_run: true}, _allow, _key, written), do: written

  defp write_allow(opts, {:ok, plan}, key, written) do
    key = Atom.to_string(key)

    if plan.action == :write do
      if backup = plan[:backup] do
        case Hub.Setup.Hooks.write(backup, nil, plan.old) do
          :ok ->
            :ok

          {:error, why} ->
            Hub.CLI.fail!("stopped: cannot back up #{Hub.CLI.home(plan.path)}: #{why}")
        end
      end

      put_record!(opts, key, plan.before)

      # `allow_write`: the writer, for a test that needs a write to fail after the plan
      write = Map.get(opts, :allow_write, &Hub.Setup.Hooks.write/3)

      case Hub.Setup.Hooks.link_problem(plan.path) || write.(plan.path, plan.old, plan.new) do
        :ok ->
          :ok

        {:error, why} ->
          put_record!(opts, key, plan.prior)

          Hub.CLI.fail!(
            "stopped: #{Hub.CLI.home(plan.path)}: #{why}" <>
              if(written == [],
                do: "",
                else: " (already changed: #{Enum.map_join(written, ", ", &Hub.CLI.home/1)})"
              )
          )
      end
    end

    put_record!(opts, key, plan.record)
    if plan.action == :write, do: written ++ [plan.path], else: written
  end

  defp write_allow(_opts, _allow, _key, written), do: written

  defp allow_lines({:ok, plan}, opts) do
    notes =
      for note <- plan.notes,
          do:
            "allow:  #{Hub.CLI.home(plan.path)}: " <>
              Hub.Setup.Allow.note_text(plan.harness, note, opts, true)

    notes ++ Hub.Setup.Allow.report(plan, opts)
  end

  defp allow_lines({:note, lines}, _opts), do: lines

  defp allow_lines(_allow, _opts), do: []

  # `--remove-codex` with `--allow-tools`'s choice recorded, and the hub's table going: the
  # approvals go with it (`Hub.Setup.CodexConfig.remove/1`), and the choice is dropped. Which of
  # them setup wrote, for the report: `{path, tools}`; nil otherwise.
  defp codex_drop(%{codex: :remove} = opts, {:change, changes}) do
    path = Hub.Setup.Codex.config_path(opts)

    case allow_record(opts, :codex, path) do
      # a record of this config.toml: checked against what goes
      {%{"file" => ^path, "wrote" => wrote}, _} ->
        with %{old: old, shown: shown} when is_binary(shown) <-
               Enum.find(changes, &(&1.path == path)),
             {:ok, modes} <- Hub.Setup.CodexConfig.approval_modes(old) do
          {path, Enum.filter(wrote, &(modes[&1] == "approve"))}
        else
          _ -> nil
        end

      # of another one: that file is not touched, and the record is dropped with a line, as
      # `--remove-hooks` does
      {nil, %{notes: [{:other, _, _} = note]}} ->
        {:other, path, note}

      _ ->
        nil
    end
  end

  defp codex_drop(_opts, _codex), do: nil

  defp codex_drop_lines(nil, _opts), do: []

  defp codex_drop_lines({:other, path, note}, opts),
    do: [
      "allow:  #{Hub.CLI.home(path)}: " <>
        Hub.Setup.Allow.note_text(:codex, note, opts, true)
    ]

  defp codex_drop_lines({path, wrote}, opts) do
    would = if opts.dry_run, do: "would be", else: "is"

    written =
      if wrote == [],
        do: "none of them was written by #{opts.command} --allow-tools",
        else:
          "of those, #{opts.command} --allow-tools wrote #{Enum.join(wrote, ", ")}; any other " <>
            "is Codex's own record of an \"Always allow\" you gave, and goes as well"

    ["allow:  #{Hub.CLI.home(path)}: #{written}; the recorded choice #{would} dropped"]
  end

  # the recorded choice of one harness as far as it is used (`Hub.Setup.Allow.trusted/3`), and
  # `%{prior: as read, notes: what of it was ignored}`
  defp allow_record(opts, harness, path) do
    key = if harness == :claude, do: "claude_allow", else: "codex_allow"
    prior = recorded(Path.join(opts[:data_dir] || data_dir(), @record))[key]
    {record, note} = Hub.Setup.Allow.trusted(harness, prior, path)
    {record, %{prior: prior, notes: List.wrap(note)}}
  end

  # one key of the record put (nil: taken out), the rest as it is
  defp put_record!(opts, key, value) do
    dir = opts[:data_dir] || data_dir()
    path = Path.join(dir, @record)
    old = recorded(path)
    new = if value == nil, do: Map.delete(old, key), else: Map.put(old, key, value)

    if new != old do
      Hub.Release.mkdir_private!(dir)
      Hub.Release.write_record!(path, Jason.encode!(new) <> "\n")
    end
  end

  # -- the standing choice ----------------------------------------------------------------

  @doc """
  The setup again, at a hub start: when `hub.setup` was run (its record in the data
  directory), the same plan in the recorded mode, without force. A skill or plugin file a
  later release adds is linked (or copied); managed copies are updated and recognised dangling
  links repaired. A live link into another install or checkout is left alone and logged, as
  is anything not ours. Without the record nothing is touched. Never raises: a failure is one
  log line, and the hub starts regardless.
  """
  @spec refresh(String.t(), (String.t(), :link | :copy -> opts())) :: :ok
  def refresh(data_dir \\ data_dir(), context \\ &context/2) do
    with {:ok, text} <- Hub.Release.read_record(Path.join(data_dir, @record)),
         {:ok, %{"mode" => mode, "home" => "/" <> _ = home} = record}
         when mode in ["link", "copy"] <- Jason.decode(text) do
      opts =
        home
        |> context.(String.to_existing_atom(mode))
        |> Map.put(:antigravity_listen, record["antigravity_listen"] == true)

      plan = Enum.map(items(opts), &plan_item(&1, opts, :refresh))

      with tools when is_list(tools) <- record["allow_tools"],
           do: refresh_allow(opts, tools, Path.join(data_dir, @record))

      changed =
        for {name, step} <- plan,
            elem(step, 0) in [:make, :replace],
            do: describe(name, step, opts)

      left =
        for {_, {kind, dest, what}} <- plan,
            kind in [:refuse, :unchecked],
            do: "#{Hub.CLI.home(dest)} (#{what})"

      # one item that fails does not keep the others from being refreshed
      failed =
        for {name, step} <- plan, message = apply_or_say(step) do
          "#{name}: #{message}"
        end

      if changed != [], do: Logger.info("hub.setup at start: " <> Enum.join(changed, "; "))

      if failed != [],
        do:
          Logger.warning(
            "hub.setup at start failed for (the hub runs regardless): " <> Enum.join(failed, "; ")
          )

      if left != [],
        do: Logger.warning("hub.setup at start left alone: " <> Enum.join(left, "; "))

      # last: it may wait for `claude --version`
      if record["rearm"] != false, do: refresh_rearm(opts, data_dir, record)
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "hub.setup at start failed (the hub runs regardless): " <> Exception.message(e)
      )
  end

  # a tool a later release brings is allowed as the others were (`--allow-tools`), and
  # recorded with them; a recorded tool's rule is not put back
  defp refresh_allow(opts, tools, path) do
    case Hub.Setup.Antigravity.refresh_allow(opts, tools) do
      {:ok, ^tools, _added} ->
        :ok

      {:ok, now, added} ->
        record = Map.put(recorded(path), "allow_tools", now)
        record = Hub.Setup.Antigravity.record_listen_rule(record, opts, added)
        Hub.Release.write_record!(path, Jason.encode!(record) <> "\n")

        if added != [],
          do: Logger.info("hub.setup at start: allowed for agy: " <> Enum.join(added, ", "))

      {:error, why} ->
        Logger.warning(
          "hub.setup at start: agy's tool rules not changed (the hub runs regardless): " <> why
        )
    end
  rescue
    e ->
      Logger.warning(
        "hub.setup at start: agy's tool rules not checked (the hub runs regardless): " <>
          Exception.message(e)
      )
  end

  # The re-arm entries after each tool call (PostToolUse, PostToolUseFailure), added once per
  # install: to the settings file `--hooks` recorded (else the one setup finds), when it holds
  # both of ours (SessionStart, Stop) running this install's client and not them, and Claude
  # Code reads 2.1.139 or newer (`claude --version`, else the version setup recorded).
  # Anything else (an add recorded before for this file, one of the two, another client's, a file it cannot
  # read or parse, a link not this user's, a version not read or older) writes nothing and
  # says nothing; a write that fails says so. The record is read again right before the
  # write: a `--no-rearm` that landed meanwhile wins. One line when it adds them.
  defp refresh_rearm(opts, data_dir, record) do
    opts =
      case record["claude_settings"] do
        "/" <> _ = settings -> %{opts | settings: settings}
        _ -> opts
      end

    rearm = Hub.Setup.Hooks.rearm_events()

    with true <- record["rearm_added"] != opts.settings,
         :ok <- stable_client(opts),
         nil <- Hub.Setup.Hooks.link_problem(opts.settings),
         {:ok, text} <- Hub.Setup.Hooks.read(opts.settings),
         {:ok, present} <- Hub.Setup.Hooks.installed(text),
         true <- rearm -- present != [],
         true <- runs_client?(text, opts.client),
         {:ok, new, [_ | _]} <- Hub.Setup.Hooks.add(text, opts.client, :claude, rearm),
         nil <- Hub.Setup.Hooks.unwritable(opts.settings),
         {:ok, recorded_version} <- refresh_version(opts, record),
         %{} = now <- record_now(data_dir),
         true <- now["rearm"] != false and now["rearm_added"] != opts.settings do
      case Hub.Setup.Hooks.write(opts.settings, text, new) do
        :ok ->
          Logger.info(
            "hub.setup at start: added the hub's re-arm hook entries to " <>
              "#{Hub.CLI.home(opts.settings)}: a Claude Code session now listens again " <>
              "inside a turn after a delivery; `#{opts.command} --no-rearm` takes them out" <>
              if(recorded_version,
                do:
                  " (Claude Code #{recorded_version} as hub.setup read it: `claude --version` " <>
                    "could not be run here, and it may have changed since)",
                else: ""
              )
          )

          Hub.Release.write_record!(
            Path.join(data_dir, @record),
            Jason.encode!(Map.put(now, "rearm_added", opts.settings)) <> "\n"
          )

        {:error, why} ->
          Logger.warning(
            "hub.setup at start: the re-arm hook entries not added to " <>
              "#{Hub.CLI.home(opts.settings)} (the hub runs regardless): #{why}"
          )
      end
    end
  rescue
    e ->
      Logger.warning(
        "hub.setup at start: the re-arm hook entries not checked (the hub runs regardless): " <>
          Exception.message(e)
      )
  end

  # both listener entries (SessionStart, Stop) run this install's client, links resolved
  defp runs_client?(text, client) do
    paths = Hub.Setup.Hooks.literal_paths(text)

    Enum.all?(["SessionStart", "Stop"], fn event ->
      Enum.any?(paths, fn {e, path} ->
        e == event and (path == client or same_file?(path, client))
      end)
    end)
  end

  # `{:ok, nil}`: read here, new enough; `{:ok, version}`: not read here, the one setup
  # recorded is; anything else: no add
  defp refresh_version(opts, record) do
    case rearm_state(opts) do
      :ok ->
        {:ok, nil}

      :unknown ->
        with v when is_binary(v) <- record["claude_version"],
             :ok <- Hub.Setup.Hooks.rearm_support(v),
             do: {:ok, v}

      state ->
        state
    end
  end

  # the record as it is now; nil when it cannot be read (then nothing is added)
  defp record_now(data_dir) do
    with {:ok, text} <- Hub.Release.read_record(Path.join(data_dir, @record)),
         {:ok, %{} = record} <- Jason.decode(text),
         do: record,
         else: (_ -> nil)
  end

  defp apply_or_say(step) do
    apply_step(step)
    nil
  rescue
    e -> Exception.message(e)
  end

  @doc "Where the record of `hub.setup` lives: the hub's data directory (its socket's)."
  def data_dir, do: Path.dirname(Application.fetch_env!(:hub, :hub_socket))

  # Drop mode and home so refresh cannot recreate the plain items. The hooks and opt-in
  # integrations stay, with their recorded choices, until their own removal runs.
  defp record!(%{mode: :remove} = opts, _antigravity) do
    path = Path.join(opts[:data_dir] || data_dir(), @record)

    kept =
      Map.take(recorded(path), [
        "claude_settings",
        "claude_version",
        "rearm_added",
        "claude_allow",
        "codex_allow",
        "opencode_allow",
        "antigravity_listen",
        "antigravity_listen_rule",
        "allow_tools"
      ])

    kept = if opts[:rearm_wanted] == false, do: Map.put(kept, "rearm", false), else: kept

    if kept == %{},
      do: File.rm(path),
      else: Hub.Release.write_record!(path, Jason.encode!(kept) <> "\n")
  end

  # `allow_tools`: `--allow-tools` was chosen, with the tools its rules were written for: all
  # of them by this run, else as an earlier run recorded them (a later run without the flag
  # keeps the choice; `--remove-antigravity` drops it)
  defp record!(opts, antigravity) do
    dir = opts[:data_dir] || data_dir()
    Hub.Release.mkdir_private!(dir)
    path = Path.join(dir, @record)

    old = recorded(path)["allow_tools"]

    # with no CLI folder no rule was written: the choice is kept, with no tool in it, so the
    # refresh adds them all once agy makes the folder
    tools =
      cond do
        opts[:antigravity_allow] != true or opts[:antigravity] != :add -> old
        File.dir?(opts.antigravity_cli) -> Hub.Setup.Antigravity.tools(opts[:antigravity_listen])
        is_list(old) -> old
        true -> []
      end

    record = %{mode: opts.mode, home: opts.home}
    record = if is_list(tools), do: Map.put(record, :allow_tools, tools), else: record

    # a run without --antigravity records no choice it only read from the entry (`listen_choice/1`)
    record =
      if opts[:antigravity_listen] == true and
           (opts[:antigravity] == :add or recorded(path)["antigravity_listen"] == true),
         do: Map.put(record, :antigravity_listen, true),
         else: record

    record = if opts[:rearm_wanted] == false, do: Map.put(record, :rearm, false), else: record
    old = recorded(path)
    hooks? = opts.hooks in [:add, :rearm_off]

    # the settings file `--hooks` wrote (the refresh edits that one), the version it read,
    # and whether the re-arm entries are in it now: then the refresh never adds them again
    record =
      record
      |> put_some(:claude_settings, if(hooks?, do: opts.settings, else: old["claude_settings"]))
      |> put_some(
        :claude_version,
        (opts.hooks == :add and opts.rearm_wanted and claude_version(opts)) ||
          old["claude_version"]
      )
      |> put_some(
        :rearm_added,
        if(rearm_in?(opts[:hooks_now]), do: opts.settings) || old["rearm_added"]
      )
      # `--allow-tools`'s choices, as their writes left them (`write_allow/4`)
      |> put_some(:claude_allow, old["claude_allow"])
      |> put_some(:codex_allow, old["codex_allow"])
      |> put_some(:opencode_allow, old["opencode_allow"])
      |> put_some("antigravity_listen_rule", old["antigravity_listen_rule"])
      |> Hub.Setup.Antigravity.record_listen_rule(opts, antigravity)

    Hub.Release.write_record!(path, Jason.encode!(record) <> "\n")
  end

  # all hub hooks out: a later `--hooks` (or the refresh) starts again, as on a new install
  defp forget_rearm_added!(opts) do
    path = Path.join(opts[:data_dir] || data_dir(), @record)
    record = recorded(path)

    if Map.has_key?(record, "rearm_added"),
      do:
        Hub.Release.write_record!(
          path,
          Jason.encode!(Map.delete(record, "rearm_added")) <> "\n"
        )
  end

  defp put_some(map, _key, value) when value in [nil, false], do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp rearm_in?(text) when is_binary(text) do
    case Hub.Setup.Hooks.installed(text) do
      {:ok, present} -> Hub.Setup.Hooks.rearm_events() -- present == []
      _ -> false
    end
  end

  defp rearm_in?(_), do: false

  defp forget_allow!(opts) do
    path = Path.join(opts[:data_dir] || data_dir(), @record)
    record = recorded(path)

    kept = Map.drop(record, ["allow_tools", "antigravity_listen", "antigravity_listen_rule"])
    if record != kept, do: Hub.Release.write_record!(path, Jason.encode!(kept) <> "\n")
  end

  # `--rearm` (true), `--no-rearm` (false), or neither (nil): then as an earlier run recorded
  # it (`"rearm": false` in the record: the re-arm entries left out by choice)
  defp rearm_choice(opts) do
    wanted =
      case opts[:rearm] do
        choice when is_boolean(choice) -> choice
        nil -> recorded(Path.join(opts[:data_dir] || data_dir(), @record))["rearm"] != false
      end

    Map.put(opts, :rearm_wanted, wanted)
  end

  @doc """
  Whether this run (or the refresh) adds the re-arm entries: `:ok`, `:declined` (recorded
  `--no-rearm`), `{:old, version}` or `:unknown` (Claude Code's version, `claude --version`,
  not read). The version is `opts.claude_version` when there (tests), else `claude
  --version`, read once per process, from `claude` on PATH or a usual place
  (`claude_places/1`).
  """
  def rearm_state(opts) do
    if opts[:rearm_wanted] == false,
      do: :declined,
      else: Hub.Setup.Hooks.rearm_support(claude_version(opts))
  end

  @doc """
  Whether Claude Code runs our entries in the background (`asyncRewake`,
  `Hub.Setup.Hooks.wake_min/0`): `:ok`, `{:old, version}` or `:unknown`; the version read as
  for `rearm_state/1`, and once with it.
  """
  def wake_state(opts), do: Hub.Setup.Hooks.wake_support(claude_version(opts))

  # `opts.claude_version` when given (tests), else `claude --version`, read once per process
  # (a setup run, the refresh) and claude
  defp claude_version(opts) do
    Map.get_lazy(opts, :claude_version, fn ->
      claude =
        Enum.find([opts[:claude] | Map.get(opts, :claude_places, [])], fn
          "/" <> _ = path -> executable?(path)
          _ -> false
        end)

      key = {__MODULE__, :claude_version, claude}

      case Process.get(key, :unread) do
        :unread -> tap(Hub.Setup.Hooks.claude_version(claude), &Process.put(key, &1))
        version -> version
      end
    end)
  end

  @doc """
  Where `claude` is looked for when it is not on PATH (a hub started at login has a short
  one): the usual places under `home`, then Homebrew's. Absolute paths only.
  """
  def claude_places(home),
    do: [
      Path.join(home, ".local/bin/claude"),
      Path.join(home, ".claude/local/claude"),
      "/opt/homebrew/bin/claude"
    ]

  @doc false
  # why the re-arm entries are not there, for a state other than :ok (setup and doctor)
  def rearm_left_out(opts, :declined),
    do:
      "left out by choice (#{opts.command} --no-rearm, recorded): a session that gets " <>
        "something from the hub inside a turn hears nothing more until that turn ends; " <>
        "#{opts.command} --hooks --rearm adds them"

  def rearm_left_out(opts, :unknown),
    do:
      "Claude Code's version could not be read: the re-arm entries are left out; " <>
        "`#{opts.command} --hooks --rearm` adds them if your Claude Code is " <>
        "#{Hub.Setup.Hooks.rearm_min()} or later"

  def rearm_left_out(opts, {:old, version}),
    do:
      "Claude Code #{version} is older than #{Hub.Setup.Hooks.rearm_min()}: no listening again " <>
        "inside a turn; nothing to do but upgrade Claude Code, then #{opts.command} --hooks"

  # `--listen` (true), `--no-listen` (false), or neither (nil): then as an earlier run recorded
  # it or, with nothing recorded, as this install's entry has it: only the two flags change it
  # (`--no-listen` rewrites the entry, so one that listens came after it). A removal of
  # Antigravity's part has no listening left.
  defp listen_choice(opts) do
    record = recorded(Path.join(opts[:data_dir] || data_dir(), @record))

    listen =
      cond do
        opts[:antigravity] == :remove -> false
        is_boolean(opts[:antigravity_listen]) -> opts.antigravity_listen
        record["antigravity_listen"] == true or Hub.Setup.Antigravity.listens?(opts) -> true
        true -> nil
      end

    opts
    |> Map.put(:antigravity_listen, listen)
    |> Map.put(:antigravity_listen_rule, record["antigravity_listen_rule"])
  end

  defp recorded(path) do
    with {:ok, text} <- Hub.Release.read_record(path),
         {:ok, %{} = record} <- Jason.decode(text) do
      record
    else
      _ -> %{}
    end
  end

  @doc """
  What `hub.setup` works from: whether this is a release or a checkout, its root, and the
  path to link to (a version-free one for a release when there is one).
  """
  @spec context(String.t(), :link | :copy | :remove, keyword()) :: opts()
  def context(home, mode, flags \\ []) do
    {kind, root} =
      case Hub.Release.root() do
        nil ->
          unless Code.ensure_loaded?(Mix.Project) and Mix.Project.get(),
            do: raise("cannot tell which release this is (RELEASE_ROOT)")

          {:checkout, Path.dirname(Mix.Project.project_file())}

        root ->
          {:release, root}
      end

    stable =
      if kind == :release, do: release_stable_root(root, home)

    link_root = stable || root

    %{
      home: home,
      kind: kind,
      root: root,
      link_root: link_root,
      stable?: stable != nil,
      client: client(kind, root, link_root),
      mode: mode,
      force: flags[:force] == true,
      dry_run: flags[:dry_run] == true,
      command: Hub.CLI.command("hub.setup"),
      hooks: flags[:hooks],
      settings: Hub.Setup.Hooks.settings_path(home),
      codex: flags[:codex],
      codex_home: Hub.Setup.Codex.home(home),
      opencode: flags[:opencode],
      opencode_config: OpenCode.config_dir(home),
      opencode_allow: flags[:opencode_allow],
      antigravity: flags[:antigravity],
      antigravity_config: Hub.Setup.Antigravity.config_dir(home),
      antigravity_allow: flags[:antigravity_allow] == true,
      claude_allow: flags[:claude_allow],
      codex_allow: flags[:codex_allow],
      antigravity_listen: flags[:antigravity_listen],
      rearm: flags[:rearm],
      antigravity_cli: Hub.Setup.Antigravity.cli_dir(home),
      amp: find_amp(home),
      claude_code: find_claude_code(claude_dirs(home, Hub.Setup.Hooks.settings_path(home))),
      claude: find_claude(),
      claude_places: claude_places(home),
      claude_json: Hub.Setup.Claude.config_path(home),
      amp_settings: Hub.Setup.Amp.settings_path(home)
    }
  end

  @doc """
  Where Amp was found, in words: its folder `~/.config/amp`, else `amp` on `path` (PATH); nil
  when neither is there.
  """
  @spec find_amp(String.t(), String.t() | nil) :: String.t() | nil
  def find_amp(home, path \\ System.get_env("PATH")) do
    config = Path.join(home, ".config/amp")

    exe =
      (path || "")
      |> String.split(":", trim: true)
      |> Enum.map(&Path.join(&1, "amp"))
      |> Enum.find(&executable?/1)

    cond do
      File.dir?(config) -> Hub.CLI.home(config)
      exe -> "amp on PATH (#{Hub.CLI.home(exe)})"
      true -> nil
    end
  end

  # Claude Code's folders: its settings file's (`CLAUDE_CONFIG_DIR` or `~/.claude`), and
  # `~/.claude` itself, where the skills go: one already there keeps its skill refreshed
  defp claude_dirs(home, settings),
    do: Enum.uniq([Path.dirname(settings), Path.join(home, ".claude")])

  @doc """
  Where Claude Code was found, in words: the first of its folders `dirs` that is there
  (`CLAUDE_CONFIG_DIR`, `~/.claude`), else `claude` on an absolute entry of `path` (PATH);
  nil when neither is there.
  """
  @spec find_claude_code(String.t() | [String.t()], String.t() | nil) :: String.t() | nil
  def find_claude_code(dirs, path \\ System.get_env("PATH")) do
    dir = dirs |> List.wrap() |> Enum.find(&File.dir?/1)

    exe =
      (path || "")
      |> String.split(":", trim: true)
      |> Enum.filter(&String.starts_with?(&1, "/"))
      |> Enum.map(&Path.join(&1, "claude"))
      |> Enum.find(&executable?/1)

    cond do
      dir -> Hub.CLI.home(dir)
      exe -> "claude on PATH (#{Hub.CLI.home(exe)})"
      true -> nil
    end
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  # The client to name in the MCP commands: `hub` on PATH when it is this release's (under
  # Homebrew, <prefix>/bin/hub), else bin/hub under the link root. The release's start
  # script puts its own bin/ first on PATH; that entry is skipped.
  defp client(:checkout, _root, link_root), do: Path.join(link_root, "bin/hub")

  defp client(:release, root, link_root) do
    own = Path.join(link_root, "bin/hub")

    on_path =
      (System.get_env("PATH") || "")
      |> String.split(":", trim: true)
      |> Enum.reject(&String.starts_with?(Path.expand(&1), root <> "/"))
      |> Enum.map(&Path.join(&1, "hub"))
      |> Enum.find(&File.regular?/1)

    if on_path && same_file?(on_path, own), do: on_path, else: own
  end

  # -- plan -------------------------------------------------------------------------------

  @doc """
  What is set up: every skill directory the release ships (`skills/*`, in a checkout
  `rel/overlays/skills/*`) into `~/.claude/skills/`, and every Amp plugin file (`amp/*.ts`,
  in a checkout `priv/amp/*.ts`) into `~/.config/amp/plugins/`, as
  `{name, source, destination, the paths a link of ours may point at}`. The skills only when
  Claude Code was found (`opts.claude_code`), the plugin only when Amp was (`opts.amp`); each
  also to remove it.
  """
  def items(opts) do
    {skills, amp} =
      if opts.kind == :release, do: {"skills", "amp"}, else: {"rel/overlays/skills", "priv/amp"}

    skill_items =
      for name <- entries(Path.join(opts.root, skills), &File.dir?/1),
          opts.mode == :remove or claude?(opts) do
        n = Regex.escape(name)

        {"skill", Path.join([opts.link_root, skills, name]),
         Path.join([opts.home, ".claude/skills", name]),
         [~r{\A(.+)/skills/#{n}/?\z}, ~r{\A(.+)/rel/overlays/skills/#{n}/?\z}]}
      end

    plugin_items =
      for name <- entries(Path.join(opts.root, amp), &String.ends_with?(&1, ".ts")),
          opts.mode == :remove or Map.get(opts, :amp) != nil do
        n = Regex.escape(name)

        {"plugin", Path.join([opts.link_root, amp, name]),
         Path.join([opts.home, ".config/amp/plugins", name]),
         [
           ~r{\A(.+)/amp/#{n}\z},
           ~r{\A(.+)/priv/amp/#{n}\z}
         ]}
      end

    # OpenCode's server needs its plugin to stamp every call. Remove them together only
    # on --remove-opencode; the Antigravity skill belongs to its own removal too.
    plain = skill_items ++ plugin_items

    if opts.mode == :remove,
      do: plain,
      else: plain ++ antigravity_items(opts) ++ opencode_items(opts)
  end

  # Like Antigravity, a plain run or refresh only renews our existing links and copies.
  defp opencode_items(opts) do
    config = opts[:opencode_config] || OpenCode.config_dir(opts.home, nil)

    {plugin, skills} =
      if opts.kind == :release,
        do: {"opencode", "skills"},
        else: {"priv/opencode", "rel/overlays/skills"}

    items = [
      {"plugin", Path.join([opts.link_root, plugin, "hub-inbox.ts"]),
       Path.join(config, "plugins/hub-inbox.ts"),
       [~r{\A(.+)/opencode/hub-inbox\.ts\z}, ~r{\A(.+)/priv/opencode/hub-inbox\.ts\z}]},
      {"skill", Path.join([opts.link_root, skills, "hub"]), Path.join(config, "skills/hub"),
       [~r{\A(.+)/skills/hub/?\z}, ~r{\A(.+)/rel/overlays/skills/hub/?\z}]}
    ]

    for {_, source, dest, patterns} = item <- items,
        opts[:opencode] != nil or File.dir?(config),
        dir = Path.basename(Path.dirname(source)),
        opts[:opencode] != nil or
          match?({:ours, _}, what_is_at(dest, patterns, archive(opts, dir, dest))),
        do: item
  end

  # The hub skill in Antigravity's personal skills folder, `~/.gemini/config/skills/`, only
  # when that folder's parent is there: for `--antigravity`, for a removal, or (a plain run,
  # the refresh at start) when what is there is ours already, so that it is kept current.
  defp antigravity_items(opts) do
    config = Map.get(opts, :antigravity_config) || Hub.Setup.Antigravity.config_dir(opts.home)
    skills = if opts.kind == :release, do: "skills", else: "rel/overlays/skills"

    for name <- entries(Path.join(opts.root, skills), &File.dir?/1),
        File.dir?(config),
        n = Regex.escape(name),
        dest = Path.join([config, "skills", name]),
        patterns = [~r{\A(.+)/skills/#{n}/?\z}, ~r{\A(.+)/rel/overlays/skills/#{n}/?\z}],
        opts[:antigravity] != nil or
          match?({:ours, _}, what_is_at(dest, patterns, archive(opts, "skills", dest))) do
      {"skill", Path.join([opts.link_root, skills, name]), dest, patterns}
    end
  end

  # The names in DIR whose full path passes KEEP, sorted; none when DIR is missing.
  defp entries(dir, keep) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.reject(&String.starts_with?(&1, "."))
        |> Enum.filter(&keep.(Path.join(dir, &1)))
        |> Enum.sort()

      {:error, _} ->
        []
    end
  end

  @doc """
  What a run would do at each skill and plugin destination (`items/1`), as `{name, step}`:
  `{:right, dest, source}`, `{:make, mode, dest, source}` (nothing there),
  `{:replace, mode, dest, source, what}` (ours, out of date or pointing elsewhere),
  `{:refuse, dest, what}` (not ours) or `{:unchecked, dest, why}`. Reads, writes nothing
  (`hub.doctor`).
  """
  def link_states(opts), do: Enum.map(items(opts), &plan_item(&1, opts))

  @doc """
  What Claude Code's settings hold of the hub hooks, as a plain run sees it:
  `{:status, text, events}` or `{:error, why}`. Reads, writes nothing (`hub.doctor`).
  """
  def hooks_state(opts), do: hooks_plan(Map.put(opts, :hooks, nil))

  @doc "What the last run recorded in `data_dir` (`hub-setup.json`): a map, empty when none."
  def record(data_dir \\ data_dir()), do: recorded(Path.join(data_dir, @record))

  @doc "Why the record in `data_dir` cannot be read (nil: it can, or there is none)."
  def record_problem(data_dir) when is_binary(data_dir) do
    path = Path.join(data_dir, @record)

    case Hub.Release.read_record(path) do
      {:error, :enoent} ->
        nil

      {:error, why} ->
        "#{Hub.CLI.home(path)} cannot be read (#{:file.format_error(why)})"

      {:ok, text} ->
        case Jason.decode(text) do
          {:ok, %{}} -> nil
          {:ok, _} -> "#{Hub.CLI.home(path)} is not a JSON object"
          {:error, _} -> "#{Hub.CLI.home(path)} is not valid JSON"
        end
    end
  end

  def record_problem(_data_dir), do: nil

  defp plan_item({name, source, dest, patterns}, opts, origin \\ :setup) do
    dir = Path.basename(Path.dirname(source))
    # OpenCode resolves its plugin's real path to find bin/hub. A copy would instead
    # look for an executable in the user's config directory, including after refresh.
    mode = if dir == "opencode" and opts.mode == :copy, do: :link, else: opts.mode

    found =
      if dir == "opencode" and mode != :remove and not File.regular?(source),
        do: {:unchecked, "plugin source missing: #{source}"},
        else: what_is_at(dest, patterns, archive(opts, dir, dest))

    step =
      case {mode, found} do
        # left alone on a removal; refused otherwise, and --force does not help
        {:remove, {:unchecked, why}} ->
          {:leave, dest, why}

        {_, {:unchecked, why}} ->
          {:unchecked, dest, why}

        {:remove, :nothing} ->
          {:absent, dest}

        {:remove, {:ours, what}} ->
          {:remove, dest, what}

        {:remove, {:other, what}} ->
          {:leave, dest, what}

        {mode, :nothing} ->
          {:make, mode, dest, source}

        {mode, {:ours, what}} ->
          cond do
            right?(mode, dest, source) ->
              {:right, dest, source}

            origin == :refresh and pinned_link?(dest) ->
              {:refuse, dest,
               "#{what}; run #{opts.command} from the intended install to replace it"}

            true ->
              {:replace, mode, dest, source, what}
          end

        {mode, {:other, what}} ->
          if opts.force, do: {:replace, mode, dest, source, what}, else: {:refuse, dest, what}
      end

    {name, step}
  end

  # where a link into this home's archive release points
  defp archive(opts, dir, dest),
    do: Path.join([opts.home, ".local/agent-hub/current", dir, Path.basename(dest)])

  defp pinned_link?(dest),
    do:
      match?({:ok, _}, File.read_link(dest)) and
        File.stat(dest) not in [{:error, :enoent}, {:error, :enotdir}]

  defp right?(:link, dest, source) do
    case File.read_link(dest) do
      {:ok, text} -> Path.expand(text, Path.dirname(dest)) == source
      _ -> false
    end
  end

  defp right?(:copy, dest, source) do
    case File.lstat(dest) do
      {:ok, %{type: :directory}} ->
        same_tree?(source, dest)

      {:ok, %{type: :regular}} ->
        File.read(dest) == {:ok, copy_header(source) <> File.read!(source)}

      _ ->
        false
    end
  end

  # What is at `dest`: :nothing, {:ours, description} or {:other, description}.
  defp what_is_at(dest, patterns, archive) do
    case File.lstat(dest) do
      {:error, :enoent} ->
        :nothing

      # a parent that is a file, or a folder this user cannot read: not "nothing there"
      {:error, reason} ->
        {:unchecked, "cannot be checked (#{:file.format_error(reason)})"}

      {:ok, %{type: :symlink}} ->
        {:ok, text} = File.read_link(dest)
        target = Path.expand(text, Path.dirname(dest))
        dangling_archive? = target == archive and File.stat(dest) == {:error, :enoent}

        if dangling_archive? or ours_link?(target, patterns),
          do: {:ours, "a link to #{text}"},
          else: {:other, "a link to #{text}"}

      {:ok, %{type: :directory}} ->
        what =
          case File.ls(dest) do
            {:ok, entries} -> "a directory (#{length(entries)} entries)"
            {:error, _} -> "a directory"
          end

        if File.regular?(Path.join(dest, @copy_marker)),
          do: {:ours, "a copy made by hub.setup"},
          else: {:other, what}

      {:ok, %{type: :regular, size: size}} ->
        if our_copy_file?(dest),
          do: {:ours, "a copy made by hub.setup"},
          else: {:other, "a file (#{size} bytes)"}

      {:ok, %{type: type}} ->
        {:other, "a #{type}"}
    end
  end

  defp ours_link?(target, patterns) do
    Enum.any?(patterns, fn pattern ->
      case Regex.run(pattern, target) do
        [_, root] ->
          release_or_checkout?(root) or (not File.exists?(root) and release_shaped?(root))

        nil ->
          false
      end
    end)
  end

  # A release (bin/hubd and releases/start_erl.data) or a checkout (rel/overlays/bin/hubctl).
  defp release_or_checkout?(root),
    do:
      (File.regular?(Path.join(root, "bin/hubd")) and
         File.regular?(Path.join(root, "releases/start_erl.data"))) or
        File.regular?(Path.join(root, "rel/overlays/bin/hubctl"))

  # Where a version that is gone used to be: a Homebrew keg (Cellar/agent-hub/V/libexec, or the
  # opt path) or an unpacked archive (agent-hub-V). A deleted checkout is not recognised.
  defp release_shaped?(root),
    do:
      root =~ ~r{/Cellar/agent-hub/[^/]+/libexec\z} or root =~ ~r{/opt/agent-hub/libexec\z} or
        Path.basename(root) =~ ~r{\Aagent-hub-[0-9]}

  defp our_copy_file?(path) do
    case File.open(path, [:read], &IO.read(&1, :line)) do
      {:ok, line} when is_binary(line) -> String.starts_with?(line, @copy_header)
      _ -> false
    end
  end

  defp same_tree?(source, dest) do
    files = fn dir ->
      dir
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.map(&Path.relative_to(&1, dir))
    end

    from = files.(source)
    to = files.(dest) -- [@copy_marker]

    Enum.sort(from) == Enum.sort(to) and
      Enum.all?(from, fn f ->
        a = Path.join(source, f)
        b = Path.join(dest, f)
        File.dir?(a) == File.dir?(b) and (File.dir?(a) or File.read(a) == File.read(b))
      end)
  end

  defp copy_header(source), do: "#{@copy_header} from #{source}; run it again after an upgrade.\n"

  # -- apply ------------------------------------------------------------------------------

  defp apply_step({:make, mode, dest, source}), do: put(mode, dest, source)
  defp apply_step({:replace, mode, dest, source, _what}), do: put(mode, dest, source)
  defp apply_step({:remove, dest, _what}), do: File.rm_rf!(dest)
  defp apply_step(_), do: :ok

  # Build it beside `dest` under a hidden name, then put it in place: a link or a file
  # replaces what was there in one rename; a directory has to be removed first.
  defp put(mode, dest, source) do
    File.mkdir_p!(Path.dirname(dest))

    stage =
      Path.join(
        Path.dirname(dest),
        ".hub-setup-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(stage)
    tmp = Path.join(stage, "new")

    try do
      File.chmod!(stage, 0o700)

      case mode do
        :link ->
          File.ln_s!(source, tmp)

        :copy ->
          if File.dir?(source) do
            File.cp_r!(source, tmp)
            File.write!(Path.join(tmp, @copy_marker), "copied from #{source}\n")
          else
            File.write!(tmp, copy_header(source) <> File.read!(source))
          end
      end

      # rename replaces a link or a file in one step, but not a real directory, nor anything
      # with one: move the old one aside first, and put it back if the rename fails.
      if real_dir?(dest) or (real_dir?(tmp) and match?({:ok, _}, File.lstat(dest))) do
        old = Path.join(stage, "old")
        File.rename!(dest, old)

        case File.rename(tmp, dest) do
          :ok ->
            File.rm_rf!(old)

          {:error, reason} ->
            File.rename(old, dest)

            raise File.RenameError,
              reason: reason,
              source: tmp,
              destination: dest,
              action: "rename"
        end
      else
        File.rename!(tmp, dest)
      end
    after
      File.rm_rf(tmp)
      # Keep the old copy if the rollback rename itself failed.
      File.rmdir(stage)
    end
  end

  defp real_dir?(path), do: match?({:ok, %{type: :directory}}, File.lstat(path))

  # -- text -------------------------------------------------------------------------------

  defp describe(name, step, opts) do
    would = fn done, would -> if opts.dry_run, do: would, else: done end
    pad = String.pad_trailing("#{name}:", 8)

    case step do
      {:absent, dest} ->
        "#{pad}#{Hub.CLI.home(dest)}: nothing there"

      {:remove, dest, what} ->
        "#{pad}#{Hub.CLI.home(dest)}: #{would.("removed", "would remove")} #{what}"

      {:leave, dest, what} ->
        "#{pad}#{Hub.CLI.home(dest)}: left alone, #{what} (not a link of this hub's)"

      {:right, dest, source} ->
        "#{pad}#{Hub.CLI.home(dest)} #{arrow(if(Hub.Setup.Hooks.link?(dest), do: :link, else: :copy))} #{source} (already there)"

      {:make, mode, dest, source} ->
        "#{pad}#{Hub.CLI.home(dest)} #{arrow(mode)} #{source} (#{would.(made(mode), "would be " <> made(mode))})"

      {:replace, mode, dest, source, what} ->
        "#{pad}#{Hub.CLI.home(dest)} #{arrow(mode)} #{source} (#{would.("replaced", "would replace")} #{what})"

      {:refuse, dest, what} ->
        "#{pad}#{Hub.CLI.home(dest)}: #{what}, not a link of this hub's: left alone"

      {:unchecked, dest, why} ->
        "#{pad}#{Hub.CLI.home(dest)}: #{why}: left alone"
    end
  end

  defp arrow(:link), do: "->"
  defp arrow(:copy), do: "<="
  defp made(:link), do: "linked"
  defp made(:copy), do: "copied"

  # Claude Code is there, or this run sets it up (`--hooks`): its skill and lines go with it
  defp claude?(opts), do: Map.get(opts, :claude_code) != nil or Map.get(opts, :hooks) == :add

  defp claude_line(opts) do
    case {Map.get(opts, :claude_code), Map.get(opts, :hooks)} do
      {nil, :add} ->
        "claude: not found yet (no ~/.claude, no claude on PATH); --hooks sets it up, the skill with it"

      {nil, _} ->
        "claude: not found (no ~/.claude, no claude on PATH): no Claude Code skill, no Claude Code lines"

      {found, _} ->
        "claude: found #{found}"
    end
  end

  defp amp_line(%{amp: nil}),
    do: "amp:    not found (no ~/.config/amp, no amp on PATH): no Amp plugin, no Amp lines"

  defp amp_line(%{amp: found}), do: "amp:    found #{found}"

  # A config directory alone doesn't mean the hub was set up. Also catch partial installs
  # such as an OpenCode server whose plugin an older --remove took out.
  defp report_kept(opts, antigravity) do
    if opencode_items(opts) != [] or OpenCode.installed?(OpenCode.status(opts)) do
      Hub.CLI.info(
        "opencode: hub setup stays. `#{opts.command} --remove-opencode` removes the hub " <>
          "server, recorded allow rules, plugin and skill."
      )
    end

    if antigravity_items(opts) != [] or Hub.Setup.Antigravity.installed?(antigravity) do
      Hub.CLI.info(
        "antigravity: hub setup stays. `#{opts.command} --remove-antigravity` removes the hub " <>
          "server, hook, skill and all hub tool rules, including any you added by hand."
      )
    end
  end

  # The MCP entries --remove leaves to the person. Claude Code's is named only while
  # ~/.claude.json still holds one, as `--remove-hooks` says it (`ClaudeMcp.stays_line/1`); a
  # file it cannot read counts as holding one. Amp's is not read: named whenever Amp is found.
  defp mcp_left(opts) do
    claude = "`claude mcp remove --scope user hub`"
    amp = "`amp mcp remove hub`"

    case {Hub.Setup.Claude.status(opts.claude_json, opts.client) == {:ok, :absent}, opts.amp} do
      {false, nil} -> ". The MCP entry is yours to remove: #{claude}."
      {false, _} -> ". The MCP entries are yours to remove: #{claude}, #{amp}."
      {true, nil} -> ". Claude Code has no hub MCP entry left."
      {true, _} -> ". Claude Code has no hub MCP entry left; Amp's is yours to remove: #{amp}."
    end
  end

  defp after_text(%{mode: :remove} = opts),
    do: if(opts.dry_run, do: "dry run: nothing changed", else: "done") <> mcp_left(opts)

  defp after_text(opts) do
    client = sh_quote(opts.client)
    amp? = opts.amp != nil
    claude? = claude?(opts)
    next = next_lines(opts)

    [
      if(opts.dry_run, do: "dry run: nothing changed.", else: nil),
      upgrade_note(opts),
      if(amp? and opts.kind == :checkout,
        do:
          "From a checkout the Amp plugin finds no client by itself: start Amp with HUB_BIN=#{client}.",
        else: nil
      ),
      cond do
        # a dry run changes nothing, and a run that finds it all in place has nothing to restart for
        opts.dry_run or not Map.get(opts, :changed?, true) -> nil
        claude? and amp? -> "Restart Claude Code and Amp (or reload the plugin) to pick these up."
        amp? -> "Restart Amp (or reload the plugin) to pick these up."
        claude? -> "Restart Claude Code to pick these up."
        true -> nil
      end,
      if(next != [],
        do:
          "\nNext, not run by this command: register the hub's MCP server once, for every session.",
        else: nil
      )
    ]
    |> Enum.concat(next)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  # The registration lines still to run: none for a server that already runs this install's
  # client (read from Claude Code's and Amp's own files, never by running them). One that runs
  # another install's client, or anything else, is named with the line that takes it out
  # first; a file that cannot be read prints the line as before.
  defp next_lines(opts) do
    claude =
      if Map.get(opts, :mcp_done?, false) or not claude?(opts),
        do: [],
        else:
          registration(
            "Claude Code",
            Hub.Setup.Claude.status(opts.claude_json, opts.client),
            "claude mcp add --scope user hub -- #{sh_quote(opts.client)} mcp --harness claude",
            Hub.Setup.Claude.line(Hub.Setup.Claude.remove_argv()),
            opts.client
          )

    amp =
      if opts.amp,
        do:
          registration(
            "Amp",
            Hub.Setup.Amp.status(
              Map.get(opts, :amp_settings) || Hub.Setup.Amp.settings_path(opts.home),
              opts.client
            ),
            Hub.Setup.Amp.add_line(opts.client),
            Hub.Setup.Amp.remove_line(),
            opts.client
          ),
        else: []

    claude ++ amp
  end

  defp registration(_who, {:ok, :same}, _add, _remove, _client), do: []

  # Claude Code's file only: one that runs this client with arguments of the user's own
  # (`ClaudeMcp` calls that :other) counts too; Amp's :same already allows such additions
  defp registration("Claude Code", {:ok, {:other, client}}, _add, _remove, client), do: []

  defp registration(who, {:ok, {:ours, command}}, add, remove, _client),
    do: [
      "  (#{who}'s hub MCP server runs #{Hub.Setup.Amp.printable(command)}, another install's client: " <>
        "to use this one, run #{remove} first)",
      "  " <> add
    ]

  defp registration(who, {:ok, {:other, command}}, add, remove, _client),
    do: [
      "  (#{who} has an MCP server named hub that runs #{Hub.Setup.Amp.printable(command)}: " <>
        "to use this install's, run #{remove} first)",
      "  " <> add
    ]

  defp registration(_who, _absent_or_unreadable, add, _remove, _client), do: ["  " <> add]

  defp upgrade_note(%{mode: :copy, kind: :release}),
    do: "These are copies: the installed hub renews them when it starts after an upgrade."

  defp upgrade_note(%{mode: :copy, command: command}),
    do: "These are copies: run #{command} --copy again after every upgrade."

  defp upgrade_note(%{kind: :release, stable?: false, link_root: root, command: command}),
    do:
      "These point into #{root}, a path that changes with each version: run #{command} again after an upgrade."

  defp upgrade_note(_), do: nil

  defp sh_quote(s) do
    if s =~ ~r{\A[A-Za-z0-9_./@%+:=-]+\z},
      do: s,
      else: "'" <> String.replace(s, "'", ~S('\'')) <> "'"
  end

  defp present?(v), do: v not in [nil, ""]
end
