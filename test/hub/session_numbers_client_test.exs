defmodule Hub.SessionNumbersClientTest do
  # The client's side of session numbers (priv/hub/client/names.exs), its pure parts called in this
  # VM: the script's modules are compiled here once, without its last line (which runs the
  # CLI), as Hub.CodexPushTest does.
  use ExUnit.Case, async: false

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [CodexHook, HubCli, HubHeld, HubListen, HubName, HubProcs]}
  @moduletag :tmp_dir

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @main "01a1f000-0000-7000-8000-00000000c0d0"
  @sub "01a1f000-0000-7000-8000-00000000c0d1"

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup %{tmp_dir: dir} do
    %{sock: Path.join(dir, "hub.sock"), me: String.to_integer(System.pid())}
  end

  defp start_of(pid) do
    {out, 0} =
      System.cmd("/bin/ps", ["-o", "lstart=", "-p", to_string(pid)],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    out |> String.split() |> Enum.join(" ")
  end

  defp codex_chain(pid),
    do: {:ok, [{pid + 1, "zsh", "x", "zsh"}, {pid, "codex", start_of(pid), "codex"}]}

  defp hook(event, thread) do
    %{"session_id" => thread, "hook_event_name" => event}
    |> Map.merge(if event == "SessionStart", do: %{"source" => "startup"}, else: %{})
  end

  describe "the Codex hook file (CodexHook): the number is the latest prompt's thread" do
    test "a SessionStart (a sub-agent's first message) names the thread and keeps the number",
         %{sock: sock, me: me} do
      agent = %{pid: me, started: start_of(me)}

      # the session's start, then its first prompt
      :ok = CodexHook.record(sock, hook("SessionStart", @main), codex_chain(me), %{})
      assert %{thread: @main, prompt_thread: nil} = CodexHook.read(sock, agent)
      :ok = CodexHook.record(sock, hook("UserPromptSubmit", @main), codex_chain(me), %{})
      assert %{thread: @main, prompt_thread: @main} = CodexHook.read(sock, agent)

      # a sub-agent's thread starts under the same process: push names it, the number stays
      :ok = CodexHook.record(sock, hook("SessionStart", @sub), codex_chain(me), %{})
      assert %{thread: @sub, prompt_thread: @main} = CodexHook.read(sock, agent)

      # a prompt in the parent's turn carries the parent's thread
      :ok = CodexHook.record(sock, hook("UserPromptSubmit", @main), codex_chain(me), %{})
      assert %{thread: @main, prompt_thread: @main} = CodexHook.read(sock, agent)
    end

    test "a wrapper that stays the parent (op run, uv run) is looked past; a nested claude is not",
         %{me: me} do
      started = start_of(me)
      beam = {me + 3, "beam.smp", started, "beam.smp -- hub mcp"}
      codex = {me, "codex", started, "codex"}

      for wrapper <- ["op", "uv", "uvx"] do
        chain = [beam, {me + 2, wrapper, started, "#{wrapper} run -- hub mcp"}, codex]
        assert {:ok, %{pid: ^me}} = CodexHook.agent({:ok, chain})
      end

      # a `claude -p` between them is a program of its own: its number is never the parent's
      nested = [
        beam,
        {me + 2, "op", started, "op run"},
        {me + 1, "claude", started, "claude -p x"},
        codex
      ]

      assert {:skip, "claude (pid " <> _} = CodexHook.agent({:ok, nested})
    end

    # Every reader of the chain (`HubListen.own_session/0`, `WaitHook`'s session, `HubName.agent/3`
    # for the number's key, `CodexHook.agent/1`) finds the session with `HubProcs.launcher?/1`
    # alone: this checks that one test, and the walk of the two that return what they found.
    test "one launcher check for every reader: npm exec and npx are looked past, a nested Amp is not",
         %{me: me} do
      # the suite runs as a headless turn (test_helper.exs), which has no agent: not here
      old = System.get_env("HUB_HEADLESS_TURN")
      System.delete_env("HUB_HEADLESS_TURN")
      on_exit(fn -> if old, do: System.put_env("HUB_HEADLESS_TURN", old) end)

      started = start_of(me)
      beam = {me + 3, "beam.smp", started, "beam.smp -- hub mcp"}
      claude = {me, "claude", started, "claude"}
      shell = {1, "zsh", started, "-zsh"}

      # npm exec and npx as ps shows them: their own title, the arguments blanked
      npm = {me + 2, "npm exec", started, "npm exec    "}

      for wrapper <- ["op", "uv", "uvx", "npm exec"],
          do: assert(HubProcs.launcher?(wrapper), wrapper)

      refute HubProcs.launcher?("node")
      refute HubProcs.launcher?("npm")

      assert %{pid: ^me, harness: "claude"} =
               HubName.agent({:ok, [beam, npm, claude, shell]}, :mcp, agent_cwd: "/x")

      # an Amp (node) under npm exec is an agent of its own: the walk ends there
      amp = {me + 1, "node", started, "node /usr/lib/node_modules/@sourcegraph/amp/dist/main.js"}

      assert %{pid: pid, harness: "amp"} =
               HubName.agent({:ok, [beam, npm, amp, claude, shell]}, :mcp, agent_cwd: "/x")

      assert pid == me + 1

      codex = {me, "codex", started, "codex"}
      assert {:ok, %{pid: ^me}} = CodexHook.agent({:ok, [beam, npm, codex]})
    end

    test "a file of an older client, with no prompt thread, gives none", %{sock: sock, me: me} do
      dir = CodexHook.dir(sock)
      File.mkdir_p!(dir)
      path = Path.join(dir, to_string(me))

      :ok =
        CodexHook.put(
          path,
          JSON.encode!(%{
            "version" => 1,
            "pid" => me,
            "started" => start_of(me),
            "thread" => @main
          })
        )

      assert %{thread: @main, prompt_thread: nil} =
               CodexHook.read(sock, %{pid: me, started: start_of(me)})
    end
  end

  test "a name uses its own regular secret file, not a link to another entry", %{sock: sock} do
    assert {:ok, "fixture"} = HubCli.save_secret(sock, "first", "fixture")
    assert HubCli.read_secret(sock, "first") == "fixture"
    names = Path.join([Path.dirname(sock), "hub", "names"])
    File.ln_s!("first", Path.join(names, "second"))
    assert HubCli.read_secret(sock, "second") == nil
    assert {:error, _} = HubCli.save_secret(sock, nil, "fixture")
    assert Enum.sort(File.ls!(names)) == ["first", "second"]
  end

  describe "the held file (HubHeld): notices a listener could not print" do
    setup %{sock: sock} do
      File.mkdir_p!(HubHeld.dir(sock))
      File.chmod!(HubHeld.dir(sock), 0o700)
      :ok
    end

    test "not_running items and the previous-session line are kept for the next listener",
         %{sock: sock} do
      gone = %{"call_id" => 7, "to" => "callee", "status" => "delivered"}
      line = "answers owed to an ended session of this label: 3 (`status N`)"

      {:ok, _} = HubHeld.put(sock, "me", %{"not_running" => [gone]})
      {:ok, _} = HubHeld.put(sock, "me", %{"previous_session" => line})

      assert {box, [_, _]} = HubHeld.take(sock, "me")
      assert box["not_running"] == [gone]
      assert box["previous_session"] == line
    end

    test "each command the refusal notice names, the client has" do
      named = Regex.scan(~r/`([a-z][a-z-]*)((?: [^`]+)?)`/, Hub.answer_refused_text("3"))
      assert length(named) == 2

      for [quoted, cmd, args] <- named do
        assert cmd in HubCli.tool_names(), "#{quoted}: no MCP tool #{cmd}"

        assert HubCli.args_error([cmd | String.split(args)]) == nil,
               "#{quoted}: not a CLI command"
      end
    end

    test "a box with the previous-session line alone is kept, not dropped as empty", %{sock: sock} do
      line = "answers owed to an ended session of this label: 3 (`status N`)"
      {:ok, file} = HubHeld.put(sock, "me", %{"previous_session" => line})
      File.ln_s!(file, Path.join(HubHeld.dir(sock), "me~alias"))

      assert {%{"previous_session" => ^line}, [^file]} = HubHeld.take(sock, "me")
      assert File.exists?(file)
    end

    test "a file is claimed once read: renamed to the reader's session, so no other listener gets it",
         %{sock: sock, me: me} do
      session = %{"pid" => me, "started" => start_of(me)}
      box = %{"lines" => [%{"call_id" => 4, "from" => "far", "line" => "once"}]}
      {:ok, file} = HubHeld.put(sock, "me", box)

      assert {%{"lines" => [_]}, [claimed]} = HubHeld.take(sock, "me", session, "claude:s-r")
      refute File.exists?(file)
      own = "me@#{HubListen.key(session)}.#{HubHeld.tag("claude:s-r")}~"
      assert String.starts_with?(Path.basename(claimed), own)
      assert File.exists?(claimed)

      # another listener of the name before the first one printed and removed it: not its
      assert HubHeld.take(sock, "me") == nil

      assert HubHeld.take(sock, "me", %{"pid" => me, "started" => "elsewhere"}, "claude:s-o") ==
               nil

      # its own session's next listener still gets it
      assert {_, [^claimed]} = HubHeld.take(sock, "me", session, "claude:s-r")
    end

    test "a gone session's file under another number is set aside after a week; under this number it is taken",
         %{sock: sock, me: me} do
      dir = HubHeld.dir(sock)
      gone = "#{me}-00000000"

      ms = fn age ->
        (System.os_time(:millisecond) - age) |> Integer.to_string() |> String.pad_leading(15, "0")
      end

      week = 7 * 86_400_000

      box = fn n ->
        JSON.encode!(%{"answers" => [%{"call_id" => n, "from" => "far", "answer" => "a#{n}"}]})
      end

      old_other = "me@#{gone}.#{HubHeld.tag("claude:s-x")}~#{ms.(week + 60_000)}-old"
      new_other = "me@#{gone}.#{HubHeld.tag("claude:s-x")}~#{ms.(week - 60_000)}-new"
      old_mine = "me@#{gone}.#{HubHeld.tag("claude:s-m")}~#{ms.(week + 60_000)}-min"
      # a live session's (pid 1, launchd or init), however old: left to it
      live =
        "me@#{HubListen.key(1, start_of(1))}.#{HubHeld.tag("claude:s-x")}~#{ms.(week + 60_000)}-liv"

      for {f, n} <- [{old_other, 1}, {new_other, 2}, {old_mine, 3}, {live, 4}],
          do: File.write!(Path.join(dir, f), box.(n))

      session = %{"pid" => me, "started" => start_of(me)}

      assert {%{"answers" => [%{"call_id" => 3}]}, [_]} =
               HubHeld.take(sock, "me", session, "claude:s-m")

      refute File.exists?(Path.join(dir, old_other))
      assert File.exists?(Path.join([dir, "unshown", old_other]))
      assert File.exists?(Path.join(dir, new_other))
      assert File.exists?(Path.join(dir, live))
      # set aside with a fresh time: kept one week more in `unshown/`
      {:ok, %File.Stat{mtime: t}} =
        File.stat(Path.join([dir, "unshown", old_other]), time: :posix)

      assert t > System.os_time(:second) - 60
    end

    test "a kept box's wake_cap line survives the merge with a later box", %{sock: sock} do
      cap =
        "2 calls were held by this session's wake cap (30 wakes in a rolling hour) from 10:00 to 10:40 UTC"

      req = %{"call_id" => 9, "from" => "boss", "request" => "job"}
      {:ok, _} = HubHeld.put(sock, "me", %{"requests" => [req], "wake_cap" => cap})
      {:ok, _} = HubHeld.put(sock, "me", %{"not_running" => [%{"call_id" => 7}]})

      assert {box, [_, _]} = HubHeld.take(sock, "me")
      assert box["requests"] == [req]
      assert box["wake_cap"] == cap
    end
  end
end
