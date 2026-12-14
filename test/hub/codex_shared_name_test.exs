defmodule Hub.CodexSharedNameTest do
  # The name of a `hub mcp` or a `hub` command that runs under Codex's shared app server
  # (priv/hub/client/codex.exs: CodexHook.shared_server/1; client/names.exs: HubName.plan/3, HubName.cli_check/2). A
  # plain `codex` runs its threads in that server, which starts every thread's MCP server and
  # shell commands with the environment of whoever started the server (checked live with
  # codex-cli 0.171.0): HUB_NAME and the Rex pane there are another session's, so neither is
  # used. Each MCP server takes its thread's folder name; a CLI command without --as stops.
  #
  # The checks on a process chain are called in this VM with a made-up chain. The rest runs as
  # Codex runs it: perl by the name `codex` runs a script named `app-server` (ps shows
  # `codex app-server …`) or `resume` (an in-process session), and that starts the MCP server
  # as its child. That the server's cwd is its thread's folder is not shown here: it rests on
  # the live run (call 132), where each thread's server ran in its own thread's folder.
  use Hub.DataCase, async: false

  import ExUnit.CaptureIO

  import Hub.Test.Helpers,
    only: [stop_connections: 0, detached_port: 2, detached_status: 2]

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [CodexHook, HubName, HubProcs, HubListen]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()
  @block "block:01aa0000-0000-7000-8000-00000shared"
  @start_ms Hub.Test.Helpers.child_wait_ms()
  @moduletag :tmp_dir
  @moduletag timeout: 4 * @start_ms

  @note "This Codex runs under its shared background server (`codex app-server`), so the hub " <>
          "cannot tell which pane it is: HUB_NAME and the pane's name are not used, the `hub` " <>
          "command has no name here, and "
  @advice ". Start Codex as `codex --no-daemon` for a name of its own (its folder name, or the " <>
            "HUB_NAME rex-agents or the user set) and, once its hooks are trusted, push."

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  @server {4242, "codex", "Sat Nov 21 03:00:00 2026",
           "/x/packages/app-server-daemon/codex app-server --listen unix:// --managed-daemon"}
  @tui {4241, "codex", "Sat Nov 21 02:59:59 2026", "/opt/homebrew/bin/codex"}

  defp daemon, do: {:ok, [@server, @tui, {4000, "zsh", "x", "-zsh"}]}
  defp in_process, do: {:ok, [@tui, {4000, "zsh", "x", "-zsh"}]}

  describe "the shared app server (CodexHook.shared_server/1)" do
    test "codex app-server above, through shells or not: its pid" do
      assert CodexHook.shared_server(daemon()) == 4242

      assert CodexHook.shared_server({:ok, [{9, "sh", "x", "sh -c x"} | elem(daemon(), 1)]}) ==
               4242

      # options before the subcommand, one with a value
      assert CodexHook.shared_server(
               {:ok, [{7, "codex", "x", "codex -c a=b --enable x app-server"}]}
             ) == 7

      # an editor's or Codex app's app server (stdio) hosts many threads too
      assert CodexHook.shared_server({:ok, [{7, "codex", "x", "codex app-server"}]}) == 7

      # the arguments are not parsed: a path with a space, an option this client does not
      # know, a binary under another name (ps's name for it is codex) all count
      for args <- [
            "/Users/a b/.codex/packages/app-server-daemon/bin/codex app-server --listen unix://",
            "codex --option-from-a-later-codex value app-server",
            "/x/perl app-server",
            # accepted: a value or a prompt word `app-server` counts too (it loses HUB_NAME)
            "codex -m app-server",
            "codex fix the app-server"
          ],
          do: assert(CodexHook.shared_server({:ok, [{7, "codex", "x", args}]}) == 7, args)
    end

    test "an in-process session, another subcommand, another program, or no ps: nil" do
      assert CodexHook.shared_server(in_process()) == nil

      for args <- [
            "codex resume",
            "codex fork",
            "codex exec hi",
            "codex mcp-server",
            "codex --remote ws://x"
          ],
          do: assert(CodexHook.shared_server({:ok, [{7, "codex", "x", args}]}) == nil, args)

      # a word that only contains it
      assert CodexHook.shared_server({:ok, [{7, "codex", "x", "codex app-servers"}]}) == nil
      # the nearest program is not codex, though a server runs above it
      assert CodexHook.shared_server({:ok, [{8, "node", "x", "node x.js"}, @server]}) == nil
      assert CodexHook.shared_server(:error) == nil
      assert CodexHook.shared_server({:ok, []}) == nil
    end

    test "the hook skips it, saying what it is, by the same test" do
      # a regression guard: this was skipped before (not an interactive session); the
      # reason is new
      assert {:skip, why} = CodexHook.agent(daemon())

      assert why ==
               "codex (pid 4242) is not an interactive session: it is Codex's shared app server"

      # the same test as the name's: these were armed before
      for args <- ["/Users/a b/bin/codex app-server", "codex -m app-server"] do
        assert {:skip, why} = CodexHook.agent({:ok, [{7, "codex", "x", args}]})
        assert why =~ "it is Codex's shared app server", args
      end
    end
  end

  describe "the name under it (HubName.plan/3)" do
    test "HUB_NAME is not used by mcp: the thread's folder, this server the agent, no session id" do
      me = String.to_integer(System.pid())
      # the server's CODEX_THREAD_ID, were it set, names no thread of this server's
      old = System.get_env("CODEX_THREAD_ID")

      on_exit(fn ->
        if old,
          do: System.put_env("CODEX_THREAD_ID", old),
          else: System.delete_env("CODEX_THREAD_ID")
      end)

      System.put_env("CODEX_THREAD_ID", "01a1f000-0000-7000-8000-00000000c0d0")

      {plan, err} =
        with_io(:stderr, fn ->
          HubName.plan({"cx-a", "env"}, :mcp, chain: daemon(), harness: "codex")
        end)

      assert %{name: nil, source: "folder", shared: 4242, agent: agent} = plan
      folder = HubName.folder(File.cwd!())
      assert %{pid: ^me, harness: "codex", session: nil, folder: ^folder} = agent
      assert agent.base == HubName.base(folder, "codex")
      assert is_binary(agent.started)

      assert err =~
               "HUB_NAME (cx-a) is not used: this runs under Codex's shared app server (pid 4242), " <>
                 "which gives every thread the environment of whoever started it"

      # no --harness (a table written by hand): the same
      {plan, _} = with_io(:stderr, fn -> HubName.plan({"cx-a", "env"}, :mcp, chain: daemon()) end)
      assert %{name: nil, source: "folder", shared: 4242} = plan
    end

    test "in its own process, from the CLI, or with --as: as before" do
      assert HubName.plan({"cx-a", "env"}, :mcp, chain: in_process()) == %{
               name: "cx-a",
               source: "env",
               agent: nil
             }

      # plan/3 itself for :cli, as Claude Code's wait-hook calls it; a `hub` command stops
      # before it under the server (cli_check/2, run below as Codex runs it)
      assert HubName.plan({"cx-a", "env"}, :cli, chain: daemon()) == %{
               name: "cx-a",
               source: "env",
               agent: nil
             }

      # Claude Code, Amp, or no ps at all: the HUB_NAME clause now reads the chain, and keeps it
      for chain <- [
            {:ok, [{5, "claude", "x", "claude"}, {4000, "zsh", "x", "-zsh"}]},
            {:ok, [{5, "node", "x", "node /x/amp"}, @server]},
            {:ok, []},
            :error,
            # a server registered for Claude Code is never under Codex's, whatever ps shows
            daemon()
          ] do
        assert HubName.plan({"cx-a", "env"}, :mcp, chain: chain, harness: "claude") == %{
                 name: "cx-a",
                 source: "env",
                 agent: nil
               }
      end

      assert HubName.plan({"typed", "as"}, :mcp, chain: daemon()) == %{
               name: "typed",
               source: "as",
               agent: nil
             }
    end

    test "the pane's name is not taken under it, even listed for the server; in-process it is", %{
      tmp_dir: dir
    } do
      names!(dir, [4242, 4241])
      restore = for v <- ~w(REX_BLOCK REX_AGENTS_STATE), do: {v, System.get_env(v)}

      on_exit(fn ->
        for {v, val} <- restore,
            do: if(val, do: System.put_env(v, val), else: System.delete_env(v))
      end)

      System.put_env("REX_BLOCK", @block)
      System.put_env("REX_AGENTS_STATE", dir)

      {plan, err} =
        with_io(:stderr, fn -> HubName.plan(nil, :mcp, chain: daemon(), harness: "codex") end)

      assert %{name: nil, source: "folder", shared: 4242} = plan

      assert err =~
               "the Rex pane's name is not used: this runs under Codex's shared app server (pid 4242)"

      # HUB_NAME and the pane together: neither, and HUB_NAME is the one named
      {plan, err} =
        with_io(:stderr, fn ->
          HubName.plan({"cx-a", "env"}, :mcp, chain: daemon(), harness: "codex")
        end)

      assert %{name: nil, source: "folder", shared: 4242} = plan
      assert err =~ "HUB_NAME (cx-a) is not used"
      # a regression guard: the pane is not named beside HUB_NAME
      refute err =~ "pane"

      # the pane's name for --harness claude under it (never so in practice): as before
      {plan, _} =
        with_io(:stderr, fn -> HubName.plan(nil, :mcp, chain: daemon(), harness: "claude") end)

      refute Map.has_key?(plan, :shared)

      {plan, _} =
        with_io(:stderr, fn -> HubName.plan(nil, :mcp, chain: in_process(), harness: "codex") end)

      assert %{name: "pane-name", source: "pane"} = plan
      refute Map.has_key?(plan, :shared)

      # outside a pane nothing is said about one (a regression guard: nothing was said before)
      System.delete_env("REX_BLOCK")

      {_plan, err} =
        with_io(:stderr, fn -> HubName.plan(nil, :mcp, chain: daemon(), harness: "codex") end)

      assert err == ""
    end

    test "the start of a process (the agent's key) reads as the chain gives it" do
      me = String.to_integer(System.pid())

      assert HubListen.started(me) =~
               ~r/^[A-Z][a-z]{2} [A-Z][a-z]{2} +\d{1,2} \d\d:\d\d:\d\d \d{4}$/

      assert {:ok, chain} = HubProcs.chain()
      # the chain's entries are this process's ancestors; the parent's start reads the same
      [{parent, _, start, _} | _] = chain
      assert HubListen.started(parent) == start
      assert CodexHook.start_of(parent) == start
      # a process that has ended (its pid is not reused within this test)
      {gone, 0} = System.cmd("sh", ["-c", "echo $$"])
      assert HubListen.started(String.to_integer(String.trim(gone))) == nil
    end

    test "its start unreadable: no name, one sentence, and it stops", %{tmp_dir: dir} do
      # nil: no such process; :unknown: ps failed
      %{gone: {out, status}, failed: {failed, 1}} =
        collect(
          for(
            {k, started} <- [gone: nil, failed: :unknown],
            do:
              {k,
               in_client(dir, "#{k}.exs", """
               HubName.plan({"cx-a", "env"}, :mcp,
                 chain: {:ok, [{4242, "codex", "x", "codex app-server"}]}, harness: "codex",
                 started: #{inspect(started)})
               IO.puts("not stopped")
               """)}
          ),
          @start_ms
        )

      assert failed =~ "could not be read (ps)"
      refute failed =~ "not stopped"
      assert status == 1
      refute out =~ "not stopped"
      refute out =~ "once the hub answers"

      assert out =~
               "no name: this Codex runs under its shared background server (`codex app-server`, " <>
                 "pid 4242), where the hub names each thread by its MCP server's start, and the " <>
                 "start of this one (pid "

      assert out =~ ") could not be read (ps)" <> @advice
    end

    test "the sentences the session and the person are told" do
      assert HubName.shared_note("work-a-codex") ==
               @note <>
                 "its name here is `work-a-codex`, chosen from the thread's folder, without push" <>
                 @advice

      assert HubName.shared_note(nil) ==
               @note <>
                 "its name here is chosen from the thread's folder once the hub answers (`whoami` shows it), without push" <>
                 @advice

      plan = %{shared: 4242, agent: %{folder: "work-a", pid: 77, harness: "codex"}}

      assert HubName.chosen("work-a-codex", "folder", plan) ==
               "name work-a-codex from the thread's folder work-a (this MCP server, pid 77, under Codex's " <>
                 "shared app server, pid 4242); the hub keeps it while this server runs"
    end
  end

  describe "as Codex runs it" do
    setup %{tmp_dir: dir} do
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      File.ln_s!(System.find_executable("perl"), Path.join(bin, "codex"))

      for folder <- ~w(work-a work-b) do
        File.mkdir_p!(Path.join(dir, folder))
        # run by `codex` (perl) as `codex app-server …` or `codex resume …`: starts the rest
        for script <- ~w(app-server resume),
            do: File.write!(Path.join([dir, folder, script]), "exit(system(@ARGV) >> 8);\n")
      end

      %{codex: Path.join(bin, "codex")}
    end

    # Each MCP server here has its own `codex app-server` parent; that one server's pid is not
    # the name's key is shown by the plan test above (the agent is the MCP server itself).
    test "threads with the starter's HUB_NAME: each its folder's name, told why, no push",
         ctx do
      a = mcp(ctx, "work-a", "app-server", "cx-a")
      b = mcp(ctx, "work-b", "app-server", "cx-a")

      assert initialize(a) =~ " " <> HubName.shared_note("work-a-codex")
      assert initialize(b) =~ " " <> HubName.shared_note("work-b-codex")
      # a regression guard (push was off here before too; the log line below is the new
      # part): the push line an armed session gets, see the in-process test
      refute initialize(a, 9) =~ "hub codex-hook"

      {who, note} = whoami(a)
      assert %{"name" => "work-a-codex", "source" => "folder"} = who
      assert note == HubName.shared_note("work-a-codex")
      assert {%{"name" => "work-b-codex", "source" => "folder"}, _} = whoami(b)
      refute Hub.repo().get_by(Hub.Endpoint, name: "cx-a")

      # a second live thread in the same folder: -2, the rule for any session without a name
      c = mcp(ctx, "work-a", "app-server", "cx-a")
      initialize(c)
      assert {%{"name" => "work-a-codex-2"}, _} = whoami(c)

      lines = Process.get(:lines, [])

      assert Enum.any?(
               lines,
               &(&1 =~
                   ~r/no push to this Codex session: it runs under Codex's shared app server \(pid \d+\)/)
             )

      assert Enum.any?(
               lines,
               &(&1 =~ "HUB_NAME (cx-a) is not used: this runs under Codex's shared app server")
             )

      assert Enum.any?(
               lines,
               &(&1 =~
                   ~r/name work-a-codex from the thread's folder work-a \(this MCP server, pid \d+/)
             )
    end

    test "a thread with no HUB_NAME: its folder's name, no push", ctx do
      a = mcp(ctx, "work-a", "app-server", nil)
      assert initialize(a) =~ " " <> HubName.shared_note("work-a-codex")
      assert {%{"name" => "work-a-codex", "source" => "folder"}, _} = whoami(a)

      assert Enum.any?(
               Process.get(:lines, []),
               &(&1 =~
                   ~r/no push to this Codex session: it runs under Codex's shared app server \(pid \d+\)/)
             )

      assert Hub.Presence.listening("work-a-codex") == "none"
      # its attach says it runs under the shared server, for `hub.doctor`'s line
      assert Hub.Presence.shared("work-a-codex") == 1
    end

    test "a `hub` command in a thread's shell: stops without --as, whatever HUB_NAME says", ctx do
      runs = [
        env: cli(ctx, "app-server", "cx-a", ["whoami"]),
        none: cli(ctx, "app-server", nil, ["whoami"]),
        as: cli(ctx, "app-server", "cx-a", ["--as", "typed", "whoami"]),
        tail: cli(ctx, "app-server", "cx-a", ["tail", "--no-follow", "-n", "1"]),
        version: cli(ctx, "app-server", "cx-a", ["--version"]),
        own: cli(ctx, "resume", "cx-n", ["whoami"])
      ]

      r = collect(runs, @start_ms * 2)

      for k <- [:env, :none] do
        {out, status} = r[k]
        assert status == 1, inspect({k, out})

        assert out =~
                 ~r/no name: under Codex's shared app server \(pid \d+\) the hub CLI has no name of its own/,
               inspect({k, out})

        assert out =~
                 "use the hub MCP tools, or --as with the name their `whoami` gives this thread"
      end

      assert {out, 0} = r[:as]
      # the hub's own answer (whoami is answered by the hub), so the hub was reached
      assert %{"name" => "typed", "source" => "as"} = who(out)
      # the commands that take no name: as before
      assert {_, 0} = r[:tail]
      assert {_, 0} = r[:version]
      # in its own process: its HUB_NAME, as before
      assert {out, 0} = r[:own]
      assert %{"name" => "cx-n", "source" => "env"} = who(out)
    end

    test "`hub wait-hook` typed in a thread's shell: not armed, HUB_NAME untaken", ctx do
      trace = Path.join(ctx.tmp_dir, "hook.log")

      %{hook: {_, 0}} =
        collect(
          [hook: cli(ctx, "app-server", "cx-a", ["wait-hook"], [{"HUB_HOOK_DEBUG", trace}])],
          @start_ms
        )

      assert File.read!(trace) =~
               ~r/not armed: the session \(pid \d+\) is Codex's shared app server, which holds many threads/

      refute Hub.repo().get_by(Hub.Endpoint, name: "cx-a")
    end

    test "--as in the server's arguments stays, under it too", ctx do
      a = mcp(ctx, "work-a", "app-server", "cx-a", ["--as", "typed"])
      refute initialize(a) =~ "shared background server"
      assert {%{"name" => "typed", "source" => "as"}, nil} = whoami(a)
    end

    test "a codex in its own process keeps its HUB_NAME, and is told nothing of it", ctx do
      a = mcp(ctx, "work-a", "resume", "cx-n")
      text = initialize(a)
      refute text =~ "shared background server"
      assert text =~ "hub codex-hook"
      assert {%{"name" => "cx-n", "source" => "env"}, nil} = whoami(a)
      assert Hub.Presence.shared("cx-n") == 0
    end
  end

  # `hub mcp --harness codex` started by `codex <script>` in `folder`, HUB_NAME set
  defp mcp(ctx, folder, script, hub_name, extra \\ []) do
    hub = [
      System.find_executable("elixir"),
      @client,
      "--socket",
      Hub.Socket.socket_path(),
      "mcp",
      "--harness",
      "codex" | extra
    ]

    env =
      [
        {"HOME", ctx.tmp_dir},
        {"USER", "tester"},
        {"HUB_NAME", hub_name},
        {"HUB_HEADLESS_TURN", nil},
        {"REX_BLOCK", nil},
        {"REX_AGENTS_STATE", nil},
        {"XDG_STATE_HOME", nil},
        {"CODEX_HOME", Path.join(ctx.tmp_dir, ".codex")},
        {"CODEX_THREAD_ID", nil}
      ]

    # apart from whatever runs the tests: an agent above would make this one a nested one
    {_pid, port} =
      detached_port([ctx.codex, script | hub],
        cd: Path.join(ctx.tmp_dir, folder),
        env: env,
        line: 1_000_000
      )

    port
  end

  # `hub ARGS` run by `codex <script>` in work-a, HUB_NAME set (or not): its port
  defp cli(ctx, script, hub_name, args, extra \\ []) do
    hub = [System.find_executable("elixir"), @client, "--socket", Hub.Socket.socket_path()]

    run(
      ctx.codex,
      [script | hub ++ args],
      Path.join(ctx.tmp_dir, "work-a"),
      ctx.tmp_dir,
      hub_name,
      extra
    )
  end

  # `code` run in a client of its own (it may stop the VM), hub.exs's modules loaded: its port
  defp in_client(dir, name, code) do
    file = Path.join(dir, name)

    File.write!(file, """
    Code.require_file(#{inspect(Path.expand("../../rel/hub_client_compile.exs", __DIR__))})
    with {:error, why} <- HubClientCompile.compile(hd(System.argv()), as: "."), do: raise(why)
    #{code}
    """)

    run(System.find_executable("elixir"), [file, @script], dir, dir, nil, [])
  end

  # `exe args` in a port, this environment's hub variables cleared; it and its children are
  # killed when the test ends
  defp run(exe, args, cd, home, hub_name, extra) do
    env =
      extra ++
        [
          {"HOME", home},
          {"USER", "tester"},
          {"HUB_NAME", hub_name},
          {"HUB_HEADLESS_TURN", nil},
          {"REX_BLOCK", nil},
          {"REX_AGENTS_STATE", nil},
          {"XDG_STATE_HOME", nil},
          {"CODEX_THREAD_ID", nil}
        ]

    # apart from whatever runs the tests: an agent above would make these agents nested ones
    {_pid, port} = detached_port([exe | args], cd: cd, env: env)
    port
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

  # each port's output and exit status, all by one deadline
  defp collect(ports, ms) do
    deadline = System.monotonic_time(:millisecond) + ms
    Map.new(ports, fn {k, port} -> {k, collect(k, port, "", deadline)} end)
  end

  defp collect(k, port, acc, deadline) do
    receive do
      {^port, {:data, data}} -> collect(k, port, acc <> data, deadline)
      {^port, {:exit_status, status}} -> {acc, detached_status(port, status)}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        flunk("#{k} still runs at the deadline: #{inspect(acc)}")
    end
  end

  defp initialize(port, id \\ 1) do
    send_rpc(port, id, "initialize", %{"protocolVersion" => "2025-06-18"})
    %{"result" => %{"instructions" => text}} = rpc_reply(port, id, @start_ms)
    text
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
      {^port, {:data, {:eol, line}}} ->
        Process.put(:lines, [line | Process.get(:lines, [])])

        case JSON.decode(line) do
          {:ok, %{"id" => ^id} = reply} -> reply
          _ -> rpc_reply(port, id, timeout)
        end
    after
      timeout -> flunk("no reply #{id}: #{inspect(Process.get(:lines))}")
    end
  end

  defp names!(dir, pids) do
    doc = %{
      "version" => 1,
      "server" => "test",
      "saved_at" => System.os_time(:second) - 5,
      "blocks" => %{@block => %{"hub_name" => "pane-name", "kind" => "codex", "pids" => pids}}
    }

    path = Path.join(dir, "names.json")
    File.write!(path, JSON.encode!(doc))
    File.chmod!(path, 0o600)
  end
end
