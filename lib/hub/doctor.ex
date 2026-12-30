defmodule Hub.Doctor do
  @moduledoc """
  `hub.doctor`: what is set up for the hub on this machine, and what is wrong with it, as a
  list of checks. Each check is plain data: `id`, `status` (`:ok`, `:warn`, `:fail`,
  `:skipped` for a harness that is not installed or that the hub is not set up for, and for
  what could not be looked at), `found` (one line: what is there) and `fix` (one line: the
  command or step that mends it, or nil).

  It changes nothing: no file, no link, no settings, no hub data. It asks the hub one `held`
  question (the one `hub held` asks: no name, no presence, nothing written), reads the files
  `hub.setup` writes through the same functions setup uses (`Hub.Setup`,
  `Hub.Setup.Claude`, `Hub.Setup.Codex`, `Hub.Setup.Antigravity`, `Hub.Setup.OpenCode`), and runs none of
  `claude`, `codex`, `agy`, `opencode` or `amp` (a PATH lookup only). The home is written as `~`; no
  environment value and no secret is printed.

  Each group of checks has #{1_500} ms; the hub's answer #{1_000} ms. A group that runs over is
  one `fail` line, not a hang (`hub.leftovers` a `skipped` one: a slow `ps` is no fault).

  The checks, first cut:
  - the hub: the socket (there, a socket, this user's, mode 600), its folders private, an
    answer, a hub running inside an agent session, the hub's build against this install's,
    sessions at their wake cap, whether idle sessions are reminded of what they left open, and whether the hub itself finds the programs its thread
    endpoints need (`Hub.Programs`; its PATH is not this process's);
  - hook runs of a release that should have ended long ago (`Hub.Leftovers`): only named;
  - the data folder, a line only when there is something in it to clear away: a crash dump an
    earlier hub left (it may hold calls' text), and automatic and manual database copies
    (including unfinished upgrades; the hub never removes them);
  - the caller: whether listening is off in the current folder (`hub listen off`'s list, or
    `HUB_LISTEN=off` in this environment), and, run by `hub doctor`, the name a `hub` command
    there would get and from where (worked out by the client, `HUB_DOCTOR_CALLER`);
  - per harness (Claude Code, Amp, Codex, OpenCode, Antigravity): found or not and by what sign; the
    skill or plugin link; the MCP server entry (Amp's too, read from its settings file); the hook entries; for Antigravity whether the
    server and the hook agree about `--listen`, the settings `--listen` needs, and the choice
    setup recorded; for Claude Code and Codex one line on which hub tools a session may use
    without asking (`hub.setup --allow-tools`, `Hub.Setup.Allow.doctor/5`).
  """

  @hub_ms 1_000
  @group_ms 1_500

  @type status :: :ok | :warn | :fail | :skipped
  @type check :: %{id: String.t(), status: status(), found: String.t(), fix: String.t() | nil}

  @doc """
  What the checks work from on this machine: setup's own context (`Hub.Setup.context/3`,
  with its defaults), the hub's socket and data folder, the current folder, this install's
  build and the command that starts its hub.
  """
  def context(home, dir) do
    setup = Hub.Setup.context(home, :link, dry_run: true)
    data_dir = Hub.Setup.data_dir()
    record = Hub.Setup.record(data_dir)

    setup
    |> Map.merge(%{
      mode: if(record["mode"] == "copy", do: :copy, else: :link),
      data_dir: data_dir,
      socket: socket(System.get_env("HUB_SOCKET"), Hub.Socket.socket_path()),
      socket_env?: from_env?(System.get_env("HUB_SOCKET"), Hub.Socket.socket_path()),
      dir: dir,
      hub_listen: System.get_env("HUB_LISTEN"),
      # the name a `hub` command from the caller's place would get, as `hub doctor` found it
      # (`HubDoctor.caller_name/5` in priv/hub/client/doctor.exs); nil when run otherwise
      caller_name: System.get_env("HUB_DOCTOR_CALLER"),
      # Amp's settings file (AMP_SETTINGS_FILE, else under home), read here once: the checks
      # read only what the context gives them
      amp_settings: Hub.Setup.Amp.settings_path(home),
      uid: my_uid(),
      build: Hub.Build.read(),
      start: start_command(setup),
      amp_exe: absolute_exe("amp"),
      codex_exe: absolute_exe("codex"),
      opencode_exe: absolute_exe("opencode"),
      agy_exe: absolute_exe("agy"),
      processes: fn -> Hub.AgentProc.list(Hub.Leftovers.columns()) end
    })
    |> Hub.Setup.defaults()
  end

  @doc """
  The socket the client uses (priv/hub/hub.exs): `HUB_SOCKET` when it is set and not empty,
  else this install's. The start command in the fix lines stays this install's.
  """
  def socket(env, install) when env in [nil, ""], do: install
  def socket(env, _install), do: env

  @doc """
  Whether HUB_SOCKET names a socket other than the install's own: a release's launcher sets
  it to that one before the client runs, and nobody chose it then. Compared by the real path
  of the folder, so a link to the same place counts as the same.
  """
  def from_env?(env, _install) when env in [nil, ""], do: false
  def from_env?(env, install), do: place(env) != place(install)

  defp place(path),
    do: {real_path(Path.dirname(Path.expand(path))), Path.basename(path)}

  # this user's id as the client takes it (`HubCli.my_uid/0`): `id -u`, by its full path
  defp my_uid do
    with id when is_binary(id) <- Enum.find(["/usr/bin/id", "/bin/id"], &File.regular?/1),
         {out, 0} <- System.cmd(id, ["-u"], stderr_to_stdout: true),
         {uid, ""} <- Integer.parse(String.trim(out)) do
      uid
    else
      _ -> nil
    end
  end

  defp start_command(%{kind: :release, root: root, home: home}),
    do: Hub.Setup.release_start_command(root, home)

  defp start_command(%{root: root}),
    do: "`cd #{root} && mix run --no-halt`"

  # a PATH lookup only, by an absolute path (a relative PATH entry is the current folder's)
  defp absolute_exe(name) do
    case System.find_executable(name) do
      "/" <> _ = path -> path
      _ -> nil
    end
  end

  @doc "Every check, in order: the hub, the caller, then each harness."
  @spec checks(map()) :: [check()]
  def checks(opts) do
    # another limit only in a test that must not depend on how busy the machine is
    group_ms = opts[:group_ms] || @group_ms

    groups = [
      {"hub", &hub/1},
      {"hub.leftovers", &leftovers/1},
      {"linux", &linux/1},
      {"data", &data/1},
      {"caller", &caller/1},
      {"claude", &claude/1},
      {"amp", &amp/1},
      {"codex", &codex/1},
      {"opencode", &opencode/1},
      {"antigravity", &antigravity/1},
      {"sessions", &sessions/1}
    ]

    groups
    |> Task.async_stream(fn {name, fun} -> group(name, fun, opts) end,
      timeout: group_ms,
      on_timeout: :kill_task,
      max_concurrency: length(groups)
    )
    |> Enum.zip(groups)
    |> Enum.flat_map(fn
      {{:ok, checks}, _} ->
        checks

      {{:exit, _}, {"hub.leftovers", _}} ->
        [no_list()]

      {{:exit, _}, {name, _}} ->
        [check(name, :fail, "its checks did not finish within #{group_ms} ms", nil)]
    end)
    |> Enum.map(&(&1 |> tilde(opts.home) |> printable()))
  end

  # Every found and fix text as one printable line: what a settings file, a link or the hub's
  # answer holds can carry control characters, which reach the terminal or the --json reader
  # otherwise (invalid bytes, control, format and separator characters become `?`).
  defp printable(check) do
    clean = fn
      text when is_binary(text) ->
        text
        |> String.replace_invalid("?")
        |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "?")

      other ->
        other
    end

    %{check | found: clean.(check.found), fix: clean.(check.fix)}
  end

  defp group(name, fun, opts) do
    fun.(opts)
  rescue
    e -> [check(name, :fail, "could not be checked: #{Exception.message(e)}", nil)]
  end

  @doc "Exit status for `checks`: 1 when any failed, else 0."
  def exit_status(checks), do: if(Enum.any?(checks, &(&1.status == :fail)), do: 1, else: 0)

  @doc "The checks as text, one line each (and a `fix:` line under it), then a summary."
  def text(checks) do
    width = checks |> Enum.map(&String.length(&1.id)) |> Enum.max(fn -> 0 end)
    pad = String.duplicate(" ", 9 + width + 2)

    lines =
      Enum.flat_map(checks, fn c ->
        head =
          String.pad_trailing(Atom.to_string(c.status), 9) <>
            String.pad_trailing(c.id, width + 2) <> c.found

        if c.fix, do: [head, pad <> "fix: " <> c.fix], else: [head]
      end)

    counts =
      for s <- [:ok, :warn, :fail, :skipped],
          do: "#{Enum.count(checks, &(&1.status == s))} #{s}"

    Enum.join(lines ++ ["", Enum.join(counts, ", ")], "\n")
  end

  @doc """
  The checks as one JSON object: `{"ok": bool, "checks": [{"id", "status", "found", "fix"}]}`;
  `ok` is false exactly when a check failed (exit 1).
  """
  def json(checks) do
    list =
      Enum.map(checks, fn c ->
        Jason.OrderedObject.new([
          {"id", c.id},
          {"status", Atom.to_string(c.status)},
          {"found", c.found},
          {"fix", c.fix}
        ])
      end)

    Jason.encode!(Jason.OrderedObject.new([{"ok", exit_status(checks) == 0}, {"checks", list}]),
      pretty: true
    )
  end

  defp check(id, status, found, fix), do: %{id: id, status: status, found: found, fix: fix}

  # PIDs in the line, and in the command that ends them: every one has to be typed or copied
  @pids_named 5
  @pids_ended 20

  # Hook runs that never ended (`Hub.Leftovers`), from one `ps`. They cost memory and nothing
  # else, so a warning; the person ends them, as the check cannot know more than `ps`.
  defp leftovers(opts) do
    with {:uid, uid} when is_integer(uid) <- {:uid, opts[:uid]},
         list when is_function(list, 0) <- opts[:processes],
         {:ok, text} <- list.() do
      [leftovers_check(Hub.Leftovers.find(text, uid))]
    else
      {:uid, _} -> [check("hub.leftovers", :skipped, "not known: `id -u` gave no user id", nil)]
      _ -> [no_list()]
    end
  end

  defp no_list, do: check("hub.leftovers", :skipped, no_ps_list(), nil)
  defp no_ps_list, do: "not known: `ps` gave no list of the processes"

  defp leftovers_check({[], []}),
    do: check("hub.leftovers", :ok, "no hub hook run was left behind", nil)

  defp leftovers_check({[], unsure}) do
    check(
      "hub.leftovers",
      :skipped,
      "not known: `ps` does not show the parent process of #{length(unsure)} hub hook run(s) " <>
        "older than a minute",
      nil
    )
  end

  defp leftovers_check({found, _unsure}) do
    pids = Enum.map(found, & &1.pid)
    commands = found |> Enum.map(& &1.command) |> Enum.uniq() |> Enum.sort()

    versions =
      found |> Enum.map(&(&1.version || "unknown")) |> Enum.uniq() |> Enum.sort(&older?/2)

    named = Enum.take(pids, @pids_named)
    more = length(pids) - length(named)

    check(
      "hub.leftovers",
      :warn,
      "#{length(pids)} hub hook run(s) that should have ended within seconds still run, their " <>
        "parent process gone (#{Enum.join(commands, ", ")}; version #{Enum.join(versions, ", ")}): " <>
        "PID #{Enum.join(named, ", ")}" <> if(more > 0, do: " and #{more} more", else: ""),
      "they do nothing but hold memory, and do not end by themselves: " <>
        "`kill #{pids |> Enum.take(@pids_ended) |> Enum.join(" ")}`" <>
        if(length(pids) > @pids_ended, do: ", then run this again for the rest", else: "")
    )
  end

  defp older?(a, b) do
    case {Version.parse(a), Version.parse(b)} do
      {{:ok, a}, {:ok, b}} -> Version.compare(a, b) != :gt
      _ -> a <= b
    end
  end

  defp linux(opts) do
    if :os.type() == {:unix, :linux} do
      {status, found, fix} = Hub.Setup.Systemd.status(opts.home)

      [
        check("linux.systemd", status, found, fix),
        linux_perl(Hub.AgentProc.system_tool("perl")),
        linux_ps(Hub.AgentProc.ps())
      ]
    else
      []
    end
  end

  # Debian's perl-base has the executable but not syscall.ph. Load what Hub.Stop uses
  # under the same taint checks, without making either syscall.
  @perl_probe ~S"""
  use Socket qw(AF_UNIX SOCK_STREAM SOL_SOCKET SO_PEERCRED sockaddr_un);
  require 'syscall.ph';
  &SYS_pidfd_open();
  &SYS_pidfd_send_signal();
  """

  @doc false
  def linux_perl(path) do
    case System.cmd(path, ["-T", "-e", @perl_probe], stderr_to_stdout: true) do
      {_, 0} ->
        check("linux.perl", :ok, path, nil)

      _ ->
        check(
          "linux.perl",
          :warn,
          "hubd stop needs Socket and syscall.ph with pidfd support",
          "install perl (on Debian/Ubuntu, perl-base alone is not enough)"
        )
    end
  rescue
    ErlangError -> check("linux.perl", :warn, "perl missing for hubd stop", "install perl")
  end

  defp linux_ps(path) do
    if System.find_executable(path),
      do: check("linux.ps", :ok, path, nil),
      else: check("linux.ps", :warn, "ps missing for session detection", "install procps")
  end

  # the home as `~`, in every line
  defp tilde(check, home) when home in ["", "/"], do: check

  defp tilde(check, home) do
    # the home as a whole path: not inside a longer one (`/x/Users/me`), not the start of
    # another name (`/Users/me-old`)
    home_path = ~r{(?<![\w./-])#{Regex.escape(home)}(?=/|$|[\s'"`,;:()])}
    short = fn text -> text && String.replace(text, home_path, "~") end
    %{check | found: short.(check.found), fix: short.(check.fix)}
  end

  # -- the hub ------------------------------------------------------------------------------

  defp hub(opts) do
    socket = opts.socket
    start = "start the hub: #{opts.start}"

    socket_check =
      case File.lstat(socket) do
        {:error, :enoent} ->
          check("hub.socket", :fail, "#{socket}: no socket (no hub has run there)", start)

        {:error, reason} ->
          check(
            "hub.socket",
            :fail,
            "#{socket}: cannot be checked (#{:file.format_error(reason)})",
            nil
          )

        {:ok, %File.Stat{type: :other, uid: uid, mode: mode}} ->
          mode = Bitwise.band(mode, 0o777)

          cond do
            opts.uid != nil and uid != opts.uid ->
              check(
                "hub.socket",
                :fail,
                "#{socket}: a socket another user owns",
                "stop that hub; #{start}"
              )

            mode != 0o600 ->
              check(
                "hub.socket",
                :warn,
                "#{socket}: a socket, mode #{Integer.to_string(mode, 8)}; the hub sets 600",
                "stop the hub and #{start}"
              )

            true ->
              check("hub.socket", :ok, "#{socket}: a socket, yours, mode 600", nil)
          end

        {:ok, %File.Stat{type: type}} ->
          check(
            "hub.socket",
            :fail,
            "#{socket}: a #{type}, not a socket",
            "move it away, then #{start}"
          )
      end

    dirs_check =
      cond do
        opts.uid == nil ->
          [check("hub.folders", :skipped, "not known: this user's id could not be read", nil)]

        why = Hub.Socket.open_dirs(socket, opts.uid) ->
          [check("hub.folders", :warn, why, "chmod go-w those folders")]

        true ->
          [check("hub.folders", :ok, "the socket's folders only you can change", nil)]
      end

    # a socket named by HUB_SOCKET is said so: the sessions of this environment use it
    socket_check =
      if opts[:socket_env?],
        do: %{socket_check | found: socket_check.found <> " (from HUB_SOCKET)"},
        else: socket_check

    [socket_check] ++ dirs_check ++ answer_checks(opts, start)
  end

  defp answer_checks(opts, start) do
    case query_with_peer(opts.socket, @hub_ms, "held") do
      {:ok, reply, pid} ->
        build = reply["build"] || "a build it does not name"

        build_check =
          if build == opts.build,
            do: check("hub.build", :ok, "the hub runs this install's build: #{build}", nil),
            else:
              check(
                "hub.build",
                :warn,
                "the hub runs #{build}; this install is #{opts.build}#{age(build, opts.build)}",
                build_fix(build, opts, reply["upgrade"])
              )

        [
          check("hub.answers", :ok, "the hub answers", nil),
          build_check,
          open_files(reply),
          wake_cap(reply),
          reclaims(reply),
          idle_reminder(reply, opts),
          programs(reply, opts)
        ] ++ session_check(reply, pid, opts) ++ slack_check(reply["slack"])

      {:error, why} ->
        [
          check("hub.answers", :fail, "no answer: #{why}", start),
          check("hub.build", :skipped, "not known without an answer", nil),
          check("hub.open_files", :skipped, "not known without an answer", nil),
          check("hub.wake_cap", :skipped, "not known without an answer", nil),
          check("hub.reclaims", :skipped, "not known without an answer", nil),
          check("hub.idle_reminder", :skipped, "not known without an answer", nil),
          check("hub.programs", :skipped, "not known without an answer", nil)
        ]
    end
  end

  defp slack_check(%{"status" => status} = s) do
    ok =
      s["connected"] == true and s["membership"] == true and s["private"] == true and
        s["unshared"] == true and s["possible_gap"] != true

    flag = fn key -> Map.get(s, key, "unknown") end

    formatting =
      case s["formatting"] do
        "enabled" -> "enabled"
        "refused" -> "refused by Slack (plain text until reconnect)"
        _ -> "unknown"
      end

    found =
      "#{status}; connected: #{flag.("connected")}; last event (Unix seconds): #{s["last_event"] || "none"}; " <>
        "private: #{flag.("private")}; unshared: #{flag.("unshared")}; membership unchanged: #{flag.("membership")}; " <>
        "reactions: #{flag.("reactions")}; formatting: #{formatting}; possible missed replies: #{flag.("possible_gap")}"

    [
      check(
        "hub.slack",
        if(ok, do: :ok, else: :warn),
        found,
        if(not ok, do: "run hub person slack check")
      )
    ]
  end

  defp slack_check(_), do: []

  # Leave time for the other hub checks even after a slow answer. No evidence, no warning; but
  # no list of the processes is said, or a busy machine would read as a hub that is fine.
  defp session_check(%{"type" => "held_list"}, pid, opts) do
    case Hub.AgentProc.session_warning(pid, opts[:ps_ms] || 300) do
      {found, fix} -> [check("hub.session", :warn, found, fix)]
      :unknown -> [check("hub.session", :skipped, no_ps_list() <> " in time", nil)]
      nil -> []
    end
  end

  defp session_check(_reply, _pid, _opts), do: []

  defp open_files(%{"open_files" => %{"used" => used, "limit" => limit}})
       when is_integer(used) and used >= 0 and is_integer(limit) and limit > 0 do
    found = "#{used} of #{limit} files open in the hub"

    if used * 5 >= limit * 4 do
      check(
        "hub.open_files",
        :warn,
        found,
        "close unused sessions or restart the hub with a higher open-file limit"
      )
    else
      check("hub.open_files", :ok, found, nil)
    end
  end

  defp open_files(%{"open_files" => _}),
    do:
      check(
        "hub.open_files",
        :skipped,
        "not known: the hub could not read its open files or limit",
        nil
      )

  defp open_files(_reply),
    do: check("hub.open_files", :skipped, "not known: the hub's answer does not say", nil)

  # What to do about builds that differ, from the hub's own report of the build installed and
  # whether it restarts onto it by itself (`Hub.Upgrade.status/0`), as the client words its
  # warning; the usual case after an upgrade first, so nobody stops a hub about to restart.
  defp build_fix(_hub, %{build: mine}, %{"installed" => mine, "needs_room" => room}),
    do:
      "free some disk space: this build copies the ledger before it migrates it, which needs up " <>
        "to #{room["needs_mb"]} MB beside it, and #{room["has_mb"]} MB are free; the hub then " <>
        "restarts onto this build by itself within a minute. New turns of agents the hub starts " <>
        "(Codex, Amp) wait queued until then"

  defp build_fix(_hub, %{build: mine}, %{"installed" => mine, "restarts" => "itself"} = up),
    do: "nothing to do: the hub restarts onto this build by itself #{restart_when(up)}"

  defp build_fix(_hub, %{build: mine} = opts, %{"installed" => mine}),
    do: "this hub does not restart by itself: stop it and start this install's: #{opts.start}"

  # The hub names its own build as the installed one. With a newer release here, that is most
  # often an upgrade it has not read yet: `Hub.Upgrade` reads BUILD every 30 s, and its report
  # names the new build from the first read on (then the clauses above say the rest).
  defp build_fix(hub, %{build: mine}, %{"installed" => hub} = up) do
    case {compare(hub, mine), up["restarts"]} do
      {:lt, "itself"} ->
        "nothing to do right after an upgrade: the hub reads the installed build every " <>
          "30 seconds and restarts onto a new one by itself within about 2 minutes, or once " <>
          "the turns it started have ended; if this line still shows after 2 minutes, this " <>
          "install is another one: " <> which_install()

      {:lt, _} ->
        "right after an upgrade, run this again in a minute: the hub reads the installed " <>
          "build every 30 seconds, and this line then says how to restart it (this hub does " <>
          "not restart by itself); if this line still shows after 2 minutes, this install is " <>
          "another one: " <> which_install()

      _ ->
        "nothing to do for the hub (it runs the installed build); this install is another " <>
          "one: " <> which_install()
    end
  end

  defp build_fix(_hub, opts, _upgrade),
    do:
      "after an upgrade the hub restarts itself, usually within a minute or two (it waits " <>
        "for turns it started); if this still shows later: stop the hub and start this " <>
        "install's: #{opts.start}"

  defp restart_when(%{"waiting_for" => n}) when is_integer(n) and n > 0,
    do: "once the #{n} turn(s) it started have ended"

  defp restart_when(_), do: "within about 2 minutes"

  defp which_install,
    do: "check which `hub` and `hubctl` you meant (PATH, the hooks, the MCP entries)"

  # "the hub is older" or "newer", when both builds name a release version; else nothing
  defp age(hub, mine) do
    case compare(hub, mine) do
      :lt -> " (the hub is older)"
      :gt -> " (the hub is newer)"
      _ -> ""
    end
  end

  # the hub's release version against this install's; nil when a build names none
  defp compare(hub, mine) do
    with {:ok, hub} <- version(hub), {:ok, mine} <- version(mine) do
      Version.compare(hub, mine)
    else
      _ -> nil
    end
  end

  defp version(build) do
    case Regex.run(~r/\Aagent-hub (\S+) \(/, build) do
      [_, vsn] -> Version.parse(vsn)
      nil -> :error
    end
  end

  defp wake_cap(reply) do
    case List.wrap(reply["wake_capped"]) do
      [] ->
        check("hub.wake_cap", :ok, "no session is at its wake cap", nil)

      capped ->
        names =
          Enum.map_join(capped, ", ", &"#{&1["name"]} (#{&1["held"]} held until #{&1["until"]})")

        check(
          "hub.wake_cap",
          :warn,
          "at the wake cap: #{names}",
          "nothing to do: each is woken again when its cap frees; `hub held` lists them"
        )
    end
  end

  # A folder name taken again and again in the last hour (`Hub.Stats.reclaimed_often/1`): a
  # program starts the harness in that folder over and over, or a client there keeps starting
  # anew. Each run is a session of its own, so nothing in the hub is wrong: said, not failed. A
  # warning only when those claims closed something that waited (`closed`), or when that is not
  # known (nil, or an older hub that does not say).
  defp reclaims(%{"reclaimed_often" => names} = reply) when is_list(names) do
    over = reply["reclaims_per_hour"] || 10

    case names do
      [] ->
        check(
          "hub.reclaims",
          :ok,
          "no folder name was taken again more than #{over} times in the last hour",
          nil
        )

      names ->
        listed =
          Enum.map_join(names, ", ", fn n ->
            "#{n["name"]} (#{n["harness"] || "harness unknown"}, #{n["last_hour"]} times" <>
              "#{closed(n["closed"])})"
          end)

        if Enum.all?(names, &(&1["closed"] == 0)) do
          check(
            "hub.reclaims",
            :ok,
            "taken again more than #{over} times in the last hour: #{listed}; no waiting " <>
              "request, answer or line was closed; each run starts a hub client",
            nil
          )
        else
          reclaims_closing(over, listed)
        end
    end
  end

  defp reclaims(_reply),
    do: check("hub.reclaims", :skipped, "not known: the hub's answer does not say", nil)

  defp reclaims_closing(over, listed) do
    check(
      "hub.reclaims",
      :warn,
      "taken again more than #{over} times in the last hour: #{listed}",
      "a program starts a session in that folder again and again (a script or a " <>
        "schedule; for Antigravity, each `agy` run is one), or a client there keeps " <>
        "starting anew: each time the folder name is taken again, and when it is another " <>
        "session, a request to the name that waited between two of them fails. Nothing to " <>
        "change in the hub: check whether that program should run that often"
    )
  end

  defp closed(1), do: ", 1 waiting request, answer or line closed"

  defp closed(n) when is_integer(n) and n > 1,
    do: ", #{n} waiting requests, answers or lines closed"

  defp closed(_), do: ""

  # Whether an idle Claude Code session is reminded of a request it left open
  # (`Hub.still_open/3`), and what the last day's reminders came to. Off is a choice, said and
  # not warned about: as built, in the hub's settings, or by the file `hub listen reminders`
  # writes beside the listen-off list. A warning: that file is not trusted, or reminders are on
  # and listeners cannot tell how long their session has sat idle.
  defp idle_reminder(%{"idle_reminder" => %{"after_s" => after_s} = r}, opts)
       when is_integer(after_s) do
    day = "in the last day #{r["sent"]} request(s) reminded of, #{r["answered"]} answered after"
    ok = &check("hub.idle_reminder", :ok, "#{&1}; #{day}", nil)

    turn_on =
      "`hub listen reminders on` turns it on: a Claude Code session idle for " <>
        "#{div(after_s, 60)} min is then reminded once of a request it left open, a turn each time"

    case if(after_s > 0, do: Hub.ListenOff.reminders(opts.socket, opts.uid), else: :never) do
      :never ->
        ok.("off in the hub's settings (HUB_IDLE_REMINDER_MINUTES=0): no session is reminded")

      {:refused, why} ->
        check(
          "hub.idle_reminder",
          :warn,
          "#{why}: what was chosen is not read, and no session is reminded",
          "make that folder and the file in it yours, only you able to write them (chmod go-w)"
        )

      false ->
        ok.("off: no session is reminded (#{turn_on})")

      chosen ->
        if chosen || r["default"] == true,
          do: idle_reminder_on(r, div(after_s, 60), ok),
          else: ok.("off, as it comes: no session is reminded (#{turn_on})")
    end
  end

  defp idle_reminder(_reply, _opts),
    do: check("hub.idle_reminder", :skipped, "not known: the hub's answer does not say", nil)

  defp idle_reminder_on(%{"unknown" => n}, _min, _ok) when is_integer(n) and n > 0 do
    check(
      "hub.idle_reminder",
      :warn,
      "on, but #{n} listening Claude Code session(s) cannot tell how long they have sat idle and " <>
        "are not reminded: Claude Code's own file of the session (sessions/PID.json in its config " <>
        "folder, not documented) is not there or not as the hub knows it",
      "nothing else depends on it. After an update of Claude Code, a newer hub may know the file " <>
        "again; `hub listen reminders off` turns the reminders off, and this warning with them"
    )
  end

  defp idle_reminder_on(_r, min, ok) do
    ok.(
      "a Claude Code session idle for #{min} min is reminded once of a request it left open " <>
        "(`hub listen reminders off` turns it off)"
    )
  end

  # What the hub finds on its own PATH (`Hub.Programs.seen/0`), and for a program it misses
  # also what this process finds: a hub that a service runs has a shorter PATH than the shell
  # that asks. A warning, not a failure: the hub does everything else.
  defp programs(%{"programs" => rows} = reply, opts) when is_list(rows) do
    found = "for the hub itself: " <> Enum.map_join(rows, "; ", &program(&1, opts))

    case Hub.Programs.missing(rows) do
      [] ->
        check("hub.programs", :ok, found, nil)

      missing ->
        fix =
          missing
          |> Enum.map(&program_fix(&1, reply["service"], opts))
          |> Enum.uniq()
          |> Enum.join("; ")

        check("hub.programs", :warn, found, fix)
    end
  end

  # there, but nil: the hub's own lookup failed (`with_programs/1` in lib/hub/socket.ex)
  defp programs(%{"programs" => nil}, _opts) do
    check(
      "hub.programs",
      :skipped,
      "not known: the hub could not look them up (its terminal or service log says which error)",
      nil
    )
  end

  defp programs(_reply, _opts),
    do: check("hub.programs", :skipped, "not known: the hub's answer does not say", nil)

  defp program(%{"program" => name, "found" => found?, "endpoints" => []} = row, _opts),
    do:
      "`#{name}` #{if found?, do: "found", else: "not found"}#{by_path(row)} " <>
        "(no endpoint needs it)"

  defp program(%{"needs" => needs, "needs_by_path" => true} = row, _opts),
    do:
      "`#{row["program"]}` found#{by_path(row)}, but #{Hub.Programs.no_interpreter(needs)}, so " <>
        "it cannot run a turn for #{Hub.Programs.listed(row["endpoints"])}"

  defp program(%{"program" => name, "needs" => needs, "endpoints" => names} = row, _opts)
       when is_binary(needs),
       do:
         "`#{name}` found#{by_path(row)}, but NOT the `#{needs}` it needs, so it cannot run a turn for " <>
           Hub.Programs.listed(names)

  defp program(%{"program" => name, "found" => true, "endpoints" => names} = row, _opts),
    do: "`#{name}` found#{by_path(row)} (for #{Hub.Programs.listed(names)})"

  defp program(%{"program" => name, "endpoints" => names} = row, opts) do
    here =
      case here(row, opts) do
        nil -> named(row)
        true -> " on its PATH (this shell finds it)"
        false -> " on its PATH (this shell does not find it either)"
      end

    "`#{name}` NOT found#{here}, so it cannot run a turn for #{Hub.Programs.listed(names)}"
  end

  defp named(%{"by_path" => true} = row), do: "#{by_path(row)} (or it cannot be run)"
  defp named(_row), do: " on its PATH"

  defp by_path(row) do
    if named = Hub.Programs.named_by(row), do: " " <> named, else: ""
  end

  # whether this process finds the program by its name; nil: the hub was given another one
  defp here(%{"by_path" => false, "program" => "amp"}, opts), do: is_binary(opts[:amp_exe])
  defp here(%{"by_path" => false, "program" => "codex"}, opts), do: is_binary(opts[:codex_exe])
  defp here(_row, _opts), do: nil

  defp program_fix(row, service, opts) do
    if row["found"] == false and here(row, opts) == false,
      do:
        "install `#{row["program"]}` where the hub finds it, or set #{row["env"]} to its full path " <>
          "and #{Hub.Programs.restart(service)}, or take " <>
          unregister(
            row["endpoints"],
            String.replace(opts.command, "hub.setup", "hub.unregister")
          ),
      else: Hub.Programs.fix(row, service)
  end

  defp unregister([name], command), do: "the endpoint out: #{command} #{name}"

  defp unregister([name | names], command),
    do: "the endpoints out: #{command} #{name}, and the same for #{Hub.Programs.listed(names)}"

  @doc """
  The hub's answer to the question `type` (`held`, `online`) at `socket`, within `ms`:
  `{:ok, reply}` or `{:error, why}`. Both register no name and write nothing (`Hub.Socket`'s
  `held_list` and `online_list`); a hub that does not know one answers `rejected`.
  """
  def query(socket, ms, type \\ "held") do
    with {:ok, reply, _pid} <- query_with_peer(socket, ms, type), do: {:ok, reply}
  end

  defp query_with_peer(socket, ms, type) do
    deadline = System.monotonic_time(:millisecond) + ms

    case :gen_tcp.connect({:local, socket}, 0, [:binary, active: false, packet: :raw], ms) do
      {:ok, sock} ->
        try do
          # On macOS the peer PID can be lost as soon as the hub sends its reply and closes.
          pid = Hub.AgentProc.peer_pid(sock)

          case :gen_tcp.send(sock, Jason.encode!(%{"type" => type}) <> "\n") do
            :ok ->
              with {:ok, reply} <- read_line(sock, deadline, "", ms), do: {:ok, reply, pid}

            {:error, reason} ->
              {:error, "it closed the connection (#{:inet.format_error(reason)})"}
          end
        after
          :gen_tcp.close(sock)
        end

      {:error, :enoent} ->
        {:error, "no hub is running (there is no socket there)"}

      {:error, :econnrefused} ->
        {:error, "no hub is running (a socket is there, but nothing listens on it)"}

      {:error, :timeout} ->
        {:error, "it did not take the connection within #{ms} ms"}

      {:error, reason} ->
        {:error, "cannot connect (#{:inet.format_error(reason)})"}
    end
  end

  defp read_line(sock, deadline, acc, ms) do
    left = deadline - System.monotonic_time(:millisecond)

    with true <- left > 0,
         {:ok, data} <- :gen_tcp.recv(sock, 0, left) do
      case String.split(acc <> data, "\n", parts: 2) do
        [line, _] ->
          case Jason.decode(line) do
            {:ok, %{} = reply} -> {:ok, reply}
            _ -> {:error, "an answer that is not the hub's"}
          end

        [part] ->
          read_line(sock, deadline, part, ms)
      end
    else
      false -> {:error, "no answer within #{ms} ms"}
      {:error, :timeout} -> {:error, "no answer within #{ms} ms"}
      {:error, :closed} -> {:error, "it closed the connection without an answer"}
      {:error, reason} -> {:error, "#{:inet.format_error(reason)}"}
    end
  end

  # -- the data folder ----------------------------------------------------------------------

  @dump "erl_crash.dump"
  @copy_prefix "hub.db.before-"

  # Keeping a way back through the last two upgrades is normal.
  defp data(%{data_dir: dir} = opts) when is_binary(dir) do
    case File.ls(dir) do
      {:ok, names} -> garbled(dir, opts) ++ crash_dump(dir, opts.home) ++ copies(dir, names)
      {:error, _} -> []
    end
  end

  defp data(_opts), do: []

  defp garbled(dir, opts) do
    case Hub.GarbledHome.find(dir, os: opts[:os]) do
      nil ->
        []

      garbled ->
        {found, fix} = Hub.GarbledHome.words(dir, garbled, opts.home)
        [check("data.garbled", :warn, found, fix)]
    end
  end

  defp crash_dump(dir, home) do
    path = Path.join(dir, @dump)

    case File.lstat(path, time: :local) do
      {:ok, %File.Stat{type: :regular, size: size, mtime: {{y, mo, d}, {h, mi, _}}}} ->
        date = :io_lib.format("~4..0B-~2..0B-~2..0B ~2..0B:~2..0B", [y, mo, d, h, mi])

        [
          check(
            "data.crash_dump",
            :warn,
            "#{path}: a crash dump of an earlier hub, #{mb(size)}, from #{date}; it may hold calls' text",
            "keep it for a bug report if you want one, then remove it: rm #{home_path(path, home)}"
          )
        ]

      _ ->
        []
    end
  end

  # the oldest first (by date, then name): the ones most likely no longer needed
  defp copies(dir, names) do
    yesterday = System.os_time(:second) - 86_400

    found =
      for name <- names,
          path = copy_path(dir, name),
          {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} <-
            [File.lstat(Path.join(dir, path), time: :posix)],
          path == name or mtime < yesterday,
          do: {mtime, path, size}

    case Enum.sort(found) do
      [] ->
        []

      sorted ->
        n = length(sorted)
        {shown, rest} = sorted |> Enum.map(&elem(&1, 1)) |> Enum.split(4)
        more = if rest == [], do: "", else: " and #{length(rest)} more"
        total = sorted |> Enum.map(&elem(&1, 2)) |> Enum.sum()

        what =
          if n == 1,
            do: "1 database copy in #{dir} takes",
            else: "#{n} database copies in #{dir} take"

        fix =
          cond do
            "hub.db.upgrading" in names ->
              "an upgrade is unfinished: keep them all"

            n > 2 or Enum.any?(shown, &(not Hub.Release.backup_name?(&1))) ->
              "check the calls before removing any copy by hand; never remove a copy during an upgrade"

            true ->
              nil
          end

        [
          check(
            "data.copies",
            if(fix, do: :warn, else: :ok),
            "#{what} #{mb(total)}: #{Enum.join(shown, ", ")}#{more}",
            fix
          )
        ]
    end
  end

  # A killed VACUUM can leave a private directory behind. Never follow a link into it.
  defp copy_path(dir, ".backup-" <> _ = name) do
    if Regex.match?(~r/\A\.backup-[A-Za-z0-9_-]{16}\z/, name) and
         match?({:ok, %{type: :directory}}, File.lstat(Path.join(dir, name))),
       do: Path.join(name, "db")
  end

  defp copy_path(_, name) do
    original = String.replace(name, ~r/\.unreadable-\d+(-\d+)?\z/, "")
    if String.starts_with?(name, @copy_prefix) or Hub.Release.backup_name?(original), do: name
  end

  defp mb(bytes) when bytes < 100_000, do: "under 0.1 MB"
  defp mb(bytes), do: "#{Float.round(bytes / 1_000_000, 1)} MB"

  # a path for a command line: under the home as `~/'…'`, which a shell still expands
  defp home_path(path, home) when home not in ["", "/"] do
    case Path.relative_to(path, home) do
      ^path -> sh_quote(path)
      rest -> "~/" <> sh_quote(rest)
    end
  end

  defp home_path(path, _home), do: sh_quote(path)

  # -- the caller ---------------------------------------------------------------------------

  defp caller(opts) do
    env =
      if opts.hub_listen == "off",
        do: [
          check(
            "caller.listen_env",
            :warn,
            "HUB_LISTEN=off is set here: sessions started from this environment do not listen",
            "start them from an environment without HUB_LISTEN=off"
          )
        ],
        else: []

    env ++ [listen_off(opts)] ++ caller_name(Map.get(opts, :caller_name))
  end

  # The client's line on the caller's name (`hub doctor` passes it; `mix hub.doctor` and a
  # `hubctl hub.doctor` run by hand have none): taken only in the client's form, each text
  # one printable line.
  defp caller_name(json) when is_binary(json) and byte_size(json) <= 16_384 do
    with {:ok, %{"id" => "caller.name", "status" => status, "found" => found} = c}
         when status in ["ok", "warn"] <- Jason.decode(json),
         found when is_binary(found) <- line(found),
         fix when is_nil(fix) or is_binary(fix) <- line(c["fix"]) do
      [check("caller.name", String.to_existing_atom(status), found, fix)]
    else
      _ -> []
    end
  end

  defp caller_name(_), do: []

  # a folder's path can be long: up to 4 kB
  defp line(text) when is_binary(text) and byte_size(text) <= 4_096 do
    if String.valid?(text) and not (text =~ ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u), do: text, else: :bad
  end

  defp line(nil), do: nil
  defp line(_), do: :bad

  # `hub listen off`'s list (`ListenOff` in priv/hub/client/claude_code.exs): one real path per line, trusted
  # only as a regular file of this user that no group or other user can write
  defp listen_off(opts) do
    folder = Path.join([Path.dirname(opts.socket), "hub", "listen-off"])
    file = Path.join(folder, "folders")
    dir = opts.dir

    case listen_off_list(folder, file, opts.uid) do
      {:ok, list} ->
        # as the client compares: the folder's real path (its links followed), else as given;
        # on macOS in one spelling of a name beyond ASCII
        case Enum.find(list, &covers?(&1, Hub.Endpoint.composed(real_path(dir)))) do
          nil ->
            off =
              if list == [],
                do: "no folder is turned off",
                else: "#{length(list)} folder(s) off elsewhere"

            check("caller.listen", :ok, "listening is on in #{dir} (#{off})", nil)

          top ->
            check(
              "caller.listen",
              :warn,
              "listening is off in #{dir}: #{top} is in `hub listen off`'s list",
              "#{sh_quote(opts.client)} listen on #{sh_quote(top)} (it and every folder below it)"
            )
        end

      {:refused, why} ->
        check(
          "caller.listen",
          :fail,
          "#{why}: the list is not read, and no hook listens anywhere",
          "make #{folder} and the file in it yours, only you able to write them (chmod go-w)"
        )
    end
  end

  # `hub listen off`'s list as the client reads it (`ListenOff.read/1` in priv/hub/client/claude_code.exs): no
  # file is an empty list; the file and its folder must be this user's and not writable by
  # group or others, the file a regular one; only absolute lines count
  defp listen_off_list(folder, file, uid) do
    case Hub.ListenOff.text(folder, file, uid) do
      {:ok, text} ->
        {:ok,
         for(
           l <- String.split(text, "\n", trim: true),
           Path.type(l) == :absolute,
           do: l |> Path.expand() |> Hub.Endpoint.composed()
         )}

      {:error, :enoent} ->
        {:ok, []}

      refused ->
        refused
    end
  end

  defp sh_quote(s) do
    if s =~ ~r{\A[A-Za-z0-9_./@%+:=-]+\z},
      do: s,
      else: "'" <> String.replace(s, "'", ~S('\'')) <> "'"
  end

  # `path` with every link in it followed (at most 40), or `path` when one cannot be read
  defp real_path(path), do: real_path(Path.split(Path.expand(path)), "/", 40) || path

  defp real_path([], acc, _), do: acc
  defp real_path(_, _, 0), do: nil
  defp real_path(["/" | rest], _acc, n), do: real_path(rest, "/", n)

  defp real_path([part | rest], acc, n) do
    path = Path.join(acc, part)

    case File.read_link(path) do
      {:ok, target} -> real_path(Path.split(Path.expand(target, acc)) ++ rest, "/", n - 1)
      {:error, _} -> real_path(rest, path, n)
    end
  end

  defp covers?(top, folder) do
    top = String.trim_trailing(top, "/")
    folder == top or String.starts_with?(folder, top <> "/") or top == ""
  end

  # -- the harnesses ------------------------------------------------------------------------

  defp claude(opts) do
    dir = Path.dirname(opts.settings)

    sign =
      cond do
        opts.claude -> "`claude` on PATH (#{opts.claude})"
        File.dir?(dir) -> dir
        true -> nil
      end

    if sign do
      [check("claude", :ok, "found: #{sign}", nil)] ++
        links(opts, "claude", Path.join(opts.home, ".claude/skills")) ++
        [claude_mcp(opts), claude_hooks(opts), allow_check("claude.allow", :claude, opts)] ++
        rearm_record(opts)
    else
      [check("claude", :skipped, "not found: no `claude` on PATH, no #{dir}", nil)]
    end
  end

  defp claude_mcp(opts) do
    file = opts.claude_json
    remove = Hub.Setup.Claude.line(Hub.Setup.Claude.remove_argv())

    case Hub.Setup.Claude.status(file, opts.client) do
      {:ok, :same} ->
        check("claude.mcp", :ok, "#{file}: the hub's MCP server, this install's client", nil)

      {:ok, :absent} ->
        check("claude.mcp", :warn, "#{file}: no MCP server named hub", "#{opts.command} --hooks")

      {:ok, {:ours, command}} ->
        check(
          "claude.mcp",
          :warn,
          "#{file}: the hub's MCP server runs #{command}, not #{opts.client}",
          "#{remove}, then #{opts.command} --hooks"
        )

      {:ok, {:other, what}} ->
        check(
          "claude.mcp",
          :warn,
          "#{file}: a server named hub that setup did not write (#{what})",
          "look at it; #{remove} takes it out"
        )

      {:error, why} ->
        check("claude.mcp", :warn, "#{file}: cannot be read (#{why})", nil)
    end
  end

  defp claude_hooks(opts) do
    state = Hub.Setup.hooks_state(opts)

    with {:status, _, events} <- state,
         %{} = old <- old_wake(opts, events) do
      old
    else
      _ -> claude_hooks(opts, state)
    end
  end

  # SessionStart or Stop there, with a Claude Code older than `asyncRewake`: it runs them as
  # blocking hooks (`Hub.Setup.wake_old/1`). A version not read says nothing more.
  defp old_wake(opts, events) do
    with [_ | _] = on <- events -- Hub.Setup.Hooks.rearm_events(),
         {:old, version} <- Hub.Setup.wake_state(opts) do
      check(
        "claude.hooks",
        :warn,
        "#{opts.settings}: hub hooks on #{Enum.join(on, ", ")}: " <> Hub.Setup.wake_old(version),
        "upgrade Claude Code, or #{opts.command} --remove-hooks"
      )
    else
      _ -> nil
    end
  end

  defp claude_hooks(opts, state) do
    file = opts.settings

    case state do
      # the listener's hooks from before the one after each tool call: a delivery inside a turn
      # ends the listener until the turn ends (a hook whose client is gone says more)
      {:status, text, ["SessionStart", "Stop"]} ->
        case hook_paths(text, opts) do
          %{status: :fail} = failed ->
            failed

          _ ->
            on =
              "#{file}: hub hooks on SessionStart and Stop, not after each tool call " <>
                "(#{Enum.join(Hub.Setup.Hooks.rearm_events(), ", ")}): "

            # left out by choice, or for an older Claude Code: ok, with the reason
            case Hub.Setup.rearm_state(opts) do
              :ok ->
                check(
                  "claude.hooks",
                  :warn,
                  on <> Hub.Setup.rearm_missing(opts),
                  "#{opts.command} --hooks"
                )

              :unknown ->
                check(
                  "claude.hooks",
                  :warn,
                  on <> Hub.Setup.rearm_left_out(opts, :unknown),
                  "#{opts.command} --hooks --rearm"
                )

              state ->
                check("claude.hooks", :ok, on <> Hub.Setup.rearm_left_out(opts, state), nil)
            end
        end

      {:status, text, events} ->
        case hook_events(
               "claude.hooks",
               file,
               events,
               Hub.Setup.Hooks.events(:claude),
               "#{opts.command} --hooks"
             ) do
          nil -> old_claude(opts, events) || hook_paths(text, opts)
          problem -> problem
        end

      {:error, why} ->
        check(
          "claude.hooks",
          :warn,
          "#{file}: cannot tell whether the hub hooks are there (#{why})",
          nil
        )
    end
  end

  # The re-arm entries there, with a Claude Code too old to run them: it runs the client alone
  # after every tool call (no arguments: the help on stdout, exit 0, a runtime each time).
  defp old_claude(opts, events) do
    with true <- Hub.Setup.Hooks.rearm_events() -- events == [],
         {:old, version} <- Hub.Setup.rearm_state(opts) do
      check(
        "claude.hooks",
        :warn,
        "#{opts.settings}: the hub hooks after each tool call need Claude Code " <>
          "#{Hub.Setup.Hooks.rearm_min()} or newer (`args`); Claude Code #{version} runs the client " <>
          "there without them, a runtime at every tool call, and no listening again inside a turn",
        "upgrade Claude Code, or #{opts.command} --no-rearm"
      )
    else
      _ -> nil
    end
  end

  # A setup record the hub cannot read: the refresh at start adds no re-arm entries, and a
  # `--no-rearm` recorded in it is not seen
  defp rearm_record(opts) do
    case Hub.Setup.record_problem(opts.data_dir) do
      nil ->
        []

      why ->
        [
          check(
            "claude.rearm",
            :warn,
            "#{why}: the hub adds no hook entries at its start, and a choice recorded there " <>
              "(--no-rearm) is not seen by #{opts.command} --hooks",
            "#{opts.command} writes it again (with --no-rearm, if that was your choice)"
          )
        ]
    end
  end

  # nil when every event has a hub hook
  defp hook_events(id, file, events, expected, fix) do
    case expected -- events do
      [] ->
        nil

      ^expected ->
        check(id, :warn, "#{file}: no hub hooks (sessions are not woken by the hub)", fix)

      missing ->
        check(
          id,
          :warn,
          "#{file}: hub hooks on #{Enum.join(events, ", ")} only, not on #{Enum.join(missing, ", ")}",
          fix
        )
    end
  end

  # the client each hook runs, against this install's
  defp hook_paths(text, opts) do
    case Hub.Setup.Hooks.client_path_problem(text, opts.client) do
      {:missing, event, path} ->
        check(
          "claude.hooks",
          :fail,
          "#{event} runs #{path}, which is not there: no session listens through it",
          hook_path_fix(opts)
        )

      {:other, event, path} ->
        check(
          "claude.hooks",
          :warn,
          "#{event} runs #{path}, another install's client",
          hook_path_fix(opts)
        )

      nil ->
        check(
          "claude.hooks",
          :ok,
          "#{opts.settings}: hub hooks on #{Enum.join(Hub.Setup.Hooks.events(:claude), ", ")}",
          nil
        )
    end
  end

  # Only removing and adding the hooks renews the path. Removal also takes out setup's
  # allow rules, so repeat the choice recorded for this settings file.
  defp hook_path_fix(opts) do
    {record, _} =
      Hub.Setup.Allow.trusted(
        :claude,
        Hub.Setup.record(opts.data_dir)["claude_allow"],
        opts.settings
      )

    allow =
      case record do
        %{"tier" => "reply"} -> " --allow-tools"
        %{"tier" => tier} when tier in ["read", "all"] -> " --allow-tools=#{tier}"
        _ -> ""
      end

    "#{opts.command} --remove-hooks, then #{opts.command} --hooks#{allow}"
  end

  # Which hub tools a harness lets a session use without asking (`hub.setup --allow-tools`,
  # `Hub.Setup.Allow`): in the file the recorded choice names, else the one setup writes
  defp allow_check(id, harness, opts) do
    key = if harness == :claude, do: "claude_allow", else: "codex_allow"

    default = if harness == :claude, do: opts.settings, else: Hub.Setup.Codex.config_path(opts)

    {record, note} =
      Hub.Setup.Allow.trusted(harness, Hub.Setup.record(opts.data_dir)[key], default)

    file = (record && record["file"]) || default
    read = with nil <- Hub.Setup.Hooks.link_problem(file), do: Hub.Setup.Hooks.read(file)
    {status, found, fix} = Hub.Setup.Allow.doctor(harness, file, read, record, opts.command)
    found = if note, do: "#{found}; #{Hub.Setup.Allow.doctor_note(note)}", else: found
    check(id, status, found, fix)
  end

  defp amp(%{amp: nil}),
    do: [check("amp", :skipped, "not found: no ~/.config/amp, no `amp` on PATH", nil)]

  defp amp(opts) do
    [check("amp", :ok, "found: #{opts.amp}", nil)] ++
      links(opts, "amp", Path.join(opts.home, ".config/amp/plugins")) ++ [amp_mcp(opts)]
  end

  # Amp's `hub` MCP entry (`Hub.Setup.Amp`), as `claude.mcp` for Claude Code: setup never
  # writes it, it prints the `amp mcp add` line, so that line is the fix
  defp amp_mcp(opts) do
    file = opts.amp_settings
    add = Hub.Setup.Amp.add_line(opts.client)

    case Hub.Setup.Amp.status(file, opts.client) do
      {:ok, :same} ->
        check("amp.mcp", :ok, "#{file}: the hub's MCP server, this install's client", nil)

      {:ok, :absent} ->
        check("amp.mcp", :warn, "#{file}: no MCP server named hub", add)

      {:ok, {:ours, command}} ->
        check(
          "amp.mcp",
          :warn,
          "#{file}: the hub's MCP server runs #{Hub.Setup.Amp.printable(command)}, not #{opts.client}",
          "#{Hub.Setup.Amp.remove_line()}, then #{add}"
        )

      {:ok, {:other, command}} ->
        check(
          "amp.mcp",
          :warn,
          "#{file}: a server named hub that setup did not print (#{Hub.Setup.Amp.printable(command)})",
          "look at it; #{Hub.Setup.Amp.remove_line()} takes it out"
        )

      {:error, why} ->
        check("amp.mcp", :warn, "#{file}: cannot be read (#{why})", nil)
    end
  end

  # None of the hub's parts is there: it was never set up for this harness, or was taken out
  # again (`--remove-…`). That is a choice, so one line says it, with the command; a part that
  # is missing beside others is a warning. Only for the harnesses a plain setup leaves alone.
  # A choice still recorded for it (`choices`, keys of `hub-setup.json`) is named: the setup may
  # have been lost, with a config file that was replaced. No warning: a table of Codex's taken
  # out by hand leaves its record too. A choice made for a file in another folder than `dir`
  # (another CODEX_HOME or XDG_CONFIG_HOME) says nothing about this one. Antigravity's are
  # recorded even when its folder is not there yet, and then nothing was set up.
  defp not_set_up(harness, found, add, opts, dir, choices) do
    record = Hub.Setup.record(opts.data_dir)

    left =
      if Enum.any?(choices, &chosen?(record[&1], dir)),
        do:
          "; hub-setup.json still records a choice for it, so an earlier setup may be lost" <>
            if(harness == "antigravity", do: ", or ran before #{dir} was there", else: "")

    [
      check(
        harness,
        :skipped,
        "found: #{found}; the hub is not set up for it (#{add} does that)#{left}",
        nil
      )
    ]
  end

  defp chosen?(%{"file" => file}, dir) when is_binary(file) and file != "",
    do: Path.dirname(file) == dir

  defp chosen?(choice, _dir), do: choice not in [nil, false]

  defp opencode(opts) do
    dir = opts.opencode_config
    add = "#{opts.command} --opencode"

    if File.dir?(dir) or opts[:opencode_exe] != nil do
      found = if File.dir?(dir), do: dir, else: "`opencode` on PATH"
      server = Hub.Setup.OpenCode.status(opts)

      install =
        Map.merge(opts, %{
          opencode: :add,
          opencode_server: Hub.Setup.OpenCode.installed?(server)
        })

      checks =
        case server do
          {:ok, file, _, config, state} ->
            mcp =
              case state do
                :same ->
                  check("opencode.mcp", :ok, "#{file}: mcp.hub runs this install's client", nil)

                :no_timeout ->
                  check(
                    "opencode.mcp",
                    :warn,
                    "#{file}: mcp.hub without timeout (OpenCode 1.17 cuts a wait at 60 s; 2.x defaults to 12 hours)",
                    add
                  )

                :absent ->
                  check("opencode.mcp", :warn, "#{file}: no mcp.hub", add)
              end

            [mcp, opencode_allow(opts, file, config)]

          {:error, why} ->
            [
              check(
                "opencode.mcp",
                :warn,
                why,
                "check the global OpenCode config before running #{add}"
              )
            ]
        end

      folders = [Path.join(dir, "plugins"), Path.join(dir, "skills")]

      if match?({:ok, _, _, _, :absent}, server) and none_linked?(install, folders) and
           Hub.Setup.OpenCode.present(elem(server, 3)) == [],
         do: not_set_up("opencode", found, add, opts, dir, ["opencode_allow"]),
         else:
           [check("opencode", :ok, "found: #{found}", nil)] ++
             Enum.flat_map(folders, &links(install, "opencode", &1)) ++ checks
    else
      [check("opencode", :skipped, "not found: no #{dir}, no `opencode` on PATH", nil)]
    end
  end

  defp opencode_allow(opts, file, config) do
    {record, note} =
      Hub.Setup.Allow.trusted(:opencode, Hub.Setup.record(opts.data_dir)["opencode_allow"], file)

    present = Hub.Setup.OpenCode.present(config)
    rules = if present == [], do: "none", else: Enum.join(present, ", ")
    found = "#{file}: exact hub allows in permission: #{rules}"
    found = if note, do: found <> "; " <> Hub.Setup.Allow.doctor_note(note), else: found
    missing = if record, do: record["wrote"] -- present, else: []

    found =
      if missing == [],
        do: found,
        else: found <> "; changed or removed by hand: #{Enum.join(missing, ", ")}"

    case Hub.Setup.OpenCode.protected(config, Hub.Setup.Allow.opencode_rules(:all) -- present) do
      {:ok, []} ->
        check("opencode.allow", :ok, found, nil)

      {:ok, skipped} ->
        check(
          "opencode.allow",
          :ok,
          found <> "; existing rules left alone: #{Enum.join(skipped, ", ")}",
          nil
        )

      {:error, why} ->
        check("opencode.allow", :warn, "#{file}: #{why}", nil)
    end
  end

  defp codex(opts) do
    case Hub.Setup.Codex.plan(Map.put(opts, :codex, nil)) do
      :none ->
        hint = if opts.codex_exe, do: " (`codex` is on PATH: run it once)", else: ""
        [check("codex", :skipped, "not found: no #{opts.codex_home}#{hint}", nil)]

      {:status, config, hooks} ->
        allow = allow_check("codex.allow", :codex, opts)

        if config == {:ok, :absent} and hooks == {:ok, []} and allow.status != :warn,
          do:
            not_set_up(
              "codex",
              opts.codex_home,
              "#{opts.command} --codex",
              opts,
              Path.dirname(Hub.Setup.Codex.config_path(opts)),
              ["codex_allow"]
            ),
          else:
            [
              check("codex", :ok, "found: #{opts.codex_home}", nil),
              codex_config(opts, config),
              codex_hooks(opts, hooks),
              allow
            ] ++ codex_trust(opts, hooks)
    end
  end

  defp codex_config(opts, config) do
    file = Hub.Setup.Codex.config_path(opts)
    add = "#{opts.command} --codex"

    case config do
      {:ok, {:same, _}} ->
        check("codex.mcp", :ok, "#{file}: [mcp_servers.hub] runs this install's client", nil)

      {:ok, :absent} ->
        check("codex.mcp", :warn, "#{file}: no [mcp_servers.hub]", add)

      {:ok, :no_timeout} ->
        check(
          "codex.mcp",
          :warn,
          "#{file}: [mcp_servers.hub] of an earlier setup, without tool_timeout_sec (Codex cuts a wait at 300 s, before 0.141 at 120 s or 60 s)",
          add
        )

      {:ok, {:older, what}} ->
        check(
          "codex.mcp",
          :warn,
          "#{file}: an older table of the hub's (#{what}): `#{add}` updates it",
          add
        )

      {:ok, {:other, _}} ->
        check(
          "codex.mcp",
          :warn,
          "#{file}: an [mcp_servers.hub] that is not this install's",
          "edit it, or #{opts.command} --remove-codex and then #{add}"
        )

      {:error, why} ->
        check("codex.mcp", :warn, "#{file}: cannot be read (#{why})", nil)
    end
  end

  defp codex_hooks(opts, hooks) do
    file = Hub.Setup.Codex.hooks_path(opts)

    case hooks do
      {:problem, _events, {status, found, fix}} ->
        check("codex.hooks", status, found, fix)

      {:ok, events} ->
        hook_events(
          "codex.hooks",
          file,
          events,
          Hub.Setup.Hooks.events(:codex),
          "#{opts.command} --codex"
        ) ||
          check("codex.hooks", :ok, "#{file}: hub hooks on #{Enum.join(events, ", ")}", nil)

      {:error, why} ->
        check("codex.hooks", :warn, "#{file}: cannot be read (#{why})", nil)
    end
  end

  # Whether Codex trusts the hub's hooks: its own record in config.toml (`Hub.Setup.CodexTrust`).
  # Codex skips an untrusted hook without a word, so a hook that is there may do nothing.
  defp codex_trust(_opts, {:ok, []}), do: []
  defp codex_trust(_opts, {:error, _}), do: []

  defp codex_trust(opts, {:problem, events, _problem}), do: codex_trust(opts, {:ok, events})

  defp codex_trust(opts, {:ok, _events}) do
    config = Hub.Setup.Codex.config_path(opts)
    hooks = Hub.Setup.Codex.hooks_path(opts)

    trust =
      "in Codex: /hooks, then t on the hub's hooks (or t on the events page for all that need review)"

    with {:ok, hooks_text} <- Hub.Setup.Hooks.read(hooks),
         {:ok, config_text} <- Hub.Setup.Hooks.read(config),
         {:ok, list} <- Hub.Setup.CodexTrust.status(hooks, hooks_text, config_text) do
      by = Enum.group_by(list, &elem(&1, 1), &elem(&1, 0))
      names = fn status -> by |> Map.get(status, []) |> Enum.uniq() |> Enum.join(", ") end

      cond do
        list == [] ->
          []

        Map.keys(by) == [:trusted] ->
          [
            check(
              "codex.trust",
              :ok,
              "#{config}: Codex trusts the hub's hooks (#{names.(:trusted)})",
              nil
            )
          ]

        Map.has_key?(by, :untrusted) or Map.has_key?(by, :changed) ->
          what =
            [
              if(by[:untrusted], do: "not trusted: #{names.(:untrusted)}"),
              if(by[:changed], do: "changed since trusted: #{names.(:changed)}"),
              if(by[:disabled], do: "turned off: #{names.(:disabled)}")
            ]
            |> Enum.reject(&is_nil/1)
            |> Enum.join("; ")

          [
            check(
              "codex.trust",
              :warn,
              "#{config}: hub hooks #{what}; Codex skips them without a word",
              trust
            )
          ]

        Map.has_key?(by, :disabled) ->
          [
            check(
              "codex.trust",
              :warn,
              "#{config}: hub hooks turned off in Codex: #{names.(:disabled)}",
              "in Codex: /hooks, then space on the hub's hooks to turn them on"
            )
          ]

        true ->
          [
            check(
              "codex.trust",
              :skipped,
              "#{config}: cannot tell whether Codex trusts the hub's hooks (#{names.(:unknown)}: a hook this check cannot hash)",
              "if they do nothing: #{trust}"
            )
          ]
      end
    else
      {:error, why} ->
        [
          check(
            "codex.trust",
            :skipped,
            "#{config}: cannot tell whether Codex trusts the hub's hooks (#{why})",
            "if they do nothing: #{trust}"
          )
        ]
    end
  end

  # -- the sessions online now ---------------------------------------------------------------

  defp sessions(opts) do
    case query(opts.socket, @hub_ms, "online") do
      {:ok, %{"type" => "online_list", "names" => names}} when is_list(names) ->
        names =
          for %{"name" => n} = row when is_binary(n) <- names,
              do: Map.new(row, fn {k, v} -> {k, count_field(k, v)} end)

        per_harness(names) ++
          mail_checks(names) ++ agy_sessions(opts, names) ++ old_clients(opts, names)

      {:ok, %{"type" => "rejected", "reason" => reason}} when reason != "hello or attach first" ->
        [check("sessions", :skipped, "the hub refused the question: #{reason}", nil)]

      {:ok, %{"type" => "rejected"}} ->
        [
          check(
            "sessions",
            :skipped,
            "this hub does not know the question (a build older than this install's)",
            nil
          )
        ]

      {:ok, _} ->
        [check("sessions", :skipped, "an answer that is not the hub's", nil)]

      {:error, _} ->
        [check("sessions", :skipped, "not known without an answer from the hub", nil)]
    end
  end

  # a count from the hub's answer: a whole number not below 0, else 0
  @counts ~w(sessions listening agy agy_listen shared)
  defp count_field(k, v) when k in @counts, do: if(is_integer(v) and v >= 0, do: v, else: 0)
  defp count_field(_k, v), do: v

  defp mail_checks(names) do
    for %{"name" => name, "mail" => state} when state in ["delayed", "idle"] <- names do
      case state do
        "delayed" ->
          check(
            "sessions.delayed.#{name}",
            :warn,
            "#{name} is listening, but mail has waited more than 10 minutes",
            "check its inbox and wake cap before restarting the listener"
          )

        "idle" ->
          check(
            "sessions.idle.#{name}",
            :warn,
            "#{name} is online and idle with nothing listening",
            "check its inbox or start a listener there if it should receive requests"
          )
      end
    end
  end

  # one line per harness: its names online, their sessions, and how many listen
  defp per_harness([]), do: [check("sessions", :ok, "no session is online", nil)]

  defp per_harness(names) do
    names
    |> Enum.group_by(&harness_id(&1["harness"]))
    |> Enum.sort()
    |> Enum.flat_map(fn {harness, rows} ->
      count = fn key -> rows |> Enum.map(&(&1[key] || 0)) |> Enum.sum() end

      found =
        if harness == "antigravity",
          do:
            "#{length(rows)} name(s) online, #{count.("agy")} agy session(s), " <>
              "#{count.("agy_listen")} of them offering `listen`",
          else:
            "#{length(rows)} name(s) online, #{count.("sessions")} session(s), " <>
              "#{count.("listening")} listening"

      {found, fix} = first_message(harness, rows, found)
      [check("sessions.#{harness}", :ok, found, fix)] ++ shared_line(harness, rows)
    end)
  end

  # A `codex --no-daemon` is online from its start (its MCP server), but its session number
  # comes with its hooks at the first message typed there: until then it has no session, so
  # no push. Said in the Codex line, with what to do. A name under the shared server has its
  # own line (`shared_line/2`).
  defp first_message("codex", rows, found) do
    # a row without the `shared` count cannot tell such a name from one under Codex's shared
    # server: no note then
    waiting = Enum.filter(rows, &(&1["shared"] == 0 and (&1["sessions"] || 0) == 0))

    case waiting do
      [] ->
        {found, nil}

      _ ->
        {found <>
           "; #{length(waiting)} of these name(s) have no session yet (#{listed(waiting)}): " <>
           "a Codex session states its session at the first message typed in it, and gets push " <>
           "only from then on",
         "type one message in that Codex session (its hooks must be trusted: see codex.trust)"}
    end
  end

  defp first_message(_harness, _rows, found), do: {found, nil}

  # at most 5 names, then how many more
  defp listed(rows) do
    {shown, more} = rows |> Enum.map(& &1["name"]) |> Enum.split(5)
    Enum.join(shown, ", ") <> if(more == [], do: "", else: " and #{length(more)} more")
  end

  # Connections whose client build is not this install's (older, as after an upgrade, or
  # another install's): an MCP server keeps the client it started with until its session
  # restarts, a listener until it ends (a Claude Code listener at its next delivery or its
  # session's next start). Right after an upgrade nothing else shows it. Only names and
  # harnesses are said, never a build, argument or environment value from the hub.
  defp old_clients(%{build: mine}, names) when is_binary(mine) do
    old =
      for row <- names,
          clients = List.wrap(row["clients"]),
          roles =
            for(
              %{} = c <- clients,
              c["client"] != mine,
              uniq: true,
              do: role(c["role"])
            ),
          roles != [],
          do: {harness_id(row["harness"]), row["name"], Enum.sort(roles)}

    if old == [] do
      []
    else
      by_harness = Enum.group_by(old, &elem(&1, 0), &Tuple.delete_at(&1, 0))

      found =
        "#{length(old)} name(s) run a hub client other than this install's (#{mine}): " <>
          Enum.map_join(Enum.sort(by_harness), "; ", fn {harness, rows} ->
            {shown, more} = Enum.split(rows, 8)

            "#{harness}: " <>
              Enum.map_join(shown, ", ", fn {name, roles} ->
                "#{name} (#{Enum.join(roles, ", ")})"
              end) <>
              if(more == [], do: "", else: " and #{length(more)} more")
          end)

      fix = by_harness |> Map.keys() |> Enum.sort() |> Enum.map_join("; ", &restart_for/1)

      # a command attached under a session's name has that session's harness: no restart for
      # it (a `cli` one is said by restart_for/1)
      fix =
        if Enum.any?(old, fn {harness, _, roles} -> harness != "cli" and "command" in roles end),
          do: fix <> "; a `hub` command (\"command\") needs nothing: it ends by itself",
          else: fix

      [check("sessions.clients", :warn, found, fix)]
    end
  end

  defp old_clients(_opts, _names), do: []

  defp role("mcp"), do: "MCP server"
  defp role("listener"), do: "listener"
  defp role(_), do: "command"

  defp restart_for("claude"),
    do:
      "Claude Code: a listener takes the new client at its next delivery or when the session " <>
        "starts again; an MCP server only when the session restarts"

  defp restart_for("amp"), do: "Amp: restart Amp (its listener and MCP server start with it)"

  defp restart_for("opencode"),
    do: "OpenCode: restart OpenCode to reload the plugin and MCP server"

  defp restart_for("codex"),
    do: "Codex: restart the session (its MCP server and its push start with it)"

  defp restart_for("antigravity"), do: "Antigravity: restart the agy session"
  defp restart_for("cli"), do: "cli: a `hub` command of an older install, gone when it ends"
  defp restart_for(harness), do: "#{harness}: restart the session"

  # Names held by MCP servers under Codex's shared background server (`codex app-server`), as
  # their attaches said (an older hub or client sends no count: no line): such a name has
  # no session of its own and no push, so nothing there listens and nothing wakes it.
  defp shared_line(harness, rows) do
    # a name that also has a session of its own is reached by that session
    shared = Enum.filter(rows, &((&1["shared"] || 0) > 0 and (&1["sessions"] || 0) == 0))

    if shared == [] do
      []
    else
      [
        check(
          "sessions.#{harness}.shared",
          :ok,
          "#{length(shared)} of these name(s) belong to a plain `codex` under its shared " <>
            "background server: on the hub under the thread's folder name, with no push, so " <>
            "nothing wakes such a session; it reads its mail only when it looks at its inbox",
          "for a session that is woken: start it as `codex --no-daemon` (its own name, and push once its hooks are trusted)"
        )
      ]
    end
  end

  # a harness as the hub has it, kept to a plain word for the check's id
  defp harness_id(h) when is_binary(h) do
    if h =~ ~r/\A[a-z0-9_-]{1,32}\z/, do: h, else: "other"
  end

  defp harness_id(_), do: "none"

  # Open agy sessions whose server does not offer `listen` while this install's hook tells their
  # conversations to call it: started before `hub.setup --antigravity --listen`.
  defp agy_sessions(opts, names) do
    hook = if File.dir?(opts.antigravity_config), do: antigravity_state(opts, :hook)
    agy = Enum.filter(names, &(&1["harness"] == "antigravity" and (&1["agy"] || 0) > 0))

    cond do
      hook not in [nil, :absent] and not match?({:error, _}, hook) and hook_listen(hook) and
          agy != [] ->
        case Enum.filter(agy, &(&1["agy_listen"] < &1["agy"])) do
          [] ->
            [
              check(
                "antigravity.sessions",
                :ok,
                "every open agy session's server offers `listen`",
                nil
              )
            ]

          stale ->
            listed =
              Enum.map_join(stale, ", ", fn r ->
                if r["agy"] > 1,
                  do: "#{r["name"]} (#{r["agy"] - r["agy_listen"]} of #{r["agy"]})",
                  else: r["name"]
              end)

            [
              check(
                "antigravity.sessions",
                :warn,
                "the hook tells a conversation to call `listen`, which the server of these " <>
                  "open agy sessions does not offer (started before listening was set up): " <>
                  listed,
                restart_fix(opts, length(stale) == 1 and hd(stale)["agy"] == 1)
              )
            ]
        end

      true ->
        []
    end
  end

  # A restarted agy starts the server its mcp_config.json entry names: while that entry lacks
  # `--listen` (`antigravity.listen` is not ok), a restart alone gives the same server again.
  defp restart_fix(opts, one?) do
    restart = if one?, do: "restart that agy session", else: "restart those agy sessions"
    mcp = antigravity_state(opts, :mcp)

    cond do
      # it listens, with a limit that cuts the call that waits
      match?({:listen_timeout, _}, mcp) ->
        "first set its timeoutSeconds back to -1 (the fix of antigravity.mcp), then #{restart}"

      (match?({:same, _}, mcp) or match?({:other, _}, mcp)) and server_listen(mcp) ->
        restart

      true ->
        "first give the server entry `listen` (the fix of antigravity.listen), then #{restart}"
    end
  end

  defp antigravity(opts) do
    config = opts.antigravity_config

    if File.dir?(config) do
      sign = if opts.agy_exe, do: "#{config}, `agy` on PATH", else: config
      mcp = antigravity_state(opts, :mcp)
      hook = antigravity_state(opts, :hook)
      skills = Path.join(config, "skills")

      if {mcp, hook} == {:absent, :absent} and none_linked?(opts, [skills]),
        do:
          not_set_up("antigravity", sign, "#{opts.command} --antigravity", opts, config, [
            "antigravity_listen",
            "allow_tools"
          ]),
        else:
          [check("antigravity", :ok, "found: #{sign}", nil)] ++
            links(opts, "antigravity", skills) ++
            [
              entry_check(
                "antigravity.mcp",
                Hub.Setup.Antigravity.mcp_path(opts),
                "mcpServers.hub",
                mcp,
                opts
              ),
              entry_check(
                "antigravity.hook",
                Hub.Setup.Antigravity.hooks_path(opts),
                "the hook hub",
                hook,
                opts
              )
            ] ++ listen_check(opts, mcp, hook)
    else
      hint = if opts.agy_exe, do: " (`agy` is on PATH: run it once)", else: ""
      [check("antigravity", :skipped, "not found: no #{config}#{hint}", nil)]
    end
  end

  # The entry against both of setup's shapes: {:same, listen?}, :no_timeout (the server entry
  # of an earlier setup, without --listen), {:bad_timeout, entry} (that one with a limit that is
  # none), {:listen_timeout, entry} (the one with --listen and a limit that is not -1), :absent,
  # {:other, entry} or {:error, why}
  defp antigravity_state(opts, which) do
    states =
      for listen <- [true, false] do
        {:status, mcp, hook} =
          Hub.Setup.Antigravity.plan(
            Map.merge(opts, %{antigravity: nil, antigravity_listen: listen})
          )

        {listen, if(which == :mcp, do: mcp, else: hook)}
      end

    known? = fn {_, state} ->
      state in [{:ok, :same}, {:ok, :no_timeout}] or
        match?({:ok, {limit, _}} when limit in [:bad_timeout, :listen_timeout], state)
    end

    case Enum.find(states, known?) do
      {_, {:ok, :no_timeout}} ->
        :no_timeout

      {_, {:ok, {limit, entry}}} ->
        {limit, entry}

      {listen, _} ->
        {:same, listen}

      nil ->
        case states do
          [{_, {:ok, :absent}} | _] -> :absent
          [{_, {:ok, {:other, entry}}} | _] -> {:other, entry}
          [{_, {:error, why}} | _] -> {:error, why}
        end
    end
  end

  defp entry_check(id, file, what, state, opts) do
    add = "#{opts.command} --antigravity"

    case state do
      {:same, listen} ->
        check(
          id,
          :ok,
          "#{file}: #{what}, this install's client#{if listen, do: ", with --listen", else: ""}",
          nil
        )

      :no_timeout ->
        check(
          id,
          :warn,
          "#{file}: #{what} of an earlier setup, without timeoutSeconds or with 0 (Antigravity cuts a wait at 180 s)",
          "#{add}, then restart open agy sessions"
        )

      {:bad_timeout, _} ->
        check(
          id,
          :warn,
          "#{file}: the timeoutSeconds of #{what} is not a whole number above 0 (or -1, no limit)",
          "take that line out, then #{add}, and restart open agy sessions"
        )

      {:listen_timeout, entry} ->
        check(
          id,
          :warn,
          "#{file}: #{what}, this install's client with --listen: its timeoutSeconds is " <>
            "#{Hub.Setup.Antigravity.limit_text(entry)}, not -1 (Antigravity cuts the call that waits)",
          "#{add} --listen, then restart open agy sessions"
        )

      :absent ->
        check(id, :warn, "#{file}: no #{what}", add)

      {:other, entry} ->
        check(
          id,
          :warn,
          "#{file}: #{what} #{entry_other(id, entry, opts)}",
          "edit or take out #{what} in #{file}, then #{add}"
        )

      {:error, why} ->
        check(id, :warn, "#{file}: cannot be read (#{why})", nil)
    end
  end

  # an entry setup did not write: another client's, or this install's with something changed
  defp entry_other(id, entry, opts) do
    case {changed(id, entry, opts.client), commands(entry)} do
      {[_ | _] = keys, _} ->
        "runs this install's client, but differs from what setup writes in: #{Enum.join(keys, ", ")}"

      {_, [command | _]} ->
        "is not this install's (it runs #{command})"

      {_, []} ->
        "is not this install's (no command)"
    end
  end

  # The keys in which an entry that runs `client` differs from the form it is nearest to (with
  # or without --listen); nil for another client's. Names only: a value can hold a secret.
  defp changed("antigravity.mcp", entry, client) do
    listen = server_listen({:other, entry})

    if commands(entry) == [client] do
      keys = differing(entry, Hub.Setup.Antigravity.server(client, listen))
      own = entry["timeoutSeconds"]
      # without --listen, a limit of the user's own is theirs to set
      own? = not listen and is_integer(own) and (own > 0 or own == -1)
      if own?, do: keys -- ["timeoutSeconds"], else: keys
    end
  end

  defp changed("antigravity.hook", entry, client) do
    command = Hub.Setup.Hooks.command(client, :antigravity)
    commands = commands(entry)

    if commands != [] and Enum.all?(commands, &(&1 in [command, command <> " --listen"])),
      do: differing(entry, Hub.Setup.Antigravity.hook(client, hook_listen({:other, entry})))
  end

  defp differing(entry, ours) do
    [entry, ours] = for e <- [entry, ours], do: e |> Jason.encode!() |> Jason.decode!()
    keys = Enum.uniq(Map.keys(entry) ++ Map.keys(ours))
    keys |> Enum.filter(&(Map.fetch(entry, &1) != Map.fetch(ours, &1))) |> Enum.sort()
  end

  # the commands of a server entry or of a hook entry (each event's handlers)
  defp commands(entry) do
    case entry do
      %Jason.OrderedObject{} = obj ->
        if is_binary(obj["command"]) do
          [obj["command"]]
        else
          for {_event, handlers} <- obj.values,
              h <- List.wrap(handlers),
              match?(%Jason.OrderedObject{}, h),
              is_binary(h["command"]),
              do: h["command"]
        end

      _ ->
        []
    end
  end

  defp listen_check(_opts, mcp, hook) when mcp in [:absent] or hook in [:absent], do: []
  defp listen_check(_opts, {:error, _}, _hook), do: []
  defp listen_check(_opts, _mcp, {:error, _}), do: []

  defp listen_check(opts, mcp, hook) do
    server = server_listen(mcp)
    hooked = hook_listen(hook)
    file = Hub.Setup.Antigravity.mcp_path(opts)
    recorded = Hub.Setup.record(opts.data_dir)["antigravity_listen"] == true
    # setup refuses an entry it did not write: those are mended by hand first
    on =
      if match?({state, _} when state in [:other, :bad_timeout], mcp) or match?({:other, _}, hook),
        do:
          "mend the hub entries named above by hand, then #{opts.command} --antigravity --listen",
        else: "#{opts.command} --antigravity --listen, then restart open agy sessions"

    found =
      cond do
        hooked and not server ->
          check(
            "antigravity.listen",
            :fail,
            "the hook tells a conversation to call `listen`, which the server does not offer",
            "#{on} (or --no-listen)"
          )

        server and not hooked ->
          check(
            "antigravity.listen",
            :warn,
            "the server offers `listen`, but the hook never tells a conversation to call it",
            on
          )

        server and not listen_settings?(mcp) ->
          check(
            "antigravity.listen",
            :warn,
            "#{file}: --listen without timeoutSeconds -1 and `listen` in the background (a waiting listen is cut, or holds the turn)",
            on
          )

        server != recorded ->
          check(
            "antigravity.listen",
            :warn,
            "setup recorded listening #{on_off(recorded)}; the files have it #{on_off(server)}",
            "#{opts.command} --antigravity --listen or --no-listen, as you want it"
          )

        true ->
          check(
            "antigravity.listen",
            :ok,
            "the server and the hook agree: listening #{on_off(server)}",
            nil
          )
      end

    [found]
  end

  defp on_off(true), do: "on"
  defp on_off(false), do: "off"

  defp server_listen({:same, listen}), do: listen
  defp server_listen(:no_timeout), do: false
  defp server_listen({:bad_timeout, _}), do: false
  defp server_listen({:listen_timeout, _}), do: true
  defp server_listen({:other, entry}), do: "--listen" in List.wrap(entry["args"])

  defp hook_listen({:same, listen}), do: listen

  defp hook_listen({:other, entry}),
    do: Enum.any?(commands(entry), &String.ends_with?(&1, " --listen"))

  # {:listen_timeout, _}: named with the entry itself
  defp listen_settings?({state, _}) when state in [:same, :listen_timeout], do: true

  defp listen_settings?({:other, entry}) do
    background =
      case entry["tools"] do
        %Jason.OrderedObject{} = tools ->
          match?(%Jason.OrderedObject{}, tools["listen"]) and
            tools["listen"]["background"] == "always"

        _ ->
          false
      end

    entry["timeoutSeconds"] == -1 and background
  end

  # the skill and plugin destinations under `dir`, as setup sees them
  defp links(opts, harness, dir),
    do:
      for({name, step} <- link_steps(opts, dir), do: link_check("#{harness}.#{name}", step, opts))

  # nothing at any of the places setup would link to in `dirs`
  defp none_linked?(opts, dirs),
    do:
      dirs
      |> Enum.flat_map(&link_steps(opts, &1))
      |> Enum.all?(&match?({_, {:make, _, _, _}}, &1))

  defp link_steps(opts, dir) do
    for {name, step} <- Hub.Setup.link_states(Map.put(opts, :antigravity, :add)),
        Path.dirname(step_dest(step)) == dir,
        do: {name, step}
  end

  defp dangling?(path), do: link?(path) and File.stat(path) == {:error, :enoent}
  defp link?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp step_dest({:right, dest, _}), do: dest
  defp step_dest({:make, _, dest, _}), do: dest
  defp step_dest({:replace, _, dest, _, _}), do: dest
  defp step_dest({:refuse, dest, _}), do: dest
  defp step_dest({:unchecked, dest, _}), do: dest

  defp link_check(id, step, opts) do
    # a plain run does not install the optional links
    setup =
      case id do
        "antigravity." <> _ -> "#{opts.command} --antigravity"
        "opencode." <> _ -> "#{opts.command} --opencode"
        _ -> opts.command
      end

    case step do
      {:right, dest, _} when id == "opencode.plugin" ->
        check(id, :ok, "#{dest}: this install's plugin; loading not checked", nil)

      {:right, dest, _} ->
        check(id, :ok, "#{dest}: this install's", nil)

      {:make, _, dest, _} ->
        fix =
          if id == "opencode.plugin" and opts[:opencode_server] == true,
            do:
              "#{setup} to restore it, or #{opts.command} --remove-opencode to remove the server",
            else: setup

        check(id, :warn, "#{dest}: missing", fix)

      {:replace, mode, dest, _, what} ->
        found =
          cond do
            String.starts_with?(what, "a copy") -> "an outdated copy"
            dangling?(dest) -> "#{what}, which is not there (a dangling link)"
            true -> "#{what}: another install's"
          end

        fix = if mode == :copy, do: "#{setup} --copy", else: setup
        check(id, :warn, "#{dest}: #{found}", fix)

      {:refuse, dest, what} ->
        found =
          if dangling?(dest),
            do: "#{what}, which is not there (a dangling link setup did not make)",
            else: "#{what}, not made by setup"

        check(id, :warn, "#{dest}: #{found}", "move it away, then #{setup} (or #{setup} --force)")

      {:unchecked, dest, why} ->
        check(id, :warn, "#{dest}: #{why}", nil)
    end
  end
end
