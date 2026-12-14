defmodule Hub.MigrateHubCallsIndexesTest do
  # 20261210150000_index_hub_calls_status_and_time on a ledger as the version before it left
  # it (newest migration 20261210120000): the calls stay, the two indexes are there, and the
  # sweep's expiry reads through the first. A database of its own, not the sandboxed one;
  # migrations compile again in this VM, so module conflicts are ignored and the test is not
  # async.
  use ExUnit.Case, async: false
  import Ecto.Query

  @moduletag :tmp_dir

  @before 20_261_210_120_000
  @indexes 20_261_210_150_000

  setup do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)
    on_exit(fn -> Code.compiler_options(ignore_module_conflict: previous) end)
  end

  test "a ledger of the version before: its calls stay and are read by index", %{tmp_dir: dir} do
    {:ok, pid} =
      Hub.Repo.start_link(
        name: nil,
        database: Path.join(dir, "hub.db"),
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        log: false
      )

    previous = Hub.Repo.put_dynamic_repo(pid)

    try do
      Ecto.Migrator.run(Hub.Repo, :up, to: @before, dynamic_repo: pid, log: false)
      now = DateTime.utc_now()

      row = fn status ->
        %{
          from_name: "a",
          from_kind: "session",
          to_name: "b",
          to_kind: "session",
          body: status,
          status: status,
          deadline_at: now,
          inserted_at: now,
          updated_at: now
        }
      end

      {2, _} = Hub.Repo.insert_all("hub_calls", [row.("answered"), row.("pending")])

      assert @indexes in Ecto.Migrator.run(Hub.Repo, :up,
               all: true,
               dynamic_repo: pid,
               log: false
             )

      %{rows: names} =
        Hub.Repo.query!(
          "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'hub_calls'"
        )

      assert ["hub_calls_inserted_at_index", "hub_calls_status_answer_delivered_at_index"] --
               List.flatten(names) == []

      assert Enum.sort(Hub.Repo.all(from(c in Hub.Call, select: c.body))) ==
               ~w(answered pending)

      %{rows: plan} =
        Hub.Repo.query!(
          "EXPLAIN QUERY PLAN SELECT id FROM hub_calls WHERE status IN (?, ?) AND deadline_at < ?",
          ["pending", "delivered", now]
        )

      assert Enum.any?(plan, &(List.last(&1) =~ "hub_calls_status_answer_delivered_at_index"))
    after
      Hub.Repo.put_dynamic_repo(previous)
      Supervisor.stop(pid)
    end
  end
end
