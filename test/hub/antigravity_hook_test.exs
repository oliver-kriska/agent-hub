defmodule Hub.AntigravityHookTest do
  # `hub antigravity-hook` (priv/hub/client/antigravity.exs: AntigravityHook), Antigravity's PreInvocation and
  # Stop hook, against the test hub: it asks the hub's `mail` for the conversation's number
  # and says one fixed line once per arrival. Inputs are the shapes of Antigravity's hooks
  # documentation (agy-customizations/docs/hooks.md: common fields, PreInvocation, Stop) with
  # the keys the probe saw (`rootConversationId`). The script's modules are compiled here once,
  # as Hub.SessionNumbersClientTest does; one test runs the built client as Antigravity does.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @compile {:no_warn_undefined, [AntigravityHook, HubCli]}
  @moduletag :tmp_dir

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  @kinds ~w(request answer cancelled note undelivered line held not_running)
  @a "0f3c1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"
  @b "1a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d"
  @child "9e8d7c6b-5a4f-4e3d-8c2b-1a0f9e8d7c6b"
  @process %{"pid" => 4_000_600, "started" => "Mon Jan  1 00:00:00 2001"}
  # what the user typed: never read, kept or printed
  @typed "SECRET-TYPED-INPUT"

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    File.rm_rf!(dir())
    on_exit(&stop_connections/0)
    on_exit(fn -> File.rm_rf!(dir()) end)
    :ok
  end

  defp socket, do: Hub.Socket.socket_path()
  defp dir, do: AntigravityHook.dir(socket())

  # a hook's stdin, as the docs give it, for conversation `id`
  defp input(event, id, extra \\ %{}) do
    Map.merge(
      %{
        "conversationId" => id,
        "rootConversationId" => id,
        "workspacePaths" => ["/work"],
        "transcriptPath" => "/work/.gemini/antigravity-cli/transcript.jsonl",
        "artifactDirectoryPath" => "/work/.gemini/antigravity-cli/artifacts",
        "modelName" => "auto",
        "lastUserInput" => @typed,
        "hookEventName" => event,
        "cwd" => "/work"
      },
      extra
    )
  end

  defp pre(id, extra \\ %{}),
    do:
      input(
        "PreInvocation",
        id,
        Map.merge(%{"invocationNum" => 3, "initialNumSteps" => 10}, extra)
      )

  defp stop(id, extra \\ %{}) do
    input(
      "Stop",
      id,
      Map.merge(
        %{
          "executionNum" => 0,
          "terminationReason" => "NO_TOOL_CALL",
          "error" => "",
          "fullyIdle" => true,
          "continuationActive" => false
        },
        extra
      )
    )
  end

  defp hook(input), do: AntigravityHook.respond(socket(), input)

  defp reminded,
    do: %{"injectSteps" => [%{"systemMessage" => %{"systemMessage" => AntigravityHook.line()}}]}

  defp continued, do: %{"decision" => "continue", "reason" => AntigravityHook.line()}

  # a conversation's connection under `name`, as the client attaches it
  # `listen`: its MCP server was started with `--listen` and says so at attach
  defp conversation(name, id, root \\ nil, listen \\ true) do
    attach(name,
      harness: "antigravity",
      push_kinds: @kinds,
      session: "antigravity:" <> id,
      session_from: "call",
      session_agent: Map.put(@process, "thread", id),
      session_root: root && "antigravity:" <> root,
      listen: listen || nil
    )
  end

  defp ask!(sock, to) do
    {reply, false} =
      call_tool(sock, "ask", %{"to" => to, "request" => "from the peer: PEER-TEXT"})

    [_, id] = Regex.run(~r/call (\d+)/, reply)
    String.to_integer(id)
  end

  describe "PreInvocation" do
    test "mail: one system message, the fixed line only; once per arrival; the next arrival again" do
      caller = attach("peer-caller")
      _a = conversation("work-antigravity", @a)
      assert hook(pre(@a)) == %{}

      ask!(caller, "work-antigravity")
      out = hook(pre(@a))
      assert out == reminded()
      text = JSON.encode!(out)
      refute text =~ "PEER-TEXT" or text =~ "peer-caller" or text =~ ~r/\d/

      # the next model call, nothing new: nothing said
      assert hook(pre(@a)) == %{}

      ask!(caller, "work-antigravity")
      assert hook(pre(@a)) == reminded()
      assert hook(pre(@a)) == %{}
    end

    test "with no connection of the conversation (resumed, no hub tool called yet)" do
      caller = attach("peer-caller")
      a = conversation("work-antigravity", @a)
      ask!(caller, "work-antigravity")
      :gen_tcp.close(a)
      assert eventually(fn -> Hub.Presence.names_of("antigravity:" <> @a) == [] end)
      assert hook(pre(@a)) == reminded()
    end

    test "a child conversation is not reminded of its parent's mail" do
      caller = attach("peer-caller")
      _a = conversation("work-antigravity", @a)
      _child = conversation("work-antigravity", @child, @a)
      ask!(caller, "work-antigravity")

      assert hook(pre(@child, %{"rootConversationId" => @a})) == %{}
      assert hook(pre(@a)) == reminded()
    end
  end

  describe "Stop" do
    test "mail: continue once with the fixed line; an agent that ignores it is not continued again" do
      caller = attach("peer-caller")
      _a = conversation("work-antigravity", @a)
      ask!(caller, "work-antigravity")

      assert hook(stop(@a)) == continued()
      # the agent ignored the line and stops again, continued by nobody: no loop
      assert hook(stop(@a, %{"executionNum" => 1})) == %{}
      assert hook(stop(@a, %{"executionNum" => 2})) == %{}
      # nor does the next model call say it again
      assert hook(pre(@a)) == %{}
    end

    test "not after a Stop hook continued the turn, with background work running, or a turn that did not end normally" do
      caller = attach("peer-caller")
      _a = conversation("work-antigravity", @a)
      ask!(caller, "work-antigravity")

      for extra <- [
            %{"continuationActive" => true, "executionNum" => 1},
            %{"fullyIdle" => false},
            %{"terminationReason" => "USER_CANCELED"},
            %{"terminationReason" => "ERROR", "error" => "boom"},
            %{"terminationReason" => "MAX_FORCED_INVOCATIONS"}
          ] do
        assert hook(stop(@a, extra)) == %{}, inspect(extra)
      end

      # none of those used up the arrival: the next model call still says it
      assert hook(pre(@a)) == reminded()
    end
  end

  describe "listening (--listen): a quiet Stop says to call listen" do
    defp heard(input, opts \\ [listen: true]),
      do: AntigravityHook.respond(socket(), input, fn -> nil end, opts)

    defp listen_line, do: %{"decision" => "continue", "reason" => AntigravityHook.listen_line()}

    defp off(folders) do
      dir = Path.join([Path.dirname(socket()), "hub", "listen-off"])
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf!(dir) end)
      file = Path.join(dir, "folders")
      File.write!(file, Enum.map_join(folders, "", &(&1 <> "\n")))
      File.chmod!(file, 0o600)
    end

    test "only with --listen, only at a Stop that ended a turn, while no listen waits" do
      a = conversation("work-antigravity", @a)
      assert heard(stop(@a)) == listen_line()
      text = JSON.encode!(heard(stop(@a)))
      refute text =~ @typed or text =~ "work-antigravity" or text =~ ~r/\d/

      # without the flag: nothing, as before
      assert heard(stop(@a), []) == %{}
      # not at a model call
      assert heard(pre(@a)) == %{}
      # other background work (the person's own timer or command): the line all the same
      assert heard(stop(@a, %{"fullyIdle" => false})) == listen_line()
      assert heard(Map.delete(stop(@a), "fullyIdle")) == listen_line()
      # a turn a Stop hook continued already: the line came, the agent called listen or not
      assert heard(stop(@a, %{"continuationActive" => true})) == %{}
      # a turn that did not end as a turn does
      assert heard(stop(@a, %{"terminationReason" => "USER_CANCELLED"})) == %{}
      # a subagent's conversation
      assert heard(stop(@child, %{"rootConversationId" => @a})) == %{}

      # a listen of this conversation waits at the hub: nothing
      _ref = tool(a, "listen", %{})
      assert eventually(fn -> heard(stop(@a, %{"fullyIdle" => false})) == %{} end)
    end

    # the hook's question as it asks it, with the `agy` it found (or none)
    defp mail_reply(id, agent \\ nil) do
      {:ok, sock} =
        :gen_tcp.connect({:local, socket()}, 0, [:binary, packet: :line, active: false])

      send_line(
        sock,
        %{"type" => "mail", "session" => "antigravity:" <> id, "agent" => agent}
        |> Map.reject(fn {_, v} -> is_nil(v) end)
      )

      reply = recv(sock)
      :gen_tcp.close(sock)
      reply
    end

    test "an agy whose MCP server does not list listen (an older client, or one started before the setup): no key, no line" do
      _a = conversation("work-antigravity", @a, nil, false)
      reply = mail_reply(@a, @process)
      assert reply["type"] == "mail"
      refute Map.has_key?(reply, "listening")
      refute Map.has_key?(mail_reply(@a), "listening")
      assert heard(stop(@a)) == %{}
    end

    test "said by the process's own connection, it counts for the conversations of that agy only" do
      _a = conversation("work-antigravity", @a, nil, false)

      _holder =
        attach("work-antigravity",
          harness: "antigravity",
          push_kinds: @kinds,
          session_agent: @process,
          holder: true,
          listen: true
        )

      assert %{"listening" => false} = mail_reply(@a, @process)
      assert heard(stop(@a)) == listen_line()

      # another agy that lists listen does not make this one's conversation listen
      other = %{"pid" => 4_000_601, "started" => "Mon Jan  1 00:00:00 2001"}

      _b =
        attach("other-antigravity",
          harness: "antigravity",
          push_kinds: @kinds,
          session: "antigravity:" <> @b,
          session_from: "call",
          session_agent: Map.put(other, "thread", @b)
        )

      refute Map.has_key?(mail_reply(@b, other), "listening")
      assert heard(stop(@b)) == %{}
    end

    test "the connection that said it gone: no key; the hook sends no agy: the newest one the conversation ran under decides" do
      holder =
        attach("work-antigravity",
          harness: "antigravity",
          push_kinds: @kinds,
          session_agent: @process,
          holder: true,
          listen: true
        )

      _a = conversation("work-antigravity", @a, nil, false)
      assert %{"listening" => false} = mail_reply(@a, @process)
      :gen_tcp.close(holder)
      assert eventually(fn -> not Map.has_key?(mail_reply(@a, @process), "listening") end)

      # resumed in a newer agy whose server does not list listen, the older one listing it
      older = %{"pid" => 4_000_603, "started" => "Mon Jan  1 00:00:00 2001"}
      newer = %{"pid" => 4_000_604, "started" => "Mon Jan  1 00:00:00 2001"}

      for {process, listen} <- [{older, true}, {newer, nil}] do
        Process.sleep(5)

        attach("work-antigravity",
          harness: "antigravity",
          push_kinds: @kinds,
          session: "antigravity:" <> @b,
          session_from: "call",
          session_agent: Map.put(process, "thread", @b),
          listen: listen
        )
      end

      refute Map.has_key?(mail_reply(@b), "listening")
      assert %{"listening" => false} = mail_reply(@b, older)
    end

    test "a server that did not say it at attach but called listen: its agy's conversations have the key" do
      a = conversation("work-antigravity", @a, nil, false)
      _b = conversation("work-antigravity", @b, nil, false)
      refute Map.has_key?(mail_reply(@b, @process), "listening")

      # as a client sends its kept listen again after a hub restart
      _ref = tool(a, "listen", %{})
      assert eventually(fn -> mail_reply(@a, @process)["listening"] == true end)

      # the call proves the tool for the whole agy: another conversation of it is told
      assert %{"listening" => false} = mail_reply(@b, @process)
      assert heard(stop(@b)) == listen_line()

      # another agy is not
      other = %{"pid" => 4_000_605, "started" => "Mon Jan  1 00:00:00 2001"}
      refute Map.has_key?(mail_reply(@b, other), "listening")
    end

    test "an agy the hub never heard of (its server not attached yet): no key" do
      unknown = %{"pid" => 4_000_602, "started" => "Mon Jan  1 00:00:00 2001"}
      reply = mail_reply(@b, unknown)
      assert reply["type"] == "mail"
      refute Map.has_key?(reply, "listening")
    end

    test "a hub without listen (no `listening` in its reply): nothing" do
      dir =
        Path.join(System.tmp_dir!(), "agyh-#{System.pid()}-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "hub.sock")

      {:ok, l} =
        :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, packet: :line, active: false])

      on_exit(fn -> :gen_tcp.close(l) end)

      spawn_link(fn ->
        with {:ok, c} <- :gen_tcp.accept(l, 5_000),
             {:ok, _line} <- :gen_tcp.recv(c, 0, 5_000) do
          :gen_tcp.send(c, ~s({"type":"mail","new":false,"mark":"0123456789abcdef"}\n))
          :gen_tcp.close(c)
        end
      end)

      assert AntigravityHook.respond(path, stop(@a), fn -> nil end, listen: true) == %{}
    end

    test "a Stop with mail asks for inbox then listen, without continuing the next Stop" do
      caller = attach("peer-caller")
      a = conversation("work-antigravity", @a)
      ask!(caller, "work-antigravity")

      assert heard(stop(@a)) == %{
               "decision" => "continue",
               "reason" =>
                 AntigravityHook.line() <>
                   " When your work for now is done and nothing else is running, call the hub's listen tool once as your last step."
             }

      {mail, false} = call_tool(a, "inbox", %{})
      assert mail =~ "PEER-TEXT"
      assert heard(stop(@a, %{"continuationActive" => true})) == %{}
      assert heard(stop(@a)) == listen_line()
    end

    test "a subagent's own mail and a folder with listening off get just the mail line" do
      peer = attach("peer-caller")
      _a = conversation("work-antigravity", @a)
      child = conversation("work-antigravity", @child, @a)
      id = ask!(child, "peer-caller")
      {_, false} = call_tool(peer, "answer", %{"call_id" => id, "text" => "done"})
      assert heard(stop(@child, %{"rootConversationId" => @a})) == continued()

      off(["/work"])
      ask!(peer, "work-antigravity")
      assert heard(stop(@a)) == continued()
    end

    test "hub listen off for the agent's folder (or above it), or HUB_LISTEN=off: nothing" do
      _a = conversation("work-antigravity", @a)
      off(["/elsewhere"])
      assert heard(stop(@a)) == listen_line()

      off(["/"])
      assert heard(stop(@a)) == %{}
      off(["/work"])
      assert heard(stop(@a)) == %{}
      # no cwd: the first workspace
      assert heard(stop(@a, %{"cwd" => ""})) == %{}
      # no folder at all: off when the list has any folder
      assert heard(stop(@a, %{"cwd" => "", "workspacePaths" => []})) == %{}

      off([])
      assert heard(stop(@a, %{"cwd" => "", "workspacePaths" => []})) == listen_line()

      System.put_env("HUB_LISTEN", "off")
      on_exit(fn -> System.delete_env("HUB_LISTEN") end)
      assert heard(stop(@a)) == %{}
    end

    test "as Antigravity runs it: hub listen off for another folder leaves the agent's folder on",
         %{tmp_dir: tmp} do
      _a = conversation("work-antigravity", @a)
      off(["/elsewhere"])
      file = Path.join(tmp, "stop.json")
      File.write!(file, JSON.encode!(stop(@a)))

      run = fn ->
        System.cmd(
          "/bin/sh",
          [
            "-c",
            ~s(exec elixir "$0" --socket "$1" antigravity-hook --listen < "$2"),
            @client,
            socket(),
            file
          ],
          stderr_to_stdout: true
        )
      end

      assert {out, 0} = run.()
      assert JSON.decode!(out) == listen_line()

      off(["/work"])
      assert {"{}\n", 0} = run.()
    end

    test "a list that cannot be trusted: nothing" do
      _a = conversation("work-antigravity", @a)
      off(["/elsewhere"])
      File.chmod!(Path.join([Path.dirname(socket()), "hub", "listen-off", "folders"]), 0o622)
      assert heard(stop(@a)) == %{}
    end

    test "the hub down: nothing (a listen now would only fail)" do
      gone =
        Path.join(
          System.tmp_dir!(),
          "no-hub-#{System.pid()}-#{System.unique_integer([:positive])}.sock"
        )

      assert AntigravityHook.respond(gone, stop(@a), fn -> nil end, listen: true) == %{}
    end
  end

  describe "a conversation that never attached, under an agy whose MCP server holds the name" do
    defp holder(name, process) do
      attach(name,
        harness: "antigravity",
        push_kinds: @kinds,
        session_agent: process,
        holder: true
      )
    end

    test "told of a request to the name; not under another agy; a child not at all" do
      caller = attach("peer-caller")
      _held = holder("work-antigravity", @process)
      ask!(caller, "work-antigravity")
      settled = fn -> eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end) end
      settled.()

      other = %{"pid" => 4_000_601, "started" => "Mon Jan  1 00:00:00 2001"}
      assert AntigravityHook.respond(socket(), pre(@b), fn -> other end) == %{}
      assert AntigravityHook.respond(socket(), pre(@a), fn -> @process end) == reminded()
      assert AntigravityHook.respond(socket(), pre(@a), fn -> @process end) == %{}

      # a child never states its process (nor runs ps)
      child = pre(@child, %{"rootConversationId" => @a})
      assert AntigravityHook.respond(socket(), child, fn -> flunk("a child ran ps") end) == %{}

      # no ps (nil): the number's question alone, which knows no name for it
      assert AntigravityHook.respond(socket(), pre(@b), fn -> nil end) == %{}
    end

    test "its agy is found by ps on its own ancestors, through the shells between", %{
      tmp_dir: tmp
    } do
      agy = Path.join(tmp, "agy")
      File.ln_s!(System.find_executable("perl"), agy)

      # agy -> sh -> sh (prints its pid, then waits)
      script =
        ~s|my $p = fork(); if ($p == 0) { exec("/bin/sh", "-c", "/bin/sh -c 'echo \\$\\$; sleep 30; true'; true") } waitpid($p, 0);|

      port =
        Port.open({:spawn_executable, agy}, [
          :binary,
          :exit_status,
          {:line, 100},
          args: ["-e", script]
        ])

      {:os_pid, agy_pid} = Port.info(port, :os_pid)

      inner =
        receive do
          {^port, {:data, {:eol, line}}} -> String.to_integer(line)
        after
          10_000 -> flunk("no pid")
        end

      on_exit(fn ->
        System.cmd("/bin/kill", ["-9", "#{agy_pid}", "#{inner}"], stderr_to_stdout: true)
      end)

      {lstart, 0} =
        System.cmd("/bin/ps", ["-o", "lstart=", "-p", "#{agy_pid}"],
          env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
        )

      started = lstart |> String.split() |> Enum.join(" ")
      assert AntigravityHook.agy(inner) == %{"pid" => agy_pid, "started" => started}
      # this test's own VM has no agy above it
      assert AntigravityHook.agy() == nil
    end
  end

  describe "says nothing" do
    test "for another event, or a conversation id that is not one" do
      caller = attach("peer-caller")
      _a = conversation("work-antigravity", @a)
      ask!(caller, "work-antigravity")

      for event <- ["SessionStart", "PreToolUse", "PostToolUse", "PostInvocation", nil],
          do: assert(hook(input(event, @a)) == %{}, inspect(event))

      for id <- [nil, "", "../" <> @a, "not-an-id", 7],
          do: assert(hook(pre(id)) == %{}, inspect(id))

      assert hook(%{}) == %{}
      refute File.exists?(dir())
    end

    test "when the hub is down, at once", %{tmp_dir: tmp} do
      gone = Path.join(tmp, "hub.sock")
      {us, out} = :timer.tc(fn -> AntigravityHook.respond(gone, pre(@a)) end)
      assert out == %{}
      assert us < 2_500_000
      refute File.exists?(AntigravityHook.dir(gone))
    end
  end

  describe "the marks it keeps" do
    test "one 0600 file per conversation, the mark only; a week-old one goes at the next write" do
      caller = attach("peer-caller")
      _a = conversation("work-antigravity", @a)
      ask!(caller, "work-antigravity")

      File.mkdir_p!(dir())
      File.chmod!(dir(), 0o700)
      old = Path.join(dir(), @b)
      File.write!(old, ~s({"version":1,"mark":"0000000000000000"}))
      File.touch!(old, System.os_time(:second) - 8 * 24 * 3600)
      left = Path.join(dir(), @b <> "~tmp")
      File.write!(left, "")
      File.touch!(left, System.os_time(:second) - 120)

      assert hook(pre(@a)) == reminded()
      path = Path.join(dir(), @a)
      assert {:ok, %File.Stat{mode: mode}} = File.stat(path)
      assert Bitwise.band(mode, 0o777) == 0o600
      assert %{"version" => 1, "mark" => mark} = JSON.decode!(File.read!(path))
      assert mark =~ ~r/\A[0-9a-f]{16}\z/
      refute File.read!(path) =~ @typed
      refute File.exists?(old)
      refute File.exists?(left)
    end

    # A write looks at 200 of the folder's files, a random 200 when there are more: with 450
    # week-old marks, the first write leaves at most about 250, the second at most about 50,
    # the third looks at all of them.
    test "past 200 marks, the week-old ones are all gone within three writes" do
      caller = attach("peer-caller")
      _a = conversation("work-antigravity", @a)

      File.mkdir_p!(dir())
      File.chmod!(dir(), 0o700)
      week_ago = System.os_time(:second) - 8 * 24 * 3600

      for _ <- 1..450 do
        path = Path.join(dir(), conversation_id())
        File.write!(path, ~s({"version":1,"mark":"0000000000000000"}))
        File.touch!(path, week_ago)
      end

      for _ <- 1..3 do
        ask!(caller, "work-antigravity")
        assert hook(pre(@a)) == reminded()
      end

      assert File.ls!(dir()) == [@a]
    end
  end

  describe "HubCli.some/2 (the prunes' share of a folder)" do
    test "all of a list no longer than n; else n of its entries, each once" do
      assert HubCli.some([], 200) == []
      assert HubCli.some(~w(a b c), 3) == ~w(a b c)

      list = Enum.to_list(1..450)
      some = HubCli.some(list, 200)
      assert length(some) == 200 and length(Enum.uniq(some)) == 200
      assert some -- list == []
    end
  end

  describe "the hub's own socket only" do
    test "a socket that is not the hub's (here a link to it): nothing asked, nothing said" do
      caller = attach("peer-caller")
      _a = conversation("work-antigravity", @a)
      ask!(caller, "work-antigravity")

      link = "/tmp/agh-#{System.unique_integer([:positive])}.sock"
      File.ln_s!(socket(), link)
      on_exit(fn -> File.rm(link) end)

      assert AntigravityHook.respond(link, pre(@a)) == %{}
      assert AntigravityHook.respond(link, stop(@a), fn -> nil end, listen: true) == %{}
      # the hub's own socket: the line, so the mail was waiting all along
      assert hook(pre(@a)) == reminded()
    end
  end

  # a conversation id of the form Antigravity's have
  defp conversation_id do
    <<a::32, b::16, c::12, d::14, e::48, _::14>> = :crypto.strong_rand_bytes(17)

    :io_lib.format("~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b", [a, b, c, 0x8000 + d, e])
    |> IO.iodata_to_binary()
  end

  test "the client as Antigravity runs it: one JSON object on stdout, exit 0, never what the user typed",
       %{tmp_dir: tmp} do
    caller = attach("peer-caller")
    _a = conversation("work-antigravity", @a)
    ask!(caller, "work-antigravity")

    run = fn sock, stdin ->
      file = Path.join(tmp, "in-#{System.unique_integer([:positive])}.json")
      File.write!(file, stdin)

      System.cmd(
        "/bin/sh",
        ["-c", ~s(exec elixir "$0" --socket "$1" antigravity-hook < "$2"), @client, sock, file],
        stderr_to_stdout: true
      )
    end

    {out, 0} = run.(socket(), JSON.encode!(pre(@a)))
    assert JSON.decode!(out) == reminded()
    refute out =~ @typed

    {out, 0} = run.(socket(), JSON.encode!(pre(@a)))
    assert out == "{}\n"

    # the hub down, or input that is not a hook's
    {out, 0} = run.(Path.join(tmp, "gone.sock"), JSON.encode!(stop(@b)))
    assert out == "{}\n"
    {out, 0} = run.(socket(), "not json " <> @typed)
    assert out == "{}\n"
  end

  # Antigravity ends while its hook runs: nobody reads the hook's stdout any more. `true` is that
  # reader, gone before the client writes; the alarm ends a client that would stay (code 142).
  @tag timeout: 3 * child_wait_ms()
  test "the client ends when Antigravity has closed its stdout", %{tmp_dir: tmp} do
    file = Path.join(tmp, "in.json")
    File.write!(file, JSON.encode!(stop(@b)))
    code = Path.join(tmp, "code")

    script =
      ~s({ sleep 1; perl -e 'alarm shift; exec @ARGV' "$4" elixir "$0" --socket "$1" ) <>
        ~s(antigravity-hook < "$2" 2>/dev/null; echo $? > "$3"; } | true)

    gone = Path.join(tmp, "gone.sock")
    seconds = "#{div(child_wait_ms(), 1_000)}"
    System.cmd("/bin/sh", ["-c", script, @client, gone, file, code, seconds])
    assert File.read!(code) == "0\n"
  end
end
