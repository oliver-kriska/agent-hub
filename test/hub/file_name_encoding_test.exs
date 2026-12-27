defmodule Hub.FileNameEncodingTest do
  # File names, arguments and the environment as UTF-8 whatever the locale: the flag +fnui, in
  # every launcher (and in the release's flag files stdin, stdout and stderr). Without a UTF-8
  # locale (a service manager, cron, a bare Linux) OTP on Linux takes them for Latin-1: a "č"
  # given as an argument is stored as two other characters, and a client in a folder named with
  # one cannot find its project.
  #
  # macOS takes them for UTF-8 whatever the locale, so there nothing would show a launcher that
  # lost the flag. @linux stands in for Linux on it: OTP reads ERL_AFLAGS before the command line,
  # where +fnl sets what Linux has by itself, and a launcher's own flag comes after and wins.
  #
  # The client's own stdin and stdout: test/hub/client_locale_test.exs.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @compile {:no_warn_undefined, [HubCli]}
  @root Path.expand("../..", __DIR__)
  @moduletag :tmp_dir
  @moduletag timeout: 6 * Hub.Test.Helpers.child_wait_ms()

  # within Latin-1 (é), beyond it (č, …, 漢字), and beyond 16 bits
  @text "é č … 漢字 🙂"

  @linux if :os.type() == {:unix, :darwin}, do: [{"ERL_AFLAGS", "+fnl"}], else: []
  @no_locale [{"LANG", nil}, {"LC_ALL", nil}, {"LC_CTYPE", nil}, {"ELIXIR_ERL_OPTIONS", nil}] ++
               @linux
  @locales [{"no locale", @no_locale}, {"LANG=C", [{"LANG", "C"} | tl(@no_locale)]}]

  # nothing from the surroundings picks a name or a description
  @clean for k <- ~w(HUB_NAME HUB_HOME HUB_SOCKET HUB_DESCRIPTION REX_BLOCK REX_SERVER),
             do: {k, nil}

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp hub(hub, args, locale, opts \\ []) do
    System.cmd(hub, ["--socket", Hub.Socket.socket_path() | args],
      env: @clean ++ locale,
      cd: opts[:cd] || File.cwd!(),
      stderr_to_stdout: true
    )
  end

  # An MCP server under `name`, up to its first answered tool call: attached by then.
  # `before` runs in the shell that starts it.
  defp mcp(hub, name, args, locale, before \\ ":") do
    env = for {k, v} <- @clean ++ locale, do: {~c"#{k}", if(v, do: ~c"#{v}", else: false)}

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        args:
          ["-c", before <> ~S(; exec "$0" "$@"), hub, "--socket", Hub.Socket.socket_path()] ++
            ["mcp", "--as", name | args],
        env: env
      ])

    for {id, method, params} <- [
          {1, "initialize", %{"protocolVersion" => "2025-06-18"}},
          {2, "tools/call", %{"name" => "whoami", "arguments" => %{}}}
        ] do
      line =
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})

      Port.command(port, line <> "\n")
      assert_receive {^port, {:data, {:eol, reply}}}, child_wait_ms()
      assert reply =~ ~s("id":#{id})
    end

    on_exit(fn -> if Port.info(port), do: Port.close(port) end)
    port
  end

  # one more tool call on that server: its JSON, decoded, and in it the tool's own
  defp tool_json(port, id, name, args) do
    params = %{"name" => name, "arguments" => args}

    line =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "tools/call",
        "params" => params
      })

    Port.command(port, line <> "\n")
    assert_receive {^port, {:data, {:eol, reply}}}, child_wait_ms()
    assert {:ok, %{"id" => ^id, "result" => result}} = JSON.decode(reply)
    assert %{"content" => [%{"text" => text}]} = result
    JSON.decode!(text)
  end

  # What bin/hubd and bin/hubctl run in their VM, in one with the flag file they give it
  # (`"bin/hubd reads one of the two…"` below): all it printed, and its exit status.
  defp release_vm(code, args, locale) do
    ebins = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin"))
    pa = Enum.flat_map(ebins, &["-pa", &1])
    flags = ["--vm-args", Path.join(@root, "rel/vm.args.eex")]

    {out, status} =
      System.cmd("elixir", flags ++ pa ++ ["-e", "System.halt(#{code})", "--" | args],
        env: @clean ++ locale,
        stderr_to_stdout: true
      )

    assert String.valid?(out)
    refute out =~ ~r/\\x\{|[^\n[:^cntrl:]]/u
    {out, status}
  end

  defp endpoint(name), do: Hub.repo().get_by!(Hub.Endpoint, name: name)

  for {label, locale} <- @locales do
    @locale locale

    test "#{label}: a request, a note and an answer, as arguments, reach the ledger unchanged",
         %{tmp_dir: tmp} do
      hub = launcher(tmp)
      for name <- ~w(boss w), do: {:ok, _} = Hub.register(%{name: name, kind: "session"})

      assert {sent, 0} = hub(hub, ["--as", "boss", "ask", "w", @text], @locale)
      [_, id] = Regex.run(~r/call (\d+)/, sent)
      assert {_, 0} = hub(hub, ["--as", "boss", "note", id, @text], @locale)
      assert {_, 0} = hub(hub, ["--as", "w", "answer", id, @text], @locale)
      call = Hub.repo().get!(Hub.Call, String.to_integer(id))
      assert call.body == @text
      # the hub adds that the note above was not shown before the answer
      assert String.starts_with?(call.answer, @text)
      assert "note" in for(%{kind: kind, body: @text} <- Hub.repo().all(Hub.Event), do: kind)
    end

    test "#{label}: a line and a channel post, as arguments, reach the ledger unchanged",
         %{tmp_dir: tmp} do
      hub = launcher(tmp)
      {:ok, _} = Hub.register(%{name: "boss", kind: "session"})
      # a line goes to a live session only
      attach("w-live")

      assert {_, 0} = hub(hub, ["--as", "boss", "say", "w-live", @text], @locale)
      assert [@text] = for(call <- Hub.repo().all(Hub.Call), do: call.body)
      assert {_, 0} = hub(hub, ["--as", "boss", "post", "#encoding", @text], @locale)
      assert "posted" in for(%{kind: kind, body: @text} <- Hub.repo().all(Hub.Event), do: kind)
    end

    test "#{label}: a description, as an argument and in the environment", %{tmp_dir: tmp} do
      hub = launcher(tmp)
      mcp(hub, "by-argument", ["--description", @text], @locale)
      assert endpoint("by-argument").description == @text

      # from a file: whatever this VM's own locale is, the shell passes on the bytes
      file = Path.join(tmp, "description")
      File.write!(file, @text)
      before = ~s(HUB_DESCRIPTION=$(cat "#{file}"\); export HUB_DESCRIPTION)
      mcp(hub, "by-variable", [], @locale, before)
      assert endpoint("by-variable").description == @text
    end

    test "#{label}: the folder the client runs in", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "projekt-č 漢字")
      File.mkdir_p!(dir)
      {:ok, _} = Hub.register(%{name: "w", kind: "session"})
      assert {_, 0} = hub(launcher(tmp), ["--as", "w", "inbox"], @locale, cd: dir)
      {real, 0} = System.cmd("pwd", ["-P"], cd: dir)
      assert endpoint("w").cwd == String.trim(real)
    end

    # needs the client's own streams as UTF-8 (HubCli.run_or_gone/1)
    test "#{label}: such text comes out of the MCP server as JSON, unchanged", %{tmp_dir: tmp} do
      {:ok, _} = Hub.register(%{name: "boss", kind: "session"})
      port = mcp(launcher(tmp), "w", [], @locale)

      {:ok, %{id: id}} =
        Hub.call(%{from: %{name: "boss", kind: "session"}, to: "w", body: @text}, dispatch: :none)

      assert %{"requests" => [%{"call_id" => ^id, "request" => @text}]} =
               tool_json(port, 3, "inbox", %{})

      assert %{"request" => @text} = tool_json(port, 4, "status", %{"call_id" => id})
    end

    test "#{label}: what hubd and hubctl print holds no escape and no control character" do
      # the test hub's own socket, by a path with such a folder in it
      socket = Hub.Socket.socket_path()
      dir = Path.join(Path.dirname(socket), "č…漢")
      File.ln_s!(Path.dirname(socket), dir)
      on_exit(fn -> File.rm(dir) end)
      there = Path.join(dir, Path.basename(socket))

      status = "Hub.Release.hub_status(hd(System.argv()))"
      assert release_vm(status, [there], @locale) == {"hubd: hub ready at #{there}\n", 0}

      # on stderr
      assert {away, 1} = release_vm(status, [there <> "x"], @locale)
      assert away =~ "hubd: hub not ready at #{there}x: "
      assert {out, 1} = release_vm("Hub.ReleaseCLI.main(System.argv())", [@text], @locale)
      assert out =~ ~s(unknown task "#{@text}"\n)
    end
  end

  # Without this every test above would pass on macOS with the flags gone.
  test "a VM without the flag takes file names for Latin-1 where there is no locale" do
    code = "IO.puts(:file.native_name_encoding())"
    assert System.cmd("elixir", ["-e", code], env: @no_locale) == {"latin1\n", 0}
  end

  # Only Linux has such a folder. Erlang does not start in one, it hangs (its code server gets
  # an error for the folder's name), so the launchers look before they start it.
  test "in a folder whose name is not UTF-8 a command says so, and a hook ends with nothing said" do
    why =
      "hub: cannot run in this folder: its name is not valid UTF-8. Run hub from another folder\n"

    # the shell's own cd, by which the launcher learns the folder's name
    inside = ~S[cd() { PWD=$(printf '/tmp/a\377b'); }; . "$0"]

    # in an 8-bit locale the byte is a letter
    for launcher <- ~w(bin/hub rel/overlays/bin/hub), locale <- [nil, "en_US.ISO8859-1"] do
      run = fn args ->
        System.cmd("sh", ["-c", inside, Path.join(@root, launcher) | args],
          env: [{"LC_ALL", locale}],
          stderr_to_stdout: true
        )
      end

      assert {launcher, run.(~w(--as w inbox))} == {launcher, {why, 1}}
      asks = ["ask", "reviewer", "please look at the pre-commit-hook"]
      assert {launcher, run.(asks)} == {launcher, {why, 1}}
      assert {launcher, run.(~w(antigravity-hook --listen))} == {launcher, {"{}\n", 0}}

      for args <- ["--as w wait-hook", "codex-hook", "opencode-hook ses_1", "opencode-listen"],
          do: assert({launcher, args, run.(String.split(args))} == {launcher, args, {"", 0}})
    end
  end

  # As from a terminal set to another character set. Erlang would end with a dump of its terms.
  test "an argument that is not UTF-8: a command says so, and a hook ends with nothing said" do
    why = "hub: an argument is not valid UTF-8; nothing was sent. Use a terminal set to UTF-8\n"
    # é in Latin-1; a "č" cut after its first byte, with the rest of it in the next argument
    <<first, rest>> = "č"

    for launcher <- ~w(bin/hub rel/overlays/bin/hub), locale <- [nil, "en_US.ISO8859-1"] do
      run = fn args ->
        System.cmd("sh", [Path.join(@root, launcher) | args],
          env: [{"LC_ALL", locale}],
          stderr_to_stdout: true
        )
      end

      for args <- [
            ["ask", "reviewer", "caf" <> <<0xE9>>],
            ["ask", "reviewer", "é", <<0xE9>>],
            ["--as", <<0xE9>>, "inbox"],
            ["ask", "reviewer", <<first>>, <<rest>>]
          ],
          do: assert({launcher, args, run.(args)} == {launcher, args, {why, 1}})

      assert run.(["--description", <<0xE9>>, "wait-hook"]) == {"", 0}
      assert run.(["antigravity-hook", <<0xE9>>]) == {"{}\n", 0}
    end
  end

  # What ends without a word is a hook the harness runs, never a request with such a word in it.
  # Which options take a value is the client's to say: a new one there fails here until both
  # launchers know it.
  test "there the command decides, wherever a hook's name stands in the arguments" do
    compile_client!(Path.join(@root, "priv/hub/hub.exs"))
    dashed = fn name -> "--" <> String.replace("#{name}", "_", "-") end
    {flags, valued} = Enum.split_with(HubCli.switches(), fn {_, type} -> type == :boolean end)

    short =
      for {letter, name} <- HubCli.aliases(), Keyword.has_key?(valued, name), do: "-#{letter}"

    valued = for({name, _} <- valued, do: dashed.(name)) ++ short

    inside = ~S[cd() { PWD=$(printf '/tmp/a\377b'); }; . "$0"]

    for launcher <- ~w(bin/hub rel/overlays/bin/hub) do
      code = fn args ->
        {_, code} =
          System.cmd("sh", ["-c", inside, Path.join(@root, launcher) | args],
            stderr_to_stdout: true
          )

        {launcher, args, code}
      end

      for args <- [
            ~w(ask NAME my-hook),
            ~w(say NAME wait-hook),
            ~w(--as w ask NAME antigravity-hook),
            ~w(ask --as codex-hook NAME text),
            ~w(listen opencode-listen),
            []
          ],
          do: assert(code.(args) == {launcher, args, 1})

      for option <- valued do
        assert code.([option, "inbox", "wait-hook"]) ==
                 {launcher, [option, "inbox", "wait-hook"], 0}

        assert code.([option, "wait-hook", "inbox"]) ==
                 {launcher, [option, "wait-hook", "inbox"], 1}
      end

      for args <- [["--as=w", "wait-hook"] | for({f, _} <- flags, do: [dashed.(f), "wait-hook"])],
          do: assert(code.(args) == {launcher, args, 0})
    end
  end

  describe "every launcher carries the flag:" do
    # each `exec "$REL_VSN_DIR/elixir" …` (iex, $REL_EXEC) of a script, whole
    defp starts(script), do: Regex.scan(~r/exec "\$REL_VSN_DIR\/.*?[^\\]\n/s, script)

    defp read(path), do: File.read!(Path.join(@root, path))

    test "the release's flag files, which win over the locale and ELIXIR_ERL_OPTIONS" do
      # what the VM takes file names for, and whether stdin gave the argument's text; that text
      # on stdout and stderr. The three streams are Latin-1 without a locale on macOS too.
      code = ~S"""
      [text] = System.argv()
      same = IO.read(:stdio, :line) == text <> "\n"
      IO.puts("#{:file.native_name_encoding()} #{same} #{text}")
      IO.puts(:stderr, text)
      """

      run = ~S(printf '%s\n' "$1" | exec elixir --vm-args "$0" -e "$2" -- "$1")
      env = List.keystore(@no_locale, "ELIXIR_ERL_OPTIONS", 0, {"ELIXIR_ERL_OPTIONS", "+fnl"})

      for file <- ~w(rel/vm.args.eex rel/remote.vm.args.eex) do
        # mix release runs them through EEx: nothing in them for it
        refute read(file) =~ "<%"
        args = ["-c", run, Path.join(@root, file), @text, code]
        {out, 0} = System.cmd("sh", args, env: env, stderr_to_stdout: true)

        assert {file, Enum.sort(String.split(out, "\n", trim: true))} ==
                 {file, ["utf8 true " <> @text, @text]}
      end
    end

    test "bin/hubd reads one of the two for every VM it starts" do
      cli = Mix.Tasks.Release.Init.cli_text()
      assert cli =~ ~s(RELEASE_VM_ARGS="${RELEASE_VM_ARGS:-"$REL_VSN_DIR/vm.args"}")

      assert cli =~
               ~s(RELEASE_REMOTE_VM_ARGS="${RELEASE_REMOTE_VM_ARGS:-"$REL_VSN_DIR/remote.vm.args"}")

      # start and daemon (one line for both), eval, remote and rpc
      assert [_, _, _, _] = starts(cli)

      for [start] <- starts(cli),
          do: assert(start =~ ~r/--vm-args "\$RELEASE_(REMOTE_)?VM_ARGS"/, start)

      # status, and pid without distribution
      assert [[start]] = starts(read("rel/env.sh.eex"))
      assert start =~ ~s(--vm-args "${RELEASE_VM_ARGS:-$REL_VSN_DIR/vm.args}")
    end

    test "bin/hub of a release and of a checkout; bin/hubctl and the services start bin/hubd" do
      assert Enum.sort(File.ls!(Path.join(@root, "rel/overlays/bin"))) == ~w(hub hubctl)

      for file <- ~w(rel/overlays/bin/hub bin/hub) do
        [_, flags] = Regex.run(~r/ELIXIR_ERL_OPTIONS="([^"]*)"/, read(file))
        assert "+fnui" in String.split(flags), file
      end

      assert read("rel/overlays/bin/hub") =~ ~s(-args_file "$rel/vm.args")
      assert read("rel/overlays/bin/hubctl") =~ ~s(\nexec "$root/bin/hubd" eval )
      assert read("rel/make-formula.sh") =~ ~s(run [opt_bin/"hubd", "start"])
      assert read("lib/hub/setup/systemd.ex") =~ ~r{ExecStart=\S+/bin/hubd start\n}
    end
  end
end
