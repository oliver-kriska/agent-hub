defmodule Hub.FolderBeyondAsciiTest do
  # A session in a folder whose name is beyond ASCII. Its folder is read three ways, and they
  # must agree: the client's own (File.cwd/0), the one a harness gives in its JSON, and another
  # process's (lsof on macOS, /proc on Linux). Two things pull them apart:
  #
  # - without a UTF-8 locale lsof prints such a name in escapes (\xc4\x8d for "č");
  # - macOS keeps a name as the program that made the folder wrote it: "č" as one character, or
  #   as "c" and a caron (what Apple's own file functions write). OTP gives every file name in
  #   the first form; pwd, git, lsof and a harness give it as it is kept.
  #
  # The flag that makes file names UTF-8 on Linux: test/hub/file_name_encoding_test.exs.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @compile {:no_warn_undefined, [HubCli, HubName, HubProcs]}
  @moduletag :tmp_dir
  @moduletag timeout: 6 * Hub.Test.Helpers.child_wait_ms()

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  # what Linux does by itself without a UTF-8 locale, stood in for on macOS (as in
  # file_name_encoding_test.exs)
  @linux if :os.type() == {:unix, :darwin}, do: [{"ERL_AFLAGS", "+fnl"}], else: []
  @no_locale [{"ELIXIR_ERL_OPTIONS", nil}, {"LANG", nil}, {"LC_ALL", nil}, {"LC_CTYPE", nil}] ++
               @linux

  @cases [
    {"no locale", @no_locale, :nfc},
    {"LANG=C", List.keyreplace(@no_locale, "LANG", 0, {"LANG", "C"}), :nfc},
    {"a locale this machine does not have",
     List.keyreplace(@no_locale, "LC_ALL", 0, {"LC_ALL", "xx_XX.UTF-8"}), :nfc},
    {"no locale, the name kept as letters and accents", @no_locale, :nfd}
  ]

  # nothing from the surroundings picks a name, a thread or a harness, or turns listening off
  @clean for k <-
               ~w(HUB_NAME HUB_LISTEN HUB_HOME HUB_SOCKET HUB_DESCRIPTION HUB_HEADLESS_TURN
                  REX_BLOCK REX_SESSION REX_SERVER AMP_CURRENT_THREAD_ID AMP_THREAD
                  AMP_RUNNER_SUPERVISOR_PID CLAUDECODE CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
                  GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR),
             do: {k, nil}

  setup_all do
    compile_client!(@script)
    :ok
  end

  setup do
    off = Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "listen-off"])
    File.rm_rf!(off)

    on_exit(fn ->
      stop_connections()
      File.rm_rf!(off)
    end)
  end

  # A new folder, as the system names it: what a harness's process.cwd() gives.
  defp folder(tmp, form) do
    dir = Path.join(tmp, String.normalize("projekt-č 漢字", form))
    # not File.mkdir_p!/1: whatever this VM does to a name
    {_, 0} = System.cmd("mkdir", ["-p", dir])
    {real, 0} = System.cmd("pwd", ["-P"], cd: dir)
    real = String.trim(real)
    assert Path.basename(real) == Path.basename(dir)
    real
  end

  # that folder as the client's File.cwd/0 gives it
  defp named(dir),
    do: if(:os.type() == {:unix, :darwin}, do: String.normalize(dir, :nfc), else: dir)

  defp hub(hub, args, locale, dir) do
    System.cmd(hub, ["--socket", Hub.Socket.socket_path() | args],
      env: @clean ++ locale,
      cd: dir,
      stderr_to_stdout: true
    )
  end

  # perl under the name NAME, so ps shows it as that harness
  defp harness(tmp, name) do
    exe = Path.join(tmp, name)
    File.ln_s!(System.find_executable("perl"), exe)
    exe
  end

  # One Claude Code session, started in STARTED, that runs its Stop hook once and gives it NOW
  # as its folder: the hook's exit status, and what it said about itself.
  defp wait_hook(hub, started, now, locale, tmp) do
    dir = Path.join(tmp, "s#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    script = Path.join(dir, "session.pl")
    File.write!(script, ~S[exit(system("/bin/sh", "-c", $ENV{HOOK_RUN}) >> 8);])
    input = %{"session_id" => "s-1", "hook_event_name" => "Stop", "cwd" => now}
    File.write!(Path.join(dir, "input"), JSON.encode!(input))

    {_, port} =
      detached_port([harness(dir, "claude"), script],
        cd: started,
        env:
          [
            {"HOOK_RUN", ~S("$HUB" --socket "$SOCK" --as w wait-hook < "$DIR/input")},
            {"HUB", hub},
            {"SOCK", Hub.Socket.socket_path()},
            {"DIR", dir},
            {"HUB_HOOK_DEBUG", Path.join(dir, "debug")},
            {"CLAUDE_CODE_ENTRYPOINT", "cli"}
          ] ++ @clean ++ locale
      )

    assert_receive {^port, {:exit_status, _}}, child_wait_ms()
    {detached_status(port), File.read!(Path.join(dir, "debug"))}
  end

  # Terminal Amp in DIR, whose plugin runtime (in Amp's plugins folder) runs the inbox plugin's
  # client as priv/amp/hub-inbox.ts starts it: a port to that client's stdin and stdout.
  defp amp(hub, dir, locale, tmp) do
    plugins = Path.join(tmp, "plugins")
    File.mkdir_p!(plugins)
    main = Path.join(tmp, "main.pl")

    File.write!(main, ~S"""
    exit(system("/bin/sh", "-c", 'cd "$PLUGINS" && exec "$AMP" run "$RUNTIME" "$PLUGINS/hub-inbox.ts"') >> 8);
    """)

    # perl's script is its first word that is no option: the `run` of `amp run …`
    File.write!(Path.join(plugins, "run"), ~S"""
    exit(system($ENV{HUB}, "--socket", $ENV{SOCK}, "mcp", "--harness", "amp", "--push") >> 8);
    """)

    amp = harness(tmp, "amp")

    {_, port} =
      detached_port([amp, main],
        cd: dir,
        line: 1_000_000,
        env:
          [
            {"AMP", amp},
            {"PLUGINS", plugins},
            {"RUNTIME", Path.join(tmp, "amp-plugin-runtime-Ab12/plugin-runtime.ts")},
            {"HUB", hub},
            {"SOCK", Hub.Socket.socket_path()},
            {"HUB_PUSH_KINDS", "request,answer"}
          ] ++ @clean ++ locale
      )

    port
  end

  defp rpc(port, id, method, params) do
    line = JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})
    Port.command(port, line <> "\n")
    reply(port, id)
  end

  # past what the client says on stderr: the port gets both
  defp reply(port, id) do
    assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()

    case JSON.decode(line) do
      {:ok, %{"id" => ^id, "result" => result}} -> result
      _ -> reply(port, id)
    end
  end

  for {label, locale, form} <- @cases do
    @locale locale
    @form form

    test "#{label}: `hub listen off` there silences the session that is in it or started in it",
         %{tmp_dir: tmp} do
      hub = launcher(tmp)
      dir = folder(tmp, @form)
      beside = Path.join(Path.dirname(dir), "beside")
      File.mkdir_p!(beside)

      assert {out, 0} = hub(hub, ["listen", "off"], @locale, dir)
      assert out =~ "listening is off in #{named(dir)} and the folders below it"

      for {started, now} <- [{beside, dir}, {dir, beside}] do
        assert {0, said} = wait_hook(hub, started, now, @locale, tmp)
        assert said =~ "ended: listening is off: #{named(dir)} is in the list"
      end
    end

    test "#{label}: terminal Amp's inbox client reports it as the thread's folder and names the thread for it",
         %{tmp_dir: tmp} do
      dir = folder(tmp, @form)
      port = amp(launcher(tmp), dir, @locale, tmp)
      rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})
      rpc(port, 2, "tools/call", %{"name" => "whoami", "arguments" => %{}})

      # Linux composes nothing: the "c" kept apart from its caron stays in the name
      name =
        if named(dir) == String.normalize(dir, :nfc), do: "projekt-amp", else: "projekt-c-amp"

      assert %{name: ^name} = Hub.repo().get_by(Hub.Endpoint, cwd: named(dir))
    end
  end

  # what an older client wrote there from a name typed or completed in a shell
  test "a list that holds the name as letters and accents still covers it, and is cleared",
       %{tmp_dir: tmp} do
    hub = launcher(tmp)
    dir = folder(tmp, :nfd)
    {_, 0} = hub(hub, ["listen", "off"], @no_locale, dir)
    list = Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "listen-off", "folders"])
    File.write!(list, dir <> "\n")

    # typed as the system names it
    assert {out, 0} = hub(hub, ["listen", dir], @no_locale, tmp)
    assert out =~ "listening is off in #{named(dir)}: it is in the list"
    assert {_, 0} = hub(hub, ["listen", "on"], @no_locale, dir)
    assert File.read(list) in [{:ok, ""}, {:error, :enoent}]
  end

  # The hub name is made of the folder's: a client that reads another process's must read it as
  # a client that runs there does. OTP's table on macOS is its own: it leaves "ț" and Korean
  # apart, which the usual composed form joins.
  test "another process's folder is spelled as File.cwd/0 spells it there", %{tmp_dir: tmp} do
    for name <- ["projekt-č", "Țara", "한글", "क़"], form <- [:nfc, :nfd] do
      dir = Path.join([tmp, "#{form}", String.normalize(name, form)])
      {_, 0} = System.cmd("mkdir", ["-p", dir])
      own = File.cd!(dir, &File.cwd!/0)

      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          args: ["-c", ~S(cd "$0" && echo ready; read -r line), dir]
        ])

      on_exit(fn -> if Port.info(port), do: Port.close(port) end)
      {:os_pid, pid} = Port.info(port, :os_pid)
      assert_receive {^port, {:data, "ready\n"}}, child_wait_ms()

      # lsof has 2 s in the client: nil when a loaded machine takes longer, asked again
      eventually(fn -> if got = HubProcs.cwd(pid), do: assert({form, got} == {form, own}) end)
      assert HubName.folder(HubProcs.cwd(pid) || own) == HubName.folder(own)
    end
  end

  test "the project git gives for it is the folder as the client names it", %{tmp_dir: tmp} do
    for form <- [:nfc, :nfd] do
      dir = folder(Path.join(tmp, "#{form}"), form)
      {_, 0} = System.cmd("git", ["init", "-q", dir], env: @clean, stderr_to_stdout: true)
      assert HubCli.project(dir) == named(dir)
    end
  end
end
