defmodule Hub.Setup.Allow do
  @moduledoc """
  `hub.setup --allow-tools` for Claude Code (with `--hooks`) and Codex (with `--codex`): the
  permission rules that let a session use the hub's own MCP tools without asking its person.
  Opt-in only: `--hooks` or `--codex` alone writes none, the refresh at hub start writes none,
  and an upgrade writes none. A tool a later release adds gets a rule only from a new run of
  setup; `hub.doctor` names it until then.

  The tools come in tiers, cut by what an unattended turn can be made to do:

  - read: `whoami`, `agents`, `status`, `inbox`, `channel`;
  - reply: `answer`, `progress`, `hold`;
  - start: `ask`, `tell`, `note`, `post`, `cancel`.

  `--allow-tools` allows read and reply (`:reply`), `--allow-tools=read` read only (`:read`),
  `--allow-tools=all` all three (`:all`). Every tool of the hub's MCP server is in one tier (a
  test holds them to `Hub.Setup.Antigravity.tools/0`, which a test holds to the client's
  `HubMcp.tools/0`). `listen` is not: only Antigravity's server lists it (`--listen`), so
  no rule here names it.

  The rules are exact names, one per tool, never a wildcard or a server-wide setting:

  - Claude Code: `mcp__hub__<tool>` in `permissions.allow` of the user settings file
    `--hooks` writes (`Hub.Setup.Hooks.add_allow/2`, the same text edit and writer as the
    hooks). Nothing goes into `permissions.deny` or `ask`: a person's own rule there on a hub
    tool wins over these, and is named.
  - Codex: `[mcp_servers.hub.tools.<tool>] approval_mode = "approve"` in the `config.toml`
    `--codex` writes (`Hub.Setup.CodexConfig.add_approvals/2`), what Codex itself writes when a
    person answers "Always allow". A tool that has a table already (Codex's own, or one with
    another mode) keeps it.

  The record (`hub-setup.json`, keys `claude_allow` and `codex_allow`) holds the choice, the
  file, the tier's tools at that run, and the rules (or tools) setup itself added. Only those
  are taken out again (`--no-allow-tools`, `--remove-hooks`); a rule that was there before,
  written by hand or by Codex's prompt, stays.
  """

  @read ~w(whoami agents status inbox channel)
  @reply ~w(answer progress hold)
  @start ~w(ask tell note post cancel)

  @type tier :: :read | :reply | :all

  @doc "The tiers in order, each with the tools it adds."
  def tiers, do: [read: @read, reply: @reply, start: @start]

  @doc "The tools a choice allows, in the tiers' order."
  @spec tools(tier()) :: [String.t()]
  def tools(:read), do: @read
  def tools(:reply), do: @read ++ @reply
  def tools(:all), do: @read ++ @reply ++ @start

  @doc "Claude Code's rule for one hub tool."
  def rule(tool), do: "mcp__hub__" <> tool

  @doc "Claude Code's rules for a choice."
  def rules(tier), do: Enum.map(tools(tier), &rule/1)

  @doc "OpenCode's exact MCP permission keys for a choice."
  def opencode_rules(tier), do: Enum.map(tools(tier), &"hub_#{&1}")

  @doc "A choice as written in the record, and back."
  def tier_name(tier), do: Atom.to_string(tier)

  def tier(name) when name in ["read", "reply", "all"], do: String.to_existing_atom(name)
  def tier(_), do: nil

  @doc "The tools of a choice, in words."
  def words(:read), do: "read tools"
  def words(:reply), do: "read and reply tools"
  def words(:all), do: "read, reply and start tools"

  @doc """
  The hub's limits as the text names them: `max_hops`, `max_open_calls` and the wake cap
  (`Hub.WakeCap.limit/0`, 0: off), from this install's config. Tests pass their own.
  """
  def limits(opts \\ %{}) do
    Map.get_lazy(opts, :hub_limits, fn ->
      %{hops: Hub.max_hops(), open_calls: Hub.max_open_calls(), wakes: Hub.WakeCap.limit()}
    end)
  end

  @doc "What no choice allows, in `explain/3`'s words and `hub.setup --help`'s."
  def not_requests,
    do:
      "They do not allow what a request asks for: an edit, a command or a push still meets " <>
        "that session's own rules and prompts."

  @doc """
  What a choice lets a session do, in one sentence: the first of `explain/3`'s words for it,
  and `hub.setup --help`'s line for it, so the two cannot differ.
  """
  def summary(:read), do: "With them a session can read its hub mail while you are away."
  def summary(:reply), do: "With them a session can answer another agent while you are away."

  def summary(:all),
    do:
      "With them a session can answer another agent while you are away, and start requests " <>
        "to other agents by itself."

  @doc """
  What the rules mean, in fixed words, for the strongest choice made in this run. Nothing in
  it is worded for a permission check: it is for the person who chose the rules. The clause on
  Claude Code's auto mode is there only when `harnesses` holds `:claude` (Codex has no such
  mode): actions an allow rule matches "resolve immediately", and only "everything else goes to
  the classifier" (code.claude.com/docs/en/permission-modes, "How auto mode evaluates actions").
  """
  def explain(tier, limits, harnesses \\ [:claude]) do
    first =
      "These rules let a session use the hub's own tools without asking you. " <> not_requests()

    middle =
      case tier do
        :read ->
          summary(:read) <>
            " They do not allow answer, progress or hold: those still meet that session's " <>
            "own permission settings, which by default ask you."

        :reply ->
          summary(:reply) <>
            " An allowed answer, progress or hold sends what the session writes to the agent " <>
            "that asked, without you reading it first."

        :all ->
          summary(:all) <>
            " An allowed answer, progress, hold, ask, tell, note or post sends what the session " <>
            "writes to other agents without you reading it first. #{limits_text(limits)}"
      end

    auto =
      if :claude in harnesses,
        do: [" In Claude Code's auto mode an allowed tool call is not reviewed before it runs."],
        else: []

    Enum.join([first, " ", middle | auto])
  end

  defp limits_text(%{hops: hops, open_calls: open, wakes: wakes}) do
    if is_integer(wakes) and wakes > 0,
      do: "The hub's limits are #{hops} hops, #{open} open calls and #{wakes} wakes an hour.",
      else: "The hub's limits are #{hops} hops and #{open} open calls; the wake cap is off."
  end

  # -- the plan ------------------------------------------------------------------------------

  @doc """
  The change for one harness (`:claude` or `:codex`) to the file at `path`, from `text` (the
  file as this run's other steps leave it; nil: no file), for `choice` (`:read`, `:reply`,
  `:all`, or `:off`: take out what setup wrote) and the harness's record (nil: none):

  `{:ok, plan}`, where a plan is `%{harness, path, old, new, action: :write | :none, choice,
  added, removed, yours, wins, record, before}`; or `{:error, why}` naming the
  file (a file that cannot be read as such, a link or owner this writer refuses).

  - `added`/`removed`: the rules (Claude Code) or tools (Codex) this changes;
  - `yours`: hub rules there that setup did not write: left alone;
  - `wins`: the person's own deny or ask rule (Claude Code) or another `approval_mode`
    (Codex) on a tool of this choice: `[{what, where}]`;
  - `record`: the record to keep after the write (nil: none), `before`: the one to keep
    while it is written (it covers every rule the write may leave);
  """
  def plan(harness, path, text, choice, record) do
    case plan_from(harness, path, text, choice, record) do
      {:error, why} -> {:error, "#{Hub.CLI.home(path)}: #{why}"}
      ok -> ok
    end
  end

  @doc """
  What `trusted/3` set apart, as a line of setup's: a string as it is; for
  `{:other, file, rules}`, that the file is not edited, which rules setup wrote there stay,
  and whether this run drops the record of them (`dropped?`; `opts.dry_run`: would).
  """
  def note_text(_harness, note, _opts, _dropped?) when is_binary(note), do: note

  def note_text(harness, {:other, file, rules}, opts, dropped?) do
    who = %{claude: "Claude Code", codex: "Codex", opencode: "OpenCode"}[harness]
    thing = if harness == :codex, do: "approvals", else: "rules"

    left =
      if rules == [],
        do: "",
        else:
          "; the #{thing} it wrote there stay (#{Enum.join(rules, ", ")}): take them out by " <>
            "hand if #{who} still reads that file"

    record =
      cond do
        not dropped? -> "; the record of them stays"
        opts.dry_run -> "; the record of them would be dropped"
        true -> "; the record of them is dropped"
      end

    "the --allow-tools choice was recorded for #{Hub.CLI.home(file)}, not for this file: " <>
      "setup does not edit that file" <> left <> record
  end

  @doc "What `trusted/3` set apart, for `hub.doctor`'s line."
  def doctor_note(note) when is_binary(note), do: "hub-setup.json: " <> note

  def doctor_note({:other, file, _rules}),
    do:
      "hub-setup.json: the --allow-tools choice is recorded for #{Hub.CLI.home(file)}, " <>
        "not this file; setup does not edit that file"

  @doc """
  The recorded choice of `harness` (from hub-setup.json, as read), as far as it is used:
  `{record, note}`. Setup acts on the record only when it names `path`, the file this run
  writes (Claude Code's user settings, Codex's config.toml of this run's CODEX_HOME); of
  "wrote" only the hub's own rules (or tools) are kept, and `note` names the rest. A record
  for any other file is nil, and `note` is `{:other, file, rules}`: that file is never
  edited, and `note_text/4` says so. `note` is nil when nothing was left out.
  """
  def trusted(_harness, record, _path) when not is_map(record), do: {nil, nil}

  def trusted(harness, record, path) do
    file = record["file"]
    all = units(harness, :all)
    wrote = List.wrap(record["wrote"])
    kept = Enum.filter(wrote, &(is_binary(&1) and &1 in all))
    left = wrote -- kept

    cond do
      not is_binary(file) or file == "" ->
        {nil, "the recorded --allow-tools choice names no file: ignored"}

      file != path ->
        {nil, {:other, file, kept}}

      true ->
        made =
          if harness == :claude and record["made"] in ["allow", "permissions"],
            do: record["made"]

        record =
          record
          |> Map.put("wrote", kept)
          |> Map.put("tools", Enum.filter(List.wrap(record["tools"]), &(&1 in tools(:all))))
          |> then(&if(made, do: Map.put(&1, "made", made), else: Map.delete(&1, "made")))

        note =
          if left != [],
            do:
              "the recorded --allow-tools choice lists what is no hub #{if harness == :claude, do: "rule", else: "tool"}, " <>
                "ignored: #{Enum.map_join(left, ", ", &inspect/1)}"

        {record, note}
    end
  end

  defp plan_from(harness, path, text, choice, record) do
    with {:ok, state} <- read_state(harness, text) do
      old_file = record && record["file"]
      same_file? = old_file == path
      old_wrote = if same_file?, do: List.wrap(record && record["wrote"]), else: []
      old_made = if same_file?, do: record["made"]
      all = units(harness, :all)

      {added, removed, wrote} =
        case choice do
          :off ->
            {[], Enum.filter(old_wrote, &(&1 in state.present)), []}

          tier ->
            wanted = units(harness, tier)
            added = Enum.reject(wanted, &(&1 in state.taken))
            removed = Enum.filter(old_wrote, &(&1 not in wanted and &1 in state.present))
            {added, removed, Enum.uniq(Enum.filter(old_wrote, &(&1 in wanted)) ++ added)}
        end

      # the container setup makes for its rules (Claude Code), taken out again only by setup
      made =
        if harness == :claude,
          do: (added != [] && Hub.Setup.Hooks.missing_container(text)) || old_made

      with {:ok, new} <- edit(harness, text, added, removed, old_made) do
        action = if new == text, do: :none, else: :write

        new_record =
          if choice == :off,
            do: nil,
            else:
              %{
                "tier" => tier_name(choice),
                "file" => path,
                "tools" => tools(choice),
                "wrote" => wrote
              }
              |> then(&if(made, do: Map.put(&1, "made", made), else: &1))

        before =
          case {choice, record} do
            {:off, _} -> record
            _ -> %{new_record | "wrote" => Enum.uniq(old_wrote ++ added)}
          end

        {:ok,
         %{
           harness: harness,
           path: path,
           old: text,
           new: new,
           action: action,
           choice: choice,
           added: added,
           removed: removed,
           yours: Enum.filter(all, &(&1 in state.present and &1 not in old_wrote)),
           wins: if(choice == :off, do: [], else: wins(harness, state, choice)),
           record: new_record,
           before: before
         }}
      end
    end
  end

  # what a harness's file holds: `present` the units allowed, `taken` those that have an entry
  # of any kind (Codex: a table with another mode is not replaced)
  defp read_state(:claude, text) do
    with {:ok, lists} <- Hub.Setup.Hooks.permissions(text) do
      {:ok,
       %{
         present: lists["allow"],
         taken: lists["allow"],
         deny: lists["deny"],
         ask: lists["ask"]
       }}
    end
  end

  defp read_state(:codex, text) do
    with {:ok, modes} <- Hub.Setup.CodexConfig.approval_modes(text) do
      {:ok,
       %{
         present: for({tool, "approve"} <- modes, do: tool),
         taken: Map.keys(modes),
         modes: modes
       }}
    end
  end

  defp units(:claude, tier), do: rules(tier)
  defp units(:codex, tier), do: tools(tier)
  defp units(:opencode, tier), do: opencode_rules(tier)

  defp edit(:claude, text, added, removed, made) do
    with {:ok, text, _} <- Hub.Setup.Hooks.remove_allow(text, removed, made),
         {:ok, text, _} <- Hub.Setup.Hooks.add_allow(text, added),
         do: {:ok, text}
  end

  defp edit(:codex, text, added, removed, _made) do
    with {:ok, text, _} <- Hub.Setup.CodexConfig.remove_approvals(text, removed),
         {:ok, text, _} <- Hub.Setup.CodexConfig.add_approvals(text, added),
         do: {:ok, text}
  end

  # a person's own rule that decides a tool of this choice before an allow rule does
  @server_rules ["mcp__hub", "mcp__hub__*"]

  defp wins(:claude, state, tier) do
    wanted = rules(tier)

    for {list, rules} <- [{"deny", state.deny}, {"ask", state.ask}],
        rule <- Enum.uniq(rules),
        rule in @server_rules or rule in wanted,
        do: {rule, list}
  end

  defp wins(:codex, state, tier) do
    for tool <- tools(tier),
        mode = state.modes[tool],
        mode not in [nil, "approve"],
        do: {tool, mode}
  end

  @doc """
  Whether `rule` (in Claude Code's deny, ask or allow list) covers every tool of the hub's
  server: `mcp__hub` or `mcp__hub__*`.
  """
  def server_rule?(rule), do: rule in @server_rules

  # -- hub.doctor ------------------------------------------------------------------------------

  @doc """
  `hub.doctor`'s one line for a harness (`:claude` or `:codex`): `{status, found, fix}`, from
  the file at `path` (`read`: what `Hub.Setup.Hooks.read/1` gave for it) and the recorded
  choice (nil: none). Never a warning for rules not chosen; a warning only for a tool of the
  chosen tier that has no rule and was not in the tier when setup ran (a later release added
  it: setup adds it only when run again).
  """
  def doctor(harness, path, read, record, command) do
    with {:ok, text} <- read, {:ok, state} <- read_state(harness, text) do
      case record && tier(record["tier"]) do
        nil -> doctor_none(harness, path, state, command)
        tier -> doctor_tier(harness, path, state, tier, record, command)
      end
    else
      {:error, why} ->
        # (a writer's reason may end in what a write would do; doctor writes nothing)
        why = String.replace(why, ~r/[;,] nothing written\z/, "")
        {:skipped, "#{path}: cannot tell which hub tools are allowed (#{why})", nil}
    end
  end

  defp doctor_none(harness, path, state, command) do
    allowed = Enum.filter(units(harness, :all), &(&1 in state.present))
    server = if harness == :claude, do: Enum.filter(state.present, &server_rule?/1), else: []

    cond do
      server != [] ->
        {:ok,
         "#{path}: permissions.allow holds #{Enum.join(server, ", ")} (yours, not setup's): " <>
           "every hub tool is allowed" <> wins_text(harness, state, :all), nil}

      allowed != [] ->
        mine =
          if harness == :claude,
            do: "rules setup did not write allow hub tools (yours)",
            else: "Codex holds approval_mode \"approve\" from its own prompt (yours)"

        {:ok, "#{path}: #{mine}: #{Enum.join(allowed, ", ")}" <> wins_text(harness, state, :all),
         nil}

      true ->
        {:ok,
         "#{path}: no hub tool is allowed: each session asks before it uses a hub tool " <>
           "(#{command} #{flag(harness)} --allow-tools allows the read and reply tools)", nil}
    end
  end

  defp doctor_tier(harness, path, state, tier, record, command) do
    server? = harness == :claude and Enum.any?(state.present, &server_rule?/1)
    has? = &(server? or unit(harness, &1) in state.present)
    then_tools = List.wrap(record["tools"])
    count = Enum.count(tools(tier), has?)

    # a tool a person set apart (a deny or ask rule of its own, a Codex table of another mode)
    # is named under "still wins", not as missing
    theirs = Enum.map(wins(harness, state, tier), &elem(&1, 0))
    set_apart? = &(has?.(&1) or unit(harness, &1) in theirs or &1 in theirs)
    new = Enum.reject(tools(tier) -- then_tools, set_apart?)
    out = Enum.reject(Enum.filter(tools(tier), &(&1 in then_tools)), set_apart?)
    again = "#{command} #{flag(harness)} --allow-tools#{suffix(tier)}"

    head =
      "#{path}: the hub's #{words(tier)} are allowed (#{count} " <>
        "#{thing(%{harness: harness}, count)}, #{again})"

    taken =
      if out == [],
        do: "",
        else: "; taken out by hand, and left out: #{Enum.join(out, ", ")}"

    rest = taken <> wins_text(harness, state, tier)

    if new == [] do
      {:ok, head <> rest, nil}
    else
      {:warn,
       head <>
         "; no rule for #{Enum.join(new, ", ")}, which a later release added: a session " <>
         "asks before it uses #{if length(new) == 1, do: "it", else: "them"}" <> rest, again}
    end
  end

  defp unit(:claude, tool), do: rule(tool)
  defp unit(:codex, tool), do: tool

  defp suffix(:reply), do: ""
  defp suffix(tier), do: "=" <> tier_name(tier)

  defp wins_text(harness, state, tier) do
    case wins(harness, state, tier) do
      [] ->
        ""

      wins when harness == :claude ->
        "; your own " <>
          Enum.map_join(wins, ", ", fn {rule, list} -> "#{rule} in permissions.#{list}" end) <>
          " still wins"

      wins ->
        "; your own " <>
          Enum.map_join(wins, ", ", fn {tool, mode} ->
            "approval_mode #{inspect(mode)} for #{tool}"
          end) <> " still wins"
    end
  end

  # -- the text ----------------------------------------------------------------------------

  @pad "allow:  "

  @doc "The lines that say what a plan did (or would do), each starting `allow:  `."
  def report(%{} = plan, opts) do
    would = fn done, would -> if opts.dry_run, do: would, else: done end
    where = Hub.CLI.home(plan.path)
    n = &length/1
    list = &Enum.join(&1, ", ")

    lines =
      case plan.choice do
        :off ->
          [
            if plan.removed == [] do
              "#{where}: no #{thing(plan, :many)} from #{opts.command} --allow-tools there; nothing to take out"
            else
              "#{where}: #{would.("took out", "would take out")} the #{n.(plan.removed)} " <>
                "#{thing(plan, n.(plan.removed))} #{opts.command} --allow-tools wrote: " <>
                list.(plan.removed)
            end
          ] ++ yours_line(plan, where)

        tier ->
          added =
            cond do
              plan.added == [] and plan.removed == [] and plan.wins == [] ->
                ["#{where}: the hub's #{words(tier)} are allowed there already"]

              plan.added == [] and plan.removed == [] ->
                ["#{where}: nothing to add for the hub's #{words(tier)}"]

              plan.added == [] ->
                []

              plan.harness == :claude ->
                [
                  "#{where}: #{would.("added", "would add")} #{n.(plan.added)} " <>
                    "#{thing(plan, n.(plan.added))} to permissions.allow: #{list.(plan.added)}"
                ]

              true ->
                [
                  "#{where}: #{would.("added", "would add")} approval_mode = \"approve\" for " <>
                    "#{n.(plan.added)} hub #{if n.(plan.added) == 1, do: "tool", else: "tools"}:\n" <>
                    indent(
                      Enum.map_join(plan.added, "\n", &Hub.Setup.CodexConfig.approval_table/1)
                    )
                ]
            end

          removed =
            if plan.removed == [],
              do: [],
              else: [
                "#{where}: #{would.("took out", "would take out")} #{n.(plan.removed)} " <>
                  "#{thing(plan, n.(plan.removed))} an earlier --allow-tools wrote, not in " <>
                  "this choice: #{list.(plan.removed)}"
              ]

          added ++ removed ++ yours_line(plan, where) ++ wins_lines(plan, where)
      end

    Enum.map(lines, &(@pad <> &1))
  end

  @doc """
  The explanation after the rules (`explain/2`) and the way out, for the strongest choice
  among `plans`; nothing when none of them allows a tool.
  """
  def closing(plans, opts) do
    case for(%{choice: c} <- plans, c != :off, do: c) do
      [] ->
        []

      tiers ->
        tier = Enum.max_by(tiers, &length(tools(&1)))
        harnesses = for %{harness: h, choice: c} <- plans, c != :off, uniq: true, do: h

        flags =
          for(%{harness: h, choice: c} <- plans, c != :off, uniq: true, do: flag(h))
          |> Enum.join(" ")

        [
          @pad <> explain(tier, limits(opts), harnesses),
          @pad <> "#{opts.command} #{flags} --no-allow-tools takes out the rules setup wrote."
        ]
    end
  end

  defp flag(:claude), do: "--hooks"
  defp flag(:codex), do: "--codex"
  defp flag(:opencode), do: "--opencode"

  defp yours_line(%{yours: []}, _where), do: []

  defp yours_line(%{harness: :claude, yours: yours}, where),
    do: ["#{where}: left as yours (setup did not write them): #{Enum.join(yours, ", ")}"]

  defp yours_line(%{harness: :codex, yours: yours}, where),
    do: [
      "#{where}: approval_mode = \"approve\" there from Codex's own prompt, left as yours: " <>
        Enum.join(yours, ", ")
    ]

  defp wins_lines(%{harness: :claude, wins: wins}, where) do
    for {rule, list} <- wins do
      which = if server_rule?(rule), do: "every hub tool", else: "that tool"

      what =
        if list == "deny",
          do: "Claude Code refuses #{which}",
          else: "Claude Code still asks before #{which}"

      "#{where}: your own rule #{rule} in permissions.#{list} still wins: #{what}"
    end
  end

  defp wins_lines(%{harness: :codex, wins: wins}, where) do
    for {tool, mode} <- wins,
        do:
          "#{where}: your own approval_mode = #{inspect(mode)} for #{tool} stays, and still " <>
            "wins over this choice"
  end

  defp thing(%{harness: :claude}, 1), do: "rule"
  defp thing(%{harness: :claude}, _), do: "rules"
  defp thing(%{harness: :codex}, 1), do: "approval"
  defp thing(%{harness: :codex}, _), do: "approvals"

  # four spaces before each line, none on an empty one
  defp indent(text) do
    text
    |> String.trim_trailing()
    |> String.split("\n")
    |> Enum.map_join("\n", &if(&1 == "", do: "", else: "    " <> &1))
  end
end
