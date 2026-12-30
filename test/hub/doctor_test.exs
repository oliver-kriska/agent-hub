defmodule Hub.DoctorTest do
  # Every case runs on a throwaway home, data folder and fake release under tmp_dir; the one
  # that asks a hub asks the test hub. Nothing reads the real home: every harness file is named
  # here, whatever CLAUDE_CONFIG_DIR or CODEX_HOME say.
  use Hub.DataCase, async: false

  @moduletag :tmp_dir
  @client "/prefix/bin/hub"

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    data = Path.join(tmp, "data")
    work = Path.join(home, "work")
    Enum.each([home, data, work], &File.mkdir_p!/1)

    %{
      home: home,
      data: data,
      work: work,
      rel: release(Path.join(tmp, "Cellar/agent-hub/2/libexec"))
    }
  end

  defp release(root) do
    for {path, body} <- [
          {"bin/hubd", ""},
          {"bin/hub", ""},
          {"releases/start_erl.data", "17 v2"},
          {"skills/hub/SKILL.md", "skill"},
          {"opencode/hub-inbox.ts", "OpenCode plugin\n"},
          {"amp/hub-inbox.ts", "plugin\n"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), body)
    end

    root
  end

  defp opts(ctx, extra \\ %{}) do
    %{
      home: ctx.home,
      kind: :release,
      root: ctx.rel,
      link_root: ctx.rel,
      stable?: true,
      client: @client,
      mode: :link,
      force: false,
      dry_run: true,
      command: "hubctl hub.setup",
      data_dir: ctx.data,
      settings: Path.join(ctx.home, ".claude/settings.json"),
      # the throwaway home's, whatever AMP_SETTINGS_FILE holds in the shell that runs the tests
      amp_settings: Path.join(ctx.home, ".config/amp/settings.json"),
      codex_home: Path.join(ctx.home, ".codex"),
      antigravity_config: Hub.Setup.Antigravity.config_dir(ctx.home),
      antigravity_cli: Hub.Setup.Antigravity.cli_dir(ctx.home),
      # Claude Code found, whatever this machine has
      claude_code: "~/.claude",
      amp: nil,
      claude: nil,
      # never read from a claude here
      claude_version: "2.1.400 (Claude Code)",
      claude_json: Path.join(ctx.home, ".claude.json"),
      socket: Path.join(ctx.data, "hub.sock"),
      dir: ctx.work,
      hub_listen: nil,
      uid: File.stat!(ctx.home).uid,
      build: "agent-hub 2 (commit abc)",
      start: "`hubd start`",
      codex_exe: nil,
      agy_exe: nil,
      # no process of this machine
      processes: fn -> {:ok, ""} end
    }
    |> Map.merge(extra)
    |> Hub.Setup.defaults()
  end

  defp stamp(path), do: File.lstat!(path, time: :local).mtime

  defp date({{y, mo, d}, {h, mi, _}}),
    do: :io_lib.format("~4..0B-~2..0B-~2..0B ~2..0B:~2..0B", [y, mo, d, h, mi]) |> to_string()

  defp data_lines(checks), do: Enum.filter(checks, &String.starts_with?(&1.id, "data."))

  defp by_id(checks, id),
    do:
      Enum.find(checks, &(&1.id == id)) ||
        flunk("no check #{id}; there are: #{Enum.map_join(checks, ", ", & &1.id)}")

  defp rearm_check(opts), do: Enum.find(Hub.Doctor.checks(opts), &(&1.id == "claude.rearm"))

  defp write!(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  test "nothing installed, no hub: the hub fails, every harness is skipped", ctx do
    checks = Hub.Doctor.checks(opts(ctx))

    assert %{status: :fail, fix: "start the hub: `hubd start`"} = by_id(checks, "hub.socket")
    assert %{status: :fail} = by_id(checks, "hub.answers")
    assert %{status: :skipped} = by_id(checks, "hub.build")
    assert %{status: :skipped} = by_id(checks, "hub.open_files")
    assert %{status: :skipped} = by_id(checks, "hub.programs")
    refute Enum.any?(checks, &(&1.id == "hub.session"))

    for harness <- ~w(claude amp codex opencode antigravity),
        do: assert(%{status: :skipped} = by_id(checks, harness))

    assert Hub.Doctor.exit_status(checks) == 1
    # the home as ~, nowhere the throwaway home's own path
    refute Enum.any?(checks, &String.contains?(&1.found <> (&1.fix || ""), ctx.home))
  end

  test "OpenCode checks the config, inbox plugin and skill without running the harness", ctx do
    o = opts(ctx, %{opencode_exe: "/unused/opencode"})
    dir = o.opencode_config
    # nothing of the hub's there: one line, no warning
    not_set_up!(o, "opencode", "--opencode")

    refute File.exists?(dir)
    path = Path.join(dir, "opencode.jsonc")
    write!(path, "// OpenCode\n{\"permission\":{\"hub_answer\":\"deny\"},}\n")

    ExUnit.CaptureIO.capture_io(fn ->
      Hub.Setup.run(%{o | opencode: :add, opencode_allow: :reply, dry_run: false})
    end)

    checks = Hub.Doctor.checks(o)

    for id <- ~w(opencode opencode.plugin opencode.skill opencode.mcp opencode.allow) do
      assert %{status: :ok} = by_id(checks, id)
    end

    assert by_id(checks, "opencode.allow").found =~ "hub_inbox"
    assert by_id(checks, "opencode.mcp").found =~ "~/.config/opencode/opencode.jsonc"
    assert by_id(checks, "opencode.plugin").found =~ "loading not checked"

    # taken out again: as before the setup, with the folder and the config still there
    held = Map.new([path, Path.join(ctx.data, "hub-setup.json")], &{&1, File.read!(&1)})

    links =
      for l <- ~w(plugins/hub-inbox.ts skills/hub),
          p = Path.join(dir, l),
          do: {p, File.read_link!(p)}

    ExUnit.CaptureIO.capture_io(fn ->
      Hub.Setup.run(%{o | opencode: :remove, dry_run: false})
    end)

    assert File.exists?(path)
    not_set_up!(o, "opencode", "--opencode")
    # one part left behind is named again, with the others that are missing
    [{plugin, target} | _] = links
    File.ln_s!(target, plugin)
    left = Hub.Doctor.checks(o)
    assert %{status: :ok} = by_id(left, "opencode.plugin")
    for id <- ~w(opencode.skill opencode.mcp), do: assert(%{status: :warn} = by_id(left, id))

    File.rm!(plugin)
    for {file, text} <- held, do: File.write!(file, text)
    for {link, target} <- links, do: File.ln_s!(target, link)
    assert %{status: :ok} = by_id(Hub.Doctor.checks(o), "opencode.skill")
    File.rm!(Path.join(dir, "plugins/hub-inbox.ts"))
    assert %{status: :warn, fix: fix} = by_id(Hub.Doctor.checks(o), "opencode.plugin")
    assert fix =~ "hubctl hub.setup --opencode"
    assert fix =~ "hubctl hub.setup --remove-opencode"

    # an entry of a setup before the timeout: still this install's server, with the fix
    config = File.read!(path)
    File.write!(path, Regex.replace(~r/,\s*"timeout": ?630000/, config, ""))
    refute File.read!(path) == config
    checks = Hub.Doctor.checks(o)

    assert %{status: :warn, fix: "hubctl hub.setup --opencode", found: found} =
             by_id(checks, "opencode.mcp")

    assert found =~
             "without timeout (OpenCode 1.17 cuts a wait at 60 s; 2.x defaults to 12 hours)"

    assert by_id(checks, "opencode.plugin").fix =~ "hubctl hub.setup --remove-opencode"

    other = ~s({"mcp":{"hub":{"type":"remote","url":"do-not-print"}}})
    File.write!(path, other)
    checks = Hub.Doctor.checks(o)
    assert %{status: :warn} = by_id(checks, "opencode.mcp")
    refute Hub.Doctor.text(checks) =~ "do-not-print"
    assert File.read!(path) == other
  end

  # one line for a harness that is there while nothing of the hub's is
  defp not_set_up!(opts, harness, flag) do
    checks = Hub.Doctor.checks(opts)
    assert %{status: :skipped, fix: nil, found: found} = by_id(checks, harness)

    assert String.ends_with?(
             found,
             "the hub is not set up for it (hubctl hub.setup #{flag} does that)"
           )

    assert for(%{id: id} <- checks, String.starts_with?(id, harness <> "."), do: id) == []
  end

  test "Codex and Antigravity with nothing of the hub's: one line each; with a part, the rest is named",
       ctx do
    config = Path.join(ctx.home, ".codex/config.toml")
    write!(config, "model = \"x\"\n")
    not_set_up!(opts(ctx), "codex", "--codex")
    write!(config, "[mcp_servers.hub]\ncommand = \"/other\"\n")
    checks = Hub.Doctor.checks(opts(ctx))
    assert %{status: :ok} = by_id(checks, "codex")
    for id <- ~w(codex.mcp codex.hooks), do: assert(%{status: :warn} = by_id(checks, id))

    dir = Hub.Setup.Antigravity.config_dir(ctx.home)
    write!(Path.join(dir, "mcp_config.json"), "")
    not_set_up!(opts(ctx), "antigravity", "--antigravity")

    # nothing there, with a choice an earlier setup recorded: said, no warning
    record = Path.join(ctx.data, "hub-setup.json")
    write!(config, "model = \"x\"\n")

    for {harness, choice} <- [
          {"codex", %{"codex_allow" => %{"tier" => "read"}}},
          {"antigravity", %{"antigravity_listen" => true}},
          {"antigravity", %{"allow_tools" => ["ask"]}},
          {"opencode", %{"opencode_allow" => %{"tier" => "read"}}}
        ] do
      write!(record, Jason.encode!(choice))
      checks = Hub.Doctor.checks(opts(ctx, %{opencode_exe: "/unused/opencode"}))
      said = for %{status: :skipped, found: f} = c <- checks, f =~ "still records", do: {c.id, f}
      assert [{^harness, found}] = said
      assert found =~ "hub-setup.json still records a choice for it"
      assert found =~ "may be lost"
      # setup records Antigravity's choices also before its folder is there
      assert found =~ "or ran before" == (harness == "antigravity")
    end

    # a choice for the files of another CODEX_HOME or XDG_CONFIG_HOME says nothing of these
    here = Path.join(opts(ctx).opencode_config, "opencode.jsonc")

    for {key, file, said?} <- [
          {"codex_allow", Path.join(ctx.tmp_dir, "other/config.toml"), false},
          {"opencode_allow", here, true},
          {"opencode_allow", Path.join(ctx.tmp_dir, "other/opencode.json"), false}
        ] do
      write!(record, Jason.encode!(%{key => %{"tier" => "read", "file" => file}}))
      checks = Hub.Doctor.checks(opts(ctx, %{opencode_exe: "/unused/opencode"}))
      assert Enum.any?(checks, &(&1.found =~ "still records")) == said?, "#{key} #{file}"
    end

    # for this very config.toml: as setup records it, the approvals count as taken out by hand,
    # and the hint is there; from a record without its tools, Codex's own line warns
    choice = %{"tier" => "read", "file" => config, "wrote" => Hub.Setup.Allow.tools(:read)}
    whole = Map.put(choice, "tools", Hub.Setup.Allow.tools(:read))
    write!(record, Jason.encode!(%{"codex_allow" => whole}))
    assert Enum.any?(Hub.Doctor.checks(opts(ctx)), &(&1.found =~ "still records"))

    write!(record, Jason.encode!(%{"codex_allow" => Map.delete(choice, "wrote")}))
    assert %{status: :warn} = by_id(Hub.Doctor.checks(opts(ctx)), "codex.allow")

    File.rm!(record)
    entry = %{"hub" => Hub.Setup.Antigravity.hook(@client, false)}
    write!(Path.join(dir, "hooks.json"), Jason.encode!(entry))
    checks = Hub.Doctor.checks(opts(ctx))
    assert %{status: :ok} = by_id(checks, "antigravity.hook")

    for id <- ~w(antigravity.mcp antigravity.skill),
        do: assert(%{status: :warn} = by_id(checks, id))
  end

  test "codex.mcp: an older table of the hub's, and the command that updates it", ctx do
    write!(
      Path.join(ctx.home, ".codex/config.toml"),
      "[mcp_servers.hub]\ncommand = \"#{@client}\"\nargs = [\"mcp\"]\n" <>
        "env_vars = [\"HUB_NAME\", \"HUB_SOCKET\", \"REX_BLOCK\", \"CODEX_HOME\"]\n"
    )

    earlier = [%{"args" => ["mcp"], "env_vars" => ~w(HUB_NAME HUB_SOCKET REX_BLOCK CODEX_HOME)}]
    checks = Hub.Doctor.checks(opts(ctx, %{codex_earlier: earlier}))
    assert %{status: :warn, found: found, fix: fix} = by_id(checks, "codex.mcp")
    assert found =~ "~/.codex/config.toml: an older table of the hub's (args"
    assert found =~ "`hubctl hub.setup --codex` updates it"
    assert fix == "hubctl hub.setup --codex"
  end

  test "codex.hooks: a gone client fails even when MCP points at this install", ctx do
    client = Path.join(ctx.tmp_dir, "current/bin/hub")
    gone = Path.join(ctx.tmp_dir, "gone tools/bin/hub")
    write!(client, "")
    config = Hub.Setup.CodexConfig.table(client)
    config_path = Path.join(ctx.home, ".codex/config.toml")
    hooks_path = Path.join(ctx.home, ".codex/hooks.json")
    write!(config_path, config)

    for events <- [nil, ["SessionStart"]] do
      {:ok, text, _} =
        Hub.Setup.Hooks.add(nil, Hub.Setup.Hooks.command(gone, :codex), :codex, events)

      write!(hooks_path, text)
      checks = Hub.Doctor.checks(opts(ctx, %{client: client}))
      assert %{status: :ok} = by_id(checks, "codex.mcp")
      assert %{status: :fail, found: found, fix: fix} = by_id(checks, "codex.hooks")
      assert found =~ "SessionStart runs #{gone}, which is not there"
      assert fix =~ "edit ~/.codex/hooks.json to run"
      assert fix =~ Hub.Setup.Hooks.command(client, :codex)
      assert fix =~ "review the changed hooks in /hooks"
      assert fix =~ "does not rewrite existing hook commands or grant trust"
      assert File.read!(config_path) == config
      assert File.read!(hooks_path) == text
    end
  end

  test "codex.hooks: another client warns, a same-file alias is ok, a dangling alias fails",
       ctx do
    client = Path.join(ctx.tmp_dir, "current/bin/hub")
    other = Path.join(ctx.tmp_dir, "other/bin/hub")
    same = Path.join(ctx.tmp_dir, "alias/bin/hub")
    dangling = Path.join(ctx.tmp_dir, "dangling/bin/hub")
    write!(client, "")
    write!(other, "")
    File.mkdir_p!(Path.dirname(same))
    File.mkdir_p!(Path.dirname(dangling))
    File.ln_s!(client, same)
    File.ln_s!(Path.join(ctx.tmp_dir, "removed/hub"), dangling)

    write!(Path.join(ctx.home, ".codex/config.toml"), Hub.Setup.CodexConfig.table(client))

    for {path, status, description} <- [
          {other, :warn, "another install's client"},
          {same, :ok, "hub hooks on SessionStart, UserPromptSubmit"},
          {dangling, :fail, "which is not there"}
        ] do
      {:ok, text, _} = Hub.Setup.Hooks.add(nil, Hub.Setup.Hooks.command(path, :codex), :codex)
      write!(Path.join(ctx.home, ".codex/hooks.json"), text)
      check = by_id(Hub.Doctor.checks(opts(ctx, %{client: client})), "codex.hooks")
      assert check.status == status
      assert check.found =~ description
    end
  end

  test "one line per harness for --allow-tools: no rule is ok; a tool a later release added warns",
       ctx do
    File.mkdir_p!(Path.join(ctx.home, ".claude"))
    write!(Path.join(ctx.home, ".codex/config.toml"), "[mcp_servers.hub]\ncommand = \"/x/hub\"\n")
    settings = Path.join(ctx.home, ".claude/settings.json")
    checks = Hub.Doctor.checks(opts(ctx))

    assert %{status: :ok, found: found, fix: nil} = by_id(checks, "claude.allow")

    assert found =~
             "~/.claude/settings.json: no hub tool is allowed: each session asks before it uses a hub tool"

    assert %{status: :ok, found: found} = by_id(checks, "codex.allow")
    assert found =~ "~/.codex/config.toml: no hub tool is allowed"

    write!(settings, ~s({"permissions": {"allow": ["mcp__hub__whoami"]}}))

    write!(
      Path.join(ctx.data, "hub-setup.json"),
      Jason.encode!(%{
        "claude_allow" => %{
          "tier" => "read",
          "file" => settings,
          "tools" => ["whoami"],
          "wrote" => ["mcp__hub__whoami"]
        }
      })
    )

    assert %{status: :warn, found: found, fix: "hubctl hub.setup --hooks --allow-tools=read"} =
             by_id(Hub.Doctor.checks(opts(ctx)), "claude.allow")

    assert found =~ "no rule for agents, status, inbox, channel, which a later release added"
  end

  test "only a known agent in the hub's parent chain counts, nearest first" do
    table = %{
      10 => {11, "", "beam.smp"},
      11 => {12, "", "sh"},
      12 => {13, "", "zsh"},
      13 => {1, "", "tmux"},
      14 => {13, "", "claude"},
      15 => {14, "", "doctor"}
    }

    for program <- ~w(claude codex amp opencode agy) do
      assert Hub.AgentProc.agent_in(%{table | 13 => {14, "", program}}, 10) == {program, 13}
    end

    for program <- ~w(launchd systemd tmux Terminal Rex node claude-helper) do
      refute Hub.AgentProc.agent_in(%{table | 13 => {1, "", program}}, 10)
    end

    refute Hub.AgentProc.agent_in(Map.delete(table, 12), 10)
    refute Hub.AgentProc.agent_in(%{table | 13 => {11, "", "sh"}}, 10)
  end

  test "hub.session names the socket listener's agent, not the doctor's", ctx do
    # A Perl copy with an agent's name, running a stand-in hub. Keep both alive until
    # the doctor has read the parent chain, even though each reply closes at once.
    agent = Path.join(ctx.tmp_dir, "opencode")
    File.cp!("/usr/bin/perl", agent)
    socket = Path.join(ctx.data, "hub.sock")

    server = ~S"""
    alarm 10;
    my $l = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 2) or die $!;
    $| = 1; print "ready\n";
    for (1..2) {
      my $c = $l->accept;
      my $question = <$c>;
      print $c qq({"type":"held_list"}\n);
      close $c;
    }
    <STDIN>;
    """

    child = ["/usr/bin/perl", "-MIO::Socket::UNIX", "-e", server, "--", socket]

    port =
      Port.open({:spawn_executable, agent}, [:binary, args: ["-e", "system @ARGV", "--" | child]])

    assert_receive {^port, {:data, "ready\n"}}, 5_000
    {:os_pid, pid} = Port.info(port, :os_pid)
    # `ps` as long as it takes on a busy machine: without its list there is no such check
    checks = Hub.Doctor.checks(opts(ctx, %{socket: socket, ps_ms: 8_000, group_ms: 9_500}))
    Port.close(port)

    warning = by_id(checks, "hub.session")
    assert %{status: :warn, found: found, fix: fix} = warning
    assert found =~ "opencode, PID #{pid}"
    assert found =~ "session ends or its terminal app restarts"
    assert fix =~ "its own terminal"
    assert fix =~ "brew services start agent-hub" == (:os.type() == {:unix, :darwin})
    assert Hub.Doctor.exit_status([warning]) == 0
  end

  test "hub.session: said when `ps` gives no list in time, not left out", ctx do
    fake_hub(ctx, %{"type" => "held_list", "build" => "agent-hub 9"})
    checks = Hub.Doctor.checks(opts(ctx, %{ps_ms: 0}))

    assert %{status: :skipped, found: found, fix: nil} = by_id(checks, "hub.session")
    assert found == "not known: `ps` gave no list of the processes in time"
    assert Hub.Doctor.exit_status([by_id(checks, "hub.session")]) == 0
  end

  test "a socket that never answers: a fail line within the time limit, not a hang", ctx do
    socket = Path.join(ctx.data, "hub.sock")
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    on_exit(fn -> :gen_tcp.close(listen) end)

    spawn(fn ->
      {:ok, _s} = :gen_tcp.accept(listen)
      Process.sleep(5_000)
    end)

    {micros, checks} = :timer.tc(fn -> Hub.Doctor.checks(opts(ctx)) end)

    assert %{status: :fail, found: "no answer: no answer within 1000 ms"} =
             by_id(checks, "hub.answers")

    assert micros < 2_000_000
  end

  test "a hub that takes the connection and closes it: a fail line, the other hub checks kept",
       ctx do
    socket = Path.join(ctx.data, "hub.sock")
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    on_exit(fn -> :gen_tcp.close(listen) end)

    spawn(fn ->
      for _ <- 1..3, {:ok, s} <- [:gen_tcp.accept(listen)], do: :gen_tcp.close(s)
    end)

    checks = Hub.Doctor.checks(opts(ctx))
    assert %{status: :fail} = by_id(checks, "hub.answers")
    # the group goes on: its own lines, not one line for the whole hub
    assert %{status: socket} = by_id(checks, "hub.socket")
    assert socket in [:ok, :warn]
    assert %{status: :ok} = by_id(checks, "hub.folders")
    refute Enum.any?(checks, &(&1.id == "hub"))
  end

  describe "the hub's build against this install's" do
    setup do
      old = Application.get_env(:hub, :hub, [])
      on_exit(fn -> Application.put_env(:hub, :hub, old) end)
      %{hub_config: old}
    end

    defp hub_build!(ctx, build, upgrade) do
      Application.put_env(
        :hub,
        :hub,
        Keyword.merge(ctx.hub_config, build: build, upgrade_status: upgrade)
      )

      opts(ctx, %{socket: Hub.Socket.socket_path(), build: "agent-hub 0.1.0-pre.30 (commit b)"})
      |> Hub.Doctor.checks()
      |> by_id("hub.build")
    end

    test "after an upgrade, the hub restarting by itself: nothing to do, and which is older",
         ctx do
      up = %{"installed" => "agent-hub 0.1.0-pre.30 (commit b)", "restarts" => "itself"}

      assert %{status: :warn, found: found, fix: fix} =
               hub_build!(ctx, "agent-hub 0.1.0-pre.29 (commit a)", up)

      assert found =~ "(the hub is older)"

      assert fix ==
               "nothing to do: the hub restarts onto this build by itself within about 2 minutes"

      assert %{
               fix:
                 "nothing to do: the hub restarts onto this build by itself once the 2 turn(s) it started have ended"
             } =
               hub_build!(ctx, "agent-hub 0.1.0-pre.29 (commit a)", Map.put(up, "waiting_for", 2))

      # what the hub waits for is the reader's to do
      room = %{"needs_mb" => 60, "has_mb" => 12}

      assert %{fix: "free some disk space: " <> fix} =
               hub_build!(
                 ctx,
                 "agent-hub 0.1.0-pre.29 (commit a)",
                 Map.put(up, "needs_room", room)
               )

      assert fix =~ "needs up to 60 MB beside it, and 12 MB are free; the hub then restarts onto "
      assert fix =~ "(Codex, Amp) wait queued until then"
    end

    test "no report from the hub: the usual case first, the stop and start after", ctx do
      assert %{found: found, fix: fix} = hub_build!(ctx, "agent-hub 0.1.0-pre.31 (commit c)", nil)
      assert found =~ "(the hub is newer)"
      assert fix =~ ~r/\Aafter an upgrade the hub restarts itself, usually within a minute or two/

      assert fix =~
               "if this still shows later: stop the hub and start this install's: `hubd start`"
    end

    test "a hub that does not restart by itself, and a client of another install", ctx do
      mine = "agent-hub 0.1.0-pre.30 (commit b)"
      hub = "agent-hub 0.1.0-pre.29 (commit a)"

      assert %{fix: "this hub does not restart by itself: " <> _} =
               hub_build!(ctx, hub, %{"installed" => mine, "restarts" => "by_hand"})

      # the hub newer, the same release of another commit, or a build that names no release
      for hub <- [
            "agent-hub 0.1.0-pre.31 (commit c)",
            "agent-hub 0.1.0-pre.30 (commit z)",
            "agent-hub checkout (commit d)"
          ],
          restarts <- ~w(itself by_hand) do
        assert %{fix: "nothing to do for the hub (it runs the installed build); " <> _} =
                 hub_build!(ctx, hub, %{"installed" => hub, "restarts" => restarts})
      end
    end

    test "just upgraded, the hub has not read the new build yet: that first, another install after",
         ctx do
      hub = "agent-hub 0.1.0-pre.29 (commit a)"

      another =
        "if this line still shows after 2 minutes, this install is another one: check which `hub`"

      assert %{status: :warn, found: found, fix: fix} =
               hub_build!(ctx, hub, %{"installed" => hub, "restarts" => "itself"})

      assert found =~ "(the hub is older)"
      assert fix =~ ~r/\Anothing to do right after an upgrade: /

      assert fix =~
               "restarts onto a new one by itself within about 2 minutes, or once the turns " <>
                 "it started have ended; " <> another

      # no restart is promised, and no stop is advised before the hub has read the build
      assert %{fix: fix} = hub_build!(ctx, hub, %{"installed" => hub, "restarts" => "by_hand"})
      assert fix =~ ~r/\Aright after an upgrade, run this again in a minute: /
      assert fix =~ "(this hub does not restart by itself); " <> another
      refute fix =~ "nothing to do"
      refute fix =~ "within about 2 minutes"
    end
  end

  test "the socket from HUB_SOCKET, as the client takes it, said so in its line", ctx do
    assert Hub.Doctor.socket("/x/h.sock", "/install/hub.sock") == "/x/h.sock"
    assert Hub.Doctor.socket("", "/install/hub.sock") == "/install/hub.sock"
    assert Hub.Doctor.socket(nil, "/install/hub.sock") == "/install/hub.sock"

    socket = Path.join(ctx.tmp_dir, "h.sock")
    checks = Hub.Doctor.checks(opts(ctx, %{socket: socket, socket_env?: true}))
    assert %{status: :fail, found: found} = by_id(checks, "hub.socket")
    assert found == "#{socket}: no socket (no hub has run there) (from HUB_SOCKET)"
    refute by_id(Hub.Doctor.checks(opts(ctx)), "hub.socket").found =~ "HUB_SOCKET"
  end

  test "a hub that does not know the question `online`: one skipped line", ctx do
    socket = Path.join(ctx.data, "hub.sock")
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    on_exit(fn -> :gen_tcp.close(listen) end)

    # as a hub of an earlier build answers a question it does not know
    spawn(fn ->
      for _ <- 1..4, {:ok, s} <- [:gen_tcp.accept(listen)] do
        {:ok, _} = :gen_tcp.recv(s, 0, 1000)
        :gen_tcp.send(s, ~s({"type":"rejected","reason":"hello or attach first"}\n))
        :gen_tcp.close(s)
      end
    end)

    checks = Hub.Doctor.checks(opts(ctx))
    assert [%{status: :skipped, found: found}] = Enum.filter(checks, &(&1.id =~ ~r/\Asessions/))
    assert found =~ "does not know the question"
  end

  test "HUB_SOCKET is named only when it is not the install's own socket", ctx do
    install = Path.join(ctx.data, "hub.sock")
    link = Path.join(ctx.tmp_dir, "data-link")
    File.ln_s!(ctx.data, link)

    refute Hub.Doctor.from_env?(nil, install)
    refute Hub.Doctor.from_env?("", install)
    # a release's launcher sets it to the install's own socket
    refute Hub.Doctor.from_env?(install, install)
    refute Hub.Doctor.from_env?(Path.join(link, "hub.sock"), install)
    assert Hub.Doctor.from_env?(Path.join(ctx.tmp_dir, "h.sock"), install)
    assert Hub.Doctor.from_env?(Path.join(ctx.data, "other.sock"), install)
    # the same file name in another folder
    assert Hub.Doctor.from_env?(Path.join(ctx.tmp_dir, "hub.sock"), install)
  end

  test "the home is shortened as a whole path only", ctx do
    # a dangling link to a sibling of the home: `/…/home-old` stays as it is
    File.mkdir_p!(Path.join(ctx.home, ".claude/skills"))
    File.ln_s!(ctx.home <> "-old/skills/hub", Path.join(ctx.home, ".claude/skills/hub"))

    %{found: found} = by_id(Hub.Doctor.checks(opts(ctx)), "claude.skill")
    assert found =~ "~/.claude/skills/hub: a link to #{ctx.home}-old/skills/hub"
    refute found =~ "~-old"
  end

  test "text from the socket or a file reaches the output as one printable line", ctx do
    socket = Path.join(ctx.data, "hub.sock")
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    on_exit(fn -> :gen_tcp.close(listen) end)

    reply =
      Jason.encode!(%{"type" => "held_list", "build" => "agent-hub 9\e[2J\nforged ok\u2028x"})

    spawn(fn ->
      for _ <- 1..3, {:ok, s} <- [:gen_tcp.accept(listen)] do
        :gen_tcp.recv(s, 0, 1_000)
        :gen_tcp.send(s, reply <> "\n")
        :gen_tcp.close(s)
      end
    end)

    checks = Hub.Doctor.checks(opts(ctx))
    assert %{status: :warn, found: found} = by_id(checks, "hub.build")
    assert found =~ "the hub runs agent-hub 9?[2J?forged ok?x;"

    for c <- checks,
        text <- [c.found, c.fix],
        is_binary(text),
        do: refute(text =~ ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u)
  end

  # a hub at the doctor's socket that answers every question with `reply`
  defp fake_hub(ctx, reply) do
    socket = Path.join(ctx.data, "hub.sock")
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    on_exit(fn -> :gen_tcp.close(listen) end)
    line = Jason.encode!(reply) <> "\n"

    spawn(fn ->
      for _ <- 1..3, {:ok, s} <- [:gen_tcp.accept(listen)] do
        :gen_tcp.recv(s, 0, 1_000)
        :gen_tcp.send(s, line)
        :gen_tcp.close(s)
      end
    end)
  end

  test "a healthy plain Slack connection reports the formatting refusal", ctx do
    slack = %{
      status: "online",
      connected: true,
      membership: true,
      private: true,
      unshared: true,
      formatting: "refused"
    }

    fake_hub(ctx, %{"type" => "held_list", "slack" => slack})
    assert %{status: :ok, found: found} = by_id(Hub.Doctor.checks(opts(ctx)), "hub.slack")
    assert found =~ "formatting: refused by Slack (plain text until reconnect)"
  end

  for {used, status} <- [{799, :ok}, {800, :warn}] do
    test "hub.open_files: #{status} at #{used} of 1000", ctx do
      files = %{"used" => unquote(used), "limit" => 1000}
      fake_hub(ctx, %{"type" => "held_list", "open_files" => files})
      row = by_id(Hub.Doctor.checks(opts(ctx)), "hub.open_files")
      assert row.status == unquote(status)
      assert row.found == "#{unquote(used)} of 1000 files open in the hub"

      if row.status == :warn,
        do: assert(row.fix =~ "close unused sessions"),
        else: assert(is_nil(row.fix))
    end
  end

  test "hub.open_files: the hub could not count", ctx do
    fake_hub(ctx, %{"type" => "held_list", "open_files" => nil})

    assert %{status: :skipped, found: found} =
             by_id(Hub.Doctor.checks(opts(ctx)), "hub.open_files")

    assert found =~ "could not read"
  end

  test "hub.open_files: an older hub", ctx do
    fake_hub(ctx, %{"type" => "held_list"})

    assert %{status: :skipped, found: found} =
             by_id(Hub.Doctor.checks(opts(ctx)), "hub.open_files")

    assert found =~ "does not say"
  end

  test "a folder name taken again and again: a warning naming it, not a failure",
       ctx do
    fake_hub(ctx, %{
      "type" => "held_list",
      "build" => "agent-hub 9",
      "reclaimed_often" => [
        %{"name" => "proj-antigravity", "harness" => "antigravity", "last_hour" => 38},
        %{"name" => "gone-\e", "harness" => nil, "last_hour" => 12}
      ],
      "reclaims_per_hour" => 10
    })

    assert %{status: :warn, found: found, fix: fix} =
             by_id(Hub.Doctor.checks(opts(ctx)), "hub.reclaims")

    assert found ==
             "taken again more than 10 times in the last hour: " <>
               "proj-antigravity (antigravity, 38 times), gone-? (harness unknown, 12 times)"

    assert fix =~ "for Antigravity, each `agy` run is one"
    assert fix =~ "Nothing to change in the hub"
  end

  test "a folder name taken again and again: ok while nothing waited for it, else a warning",
       ctx do
    checks = fn names ->
      # a new listener each time
      File.rm(Path.join(ctx.data, "hub.sock"))

      fake_hub(ctx, %{
        "type" => "held_list",
        "build" => "agent-hub 9",
        "reclaimed_often" =>
          for(
            {name, times, closed} <- names,
            do: %{
              "name" => name,
              "harness" => "antigravity",
              "last_hour" => times,
              "closed" => closed
            }
          ),
        "reclaims_per_hour" => 10
      })

      by_id(Hub.Doctor.checks(opts(ctx)), "hub.reclaims")
    end

    # the name and the count are said all the same
    assert %{status: :ok, found: found, fix: nil} = checks.([{"proj-antigravity", 38, 0}])

    assert found ==
             "taken again more than 10 times in the last hour: proj-antigravity (antigravity, 38 " <>
               "times); no waiting request, answer or line was closed; each run starts a hub " <>
               "client"

    assert %{status: :ok, found: found} = checks.([{"a", 38, 0}, {"b", 12, 0}])

    assert found =~ "a (antigravity, 38 times), b (antigravity, 12 times); no waiting request, "

    # one of them closed something: a warning, with how many
    assert %{status: :warn, found: found, fix: fix} = checks.([{"a", 38, 0}, {"b", 12, 3}])

    assert found ==
             "taken again more than 10 times in the last hour: a (antigravity, 38 times), " <>
               "b (antigravity, 12 times, 3 waiting requests, answers or lines closed)"

    assert fix =~ "Nothing to change in the hub"

    assert %{status: :warn, found: found} = checks.([{"b", 12, 1}])
    assert found =~ "b (antigravity, 12 times, 1 waiting request, answer or line closed)"
  end

  test "a hub that does not say how often names are taken: skipped", ctx do
    fake_hub(ctx, %{"type" => "held_list", "build" => "agent-hub 9"})

    assert %{status: :skipped, found: "not known: the hub's answer does not say"} =
             by_id(Hub.Doctor.checks(opts(ctx)), "hub.reclaims")
  end

  test "the reminder of idle sessions: off as it comes, on, off by hand, off for the hub, not known",
       ctx do
    day = %{
      "after_s" => 600,
      "default" => false,
      "unknown" => 0,
      "sent" => 4,
      "answered" => 3
    }

    reply = %{"type" => "held_list", "build" => "agent-hub 9", "idle_reminder" => day}

    seen = fn reply ->
      # a hub of its own at the same path each time
      File.rm(Path.join(ctx.data, "hub.sock"))
      fake_hub(ctx, reply)
      by_id(Hub.Doctor.checks(opts(ctx)), "hub.idle_reminder")
    end

    assert %{status: :ok, found: "off, as it comes: no session is reminded" <> how, fix: nil} =
             seen.(reply)

    assert how =~ "`hub listen reminders on` turns it on"
    assert how =~ "idle for 10 min is then reminded once"

    # a hub set to it
    set = put_in(reply["idle_reminder"]["default"], true)
    assert %{status: :ok, found: found, fix: nil} = seen.(set)
    assert found =~ "idle for 10 min is reminded once of a request it left open"
    assert found =~ "in the last day 4 request(s) reminded of, 3 answered after"

    folder = Path.join([Path.dirname(opts(ctx).socket), "hub", "listen-off"])
    file = Path.join(folder, "reminders")
    File.mkdir_p!(folder)
    File.write!(file, "off\n")
    assert %{status: :ok, found: "off: no session is reminded" <> _} = seen.(set)

    File.write!(file, "on\n")
    assert %{status: :ok, found: "a Claude Code session idle" <> _} = seen.(reply)

    # listeners that cannot tell: on, and not what it seems
    untold = put_in(reply["idle_reminder"]["unknown"], 2)
    assert %{status: :warn, found: found, fix: fix} = seen.(untold)
    assert found =~ "on, but 2 listening Claude Code session(s) cannot tell"
    assert fix =~ "`hub listen reminders off`"

    # a file others can write is not read, by the client either
    File.chmod!(file, 0o666)
    assert %{status: :warn, found: found} = seen.(set)
    assert found =~ "is writable by group or others: what was chosen is not read"
    File.chmod!(file, 0o600)

    never = put_in(reply["idle_reminder"]["after_s"], 0)
    assert %{status: :ok, found: "off in the hub's settings" <> _} = seen.(never)
    assert %{status: :skipped} = seen.(Map.delete(reply, "idle_reminder"))
  end

  describe "hub hook runs that never ended" do
    # `n` of them, as `ps` lists them, of three versions in turn
    defp leftovers!(ctx, n, init \\ "1 0 0 10-00:00:00 /sbin/launchd\n") do
      uid = File.stat!(ctx.home).uid

      lines =
        for i <- 1..n//1 do
          root = "/x/Cellar/agent-hub/0.1.#{Enum.at([10, 4, 2], rem(i, 3))}/libexec"
          version = root |> Path.dirname() |> Path.basename()

          "#{100 + i} 1 #{uid} 05:00 #{root}/erts-1/bin/beam.smp -- -root #{root} -setcookie SECRET " <>
            "-config #{root}/releases/#{version}/sys -extra --eval HubCli.main(System.argv()) " <>
            "end) -- antigravity-hook --listen\n"
        end

      text = Enum.join([init | lines])
      by_id(Hub.Doctor.checks(opts(ctx, %{processes: fn -> {:ok, text} end})), "hub.leftovers")
    end

    test "none: ok", ctx do
      assert %{status: :ok, fix: nil} = leftovers!(ctx, 0)
    end

    test "some: a warning with how many, which, and the command that ends them", ctx do
      assert %{status: :warn, found: found, fix: fix} = leftovers!(ctx, 7)

      assert found ==
               "7 hub hook run(s) that should have ended within seconds still run, their " <>
                 "parent process gone (antigravity-hook; version 0.1.2, 0.1.4, 0.1.10): " <>
                 "PID 101, 102, 103, 104, 105 and 2 more"

      assert fix =~ ~r/: `kill 101 102 103 104 105 106 107`\z/
      refute found <> fix =~ "SECRET"
      refute found <> fix =~ "/x/"
    end

    test "many: the command names the first 20 and says to run this again", ctx do
      assert %{fix: fix} = leftovers!(ctx, 21)
      assert fix =~ " 120`, then run this again for the rest"
    end

    test "no list, or no user to compare: skipped, not ok", ctx do
      for {extra, why} <- [
            {%{processes: fn -> :error end}, "`ps` gave no list of the processes"},
            {%{processes: nil}, "`ps` gave no list of the processes"},
            {%{uid: nil}, "`id -u` gave no user id"}
          ] do
        checks = Hub.Doctor.checks(opts(ctx, extra))

        assert %{status: :skipped, found: "not known: " <> ^why, fix: nil} =
                 by_id(checks, "hub.leftovers")
      end
    end

    test "a list that takes too long is skipped, and does not make doctor fail", ctx do
      checks = Hub.Doctor.checks(opts(ctx, %{processes: fn -> Process.sleep(:infinity) end}))

      assert [%{status: :skipped, found: found}] =
               for(%{id: "hub.leftovers"} = c <- checks, do: c)

      assert found == "not known: `ps` gave no list of the processes"
    end

    test "a parent that `ps` does not show: skipped, not ok", ctx do
      assert %{status: :skipped, found: found, fix: nil} = leftovers!(ctx, 2, "")
      assert found =~ "does not show the parent process of 2 hub hook run(s)"
    end

    test "the real list has the columns the check reads" do
      # this machine's own processes: read, never shown, not by a failed assertion either
      %{processes: list} = Hub.Doctor.context(System.user_home!(), File.cwd!())
      assert is_function(list, 0)

      with {:ok, text} <- list.() do
        own? = text =~ ~r/^\s*#{System.pid()}\s+\d+\s+\d+\s+[\d:-]+\s+\S/m
        assert own?
      end
    end
  end

  describe "the programs the hub itself finds" do
    defp programs!(ctx, amp, codex, extra \\ %{}) do
      row = %{"by_path" => false, "found" => false, "endpoints" => []}

      fake_hub(ctx, %{
        "type" => "held_list",
        "build" => "agent-hub 9",
        "service" => "homebrew",
        "programs" => [
          Map.merge(row, Map.merge(%{"program" => "amp", "env" => "HUB_AMP_BIN"}, amp)),
          Map.merge(row, Map.merge(%{"program" => "codex", "env" => "HUB_CODEX_BIN"}, codex))
        ]
      })

      by_id(Hub.Doctor.checks(opts(ctx, extra)), "hub.programs")
    end

    test "found, or not needed by any endpoint: ok", ctx do
      assert %{status: :ok, fix: nil, found: found} =
               programs!(ctx, %{"found" => true, "endpoints" => ["amp-a"]}, %{})

      assert found ==
               "for the hub itself: `amp` found (for amp-a); " <>
                 "`codex` not found (no endpoint needs it)"
    end

    test "missing for the hub, there in this shell: a warning with both, and its fix", ctx do
      assert %{status: :warn, fix: fix, found: found} =
               programs!(ctx, %{"endpoints" => ["amp-a", "amp-b"]}, %{}, %{amp_exe: "/x/bin/amp"})

      assert found =~
               "`amp` NOT found on its PATH (this shell finds it), so it cannot run a turn for amp-a, amp-b;"

      assert fix =~ "~/.homebrew/services/agent-hub.env"
      assert fix =~ "`brew services restart agent-hub`"
      # neither line says where this shell has it
      refute found <> fix =~ "/x/bin"
    end

    test "missing for both: install it, not a PATH to change", ctx do
      assert %{status: :warn, fix: fix, found: found} =
               programs!(ctx, %{}, %{"endpoints" => ["codex-a"]})

      assert found =~ "`codex` NOT found on its PATH (this shell does not find it either)"

      assert fix ==
               "install `codex` where the hub finds it, or set HUB_CODEX_BIN to its full path and " <>
                 "run `brew services restart agent-hub` when no turn is running, or take the endpoint out: hubctl hub.unregister codex-a"
    end

    test "several endpoints: the command for the first, and the names of the others", ctx do
      assert %{fix: fix} =
               programs!(ctx, %{}, %{"endpoints" => ["codex-a", "codex-b", "codex-c"]})

      assert String.ends_with?(
               fix,
               "or take the endpoints out: hubctl hub.unregister codex-a, and the same for codex-b, codex-c"
             )
    end

    # the program, the variable, and the file where its name differs
    for {title, row, status, line} <- [
          {"another file", %{}, :ok, ", the file `true` (for amp-a);"},
          {"a file of its name", %{"file" => "amp"}, :ok, " (for amp-a);"},
          {"no endpoint", %{"endpoints" => []}, :ok, ", the file `true` (no endpoint needs it);"},
          {"not found", %{"found" => false}, :warn,
           ", the file `true` (or it cannot be run), so it cannot run a turn for amp-a;"}
        ] do
      @row Map.merge(
             %{"by_path" => true, "found" => true, "file" => "true", "endpoints" => ["amp-a"]},
             row
           )
      @status status
      @line "`amp` #{if row["found"] == false, do: "NOT "}found where HUB_AMP_BIN names it" <>
              line

      test "named by a path: #{title}", ctx do
        assert %{status: @status, found: found} = programs!(ctx, @row, %{})
        assert found =~ @line
      end
    end

    test "one whose first line names a program by a path that is not there: a warning", ctx do
      assert %{status: :warn, found: found, fix: fix} =
               programs!(ctx, %{}, %{
                 "found" => true,
                 "needs" => "node",
                 "needs_by_path" => true,
                 "endpoints" => ["codex-a"]
               })

      assert found =~
               "`codex` found, but the `node` its first line names by its path is not there or " <>
                 "cannot be run, so it cannot run a turn for codex-a"

      assert fix == "install `codex` again, or the `node` that the first line of its file names"
    end

    test "one named by its path and one by its name, both missing: a fix for each", ctx do
      assert %{status: :warn, fix: fix, found: found} =
               programs!(
                 ctx,
                 %{"by_path" => true, "endpoints" => ["amp-a"]},
                 %{"endpoints" => ["codex-a"]},
                 %{codex_exe: "/x/bin/codex"}
               )

      assert found =~ "`amp` NOT found where HUB_AMP_BIN names it (or it cannot be run), so"
      assert fix =~ ~r/\Aset HUB_AMP_BIN in .+ to the full path of .+; put the line `PATH=`/
    end

    test "one found without the `node` it needs: a warning, whatever this shell finds", ctx do
      assert %{status: :warn, found: found, fix: fix} =
               programs!(ctx, %{}, %{
                 "found" => true,
                 "needs" => "node",
                 "endpoints" => ["codex-a"]
               })

      assert found =~
               "`codex` found, but NOT the `node` it needs, so it cannot run a turn for codex-a"

      assert fix =~ "prints in a shell where `node` runs"
    end

    test "the same for one named by a path: with the variable and the file", ctx do
      assert %{status: :warn, found: found} =
               programs!(ctx, %{}, %{
                 "by_path" => true,
                 "file" => "codex.js",
                 "found" => true,
                 "needs" => "node",
                 "endpoints" => ["codex-a"]
               })

      assert found =~
               "`codex` found where HUB_CODEX_BIN names it, the file `codex.js`, but NOT the `node` it needs"
    end

    test "a hub that does not say: skipped", ctx do
      fake_hub(ctx, %{"type" => "held_list", "build" => "agent-hub 9"})

      assert %{status: :skipped, found: "not known: the hub's answer does not say"} =
               by_id(Hub.Doctor.checks(opts(ctx)), "hub.programs")
    end

    test "a hub whose own lookup failed: skipped, and not as an older one", ctx do
      fake_hub(ctx, %{"type" => "held_list", "build" => "agent-hub 9", "programs" => nil})

      assert %{status: :skipped, found: found} =
               by_id(Hub.Doctor.checks(opts(ctx)), "hub.programs")

      assert found =~ "not known: the hub could not look them up"
      # hub.log keeps only where that error was logged, not its text
      assert found =~ "its terminal or service log says which error"
    end
  end

  describe "Claude Code" do
    test "a hook whose client is not there fails; a dangling skill link is named", ctx do
      File.mkdir_p!(Path.join(ctx.home, ".claude/skills"))

      File.ln_s!(
        Path.join(ctx.tmp_dir, "gone/skills/hub"),
        Path.join(ctx.home, ".claude/skills/hub")
      )

      {:ok, text, _} = Hub.Setup.Hooks.add(nil, Path.join(ctx.tmp_dir, "old/bin/hub"))
      write!(Path.join(ctx.home, ".claude/settings.json"), text)

      checks = Hub.Doctor.checks(opts(ctx))

      assert %{status: :ok, found: "found: ~/.claude"} = by_id(checks, "claude")
      assert %{status: :fail, found: "SessionStart runs " <> rest} = by_id(checks, "claude.hooks")
      assert rest =~ "which is not there"

      repair = "hubctl hub.setup --remove-hooks, then hubctl hub.setup --hooks"
      assert by_id(checks, "claude.hooks").fix == repair

      assert %{status: :warn, found: found} = by_id(checks, "claude.skill")
      assert found =~ "dangling"
      assert %{status: :warn, fix: "hubctl hub.setup --hooks"} = by_id(checks, "claude.mcp")

      settings = opts(ctx).settings

      for {file, tier, suffix} <- [
            {settings, "read", " --allow-tools=read"},
            {settings, "reply", " --allow-tools"},
            {settings, "all", " --allow-tools=all"},
            {settings, "unknown", ""},
            {Path.join(ctx.tmp_dir, "other/settings.json"), "all", ""}
          ] do
        choice = %{"claude_allow" => %{"file" => file, "tier" => tier}}
        Hub.Release.write_record!(Path.join(ctx.data, "hub-setup.json"), Jason.encode!(choice))
        assert by_id(Hub.Doctor.checks(opts(ctx)), "claude.hooks").fix == repair <> suffix
      end
    end

    test "the listener's hooks without the one after each tool call: a warning naming the command that adds it",
         ctx do
      two =
        Jason.encode!(%{
          "hooks" => %{
            "SessionStart" => [Hub.Setup.Hooks.entry_for("SessionStart", @client)],
            "Stop" => [Hub.Setup.Hooks.entry_for("Stop", @client)]
          }
        })

      write!(Path.join(ctx.home, ".claude/settings.json"), two)

      assert %{status: :warn, found: found, fix: "hubctl hub.setup --hooks"} =
               by_id(Hub.Doctor.checks(opts(ctx)), "claude.hooks")

      assert found =~
               "hub hooks on SessionStart and Stop, not after each tool call (PostToolUse, PostToolUseFailure)"

      assert found =~ "hears nothing more until that turn ends"

      # a re-arm entry whose client is gone fails as the others do
      {:ok, text, _} = Hub.Setup.Hooks.add(two, Path.join(ctx.tmp_dir, "gone/bin/hub"))
      write!(Path.join(ctx.home, ".claude/settings.json"), text)

      assert %{status: :fail, found: "PostToolUse runs " <> rest} =
               by_id(Hub.Doctor.checks(opts(ctx)), "claude.hooks")

      assert rest =~ "which is not there"
    end

    test "SessionStart or Stop there with a Claude Code before 2.1.69: a warning; not read: none",
         ctx do
      file = Path.join(ctx.home, ".claude/settings.json")

      for events <- [["SessionStart", "Stop"], ["Stop"], nil] do
        {:ok, text, _} = Hub.Setup.Hooks.add(nil, @client, :claude, events)
        write!(file, text)

        on =
          Enum.join((events || Hub.Setup.Hooks.events()) -- Hub.Setup.Hooks.rearm_events(), ", ")

        assert %{
                 status: :warn,
                 found: found,
                 fix: "upgrade Claude Code, or hubctl hub.setup --remove-hooks"
               } =
                 by_id(Hub.Doctor.checks(opts(ctx, %{claude_version: "2.1.68"})), "claude.hooks")

        assert found =~
                 "hub hooks on #{on}: Claude Code 2.1.68 is older than 2.1.69, which they " <>
                   "need (`asyncRewake`): it drops that key and runs each as a blocking hook"

        # not read: what it said before the version mattered
        refute by_id(Hub.Doctor.checks(opts(ctx, %{claude_version: nil})), "claude.hooks").found =~
                 "asyncRewake"
      end

      # only the re-arm pair: not this warning
      {:ok, text, _} = Hub.Setup.Hooks.add(nil, @client, :claude, Hub.Setup.Hooks.rearm_events())
      write!(file, text)

      refute by_id(Hub.Doctor.checks(opts(ctx, %{claude_version: "2.1.68"})), "claude.hooks").found =~
               "asyncRewake"
    end

    test "the re-arm entries, Claude Code's version and the recorded no", ctx do
      file = Path.join(ctx.home, ".claude/settings.json")
      {:ok, two, _} = Hub.Setup.Hooks.add(nil, @client, :claude, ["SessionStart", "Stop"])
      write!(file, two)

      # a newer one: the command that adds them
      assert %{status: :warn, fix: "hubctl hub.setup --hooks"} =
               by_id(Hub.Doctor.checks(opts(ctx)), "claude.hooks")

      # too old: fine as it is, with the reason (no fix to run but an upgrade)
      assert %{status: :ok, found: found, fix: nil} =
               by_id(Hub.Doctor.checks(opts(ctx, %{claude_version: "2.1.100"})), "claude.hooks")

      assert found =~
               "Claude Code 2.1.100 is older than 2.1.139: no listening again inside a turn; " <>
                 "nothing to do but upgrade Claude Code, then hubctl hub.setup --hooks"

      # not read: left out, and --rearm adds them for a Claude Code known to be new enough
      assert %{status: :warn, found: found, fix: "hubctl hub.setup --hooks --rearm"} =
               by_id(Hub.Doctor.checks(opts(ctx, %{claude_version: nil})), "claude.hooks")

      assert found =~
               "Claude Code's version could not be read: the re-arm entries are left out; " <>
                 "`hubctl hub.setup --hooks --rearm` adds them if your Claude Code is 2.1.139 or later"

      # left out by choice: said, and fine
      record = Path.join(ctx.data, "hub-setup.json")
      File.mkdir_p!(ctx.data)
      File.write!(record, Jason.encode!(%{mode: :link, home: ctx.home, rearm: false}))
      File.chmod!(record, 0o600)

      assert %{status: :ok, found: found} = by_id(Hub.Doctor.checks(opts(ctx)), "claude.hooks")
      assert found =~ "left out by choice (hubctl hub.setup --no-rearm, recorded)"
      assert rearm_check(opts(ctx)) == nil

      # a record it cannot read: the hub adds nothing at start, and a recorded no is not seen
      File.write!(record, "{\"mode\": ")

      assert %{status: :warn, found: found, fix: fix} = rearm_check(opts(ctx))

      assert found =~
               "hub-setup.json is not valid JSON: the hub adds no hook entries at its start"

      assert found =~ "(--no-rearm) is not seen by hubctl hub.setup --hooks"
      assert fix =~ "with --no-rearm, if that was your choice"
      File.rm!(record)

      # all four, with a Claude Code that runs them without their args
      {:ok, four, _} = Hub.Setup.Hooks.add(nil, @client)
      write!(file, four)

      assert %{
               status: :warn,
               found: found,
               fix: "upgrade Claude Code, or hubctl hub.setup --no-rearm"
             } =
               by_id(Hub.Doctor.checks(opts(ctx, %{claude_version: "2.1.100"})), "claude.hooks")

      assert found =~ "Claude Code 2.1.100 runs the client there without them"
      assert %{status: :ok} = by_id(Hub.Doctor.checks(opts(ctx)), "claude.hooks")
      assert rearm_check(opts(ctx)) == nil
    end

    test "all in place: every check ok", ctx do
      File.mkdir_p!(Path.join(ctx.home, ".claude/skills"))
      File.ln_s!(Path.join(ctx.rel, "skills/hub"), Path.join(ctx.home, ".claude/skills/hub"))
      {:ok, text, _} = Hub.Setup.Hooks.add(nil, @client)
      write!(Path.join(ctx.home, ".claude/settings.json"), text)

      write!(
        Path.join(ctx.home, ".claude.json"),
        Jason.encode!(%{
          "mcpServers" => %{
            "hub" => %{
              "type" => "stdio",
              "command" => @client,
              "args" => ["mcp", "--harness", "claude"],
              "env" => %{}
            }
          }
        })
      )

      checks = Hub.Doctor.checks(opts(ctx))

      for id <- ~w(claude claude.skill claude.mcp claude.hooks),
          do: assert(%{status: :ok} = by_id(checks, id))

      # A setup without --copy would replace the outdated copy with a symlink.
      copy = opts(ctx, %{mode: :copy})
      ExUnit.CaptureIO.capture_io(fn -> Hub.Setup.run(%{copy | dry_run: false}) end)
      File.write!(Path.join(ctx.rel, "skills/hub/SKILL.md"), "new skill")

      assert %{status: :warn, found: found, fix: "hubctl hub.setup --copy"} =
               by_id(Hub.Doctor.checks(copy), "claude.skill")

      assert found =~ "an outdated copy"
    end
  end

  describe "Antigravity" do
    setup ctx do
      File.mkdir_p!(Hub.Setup.Antigravity.config_dir(ctx.home))
      :ok
    end

    defp antigravity!(ctx, server_listen, hook_listen) do
      config = Hub.Setup.Antigravity.config_dir(ctx.home)

      write!(
        Path.join(config, "mcp_config.json"),
        Jason.encode!(%{
          "mcpServers" => %{"hub" => Hub.Setup.Antigravity.server(@client, server_listen)}
        })
      )

      write!(
        Path.join(config, "hooks.json"),
        Jason.encode!(%{"hub" => Hub.Setup.Antigravity.hook(@client, hook_listen)})
      )
    end

    # mcp_config.json with the --listen entry, as plain maps
    defp listening_servers do
      %{"mcpServers" => %{"hub" => Hub.Setup.Antigravity.server(@client, true)}}
      |> Jason.encode!()
      |> Jason.decode!()
    end

    test "a hook that asks for listen while the server does not offer it fails", ctx do
      antigravity!(ctx, false, true)
      checks = Hub.Doctor.checks(opts(ctx))

      assert %{status: :ok} = by_id(checks, "antigravity.mcp")
      assert %{status: :ok, found: found} = by_id(checks, "antigravity.hook")
      assert found =~ "with --listen"
      assert %{status: :fail, fix: fix} = by_id(checks, "antigravity.listen")
      assert fix =~ "--antigravity --listen"
    end

    test "the server of an earlier setup, without a limit for a tool call: the command that adds it",
         ctx do
      antigravity!(ctx, false, false)
      path = Path.join(Hub.Setup.Antigravity.config_dir(ctx.home), "mcp_config.json")
      doc = Jason.decode!(File.read!(path))
      assert %{status: :ok} = by_id(Hub.Doctor.checks(opts(ctx)), "antigravity.mcp")

      {_, earlier} = pop_in(doc, ["mcpServers", "hub", "timeoutSeconds"])
      limit = &put_in(doc, ["mcpServers", "hub", "timeoutSeconds"], &1)

      # 0 is Antigravity's default too
      for doc <- [earlier, limit.(0)] do
        File.write!(path, Jason.encode!(doc))
        checks = Hub.Doctor.checks(opts(ctx))

        assert %{status: :warn, found: found, fix: fix} = by_id(checks, "antigravity.mcp")
        assert found =~ "without timeoutSeconds or with 0 (Antigravity cuts a wait at 180 s)"
        assert fix =~ "--antigravity, then restart open agy sessions"
        assert %{status: :ok} = by_id(checks, "antigravity.listen")
      end

      # a limit of the user's own is theirs
      for own <- [60, 900, -1] do
        File.write!(path, Jason.encode!(limit.(own)))
        assert %{status: :ok} = by_id(Hub.Doctor.checks(opts(ctx)), "antigravity.mcp")
      end

      # one that is no limit is named; the entry is still this install's
      for bad <- ["630", nil, %{"call" => 630}, -5] do
        File.write!(path, Jason.encode!(limit.(bad)))
        checks = Hub.Doctor.checks(opts(ctx))
        assert %{status: :warn, found: found, fix: fix} = by_id(checks, "antigravity.mcp")
        assert found =~ "the timeoutSeconds of mcpServers.hub is not a whole number above 0"
        refute found =~ "not this install's"
        assert fix =~ "take that line out, then hubctl hub.setup --antigravity"
        # whether it listens is known all the same
        assert %{status: :ok} = by_id(checks, "antigravity.listen")
      end
    end

    test "both with --listen, as recorded: ok; not recorded: named", ctx do
      antigravity!(ctx, true, true)

      assert %{status: :warn, found: found} =
               by_id(Hub.Doctor.checks(opts(ctx)), "antigravity.listen")

      assert found =~ "setup recorded listening off"

      write!(
        Path.join(ctx.data, "hub-setup.json"),
        ~s({"mode":"link","antigravity_listen":true}\n)
      )

      assert %{status: :ok} = by_id(Hub.Doctor.checks(opts(ctx)), "antigravity.listen")
    end

    test "a listening entry whose limit is not -1 is this install's: the limit is named", ctx do
      antigravity!(ctx, true, true)
      write!(Path.join(ctx.data, "hub-setup.json"), ~s({"antigravity_listen":true}\n))
      path = Path.join(Hub.Setup.Antigravity.config_dir(ctx.home), "mcp_config.json")
      doc = Jason.decode!(File.read!(path))
      limit = &put_in(doc, ["mcpServers", "hub", "timeoutSeconds"], &1)
      {_, gone} = pop_in(doc, ["mcpServers", "hub", "timeoutSeconds"])

      for {doc, is} <- [
            {limit.(900), "is 900"},
            {limit.(0), "is 0"},
            {gone, "is missing"},
            {limit.("SECRET"), "is no whole number"}
          ] do
        File.write!(path, Jason.encode!(doc))
        checks = Hub.Doctor.checks(opts(ctx))
        assert %{status: :warn, found: found, fix: fix} = by_id(checks, "antigravity.mcp")

        assert found =~
                 "mcpServers.hub, this install's client with --listen: its timeoutSeconds #{is}"

        refute found =~ "not this install's"
        refute found =~ "SECRET"

        assert fix ==
                 "hubctl hub.setup --antigravity --listen, then restart open agy sessions"

        # one thing is wrong, and it is said once
        assert %{status: :ok} = by_id(checks, "antigravity.listen")
      end
    end

    test "an entry of this install's client with other changes: what differs, not whose it is",
         ctx do
      antigravity!(ctx, true, true)
      config = Hub.Setup.Antigravity.config_dir(ctx.home)
      server = Path.join(config, "mcp_config.json")
      doc = Jason.decode!(File.read!(server))
      hub = doc["mcpServers"]["hub"]

      for {changed, differs} <- [
            {Map.put(hub, "env", %{"TOKEN" => "SECRET"}), "env"},
            {hub |> Map.delete("tools") |> Map.put("timeoutSeconds", 9), "timeoutSeconds, tools"},
            {Map.put(hub, "args", ["mcp", "SECRET"]), "args, tools"}
          ] do
        File.write!(server, Jason.encode!(%{"mcpServers" => %{"hub" => changed}}))

        assert %{status: :warn, found: found} =
                 by_id(Hub.Doctor.checks(opts(ctx)), "antigravity.mcp")

        assert found =~
                 "mcpServers.hub runs this install's client, but differs from what setup writes in: #{differs}"

        refute found =~ "not this install's"
        refute found =~ "SECRET"
      end

      hooks = Path.join(config, "hooks.json")
      hook = Jason.decode!(File.read!(hooks))
      {event, [handler]} = Enum.min(hook["hub"])
      hook = put_in(hook, ["hub", event], [Map.put(handler, "timeout", 1)])
      File.write!(hooks, Jason.encode!(hook))
      found = by_id(Hub.Doctor.checks(opts(ctx)), "antigravity.hook").found

      assert found =~
               "the hook hub runs this install's client, but differs from what setup writes in: #{event}"

      # another install's client is still named as that
      other = %{"mcpServers" => %{"hub" => Map.put(hub, "command", "/other/bin/hub")}}
      File.write!(server, Jason.encode!(other))
      found = by_id(Hub.Doctor.checks(opts(ctx)), "antigravity.mcp").found
      assert found =~ "mcpServers.hub is not this install's (it runs /other/bin/hub)"
    end

    # a connection present as `name` for agy process `process`, its server offering `listen`
    # or not, held by a process of its own until the test ends
    defp agy_online!(name, process, offers_listen) do
      {:ok, _} = Hub.register(%{name: name, kind: "session", harness: "antigravity"})
      test = self()

      pid =
        spawn(fn ->
          Hub.Presence.register(name, false, [], %{key: process}, %{
            holder: true,
            offers_listen: offers_listen
          })

          send(test, :registered)
          Process.sleep(:infinity)
        end)

      assert_receive :registered
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    test "open agy sessions whose server does not offer listen, while the hook asks: named",
         ctx do
      antigravity!(ctx, true, true)
      agy_online!("agy-old", "4100001@Mon Jan  1 00:00:00 2001", false)
      agy_online!("agy-new", "4100002@Mon Jan  1 00:00:00 2001", true)
      checks = Hub.Doctor.checks(opts(ctx, %{socket: Hub.Socket.socket_path()}))

      assert %{status: :warn, found: found, fix: "restart that agy session"} =
               by_id(checks, "antigravity.sessions")

      assert found =~ ~r/does not offer \(started before listening was set up\): agy-old\z/

      assert %{found: "2 name(s) online, 2 agy session(s), 1 of them offering `listen`"} =
               by_id(checks, "sessions.antigravity")

      # the server entry without --listen: a restart alone gives the same server again
      antigravity!(ctx, false, true)
      checks = Hub.Doctor.checks(opts(ctx, %{socket: Hub.Socket.socket_path()}))
      assert %{status: :fail} = by_id(checks, "antigravity.listen")
      assert %{status: :warn, fix: fix} = by_id(checks, "antigravity.sessions")

      assert fix ==
               "first give the server entry `listen` (the fix of antigravity.listen), then restart that agy session"

      # with --listen and a limit that cuts it: that is what to mend, not `listen`
      limit = put_in(listening_servers(), ["mcpServers", "hub", "timeoutSeconds"], 900)
      config = Hub.Setup.Antigravity.config_dir(ctx.home)
      write!(Path.join(config, "mcp_config.json"), Jason.encode!(limit))
      write!(Path.join(ctx.data, "hub-setup.json"), ~s({"antigravity_listen":true}\n))
      checks = Hub.Doctor.checks(opts(ctx, %{socket: Hub.Socket.socket_path()}))
      assert %{status: :ok} = by_id(checks, "antigravity.listen")
      assert %{status: :warn, fix: mend} = by_id(checks, "antigravity.mcp")
      assert mend =~ "--listen"

      assert %{fix: fix} = by_id(checks, "antigravity.sessions")

      assert fix ==
               "first set its timeoutSeconds back to -1 (the fix of antigravity.mcp), then restart that agy session"

      # the hub's answer itself: names and counts, nothing else
      assert {:ok, %{"type" => "online_list", "names" => rows}} =
               Hub.Doctor.query(Hub.Socket.socket_path(), 1000, "online")

      for row <- rows,
          do:
            assert(
              Map.keys(row) -- ~w(name harness sessions listening agy agy_listen shared clients) ==
                []
            )

      assert %{"agy" => 1, "agy_listen" => 0} = Enum.find(rows, &(&1["name"] == "agy-old"))

      # the hook does not ask for listen: nothing to restart for
      antigravity!(ctx, false, false)
      checks = Hub.Doctor.checks(opts(ctx, %{socket: Hub.Socket.socket_path()}))
      refute Enum.any?(checks, &(&1.id == "antigravity.sessions"))
    end

    test "a name held by Codex's shared background server: said, with what --no-daemon gives",
         ctx do
      {:ok, _} = Hub.register(%{name: "plain-codex", kind: "session", harness: "codex"})
      test = self()

      pid =
        spawn(fn ->
          Hub.Presence.register("plain-codex", false, [], %{}, %{shared: true})
          send(test, :registered)
          Process.sleep(:infinity)
        end)

      assert_receive :registered
      on_exit(fn -> Process.exit(pid, :kill) end)

      checks = Hub.Doctor.checks(opts(ctx, %{socket: Hub.Socket.socket_path()}))

      assert %{found: "1 name(s) online, 0 session(s), 0 listening"} =
               by_id(checks, "sessions.codex")

      assert %{status: :ok, found: found, fix: fix} = by_id(checks, "sessions.codex.shared")

      assert found =~
               "1 of these name(s) belong to a plain `codex` under its shared background server"

      assert found =~ "with no push"
      assert fix =~ "codex --no-daemon"

      assert {:ok, %{"names" => rows}} =
               Hub.Doctor.query(Hub.Socket.socket_path(), 1000, "online")

      assert %{"shared" => 1, "sessions" => 0} = Enum.find(rows, &(&1["name"] == "plain-codex"))
    end

    test "--listen without the call limit off and the background setting: named", ctx do
      antigravity!(ctx, true, true)
      config = Hub.Setup.Antigravity.config_dir(ctx.home)

      write!(
        Path.join(config, "mcp_config.json"),
        Jason.encode!(%{
          "mcpServers" => %{
            "hub" => %{
              "command" => @client,
              "args" => ["mcp", "--harness", "antigravity", "--listen"]
            }
          }
        })
      )

      checks = Hub.Doctor.checks(opts(ctx))
      assert %{status: :warn} = by_id(checks, "antigravity.mcp")
      assert %{status: :warn, found: found} = by_id(checks, "antigravity.listen")
      assert found =~ "timeoutSeconds -1"
    end
  end

  describe "Amp's MCP entry (amp.mcp)" do
    defp amp_settings!(ctx, json),
      do: write!(Path.join(ctx.home, ".config/amp/settings.json"), json)

    defp amp_mcp(ctx), do: by_id(Hub.Doctor.checks(opts(ctx, %{amp: "~/.config/amp"})), "amp.mcp")

    test "none: the `amp mcp add` line setup prints; this client's: ok", ctx do
      File.mkdir_p!(Path.join(ctx.home, ".config/amp"))
      assert %{status: :warn, found: found, fix: fix} = amp_mcp(ctx)
      assert found =~ "no MCP server named hub"
      assert fix == Hub.Setup.Amp.add_line(@client)

      amp_settings!(
        ctx,
        ~s({"amp.mcpServers":{"hub":{"command":"#{@client}","args":["mcp","--harness","amp"]}}})
      )

      assert %{status: :ok, fix: nil} = amp_mcp(ctx)
    end

    test "another install's client, a server setup did not print, a file it cannot read", ctx do
      amp_settings!(
        ctx,
        ~s({"amp.mcpServers":{"hub":{"command":"/old/bin/hub","args":["mcp","--harness","amp"]}}})
      )

      assert %{status: :warn, found: found, fix: fix} = amp_mcp(ctx)
      assert found =~ "runs /old/bin/hub, not #{@client}"
      assert fix == "amp mcp remove hub, then " <> Hub.Setup.Amp.add_line(@client)

      amp_settings!(
        ctx,
        ~s({"amp.mcpServers":{"hub":{"command":"npx","args":["x"],"env":{"TOKEN":"SECRET-VALUE"}}}})
      )

      assert %{status: :warn, found: found, fix: fix} = amp_mcp(ctx)
      assert found =~ "a server named hub that setup did not print (npx)"
      refute found =~ "SECRET-VALUE"
      assert fix =~ "amp mcp remove hub"

      # a token inside the command line itself, or in its arguments: only the first word shows
      amp_settings!(
        ctx,
        ~s({"amp.mcpServers":{"hub":{"command":"env TOKEN=SECRET-IN-COMMAND /x/hub","args":["--key","SECRET-IN-ARGS"]}}})
      )

      assert %{status: :warn, found: found} = amp_mcp(ctx)
      assert found =~ "a server named hub that setup did not print (env …)"
      refute found =~ "SECRET"

      # split before anything is cleaned: a tab or a control character ends the first word too;
      # a first word that sets a variable is not shown at all
      for {command, shown} <- [
            {"env\tTOKEN=SECRET /x/hub", "env …"},
            {"env\u0001TOKEN=SECRET /x/hub", "env …"},
            {"API_KEY=SECRET /x/hub", "…"},
            {"  ", "(empty)"}
          ] do
        amp_settings!(
          ctx,
          JSON.encode!(%{"amp.mcpServers" => %{"hub" => %{"command" => command}}})
        )

        assert %{found: found} = amp_mcp(ctx)
        assert found =~ "did not print (#{shown})"
        refute found =~ "SECRET"
      end

      amp_settings!(ctx, "{not json")
      assert %{status: :warn, found: found, fix: nil} = amp_mcp(ctx)
      assert found =~ "cannot be read"
    end

    test "no Amp: no amp.mcp line", ctx do
      refute Enum.any?(Hub.Doctor.checks(opts(ctx)), &(&1.id == "amp.mcp"))
    end
  end

  describe "sessions: the first message, and clients older than the install" do
    # a connection of `name` held by a process of its own, as the hub registers an attach
    defp present!(name, harness, view, number \\ %{}) do
      # once per name: a second connection of the same name finds it
      _ = Hub.register(%{name: name, kind: "session", harness: harness})
      test = self()

      pid =
        spawn(fn ->
          Hub.Presence.register(name, false, [], number, view)
          send(test, :registered)
          Process.sleep(:infinity)
        end)

      assert_receive :registered
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    defp online(ctx), do: Hub.Doctor.checks(opts(ctx, %{socket: Hub.Socket.socket_path()}))

    test "old mail needs a matching listener; an idle name with none gets a separate warning",
         ctx do
      now = DateTime.utc_now()

      for {name, seconds, status} <- [
            {"delayed", 601, "pending"},
            {"recent", 540, "pending"},
            {"sibling", 900, "pending"},
            {"quiet", 800, "answered"}
          ] do
        {:ok, _} = Hub.register(%{name: name, kind: "session"})
        Hub.Presence.register(name, name != "quiet", ["request"], %{number: "session:a"})

        if name == "sibling" do
          Hub.Presence.register(name, false, [], %{number: "session:b"})
        end

        Hub.repo().insert!(%Hub.Call{
          # The old answer to recent cannot wake its request-only listener.
          from_name: if(status == "answered", do: "recent", else: "asker"),
          from_kind: "session",
          to_name: name,
          to_kind: "session",
          to_session: if(name == "sibling", do: "session:b", else: "session:a"),
          body: "private request",
          status: status,
          inserted_at: DateTime.add(now, -seconds, :second),
          answered_at: if(status == "answered", do: DateTime.add(now, -700, :second)),
          deadline_at: DateTime.add(now, 3600, :second)
        })
      end

      checks = online(ctx)
      assert %{status: :warn, found: delay} = by_id(checks, "sessions.delayed.delayed")
      assert delay =~ "more than 10 minutes"
      assert %{status: :warn, found: idle} = by_id(checks, "sessions.idle.quiet")
      assert idle =~ "nothing listening"

      refute Enum.any?(
               checks,
               &(&1.id in ["sessions.delayed.recent", "sessions.delayed.sibling"])
             )

      refute Hub.Doctor.text(checks) =~ "private request"

      # Same evidence, but a person reads manually, even with a stale presence record.
      for name <- ["quiet", "delayed"] do
        Hub.repo().get_by!(Hub.Endpoint, name: name)
        |> Ecto.Changeset.change(harness: "person")
        |> Hub.repo().update!()
      end

      refute Enum.any?(
               online(ctx),
               &(&1.id in ["sessions.delayed.delayed", "sessions.idle.quiet"])
             )
    end

    test "a `codex --no-daemon` before its first message: no session yet, and what to do", ctx do
      present!("fresh-codex", "codex", %{role: "mcp", client: "agent-hub 2 (commit abc)"})

      assert %{status: :ok, found: found, fix: fix} = by_id(online(ctx), "sessions.codex")

      assert found =~
               "1 name(s) online, 0 session(s), 0 listening; 1 of these name(s) have no session yet (fresh-codex)"

      assert found =~ "gets push only from then on"
      assert fix =~ "type one message in that Codex session"
    end

    test "names whose MCP servers or listeners run an older client: by harness, with what brings each to the new one",
         ctx do
      mine = "agent-hub 2 (commit abc)"
      present!("alpha", "claude", %{role: "mcp", client: "agent-hub 1 (commit old)"})
      present!("alpha", "claude", %{role: "listener", client: mine})
      present!("beta", "amp", %{role: "listener", client: "agent-hub 1 (commit old)"})
      present!("gamma", "codex", %{role: "mcp", client: mine})

      checks = online(ctx)
      assert %{status: :warn, found: found, fix: fix} = by_id(checks, "sessions.clients")

      assert found ==
               "2 name(s) run a hub client other than this install's (#{mine}): " <>
                 "amp: beta (listener); claude: alpha (MCP server)"

      refute found =~ "agent-hub 1"
      assert fix =~ "Amp: restart Amp"
      assert fix =~ "Claude Code: a listener takes the new client at its next delivery"
      refute fix =~ "Codex"
    end

    test "every client this install's: no line", ctx do
      present!("gamma", "codex", %{role: "mcp", client: "agent-hub 2 (commit abc)"})
      refute Enum.any?(online(ctx), &(&1.id == "sessions.clients"))
    end

    test "an attach's role and build reach the `online` answer; one not in the build's form does not",
         ctx do
      _a = Hub.Test.Helpers.attach("delta", role: "listener", client: "agent-hub 2 (commit abc)")
      _b = Hub.Test.Helpers.attach("delta", role: "boss", client: "cli\n2")

      assert {:ok, %{"names" => rows}} =
               Hub.Doctor.query(Hub.Socket.socket_path(), 1000, "online")

      %{"clients" => clients} = Enum.find(rows, &(&1["name"] == "delta"))

      assert Enum.sort_by(clients, &inspect/1) ==
               Enum.sort_by(
                 [
                   %{"role" => "listener", "client" => "agent-hub 2 (commit abc)"},
                   %{"role" => nil, "client" => nil}
                 ],
                 &inspect/1
               )

      _ = ctx
    end
  end

  describe "the caller's name (from `hub doctor`)" do
    defp caller(ctx, json), do: Hub.Doctor.checks(opts(ctx, %{caller_name: json}))

    test "the client's line, as it sent it", ctx do
      json =
        ~s|{"id":"caller.name","status":"warn","found":"HUB_NAME (x) is not used here","fix":"give the command --as NAME"}|

      assert %{
               status: :warn,
               found: "HUB_NAME (x) is not used here",
               fix: "give the command --as NAME"
             } =
               by_id(caller(ctx, json), "caller.name")
    end

    test "none, or not in the client's form: no line", ctx do
      for json <- [
            nil,
            "not json",
            ~s({"id":"other","status":"ok","found":"x"}),
            ~s({"id":"caller.name","status":"fail","found":"x"}),
            ~s({"id":"caller.name","status":"ok","found":"two\nlines"}),
            ~s({"id":"caller.name","status":"ok","found":"x","fix":7})
          ] do
        refute Enum.any?(caller(ctx, json), &(&1.id == "caller.name")), inspect(json)
      end
    end
  end

  describe "the data folder" do
    test "no line for the database, an unrelated backup or the log", ctx do
      for name <- ~w(hub.db hub.db-wal hub.db.mine.bak hub.setup),
          do: write!(Path.join(ctx.data, name), String.duplicate("x", 500_000))

      write!(Path.join(ctx.data, "logs/hub.log"), "a line\n")
      assert data_lines(Hub.Doctor.checks(opts(ctx))) == []
    end

    test "a crash dump: its size and date, that it may hold calls' text, and the rm line", ctx do
      data = Path.join(ctx.home, "Library/Application Support/agent-hub")
      dump = Path.join(data, "erl_crash.dump")
      write!(dump, String.duplicate("x", 250_000))
      checks = Hub.Doctor.checks(opts(ctx, %{data_dir: data}))

      assert by_id(checks, "data.crash_dump") == %{
               id: "data.crash_dump",
               status: :warn,
               found:
                 "~/Library/Application Support/agent-hub/erl_crash.dump: a crash dump of an earlier hub, " <>
                   "0.3 MB, from #{date(stamp(dump))}; it may hold calls' text",
               fix:
                 "keep it for a bug report if you want one, then remove it: " <>
                   "rm ~/'Library/Application Support/agent-hub/erl_crash.dump'"
             }

      # a warning, not a failure
      refute Enum.any?(data_lines(checks), &(&1.status == :fail))
    end

    test "a dump outside the home is named by its whole path; a small one is under 0.1 MB", ctx do
      write!(Path.join(ctx.data, "erl_crash.dump"), "x")
      check = by_id(Hub.Doctor.checks(opts(ctx)), "data.crash_dump")

      assert check.found =~
               ~r/erl_crash\.dump: a crash dump of an earlier hub, under 0\.1 MB, from /

      assert check.fix =~ ~r/then remove it: rm '?#{Regex.escape(ctx.data)}\/erl_crash\.dump'?$/
    end

    test "a folder or a link with the dump's name is not a dump: no line", ctx do
      File.mkdir_p!(Path.join(ctx.data, "erl_crash.dump"))
      assert data_lines(Hub.Doctor.checks(opts(ctx))) == []

      File.rmdir!(Path.join(ctx.data, "erl_crash.dump"))
      write!(Path.join(ctx.tmp_dir, "elsewhere"), "x")
      File.ln_s!(Path.join(ctx.tmp_dir, "elsewhere"), Path.join(ctx.data, "erl_crash.dump"))
      assert data_lines(Hub.Doctor.checks(opts(ctx))) == []
    end

    test "two automatic copies are normal unless an upgrade is unfinished", ctx do
      row = fn -> by_id(Hub.Doctor.checks(opts(ctx)), "data.copies") end
      write!(Path.join(ctx.data, "hub.db.schema-1.bak"), "x")
      assert %{status: :ok, fix: nil} = row.()
      write!(Path.join(ctx.data, "hub.db.schema-2.bak"), "x")
      assert %{status: :ok, fix: nil, found: found} = row.()
      assert found =~ "2 database copies in #{ctx.data} take under 0.1 MB"
      write!(Path.join(ctx.data, "hub.db.schema-3.bak"), "x")
      assert %{status: :warn, fix: "check the calls" <> _} = row.()
      File.rm!(Path.join(ctx.data, "hub.db.schema-3.bak"))
      write!(Path.join(ctx.data, "hub.db.upgrading"), "marker")
      assert %{status: :warn, fix: "an upgrade is unfinished: keep them all"} = row.()
    end

    test "counts unreadable copies and old temporary databases, not active copies or links",
         ctx do
      old = Path.join(ctx.data, ".backup-0123456789ABCDEF")
      write!(Path.join(old, "db"), String.duplicate("x", 100_000))
      File.touch!(Path.join(old, "db"), System.os_time(:second) - 90_000)
      File.ln_s!(old, Path.join(ctx.data, ".backup-0123456789ABCXYZ"))
      write!(Path.join(ctx.data, ".backup-0123456789ABCDXY/db"), "x")
      name = "hub.db.schema-1.bak.unreadable-123-2"
      write!(Path.join(ctx.data, name), String.duplicate("x", 200_000))
      assert %{status: :warn, found: found} = by_id(Hub.Doctor.checks(opts(ctx)), "data.copies")

      assert found ==
               "2 database copies in #{ctx.data} take 0.3 MB: #{Path.basename(old)}/db, #{name}"
    end

    test "automatic and manual copies: how many, their size, the four oldest names", ctx do
      # dated in order, pre.9 the oldest: shown by date, not by name
      for {v, i} <- Enum.with_index(~w(pre.9 pre.10 pre.11 pre.12 pre.13 pre.14)) do
        path = Path.join(ctx.data, "hub.db.before-0.1.0-#{v}")
        write!(path, String.duplicate("x", 600_000))
        File.touch!(path, 1_765_000_000 + i * 86_400)
      end

      for name <-
            ~w(hub.db.0.1.0-pre.36-abcdef0.bak hub.db.schema-123.bak
                     hub.db.schema-123.20261228-181101-2.bak hub.db.0.1.0-pre.36-abcdef0.20261228-181101.unfinished.bak),
          do: write!(Path.join(ctx.data, name), String.duplicate("x", 100_000))

      # not copies of a regular file: a folder and a link with the name
      File.mkdir_p!(Path.join(ctx.data, "hub.db.before-dir"))
      File.ln_s!("hub.db", Path.join(ctx.data, "hub.db.before-link"))

      assert by_id(Hub.Doctor.checks(opts(ctx)), "data.copies") == %{
               id: "data.copies",
               status: :warn,
               found:
                 "10 database copies in #{ctx.data} take 4.0 MB: " <>
                   "hub.db.before-0.1.0-pre.9, hub.db.before-0.1.0-pre.10, " <>
                   "hub.db.before-0.1.0-pre.11, hub.db.before-0.1.0-pre.12 and 6 more",
               fix:
                 "check the calls before removing any copy by hand; never remove a copy during an upgrade"
             }
    end

    test "one copy: said as one", ctx do
      write!(Path.join(ctx.data, "hub.db.before-0.1.0-pre.36"), "x")

      assert %{status: :warn, found: found} = by_id(Hub.Doctor.checks(opts(ctx)), "data.copies")

      assert found ==
               "1 database copy in #{ctx.data} takes under 0.1 MB: hub.db.before-0.1.0-pre.36"
    end

    test "an older hub's ledger in a folder with a garbled name: both names and the command",
         ctx do
      data = Path.join(ctx.home, "dáta-č")
      # each byte of the name as a character of its own ("č" gives a control character)
      old = Path.join(ctx.home, :unicode.characters_to_binary("dáta-č", :latin1, :utf8))
      write!(Path.join(data, "hub.db"), "new")
      write!(Path.join(old, "hub.db"), "old")

      check =
        by_id(
          Hub.Doctor.checks(opts(ctx, %{data_dir: data, os: {:unix, :linux}})),
          "data.garbled"
        )

      assert check.status == :warn
      assert check.found =~ "calls and names in ~/dÃ¡ta-Ä?: "
      assert check.found =~ "read the name of ~/dáta-č wrongly"

      # the home as ~ in the command too, and it runs
      refute check.fix =~ ctx.home
      [_, command] = Regex.run(~r/run `(.+?)`/, check.fix)
      assert {"", 0} = System.cmd("sh", ["-c", command], env: [{"HOME", ctx.home}])
      assert File.read!(Path.join(data, "hub.db")) == "old"
    end

    test "a data folder that is not there: no line", ctx do
      assert data_lines(Hub.Doctor.checks(opts(ctx, %{data_dir: Path.join(ctx.tmp_dir, "none")}))) ==
               []
    end
  end

  describe "the caller" do
    test "a folder in `hub listen off`'s list covers the current folder", ctx do
      file = Path.join([ctx.data, "hub", "listen-off", "folders"])
      # Use a parent outside the home so the suggested command never abbreviates it to ~.
      {real, 0} = System.cmd("pwd", ["-P"], cd: ctx.tmp_dir)
      write!(file, real)
      File.chmod!(file, 0o600)

      assert %{status: :warn, fix: fix} = by_id(Hub.Doctor.checks(opts(ctx)), "caller.listen")

      assert fix ==
               "/prefix/bin/hub listen on #{String.trim(real)} (it and every folder below it)"
    end

    test "a list others can write is not read: the hook listens nowhere", ctx do
      file = Path.join([ctx.data, "hub", "listen-off", "folders"])
      write!(file, "/elsewhere\n")
      File.chmod!(file, 0o622)

      assert %{status: :fail, found: found} = by_id(Hub.Doctor.checks(opts(ctx)), "caller.listen")
      assert found =~ "writable by group or others"
    end

    test "the folder is matched by its real path too (the list holds real paths)", ctx do
      file = Path.join([ctx.data, "hub", "listen-off", "folders"])
      # as `hub listen off` writes it: the real path (/tmp is a link on macOS)
      {real, 0} = System.cmd("pwd", ["-P"], cd: ctx.work)
      write!(file, real)
      File.chmod!(file, 0o600)
      link = Path.join(ctx.tmp_dir, "via-link")
      File.ln_s!(ctx.work, link)

      assert %{status: :warn} = by_id(Hub.Doctor.checks(opts(ctx, %{dir: link})), "caller.listen")
    end

    # macOS keeps a name as its maker wrote it: "č" as one character, or as "c" and a caron. An
    # older client wrote the list from a name typed or dropped in a shell, in the second form.
    if :os.type() == {:unix, :darwin} do
      test "a folder beyond ASCII is matched in either of its spellings", ctx do
        file = Path.join([ctx.data, "hub", "listen-off", "folders"])
        {real, 0} = System.cmd("pwd", ["-P"], cd: ctx.work)
        dir = Path.join(String.trim(real), "projekt-č")
        File.mkdir_p!(dir)

        for listed <- [:nfc, :nfd], asked <- [:nfc, :nfd] do
          write!(file, String.normalize(dir, listed) <> "\n")
          File.chmod!(file, 0o600)
          checks = Hub.Doctor.checks(opts(ctx, %{dir: String.normalize(dir, asked)}))
          assert {listed, asked, :warn} == {listed, asked, by_id(checks, "caller.listen").status}
        end
      end
    end

    test "HUB_LISTEN=off here is named, without printing the environment", ctx do
      checks = Hub.Doctor.checks(opts(ctx, %{hub_listen: "off"}))
      assert %{status: :warn} = by_id(checks, "caller.listen_env")
      assert %{status: :ok} = by_id(checks, "caller.listen")
    end
  end

  describe "it changes nothing" do
    # every path under `root` with its type, size, mode and times
    defp listing(root) do
      for path <- [root | Path.wildcard(Path.join(root, "**"), match_dot: true)] do
        {:ok, s} = File.lstat(path, time: :posix)
        {path, s.type, s.size, s.mode, s.mtime, s.ctime}
      end
      |> Enum.sort()
    end

    test "the throwaway home and data folder are the same after a run", ctx do
      # something of every harness in place, some of it wrong
      File.mkdir_p!(Path.join(ctx.home, ".claude/skills"))

      File.ln_s!(
        Path.join(ctx.tmp_dir, "gone/skills/hub"),
        Path.join(ctx.home, ".claude/skills/hub")
      )

      {:ok, text, _} = Hub.Setup.Hooks.add(nil, @client)
      write!(Path.join(ctx.home, ".claude/settings.json"), text)
      write!(Path.join(ctx.home, ".codex/config.toml"), "")
      File.mkdir_p!(Path.join(ctx.home, ".config/amp"))
      File.mkdir_p!(Hub.Setup.Antigravity.config_dir(ctx.home))
      write!(Path.join(ctx.data, "hub-setup.json"), ~s({"mode":"link"}\n))

      before = listing(ctx.tmp_dir)
      checks = Hub.Doctor.checks(opts(ctx, %{amp: "~/.config/amp"}))
      assert length(checks) > 10
      assert listing(ctx.tmp_dir) == before
    end

    test "against the running hub: an answer, and its tables and presence unchanged", ctx do
      tables = fn ->
        %{rows: names} =
          Hub.Repo.query!(
            "select name from sqlite_master where type = 'table' and name like 'hub%' order by name"
          )

        for [name] <- names, do: {name, Hub.Repo.query!(~s(select * from "#{name}")).rows}
      end

      # every entry of the hub's presence registry: names, waits, listens
      presence = fn ->
        Registry.select(Hub.Presence, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])
        |> Enum.sort()
      end

      # an endpoint whose program this hub does not have
      codex = Application.get_env(:hub, :codex_bin)
      Application.put_env(:hub, :codex_bin, "no-such-codex")

      on_exit(fn ->
        if codex,
          do: Application.put_env(:hub, :codex_bin, codex),
          else: Application.delete_env(:hub, :codex_bin)
      end)

      {:ok, _} =
        Hub.register(%{
          name: "codex-a",
          kind: "codex_thread",
          address: "01a2b3c4-0000-7000-8000-000000000002",
          cwd: ctx.tmp_dir
        })

      before = {tables.(), presence.()}
      checks = Hub.Doctor.checks(opts(ctx, %{socket: Hub.Socket.socket_path()}))

      assert %{status: :warn, found: programs} = by_id(checks, "hub.programs")

      assert programs =~
               "`no-such-codex` NOT found on its PATH, so it cannot run a turn for codex-a"

      assert %{status: :ok} = by_id(checks, "hub.answers")
      assert %{status: files_status, found: files} = by_id(checks, "hub.open_files")
      assert files_status in [:ok, :warn]
      assert files =~ ~r/^[1-9]\d* of [1-9]\d* files open in the hub$/
      assert %{status: s, fix: fix} = by_id(checks, "hub.build")
      assert s in [:ok, :warn]
      if s == :warn, do: assert(fix =~ ~r/\Aafter an upgrade the hub restarts itself/)
      assert %{status: :ok} = by_id(checks, "hub.wake_cap")
      assert %{status: :ok} = by_id(checks, "hub.reclaims")
      assert %{status: :ok} = by_id(checks, "hub.idle_reminder")
      # the question `online` was answered too
      assert Enum.any?(checks, &(&1.id =~ ~r/\Asessions/ and &1.status == :ok))
      assert {tables.(), presence.()} == before
    end
  end

  describe "Codex's trust of the hub's hooks" do
    defp codex_hooks!(ctx, before \\ []) do
      {:ok, text, _} = Hub.Setup.Hooks.add(nil, Hub.Setup.Hooks.command(@client, :codex), :codex)
      json = Jason.decode!(text)

      json =
        update_in(json, ["hooks", "SessionStart"], &(before ++ &1))

      path = Path.join(ctx.home, ".codex/hooks.json")
      write!(path, Jason.encode!(json))
      {path, json}
    end

    defp trusted(path, json, event, gi, extra \\ "") do
      hook = json |> get_in(["hooks", event]) |> Enum.at(gi)
      hash = Hub.Setup.CodexTrust.hash(event, hook, hd(hook["hooks"]))
      label = event |> String.replace(~r/(?<!^)([A-Z])/, "_\\1") |> String.downcase()

      "[hooks.state.#{Jason.encode!("#{path}:#{label}:#{gi}:0")}]\ntrusted_hash = #{Jason.encode!(hash)}\n" <>
        extra
    end

    test "both trusted: ok; one not: named, with /hooks and t", ctx do
      {path, json} = codex_hooks!(ctx)
      config = Path.join(ctx.home, ".codex/config.toml")

      write!(
        config,
        trusted(path, json, "SessionStart", 0) <> trusted(path, json, "UserPromptSubmit", 0)
      )

      assert %{status: :ok, found: found} = by_id(Hub.Doctor.checks(opts(ctx)), "codex.trust")
      assert found =~ "Codex trusts the hub's hooks (SessionStart, UserPromptSubmit)"

      write!(config, trusted(path, json, "SessionStart", 0))

      assert %{status: :warn, found: found, fix: fix} =
               by_id(Hub.Doctor.checks(opts(ctx)), "codex.trust")

      assert found =~ "hub hooks not trusted: UserPromptSubmit; Codex skips them without a word"
      assert fix =~ "in Codex: /hooks, then t"
    end

    test "a hook put before ours moves its place: trusted no more; turned off: named", ctx do
      other = %{"hooks" => [%{"type" => "command", "command" => "echo hi"}]}
      {path, json} = codex_hooks!(ctx)
      config = Path.join(ctx.home, ".codex/config.toml")
      trust = trusted(path, json, "SessionStart", 0) <> trusted(path, json, "UserPromptSubmit", 0)
      {_path, _} = codex_hooks!(ctx, [other])
      write!(config, trust)

      assert %{status: :warn, found: found} = by_id(Hub.Doctor.checks(opts(ctx)), "codex.trust")
      assert found =~ "not trusted: SessionStart"

      {path, json} = codex_hooks!(ctx)

      write!(
        config,
        trusted(path, json, "SessionStart", 0, "enabled = false\n") <>
          trusted(path, json, "UserPromptSubmit", 0)
      )

      assert %{status: :warn, found: found, fix: fix} =
               by_id(Hub.Doctor.checks(opts(ctx)), "codex.trust")

      assert found =~ "turned off in Codex: SessionStart"
      assert fix =~ "space"
    end

    test "a record it cannot read: cannot tell, and the fix says what to do", ctx do
      codex_hooks!(ctx)
      write!(Path.join(ctx.home, ".codex/config.toml"), "[hooks.state\n")

      assert %{status: :skipped, found: found, fix: fix} =
               by_id(Hub.Doctor.checks(opts(ctx)), "codex.trust")

      assert found =~ "cannot tell whether Codex trusts the hub's hooks"
      assert fix =~ "if they do nothing: in Codex: /hooks, then t"
    end
  end

  test "the text and the JSON", ctx do
    checks = Hub.Doctor.checks(opts(ctx))
    text = Hub.Doctor.text(checks)

    assert text =~ ~r/^fail     hub\.socket +.+$/m
    assert text =~ ~r/^ +fix: start the hub: `hubd start`$/m
    assert text =~ ~r/\d+ ok, \d+ warn, \d+ fail, \d+ skipped\z/

    assert %{"ok" => false, "checks" => list} = Jason.decode!(Hub.Doctor.json(checks))
    assert %{"id" => "hub.socket", "status" => "fail", "found" => _, "fix" => _} = hd(list)
    assert length(list) == length(checks)

    no_fail = Enum.reject(checks, &(&1.status == :fail))
    assert %{"ok" => true} = Jason.decode!(Hub.Doctor.json(no_fail))
  end

  describe "the command's arguments" do
    test "a usage error exits 2, under mix and from a release; --dir must be a folder", ctx do
      for argv <- [["--bogus"], ["extra"], ["--dir", Path.join(ctx.tmp_dir, "none")]] do
        error = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Doctor.flags!(argv) end
        # Mix.raise/2 keeps `exit_status` here
        assert error.mix == 2
        assert error.message =~ "usage: mix hub.doctor [--dir DIR] [--json]"
      end

      assert %{dir: dir, json: true} = Mix.Tasks.Hub.Doctor.flags!(["--dir", ctx.work, "--json"])
      assert dir == ctx.work

      Application.put_env(:hub, :cli_via, :release)
      on_exit(fn -> Application.delete_env(:hub, :cli_via) end)

      err =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert Hub.ReleaseCLI.main(["hub.doctor", "--bogus"]) == 2
        end)

      assert err =~ "usage: hubctl hub.doctor [--dir DIR] [--json]"
    end
  end
end
