defmodule Hub.ReleaseTest do
  # How priv scripts (the channel shim) are started: through the release when this VM is
  # one, with the system `elixir` from a checkout. RELEASE_* env is global: async: false.
  use ExUnit.Case, async: false

  setup do
    saved = for k <- ["RELEASE_ROOT"], v = System.get_env(k), do: {k, v}
    Enum.each(saved, fn {k, _} -> System.delete_env(k) end)

    on_exit(fn ->
      System.delete_env("RELEASE_ROOT")
      Enum.each(saved, fn {k, v} -> System.put_env(k, v) end)
    end)
  end

  test "from a checkout: no release root" do
    assert Hub.Release.root() == nil
  end

  test "from a release: this VM's root" do
    root = to_string(:code.root_dir())
    System.put_env("RELEASE_ROOT", root)
    assert Hub.Release.root() == root
  end

  test "an inherited RELEASE_ROOT that is not this VM's root is a checkout" do
    System.put_env("RELEASE_ROOT", "/some/release/that/started/this/process")
    assert Hub.Release.root() == nil
  end

  @tag :tmp_dir
  test "mkdir_private! creates missing directories 0700 and leaves existing ones alone",
       %{tmp_dir: tmp_dir} do
    existing = Path.join(tmp_dir, "existing")
    File.mkdir!(existing)
    File.chmod!(existing, 0o755)
    new = Path.join([existing, "home", "inner"])

    assert Hub.Release.mkdir_private!(new) == :ok

    assert mode(existing) == 0o755
    assert mode(Path.join(existing, "home")) == 0o700
    assert mode(new) == 0o700

    # Already there: not chmodded.
    File.chmod!(new, 0o750)
    assert Hub.Release.mkdir_private!(new) == :ok
    assert mode(new) == 0o750
  end

  @tag :tmp_dir
  test "mkdir_private! refuses a dangling symlink in the way and chmods nothing",
       %{tmp_dir: tmp_dir} do
    link = Path.join(tmp_dir, "home")
    File.ln_s!(Path.join(tmp_dir, "nowhere"), link)

    assert_raise File.Error, fn -> Hub.Release.mkdir_private!(Path.join(link, "inner")) end
    refute File.exists?(Path.join(tmp_dir, "nowhere"))
  end

  @tag :tmp_dir
  test "private_db! makes the database and its -wal/-shm 0600, creating only the database",
       %{tmp_dir: tmp_dir} do
    db = Path.join(tmp_dir, "hub.db")
    assert Hub.Release.private_db!(db) == :ok
    assert File.read!(db) == ""
    assert mode(db) == 0o600
    refute File.exists?(db <> "-wal")
    refute File.exists?(db <> "-shm")

    # Left by an earlier start with the umask's mode.
    for path <- [db, db <> "-wal", db <> "-shm"] do
      File.write!(path, "")
      File.chmod!(path, 0o644)
    end

    assert Hub.Release.private_db!(db) == :ok
    for path <- [db, db <> "-wal", db <> "-shm"], do: assert(mode(path) == 0o600, path)
    # The temporary creation directory is gone.
    assert File.ls!(tmp_dir) |> Enum.sort() == ["hub.db", "hub.db-shm", "hub.db-wal"]
  end

  @tag :tmp_dir
  test "private_db! does not chmod through a symlink or a hard link", %{tmp_dir: tmp_dir} do
    other = Path.join(tmp_dir, "other")
    File.write!(other, "")
    File.chmod!(other, 0o644)
    db = Path.join(tmp_dir, "hub.db")

    File.ln_s!(other, db)
    assert_raise File.Error, ~r/not a plain file/, fn -> Hub.Release.private_db!(db) end
    File.rm!(db)

    File.ln!(other, db)
    assert_raise File.Error, ~r/not a plain file/, fn -> Hub.Release.private_db!(db) end
    assert mode(other) == 0o644
  end

  @tag :tmp_dir
  test "private_db!: a -wal/-shm/-journal being unlinked counts as gone; the database does not",
       %{tmp_dir: tmp_dir} do
    db = Path.join(tmp_dir, "hub.db")
    File.write!(db, "")
    for side <- ~w(-wal -shm -journal), do: File.write!(db <> side, "")

    # SQLite unlinks a sidecar as its connection closes: lstat can see the file with 0 links
    unlinked = fn {path, links} ->
      fn p ->
        {:ok, stat} = File.lstat(p)
        if p == path, do: {:ok, %{stat | links: links}}, else: {:ok, stat}
      end
    end

    for side <- ~w(-wal -shm -journal) do
      File.chmod!(db <> side, 0o644)
      assert Hub.Release.private_db!(db, unlinked.({db <> side, 0})) == :ok
      # nothing left to protect: it is not chmodded
      assert mode(db <> side) == 0o644
      File.chmod!(db <> side, 0o600)
    end

    # a second hard link or a database with no link left is still refused
    assert_raise File.Error, ~r/not a plain file: regular, 2 links/, fn ->
      Hub.Release.private_db!(db, unlinked.({db <> "-wal", 2}))
    end

    assert_raise File.Error, ~r/not a plain file: regular, 0 links/, fn ->
      Hub.Release.private_db!(db, unlinked.({db, 0}))
    end

    # an lstat that fails for another reason than a missing file stops it
    assert_raise File.Error, ~r/could not check/, fn ->
      Hub.Release.private_db!(db, fn p ->
        if p == db <> "-shm", do: {:error, :eacces}, else: File.lstat(p)
      end)
    end

    # a sidecar that is not a regular file is still refused
    File.rm!(db <> "-shm")
    File.ln_s!(db, db <> "-shm")

    assert_raise File.Error, ~r/not a plain file: symlink/, fn ->
      Hub.Release.private_db!(db)
    end
  end

  test "migrate leaves the database 0600 in a data directory made by hand 0755" do
    # A fresh VM: migrate needs its own repo on its own file.
    dir =
      Path.join(
        Application.fetch_env!(:hub, :test_root),
        "release-migrate-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    File.chmod!(dir, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)
    db = Path.join(dir, "hub.db")

    script = """
    Mix.Task.run("app.config")
    config = Application.fetch_env!(:hub, Hub.Repo)
    Application.put_env(:hub, Hub.Repo,
      Keyword.merge(config, database: #{inspect(db)}, pool: DBConnection.ConnectionPool, pool_size: 1))
    :ok = Hub.Release.migrate()
    mode = fn path -> Bitwise.band(File.stat!(path).mode, 0o777) end
    IO.puts("db=" <> Integer.to_string(mode.(#{inspect(db)}), 8))
    IO.puts("dir=" <> Integer.to_string(mode.(#{inspect(dir)}), 8))
    # Open it again as the hub would: the -wal/-shm SQLite creates now get the main file's mode.
    {:ok, pid} = Hub.Repo.start_link()
    Hub.Repo.query!("select count(*) from hub_calls")
    for ext <- ["-wal", "-shm"] do
      path = #{inspect(db)} <> ext
      IO.puts(ext <> "=" <> if(File.exists?(path), do: Integer.to_string(mode.(path), 8), else: "none"))
    end
    Supervisor.stop(pid)
    """

    {output, status} =
      System.cmd("mix", ["run", "--no-start", "--no-compile", "-e", script],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "db=600"
    # The directory existed: left as it was.
    assert output =~ "dir=755"
    assert output =~ "-wal=600"
    assert output =~ "-shm=600"
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
