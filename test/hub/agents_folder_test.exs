defmodule Hub.AgentsFolderTest do
  # The folder of a session in `agents`: every attach carries the client's working folder,
  # the hub keeps it for a session (a `cli` attach only fills an empty one), and `agents`
  # shows it as `folder`, the home directory as `~`; it is not sent to peers. And `hub agents`
  # for a person: a table at a terminal, the JSON as before when piped or with --json.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Endpoint

  # the client's modules, for its table
  @compile {:no_warn_undefined, [AgentList, HubCli, HubMcp, HubName, HubProcs]}

  # the client cases start an `elixir` each
  @moduletag timeout: 180_000

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()
  # Nothing from the test's own surroundings picks the name: no HUB_NAME, no Rex pane.
  # Nor does the session that runs the tests (its socket, home, harness ids or git): every
  # client gets --socket and the suite's own git setting.
  @clean for(
           k <-
             ~w(HUB_NAME REX_BLOCK REX_SESSION REX_SERVER HUB_SOCKET HUB_HOME
                   CLAUDE_CODE_SESSION_ID CLAUDECODE CODEX_THREAD_ID HUB_HEADLESS_TURN
                   GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR),
           do: {k, nil}
         ) ++ [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp cwd(name), do: ep(name).cwd
  defp ep(name), do: Hub.repo().get_by!(Endpoint, name: name)

  defp listed(name), do: Enum.find(Hub.directory(), &(&1.name == name))

  # A folder that exists, as the client's File.cwd/0 reports it (symlinks resolved).
  defp tmp_dir(tag) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "hub-folder-#{tag}-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    Endpoint.real_path(dir)
  end

  describe "the hub" do
    test "a session's folder: stored at its first attach, listed as `folder`, home as ~" do
      home = System.user_home!()
      attach("f-a", folder: Path.join(home, "work/app"))
      assert cwd("f-a") == Path.join(home, "work/app")
      assert %{folder: "~/work/app"} = listed("f-a")

      attach("f-home", folder: home)
      assert %{folder: "~"} = listed("f-home")

      attach("f-abs", folder: "/srv/app")
      assert %{folder: "/srv/app"} = listed("f-abs")

      # a folder that only starts with the home's name is not under it
      attach("f-near", folder: home <> "x/app")
      assert %{folder: folder} = listed("f-near")
      assert folder == home <> "x/app"

      # none sent (an older client): no `folder` key at all, as before
      attach("f-none")
      refute Map.has_key?(listed("f-none"), :folder)
      assert %{"folder" => "~/work/app"} = agents_json("f-a")
    end

    test "the latest attach's folder; a cli attach never replaces one, only fills an empty one" do
      sock = attach("f-b", folder: "/w/one", harness: "claude")
      :gen_tcp.close(sock)
      attach("f-b", folder: "/w/two", harness: "claude") |> :gen_tcp.close()
      assert cwd("f-b") == "/w/two"

      # a `hub` command under the name from another folder (a person's terminal)
      attach("f-b", folder: "/elsewhere", harness: "cli") |> :gen_tcp.close()
      assert cwd("f-b") == "/w/two"

      # an attach that sends none (an older client) keeps it
      attach("f-b", harness: "claude") |> :gen_tcp.close()
      assert cwd("f-b") == "/w/two"

      # read-only attaches (`agents`, `whoami`, `status`) write nothing
      attach("f-b", folder: "/w/read", harness: "claude", register: false) |> :gen_tcp.close()
      assert cwd("f-b") == "/w/two"

      # a name only `hub` commands used so far: the first cli attach fills it
      attach("f-c", harness: "cli") |> :gen_tcp.close()
      assert cwd("f-c") == nil
      attach("f-c", folder: "/w/cli", harness: "cli") |> :gen_tcp.close()
      assert cwd("f-c") == "/w/cli"
      attach("f-c", folder: "/w/cli-2", harness: "cli") |> :gen_tcp.close()
      assert cwd("f-c") == "/w/cli"

      # a new name's first attach takes it from any client
      attach("f-d", folder: "/w/new", harness: "cli") |> :gen_tcp.close()
      assert cwd("f-d") == "/w/new"
    end

    test "a folder that is no absolute UTF-8 path without control characters is not stored; the attach goes on" do
      for {bad, i} <-
            Enum.with_index([
              "relative/dir",
              "",
              "/a\nb",
              "/a\e[31m",
              "/a\u0085b",
              "/a\u202Eb",
              "/a\u200Bb",
              "/a\u2028b",
              "/" <> String.duplicate("a", 1024),
              "/" <> String.duplicate("é", 512),
              42,
              ["/a"]
            ]) do
        name = "f-bad-#{i}"
        sock = attach(name, folder: bad)
        assert is_port(sock), inspect(bad)
        assert cwd(name) == nil, inspect(bad)
      end

      # 1,024 bytes is still kept
      long = "/" <> String.duplicate("a", 1023)
      attach("f-long", folder: long)
      assert cwd("f-long") == long
    end

    test "a name the hub chooses from the folder gets the folder too, and a reclaim takes the new one" do
      agent = %{
        "pid" => 4_000_000 + System.unique_integer([:positive]),
        "started" => "Thu Jan  1 00:00:00 1970",
        "base" => "proj-f"
      }

      {:ok, sock} =
        :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
          :binary,
          packet: :line,
          active: false
        ])

      send_line(sock, %{
        "type" => "attach",
        "harness" => "claude",
        "agent" => agent,
        "folder" => "/w/proj-f"
      })

      assert %{"type" => "welcome", "name" => "proj-f"} = recv(sock)
      assert cwd("proj-f") == "/w/proj-f"
      :gen_tcp.close(sock)
      eventually(fn -> not Hub.Presence.online?("proj-f") end)

      # its agent is gone (a dead pid): the next agent there reclaims the name, with its folder
      other = %{agent | "pid" => agent["pid"] + 1}

      {:ok, sock} =
        :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
          :binary,
          packet: :line,
          active: false
        ])

      send_line(sock, %{
        "type" => "attach",
        "harness" => "claude",
        "agent" => other,
        "folder" => "/w/proj-f-2"
      })

      assert %{"type" => "welcome", "name" => "proj-f"} = recv(sock)
      assert cwd("proj-f") == "/w/proj-f-2"
    end

    test "an Amp or Codex thread keeps the folder its turns run in; an attach under its name does not change it" do
      dir = tmp_dir("thread")

      {:ok, _} =
        Hub.register(%{
          name: "amp-f",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f2",
          cwd: dir
        })

      attach("amp-f", folder: "/somewhere/else", harness: "amp") |> :gen_tcp.close()
      assert cwd("amp-f") == dir
      assert %{folder: ^dir, kind: "amp_thread"} = listed("amp-f")
    end

    test "the project comes with the folder: the folder when none is sent, changed with it" do
      attach("p-a", folder: "/r/app/.claude/worktrees/x", project: "/r/app") |> :gen_tcp.close()
      assert %{cwd: "/r/app/.claude/worktrees/x", project: "/r/app"} = ep("p-a")

      # none sent, or an odd one: the folder
      attach("p-b", folder: "/r/b") |> :gen_tcp.close()
      assert ep("p-b").project == "/r/b"
      attach("p-c", folder: "/r/c", project: "relative") |> :gen_tcp.close()
      assert ep("p-c").project == "/r/c"
      # no folder, no project
      attach("p-d", project: "/r/d") |> :gen_tcp.close()
      assert %{cwd: nil, project: nil} = ep("p-d")

      # a cli attach elsewhere changes neither; the session's own client both
      attach("p-a", folder: "/q", project: "/q", harness: "cli") |> :gen_tcp.close()
      assert %{cwd: "/r/app/.claude/worktrees/x", project: "/r/app"} = ep("p-a")
      attach("p-a", folder: "/s/api", harness: "claude") |> :gen_tcp.close()
      assert %{cwd: "/s/api", project: "/s/api"} = ep("p-a")
    end

    test "agents marks `here` the entries in the caller's project, never the caller itself" do
      attach("h-root", folder: "/r/app", project: "/r/app") |> :gen_tcp.close()

      attach("h-tree", folder: "/r/app/.claude/worktrees/x", project: "/r/app")
      |> :gen_tcp.close()

      attach("h-other", folder: "/r/api", project: "/r/api") |> :gen_tcp.close()
      attach("h-none") |> :gen_tcp.close()

      {:ok, _} =
        Hub.register(%{
          name: "amp",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f3",
          cwd: tmp_dir("amp-here")
        })

      here = fn sock ->
        # with the offline ones seen today, as `hub agents` in a terminal asks
        {text, false} = call_tool(sock, "agents", %{"full" => true})
        for e <- JSON.decode!(text)["endpoints"], e["here"] == true, do: e["name"]
      end

      me = attach("h-me", folder: "/r/app/lib", project: "/r/app")
      assert Enum.sort(here.(me)) == ["h-root", "h-tree"]

      # its own entry is left out; read-only (`hub agents`) attaches mark by their own project
      tree = attach("h-tree", folder: "/r/app/.claude/worktrees/x", project: "/r/app")
      assert Enum.sort(here.(tree)) == ["h-me", "h-root"]
      look = attach("h-look", folder: "/r/api/x", project: "/r/api", register: false)
      assert here.(look) == ["h-other"]

      # an older client (no folder): nothing is here
      old = attach("h-old")
      assert here.(old) == []

      # a thread by the folder its turns run in
      thread = attach("h-thread", folder: ep("amp").cwd)
      assert here.(thread) == ["amp"]

      # a session's name that became a thread: by where its turns run, not its old project
      attach("h-was", folder: "/r/app", project: "/r/app") |> :gen_tcp.close()
      eventually(fn -> not Hub.Presence.online?("h-was") end)

      {:ok, _} =
        Hub.register(%{
          name: "h-was",
          kind: "codex_thread",
          address: "019a0000-0000-7000-8000-000000000000",
          cwd: tmp_dir("was")
        })

      assert "h-was" not in here.(me)

      # home (or /) is no project: sessions there are nobody's `here`, nor is anyone theirs
      home = System.user_home!()
      attach("h-home", folder: home, project: home) |> :gen_tcp.close()
      attach("h-root-dir", folder: "/", project: "/") |> :gen_tcp.close()
      at_home = attach("h-home2", folder: home, project: home)
      assert here.(at_home) == []

      refute "h-home" in here.(
               attach("h-under", folder: Path.join(home, "x"), project: Path.join(home, "x"))
             )

      # what `Hub.directory/0` gives (prompts, peers) has no `here`
      refute Enum.any?(Hub.directory(), &Map.has_key?(&1, :here))
    end

    # an older client's project came from git as the system keeps the name, "č" as "c" and a
    # caron; this one's is as OTP gives it. On macOS the two are one folder, elsewhere two.
    test "`here` in a folder beyond ASCII: macOS's two spellings of it are one project" do
      kept = String.normalize("/r/projekt-č", :nfd)
      attach("h-older", folder: "/r/projekt-č", project: kept) |> :gen_tcp.close()
      me = attach("h-newer", folder: "/r/projekt-č", project: "/r/projekt-č")

      {text, false} = call_tool(me, "agents", %{"full" => true})
      here = for e <- JSON.decode!(text)["endpoints"], e["here"] == true, do: e["name"]
      assert here == if(:os.type() == {:unix, :darwin}, do: ["h-older"], else: [])
    end

    test "a peer asking for this machine's directory gets no folder" do
      attach("f-peer", folder: "/w/private")
      {uid, 0} = System.cmd("id", ["-u"])

      me = %{
        "principal" => %{"transport" => "unix", "uid" => String.to_integer(String.trim(uid))}
      }

      assert {:ok, %{"endpoints" => list}} =
               Hub.Peers.handle_action("agent_hub", %{"op" => "directory"}, me)

      e = Enum.find(list, &(&1.name == "f-peer"))
      assert e && not Map.has_key?(e, :folder)
      refute inspect(list) =~ "/w/private"
    end
  end

  # the `agents` tool's JSON, as an agent gets it, for one name
  defp agents_json(name) do
    sock = attach("f-reader")
    {text, false} = call_tool(sock, "agents", %{})
    :gen_tcp.close(sock)
    JSON.decode!(text)["endpoints"] |> Enum.find(&(&1["name"] == name))
  end

  describe "the client" do
    defp hub(args, opts) do
      System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path() | args],
        env: @clean ++ Keyword.get(opts, :env, []),
        cd: Keyword.get(opts, :cd, File.cwd!()),
        stderr_to_stdout: true
      )
    end

    test "every attach sends the folder it runs in: a command fills it, another command's folder does not replace it" do
      one = tmp_dir("one")
      two = tmp_dir("two")

      {_, 0} = hub(["--as", "f-cli", "inbox"], cd: one)
      assert cwd("f-cli") == one

      {_, 0} = hub(["--as", "f-cli", "inbox"], cd: two)
      assert cwd("f-cli") == one

      # the session's own client (any harness but cli) moves it
      {_, 0} = hub(["--as", "f-cli", "--harness", "claude", "inbox"], cd: two)
      assert cwd("f-cli") == two
    end

    test "the MCP server sends its folder" do
      dir = tmp_dir("mcp")

      # Claude Code's with --push (channels) too: only Amp's plugin client sends none
      port =
        mcp_port("f-mcp", dir, ["--harness", "claude", "--push"], [], fn port ->
          assert %{"result" => %{"instructions" => instructions}} =
                   rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})

          assert instructions =~ HubMcp.pick_session()
        end)

      assert is_port(port)
      assert cwd("f-mcp") == dir
    end

    # An MCP server of the real script in DIR, attached (it has answered a `whoami`) when this
    # returns; FIRST, if given, runs on the port before that.
    defp mcp_port(name, dir, args, env \\ [], first \\ nil) do
      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          {:cd, dir},
          args: [@client, "mcp", "--as", name, "--socket", Hub.Socket.socket_path() | args],
          env:
            Enum.map(@clean ++ env, fn {k, v} ->
              {~c"#{k}", if(v, do: ~c"#{v}", else: false)}
            end)
        ])

      on_exit(fn -> if Port.info(port), do: Port.close(port) end)

      if first,
        do: first.(port),
        else: rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})

      assert %{"result" => _} =
               rpc(port, 2, "tools/call", %{"name" => "whoami", "arguments" => %{}})

      port
    end

    # Amp: the thread's own MCP server runs in its workspace, the inbox plugin's client
    # (`mcp --harness amp --push`, started as priv/amp/hub-inbox.ts starts it) in Amp's plugins
    # folder; both attach under the thread's name, the plugin's again after every hub restart.
    @tag timeout: 5 * child_wait_ms()
    test "an Amp thread's folder is its MCP server's, whichever of its two clients attaches last" do
      workspace = tmp_dir("amp-workspace")
      plugins = tmp_dir("amp-plugins")

      server = mcp_port("f-amp", workspace, ["--harness", "amp"])
      assert cwd("f-amp") == workspace

      plugin =
        mcp_port("f-amp", plugins, ["--harness", "amp", "--push"], [
          {"HUB_PUSH_KINDS", "request,answer"}
        ])

      assert %{cwd: ^workspace, project: ^workspace} = ep("f-amp")

      # the plugin's client first (a thread whose MCP server starts later, or a hub restart
      # the plugin's client reconnects from first): no folder until the server comes
      Port.close(plugin)
      Port.close(server)
      await_child(fn -> not Hub.Presence.online?("f-amp") end)

      _plugin = mcp_port("f-amp2", plugins, ["--harness", "amp", "--push"])
      assert %{cwd: nil, project: nil} = ep("f-amp2")
      _server = mcp_port("f-amp2", workspace, ["--harness", "amp"])
      assert cwd("f-amp2") == workspace
    end

    # Named by the hub (no --as), the plugin's client names the agent and reports its folder
    # from the Amp process above its runtime, never from the plugins folder it runs in.
    test "under Amp's plugin runtime: the name and folder are the Amp process's folder" do
      # the suite runs as a headless turn (test_helper.exs), which has no agent: not here
      old = System.get_env("HUB_HEADLESS_TURN")
      System.delete_env("HUB_HEADLESS_TURN")
      on_exit(fn -> if old, do: System.put_env("HUB_HEADLESS_TURN", old) end)

      workspace = tmp_dir("amp-ws")
      beam = {1, "beam.smp", "x", "x"}
      main = {57201, "amp", "x", "amp threads continue T-01a1ab43"}

      runtime =
        {60729, "amp", "x",
         "/Users/a/.amp/bin/amp run /tmp/amp-plugin-runtime-Ab12/plugin-runtime.ts /Users/a/.config/amp/plugins/hub-inbox.ts"}

      chain = {:ok, [beam, runtime, main, {2, "zsh", "x", "-zsh"}]}
      opts = [harness: "amp"]

      agent = HubName.agent(chain, :mcp, opts ++ [agent_cwd: workspace])
      assert %{pid: 57201, dir: ^workspace} = agent
      assert agent.base == Path.basename(workspace) <> "-amp"

      # what the client sends with that plan: the workspace, not its own folder
      assert HubCli.place(%{harness: "amp", push: true, dir: workspace}) ==
               %{folder: workspace, project: workspace}

      # the Amp process's folder unreadable: no folder, and a name from no folder either
      assert %{dir: nil, base: "session-amp"} =
               HubName.agent(chain, :mcp, opts ++ [agent_cwd: nil])

      assert HubCli.place(%{harness: "amp", push: true, dir: nil}) == %{}

      # an Amp process in home or / (the desktop app) runs threads elsewhere: no folder from it
      assert HubCli.place(%{harness: "amp", push: true, dir: System.user_home!()}) == %{}
      assert HubCli.place(%{harness: "amp", push: true, dir: "/"}) == %{}

      # any other agent: the client's own folder, as before
      claude = {100, "claude", "x", "claude"}

      assert %{dir: dir} =
               HubName.agent({:ok, [beam, claude, {2, "zsh", "x", "-zsh"}]}, :mcp,
                 harness: "claude"
               )

      assert dir == File.cwd!()
    end

    test "the folder the plan named the agent from is the one the attach sends" do
      workspace = tmp_dir("plan-ws")
      socket = Hub.Socket.socket_path()

      plan = %{
        name: nil,
        source: "folder",
        agent: %{
          pid: 4_000_000 + System.unique_integer([:positive]),
          started: "Thu Jan  1 00:00:00 1970",
          base: "plan-ws-amp",
          session: nil,
          dir: workspace
        }
      }

      {:ok, sock} = :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :line, active: false])
      on_exit(fn -> :gen_tcp.close(sock) end)

      # the plugin's client (`--harness amp --push`), in the plugins folder it runs in
      assert {:ok, "plan-ws-amp", _} =
               HubCli.attach_plan(sock, socket, plan, %{harness: "amp", push: true, quiet: true})

      assert %{cwd: ^workspace, project: ^workspace} = ep("plan-ws-amp")
    end

    test "another process's folder, as lsof or /proc gives it" do
      # lsof writes in escapes what its locale has no printable character for: in a UTF-8 one a
      # joiner, an emoji newer than the system, a tab; and a backslash everywhere
      for name <- ["other-cwd", "č 漢字", "👨\u{200D}👩 \u{1FAE9}", "a\\b \\x41\\\\ \t^J"] do
        dir = Path.join(tmp_dir("odd"), name)
        File.mkdir_p!(dir)

        port =
          Port.open({:spawn_executable, "/bin/sh"}, [
            :binary,
            cd: dir,
            args: ["-c", "echo ready; read -r line"]
          ])

        on_exit(fn -> if Port.info(port), do: Port.close(port) end)
        {:os_pid, pid} = Port.info(port, :os_pid)

        assert_receive {^port, {:data, "ready\n"}}

        # the client gives lsof 2 s, which a loaded machine can take: nil then, asked again
        eventually(fn -> if got = HubProcs.cwd(pid), do: assert(got == dir) end)
      end

      assert HubProcs.cwd(999_999_999) == nil
    end

    test "agents: a table at a terminal, the JSON when piped or with --json" do
      home = System.user_home!()
      live = attach("f-live", folder: Path.join(home, "p/live"), harness: "claude", push: true)
      assert is_port(live)
      attach("f-week", folder: "/w/week", harness: "codex") |> :gen_tcp.close()
      attach("f-old", folder: "/w/old", harness: "amp") |> :gen_tcp.close()
      # both gone (and their last sighting written) before they are backdated
      eventually(fn ->
        not Hub.Presence.online?("f-old") and not Hub.Presence.online?("f-week")
      end)

      ago = fn d -> DateTime.add(DateTime.utc_now(), -d * 86_400, :second) end

      Hub.repo().update_all(from(e in Endpoint, where: e.name == "f-week"),
        set: [last_seen_at: ago.(6)]
      )

      Hub.repo().update_all(from(e in Endpoint, where: e.name == "f-old"),
        set: [last_seen_at: ago.(8)]
      )

      tty = [env: [{"HUB_TAIL_COLUMNS", "120"}]]

      {out, 0} = hub(["--as", "f-look", "agents"], tty)
      [head | rows] = String.split(out, "\n", trim: true)
      assert head =~ ~r/\ANAME +HARNESS +LISTENING +WAITING +FOLDER +LAST SEEN\z/

      # the hub lists no offline name unseen for a day with no open call with the caller
      # (`Hub.listing/1`): both are left out by the hub, and the table gives the hub's count
      assert List.last(rows) ==
               "2 more, offline and not seen for a day, left out (--all lists them)"

      names = rows |> Enum.drop(-1) |> Enum.map(&hd(String.split(&1)))
      assert names == ["f-live"]

      assert Enum.find(rows, &String.starts_with?(&1, "f-live ")) =~
               ~r/f-live +claude +push +- +~\/p\/live +online/

      # --all: the hub lists every one, and nothing is left out
      {out, 0} = hub(["--as", "f-look", "agents", "--all"], tty)
      assert out =~ ~r/f-old +amp +none +- +\/w\/old +8 d ago/
      assert out =~ ~r/f-week +codex +none +- +\/w\/week +6 d ago/
      refute out =~ "left out"

      # piped, or --json at a terminal: the JSON, unchanged but for the new field
      for {args, opts} <- [{["agents"], []}, {["agents", "--json"], tty}] do
        {out, 0} = hub(["--as", "f-look" | args], opts)
        assert %{"endpoints" => list, "host" => _, "max_hops" => _} = JSON.decode!(out)

        assert %{"folder" => "~/p/live", "online" => true} =
                 Enum.find(list, &(&1["name"] == "f-live"))

        refute Enum.find(list, &(&1["name"] == "f-old"))
        assert %{"left_out" => %{"count" => 2}} = JSON.decode!(out)
      end
    end
  end

  test "the checkout build does not look up git through a relative PATH entry" do
    dir = Path.dirname(System.find_executable("git"))
    path = System.fetch_env!("PATH")

    try do
      File.cd!(dir, fn ->
        System.put_env("PATH", ".")
        assert HubCli.client_build() == "agent-hub checkout (commit unknown)"
      end)
    after
      System.put_env("PATH", path)
    end
  end

  describe "the project" do
    # a repository with one commit and a worktree, git configured by nothing of the user's
    setup do
      root = tmp_dir("repo")
      env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

      git = fn args, dir ->
        {_, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
      end

      git.(["init", "-q"], root)

      git.(
        ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"],
        root
      )

      tree = Path.join(root, ".claude/worktrees/x")
      git.(["worktree", "add", "-q", "-b", "x", tree], root)
      File.mkdir_p!(Path.join(root, "lib"))
      bare = tmp_dir("bare")
      git.(["init", "-q", "--bare"], bare)
      {:ok, root: root, tree: tree, bare: bare}
    end

    test "a checkout's root for the repository, a folder in it and its worktree; else the folder",
         ctx do
      assert HubCli.project(ctx.root) == ctx.root
      assert HubCli.project(Path.join(ctx.root, "lib")) == ctx.root
      assert HubCli.project(ctx.tree) == ctx.root
      assert HubCli.project(ctx.bare) == ctx.bare
      plain = tmp_dir("plain")
      assert HubCli.project(plain) == plain
    end

    test "from the command line: the worktree's folder and the repository's project; a git that hangs costs 2 s",
         ctx do
      {_, 0} =
        System.cmd(
          "elixir",
          [@client, "--socket", Hub.Socket.socket_path(), "--as", "pr-cli", "inbox"],
          env: @clean ++ [{"GIT_DIR", "/nonexistent"}],
          cd: ctx.tree,
          stderr_to_stdout: true
        )

      assert %{cwd: cwd, project: project} = ep("pr-cli")
      assert cwd == ctx.tree and project == ctx.root

      bin = tmp_dir("fakegit")
      ran = Path.join(bin, "ran")
      done = Path.join(bin, "done")
      File.write!(Path.join(bin, "git"), "#!/bin/sh\ntouch '#{ran}'\nsleep 30\ntouch '#{done}'\n")
      File.chmod!(Path.join(bin, "git"), 0o755)

      {_, 0} =
        System.cmd(
          "elixir",
          [@client, "--socket", Hub.Socket.socket_path(), "--as", "pr-slow", "inbox"],
          env: @clean ++ [{"PATH", bin <> ":" <> System.get_env("PATH")}],
          cd: ctx.tree,
          stderr_to_stdout: true
        )

      # it ran git and did not wait for it to end: a git without the 2 s cap would take 30 s
      # (timed by the git, not by the client's start, which takes seconds under load)
      assert File.exists?(ran)
      refute File.exists?(done)
      assert %{cwd: slow, project: slow_project} = ep("pr-slow")
      assert slow == ctx.tree and slow_project == ctx.tree
    end

    test "a `git` in the folder itself is never run, even with `.` on PATH", ctx do
      planted = Path.join(ctx.tree, "git")
      ran = Path.join(ctx.tree, "ran")
      File.write!(planted, "#!/bin/sh\ntouch '#{ran}'\necho /evil\necho /evil\n")
      File.chmod!(planted, 0o755)

      {_, 0} =
        System.cmd(
          "elixir",
          [@client, "--socket", Hub.Socket.socket_path(), "--as", "pr-path", "inbox"],
          env: @clean ++ [{"PATH", ".:" <> System.get_env("PATH")}],
          cd: ctx.tree,
          stderr_to_stdout: true
        )

      refute File.exists?(ran)
      assert ep("pr-path").project == ctx.root
    end

    test "the table: this project's entries first among the online and among the rest" do
      text =
        AgentList.text(
          JSON.encode!(%{
            "endpoints" => [
              %{"name" => "a", "kind" => "session", "online" => true},
              %{"name" => "b", "kind" => "session", "online" => true, "here" => true},
              %{
                "name" => "c",
                "kind" => "session",
                "online" => false,
                "last_seen_at" => "2026-11-23T11:00:00Z"
              },
              %{
                "name" => "d",
                "kind" => "session",
                "online" => false,
                "here" => true,
                "last_seen_at" => "2026-11-23T11:00:00Z"
              }
            ]
          }),
          ~U[2026-11-23 12:00:00Z]
        )

      assert text |> String.split("\n") |> Enum.drop(1) |> Enum.map(&hd(String.split(&1))) ==
               ~w(b a d c)
    end
  end

  describe "the table" do
    @now ~U[2026-11-23 12:00:00Z]

    defp table(endpoints),
      do: AgentList.text(JSON.encode!(%{"endpoints" => endpoints, "host" => "h"}), @now)

    test "the oldest wait sits beside the count without displacing the missing listener mark" do
      row = %{
        "name" => "worker",
        "kind" => "session",
        "online" => true,
        "waiting" => 3,
        "waiting_since" => "2026-11-23T11:35:00Z"
      }

      assert table([Map.put(row, "listening", "none")]) =~ "3 ! 25 min"
      assert table([Map.put(row, "listening", "push")]) =~ "3 25 min"
    end

    test "online first, otherwise in the hub's order; a missing value is -" do
      text =
        table([
          %{"name" => "a", "kind" => "codex_thread", "listening" => "hub", "online" => false},
          %{
            "name" => "b",
            "kind" => "session",
            "harness" => "claude",
            "listening" => "none",
            "online" => false,
            "last_seen_at" => "2026-11-23T11:30:00Z"
          },
          %{
            "name" => "c",
            "kind" => "session",
            "harness" => "codex",
            "listening" => "push",
            "online" => true,
            "folder" => "~/c",
            "last_seen_at" => "2026-11-01T00:00:00Z"
          },
          %{"name" => "x@far", "kind" => "peer", "online" => true}
        ])

      assert text ==
               Enum.join(
                 [
                   "NAME   HARNESS  LISTENING  WAITING  FOLDER  LAST SEEN",
                   "c      codex    push       -        ~/c     online",
                   "x@far  -        -          -        -       online",
                   "b      claude   none       -        -       30 min ago",
                   "",
                   "run by the hub, not sessions (asking one starts a turn there):",
                   "NAME  KIND          FOLDER  LAST SEEN",
                   "a     codex thread  -       -"
                 ],
                 "\n"
               )
    end

    test "a hub that left names out itself: its count, and no cut of the table's own" do
      old = %{
        "name" => "o",
        "kind" => "session",
        "online" => false,
        "last_seen_at" => "2026-11-01T00:00:00Z"
      }

      live = %{"name" => "l", "kind" => "session", "online" => true}

      json = fn left ->
        AgentList.text(
          JSON.encode!(%{"endpoints" => [live, old], "host" => "h", "left_out" => left}),
          @now
        )
      end

      # what the hub listed stays listed (an old name with an open call), its count is said
      text = json.(%{"count" => 3, "how" => "x"})
      assert text =~ ~r/\no +- +- +- +- +22 d ago\n/

      assert String.ends_with?(
               text,
               "\n3 more, offline and not seen for a day, left out (--all lists them)"
             )

      # nothing left out: no line
      text = json.(%{"count" => 0})
      assert text =~ ~r/\no +- /
      refute text =~ "left out"

      # no `left_out` (--all), or one this client cannot read: everything listed, no line
      text = table([live, old])
      assert text =~ ~r/\no +- /
      refute text =~ "left out"

      for left <- [%{"count" => -1}, %{"count" => "3"}, %{"count" => 1.5}, "3", nil] do
        text = json.(left)
        assert text =~ ~r/\no +- /
        refute text =~ "left out"
      end

      # everything left out by the hub: the head, then its count
      text =
        AgentList.text(
          JSON.encode!(%{"endpoints" => [], "left_out" => %{"count" => 2}}),
          @now
        )

      assert text =~ ~r/\ANAME +HARNESS +LISTENING +WAITING +FOLDER +LAST SEEN\n/

      assert String.ends_with?(
               text,
               "\n2 more, offline and not seen for a day, left out (--all lists them)"
             )
    end

    test "nothing to list; text that is no directory; what a terminal would act on" do
      assert table([]) == "no endpoint on this hub yet"
      assert AgentList.text("hub error", @now) == nil
      assert AgentList.text(~s({"endpoints":"x"}), @now) == nil

      text =
        table([
          %{"name" => "e", "kind" => "session", "online" => true, "folder" => "/a\e]0;t\a/b\nc"}
        ])

      refute text =~ "\e"
      assert text =~ "/a␛0;t/b c"
    end

    test "what waits: a count, and a session online with nothing listening first, marked and named" do
      text =
        table([
          %{
            "name" => "a",
            "kind" => "session",
            "listening" => "push",
            "online" => true,
            "waiting" => 2
          },
          %{
            "name" => "deaf",
            "kind" => "session",
            "listening" => "none",
            "online" => true,
            "waiting" => 3
          },
          %{"name" => "idle", "kind" => "session", "listening" => "none", "online" => true},
          %{
            "name" => "gone",
            "kind" => "session",
            "listening" => "none",
            "online" => false,
            "waiting" => 1,
            "last_seen_at" => "2026-11-23T11:00:00Z"
          }
        ])

      assert text ==
               Enum.join(
                 [
                   "NAME  HARNESS  LISTENING  WAITING  FOLDER  LAST SEEN",
                   "deaf  -        none       3 !      -       online",
                   "a     -        push       2        -       online",
                   "idle  -        none       -        -       online",
                   "gone  -        none       1        -       1 h ago",
                   "! nothing listens in deaf: what waits there is seen only when that session checks its inbox"
                 ],
                 "\n"
               )
    end

    test "the endpoints the hub runs are a block of their own: a thread named amp is no Amp session" do
      text =
        table([
          %{
            "name" => "amp",
            "kind" => "amp_thread",
            "harness" => "amp",
            "listening" => "hub",
            "online" => true,
            "folder" => "~/site",
            "woken" => true
          },
          %{
            "name" => "home-amp",
            "kind" => "session",
            "harness" => "amp",
            "listening" => "push",
            "online" => true,
            "here" => true
          },
          %{"name" => "cx", "kind" => "codex_thread", "online" => false, "here" => true},
          %{"name" => "w", "kind" => "codex_thread", "online" => true, "here" => true}
        ])

      assert text ==
               Enum.join(
                 [
                   "NAME      HARNESS  LISTENING  WAITING  FOLDER  LAST SEEN",
                   "home-amp  amp      push       -        -       online",
                   "",
                   "run by the hub, not sessions (asking one starts a turn there):",
                   "NAME  KIND          FOLDER  LAST SEEN",
                   "w     codex thread  -       online",
                   "amp   amp thread    ~/site  online",
                   "cx    codex thread  -       -"
                 ],
                 "\n"
               )

      # only threads: the sessions' header still says there are none
      assert table([%{"name" => "w", "kind" => "amp_thread", "online" => true}]) =~
               ~r/\ANAME +HARNESS[^\n]*\n\nrun by the hub/
    end

    test "endpoints without folders: the column is there, with -" do
      assert table([
               %{"name" => "s", "kind" => "session", "listening" => "push", "online" => true}
             ]) =~
               ~r/\ns +- +push +- +- +online\z/
    end
  end

  defp rpc(port, id, method, params) do
    msg = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
    Port.command(port, JSON.encode!(msg) <> "\n")
    await_rpc(port, id)
  end

  defp await_rpc(port, id) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"id" => ^id} = msg} -> msg
          _ -> await_rpc(port, id)
        end
    after
      child_wait_ms() -> flunk("no answer #{id} from the MCP server")
    end
  end
end
