defmodule Hub.PrivateDataTest do
  # changes the application's paths for a moment
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup ctx do
    keys = [:log_dir, Hub.Repo]
    saved = for key <- keys, do: {key, Application.fetch_env(:hub, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:hub, key, v)
          :error -> Application.delete_env(:hub, key)
        end
      end
    end)

    # a checkout's `var/` as the umask makes it: everything readable by others
    var = Path.join(ctx.tmp_dir, "var")
    File.mkdir_p!(Path.join(var, "logs"))
    File.chmod!(var, 0o755)
    File.chmod!(Path.join(var, "logs"), 0o755)
    File.write!(Path.join([var, "logs", "hub.log"]), "a call")
    db = Path.join(var, "hub_dev.db")

    for f <- [db, db <> "-wal", db <> "-shm"] do
      File.write!(f, "")
      File.chmod!(f, 0o644)
    end

    Application.put_env(:hub, :log_dir, Path.join(var, "logs"))
    repo = Keyword.put(Application.get_env(:hub, Hub.Repo, []), :database, db)
    Application.put_env(:hub, Hub.Repo, repo)
    %{var: var, db: db}
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "a checkout's database and log folder become private; var/ is left alone", ctx do
    assert :ok = Hub.PrivateData.make_private()

    for f <- [ctx.db, ctx.db <> "-wal", ctx.db <> "-shm"], do: assert(mode(f) == 0o600)
    assert mode(Path.join(ctx.var, "logs")) == 0o700
    assert mode(ctx.var) == 0o755
    # what is in the log folder keeps its mode here (Hub.LogFile makes its files 0600)
    assert mode(Path.join([ctx.var, "logs", "hub.log"])) == 0o644
  end

  test "a missing log folder is made private", ctx do
    File.rm_rf!(Path.join(ctx.var, "logs"))
    assert :ok = Hub.PrivateData.make_private()
    assert mode(Path.join(ctx.var, "logs")) == 0o700
  end

  test "a database not made yet is not made; one already private is not touched", ctx do
    File.rm!(ctx.db <> "-wal")
    File.rm!(ctx.db <> "-shm")
    File.chmod!(ctx.db, 0o400)

    assert :ok = Hub.PrivateData.make_private()

    refute File.exists?(ctx.db <> "-wal")
    refute File.exists?(ctx.db <> "-shm")
    assert mode(ctx.db) == 0o400
  end
end
