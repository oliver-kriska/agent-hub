defmodule Hub.CheckPathsTest do
  # rel/check-paths.sh: a release built in a home folder (or one named after it) would carry
  # the builder's path in its compiled files. Each run gets a made-up HOME and USER.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../../rel/check-paths.sh", __DIR__)
  @user "builder-x"

  defp check(mode, dir, home) do
    System.cmd("sh", [@script, mode, dir],
      env: [{"HOME", home}, {"USER", @user}],
      stderr_to_stdout: true
    )
  end

  defp dir!(path) do
    File.mkdir_p!(path)
    path
  end

  describe "folder: before a build" do
    # ExUnit puts :tmp_dir inside the checkout, which can itself be under /home.
    setup do
      {path, 0} = System.cmd("mktemp", ["-d", "/tmp/release-test.XXXXXXXX"])
      tmp = String.trim(path)
      on_exit(fn -> File.rm_rf!(tmp) end)
      %{tmp_dir: tmp}
    end

    test "a folder outside the home and without the login name passes", %{tmp_dir: tmp} do
      home = dir!(Path.join(tmp, "home"))
      assert {"", 0} = check("folder", dir!(Path.join(tmp, "release-build")), home)
    end

    test "a folder inside the home stops and says where to build", %{tmp_dir: tmp} do
      home = dir!(Path.join(tmp, "home"))
      {out, 1} = check("folder", dir!(Path.join(home, "Projects/proj")), home)
      assert out =~ "holds your home folder"
      assert out =~ "Build in a clone under /tmp"
    end

    test "a folder beside the home whose name only starts like it passes", %{tmp_dir: tmp} do
      home = dir!(Path.join(tmp, "home"))
      assert {"", 0} = check("folder", dir!(Path.join(tmp, "home2/proj")), home)
    end

    test "a temporary folder named after the home stops on the login name", %{tmp_dir: tmp} do
      home = dir!(Path.join(tmp, "home"))
      {out, 1} = check("folder", dir!(Path.join(tmp, "-Users-#{@user}-Projects/proj")), home)
      assert out =~ "holds your login name"
    end

    test "a home reached through a link: the folder inside its real path stops", %{tmp_dir: tmp} do
      real = dir!(Path.join(tmp, "real home"))
      link = Path.join(tmp, "home")
      File.ln_s!(real, link)
      {out, 1} = check("folder", dir!(Path.join(real, "proj")), link)
      assert out =~ "holds your home folder"
    end
  end

  describe "release: after a build" do
    if :os.type() == {:unix, :linux} do
      test "rejects another user's home in binaries and the build tree in text", %{tmp_dir: tmp} do
        home = dir!(Path.join(tmp, "home"))
        rel = dir!(Path.join(tmp, "rel"))
        file = Path.join(rel, "source")

        for path <- ["/root/src", "/home/another/src", "/home/runner/private"] do
          File.write!(file, <<0, 255, path::binary>>)
          assert {_, 1} = check("release", rel, home)
        end

        File.write!(file, File.cwd!() <> "/deps")
        assert {_, 1} = check("release", rel, home)
      end
    end

    test "no file holds the home: passes", %{tmp_dir: tmp} do
      home = dir!(Path.join(tmp, "home with space"))
      rel = dir!(Path.join(tmp, "rel/lib/app/ebin"))
      File.write!(Path.join(rel, "a.beam"), <<0, 1, "/tmp/release-build/lib/a.ex", 0>>)
      {out, 0} = check("release", Path.join(tmp, "rel"), home)
      assert out =~ "no file of the release holds"
    end

    test "binary files holding the home stop it; five of them are named", %{tmp_dir: tmp} do
      home = dir!(Path.join(tmp, "home with space"))
      rel = dir!(Path.join(tmp, "rel/lib/app/ebin"))

      for i <- 1..7,
          do: File.write!(Path.join(rel, "m#{i}.beam"), <<0, 255, home::binary, "/x.ex", 0>>)

      {out, 1} = check("release", Path.join(tmp, "rel"), home)
      assert out =~ "7 file(s) of the release hold your home folder's path"
      assert length(Regex.scan(~r{^  lib/app/ebin/m\d\.beam$}m, out)) == 5
      assert out =~ "Build in a clone under /tmp"
    end
  end

  # a tree agent-hub-1/ with a file, packed by bsdtar with the given options
  defp packed(tmp, name, opts) do
    src = dir!(Path.join(tmp, "src-" <> name))
    File.write!(Path.join(dir!(Path.join(src, "agent-hub-1/bin")), "hub"), "x")
    tar = Path.join(tmp, name <> ".tar.gz")
    {_, 0} = System.cmd("tar", opts ++ ["-czf", tar, "-C", src, "agent-hub-1"])
    tar
  end

  describe "archive: the packed archive's headers" do
    test "owner 0 with no names, every entry under the top folder: passes", %{tmp_dir: tmp} do
      tar = packed(tmp, "clean", ~w(--uid 0 --gid 0 --numeric-owner))

      {out, 0} =
        System.cmd("sh", [@script, "archive", tar, "agent-hub-1"], stderr_to_stdout: true)

      assert out ==
               "check-paths: all 3 entries of the archive are under agent-hub-1/, owner 0:0 with no names\n"
    end

    test "entries that carry the packer's name stop the build, and the name is not printed",
         %{tmp_dir: tmp} do
      tar = packed(tmp, "named", [])

      {out, 1} =
        System.cmd("sh", [@script, "archive", tar, "agent-hub-1"], stderr_to_stdout: true)

      assert out =~
               "3 of 3 entries of the archive carry an owner or group name, or an id other than 0"

      assert out =~ "./agent-hub-1/bin/hub: an owner name, a group name"
      assert out =~ "--numeric-owner"
      {login, 0} = System.cmd("id", ["-un"])
      refute out =~ String.trim(login)
    end

    test "an id other than 0, with no names, stops it too", %{tmp_dir: tmp} do
      tar = packed(tmp, "ids", ~w(--uid 501 --gid 20 --numeric-owner))

      {out, 1} =
        System.cmd("sh", [@script, "archive", tar, "agent-hub-1"], stderr_to_stdout: true)

      assert out =~ "./agent-hub-1/bin/hub: uid 501, gid 20"
    end

    test "an entry outside the top folder, or with .., stops it", %{tmp_dir: tmp} do
      tar = packed(tmp, "other-top", ~w(--uid 0 --gid 0 --numeric-owner))

      {out, 1} =
        System.cmd("sh", [@script, "archive", tar, "agent-hub-2"], stderr_to_stdout: true)

      assert out =~ "3 of 3 entries of the archive are not under agent-hub-2/"

      src = Path.join(tmp, "src-other-top")
      dotdot = Path.join(tmp, "dotdot.tar.gz")

      {_, 0} =
        System.cmd(
          "tar",
          ~w(--uid 0 --gid 0 --numeric-owner -s |^agent-hub-1/bin/hub|agent-hub-1/../../escape| -czf) ++
            [dotdot, "-C", src, "agent-hub-1/bin/hub"]
        )

      {out, 1} =
        System.cmd("sh", [@script, "archive", dotdot, "agent-hub-1"], stderr_to_stdout: true)

      assert out =~ "1 of 1 entries of the archive are not under agent-hub-1/"
      assert out =~ "agent-hub-1/../../escape"
    end

    test "a file that is not an archive stops it", %{tmp_dir: tmp} do
      junk = Path.join(tmp, "junk.tar.gz")
      File.write!(junk, "not an archive")

      {out, 1} =
        System.cmd("sh", [@script, "archive", junk, "agent-hub-1"], stderr_to_stdout: true)

      assert out =~ "check-paths: the archive does not read"
    end
  end
end
