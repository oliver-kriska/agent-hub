defmodule Hub.NestedAgentNameTest do
  # The name of an agent started inside another one (priv/hub/client/names.exs: HubName.nested/1,
  # HubName.plan/3, HubName.cli_check/2): `codex exec` from a Claude Code session's shell,
  # `claude -p` from a Codex one. It inherits the outer agent's environment, HUB_NAME
  # included (reproduced live with codex-cli 0.171.0 under Claude Code, call 137: the nested
  # `codex exec` attached as the outer session and answered a request meant for it). So
  # `hub mcp` does not use an HUB_NAME when a harness sits above its own agent: the nested
  # agent takes its folder's name, without push, and is told why; a `hub` command with
  # HUB_NAME in its shell stops.
  #
  # The checks on a process chain run in this VM with a made-up chain. The rest runs as the
  # harnesses run it, with perl by the name `claude` or `codex` (macOS and Linux take the
  # command name from the link), started apart from whatever runs these tests
  # (`detached_port/2`): an agent above them would make every one of them nested.
  use Hub.DataCase, async: false

  import ExUnit.CaptureIO

  import Hub.Test.Helpers,
    only: [stop_connections: 0, detached_port: 2, detached_status: 2]

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [HubName, HubArm]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()
  @start_ms Hub.Test.Helpers.child_wait_ms()
  @moduletag :tmp_dir
  @moduletag timeout: 4 * @start_ms

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  @claude {100, "claude", "Sat Nov 21 03:00:00 2026", "claude"}
  @codex {200, "codex", "Sat Nov 21 03:00:00 2026", "codex"}
  @zsh {4000, "zsh", "x", "-zsh"}
  @rex {1, "rex", "x", "/Applications/Rex.app/Contents/MacOS/rex"}

  # `codex exec` from a Claude Code session's Bash tool, its MCP server's chain
  defp codex_in_claude,
    do:
      {:ok,
       [{300, "codex", "x", "codex exec hello"}, {299, "zsh", "x", "zsh -c x"}, @claude, @rex]}

  # `claude -p` from a Codex session's shell
  defp claude_in_codex,
    do:
      {:ok,
       [{300, "claude", "x", "claude -p hello"}, {299, "zsh", "x", "zsh -c x"}, @codex, @rex]}

  defp plan(explicit, opts) do
    with_io(:stderr, fn -> HubName.plan(explicit, :mcp, opts) end)
  end

  defp env(name, value) do
    old = System.get_env(name)
    on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
    if value, do: System.put_env(name, value), else: System.delete_env(name)
  end

  describe "an MCP server inside another agent (HubName.plan/3)" do
    setup do
      env("HUB_HEADLESS_TURN", nil)
      :ok
    end

    test "codex under claude, HUB_NAME inherited: not used, its folder's name, said why" do
      {plan, err} = plan({"nest-a", "env"}, chain: codex_in_claude(), harness: "codex")

      assert %{name: nil, source: "folder", nested: {100, "claude"}, agent: agent} = plan
      folder = HubName.folder(File.cwd!())
      assert %{pid: 300, comm: "codex", harness: "codex", folder: ^folder} = agent
      assert agent.base == HubName.base(folder, "codex")

      assert err =~
               "HUB_NAME (nest-a) is not used: this runs inside another agent (claude, pid 100), " <>
                 "whose environment it most likely inherited"
    end

    test "claude under codex: the same, by the nearest harness above its own" do
      {plan, _} = plan({"nest-a", "env"}, chain: claude_in_codex(), harness: "claude")
      assert %{name: nil, source: "folder", nested: {200, "codex"}, agent: %{pid: 300}} = plan

      # an amp further up counts too, and a table without --harness reads the same
      chain = {:ok, [{300, "claude", "x", "claude -p x"}, @zsh, {50, "amp", "x", "amp"}]}
      assert {%{nested: {50, "amp"}}, _} = plan({"nest-a", "env"}, chain: chain)
    end

    test "an npm install is one agent: node running the package above its codex" do
      npm = {301, "node", "x", "node /usr/lib/node_modules/@openai/codex/bin/codex.js"}
      own = {:ok, [{300, "codex", "x", "codex"}, npm, @zsh, @rex]}

      assert plan({"cx", "env"}, chain: own, harness: "codex") ==
               {%{name: "cx", source: "env", agent: nil}, ""}

      {:ok, list} = own
      under = {:ok, List.insert_at(list, 3, @claude)}
      assert {%{nested: {100, "claude"}}, _} = plan({"cx", "env"}, chain: under, harness: "codex")
    end

    test "no HUB_NAME: the folder's name inside another agent is nested too (no push), its own is not" do
      env("REX_BLOCK", nil)
      env("REX_AGENTS_STATE", nil)
      {plan, _} = plan(nil, chain: codex_in_claude(), harness: "codex")
      assert %{name: nil, source: "folder", nested: {100, "claude"}, agent: %{pid: 300}} = plan
      refute Map.has_key?(plan, :inherited)
      refute HubArm.arms?(plan)

      {plan, _} = plan(nil, chain: claude_in_codex(), harness: "claude")
      assert %{source: "folder", nested: {200, "codex"}} = plan

      {plan, _} = plan(nil, chain: {:ok, [@codex, @zsh, @rex]}, harness: "codex")
      assert %{source: "folder", agent: %{pid: 200}} = plan
      refute Map.has_key?(plan, :nested)
      assert HubArm.arms?(plan)
    end

    test "the session's own server, --as, a hub-run turn, no ps: as before" do
      kept = %{name: "cx", source: "env", agent: nil}

      for chain <- [
            # its own MCP server, under a shell and the terminal only
            {:ok, [@claude, @zsh, @rex]},
            # Claude Code's respawn of itself (same arguments) is still that session
            {:ok, [@claude, @claude, @zsh]},
            # a program of the person's own above it is no agent
            {:ok, [@codex, {9, "perl", "x", "perl x.pl"}, @zsh]},
            {:ok, []},
            # ps failed: nothing to read, HUB_NAME used as before
            :error
          ] do
        assert plan({"cx", "env"}, chain: chain, harness: "codex") == {kept, ""}
      end

      assert plan({"typed", "as"}, chain: codex_in_claude()) ==
               {%{name: "typed", source: "as", agent: nil}, ""}

      env("HUB_HEADLESS_TURN", "1")
      assert plan({"cx", "env"}, chain: codex_in_claude(), harness: "codex") == {kept, ""}
    end

    test "no agent of its own to bind a name to: HUB_NAME stays, with a warning" do
      # `hub mcp` without --harness under a program whose name is no usable name
      long = {301, "a-wrapper-with-a-long-name", "x", "a-wrapper-with-a-long-name hub mcp"}
      chain = {:ok, [long | elem(codex_in_claude(), 1)]}
      {plan, err} = plan({"nest-a", "env"}, chain: chain)
      assert plan == %{name: "nest-a", source: "env", agent: nil}

      assert err =~
               "HUB_NAME (nest-a) is used although this runs inside another agent (claude, pid 100)"

      assert {%{nested: {100, "claude"}}, err} =
               plan({"nest-a", "env"}, chain: chain, harness: "codex")

      refute err =~ "is used although"
    end

    test "only shells between this server and a claude: that claude is its own agent" do
      # the nearest harness is that claude: this server's own agent
      chain = {:ok, [{299, "zsh", "x", "zsh -c x"}, @claude, @rex]}

      assert plan({"cx", "env"}, chain: chain, harness: "claude") ==
               {%{name: "cx", source: "env", agent: nil}, ""}
    end
  end

  describe "the agent above (HubName.nested/1)" do
    setup do
      env("HUB_HEADLESS_TURN", nil)
      :ok
    end

    test "the nearest known harness is its own; one above it is the outer" do
      cli = fn list -> HubName.nested({:ok, list}) end

      # `hub` from a nested codex's shell
      assert cli.([
               {1, "beam.smp", "x", "x"},
               @zsh,
               {300, "codex", "x", "codex exec x"},
               @zsh,
               @claude
             ]) ==
               {100, "claude"}

      # from a session's own shell, or a script of its own under it
      assert cli.([{1, "beam.smp", "x", "x"}, @zsh, @claude, @rex]) == nil
      assert cli.([{1, "beam.smp", "x", "x"}, {9, "python3", "x", "x.py"}, @zsh, @claude]) == nil
      # a person's shell
      assert cli.([{1, "beam.smp", "x", "x"}, @zsh, @rex]) == nil
      assert HubName.nested(:error) == nil

      # a turn the hub runs headless, whatever is above it: its `hub` commands keep HUB_NAME
      env("HUB_HEADLESS_TURN", "1")

      assert cli.([{1, "beam.smp", "x", "x"}, @zsh, {300, "codex", "x", "codex exec x"}, @claude]) ==
               nil
    end

    test "a wrapper of its own is no agent; the same harness right above is part of it" do
      beam = {1, "beam.smp", "x", "x"}
      # `mise exec -- hub mcp` (or `op run`, `uv run`) in a session's own MCP entry
      assert HubName.nested(
               {:ok, [beam, {9, "mise", "x", "mise exec -- hub mcp"}, @claude, @rex]}
             ) ==
               nil

      # Claude Code's launcher above its versioned file; ps without arguments; a respawn
      versioned = {101, "2.1.330", "x", "/Users/a/.local/share/claude/versions/2.1.330"}
      assert HubName.nested({:ok, [beam, versioned, @claude, @rex]}) == nil
      assert HubName.nested({:ok, [beam, {101, "claude", "x", ""}, @claude]}) == nil
      assert HubName.nested({:ok, [beam, @claude, @claude, @rex]}) == nil

      # the same program with other arguments right above (started without a shell): nested
      assert HubName.nested({:ok, [beam, {101, "claude", "x", "claude -p x"}, @claude]}) ==
               {100, "claude"}
    end

    test "a wrapper counts once: an npm codex inside an npm codex is nested" do
      shim = fn pid, rest ->
        {pid, "node", "x", "node /usr/lib/node_modules/@openai/codex/bin/codex.js" <> rest}
      end

      beam = {1, "beam.smp", "x", "x"}
      own = [{300, "codex", "x", "codex exec x"}, shim.(301, " exec x")]

      # the outer one exec'd its own `codex exec` (zsh -c runs its last command in place)
      assert HubName.nested(
               {:ok, [beam | own] ++ [{200, "codex", "x", "codex"}, shim.(201, ""), @zsh]}
             ) ==
               {200, "codex"}

      assert HubName.nested({:ok, [beam | own] ++ [@zsh, @rex]}) == nil
      # a second wrapper is another agent: Claude Code's launcher above its versioned file is
      # one, an npm Claude Code right above that launcher is not
      versioned = {302, "2.1.330", "x", "/Users/a/.local/share/claude/versions/2.1.330"}
      launcher = {301, "claude", "x", "claude"}
      npm = {201, "node", "x", "node /usr/lib/node_modules/@anthropic-ai/claude-code/cli.js"}
      assert HubName.nested({:ok, [beam, versioned, launcher, @zsh]}) == nil
      assert HubName.nested({:ok, [beam, versioned, launcher, npm, @zsh]}) == {201, "claude"}

      # after the wrapper: the same command with the same arguments is still it (a respawn),
      # with other arguments an agent started inside it
      native = {300, "codex", "x", "codex exec x"}
      wrapper = shim.(301, " exec x")
      assert HubName.nested({:ok, [beam, native, wrapper, shim.(302, " exec x"), @zsh]}) == nil

      assert HubName.nested({:ok, [beam, native, wrapper, shim.(302, ""), @zsh]}) ==
               {302, "codex"}

      # Claude Code's launcher and versioned file: `claude -p` started inside a Claude Code session
      chain = [beam, versioned, launcher, {299, "zsh", "x", "zsh -c x"}, @claude]
      assert HubName.nested({:ok, chain}) == {100, "claude"}

      # a runtime under a runtime is no wrapper of it
      assert HubName.nested({:ok, [beam, shim.(301, " exec x"), shim.(201, ""), @zsh]}) ==
               {201, "codex"}
    end

    test "Amp's plugin runtime under its main amp is that agent, wherever its temp folder is" do
      beam = {1, "beam.smp", "x", "x"}
      main = {57201, "amp", "x", "amp threads continue T-01a1ab43"}

      runtime = fn exe, tmp ->
        {60729, Path.basename(exe), "x",
         "#{exe} run #{tmp}/amp-plugin-runtime-HttZht/plugin-runtime.ts /Users/a/.config/amp/plugins/hub-inbox.ts"}
      end

      # as ps showed it: the hub-inbox plugin's `hub mcp --harness amp --push`, HUB_NAME set
      live = runtime.("/Users/a/.amp/bin/amp", "/var/folders/jd/50tl9z/T")
      assert HubName.nested({:ok, [beam, live, main, @zsh, @rex]}) == nil

      assert HubName.nested(
               {:ok, [beam, runtime.("/Users/a/.amp/bin/amp", "/tmp/my dir"), main, @zsh]}
             ) == nil

      npm = fn pid, rest ->
        {pid, "node", "x", "node /usr/lib/node_modules/@sourcegraph/amp/dist/main.js" <> rest}
      end

      npm_runtime =
        npm.(60729, " run /var/folders/x y/T/amp-plugin-runtime-Ab/plugin-runtime.ts p.ts")

      assert HubName.nested(
               {:ok, [beam, npm_runtime, npm.(57201, " threads continue T-1"), @zsh]}
             ) == nil

      # `run` must be the program's first argument: an `amp -x` whose prompt mentions a
      # runtime's path, exec'd right under an outer amp, is an agent of its own
      prompt = {301, "amp", "x", "amp -x look at run /tmp/amp-plugin-runtime-1/plugin-runtime.ts"}
      assert HubName.nested({:ok, [beam, prompt, main, @zsh]}) == {57201, "amp"}

      # an Amp thread started inside a Claude Code session: its plugin's server is nested
      assert HubName.nested({:ok, [beam, live, main, {299, "zsh", "x", "zsh -c amp"}, @claude]}) ==
               {100, "claude"}
    end

    test "a shell tool as ps showed it: zsh right under the agent, no helper between" do
      # `codex --no-daemon` (codex-cli 0.171.0) running `hub whoami` from its shell tool;
      # Claude Code's Bash tool is zsh right under `claude` alike
      cli = {27300, "beam.smp", "x", "x"}
      shell = {27255, "zsh", "x", "/bin/zsh -c hub whoami"}
      codex = {26873, "codex", "x", "codex --no-daemon"}

      assert HubName.nested({:ok, [cli, shell, codex, {26871, "Python", "x", "python3 tui.py"}]}) ==
               nil

      assert HubName.nested({:ok, [cli, {9, "zsh", "x", "/bin/zsh -c x"}, @claude, @zsh, @rex]}) ==
               nil
    end

    test "an outer Claude Code run as its versioned file is known by its path, whatever this environment" do
      env("CLAUDECODE", nil)
      outer = {100, "2.1.330", "x", "/Users/a/.local/share/claude/versions/2.1.330 --resume x"}
      chain = {:ok, [{300, "codex", "x", "codex exec x"}, {299, "zsh", "x", "zsh -c x"}, outer]}
      assert HubName.nested(chain) == {100, "claude"}
      # a version-like name with neither: no harness
      assert HubName.nested(
               {:ok, [{300, "codex", "x", "codex"}, {100, "1.2", "x", "/opt/x/1.2"}]}
             ) ==
               nil
    end

    test "cli_check: --as passes; no HUB_NAME passes (the nested agent's folder names it)" do
      shell =
        {:ok,
         [{1, "beam.smp", "x", "x"}, @zsh, {300, "codex", "x", "codex exec x"}, @zsh, @claude]}

      assert HubName.cli_check({"typed", "as"}, chain: shell) == [chain: shell]
      assert HubName.cli_check(nil, chain: shell) == [chain: shell]
      own = {:ok, [{1, "beam.smp", "x", "x"}, @zsh, @claude]}
      assert HubName.cli_check({"cx", "env"}, chain: own) == [chain: own]
    end

    test "the sentences" do
      assert HubName.nested_note({100, "claude"}) ==
               "This session runs inside another agent (claude, pid 100) and inherited its " <>
                 "environment, so the HUB_NAME it sees is most likely that agent's and is not " <>
                 "used: the hub names this session from its folder, without push (`whoami` shows " <>
                 "the name). A name on purpose is `--as NAME` in this MCP server's arguments, set " <>
                 "by whoever configured it."

      assert HubName.nested_folder_note({100, "claude"}) ==
               "This session runs inside another agent (claude, pid 100), so the hub names it " <>
                 "from its folder, without push: it gets no turn it did not ask for (`whoami` " <>
                 "shows the name). A name on purpose is `--as NAME` in this MCP server's " <>
                 "arguments, set by whoever configured it."

      assert HubName.nested_cli_note({100, "claude"}) ==
               "no name: this runs inside another agent (claude, pid 100), so HUB_NAME here is " <>
                 "most likely that agent's, inherited: use the hub MCP tools, or --as with the " <>
                 "name their `whoami` gives this session"
    end
  end

  describe "as the harnesses run it" do
    setup %{tmp_dir: dir} do
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)

      for name <- ~w(claude codex),
          do: File.ln_s!(System.find_executable("perl"), Path.join(bin, name))

      File.mkdir_p!(Path.join(dir, "work-a"))
      # run by `claude` or `codex` (perl): runs the rest as its child
      run = Path.join(dir, "run.pl")
      File.write!(run, "exit(system(@ARGV) >> 8);\n")
      %{bin: bin, run: run}
    end

    test "codex inside claude, HUB_NAME inherited: its folder's name, told why, no push", ctx do
      {claude, a} = start(ctx, ~w(claude codex), mcp("codex"), "nest-a")
      result = initialize(a)
      note = HubName.nested_note({claude, "claude"})

      assert result["instructions"] =~ " " <> note

      assert {%{"name" => "work-a-codex", "source" => "folder"}, ^note} = whoami(a)
      refute Hub.repo().get_by(Hub.Endpoint, name: "nest-a")

      lines = Process.get(:lines, [])

      assert Enum.any?(
               lines,
               &(&1 =~
                   "no push to this Codex session: it runs inside another agent (claude, pid #{claude})")
             )

      assert Enum.any?(
               lines,
               &(&1 =~
                   "HUB_NAME (nest-a) is not used: this runs inside another agent (claude, pid #{claude})")
             )
    end

    test "claude inside codex, with --push: its folder's name, no channel", ctx do
      {codex, a} = start(ctx, ~w(codex claude), mcp("claude") ++ ["--push"], "nest-a")
      result = initialize(a)
      refute get_in(result, ["capabilities", "experimental"])
      assert result["instructions"] =~ HubName.nested_note({codex, "codex"})
      assert {%{"name" => "work-a-claude", "source" => "folder"}, _} = whoami(a)
    end

    test "the session's own MCP server keeps its HUB_NAME, with push, told nothing", ctx do
      {_, a} = start(ctx, ~w(claude), mcp("claude") ++ ["--push"], "own-a")
      result = initialize(a)
      assert get_in(result, ["capabilities", "experimental", "claude/channel"])
      refute result["instructions"] =~ "inside another agent"
      assert {%{"name" => "own-a", "source" => "env"}, nil} = whoami(a)
    end

    # The desktop app (`Amp`) starts its runner (`amp … --runner-id …`), which starts the MCP
    # server one per folder, shared by every thread: an `ask` through it is answered into the
    # folder name's inbox, which its result says, after the hub's own warning.
    test "the Amp desktop app's MCP server: its ask says where the answer arrives", ctx do
      argv = desktop(ctx, mcp("amp") ++ ["--push"])
      {_, a} = detached(ctx, argv, nil)
      result = initialize(a)
      refute get_in(result, ["capabilities", "experimental"])
      assert result["instructions"] =~ "shared by every thread"
      {%{"name" => "work-a-amp"}, _} = whoami(a)

      {:ok, _} = Hub.register(%{name: "quiet-b", kind: "session", harness: "claude"})

      send_rpc(a, 900, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => "quiet-b", "request" => "hi"}
      })

      %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} = rpc_reply(a, 900)
      [_json, hub_warning, note] = String.split(text, "\n\nNote: ")
      assert hub_warning =~ "quiet-b"
      assert note == HubName.desktop_ask_note("work-a-amp")

      # a failed ask: no answer to wait for, nothing said about one
      send_rpc(a, 901, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => "no-such-name", "request" => "hi"}
      })

      %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} = rpc_reply(a, 901)
      refute text =~ HubName.desktop_ask_note("work-a-amp")

      # an ask that waits: its result has the answer or says the call is still open, as the
      # CLI's with --wait
      send_rpc(a, 902, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => "quiet-b", "request" => "again", "wait_seconds" => 1}
      })

      %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} = rpc_reply(a, 902)
      refute text =~ HubName.desktop_ask_note("work-a-amp")
    end

    # What the hub plugin asks before a thread's own client starts (priv/amp/hub-inbox.ts,
    # `ask`): `hub whoami` from Amp's plugin runtime under the runner, with the thread's id in
    # its environment, in the served folder. Per thread only when its `thread` is that id.
    test "the plugin's whoami as a desktop thread's own: its thread is the one asked for", ctx do
      thread = "T-019abc12-3456-7def-8901-23456789de1f"

      env = [
        {"AMP_CURRENT_THREAD_ID", thread},
        {"AGENT_THREAD_ID", thread},
        {"AMP_RUNNER_SUPERVISOR_PID", "1"}
      ]

      {_, port} = detached(ctx, desktop(ctx, runtime(ctx, hub(["whoami"]))), nil, env)
      {out, 0} = collect(port)
      who = who(out)
      assert who["thread"] == thread
      assert who["name"] == "work-a-amp-6789de1f"
      refute Map.has_key?(who, "no_thread")

      # the runner not started by the app: no thread, and it says why
      {_, port} = detached(ctx, desktop(ctx, runtime(ctx, hub(["whoami"])), app: false), nil, env)
      {out, 0} = collect(port)
      assert %{"name" => "work-a-amp", "no_thread" => "app"} = who = who(out)
      refute Map.has_key?(who, "thread")

      # a thread id the hub does not take: no thread, and it says why
      bad = [{"AMP_CURRENT_THREAD_ID", "T-not a thread"}, {"AGENT_THREAD_ID", "T-not a thread"}]

      {_, port} =
        detached(
          ctx,
          desktop(ctx, runtime(ctx, hub(["whoami"]))),
          nil,
          bad ++ [{"AMP_RUNNER_SUPERVISOR_PID", "1"}]
        )

      {out, 0} = collect(port)
      assert %{"name" => "work-a-amp", "no_thread" => "thread_id"} = who = who(out)
      refute Map.has_key?(who, "thread")
    end

    test "--as in a nested agent's server stays", ctx do
      {_, a} = start(ctx, ~w(claude codex), mcp("codex") ++ ["--as", "typed"], "nest-a")
      refute initialize(a)["instructions"] =~ "inside another agent"
      assert {%{"name" => "typed", "source" => "as"}, nil} = whoami(a)
    end

    test "a `hub` command in a nested agent's shell: stops on HUB_NAME; --as or none works",
         ctx do
      sh = ["/bin/sh", "-c", ~s("$0" "$@"; exit $?)]
      nested = ~w(claude codex)

      {claude, port} = start(ctx, nested, sh ++ hub(["whoami"]), "nest-a")
      {out, 1} = collect(port)
      assert out == "hub: " <> HubName.nested_cli_note({claude, "claude"}) <> "\n"

      {_, port} = start(ctx, nested, sh ++ hub(["--as", "typed", "whoami"]), "nest-a")
      {out, 0} = collect(port)
      assert %{"name" => "typed", "source" => "as"} = who(out)

      # no HUB_NAME: the nested agent's own folder name, as for any session without one
      {_, port} = start(ctx, nested, sh ++ hub(["whoami"]), nil)
      {out, 0} = collect(port)
      assert %{"name" => "work-a-codex", "source" => "folder"} = who(out)

      # the CLI in a session's own shell: as before
      {_, port} = start(ctx, ~w(claude), sh ++ hub(["whoami"]), "own-a")
      {out, 0} = collect(port)
      assert %{"name" => "own-a", "source" => "env"} = who(out)
    end
  end

  defp hub(args),
    do: [System.find_executable("elixir"), @client, "--socket", Hub.Socket.socket_path() | args]

  defp mcp(harness), do: hub(["mcp", "--harness", harness])

  # `inner` run by perl under each harness name in `harnesses`, outermost first, in work-a,
  # with HUB_NAME set (or not), apart from this test's processes: {outermost pid, port}
  defp start(ctx, harnesses, inner, hub_name) do
    argv =
      harnesses
      |> Enum.reverse()
      |> Enum.reduce(inner, fn name, acc -> [Path.join(ctx.bin, name), ctx.run | acc] end)

    detached(ctx, argv, hub_name)
  end

  # `inner` as the Amp desktop app runs it: the app (`Amp`) starts the runner (`amp … --runner-id
  # …`), which runs it as its child; `app: false`: the runner without the app above it
  defp desktop(ctx, inner, opts \\ []) do
    perl = System.find_executable("perl")

    # two folders: `Amp` and `amp` are one name on a case-insensitive file system
    for {dir, name} <- [{"app", "Amp"}, {"runner", "amp"}],
        not File.exists?(Path.join([ctx.tmp_dir, dir, name])) do
      File.mkdir_p!(Path.join(ctx.tmp_dir, dir))
      File.ln_s!(perl, Path.join([ctx.tmp_dir, dir, name]))
    end

    # the runner: its options in its arguments, then the rest run as its child
    runner = Path.join(ctx.tmp_dir, "runner.pl")

    File.write!(
      runner,
      "shift(@ARGV) while @ARGV && $ARGV[0] ne '--'; shift(@ARGV); exit(system(@ARGV) >> 8);\n"
    )

    app =
      if Keyword.get(opts, :app, true),
        do: [Path.join([ctx.tmp_dir, "app", "Amp"]), ctx.run],
        else: []

    app ++
      [Path.join([ctx.tmp_dir, "runner", "amp"]), runner] ++
      ~w(--no-tui --runner-id r-1 --desktop d-1 --) ++ inner
  end

  # `inner` run by Amp's plugin runtime (`amp run …/amp-plugin-runtime-…/plugin-runtime.ts`), as
  # the runner starts it: perl by the name `amp`, its script named `run` in the served folder
  defp runtime(ctx, inner) do
    File.write!(
      Path.join([ctx.tmp_dir, "work-a", "run"]),
      "shift(@ARGV); exit(system(@ARGV) >> 8);\n"
    )

    plugin = Path.join([ctx.tmp_dir, "amp-plugin-runtime-Ab", "plugin-runtime.ts"])
    [Path.join([ctx.tmp_dir, "runner", "amp"]), "run", plugin | inner]
  end

  defp detached(ctx, argv, hub_name, extra \\ []) do
    env = [
      {"HOME", ctx.tmp_dir},
      {"USER", "tester"},
      {"HUB_NAME", hub_name},
      {"HUB_HEADLESS_TURN", nil},
      {"REX_BLOCK", nil},
      {"REX_AGENTS_STATE", nil},
      {"XDG_STATE_HOME", nil},
      {"CLAUDECODE", nil},
      {"CLAUDE_CODE_SESSION_ID", nil},
      {"CODEX_HOME", Path.join(ctx.tmp_dir, ".codex")},
      {"CODEX_THREAD_ID", nil},
      {"AMP_CURRENT_THREAD_ID", nil},
      {"AGENT_THREAD_ID", nil},
      {"AMP_RUNNER_SUPERVISOR_PID", nil}
    ]

    env = Enum.reject(env, fn {k, _} -> List.keymember?(extra, k, 0) end) ++ extra
    detached_port(argv, cd: Path.join(ctx.tmp_dir, "work-a"), env: env, line: 1_000_000)
  end

  defp collect(port, acc \\ "") do
    receive do
      {^port, {:data, {_, line}}} -> collect(port, acc <> line <> "\n")
      {^port, {:exit_status, status}} -> {acc, detached_status(port, status)}
    after
      @start_ms -> flunk("the client did not finish: #{inspect(acc)}")
    end
  end

  # the JSON `whoami` printed, among the client's other lines
  defp who(out) do
    out
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      case JSON.decode(line) do
        {:ok, %{"name" => _} = who} -> who
        _ -> nil
      end
    end) || flunk("no whoami answer in #{inspect(out)}")
  end

  defp initialize(port) do
    send_rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})
    %{"result" => result} = rpc_reply(port, 1, @start_ms)
    result
  end

  # whoami's JSON and the note after it (nil when there is none)
  defp whoami(port) do
    id = System.unique_integer([:positive]) + 100
    send_rpc(port, id, "tools/call", %{"name" => "whoami", "arguments" => %{}})
    %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} = rpc_reply(port, id)

    case String.split(text, "\n\nNote: ", parts: 2) do
      [json, note] -> {JSON.decode!(json), note}
      [json] -> {JSON.decode!(json), nil}
    end
  end

  defp send_rpc(port, id, method, params),
    do:
      Port.command(
        port,
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
          "\n"
      )

  # The JSON-RPC reply with `id`; other lines (stderr) are kept in :lines.
  defp rpc_reply(port, id, timeout \\ @start_ms) do
    receive do
      {^port, {:data, {_, line}}} ->
        Process.put(:lines, [line | Process.get(:lines, [])])

        case JSON.decode(line) do
          {:ok, %{"id" => ^id} = reply} -> reply
          _ -> rpc_reply(port, id, timeout)
        end
    after
      timeout -> flunk("no reply #{id}: #{inspect(Process.get(:lines))}")
    end
  end
end
