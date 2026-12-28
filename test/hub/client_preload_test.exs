defmodule Hub.ClientPreloadTest do
  use ExUnit.Case, async: true

  import Hub.Test.Helpers,
    only: [stand_in_path: 0, child_wait_ms: 0, send_line: 2, detached_port: 2, detached_status: 1]

  @moduletag timeout: 4 * Hub.Test.Helpers.child_wait_ms()
  @source Path.expand("../../priv/hub", __DIR__)

  # A fresh VM per command. Neither an elixir -e driver nor running inside Mix would
  # expose a dependency accidentally brought in by the compiler. Cut the code path
  # immediately after the real preload, even before the client opens its socket.
  setup_all do
    lib = Path.join(Application.fetch_env!(:hub, :test_root), "preload/hub-1")
    dir = Path.join(lib, "priv/hub")
    ebin = Path.join(lib, "ebin")
    # Removal can leave lib/ in place after BUILD and the beams have gone.
    File.mkdir_p!(Path.join(lib, "lib"))
    File.mkdir_p!(ebin)
    File.cp!(:code.which(Hub.ClientStart), Path.join(ebin, "Elixir.Hub.ClientStart.beam"))
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@source, dir)
    script = Path.join(dir, "hub.exs")
    # Stand in for a deleted keg, without moving the test runner's Erlang install.
    source =
      String.replace(File.read!(script), "to_string(:code.root_dir())", "System.user_home!()")

    [head, tail] = String.split(source, "  def preload do\n")

    File.write!(script, [
      head,
      """
        def preload do
          load_before_upgrade()
          false = :code.is_loaded(:elixir_compiler)
          false = :code.is_loaded(:compile)
          true = :code.set_path([])
          case System.get_env("PROBE") do
            nil -> :ok
            "hook" -> :ok
            "printed" -> :ok
            "notice" -> :ok
            "ordinary" -> raise "private argument"
            "loaded" ->
              modules = for {mod, _} <- :code.all_loaded(), do: Atom.to_string(mod)
              IO.puts(JSON.encode!(modules))
              System.halt(0)
            mode ->
              true = :code.delete(ArithmeticError)
              miss = fn -> ArithmeticError.exception(message: "private argument") end
              case mode do
                "main" -> miss.()
                "task" -> Task.await(Task.async(child(miss)))
                "socket" ->
                  spawn_monitor(child(miss))
                  Process.sleep(:infinity)
              end
          end
        end

        defp load_before_upgrade do
      """,
      tail
    ])

    hook = Path.join(dir, "client/claude_code.exs")

    miss =
      ~S|true = :code.delete(ArithmeticError); ArithmeticError.exception(message: "private argument")|

    patched =
      File.read!(hook)
      |> String.replace(
        "restore = silence_stderr()",
        "restore = silence_stderr()\n    if System.get_env(\"PROBE\") == \"hook\", do: (#{miss})"
      )
      |> String.replace(
        "if ctx.withheld, do: notify",
        "ctx = if System.get_env(\"PROBE\") == \"notice\", do: %{ctx | withheld: \"Poll\"}, else: ctx\n    if ctx.withheld, do: notify"
      )
      |> String.replace(
        "trace(\"told ",
        "if System.get_env(\"PROBE\") == \"notice\", do: (#{miss})\n    trace(\"told "
      )
      |> String.replace(
        "case files_done do",
        "if System.get_env(\"PROBE\") == \"printed\", do: (#{miss})\n    case files_done do"
      )

    File.write!(hook, patched)

    beams = Path.join(dir, "ebin")
    File.mkdir_p!(beams)
    driver = Path.expand("../support/client_build.exs", __DIR__)

    assert {"", 0} =
             System.cmd("elixir", [driver, script, beams, Path.join(lib, "stub")],
               stderr_to_stdout: true
             )

    {:ok, ebin: ebin, beams: beams}
  end

  test "the wait keeps all client imports, exceptions and protocol implementations", %{
    ebin: ebin,
    beams: beams
  } do
    port = start(ebin, stand_in_path(), ~w(next), "loaded")
    loaded = frame(port)
    assert detached_status(port) == 0

    # A remote capture such as &Function.identity/1 lives in the literal table,
    # not the imports. Kernel.ParallelCompiler is only for running from a checkout.
    imports =
      for beam <- Path.wildcard(Path.join(beams, "*.beam")),
          {:ok, {_, [imports: imports, literals: literals]}} =
            :beam_lib.chunks(String.to_charlist(beam), [:imports, :literals], [
              :allow_missing_chunks
            ]),
          captures =
            for(
              {_, f} <- List.wrap(literals),
              is_function(f),
              do: Function.info(f, :module) |> elem(1)
            ),
          mod <- captures ++ Enum.map(imports, &elem(&1, 0)),
          mod != Kernel.ParallelCompiler,
          do: mod

    dynamic =
      for mod <- Application.spec(:elixir, :modules),
          {:ok, {^mod, [exports: exports]}} = :beam_lib.chunks(:code.which(mod), [:exports]),
          {:__impl__, 1} in exports or {:exception, 1} in exports,
          do: mod

    runtime = [
      Macro,
      Code.Identifier,
      String.Tokenizer,
      :elixir_aliases,
      :elixir_erl_pass,
      :elixir_utils,
      :elixir_config,
      :erl_scan,
      :epp,
      :raw_file_io,
      :erl_error,
      Function,
      Stream.Reducers
    ]

    assert Inspect.MapSet in dynamic and ArithmeticError in dynamic
    assert Enum.map(Enum.uniq(imports ++ dynamic ++ runtime), &Atom.to_string/1) -- loaded == []
  end

  test "an error after release removal ends the client with one safe line", %{
    ebin: ebin
  } do
    for mode <- ~w(main task socket ordinary) do
      port = start(ebin, stand_in_path(), ~w(next), mode)
      assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()

      if mode != "ordinary",
        do: assert(line =~ "hub: cannot load Elixir.ArithmeticError: the release")

      assert line =~ "start the client again"
      refute line =~ "private argument"
      assert_receive {^port, {:exit_status, 0}}, child_wait_ms()
      assert detached_status(port) == 1
      refute_received {^port, {:data, _}}
    end
  end

  test "a hook miss reaches real stderr and wakes only for a printed delivery or notice", %{
    ebin: ebin
  } do
    path = client_path(ebin)
    port = start(ebin, path, ["wait-hook"], "hook")

    assert_receive {^port, {:data, {:eol, "hub: cannot load Elixir.ArithmeticError:" <> _}}},
                   child_wait_ms()

    assert detached_status(port) == 0
    assert File.read!(path <> ".log") =~ "ended: cannot load Elixir.ArithmeticError: release gone"

    {port, sock} = client(ebin, ["wait-hook"], "notice")
    assert %{"name" => "inbox", "ref" => ref} = read(sock)
    reply(sock, ref, JSON.encode!(%{requests: [%{from: "peer", request: "check", call_id: 16}]}))
    assert_receive {^port, {:data, {:eol, "hub: mail waits for survivor " <> _}}}, child_wait_ms()

    assert_receive {^port, {:data, {:eol, "hub: cannot load Elixir.ArithmeticError:" <> _}}},
                   child_wait_ms()

    assert detached_status(port) == 2
    assert {:error, :closed} = :gen_tcp.recv(sock, 0, child_wait_ms())

    {port, sock} = client(ebin, ["wait-hook"], "printed")
    assert %{"name" => "inbox", "ref" => ref} = read(sock)
    reply(sock, ref, JSON.encode!(%{requests: [%{from: "peer", request: "check", call_id: 17}]}))
    assert %{"type" => "ack", "ref" => ^ref} = read(sock)
    assert_receive {^port, {:data, {:eol, "- request from peer (call 17)"}}}, child_wait_ms()

    assert_receive {^port, {:data, {:eol, "hub: cannot load Elixir.ArithmeticError:" <> _}}},
                   child_wait_ms()

    assert detached_status(port) == 2
  end

  test "every MCP tool, channel push and protocol error survives an upgrade", %{ebin: ebin} do
    {port, sock} = client(ebin, ~w(mcp --push --harness claude --listen))
    rpc(port, 1, "initialize", %{})
    assert %{"result" => %{"serverInfo" => _}} = frame(port)
    # The old daemon went away after the upgrade. The same MCP process must
    # authenticate to its successor before handling the next tool call.
    {:ok, {:local, path}} = :inet.sockname(sock)
    :gen_tcp.close(sock)
    File.rm(path)

    {:ok, restarted} =
      :gen_tcp.listen(0, [:binary, packet: :line, ifaddr: {:local, path}, active: false])

    {:ok, sock} = :gen_tcp.accept(restarted, child_wait_ms())
    :gen_tcp.close(restarted)
    assert %{"type" => "attach", "secret" => "test-secret"} = read(sock)
    send_line(sock, %{type: "welcome", name: "survivor", status_wait: true})
    rpc(port, 2, "tools/list", %{})
    %{"result" => %{"tools" => tools}} = frame(port)
    names = Enum.map(tools, & &1["name"])
    assert "ask" in names and "inbox" in names

    for tool <- names ++ ["listen"] do
      args = if tool == "inbox", do: %{wait_seconds: 20}, else: %{}
      rpc(port, tool, "tools/call", %{name: tool, arguments: args})
      wire = if tool == "tell", do: "say", else: tool
      assert %{"type" => "tool", "ref" => ref, "name" => ^wire} = read(sock)
      text = if tool == "agents", do: ~s({"endpoints":[]}), else: "č #{tool}"
      reply(sock, ref, text)

      assert %{
               "id" => ^tool,
               "result" => %{"content" => [%{"text" => ^text}], "isError" => false}
             } = frame(port)

      if tool == "inbox", do: assert(%{"type" => "ack", "ref" => ^ref} = read(sock))
    end

    for kind <- ~w(request answer cancelled note undelivered line held not_running) do
      send_line(sock, %{type: "event", meta: %{kind: kind, call_id: 17}, content: "full č"})

      assert %{
               "method" => "notifications/claude/channel",
               "params" => %{"content" => body, "meta" => %{"kind" => ^kind, "call_id" => "17"}}
             } = frame(port)

      assert String.ends_with?(body, "full č")
      if kind == "request", do: assert(body =~ "call_id 17")
    end

    rpc(port, 8, "tools/call", %{
      name: "ask",
      arguments: %{to: "peer", request: "č", wait_seconds: 30}
    })

    assert %{"name" => "ask", "ref" => ref} = read(sock)

    send_line(sock, %{
      type: "accepted",
      ref: ref,
      call_id: 17,
      warning: "away",
      callee: %{sentence: "away"}
    })

    reply(sock, ref, "still waiting")
    assert %{"id" => 8, "result" => %{"content" => [%{"text" => message}]}} = frame(port)
    assert message =~ ~r/still waiting.*When asked \(\d\d:\d\d UTC\): away/s
    assert %{"type" => "ack", "ref" => ^ref} = read(sock)

    Port.command(port, "{oops\n")
    assert %{"error" => %{"code" => -32700}} = frame(port)
    rpc(port, 9, "tools/call", %{name: "missing"})

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => "unknown tool missing"}]}} =
             frame(port)
  end

  test "next and a waiting inbox print the full request and answer command", %{ebin: ebin} do
    for args <- [~w(next), ~w(inbox --wait 30)] do
      {port, sock} = client(ebin, args)
      assert %{"name" => "inbox", "ref" => ref} = read(sock)

      reply(
        sock,
        ref,
        JSON.encode!(%{requests: [%{from: "peer", request: "č full", call_id: 17}]})
      )

      assert %{"requests" => [%{"request" => "č full", "answer_with" => cmd}]} = frame(port)
      assert cmd =~ "answer 17 -"
      assert_receive {^port, {:exit_status, 0}}, child_wait_ms()
      assert detached_status(port) == 0
    end
  end

  test "a hook prints its full delivery rather than the plain fallback", %{ebin: ebin} do
    {port, sock} = client(ebin, ["wait-hook"])
    assert %{"name" => "inbox", "ref" => ref} = read(sock)

    box = %{
      requests: [%{from: "peer", request: "č full", call_id: 17, notes: [%{text: "addition"}]}],
      answers: [%{answer_from: "other", call_id: 18, answer: "yes"}],
      cancelled: [%{call_id: 19, from: "left"}],
      lines: [%{from: "another", call_id: 20, text: "line"}],
      held: [%{call_id: 21, to: "waiting"}],
      undelivered: [%{call_id: 22, to: "away"}],
      not_running: [%{call_id: 23, to: "gone"}]
    }

    reply(sock, ref, JSON.encode!(box))
    assert_receive {^port, {:exit_status, 0}}, child_wait_ms()
    assert detached_status(port) == 2

    assert_receive {^port,
                    {:data, {:eol, "hub: a delivery from the agent hub for survivor." <> _}}}

    assert_receive {^port, {:data, {:eol, "- request from peer (call 17)"}}}
    assert_receive {^port, {:data, {:eol, "Listening goes on by itself:" <> _}}}
    assert_receive {^port, {:data, {:eol, "{" <> json}}}
    %{"requests" => [%{"answer_with" => cmd} = request]} = actual = JSON.decode!("{" <> json)
    assert cmd =~ "answer 17 -"

    assert %{actual | "requests" => [Map.delete(request, "answer_with")]} ==
             JSON.decode!(JSON.encode!(box))
  end

  test "the compiled entry reports invalid options and exits 2", %{ebin: ebin} do
    port = start(ebin, stand_in_path(), ~w(next --not-a-flag))
    assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()
    assert line =~ "hub: unknown or malformed option(s): --not-a-flag"
    assert detached_status(port) == 2
  end

  test "status --wait reports a closed socket with the original reason", %{ebin: ebin} do
    {port, sock} = client(ebin, ~w(status 17 --wait 30))
    assert %{"name" => "status"} = read(sock)
    :gen_tcp.close(sock)
    assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()
    assert line =~ "hub: hub connection lost (:closed) while reading status"
    assert detached_status(port) == 1
  end

  test "tail renders the timestamp, names and full text", %{ebin: ebin} do
    {port, sock} = client(ebin, ~w(tail --no-follow))

    event = %{
      id: 1,
      at: "2025-01-15T10:20:30Z",
      call_id: 17,
      from: "a",
      to: "b",
      kind: "note",
      text: "č full"
    }

    send_line(sock, %{type: "ledger_event", event: event})
    send_line(sock, %{type: "caught_up", id: 1})
    assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()
    assert line =~ ~r/^2025-01-\d\d \d\d:\d\d:\d\d  #17  a → b  note  č full$/
    assert detached_status(port) == 0
  end

  test "OpenCode's listener reports readiness and wakes the right chat", %{ebin: ebin} do
    {port, sock} = client(ebin, ["opencode-listen"])
    assert %{"name" => "listen", "ref" => ref} = read(sock)
    send_line(sock, %{ref: ref, ready: true})
    assert_receive {^port, {:data, {:eol, "ready ses_A"}}}, child_wait_ms()
    send_line(sock, %{ref: ref, woke: true})
    assert_receive {^port, {:data, {:eol, "wake ses_A"}}}, child_wait_ms()
  end

  defp client_path(ebin) do
    # Each listener has its own names, locks and hook state next to the socket.
    dir = Path.join(Path.dirname(ebin), Integer.to_string(System.unique_integer([:positive])))
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    Path.join(dir, "hub.sock")
  end

  defp client(ebin, args, probe \\ nil) do
    path = client_path(ebin)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :line, ifaddr: {:local, path}, active: false])

    port = start(ebin, path, args, probe)
    if args == ["opencode-listen"], do: Port.command(port, "watch ses_A\n")

    owner = self()

    accept =
      Task.async(fn ->
        {:ok, sock} = :gen_tcp.accept(listener)
        :ok = :gen_tcp.controlling_process(sock, owner)
        sock
      end)

    ref = accept.ref

    sock =
      receive do
        {^ref, sock} ->
          Process.demonitor(ref, [:flush])
          sock

        {^port, {:exit_status, _}} ->
          flunk(
            "#{inspect(args)} exited #{detached_status(port)} before connecting: " <>
              inspect({Process.info(self(), :messages), File.read(path <> ".log")})
          )
      after
        child_wait_ms() ->
          flunk("#{inspect(args)} did not connect: #{inspect(Process.info(self(), :messages))}")
      end

    :gen_tcp.close(listener)

    case read(sock) do
      %{"type" => "tail"} ->
        send_line(sock, %{type: "tail_welcome"})

      %{"type" => "attach"} ->
        send_line(sock, %{
          type: "welcome",
          name: "survivor",
          secret: "test-secret",
          status_wait: true,
          opencode_session: "opencode:ses_A"
        })
    end

    {port, sock}
  end

  defp start(ebin, path, args, probe \\ nil) do
    argv = [
      "+S",
      "2:2",
      "+fnui",
      "-noshell",
      "-boot",
      "no_dot_erlang",
      "-pa",
      Application.app_dir(:elixir, "ebin"),
      "-pa",
      ebin,
      "-s",
      "Elixir.Config.Provider",
      "boot",
      "-s",
      "Elixir.Hub.ClientStart",
      "main",
      "-extra",
      "inherited",
      "marker",
      "--",
      "--as",
      "survivor",
      "--socket",
      path | args
    ]

    argv = [System.find_executable("erl") | argv]

    argv =
      case args do
        [command] when command in ["wait-hook", "opencode-listen"] ->
          # The two listeners identify the session above them by process name.
          hook = command == "wait-hook"
          host = Path.join(Path.dirname(path), if(hook, do: "claude", else: "opencode"))
          File.ln_s!(System.find_executable("perl"), host)
          input = if hook, do: "open STDIN, '<', '/dev/null' or die; ", else: ""
          [host, "-e", input <> "exit(system(@ARGV) >> 8);" | argv]

        _ ->
          argv
      end

    env = [
      "/usr/bin/env",
      "-i",
      "HOME=#{Path.dirname(ebin)}",
      "RELEASE_ROOT=#{Path.dirname(ebin)}",
      "PATH=/usr/bin:/bin",
      "CLAUDE_CODE_ENTRYPOINT=cli",
      "HUB_HOOK_DEBUG=#{path}.log",
      "ERL_CRASH_DUMP_SECONDS=0"
    ]

    env = if probe, do: env ++ ["PROBE=#{probe}"], else: env
    {_, port} = detached_port(env ++ argv, cd: Path.dirname(ebin), line: 1_000_000)
    port
  end

  defp read(sock) do
    assert {:ok, line} = :gen_tcp.recv(sock, 0, child_wait_ms())
    JSON.decode!(line)
  end

  defp reply(sock, ref, text),
    do: send_line(sock, %{type: "tool_result", ref: ref, text: text, is_error: false})

  defp rpc(port, id, method, params),
    do:
      Port.command(port, [
        JSON.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params}),
        "\n"
      ])

  defp frame(port) do
    assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()
    assert {:ok, frame} = JSON.decode(line), "expected a JSON frame, got: #{inspect(line)}"
    frame
  end
end
