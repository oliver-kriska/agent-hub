defmodule Hub.DataCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      use Oban.Testing, repo: Hub.Repo, engine: Oban.Engines.Lite
      import Ecto.Query
      import Hub.DataCase
      alias Hub.Repo
    end
  end

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Hub.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)

    # on_exit runs in reverse: drain connections, dispatches and history, then stop the
    # writer before returning its shared connection. Async tests never use the hub.
    unless tags[:async] do
      {:ok, _} = Supervisor.start_child(Hub.Supervisor, Hub.Timeline)
      on_exit(fn -> Supervisor.terminate_child(Hub.Supervisor, Hub.Timeline) end)
      on_exit(&Hub.Test.Helpers.stop_connections/0)
    end

    tmp_dir =
      Path.join(
        Application.fetch_env!(:hub, :test_root),
        "case-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    {:ok, tmp_dir: tmp_dir}
  end

  def sandbox_dir do
    dir = Path.join(Application.fetch_env!(:hub, :test_root), "repo")
    File.mkdir_p!(dir)
    dir
  end
end
