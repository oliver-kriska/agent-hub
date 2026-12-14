defmodule Hub.AmpSessionNumbersTest do
  # Amp's session numbers (`amp:T-…`, step 2 of the session numbers): which of Amp's clients
  # states one, from where, and for which agent key (priv/hub/client/names.exs: HubNumber), and what the
  # hub does with them (Hub.Numbers, as for any harness).
  #
  # - Desktop app (one runner process, every thread in it): a thread's listener (`plugin`) and
  #   its shell's commands (`env`), keyed by the runner and the thread (`PID@START#T-…`). The
  #   runner's own MCP server and a listener started for the folder state none.
  # - Terminal Amp (an `amp` with no mark of the desktop runner): the listener the plugin started
  #   for a thread (HUB_AMP_THREAD, `plugin`) and a shell command (AMP_CURRENT_THREAD_ID, `env`),
  #   keyed by the process and the thread (`PID@START#T-…`), the name the process's: a thread's
  #   number never moves, nor becomes another thread's.
  #
  # The client checks run as Amp runs the client: perl by the names `Amp` and `amp` (macOS and
  # Linux take the command name from the link), started apart from whatever runs these tests.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.{Call, Event}

  @compile {:no_warn_undefined, [HubNumber]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()
  @moduletag :tmp_dir
  @moduletag timeout: 6 * child_wait_ms()

  @a "T-019abc12-3456-7def-8901-23456789aaaa"
  @b "T-019abc12-3456-7def-8901-23456789bbbb"
  @c "T-019abc12-3456-7def-8901-23456789cccc"
  @kinds ~w(request answer cancelled note undelivered line held not_running)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup %{tmp_dir: dir} do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)

    # `Amp` and `amp` are one name on a case-insensitive file system: two folders
    for {sub, name} <- [{"app", "Amp"}, {"bin", "amp"}] do
      File.mkdir_p!(Path.join(dir, sub))
      File.ln_s!(System.find_executable("perl"), Path.join([dir, sub, name]))
    end

    File.mkdir_p!(Path.join(dir, "work-a"))
    # run by `Amp` or terminal `amp` (perl): runs the rest as its child
    File.write!(Path.join(dir, "run.pl"), "exit(system(@ARGV) >> 8);\n")
    # the runner: its options in its arguments, then the rest as its child
    File.write!(
      Path.join(dir, "runner.pl"),
      "shift(@ARGV) while @ARGV && $ARGV[0] ne '--'; shift(@ARGV); exit(system(@ARGV) >> 8);\n"
    )

    # terminal Amp running two things at once: what is before `--and` (with this stdin), and,
    # once the file HUB_TEST_GO names exists, what is after it (stdin /dev/null)
    File.write!(Path.join(dir, "two.pl"), """
    my $i = 0; $i++ while $ARGV[$i] ne '--and';
    my @a = @ARGV[0 .. $i - 1]; my @b = @ARGV[$i + 1 .. $#ARGV];
    my $p = fork(); if ($p == 0) { exec(@a) or exit(127) }
    my $q = fork();
    if ($q == 0) {
      my $n = 0;
      until (-e $ENV{HUB_TEST_GO}) { exit(125) if ++$n > 1200; select(undef, undef, undef, 0.05) }
      open(STDIN, '<', '/dev/null'); exec(@b) or exit(127);
    }
    waitpid($q, 0); waitpid($p, 0); exit($? >> 8);
    """)

    # Amp's plugin runtime (`amp run …/amp-plugin-runtime-*/plugin-runtime.ts`): its script
    # `run` in the client's folder drops the path and runs the rest
    File.write!(Path.join([dir, "work-a", "run"]), "shift(@ARGV); exit(system(@ARGV) >> 8);\n")
    :ok
  end

  describe "the client: which of Amp's clients states a number" do
    test "terminal Amp, a shell command: the thread Amp gives it (env); none without it", ctx do
      {_, port} =
        detached(ctx, terminal(ctx, shell(hub(["--as", "t", "whoami"]))), thread_env(@a))

      {out, 0} = collect(port)
      assert %{"session" => "amp:" <> @a, "session_from" => "env"} = who(out)

      # as before this step: no variable, no number; nor from one that is not a thread id. Amp
      # is found all the same (its harness), so the number is what is missing
      for env <- [[], thread_env("not-a-thread")] do
        {_, port} = detached(ctx, terminal(ctx, shell(hub(["whoami"]))), env)
        {out, 0} = collect(port)
        assert %{"name" => "work-a-amp"} = who = who(out)
        refute Map.has_key?(who, "session")
      end
    end

    test "terminal Amp: the plugin's own command (under its runtime) states none", ctx do
      # a terminal Amp started from a desktop thread's shell: the runtime inherited that thread
      {_, port} =
        detached(ctx, terminal(ctx, runtime(ctx, hub(["whoami"]))), thread_env(@a))

      {out, 0} = collect(port)
      assert %{"name" => "work-a-amp"} = who = who(out)
      refute Map.has_key?(who, "session")
    end

    test "terminal Amp, the plugin's listener: the thread it was started for, keyed by the process and the thread",
         ctx do
      {amp, port} =
        detached(ctx, terminal(ctx, runtime(ctx, mcp())), [{"HUB_AMP_THREAD", @a}])

      initialize(port)
      {:ok, started} = Hub.AgentProc.started_at(amp)
      key = "#{amp}@#{started}##{@a}"
      assert [{^key, "amp:" <> @a, "plugin", _}] = numbers!()
      Port.close(port)
    end

    test "terminal Amp: a plugin from before this step (no HUB_AMP_THREAD) or Amp's own MCP server state none",
         ctx do
      {_, port} = detached(ctx, terminal(ctx, runtime(ctx, mcp() ++ ["--as", "old-plugin"])), [])
      initialize(port)

      # an MCP server Amp starts for the process is not the plugin's: whatever its environment
      {_, other} =
        detached(ctx, terminal(ctx, mcp() ++ ["--as", "amp-server"]), [
          {"HUB_AMP_THREAD", @a} | thread_env(@a)
        ])

      initialize(other)

      # the plugin's listener, given a thread that is not a thread id
      {_, bad} =
        detached(ctx, terminal(ctx, runtime(ctx, mcp() ++ ["--as", "bad-thread"])), [
          {"HUB_AMP_THREAD", "T-not a thread"}
        ])

      initialize(bad)

      # one the hub's number format would take (`amp:` and 43 such characters), but no thread
      # id: only the client's own check refuses it
      {_, long} =
        detached(ctx, terminal(ctx, runtime(ctx, mcp() ++ ["--as", "long-thread"])), [
          {"HUB_AMP_THREAD", "T-" <> String.duplicate("a", 41)}
        ])

      initialize(long)

      assert await_amp_attach(fn ->
               Hub.Presence.online?("old-plugin") and Hub.Presence.online?("amp-server") and
                 Hub.Presence.online?("bad-thread") and Hub.Presence.online?("long-thread")
             end)

      # none kept, and none counted either (a keyless number would count with no entry)
      assert numbers() == []

      for name <- ~w(old-plugin amp-server bad-thread long-thread),
          do: assert(Hub.Presence.numbers(name) == [], name)

      Enum.each([port, other, bad, long], &Port.close/1)
    end

    test "desktop app, a thread's listener: its thread (plugin), keyed by the runner and the thread",
         ctx do
      env = [{"HUB_AMP_THREAD", @a}, {"AMP_RUNNER_SUPERVISOR_PID", "1"} | thread_env(@a)]
      {_, port} = detached(ctx, desktop(ctx, runtime(ctx, mcp())), env)
      initialize(port)
      assert [{key, "amp:" <> @a, "plugin", _}] = numbers!()
      assert String.ends_with?(key, "#" <> @a)
      [runner, _] = String.split(key, "@", parts: 2)
      assert runner_pid?(String.to_integer(runner))
      Port.close(port)
    end

    test "desktop app, a thread's shell command: its thread (env), keyed by the runner and the thread",
         ctx do
      env = [{"AMP_RUNNER_SUPERVISOR_PID", "1"} | thread_env(@a)]
      {_, port} = detached(ctx, desktop(ctx, shell(hub(["--as", "t", "whoami"]))), env)
      {out, 0} = collect(port)
      assert %{"session" => "amp:" <> @a, "session_from" => "env"} = who(out)

      # a command that attaches (whoami records nothing); the shell's parent is the runner
      {_, port} = detached(ctx, desktop(ctx, shell_ppid(hub(["--as", "t", "inbox"]))), env)
      {out, 0} = collect(port)
      [_, runner] = Regex.run(~r/^ppid=(\d+)$/m, out)
      assert [{key, "amp:" <> @a, "env", _}] = numbers!()
      assert key =~ ~r/\A#{runner}@.*##{@a}\z/
    end

    test "terminal Amp, a shell command that attaches: keyed by the amp process and its thread",
         ctx do
      {amp, port} =
        detached(ctx, terminal(ctx, shell(hub(["--as", "t", "inbox"]))), thread_env(@a))

      {_, 0} = collect(port)
      assert [{key, "amp:" <> @a, "env", _}] = numbers!()
      assert key =~ ~r/\A#{amp}@.*##{@a}\z/
    end

    test "desktop app: the runner's own MCP server and the folder's listener state none", ctx do
      # the runner's own MCP server: no thread variable, nor the plugin's
      {_, server} =
        detached(ctx, desktop(ctx, mcp() ++ ["--as", "runner-server"]), [
          {"AMP_RUNNER_SUPERVISOR_PID", "1"}
        ])

      initialize(server)

      # the folder's listener (a hub or client that does not name threads, a name set for the
      # app): started without the thread's variable, given the thread it listens for
      {_, folder} =
        detached(ctx, desktop(ctx, runtime(ctx, mcp() ++ ["--as", "app-name"])), [
          {"HUB_AMP_THREAD", @a},
          {"AMP_RUNNER_SUPERVISOR_PID", "1"}
        ])

      initialize(folder)

      assert await_amp_attach(fn ->
               Hub.Presence.online?("app-name") and Hub.Presence.online?("runner-server")
             end)

      assert numbers() == []
      Port.close(server)
      Port.close(folder)
    end

    test "a runner the client does not recognise: neither its folder's listener nor its threads' shells state one",
         ctx do
      # the runner's option, but not started by the app (`Amp`): whoami's no_thread `app`
      bare = fn inner ->
        [Path.join([ctx.tmp_dir, "bin", "amp"]), Path.join(ctx.tmp_dir, "runner.pl")] ++
          ~w(--no-tui --runner-id r-1 --desktop d-1 --) ++ inner
      end

      # the runner's variable alone, on a plain `amp` (the option in no process's arguments)
      variable_only = fn inner -> terminal(ctx, inner) end
      runner_env = [{"AMP_RUNNER_SUPERVISOR_PID", "1"}]

      for {wrap, how} <- [{bare, "app"}, {variable_only, "runner"}] do
        {_, port} = detached(ctx, wrap.(shell(hub(["whoami"]))), runner_env ++ thread_env(@a))
        {out, 0} = collect(port)
        assert %{"no_thread" => ^how} = who = who(out)
        refute Map.has_key?(who, "session")

        # a command that attaches
        {_, port} =
          detached(
            ctx,
            wrap.(shell(hub(["--as", "t-#{how}", "inbox"]))),
            runner_env ++ thread_env(@a)
          )

        {_, 0} = collect(port)

        # the folder's listener, given a thread by the plugin
        {_, folder} =
          detached(ctx, wrap.(runtime(ctx, mcp() ++ ["--as", "folder-#{how}"])), [
            {"HUB_AMP_THREAD", @a} | runner_env
          ])

        initialize(folder)
        assert await_amp_attach(fn -> Hub.Presence.online?("folder-#{how}") end)
        assert numbers() == []
        Port.close(folder)
      end
    end

    test "every Amp number's key carries its thread; a listener's is fresh at every attach" do
      found = %{number: "amp:" <> @a, from: "plugin", pid: 4_000_100, started: "x", thread: @a}

      assert %{session_from: "plugin", session_agent: %{"pid" => 4_000_100, "thread" => @a}} =
               keys = HubNumber.wire(found)

      on_exit(fn -> :persistent_term.erase({HubNumber, :env_sent}) end)
      :persistent_term.erase({HubNumber, :env_sent})
      HubNumber.sent(keys)
      # a reconnect: its own thread's key, so it moves nothing; fresh again
      assert HubNumber.once(keys).session_from == "plugin"

      # an environment's is fresh at a process's first attach only, as for every harness
      env = %{keys | session_from: "env"}
      assert HubNumber.once(env).session_from == "env"
      HubNumber.sent(env)
      assert HubNumber.once(env).session_from == "start"
    end

    test "terminal Amp, a listener left on its thread (from the menu) and a shell command of the next thread, in one process: neither is the other's",
         ctx do
      go = Path.join(ctx.tmp_dir, "go")
      caller = attach("caller", push: true, push_kinds: @kinds)
      callee = attach("callee", push: true, push_kinds: @kinds)

      # the shell command of thread b: an ask (the process's name, chosen by the hub)
      shell_b =
        [
          "/bin/sh",
          "-c",
          ~s(AMP_CURRENT_THREAD_ID=$1; export AMP_CURRENT_THREAD_ID; shift; "$0" "$@"; exit $?)
        ] ++
          [hd(hub([])), @b | tl(hub(["ask", "callee", "from b"]))]

      {amp, port} =
        detached(ctx, two(ctx, runtime(ctx, mcp()), shell_b), [
          {"HUB_AMP_THREAD", @a},
          {"HUB_TEST_GO", go},
          {"HUB_PUSH_KINDS", Enum.join(@kinds, ",")}
        ])

      initialize(port)
      {:ok, started} = Hub.AgentProc.started_at(amp)
      key_a = "#{amp}@#{started}##{@a}"
      assert [{^key_a, "amp:" <> @a, "plugin", _}] = numbers!()

      name = "work-a-amp"
      assert await_amp_attach(fn -> Hub.Presence.online?(name) end)

      {id, _} = ask!(caller, name)
      assert channel(port, &(&1["kind"] == "request" and &1["call_id"] == to_string(id)))
      delivered!(id)
      assert call(id).to_session == "amp:" <> @a

      # thread b's shell command asks
      File.write!(go, "")

      # the second child starts its own client (`elixir hub.exs`): the start budget, for the
      # call it asks to exist
      asked =
        await_child(fn ->
          Hub.repo().one(from c in Call, where: c.from_session == ^("amp:" <> @b), select: c.id)
        end)

      assert pushed(callee, "request")["meta"]["call_id"] == to_string(asked)
      asked = to_string(asked)
      key_b = "#{amp}@#{started}##{@b}"
      assert await_child(fn -> Hub.Numbers.current(key_b) == "amp:" <> @b end)
      assert Hub.Numbers.current(key_a) == "amp:" <> @a
      assert Hub.repo().get!(Call, String.to_integer(asked)).from_session == "amp:" <> @b

      # thread a's listener: its note, a new request bound to it; b's answer is not shown to it
      {_, false} = call_tool(callee, "answer", %{"call_id" => asked, "text" => "for b"})

      assert eventually(fn ->
               Hub.repo().get!(Call, String.to_integer(asked)).status == "answered"
             end)

      settled!()
      {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "more"})
      assert channel(port, &(&1["kind"] == "note" and &1["call_id"] == to_string(id)))
      {again, _} = ask!(caller, name)
      assert channel(port, &(&1["kind"] == "request" and &1["call_id"] == to_string(again)))
      delivered!(again)
      assert call(again).to_session == "amp:" <> @a
      settled!()
      {_, false} = call_tool(caller, "say", %{"to" => name, "text" => "MARK"})
      channel(port, &(&1["kind"] == "line"))
      # everything the listener showed, from its start to the mark
      seen = Process.get({:channel, port})
      assert Enum.any?(seen, &(&1["call_id"] == to_string(again)))
      refute Enum.any?(seen, &(&1["call_id"] == asked)), inspect(seen)

      # and thread a's caller was never told it is not running
      settled!()
      assert events(id, "not_running") == []
      refute Hub.Numbers.ended?("amp:" <> @a)
      Port.close(port)
    end

    test "terminal Amp, two listeners in one process (names typed for two threads): each keeps its own",
         ctx do
      go = Path.join(ctx.tmp_dir, "go")
      File.write!(go, "")

      # the second listener's stdin a pipe that stays open
      second =
        runtime(ctx, [
          "/bin/sh",
          "-c",
          ~s(HUB_AMP_THREAD=$1; export HUB_AMP_THREAD; shift; sleep 600 | "$0" "$@"),
          hd(mcp()),
          @b | tl(mcp() ++ ["--as", "second"])
        ])

      {amp, port} =
        detached(ctx, two(ctx, runtime(ctx, mcp() ++ ["--as", "first"]), second), [
          {"HUB_AMP_THREAD", @a},
          {"HUB_TEST_GO", go}
        ])

      initialize(port)
      assert await_child(fn -> length(numbers()) == 2 end)
      {:ok, started} = Hub.AgentProc.started_at(amp)

      assert Enum.sort(numbers() |> Enum.map(fn {k, n, f, _} -> {k, n, f} end)) ==
               Enum.sort([
                 {"#{amp}@#{started}##{@a}", "amp:" <> @a, "plugin"},
                 {"#{amp}@#{started}##{@b}", "amp:" <> @b, "plugin"}
               ])

      caller = attach("caller", push: true, push_kinds: @kinds)
      {one, _} = ask!(caller, "first")
      {two, _} = ask!(caller, "second")
      delivered!(one)
      delivered!(two)
      assert call(one).to_session == "amp:" <> @a
      assert call(two).to_session == "amp:" <> @b
      settled!()
      assert events(one, "not_running") == [] and events(two, "not_running") == []
      Port.close(port)
    end

    test "terminal Amp, a listener's reconnect: the same thread's key, fresh again, nothing moved",
         ctx do
      {amp, port} = detached(ctx, terminal(ctx, runtime(ctx, mcp())), [{"HUB_AMP_THREAD", @a}])
      initialize(port)
      {:ok, started} = Hub.AgentProc.started_at(amp)
      key = "#{amp}@#{started}##{@a}"
      assert [{^key, "amp:" <> @a, "plugin", at}] = numbers!()

      # the hub drops it; the client attaches again by itself (2 s later)
      assert await_amp_attach(fn -> Hub.Presence.online?("work-a-amp") end)
      stop_connections()
      assert eventually(fn -> not Hub.Presence.online?("work-a-amp") end)
      assert await_amp_attach(fn -> Hub.Presence.online?("work-a-amp") end)

      assert [{^key, "amp:" <> @a, "plugin", again}] =
               await_amp_attach(fn ->
                 match?([{_, _, _, t}] when t > at, numbers()) and numbers()
               end)

      assert again > at
      refute Hub.Numbers.ended?("amp:" <> @a)
      Port.close(port)
    end
  end

  describe "the hub, with Amp's numbers" do
    test "desktop: a thread's request, and the answer to its ask, stay with it; another thread of the runner gets neither, nor is told it moved" do
      runner = %{"pid" => 4_000_200, "started" => "Mon Jan  1 00:00:00 2001"}
      caller = attach("caller", push: true, push_kinds: @kinds)
      a = session("work-a-amp-6789aaaa", "amp:" <> @a, "plugin", Map.put(runner, "thread", @a))

      {id, _} = ask!(caller, "work-a-amp-6789aaaa")
      delivered!(id)
      assert call(id).to_session == "amp:" <> @a
      assert pushed(a, "request")["meta"]["call_id"] == to_string(id)

      # thread b's shell, under thread a's name (typed by hand): its own key, its own number
      b = session("work-a-amp-6789aaaa", "amp:" <> @b, "env", Map.put(runner, "thread", @b))

      assert Enum.sort(Hub.Presence.numbers("work-a-amp-6789aaaa")) ==
               Enum.sort(["amp:" <> @a, "amp:" <> @b])

      {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "more"})
      assert pushed(a, "note")
      {_, false} = call_tool(caller, "cancel", %{"call_id" => id})
      assert pushed(a, "cancelled")

      # thread a asks: the answer comes back to thread a
      callee = attach("callee", push: true, push_kinds: @kinds)
      {asked, _} = ask!(a, "callee")
      assert pushed(callee, "request")
      {_, false} = call_tool(callee, "answer", %{"call_id" => asked, "text" => "42"})
      assert pushed(a, "answer")["meta"]["call_id"] == to_string(asked)

      # none of it came to thread b before this line, and thread a was never not running
      settled!()
      {_, false} = call_tool(caller, "say", %{"to" => "work-a-amp-6789aaaa", "text" => "MARK"})
      assert next_event(b)["meta"]["kind"] == "line"
      settled!()
      # and nothing late: a second mark, after everything started has run, is next
      {_, false} = call_tool(caller, "say", %{"to" => "work-a-amp-6789aaaa", "text" => "MARK"})
      assert next_event(b)["meta"]["kind"] == "line"
      assert events(id, "not_running") == []
      refute Hub.Numbers.ended?("amp:" <> @a)
    end

    test "terminal: two threads of one process, attached as the client does (the process's name, each thread's key): neither moves the other, and leaving one tells nobody" do
      process = %{"pid" => 4_000_300, "started" => "Mon Jan  1 00:00:00 2001"}
      agent = Map.merge(process, %{"base" => "work-a-amp", "session" => "amp"})
      caller = attach("caller", push: true, push_kinds: @kinds)
      {first, %{"name" => name}} = by_folder(agent, "amp:" <> @a, Map.put(process, "thread", @a))

      {id, _} = ask!(caller, name)
      delivered!(id)
      assert pushed(first, "request")
      before = call(id)
      assert before.to_session == "amp:" <> @a

      # the next thread's client: the same name, its own key
      {next, %{"name" => ^name}} = by_folder(agent, "amp:" <> @b, Map.put(process, "thread", @b))
      key = Hub.AgentProc.key(process)
      assert Hub.Numbers.current(key <> "#" <> @a) == "amp:" <> @a
      assert Hub.Numbers.current(key <> "#" <> @b) == "amp:" <> @b
      assert Hub.Numbers.current(key) == nil

      # each connection is present under its own thread's key, none under the process's
      assert Hub.Presence.agent_present?(key <> "#" <> @a)
      assert Hub.Presence.agent_present?(key <> "#" <> @b)
      refute Hub.Presence.agent_present?(key)

      # the first thread's listener stops (the plugin moved on): its process runs, nothing told
      :gen_tcp.close(first)
      assert eventually(fn -> not Hub.Presence.agent_present?(key <> "#" <> @a) end)
      assert Hub.Presence.agent_present?(key <> "#" <> @b)
      settled!()
      {_, false} = call_tool(caller, "say", %{"to" => name, "text" => "MARK"})
      assert next_event(next)["meta"]["kind"] == "line"
      settled!()
      # and nothing late: a second mark, after everything started has run, is next
      {_, false} = call_tool(caller, "say", %{"to" => name, "text" => "MARK"})
      assert next_event(next)["meta"]["kind"] == "line"
      assert events(id, "not_running") == []
      refute Hub.Numbers.ended?("amp:" <> @a)
      assert Map.drop(call(id), [:updated_at]) == Map.drop(before, [:updated_at])
    end

    test "a thread's key ends with its process: the gone check, each thread when its own connection goes" do
      config = Application.get_env(:hub, :hub, [])
      Application.put_env(:hub, :hub, Keyword.put(config, :gone_check_ms, 100))
      on_exit(fn -> Application.put_env(:hub, :hub, config) end)

      # a process that is not running (no such start)
      process = %{"pid" => 4_000_400, "started" => "Mon Jan  1 00:00:00 2001"}
      agent = Map.merge(process, %{"base" => "work-gone-amp", "session" => "amp"})
      caller = attach("caller", push: true, push_kinds: @kinds)
      {a, %{"name" => name}} = by_folder(agent, "amp:" <> @a, Map.put(process, "thread", @a))
      {b, _} = by_folder(agent, "amp:" <> @b, Map.put(process, "thread", @b))
      {id, _} = ask!(caller, name)
      delivered!(id)
      bound = call(id).to_session

      {left, stays, other} =
        if bound == "amp:" <> @a, do: {a, b, "amp:" <> @b}, else: {b, a, "amp:" <> @a}

      # the bound thread's connection closes: its key has no connection, its process is gone
      :gen_tcp.close(left)
      assert pushed(caller, "not_running")["meta"]["call_id"] == to_string(id)
      assert Hub.Numbers.ended?(bound)
      # the other thread's key still has its connection
      refute Hub.Numbers.ended?(other)

      # the other thread: a call bound to it, then its connection goes too
      {next, _} = ask!(caller, name)
      delivered!(next)
      assert call(next).to_session == other
      :gen_tcp.close(stays)
      assert pushed(caller, "not_running")["meta"]["call_id"] == to_string(next)
      assert Hub.Numbers.ended?(other)
    end
  end

  describe "the hub, a process's end" do
    setup do
      config = Application.get_env(:hub, :hub, [])
      Application.put_env(:hub, :hub, Keyword.put(config, :gone_check_ms, 100))
      on_exit(fn -> Application.put_env(:hub, :hub, config) end)
    end

    test "terminal: when the process ends, every thread of it with no connection is told, once, nothing closed; one still connected is not" do
      # a process that runs, then ends
      {os, process, key} = sleeper()
      agent = Map.merge(process, %{"base" => "work-end-amp", "session" => "amp"})
      thread = &by_folder(agent, "amp:" <> &1, Map.put(process, "thread", &1))
      caller = attach("caller", push: true, push_kinds: @kinds)

      # thread a takes a call, then is left while the process runs: nobody is told
      {a, %{"name" => name}} = thread.(@a)
      {one, _} = ask!(caller, name)
      delivered!(one)
      assert call(one).to_session == "amp:" <> @a
      :gen_tcp.close(a)
      assert eventually(fn -> not Hub.Presence.agent_present?(key <> "#" <> @a) end)
      settled!()
      assert events(one, "not_running") == []
      assert Hub.Numbers.current(key <> "#" <> @a) == "amp:" <> @a

      # thread b takes the next; thread c is connected to the end
      {b, _} = thread.(@b)
      {two, _} = ask!(caller, name)
      delivered!(two)
      assert call(two).to_session == "amp:" <> @b
      {c, _} = thread.(@c)

      # the process ends; then b's connection closes (c's stays)
      System.cmd("kill", [to_string(os)])
      assert eventually(fn -> not Hub.AgentProc.alive?(key) end)
      :gen_tcp.close(b)

      told =
        for _ <- 1..2, do: String.to_integer(pushed(caller, "not_running")["meta"]["call_id"])

      assert Enum.sort(told) == [one, two]
      settled!()
      assert length(events(one, "not_running")) == 1 and length(events(two, "not_running")) == 1
      assert call(one).status == "delivered" and call(two).status == "delivered"
      assert Hub.Numbers.ended?("amp:" <> @a) and Hub.Numbers.ended?("amp:" <> @b)
      refute Hub.Numbers.ended?("amp:" <> @c)
      assert Hub.Presence.agent_present?(key <> "#" <> @c)
      assert Hub.Numbers.current(key <> "#" <> @c) == "amp:" <> @c
      assert Hub.Numbers.current(key <> "#" <> @a) == nil
      :gen_tcp.close(c)
    end

    test "terminal: the last connection of an ended process has no number of its own (an MCP server of it): its left thread is told" do
      {os, process, key} = sleeper()
      agent = Map.merge(process, %{"base" => "work-end-amp", "session" => "amp"})
      caller = attach("caller", push: true, push_kinds: @kinds)

      # the process's own MCP server: its name, its key, no number
      {server, %{"name" => name}} = attach_welcome(nil, agent: agent)
      {a, %{"name" => ^name}} = by_folder(agent, "amp:" <> @a, Map.put(process, "thread", @a))
      {one, _} = ask!(caller, name)
      delivered!(one)
      assert call(one).to_session == "amp:" <> @a

      # thread a is left while the process runs: its check runs (the process alive), nobody told
      :gen_tcp.close(a)
      assert eventually(fn -> not Hub.Presence.agent_present?(key <> "#" <> @a) end)
      settled!()
      assert events(one, "not_running") == []
      assert Hub.Numbers.current(key <> "#" <> @a) == "amp:" <> @a

      # the process ends; only its MCP server's connection closes
      System.cmd("kill", [to_string(os)])
      assert eventually(fn -> not Hub.AgentProc.alive?(key) end)
      :gen_tcp.close(server)
      assert pushed(caller, "not_running")["meta"]["call_id"] == to_string(one)
      settled!()
      assert length(events(one, "not_running")) == 1
      assert Hub.Numbers.ended?("amp:" <> @a)
    end

    # A guard, not a test that fails without its change: `Hub.not_running/2` rescues a database
    # error in its one read (and the notice's writes rescue everything), so nothing reaches
    # `gone/1`'s rescue today; this keeps a failed read for one key from stopping the others.
    test "a gone process: an end that cannot be read (a database error) leaves the other keys of the process to be ended" do
      # a process that is not running (no such start), two threads of it, no connection
      key = Hub.AgentProc.key(%{"pid" => 4_000_800, "started" => "Mon Jan  1 00:00:00 2001"})
      :ok = Hub.Numbers.report(%{key: key <> "#" <> @a, number: "amp:" <> @a, from: "plugin"})
      :ok = Hub.Numbers.report(%{key: key <> "#" <> @b, number: "amp:" <> @b, from: "plugin"})

      # every read of the calls owed a notice fails: a temporary table (on the sandbox's one
      # connection, gone with the test) shadows the calls with no such columns
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Hub.repo().query!("CREATE TEMP TABLE hub_calls (id INTEGER)")

          try do
            Hub.Numbers.gone(key <> "#" <> @a)
          after
            Hub.repo().query!("DROP TABLE temp.hub_calls")
          end
        end)

      # its own end's read failed, logged; the other thread was still taken to its end (and its
      # read failed too); neither number marked, and both entries kept (call 268: before, both
      # were forgotten and nothing tried again), so a later try can tell them
      assert log =~ "ended session amp:#{@a} not read"
      assert log =~ "ended session amp:#{@b} not read"
      refute Hub.Numbers.ended?("amp:" <> @a) or Hub.Numbers.ended?("amp:" <> @b)
      assert Hub.Numbers.current(key <> "#" <> @a) == "amp:" <> @a
      assert Hub.Numbers.current(key <> "#" <> @b) == "amp:" <> @b

      # the next try (a sweep's, a close's) reads them: both ended, both entries gone
      Hub.Numbers.gone(key <> "#" <> @a)
      assert Hub.Numbers.ended?("amp:" <> @a) and Hub.Numbers.ended?("amp:" <> @b)
      assert Hub.Numbers.current(key <> "#" <> @a) == nil
      assert Hub.Numbers.current(key <> "#" <> @b) == nil
    end

    test "a process with no threads (Claude, Codex) ends as before; another process's keys, the same pid with another start, are untouched" do
      process = %{"pid" => 4_000_700, "started" => "Mon Jan  1 00:00:00 2001"}
      other = %{process | "started" => "Tue Jan  2 00:00:00 2001"}
      other_key = Hub.AgentProc.key(other)
      :ok = Hub.Numbers.report(%{key: other_key, number: "codex:c2", from: "env"})
      :ok = Hub.Numbers.report(%{key: other_key <> "#" <> @a, number: "amp:" <> @a, from: "env"})
      # a start that begins with this process's whole key: another process all the same
      near = Hub.AgentProc.key(%{process | "started" => process["started"] <> "0"})
      :ok = Hub.Numbers.report(%{key: near <> "#" <> @b, number: "amp:" <> @b, from: "env"})

      caller = attach("caller", push: true, push_kinds: @kinds)
      claude = session("work-claude", "claude:c1", "hook", process)
      {id, _} = ask!(caller, "work-claude")
      delivered!(id)
      assert call(id).to_session == "claude:c1"

      :gen_tcp.close(claude)
      assert pushed(caller, "not_running")["meta"]["call_id"] == to_string(id)
      settled!()
      assert Hub.Numbers.ended?("claude:c1")
      assert Hub.Numbers.current(other_key) == "codex:c2"
      assert Hub.Numbers.current(other_key <> "#" <> @a) == "amp:" <> @a
      assert Hub.Numbers.current(near <> "#" <> @b) == "amp:" <> @b
      refute Hub.Numbers.ended?("codex:c2")
      refute Hub.Numbers.ended?("amp:" <> @a)
      refute Hub.Numbers.ended?("amp:" <> @b)
    end
  end

  describe "the hub, the key of a number" do
    test "a session_agent naming a thread of the agent's own process gives the thread's key; anything else, today's" do
      process = %{"pid" => 4_000_500, "started" => "Mon Jan  1 00:00:00 2001"}
      key = Hub.AgentProc.key(process)
      thread = Map.put(process, "thread", @a)
      number = %{"session" => "amp:" <> @a, "session_from" => "plugin"}

      # terminal Amp: the process's agent (its name), the thread's session_agent
      assert Hub.Numbers.stated(
               Map.merge(number, %{"agent" => process, "session_agent" => thread})
             ).key ==
               key <> "#" <> @a

      # no agent (a typed name): the session_agent's, as before
      assert Hub.Numbers.stated(Map.put(number, "session_agent", thread)).key == key <> "#" <> @a

      # another process's thread: ignored, the agent's key
      other = %{thread | "pid" => 4_000_501}

      assert Hub.Numbers.stated(
               Map.merge(number, %{"agent" => process, "session_agent" => other})
             ).key == key

      # the desktop (the thread in the agent too), Claude and Codex (no thread): as before
      assert Hub.Numbers.stated(
               Map.merge(number, %{"agent" => thread, "session_agent" => thread})
             ).key ==
               key <> "#" <> @a

      claude = %{"session" => "claude:c1", "session_from" => "env"}

      assert Hub.Numbers.stated(
               Map.merge(claude, %{"agent" => process, "session_agent" => process})
             ).key == key

      assert Hub.Numbers.stated(Map.put(claude, "session_agent", process)).key == key

      # the same pid with another start (a reused pid): another process, ignored
      reused = %{thread | "started" => "Tue Jan  2 00:00:00 2001"}

      assert Hub.Numbers.stated(
               Map.merge(number, %{"agent" => process, "session_agent" => reused})
             ).key == key

      # the thread in the agent only (no session_agent thread): the agent's, as before
      assert Hub.Numbers.stated(
               Map.merge(number, %{"agent" => thread, "session_agent" => process})
             ).key == key <> "#" <> @a

      # the 80 bytes a key may have, for the chosen one too: 80 taken, 81 not, and none
      # falls back to the process's key (that would share it between threads again)
      at = fn started ->
        p = %{process | "started" => started}

        Hub.Numbers.stated(
          Map.merge(number, %{"agent" => p, "session_agent" => Map.put(p, "thread", @a)})
        ).key
      end

      assert byte_size(at.(String.duplicate("x", 33))) == 80
      assert at.(String.duplicate("x", 34)) == nil

      # over the cap the number still counts, with no key: it binds calls and is never told
      # not running (unreachable with today's start format)
      p = %{process | "started" => String.duplicate("x", 34)}

      assert %{key: nil, number: "amp:" <> @a} =
               Hub.Numbers.stated(
                 Map.merge(number, %{"agent" => p, "session_agent" => Map.put(p, "thread", @a)})
               )

      long = %{process | "started" => String.duplicate("x", 60)}

      assert Hub.Numbers.stated(
               Map.merge(number, %{
                 "agent" => long,
                 "session_agent" => Map.put(long, "thread", @a)
               })
             ).key ==
               nil
    end
  end

  # -- the client, run as Amp runs it

  defp hub(args),
    do: [System.find_executable("elixir"), @client, "--socket", Hub.Socket.socket_path() | args]

  defp mcp, do: hub(["mcp", "--harness", "amp", "--push"])

  defp shell(inner), do: ["/bin/sh", "-c", ~s("$0" "$@"; exit $?) | inner]
  defp shell_ppid(inner), do: ["/bin/sh", "-c", ~s(echo "ppid=$PPID"; "$0" "$@"; exit $?) | inner]

  # terminal Amp running `inner` as its child
  defp terminal(ctx, inner),
    do: [Path.join([ctx.tmp_dir, "bin", "amp"]), Path.join(ctx.tmp_dir, "run.pl") | inner]

  # the desktop app (`Amp`) starting its runner (`amp … --runner-id …`), which runs `inner`
  defp desktop(ctx, inner) do
    [
      Path.join([ctx.tmp_dir, "app", "Amp"]),
      Path.join(ctx.tmp_dir, "run.pl"),
      Path.join([ctx.tmp_dir, "bin", "amp"]),
      Path.join(ctx.tmp_dir, "runner.pl")
    ] ++ ~w(--no-tui --runner-id r-1 --desktop d-1 --) ++ inner
  end

  # `inner` under Amp's plugin runtime, as Amp starts it
  defp runtime(ctx, inner) do
    plugin = Path.join([ctx.tmp_dir, "amp-plugin-runtime-Ab", "plugin-runtime.ts"])
    [Path.join([ctx.tmp_dir, "bin", "amp"]), "run", plugin | inner]
  end

  # terminal Amp (`amp`) running `first` and, once the test's file exists, `second`
  defp two(ctx, first, second),
    do:
      [Path.join([ctx.tmp_dir, "bin", "amp"]), Path.join(ctx.tmp_dir, "two.pl")] ++
        first ++ ["--and" | second]

  defp thread_env(thread), do: [{"AMP_CURRENT_THREAD_ID", thread}, {"AGENT_THREAD_ID", thread}]

  defp detached(ctx, argv, extra) do
    env = [
      {"HOME", ctx.tmp_dir},
      {"USER", "tester"},
      {"HUB_NAME", nil},
      {"HUB_HEADLESS_TURN", nil},
      {"REX_BLOCK", nil},
      {"REX_AGENTS_STATE", nil},
      {"XDG_STATE_HOME", nil},
      {"CLAUDECODE", nil},
      {"CLAUDE_CODE_SESSION_ID", nil},
      {"CODEX_THREAD_ID", nil},
      {"AMP_CURRENT_THREAD_ID", nil},
      {"AGENT_THREAD_ID", nil},
      {"AMP_RUNNER_SUPERVISOR_PID", nil},
      {"HUB_AMP_THREAD", nil}
    ]

    env = Enum.reject(env, fn {k, _} -> List.keymember?(extra, k, 0) end) ++ extra
    detached_port(argv, cd: Path.join(ctx.tmp_dir, "work-a"), env: env, line: 1_000_000)
  end

  defp collect(port, acc \\ "") do
    receive do
      {^port, {:data, {_, line}}} -> collect(port, acc <> line <> "\n")
      {^port, {:exit_status, status}} -> {acc, detached_status(port, status)}
    after
      child_wait_ms() -> flunk("the client did not finish: #{inspect(acc)}")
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
    Port.command(
      port,
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-06-18"}
      }) <> "\n"
    )

    reply(port)
  end

  defp reply(port) do
    receive do
      {^port, {:data, {_, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"id" => 1, "result" => result}} -> result
          _ -> reply(port)
        end
    after
      child_wait_ms() -> flunk("no initialize reply")
    end
  end

  # the next channel event's meta the listener shows (its MCP notification) that `pred` takes;
  # every one it reads is kept, in order, under `{:channel, port}`
  defp channel(port, pred) do
    receive do
      {^port, {:data, {_, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"method" => "notifications/claude/channel", "params" => %{"meta" => meta}}} ->
            Process.put({:channel, port}, Process.get({:channel, port}, []) ++ [meta])
            if pred.(meta), do: meta, else: channel(port, pred)

          _ ->
            channel(port, pred)
        end
    after
      child_wait_ms() -> flunk("the listener showed nothing that matches")
    end
  end

  # A process that runs until the test kills it: its pid, its agent and its key. Killed at the
  # end only while it is that process still (a pid can be reused).
  defp sleeper do
    port = Port.open({:spawn_executable, System.find_executable("sleep")}, args: ["600"])
    {:os_pid, os} = Port.info(port, :os_pid)
    {:ok, started} = Hub.AgentProc.started_at(os)
    process = %{"pid" => os, "started" => started}
    key = Hub.AgentProc.key(process)

    on_exit(fn ->
      if Hub.AgentProc.alive?(key),
        do: System.cmd("kill", [to_string(os)], stderr_to_stdout: true)
    end)

    {os, process, key}
  end

  # the numbers the hub keeps (not the ended marks)
  defp numbers, do: Enum.reject(:ets.tab2list(Hub.Numbers), &match?({{:ended, _}, _, _, _}, &1))

  # These tests check which number the Amp process chain registers, not the retry interval.
  # Keep its 30 s attach allowance (1,500 polls at 20 ms).
  defp await_amp_attach(fun), do: eventually(fun, 1_500)

  # the numbers, once the hub has one
  defp numbers!, do: await_amp_attach(fn -> numbers() != [] and numbers() end)

  # attached as a client whose name the hub chooses from its folder: the agent (the name's
  # process), and its number with its own agent (`session_agent`)
  defp by_folder(agent, number, session_agent),
    do:
      attach_welcome(nil,
        agent: agent,
        push: true,
        push_kinds: @kinds,
        session: number,
        session_from: "plugin",
        session_agent: session_agent
      )

  defp runner_pid?(pid) do
    {args, 0} = System.cmd("ps", ["-o", "args=", "-p", to_string(pid)])
    args =~ "--runner-id"
  end

  # -- the hub, with plain connections standing in for the clients

  defp session(name, number, from, agent),
    do:
      attach(name,
        push: true,
        push_kinds: @kinds,
        session: number,
        session_from: from,
        session_agent: agent
      )

  defp ask!(sock, to) do
    {reply, false} = call_tool(sock, "ask", %{"to" => to, "request" => "ping"})
    [_, id] = Regex.run(~r/call (\d+)/, reply)
    {String.to_integer(id), reply}
  end

  defp call(id), do: Hub.repo().get!(Call, id)

  defp events(id, kind),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == ^kind)

  defp delivered!(id), do: eventually(fn -> call(id).status == "delivered" end)

  # Positive waits: a push that comes is taken at once, the bound only matters when it never
  # comes (at load 8 a dispatch task can take seconds to run).
  defp pushed(sock, kind) do
    case recv(sock, 15_000) do
      %{"type" => "event", "meta" => %{"kind" => ^kind}} = e -> e
      %{"type" => "event"} -> pushed(sock, kind)
      other -> flunk("no #{kind} pushed: #{inspect(other)}")
    end
  end

  defp next_event(sock) do
    case recv(sock, 15_000) do
      %{"type" => "event"} = e -> e
      other -> flunk("no event pushed: #{inspect(other)}")
    end
  end

  defp settled!, do: eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
end
