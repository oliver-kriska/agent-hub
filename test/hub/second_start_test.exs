defmodule Hub.SecondStartTest do
  # A hub start while a hub already answers on the socket (call 100: `hubd start --help`
  # booted a second hub against the live data directory). It must stop before it writes
  # anything, in one line, without a dump. Not async: the real start below runs `mix` in the
  # dev env, as test/hub/hub_only_test.exs does (minutes on a fresh clone).
  use ExUnit.Case, async: false

  @root Path.expand("../..", __DIR__)

  test "the boot reconcile runs only once the socket is this hub's, and before Oban" do
    {:ok, {_flags, specs}} = Hub.Supervisor.init([])
    ids = Enum.map(specs, & &1.id)
    socket = Enum.find_index(ids, &(&1 == Hub.Socket))
    reconcile = Enum.find_index(ids, &(&1 == :reconcile))
    assert is_integer(socket) and is_integer(reconcile) and reconcile > socket

    full = Enum.map(Hub.Application.children(:hub), &id/1)
    hub = Enum.find_index(full, &(&1 == Hub.Supervisor))
    oban = Enum.find_index(full, &(&1 == Oban))
    assert is_integer(hub) and is_integer(oban) and oban > hub
  end

  defp id({module, _opts}), do: module
  defp id(module), do: module

  test "a start that fails at the listen ends with the socket's one line" do
    why = "a hub is already listening on /x/hub.sock; stop it first"

    reason =
      {:shutdown,
       {:failed_to_start_child, Hub.Supervisor,
        {:shutdown, {:failed_to_start_child, Hub.Socket, {:listen_failed, why}}}}}

    assert Hub.Application.listen_refusal(reason) == why

    assert Hub.Application.listen_refusal({:shutdown, {:failed_to_start_child, X, :boom}}) ==
             nil
  end

  test "live/1 names a hub that answers, and nothing else" do
    dir =
      Path.join(System.tmp_dir!(), "live-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "h.sock")

    assert Hub.Socket.live(path) == nil
    {:ok, lsock} = :gen_tcp.listen(0, ifaddr: {:local, path})
    assert Hub.Socket.live(path) =~ "a hub is already listening on #{path}"
    :gen_tcp.close(lsock)
    # the file a dead listener left: nobody answers
    assert File.exists?(path)
    assert Hub.Socket.live(path) == nil
    File.rm!(path)
    File.write!(path, "x")
    assert Hub.Socket.live(path) == nil
  end

  @setup ~S"""
  {:ok, _} = Hub.register(%{name: "alice", kind: "session"})
  {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
  {:ok, call} = Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "x"}, dispatch: :none)
  job =
    %{"call_id" => call.id, "mode" => "request"}
    |> Oban.Job.new(worker: "Hub.Workers.AmpTurn", queue: "hub")
    |> Ecto.Changeset.change(state: "executing", attempted_at: DateTime.utc_now(), attempt: 1)
    |> Hub.Repo.insert!()
  IO.puts("ROWS #{call.id} #{job.id} #{call.status}")
  """

  # A real start, as `mix run` (and so `hubd start`) does it, against a data
  # directory whose socket a live hub holds, with a thread turn that hub is running.
  @tag timeout: 300_000
  test "a second start with a live hub stops in one line, before it touches the live hub's turn" do
    assert System.find_executable("sqlite3"), "this test reads the data with the sqlite3 CLI"

    home =
      Path.join(System.tmp_dir!(), "second-#{System.pid()}-#{System.unique_integer([:positive])}")

    sock = Path.join(home, "hub.sock")
    assert byte_size(sock) < 104, "socket path too long for macOS"
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf!(home) end)

    env = [
      {"MIX_ENV", "dev"},
      {"HUB_HOME", home},
      {"RELEASE_ROOT", nil},
      {"ERL_CRASH_DUMP", nil}
      | Enum.map(
          ~w(HUB_SOCKET HUB_NAME MIX_TARGET MIX_BUILD_PATH MIX_DEPS_PATH
             SLACK_BOT_TOKEN SLACK_APP_TOKEN SLACK_CHANNEL SLACK_TEAM_ID SLACK_APP_ID
             SLACK_USER_NAMES SLACK_ALLOWED_USERS),
          &{&1, nil}
        )
    ]

    mix = fn args -> System.cmd("mix", args, cd: @root, env: env, stderr_to_stdout: true) end

    # this start's own dump, not one left by something else: as it was before the start
    root_dump = Path.join(@root, "erl_crash.dump")
    dump_before = File.stat(root_dump, time: :posix)

    # the live hub's data: a call and the Amp turn job it is running
    {out, 0} =
      mix.([
        "do",
        "ecto.create",
        "--quiet",
        "+",
        "ecto.migrate",
        "--quiet",
        "+",
        "run",
        "-e",
        @setup
      ])

    assert [_, call_id, job_id, status] = Regex.run(~r/^ROWS (\d+) (\d+) (\S+)$/m, out), out

    # the live hub: something that answers on its socket
    File.rm(sock)
    {:ok, lsock} = :gen_tcp.listen(0, ifaddr: {:local, sock})
    on_exit(fn -> :gen_tcp.close(lsock) end)

    # no --no-halt: a start that got through would print and end instead of running on
    {out, code} = mix.(["run", "--no-compile", "--no-deps-check", "-e", "IO.puts(:started)"])

    assert code == 1, out

    assert out ==
             "hubd: not starting: a hub is already listening on #{sock}; stop it first, " <>
               "or set another `config :hub, hub_socket:`\n"

    refute File.exists?(Path.join(home, "erl_crash.dump"))
    # the live hub's socket is still there and still answers
    assert Hub.Socket.live(sock)
    assert File.stat(root_dump, time: :posix) == dump_before, "the start wrote #{root_dump}"

    db = Path.join(home, "hub.db")
    sql = fn q -> System.cmd("sqlite3", [db, q]) |> elem(0) |> String.trim() end
    assert sql.("select state from oban_jobs where id = #{job_id}") == "executing"
    assert sql.("select status from hub_calls where id = #{call_id}") == status
    assert sql.("select count(*) from hub_events where kind like '%orphaned%'") == "0"
  end
end
