defmodule Hub.BlockLookupTest do
  # A Rex pane's block id (REX_BLOCK, `block:01a2b10c-…`) as a key to find a session's hub
  # name, in the client (priv/hub/client/people.exs: HubBlock; names.exs: HubName.plan/3;
  # hub.exs: HubCli.attach_plan/5, `agents --block`; mcp.exs: the `agents` tool's `block`).
  # A session's own MCP server sends its pane's block at attach; `agents` lists it as the
  # session's `block`; the look-up runs on that JSON; a `block:` target of `ask` or `say` is
  # refused with the name, nothing sent. The hub's side is in agents_sessions_test.exs.
  #
  # The plan's checks run in this VM with a made-up process chain; the CLI and the MCP server
  # run as the real script against the test hub, named with --as and no REX_BLOCK (so they send
  # no block: the sessions with one are attached by hand, as their MCP servers would).
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import ExUnit.CaptureIO

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined,
            [HubBlock, HubCli, HubName, HubMcp, HubMcpRouted, RexActivity, AgentList]}

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  # nothing from the session that runs the tests: its name, pane, socket or harness ids
  @clean for(
           k <-
             ~w(HUB_NAME REX_BLOCK REX_SESSION REX_SERVER HUB_SOCKET HUB_HOME
                   CLAUDE_CODE_SESSION_ID CLAUDECODE CODEX_THREAD_ID HUB_HEADLESS_TURN
                   GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR),
           do: {k, nil}
         ) ++ [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  @b1 "block:01a2b10c-0000-7000-8000-0000000b10c1"
  @b2 "block:01a2ffff-0000-7000-8000-0000000b10c1"
  @start "Mon Jan  1 00:00:00 2001"

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  defp env(name, value) do
    old = System.get_env(name)
    on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
    if value, do: System.put_env(name, value), else: System.delete_env(name)
  end

  # a session's MCP server from a Rex pane: a numbered connection that sent `block`
  defp session(name, number, pid, block) do
    attach(name,
      harness: "claude",
      session: number,
      session_from: "hook",
      session_agent: %{"pid" => pid, "started" => @start},
      block: block
    )
  end

  defp calls, do: Hub.repo().aggregate(Hub.Call, :count)

  describe "the plan (HubName.plan/3): only a session's own MCP server takes the block" do
    @claude {100, "claude", "Sat Nov 21 03:00:00 2026", "claude"}
    @codex {200, "codex", "Sat Nov 21 03:00:00 2026", "codex"}
    @zsh {4000, "zsh", "x", "-zsh"}
    @rex {1, "rex", "x", "/Applications/Rex.app/Contents/MacOS/rex"}
    @server {4242, "codex", "Sat Nov 21 03:00:00 2026",
             "/x/packages/app-server-daemon/codex app-server --listen unix:// --managed-daemon"}

    setup %{tmp_dir: tmp} do
      # nothing real from a pane or session this runs in: its name, harness ids, Amp thread
      for {k, v} <- @clean, do: env(k, v)

      for k <-
            ~w(AMP_CURRENT_THREAD_ID AGENT_THREAD_ID AMP_RUNNER_SUPERVISOR_PID HUB_AMP_THREAD TMUX STY ZELLIJ),
          do: env(k, nil)

      # no rex-agents names file: the pane gives no name, the block stays
      env("REX_AGENTS_STATE", tmp)
      env("REX_BLOCK", @b1)
      :ok
    end

    defp plan(explicit, mode, opts),
      do: with_io(:stderr, fn -> HubName.plan(explicit, mode, opts) end) |> elem(0)

    test "its own MCP server: with HUB_NAME, or named from its folder" do
      assert plan({"cx", "env"}, :mcp, chain: {:ok, [@claude, @zsh, @rex]}, harness: "claude") ==
               %{name: "cx", source: "env", agent: nil, block: @b1}

      assert %{source: "folder", block: @b1} =
               plan(nil, :mcp, chain: {:ok, [@codex, @zsh, @rex]}, harness: "codex")

      # ps failed: HUB_NAME is used as before, and nothing tells it is nested
      assert %{name: "cx", block: @b1} = plan({"cx", "env"}, :mcp, chain: :error)
    end

    test "--as: the block under HUB_NAME's rule, the chain read only in a Rex pane" do
      assert plan({"typed", "as"}, :mcp, chain: {:ok, [@claude, @zsh, @rex]}) ==
               %{name: "typed", source: "as", agent: nil, block: @b1}

      nested =
        {:ok,
         [{300, "codex", "x", "codex exec hi"}, {299, "zsh", "x", "zsh -c x"}, @claude, @rex]}

      assert plan({"typed", "as"}, :mcp, chain: nested, harness: "codex") ==
               %{name: "typed", source: "as", agent: nil}

      # under Codex's shared app server --as keeps its name and sends no block
      assert plan({"typed", "as"}, :mcp, chain: {:ok, [@server, @zsh]}, harness: "codex") ==
               %{name: "typed", source: "as", agent: nil}

      # outside a Rex pane: nothing to send (and no chain read)
      env("REX_BLOCK", nil)

      assert plan({"typed", "as"}, :mcp, chain: {:ok, [@claude, @zsh, @rex]}) ==
               %{name: "typed", source: "as", agent: nil}
    end

    test "none under a terminal multiplexer: its panes keep the block of another pane" do
      tmux = {:ok, [@claude, @zsh, {500, "tmux", "x", "tmux"}]}
      server = {:ok, [@claude, @zsh, {500, "tmux: server", "x", "tmux"}]}
      screen = {:ok, [@claude, @zsh, {501, "/usr/bin/screen", "x", "screen"}]}
      versioned = {:ok, [@claude, @zsh, {501, "screen-4.0.3", "x", "screen"}]}
      zellij = {:ok, [@claude, @zsh, {502, "zellij", "x", "zellij"}]}
      plain = {:ok, [@claude, @zsh, @rex]}

      # a program whose name only starts with one is not one
      for comm <- ~w(screencapture tmuxinator zellij-helper) do
        chain = {:ok, [@claude, @zsh, {503, comm, "x", comm}, @rex]}
        assert %{block: @b1} = plan(nil, :mcp, chain: chain, harness: "claude")
      end

      # ps failed: --as keeps its name and sends the block, as HUB_NAME does
      assert plan({"typed", "as"}, :mcp, chain: :error) ==
               %{name: "typed", source: "as", agent: nil, block: @b1}

      for chain <- [tmux, server, screen, versioned, zellij] do
        refute Map.has_key?(plan({"cx", "env"}, :mcp, chain: chain, harness: "claude"), :block)
        refute Map.has_key?(plan({"typed", "as"}, :mcp, chain: chain), :block)
        refute Map.has_key?(plan(nil, :mcp, chain: chain, harness: "claude"), :block)
      end

      # the server moved out of the chain (started detached): its variable tells
      for var <- ~w(TMUX STY ZELLIJ) do
        env(var, "/private/tmp/tmux-501/default,123,0")
        refute Map.has_key?(plan({"cx", "env"}, :mcp, chain: plain, harness: "claude"), :block)
        refute Map.has_key?(plan(nil, :mcp, chain: plain, harness: "claude"), :block)
        env(var, nil)
      end

      assert %{block: @b1} = plan(nil, :mcp, chain: plain, harness: "claude")
      refute HubName.multiplexed?(plain, %{})
      assert HubName.multiplexed?(:error, %{"TMUX" => "x"})
      refute HubName.multiplexed?(:error, %{"TMUX" => ""})
    end

    test "none inside another agent, under Codex's shared app server, or for the CLI" do
      nested =
        {:ok,
         [{300, "codex", "x", "codex exec hi"}, {299, "zsh", "x", "zsh -c x"}, @claude, @rex]}

      refute Map.has_key?(plan({"cx", "env"}, :mcp, chain: nested, harness: "codex"), :block)
      assert %{nested: _} = p = plan(nil, :mcp, chain: nested, harness: "codex")
      refute Map.has_key?(p, :block)

      shared = {:ok, [@server, @zsh]}

      assert %{shared: 4242} =
               p = plan({"cx", "env"}, :mcp, chain: shared, harness: "codex", started: "x")

      refute Map.has_key?(p, :block)
      assert %{shared: 4242} = p = plan(nil, :mcp, chain: shared, harness: "codex", started: "x")
      refute Map.has_key?(p, :block)

      refute Map.has_key?(plan({"cx", "env"}, :cli, chain: {:ok, [@claude, @zsh]}), :block)
      refute Map.has_key?(plan(nil, :cli, chain: {:ok, [@zsh, @claude, @zsh]}), :block)
    end

    test "none for the Amp desktop app's MCP server, shared by the folder's threads" do
      runner =
        {
          85617,
          "amp",
          "Sat Nov 21 03:00:00 2026",
          "~/.amp/bin/amp --no-tui --no-serve-cwd --output-format json --runner-id r-1 --desktop d-1"
        }

      app = {85101, "Amp", "Sat Nov 21 03:00:00 2026", "/Applications/Amp.app/Contents/MacOS/Amp"}
      chain = {:ok, [{1, "beam.smp", "x", "x"}, runner, app]}

      assert %{desktop: true} = p = plan(nil, :mcp, chain: chain, harness: "amp")
      refute Map.has_key?(p, :block)
    end

    test "only a well-formed REX_BLOCK: one printable line of at most 100 bytes" do
      chain = {:ok, [@claude, @zsh, @rex]}
      hundred = "block:" <> String.duplicate("a", 94)
      env("REX_BLOCK", hundred)
      assert %{block: ^hundred} = plan({"cx", "env"}, :mcp, chain: chain)

      for bad <- [hundred <> "a", "block:a\nb", "block:\u202Ea", " ", ""] do
        env("REX_BLOCK", bad)
        refute Map.has_key?(plan({"cx", "env"}, :mcp, chain: chain), :block), inspect(bad)
      end

      env("REX_BLOCK", nil)
      refute Map.has_key?(plan({"cx", "env"}, :mcp, chain: chain), :block)
    end

    test "the attach sends it, but not for a child session (an Antigravity subagent's)" do
      plan = %{name: "cx", source: "env", agent: nil, block: @b1}
      assert HubCli.pane_block(plan, nil) == @b1
      assert HubCli.pane_block(plan, %{}) == @b1

      assert HubCli.pane_block(plan, %{session: "antigravity:a1", session_root: "antigravity:a1"}) ==
               @b1

      assert HubCli.pane_block(plan, %{session: "antigravity:c2", session_root: "antigravity:a1"}) ==
               nil

      assert HubCli.pane_block(%{plan | block: nil}, %{}) == nil
    end

    test "the attach message: the block for a root conversation, none for a child's" do
      socket = Hub.Socket.socket_path()
      root = "0aaaaaaa-0000-4000-8000-000000000001"
      kid = "0aaaaaaa-0000-4000-8000-000000000002"
      agy = %{pid: 4_400_500, started: @start}

      for {name, number} <- [
            {"bl-root", HubMcpRouted.number(agy, root, root)},
            {"bl-kid", HubMcpRouted.number(agy, kid, root)}
          ] do
        {:ok, sock} =
          :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :line, active: false])

        on_exit(fn -> :gen_tcp.close(sock) end)
        plan = %{name: name, source: "as", agent: nil, block: @b1}

        assert {:ok, ^name, _} =
                 HubCli.attach_plan(
                   sock,
                   socket,
                   plan,
                   %{harness: "antigravity", number: number, quiet: true},
                   nil
                 )
      end

      block = fn name -> for {_pid, v} <- Registry.lookup(Hub.Presence, name), do: v[:block] end
      assert block.("bl-root") == [@b1]
      assert block.("bl-kid") == [nil]
    end
  end

  describe "HubBlock" do
    defp directory(endpoints),
      do: JSON.encode!(%{"endpoints" => endpoints, "left_out" => %{"count" => 3}})

    defp ep(name, sessions),
      do: %{"name" => name, "kind" => "session", "online" => true, "sessions" => sessions}

    defp s(number, block \\ nil),
      do:
        Map.reject(
          %{"session" => number, "short" => String.slice(number, -4, 4), "block" => block},
          &is_nil(elem(&1, 1))
        )

    test "activity checks the root's owner and returns only known state, kind and reason", %{
      tmp_dir: tmp
    } do
      rex = Path.join(tmp, "rex")
      log = Path.join(tmp, "reads")

      File.write!(rex, """
      #!/bin/sh
      [ "$4" != do ] || exit 1
      echo "$*" >> '#{log}'
      if [ "$8" = com.superlogical.terminal.process ]; then printf '%s' "$PROCESS"; exit; fi
      printf '%s' "$RESULT"
      """)

      File.chmod!(rex, 0o700)
      env("PATH", tmp)
      env("REX_SERVER", "unix:///tmp/stand-in")
      env("HUB_REX_ACTIVITY_MS", "4000")
      pane = Map.put(s("claude:x-1111", @b1), "harness", "claude")
      text = directory([ep("here", [pane]), ep("there@elsewhere", [%{pane | "block" => @b2}])])
      owner = %{"name" => "private", "pid" => 123}
      env("PROCESS", JSON.encode!(%{foreground: owner}))

      record = %{
        "effective_app" => "claude-code",
        "owner" => owner,
        "state" => "blocked",
        "kind" => "question",
        "msg" => "private"
      }

      env("RESULT", JSON.encode!(%{records: [record]}))
      result = RexActivity.add(text)
      assert AgentList.text(result) =~ "blocked:question"
      refute result =~ "private"
      assert [read, process] = File.read!(log) |> String.split("\n", trim: true)

      assert read =~
               "--autostart=false --timeout 250ms api call -s #{@b1} com.superlogical.terminal.program_status"

      assert process =~ "api call -s #{@b1} com.superlogical.terminal.process"

      root = %{"app" => "claude", "state" => "done", "owner" => owner}
      task = %{"id" => "task", "app" => "claude-code", "state" => "working"}
      blocked = Map.put(record, "id", "task/step")
      other = %{"app" => "amp", "state" => "blocked"}

      for {records, expected} <- [
            {[root, task], %{"state" => "working"}},
            {[root, task, blocked], %{"state" => "blocked", "kind" => "question"}},
            {[root, %{task | "state" => "error"}], %{"state" => "done"}},
            {[root, Map.put(other, "id", "unrelated")], %{"state" => "done"}},
            {[record, task], %{"state" => "blocked", "kind" => "question"}}
          ] do
        System.put_env("RESULT", JSON.encode!(%{records: records}))
        result = JSON.decode!(RexActivity.add(text))

        assert get_in(result, ["endpoints", Access.at(0), "sessions", Access.at(0), "activity"]) ==
                 expected
      end

      for {bad, reason} <- [
            {[], "no_record"},
            {[task], "no_record"},
            {[other, task], "app_mismatch"},
            {[root, other], "several_roots"},
            {[record, record], "several_roots"},
            {[Map.delete(record, "owner")], "stale_owner"},
            {[%{root | "owner" => %{owner | "name" => "old"}}, blocked], "stale_owner"},
            {[%{root | "owner" => %{owner | "pid" => 456}}, task], "stale_owner"},
            {[%{record | "effective_app" => "amp"}], "app_mismatch"},
            {[%{record | "state" => "private"}], "read_error"},
            {"bad", "read_error"}
          ] do
        System.put_env("RESULT", if(is_list(bad), do: JSON.encode!(%{records: bad}), else: bad))
        json = RexActivity.add(text)

        assert get_in(JSON.decode!(json), [
                 "endpoints",
                 Access.at(0),
                 "sessions",
                 Access.at(0),
                 "activity"
               ]) ==
                 %{"state" => "unknown", "reason" => reason}

        refute AgentList.text(json) =~ reason
        refute json =~ "private"
      end

      System.put_env("RESULT", JSON.encode!(%{records: [record]}))
      System.put_env("PROCESS", JSON.encode!(%{child: owner, foreground: nil}))
      assert RexActivity.add(text) =~ "stale_owner"

      before = File.read!(log)
      assert RexActivity.add(directory([ep("a", [pane]), ep("b", [pane])])) =~ "shared_pane"
      env("REX_SERVER", "tcp://elsewhere")
      assert RexActivity.add(text) =~ "no_rex"
      assert File.read!(log) == before

      # under a local Rex whose `rex` this client does not find: that reason, in the table too
      env("REX_SERVER", "unix:///tmp/stand-in")
      env("PATH", Path.join(tmp, "none"))
      json = RexActivity.add(text)
      assert json =~ ~s("reason":"rex_not_on_path")
      assert AgentList.text(json) =~ "activity unknown: `rex` is not on PATH here"
    end

    test "a compact listing loses each block, and a harness that is the name's, once read" do
      env("REX_SERVER", nil)
      pane = Map.put(s("claude:x-1111", @b1), "harness", "claude")
      other = Map.put(s("amp:x-2222", @b2), "harness", "amp")
      entry = Map.put(ep("a", [pane, other]), "harness", "claude")
      text = directory([entry])
      compact = text |> JSON.decode!() |> Map.put("compact", true) |> JSON.encode!()

      assert [%{"sessions" => [a, b]}] = JSON.decode!(RexActivity.add(compact))["endpoints"]
      refute Map.has_key?(a, "block") or Map.has_key?(a, "harness")
      assert a["activity"]["reason"] == "no_rex"
      assert b["harness"] == "amp"

      assert [%{"sessions" => [a, _]}] = JSON.decode!(RexActivity.add(text))["endpoints"]
      assert %{"block" => @b1, "harness" => "claude"} = a
    end

    test "the table's last lines name a misleading name and one session under two names" do
      twin = fn name, other, last ->
        Map.merge(ep(name, [s("claude:t-1111", nil)]), %{
          "same_session_as" => [other],
          "active_last" => last,
          "online" => true
        })
      end

      wrong = Map.put(twin.("x-amp", "x-claude", true), "misnamed", "says amp, is claude")
      out = AgentList.text(directory([twin.("x-claude", "x-amp", false), wrong]))
      assert out =~ "! x-amp: the name says amp, is claude"
      assert out =~ "! x-amp and x-claude are one session; x-amp was active last"
      assert length(String.split(out, "are one session")) == 2
    end

    test "activity batches only named local panes and retries only missing reads",
         %{
           tmp_dir: tmp
         } do
      rex = Path.join(tmp, "rex")
      log = Path.join(tmp, "reads")

      File.write!(rex, """
      #!/bin/sh
      if [ "$4" = do ]; then
        [ "$1 $2 $3 $5 $6 $8" = '--autostart=false --timeout 250ms --json -e --args' ] || exit 1
        echo "$9" >> '#{log}'
        printf '%s' "$BATCH"
      else
        echo "$7 $8" >> '#{log}'
        echo '{"records":[]}'
      fi
      """)

      File.chmod!(rex, 0o700)
      env("PATH", tmp)
      env("REX_SERVER", "unix:///tmp/stand-in")
      env("HUB_REX_ACTIVITY_MS", "4000")
      pane = fn b -> Map.put(s("amp:x-1111", b), "harness", "amp") end
      shared = pane.(String.replace(@b1, "b10c1", "b10c3"))

      text =
        directory([
          ep("a", [pane.(@b1), pane.(@b2)]),
          ep("b", [shared, shared, pane.("block:bad")]),
          ep("remote@host", [pane.(String.replace(@b1, "b10c1", "b10c4"))]),
          ep("", [pane.(String.replace(@b1, "b10c1", "b10c5"))])
        ])

      root = %{app: "amp", state: "done", current: true, msg: "private"}
      task = %{app: "amp", state: "blocked", kind: "auth", id: true, current: false}
      env("BATCH", JSON.encode!(%{@b1 => [root, task], @b2 => [%{root | current: false}]}))
      result = RexActivity.add(text)
      refute result =~ "private"
      assert [a, b, remote, unnamed] = JSON.decode!(result)["endpoints"]

      assert Enum.map(a["sessions"], & &1["activity"]) == [
               %{"state" => "blocked", "kind" => "auth"},
               %{"state" => "unknown", "reason" => "stale_owner"}
             ]

      assert Enum.map(b["sessions"], & &1["activity"]["reason"]) ==
               ~w(shared_pane shared_pane no_pane)

      for e <- [remote, unnamed], do: refute(Map.has_key?(hd(e["sessions"]), "activity"))
      assert %{"ids" => ids} = JSON.decode!(File.read!(log))
      assert Enum.sort(ids) == [@b1, @b2]

      File.write!(log, "")
      System.put_env("BATCH", JSON.encode!(%{@b1 => "no_record"}))
      [a | _] = JSON.decode!(RexActivity.add(text))["endpoints"]
      assert Enum.map(a["sessions"], & &1["activity"]["reason"]) == ~w(no_record no_record)

      assert [_, "#{@b2} com.superlogical.terminal.program_status"] =
               String.split(File.read!(log), "\n", trim: true)
    end

    test "activity ends the batch and individual helpers at the shared deadline", %{tmp_dir: tmp} do
      rex = Path.join(tmp, "rex")
      log = Path.join(tmp, "helpers")

      File.write!(rex, """
      #!/bin/sh
      if [ "$4" = do ]; then
        [ "$SLOW_READ" = batch ] || exit 1
        read=batch
      else
        read=${8##*.}
      fi
      echo "$read $$" >> '#{log}'
      if [ "$7" = "#{@b1}" ] && [ "$read" = program_status ]; then
        echo '{"records":[{"app":"amp","state":"idle"}]}'
        exit 0
      fi
      echo private >&2
      exec /bin/sleep 10
      """)

      File.chmod!(rex, 0o700)
      env("PATH", tmp)
      env("REX_SERVER", "unix:///tmp/stand-in")
      env("HUB_REX_ACTIVITY_MS", "1000")
      panes = for b <- [@b1, @b2], do: Map.put(s("amp:x-1111", b), "harness", "amp")
      text = directory([ep("a", panes)])

      for {slow, allowed} <- [
            {"batch", ["batch"]},
            {"individual", ~w(program_status program_status process)}
          ] do
        File.write!(log, "")
        env("SLOW_READ", slow)
        json = RexActivity.add(text)
        refute json =~ "private"
        [a] = JSON.decode!(json)["endpoints"]
        assert Enum.map(a["sessions"], & &1["activity"]["reason"]) == ~w(timeout timeout)
        refute AgentList.text(json) =~ "timeout"

        helpers = File.read!(log) |> String.split("\n", trim: true) |> Enum.map(&String.split/1)

        # A slow program_status can spend the remaining budget before process starts.
        # Check every helper that started, without requiring the next one to start.
        assert helpers != []
        assert Enum.map(helpers, &hd/1) -- allowed == []

        for [_, pid] <- helpers do
          assert {_, 1} = System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true)
        end
      end
    end

    test "an id matches a session's block it starts, without `block:` on either, in any case" do
      text =
        directory([
          ep("a", [s("claude:x-1111", @b1), s("claude:x-2222")]),
          ep("b", [s("claude:x-3333", @b2)]),
          ep("c", [s("claude:x-4444")]),
          %{"name" => "d", "kind" => "session", "online" => false}
        ])

      # the whole id, without `block:`, in capitals: only that session of `a`
      for id <- [@b1, String.replace_prefix(@b1, "block:", ""), String.upcase(@b1)] do
        assert {:ok, only, ["a"]} = HubBlock.only(text, id)
        json = JSON.decode!(only)
        assert [%{"name" => "a", "sessions" => [%{"block" => @b1}]}] = json["endpoints"]
        # every name was looked at: no count of names left out
        refute Map.has_key?(json, "left_out")
      end

      # the start both share: both names
      assert {:ok, _, ["a", "b"]} = HubBlock.only(text, "block:01a2")
      # spaces after `block:` (or around the id) are not part of it
      assert {:ok, _, ["a", "b"]} = HubBlock.only(text, "block: 01a2 ")
      assert {:ok, _, ["a"]} = HubBlock.only(text, " BLOCK:  01A2B10C")
      assert HubBlock.id_error("block: 01a") =~ "at least 4 characters"

      assert {:none, "no session is attached from block 0badf00d"} =
               HubBlock.only(text, "block:0badf00d-1")

      assert HubBlock.only("not json", @b1) == :error
    end

    test "an id needs 4 characters after `block:`; the short form is its first 8 hex digits" do
      assert HubBlock.id_error("block:01a2") == nil
      assert HubBlock.id_error("01a2") == nil
      assert HubBlock.id_error("block:01a") =~ "at least 4 characters"
      assert HubBlock.id_error(" block: ") =~ "at least 4 characters"
      assert HubBlock.id_error(5) =~ "a string"

      assert HubBlock.short(@b1) == "01a2b10c"
      assert HubBlock.short("BLOCK:01A2") == "01a2"
    end

    test "a `block:` target is refused with the name that holds it now, or that none does" do
      text =
        directory([
          ep("work-a-claude", [s("claude:x-1111", @b1)]),
          ep("other", [s("claude:x-2222", @b2)])
        ])

      assert HubBlock.targets("ask", %{"to" => @b1}) == [@b1]
      assert HubBlock.targets("say", %{"to" => ["x", "Block:01a2"]}) == ["Block:01a2"]
      assert HubBlock.targets("ask", %{"to" => "work-a-claude"}) == []
      assert HubBlock.targets("note", %{"to" => @b1}) == []

      assert HubBlock.refusal(text, [@b1]) == "block 01a2b10c is work-a-claude now: use that name"

      assert HubBlock.refusal(text, ["block:01a2"]) ==
               "block 01a2 is work-a-claude, other now: use one of those names"

      assert HubBlock.refusal(text, ["block:0badf00d"]) ==
               "no session is attached from block 0badf00d"

      assert HubBlock.refusal(text, ["block:01"]) =~
               "block:01 is a Rex block, not a hub name, and a block id needs at least 4 characters"
    end

    test "whoami gets this client's block, when it has one" do
      text = ~s({"name":"cx","source":"env"})
      assert HubBlock.whoami(text, nil) == text

      assert JSON.decode!(HubBlock.whoami(text, @b1)) == %{
               "name" => "cx",
               "source" => "env",
               "block" => @b1
             }

      assert HubBlock.whoami("no json", @b1) == "no json"
    end
  end

  describe "the CLI" do
    defp hub(args) do
      System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path() | args],
        env: @clean,
        stderr_to_stdout: true
      )
    end

    test "agents --block: only the names with a session from that pane; none, one line and exit 1" do
      session("pane-a", "claude:aaaa-1111", 4_400_001, @b1)
      session("pane-b", "claude:bbbb-2222", 4_400_002, @b2)
      session("pane-c", "claude:cccc-3333", 4_400_003, nil)

      # piped: the JSON, kept to that session
      {out, 0} = hub(["--as", "bl-me", "agents", "--block", @b1])

      assert [
               %{
                 "name" => "pane-a",
                 "sessions" => [%{"block" => @b1, "activity" => %{"state" => "unknown"}}]
               }
             ] =
               JSON.decode!(out)["endpoints"]

      {out, 0} = hub(["--as", "bl-me", "agents", "--block", "01A2"])
      names = Enum.map(JSON.decode!(out)["endpoints"], & &1["name"])
      assert Enum.sort(names) == ["pane-a", "pane-b"]

      assert {"no session is attached from block 0badf00d\n", 1} =
               hub(["--as", "bl-me", "agents", "--block", "block:0badf00d"])

      # a command line it cannot run: exit 2, nothing asked
      {out, 2} = hub(["--as", "bl-me", "agents", "--block", "block:01"])
      assert out =~ "a block id needs at least 4 characters"
      {out, 2} = hub(["--as", "bl-me", "inbox", "--block", @b1])
      assert out =~ "--block is an option of agents only"
    end

    test "ask and say to a block send nothing and name the session that holds it: exit 1" do
      session("pane-a", "claude:aaaa-1111", 4_400_001, @b1)
      before = calls()

      {out, 1} = hub(["--as", "bl-me", "ask", @b1, "hello"])
      assert out == "hub: block 01a2b10c is pane-a now: use that name\n"

      {out, 1} = hub(["--as", "bl-me", "say", "pane-a,block:0badf00d", "hello"])
      assert out == "hub: no session is attached from block 0badf00d\n"

      assert calls() == before
      # the look-up registers nothing: the asker's name is not taken
      refute Hub.repo().get_by(Hub.Endpoint, name: "bl-me")
    end
  end

  describe "the MCP server" do
    defp mcp_port(name) do
      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", name, "--socket", Hub.Socket.socket_path()],
          env: Enum.map(@clean, fn {k, v} -> {~c"#{k}", if(v, do: ~c"#{v}", else: false)} end)
        ])

      on_exit(fn -> if Port.info(port), do: Port.close(port) end)

      assert %{"result" => %{"instructions" => instructions}} =
               rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})

      assert instructions =~ HubMcp.pick_block()
      port
    end

    defp rpc(port, id, method, params) do
      Port.command(
        port,
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
          "\n"
      )

      await_rpc(port, id)
    end

    defp await_rpc(port, id) do
      receive do
        {^port, {:data, {:eol, line}}} ->
          case JSON.decode(line) do
            {:ok, %{"id" => ^id} = msg} -> msg
            _ -> await_rpc(port, id)
          end
      after
        child_wait_ms() -> flunk("no answer #{id} from the MCP server")
      end
    end

    defp call(port, id, tool, args) do
      %{"result" => %{"content" => [%{"text" => text}]} = r} =
        rpc(port, id, "tools/call", %{"name" => tool, "arguments" => args})

      {text, r["isError"] == true}
    end

    test "agents with `block` filters; ask to a block is refused with the name, nothing sent" do
      session("pane-a", "claude:aaaa-1111", 4_400_001, @b1)
      session("pane-b", "claude:bbbb-2222", 4_400_002, nil)
      port = mcp_port("bl-mcp")
      before = calls()

      {text, false} = call(port, 2, "agents", %{"block" => "01a2b10c"})

      assert [
               %{
                 "name" => "pane-a",
                 "sessions" => [%{"block" => @b1, "activity" => %{"state" => "unknown"}}]
               }
             ] =
               JSON.decode!(text)["endpoints"]

      assert {"no session is attached from block 0badf00d", false} =
               call(port, 3, "agents", %{"block" => "block:0badf00d"})

      {text, true} = call(port, 4, "agents", %{"block" => "01"})
      assert text =~ "at least 4 characters"

      assert {"block 01a2b10c is pane-a now: use that name", true} =
               call(port, 5, "ask", %{"to" => @b1, "request" => "hi"})

      {text, true} =
        call(port, 6, "ask", %{"to" => ["pane-b", "block:0badf00d"], "request" => "hi"})

      assert text == "no session is attached from block 0badf00d"
      assert calls() == before

      # the tool lists the parameter; a plain agents still lists everyone
      assert %{"result" => %{"tools" => tools}} = rpc(port, 7, "tools/list", %{})
      agents = Enum.find(tools, &(&1["name"] == "agents"))
      assert agents["inputSchema"]["properties"]["block"]["type"] == "string"
      {text, false} = call(port, 8, "agents", %{})
      assert Enum.any?(JSON.decode!(text)["endpoints"], &(&1["name"] == "pane-b"))
    end
  end
end
