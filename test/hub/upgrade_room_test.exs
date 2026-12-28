defmodule Hub.Upgrade.RoomTest do
  use Hub.DataCase, async: true

  @mac """
  Filesystem                 1024-blocks      Used Available Capacity  Mounted on
  /dev/disk3s5                 971350180 701234567  %{free}    76%    /System/Volumes/Data
  """

  # an installed release with these migrations, and a ledger of 3 MB with a -wal of 1 MB
  setup %{tmp_dir: dir} do
    # a path with glob characters in it
    root = Path.join(dir, "current [1]")
    migrations = Path.join(root, "lib/hub-0.2.0/priv/repo/migrations")
    File.mkdir_p!(migrations)
    for version <- [1, 2], do: File.write!(Path.join(migrations, "#{version}_x.exs"), "")
    File.write!(Path.join(migrations, ".formatter.exs"), "")
    db = Path.join(dir, "hub.db")
    File.write!(db, String.duplicate("x", 3_000_000))
    File.write!(db <> "-wal", String.duplicate("x", 1_000_000))
    %{root: root, db: db}
  end

  defp check(ctx, applied, df),
    do: Hub.Upgrade.Room.check(ctx.root, database: ctx.db, applied: applied, df: df)

  defp free_mb(mb, text \\ @mac),
    do: fn _dir -> String.replace(text, "%{free}", "#{ceil(mb * 1_000_000 / 1024)}") end

  test "a migration to come: room for the ledger with its -wal, and a little over", ctx do
    assert check(ctx, [1], free_mb(24)) == :ok
    assert check(ctx, [1], free_mb(23)) == {:short, %{db: ctx.db, needs: 24, has: 23}}
    assert check(ctx, [1], free_mb(0)) == {:short, %{db: ctx.db, needs: 24, has: 0}}
  end

  test "asked about the folder the copy is made in", ctx do
    test = self()

    check(ctx, [1], fn dir ->
      send(test, {:asked, dir})
      nil
    end)

    assert_received {:asked, dir}
    assert dir == Path.dirname(ctx.db)
  end

  test "nothing to migrate: no copy, and nothing asked", ctx do
    assert check(ctx, [1, 2, 3], fn _ -> flunk("asked") end) == :ok
    File.rm_rf!(ctx.root)
    assert check(ctx, [], fn _ -> flunk("asked") end) == :ok
  end

  test "other names and places: spaces in them, no percent, more taken than there is", ctx do
    for text <- [
          "Filesystem 1024-blocks Used Available Capacity Mounted on\n" <>
            "map auto home 5 900000 %{free} 99% /Volumes/My Disk 2\n",
          "Filesystem 1024-blocks Used Available Capacity Mounted on\ntmpfs 0 0 %{free} - /data\n"
        ],
        do: assert({:short, %{has: 7}} = check(ctx, [1], free_mb(7, text)))

    assert {:short, %{has: 0}} = check(ctx, [1], fn _ -> "h\n/dev/sda1 10 20 -10 100% /\n" end)
  end

  test "what cannot be told is left to the new hub", ctx do
    for text <- [nil, "", "df: no such thing\n"],
        do: assert(check(ctx, [1], fn _ -> text end) == :ok)
  end

  test "what is applied is read from the hub's own database", ctx do
    look = fn -> Hub.Upgrade.Room.check(ctx.root, database: ctx.db, df: free_mb(1)) end
    assert {:short, _} = look.()

    theirs = Path.join(ctx.root, "lib/hub-0.2.0/priv/repo/migrations")
    File.rm_rf!(theirs)
    File.cp_r!(Ecto.Migrator.migrations_path(Hub.Repo), theirs)
    assert look.() == :ok
  end

  test "this system's own df", ctx do
    assert Hub.Upgrade.Room.check(ctx.root, database: ctx.db, applied: [1]) == :ok

    # a ledger larger than the disk (ext4 takes no file of 16 TiB)
    {:ok, io} = :file.open(ctx.db, [:read, :write, :raw])
    {:ok, _} = :file.position(io, 15_000_000_000_000)

    case :file.truncate(io) do
      :ok ->
        assert {:short, %{needs: 15_000_021, has: has}} =
                 Hub.Upgrade.Room.check(ctx.root, database: ctx.db, applied: [1])

        assert has > 0

      # a file system without files that large
      {:error, _} ->
        :ok
    end

    :file.close(io)
  end
end
