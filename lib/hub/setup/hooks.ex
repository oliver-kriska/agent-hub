defmodule Hub.Setup.Hooks do
  @moduledoc """
  The Claude Code hook entries of `hub.setup --hooks`: on SessionStart and on Stop,
  `<client> wait-hook` with `asyncRewake`, so an idle session listens to the hub and wakes
  when something arrives for its name (`hub wait-hook`, priv/hub/client/claude_code.exs); and on
  PostToolUse and PostToolUseFailure, the client with `wait-hook --rearm` in exec form (`args`:
  spawned without a shell, so the client's launcher sees Claude Code as its parent), which arms
  the listener again inside a turn after a delivery ended it (`HubRearm` in priv/hub/client/claude_code.exs).
  That one runs after every tool call and ends in the launcher's shell unless the session's
  listener has delivered since it armed, or can only say that mail waits (about 5 ms, in the
  background).

  They go into Claude Code's user settings (`~/.claude/settings.json`, or
  `$CLAUDE_CONFIG_DIR/settings.json`), and only when asked: plain `hub.setup` says whether
  they are there and which flag adds them. The file is edited as text, not rewritten:

  - an entry is appended after the event's existing ones (or the event, or `hooks`, is added
    at the end of its object), in the file's own indentation; nothing else moves, and every
    other byte stays as it was;
  - entries that are there already (a `wait-hook` command) are left, so a second run changes
    nothing;
  - a file that is not a JSON object, or whose `hooks` or event is not what Claude Code
    reads (an object, a list), is refused and left alone;
  - the result is checked by decoding it: it must be the old settings plus the entries;
  - written atomically: a temp file in a private (0700) folder next to it gets the old file's
    mode (0600 for a new one) and is renamed over it; through a link, the link's target is
    written. A file that changed while this ran is not overwritten.

  Removal takes out only `wait-hook` hooks, each in the form its event takes: the hook, and
  the group, the event and `hooks` when that left them empty; the result is checked to decode to exactly the settings without
  them. After an install and a removal the file means what it did, and is byte for byte as
  it was except: an empty `"hooks": {}` or `"Stop": []` that was there before goes (it meant
  nothing), an empty object written `{ }` comes back as `{}`, and in a CRLF file the lines
  added use `\n` while installed.

  The same reader and writer serve Codex's `hooks.json` (`hub.setup --codex`, kind `:codex`):
  on SessionStart and UserPromptSubmit, `<client> codex-hook`, async, timeout 5 s, which
  records the session's thread for push (`hub codex-hook`, priv/hub/client/codex.exs). Codex's file
  has the same shape (`hooks`, an event, a list of groups, each with `hooks`). Every function
  that takes `kind` defaults to `:claude`.
  """

  @events %{
    claude: ["SessionStart", "Stop", "PostToolUse", "PostToolUseFailure"],
    codex: ["SessionStart", "UserPromptSubmit"]
  }
  # Claude Code's events after a tool call (it succeeded, it failed): the re-arm entry's
  @rearm_events ["PostToolUse", "PostToolUseFailure"]
  @rearm_args ["wait-hook", "--rearm"]
  # Antigravity's hook (`Hub.Setup.Antigravity`) has its own file shape: only the name here
  @tool %{claude: "wait-hook", codex: "codex-hook", antigravity: "antigravity-hook"}

  # Claude Code holds every hook's timer to 2^31-1 ms (`Math.min(timeoutMs, 2147483647)` in
  # 2.1.329), about 24.8 days: the largest timeout that means what it says. A waiter killed
  # at its expiry is not replaced until a turn ends; nothing wakes the session to re-arm.
  @timeout 2_147_483

  # Codex: the hook only records the thread, in the background (`async`); it stops itself
  # after 3 s.
  @codex_timeout 5

  def events(kind \\ :claude), do: Map.fetch!(@events, kind)
  def rearm_events, do: @rearm_events

  # Claude Code runs hooks with `args` (exec form) from 2.1.139; an older one runs the re-arm
  # entry's client alone, with no arguments
  @rearm_min {2, 1, 139}
  def rearm_min, do: dotted(@rearm_min)

  # `asyncRewake` first ships in Claude Code 2.1.69 (npm bisect, 2026-12-11). An older one reads
  # a command hook as a plain object and drops the key it does not know: the settings file is
  # not refused, and every entry runs as a blocking hook (SessionStart holds the session's
  # start, Stop the turn's end, while `wait-hook` waits, up to `@timeout`)
  @wake_min {2, 1, 69}
  def wake_min, do: dotted(@wake_min)

  defp dotted(version), do: version |> Tuple.to_list() |> Enum.join(".")

  @doc """
  The line of `claude --version` from `claude` (an absolute path; nil: none found) that
  starts with a version (else its first), or nil when it cannot be run, fails, takes more
  than `timeout` ms or writes more than 64 KiB; such a program is killed. Never raises.
  """
  @version_out_max 65_536
  def claude_version(claude, timeout \\ 10_000)
  def claude_version(nil, _timeout), do: nil

  def claude_version(claude, timeout) do
    port =
      Port.open({:spawn_executable, claude}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: ["--version"]
      ])

    case collect(port, "", System.monotonic_time(:millisecond) + timeout) do
      {:ok, out} ->
        lines = out |> String.split("\n") |> Enum.map(&String.trim/1)
        Enum.find(lines, &Regex.match?(~r/\A\d+\.\d+\.\d+/, &1)) || hd(lines)

      :failed ->
        nil

      # past the time limit, or more output than a version line
      _ ->
        stop(port)
        nil
    end
  rescue
    _ -> nil
  end

  defp collect(port, acc, deadline) do
    receive do
      {^port, {:data, data}} when byte_size(acc) + byte_size(data) > @version_out_max -> :too_much
      {^port, {:data, data}} -> collect(port, acc <> data, deadline)
      {^port, {:exit_status, 0}} -> {:ok, acc}
      {^port, {:exit_status, _}} -> :failed
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end

  defp stop(port) do
    try do
      with {:os_pid, pid} <- Port.info(port, :os_pid),
           do:
             System.cmd(Hub.AgentProc.system_tool("kill"), ["-KILL", Integer.to_string(pid)],
               stderr_to_stdout: true
             )
    rescue
      _ -> :ok
    end

    Port.close(port)
  rescue
    _ -> :ok
  end

  @doc """
  Whether a Claude Code of `version` (the first line of `claude --version`; nil when it could
  not be read) runs the re-arm entry: `:ok`, `{:old, version}` or `:unknown`.
  """
  def rearm_support(version), do: support(version, @rearm_min)

  @doc """
  Whether a Claude Code of `version` (as for `rearm_support/1`) runs an entry with
  `asyncRewake` in the background (`wake_min/0`): `:ok`, `{:old, version}` or `:unknown`.
  """
  def wake_support(version), do: support(version, @wake_min)

  defp support(nil, _min), do: :unknown

  defp support(version, min) when is_binary(version) do
    case Regex.run(~r/\A\s*(\d+)\.(\d+)\.(\d+)/, version) do
      [v, a, b, c] ->
        if {String.to_integer(a), String.to_integer(b), String.to_integer(c)} >= min,
          do: :ok,
          else: {:old, String.trim(v)}

      nil ->
        :unknown
    end
  end

  def timeout, do: @timeout

  @doc "Claude Code's user settings file under `home`, or in `config_dir` (CLAUDE_CONFIG_DIR)."
  def settings_path(home, config_dir \\ System.get_env("CLAUDE_CONFIG_DIR")) do
    case config_dir do
      dir when dir in [nil, ""] -> Path.join(home, ".claude/settings.json")
      dir -> Path.join(Path.expand(dir), "settings.json")
    end
  end

  @doc "The command a hook entry runs: the client, shell-quoted, and `wait-hook` (`codex-hook`)."
  def command(client, kind \\ :claude), do: sh_quote(client) <> " " <> Map.fetch!(@tool, kind)

  @doc "One event's entry (a matcher group), keys in Claude Code's (Codex's) order."
  def entry(command, kind \\ :claude)

  def entry(command, :codex) do
    hook =
      Jason.OrderedObject.new([
        {"type", "command"},
        {"command", command},
        {"timeout", @codex_timeout},
        {"async", true}
      ])

    Jason.OrderedObject.new([{"hooks", [hook]}])
  end

  def entry(command, :claude) do
    hook =
      Jason.OrderedObject.new([
        {"type", "command"},
        {"command", command},
        {"asyncRewake", true},
        {"timeout", @timeout}
      ])

    Jason.OrderedObject.new([{"hooks", [hook]}])
  end

  @doc """
  Claude Code's entry for `event`, running `client`: `<client> wait-hook` on SessionStart and
  Stop; on PostToolUse and PostToolUseFailure the exec form, `command` the client's path and
  `args` `["wait-hook", "--rearm"]` (no shell between Claude Code and the launcher, which
  looks for the mark of its parent, `$PPID`). No matcher: after every tool.
  """
  def entry_for(event, client) when event in @rearm_events do
    hook =
      Jason.OrderedObject.new([
        {"type", "command"},
        {"command", client},
        {"args", @rearm_args},
        {"asyncRewake", true},
        {"timeout", @timeout}
      ])

    Jason.OrderedObject.new([{"hooks", [hook]}])
  end

  def entry_for(_event, client), do: entry(command(client), :claude)

  # one shell word naming a client called `hub`: bare, a path without shell syntax, or a path
  # in single quotes (an apostrophe as '\'') or in double quotes (nothing expanded)
  @hub_word ~S{(?:hub|[^\s'"`$;&|<>()\\]*/hub|'(?:[^']|'\\'')*/hub'|"[^"$`\\]*/hub")}

  @doc """
  Whether a hook (a decoded map) is one of ours: its command runs `hub wait-hook` (for Codex
  `hub codex-hook`). Any client path counts (an older version's, another install's), and so
  does a wrapper of the user's own that is named `hub`: it is the same hook, and a second one
  beside it would race it. The whole command is that one word and the tool: `hub`, or a path
  ending in `/hub`, bare or in quotes (`'/my tools/hub' wait-hook`). A longer command that
  runs it (`x && /path/hub wait-hook`, `FOO=1 hub wait-hook`) is the user's: not counted, so
  a removal leaves it. For Claude Code also the re-arm entry's exec form (`entry_for/2`): a
  `command` that is `hub` or a path ending in `/hub`, and `args` exactly
  `["wait-hook", "--rearm"]`. Any other hook with `args` is not ours.
  """
  def ours?(hook, kind \\ :claude)

  # the re-arm entry's exec form: the client (any path, `hub` bare) and exactly its two args
  def ours?(%{"command" => command, "args" => @rearm_args}, :claude) when is_binary(command),
    do: rearm_client?(command)

  def ours?(%{"args" => _}, _kind), do: false

  def ours?(%{"command" => command}, kind) when is_binary(command) do
    tool = Regex.escape(Map.fetch!(@tool, kind))
    # Antigravity's hook with `hub.setup --antigravity --listen` (`Hub.Setup.Antigravity`)
    flag = if kind == :antigravity, do: "(?:\\s+--listen)?", else: ""
    command =~ ~r/\A\s*#{@hub_word}\s+#{tool}#{flag}\s*\z/
  end

  def ours?(_, _kind), do: false

  # exec form: the path as written, no shell quoting
  defp rearm_client?(command), do: command == "hub" or String.ends_with?(command, "/hub")

  # Whether `hook` is ours in the form `event` takes: the re-arm entry after a tool call, the
  # plain one elsewhere. A plain `wait-hook` after every tool call (written by hand) would arm at
  # each call, a runtime each time: not counted as the re-arm entry, so setup adds that; and as
  # it is not counted, removal leaves it (and the exec form on another event) as the user's.
  # Every reader and writer here goes by this, so what is installed is what is removed.
  defp fits?(event, hook, :claude),
    do: ours?(hook, :claude) and Map.has_key?(hook, "args") == event in @rearm_events

  defp fits?(_event, hook, kind), do: ours?(hook, kind)

  @doc """
  Which events already hold one of our hooks, for settings `text` (nil: no file):
  `{:ok, [event]}` or `{:error, why}`.
  """
  def installed(text, kind \\ :claude) do
    with {:ok, hooks} <- matches(text, kind), do: {:ok, for({e, _} <- hooks, uniq: true, do: e)}
  end

  defp matches(text, kind) do
    with {:ok, settings} <- decode(text), {:ok, hooks} <- hooks_of(settings, kind) do
      found =
        for e <- events(kind),
            %{"hooks" => list} <- List.wrap(hooks[e]),
            h <- List.wrap(list),
            fits?(e, h, kind),
            do: {e, h}

      {:ok, found}
    end
  end

  # Only a literal shell word: bare safe characters, or single quotes with escaped apostrophes.
  # Keep Claude's conservative subset for Codex too; never interpret shell syntax.
  @literal_word ~S{('/(?:[^']|'\\'')*'|/[A-Za-z0-9_./@%+:=-]*)}
  @doc "Direct absolute client paths by event in already validated hook settings."
  def literal_paths(text, kind \\ :claude) do
    {:ok, hooks} = matches(text, kind)
    tool = Regex.escape(Map.fetch!(@tool, kind))
    literal = ~r/\A[ \t]*#{@literal_word}[ \t]+#{tool}[ \t]*\z/

    for {event, %{"type" => "command", "command" => cmd} = hook} <- hooks,
        path <- literal_path(hook, cmd, literal),
        uniq: true,
        do: {event, path}
  end

  # exec form: the command is the path itself
  defp literal_path(%{"args" => _}, "/" <> _ = path, _literal), do: [path]
  defp literal_path(%{"args" => _}, _cmd, _literal), do: []

  defp literal_path(_hook, cmd, literal) do
    for [word] <- Regex.scan(literal, cmd, capture: :all_but_first),
        do: word |> String.trim("'") |> String.replace(~S('\''), "'")
  end

  @doc "A missing or different literal client in validated hooks; same-file aliases count as current."
  def client_path_problem(text, client, kind \\ :claude) do
    others =
      for {event, path} <- literal_paths(text, kind),
          path != client and not Hub.Setup.same_file?(path, client),
          do: {event, path}

    case Enum.find(others, fn {_, path} -> not File.exists?(path) end) do
      {event, path} ->
        {:missing, event, path}

      nil ->
        case others do
          [{event, path} | _] -> {:other, event, path}
          [] -> nil
        end
    end
  end

  @doc """
  For each event with a hook of ours, how many other hooks come after the first of ours in it
  (`[{event, n}]`, only n > 0). Codex keys a hook's trust by its place in the file (event,
  group, hook), so taking ours out moves those, and Codex asks to review them again.
  """
  def after_ours(nil, _kind), do: []

  def after_ours(text, kind) do
    with {:ok, settings} <- decode(text), {:ok, hooks} <- hooks_of(settings, kind) do
      for event <- events(kind),
          flat = for(%{} = g <- List.wrap(hooks[event]), h <- List.wrap(g["hooks"]), do: h),
          i = Enum.find_index(flat, &fits?(event, &1, kind)),
          i != nil,
          n = flat |> Enum.drop(i + 1) |> Enum.count(&(not fits?(event, &1, kind))),
          n > 0,
          do: {event, n}
    else
      _ -> []
    end
  end

  @doc """
  `text` (nil: no file) with an entry for every event that has none:
  `{:ok, new_text, added_events}` or `{:error, why}`. For Claude Code `target` is the client's
  path (`entry_for/2`), for the others the command (`command/2`). `only`: these of the kind's
  events alone (nil: all of them).
  """
  def add(text, target, kind \\ :claude, only \\ nil) do
    wanted = only || events(kind)

    entry_of = fn event ->
      if kind == :claude, do: entry_for(event, target), else: entry(target, kind)
    end

    with {:ok, present} <- installed(text, kind) do
      missing = wanted -- present

      cond do
        missing == [] ->
          {:ok, text, []}

        blank?(text) ->
          hooks = Jason.OrderedObject.new(for e <- wanted, do: {e, [entry_of.(e)]})

          {:ok, Jason.encode!(%{"hooks" => hooks}, pretty: true) <> "\n", wanted}

        true ->
          new = Enum.reduce(missing, text, &insert_entry(&2, &1, entry_of.(&1)))
          {:ok, settings} = decode(text)

          expected =
            Enum.reduce(missing, settings, fn event, s ->
              hooks = Map.get(s, "hooks", %{})
              entry = Jason.decode!(Jason.encode!(entry_of.(event)))
              Map.put(s, "hooks", Map.update(hooks, event, [entry], &(&1 ++ [entry])))
            end)

          if decode(new) == {:ok, expected},
            do: {:ok, new, missing},
            else: {:error, "the edit did not come out as intended; nothing written"}
      end
    end
  end

  @doc """
  `text` without our entries: `{:ok, new_text, removed_events}` or `{:error, why}`. `only`:
  those on these events alone (nil: every event of the kind), such as the re-arm entries.
  """
  def remove(text, kind \\ :claude, only \\ nil)
  def remove(nil, _kind, _only), do: {:ok, nil, []}

  def remove(text, kind, only) do
    only = only || events(kind)

    with {:ok, present} <- installed(text, kind) do
      present = Enum.filter(present, &(&1 in only))

      if present == [] do
        {:ok, text, []}
      else
        new = strip(text, kind, only)
        {:ok, settings} = decode(text)

        if decode(new) == {:ok, without_ours(settings, kind, only)},
          do: {:ok, new, present},
          else: {:error, "the edit did not come out as intended; nothing written"}
      end
    end
  end

  # The settings a removal must leave: no hook of ours; a group, an event list or `hooks`
  # that only held ours goes with them; everything else exactly as it was.
  defp without_ours(settings, kind, only) do
    hooks = settings["hooks"]

    kept =
      Enum.reduce(only, hooks, fn event, hooks ->
        case hooks[event] do
          groups when is_list(groups) ->
            case Enum.flat_map(groups, &group_without_ours(&1, event, kind)) do
              [] when groups != [] -> Map.delete(hooks, event)
              left -> Map.put(hooks, event, left)
            end

          _ ->
            hooks
        end
      end)

    if kept == %{} and hooks != %{},
      do: Map.delete(settings, "hooks"),
      else: Map.put(settings, "hooks", kept)
  end

  defp group_without_ours(%{"hooks" => list} = group, event, kind) when is_list(list) do
    case Enum.reject(list, &fits?(event, &1, kind)) do
      ^list -> [group]
      [] -> []
      left -> [Map.put(group, "hooks", left)]
    end
  end

  defp group_without_ours(group, _event, _kind), do: [group]

  # -- permissions.allow (`hub.setup --allow-tools`, `Hub.Setup.Allow`) -------------------

  @doc """
  The permission lists of Claude Code settings `text` (nil: no file):
  `{:ok, %{"allow" => rules, "deny" => rules, "ask" => rules}}`, the strings of each list (a
  list that is not there is empty), or `{:error, why}` when `permissions` is not an object or
  `permissions.allow` not a list. A `deny` or `ask` of another kind counts as empty.
  """
  def permissions(text) do
    with {:ok, settings} <- decode(text),
         :ok <- single_permissions(text),
         {:ok, perms} <- permissions_of(settings) do
      {:ok,
       Map.new(~w(allow deny ask), fn key ->
         list = if is_list(perms[key]), do: perms[key], else: []
         {key, Enum.filter(list, &is_binary/1)}
       end)}
    end
  end

  # A key twice: Jason keeps the last, the text edit would find the first
  defp single_permissions(text) do
    if blank?(text) do
      :ok
    else
      root = parse!(text)

      perms =
        case member(root, "permissions") do
          {_, {:object, _, _, _} = perms} -> perms
          _ -> nil
        end

      cond do
        keys(root, "permissions") > 1 -> {:error, ~s(its "permissions" is there twice)}
        keys(perms, "allow") > 1 -> {:error, ~s(its "permissions.allow" is there twice)}
        true -> :ok
      end
    end
  end

  defp keys({:object, _, _, members}, key), do: Enum.count(members, &(elem(&1, 0) == key))
  defp keys(_, _key), do: 0

  @doc """
  Which container `add_allow/2` would make in `text` (nil: no file): "permissions" (none
  there), "allow" (`permissions` without `allow`) or nil (both there). Setup records it, and
  takes it out again only when it is left empty (`remove_allow/3`).
  """
  def missing_container(text) do
    case decode(text) do
      {:ok, %{"permissions" => %{} = perms}} ->
        if Map.has_key?(perms, "allow"), do: nil, else: "allow"

      {:ok, %{"permissions" => _}} ->
        nil

      _ ->
        "permissions"
    end
  end

  defp permissions_of(settings) do
    case Map.fetch(settings, "permissions") do
      :error ->
        {:ok, %{}}

      {:ok, %{} = perms} ->
        if Map.has_key?(perms, "allow") and not is_list(perms["allow"]),
          do: {:error, ~s(its "permissions.allow" is not a list)},
          else: {:ok, perms}

      {:ok, _} ->
        {:error, ~s(its "permissions" is not an object)}
    end
  end

  @doc """
  `text` (nil: no file) with each of `rules` that `permissions.allow` does not hold yet added at
  its end, in order (`permissions` and its `allow` made when missing):
  `{:ok, new_text, added}` or `{:error, why}`. Edited as text, as the hooks are, and checked
  by decoding the result: the old settings plus these rules.
  """
  def add_allow(text, rules) do
    with {:ok, %{"allow" => allow}} <- permissions(text) do
      missing = rules |> Enum.uniq() |> Enum.reject(&(&1 in allow))

      cond do
        missing == [] ->
          {:ok, text, []}

        blank?(text) ->
          perms = Jason.OrderedObject.new([{"allow", missing}])
          {:ok, Jason.encode!(%{"permissions" => perms}, pretty: true) <> "\n", missing}

        true ->
          new = insert_rules(text, missing)
          {:ok, settings} = decode(text)
          perms = Map.get(settings, "permissions", %{})
          perms = Map.put(perms, "allow", Map.get(perms, "allow", []) ++ missing)

          if decode(new) == {:ok, Map.put(settings, "permissions", perms)},
            do: {:ok, new, missing},
            else: {:error, "the edit did not come out as intended; nothing written"}
      end
    end
  end

  defp insert_rules(text, rules) do
    root = parse!(text)

    case member(root, "permissions") do
      nil ->
        perms = Jason.OrderedObject.new([{"allow", rules}])
        insert(text, root, member_text("permissions", perms))

      {_ks, {:object, _, _, _} = perms} ->
        case member(perms, "allow") do
          nil ->
            insert(text, perms, member_text("allow", rules))

          _ ->
            Enum.reduce(rules, text, fn rule, text ->
              {_, perms} = member(parse!(text), "permissions")
              {_, list} = member(perms, "allow")
              insert(text, list, value_text(rule))
            end)
        end
    end
  end

  @doc """
  `text` without one copy of each of `rules` in `permissions.allow` (the last one: setup adds
  at the end): `{:ok, new_text, removed}` or `{:error, why}`. Checked by decoding the result.
  An `allow` left empty goes only when `made` (what setup made, `missing_container/1`) is
  "allow" or "permissions", and then a `permissions` left empty only when it is
  "permissions": a person's own empty container stays.
  """
  def remove_allow(text, rules, made \\ nil)
  def remove_allow(nil, _rules, _made), do: {:ok, nil, []}

  def remove_allow(text, rules, made) do
    with {:ok, %{"allow" => allow}} <- permissions(text) do
      present = rules |> Enum.uniq() |> Enum.filter(&(&1 in allow))

      if present == [] do
        {:ok, text, []}
      else
        drop_allow? = made in ["allow", "permissions"]
        drop_perms? = made == "permissions"
        new = present |> Enum.reduce(text, &cut_rule(&2, &1)) |> drop_empty(made)
        {:ok, settings} = decode(text)
        list = Enum.reduce(present, settings["permissions"]["allow"], &delete_last(&2, &1))
        perms = settings["permissions"]

        perms =
          if list == [] and drop_allow?,
            do: Map.delete(perms, "allow"),
            else: Map.put(perms, "allow", list)

        expected =
          if perms == %{} and drop_perms?,
            do: Map.delete(settings, "permissions"),
            else: Map.put(settings, "permissions", perms)

        if decode(new) == {:ok, expected},
          do: {:ok, new, present},
          else: {:error, "the edit did not come out as intended; nothing written"}
      end
    end
  end

  defp delete_last(list, item) do
    case list |> Enum.with_index() |> Enum.filter(fn {x, _} -> x == item end) |> List.last() do
      {_, i} -> List.delete_at(list, i)
      nil -> list
    end
  end

  defp cut_rule(text, rule) do
    {_, perms} = member(parse!(text), "permissions")
    {_, {:array, _, _, items} = list} = member(perms, "allow")

    last =
      items
      |> Enum.with_index()
      |> Enum.filter(fn {node, _} -> Jason.decode!(slice(text, node)) == rule end)
      |> List.last()

    case last do
      {_, i} -> cut(text, list, i)
      nil -> text
    end
  end

  # an `allow` list left empty goes, and then a `permissions` left empty: only what setup made
  defp drop_empty(text, made) when made not in ["allow", "permissions"], do: text

  defp drop_empty(text, made) do
    root = parse!(text)
    {perms_index, {_, perms}} = member_at(root, "permissions")
    {allow_index, {_, {:array, _, _, items}}} = member_at(perms, "allow")

    if items == [] do
      text = cut(text, perms, allow_index)
      root = parse!(text)
      {_, {_, {:object, _, _, members}}} = member_at(root, "permissions")
      if members == [] and made == "permissions", do: cut(text, root, perms_index), else: text
    else
      text
    end
  end

  # -- reading ------------------------------------------------------------------------------

  defp blank?(nil), do: true
  defp blank?(text), do: String.trim(text) == ""

  defp decode(text) do
    if blank?(text) do
      {:ok, %{}}
    else
      case Jason.decode(text) do
        {:ok, %{} = settings} ->
          {:ok, settings}

        {:ok, _} ->
          {:error, "it is not a JSON object"}

        {:error, %Jason.DecodeError{position: position}} ->
          {:error, "it is not valid JSON (byte #{position})"}
      end
    end
  end

  defp hooks_of(settings, kind) do
    case Map.fetch(settings, "hooks") do
      :error ->
        {:ok, %{}}

      {:ok, %{} = hooks} ->
        bad = for e <- events(kind), Map.has_key?(hooks, e), not is_list(hooks[e]), do: e

        if bad == [],
          do: {:ok, hooks},
          else: {:error, "its hooks.#{hd(bad)} is not a list"}

      _ ->
        {:error, "its \"hooks\" is not an object"}
    end
  end

  # -- editing ------------------------------------------------------------------------------

  # after a value: a comment that ends its line, with the comma before it, if there is one
  @line_comment ~r{\A,?(?:[ \t]*(?://[^\r\n]*|(?>/\*[^\r\n]*?\*/)))+[ \t]*(?=\r?\n)}
  # after the last item: up to a comma, past whitespace and comments
  @end_comma ~r{\A(?:\s++|//[^\r\n]*+|/\*.*?\*/)*+,}s

  # OpenCode masks comments and trailing commas with spaces for this reader. The offsets
  # therefore apply to the original file too. Its caller has already validated the JSON.
  # `comments` lists the comments of a slice, in order: a removal keeps them.
  @doc false
  def edit_member(text, json, group, key, value, comments) do
    root = parse!(json)

    case member(root, group) do
      nil ->
        insert(text, root, member_text(group, %{key => value}))

      {_, object} when value != nil ->
        insert(text, object, member_text(key, value))

      {_, {:object, _, _, [_]}} ->
        {i, _} = member_at(root, group)
        cut_keeping(text, json, root, i, comments)

      {_, object} ->
        {i, _} = member_at(object, key)
        cut_keeping(text, json, object, i, comments)
    end
  end

  # The same reader and offsets: adds `key` at the end of the object at `path`, which is there.
  @doc false
  def add_member(text, json, path, key, value) do
    node =
      Enum.reduce(path, parse!(json), fn k, object ->
        {_, node} = member(object, k)
        node
      end)

    insert(text, node, member_text(key, value))
  end

  defp insert_entry(text, event, entry) do
    root = parse!(text)

    case member(root, "hooks") do
      nil ->
        hooks = Jason.OrderedObject.new([{event, [entry]}])
        insert(text, root, member_text("hooks", hooks))

      {_ks, hooks} ->
        case member(hooks, event) do
          nil -> insert(text, hooks, member_text(event, [entry]))
          {_ks, list} -> insert(text, list, value_text(entry))
        end
    end
  end

  # Takes out one hook of ours at a time, with the group, event and `hooks` it leaves empty,
  # until none is left. A hook of ours in a group with other hooks goes alone.
  defp strip(text, kind, only) do
    root = parse!(text)

    with {_, hooks} <- member(root, "hooks"),
         {event_index, list, group_index, group_hooks, hook_index} <-
           find_ours(text, hooks, kind, only) do
      {:array, _, _, groups} = list
      {:array, _, _, items} = group_hooks

      text =
        cond do
          length(items) > 1 -> cut(text, group_hooks, hook_index)
          length(groups) > 1 -> cut(text, list, group_index)
          true -> cut(text, hooks, event_index)
        end

      root = parse!(text)
      {hooks_index, {_, hooks}} = member_at(root, "hooks")
      {:object, _, _, members} = hooks
      text = if members == [], do: cut(text, root, hooks_index), else: text
      strip(text, kind, only)
    else
      _ -> text
    end
  end

  # {event index, its list, group index, the group's `hooks` array, hook index} of the first
  # hook of ours
  defp find_ours(text, {:object, _, _, members}, kind, only) do
    for {{event, _ks, {:array, _, _, groups} = list}, i} <- Enum.with_index(members),
        event in only,
        {group, g} <- Enum.with_index(groups),
        {_, group_hooks} <- [member(group, "hooks")],
        match?({:array, _, _, _}, group_hooks),
        {:array, _, _, items} = group_hooks,
        {hook, h} <- Enum.with_index(items),
        fits?(event, Jason.decode!(slice(text, hook)), kind) do
      {i, list, g, group_hooks, h}
    end
    |> List.first()
  end

  defp find_ours(_text, _, _kind, _only), do: nil

  # `"key": value` and a value, as functions of the indentation they start at (nil: compact).
  defp member_text(key, value) do
    fn
      nil -> Jason.encode!(key) <> ":" <> Jason.encode!(value)
      indent -> Jason.encode!(key) <> ": " <> pretty(value, indent)
    end
  end

  defp value_text(value) do
    fn
      nil -> Jason.encode!(value)
      indent -> pretty(value, indent)
    end
  end

  defp pretty(value, {at, unit, nl}) do
    value
    |> Jason.encode!(pretty: [indent: unit])
    |> String.replace("\n", nl <> at)
  end

  # Adds an item at the end of the object or array `node`.
  defp insert(text, {_kind, s, e, items}, render) do
    close = e - 1
    # one line stays one line; `{}` (or a file of several lines) gets the usual layout
    pretty? = String.contains?(String.trim(text), "\n") or String.trim(text) == "{}"
    base = line_indent(text, s)
    at = base <> indent_unit(text)
    nl = line_end(text)
    item = render.(if(pretty?, do: {at, indent_unit(text), nl}))

    case items do
      [] ->
        inner = if pretty?, do: nl <> at <> item <> nl <> base, else: item
        # An empty JSONC object may still contain a comment.
        start =
          if String.trim(binary_part(text, s + 1, close - s - 1)) == "", do: s + 1, else: close

        splice(text, start, close, inner)

      _ ->
        last_end = item_end(List.last(items))
        rest = binary_part(text, last_end, close - last_end)

        case Regex.run(@line_comment, rest) do
          # its comment stays with the item before it, and a comma at the end stays one
          ["," <> _ = tail] ->
            splice(text, last_end, last_end + byte_size(tail), tail <> nl <> at <> item <> ",")

          [tail] ->
            splice(text, last_end, last_end + byte_size(tail), "," <> tail <> nl <> at <> item)

          nil ->
            sep = if pretty?, do: "," <> nl <> at, else: ","
            splice(text, last_end, last_end, sep <> item)
        end
    end
  end

  # the file's own line ending
  defp line_end(text), do: if(String.contains?(text, "\r\n"), do: "\r\n", else: "\n")

  # Takes item `i` out of the object or array `node`, with its comma.
  defp cut(text, {_kind, s, e, items}, i) do
    item = Enum.at(items, i)

    {from, to} =
      cond do
        i > 0 -> {item_end(Enum.at(items, i - 1)), item_end(item)}
        length(items) > 1 -> {item_start(item), item_start(Enum.at(items, 1))}
        true -> {s + 1, e - 1}
      end

    splice(text, from, to, "")
  end

  # The same in a file with comments. Those before the item stay where they are; one inside it,
  # or between it and the next item, gets a line of its own.
  defp cut_keeping(text, json, {_kind, s, e, items}, i, comments) do
    item = Enum.at(items, i)
    next = Enum.at(items, i + 1)
    base = line_indent(text, s)
    line = line_end(text) <> base <> indent_unit(text)
    part = fn from, to -> binary_part(text, from, to - from) end

    cond do
      next ->
        {from, to} = {item_start(item), item_start(next)}
        sep = if String.contains?(part.(from, to), "\n"), do: line, else: " "
        splice(text, from, to, Enum.map_join(comments.(part.(from, to)), &(&1 <> sep)))

      i > 0 ->
        from = item_end(Enum.at(items, i - 1))
        gap = part.(from, item_start(item))
        rest = part.(item_end(item), e)

        # One comma goes: the one after the item, where the file ends its lists with one, else
        # the one before it.
        {gap, rest} =
          case Regex.run(@end_comma, rest) do
            [until] ->
              n = byte_size(until)
              {gap, binary_part(until, 0, n - 1) <> binary_part(rest, n, byte_size(rest) - n)}

            nil ->
              {at, 1} = :binary.match(binary_part(json, from, byte_size(gap)), ",")
              {splice(gap, at, at + 1, ""), rest}
          end

        inside = Enum.map_join(comments.(part.(item_start(item), item_end(item))), &(line <> &1))
        kept = String.trim_trailing(gap) <> inside

        # nothing may follow a `//` comment on its line
        rest =
          cond do
            comments.(kept) == [] or rest =~ ~r/\A[ \t]*\r?\n/ -> rest
            rest =~ ~r/\A\s*[}\]]/ -> line_end(text) <> base <> String.trim_leading(rest)
            true -> line <> String.trim_leading(rest)
          end

        splice(text, from, e, kept <> rest)

      true ->
        all = part.(s + 1, e - 1)

        inner =
          case comments.(all) do
            [] ->
              ""

            kept ->
              if String.contains?(all, "\n"),
                do: Enum.map_join(kept, &(line <> &1)) <> line_end(text) <> base,
                else: " " <> Enum.join(kept, " ") <> " "
          end

        splice(text, s + 1, e - 1, inner)
    end
  end

  # a scalar {:scalar, start, stop} has a member's shape {key, key start, node}: first
  defp item_start({:scalar, s, _e}), do: s
  defp item_start({key, ks, _node}) when is_binary(key), do: ks
  defp item_start(node), do: elem(node, 1)
  defp item_end({:scalar, _s, e}), do: e
  defp item_end({key, _ks, node}) when is_binary(key), do: elem(node, 2)
  defp item_end(node), do: elem(node, 2)

  defp member({:object, _, _, members}, key) do
    Enum.find_value(members, fn {k, ks, node} -> if k == key, do: {ks, node} end)
  end

  defp member(_, _), do: nil

  defp member_at({:object, _, _, members}, key) do
    Enum.find_value(Enum.with_index(members), fn {{k, ks, node}, i} ->
      if k == key, do: {i, {ks, node}}
    end)
  end

  defp splice(text, from, to, with),
    do: binary_part(text, 0, from) <> with <> binary_part(text, to, byte_size(text) - to)

  defp slice(text, node), do: binary_part(text, elem(node, 1), elem(node, 2) - elem(node, 1))

  # The leading whitespace of the line that holds byte `at`.
  defp line_indent(text, at) do
    start =
      case :binary.matches(binary_part(text, 0, at), "\n") do
        [] -> 0
        list -> elem(List.last(list), 0) + 1
      end

    [ws] = Regex.run(~r/\A[ \t]*/, binary_part(text, start, byte_size(text) - start))
    ws
  end

  # The file's indentation step: its first indented line's, else two spaces.
  defp indent_unit(text) do
    case Regex.run(~r/\n([ \t]+)\S/, text) do
      [_, unit] -> unit
      nil -> "  "
    end
  end

  # -- a JSON reader that keeps byte offsets ------------------------------------------------
  #
  # {:object, start, stop, [{key, key_start, node}]}, {:array, start, stop, [node]} or
  # {:scalar, start, stop}; stop is the offset after the value. Used only on text that
  # Jason has already decoded, so it does not re-check what JSON allows.

  defp parse!(text) do
    {node, _} = value(text, ws(text, 0))
    node
  end

  defp ws(t, i) when i < byte_size(t) and binary_part(t, i, 1) in [" ", "\t", "\n", "\r"],
    do: ws(t, i + 1)

  defp ws(_t, i), do: i

  defp value(t, i) do
    case binary_part(t, i, 1) do
      "{" -> container(t, i, :object, "}")
      "[" -> container(t, i, :array, "]")
      "\"" -> {{:scalar, i, string_end(t, i + 1)}, string_end(t, i + 1)}
      _ -> scalar(t, i, i)
    end
  end

  defp scalar(t, s, i) do
    if i < byte_size(t) and binary_part(t, i, 1) =~ ~r/[-+.0-9a-zA-Z]/,
      do: scalar(t, s, i + 1),
      else: {{:scalar, s, i}, i}
  end

  defp string_end(t, i) do
    case binary_part(t, i, 1) do
      "\\" -> string_end(t, i + 2)
      "\"" -> i + 1
      _ -> string_end(t, i + 1)
    end
  end

  defp container(t, s, kind, close) do
    j = ws(t, s + 1)

    if binary_part(t, j, 1) == close,
      do: {{kind, s, j + 1, []}, j + 1},
      else: items(t, s, kind, close, j, [])
  end

  defp items(t, s, kind, close, j, acc) do
    {item, j} =
      case kind do
        :object ->
          ke = string_end(t, j + 1)
          key = Jason.decode!(binary_part(t, j, ke - j))
          colon = ws(t, ke)
          {node, after_value} = value(t, ws(t, colon + 1))
          {{key, j, node}, after_value}

        :array ->
          value(t, j)
      end

    j = ws(t, j)

    case binary_part(t, j, 1) do
      "," -> items(t, s, kind, close, ws(t, j + 1), [item | acc])
      ^close -> {{kind, s, j + 1, Enum.reverse([item | acc])}, j + 1}
    end
  end

  # -- the file ----------------------------------------------------------------------------

  @doc "The settings file's text, nil when there is none: `{:ok, text | nil}` or `{:error, why}`."
  def read(path) do
    # the type first (through links): reading a pipe or a device can hang the command
    case File.stat(path) do
      {:ok, %File.Stat{type: type}} when type in [:other, :device] ->
        {:error, "it is a #{kind_name(type)}, not a file; not read"}

      _ ->
        case File.read(path) do
          {:ok, text} -> {:ok, text}
          {:error, :enoent} -> {:ok, nil}
          {:error, reason} -> {:error, "cannot read it (#{:file.format_error(reason)})"}
        end
    end
  end

  @doc """
  Write `text` over `path` in one rename, when the file still holds `old` (nil: no file).
  Through a link the target is written; the old file's mode is kept, a new file is 0600.
  """
  def write(path, old, text) do
    with nil <- unwritable(path), do: write_file(path, old, text)
  end

  @doc """
  Why the file at `path` (through a link, its target) must not be changed by this writer, which
  writes a new file and renames it over the old one:

  - another user owns it: the rename would put a copy of this user's in its place;
  - its owner cannot write it (made read-only on purpose, so that tools leave it alone);
  - this user cannot write its folder (or, when that is not there yet, the nearest folder above
    that is), so the rename or the new folder would fail halfway.

  Nil when it may be written. Checked when the change is planned, so that a dry run says the
  same, and again before the write.
  """
  def unwritable(path) do
    target = resolve(path, 0)

    case File.stat(target) do
      {:ok, %File.Stat{type: :regular} = stat} ->
        owner_problem(stat, target) || mode_problem(stat) || folder_problem(target)

      _ ->
        folder_problem(target)
    end
  end

  defp owner_problem(%File.Stat{uid: uid}, target) do
    case my_uid() do
      ^uid ->
        nil

      nil ->
        {:error, "cannot tell which user this runs as (`id -u` did not answer); nothing written"}

      _me ->
        {:error,
         "it belongs to another user (uid #{uid}); nothing written: rewriting it would leave " <>
           "a copy of your own in its place. " <> fix_hint(target)}
    end
  end

  defp mode_problem(%File.Stat{mode: mode}) when Bitwise.band(mode, 0o200) == 0 do
    {:error,
     "it is read-only (mode #{mode |> Bitwise.band(0o7777) |> Integer.to_string(8) |> String.pad_leading(4, "0")}); " <>
       "nothing written. Make it writable (chmod u+w) to let this change it, or add the hooks by hand"}
  end

  defp mode_problem(_stat), do: nil

  # `access` is the kernel's own check (ACLs too). A folder without x is refused before this:
  # reading the file through it fails.
  defp folder_problem(target) do
    dir = existing(Path.dirname(target))

    case File.stat(dir) do
      {:ok, %File.Stat{type: :directory, access: access}} when access in [:write, :read_write] ->
        nil

      {:ok, %File.Stat{type: :directory, uid: uid, mode: mode}} ->
        hint =
          if Bitwise.band(mode, 0o200) == 0 and my_uid() == uid,
            do: "If this folder should be writable, run chmod u+w #{sh_quote(dir)}",
            else: "Check the folder's permissions or choose a writable folder"

        {:error, "you cannot write its folder #{Hub.CLI.home(dir)}; nothing written. " <> hint}

      _ ->
        {:error, "#{Hub.CLI.home(dir)} is not a folder it can write into; nothing written"}
    end
  end

  # `sudo chown` only for a path in the home: one outside it (/opt, /usr) is not this user's to
  # take, and a line an agent may run must not say so
  defp fix_hint(path) do
    home = System.user_home()

    if is_binary(home) and String.starts_with?(path, home <> "/"),
      do: "Give it back to yourself (sudo chown \"$USER\" #{sh_quote(path)}), or edit it by hand",
      else: "Edit it by hand, or point this at a file of your own"
  end

  # the folder itself, or the nearest one above it that is there (a link counts, also one
  # that leads nowhere: then that is the answer, not a folder above it)
  defp existing(dir) do
    parent = Path.dirname(dir)
    if match?({:ok, _}, File.lstat(dir)) or parent == dir, do: dir, else: existing(parent)
  end

  # `id -u` (Erlang has no getuid), remembered once it worked; nil when it does not, also when
  # there is no `id` to run
  defp my_uid do
    with nil <- :persistent_term.get({__MODULE__, :uid}, nil),
         {out, 0} <- id_u(),
         {uid, ""} <- Integer.parse(String.trim(out)) do
      :persistent_term.put({__MODULE__, :uid}, uid)
      uid
    else
      uid when is_integer(uid) -> uid
      _ -> nil
    end
  end

  defp id_u do
    System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true)
  rescue
    _ in ErlangError -> :error
  end

  @doc """
  Why the file at `path` must not be written through, for Codex's files: a link that points
  nowhere (the write would make a file wherever it points), at something that is not a file,
  or at a file another user owns. Nil when it may be written: no file, a file, or a link to a
  file of the link's own owner (a dotfiles link).
  """
  def link_problem(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink, uid: uid}} ->
        target = resolve(path, 0)

        case File.lstat(target) do
          {:ok, %File.Stat{type: :regular, uid: ^uid}} ->
            nil

          {:ok, %File.Stat{type: :regular}} ->
            {:error, "it is a link to #{target}, a file another user owns; nothing written"}

          {:ok, %File.Stat{type: type}} ->
            {:error,
             "it is a link to #{target}, which is a #{kind_name(type)}, not a file; nothing written"}

          {:error, _} ->
            {:error, "it is a link to #{target}, which is not there; nothing written"}
        end

      {:ok, %File.Stat{type: :regular}} ->
        nil

      {:ok, %File.Stat{type: type}} ->
        {:error, "it is a #{kind_name(type)}, not a file; nothing written"}

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        {:error, "cannot read it (#{:file.format_error(reason)})"}
    end
  end

  @doc "Whether `path` is a link: a removal empties what it points at and keeps it (`delete/3`)."
  def link?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  @doc """
  Delete the file at `path` when it still holds `old`: for a file a removal leaves empty, and
  that a setup may have made. A link is not deleted: `empty` is written through it instead.
  """
  def delete(path, old, empty) do
    with nil <- unwritable(path) do
      case File.lstat(path) do
        {:ok, %File.Stat{type: :regular}} ->
          case read(path) do
            {:ok, ^old} ->
              case File.rm(path) do
                :ok -> :ok
                {:error, reason} -> {:error, "cannot remove it (#{:file.format_error(reason)})"}
              end

            {:ok, _} ->
              {:error, "it changed while this ran and was left alone; run the command again"}

            error ->
              error
          end

        _ ->
          write_file(path, old, empty)
      end
    end
  end

  defp write_file(path, old, text) do
    target = resolve(path, 0)
    dir = Path.dirname(target)
    # the temp file sits in a private folder of its own: nobody else can open it before its
    # mode is set (settings can hold secrets), and a name left by a killed run cannot clash
    priv = Path.join(dir, ".hub-" <> Base.url_encode64(:crypto.strong_rand_bytes(9)))
    tmp = Path.join(priv, Path.basename(target))

    mode =
      case File.stat(target) do
        {:ok, %File.Stat{mode: mode}} -> Bitwise.band(mode, 0o7777)
        _ -> 0o600
      end

    result =
      with :ok <- make_dir(dir),
           :ok <- File.mkdir(priv),
           :ok <- File.chmod(priv, 0o700),
           :ok <- File.write(tmp, text, [:exclusive]),
           :ok <- File.chmod(tmp, mode),
           {:ok, ^old} <- read(target),
           :ok <- File.rename(tmp, target) do
        :ok
      else
        {:ok, _other} ->
          {:error, "it changed while this ran and was left alone; run the command again"}

        {:error, reason} when is_binary(reason) ->
          {:error, reason}

        {:error, reason} ->
          {:error, "cannot write it (#{:file.format_error(reason)})"}
      end

    File.rm_rf(priv)
    result
  end

  # A missing settings folder is made private, as Claude Code makes it.
  defp make_dir(dir) do
    if File.dir?(dir) do
      :ok
    else
      with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
    end
  end

  defp kind_name(:other), do: "special file (a pipe or a socket)"
  defp kind_name(:device), do: "device"
  defp kind_name(type), do: to_string(type)

  # Where a link (or a chain of them) ends; the path itself when it is no link.
  defp resolve(path, hops) when hops < 40 do
    case File.read_link(path) do
      {:ok, to} -> resolve(Path.expand(to, Path.dirname(path)), hops + 1)
      {:error, _} -> path
    end
  end

  defp resolve(path, _), do: path

  defp sh_quote(s) do
    if s =~ ~r{\A[A-Za-z0-9_./@%+:=-]+\z},
      do: s,
      else: "'" <> String.replace(s, "'", ~S('\'')) <> "'"
  end
end
