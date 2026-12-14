defmodule Hub.AmpDesktopNameTest do
  # The Amp desktop app runs every thread in one process, its runner (`amp --no-tui …
  # --runner-id …`). A thread's own clients (its shell's commands, and the client the hub
  # plugin starts for it with AMP_CURRENT_THREAD_ID) name the thread: `<folder>-amp-<end of
  # the thread id>`, session `amp:<thread>`, and the thread goes to the hub with the agent.
  # The runner's MCP server (one per folder, no thread) keeps the folder's name, without
  # push. Terminal Amp, whose shells may carry AMP_CURRENT_THREAD_ID too, is named as before.
  #
  # Checks on made-up process chains, in this VM (priv/hub/client/names.exs: HubName.agent/3, plan/3).
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [HubName, HubCli]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  @thread "T-019abc12-3456-7def-8901-23456789de1f"

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup do
    for name <-
          ~w(AMP_CURRENT_THREAD_ID AGENT_THREAD_ID HUB_HEADLESS_TURN REX_BLOCK AMP_RUNNER_SUPERVISOR_PID) do
      old = System.get_env(name)
      on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
      System.delete_env(name)
    end

    :ok
  end

  @beam {1, "beam.smp", "x", "x"}
  @zsh {4000, "zsh", "x", "-zsh"}
  @started "Sat Nov 21 03:00:00 2026"
  # the runner as ps shows it (values made up; the real ones carry tokens)
  @runner {85617, "amp", @started,
           "/Users/a/.amp/bin/amp --no-tui --no-serve-cwd --output-format json --runner-id r-1 --desktop d-1"}
  @terminal {57201, "amp", @started, "amp threads continue T-01a1ab43"}
  # the desktop app, which starts the runner
  @app {85101, "Amp", @started, "/Applications/Amp.app/Contents/MacOS/Amp"}

  defp runtime(parent_pid),
    do:
      {parent_pid + 1, "amp", @started,
       "/Users/a/.amp/bin/amp run /var/folders/jd/x/T/amp-plugin-runtime-Ab/plugin-runtime.ts /Users/a/.config/amp/plugins/hub-inbox.ts"}

  defp folder, do: HubName.folder(File.cwd!())

  defp agent(chain, mode, opts \\ []),
    do: HubName.agent({:ok, chain}, mode, Keyword.put_new(opts, :agent_cwd, "/elsewhere/home"))

  describe "a desktop thread's own client" do
    setup do
      System.put_env("AMP_CURRENT_THREAD_ID", @thread)
      :ok
    end

    test "the plugin's listener (under the plugin runtime): the thread's name, in its folder" do
      a = agent([@beam, runtime(85617), @runner, @app], :mcp, harness: "amp")
      assert a.pid == 85617
      assert a.thread == @thread
      assert a.session == "amp:" <> @thread
      # the folder the plugin started it in (the served one), never the runner's home
      assert a.base == "#{folder()}-amp-6789de1f"
      assert HubName.wire(a)["thread"] == @thread
    end

    test "its shell's command: the same thread, the same session" do
      a = agent([@beam, @zsh, @runner, @app], :cli)
      assert {a.pid, a.thread, a.session} == {85617, @thread, "amp:" <> @thread}

      refute Map.has_key?(
               HubName.plan(nil, :cli, chain: {:ok, [@beam, @zsh, @runner, @app]}),
               :desktop
             )
    end

    test "a thread id that is not one is no thread: the runner's folder agent, as for its MCP server" do
      for bad <- ["T-", "../T-1", "T-1 2", "X-123", "t-1", "", "T-" <> String.duplicate("a", 41)] do
        System.put_env("AMP_CURRENT_THREAD_ID", bad)
        a = agent([@beam, @zsh, @runner, @app], :cli)
        refute Map.has_key?(a, :thread), bad
        assert a.runner
      end
    end

    test "terminal Amp: as before, whatever its shell carries" do
      a = agent([@beam, @zsh, @terminal], :cli)
      refute Map.has_key?(a, :thread)
      assert {a.base, a.session, a.runner} == {"#{folder()}-amp", nil, false}
      refute Map.has_key?(HubName.wire(a), "thread")

      # its plugin's client: the Amp process's folder, as before
      p = agent([@beam, runtime(57201), @terminal], :mcp, harness: "amp")
      assert {p.pid, p.dir, p.base, p.session} == {57201, "/elsewhere/home", "home-amp", nil}
      refute Map.has_key?(p, :thread)
    end

    test "an argument that only mentions --runner-id is no runner" do
      for args <- ["amp -x look at --runner-idx", "amp -x 'a--runner-id'"] do
        a = agent([@beam, @zsh, {300, "amp", @started, args}, @app], :cli)
        refute Map.has_key?(a, :thread), args
      end
    end

    test "a terminal Amp whose prompt has the runner's option is no runner: its shell and its MCP server as before" do
      # ps joins the arguments: the quotes around the prompt are gone
      prompt = {300, "amp", @started, "amp -x what does --runner-id do"}
      a = agent([@beam, @zsh, prompt, @zsh], :cli)
      refute Map.has_key?(a, :thread)
      refute a.runner

      plan =
        elem(
          with_io(:stderr, fn ->
            HubName.plan(nil, :mcp, chain: {:ok, [@beam, prompt, @zsh]}, harness: "amp")
          end),
          0
        )

      refute Map.has_key?(plan, :desktop)
      assert HubName.push?(plan, true)

      # the runner's arguments, but not started by the app: no runner either, whatever is
      # above it (another process, one of another name, or nothing)
      for above <- [
            [@zsh],
            [{85101, "Amp Helper", @started, "x"}],
            [{85101, "amp", @started, "x"}],
            []
          ] do
        a = agent([@beam, @zsh, @runner | above], :cli)
        refute Map.has_key?(a, :thread), inspect(above)
        refute a.runner
      end

      # nor the plugin's listener under such a runner
      p = agent([@beam, runtime(85617), @runner], :mcp, harness: "amp")
      refute Map.has_key?(p, :thread)
    end

    test "a thread id of 40 characters is one" do
      long = "T-" <> String.duplicate("a", 38)
      System.put_env("AMP_CURRENT_THREAD_ID", long)
      assert agent([@beam, @zsh, @runner, @app], :cli).thread == long
    end
  end

  describe "the desktop app's MCP server (no thread)" do
    test "the folder's name, no push, and it says the threads ask from the shell" do
      chain = {:ok, [@beam, @runner, @app]}

      plan =
        with_io(:stderr, fn -> HubName.plan(nil, :mcp, chain: chain, harness: "amp") end)
        |> elem(0)

      assert %{name: nil, source: "folder", desktop: true} = plan
      refute HubName.push?(plan, true)
      assert plan.agent.base == "#{folder()}-amp"
      refute Map.has_key?(plan.agent, :thread)

      # the same if Amp ever starts it with a thread's variable: it serves every thread
      System.put_env("AMP_CURRENT_THREAD_ID", @thread)

      again =
        elem(with_io(:stderr, fn -> HubName.plan(nil, :mcp, chain: chain, harness: "amp") end), 0)

      assert %{desktop: true, agent: %{base: base}} = again
      assert base == "#{folder()}-amp"
      refute Map.has_key?(again.agent, :thread)

      note = HubName.desktop_note("proj-amp")
      assert note =~ "`proj-amp`"
      assert note =~ "shared by every thread"
      assert note =~ "from this thread's shell"
      assert HubName.desktop_note(nil) =~ "once the hub answers"

      assert HubName.desktop_ask_note("proj-amp") =~
               "arrives in the inbox of proj-amp (the `inbox` tool reads it)"

      assert HubName.desktop_ask_note(nil) =~ "the inbox of this folder's hub name"
    end

    test "an older plugin's client (no thread given) under the runner: as before, with push" do
      chain = {:ok, [@beam, runtime(85617), @runner, @app]}

      plan =
        with_io(:stderr, fn ->
          HubName.plan(nil, :mcp, chain: chain, harness: "amp", agent_cwd: "/Users/a")
        end)
        |> elem(0)

      refute Map.has_key?(plan, :desktop)
      assert HubName.push?(plan, true)
      assert {plan.agent.pid, plan.agent.base, plan.agent.runner} == {85617, "a-amp", false}
    end

    test "AGENT_THREAD_ID when AMP_CURRENT_THREAD_ID is not set" do
      System.put_env("AGENT_THREAD_ID", @thread)
      assert agent([@beam, @zsh, @runner, @app], :cli).thread == @thread
      System.put_env("AMP_CURRENT_THREAD_ID", "T-first-1")
      assert agent([@beam, @zsh, @runner, @app], :cli).thread == "T-first-1"
    end

    test "a terminal Amp's MCP server: as before" do
      plan =
        with_io(:stderr, fn ->
          HubName.plan(nil, :mcp, chain: {:ok, [@beam, @terminal, @zsh]}, harness: "amp")
        end)
        |> elem(0)

      refute Map.has_key?(plan, :desktop)
    end
  end

  test "a thread's plain ask, nothing listening: where the answer waits, and the reload" do
    Process.put({HubCli, :listening}, "none")
    line = HubCli.unheard("proj-amp-6789de1f")
    # the fact first, then the causes, the upgrade one of them
    assert line =~
             ~r/\A\nNothing listens for proj-amp-6789de1f now, so the answer waits in proj-amp-6789de1f's inbox/

    assert line =~ "`hub inbox`"
    assert line =~ "may be off (from Amp's command menu), stopped for other threads"
    assert line =~ "may predate it: `plugins: reload`"

    for heard <- ["push", "waiting", nil] do
      Process.put({HubCli, :listening}, heard)
      assert HubCli.unheard("proj-amp-6789de1f") == ""
    end
  after
    Process.delete({HubCli, :listening})
  end

  # `whoami` under the desktop runner without a thread: why, for the plugin to say
  test "whoami's no_thread: why a client under the runner got no thread" do
    said = ~s({"name":"proj-amp","source":"folder"})
    plan = %{name: nil, source: "folder", agent: nil}
    runs = {:ok, [@beam, @zsh, @runner, @app]}
    why = fn plan, chain -> JSON.decode!(HubName.no_thread(said, plan, chain))["no_thread"] end

    # not under the runner, or a thread named: as the hub said it
    assert HubName.no_thread(said, plan, runs) == said
    System.put_env("AMP_RUNNER_SUPERVISOR_PID", "85617")
    with_thread = ~s({"name":"proj-amp-6789de1f","source":"folder","thread":"#{@thread}"})
    assert HubName.no_thread(with_thread, plan, runs) == with_thread

    assert why.(%{plan | source: "env"}, runs) == "name"
    assert why.(%{plan | agent: %{thread: @thread}}, runs) == "hub"
    assert why.(plan, :error) == "processes"
    assert why.(plan, {:ok, [@beam, @zsh, @runner, @zsh]}) == "app"
    assert why.(plan, {:ok, [@beam, @zsh, @runner]}) == "app"
    assert why.(plan, {:ok, [@beam, runtime(85617), @runner, @zsh]}) == "app"
    assert why.(plan, runs) == "thread_id"
    assert why.(plan, {:ok, [@beam, runtime(85617), @runner, @app]}) == "thread_id"
    assert why.(plan, {:ok, [@beam, @zsh, @terminal, @zsh]}) == "runner"
    assert why.(plan, {:ok, [@beam, @zsh]}) == "runner"

    # the process agent/3 names the client for, not any amp above: an agent between them
    # (a Claude Code started in the thread's shell) is no runner's own
    nested = {:ok, [@beam, @zsh, {7000, "claude", @started, "claude"}, @zsh, @runner, @app]}
    assert agent(elem(nested, 1), :cli).harness == "claude"
    assert why.(plan, nested) == "runner"

    # every step as agent/3 takes it: where it names the thread, no reason is needed
    for chain <- [[@beam, @zsh, @runner, @app], [@beam, runtime(85617), @runner, @app]] do
      System.put_env("AMP_CURRENT_THREAD_ID", @thread)
      assert agent(chain, :cli).thread == @thread
      System.delete_env("AMP_CURRENT_THREAD_ID")
      assert why.(plan, {:ok, chain}) == "thread_id"
    end

    System.put_env("HUB_HEADLESS_TURN", "1")
    assert why.(plan, runs) == "headless"
    System.delete_env("HUB_HEADLESS_TURN")

    # only the hub's JSON object is changed, and only by the one key, a code: no arguments
    for other <- ["not json", "[1]", ~s("x")],
        do: assert(HubName.no_thread(other, plan, runs) == other)

    who = JSON.decode!(HubName.no_thread(said, plan, {:ok, [@beam, @zsh, @runner, @zsh]}))
    assert Map.keys(who) |> Enum.sort() == ["name", "no_thread", "source"]
    assert who["no_thread"] =~ ~r/\A[a-z_]{1,32}\z/

    System.put_env("AMP_RUNNER_SUPERVISOR_PID", "")
    assert HubName.no_thread(said, plan, runs) == said
  end

  test "the short thread: the id's last 8 characters, without dashes, lower case" do
    assert HubName.short_thread(@thread) == "6789de1f"
    assert HubName.short_thread("T-ABC") == "tabc"
    assert HubName.short_thread("T-" <> String.duplicate("a", 40)) == String.duplicate("a", 8)
  end
end
