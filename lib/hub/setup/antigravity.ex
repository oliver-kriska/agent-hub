defmodule Hub.Setup.Antigravity do
  @moduledoc """
  The Antigravity part of `hub.setup` (`--antigravity`, `--remove-antigravity`), in
  Antigravity's personal customization folder `~/.gemini/config/`, which its documentation
  says applies to every project on the machine:

  - `mcp_config.json`: the hub's MCP server, `mcpServers.hub`, running
    `<client> mcp --harness antigravity`, with no `env` and a limit of 630 s for one tool call
    (`timeoutSeconds`). An entry of an earlier setup, without the limit, is still ours: a plain
    run says so, `--antigravity` adds the limit alone, `--remove-antigravity` takes it out;
  - `hooks.json`: the named hook `hub`, `<client> antigravity-hook` on PreInvocation and Stop,
    timeout 5 s: it tells the conversation when it has hub mail (`AntigravityHook` in the
    client). Nothing on SessionStart, and nothing on a tool event: it approves nothing.

  The hub skill's link, `~/.gemini/config/skills/hub`, is one of `Hub.Setup.items/1`.

  With `--allow-tools` (opt-in, with `--antigravity` only), also the CLI's own settings
  `~/.gemini/antigravity-cli/settings.json`: one rule `mcp(hub/TOOL)` in `permissions.allow`
  for each hub tool not allowed there yet, the rule `agy` adds itself when a person answers
  "always allow" (it documents no rule for all tools of one server). An `agy` session may then
  use every hub tool without asking, `ask`, `answer` and `post` included; the hub's MCP server
  runs outside Antigravity's sandbox, and what other agents send through the hub reaches the
  session unreviewed. Without `~/.gemini/antigravity-cli` no permission is written then: the
  hub adds the rules at its first start after `agy` makes that folder. A missing
  `settings.json` there is made (0600). `--remove-antigravity` takes the `mcp(hub/TOOL)` rules
  of the hub's tools out again, whoever added them. In contrast `--no-listen` takes out
  only a `listen` rule recorded as added by setup in this file.
  The choice is recorded with the tools its rules were written for, and the refresh at hub
  start adds the rule of a tool not in that list, one a later release brings
  (`refresh_allow/2`); a rule the person took out by hand stays out until they run
  `--allow-tools` again. `--remove-antigravity` drops the choice before it takes the rules
  out. A `settings.json` that cannot be read as rules does
  not stop a removal: it is left alone, and said so.

  Antigravity is found when `~/.gemini/config` is a folder: Antigravity makes it at install
  (with an empty `mcp_config.json`), and these files go there. Without it nothing is written,
  and no folder is made. A file that is empty or only whitespace, as Antigravity makes
  `mcp_config.json`, holds no entries.

  Both files are read as JSON with their keys in order and, when they change, written again
  from that: every other entry and key stays, in its place, but the layout is Jason's (two
  spaces, one key per line, a newline at the end), and a string escape or a number may be
  written another way that means the same. A removal that leaves `mcp_config.json` with no
  servers and nothing else makes it empty again (no bytes), as Antigravity made it; a
  `hooks.json` left `{}` is deleted (a link is kept, `{}` written through it).

  Every change is planned before anything is written, and a refusal (a `hub` entry that is not
  this one, a file that is not a JSON object, a link that leads nowhere or to another user's
  file, a file another user owns, a read-only file, a folder this user cannot write) writes
  nothing, with or without `--dry-run`, as for Codex (`Hub.Setup.Codex`).
  """

  alias Jason.OrderedObject

  @args ["mcp", "--harness", "antigravity"]
  # the hub's MCP tools, as the client lists them (`HubMcp.tools/0` in priv/hub/client/mcp.exs; a
  # test fails when the two differ)
  @tools ~w(agents ask tell inbox answer cancel note progress hold status whoami post channel)
  # Antigravity's limit for one tool call of this server, in seconds: its default cuts a call at
  # 180 s, and a hub wait lasts up to 600 s. The same number is its limit for connecting (300 s
  # by default), which a hub that is down does not use up: the server answers `initialize` and
  # `tools/list` by itself
  @timeout_seconds 630
  # `--listen`: the MCP server lists `listen`, and the hook adds its line when a conversation's
  # turn ended (the client reads the flag from its own arguments)
  @listen "--listen"
  @listen_rule "mcp(hub/listen)"
  # Antigravity's limit for one tool call of this server: off. Its default cuts a call at 180 s,
  # and a background call it cuts comes back as an error that starts a model step at once; -1
  # takes the limit off (tried: a call held 240 s and was answered)
  @listen_timeout_seconds -1
  @events ["PreInvocation", "Stop"]
  @timeout 5
  @pad "antigravity: "

  @doc "Antigravity's personal customization folder under `home`."
  def config_dir(home), do: Path.join(home, ".gemini/config")

  @doc "The Antigravity CLI's own folder under `home`, which holds its `settings.json`."
  def cli_dir(home), do: Path.join(home, ".gemini/antigravity-cli")

  @doc "The hub's MCP tools, by name; with `listen` when `--listen` was chosen."
  def tools(listen \\ false), do: if(listen, do: @tools ++ ["listen"], else: @tools)

  @doc "The `permissions.allow` rules `--allow-tools` adds: `mcp(hub/TOOL)` for each tool."
  def rules(listen \\ false), do: for(t <- tools(listen), do: "mcp(hub/#{t})")

  @doc """
  The `mcpServers.hub` entry, keys in the order written: the limit for a tool call is 630 s, so a
  wait of up to 600 s ends by itself. With `listen` (`--listen`): the
  argument `--listen`, Antigravity's limit for a tool call (`timeoutSeconds`) off (-1), and
  `listen` run in the background (`tools.listen.background`), so a held call does not keep the
  turn open. The limit is per server entry: off for every hub tool call of that `agy` and for
  connecting, so each call ends when the hub ends it (a waiting `inbox` after its own
  `wait_seconds`, at most 600).
  """
  def server(client, listen \\ false)

  def server(client, false) do
    OrderedObject.new([
      {"command", client},
      {"args", @args},
      {"timeoutSeconds", @timeout_seconds}
    ])
  end

  def server(client, true) do
    OrderedObject.new([
      {"command", client},
      {"args", @args ++ [@listen]},
      {"timeoutSeconds", @listen_timeout_seconds},
      {"tools", OrderedObject.new([{"listen", OrderedObject.new([{"background", "always"}])}])}
    ])
  end

  @doc """
  The `hooks.json` entry under the hook name `hub`: one handler on each event; with `listen`
  its command ends in `--listen`.
  """
  def hook(client, listen \\ false) do
    command = Hub.Setup.Hooks.command(client, :antigravity)

    handler =
      OrderedObject.new([
        {"type", "command"},
        {"command", if(listen, do: command <> " " <> @listen, else: command)},
        {"timeout", @timeout}
      ])

    OrderedObject.new(for e <- @events, do: {e, [handler]})
  end

  @doc """
  The plan for `opts.antigravity` (nil: a plain run, `:add`, `:remove`):

  - `:none`: a plain run and no `~/.gemini/config`, so nothing to say;
  - `:absent`: an add or a removal and no `~/.gemini/config`: nothing is written;
  - `{:status, mcp, hook}`: a plain run; each `{:ok, :absent | :same | {:other, entry}}`, for
    the server also `{:ok, :no_timeout}` (an earlier setup's, or 0),
    `{:ok, {:bad_timeout, entry}}` (ours but for that value) and
    `{:ok, {:listen_timeout, entry}}` (the `--listen` entry with a limit that is not -1), or
    `{:error, why}`;
  - `{:change, [change]}`: an add or a removal; a change is
    `%{path, old, new, action: :write | :delete | :none, shown, notes}`, only for files
    that change or have something to say;
  - `{:refused, reasons, previews}`: every refusal, each naming its file, and a short preview
    of each file that did not refuse.
  """
  def plan(opts) do
    cond do
      not File.dir?(opts.antigravity_config) -> if opts.antigravity, do: :absent, else: :none
      opts.antigravity == nil -> status(opts)
      true -> plan_files(opts)
    end
  end

  defp status(opts) do
    {:status, state(mcp_path(opts), &server_state(&1, opts.client, listen?(opts))),
     state(hooks_path(opts), &hook_state(&1, opts.client, listen?(opts)))}
  end

  @doc "Whether --remove-antigravity recognises a server or hook in a plain run's plan."
  def installed?(:none), do: false

  def installed?({:status, mcp, hook}) do
    # An older --remove could clear the listening choice but leave both --listen entries.
    owned = fn
      {:ok, state}, _ when state in [:same, :no_timeout] -> true
      {:ok, {limit, _}}, _ when limit in [:bad_timeout, :listen_timeout] -> true
      {:ok, {:other, entry}}, ours? -> ours?.(entry)
      _, _ -> false
    end

    owned.(mcp, &ours_server?/1) or owned.(hook, &ours_hook?/1)
  end

  defp state(path, fun) do
    with nil <- Hub.Setup.Hooks.link_problem(path),
         {:ok, text} <- Hub.Setup.Hooks.read(path),
         {:ok, doc} <- decode(text),
         do: fun.(doc)
  end

  defp server_state(doc, client, listen) do
    with {:ok, servers} <- servers(doc),
         do: {:ok, compare_server(fetch(servers, "hub"), client, listen)}
  end

  # Without `--listen` a limit of the user's own is theirs to set (a whole number above 0, or -1:
  # none): the entry is the same. `:no_timeout` is the entry an earlier setup wrote, or one with
  # 0, which is Antigravity's default as well.
  defp compare_server({:ok, %OrderedObject{} = entry}, client, false) do
    ours? = same?(delete(entry, "timeoutSeconds"), delete(server(client), "timeoutSeconds"))

    case fetch(entry, "timeoutSeconds") do
      _ when not ours? -> {:other, entry}
      :error -> :no_timeout
      {:ok, 0} -> :no_timeout
      {:ok, seconds} when is_integer(seconds) and (seconds > 0 or seconds == -1) -> :same
      {:ok, _} -> {:bad_timeout, entry}
    end
  end

  defp compare_server(found, client, false), do: compare(found, server(client))

  # With `--listen` only -1 works: a limit cuts the held call.
  defp compare_server(found, client, true) do
    case compare(found, server(client, true)) do
      {:other, entry} ->
        if listening?(entry, client), do: {:listen_timeout, entry}, else: {:other, entry}

      state ->
        state
    end
  end

  @doc """
  Whether this install's own entry in mcp_config.json listens, whatever its timeoutSeconds. No
  file, or an empty one, does not, and nothing is decoded then: every setup and doctor asks.
  """
  def listens?(opts) do
    path = mcp_path(opts)

    with nil <- Hub.Setup.Hooks.link_problem(path),
         {:ok, text} <- Hub.Setup.Hooks.read(path),
         false <- blank?(text),
         {:ok, doc} <- decode(text),
         {:ok, servers} <- servers(doc),
         {:ok, entry} <- fetch(servers, "hub") do
      listening?(entry, opts.client)
    else
      _ -> false
    end
  end

  # the `--listen` entry of this client, whatever its timeoutSeconds
  defp listening?(%OrderedObject{} = entry, client),
    do: same?(delete(entry, "timeoutSeconds"), delete(server(client, true), "timeoutSeconds"))

  defp listening?(_entry, _client), do: false

  @doc "An entry's `timeoutSeconds` in words, for a report: a number, else no value of it."
  def limit_text(entry) do
    case fetch(entry, "timeoutSeconds") do
      :error -> "missing"
      {:ok, seconds} when is_number(seconds) -> "#{seconds}"
      {:ok, _} -> "no whole number"
    end
  end

  defp hook_state(doc, client, listen),
    do: {:ok, compare(fetch(doc, "hub"), hook(client, listen))}

  defp compare(:error, _ours), do: :absent
  defp compare({:ok, entry}, ours), do: if(same?(entry, ours), do: :same, else: {:other, entry})

  defp plan_files(opts) do
    {mcp, hooks} =
      case opts.antigravity do
        :add ->
          {&add_server(&1, opts.client, listen?(opts)), &add_hook(&1, opts.client, listen?(opts))}

        :remove ->
          {&remove_server/1, &remove_hook/1}
      end

    # The order of the writes: a failure between them leaves the harmless half. Turning
    # listening on, the hook comes last (a server that lists `listen` that nothing tells to
    # call); turning it off or removing, first (no hook that tells a conversation to call a
    # `listen` the server no longer lists).
    order =
      if opts.antigravity == :remove or listen_off?(opts),
        do: [{hooks_path(opts), hooks}, {mcp_path(opts), mcp}],
        else: [{mcp_path(opts), mcp}, {hooks_path(opts), hooks}]

    files = for {path, edit} <- order, do: {path, file(path, edit)}

    files = files ++ allow_file(opts)
    reasons = for {_, {:error, why}} <- files, do: why

    if reasons == [] do
      {:change, for({_, {:ok, step}} <- files, step != nil, do: step)}
    else
      {:refused, reasons, for({path, {:ok, step}} <- files, do: preview_file(path, step, opts))}
    end
  end

  # A plain add can report a personal rule but never requires a readable settings file.
  defp allow_file(opts) do
    path = allow_path(opts)

    cond do
      not File.dir?(opts.antigravity_cli) and opts.antigravity == :add and allow?(opts) ->
        [
          {path,
           {:ok,
            %{
              path: path,
              old: nil,
              new: nil,
              action: :none,
              shown: nil,
              notes: [
                "not found (no #{Hub.CLI.home(opts.antigravity_cli)}, the folder agy makes): " <>
                  "no permission written now; the hub adds the rules at its first start after " <>
                  "agy makes that folder"
              ]
            }}}
        ]

      not File.dir?(opts.antigravity_cli) ->
        []

      true ->
        owned = opts[:antigravity_listen_rule] == path
        drop = listen_off?(opts) and owned
        wanted = if allow?(opts), do: rules(listen?(opts)), else: []

        edit =
          cond do
            opts.antigravity == :remove -> &disallow_tools/1
            drop -> &allow_tools(&1, wanted, :drop)
            owned -> &allow_tools(&1, wanted)
            true -> &allow_tools(&1, wanted, :personal)
          end

        required = opts.antigravity == :add and (allow?(opts) or drop)

        case file(path, edit) do
          {:error, why} when not required ->
            note = String.replace_prefix(why, Hub.CLI.home(path) <> ": ", "")

            [
              {path,
               {:ok,
                %{
                  path: path,
                  old: nil,
                  new: nil,
                  action: :none,
                  shown: nil,
                  notes: ["#{note}: left alone, no hub tool rule removed"]
                }}}
            ]

          result ->
            [{path, result}]
        end
    end
  end

  defp allow?(opts), do: Map.get(opts, :antigravity_allow) == true

  @doc "Whether `--listen` holds for this run: chosen now, or recorded by an earlier one."
  def listen?(opts), do: Map.get(opts, :antigravity_listen) == true

  # `--no-listen` this run
  defp listen_off?(opts), do: Map.get(opts, :antigravity_listen) == false

  # allow_tools records tools seen, including ones already allowed by hand. Only an
  # actual addition by setup or its opt-in refresh establishes ownership of this rule.
  @doc false
  def record_listen_rule(record, opts, {:change, changes}) do
    path = allow_path(opts)
    change = Enum.find(changes, &(&1.path == path))

    # Once a run sees the rule gone, a later identical rule may be the user's.
    present = fn doc ->
      with {:ok, _, rules} <- allow_list(doc), do: @listen_rule in rules
    end

    record =
      if not listen_off?(opts) and record["antigravity_listen_rule"] == path and
           state(path, present) == true,
         do: record,
         else: Map.delete(record, "antigravity_listen_rule")

    record_listen_rule(record, opts, (change && change.shown) || [])
  end

  def record_listen_rule(record, opts, added) when is_list(added) do
    if @listen_rule in added,
      do: Map.put(record, "antigravity_listen_rule", allow_path(opts)),
      else: record
  end

  def record_listen_rule(record, _opts, _plan), do: record

  @doc """
  At hub start, when `--allow-tools` was chosen (`Hub.Setup.refresh/2`): add the rule of
  each hub tool not in `recorded` (the tools the rules were written for), a tool a release
  brought, so it asks nobody again. A rule of a recorded tool is not put back: one taken out
  by hand stays out. `{:ok, tools, added}`: the tools to record now and the rules added (a
  tool whose rule could not be written, with no CLI folder, is not recorded); `{:error, why}`,
  nothing written.
  """
  def refresh_allow(opts, recorded) do
    path = allow_path(opts)

    case tools(listen?(opts)) -- recorded do
      [] ->
        {:ok, recorded, []}

      new ->
        rules = for t <- new, do: "mcp(hub/#{t})"

        with true <- File.dir?(opts.antigravity_cli),
             {:ok, %{} = change} <- file(path, &allow_tools(&1, rules)),
             :ok <- write_one(change) do
          {:ok, recorded ++ new, change.shown || []}
        else
          {:ok, nil} -> {:ok, recorded ++ new, []}
          false -> {:ok, recorded, []}
          {:error, why} -> {:error, why}
        end
    end
  end

  # -- the edits: the decoded document in, `{:ok, new_doc | :same, shown, notes}` out --------

  # this install's entry with or without `--listen`: the other form is replaced by the one
  # chosen (turning listening on or off; off, a limit of the user's own stays), an earlier
  # setup's gets the limit it lacks (`:limit` in the notes), the `--listen` form its -1 back
  # (`{:listen_limit, was}`) or, with `--no-listen`, the plain form (`:listen_off`);
  # anything else that differs is refused; so is `--listen` over a number of the user's own in
  # the plain form, which it would have to turn off (their -1 is what it writes itself)
  defp add_server(doc, client, listen) do
    want = server(client, listen)

    with {:ok, servers} <- servers(doc) do
      write = &put(doc, "mcpServers", put(servers, "hub", &1))
      found = fetch(servers, "hub")

      case {compare_server(found, client, listen), found} do
        {:absent, _} ->
          {:ok, write.(want), want, []}

        {:same, _} ->
          {:ok, :same, nil, []}

        {:no_timeout, {:ok, entry}} ->
          entry = put(entry, "timeoutSeconds", @timeout_seconds)
          {:ok, write.(entry), entry, [:limit]}

        {{:bad_timeout, _}, _} ->
          {:error, bad_timeout()}

        {{:listen_timeout, entry}, _} ->
          mended = put(entry, "timeoutSeconds", @listen_timeout_seconds)
          {:ok, write.(mended), mended, [{:listen_limit, limit_text(entry)}]}

        {{:other, entry}, _} ->
          # with --listen, what the entry is without it
          plain = if listen, do: compare_server(found, client, false)
          seconds = if plain == :same, do: entry["timeoutSeconds"]

          cond do
            not listen and listening?(entry, client) ->
              own = entry["timeoutSeconds"]
              own? = is_integer(own) and own > 0
              want = if own?, do: put(want, "timeoutSeconds", own), else: want
              {:ok, write.(want), want, [:listen_off]}

            same?(entry, server(client, not listen)) or plain == :no_timeout or seconds == -1 ->
              {:ok, write.(want), want, []}

            seconds ->
              {:error,
               "mcpServers.hub has a timeoutSeconds of your own (#{seconds}), and --listen has to " <>
                 "turn that limit off; take the timeoutSeconds line out and run this again"}

            match?({:bad_timeout, _}, plain) ->
              {:error, bad_timeout()}

            true ->
              {:error, differs("mcpServers.hub", entry, want, ours_server?(entry))}
          end
      end
    end
  end

  # ours but for a limit Antigravity's documentation does not know: named, not "different"
  defp bad_timeout,
    do:
      "the timeoutSeconds of mcpServers.hub is not a whole number above 0 (or -1, no limit); " <>
        "write it as \"timeoutSeconds\": #{@timeout_seconds}, or take that line out"

  defp add_hook(doc, client, listen) do
    want = hook(client, listen)

    case fetch(doc, "hub") do
      :error ->
        {:ok, put(doc, "hub", want), want, []}

      {:ok, entry} ->
        cond do
          same?(entry, want) -> {:ok, :same, nil, []}
          same?(entry, hook(client, not listen)) -> {:ok, put(doc, "hub", want), want, []}
          true -> {:error, differs("the hook \"hub\"", entry, want, ours_hook?(entry))}
        end
    end
  end

  defp remove_server(doc) do
    with {:ok, servers} <- servers(doc) do
      case fetch(servers, "hub") do
        :error ->
          {:ok, :same, nil, []}

        {:ok, entry} ->
          if ours_server?(entry),
            do: {:ok, put(doc, "mcpServers", delete(servers, "hub")), entry, []},
            else:
              {:ok, :same, nil,
               [
                 "mcpServers.hub does not run a client named hub with " <>
                   "#{Enum.join(@args, " ")}: not the hub's, left alone"
               ]}
      end
    end
  end

  defp remove_hook(doc) do
    case fetch(doc, "hub") do
      :error ->
        {:ok, :same, nil, []}

      {:ok, entry} ->
        if ours_hook?(entry),
          do: {:ok, delete(doc, "hub"), entry, []},
          else:
            {:ok, :same, nil,
             ["the hook \"hub\" runs something other than `hub antigravity-hook`: left alone"]}
    end
  end

  # Setup adds at most one copy. Leave any additional copy to the person who added it.
  defp allow_tools(doc, rules, listen \\ nil) do
    with {:ok, perms, allow} <- allow_list(doc) do
      kept = if listen == :drop, do: List.delete(allow, @listen_rule), else: allow
      missing = Enum.reject(rules, &(&1 in kept))
      notes = if kept == allow, do: [], else: [{:dropped, [@listen_rule]}]

      notes =
        if listen in [:personal, :drop] and @listen_rule in kept do
          notes ++
            [
              "#{@listen_rule} left alone: to remove it, delete that entry from " <>
                "permissions.allow in ~/.gemini/antigravity-cli/settings.json"
            ]
        else
          notes
        end

      if missing == [] and kept == allow do
        {:ok, :same, nil, notes}
      else
        {:ok, put(doc, "permissions", put(perms, "allow", kept ++ missing)), missing, notes}
      end
    end
  end

  # the hub tools' rules out of `permissions.allow` (a rule there twice goes twice); the list
  # and `permissions` stay, empty or not
  defp disallow_tools(doc) do
    with {:ok, perms, allow} <- allow_list(doc) do
      case Enum.filter(allow, &(&1 in rules(true))) do
        [] ->
          {:ok, :same, nil, []}

        ours ->
          kept = Enum.reject(allow, &(&1 in rules(true)))
          shown = Enum.filter(rules(true), &(&1 in ours))
          {:ok, put(doc, "permissions", put(perms, "allow", kept)), shown, []}
      end
    end
  end

  defp allow_list(doc) do
    with {:ok, perms} <- object_at(doc, "permissions", "its \"permissions\" is not an object") do
      case fetch(perms, "allow") do
        :error -> {:ok, perms, []}
        {:ok, list} when is_list(list) -> {:ok, perms, list}
        {:ok, _} -> {:error, "its \"permissions.allow\" is not a list"}
      end
    end
  end

  defp object_at(doc, key, why) do
    case fetch(doc, key) do
      :error -> {:ok, OrderedObject.new([])}
      {:ok, %OrderedObject{} = obj} -> {:ok, obj}
      {:ok, _} -> {:error, why}
    end
  end

  defp differs(what, entry, ours, ours?) do
    "#{what} is there and is not what --antigravity writes; nothing changed. It is:\n" <>
      indent(Jason.encode!(masked(entry, ours), pretty: true)) <>
      "\n  --antigravity would write:\n" <>
      indent(Jason.encode!(ours, pretty: true)) <>
      if(ours?,
        do: "\n  It runs a client named hub: --remove-antigravity takes it out.",
        else: "\n  Edit it or take it out by hand."
      )
  end

  # An entry as shown in a refusal: a server's `command` (which program, the clue to another
  # install's client), a `timeoutSeconds` that is a number, any other value only where it is the
  # one --antigravity writes there, `…` otherwise, since it can hold a secret (a token in
  # `args`, a `url`, a hook's command); the names under `env` and `headers` with `(hidden)`.
  # The file is named above it.
  defp masked(entry, ours) do
    ours = plain(ours)

    case plain(entry) do
      %{} = map ->
        Map.new(map, fn
          {k, %{} = v} when k in ["env", "headers"] ->
            {k, Map.new(v, fn {n, _} -> {n, "(hidden)"} end)}

          {"command", v} when is_binary(v) ->
            {"command", v}

          {"timeoutSeconds", v} when is_number(v) ->
            {"timeoutSeconds", v}

          {k, v} ->
            if is_map(ours) and Map.get(ours, k) == v, do: {k, v}, else: {k, "…"}
        end)

      _other ->
        "…"
    end
  end

  # An older client's or another install's entry is ours too: a client named `hub`, with these
  # arguments.
  defp ours_server?(entry) do
    case plain(entry) do
      %{"command" => command, "args" => args} when is_binary(command) ->
        args in [@args, @args ++ [@listen]] and Path.basename(command) == "hub"

      _ ->
        false
    end
  end

  # Ours when every handler under it runs `hub antigravity-hook`.
  defp ours_hook?(entry) do
    case plain(entry) do
      %{} = hook ->
        lists = for {k, v} <- hook, k != "enabled", do: v

        lists != [] and
          Enum.all?(lists, fn list ->
            is_list(list) and list != [] and
              Enum.all?(list, &Hub.Setup.Hooks.ours?(&1, :antigravity))
          end)

      _ ->
        false
    end
  end

  # -- JSON with its keys in order ----------------------------------------------------------

  defp blank?(text), do: text == nil or String.trim(text) == ""

  defp decode(text) do
    if blank?(text) do
      {:ok, OrderedObject.new([])}
    else
      case Jason.decode(text, objects: :ordered_objects) do
        {:ok, %OrderedObject{} = doc} ->
          {:ok, doc}

        {:ok, _} ->
          {:error, "it is not a JSON object"}

        {:error, %Jason.DecodeError{position: at}} ->
          {:error, "it is not valid JSON (byte #{at})"}
      end
    end
  end

  defp servers(doc) do
    case fetch(doc, "mcpServers") do
      :error -> {:ok, OrderedObject.new([])}
      {:ok, %OrderedObject{} = servers} -> {:ok, servers}
      {:ok, _} -> {:error, "its \"mcpServers\" is not an object"}
    end
  end

  defp fetch(%OrderedObject{values: values}, key) do
    case List.keyfind(values, key, 0) do
      {_, value} -> {:ok, value}
      nil -> :error
    end
  end

  # in its place when it is there, else at the end
  defp put(%OrderedObject{values: values} = obj, key, value) do
    values =
      if List.keymember?(values, key, 0),
        do: List.keyreplace(values, key, 0, {key, value}),
        else: values ++ [{key, value}]

    %{obj | values: values}
  end

  defp delete(%OrderedObject{values: values} = obj, key),
    do: %{obj | values: List.keydelete(values, key, 0)}

  defp plain(value), do: value |> Jason.encode!() |> Jason.decode!()
  defp same?(a, b), do: plain(a) == plain(b)

  # mcp_config.json with no servers and nothing else: empty, as Antigravity makes it
  defp render(path, %OrderedObject{values: values} = doc) do
    if Path.basename(path) == "mcp_config.json" and
         values in [[], [{"mcpServers", OrderedObject.new([])}]],
       do: "",
       else: Jason.encode!(doc, pretty: true) <> "\n"
  end

  # -- one file -----------------------------------------------------------------------------

  # nil when nothing changes and there is nothing to say
  defp file(path, edit) do
    with nil <- Hub.Setup.Hooks.link_problem(path),
         {:ok, text} <- Hub.Setup.Hooks.read(path),
         {:ok, doc} <- decode(text),
         {:ok, new_doc, shown, notes} <- edit.(doc),
         new = if(new_doc == :same, do: text, else: render(path, new_doc)),
         nil <- if(new != text, do: Hub.Setup.Hooks.unwritable(path)) do
      cond do
        new != text ->
          # a link is kept: `{}` is written through it
          action =
            if Path.basename(path) == "hooks.json" and new_doc.values == [] and
                 not Hub.Setup.Hooks.link?(path),
               do: :delete

          {:ok,
           %{
             path: path,
             old: text,
             new: new,
             action: action || :write,
             shown: shown,
             notes: notes
           }}

        notes != [] ->
          {:ok, %{path: path, old: text, new: text, action: :none, shown: nil, notes: notes}}

        true ->
          {:ok, nil}
      end
    else
      {:error, why} -> {:error, "#{Hub.CLI.home(path)}: #{why}"}
    end
  end

  @doc """
  Write a planned change (not on a dry run): `:ok` or `{:error, why}` naming the file and every
  earlier write, those passed in `written` too. Each link is checked again right before its write.
  """
  def write(opts, plan, written \\ [])
  def write(%{dry_run: true}, _plan, _written), do: :ok

  def write(_opts, {:change, changes}, written) do
    Enum.reduce_while(changes, written, fn change, done ->
      case write_one(change) do
        :ok ->
          {:cont, if(change.action == :none, do: done, else: done ++ [change.path])}

        {:error, why} ->
          {:halt, {:error, "#{Hub.CLI.home(change.path)}: #{why}" <> written(done)}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      _done -> :ok
    end
  end

  def write(_opts, _plan, _written), do: :ok

  defp write_one(%{action: :none}), do: :ok

  defp write_one(change) do
    with nil <- Hub.Setup.Hooks.link_problem(change.path) do
      case change.action do
        :write -> Hub.Setup.Hooks.write(change.path, change.old, change.new)
        :delete -> Hub.Setup.Hooks.delete(change.path, change.old, "{}\n")
      end
    end
  end

  defp written([]), do: ""

  defp written(paths),
    do: " (already changed: #{Enum.map_join(paths, " and ", &Hub.CLI.home/1)})"

  # -- text ---------------------------------------------------------------------------------

  @doc "Antigravity's part of a refused setup: one line per file, without next steps."
  def preview(_opts, {:refused, _, lines}), do: lines
  def preview(_opts, :none), do: []
  def preview(opts, :absent), do: [not_found(opts, "nothing planned")]

  def preview(opts, {:blocked, _}),
    do:
      for(
        path <- [mcp_path(opts), hooks_path(opts)],
        do: @pad <> "#{Hub.CLI.home(path)}: not planned without a version-free client"
      )

  def preview(opts, {:status, mcp, hook}), do: [@pad <> status_line(opts, mcp, hook)]

  def preview(opts, {:change, changes}) do
    allow =
      if Enum.any?(changes, &(&1.path == allow_path(opts))), do: [allow_path(opts)], else: []

    for path <- [mcp_path(opts), hooks_path(opts)] ++ allow,
        do: preview_file(path, Enum.find(changes, &(&1.path == path)), opts)
  end

  defp preview_file(path, change, opts) do
    what =
      case {opts.antigravity, change} do
        {:add, nil} ->
          "already configured"

        {:remove, nil} ->
          "nothing to remove"

        {_, %{action: :none, notes: notes}} ->
          Enum.join(notes, "; ")

        {:add, %{notes: [limit]}} when limit == :limit or elem(limit, 0) == :listen_limit ->
          "would set timeoutSeconds of #{entry_name(path)}"

        {:add, _} ->
          "would add #{entry_name(path)}"

        {:remove, _} ->
          "would remove #{entry_name(path)}"
      end

    @pad <> "#{Hub.CLI.home(path)}: #{what}"
  end

  defp entry_name(path) do
    case Path.basename(path) do
      "hooks.json" -> "the hook \"hub\""
      "settings.json" -> "the hub tools' rules in permissions.allow"
      _ -> "mcpServers.hub"
    end
  end

  # What --allow-tools lets an agy session do, said when its rules are added (plain words: the
  # person decides on them)
  @allow_text [
    "with these rules an agy session uses every hub tool without asking, ask, answer and " <>
      "post included. The hub's MCP server runs outside Antigravity's sandbox, and what " <>
      "other agents send through the hub reaches the session unreviewed.",
    "whether a running agy reads the changed settings without a restart is not known: " <>
      "restart open agy sessions to be sure. A tool a later release brings is allowed at " <>
      "the hub's next start; a rule you take out by hand stays out until you run this again."
  ]

  defp allow_lines(opts, changes, would) do
    path = allow_path(opts)
    where = Hub.CLI.home(path)

    case {allow?(opts), Enum.find(changes, &(&1.path == path))} do
      {false, nil} ->
        []

      {true, nil} ->
        ["#{@pad}#{where}: every hub tool is allowed there already"]

      {_, %{action: :none, notes: notes}} ->
        [@pad <> Enum.join(notes, "; ")]

      {_, change} ->
        dropped =
          for {:dropped, rules} <- change.notes,
              do:
                "#{@pad}#{where}: #{would.("took", "would take")} #{Enum.join(rules, ", ")} " <>
                  "out of permissions.allow: listening is off"

        added =
          if change.shown == [],
            do: [],
            else: [
              "#{@pad}#{where}: #{would.("added", "would add")} #{length(change.shown)} rules " <>
                "to permissions.allow: #{Enum.join(change.shown, ", ")}"
              | Enum.map(@allow_text, &(@pad <> &1))
            ]

        added ++ dropped ++ for(note when is_binary(note) <- change.notes, do: @pad <> note)
    end
  end

  @doc "The lines that say what was (or would be) done, or what is there."
  def report(opts, plan) do
    would = fn done, would -> if opts.dry_run, do: would, else: done end
    mcp = Hub.CLI.home(mcp_path(opts))
    hooks = Hub.CLI.home(hooks_path(opts))

    case {opts.antigravity, plan} do
      {nil, :none} ->
        []

      {nil, {:status, mcp_state, hook_state}} ->
        [
          @pad <> status_line(opts, mcp_state, hook_state),
          @pad <> hint(opts, mcp_state, hook_state)
        ]

      {:add, :absent} ->
        [not_found(opts, "nothing written for it")]

      {:remove, :absent} ->
        [not_found(opts, "nothing to remove"), done(opts)]

      {:add, {:change, changes}} ->
        mcp_line =
          case Enum.find(changes, &(&1.path == mcp_path(opts))) do
            nil ->
              "#{@pad}#{mcp}: the hub's MCP server is there already"

            %{notes: [:limit]} ->
              "#{@pad}#{mcp}: #{would.("set", "would set")} the tool timeout of mcpServers.hub " <>
                "(it was missing, as an earlier setup left it, or 0), so a wait up to 600 s is " <>
                "not cut at Antigravity's default 180 s: \"timeoutSeconds\": #{@timeout_seconds}"

            %{notes: [{:listen_limit, was}]} ->
              "#{@pad}#{mcp}: #{would.("set", "would set")} timeoutSeconds of mcpServers.hub " <>
                "back to #{@listen_timeout_seconds} (it was #{was}): with --listen that limit has " <>
                "to be off, or Antigravity cuts the call that waits"

            %{notes: [:listen_off]} = change ->
              "#{@pad}#{mcp}: #{would.("set", "would set")} mcpServers.hub without --listen: " <>
                "listening is off (`#{opts.command} --antigravity --listen` turns it on again):\n" <>
                indent(Jason.encode!(change.shown, pretty: true))

            change ->
              "#{@pad}#{mcp}: #{would.("added", "would add")} mcpServers.hub:\n" <>
                indent(Jason.encode!(change.shown, pretty: true))
          end

        hook_line =
          case Enum.find(changes, &(&1.path == hooks_path(opts))) do
            nil ->
              "#{@pad}#{hooks}: the hub hook is there already"

            change ->
              "#{@pad}#{hooks}: #{would.("added", "would add")} the hook \"hub\":\n" <>
                indent(Jason.encode!(change.shown, pretty: true))
          end

        allow = allow_lines(opts, changes, would)

        restart =
          if Enum.any?(changes, &(&1.path in [mcp_path(opts), hooks_path(opts)])) and
               not opts.dry_run,
             do: [
               @pad <>
                 "an agy that was running when this was tried started the hub's MCP server " <>
                 "by itself; whether a running one takes up the hook and the skill is not " <>
                 "known, so restart open agy sessions to be sure. The entries name " <>
                 "#{opts.client}, so they keep working after an upgrade; when a later release " <>
                 "writes something new there, `hub doctor` says so and this command adds it."
             ],
             else: []

        listen =
          if listen?(opts),
            do: [
              @pad <>
                "listen: an agy conversation whose turn ended waits on the hub (the tool " <>
                "`listen`) and goes on when another name sends it something. Each return is one " <>
                "model step of your quota, at most as often as the wake cap allows. " <>
                "Antigravity's 3-minute limit per tool call (timeoutSeconds -1) is off for every " <>
                "hub tool call of agy and for connecting: each call ends when the hub ends it. " <>
                "`--no-listen` turns it off."
            ],
            else: []

        [mcp_line, hook_line] ++ restart ++ listen ++ allow

      {:remove, {:change, changes}} ->
        allow_at = allow_path(opts)
        allow = if File.dir?(opts.antigravity_cli), do: [allow_at], else: []

        lines =
          for path <- [mcp_path(opts), hooks_path(opts)] ++ allow do
            where = Hub.CLI.home(path)

            case Enum.find(changes, &(&1.path == path)) do
              nil ->
                what =
                  cond do
                    path == mcp_path(opts) -> "MCP server"
                    path == hooks_path(opts) -> "hook"
                    true -> "tool rules"
                  end

                "#{@pad}#{where}: no hub #{what} there"

              %{shown: [_ | _] = shown} = change when path == allow_at ->
                "#{@pad}#{where}: #{would.("removed", "would remove")} " <>
                  "#{length(shown)} rules from permissions.allow: #{Enum.join(shown, ", ")}" <>
                  removal_end(change, would)

              %{action: :none, notes: notes} ->
                "#{@pad}#{where}: " <> Enum.join(notes, "; ")

              change ->
                "#{@pad}#{where}: #{would.("removed", "would remove")} #{entry_name(path)}" <>
                  removal_end(change, would)
            end
          end

        lines ++ [done(opts)]
    end
  end

  defp removal_end(%{action: :delete}, would),
    do: would.(" (it is empty now: deleted)", " (it would be empty: would delete it)")

  defp removal_end(%{action: :write, new: "{}\n"}, would),
    do: would.(" (it is empty now: a link, so kept)", " (it would be empty: a link, so kept)")

  defp removal_end(%{new: ""}, would),
    do: would.(" (it is empty again, as Antigravity made it)", " (it would be empty again)")

  defp removal_end(_change, _would), do: ""

  defp not_found(opts, rest) do
    @pad <>
      "not found (no #{Hub.CLI.home(opts.antigravity_config)}, the folder Antigravity makes " <>
      "at install): #{rest}"
  end

  defp done(opts), do: if(opts.dry_run, do: "dry run: nothing changed", else: "done")

  defp status_line(opts, mcp_state, hook_state) do
    mcp = Hub.CLI.home(mcp_path(opts))

    m =
      case mcp_state do
        {:ok, :absent} ->
          "#{mcp}: no hub MCP server"

        {:ok, :same} ->
          "#{mcp}: the hub MCP server is there"

        {:ok, :no_timeout} ->
          "#{mcp}: the hub MCP server of an earlier setup, without timeoutSeconds or with 0"

        {:ok, {:bad_timeout, _}} ->
          "#{mcp}: the hub MCP server is there, with a wrong timeoutSeconds"

        {:ok, {:listen_timeout, _}} ->
          "#{mcp}: the hub MCP server is there with --listen, but its timeoutSeconds is not " <>
            "#{@listen_timeout_seconds}"

        {:ok, {:other, _}} ->
          "#{mcp}: an mcpServers.hub that is not what --antigravity writes"

        {:error, why} ->
          "#{mcp}: cannot tell (#{why})"
      end

    h =
      case {hook_state, mcp_state} do
        # set up before the hook existed: the next --antigravity adds it
        {{:ok, :absent}, {:ok, mcp}}
        when mcp in [:same, :no_timeout] or elem(mcp, 0) == :listen_timeout ->
          "no hub hook (#{opts.command} --antigravity adds it)"

        {{:ok, :absent}, _} ->
          nil

        {{:ok, :same}, _} ->
          "the hub hook is there"

        {{:ok, {:other, _}}, _} ->
          "a hook \"hub\" that is not what --antigravity writes"

        {{:error, why}, _} ->
          "cannot tell (#{why})"
      end

    m <> if(h, do: "; #{Hub.CLI.home(hooks_path(opts))}: #{h}.", else: ".")
  end

  # what --antigravity would do, from both files' states
  defp hint(opts, mcp_state, hook_state) do
    refusals =
      for {state, file, other} <- [
            {mcp_state, "mcp_config.json", "mcpServers.hub is there and different"},
            {hook_state, "hooks.json", "the hook \"hub\" is there and different"}
          ],
          why = refusal(state, file, other),
          do: why

    # the hub's own entry of the other form is changed, not refused: --antigravity itself says
    switch? =
      refusals != [] and
        not match?({:refused, _, _}, plan_files(Map.put(opts, :antigravity, :add)))

    cond do
      switch? and listen?(opts) ->
        "#{opts.command} --antigravity turns listening on again, as an earlier setup chose it. " <>
          "Removal flag: --remove-antigravity."

      switch? ->
        "#{opts.command} --antigravity turns listening off, as no setup recorded it here; with " <>
          "--listen it stays on. Removal flag: --remove-antigravity."

      refusals != [] ->
        "#{opts.command} --antigravity would refuse: #{Enum.join(refusals, "; ")}. " <>
          "Removal flag: --remove-antigravity."

      mcp_state == {:ok, :same} ->
        "#{opts.command} --remove-antigravity takes the hub's part out."

      mcp_state == {:ok, :no_timeout} ->
        "#{opts.command} --antigravity sets the tool timeout, so a wait up to 600 s is not cut " <>
          "at Antigravity's default 180 s. Removal flag: --remove-antigravity."

      match?({:ok, {:listen_timeout, _}}, mcp_state) ->
        "#{opts.command} --antigravity sets it back, so that Antigravity does not cut the call " <>
          "that waits. Removal flag: --remove-antigravity."

      true ->
        "#{opts.command} --antigravity adds the hub's MCP server to mcp_config.json and its " <>
          "mail hook to hooks.json, and links the hub skill into " <>
          "#{Hub.CLI.home(Path.join(opts.antigravity_config, "skills"))}."
    end
  end

  defp refusal({:ok, {:other, _}}, _file, other), do: other
  defp refusal({:ok, {:bad_timeout, _}}, _file, _other), do: bad_timeout()
  defp refusal({:error, _}, file, _other), do: "#{file} cannot be read as it is"
  defp refusal(_state, _file, _other), do: nil

  @doc "Antigravity's `mcp_config.json` in `opts.antigravity_config`."
  def mcp_path(opts), do: Path.join(opts.antigravity_config, "mcp_config.json")
  defp allow_path(opts), do: Path.join(opts.antigravity_cli, "settings.json")
  @doc "Antigravity's `hooks.json` in `opts.antigravity_config`."
  def hooks_path(opts), do: Path.join(opts.antigravity_config, "hooks.json")

  defp indent(text),
    do:
      text |> String.trim_trailing() |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1))
end
