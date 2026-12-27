defmodule Hub.HubDoctorTest do
  # `hub doctor` in the client (priv/hub/client/doctor.exs, `HubDoctor`): which `hubctl` it hands over
  # to, the handover itself (arguments, folder, output and exit status passed through) with a
  # stand-in, and what it says alone when there is none. The checks themselves are the
  # release's (`hub.doctor`), not these.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @compile {:no_warn_undefined, [HubCli, HubDoctor]}
  @moduletag :tmp_dir

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  # a socket path short enough for the OS (the test's tmp_dir is not)
  defp short_socket do
    path =
      Path.join(
        System.tmp_dir!(),
        "hd-#{System.pid()}-#{System.unique_integer([:positive])}.sock"
      )

    on_exit(fn -> File.rm(path) end)
    path
  end

  # a release folder with its own bin/hubctl
  defp release(dir, name) do
    root = Path.join(dir, name)
    File.mkdir_p!(Path.join(root, "bin"))
    own = Path.join([root, "bin", "hubctl"])
    script!(own, "echo own")
    {root, own}
  end

  defp script!(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  # Homebrew's `write_env_script`, as the formula's bin/hubctl is
  defp wrapper!(path, target),
    do:
      File.write!(
        path,
        "#!/bin/bash\nHUB_STABLE_ROOT=\"/opt/x/libexec\" exec \"#{target}\"  \"$@\"\n"
      )

  describe "which hubctl" do
    test "in a release: Homebrew's wrapper beside the invoked path, when it runs this release",
         %{tmp_dir: dir} do
      {root, own} = release(dir, "Cellar/agent-hub/1/libexec")
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      wrapper!(Path.join(bin, "hubctl"), own)

      assert HubDoctor.command(root, Path.join(bin, "hub"), nil) ==
               {:ok, Path.join(bin, "hubctl"), [], nil}
    end

    test "Homebrew's own shape: bin/hubctl a link to the keg's bin/hubctl, the wrapper",
         %{tmp_dir: dir} do
      {root, own} = release(dir, "Cellar/agent-hub/1/libexec")
      keg_bin = Path.join(dir, "Cellar/agent-hub/1/bin")
      File.mkdir_p!(keg_bin)
      wrapper!(Path.join(keg_bin, "hubctl"), own)
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      File.ln_s!("../Cellar/agent-hub/1/bin/hubctl", Path.join(bin, "hubctl"))

      assert HubDoctor.command(root, Path.join(bin, "hub"), nil) ==
               {:ok, Path.join(bin, "hubctl"), [], nil}
    end

    test "a link beside the client to this release's hubctl is run as it is", %{tmp_dir: dir} do
      {root, own} = release(dir, "r")
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      File.ln_s!(own, Path.join(bin, "hubctl"))

      assert HubDoctor.command(root, Path.join(bin, "hub"), nil) ==
               {:ok, Path.join(bin, "hubctl"), [], nil}
    end

    test "another install's hubctl beside the client is not run: this release's own is",
         %{tmp_dir: dir} do
      {root, own} = release(dir, "this")
      {_other_root, other} = release(dir, "other")
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)

      beside = Path.join(bin, "hubctl")

      # a wrapper of another release, a link to it, a script that runs something else, and a
      # file too large to be the wrapper (not read) even though it names this release
      for make <- [
            &wrapper!(&1, other),
            &File.ln_s!(other, &1),
            &script!(&1, "exec /bin/echo"),
            # the wrapper's line, but not the whole script: a comment, a dead branch
            &script!(&1, "# exec \"#{own}\" \"$@\"\nexec /bin/echo"),
            &script!(&1, "exec /bin/echo\nexec \"#{own}\" \"$@\""),
            # a value that runs something
            &File.write!(&1, "#!/bin/bash\nX=\"$(touch /tmp/no)\" exec \"#{own}\" \"$@\"\n"),
            &File.write!(&1, "exec \"#{own}\"\n" <> String.duplicate("#", 5_000))
          ] do
        File.rm(beside)
        make.(beside)
        assert HubDoctor.command(root, Path.join(bin, "hub"), nil) == {:ok, own, [], nil}
      end

      # no invoked path (a release's bin/hub run by its own path): its own
      assert HubDoctor.command(root, nil, nil) == {:ok, own, [], nil}
    end

    test "none: neither a hubctl beside that runs this release nor its own", %{tmp_dir: dir} do
      root = Path.join(dir, "bare")
      File.mkdir_p!(Path.join(root, "bin"))
      {_, other} = release(dir, "other")
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      wrapper!(Path.join(bin, "hubctl"), other)

      assert HubDoctor.command(root, Path.join(bin, "hub"), nil) ==
               {:none, [Path.join(bin, "hubctl"), Path.join([root, "bin", "hubctl"])]}

      assert HubDoctor.command(root, nil, nil) == {:none, [Path.join([root, "bin", "hubctl"])]}
    end

    test "from a checkout: mix on PATH, in the checkout; without mix or mix.exs, none",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), "")
      assert HubDoctor.command(nil, nil, "/x/mix", dir) == {:ok, "/x/mix", [], dir}
      assert HubDoctor.command(nil, nil, nil, dir) == {:none, ["mix on PATH"]}
      File.rm!(Path.join(dir, "mix.exs"))
      assert HubDoctor.command(nil, nil, "/x/mix", dir) == {:none, [Path.join(dir, "mix.exs")]}
    end
  end

  describe "the handover" do
    test "arguments, folder and environment as given; stdout and stderr passed on; its exit status",
         %{tmp_dir: dir} do
      stand_in =
        script!(Path.join(dir, "hubctl"), """
        echo "args: $*"
        echo "pwd: $(pwd -P)"
        echo "socket: ${HUB_SOCKET-unset} invoked: ${HUB_INVOKED_AS-unset} rel: ${RELEASE_ROOT-unset}"
        echo "to stderr" >&2
        read answer
        echo "stdin: ${answer:-empty} $?"
        exit 3
        """)

      work = Path.join(dir, "work")
      File.mkdir_p!(work)
      ebin = Path.join([Application.fetch_env!(:hub, :test_root), "client", "ebin"])
      err = Path.join(dir, "err")

      code =
        "System.halt(HubDoctor.hand_over(#{inspect(stand_in)}, " <>
          "[\"hub.doctor\", \"--json\", \"--dir\", \"/caller\"], #{inspect(work)}, " <>
          "[{\"HUB_INVOKED_AS\", nil}, {\"RELEASE_ROOT\", nil}, {\"HUB_SOCKET\", \"/s.sock\"}]))"

      {out, status} =
        System.cmd("sh", ["-c", ~S(exec elixir -pa "$1" -e "$2" 2>"$3"), "sh", ebin, code, err],
          env: [{"HUB_INVOKED_AS", "/somewhere/hub"}, {"RELEASE_ROOT", "/r"}]
        )

      assert status == 3
      assert out =~ "args: hub.doctor --json --dir /caller\n"
      {real, 0} = System.cmd("sh", ["-c", "cd \"$1\" && pwd -P", "sh", work])
      assert out =~ "pwd: #{String.trim(real)}\n"
      assert out =~ "socket: /s.sock invoked: unset rel: unset\n"
      assert File.read!(err) =~ "to stderr"
      # a question asked on stdin gets its end at once, not a wait
      assert out =~ "stdin: empty 1\n"
    end

    # passed on through this VM a read at a time, it broke off at the first such read
    test "output that comes with a character cut in two is passed on whole", %{tmp_dir: dir} do
      stand_in =
        script!(Path.join(dir, "hubctl"), ~S"""
        printf 'aa\304'
        sleep 0.5
        printf '\215\n'
        # and more than a pipe holds, each character from an odd byte on
        perl -e 'print "\xc4\x8d" x 200_000, "\n"'
        """)

      ebin = Path.join([Application.fetch_env!(:hub, :test_root), "client", "ebin"])
      code = "System.halt(HubDoctor.hand_over(#{inspect(stand_in)}, [], nil, []))"
      {out, status} = System.cmd("elixir", ["-pa", ebin, "-e", code], stderr_to_stdout: true)

      assert String.slice(out, 0, 400) == "aač\n" <> String.duplicate("č", 396)
      assert byte_size(out) == 5 + 400_001 and String.valid?(out)
      assert status == 0
    end

    test "a hubctl that is gone or not a program, a folder that is gone: one line, exit 1",
         %{tmp_dir: dir} do
      missing = Path.join(dir, "nothing")
      File.write!(Path.join(dir, "plain"), "")

      for exe <- [missing, Path.join(dir, "plain")] do
        err =
          capture_io(:stderr, fn ->
            assert HubDoctor.hand_over(exe, ["hub.doctor"], nil, []) == 1
          end)

        assert err =~ "hub: doctor: could not run #{exe} (not there, or not a program)"
      end

      err =
        capture_io(:stderr, fn ->
          assert HubDoctor.hand_over("/bin/echo", ["hub.doctor"], missing, []) == 1
        end)

      assert err =~ "hub: doctor: could not run /bin/echo"
    end
  end

  describe "with nothing to hand over to" do
    test "the client's own checks: its build, and a socket nothing answers at" do
      socket = short_socket()
      assert [build, hub] = HubDoctor.checks(socket)

      assert build == %{
               "id" => "client.build",
               "status" => "ok",
               "found" => HubCli.client_build(),
               "fix" => nil
             }

      assert %{
               "id" => "client.socket",
               "status" => "fail",
               "found" => found,
               "fix" => "start it: " <> _
             } = hub

      assert found =~ "no hub is running"
    end

    test "a socket that takes a connection: ok, and nothing is sent" do
      socket = short_socket()
      {:ok, l} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])

      task =
        Task.async(fn ->
          {:ok, c} = :gen_tcp.accept(l, 2_000)
          :gen_tcp.recv(c, 0, 2_000)
        end)

      assert [_, %{"id" => "client.socket", "status" => "ok", "fix" => nil}] =
               HubDoctor.checks(socket)

      assert Task.await(task) == {:error, :closed}
      :gen_tcp.close(l)
    end

    test "text and --json: the stderr line, ok false, ids that start with client." do
      socket = short_socket()

      for json? <- [false, true] do
        {out, err} =
          with_io(:stderr, fn ->
            capture_io(fn ->
              assert HubDoctor.alone(socket, ["/a/hubctl", "/b/hubctl"], json?, as: "doc-x") ==
                       1
            end)
          end)

        assert err =~
                 "hub: doctor: no hubctl beside this client (looked at /a/hubctl, /b/hubctl); run " <>
                   "`hubctl hub.doctor` from the install you use, or `mix hub.doctor` in a checkout"

        if json? do
          assert %{"ok" => false, "checks" => checks} = JSON.decode!(out)
          assert Enum.map(checks, & &1["id"]) == ["client.build", "client.socket", "caller.name"]
          assert Enum.all?(checks, &(Map.keys(&1) |> Enum.sort() == ~w(fix found id status)))
        else
          assert out =~ ~r/^ok  client\.build  /m
          assert out =~ ~r/^fail  client\.socket  .*no hub is running/m
          assert out =~ ~r/^      fix: start it: /m
          assert out =~ ~r/^ok  caller\.name  a command here with --as is doc-x$/m
          assert out =~ "2 ok, 1 failed; the install's own checks did not run\n"
        end
      end
    end
  end

  describe "the command line" do
    test "listed in --help; extra words or options other than --json, --socket and --as: exit 2" do
      client = Hub.Test.Helpers.client()
      {help, 0} = System.cmd("elixir", [client, "--help"])
      assert help =~ "hub.exs doctor [--json]"

      {out, 2} = System.cmd("elixir", [client, "doctor", "now"], stderr_to_stdout: true)
      assert out =~ "unexpected argument(s) after doctor: now"

      {out, 2} =
        System.cmd("elixir", [client, "--harness", "x", "doctor"], stderr_to_stdout: true)

      assert out =~ "doctor takes --json (and --socket, --as) only, not --harness"
    end
  end
end
