defmodule Hub.MigrateHubCallReTest do
  # 20261124200000_add_hub_call_re on a ledger as v0.1.0-pre.16 left it (its newest migration
  # is 20261124120000): calls from before follow nothing and replace nothing, and read as
  # ordinary calls. A database of its own, not the sandboxed one; migrations compile again in
  # this VM, so module conflicts are ignored and the test is not async.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  @pre16 20_261_124_120_000
  @re 20_261_124_200_000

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

  test "a pre.16 ledger: its calls read with no re_call_id and replaces false", %{tmp_dir: dir} do
    db = Path.join(dir, "hub.db")
    now = DateTime.utc_now()

    with_db(db, fn pid ->
      Ecto.Migrator.run(Hub.Repo, :up, to: @pre16, dynamic_repo: pid, log: false)

      {1, _} =
        Hub.Repo.insert_all("hub_calls", [
          %{
            from_name: "a",
            from_kind: "session",
            to_name: "b",
            to_kind: "session",
            body: "before",
            status: "answered",
            deadline_at: now,
            inserted_at: now,
            updated_at: now
          }
        ])

      assert @re in Ecto.Migrator.run(Hub.Repo, :up, all: true, dynamic_repo: pid, log: false)

      assert [%Hub.Call{body: "before", re_call_id: nil, replaces: false, status: "answered"}] =
               Hub.Repo.all(Hub.Call)

      assert Hub.call_view(hd(Hub.Repo.all(Hub.Call))) |> Map.take([:re, :replaces]) == %{}
    end)
  end
end
