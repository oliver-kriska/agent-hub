defmodule Script.AntigravityHubTrialTest do
  # script/antigravity-probe/run-hub-trial.sh: its dry run writes the trial's files and prints
  # every command without starting the hub or `agy` (a stand-in on PATH that records any call).
  # No test starts the real program or touches the real home.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "script/antigravity-probe/run-hub-trial.sh")
  @hub_exs Path.join(@root, "priv/hub/hub.exs")

  setup do
    # short: the trial's socket path must stay under 100 bytes, whatever TMPDIR is
    base = "/tmp/aht-#{System.pid()}-#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf!(base) end)
    bin = Path.join(base, "bin")
    home = Path.join(base, "home")
    File.mkdir_p!(bin)
    File.mkdir_p!(home)
    called = Path.join(base, "agy-called")
    File.write!(Path.join(bin, "agy"), "#!/bin/sh\necho \"$@\" >> #{called}\nexit 0\n")
    File.chmod!(Path.join(bin, "agy"), 0o755)
    %{base: base, bin: bin, home: home, called: called}
  end

  test "the dry run writes the hub's MCP server, its session-only settings, and starts nothing",
       ctx do
    dir = Path.join(ctx.base, "trial")
    {out, 0} = run(["--dry-run", dir], ctx)
    dir = real_path(dir)

    refute File.exists?(ctx.called)
    assert File.ls!(ctx.home) == []
    # no hub: no socket, no database
    assert File.ls!(Path.join(dir, "agent-hub")) == []

    client = Path.join(real_path(@root), "bin/hub")

    assert %{"mcpServers" => %{"hub" => server}} =
             dir |> Path.join("ws/.agents/mcp_config.json") |> File.read!() |> JSON.decode!()

    assert Map.keys(server) |> Enum.sort() == ~w(args command env)
    assert server["command"] == client
    assert server["args"] == ["mcp", "--harness", "antigravity"]
    assert server["env"]["HUB_HOME"] == Path.join(dir, "agent-hub")
    # never the live hub, whatever the starting shell names
    assert server["env"]["HUB_SOCKET"] == Path.join(dir, "agent-hub/hub.sock")
    assert server["env"]["HUB_NAME"] == ""

    # one rule per hub tool: the client's own list
    settings = dir |> Path.join("settings.json") |> File.read!() |> JSON.decode!()
    # the hub's tools, and the one command T6's turn runs
    assert settings["permissions"]["allow"] ==
             Enum.map(tool_names(), &"mcp(hub/#{&1})") ++ ["command(/bin/sleep 20)"]

    assert settings["trustedWorkspaces"] == [Path.join(dir, "ws")]

    # the hook, once the client has its subcommand
    hooks = Path.join(dir, "ws/.agents/hooks.json")

    if File.read!(@hub_exs) =~ ~s("antigravity-hook") do
      assert %{"hub" => %{"SessionStart" => [h], "PreInvocation" => [h]}} =
               hooks |> File.read!() |> JSON.decode!()

      assert h["command"] =~ "'#{client}' antigravity-hook"
      assert h["command"] =~ "HUB_HOME='#{Path.join(dir, "agent-hub")}'"
    else
      refute File.exists?(hooks)
    end

    assert out =~ "mix run --no-halt"
    assert out =~ "HUB_HOME=#{Path.join(dir, "agent-hub")}"

    for {step, resume} <- [
          {"T1", false},
          {"T2", true},
          {"T3", false},
          {"T4", true},
          {"T6", false}
        ] do
      assert out =~ "== #{step}: in #{Path.join(dir, "ws")}"

      line =
        out |> String.split("\n") |> Enum.find(&(&1 =~ "--log-file #{dir}/out/#{step}.agy.log"))

      assert line =~ "--settings #{dir}/settings.json"
      assert line =~ "--print-timeout 180s"
      assert String.contains?(line, "--conversation DRY-T1") == resume
    end

    assert out =~ "hub --as demo inbox"
    # T4 asks the name T1's request came from (the dry run's stand-in), not a name a step set
    # on the way (`turn` once overwrote it with "T3")
    assert out =~ "== T4: a turn on A; once DRY-NAME is online, demo asks it (call M)"
    assert out =~ "hub --as demo ask DRY-NAME 'ping-5: answer this with the text pong-5'"
    # T6: a new conversation, the name asked beside its turn
    assert out =~ "== T6: a turn on a new conversation C; once DRY-NAME is online, demo asks it"
    assert out =~ "hub --as demo ask DRY-NAME 'ping-6: answer this with the text pong-6'"
    assert out =~ "hub --as demo answer N1 pong-1"
    assert out =~ "dry run: nothing was run"

    for line <- String.split(File.read!(@script), "\n"),
        not String.starts_with?(String.trim(line), "#"),
        do: refute(line =~ "--dangerously")

    refute out =~ "--dangerously"
  end

  test "the hook's line runs this checkout's client on the throwaway hub, every value quoted",
       ctx do
    dir = Path.join(ctx.base, "hooked")
    {_, 0} = run(["--dry-run", dir], ctx, [{"HUB_TRIAL_HOOKS", "1"}])
    dir = real_path(dir)
    client = Path.join(real_path(@root), "bin/hub")

    assert %{"hub" => %{"SessionStart" => [h], "PreInvocation" => [h]}} =
             dir |> Path.join("ws/.agents/hooks.json") |> File.read!() |> JSON.decode!()

    assert h["type"] == "command"
    assert h["timeout"] == 5

    # the line as `sh -c` runs it: env with each value, then the client
    {out, 0} =
      System.cmd("/bin/sh", [
        "-c",
        String.replace(h["command"], "env ", "printf '%s\\n' ", global: false)
      ])

    assert out =~ "HUB_HOME=#{Path.join(dir, "agent-hub")}\n"
    assert out =~ "HUB_SOCKET=#{Path.join(dir, "agent-hub/hub.sock")}\n"
    assert out =~ "HUB_NAME=\n"
    assert out =~ "#{client}\nantigravity-hook\n"
  end

  test "a client that cannot start outside the checkout stops the run before the hub, saying why",
       ctx do
    # a real run (no --dry-run) with stand-ins for agy and mix on a PATH without elixir
    mix_called = Path.join(ctx.base, "mix-called")
    File.write!(Path.join(ctx.bin, "mix"), "#!/bin/sh\necho \"$@\" >> #{mix_called}\nexit 0\n")
    File.chmod!(Path.join(ctx.bin, "mix"), 0o755)
    dir = Path.join(ctx.base, "noerl")

    {out, 1} =
      System.cmd("/bin/sh", [@script, dir],
        env: [
          {"HOME", ctx.home},
          {"PATH", ctx.bin <> ":/usr/bin:/bin"},
          {"GIT_DIR", nil},
          {"GIT_WORK_TREE", nil}
        ],
        stderr_to_stdout: true
      )

    assert out =~ "the hub client cannot start from #{real_path(dir)}/ws: "
    assert out =~ "export MISE_ERLANG_VERSION and MISE_ELIXIR_VERSION"
    # no migration, no hub: mix was never run
    refute File.exists?(mix_called)
    refute File.exists?(Path.join(real_path(dir), "agent-hub/hub.sock"))
  end

  test "the table's verdicts run under /bin/sh (bash 3.2 on macOS), and no case sits inside $( )" do
    script = File.read!(@script)
    [_, defs] = Regex.run(~r/# verdicts:begin[^\n]*\n(.*)# verdicts:end/s, script)

    run = fn call ->
      {out, 0} = System.cmd("/bin/sh", ["-c", defs <> "\n" <> call], stderr_to_stdout: true)
      String.trim(out)
    end

    # what run 5 had: the rows came out as "echo LISTED:" and "echo taken:"
    assert run.(~s|child_said "$(echo ' inbox is empty')"|) == "nothing of it:  inbox is empty"
    assert run.(~s|child_said ' lists ping-5 from demo'|) == "LISTED:  lists ping-5 from demo"
    assert run.(~s|child_said ''|) == "no SUBAGENT line"

    assert run.(~s|x=$(took_by 'antigravity:C-1 (answered)' C-1); echo "$x"|) ==
             "taken: antigravity:C-1 (answered)"

    assert run.(~s|took_by 'antigravity:A-1 (answered)' C-1|) ==
             "not taken: antigravity:A-1 (answered)"

    assert run.(~s|took_by '' C-1|) == "not taken: unknown"

    # the shape that broke: a case inside a command substitution
    refute script =~ ~r/\$\(\s*case\b/
  end

  test "the folder must be empty, plain and outside a repository", ctx do
    taken = Path.join(ctx.base, "taken")
    File.mkdir_p!(taken)
    File.write!(Path.join(taken, "x"), "")
    {msg, 1} = run(["--dry-run", taken], ctx)
    assert msg =~ "is not empty"

    {msg, 1} = run(["--dry-run", Path.join(ctx.base, "a b")], ctx)
    assert msg =~ "only letters, digits"
    refute File.exists?(Path.join(ctx.base, "a b"))

    {msg, 1} =
      run(
        [
          "--dry-run",
          Path.join(
            @root,
            "_build/agy-hub-trial-#{System.pid()}-#{System.unique_integer([:positive])}"
          )
        ],
        ctx
      )

    assert msg =~ "inside a git repository"

    {msg, 1} = run(["--dry-run", "-x"], ctx)
    assert msg =~ "not an option"
  end

  defp run(args, ctx, extra \\ []) do
    System.cmd("/bin/sh", [@script | args],
      env:
        extra ++
          [
            {"HOME", ctx.home},
            {"PATH", ctx.bin <> ":" <> System.get_env("PATH", "")},
            {"GIT_DIR", nil},
            {"GIT_WORK_TREE", nil}
          ],
      stderr_to_stdout: true
    )
  end

  defp tool_names do
    [_, words] = Regex.run(~r/@tool_names ~w\(([^)]*)\)/, File.read!(@hub_exs))
    String.split(words)
  end

  defp real_path(path) do
    {out, 0} = System.cmd("/bin/sh", ["-c", ~s(cd "$1" && pwd -P), "sh", path])
    String.trim(out)
  end
end
