defmodule Hub.HubClientBuildTest do
  # The release's hub client: mix.exs's `compile_hub_client` step compiles priv/hub/hub.exs into
  # priv/hub/ebin, and rel/overlays/bin/hub loads that instead of evaluating the script. Both
  # run here in VMs of their own (this one has the script's modules from other tests), on a
  # release tree in tmp_dir with a stand-in hub.app.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  # Each test starts several BEAMs one after another (the step, then the client as a script and
  # from the beams, per command): far over ExUnit's 60 s on a loaded machine.
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()
  @root Path.expand("../..", __DIR__)
  @hub_exs Path.join(@root, "priv/hub/hub.exs")
  @launcher Path.join(@root, "rel/overlays/bin/hub")

  test "the step compiles the client into priv/hub/ebin and bin/hub's code runs it from there",
       %{tmp_dir: tmp} do
    lib = Path.join([tmp, "lib", "hub-9.9.9"])
    hub = Path.join([lib, "priv", "hub"])
    File.mkdir_p!(hub)
    # a blank line after the last one changes nothing
    copy_client(hub, File.read!(@hub_exs) <> "\n")
    assert {_, 0} = run_step(tmp)

    beams = hub |> Path.join("ebin") |> File.ls!()
    assert "Elixir.HubCli.beam" in beams and "Elixir.AntigravityHook.beam" in beams

    # bin/hub's own code, with a hub.app that only says where the release's priv is
    File.mkdir_p!(Path.join(lib, "ebin"))

    File.write!(Path.join([lib, "ebin", "hub.app"]), """
    {application,hub,[{vsn,"9.9.9"},{modules,[]},{applications,[kernel,stdlib]},
     {env,[{hub_socket,<<"#{tmp}/none.sock">>}]}]}.
    """)

    elsewhere = Path.join(tmp, "cwd")
    File.mkdir_p!(elsewhere)

    probe =
      String.replace(
        launcher_code(),
        "HubCli.run_or_gone(",
        "ebin = Path.join(HubCli.dir(), \"ebin\")\nIO.puts(\"dir=\#{HubCli.dir()} loaded=\#{Enum.all?(File.ls!(ebin), &(:code.is_loaded(String.to_atom(Path.rootname(&1))) != false))}\")\nHubCli.run_or_gone("
      )

    {out, 0} =
      System.cmd("elixir", ["-pa", launcher_path(lib), "-e", probe, "--", "--help"],
        cd: elsewhere,
        env: [{"HUB_SOCKET", nil}, {"HUB_NAME", nil}, {"HUB_HOME", nil}],
        stderr_to_stdout: true
      )

    [first | usage] = String.split(out, "\n")
    assert first == "dir=#{hub} loaded=true"

    # the usage is read from the release's hub.exs at run time, as from a checkout
    assert hd(usage) == hd(String.split(File.read!(@hub_exs), "\n"))
    assert Enum.any?(usage, &String.contains?(&1, "hub.exs [--as NAME] inbox"))
  end

  test "the step compiles in a new folder of its own, 0700, and leaves none behind",
       %{tmp_dir: tmp} do
    hub = Path.join([tmp, "lib", "hub-9.9.9", "priv", "hub"])
    tmpdir = Path.join(tmp, "t")
    seen = Path.join(tmp, "seen")
    File.mkdir_p!(hub)
    File.mkdir_p!(tmpdir)

    # run as the script is compiled: what the step's folder is called, and its mode
    look = """
    File.write!(#{inspect(seen)}, for d <- Path.wildcard(#{inspect(tmpdir)} <> "/hubclient-*") do
      [Path.basename(d), " ", Integer.to_string(Bitwise.band(File.stat!(d).mode, 0o777), 8), 10]
    end)
    """

    copy_client(hub, look <> File.read!(@hub_exs))
    assert {_, 0} = run_step(tmp, [{"TMPDIR", tmpdir}])

    # the pid alone could be guessed, and the folder made first by another user
    assert File.read!(seen) =~ ~r/\Ahubclient-\d+-[\w-]{16} 700\n\z/
    assert Path.wildcard(tmpdir <> "/hubclient-*") == []
  end

  test "a warning in the script fails the step and leaves no ebin", %{tmp_dir: tmp} do
    hub = Path.join([tmp, "lib", "hub-9.9.9", "priv", "hub"])
    File.mkdir_p!(hub)
    warned = "defmodule WarnedHere do\n  def f(x), do: 1\nend\n"
    copy_client(hub, warned <> File.read!(@hub_exs))
    # an earlier build's modules are not left for bin/hub to load
    File.mkdir_p!(Path.join(hub, "ebin"))
    File.write!(Path.join([hub, "ebin", "Elixir.HubCli.beam"]), "old")

    assert {out, code} = run_step(tmp)
    assert code != 0
    assert out =~ "priv/hub/hub.exs compiles with warnings"
    assert out =~ "variable \"x\" is unused"
    refute File.exists?(Path.join(hub, "ebin"))
  end

  test "part files the client lists are compiled with it once; script and release runs go through them",
       %{tmp_dir: tmp} do
    # HubDoctor calls AgyTerminal, listed after it: one part calls into a later one
    lib = Path.join([tmp, "lib", "hub-9.9.9"])
    hub = Path.join(lib, "priv/hub")
    split_client(hub, [{"client/doctor.exs", "HubDoctor"}, {"client/agy.exs", "AgyTerminal"}])
    plain = Path.join([tmp, "plain", "lib", "hub-9.9.9", "priv", "hub"])
    File.mkdir_p!(plain)
    File.write!(Path.join(plain, "hub.exs"), one_file())

    assert {out, 0} = run_step(tmp)
    refute out =~ "redefin"
    refute out =~ "warning"
    beams = hub |> Path.join("ebin") |> File.ls!()

    for m <- ~w(HubCli HubParts HubDoctor AgyTerminal),
        do: assert("Elixir.#{m}.beam" in beams)

    input = Path.join(tmp, "empty.json")
    File.write!(input, "{}")

    # `doctor` runs HubDoctor, which is only in a part; no hub answers, so it exits 1
    for args <- [["doctor"], ["--version"], ["wait-hook"], ["antigravity-hook"]] do
      {plain_out, plain_err, plain_code} = script(Path.join(plain, "hub.exs"), args, input, tmp)
      here = &String.replace(&1, Path.join(tmp, "plain"), tmp)

      assert {split_out, split_err, ^plain_code} =
               script(Path.join(hub, "hub.exs"), args, input, tmp)

      assert split_out == here.(plain_out)
      assert split_err == here.(plain_err)
      refute split_err =~ "warning"
    end

    # the release's bin/hub loads the step's beams, the parts' among them, and compiles nothing
    File.mkdir_p!(Path.join(lib, "ebin"))

    File.write!(Path.join([lib, "ebin", "hub.app"]), """
    {application,hub,[{vsn,"9.9.9"},{modules,[]},{applications,[kernel,stdlib]},
     {env,[{hub_socket,<<"#{tmp}/none.sock">>}]}]}.
    """)

    probe =
      String.replace(
        launcher_code(),
        "HubCli.run_or_gone(",
        "IO.puts(\"loaded=\#{:code.is_loaded(HubDoctor) != false and :code.is_loaded(AgyTerminal) != false} which=\#{:code.which(HubDoctor)}\")\nHubCli.run_or_gone("
      )

    {out, 0} =
      System.cmd("elixir", ["-pa", launcher_path(lib), "-e", probe, "--", "--help"],
        cd: tmp,
        env: [{"HUB_SOCKET", nil}, {"HUB_NAME", nil}, {"HUB_HOME", nil}],
        stderr_to_stdout: true
      )

    assert hd(String.split(out, "\n")) ==
             "loaded=true which=#{Path.join([hub, "ebin", "Elixir.HubDoctor.beam"])}"

    refute out =~ "warning"
  end

  test "a part file the client lists and that is not there: the step fails, a script run says so in one line",
       %{tmp_dir: tmp} do
    hub = Path.join([tmp, "lib", "hub-9.9.9", "priv", "hub"])
    File.mkdir_p!(hub)

    File.write!(
      Path.join(hub, "hub.exs"),
      String.replace(one_file(), "  @parts []\n", ~s(  @parts ["client/gone.exs"]\n))
    )

    assert {out, code} = run_step(tmp)
    assert code != 0
    assert out =~ "priv/hub/hub.exs lists client/gone.exs, which is not there"
    refute File.exists?(Path.join(hub, "ebin"))

    input = Path.join(tmp, "empty.json")
    File.write!(input, "{}")
    gone = Path.join([hub, "client", "gone.exs"])

    # a hook prints nothing on stdout and exits 1, never 2 (which Claude Code would show its model)
    for args <- [["--version"], ["wait-hook"]] do
      assert {"", err, 1} = script(Path.join(hub, "hub.exs"), args, input, tmp)

      assert err ==
               "hub: this client is incomplete: #{gone} not found; check it out or install it again\n"
    end
  end

  test "a damaged install says so in one line and exits 1, never with a MatchError",
       %{tmp_dir: tmp} do
    lib = Path.join([tmp, "lib", "hub-9.9.9"])
    ebin = Path.join([lib, "priv", "hub", "ebin"])
    File.mkdir_p!(Path.join(lib, "ebin"))

    File.write!(Path.join([lib, "ebin", "hub.app"]), """
    {application,hub,[{vsn,"9.9.9"},{modules,[]},{applications,[kernel,stdlib]},
     {env,[{hub_socket,<<"#{tmp}/none.sock">>}]}]}.
    """)

    # no ebin; an ebin without HubCli; a HubCli beam that does not load
    damage = [
      fn -> File.rm_rf!(ebin) end,
      fn -> File.mkdir_p!(ebin) end,
      fn -> File.write!(Path.join(ebin, "Elixir.HubCli.beam"), "old") end
    ]

    for hurt <- damage do
      hurt.()

      {out, code} =
        System.cmd(
          "elixir",
          ["-pa", launcher_path(lib), "-e", launcher_code(), "--", "--help"],
          cd: tmp,
          env: [{"HUB_SOCKET", nil}, {"HUB_NAME", nil}, {"HUB_HOME", nil}],
          stderr_to_stdout: true
        )

      assert code == 1

      assert out ==
               "hub: this install of agent-hub has no usable hub client in #{ebin}: reinstall agent-hub\n"
    end
  end

  test "bin/hub runs the client with the script's own last line" do
    last = @hub_exs |> File.read!() |> String.trim_trailing() |> String.split("\n") |> List.last()
    assert String.ends_with?(String.trim(launcher_code()), last)
    refute launcher_code() =~ "eval_file"
    # the code sits in single quotes in sh: one of its own would end it there
    refute launcher_code() =~ "'"
  end

  test "every client start takes tables and schedulers sized for a client; the environment's flags win" do
    # the release's bin/hub and a checkout's, the same flags
    [ours, checkout] =
      for file <- [@launcher, Path.join(@root, "bin/hub")] do
        [_, value] = Regex.run(~r/ELIXIR_ERL_OPTIONS="([^"]*)"/, File.read!(file))
        value
      end

    assert ours == checkout

    probe = ~S"""
    IO.puts(Enum.join([:erlang.system_info(:process_limit), :erlang.system_info(:port_limit),
      :erlang.system_info(:schedulers)], " "))
    """

    run = fn env ->
      System.cmd(
        "/bin/sh",
        [
          "-c",
          ~s(ELIXIR_ERL_OPTIONS="#{ours}"; export ELIXIR_ERL_OPTIONS; exec elixir -e "$0"),
          probe
        ],
        env: [{"ELIXIR_ERL_OPTIONS", env}]
      )
    end

    # a client runs a few dozen processes and a few ports
    assert {"65536 16384 2\n", 0} = run.(nil)
    assert {"131072 16384 2\n", 0} = run.("+P 131072")
  end

  test "the client and daemon launchers default to a smaller allocator only on macOS", %{
    tmp_dir: tmp
  } do
    root = release_tree(tmp)
    probe = ~S(echo "${MallocSpaceEfficient-unset}:${HUB_MALLOC_SET-unset}")
    exec = Path.join(root, "erts-17.0.5/bin/erlexec")
    File.write!(exec, "#!/bin/sh\n#{probe}\n")
    File.ln_s!(exec, Path.join(root, "elixir"))
    default = if :os.type() == {:unix, :darwin}, do: "1:1", else: "unset:unset"

    for {preset, switch, expected} <- [
          {nil, nil, default},
          {nil, "default", "unset:unset"},
          {"0", nil, "0:unset"},
          {"1", nil, "1:unset"},
          {"", nil, ":unset"}
        ] do
      # A port's :env drops an empty value; env passes it on as written.
      env = ["-i", "HOME=#{tmp}", "PATH=#{root}:/usr/bin:/bin", "HUB_MALLOC_SET=1"]
      env = if preset, do: env ++ ["MallocSpaceEfficient=#{preset}"], else: env
      env = if switch, do: env ++ ["HUB_MALLOC=#{switch}"], else: env

      for hub <- [Path.join(@root, "bin/hub"), Path.join(root, "bin/hub")] do
        assert System.cmd("/usr/bin/env", env ++ [hub, "--version"]) == {expected <> "\n", 0}
      end

      for command <- ~w(start eval daemon start_iex daemon_iex status) do
        vars = [
          "RELEASE_COMMAND=#{command}",
          "REL_VSN_DIR=#{root}",
          "RELEASE_ROOT=#{root}",
          "RELEASE_COOKIE=test",
          "ERL_CRASH_DUMP=/dev/null",
          "HUB_AUTO_RESTART=0"
        ]

        args = ["/bin/sh", "-ec", ". rel/env.sh.eex; exec elixir"]
        assert System.cmd("/usr/bin/env", env ++ vars ++ args, cd: @root) == {expected <> "\n", 0}
      end
    end
  end

  test "children of the client and daemon inherit only the caller's allocator setting", %{
    tmp_dir: tmp
  } do
    client = Path.join(Path.dirname(Hub.Test.Helpers.client()), "ebin")

    probe = ~S"""
    child = fn ->
      {out, 0} = System.cmd("/bin/sh", ["-c", ~S(echo "${MallocSpaceEfficient-unset}:${HUB_MALLOC_SET-unset}")])
      IO.write(out)
    end
    for marked <- [true, false] do
      System.put_env("MallocSpaceEfficient", "1")
      if marked, do: System.put_env("HUB_MALLOC_SET", "1")
      HubCli.run_or_gone(child)

      System.put_env("MallocSpaceEfficient", "1")
      if marked, do: System.put_env("HUB_MALLOC_SET", "1")
      Config.Reader.read!("config/runtime.exs", env: :prod)
      child.()
    end
    """

    env = [{"HUB_HOME", tmp}, {"HOME", tmp}]
    {out, 0} = System.cmd("elixir", ["-pa", client, "-e", probe], cd: @root, env: env)
    assert String.split(out) == ~w(unset:unset unset:unset 1:unset 1:unset)
  end

  test "bin/hub starts the release's runtime with the compiled entry and no config evaluation",
       %{tmp_dir: tmp} do
    root = release_tree(tmp)
    hub = Path.join(root, "bin/hub")
    # values a client inherits (from a release that started it, or from erl) never win
    stale =
      for v <- ~w(ROOTDIR BINDIR EMU PROGNAME RELEASE_ROOT RELEASE_SYS_CONFIG), do: {v, "/stale"}

    {out, 0} = run_hub(hub, ["agents", "two words"], stale)
    lines = String.split(out, <<0>>)
    rel = Path.join(root, "releases/9.9.9")

    assert Enum.take(lines, 8) == [
             "ROOTDIR=#{root}",
             "BINDIR=#{root}/erts-17.0.5/bin",
             "EMU=beam",
             "PROGNAME=erl",
             "RELEASE_ROOT=#{root}",
             "RELEASE_SYS_CONFIG=#{rel}/sys",
             "ERL_CRASH_DUMP_SECONDS=0",
             "HUB_INVOKED_AS=#{hub}"
           ]

    args = for "arg:" <> a <- lines, do: a
    # the code between the quotes, with the newlines after `script='` and before its `'`; no
    # backslash in it, which the dry run's `echo` in macOS sh would turn into something else
    code = "\n" <> launcher_code() <> "\n"
    refute code =~ "\\"
    flags = ~w(+Bd +fnui +P 65536 +Q 16384 +S 2:2)

    assert args ==
             ["-noshell"] ++
               flags ++
               [
                 "-s",
                 "Elixir.Hub.ClientStart",
                 "main",
                 "-config",
                 "#{rel}/sys",
                 "-elixir",
                 "config_provider_init",
                 "nil",
                 "-boot",
                 "#{rel}/start_clean",
                 "-boot_var",
                 "RELEASE_LIB",
                 "#{root}/lib",
                 "-args_file",
                 "#{rel}/vm.args",
                 "-extra",
                 code,
                 "--",
                 "agents",
                 "two words"
               ]

    # Elixir's own launcher (the release's `elixir` is a copy of it) makes the same line from
    # bin/hubd eval's options, less the cookie: a new Elixir that starts otherwise fails here
    {dry, 0} =
      System.cmd(
        "elixir",
        [
          "--erl-config",
          "#{rel}/sys",
          "--boot",
          "#{rel}/start_clean",
          "--boot-var",
          "RELEASE_LIB",
          "#{root}/lib",
          "--vm-args",
          "#{rel}/vm.args",
          "--eval",
          code,
          "--",
          "agents",
          "two words"
        ],
        env: [{"ELIXIR_CLI_DRY_RUN", "1"}, {"ELIXIR_ERL_OPTIONS", Enum.join(flags, " ")}]
      )

    [_erl, line] = String.split(String.trim_trailing(dry, "\n"), " ", parts: 2)
    # an Elixir outside a release finds its own lib with these two; a release's elixir (its
    # ERTS_BIN set) has it in the boot file and adds neither
    line = String.replace(line, ~r/\A-noshell -elixir_root \S+ -pa \S+ /, "-noshell ")

    expected =
      line
      |> String.replace("-s elixir start_cli", "-s Elixir.Hub.ClientStart main")
      |> String.replace(" -boot ", " -elixir config_provider_init nil -boot ")
      |> String.replace("-extra --eval ", "-extra ")

    assert expected == Enum.join(args, " ")

    # the environment's options come after the client's own, so they win
    {out, 0} = run_hub(hub, ["agents"], [{"ELIXIR_ERL_OPTIONS", "+P 131072"}])
    assert out =~ "arg:2:2\0arg:+P\0arg:131072\0arg:-s\0"
  end

  test "Mix's bin/hubd still runs eval with the options bin/hub's direct start copies" do
    # The test above holds bin/hub to what the release's elixir makes of these options; this one
    # holds the options to Mix's own template (`bin/hubd`), and the RUNTIME_CONFIG line bin/hub
    # reads to the check bin/hubd makes before it. A Mix that changes either fails here. (erts'
    # `erl`, which Mix writes at assemble, is held by rel/package.sh: only the direct start may
    # pass its smoke run.)
    cli = Mix.Tasks.Release.Init.cli_text()

    assert cli =~ """
               exec "$REL_VSN_DIR/elixir" \\
                  --cookie "$RELEASE_COOKIE" \\
                  --erl-config "$RELEASE_SYS_CONFIG" \\
                  --boot "$REL_VSN_DIR/$RELEASE_BOOT_SCRIPT_CLEAN" \\
                  --boot-var RELEASE_LIB "$RELEASE_ROOT/lib" \\
                  --vm-args "$RELEASE_VM_ARGS" --eval "$script" -- "$@"
           """

    assert cli =~ ~s(if grep -q "RUNTIME_CONFIG=true" "$DEFAULT_SYS_CONFIG.config"; then)
    assert cli =~ ~s(RELEASE_BOOT_SCRIPT_CLEAN="${RELEASE_BOOT_SCRIPT_CLEAN:-"start_clean"}")
  end

  test "bin/hub goes the long way, through bin/hubd eval, when the release is not as expected",
       %{tmp_dir: tmp} do
    root = release_tree(tmp)
    rel = Path.join(root, "releases/9.9.9")
    sys = File.read!(Path.join(rel, "sys.config"))

    cases = [
      {"a sys.config bin/hubd copies first",
       fn -> File.write!(Path.join(rel, "sys.config"), String.replace(sys, "false", "true")) end},
      {"no sys.config", fn -> File.rm!(Path.join(rel, "sys.config")) end},
      {"no vm.args", fn -> File.rm!(Path.join(rel, "vm.args")) end},
      {"no boot file", fn -> File.rm!(Path.join(rel, "start_clean.boot")) end},
      {"no erlexec", fn -> File.rm!(Path.join(root, "erts-17.0.5/bin/erlexec")) end},
      {"an empty start_erl.data",
       fn -> File.write!(Path.join(root, "releases/start_erl.data"), "") end},
      {"no start_erl.data", fn -> File.rm!(Path.join(root, "releases/start_erl.data")) end}
    ]

    for {why, hurt} <- cases do
      File.rm_rf!(tmp)
      File.mkdir_p!(tmp)
      ^root = release_tree(tmp)
      hurt.()
      {out, 0} = run_hub(Path.join(root, "bin/hub"), ["agents"])
      code = "\n" <> launcher_code() <> "\n"
      # and nothing on stderr
      assert String.split(out, <<0>>, trim: true) == [
               "hubd:eval",
               "hubd:" <> code,
               "hubd:agents"
             ],
             why
    end
  end

  test "bin/hub through a symlink starts the release it links to", %{tmp_dir: tmp} do
    root = release_tree(Path.join(tmp, "rel"))
    link = Path.join(tmp, "hub")
    File.ln_s!(Path.join(root, "bin/hub"), link)
    {out, 0} = run_hub(link, ["--version"])
    assert out =~ "ROOTDIR=#{root}\0"
    assert out =~ "arg:--version\0"
  end

  test "wait-hook --rearm starts nothing unless its session's mark is there; no other command is held",
       %{tmp_dir: tmp} do
    root = release_tree(Path.join(tmp, "rel"))
    hub = Path.join(root, "bin/hub")
    marks = Path.join(tmp, "data/hub/rearm")
    env = [{"HUB_SOCKET", Path.join(tmp, "data/hub.sock")}]

    # no mark, or only another session's: it ends at once, the runtime never started
    assert run_rearm(hub, ["wait-hook", "--rearm"], env, nil) == {"rc=0\n", 0}
    assert run_rearm(hub, ["wait-hook", "--rearm", "--as", "x"], env, nil) == {"rc=0\n", 0}
    File.mkdir_p!(marks)
    File.write!(Path.join(marks, "1"), "")
    assert run_rearm(hub, ["wait-hook", "--rearm"], env, nil) == {"rc=0\n", 0}

    # its session's mark (the process that started it): on to the runtime, arguments whole
    {out, 0} = run_rearm(hub, ["wait-hook", "--rearm"], env, marks)
    assert out =~ "arg:--\0arg:wait-hook\0arg:--rearm\0"
    assert out =~ "rc=0\n"

    # the listener's own hooks and every other command start as before, mark or none
    for args <- [
          ["wait-hook"],
          ["wait-hook", "--as", "x"],
          ["--rearm", "wait-hook"],
          ["ask", "wait-hook", "--rearm"],
          ["wait-hook", "--rearmed"]
        ] do
      {out, 0} = run_rearm(hub, args, env, nil)
      assert out =~ "arg:--\0" <> Enum.map_join(args, &"arg:#{&1}\0"), inspect(args)
    end
  end

  test "wait-hook --rearm follows HUB_SOCKET and HUB_HOME like the client",
       %{tmp_dir: tmp} do
    root = release_tree(Path.join(tmp, "rel"))
    hub = Path.join(root, "bin/hub")
    home = Path.join(tmp, "home")

    # run from this folder: a relative path is the current folder's, on both sides
    cwd = Path.join(tmp, "cwd")
    File.mkdir_p!(cwd)

    cases = [
      {[{"HUB_SOCKET", "#{tmp}/a/x.sock"}, {"HUB_HOME", "#{tmp}/b"}], "#{tmp}/a/hub/rearm"},
      {[{"HUB_SOCKET", ""}, {"HUB_HOME", "#{tmp}/b"}], "#{tmp}/b/hub/rearm"},
      # as the client's Path.expand takes them
      {[{"HUB_SOCKET", nil}, {"HUB_HOME", "~/ch"}, {"HOME", home}], "#{home}/ch/hub/rearm"},
      {[{"HUB_SOCKET", nil}, {"HUB_HOME", "~"}, {"HOME", home}], "#{home}/hub/rearm"},
      {[{"HUB_SOCKET", nil}, {"HUB_HOME", "rel"}], "#{cwd}/rel/hub/rearm"},
      # a socket with no folder part: the current folder (Path.dirname gives ".")
      {[{"HUB_SOCKET", "h.sock"}, {"HUB_HOME", nil}], "#{cwd}/hub/rearm"}
    ]

    for {env, marks} <- cases do
      {out, 0} = run_rearm(hub, ["wait-hook", "--rearm"], env, marks, cwd)
      assert out =~ "arg:--rearm\0", inspect(env)
      # the same environment, the mark elsewhere: nothing
      assert run_rearm(hub, ["wait-hook", "--rearm"], env, Path.join(tmp, "elsewhere"), cwd) ==
               {"rc=0\n", 0}

      File.rm_rf!(marks)
    end
  end

  test "hubd, the hook, runtime config, setup, doctor and the release client agree on one folder",
       %{tmp_dir: tmp} do
    root = release_tree(Path.join(tmp, "rel"))
    hub = Path.join(root, "bin/hub")
    home = Path.join(tmp, "home")
    xdg = Path.join(tmp, "other data")
    File.ln_s!(Path.join(root, "lib"), Path.join(tmp, "link"))
    mac? = :os.type() == {:unix, :darwin}
    default = Path.join(home, if(mac?, do: "Library/Application Support", else: ".local/share"))

    # A fresh VM sees this HOME from boot. Run bin/hub's socket selection before
    # HubCli.socket/1, without contacting a hub or changing the test VM's socket.
    probe = """
    System.put_env("RELEASE_ROOT", to_string(:code.root_dir()))
    config = Config.Reader.read!("config/runtime.exs", env: :prod)[:hub]
    Application.put_env(:hub, :hub_socket, config[:hub_socket])
    doctor = Hub.Doctor.context(System.user_home!(), File.cwd!())
    System.put_env("HUB_SOCKET", Hub.ClientStart.socket())
    for path <- [config[Hub.Repo][:database], config[:log_dir], Hub.Setup.data_dir(),
                 doctor.data_dir, doctor.socket, HubCli.socket(nil)], do: IO.puts(path)
    """

    client = Path.join(Path.dirname(Hub.Test.Helpers.client()), "ebin")
    args = ["-pa", Application.app_dir(:hub, "ebin"), "-pa", client, "-e", probe]

    for {override, data, expected} <- [
          {nil, nil, "#{default}/agent-hub"},
          {"", "", "#{default}/agent-hub"},
          {nil, "relative", "#{default}/agent-hub"},
          {nil, xdg, "#{if(mac?, do: default, else: xdg)}/agent-hub"},
          {nil, "#{tmp}/link/../other data/", "#{if(mac?, do: default, else: xdg)}/agent-hub"},
          {"#{tmp}/link/../override", xdg, "#{tmp}/override"},
          {"~/chosen", xdg, "#{home}/chosen"}
        ] do
      env = [{"HOME", home}, {"HUB_HOME", override}, {"XDG_DATA_HOME", data}, {"HUB_SOCKET", nil}]
      socket = Path.join(expected, "hub.sock")
      {out, 0} = System.cmd("elixir", args, env: env, cd: @root, stderr_to_stdout: true)

      assert String.split(out, "\n", trim: true) ==
               ["#{expected}/hub.db", "#{expected}/logs", expected, expected, socket, socket]

      start = ~S(. "$1"; echo "$ERL_CRASH_DUMP")
      vars = [{"RELEASE_COMMAND", "daemon"}, {"RELEASE_COOKIE", "test"}, {"ERL_CRASH_DUMP", nil}]
      command = ["-ec", start, "sh", Path.join(@root, "rel/env.sh.eex")]

      assert System.cmd("/bin/sh", command, env: env ++ vars) ==
               {"#{expected}/erl_crash.dump\n", 0}

      {out, 0} = run_rearm(hub, ["wait-hook", "--rearm"], env, "#{expected}/hub/rearm")
      assert out =~ "arg:--rearm\0", inspect(env)
    end
  end

  test "the checkout's bin/hub starts elixir for wait-hook --rearm only with its session's mark",
       %{tmp_dir: tmp} do
    hub = Path.join(@root, "bin/hub")
    # no elixir on this PATH: a start that gets past the check fails with 127
    env = [
      {"HUB_SOCKET", Path.join(tmp, "hub.sock")},
      {"HUB_HOME", nil},
      {"PATH", "/usr/bin:/bin"}
    ]

    assert run_rearm(hub, ["wait-hook", "--rearm"], env, nil) == {"rc=0\n", 0}
    {out, 0} = run_rearm(hub, ["wait-hook", "--rearm"], env, Path.join(tmp, "hub/rearm"))
    assert out =~ "rc=127\n"
    {out, 0} = run_rearm(hub, ["wait-hook"], env, nil)
    assert out =~ "rc=127\n"
  end

  defp launcher_path(lib) do
    ebin = Path.join(lib, "ebin")
    File.cp!(:code.which(Hub.ClientStart), Path.join(ebin, "Elixir.Hub.ClientStart.beam"))
    ebin
  end

  # The elixir code bin/hub runs (its `script`, in single quotes in sh).
  defp launcher_code do
    [_, code] = String.split(File.read!(@launcher), "\nscript='\n", parts: 2)
    [code, _] = String.split(code, "\n'\n", parts: 2)
    code
  end

  # A release tree for bin/hub's start: a copy of the launcher in bin/, erlexec and bin/hubd
  # stand-ins that print what they were given (each item ended by a NUL: the code is one
  # argument with newlines in it), and the release files bin/hub looks for. Its root as
  # `pwd -P` gives it (bin/hub's own).
  defp release_tree(tmp) do
    vsn = Path.join(tmp, "releases/9.9.9")
    bin = Path.join(tmp, "erts-17.0.5/bin")
    Enum.each([vsn, bin, Path.join(tmp, "bin"), Path.join(tmp, "lib")], &File.mkdir_p!/1)
    File.write!(Path.join(tmp, "releases/start_erl.data"), "17.0.5 9.9.9")
    File.write!(Path.join(vsn, "start_clean.boot"), "")
    File.write!(Path.join(vsn, "vm.args"), "")
    File.write!(Path.join(vsn, "sys.config"), "%% coding: utf-8\n%% RUNTIME_CONFIG=false\n[].\n")
    File.cp!(@launcher, Path.join(tmp, "bin/hub"))

    stand_in = fn path, body ->
      File.write!(path, "#!/bin/sh\n" <> body)
      File.chmod!(path, 0o755)
    end

    stand_in.(Path.join(bin, "erlexec"), ~S"""
    for v in ROOTDIR BINDIR EMU PROGNAME RELEASE_ROOT RELEASE_SYS_CONFIG ERL_CRASH_DUMP_SECONDS HUB_INVOKED_AS; do
      eval "printf '%s=%s\\0' $v \"\${$v-unset}\""
    done
    for a in "$@"; do printf 'arg:%s\0' "$a"; done
    """)

    stand_in.(Path.join(tmp, "bin/hubd"), ~S"""
    for a in "$@"; do printf 'hubd:%s\0' "$a"; done
    """)

    {root, 0} = System.cmd("pwd", ["-P"], cd: tmp)
    String.trim(root)
  end

  defp run_hub(hub, args, env \\ []) do
    System.cmd("/bin/sh", [hub | args],
      env:
        [{"ELIXIR_ERL_OPTIONS", nil}, {"RELEASE_ROOT", nil}, {"RELEASE_SYS_CONFIG", nil}] ++ env,
      stderr_to_stdout: true
    )
  end

  # bin/hub run as Claude Code runs the hook after a tool call: spawned by the session's process
  # without a shell between. Here that process is a sh, which first leaves its own mark in
  # `marks` (nil: none) as the session's listener would: `{output, status}`, the output ending
  # with bin/hub's exit status.
  # 2 is the code an asyncRewake hook turns into a wake, and any other non-zero one a hook error
  # Claude Code shows: one too old for `args` runs the re-arm entry's client with no arguments,
  # after every tool call
  test "hub with no arguments at all: the help on stdout and 0, as --help; never 2", %{
    tmp_dir: tmp
  } do
    env = [{"HUB_SOCKET", Path.join(tmp, "h.sock")}, {"HUB_NAME", nil}, {"HUB_HOME", nil}]
    {help, 0} = System.cmd("elixir", [@hub_exs, "--help"], cd: tmp, env: env)
    assert help =~ "hub.exs [--as NAME] inbox"
    assert {^help, 0} = System.cmd("elixir", [@hub_exs], cd: tmp, env: env)

    # a command line it cannot run is still a usage error's 2
    assert {_, 2} =
             System.cmd("elixir", [@hub_exs, "--no-such-option"],
               cd: tmp,
               env: env,
               stderr_to_stdout: true
             )
  end

  defp run_rearm(hub, args, env, marks, cd \\ nil) do
    System.cmd(
      "/bin/sh",
      [
        "-c",
        ~S'[ -z "$1" ] || { mkdir -p "$1" && : > "$1/$$"; }; shift; /bin/sh "$@"; echo "rc=$?"',
        "sh",
        marks || "",
        hub | args
      ],
      env:
        [
          {"ELIXIR_ERL_OPTIONS", nil},
          {"RELEASE_ROOT", nil},
          {"RELEASE_SYS_CONFIG", nil},
          # never the real one (`HubIdle`)
          {"CLAUDE_CONFIG_DIR", Path.join(Path.dirname(hub), "claude-config")}
        ] ++ env,
      cd: cd || File.cwd!(),
      stderr_to_stdout: true
    )
  end

  # hub.exs as it is, with its part files beside it
  defp copy_client(hub, source) do
    File.write!(Path.join(hub, "hub.exs"), source)
    client = Path.join(Path.dirname(@hub_exs), "client")
    if File.dir?(client), do: File.cp_r!(client, Path.join(hub, "client"))
  end

  # the client as one file: hub.exs with its parts' text before the last line, none listed
  defp one_file do
    run = "HubCli.run_or_gone(fn -> HubCli.main(System.argv()) end)"
    source = File.read!(@hub_exs)
    [listed] = Regex.run(~r/^  @parts \[.*\]\n/m, source)
    parts = for [_, part] <- Regex.scan(~r/"([^"]+)"/, listed), do: part
    body = source |> String.trim_trailing() |> String.replace_suffix(run, "")
    texts = Enum.map(parts, &File.read!(Path.join(Path.dirname(@hub_exs), &1)))

    String.replace(body, listed, "  @parts []\n") <> Enum.join(texts, "\n") <> "\n" <> run <> "\n"
  end

  # the one-file client with each module moved into its part file, listed in this order
  defp split_client(hub, moves) do
    File.mkdir_p!(Path.join(hub, "client"))

    source =
      Enum.reduce(moves, one_file(), fn {file, module}, source ->
        [head, rest] = String.split(source, "\ndefmodule #{module} do\n", parts: 2)
        [body, tail] = String.split(rest, "\nend\n", parts: 2)
        File.write!(Path.join(hub, file), "defmodule #{module} do\n" <> body <> "\nend\n")
        refute tail =~ "\ndefmodule #{module} do\n"
        head <> "\n" <> tail
      end)

    list = "[" <> Enum.map_join(moves, ", ", fn {file, _} -> ~s("#{file}") end) <> "]"
    listed = String.replace(source, "  @parts []\n", "  @parts #{list}\n")
    assert listed =~ "  @parts #{list}\n"
    File.write!(Path.join(hub, "hub.exs"), listed)
  end

  # `elixir HUB_EXS args < input` as a checkout's bin/hub runs it, with no hub and no agent
  # around it: {stdout, stderr, exit code}
  defp script(hub_exs, args, input, tmp) do
    out = Path.join(tmp, "script.out")
    err = Path.join(tmp, "script.err")

    # every variable the client reads, unset: the developer's shell (an agent's) plays no part
    read =
      Regex.scan(~r/System\.get_env\("([A-Z][A-Z0-9_]*)"/, Hub.Test.Helpers.client_source())

    named = for [_, k] <- read, k not in ~w(HOME PATH USER LOGNAME TMPDIR LANG HUB_SOCKET), do: k

    # and what it reads through the whole environment (Amp's, Codex's, a release's)
    prefixed =
      for {k, _} <- System.get_env(),
          String.starts_with?(
            k,
            ~w(AMP_ ANTIGRAVITY CLAUDE CODEX GEMINI HUB_ RELEASE_ REX_)
          ),
          k != "HUB_SOCKET",
          do: k

    # Claude Code's config folder is one of the test's own, never the real one (`HubIdle`)
    env =
      for k <- Enum.uniq(["CLAUDE_CONFIG_DIR" | named ++ prefixed]),
          do: {k, if(k == "CLAUDE_CONFIG_DIR", do: Path.join(tmp, "claude-config"))}

    {_, code} =
      System.cmd("sh", ["-c", ~S(elixir "$@" < "$IN" > "$OUT" 2> "$ERR"), "sh", hub_exs | args],
        env: [
          {"IN", input},
          {"OUT", out},
          {"ERR", err},
          {"HUB_SOCKET", Path.join(tmp, "none.sock")} | env
        ],
        cd: tmp
      )

    {File.read!(out), File.read!(err), code}
  end

  # mix.exs's last release step, in a VM of its own: it compiles the client in the VM it runs in.
  defp run_step(tmp, env \\ []) do
    code = """
    {:ok, _} = Application.ensure_all_started(:mix)
    Code.compile_file(#{inspect(Path.join(@root, "mix.exs"))})
    step = List.last(Hub.MixProject.project()[:releases][:hubd][:steps])
    release = %{path: #{inspect(tmp)}, applications: %{hub: [vsn: "9.9.9"]}}
    ^release = step.(release)
    """

    System.cmd("elixir", ["-e", code], cd: tmp, env: env, stderr_to_stdout: true)
  end
end
