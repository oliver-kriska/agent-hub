defmodule Mix.Tasks.Hub.Setup do
  @shortdoc "Link the hub skills and Amp plugins into your home directory, now and at every hub start"
  @moduledoc """
      mix hub.setup [--dry-run] [--force] [--copy | --remove] [--hooks] [--rearm | --no-rearm] [--codex] [--opencode] [--allow-tools[=read|all] | --no-allow-tools] [--antigravity]
      mix hub.setup --remove-hooks [--dry-run]
      mix hub.setup --remove-codex [--dry-run]
      mix hub.setup --remove-opencode [--dry-run]
      mix hub.setup --remove-antigravity [--dry-run]

  From a Linux release, `hub setup --systemd` starts the hub at login for this user.
  `hub setup --remove-systemd` stops it and removes that unit. Both accept `--dry-run`
  and neither changes client settings.

  Links `~/.claude/skills/hub` to the hub skill and `~/.config/amp/plugins/hub-inbox.ts` to
  the Amp plugin, making the two parent directories when they are missing. The skill only
  when Claude Code is there (`~/.claude` or `CLAUDE_CONFIG_DIR`, or `claude` on PATH), the
  Amp plugin only when Amp is there (`~/.config/amp`, or `amp` on PATH); every run says
  which it found.
  Nothing else without the options below: at the end it prints the MCP commands still to run
  yourself (Amp's only when Amp is there). One whose server already runs this install's
  client (in `~/.claude.json`, or under `amp.mcpServers` in Amp's settings file) is left
  out; one that runs another install's client, or something else named `hub`, is named
  first, with the command that takes it out.

  From a release (`hubctl hub.setup`) the links point at a path that survives upgrades:
  Homebrew's `opt` path (the formula's `hubctl` passes it as `HUB_STABLE_ROOT`), or
  `~/.local/agent-hub/current` when that is this release. Each is used only when it is the
  running release. Otherwise they point into the release itself, and it says to run it again
  after an upgrade. From a checkout they point at the checkout's own files.

  A link that is already right is left; one of ours that points elsewhere (an older
  version) is replaced. Anything else at either place (a directory, a file, another link)
  is left alone and nothing is changed, exit 1; `--force` replaces it.

  If a requested step refuses during planning, setup previews the independent steps and
  reports the blockers together. Nothing is written and no `claude` command runs. `--force`
  applies only to the skill and plugin, not to settings files. If a settings file changes
  after this check, setup stops and names any settings files it already wrote.

  - `--dry-run` prints what it would do and changes nothing.
  - `--copy` copies instead of linking, for a tool that does not follow links. An installed
    release's hub renews the copies when it starts after an upgrade; from a checkout, run it
    again.
  - `--remove` takes out only the Claude Code skill and Amp plugin that setup linked or
    copied. Use `--remove-opencode` and `--remove-antigravity` for those integrations.

  It is a standing choice: a run that links or copies records so (and how) in the data
  directory. At hub start, new items appear, copies are kept current and recognised dangling
  links are repaired (`Hub.Setup.refresh/1`). A live link to another install or checkout
  stays there until you explicitly run setup from the intended one. `--remove` stops the
  startup refresh but keeps the recorded hook, listening and permission choices.
  `--remove-hooks` takes the Claude Code hooks out and forgets the re-arm add.

  Claude Code hooks (opt-in). A plain run says whether they are in Claude Code's user
  settings (`~/.claude/settings.json`, or under `CLAUDE_CONFIG_DIR`) and writes nothing
  there.

  - `--hooks` adds, after the usual setup, two hook entries, on SessionStart and on Stop:
    `<hub> wait-hook` with `asyncRewake`. Every interactive Claude Code session then listens
    to the hub while it is idle, under its hub name (`HUB_NAME`, a Rex pane), else the name
    the hub keeps for it from its folder (`<folder>-claude`), and a delivery wakes it. It costs
    one small background process per open session (about 50 MB of memory, next to no CPU while
    it waits). `hub listen off FOLDER` turns a folder and the folders
    below it off; `HUB_LISTEN=off` one session. The entries
    go after the hooks already there; the rest of the file stays as it was, byte for byte. A
    second run changes nothing. `--dry-run` prints the JSON it would add.
    With Claude Code 2.1.139 or newer (`claude --version`) it also adds one on PostToolUse
    and one on PostToolUseFailure: `<hub>` with `"args": ["wait-hook", "--rearm"]`, after
    every tool call. A listener ends when it delivers something inside a turn; this entry
    starts the next one there and then, rather than at the turn's end. It also takes over from
    a listener that can only say that mail waits. With neither it ends in the launcher's shell
    before any runtime starts (about 5 ms, in the background). With an older Claude Code, or one whose version it cannot read, it leaves
    these two out and says why; `--rearm` adds them whatever the version, after naming the
    minimum. It looks for `claude` on PATH, then in `~/.local/bin`, `~/.claude/local` and
    `/opt/homebrew/bin`. It records the settings file, the version it read, and that the two
    are in the file (for the refresh at hub start, below).
    It also gives Claude Code the hub's MCP server for every session, by running
    `claude mcp add --scope user hub -- <hub> mcp --harness claude` (`Hub.Setup.Claude`):
    only when `claude` is on PATH and `~/.claude.json` (or `.claude.json` in
    `CLAUDE_CONFIG_DIR`) has no server named `hub`. The same server there: nothing to do.
    Another `hub` there: left alone and named, with the command that takes it out. No
    `claude`: it prints the line to run. `--dry-run` prints the line and runs nothing.
  - `--no-rearm` takes out the two entries after each tool call, leaves the first two, and
    records the choice: neither `--hooks` nor the hub at start adds them again until
    `--rearm` (the same as `--hooks --rearm`). With `--hooks` it adds the first two only.
  - `--remove-hooks` takes out all of these entries and does nothing else. The MCP server
    stays: it says so, with the line that removes it (`claude mcp remove --scope user hub`).

  On SessionStart and Stop any hook whose command ends in `hub wait-hook` counts as one of
  these: `--hooks` adds nothing beside it and `--remove-hooks` takes it out, a wrapper of
  your own named `hub` included. After a tool call only a `hub` with exactly those `args`
  counts; any other hook there is yours and stays. The settings file is written before anything else: a write it refuses (the file
  changed while this ran, no permission) stops the run with nothing changed.

  The hook names the client by a path that survives upgrades, so an upgrade needs no step.
  The refresh at hub start never adds the first two. Once per install, it adds the two
  after each tool call to the settings file `--hooks` recorded, and only when that file holds
  both of the first two, running this install's client, and not the two; when Claude Code
  reads 2.1.139 or newer (`claude --version`, else the version `--hooks` recorded); and
  never after `--no-rearm`. The hub reports the change in its terminal or service log
  and in its own log file.
  Once they were added (by it or by `--hooks`), it does not add them again: entries taken
  out by hand stay out until `--hooks` puts them back.

  Codex (opt-in), in `$CODEX_HOME` (else `~/.codex`). A plain run says whether the hub's part
  is there, and says nothing when there is no Codex home.

  - `--codex` adds, after the usual setup, the hub's MCP server to `config.toml` (the table
    `[mcp_servers.hub]`, appended; every other byte stays; with `tool_timeout_sec = 630`, so
    a wait up to the hub's 600 s is not cut at Codex's default (300 s, less before 0.141), a
    line it also adds to the table of an earlier setup) and two hooks to `hooks.json`, on
    SessionStart and UserPromptSubmit: `<hub> codex-hook`, async. A Codex session started as
    `codex --no-daemon` then starts a turn when a request, an answer, or word that one of its
    calls was not picked up or waits for a session that is not running, arrives for it, under its HUB_NAME or else its folder name (`<folder>-codex`); a plain
    `codex` runs under Codex's shared server and gets no push. `hub listen off FOLDER` turns
    push off in a folder (HUB_LISTEN set in the shell does not reach Codex's MCP server). An
    `mcp_servers.hub` that is there and different is refused, and nothing is changed: edit it,
    or take it out with `--remove-codex` when it runs a client named `hub`. The hooks run
    only once you trust them in Codex's `/hooks`, once; this command does not trust them.
    `--dry-run` prints the exact text it would add.
  - `--remove-codex` takes out that table and those hooks and does nothing else. A file left
    empty is deleted (a link is kept, emptied). Codex's records of your trust stay.

  OpenCode 1.x (opt-in), under `$XDG_CONFIG_HOME/opencode` (else `~/.config/opencode`):

  - `--opencode` adds the local server `mcp.hub` to `opencode.json` (or the existing
    `opencode.jsonc`), keeping comments and backing up a file before changing it. The server
    gets `"timeout": 630000` (ms), so a wait up to the hub's 600 s is not cut at OpenCode
    1.17's default 60 s; the entry of an earlier setup gets it added. It links
    `plugins/hub-inbox.ts` and `skills/hub`. Restart OpenCode to load the plugin.
  - `--allow-tools` uses the tiers below and exact `permission.hub_TOOL` rules, leaving
    existing rules and denials alone. `--no-allow-tools` takes out only recorded allows.
  - `--remove-opencode` takes out this server, the recorded allows and the two links alone.

  The hub's own tools in Claude Code and Codex (opt-in, `Hub.Setup.Allow`). Without a flag
  setup writes no permission rule.

  - `--allow-tools`, with `--hooks`, `--codex` or both: one rule per hub tool, by its exact
    name, for the read tools (`whoami`, `agents`, `status`, `inbox`, `channel`) and the reply
    tools (`answer`, `progress`, `hold`); `--allow-tools=read` the read tools only;
    `--allow-tools=all` also the tools that start something (`ask`, `tell`, `note`, `post`,
    `cancel`). Claude Code: `mcp__hub__<tool>` in `permissions.allow` of the settings file
    `--hooks` writes, edited as text as the hooks are; never `mcp__hub`, a wildcard, a project
    file, `deny` or `ask` (a person's own `deny` or `ask` rule on a hub tool still wins, and
    is named). Codex: `[mcp_servers.hub.tools.<tool>] approval_mode = "approve"` in
    `config.toml`, after the hub's table, as Codex writes it at "Always allow"; never
    `default_tools_approval_mode`, `approval_policy` or `sandbox_mode`, and a tool's table that
    is there already stays, whatever its mode. `--dry-run` prints each rule and, in fixed
    words, what the rules allow and what they do not. Recorded in the data directory with the
    rules setup wrote. Neither a later run without the flag, nor the hub at start, nor an
    upgrade writes a rule: a tool a later release adds asks until this runs again, and `hub
    doctor` names it.
  - `--no-allow-tools`, with `--hooks` or `--codex`: takes out the rules setup recorded writing
    to this run's file that are still there; a rule that was there before, a person's or
    Codex's own, stays. A narrower
    choice later takes out what setup wrote beyond it. `--remove-hooks` takes Claude Code's
    out with the hooks; `--remove-codex` takes out the hub's table with every approval in it,
    as before (Codex's own "Always allow" ones too), and says which setup wrote. Only this
    run's files are edited (Claude Code's user settings, Codex's `config.toml`): rules a
    record names in another file are named, never edited. When the rules cannot be taken
    out, `--remove-hooks` still takes the hooks out, and names the rules left behind.

  Antigravity (opt-in), for its CLI (`agy`), in Antigravity's personal folder
  `~/.gemini/config/`. Antigravity is found when that folder is there; without it nothing is
  written and no folder is made. A plain run says whether the hub's part is there.

  - `--antigravity` adds, after the usual setup, the hub's MCP server to `mcp_config.json`
    (`mcpServers.hub`: `<hub> mcp --harness antigravity`, with `timeoutSeconds` 630, so a wait
    up to 600 s is not cut at Antigravity's default 180 s; the entry of an earlier setup gets it
    added, a limit of your own stays) and links the hub skill into
    `~/.gemini/config/skills/`, and adds the hook `hub` to `hooks.json` (`<hub>
    antigravity-hook` on PreInvocation and Stop: it tells a conversation when it has hub
    mail, once per arrival). The other entries stay, in their order; the files are written
    again in Jason's layout. An `mcpServers.hub` or a hook `hub` that is there and different
    is refused, and nothing is changed. An `agy` that was running when this was tried started
    the hub's MCP server by itself, with no restart; whether a running one takes up the hook
    and the skill is not known, so restart open `agy` sessions to be sure.
  - `--allow-tools` with `--antigravity` (opt-in; `=all` the same, `=read` refused; refused in a
    run with `--hooks` or `--codex` too, which names the two runs instead): adds to `permissions.allow` in
    `~/.gemini/antigravity-cli/settings.json` the rule `mcp(hub/TOOL)` for each of the hub's
    thirteen tools not allowed there yet (the rule `agy` adds when a person answers "always
    allow"). An `agy` session then uses every hub tool without asking, `ask`, `answer` and
    `post` included; the hub's MCP server runs outside Antigravity's sandbox, and what other
    agents send through the hub reaches the session unreviewed. The rest of the file stays, in
    its order. A missing `settings.json` is made (0600); without `~/.gemini/antigravity-cli` no
    permission is written then, and the hub adds the rules at its first start after `agy`
    makes that folder. The choice is recorded with the tools its rules were written for: a
    tool a later release brings is allowed at the hub's next start; a rule taken out by hand
    stays out until `--allow-tools` runs again. Whether a running `agy` reads the changed
    settings without a restart is not known.
  - `--listen`, only with `--antigravity` (opt-in): an `agy` conversation whose turn ended
    waits on the hub for its next item instead of stopping. The hub's MCP server gets the
    argument `--listen` (it then lists the tool `listen`), Antigravity's limit for one tool call
    off (`timeoutSeconds` -1: per server entry, so for every hub tool call of that `agy` and for
    connecting; each call ends when the hub ends it) and `listen` run in the background; the hook's command ends in
    `--listen` (it then tells a conversation whose turn ended to call `listen`); with
    `--allow-tools` the rule `mcp(hub/listen)` too. A `listen` returns only when something
    came from another name, as often as the wake cap allows: each return is one model step of
    the person's quota. The choice is recorded: a later run without the flag keeps it,
    `--no-listen` turns it off, `--remove-antigravity` takes it out with the rest.
  - `--remove-antigravity` takes out that server, the hook `hub` in `hooks.json` when there is
    one, the `mcp(hub/TOOL)` rules of the hub's tools (whoever added them: one allowed by
    hand looks the same) and the recorded choice, and the skill link, and does nothing else. A `mcp_config.json` left with no servers
    is made empty again, as Antigravity made it.
  """
  use Mix.Task

  # Every option the parser takes. `help/0` names each one (a test holds it to this list).
  @switches [
    dry_run: :boolean,
    systemd: :boolean,
    remove_systemd: :boolean,
    force: :boolean,
    copy: :boolean,
    remove: :boolean,
    hooks: :boolean,
    remove_hooks: :boolean,
    codex: :boolean,
    remove_codex: :boolean,
    opencode: :boolean,
    remove_opencode: :boolean,
    antigravity: :boolean,
    remove_antigravity: :boolean,
    allow_tools: :boolean,
    listen: :boolean,
    rearm: :boolean
  ]

  # the taking-out options: one a run
  @removes [:remove, :remove_hooks, :remove_codex, :remove_opencode, :remove_antigravity]

  @doc false
  def switches, do: @switches

  @impl true
  def run(argv) do
    # before the option parser: it would refuse them, and nothing below may run
    if Hub.CLI.help?(argv) do
      Hub.CLI.info(help())
    else
      setup(argv)
    end
  end

  defp setup(argv) do
    opts = flags!(argv)

    if opts[:systemd] || opts[:remove_systemd] do
      Hub.Setup.Systemd.run(System.user_home!(), opts)
    else
      clients(opts)
    end
  end

  defp clients(opts) do
    mode = (opts[:remove] && :remove) || (opts[:copy] && :copy) || :link

    context =
      try do
        Hub.Setup.context(System.user_home!(), mode, context_flags(opts))
      rescue
        e in RuntimeError -> Hub.CLI.fail!("hub.setup: " <> Exception.message(e))
      end

    Hub.Setup.run(context)
  end

  # What the parsed flags ask of `Hub.Setup.context/3`. Apart from `run/1` so that the
  # wiring is tested without a run that could reach the real home. Antigravity's
  # `--allow-tools` only with `--antigravity`: the record keeps it, and the hub applies it at
  # its start.
  @doc false
  def context_flags(opts) do
    allow = allow_choice(opts)

    [
      force: opts[:force] == true,
      dry_run: opts[:dry_run] == true,
      hooks: hooks_choice(opts),
      codex: codex_choice(opts),
      opencode: opencode_choice(opts),
      antigravity: antigravity_choice(opts),
      antigravity_allow: opts[:antigravity] == true and opts[:allow_tools] in [true, "all"],
      claude_allow: if(opts[:hooks] == true, do: allow),
      codex_allow: if(opts[:codex] == true, do: allow),
      opencode_allow: if(opts[:opencode] == true, do: allow),
      antigravity_listen: opts[:listen],
      rearm: opts[:rearm]
    ]
  end

  # The parsed flags, or a usage error for flags that do not go together. Apart from `run/1`
  # so that the refusals are tested without a run that could reach the real home.
  @doc false
  def flags!(argv) do
    # `--allow-tools=read` and `=all`: the flag, and its value kept apart
    {argv, tier} =
      Enum.map_reduce(argv, nil, fn
        "--allow-tools=" <> tier, _ -> {"--allow-tools", tier}
        arg, tier -> {arg, tier}
      end)

    {opts, args} = Hub.CLI.parse!(argv, @switches, help: "hub.setup")

    opts = if tier, do: Keyword.replace(opts, :allow_tools, tier), else: opts
    command = Hub.CLI.command("hub.setup")
    allow = opts[:allow_tools]

    case Keyword.take(opts, [:systemd, :remove_systemd]) do
      [] ->
        :ok

      [{flag, true}] when args == [] ->
        if Keyword.drop(opts, [flag, :dry_run]) != [], do: Hub.CLI.fail!(usage(command))

      _ ->
        Hub.CLI.fail!(usage(command))
    end

    other_than_dry_run? = fn keep ->
      Enum.any?(opts, fn {k, v} -> k not in [:dry_run, keep] and v == true end)
    end

    # more than one taking-out option and nothing else: refused by name, with the runs to make
    removes = for {k, true} <- opts, k in @removes, do: k

    if length(removes) > 1 and args == [] and
         Enum.all?(opts, fn {k, v} -> k in [:dry_run | @removes] or v != true end),
       do: Hub.CLI.fail!(one_remove(command, removes, opts[:dry_run] == true))

    tiered? = Enum.any?([:hooks, :codex, :opencode], &(opts[&1] == true))

    bad? =
      args != [] ||
        (opts[:remove] &&
           (opts[:copy] || opts[:force] || tiered? || opts[:antigravity])) ||
        (opts[:remove_hooks] && other_than_dry_run?.(:remove_hooks)) ||
        (opts[:remove_codex] && other_than_dry_run?.(:remove_codex)) ||
        (opts[:remove_opencode] && other_than_dry_run?.(:remove_opencode)) ||
        (opts[:remove_antigravity] && other_than_dry_run?.(:remove_antigravity)) ||
        (tier != nil and tier not in ["read", "all"]) ||
        (allow != nil and not tiered? and opts[:antigravity] != true) ||
        (allow == false and not tiered?) ||
        Enum.count(argv, &(&1 in ["--allow-tools", "--no-allow-tools"])) > 1 ||
        (opts[:listen] != nil && opts[:antigravity] != true) ||
        (opts[:rearm] != nil and removes != [])

    if bad?, do: Hub.CLI.fail!(usage(command) <> "\n\nWhat each option does: #{command} --help")

    # one flag, two meanings: Claude Code's and Codex's tiers, Antigravity's every tool
    if allow != nil and opts[:antigravity] == true and tiered?,
      do: Hub.CLI.fail!(two_runs(command, opts, tier))

    if allow == "read" and opts[:antigravity] == true,
      do:
        Hub.CLI.fail!(
          "#{command}: --allow-tools=read is for --hooks and --codex and --opencode; Antigravity's " <>
            "--allow-tools allows every hub tool. Run them one at a time."
        )

    opts
  end

  defp usage(command) do
    "usage: #{command} [--dry-run] [--force] [--copy | --remove] [--hooks] [--rearm | --no-rearm] [--codex] " <>
      "[--opencode] [--allow-tools[=read|all] | --no-allow-tools] " <>
      "[--antigravity [--allow-tools] [--listen | --no-listen]]\n" <>
      "       #{command} --systemd [--dry-run]\n" <>
      "       #{command} --remove-systemd [--dry-run]\n" <>
      "       #{command} --remove-hooks [--dry-run]\n" <>
      "       #{command} --remove-codex [--dry-run]\n" <>
      "       #{command} --remove-opencode [--dry-run]\n" <>
      "       #{command} --remove-antigravity [--dry-run]"
  end

  @doc """
  What `--help` (or `-h`) prints, and all it does: it reads nothing (no home, no data
  directory, no hub) and writes nothing. The tiers' sentences are the ones the dry run prints
  (`Hub.Setup.Allow.summary/1`).
  """
  def help do
    command = Hub.CLI.command("hub.setup")
    tools = fn tier -> Enum.join(Hub.Setup.Allow.tiers()[tier], ", ") end

    tier_line = fn flag, tier ->
      "  #{String.pad_trailing(flag, 19)}  the #{Hub.Setup.Allow.words(tier)}. " <>
        Hub.Setup.Allow.summary(tier)
    end

    """
    #{usage(command)}

    Links the hub skill into Claude Code and the hub-inbox plugin into Amp (each only when it is
    installed), now and at every hub start, and prints the MCP commands still to run yourself.
    Each option that sets something up is opt-in; a run with none of them sets up nothing else.

    Setting up:
      --dry-run                 print what it would do and change nothing; goes with every option
      --systemd                 Linux archive only, on its own: start now and at login for this user
      --hooks                   Claude Code: hooks that keep an idle session listening to the hub
                                (a delivery wakes it), and the hub's MCP server for every session
                                (claude mcp add when there is no hub server yet; without claude
                                on PATH, the line to run)
      --rearm                   Claude Code: also the two entries after each tool call, whatever
                                version it reads (alone it adds the hooks as --hooks does)
      --no-rearm                Claude Code: take those two entries out, and keep them out until
                                --rearm (recorded)
      --codex                   Codex: the hub's MCP server in config.toml and its hooks in hooks.json
      --opencode                OpenCode: the hub's MCP server in opencode.json or opencode.jsonc,
                                the inbox plugin and the skill; back up the config before editing
      --antigravity             Antigravity CLI (agy): the hub's MCP server, its hook and the skill,
                                under ~/.gemini/config
      --listen, --no-listen     with --antigravity: an agy conversation whose turn ended waits on
                                the hub for its next item (recorded; --no-listen turns it off)
      --allow-tools[=read|all]  with --hooks, --codex or --opencode: let a session use hub tools
                                without asking you (the tiers below)
      --allow-tools             with --antigravity: every hub tool in agy (=all the same, =read refused)
      --no-allow-tools          with --hooks, --codex or --opencode: remove recorded rules only
      --copy                    copy the skill and plugin instead of linking them
                                (OpenCode's plugin always needs a link to find the hub)
      --force                   replace something else at the skill's or the plugin's place

    Taking out (each alone, or with --dry-run):
      --remove-systemd          stop the hub and remove its systemd user unit (Linux archive)
      --remove                  only the Claude Code skill and Amp plugin that setup linked or copied;
                                stop the startup refresh, leaving OpenCode and Antigravity in place
      --remove-hooks            Claude Code's hub hooks, and the rules setup recorded writing there
                                (the MCP server stays; it names the line that takes it out)
      --remove-codex            the hub's table in config.toml (every approval in it, Codex's own
                                too) and its hooks in hooks.json
      --remove-opencode         OpenCode's hub server, recorded allow rules, plugin and skill links
      --remove-antigravity      the hub's server, hook, mcp(hub/TOOL) rules and skill link in agy

    --allow-tools for --hooks, --codex and --opencode: one rule per hub tool, by its exact name.
      read tools:   #{tools.(:read)}
      reply tools:  #{tools.(:reply)}
      start tools:  #{tools.(:start)}
    #{tier_line.("--allow-tools=read", :read)}
    #{tier_line.("--allow-tools", :reply)}
    #{tier_line.("--allow-tools=all", :all)}
    #{Hub.Setup.Allow.not_requests()}

    Refused (exit 1, nothing changed):
      --allow-tools or --no-allow-tools in a run with --antigravity and --hooks, --codex or --opencode
        (it names the two runs to make instead); --allow-tools=read with --antigravity
      --allow-tools without --hooks, --codex, --opencode or --antigravity; --no-allow-tools without
        --hooks, --codex or --opencode; more than one of --allow-tools and --no-allow-tools
      --listen or --no-listen without --antigravity
      --rearm or --no-rearm with a --remove option; --remove with any setting-up option
      more than one of --remove, --remove-hooks, --remove-codex, --remove-opencode and --remove-antigravity (it
        names the runs to make instead, one at a time)
      any argument that is not an option; an --allow-tools= value other than read or all

    Add --dry-run to any of these to see each file and each rule before it changes.
    In the reference (docs/hub-reference.md): "Install", "An idle Claude Code session: the hub
    hooks (opt-in)", "Allowing the hub's own tools in Claude Code and Codex (opt-in)", "An open
    Codex session: requests start a turn", "An Antigravity CLI session: mail at its next step".
    """
    |> String.trim_trailing()
  end

  defp two_runs(command, opts, tier) do
    harnesses =
      for {key, flag} <- [hooks: "--hooks", codex: "--codex", opencode: "--opencode"],
          opts[key] == true,
          do: flag

    flag =
      case opts[:allow_tools] do
        false -> "--no-allow-tools"
        true -> "--allow-tools"
        _ -> "--allow-tools=#{tier}"
      end

    antigravity = if opts[:allow_tools] in [true, "all"], do: " --allow-tools", else: ""

    why =
      if opts[:allow_tools] == false,
        do: "is for #{Enum.join(harnesses, " and ")}, not for --antigravity",
        else:
          "means one thing for #{Enum.join(harnesses, " and ")} and another for " <>
            "--antigravity (there it allows every hub tool)"

    # the rest of the refused line, each option in the run it applies to: the skill's and the
    # plugin's (`--copy`, `--force`) and `--dry-run` in both; `--rearm` (Claude Code's hooks) in
    # the first, `--listen` (Antigravity's) in the second
    both = flags(opts, copy: "--copy", force: "--force", dry_run: "--dry-run")
    first = flags(opts, rearm: "--rearm") <> both
    second = flags(opts, listen: "--listen") <> both

    "#{command}: #{flag} #{why}. Run them one at a time:\n" <>
      "  #{command} #{Enum.join(harnesses, " ")} #{flag}#{first}\n" <>
      "  #{command} --antigravity#{antigravity}#{second}"
  end

  # " --key" for each `key` set true, " --no-key" for one set false (a negatable option given
  # as `--no-…`), in the order of `names`
  defp flags(opts, names) do
    Enum.map_join(names, fn {key, flag} ->
      case opts[key] do
        true -> " " <> flag
        false when key in [:rearm, :listen] -> " --no-" <> String.trim_leading(flag, "--")
        _ -> ""
      end
    end)
  end

  # Each taking-out option asked for, as its own run, in the order given; `--dry-run` kept
  defp one_remove(command, removes, dry_run?) do
    dry = if dry_run?, do: " --dry-run", else: ""

    "#{command} takes one --remove option a run. Run them one at a time:\n" <>
      Enum.map_join(removes, "\n", fn k ->
        "  #{command} --#{String.replace(Atom.to_string(k), "_", "-")}#{dry}"
      end)
  end

  # :add, :remove, :rearm_off or nil; `--no-hooks` and `--no-remove-hooks` ask for neither.
  # `--rearm` adds as `--hooks` does; `--no-rearm` alone takes out the re-arm entries only.
  @doc false
  def hooks_choice(opts) do
    cond do
      opts[:hooks] == true -> :add
      opts[:remove_hooks] == true -> :remove
      opts[:rearm] == true -> :add
      opts[:rearm] == false -> :rearm_off
      true -> nil
    end
  end

  # For `--hooks` and `--codex`: `--allow-tools` read and reply (:reply), `=read` (:read), `=all`
  # (:all), `--no-allow-tools` (:off), or neither (nil)
  @doc false
  def allow_choice(opts) do
    case opts[:allow_tools] do
      true -> :reply
      "read" -> :read
      "all" -> :all
      false -> :off
      nil -> nil
    end
  end

  # :add, :remove or nil, as for the hooks
  @doc false
  def codex_choice(opts) do
    cond do
      opts[:codex] == true -> :add
      opts[:remove_codex] == true -> :remove
      true -> nil
    end
  end

  defp opencode_choice(opts) do
    cond do
      opts[:opencode] == true -> :add
      opts[:remove_opencode] == true -> :remove
      true -> nil
    end
  end

  # :add, :remove or nil, as for the hooks
  @doc false
  def antigravity_choice(opts) do
    cond do
      opts[:antigravity] == true -> :add
      opts[:remove_antigravity] == true -> :remove
      true -> nil
    end
  end
end
