defmodule Hub.ClientForwardsTest do
  # `hub setup`, `hub stop` and `hub import-ledger` in the client (`HubControl` in
  # priv/hub/client/doctor.exs): this install's control command runs the task, with the
  # arguments as typed, this process's stdin, stdout and stderr, and its exit status. A
  # stand-in control command in a stand-in release folder; no real release, home or hub.
  use ExUnit.Case, async: true

  @compile {:no_warn_undefined, [HubCli, HubControl]}
  @moduletag :tmp_dir

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  defp ebin, do: Path.join([Application.fetch_env!(:hub, :test_root), "client", "ebin"])

  defp script!(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  # a release folder whose control command says what it got, reads a line and exits EXIT (3),
  # or ends by SIGTERM with KILL set
  defp release!(dir) do
    root = Path.join(dir, "rel")

    script!(Path.join([root, "bin", HubControl.name()]), ~S"""
    for a; do echo "arg: $a"; done
    echo "home: ${HUB_HOME-unset} invoked: ${HUB_INVOKED_AS-unset} rel: ${RELEASE_ROOT-unset}"
    echo "to stderr" >&2
    read answer
    echo "stdin: ${answer:-empty}"
    [ -z "${MARK:-}" ] || : > "$MARK"
    [ -z "${KILL:-}" ] || kill -TERM $$
    exit "${EXIT:-3}"
    """)

    root
  end

  # `HubControl.forward/4` in a BEAM of its own, as bin/hub runs it, with a line on its stdin:
  # {stdout, stderr, exit status}
  defp forward(dir, command, args, socket, root, env \\ []) do
    code =
      "[c, s, r | args] = System.argv(); " <>
        "System.halt(HubControl.forward(c, args, s, {r, nil, \"/nowhere\"}))"

    run(dir, ["-pa", ebin(), "-e", code, "--", command, socket, root | args], env)
  end

  defp run(dir, elixir_args, env) do
    err = Path.join(dir, "err-#{System.unique_integer([:positive])}")

    {out, status} =
      System.cmd(
        "sh",
        ["-c", ~S(printf 'typed yes\n' | exec elixir "$@" 2>"$ERR"), "sh" | elixir_args],
        env: [{"ERR", err} | env]
      )

    {out, File.read!(err), status}
  end

  describe "with a control command" do
    test "each runs its task: arguments as typed, stdin, stdout, stderr and the exit status",
         %{tmp_dir: dir} do
      root = release!(dir)
      socket = Path.join([dir, "data", "hub.sock"])
      args = ["--dry-run", "two words", "--help", "--", "-x", ""]

      for {command, task} <- [
            {"setup", "hub.setup"},
            {"stop", "hub.stop"},
            {"import-ledger", "hub.import_ledger"}
          ] do
        {out, err, status} =
          forward(dir, command, args, socket, root, [
            {"HUB_HOME", "/given"},
            {"HUB_INVOKED_AS", "/somewhere/hub"},
            {"RELEASE_ROOT", "/r"},
            {"HUB_NAME", nil}
          ])

        # the launcher's own words are not the child's; stop is given the socket's folder
        home = if command == "stop", do: Path.dirname(socket), else: "/given"

        assert status == 3, command

        assert out ==
                 Enum.map_join([task | args], "", &"arg: #{&1}\n") <>
                   "home: #{home} invoked: unset rel: unset\nstdin: typed yes\n",
               command

        assert err =~ ~r/^to stderr$/m, command
      end
    end

    test "they need no name and no hub: nothing listens at the socket, HUB_NAME unset",
         %{tmp_dir: dir} do
      root = release!(dir)
      socket = Path.join([dir, "nothing-here", "hub.sock"])

      {out, _err, status} =
        forward(dir, "import-ledger", ["--from", "/old"], socket, root, [{"HUB_NAME", nil}])

      assert status == 3
      assert out =~ "arg: hub.import_ledger\narg: --from\narg: /old\n"
      refute File.exists?(Path.dirname(socket))
    end

    test "stop goes to the hub of this client's socket only: another socket name is refused",
         %{tmp_dir: dir} do
      root = release!(dir)
      mark = Path.join(dir, "ran")

      {out, err, status} = forward(dir, "stop", [], "/tmp/other.sock", root, [{"MARK", mark}])

      assert {out, status} == {"", 1}

      assert err =~
               "hub: stop: this client's socket /tmp/other.sock is not a data folder's hub.sock"

      refute File.exists?(mark)
    end

    test "none to run: one line with the paths looked at, exit 1", %{tmp_dir: dir} do
      root = Path.join(dir, "empty")
      ctl = Path.join([root, "bin", HubControl.name()])

      {out, err, status} = forward(dir, "setup", ["--hooks"], "/tmp/x/hub.sock", root)

      assert {out, status} == {"", 1}

      assert err ==
               "hub: setup: no #{HubControl.name()} beside this client (looked at #{ctl}); run " <>
                 "`#{HubControl.name()} hub.setup` from the install you use\n"
    end
  end

  describe "how it ends" do
    test "the child's exit status: 0, and a child ended by a signal (128 + 15)", %{tmp_dir: dir} do
      root = release!(dir)
      socket = Path.join([dir, "data", "hub.sock"])

      assert {_, _, 0} = forward(dir, "setup", [], socket, root, [{"EXIT", "0"}])
      assert {_, _, 143} = forward(dir, "setup", [], socket, root, [{"KILL", "1"}])
    end

    test "a control command that is not a program: one line, exit 1", %{tmp_dir: dir} do
      root = Path.join(dir, "rel")
      ctl = Path.join([root, "bin", HubControl.name()])
      File.mkdir_p!(Path.dirname(ctl))
      File.write!(ctl, "#!/bin/sh\nexit 0\n")

      {out, err, status} = forward(dir, "setup", [], "/tmp/x/hub.sock", root)

      assert {out, status} == {"", 1}
      assert err =~ "hub: setup: could not run #{ctl} (not there, or not a program)"
    end

    test "stop: a socket by any other name is refused before anything runs", %{tmp_dir: dir} do
      root = release!(dir)
      mark = Path.join(dir, "ran")

      for socket <- ["/tmp/myhub.sock", "/tmp/hub.sock.old", "/tmp/hub"] do
        {_, err, status} = forward(dir, "stop", [], socket, root, [{"MARK", mark}])
        assert status == 1, socket
        assert err =~ "is not a data folder's hub.sock", socket
      end

      refute File.exists?(mark)
    end
  end

  describe "from the command line" do
    test "from a checkout: the mix line to run there, and nothing is run", %{tmp_dir: dir} do
      bin = Path.join(dir, "bin")
      mark = Path.join(dir, "mix-ran")
      script!(Path.join(bin, "mix"), ": > #{mark}")
      checkout = Path.expand("../..", Path.dirname(@script))
      # a socket path with nothing to quote in it (a tmp_dir's name has commas)
      socket =
        Path.join([System.tmp_dir!(), "cf-#{System.unique_integer([:positive])}", "hub.sock"])

      # a caller's own release words must not make this a release
      env =
        [{"PATH", bin <> ":" <> System.get_env("PATH")}, {"HUB_SOCKET", socket}] ++
          for(k <- ~w(RELEASE_ROOT HUB_INVOKED_AS HUB_HOME HUB_NAME), do: {k, nil})

      for {args, line} <- [
            {["setup", "--hooks", "two words", "=x", "a=b"],
             "mix hub.setup --hooks 'two words' '=x' a=b"},
            {["stop"], "HUB_HOME=#{Path.dirname(socket)} mix hub.stop"},
            {["import-ledger", "--from", "/old"], "mix hub.import_ledger --from /old"}
          ] do
        {out, err, status} = client(dir, args, env)

        assert {out, status} == {"", 1}

        assert err ==
                 "hub: #{hd(args)}: this client runs from a checkout, which has no " <>
                   "#{HubControl.name()}; run `cd #{checkout} && #{line}` there\n"
      end

      refute File.exists?(mark)
    end

    test "an option of this client before it: refused, exit 2", %{tmp_dir: dir} do
      {out, err, status} = client(dir, ["--as", "x", "setup", "--hooks"], [])

      assert {out, status} == {"", 2}
      assert err =~ "hub: setup goes first on the line"
    end
  end

  test "the control command's name and its stop task are written once, in HubControl" do
    lines =
      Hub.Test.Helpers.client_source()
      |> String.split("\n")
      |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))

    for word <- ["hubctl", "hub.stop"] do
      assert [_] = Enum.filter(lines, &String.contains?(&1, word)), word
    end
  end

  # the client as a checkout runs it (no release): HubCli.main/1 on the arguments
  defp client(dir, args, env) do
    code =
      ":persistent_term.put({HubCli, :dir}, #{inspect(Path.dirname(@script))}); " <>
        "HubCli.main(System.argv())"

    run(dir, ["-pa", ebin(), "-e", code, "--" | args], env)
  end
end
