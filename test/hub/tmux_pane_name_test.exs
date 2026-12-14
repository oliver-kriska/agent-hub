defmodule Hub.TmuxPaneNameTest do
  # A client under tmux, screen or zellij in a Rex pane: REX_BLOCK is the pane's, inherited by
  # every multiplexer pane, while the pane's agent is never its ancestor (the multiplexer's
  # server is the panes' parent). The pane's name can never be its own, so the lookup says so
  # at once (`:absent`) and the first attach does not wait `@pane_wait_ms` (12 s) for it.
  # HubRexName.lookup/1 and HubName.plan/3 in priv/hub/client/names.exs, run in this VM with
  # a made-up process chain.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @block "block:01a2b10c-0000-7000-8000-0000000b10c1"

  @hub {300, "beam.smp", "x", "beam.smp"}
  @zsh {4000, "zsh", "x", "-zsh"}
  @claude {100, "claude", "Sat Nov 21 03:00:00 2026", "claude"}
  @tmux {500, "tmux", "x", "tmux"}
  @login {3999, "login", "x", "/usr/bin/login -flp user"}
  @rex {8607, "rex", "x", "Rex Server.app/Contents/MacOS/rex"}

  # a claude in a tmux pane, and one in the Rex pane itself
  @in_tmux [@hub, @claude, @zsh, @tmux]
  @in_pane [@hub, @claude, @zsh, @login, @rex]

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  setup %{tmp_dir: tmp} do
    for k <-
          ~w(HUB_NAME REX_SESSION REX_SERVER HUB_SOCKET HUB_HOME CLAUDE_CODE_SESSION_ID
             CLAUDECODE CODEX_THREAD_ID HUB_HEADLESS_TURN AMP_CURRENT_THREAD_ID AGENT_THREAD_ID
             AMP_RUNNER_SUPERVISOR_PID HUB_AMP_THREAD XDG_STATE_HOME TMUX STY ZELLIJ),
        do: env(k, nil)

    env("REX_AGENTS_STATE", tmp)
    env("REX_BLOCK", @block)

    # a fresh names file whose agent for this pane is another process (not yet this one's)
    path = Path.join(tmp, "names.json")

    File.write!(
      path,
      JSON.encode!(%{
        "version" => 1,
        "server" => "test",
        "saved_at" => System.os_time(:second) - 5,
        "blocks" => %{
          @block => %{"hub_name" => "pane-agent", "kind" => "claude", "pids" => [777]}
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

  test "in the Rex pane the lookup still waits for the agent to be listed" do
    assert {:no, :pending, _} = HubRexName.lookup(chain: {:ok, @in_pane})
  end

  test "under tmux the lookup answers at once: no pane name there" do
    assert {:no, :absent, why} = HubRexName.lookup(chain: {:ok, @in_tmux})
    assert why =~ "terminal multiplexer"

    # its variable alone does not: Rex started from a tmux shell passes TMUX to every pane,
    # whose agent is an ancestor all the same
    env("TMUX", "/private/tmp/tmux-501/default,123,0")
    assert {:no, :pending, _} = HubRexName.lookup(chain: {:ok, @in_pane})
  end

  test "an MCP server in a tmux pane: a folder plan with nothing to wait for, and no line" do
    {plan, err} =
      with_io(:stderr, fn ->
        HubName.plan(nil, :mcp, chain: {:ok, @in_tmux}, harness: "claude")
      end)

    assert plan.source == "folder"
    refute Map.has_key?(plan, :pending)
    refute err =~ "rex-agents"

    # in the pane itself the plan still waits (`HubName.settle/2`)
    {plan, _} =
      with_io(:stderr, fn ->
        HubName.plan(nil, :mcp, chain: {:ok, @in_pane}, harness: "claude")
      end)

    assert Map.has_key?(plan, :pending)
  end
end
