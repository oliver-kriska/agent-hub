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

    # Runs before stop_owner (on_exit runs in reverse): hub connections and the tasks they
    # started finish while the sandbox is still there. Async tests never use the hub.
    unless tags[:async], do: on_exit(&Hub.Test.Helpers.stop_connections/0)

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
