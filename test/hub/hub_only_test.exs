defmodule Hub.HubOnlyTest do
  # The hub's start, now that chief proper is gone (HUB_ONLY=1, its "hub alone" switch, is
  # not read any more). Changes env vars, so not async.
  use ExUnit.Case, async: false

  @root Path.expand("../..", __DIR__)

  test "the hub-only tree is the Repo, the hub and Oban with only the hub queue" do
    assert [Hub.Repo, Hub.Supervisor, {Oban, oban}] = Hub.Application.children(:hub)
    assert oban[:queues] == [hub: 2]
  end

  test "a release build carries no paths of the build machine; runtime.exs sets them at start" do
    config = Config.Reader.read!(Path.join(@root, "config/config.exs"), env: :prod, target: :host)
    assert config[:hub][Hub.Repo][:database] == nil

    for key <- [:hub_socket, :log_dir],
        do: assert(Keyword.fetch!(config[:hub], key) == nil, "#{key} is set")

    old = Map.new(~w(HUB_HOME RELEASE_ROOT), &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    Enum.each(Map.keys(old), &System.delete_env/1)
    runtime = Path.join(@root, "config/runtime.exs")

    assert_raise RuntimeError, ~r/needs HUB_HOME/, fn ->
      Config.Reader.read!(runtime, env: :prod, target: :host)
    end

    home = Path.join(System.tmp_dir!(), "hubonly-prod-#{System.pid()}")
    System.put_env("HUB_HOME", home)
    config = Config.Reader.read!(runtime, env: :prod, target: :host)
    assert config[:hub][Hub.Repo][:database] == Path.join(home, "hub.db")
    assert config[:hub][:log_dir] == Path.join(home, "logs")
  end

  # A real start, as the quick start does it (`mix run`), in its own BEAM with its own data directory: no chief process runs, and Oban runs
  # only the hub queue. It runs in
  # the dev env, so on a fresh clone it first compiles the dev build (minutes), and it waits
  # if another `mix` holds that build's lock. The probe returns, so `mix run` halts.
  @tag timeout: 300_000
  test "a hub-only start runs no chief process" do
    home =
      Path.join(
        System.tmp_dir!(),
        "hubonly-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    assert byte_size(Path.join(home, "hub.sock")) < 104, "socket path too long for macOS"
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf!(home) end)

    probe = ~S"""
    ids = for {id, _, _, _} <- Supervisor.which_children(Hub.Application.Supervisor), do: inspect(id)
    chief = for n <- Process.registered(), String.starts_with?(Atom.to_string(n), "Elixir.Chief"), do: inspect(n)
    IO.puts("CHILDREN " <> Enum.join(Enum.sort(ids), ","))
    IO.puts("CHIEF " <> Enum.join(Enum.sort(chief), ","))
    IO.puts("QUEUES " <> inspect(Keyword.keys(Oban.config().queues)))
    IO.puts("PLUGINS " <> inspect(for {p, _} <- Oban.config().plugins, do: p))
    require Logger
    Logger.info("probe: a line for the log file")
    IO.puts("LOGFILE " <> inspect(:logger_std_h.filesync(:agent_hub_log)))
    """

    env = [
      {"MIX_ENV", "dev"},
      {"HUB_HOME", home},
      {"RELEASE_ROOT", nil}
      | Enum.map(
          ~w(HUB_SOCKET HUB_NAME MIX_TARGET MIX_BUILD_PATH MIX_DEPS_PATH
             SLACK_BOT_TOKEN SLACK_APP_TOKEN SLACK_CHANNEL SLACK_TEAM_ID SLACK_APP_ID
             SLACK_USER_NAMES SLACK_ALLOWED_USERS),
          &{&1, nil}
        )
    ]

    {out, status} =
      System.cmd(
        "mix",
        ["do", "ecto.create", "--quiet", "+", "ecto.migrate", "--quiet", "+", "run", "-e", probe],
        cd: @root,
        env: env,
        stderr_to_stdout: true
      )

    assert status == 0, out
    # Hub.LogFile is the hub's own: its log file and the daily line (no part of chief)
    assert out =~ "CHILDREN Hub.LogFile,Hub.Repo,Hub.Supervisor,Oban\n"
    [chief] = Regex.run(~r/^CHIEF (.*)$/m, out, capture: :all_but_first)

    assert chief == "", "processes named Chief run: #{chief}"

    # the hub-only start writes its log in the data folder too, private
    assert out =~ "LOGFILE :ok\n"
    log = Path.join([home, "logs", "hub.log"])
    assert Bitwise.band(File.stat!(Path.dirname(log)).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(log).mode, 0o777) == 0o600

    assert File.read!(log) =~
             ~r/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} \[info\] probe: a line for the log file$/m

    assert out =~ "QUEUES [:hub]\n"
    assert out =~ "PLUGINS [Oban.Pruner]\n"
    assert File.exists?(Path.join(home, "hub.db"))
  end
end
