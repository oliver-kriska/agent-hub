defmodule Hub.AgentsSessionsTest do
  # `agents` lists a name's running sessions (`sessions`): one per session number its
  # connections count as, with what tells them apart (the end of the id, harness, folder,
  # process start, the description its client sent) and whether each listens. Built from
  # `Hub.Presence` and `Hub.Numbers` in memory; not for a peer, nor for an endpoint the hub
  # runs itself. And the person's table: a SESSION column when the hub lists sessions.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query, only: [from: 2]

  @compile {:no_warn_undefined, [AgentList]}
  @moduletag timeout: 120_000

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @kinds ~w(request answer cancelled note undelivered line held not_running)
  @start "Mon Jan  1 00:00:00 2001"

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup do
    # numbers are kept in memory for the hub's life, beyond one test's calls
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  # a connection of `name` that counts as session `number` of agent process `pid`
  defp session(name, number, pid, opts \\ []) do
    attach(
      name,
      [
        push: Keyword.get(opts, :push, false),
        push_kinds: @kinds,
        session: number,
        session_from: Keyword.get(opts, :from, "hook"),
        session_agent: %{"pid" => pid, "started" => Keyword.get(opts, :started, @start)}
      ]
      |> Keyword.merge(Keyword.drop(opts, [:push, :from, :started]))
    )
  end

  defp listed(name, opts \\ []), do: Enum.find(Hub.directory(opts), &(&1.name == name))

  describe "sessions" do
    test "a name with two sessions: each listed apart, with its own listening and folder" do
      home = System.user_home!()

      session("pa", "claude:aaaa-1111", 4_100_001,
        push: true,
        folder: Path.join(home, "work/one"),
        description: "fix the parser"
      )

      waiter = session("pa", "claude:bbbb-2222", 4_100_002, folder: "/srv/two")
      # the oldest process, with the last number: it is listed first
      session("pa", "codex:cccc-3333", 4_100_003, started: "Sun Dec 31 23:59:59 2000")
      # a person's shell: no number, reached by the name
      attach("pa", harness: "cli")

      _ref = tool(waiter, "inbox", %{"wait_seconds" => 30})

      await_attach(fn ->
        Enum.any?(listed("pa")[:sessions] || [], &(&1.listening == "waiting"))
      end)

      assert %{sessions: sessions, unnumbered: 1, listening: "push"} = listed("pa")

      # oldest process first, then by number
      assert [
               %{
                 session: "codex:cccc-3333",
                 short: "3333",
                 harness: "codex",
                 listening: "none",
                 started: "2000-12-31T23:59:59Z"
               } = three,
               %{
                 session: "claude:aaaa-1111",
                 short: "1111",
                 harness: "claude",
                 listening: "push",
                 started: "2001-01-01T00:00:00Z",
                 folder: "~/work/one",
                 description: "fix the parser"
               } = one,
               %{
                 session: "claude:bbbb-2222",
                 short: "2222",
                 listening: "waiting",
                 folder: "/srv/two"
               } = two
             ] = sessions

      refute Map.has_key?(two, :description)
      refute Map.has_key?(three, :folder)
      assert three.started < one.started

      # the same through the `agents` tool, as an agent gets it
      reader = attach("pa-reader")
      {text, false} = call_tool(reader, "agents", %{})
      json = JSON.decode!(text)["endpoints"] |> Enum.find(&(&1["name"] == "pa"))
      assert Enum.map(json["sessions"], & &1["short"]) == ["3333", "1111", "2222"]
      assert json["unnumbered"] == 1
    end

    test "connections of one session count once: an MCP server on its start-up number joins it" do
      session("pb", "claude:dddd-4444", 4_100_004)
      # the same agent process, stating another number as provisional (an MCP server's
      # start-up environment, from before a `/clear`): it counts as the process's current one
      session("pb", "claude:zzzz-0000", 4_100_004, from: "start", push: true)

      assert %{sessions: [%{session: "claude:dddd-4444", listening: "push"}]} = row = listed("pb")
      # the sessions alone: the row's own fields hold times
      refute inspect(row.sessions) =~ "zzzz-0000"
      refute Map.has_key?(row, :unnumbered)
    end

    test "one session's connections: the best listening, and what any of them sent" do
      session("pe", "claude:ffff-6666", 4_100_007)
      waiter = session("pe", "claude:ffff-6666", 4_100_007, description: "the title")
      _ref = tool(waiter, "inbox", %{"wait_seconds" => 30})
      await_attach(fn -> match?(%{sessions: [%{listening: "waiting"}]}, listed("pe")) end)

      assert %{sessions: [%{listening: "waiting", description: "the title"}]} = listed("pe")
    end

    test "after a /clear: the process's connections are listed under its new number alone" do
      session("ph", "claude:aaaa-1111", 4_100_009, description: "before")
      assert %{sessions: [%{session: "claude:aaaa-1111"}]} = listed("ph")

      # the same process's hook reports another number: its connection follows it at once
      session("ph", "claude:bbbb-2222", 4_100_009)

      assert %{sessions: [%{session: "claude:bbbb-2222", short: "2222"}]} = row = listed("ph")
      # the sessions alone: `last_seen_at`'s microseconds can hold "1111"
      refute inspect(row.sessions) =~ "aaaa-1111"
    end

    test "a session's description is cut to 120 characters in the listing" do
      long = String.duplicate("é", 130)
      session("pi", "claude:aaaa-1111", 4_100_010, description: long)
      session("pi", "claude:bbbb-2222", 4_100_011, description: String.duplicate("a", 120))

      assert %{sessions: [%{description: cut}, %{description: kept}]} = listed("pi")
      assert cut == String.duplicate("é", 119) <> "…"
      assert kept == String.duplicate("a", 120)

      session("pi", "claude:cccc-3333", 4_100_012, description: String.duplicate("b", 121))
      assert %{sessions: [_, _, %{description: one_over}]} = listed("pi")
      assert one_over == String.duplicate("b", 119) <> "…"
    end

    test "with `sessions` listed, no name-level description: a gone session's title is not shown" do
      session("pt", "amp:T-aaaa-1111", 4_100_020, description: "Fix the login redirect loop")
      later = session("pt", "amp:T-bbbb-2222", 4_100_021, description: "Draft release notes")
      assert %{sessions: [_, _]} = row = listed("pt")
      refute Map.has_key?(row, :description)

      :gen_tcp.close(later)
      await_attach(fn -> match?(%{sessions: [_]}, listed("pt")) end)

      # the name's stored description is still the later attach's, the one that ended
      assert Hub.repo().get_by(Hub.Endpoint, name: "pt").description == "Draft release notes"
      assert %{sessions: [%{description: "Fix the login redirect loop"}]} = row = listed("pt")
      refute Map.has_key?(row, :description)

      # without a running session the name keeps what it has
      stop_connections()
      await_attach(fn -> listed("pt")[:online] == false end)
      assert %{description: "Draft release notes"} = listed("pt")
    end

    # as the Amp desktop app's listener attaches: no name, its agent, the thread's title
    defp desktop(thread, pid, opts) do
      agent = %{
        "pid" => pid,
        "started" => @start,
        "base" => "pf-amp",
        "session" => "amp:" <> thread
      }

      session(nil, "amp:" <> thread, pid, [agent: agent] ++ opts)
    end

    defp pf_row, do: Hub.repo().get_by!(Hub.Endpoint, name: "pf-amp")

    defp pf_ended(sock) do
      :gen_tcp.close(sock)
      await_attach(fn -> listed("pf-amp").online == false end)
    end

    # what a hub of 0.1.9 or before kept
    defp pf_kept do
      Hub.repo().update_all(from(e in Hub.Endpoint, where: e.name == "pf-amp"),
        set: [description: "kept by an older hub"]
      )
    end

    test "a folder name keeps no title after its session ended" do
      sock = desktop("T-aaaa-1111", 4_100_050, description: "Fix the login redirect loop")
      # connected: its own, from memory
      assert %{sessions: [%{description: "Fix the login redirect loop"}]} = listed("pf-amp")

      pf_ended(sock)
      assert %{description: nil} = listed("pf-amp")
      assert %{name_source: "folder", description: nil} = pf_row()

      # the same agent again: one an older hub kept goes
      pf_kept()
      desktop("T-aaaa-1111", 4_100_050, description: "Fix the logout too")
      assert %{sessions: [%{description: "Fix the logout too"}]} = listed("pf-amp")
      assert pf_row().description == nil
    end

    test "a folder name another session took has no title of the one before" do
      pf_ended(desktop("T-aaaa-1111", 4_100_051, description: "Fix the login redirect loop"))

      # the next session sends none
      next = desktop("T-bbbb-2222", 4_100_052, [])
      assert %{agent_session: "amp:T-bbbb-2222", description: nil} = pf_row()
      pf_ended(next)
      assert %{description: nil} = listed("pf-amp")

      # and one that sends its own: neither is stored
      pf_kept()
      desktop("T-cccc-3333", 4_100_053, description: "Draft release notes")
      assert %{sessions: [%{description: "Draft release notes"}]} = listed("pf-amp")
      assert %{agent_session: "amp:T-cccc-3333", description: nil} = pf_row()
    end

    test "a folder name taken over by name, or registered as a thread, keeps the text given" do
      pf_ended(desktop("T-aaaa-1111", 4_100_054, description: "Fix the login redirect loop"))

      # a given name now
      attach("pf-amp", takeover: true, description: "reviews migrations")
      assert %{name_source: "as", description: "reviews migrations"} = pf_row()

      # a thread a person registered over a folder name
      Hub.repo().update!(Ecto.Changeset.change(pf_row(), name_source: "folder"))

      {:ok, _} =
        Hub.register(%{
          name: "pf-amp",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f5",
          cwd: System.tmp_dir!(),
          description: "Text a person registered"
        })

      attach("pf-amp")
      assert %{kind: "amp_thread", name_source: "folder"} = pf_row()
      assert pf_row().description == "Text a person registered"
    end

    test "a name with connections but no session number: no `sessions`, the count alone" do
      attach("pc", harness: "cli")
      assert %{online: true, unnumbered: 1} = row = listed("pc")
      refute Map.has_key?(row, :sessions)
    end

    test "with connections but no number, the description is what an open one sent" do
      one = attach("pu", harness: "cli", description: "first shell")
      two = attach("pu", harness: "cli", description: "second shell")
      # the newest that is there
      assert %{unnumbered: 2, description: "second shell"} = listed("pu")

      :gen_tcp.close(two)
      await_attach(fn -> match?(%{unnumbered: 1}, listed("pu")) end)
      # the name's stored description is still the attach that ended
      assert Hub.repo().get_by(Hub.Endpoint, name: "pu").description == "second shell"
      assert %{description: "first shell"} = listed("pu")
      # the listing a peer's answer is built from: what the name has stored (the answer leaves
      # it out, see the peer test below), and no connection counts
      peer = listed("pu", local_only: true)
      assert %{description: "second shell"} = peer
      refute Map.has_key?(peer, :sessions) or Map.has_key?(peer, :unnumbered)

      # an open one that sent none: no description, not a gone one's
      three = attach("pu", harness: "cli")
      :gen_tcp.close(one)
      await_attach(fn -> match?(%{unnumbered: 1}, listed("pu")) end)
      assert %{description: nil} = listed("pu")

      # a running session beside it: its own title, none for the name
      session("pu", "claude:aaaa-1111", 4_100_030, description: "the title")
      assert %{sessions: [%{description: "the title"}], unnumbered: 1} = row = listed("pu")
      refute Map.has_key?(row, :description)

      # offline: what the name has
      :gen_tcp.close(three)
      stop_connections()
      await_attach(fn -> listed("pu").online == false end)
      assert %{description: "the title"} = listed("pu")
    end

    test "a peer gets no description: not a running session's, a gone one's or a registered one" do
      session("px-on", "amp:T-cccc-3333", 4_100_040, description: "Title of a running thread")
      gone = attach("px-gone", description: "Title of a gone thread")
      :gen_tcp.close(gone)
      await_attach(fn -> listed("px-gone").online == false end)

      {:ok, _} =
        Hub.register(%{
          name: "px-thread",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f4",
          cwd: System.tmp_dir!(),
          description: "Text a person registered"
        })

      # all three are there to leak
      for name <- ~w(px-on px-gone px-thread),
          do: assert(is_binary(Hub.repo().get_by(Hub.Endpoint, name: name).description))

      {uid, 0} = System.cmd("id", ["-u"])

      me = %{
        "principal" => %{"transport" => "unix", "uid" => String.to_integer(String.trim(uid))}
      }

      assert {:ok, %{"endpoints" => list} = answer} =
               Hub.Peers.handle_action("agent_hub", %{"op" => "directory"}, me)

      rows = Map.new(list, &{&1.name, &1})
      assert %{kind: "session", online: true} = rows["px-on"]
      assert %{kind: "session", online: false} = rows["px-gone"]
      assert %{kind: "amp_thread"} = rows["px-thread"]

      # as it goes over the wire
      json = JSON.encode!(answer)

      leaked =
        for text <- ["running thread", "gone thread", "person registered", "description"],
            json =~ text,
            do: text

      assert leaked == []
    end

    test "no `sessions` for an offline name, an endpoint the hub runs, or a peer" do
      session("pd", "claude:eeee-5555", 4_100_005)
      assert %{sessions: [_]} = listed("pd")

      # a peer asks with `local_only`, and gets only name, kind, harness, online
      refute Map.has_key?(listed("pd", local_only: true), :sessions)
      {uid, 0} = System.cmd("id", ["-u"])

      me = %{
        "principal" => %{"transport" => "unix", "uid" => String.to_integer(String.trim(uid))}
      }

      assert {:ok, %{"endpoints" => list}} =
               Hub.Peers.handle_action("agent_hub", %{"op" => "directory"}, me)

      peer_row = Enum.find(list, &(&1.name == "pd"))
      assert Enum.sort(Map.keys(peer_row)) == [:harness, :kind, :name, :online]

      # an Amp thread the hub runs, with a numbered connection under its name
      {:ok, _} =
        Hub.register(%{
          name: "amp-pd",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f2",
          cwd: System.tmp_dir!()
        })

      session("amp-pd", "amp:T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f2", 4_100_006)
      # the connection is there and counted; the hub-run row does not list it
      assert %{sessions: [_]} = Hub.Presence.sessions("amp-pd")
      refute Map.has_key?(listed("amp-pd"), :sessions)

      assert Enum.all?(
               Hub.directory(),
               &(&1.kind == "session" or not Map.has_key?(&1, :sessions))
             )

      stop_connections()
      await_attach(fn -> listed("pd").online == false end)
      refute Map.has_key?(listed("pd"), :sessions)
    end

    test "short numbers: the end of the id, longer when two share it" do
      assert Hub.shorts(["claude:aaaa-1111", "codex:bbbb-2222"]) ==
               %{"claude:aaaa-1111" => "1111", "codex:bbbb-2222" => "2222"}

      # two time-ordered ids that share their last 4
      assert Hub.shorts(["amp:T-019a-ab1234", "amp:T-019a-cd1234"]) ==
               %{"amp:T-019a-ab1234" => "ab1234", "amp:T-019a-cd1234" => "cd1234"}

      # ids of different lengths; a third that did not share widens too
      assert Hub.shorts(["claude:abcd1234", "claude:x1234", "claude:zzzz9999"]) == %{
               "claude:abcd1234" => "cd1234",
               "claude:x1234" => "x1234",
               "claude:zzzz9999" => "zz9999"
             }

      # ids shorter than 4: the whole id; one id under two harnesses keeps one short
      assert Hub.shorts(["claude:ab", "claude:c"]) == %{"claude:ab" => "ab", "claude:c" => "c"}
      assert Hub.shorts(["claude:ab", "codex:ab"]) == %{"claude:ab" => "ab", "codex:ab" => "ab"}
      assert Hub.shorts([]) == %{}
    end

    test "what an attach says is kept only when well-formed" do
      assert Hub.Tools.attach_view(%{"folder" => "/w/a", "description" => " a\ntitle\u202E "}) ==
               %{folder: "/w/a", description: "a title"}

      assert Hub.Tools.attach_view(%{
               "folder" => "rel/a",
               "description" => String.duplicate("x", 501)
             }) ==
               %{}

      assert Hub.Tools.attach_view(%{"description" => 5}) == %{}
      assert Hub.Tools.attach_view(%{"description" => " \n\t "}) == %{}
      assert Hub.Tools.attach_view(%{"description" => <<0xFF, ?a>>}) == %{}

      assert Hub.Tools.attach_view(%{"description" => String.duplicate("é", 500)}) ==
               %{description: String.duplicate("é", 500)}
    end

    test "a process's start from its key" do
      assert Hub.AgentProc.started("123@Tue Nov 24 20:58:03 2026") == ~U[2026-11-24 20:58:03Z]

      assert Hub.AgentProc.started("123@Mon Jan  1 00:00:00 2001#T-abc") ==
               ~U[2001-01-01 00:00:00Z]

      assert Hub.AgentProc.started("123@yesterday") == nil
      assert Hub.AgentProc.started("123@Tue Foo 24 20:58:03 2026") == nil
      assert Hub.AgentProc.started(nil) == nil
    end
  end

  # A Rex pane's block id (REX_BLOCK), which a session's own MCP server sends at attach: kept
  # in memory with the connection and listed as the session's `block`, a key to find the name
  # by (the client's `HubBlock`), never an address.
  describe "block" do
    @b1 "block:01a2b10c-0000-7000-8000-0000000b10c1"
    @b2 "block:9c0ffee1-1234-7000-8000-0000000b10c1"

    test "a session's block is listed with it, whole: the newest connection's; never to a peer" do
      session("pk", "claude:kkkk-1111", 4_300_001, block: @b1)
      assert %{sessions: [%{session: "claude:kkkk-1111", block: @b1}]} = listed("pk")

      # another connection of the same session, attached later from another pane: its block
      session("pk", "claude:kkkk-1111", 4_300_001, block: @b2)
      assert %{sessions: [%{block: @b2}]} = listed("pk")
      # one that sends none (a CLI command, an older client) takes nothing away
      session("pk", "claude:kkkk-1111", 4_300_001)
      assert %{sessions: [%{block: @b2}]} = listed("pk")

      # a session that sent none lists none
      session("pl", "claude:llll-2222", 4_300_002)
      assert %{sessions: [one]} = listed("pl")
      refute Map.has_key?(one, :block)

      # through the `agents` tool, as an agent gets it
      reader = attach("pk-reader")
      {text, false} = call_tool(reader, "agents", %{})
      json = JSON.decode!(text)["endpoints"] |> Enum.find(&(&1["name"] == "pk"))
      assert [%{"block" => @b2}] = json["sessions"]

      # a peer's listing (`local_only`) has no sessions, so no block
      peer = listed("pk", local_only: true)
      refute Map.has_key?(peer, :sessions)
      refute inspect(peer) =~ "9c0ffee1"
    end

    test "a block is kept only when well-formed: one printable line of at most 100 bytes" do
      assert Hub.Tools.attach_view(%{"block" => @b1}) == %{block: @b1}
      hundred = "block:" <> String.duplicate("a", 94)
      assert Hub.Tools.attach_view(%{"block" => hundred}) == %{block: hundred}

      for bad <- [hundred <> "a", "block:a\nb", "block:\u202Ea", " ", "", 5, <<0xFF, ?a>>] do
        assert Hub.Tools.attach_view(%{"block" => bad}) == %{}
      end
    end

    test "a session resumed in a new pane keeps its name and lists the new block" do
      number = "claude:rrrr-1111"

      first = %{
        "pid" => 4_300_100,
        "started" => @start,
        "base" => "blk-claude",
        "session" => number
      }

      {s1, %{"type" => "welcome", "name" => name}} =
        attach_welcome(nil,
          harness: "claude",
          secret: nil,
          agent: first,
          session: number,
          session_from: "hook",
          session_agent: Map.take(first, ["pid", "started"]),
          block: @b1
        )

      assert name == "blk-claude"
      assert %{sessions: [%{session: ^number, block: @b1}]} = listed(name)
      :gen_tcp.close(s1)
      await_attach(fn -> not Hub.Presence.online?(name) end)

      # `claude --resume` of the same session in another Rex pane: a new process, a new
      # block, and another folder, so only the session id (`previous/1`) can bring the name back
      port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true) end)
      {:ok, started} = Hub.AgentProc.started_at(pid)

      again = %{
        "pid" => pid,
        "started" => started,
        "base" => "elsewhere-claude",
        "session" => number
      }

      {_s2, %{"type" => "welcome", "name" => ^name}} =
        attach_welcome(nil,
          harness: "claude",
          secret: nil,
          agent: again,
          session: number,
          session_from: "hook",
          session_agent: Map.take(again, ["pid", "started"]),
          block: @b2
        )

      assert name == "blk-claude"
      assert %{sessions: [%{session: ^number, block: @b2}]} = listed(name)
      refute listed("elsewhere-claude")
    end

    test "the hub takes a block for no name: an ask to one finds no endpoint" do
      session("pk", "claude:kkkk-1111", 4_300_001, block: @b1)
      me = attach("pk-asker")
      before = calls()

      {text, true} = call_tool(me, "ask", %{"to" => @b1, "request" => "hi"})
      assert text =~ ~s(no endpoint named "#{@b1}")
      assert calls() == before
      # a name has no `:`
      refute Regex.match?(Hub.name_format(), "block:01a2b10c")
    end
  end

  describe "ask --session" do
    defp calls, do: Hub.repo().aggregate(Hub.Call, :count)
    defp events, do: Hub.repo().aggregate(Hub.Event, :count)

    # the whole tool result, its warning included
    defp result(sock, args) do
      ref = tool(sock, "ask", Map.merge(%{"request" => "hi"}, args))

      Stream.repeatedly(fn -> recv(sock) end)
      |> Enum.find(&match?(%{"type" => "tool_result", "ref" => ^ref}, &1))
    end

    defp ids(name, number), do: Enum.map(Hub.inbox(name, number).requests, & &1.id)

    defp asked(text) do
      [_, id] = Regex.run(~r/call (\d+) sent/, text)
      Hub.repo().get!(Hub.Call, String.to_integer(id))
    end

    test "picks one running session by its short, its id or its number; only that one gets it" do
      session("sa", "claude:aaaa-1111", 4_200_001)
      session("sa", "claude:bbbb-2222", 4_200_002)
      me = attach("sa-asker")

      {text, false} =
        call_tool(me, "ask", %{"to" => "sa", "request" => "hi", "session" => "2222"})

      assert text =~
               "It is bound to sa's session 2222 (claude:bbbb-2222): other sessions of sa with " <>
                 "a session number do not get it."

      refute text =~ "no session number"

      two = asked(text)
      assert %{to_session: "claude:bbbb-2222", status: "pending", re_call_id: nil} = two
      assert two.id in ids("sa", "claude:bbbb-2222")
      refute two.id in ids("sa", "claude:aaaa-1111")

      for s <- ["aaaa-1111", "claude:aaaa-1111", " 1111 ", 1111] do
        {text, false} = call_tool(me, "ask", %{"to" => "sa", "request" => "hi", "session" => s})
        one = asked(text)
        assert one.to_session == "claude:aaaa-1111"
        refute one.id in ids("sa", "claude:bbbb-2222")
      end

      # the session ends: as for a follow-up, the call stays bound and its caller is told once
      stop_connections()
      await_attach(fn -> Hub.Presence.sessions("sa").sessions == [] end)
      :ets.delete_all_objects(Hub.Numbers)
      :ok = Hub.not_running("claude:bbbb-2222", :gone)
      :ok = Hub.not_running("claude:bbbb-2222", :gone)

      told =
        Hub.repo().all(
          from e in Hub.Event, where: e.call_id == ^two.id and e.kind == "not_running"
        )

      assert [%{body: "the session of sa that call " <> _}] = told
      assert Hub.repo().get!(Hub.Call, two.id).to_session == "claude:bbbb-2222"
    end

    test "two listening sessions: an unbound ask says it goes to the first that takes it; a bound one does not" do
      session("sp", "claude:aaaa-1111", 4_200_031, push: true)
      session("sp", "claude:bbbb-2222", 4_200_032, push: true)
      me = attach("sp-asker")

      assert %{"warning" => free} = result(me, %{"to" => "sp"})

      assert free =~
               "sp has 2 sessions listening; this request goes to the one that takes it first."

      # bound: where that session stands, and nothing about the others
      assert result(me, %{"to" => "sp", "session" => "2222"})["warning"] =~
               ~r/\Asp's session \S+ takes requests by push: this goes to it now\.\z/

      # a follow-up (`--re`) is bound at the ask to the session its call went to: the same
      bound = Hub.repo().one!(from c in Hub.Call, where: c.to_session == "claude:bbbb-2222")

      assert result(me, %{"re" => bound.id})["warning"] =~
               ~r/\Asp's session \S+ takes requests by push: this goes to it now\.\z/

      assert [_] =
               Hub.repo().all(
                 from c in Hub.Call,
                   where: c.re_call_id == ^bound.id and c.to_session == "claude:bbbb-2222"
               )
    end

    test "a connection of the name without a number takes a bound call too; the result says so" do
      session("sg", "claude:aaaa-1111", 4_200_021)
      session("sg", "claude:bbbb-2222", 4_200_022)
      shell = attach("sg", harness: "cli")
      me = attach("sg-asker")

      {text, false} =
        call_tool(me, "ask", %{"to" => "sg", "request" => "hi", "session" => "claude:bbbb-2222"})

      assert text =~
               "other sessions of sg with a session number do not get it. 1 connection of sg " <>
                 "sends no session number (an older client, a person's shell): the hub offers " <>
                 "it to that one too."

      bound = asked(text)
      refute bound.id in ids("sg", "claude:aaaa-1111")
      # main's rule: a reader with no number is offered what is bound
      assert bound.id in ids("sg", nil)

      {text, false} = call_tool(shell, "inbox", %{})
      assert text =~ ~r/\b#{bound.id}\b/

      attach("sg", harness: "cli")

      {text, false} =
        call_tool(me, "ask", %{"to" => "sg", "request" => "hi", "session" => "1111"})

      assert text =~ "2 connections of sg send no session number"
      assert text =~ "offers it to those too."
    end

    test "a session ended between the pick and the commit: its caller is told, once" do
      session("sh", "claude:aaaa-1111", 4_200_023)
      me = attach("sh-asker")

      {text, false} =
        call_tool(me, "ask", %{"to" => "sh", "request" => "hi", "session" => "1111"})

      call = asked(text)

      not_running = fn ->
        Hub.repo().all(
          from e in Hub.Event, where: e.call_id == ^call.id and e.kind == "not_running"
        )
      end

      # no end known: nothing to run
      await_attach(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      :ok = Hub.ended_meanwhile(call)
      assert Task.Supervisor.children(Hub.TaskSup) == []
      assert not_running.() == []

      # a /clear then: the end is marked while the call is not yet stored, so nobody is told
      stop_connections()
      await_attach(fn -> Hub.Presence.sessions("sh").sessions == [] end)
      :ets.delete_all_objects(Hub.Numbers)
      Hub.Numbers.ended("claude:aaaa-1111", :moved)

      :ok = Hub.ended_meanwhile(call)
      :ok = Hub.ended_meanwhile(call)
      await_attach(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      assert [%{body: "the session of sh that call " <> rest}] = not_running.()
      assert rest =~ "is not running: its process moved to another session"

      # an end marked while the session is still served: nothing to tell
      session("sh", "claude:cccc-3333", 4_200_024)
      me = attach("sh-asker")

      {text, false} =
        call_tool(me, "ask", %{"to" => "sh", "request" => "hi", "session" => "3333"})

      again = asked(text)
      Hub.Numbers.ended("claude:cccc-3333", :gone)
      :ok = Hub.ended_meanwhile(again)
      await_attach(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      assert Hub.repo().all(
               from e in Hub.Event, where: e.call_id == ^again.id and e.kind == "not_running"
             ) == []
    end

    test "a follow-up's commit runs the same check: a mark on a number seen again is dropped" do
      session("si", "claude:aaaa-1111", 4_200_025)
      me = attach("si-asker")

      {text, false} =
        call_tool(me, "ask", %{"to" => "si", "request" => "hi", "session" => "1111"})

      n = asked(text)

      # the connection gone, the process's number still current (no end reported for it),
      # and an end mark left over: --re binds to it (`seen_again?/1`)
      stop_connections()
      await_attach(fn -> Hub.Presence.sessions("si").sessions == [] end)
      me = attach("si-asker")
      Hub.Numbers.ended("claude:aaaa-1111", :gone)
      assert Hub.Numbers.current?("claude:aaaa-1111")

      {text, false} = call_tool(me, "ask", %{"re" => n.id, "request" => "and"})
      assert asked(text).to_session == "claude:aaaa-1111"

      # the commit ran not_running/2: seen again, so the mark is dropped and nothing told
      await_attach(fn -> not Hub.Numbers.ended?("claude:aaaa-1111") end)
      await_attach(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      refute Hub.repo().exists?(from e in Hub.Event, where: e.kind == "not_running")
    end

    test "refused before anything is written: nothing sent, nothing counted" do
      session("sa", "claude:ab-x1234", 4_200_003)
      session("sa", "claude:cd-y1234", 4_200_004)
      session("sb", "claude:eeee-5555", 4_200_005)

      {:ok, _} =
        Hub.register(%{
          name: "amp-sa",
          kind: "amp_thread",
          address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f3",
          cwd: System.tmp_dir!()
        })

      {:ok, _} = Hub.register(%{name: "gone-sa", kind: "session"})
      me = attach("sa-asker")
      before = {calls(), events()}

      refused = fn args ->
        {text, true} = call_tool(me, "ask", Map.merge(%{"request" => "hi"}, args))
        assert text =~ "nothing was sent"
        text
      end

      assert refused.(%{"to" => "sa", "session" => "9999"}) =~
               "sa has no running session 9999 (`agents` lists sa's sessions)"

      # a part shorter than 4 is no short, unless it is the whole id
      assert refused.(%{"to" => "sa", "session" => "34"}) =~
               "sa has no running session 34: a short is at least 4 characters, unless it is " <>
                 "a session's whole id"

      assert refused.(%{"to" => "sa", "session" => "1234"}) =~
               "1234 matches 2 sessions of sa: -x1234 (claude:ab-x1234), -y1234 (claude:cd-y1234); " <>
                 "give more of its id or the whole number"

      gone = refused.(%{"to" => "gone-sa", "session" => "1234"})

      assert gone =~
               "gone-sa has no session running now that the hub can tell apart (offline, or " <>
                 "its connections send no session number), so it cannot bind a call to one of " <>
                 "them; nothing was sent"

      refute gone =~ "without --session"

      assert refused.(%{"to" => "amp-sa", "session" => "1234"}) =~
               "amp-sa is run by the hub: it has no sessions to pick"

      # an integer is taken as its digits: here two sessions end with it
      assert refused.(%{"to" => "sa", "session" => 1234}) =~ "1234 matches 2 sessions of sa"
      assert refused.(%{"to" => "sa", "session" => -1}) =~ "--session needs a session"

      for bad <- ["a b", "", "  ", "a/b", String.duplicate("a", 141)],
          do: assert(refused.(%{"to" => "sa", "session" => bad}) =~ "--session needs a session")

      assert refused.(%{"to" => "sa", "session" => "x1234", "re" => 1}) =~
               "--session is not for a follow-up"

      assert refused.(%{"to" => "sa", "session" => "x1234", "replaces" => 1}) =~
               "--session is not for a follow-up"

      {text, true} =
        call_tool(me, "ask", %{"to" => ["sa", "sb"], "request" => "hi", "session" => "5555"})

      assert text =~ "--session picks a session of one name"

      assert {calls(), events()} == before

      # another machine's name: its sessions are not known here
      assert {:error, text} = Hub.pick_session(%{name: "sa@far", kind: "session"}, "1234")
      assert text =~ "sessions of another machine's names are not picked from here (sa@far)"
    end

    test "refusals count nothing against the per-minute budget" do
      old = Application.get_env(:hub, :hub)
      Application.put_env(:hub, :hub, Keyword.put(old, :max_calls_per_minute, 2))
      on_exit(fn -> Application.put_env(:hub, :hub, old) end)

      session("sa", "claude:aaaa-1111", 4_200_011)
      me = attach("sa-budget")

      for _ <- 1..3,
          do:
            {_, true} = call_tool(me, "ask", %{"to" => "sa", "request" => "hi", "session" => "9"})

      for _ <- 1..2 do
        {text, false} =
          call_tool(me, "ask", %{"to" => "sa", "request" => "hi", "session" => "1111"})

        assert asked(text).to_session == "claude:aaaa-1111"
      end

      # the control: the budget is 2, and is spent now
      assert {_, true} = call_tool(me, "ask", %{"to" => "sa", "request" => "hi"})
    end

    test "the nothing-listening warning is about the picked session alone" do
      session("se", "claude:aaaa-1111", 4_200_012, push: true)
      session("se", "claude:bbbb-2222", 4_200_013)
      me = attach("se-asker")

      assert %{"warning" => warning} = deaf = result(me, %{"to" => "se", "session" => "2222"})

      assert warning =~
               ~r/\AThis hub has seen no listener of se's session \S+ \(since it started at \d\d:\d\d UTC\): it sees this at its next `inbox` read/

      # `status` too: that session's listening, not the name's (whose other session pushes)
      {json, false} = call_tool(me, "status", %{"call_id" => asked(deaf["text"]).id})

      assert %{"listening" => "none", "callee" => %{"state" => "no_listener"}} =
               JSON.decode!(json)

      assert result(me, %{"to" => "se", "session" => "1111"})["warning"] =~
               ~r/\Ase's session \S+ takes requests by push: this goes to it now\./

      # the control: unbound, the name's push counts
      assert result(me, %{"to" => "se"})["warning"] ==
               "se takes requests by push: this goes to it now."
    end

    test "a follow-up bound to a session gets the same warning as --session" do
      session("sg", "claude:aaaa-1111", 4_200_019, push: true)
      session("sg", "claude:bbbb-2222", 4_200_020)
      me = attach("sg-asker")

      bound = result(me, %{"to" => "sg", "session" => "2222"})
      deaf = asked(bound["text"])

      assert bound["warning"] =~
               "): it sees this at its next `inbox` read, or at its turn's end if its hub hooks listen."

      loud = asked(result(me, %{"to" => "sg", "session" => "1111"})["text"])

      for {args, re} <- [{%{"re" => deaf.id}, deaf}, {%{"replaces" => deaf.id}, deaf}] do
        r = result(me, args)
        m = asked(r["text"])
        assert {m.to_session, m.re_call_id} == {"claude:bbbb-2222", re.id}
        # the --session call's warning, word for word but for the call's number
        assert String.replace(r["warning"], "call #{m.id}", "call M") ==
                 String.replace(bound["warning"], "call #{deaf.id}", "call M"),
               "#{inspect(Map.keys(args))}: #{r["warning"]}"
      end

      # the control: a follow-up bound to the session that has push has it now
      r = result(me, %{"re" => loud.id})
      assert asked(r["text"]).to_session == "claude:aaaa-1111"
      assert r["warning"] =~ "takes requests by push: this goes to it now."
    end

    test "a short id under 4 characters by itself; an id that is the end of another" do
      session("sf", "claude:ab", 4_200_014)
      session("sf", "claude:xab", 4_200_015)
      session("sf", "claude:wxyz-abcd", 4_200_016)
      session("sf", "claude:abcd", 4_200_017)
      me = attach("sf-asker")

      {text, false} = call_tool(me, "ask", %{"to" => "sf", "request" => "hi", "session" => "ab"})
      assert asked(text).to_session == "claude:ab"

      # "abcd" is one session's whole id and the end of another's: the whole id wins
      {text, false} =
        call_tool(me, "ask", %{"to" => "sf", "request" => "hi", "session" => "abcd"})

      assert asked(text).to_session == "claude:abcd"
    end

    test "an MCP server's provisional number is not one to pick; the current one is" do
      session("pg", "claude:dddd-4444", 4_200_018)
      session("pg", "claude:zzzz-0000", 4_200_018, from: "start")
      me = attach("pg-asker")

      {text, true} =
        call_tool(me, "ask", %{"to" => "pg", "request" => "hi", "session" => "zzzz-0000"})

      assert text =~ "pg has no running session zzzz-0000"

      {text, false} =
        call_tool(me, "ask", %{"to" => "pg", "request" => "hi", "session" => "4444"})

      assert asked(text).to_session == "claude:dddd-4444"
    end
  end

  describe "the table" do
    @now ~U[2026-11-24 23:00:00Z]

    defp table(endpoints),
      do: AgentList.text(JSON.encode!(%{"endpoints" => endpoints, "host" => "h"}), @now)

    defp s(short, listening, started, folder \\ "~/p"),
      do: %{
        "session" => "claude:x-" <> short,
        "short" => short,
        "harness" => "claude",
        "listening" => listening,
        "started" => started,
        "folder" => folder
      }

    test "a SESSION column: the short number for one session, a line each for several" do
      text =
        table([
          %{
            "name" => "pa",
            "kind" => "session",
            "harness" => "claude",
            "listening" => "waiting",
            "online" => true,
            "folder" => "~/p",
            "sessions" => [
              s("9a41", "waiting", "2026-11-24T20:58:00Z"),
              s("03be", "none", "2026-11-24T22:41:00Z")
            ]
          },
          %{
            "name" => "solo",
            "kind" => "session",
            "harness" => "amp",
            "listening" => "push",
            "online" => true,
            "folder" => "~/q",
            "sessions" => [s("7c1d", "push", "2026-11-24T22:59:30Z", "~/q")]
          },
          %{
            "name" => "gone",
            "kind" => "session",
            "online" => false,
            "last_seen_at" => "2026-11-24T22:00:00Z"
          }
        ])

      assert text ==
               Enum.join(
                 [
                   "NAME  SESSION  HARNESS  LISTENING  WAITING  FOLDER  LAST SEEN",
                   "pa    2 below  claude   waiting    -        ~/p     online",
                   "  └   9a41     claude   waiting             ~/p     started 2 h ago",
                   "  └   03be     claude   none                ~/p     started 19 min ago",
                   "solo  7c1d     amp      push       -        ~/q     online",
                   "gone  -        -        -          -        -       1 h ago"
                 ],
                 "\n"
               )
    end

    test "a TITLE column when a session has one: cleaned and cut to fit a line" do
      long = "fix the parser for nested quotes in very long lines of input"

      text =
        table([
          %{
            "name" => "pa",
            "kind" => "session",
            "harness" => "amp",
            "listening" => "push",
            "online" => true,
            "folder" => "~/p",
            "sessions" => [
              Map.put(s("9a41", "push", "2026-11-24T20:58:00Z"), "description", long),
              Map.put(s("03be", "none", "2026-11-24T22:41:00Z"), "description", "red\e[31m")
            ]
          },
          %{
            "name" => "solo",
            "kind" => "session",
            "harness" => "claude",
            "listening" => "push",
            "online" => true,
            "folder" => "~/q",
            "sessions" => [
              Map.put(s("7c1d", "push", "2026-11-24T22:59:30Z"), "description", "one")
            ]
          },
          %{"name" => "bare", "kind" => "session", "online" => true}
        ])

      cut = String.slice(long, 0, 39) <> "…"

      # the escape sequence dropped as in every cell; the name rows show a lone session's title
      assert text ==
               Enum.join(
                 [
                   "NAME  SESSION  HARNESS  LISTENING  WAITING  FOLDER  LAST SEEN           TITLE",
                   "pa    2 below  amp      push       -        ~/p     online",
                   "  └   9a41     claude   push                ~/p     started 2 h ago     " <>
                     cut,
                   "  └   03be     claude   none                ~/p     started 19 min ago  red",
                   "solo  7c1d     claude   push       -        ~/q     online              one",
                   "bare  -        -        -          -        -       online"
                 ],
                 "\n"
               )

      assert String.length(cut) == 40
    end

    test "TITLE: only where a session has one; a lone untitled row; 40 kept, 41 cut" do
      forty = String.duplicate("t", 40)

      text =
        table([
          %{
            "name" => "pa",
            "kind" => "session",
            "online" => true,
            "sessions" => [
              Map.put(s("9a41", "push", nil), "description", forty),
              s("03be", "none", nil)
            ]
          },
          %{
            "name" => "solo",
            "kind" => "session",
            "online" => true,
            "sessions" => [s("7c1d", "push", nil)]
          },
          %{
            "name" => "more",
            "kind" => "session",
            "online" => true,
            "sessions" => [
              Map.put(s("5e5e", "push", nil), "description", forty <> "u")
            ]
          }
        ])

      lines = String.split(text, "\n")
      assert Enum.at(lines, 2) |> String.ends_with?(forty)
      # no start given: "-"; no title: nothing after it
      assert Enum.at(lines, 3) |> String.ends_with?("~/p     -")
      assert Enum.at(lines, 4) |> String.ends_with?("online")
      assert Enum.at(lines, 5) |> String.ends_with?(String.duplicate("t", 39) <> "…")
      refute Enum.any?(lines, &String.ends_with?(&1, " "))
    end

    test "a BLOCK column when a session has a Rex pane's block: its first 8 hex digits" do
      text =
        table([
          %{
            "name" => "pa",
            "kind" => "session",
            "harness" => "claude",
            "listening" => "push",
            "online" => true,
            "folder" => "~/p",
            "sessions" => [
              Map.put(
                s("9a41", "push", "2026-11-24T20:58:00Z"),
                "block",
                "block:01a2b10c-0000-7000-8000-0000000b10c1"
              ),
              s("03be", "none", "2026-11-24T22:41:00Z")
            ]
          },
          %{
            "name" => "solo",
            "kind" => "session",
            "harness" => "claude",
            "listening" => "push",
            "online" => true,
            "folder" => "~/q",
            "sessions" => [
              Map.put(
                s("7c1d", "push", "2026-11-24T22:59:30Z", "~/q"),
                "block",
                "block:9C0FFEE1-12"
              )
            ]
          },
          %{
            "name" => "gone",
            "kind" => "session",
            "online" => false,
            "last_seen_at" => "2026-11-24T22:00:00Z"
          }
        ])

      assert text ==
               Enum.join(
                 [
                   "NAME  SESSION  BLOCK     HARNESS  LISTENING  ACTIVITY  WAITING  FOLDER  LAST SEEN",
                   "pa    2 below            claude   push                 -        ~/p     online",
                   "  └   9a41     01a2b10c  claude   push       unknown            ~/p     started 2 h ago",
                   "  └   03be     -         claude   none       unknown            ~/p     started 19 min ago",
                   "solo  7c1d     9c0ffee1  claude   push       unknown   -        ~/q     online",
                   "gone  -        -         -        -                    -        -       1 h ago"
                 ],
                 "\n"
               )
    end

    test "endpoints without sessions: no SESSION column" do
      text =
        table([
          %{
            "name" => "pa",
            "kind" => "session",
            "harness" => "claude",
            "listening" => "push",
            "online" => true
          }
        ])

      assert text ==
               "NAME  HARNESS  LISTENING  WAITING  FOLDER  LAST SEEN\npa    claude   push       -        -       online"
    end
  end
end
