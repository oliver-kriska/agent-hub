defmodule Hub.MigrateHubEndpointCodexProfileTest do
  # 20261206120000_add_hub_endpoint_codex_profile on a database whose newest migration is
  # 20261128100000, with endpoints in it: they keep everything and run with no profile (the
  # default Codex config, as before). A database of its own, not the sandboxed one; migrations
  # compile again in this VM, so module conflicts are ignored and the test is not async.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  @before 20_261_128_100_000
  @profile 20_261_206_120_000
  @session "01a1e000-0000-7000-8000-00000000c0de"

  setup do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)
    on_exit(fn -> Code.compiler_options(ignore_module_conflict: previous) end)
  end

  defp with_db(db, fun) do
    {:ok, pid} =
      Hub.Repo.start_link(
        name: nil,
        database: db,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        log: false
      )

    previous = Hub.Repo.put_dynamic_repo(pid)

    try do
      fun.(pid)
    after
      Hub.Repo.put_dynamic_repo(previous)
      Supervisor.stop(pid)
    end
  end

  test "endpoints from before keep their fields and run with no profile", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    now = DateTime.utc_now()

    with_db(db, fn pid ->
      Ecto.Migrator.run(Hub.Repo, :up, to: @before, dynamic_repo: pid, log: false)

      {2, _} =
        Hub.Repo.insert_all("hub_endpoints", [
          %{
            name: "codex-a",
            kind: "codex_thread",
            address: @session,
            cwd: dir,
            sandbox: "workspace-write",
            harness: "codex",
            inserted_at: now,
            updated_at: now
          },
          # the same keys in every row (SQLite takes no per-row defaults in one insert)
          %{
            name: "s-1",
            kind: "session",
            address: nil,
            cwd: nil,
            sandbox: nil,
            harness: nil,
            inserted_at: now,
            updated_at: now
          }
        ])

      assert @profile in Ecto.Migrator.run(Hub.Repo, :up,
               all: true,
               dynamic_repo: pid,
               log: false
             )

      endpoints = Hub.Repo.all(Hub.Endpoint) |> Map.new(&{&1.name, &1})

      assert %Hub.Endpoint{
               kind: "codex_thread",
               address: @session,
               sandbox: "workspace-write",
               codex_profile: nil
             } = endpoints["codex-a"]

      assert %Hub.Endpoint{kind: "session", codex_profile: nil} = endpoints["s-1"]

      args = Hub.Adapter.CodexThread.args(endpoints["codex-a"])
      refute "--profile" in args
      assert hd(args) == "exec" and Enum.at(args, 1) == "resume"
    end)
  end
end
