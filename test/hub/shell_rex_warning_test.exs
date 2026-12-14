defmodule Hub.ShellRexWarningTest do
  # A person's shell in a Rex pane (no agent above it) never takes the pane's name from
  # rex-agents, fresh file or stale, so a refused names file (rex-agents stopped) prints nothing
  # there: the name is cli-$USER either way. A client with a program between it and the pane's
  # `login` (an agent, known or not) still says why the file was not used: there the file
  # decides the name. HubName.plan/3 and HubName.pane_shell?/1 in priv/hub/client/names.exs,
  # run in this VM with a made-up process chain.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @block "block:01a2b10c-0000-7000-8000-0000000b10c1"

  @hub {300, "beam.smp", "x", "beam.smp"}
  @zsh {4000, "zsh", "x", "-zsh"}
  @login {3999, "login", "x", "/usr/bin/login -flp user"}
  @rex {8607, "rex", "x", "Rex Server.app/Contents/MacOS/rex"}
  @claude {100, "claude", "Sat Nov 21 03:00:00 2026", "claude"}
  @other {200, "pi", "Sat Nov 21 03:00:00 2026", "pi"}

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  setup %{tmp_dir: tmp} do
    for k <-
          ~w(HUB_NAME REX_SESSION REX_SERVER HUB_SOCKET HUB_HOME CLAUDE_CODE_SESSION_ID
             CLAUDECODE CODEX_THREAD_ID HUB_HEADLESS_TURN AMP_CURRENT_THREAD_ID AGENT_THREAD_ID
             AMP_RUNNER_SUPERVISOR_PID HUB_AMP_THREAD XDG_STATE_HOME),
        do: env(k, nil)

    env("REX_AGENTS_STATE", tmp)
    env("REX_BLOCK", @block)

    # a names file rex-agents saved 12 minutes ago and not since (it stopped)
    path = Path.join(tmp, "names.json")

    File.write!(
      path,
      JSON.encode!(%{
        "version" => 1,
        "server" => "test",
        "saved_at" => System.os_time(:second) - 720,
        "blocks" => %{
          @block => %{"hub_name" => "pane-agent", "kind" => "claude", "pids" => [100]}
        }
      })
    )

    File.chmod!(path, 0o600)
    :ok
  end

  defp env(name, value) do
    old = System.get_env(name)
    on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
    if value, do: System.put_env(name, value), else: System.delete_env(name)
  end

  defp plan(chain), do: with_io(:stderr, fn -> HubName.plan(nil, :cli, chain: {:ok, chain}) end)

  test "a shell in the pane: cli-$USER and no line about the names file" do
    {plan, err} = plan([@hub, @zsh, @login, @rex])
    assert %{source: "user", agent: nil} = plan
    assert plan.name == HubCli.user_name()
    refute err =~ "rex-agents"
    assert HubName.pane_shell?({:ok, [@hub, @zsh, @login, @rex]})
  end

  test "a program the client does not know between it and the pane: the line stays" do
    {plan, err} = plan([@hub, @zsh, @other, @zsh, @login, @rex])
    assert %{source: "user", agent: nil} = plan
    assert err =~ "hub: no name from rex-agents: "
    assert err =~ "was saved 12 min ago (rex-agents saves every 2 min: is it running?); not used"
    refute HubName.pane_shell?({:ok, [@hub, @zsh, @other, @zsh, @login, @rex]})
  end

  test "inside an agent: the line stays (the file would decide the name)" do
    {plan, err} = plan([@hub, @zsh, @claude, @zsh, @login, @rex])
    assert plan.source == "folder"
    assert err =~ "hub: no name from rex-agents: "
  end

  test "no login in the chain, or no chain: nothing is assumed" do
    refute HubName.pane_shell?({:ok, [@hub, @zsh, @rex]})
    refute HubName.pane_shell?({:ok, [@hub, @zsh]})
    refute HubName.pane_shell?(:error)

    {_plan, err} = plan([@hub, @zsh, @rex])
    assert err =~ "hub: no name from rex-agents: "
  end
end
