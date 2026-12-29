defmodule Hub.AntigravityClientTest do
  # Antigravity's CLI as a hub client (priv/hub/client/antigravity.exs: HubMcpRouted; priv/hub/client/names.exs: HubNumber, HubName).
  #
  # One MCP server per `agy` process serves every conversation of it, its subagents' too, and
  # each tool call names its conversation in `_meta`. So each conversation gets its own hub
  # connection and number (`antigravity:<id>`, from the call, keyed `PID@START#<id>`), under
  # the one name of the process. The `_meta` below is what the probe (script/antigravity-probe)
  # logged from `agy` 1.5.25: conversation, root and artifacts folder on every call, the parent
  # on a subagent's.
  #
  # `agy` is perl by that name, started apart from whatever runs these tests, as the Amp tests
  # start `amp`. No test starts the real program or reads the real home.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @compile {:no_warn_undefined, [HubMcp, HubMcpRouted, HubNumber, AntigravityHook]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  @moduletag :tmp_dir
  @moduletag timeout: 6 * child_wait_ms()

  @a "0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0"
  @b "1a2b3c4d-5e6f-4a0b-9c1d-2e3f4a5b6c7d"
  @child "9e8d7c6b-5a49-4382-a716-f5e4d3c2b1a0"

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup %{tmp_dir: dir} do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)

    File.mkdir_p!(Path.join(dir, "bin"))

    for name <- ~w(agy language_server opencode),
        do: File.ln_s!(System.find_executable("perl"), Path.join([dir, "bin", name]))

    File.mkdir_p!(Path.join(dir, "work-a"))
    # run by `agy` (perl): runs the rest as its child, with its stdin
    File.write!(Path.join(dir, "run.pl"), "exit(system(@ARGV) >> 8);\n")
    :ok
  end

  describe "what a tool call says" do
    test "a conversation id in either case is one number, by the one rule the hook uses too" do
      upper = String.upcase(@a)
      assert HubNumber.antigravity_id(upper) == @a
      assert HubNumber.antigravity_id(@a) == @a
      assert HubNumber.antigravity_id("not-a-uuid") == nil
      keys = HubMcpRouted.number(%{pid: 1, started: "x"}, upper, String.upcase(@child))
      assert keys.session == "antigravity:" <> @a
      assert keys.session_root == "antigravity:" <> @child
    end

    test "the server's instructions say what its name's plan says (an agy inside another agent)" do
      assert HubMcp.plan_text(%{name: nil, nested: {42, "claude"}}) =~
               "This session runs inside another agent (claude, pid 42)"

      assert HubMcp.plan_text(%{name: "x", source: "as", agent: nil}) == ""
    end

    test "its conversation and root, from the keys agy sends" do
      params = %{
        "name" => "whoami",
        "arguments" => %{},
        "_meta" => meta(@child, @a) |> Map.put("antigravity.google/parent_conversation_id", @a)
      }

      assert HubMcpRouted.conversation(params) == {@child, @a}
      assert HubMcpRouted.conversation(%{"name" => "whoami"}) == {nil, nil}
      assert HubMcpRouted.conversation(%{"_meta" => "not a map"}) == {nil, nil}
    end

    test "a conversation's number: from the call, keyed by agy and the conversation; a subagent's says its root" do
      agy = %{pid: 4242, started: "Mon Dec  7 10:00:00 2026"}

      assert HubMcpRouted.number(agy, @a, @a) == %{
               session: "antigravity:" <> @a,
               session_from: "call",
               session_agent: %{
                 "pid" => 4242,
                 "started" => "Mon Dec  7 10:00:00 2026",
                 "thread" => @a
               }
             }

      assert %{session: "antigravity:" <> @child, session_root: "antigravity:" <> @a} =
               HubMcpRouted.number(agy, @child, @a)

      # a root that is not an id says nothing
      refute Map.has_key?(HubMcpRouted.number(agy, @a, "../x"), :session_root)

      for bad <- [nil, "", "T-019abc12", "not-a-uuid", @a <> "0", "../" <> @a, 42],
          do: assert(HubMcpRouted.number(agy, bad, nil) == nil)
    end

    test "the process's own connection: keyed by agy, no number, marked as the holder" do
      assert HubMcpRouted.holder_keys(%{pid: 42, started: "Mon Dec  7 10:00:00 2026"}) ==
               %{
                 session_agent: %{"pid" => 42, "started" => "Mon Dec  7 10:00:00 2026"},
                 holder: true
               }

      # a server started with --listen says so; without, no key
      agy = %{pid: 42, started: "Mon Dec  7 10:00:00 2026"}

      assert HubMcpRouted.holder_keys(agy, true) ==
               Map.put(HubMcpRouted.holder_keys(agy), :listen, true)

      refute Map.has_key?(HubMcpRouted.holder_keys(agy, false), :listen)
    end

    test "the process connection's attach: \"listen\": true with --listen, no key without",
         ctx do
      for {extra, want} <- [{["--listen"], true}, {[], :none}] do
        path = stand_in_path()

        {:ok, l} =
          :gen_tcp.listen(0, [:binary, packet: :line, active: false, ifaddr: {:local, path}])

        argv =
          agy(ctx, [
            System.find_executable("elixir"),
            @client,
            "--socket",
            path,
            "mcp",
            "--harness",
            "antigravity" | extra
          ])

        {_, port} = detached(ctx, argv, [])
        initialize(port)
        # a tool call: the process connection attaches first
        send_rpc(port, 5, "tools/call", call("whoami", %{}, @a, @a))
        {:ok, s} = :gen_tcp.accept(l, child_wait_ms())
        attach = first_attach(s)
        assert attach["holder"] == true
        assert Map.get(attach, "listen", :none) == want
        :gen_tcp.close(s)
        :gen_tcp.close(l)
        Port.close(port)
      end
    end

    test "only under agy: the nearest program that is not a shell or launcher" do
      start = "Mon Dec  7 10:00:00 2026"

      assert HubMcpRouted.cli({:ok, [{10, "zsh", start, ""}, {9, "agy", start, "agy"}]}) ==
               {:ok, %{pid: 9, started: start}}

      assert {:no, why} =
               HubMcpRouted.cli(
                 {:ok, [{10, "language_server", start, ""}, {9, "Antigravity", start, ""}]}
               )

      assert why =~
               "the hub supports the Antigravity CLI (`agy`) only for now: this server runs under language_server"

      assert {:no, _} = HubMcpRouted.cli({:ok, [{10, "sh", start, ""}]})
      assert {:no, why} = HubMcpRouted.cli(:error)
      assert why =~ "(ps)"
    end
  end

  describe "the router's idle sweep" do
    # A conversation as the router sees it: a process that answers `{:idle?, from, ref}` as
    # told, or never.
    # `:never`: never answers; says when it was asked and when it was told to stay
    defp conv(:never) do
      test = self()

      spawn(fn ->
        receive do
          {:idle?, _from, ref} ->
            send(test, {:asked, self(), System.monotonic_time()})

            receive do
              {:stay, ^ref} -> send(test, {:stayed, self(), System.monotonic_time()})
            end

            Process.sleep(:infinity)
        end
      end)
    end

    # `:ends`: says idle and ends when told; `:lingers`: says idle, reports `:end` and lives on;
    # `false`: says it is not idle
    defp conv(answer) do
      test = self()

      spawn(fn ->
        receive do
          {:idle?, from, ref} ->
            send(from, {ref, answer != false})

            if answer == :lingers do
              receive do
                {:end, ^ref} -> send(test, {:told_end, self(), System.monotonic_time()})
              end
            end

            if answer != :ends, do: Process.sleep(:infinity)
        end
      end)
    end

    defp kill_on_exit(pids), do: on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)

    defp due(convs) do
      %{
        convs: convs,
        # monotonic time may be negative: "long ago" is relative to now
        used:
          Map.new(convs, fn {number, _} ->
            {number, System.monotonic_time(:millisecond) - 60_000}
          end),
        idle_ms: 10
      }
    end

    defp timed(fun) do
      t = System.monotonic_time(:millisecond)
      result = fun.()
      {result, System.monotonic_time(:millisecond) - t}
    end

    test "all due conversations are asked at once: two that never answer cost 500 ms, not 1 s" do
      convs = %{
        "n1" => conv(:never),
        "n2" => conv(:never),
        "n3" => conv(:ends),
        "n4" => conv(false)
      }

      # one not due: not asked
      n5 = conv(:never)
      kill_on_exit([n5 | Map.values(convs)])

      state =
        due(convs)
        |> put_in([:convs, "n5"], n5)
        |> put_in([:used, "n5"], System.monotonic_time(:millisecond) + 60_000)

      {after_sweep, ms} = timed(fn -> HubMcpRouted.sweep(state) end)
      # it waited for the answers (500 ms)
      assert ms >= 450, "the sweep took #{ms} ms"

      # n3 ended; the others stay, the asked ones with their time started again
      assert Enum.sort(Map.keys(after_sweep.convs)) == ~w(n1 n2 n4 n5)
      assert Enum.all?(~w(n1 n2 n4), &(after_sweep.used[&1] > state.used[&1]))
      assert after_sweep.used["n5"] == state.used["n5"]

      # the two that did not answer in time were told to stay; n5 was not asked
      n1 = convs["n1"]
      n2 = convs["n2"]
      assert_receive {:asked, ^n1, asked1}
      assert_receive {:asked, ^n2, asked2}
      assert_receive {:stayed, ^n1, stayed1}
      assert_receive {:stayed, ^n2, stayed2}
      # the two questions went out together: each was asked before either was told to stay
      # (one after the other, the second is asked only once the first's 500 ms are over)
      assert max(asked1, asked2) < min(stayed1, stayed2)
      refute Process.alive?(convs["n3"])
      # no answer, no DOWN and no monitor left behind for the router
      Process.sleep(50)
      assert {:messages, []} = Process.info(self(), :messages)
    end

    test "conversations told to end are waited for together, 2 s at most for all" do
      convs = %{"n1" => conv(:lingers), "n2" => conv(:lingers), "n3" => conv(:ends)}
      kill_on_exit(Map.values(convs))
      {after_sweep, ms} = timed(fn -> HubMcpRouted.sweep(due(convs)) end)
      # it waited for the ends (2 s), once
      assert ms >= 1_900, "the sweep took #{ms} ms"
      assert after_sweep.convs == %{} and after_sweep.used == %{}
      assert_received {:told_end, _, told1}
      assert_received {:told_end, _, told2}
      # both were told before the wait: one after the other, the second is told only once the
      # first's 2 s are over
      gap = System.convert_time_unit(abs(told1 - told2), :native, :millisecond)
      assert gap < 1_900, "the second was told #{gap} ms after the first"
      Process.sleep(50)
      assert {:messages, []} = Process.info(self(), :messages)
    end
  end

  describe "the MCP server under agy" do
    test "the process holds its name from the start: one connection, no number, not listening",
         ctx do
      {agy, port} = detached(ctx, agy(ctx, mcp()), [])

      assert %{"instructions" => instructions, "capabilities" => caps} = initialize(port)
      assert instructions =~ "Each conversation (and each subagent's) is a session of its own"
      refute Map.has_key?(caps, "experimental")
      assert %{"tools" => tools} = rpc(port, 2, "tools/list", %{})
      assert "whoami" in Enum.map(tools, & &1["name"])

      # before any tool call: the process's own connection, keyed by agy, with no number
      held!()
      assert connections() == ["work-a-antigravity"]

      # no session yet (with a hub that reads `holder`, not counted as unnumbered either)
      assert %{sessions: []} = Hub.Presence.sessions("work-a-antigravity")
      assert Hub.Presence.listening("work-a-antigravity") == "none"
      assert numbers() == []
      {:ok, started} = Hub.AgentProc.started_at(agy)
      assert [{_, v}] = Registry.lookup(Hub.Presence, "work-a-antigravity")
      # the hub keys it by the agy process, for the hook's question (it sends that process)
      assert v[:number_key] == "#{agy}@#{started}"

      # a conversation beside it: a number under the name, the process's connection unnumbered
      whoami(port, 10, @a, @a)

      assert %{sessions: [%{number: "antigravity:" <> @a, listening: "none"}]} =
               eventually(fn ->
                 s = Hub.Presence.sessions("work-a-antigravity")
                 s.sessions != [] and s
               end)

      Port.close(port)
    end

    test "a request to the name is stored before any conversation called the hub", ctx do
      {_, port} = detached(ctx, agy(ctx, mcp()), [])
      initialize(port)
      held!()

      demo = attach("demo")

      {reply, false} =
        call_tool(demo, "ask", %{"to" => "work-a-antigravity", "request" => "ping"})

      [_, id] = Regex.run(~r/call (\d+)/, reply)
      call = Hub.repo().get!(Hub.Call, String.to_integer(id))
      assert call.status in ~w(pending delivered)

      # the first conversation's inbox lists it
      text = tool_text(rpc(port, 30, "tools/call", call("inbox", %{}, @a, @a)))
      assert text =~ "ping"
      Port.close(port)
    end

    test "a given name: the process attaches first, its conversations with the secret it holds",
         ctx do
      {_, port} =
        detached(ctx, agy(ctx, hub(["--as", "agy-given", "mcp", "--harness", "antigravity"])), [])

      initialize(port)
      eventually(fn -> connections() == ["agy-given"] end, 1_500)

      a = whoami(port, 10, @a, @a)
      b = whoami(port, 11, @b, @b)
      assert a["name"] == "agy-given" and b["name"] == "agy-given"
      assert a["session"] == "antigravity:" <> @a
      assert b["session"] == "antigravity:" <> @b
      assert Enum.sort(connections()) == ["agy-given", "agy-given", "agy-given"]
      Port.close(port)
    end

    test "a hub that is down at the start: initialize and tools/list answer; a call says why",
         ctx do
      gone = Path.join(ctx.tmp_dir, "no-hub.sock")

      argv =
        agy(ctx, [
          System.find_executable("elixir"),
          @client,
          "--socket",
          gone,
          "mcp",
          "--harness",
          "antigravity"
        ])

      {_, port} = detached(ctx, argv, [])
      assert %{"instructions" => _} = initialize(port)
      assert %{"tools" => [_ | _]} = rpc(port, 2, "tools/list", %{})

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               rpc(port, 3, "tools/call", call("whoami", %{}, @a, @a))

      assert text =~ "the hub is not reachable at #{gone}"
      Port.close(port)
    end

    test "each conversation its own connection and number, one name; calls of two interleave",
         ctx do
      {agy, port} = detached(ctx, agy(ctx, mcp()), [])
      initialize(port)

      a = whoami(port, 10, @a, @a)
      b = whoami(port, 11, @b, @b)
      again = whoami(port, 12, @a, @a)

      assert %{"name" => "work-a-antigravity", "session" => "antigravity:" <> @a} = a
      assert %{"name" => "work-a-antigravity", "session" => "antigravity:" <> @b} = b
      assert again["session"] == "antigravity:" <> @a
      # not listening: nothing here takes a push
      assert a["listening"] == "none"

      # one connection per conversation and the process's own, all of the one name
      assert [_, _, _] =
               conns = eventually(fn -> length(connections()) == 3 and connections() end)

      assert Enum.all?(conns, &(&1 == "work-a-antigravity"))

      {:ok, started} = Hub.AgentProc.started_at(agy)

      keys =
        numbers!(2)
        |> Enum.map(fn {key, number, from, _} -> {key, number, from} end)
        |> Enum.sort()

      assert keys ==
               Enum.sort([
                 {"#{agy}@#{started}##{@a}", "antigravity:" <> @a, "call"},
                 {"#{agy}@#{started}##{@b}", "antigravity:" <> @b, "call"}
               ])

      Port.close(port)
    end

    test "a subagent's conversation is a number of its own under the same name", ctx do
      {_agy, port} = detached(ctx, agy(ctx, mcp()), [])
      initialize(port)

      parent = whoami(port, 10, @a, @a)
      child = whoami(port, 11, @child, @a, %{"antigravity.google/parent_conversation_id" => @a})

      assert child["name"] == parent["name"]
      assert child["session"] == "antigravity:" <> @child
      assert parent["session"] == "antigravity:" <> @a
      Port.close(port)
    end

    test "a call without a well-formed conversation id is refused and sends nothing", ctx do
      {_, port} = detached(ctx, agy(ctx, mcp()), [])
      initialize(port)

      for {id, params} <- [
            {20, %{"name" => "whoami", "arguments" => %{}}},
            {21, %{"name" => "whoami", "arguments" => %{}, "_meta" => meta("T-not-a-uuid", nil)}},
            {22, %{"name" => "whoami", "arguments" => %{}, "_meta" => %{"conversation_id" => @a}}}
          ] do
        assert %{"isError" => true, "content" => [%{"text" => text}]} =
                 rpc(port, id, "tools/call", params)

        assert text =~ "carries no Antigravity conversation id"
        assert text =~ "it was not sent"
      end

      # an unknown tool is answered as before, whatever its _meta
      assert %{"isError" => true, "content" => [%{"text" => "unknown tool nope"}]} =
               rpc(port, 23, "tools/call", %{
                 "name" => "nope",
                 "arguments" => %{},
                 "_meta" => meta(@a, @a)
               })

      # only the process's own connection: no conversation attached
      held!()
      assert connections() == ["work-a-antigravity"]
      assert numbers() == []
      Port.close(port)
    end

    test "a conversation with no call for a while is closed, not one whose inbox waits; a call opens it again",
         ctx do
      {_, port} = detached(ctx, agy(ctx, mcp()), [{"HUB_ANTIGRAVITY_IDLE_MS", "400"}])
      initialize(port)
      whoami(port, 10, @a, @a)

      # B waits in its inbox far longer than the idle limit
      Port.command(
        port,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 20,
          "method" => "tools/call",
          "params" => call("inbox", %{"wait_seconds" => 3}, @b, @b)
        }) <> "\n"
      )

      eventually(fn -> sessions() == ["antigravity:" <> @a, "antigravity:" <> @b] end)

      # A has had no call for longer than the limit: its connection ends, B's stays
      eventually(fn -> sessions() == ["antigravity:" <> @b] end, 100)
      assert Enum.sort(connections()) == ["work-a-antigravity", "work-a-antigravity"]

      # B's wait ends as it would have; then B is idle too, and only the process's own remains
      assert %{"isError" => false} = reply(port, 20)
      eventually(fn -> sessions() == [] end, 100)
      assert connections() == ["work-a-antigravity"]

      # A's next call opens it again, under the same number
      assert whoami(port, 30, @a, @a)["session"] == "antigravity:" <> @a
      assert sessions() == ["antigravity:" <> @a]
      Port.close(port)
    end

    test "a conversation's connection: refused with an old secret, it attaches with the new one; idle, it ends on the router's word" do
      # the name held with secret S; a conversation's connection started with another one
      # (read before a `--takeover` made S), then handed S as `HubMcpRouted` hands it on
      assert is_port(attach("agy-moved"))
      me = String.to_integer(System.pid())
      {:ok, started} = Hub.AgentProc.started_at(me)
      keys = HubMcpRouted.number(%{pid: me, started: started}, @a, @a)
      plan = %{name: "agy-moved", source: "as", agent: nil}

      opts = [
        harness: "antigravity",
        push: false,
        quiet: true,
        number: keys,
        secret: "not-the-secret"
      ]

      conv = spawn(fn -> HubMcp.serve(HubMcp.init(Hub.Socket.socket_path(), plan, opts)) end)
      on_exit(fn -> Process.exit(conv, :kill) end)

      # refused: only the holder's connection (its own retry would come after 30 s); the
      # server answers a message only once its start, the refused attach, is behind it (idle,
      # it then waits for the router's word: `:stay`)
      ref = make_ref()
      send(conv, {:idle?, self(), ref})
      assert_receive {^ref, true}, 5_000
      send(conv, {:stay, ref})
      assert connections() == ["agy-moved"]

      send(conv, {:secret, secret("agy-moved")})
      eventually(fn -> Enum.sort(connections()) == ["agy-moved", "agy-moved"] end)

      # idle: it ends only on the router's word; `:stay` (the router stopped waiting) keeps it
      ref = make_ref()
      send(conv, {:idle?, self(), ref})
      assert_receive {^ref, true}, 2_000
      send(conv, {:stay, ref})
      # handled in order: an answer to the next message means `:stay` did not end it
      ref = make_ref()
      send(conv, {:idle?, self(), ref})
      assert_receive {^ref, true}, 2_000
      send(conv, {:stay, ref})
      assert Process.alive?(conv)
      assert Enum.sort(connections()) == ["agy-moved", "agy-moved"]

      # a line waiting to be read: not idle, whatever is open
      ref = make_ref()
      :erlang.suspend_process(conv)
      send(conv, {:idle?, self(), ref})
      send(conv, {:stdin, ""})
      :erlang.resume_process(conv)
      assert_receive {^ref, false}, 2_000

      ref = make_ref()
      send(conv, {:idle?, self(), ref})
      assert_receive {^ref, true}, 2_000
      send(conv, {:end, ref})
      eventually(fn -> not Process.alive?(conv) and connections() == ["agy-moved"] end)
    end

    test "A's answer is not B's: each conversation's inbox has what was bound to it", ctx do
      demo = attach("demo")
      {_, port} = detached(ctx, agy(ctx, mcp()), [])
      initialize(port)

      asked =
        tool_text(
          rpc(port, 30, "tools/call", call("ask", %{"to" => "demo", "request" => "ping"}, @a, @a))
        )

      [_, id] = Regex.run(~r/call (\d+)/, asked)
      call = Hub.repo().get!(Hub.Call, String.to_integer(id))
      assert call.from_name == "work-a-antigravity"
      assert call.from_session == "antigravity:" <> @a

      {_, false} =
        call_tool(demo, "answer", %{"call_id" => String.to_integer(id), "text" => "pong"})

      b = tool_text(rpc(port, 31, "tools/call", call("inbox", %{}, @b, @b)))
      refute b =~ "pong"
      a = tool_text(rpc(port, 32, "tools/call", call("inbox", %{}, @a, @a)))
      assert a =~ "pong"
      Port.close(port)
    end
  end

  test "OpenCode's shared server requires the plugin stamp and isolates replies and idle reminders",
       ctx do
    demo = attach("demo")
    port = opencode(ctx)
    ask = %{"name" => "ask", "arguments" => %{"to" => "demo", "request" => "ping"}}
    assert %{"isError" => true} = refusal = rpc(port, 2, "tools/call", ask)
    assert tool_text(refusal) =~ "hub setup --opencode"
    assert tool_text(refusal) =~ "hub setup --remove-opencode"
    assert Hub.repo().aggregate(Hub.Call, :count) == 0

    stamped = fn p, id ->
      update_in(p["arguments"], &Map.merge(&1, %{"_hub_session" => id, "_hub_root" => id}))
    end

    result = rpc(port, 3, "tools/call", stamped.(ask, "ses_A"))
    assert result["isError"] == false, inspect(result)

    assert [%{id: id, from_name: "work-a-opencode", from_session: "opencode:ses_A"}] =
             Hub.repo().all(Hub.Call)

    assert Hub.Presence.listening("work-a-opencode") == "none"
    {_, false} = call_tool(demo, "answer", %{"call_id" => id, "text" => "pong"})
    inbox = %{"name" => "inbox", "arguments" => %{}}
    refute tool_text(rpc(port, 4, "tools/call", stamped.(inbox, "ses_B"))) =~ "pong"

    reminder = fn session, listen ->
      {_, cli} = detached(ctx, hub(["opencode-hook", session]), [{"HUB_LISTEN", listen}])
      {out, 0} = collect(cli)
      out
    end

    assert reminder.("ses_B", nil) == ""
    assert reminder.("ses_A", "off") == ""
    assert reminder.("ses_A", nil) =~ ~r/\A[0-9a-f]{16}\n\z/
    assert tool_text(rpc(port, 5, "tools/call", stamped.(inbox, "ses_A"))) =~ "pong"
    assert reminder.("ses_A", nil) == ""
    Port.close(port)
  end

  test "a dead MCP main process ends the runtime even while its host is alive", ctx do
    # Keep the script's evaluator alive independently of the server process.
    script = """
    main = spawn(fn -> Code.require_file(#{inspect(@client)}) end)
    Stream.interval(25) |> Enum.find(fn _ -> File.exists?("end-main") end)
    Process.exit(main, :kill)
    Process.sleep(:infinity)
    """

    [elixir, _stub | args] = mcp()
    {_, port} = detached(ctx, agy(ctx, [elixir, "-e", script, "--" | args]), [])
    initialize(port)
    assert await_child(fn -> Hub.Presence.online?("work-a-antigravity") end)
    File.touch!(Path.join(ctx.tmp_dir, "work-a/end-main"))
    assert_receive {^port, {:data, {:eol, "[hub-mcp] main process dead"}}}, child_wait_ms()
    assert_receive {^port, {:exit_status, status}}, child_wait_ms()
    assert detached_status(port, status) == 1
    assert await_child(fn -> not Hub.Presence.online?("work-a-antigravity") end)
  end

  test "MCP suppresses only the tty writer's duplicate broken-pipe report" do
    # A real broken pipe races the VM's halt. Emit both reports before exiting instead.
    script = ~S"""
    HubMcp.watch_main()
    for reason <- [:epipe, :eio] do
      :logger.error(~c"Writer crashed (~p)", [reason], %{mfa: {:user_drv, :handle_info, 2}})
    end
    Logger.flush()
    System.halt(0)
    """

    ebin = Path.join(Path.dirname(@client), "ebin")
    assert {out, 0} = System.cmd("elixir", ["-pa", ebin, "-e", script], stderr_to_stdout: true)
    assert out =~ "eio"
    refute out =~ "epipe"
  end

  test "a broken MCP stdout ends the runtime even with stdin still open", ctx do
    # No reader from the first reply on. Keep stderr on the test's port.
    broken = ~S"""
    pipe(my $reader, my $writer) or die;
    close $reader or die;
    open STDOUT, '>&', $writer or die;
    exec @ARGV or die;
    """

    argv = [System.find_executable("perl"), "-e", broken | hub(["mcp", "--as", "broken-test"])]
    {_, port} = detached(ctx, argv, [])
    send_rpc(port, 1, "initialize", %{"protocolVersion" => "2025-11-25"})
    assert {out, 1} = collect(port)
    assert out =~ "[hub-mcp] write failed"
    refute out =~ "Writer crashed"
    refute out =~ "Failed to write log message"
  end

  test "MCP EOF bounds a pending port flush even with the stdout reader still open", ctx do
    # Queue output on a separate fd port, so the main loop reaches EOF instead of
    # blocking in a synchronous write. The parent holds the pipe without draining it.
    parent = ~S"""
    open STDIN, '<', '/dev/null' or die;
    my $pid = open(my $reader, '-|', @ARGV) or die;
    waitpid($pid, 0) == $pid or die;
    exit($? >> 8);
    """

    script = """
    p = Port.open({:fd, 0, 1}, [:out, :binary])
    true = Port.command(p, :binary.copy("x", 8_000_000))
    {:queue_size, n} = Port.info(p, :queue_size)
    true = n > 0
    IO.puts(:stderr, "queued")
    Code.require_file(#{inspect(@client)})
    """

    for {host, [elixir, _stub | args]} <- [
          {System.find_executable("perl"), hub(["mcp", "--as", "flush-test"])},
          {Path.join(ctx.tmp_dir, "bin/agy"), mcp()}
        ] do
      argv = [host, "-e", parent, elixir, "-e", script, "--" | args]
      {_, port} = detached(ctx, argv, [])
      assert_receive {^port, {:data, {:eol, "queued"}}}, child_wait_ms()
      # OTP's exit code when the runtime interrupts a flush.
      assert {_, 255} = collect(port)
    end
  end

  test "the listener exits when OpenCode is killed without disposing the plugin", ctx do
    # Keep the test's group leader alive: detached_port otherwise sends TERM to
    # the whole group on exit, hiding any helper that missed EOF on its pipe.
    supervisor = ~S'system(@ARGV); die unless ($? & 127) == 9; $|=1; print "killed\n"; <STDIN>;'

    plugin = ~S"""
    my $pid = open(my $pipe, '|-', @ARGV) or die;
    select($pipe); $|=1; print "watch ses_A\n";
    select(STDOUT); $|=1; print "$pid\n";
    <STDIN>;
    kill 'KILL', $$;
    """

    argv = [
      System.find_executable("perl"),
      "-e",
      supervisor,
      Path.join(ctx.tmp_dir, "bin/opencode"),
      "-e",
      plugin | hub(["opencode-listen"])
    ]

    {_, port} = detached(ctx, argv, [{"HUB_LISTEN", nil}])
    assert_receive {^port, {:data, {:eol, pid}}}, child_wait_ms()
    assert pid =~ ~r/^\d+$/
    assert await_child(fn -> Hub.Presence.listening("work-a-opencode") == "waiting" end)
    Port.command(port, "kill\n")
    assert_receive {^port, {:data, {:eol, "killed"}}}, child_wait_ms()

    assert await_child(fn ->
             elem(System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true), 1) != 0
           end)

    assert eventually(fn -> Hub.Presence.listening("work-a-opencode") == "none" end)
    Port.close(port)
  end

  test "OpenCode waits only for idle roots, with no name-only wake beside a busy sibling", ctx do
    demo = attach("demo")
    name = "work-a-opencode"
    a = "opencode:ses_A"
    b = "opencode:ses_B"

    argv = [
      Path.join(ctx.tmp_dir, "bin/opencode"),
      Path.join(ctx.tmp_dir, "run.pl") | hub(["opencode-listen"])
    ]

    {_, off} = detached(ctx, argv, [{"HUB_LISTEN", "off"}])
    assert collect(off) == {"", 0}
    {_, port} = detached(ctx, argv, [{"HUB_LISTEN", nil}])
    assert_receive {^port, {:data, {:eol, "on"}}}, child_wait_ms()
    Port.command(port, "pause ses_A\nwatch ses_B\n")
    assert await_attach(fn -> Hub.Presence.listening_in(name, b) == "waiting" end)
    assert Hub.Presence.listening_in(name, a) == "none"
    assert Hub.Presence.listening(name) == "none"
    {_, false} = call_tool(demo, "ask", %{"to" => name, "request" => "unbound"})
    {_, false} = call_tool(demo, "ask", %{"to" => name, "session" => a, "request" => "for A"})
    Port.command(port, "watch ses_A\n")
    assert_receive {^port, {:data, {:eol, "ready ses_A"}}}, child_wait_ms()
    assert Hub.Numbers.woke(a) == []
    Port.command(port, "confirm ses_A\n")
    assert_receive {^port, {:data, {:eol, "wake ses_A"}}}, child_wait_ms()

    assert [%{to_session: nil}, %{to_session: ^a}] =
             Hub.repo().all(Hub.Call) |> Enum.sort_by(& &1.id)

    Port.command(port, "watch ses_A\n")
    assert eventually(fn -> Hub.Presence.listening_in(name, a) == "waiting" end)
    assert Hub.Presence.listening(name) == "none"
    refute_receive {^port, {:data, _}}, 100
    Port.command(port, "drop ses_B\n")
    assert eventually(fn -> Hub.Presence.listening(name) == "waiting" end)
    Port.command(port, "watch ses_A\n")
    assert_receive {^port, {:data, {:eol, "ready ses_A"}}}, child_wait_ms()
    Port.command(port, "confirm ses_A\n")
    assert_receive {^port, {:data, {:eol, "wake ses_A"}}}, child_wait_ms()
    assert Enum.all?(Hub.repo().all(Hub.Call), &(&1.to_session == a and &1.status == "pending"))

    Port.command(port, "watch ses_A\n")
    assert eventually(fn -> Hub.Presence.listening(name) == "waiting" end)
    {_, disable} = detached(ctx, hub(["listen", "off"]), [])
    assert {_, 0} = collect(disable)

    try do
      assert_receive {^port, {:data, {:eol, "off"}}}, child_wait_ms()
      assert eventually(fn -> Hub.Presence.listening(name) == "none" end)
    after
      {_, enable} = detached(ctx, hub(["listen", "on"]), [])
      assert {_, 0} = collect(enable)
    end

    assert {"", 0} = collect(port)
  end

  test "OpenCode's filled-in optional arguments open one plain call and keep real follow-ups",
       ctx do
    attach("demo")
    port = opencode(ctx)

    args = %{
      "to" => "demo",
      "request" => "ping",
      "session" => "",
      "parent_call_id" => 0,
      "re" => 0,
      "replaces" => 0,
      "deadline_s" => 86_400,
      "wait_seconds" => 0
    }

    oc_tool(port, "ask", args)

    assert [%{id: id, parent_call_id: nil, re_call_id: nil, to_session: nil, to_name: "demo"}] =
             Hub.repo().all(Hub.Call)

    status = oc_tool(port, "status", %{"call_id" => 0, "overdue_minutes" => 0})
    assert %{"open_calls" => [%{"call_id" => ^id}]} = JSON.decode!(status)
    oc_tool(port, "note", %{"call_id" => id, "text" => "one more thing"})

    follow = %{
      args
      | "to" => "",
        "re" => id,
        "replaces" => "",
        "parent_call_id" => nil,
        "deadline_s" => 0
    }

    error = oc_tool(port, "ask", %{follow | "session" => "ses_B"}, true)
    assert error =~ "Leave out session"
    assert Hub.repo().aggregate(Hub.Call, :count) == 1
    oc_tool(port, "ask", %{follow | "session" => nil})

    assert [%{re_call_id: ^id, to_name: "demo"}] =
             Hub.repo().all(Hub.Call) |> Enum.reject(&(&1.id == id))

    oc_tool(port, "cancel", %{"call_id" => id})
    assert Hub.repo().get!(Hub.Call, id).status == "cancelled"
    Port.close(port)
  end

  test "OpenCode's server negotiates the protocol version and answers lines it cannot read",
       ctx do
    port = opencode(ctx)

    assert %{"protocolVersion" => "2025-11-25"} =
             rpc(port, 2, "initialize", %{"protocolVersion" => "2026-07-28"})

    send_rpc(port, 3, "tools/call", [])

    receive do
      {^port, {:data, {_, line}}} ->
        assert %{"id" => 3, "error" => %{"code" => -32602}} = JSON.decode!(line)
    after
      child_wait_ms() -> flunk("no reply to 3")
    end

    Port.command(port, "not json\n")

    receive do
      {^port, {:data, {_, line}}} ->
        assert %{"id" => nil, "error" => %{"code" => -32700}} = JSON.decode!(line)
    after
      child_wait_ms() -> flunk("no reply to a line that is not JSON")
    end

    assert %{} = rpc(port, 4, "ping", %{})
    Port.close(port)
  end

  test "OpenCode's other tools accept defaults without losing a zero cursor or required IDs",
       ctx do
    demo = attach("demo")
    port = opencode(ctx)
    assert oc_tool(port, "whoami", %{}) =~ "work-a-opencode"
    assert oc_tool(port, "agents", %{"block" => "", "all" => false}) =~ "demo"
    {_, false} = call_tool(demo, "ask", %{"to" => "work-a-opencode", "request" => "ping"})
    inbox = oc_tool(port, "inbox", %{"wait_seconds" => 0})
    assert %{"requests" => [%{"call_id" => id}]} = JSON.decode!(inbox)
    oc_tool(port, "hold", %{"call_id" => id, "text" => "Proceed?"})
    oc_tool(port, "progress", %{"call_id" => id, "text" => "checking"})
    oc_tool(port, "answer", %{"call_id" => id, "text" => "pong", "status" => ""})
    assert Hub.repo().get!(Hub.Call, id).status == "answered"
    oc_tool(port, "cancel", %{"call_id" => 0}, true)

    for text <- ~w(first second),
        do: oc_tool(port, "post", %{"channel" => "#demo", "text" => text})

    read = fn last ->
      oc_tool(port, "channel", %{"channel" => "#demo", "after" => 0, "last" => last})
      |> String.split("\n")
      |> List.last()
      |> JSON.decode!()
      |> Map.fetch!("posts")
      |> Enum.map(& &1["text"])
    end

    assert read.(0) == ~w(first second)
    assert read.(1) == ["first"]
    Port.close(port)
  end

  describe "listening (--listen)" do
    test "listen is offered only with --listen; never to a subagent's conversation", ctx do
      {_, port} = detached(ctx, agy(ctx, mcp()), [])
      refute initialize(port)["instructions"] =~ "Listening is on"
      %{"tools" => tools} = rpc(port, 2, "tools/list", %{})
      refute "listen" in Enum.map(tools, & &1["name"])

      assert tool_text(rpc(port, 3, "tools/call", call("listen", %{}, @a, @a))) ==
               "unknown tool listen"

      Port.close(port)

      {_, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [])
      assert initialize(port)["instructions"] =~ "Listening is on: when your work for now is done"
      %{"tools" => tools} = rpc(port, 2, "tools/list", %{})
      listen = Enum.find(tools, &(&1["name"] == "listen"))
      assert listen["inputSchema"] == %{"type" => "object", "properties" => %{}}
      assert listen["description"] =~ "does not return on a timer"

      result = rpc(port, 3, "tools/call", call("listen", %{}, @child, @a))
      assert result["isError"] == true
      assert tool_text(result) =~ "not a subagent's"
      Port.close(port)
    end
  end

  describe "the process connection stays attached (--listen)" do
    # The hook says "call listen" only to a conversation whose agy's own connection said
    # `"listen": true`, so that connection must come back by itself, with no tool call.
    test "no tool call, the hub restarted: attached again, and the hook's Stop line comes", ctx do
      {agy, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [])
      initialize(port)
      held!()
      agent = agent(agy)
      assert quiet_stop(agent) == listen_line()

      hub_down!()
      hub_up!()
      assert eventually(fn -> connections() == ["work-a-antigravity"] end, 300)
      # "listen": true sent again: the hook's line for a conversation that never made a call
      assert eventually(fn -> quiet_stop(agent) == listen_line() end)
      Port.close(port)
    end

    test "started while the hub is down: attached once it is up, with no tool call", ctx do
      hub_down!()
      {agy, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [])
      initialize(port)
      Process.sleep(500)
      assert connections() == []

      hub_up!()
      assert eventually(fn -> connections() == ["work-a-antigravity"] end, 300)
      assert eventually(fn -> quiet_stop(agent(agy)) == listen_line() end)
      Port.close(port)
    end

    test "without --listen: attached, and no line", ctx do
      {agy, port} = detached(ctx, agy(ctx, mcp()), [])
      initialize(port)
      held!()
      assert quiet_stop(agent(agy)) == %{}
      Port.close(port)
    end
  end

  describe "listen at the hub (--listen)" do
    test "a held second listen cancelled goes alone; the first cancelled hands its wait to the second",
         ctx do
      {_, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [])
      initialize(port)
      held!()
      number = "antigravity:" <> @a
      send_rpc(port, 10, "tools/call", call("listen", %{}, @a, @a))
      assert eventually(fn -> Hub.Presence.listening_for?(number) end)
      send_rpc(port, 11, "tools/call", call("listen", %{}, @a, @a))
      send_rpc(port, 12, "tools/call", call("listen", %{}, @a, @a))
      no_reply(port, 12, 200)
      [{conn, _}] = Hub.Presence.listens(number)

      cancel_rpc(port, 11)
      cancel_rpc(port, 10)
      no_reply(port, 10, 300)
      # still the one wait at the hub, now answered to 12
      assert [{^conn, _}] = Hub.Presence.listens(number)

      demo = attach("demo")
      {_, false} = call_tool(demo, "ask", %{"to" => "work-a-antigravity", "request" => "ping"})
      assert reply(port, 12)["isError"] == false
      no_reply(port, 11, 200)
      Port.close(port)
    end

    test "waits, one at a time; waits again over a lost hub connection; ends once at a request",
         ctx do
      # a rewait bound far shorter than the reconnect (2 s): a listen has no bound
      {_, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [{"HUB_REWAIT_MS", "1"}])
      initialize(port)
      held!()
      number = "antigravity:" <> @a

      send_rpc(port, 10, "tools/call", call("listen", %{}, @a, @a))
      assert eventually(fn -> Hub.Presence.listening_for?(number) end)

      # a second while it waits: held here with it (no second at the hub, no error now)
      send_rpc(port, 11, "tools/call", call("listen", %{}, @a, @a))
      no_reply(port, 11, 300)
      assert [{conn, _}] = Hub.Presence.listens(number)

      # the conversation's hub connection is lost (a restart): the listen waits again on the next
      GenServer.stop(conn, :normal)

      assert eventually(
               fn -> match?([{c, _}] when c != conn, Hub.Presence.listens(number)) end,
               300
             )

      # a peer's request: one result, not an error, saying to read inbox; nothing taken
      demo = attach("demo")
      {_, false} = call_tool(demo, "ask", %{"to" => "work-a-antigravity", "request" => "ping"})
      result = reply(port, 10)
      assert result["isError"] == false
      assert tool_text(result) =~ "inbox"
      refute tool_text(result) =~ "ping"
      assert reply(port, 11) == result
      assert eventually(fn -> not Hub.Presence.listening_for?(number) end)
      assert tool_text(rpc(port, 12, "tools/call", call("inbox", %{}, @a, @a))) =~ "ping"
      Port.close(port)
    end

    test "the idle sweep keeps a conversation whose listen waits", ctx do
      {_, port} =
        detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [
          {"HUB_ANTIGRAVITY_IDLE_MS", "200"},
          # far below the wait: a listen has no call limit
          {"HUB_CALL_MS", "200"}
        ])

      initialize(port)
      held!()
      number = "antigravity:" <> @a
      send_rpc(port, 10, "tools/call", call("listen", %{}, @a, @a))
      assert eventually(fn -> Hub.Presence.listening_for?(number) end)
      [{conn, _}] = Hub.Presence.listens(number)

      # several sweeps later: the same connection, still waiting
      Process.sleep(1_200)
      assert [{^conn, _}] = Hub.Presence.listens(number)
      Port.close(port)
    end

    test "a listen the client gives up ends at the hub", ctx do
      {_, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [])
      initialize(port)
      held!()
      number = "antigravity:" <> @a

      send_rpc(port, 10, "tools/call", call("listen", %{}, @a, @a))
      assert eventually(fn -> Hub.Presence.listening_for?(number) end)

      Port.command(
        port,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "method" => "notifications/cancelled",
          "params" => %{"requestId" => 10}
        }) <> "\n"
      )

      assert eventually(fn -> not Hub.Presence.listening_for?(number) end)
      # nothing reaches Antigravity for the cancelled id (MCP: no response to a cancelled call)
      no_reply(port, 10, 500)
      # and a new one may wait
      send_rpc(port, 11, "tools/call", call("listen", %{}, @a, @a))
      assert eventually(fn -> Hub.Presence.listening_for?(number) end)
      Port.close(port)
    end

    test "a hub restart while a listen waits: it waits again, and a second listen meanwhile is held with it; nothing comes back until something new",
         ctx do
      {_, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [])
      initialize(port)
      held!()
      number = "antigravity:" <> @a
      send_rpc(port, 10, "tools/call", call("listen", %{}, @a, @a))
      assert eventually(fn -> Hub.Presence.listening_for?(number) end)

      # the hub's listener goes away, and every connection with it
      hub_down!()
      assert eventually(fn -> not Hub.Presence.listening_for?(number) end)

      # meanwhile (the hook said to call it: `listening` read false): the same wait, held here
      send_rpc(port, 11, "tools/call", call("listen", %{}, @a, @a))
      no_reply(port, 10, 300)
      no_reply(port, 11, 300)

      hub_up!()
      assert eventually(fn -> Hub.Presence.listening_for?(number) end, 300)
      assert [{_, _}] = Hub.Presence.listens(number)

      demo = attach("demo")
      {_, false} = call_tool(demo, "ask", %{"to" => "work-a-antigravity", "request" => "ping"})
      # the first reply to each id is the wake, one result each, not an error
      for id <- [10, 11] do
        result = reply(port, id)
        assert result["isError"] == false
        assert tool_text(result) =~ "inbox"
      end

      Port.close(port)
    end

    test "the hub refuses the name (another session holds it): listen says not to call it again" do
      assert is_port(attach("agy-held"))
      me = String.to_integer(System.pid())
      {:ok, started} = Hub.AgentProc.started_at(me)
      keys = HubMcpRouted.number(%{pid: me, started: started}, @a, @a)
      plan = %{name: "agy-held", source: "as", agent: nil}

      opts = [
        harness: "antigravity",
        push: false,
        quiet: true,
        number: keys,
        secret: "not-the-secret",
        listen: true
      ]

      line =
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 5,
          "method" => "tools/call",
          "params" => call("listen", %{}, @a, @a)
        })

      # its output read from a device of its own
      {:ok, io} = StringIO.open("")
      parent = self()

      conv =
        spawn(fn ->
          Process.group_leader(self(), io)
          send(parent, :started)
          HubMcp.serve(HubMcp.init(Hub.Socket.socket_path(), plan, opts))
        end)

      on_exit(fn -> Process.exit(conv, :kill) end)
      assert_receive :started
      send(conv, {:stdin, line})
      out = fn -> io |> StringIO.contents() |> elem(1) end
      assert eventually(fn -> out.() =~ "\n" end)
      # refused: only the holder's connection
      assert connections() == ["agy-held"]

      assert [reply] = for(l <- String.split(out.(), "\n", trim: true), do: JSON.decode!(l))
      assert %{"id" => 5, "result" => %{"isError" => true} = result} = reply
      assert tool_text(result) =~ "refuses this agent's name"
      assert tool_text(result) =~ "Do not call listen again"
    end

    test "a listen made while the hub is away is kept and sent once it is back; nothing answered meanwhile",
         ctx do
      {_, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [])
      initialize(port)
      held!()
      number = "antigravity:" <> @a
      hub_down!()
      # the server has seen the hub go: a call says it cannot reach it
      assert rpc(port, 9, "tools/call", call("whoami", %{}, @a, @a))["isError"] == true

      send_rpc(port, 10, "tools/call", call("listen", %{}, @a, @a))
      no_reply(port, 10, 500)

      hub_up!()
      assert eventually(fn -> Hub.Presence.listening_for?(number) end, 300)
      demo = attach("demo")
      {_, false} = call_tool(demo, "ask", %{"to" => "work-a-antigravity", "request" => "ping"})
      result = reply(port, 10)
      assert result["isError"] == false
      assert tool_text(result) =~ "inbox"
      Port.close(port)
    end

    test "a listen given up while the hub connection is lost does not wait again", ctx do
      {_, port} = detached(ctx, agy(ctx, mcp() ++ ["--listen"]), [{"HUB_REWAIT_MS", "30000"}])
      initialize(port)
      held!()
      number = "antigravity:" <> @a

      send_rpc(port, 10, "tools/call", call("listen", %{}, @a, @a))
      assert eventually(fn -> Hub.Presence.listening_for?(number) end)
      [{conn, _}] = Hub.Presence.listens(number)
      GenServer.stop(conn, :normal)

      Port.command(
        port,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "method" => "notifications/cancelled",
          "params" => %{"requestId" => 10}
        }) <> "\n"
      )

      # connected again (a call goes through): no listen waits, and a new one is not refused
      assert tool_text(rpc(port, 11, "tools/call", call("whoami", %{}, @a, @a))) =~ "antigravity"
      refute Hub.Presence.listening_for?(number)
      send_rpc(port, 12, "tools/call", call("listen", %{}, @a, @a))
      assert eventually(fn -> Hub.Presence.listening_for?(number) end)
      Port.close(port)
    end
  end

  describe "the MCP server under anything but agy" do
    test "every tool call is refused with one line; nothing attaches", ctx do
      argv = [
        Path.join([ctx.tmp_dir, "bin", "language_server"]),
        Path.join(ctx.tmp_dir, "run.pl") | mcp()
      ]

      {_, port} = detached(ctx, argv, [])

      assert %{"instructions" => instructions} = initialize(port)
      assert instructions =~ "the hub supports the Antigravity CLI (`agy`) only for now"
      assert %{"tools" => [_ | _]} = rpc(port, 2, "tools/list", %{})

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               rpc(port, 3, "tools/call", call("whoami", %{}, @a, @a))

      assert text =~ "this server runs under language_server"
      assert text =~ "this call was not sent"
      assert connections() == []
      Port.close(port)
    end
  end

  describe "the hub command in the agent's terminal" do
    test "under agy: the process's name and the conversation's number (env), keyed by agy", ctx do
      {_, port} =
        detached(ctx, agy(ctx, shell(hub(["whoami"]))), [{"ANTIGRAVITY_CONVERSATION_ID", @a}])

      {out, 0} = collect(port)
      assert %{"name" => "work-a-antigravity", "session" => "antigravity:" <> @a} = who(out)
    end

    test "no agent above it (ps shows none there): the number alone, the shell's name", ctx do
      {_, port} = detached(ctx, shell(hub(["whoami"])), [{"ANTIGRAVITY_CONVERSATION_ID", @a}])
      {out, 0} = collect(port)
      assert %{"name" => "cli-tester", "session" => "antigravity:" <> @a} = who(out)

      # a value that is no conversation id: no number
      {_, port} = detached(ctx, shell(hub(["whoami"])), [{"ANTIGRAVITY_CONVERSATION_ID", "x;y"}])
      {out, 0} = collect(port)
      refute Map.has_key?(who(out), "session")
    end

    # ps shows no process above the terminal of agy's agent (the probe of 2026-12-07): the hub
    # says which name the conversation's agy holds, and the command attaches as it
    test "no agent above it: the name the conversation's agy holds, with its secret, over HUB_NAME",
         ctx do
      {_, port} = detached(ctx, agy(ctx, mcp()), [])
      initialize(port)
      held!()
      whoami(port, 10, @a, @a)

      env = [{"ANTIGRAVITY_CONVERSATION_ID", @a}, {"HUB_NAME", "from-who-started-agy"}]
      {_, cmd} = detached(ctx, shell(hub(["whoami"])), env)
      {out, 0} = collect(cmd)
      assert %{"name" => "work-a-antigravity", "session" => "antigravity:" <> @a} = who(out)
      refute out =~ "agy conversation"

      # a conversation the hub does not know: as before (HUB_NAME), with one line saying why
      env = [{"ANTIGRAVITY_CONVERSATION_ID", @b}, {"HUB_NAME", "from-who-started-agy"}]
      {_, cmd} = detached(ctx, shell(hub(["whoami"])), env)
      {out, 0} = collect(cmd)
      assert %{"name" => "from-who-started-agy", "session" => "antigravity:" <> @b} = who(out)
      assert out =~ "hub: the hub knows no name for this agy conversation yet"
      assert out =~ "using HUB_NAME (from-who-started-agy)"

      # --as wins, and nothing is asked
      env = [{"ANTIGRAVITY_CONVERSATION_ID", @a}]
      {_, cmd} = detached(ctx, shell(hub(["--as", "typed", "whoami"])), env)
      {out, 0} = collect(cmd)
      assert %{"name" => "typed"} = who(out)

      # no secret for the name in this user's store: as before, saying so
      secret =
        Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "names", "work-a-antigravity"])

      File.chmod!(secret, 0o666)
      on_exit(fn -> File.chmod(secret, 0o600) end)
      {_, cmd} = detached(ctx, shell(hub(["whoami"])), [{"ANTIGRAVITY_CONVERSATION_ID", @a}])
      {out, 0} = collect(cmd)
      assert %{"name" => "cli-tester"} = who(out)

      assert out =~
               "this agy conversation's hub name is work-a-antigravity, but its secret is not in"

      File.chmod!(secret, 0o600)

      Port.close(port)
    end

    test "a hub that does not know the question (pre.27): as before, and no line about it", ctx do
      dir =
        Path.join(System.tmp_dir!(), "agyt-#{System.pid()}-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "hub.sock")

      {:ok, l} =
        :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, packet: :line, active: false])

      on_exit(fn -> :gen_tcp.close(l) end)
      test = self()

      # as an old hub: a message it does not know before hello or attach is refused
      spawn_link(fn ->
        for _ <- 1..2,
            {:ok, c} <- [:gen_tcp.accept(l, child_wait_ms())] do
          with {:ok, line} <- :gen_tcp.recv(c, 0, child_wait_ms()) do
            send(test, {:got, JSON.decode!(line)})
            reply = %{"type" => "rejected", "reason" => "hello or attach first"}
            :gen_tcp.send(c, [JSON.encode!(reply), "\n"])
          end

          :gen_tcp.close(c)
        end
      end)

      argv = [System.find_executable("elixir"), @client, "--socket", path, "whoami"]
      {_, cmd} = detached(ctx, shell(argv), [{"ANTIGRAVITY_CONVERSATION_ID", @a}])
      {out, status} = collect(cmd)

      assert_receive {:got, %{"type" => "session_name", "session" => "antigravity:" <> @a}},
                     child_wait_ms()

      # then the attach, as before: by the shell's name
      assert_receive {:got, %{"type" => "attach", "name" => "cli-tester"}}, child_wait_ms()
      assert status != 0
      refute out =~ "session_name"
      refute out =~ "agy conversation"
    end
  end

  # -- helpers

  defp meta(id, root) do
    %{
      "antigravity.google/conversation_id" => id,
      "antigravity.google/root_conversation_id" => root,
      "antigravity.google/artifacts_dir" => "/home/someone/.gemini/antigravity-cli/brain/x"
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp call(name, args, id, root, extra \\ %{}),
    do: %{"name" => name, "arguments" => args, "_meta" => Map.merge(meta(id, root), extra)}

  defp whoami(port, n, id, root, extra \\ %{}) do
    result = rpc(port, n, "tools/call", call("whoami", %{}, id, root, extra))
    assert result["isError"] == false, inspect(result)
    JSON.decode!(tool_text(result))
  end

  defp tool_text(%{"content" => [%{"text" => text} | _]}), do: text

  defp hub(args),
    do: [System.find_executable("elixir"), @client, "--socket", Hub.Socket.socket_path() | args]

  defp mcp, do: hub(["mcp", "--harness", "antigravity"])

  defp opencode(ctx) do
    argv = [
      Path.join(ctx.tmp_dir, "bin/opencode"),
      Path.join(ctx.tmp_dir, "run.pl") | hub(["mcp", "--harness", "opencode"])
    ]

    {_, port} = detached(ctx, argv, [{"XDG_CONFIG_HOME", ctx.tmp_dir}])
    initialize(port)
    port
  end

  defp oc_tool(port, name, args, error \\ false) do
    args = Map.merge(args, %{"_hub_session" => "ses_A", "_hub_root" => "ses_A"})

    result =
      rpc(port, System.unique_integer([:positive]), "tools/call", %{
        "name" => name,
        "arguments" => args
      })

    assert result["isError"] == error, inspect(result)
    tool_text(result)
  end

  defp shell(inner), do: ["/bin/sh", "-c", ~s("$0" "$@"; exit $?) | inner]

  defp agy(ctx, inner),
    do: [Path.join([ctx.tmp_dir, "bin", "agy"]), Path.join(ctx.tmp_dir, "run.pl") | inner]

  defp detached(ctx, argv, extra) do
    env =
      [
        {"HOME", ctx.tmp_dir},
        {"USER", "tester"},
        {"HUB_NAME", nil},
        {"HUB_HEADLESS_TURN", nil},
        {"REX_BLOCK", nil},
        {"REX_AGENTS_STATE", nil},
        {"XDG_STATE_HOME", nil},
        {"CLAUDECODE", nil},
        {"CLAUDE_CODE_SESSION_ID", nil},
        {"CODEX_THREAD_ID", nil},
        {"AMP_CURRENT_THREAD_ID", nil},
        {"AGENT_THREAD_ID", nil},
        {"AMP_RUNNER_SUPERVISOR_PID", nil},
        {"HUB_AMP_THREAD", nil}
      ] ++
        for(
          v <- ~w(ANTIGRAVITY_CONVERSATION_ID ANTIGRAVITY_PROJECT_ID ANTIGRAVITY_AGENTAPI_EXE
                  ANTIGRAVITY_LS_ADDRESS ANTIGRAVITY_CSRF_TOKEN),
          do: {v, nil}
        )

    env = Enum.reject(env, fn {k, _} -> List.keymember?(extra, k, 0) end) ++ extra
    detached_port(argv, cd: Path.join(ctx.tmp_dir, "work-a"), env: env, line: 1_000_000)
  end

  defp collect(port, acc \\ "") do
    receive do
      {^port, {:data, {_, line}}} -> collect(port, acc <> line <> "\n")
      {^port, {:exit_status, status}} -> {acc, detached_status(port, status)}
    after
      child_wait_ms() -> flunk("the client did not finish: #{inspect(acc)}")
    end
  end

  defp who(out) do
    out
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      case JSON.decode(line) do
        {:ok, %{"name" => _} = who} -> who
        _ -> nil
      end
    end) || flunk("no whoami answer in #{inspect(out)}")
  end

  defp initialize(port), do: rpc(port, 1, "initialize", %{"protocolVersion" => "2025-11-25"})

  defp rpc(port, id, method, params) do
    Port.command(
      port,
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
        "\n"
    )

    reply(port, id)
  end

  defp cancel_rpc(port, id) do
    Port.command(
      port,
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "notifications/cancelled",
        "params" => %{"requestId" => id}
      }) <> "\n"
    )
  end

  # the first attach line on a stand-in hub's connection (anything before it skipped)
  defp first_attach(s) do
    {:ok, line} = :gen_tcp.recv(s, 0, child_wait_ms())

    case JSON.decode!(line) do
      %{"type" => "attach"} = a -> a
      _ -> first_attach(s)
    end
  end

  defp agent(pid) do
    {:ok, started} = Hub.AgentProc.started_at(pid)
    %{"pid" => pid, "started" => started}
  end

  # the hook (installed with --listen) at a quiet Stop of conversation @a, in agy `agent`
  defp quiet_stop(agent) do
    input = %{
      "hookEventName" => "Stop",
      "conversationId" => @a,
      "terminationReason" => "NO_TOOL_CALL",
      "continuationActive" => false,
      "fullyIdle" => true,
      "cwd" => "/work"
    }

    AntigravityHook.respond(Hub.Socket.socket_path(), input, fn -> agent end, listen: true)
  end

  defp listen_line, do: %{"decision" => "continue", "reason" => AntigravityHook.listen_line()}

  # no line for `id` within `ms`
  defp no_reply(port, id, ms) do
    deadline = System.monotonic_time(:millisecond) + ms

    receive do
      {^port, {:data, {_, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"id" => ^id}} -> flunk("a reply to #{id}: #{line}")
          _ -> no_reply(port, id, max(deadline - System.monotonic_time(:millisecond), 0))
        end
    after
      ms -> :ok
    end
  end

  # the hub's listener stopped and every connection ended (a restart, an upgrade)
  defp hub_down! do
    ExUnit.Callbacks.on_exit(fn -> Supervisor.restart_child(Hub.Supervisor, Hub.Socket) end)
    :ok = Supervisor.terminate_child(Hub.Supervisor, Hub.Socket)

    for {_, pid, _, _} <- DynamicSupervisor.which_children(Hub.ConnSup),
        is_pid(pid),
        do: GenServer.stop(pid, :normal)

    assert eventually(fn -> connections() == [] end)
  end

  defp hub_up!, do: {:ok, _} = Supervisor.restart_child(Hub.Supervisor, Hub.Socket)

  defp send_rpc(port, id, method, params) do
    Port.command(
      port,
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
        "\n"
    )
  end

  defp reply(port, id) do
    receive do
      {^port, {:data, {_, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"id" => ^id, "result" => result}} -> result
          _ -> reply(port, id)
        end
    after
      child_wait_ms() -> flunk("no reply to #{id}")
    end
  end

  # the names of the hub's connections
  defp connections,
    do:
      Registry.select(Hub.Presence, [{{:"$1", :_, :_}, [], [:"$1"]}]) |> Enum.filter(&is_binary/1)

  # the process's own connection is there
  defp held!, do: eventually(fn -> connections() != [] end, 1_500)

  # the numbers of the running sessions under the process's name
  defp sessions,
    do:
      Hub.Presence.sessions("work-a-antigravity").sessions |> Enum.map(& &1.number) |> Enum.sort()

  # the numbers by key (not the ended ones, nor the hub's name per number)
  defp numbers,
    do: Enum.filter(:ets.tab2list(Hub.Numbers), &match?({key, _, _, _} when is_binary(key), &1))

  defp numbers!(n), do: eventually(fn -> length(numbers()) >= n and numbers() end, 1_500)
end
