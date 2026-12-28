defmodule Hub.Setup.Codex do
  @moduledoc """
  The Codex part of `hub.setup` (`--codex`, `--remove-codex`), in Codex's home
  (`$CODEX_HOME`, else `~/.codex`):

  - `config.toml`: the hub's MCP server, `[mcp_servers.hub]` (`Hub.Setup.CodexConfig`);
  - `hooks.json`: `<client> codex-hook` on SessionStart and UserPromptSubmit
    (`Hub.Setup.Hooks`, kind `:codex`), which records each session's thread so that a
    request, an answer or a call not picked up starts a turn in it.

  Both name the client by the same version-free path the Claude Code hooks use, so an upgrade
  needs no step. Codex runs a hook only once someone has trusted it in its `/hooks` view, and
  it keys that trust by where the hook is in `hooks.json` and a hash of its definition (the
  command text, not the file it runs), so the review is once, and an upgrade behind the same
  path keeps it. This module never trusts anything: it says how.

  The trust records Codex writes into `config.toml` (`[hooks.state…]`) are Codex's, and
  `--remove-codex` leaves them. A file that a removal leaves empty (`{}`, or nothing at all)
  is deleted: a setup in a fresh Codex home made it.

  Every change is planned before anything is written, and a refusal (a table that is not
  ours, a file that cannot be read, a dangling link, a file another user owns, a read-only
  file, a folder this user cannot write) writes nothing, with or without `--dry-run`.
  """

  @doc "Codex's home: `$CODEX_HOME` when set, else `~/.codex`."
  def home(home, env \\ System.get_env("CODEX_HOME")),
    do: if(env in [nil, ""], do: Path.join(home, ".codex"), else: Path.expand(env))

  @doc """
  The plan for `opts.codex` (nil: a plain run, `:add`, `:remove`) in `opts.codex_home`:

  - `:none`: a plain run and no Codex home, so nothing to say;
  - `{:status, config, hooks}`: a plain run; `config` is `CodexConfig.status/3`'s result
    (`{:older, what}` included),
    with `{:same, n}` for `:same` (n: the tool approvals Codex holds for the server). `hooks`
    is `{:ok, events}`, `{:problem, events, {severity, found, fix}}` for a stale hook client,
    or `{:error, why}`;
  - `{:change, [change]}`: an add or a removal; a change is
    `%{path, old, new, action: :write | :delete | :none, shown, notes}`, only for files that
    change or have `notes` (lines to print without writing when the action is `:none`);
  - `{:refused, reasons, previews}`: all refusals, each naming its file, and a short
    preview for each file that did not refuse. There is no writable plan in this case.
  """
  def plan(%{codex: nil} = opts) do
    if File.dir?(opts.codex_home) do
      # `read` refuses a pipe or a device, which would hang the whole command
      config =
        with {:ok, text} <- Hub.Setup.Hooks.read(config_path(opts)),
             {:ok, :same} <- Hub.Setup.CodexConfig.status(text, opts.client, earlier(opts)),
             do: {:ok, {:same, Hub.Setup.CodexConfig.approvals(text)}}

      hooks =
        with {:ok, text} <- Hub.Setup.Hooks.read(hooks_path(opts)),
             {:ok, events} <- Hub.Setup.Hooks.installed(text, :codex) do
          case hook_problem(opts, text) do
            nil -> {:ok, events}
            problem -> {:problem, events, problem}
          end
        end

      {:status, config, hooks}
    else
      :none
    end
  end

  def plan(%{codex: :add} = opts) do
    command = Hub.Setup.Hooks.command(opts.client, :codex)

    config = fn text ->
      with {:ok, new, added} <- Hub.Setup.CodexConfig.add(text, opts.client, earlier(opts)),
           do: {:ok, new, shown(added, opts.client)}
    end

    hooks = fn text ->
      with {:ok, new, added} <- Hub.Setup.Hooks.add(text, command, :codex) do
        notes =
          case hook_problem(opts, new) do
            nil -> []
            {_status, found, fix} -> [found, fix]
          end

        {:ok, new, added, notes}
      end
    end

    plan_files(opts, config, hooks)
  end

  def plan(%{codex: :remove} = opts), do: plan_files(opts, &remove_config/1, &remove_hooks/1)

  defp plan_files(opts, config, hooks) do
    files =
      for {path, edit} <- [{config_path(opts), config}, {hooks_path(opts), hooks}],
          do: {path, file(path, edit)}

    reasons = for {_, {:error, why}} <- files, do: why

    if reasons == [] do
      {:change, for({_, {:ok, step}} <- files, step != nil, do: step)}
    else
      {:refused, reasons, for({path, {:ok, step}} <- files, do: preview_file(path, step, opts))}
    end
  end

  # earlier builds' tables (`Hub.Setup.CodexConfig.earlier/0`; a test gives its own)
  defp earlier(opts), do: Map.get(opts, :codex_earlier) || Hub.Setup.CodexConfig.earlier()

  defp shown(true, client), do: Hub.Setup.CodexConfig.table(client)
  defp shown(:timeout, _client), do: {:timeout, Hub.Setup.CodexConfig.timeout_line()}
  defp shown({:updated, what}, _client), do: {:updated, what}
  defp shown(false, _client), do: nil

  defp remove_config(text) do
    case Hub.Setup.CodexConfig.remove(text) do
      {:left, why} -> {:ok, text, nil, [why]}
      {:ok, new, removed} -> {:ok, new, removed, approvals_note(text, removed)}
      other -> other
    end
  end

  defp approvals_note(_text, nil), do: []

  defp approvals_note(text, _removed) do
    case Hub.Setup.CodexConfig.approvals(text) do
      0 ->
        []

      n ->
        [
          if(n == 1,
            do: "the tool approval Codex holds for it is",
            else: "the #{n} tool approvals Codex holds for it are"
          ) <> " part of it: after a new --codex, Codex asks about the hub's tools again"
        ]
    end
  end

  defp remove_hooks(text) do
    with {:ok, new, removed} <- Hub.Setup.Hooks.remove(text, :codex) do
      moved =
        for {event, n} <- Hub.Setup.Hooks.after_ours(text, :codex) do
          "#{n} other #{if n == 1, do: "hook", else: "hooks"} on #{event} came after the hub's: " <>
            "Codex keys trust by place in the file, so it will ask you to review " <>
            if(n == 1, do: "it", else: "them") <> " again"
        end

      {:ok, new, removed, moved}
    end
  end

  # One file's change: nil when nothing changes. `fun` gets the text (nil: no file) and gives
  # `{:ok, new, shown}` or `{:ok, new, shown, notes}`; `shown` is what is added or removed (a
  # table's text, a list of events), nil or [] for no change.
  defp file(path, fun) do
    with nil <- Hub.Setup.Hooks.link_problem(path),
         {:ok, text} <- Hub.Setup.Hooks.read(path),
         {:ok, new, shown, notes} <- normalize(fun.(text)),
         nil <- if(new != text, do: Hub.Setup.Hooks.unwritable(path)) do
      cond do
        new != text ->
          {:ok,
           %{
             path: path,
             old: text,
             new: new,
             # a link is kept: what it points at is emptied instead
             action:
               if(empty?(path, new) and not Hub.Setup.Hooks.link?(path),
                 do: :delete,
                 else: :write
               ),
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

  defp normalize({:ok, new, shown}), do: {:ok, new, shown, []}
  defp normalize(other), do: other

  defp empty?(path, new) do
    case Path.basename(path) do
      "hooks.json" -> String.trim(new) == "{}"
      _ -> new == ""
    end
  end

  @doc """
  Write a planned change (not on a dry run): `:ok` or `{:error, why}` naming the file and all
  earlier writes, including any passed in `written`. Recheck each link right before its write.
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
        :delete -> Hub.Setup.Hooks.delete(change.path, change.old, empty_text(change.path))
      end
    end
  end

  defp written([]), do: ""

  defp written(paths),
    do: " (already changed: #{Enum.map_join(paths, " and ", &Hub.CLI.home/1)})"

  defp empty_text(path), do: if(Path.basename(path) == "hooks.json", do: "{}\n", else: "")

  @doc "Codex's part of a refused setup: one line per independent result, without patches or next steps."
  def preview(_opts, {:refused, _, lines}), do: lines
  def preview(_opts, :none), do: []

  def preview(opts, {:blocked, _}) do
    for path <- [config_path(opts), hooks_path(opts)],
        do: "codex:  #{Hub.CLI.home(path)}: not planned without a version-free client"
  end

  def preview(opts, {:status, config, hooks}) do
    [
      "codex:  " <>
        status_line(
          Hub.CLI.home(config_path(opts)),
          config,
          Hub.CLI.home(hooks_path(opts)),
          hooks,
          opts
        )
    ]
  end

  def preview(opts, {:change, changes}) do
    for path <- [config_path(opts), hooks_path(opts)],
        do: preview_file(path, Enum.find(changes, &(&1.path == path)), opts)
  end

  defp preview_file(path, change, opts) do
    action = if opts.codex == :add, do: "would add", else: "would remove"

    what =
      case change do
        nil ->
          if opts.codex == :add, do: "already configured", else: "nothing to remove"

        %{action: :none, notes: notes} ->
          Enum.join(notes, "; ")

        %{shown: {:timeout, _}} ->
          "would add the tool timeout to [mcp_servers.hub]"

        %{shown: {:updated, what}} ->
          "would update an older [mcp_servers.hub] of the hub's (#{what})"

        %{shown: events} when is_list(events) ->
          "#{action} #{Enum.join(events, ", ")}"

        _ ->
          "#{action} [mcp_servers.hub]"
      end

    "codex:  #{Hub.CLI.home(path)}: #{what}"
  end

  @doc "The lines that say what was (or would be) done, or what is there."
  def report(opts, plan) do
    pad = String.pad_trailing("codex:", 8)
    would = fn done, would -> if opts.dry_run, do: would, else: done end
    config = Hub.CLI.home(config_path(opts))
    hooks = Hub.CLI.home(hooks_path(opts))

    case {opts.codex, plan} do
      {nil, :none} ->
        []

      {nil, {:status, config_status, hooks_status}} ->
        [
          pad <> status_line(config, config_status, hooks, hooks_status, opts),
          pad <> codex_hint(config_status, hooks_status, opts)
        ]

      {:add, {:change, changes}} ->
        lines =
          for change <- changes, change.action != :none do
            where = Hub.CLI.home(change.path)

            if Path.basename(change.path) == "hooks.json" do
              entry = Hub.Setup.Hooks.entry(Hub.Setup.Hooks.command(opts.client, :codex), :codex)

              "#{pad}#{where}: #{would.("added", "would add")} to #{Enum.join(change.shown, ", ")}:\n" <>
                indent(Jason.encode!(entry, pretty: true))
            else
              case change.shown do
                {:updated, what} ->
                  "#{pad}#{where}: #{would.("updated", "would update")} [mcp_servers.hub], a " <>
                    "table an older build of the hub wrote, to this build's: #{what}; Codex's " <>
                    "tool approvals for it stay"

                {:timeout, line} ->
                  "#{pad}#{where}: #{would.("added", "would add")} to [mcp_servers.hub] (from " <>
                    "an earlier setup) the tool timeout, so a wait up to 600 s is not cut at " <>
                    "Codex's default (300 s, less before 0.141):\n" <> indent(line)

                table ->
                  "#{pad}#{where}: #{would.("appended", "would append")}:\n" <> indent(table)
              end
            end
          end

        untouched =
          for {path, where} <- [{config_path(opts), config}, {hooks_path(opts), hooks}],
              not Enum.any?(changes, &(&1.path == path)),
              do: "#{pad}#{where}: the hub's part is there already"

        notes = for change <- changes, note <- change.notes, do: pad <> note

        lines ++
          untouched ++
          notes ++
          [
            pad <>
              "the hooks do nothing until you trust them, once: in Codex, /hooks, then t on the " <>
              "two hub hooks (or \"Trust all and continue\" when Codex asks at start; it does " <>
              "not ask when it still holds your trust for hooks at the same place in " <>
              "hooks.json from an earlier setup). This " <>
              "command does not do that, and cannot. Restart Codex to pick up the MCP server; " <>
              "an upgrade behind an unchanged client path keeps the hook definition and trust. " <>
              "Existing hook commands are left unchanged by --codex.",
            pad <>
              "a plain `codex` runs its thread in Codex's shared background server: it is on " <>
              "the hub under the thread's folder name, without push. `codex --no-daemon` gives " <>
              "it a name of its own (its folder name, or HUB_NAME) and, once the hooks are " <>
              "trusted, push; `hub listen off FOLDER` turns push off there."
          ]

      {:remove, {:change, []}} ->
        [
          "#{pad}#{config}: no hub MCP server there",
          "#{pad}#{hooks}: no hub hooks there",
          done(opts)
        ]

      {:remove, {:change, changes}} ->
        lines =
          for change <- changes do
            where = Hub.CLI.home(change.path)

            gone =
              cond do
                change.action == :delete ->
                  would.(" (it is empty now: deleted)", " (it would be empty: would delete it)")

                empty?(change.path, change.new) ->
                  would.(
                    " (it is empty now: a link, so kept)",
                    " (it would be empty: a link, so kept)"
                  )

                true ->
                  ""
              end

            cond do
              change.action == :none ->
                nil

              Path.basename(change.path) == "hooks.json" ->
                "#{pad}#{where}: #{would.("removed", "would remove")} the hub hook from " <>
                  Enum.join(change.shown, ", ") <> gone

              true ->
                "#{pad}#{where}: #{would.("removed", "would remove")}" <>
                  gone <>
                  ":\n" <> indent(change.shown)
            end
          end

        notes =
          for change <- changes,
              note <- change.notes,
              do: "#{pad}#{Hub.CLI.home(change.path)}: #{note}"

        Enum.reject(lines, &is_nil/1) ++
          notes ++
          [
            "#{pad}Codex's own records of your trust in these hooks stay in #{config}; they " <>
              "are Codex's, and match nothing once the hooks are gone.",
            done(opts)
          ]
    end
  end

  defp done(opts), do: if(opts.dry_run, do: "dry run: nothing changed", else: "done")

  # Work only from the validated snapshot being planned, never another read during reporting.
  defp hook_problem(opts, text) do
    fix =
      "edit #{hooks_path(opts)} to run #{Hub.Setup.Hooks.command(opts.client, :codex)}; " <>
        "restart Codex, then review the changed hooks in /hooks. " <>
        "Setup does not rewrite existing hook commands or grant trust"

    case Hub.Setup.Hooks.client_path_problem(text, opts.client, :codex) do
      {:missing, event, path} ->
        {:fail,
         "#{hooks_path(opts)}: #{event} runs #{path}, which is not there: " <>
           "the hook cannot record its session for push", fix}

      {:other, event, path} ->
        {:warn, "#{hooks_path(opts)}: #{event} runs #{path}, another install's client", fix}

      nil ->
        nil
    end
  end

  defp status_line(config, config_status, hooks, hooks_status, _opts) do
    c =
      case config_status do
        {:ok, :absent} ->
          "#{config}: no hub MCP server"

        {:ok, {:same, 0}} ->
          "#{config}: the hub MCP server is there"

        {:ok, {:same, 1}} ->
          "#{config}: the hub MCP server is there (Codex holds 1 tool approval for it)"

        {:ok, {:same, n}} ->
          "#{config}: the hub MCP server is there (Codex holds #{n} tool approvals for it)"

        {:ok, :no_timeout} ->
          "#{config}: the hub MCP server is there without its tool timeout (Codex cuts a " <>
            "wait at 300 s, before 0.141 sooner)"

        {:ok, {:older, what}} ->
          "#{config}: an older table of the hub's MCP server (#{what})"

        {:ok, {:other, _}} ->
          "#{config}: an mcp_servers.hub that is not what --codex writes"

        {:error, why} ->
          "#{config}: cannot tell (#{why})"
      end

    h =
      case hooks_status do
        {:ok, []} -> "#{hooks}: no hub hooks"
        {:ok, events} -> "#{hooks}: the hub hooks are there (#{Enum.join(events, ", ")})"
        {:problem, _events, {_status, found, _fix}} -> found
        {:error, why} -> "#{hooks}: cannot tell (#{why})"
      end

    c <> "; " <> h <> "."
  end

  defp codex_hint(config_status, {:problem, events, {_status, _found, fix}}, opts) do
    if match?({:ok, {:same, _}}, config_status),
      do: fix,
      else: codex_hint(config_status, {:ok, events}, opts) <> " " <> fix
  end

  defp codex_hint({:ok, {:older, _}}, _hooks_status, opts) do
    "#{opts.command} --codex updates the older table, and adds what is missing."
  end

  defp codex_hint({:ok, {:other, _}}, _hooks_status, opts) do
    "#{opts.command} --codex would refuse: mcp_servers.hub is already defined differently. " <>
      "Removal flag: --remove-codex."
  end

  defp codex_hint(config_status, hooks_status, opts) do
    all? =
      match?({:ok, {:same, _}}, config_status) and
        hooks_status == {:ok, Hub.Setup.Hooks.events(:codex)}

    if all?,
      do:
        "push needs Codex started as `codex --no-daemon`; #{opts.command} --remove-codex " <>
          "takes them out.",
      else:
        "#{opts.command} --codex adds what is missing: a Codex session then starts a turn " <>
          "when a request, an answer, or word that one of its calls was not picked up or " <>
          "waits for a session that is not running, arrives for it."
  end

  @doc "Codex's `config.toml` in `opts.codex_home`."
  def config_path(opts), do: Path.join(opts.codex_home, "config.toml")
  @doc "Codex's `hooks.json` in `opts.codex_home`."
  def hooks_path(opts), do: Path.join(opts.codex_home, "hooks.json")

  defp indent(text),
    do:
      text |> String.trim_trailing() |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1))
end
