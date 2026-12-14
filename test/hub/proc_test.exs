defmodule Hub.ProcTest do
  use Hub.DataCase, async: false

  alias Hub.Proc

  defp opts(tmp_dir), do: [cd: tmp_dir, stderr_path: Path.join(tmp_dir, "process.stderr")]

  defp stdin_files,
    do: Path.wildcard(Path.join(System.tmp_dir!(), "hub-stdin-#{System.pid()}-*"))

  test "a missing pgrun (the release deleted by an upgrade) is named, not :enoent", %{
    tmp_dir: dir
  } do
    assert Proc.wrapper_present(Application.app_dir(:hub, "priv/bin/pgrun")) == :ok

    assert {:error, why} = Proc.wrapper_present(Path.join(dir, "gone/priv/bin/pgrun"))
    assert why =~ "this hub's release is gone"
    assert why =~ "restart the hub"
  end

  test "explicit stdin preserves bytes through EOF, including empty and large input", %{
    tmp_dir: dir
  } do
    before = stdin_files()

    script =
      "die 'unexpected argv' if @ARGV; " <>
        "die 'insecure stdin' unless ((stat STDIN)[2] & 0777) == 0600; " <>
        "binmode STDIN; binmode STDOUT; local $/; my $input = <STDIN> // ''; " <>
        "die 'prompt in env' if length($input) && grep { index($_, $input) >= 0 } values %ENV; " <>
        "print $input;"

    for input <- [
          "",
          "  'quoted' $HOME\r\nλ\n\n" <> <<255, 254>>,
          String.duplicate("prompt\n", 60_000)
        ] do
      assert {:exit, 0, ^input} =
               Proc.with_stdin(input, fn path ->
                 opts = Keyword.put(opts(dir), :stdin_path, path)
                 {:ok, port, pid} = Proc.spawn("/usr/bin/perl", ["-e", script], opts)
                 Proc.collect(port, pid, 5_000)
               end)

      assert stdin_files() == before
    end
  end

  test "ordinary spawn keeps /dev/null stdin and does not wait on the port", %{
    tmp_dir: dir
  } do
    script = "die 'not /dev/null' unless -c STDIN; local $/; print <STDIN>; print 'EOF';"

    assert {:ok, port, pid} = Proc.spawn("/usr/bin/perl", ["-e", script], opts(dir))
    assert {:exit, 0, "EOF"} = Proc.collect(port, pid, 5_000)
  end

  test "the stderr file is the user's alone; the program keeps its umask", %{tmp_dir: dir} do
    err = Path.join(dir, "process.stderr")
    File.write!(err, "old")
    File.chmod!(err, 0o644)
    made = Path.join(dir, "made")
    script = "open(my $f, '>', $ARGV[0]) or die; print STDERR 'err'; printf('%03o', umask)"

    assert {:ok, port, pid} = Proc.spawn("/usr/bin/perl", ["-e", script, made], opts(dir))
    assert {:exit, 0, umask} = Proc.collect(port, pid, 5_000)
    assert File.read!(err) == "err"
    assert Bitwise.band(File.stat!(err).mode, 0o777) == 0o600
    # the umask this VM gives its children, whatever it is: not pgrun's 077
    {mine, 0} = System.cmd("/bin/sh", ["-c", "umask"])
    assert String.to_integer(umask, 8) == String.to_integer(String.trim(mine), 8)
    File.rm!(err)

    assert {:ok, port, pid} = Proc.spawn("/bin/echo", [], opts(dir))
    assert {:exit, 0, _} = Proc.collect(port, pid, 5_000)
    assert Bitwise.band(File.stat!(err).mode, 0o777) == 0o600
  end

  test "/dev/null as the stderr file (the macOS notifier's): the program runs, the device is left as it is",
       %{tmp_dir: dir} do
    before = File.stat!("/dev/null")
    opts = Keyword.put(opts(dir), :stderr_path, "/dev/null")

    assert {:ok, port, pid} =
             Proc.spawn("/usr/bin/perl", ["-e", "print STDERR 'x'; print 'ran'"], opts)

    assert {:exit, 0, "ran"} = Proc.collect(port, pid, 5_000)
    assert %File.Stat{type: :device, mode: mode} = File.stat!("/dev/null")
    assert mode == before.mode
  end

  test "a link as the stderr file is written through and its target's mode left alone", %{
    tmp_dir: dir
  } do
    target = Path.join(dir, "target")
    File.write!(target, "")
    File.chmod!(target, 0o640)
    link = Path.join(dir, "link")
    File.ln_s!(target, link)
    opts = Keyword.put(opts(dir), :stderr_path, link)

    assert {:ok, port, pid} = Proc.spawn("/usr/bin/perl", ["-e", "print STDERR 'err'"], opts)
    assert {:exit, 0, _} = Proc.collect(port, pid, 5_000)
    assert File.read!(target) == "err"
    assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o640
  end

  test "a turn the hub starts is marked headless, so a hub client in it chooses no name", %{
    tmp_dir: dir
  } do
    # the suite sets it for its own clients (test_helper.exs): unset, the mark is the spawn's
    old = System.get_env("HUB_HEADLESS_TURN")
    System.delete_env("HUB_HEADLESS_TURN")
    on_exit(fn -> if old, do: System.put_env("HUB_HEADLESS_TURN", old) end)

    script = ~S(print $ENV{HUB_HEADLESS_TURN} // "unset")
    assert {:ok, port, pid} = Proc.spawn("/usr/bin/perl", ["-e", script], opts(dir))
    assert {:exit, 0, "1"} = Proc.collect(port, pid, 5_000)
  end

  test "test kill grace bounds cleanup even when the exit status was already consumed", %{
    tmp_dir: dir
  } do
    assert {:ok, port, pid} = Proc.spawn("/bin/echo", ["finished"], opts(dir))
    assert {:exit, 0, "finished\n"} = Proc.collect(port, pid, 5_000)

    {elapsed, output} = :timer.tc(fn -> Proc.kill_group(port, pid, ["collected"]) end)
    assert IO.iodata_to_binary(output) == "collected"
    refute Proc.alive?(pid)
    # The injected 100ms + 100ms grace must not fall back to the production 5s.
    assert elapsed < 2_000_000
  end

  test "stdin file is 0600, exact, and removed after success, error and cancellation" do
    for result <- [:ok, {:error, "failure"}, {:cancel, "closed"}] do
      assert {^result, path} =
               Proc.with_stdin("private prompt\n", fn path ->
                 assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
                 assert File.read!(path) == "private prompt\n"
                 {result, path}
               end)

      refute File.exists?(path)
    end
  end

  test "stdin file is removed when callback raises" do
    owner = self()

    assert_raise RuntimeError, "callback failed", fn ->
      Proc.with_stdin("private", fn path ->
        send(owner, {:input_path, path})
        raise "callback failed"
      end)
    end

    assert_received {:input_path, path}
    refute File.exists?(path)
  end

  test "Proc.spawn rejects NUL in executable, arguments and every caller path", %{tmp_dir: dir} do
    for {exe, args, options} <- [
          {"/bin/cat\0", [], opts(dir)},
          {"/bin/cat", ["bad\0argument"], opts(dir)},
          {"/bin/cat", [], Keyword.put(opts(dir), :cd, dir <> <<0>>)},
          {"/bin/cat", [], Keyword.put(opts(dir), :stderr_path, dir <> <<0>>)},
          {"/bin/cat", [], Keyword.put(opts(dir), :stdin_path, dir <> <<0>>)}
        ] do
      assert {:error, reason} = Proc.spawn(exe, args, options)
      assert reason =~ "NUL"
    end
  end

  test "NUL stdin is rejected by Proc before creating files or spawning" do
    before = stdin_files()
    assert {:error, reason} = Proc.with_stdin("bad\0input", fn _ -> flunk("must not run") end)
    assert reason =~ "NUL"
    assert stdin_files() == before
  end

  test "Port.open oversized argv fails safely", %{
    tmp_dir: dir
  } do
    huge = String.duplicate("x", 16_000_000)

    # Some OTP/OS combinations raise ErlangError (:e2big) in Port.open; OTP 29
    # on macOS reports the failed exec asynchronously as exit status 7 instead.
    case Proc.spawn("/bin/echo", [huge], opts(dir)) do
      {:error, reason} ->
        assert reason =~ "could not open runtime port:"

      {:ok, port, pid} ->
        assert {:exit, status, ""} = Proc.collect(port, pid, 5_000)
        assert status != 0
    end
  end
end
