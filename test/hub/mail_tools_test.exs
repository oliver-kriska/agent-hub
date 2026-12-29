defmodule Hub.MailToolsTest do
  # What a session's own tool calls do about its mail: a wait beside its hook listener, one
  # answer for several calls, a late answer, notes it was not shown, lines about a call, the
  # hint on what waits, and the words agents mix up. Found in 14 days of real use.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Call

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  defp put_hub_env(extra) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, extra))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp ask!(sock, to, text \\ "please") do
    {sent, false} = call_tool(sock, "ask", %{"to" => to, "request" => text})
    [_, id] = Regex.run(~r/call (\d+)/, sent)
    String.to_integer(id)
  end

  defp call(id), do: Hub.repo().get!(Call, id)

  defp set(id, fields),
    do: Hub.repo().update_all(from(c in Call, where: c.id == ^id), set: fields)

  defp ago(s), do: DateTime.add(DateTime.utc_now(), -s, :second)

  # with what it handed over marked: the tests read the call right after it
  defp inbox(sock) do
    {text, false} = call_tool(sock, "inbox", %{})
    caught_up(sock)
    JSON.decode!(text)
  end

  defp wait(sock, ref, extra) do
    send_line(
      sock,
      Map.merge(
        %{"type" => "tool", "ref" => ref, "name" => "inbox", "args" => %{"wait_seconds" => 30}},
        extra
      )
    )
  end

  defp waits(name, n) do
    eventually(fn -> length(Registry.lookup(Hub.Presence, {:waiting, name})) == n end)
  end

  defp seen(n), do: [session: n, session_from: "hook"]

  # Stop the inbox after SQLite returned its lines, before the socket installs the wait.
  # The lines SELECT reads the `$.if_idle` JSON path, unlike the other hub_calls reads.
  defp during_read(conn, sock, extra, fun) do
    barrier = make_ref()
    on_exit(fn -> :telemetry.detach(barrier) end)

    :telemetry.attach(
      barrier,
      [:hub, :repo, :query],
      fn _, _, meta, parent ->
        if self() == conn and meta.source == "hub_calls" and meta.query =~ "$.if_idle" do
          :telemetry.detach(barrier)
          # A late release must never land in Hub.Conn's normal mailbox.
          release = :erlang.alias([:reply])
          send(parent, {barrier, release})

          receive do
            ^barrier -> send(parent, {barrier, :resumed})
          after
            30_000 ->
              :erlang.unalias(release)
              send(parent, {barrier, :timeout})
          end
        end
      end,
      self()
    )

    wait(sock, "mine", extra)

    assert_receive {^barrier, release},
                   5_000,
                   "inbox did not reach the hub_calls lines SELECT ($.if_idle) within 5 seconds"

    try do
      fun.()
    after
      send(release, barrier)
      assert_receive {^barrier, result}, 5_000, "inbox read did not resume after release"
      assert result == :resumed, "inbox read barrier timed out waiting 30 seconds for release"
    end
  end

  # Wait for the actual offer, independent of the order of connections in the registry.
  defp queued_deadline(conn) do
    eventually(fn ->
      {:messages, messages} = Process.info(conn, :messages)

      Enum.find_value(messages, fn
        {:"$gen_call", _, {:offer, _, deadline, _}} -> deadline
        _ -> nil
      end)
    end)
  end

  defp say_news do
    {:ok, [line]} = Hub.say(%{from: %{name: "asker", kind: "session"}, body: "news"}, ["box"])
    Hub.show_lines([line])
    line
  end

  test "a waking line queued past its offer deadline stays unread for the next inbox" do
    put_hub_env(offer_timeout_ms: 100)
    attach("asker")
    mine = attach("box")
    [{conn, _}] = Registry.lookup(Hub.Presence, "box")
    args = %{"wait_seconds" => 30, "new_only" => true}

    line =
      during_read(conn, mine, %{"args" => args}, fn ->
        line = say_news()
        deadline = queued_deadline(conn)
        eventually(fn -> System.monotonic_time(:millisecond) > deadline end)
        line
      end)

    await_dispatches()
    refute Hub.line_shown_at(line)
    send(conn, {:wait_expired, "mine"})
    assert {"nothing new", false} = await_result(mine, "mine")
    assert [%{"text" => "news"}] = inbox(mine)["lines"]
    assert Hub.line_shown_at(line)
    refute Map.has_key?(inbox(mine), "lines")
  end

  test "a front wait still reading its inbox takes a line without waking its own hook" do
    attach("asker")
    mine = attach("box", seen("claude:front-1"))
    [{conn, _}] = Registry.lookup(Hub.Presence, "box")
    hook = attach("box", seen("claude:front-1"))
    other = attach("box", seen("claude:front-2"))
    wait(hook, "hook", %{})
    wait(other, "other", %{})
    waits("box", 2)

    during_read(conn, mine, %{"front" => true}, fn ->
      say_news()
      queued_deadline(conn)
    end)

    await_dispatches()
    assert {text, false} = await_result(mine, "mine")
    assert [%{"text" => "news"}] = JSON.decode!(text)["lines"]
    assert {text, false} = await_result(other, "other")
    assert [%{"text" => "news"}] = JSON.decode!(text)["lines"]
    assert {:error, :timeout} = recv(hook, 100)
  end

  test "a request arriving during the front read goes only to that wait" do
    asker = attach("asker")
    mine = attach("box", seen("claude:front-1"))
    [{conn, _}] = Registry.lookup(Hub.Presence, "box")
    hook = attach("box", seen("claude:front-1"))
    other = attach("box", seen("claude:front-2"))
    wait(hook, "hook", %{})
    wait(other, "other", %{})
    waits("box", 2)

    id =
      during_read(conn, mine, %{"front" => true, "ack" => true}, fn ->
        id = ask!(asker, "box")
        queued_deadline(conn)
        id
      end)

    assert {text, false} = await_result(mine, "mine")
    assert [%{"call_id" => ^id}] = JSON.decode!(text)["requests"]
    send_line(mine, %{"type" => "ack", "ref" => "mine"})
    await_dispatches()
    assert call(id).to_session == "claude:front-1"
    assert {:error, :timeout} = recv(hook, 0)
    assert {:error, :timeout} = recv(other, 0)
  end

  test "an inbox snapshot cannot take a request another reader marked before the write" do
    asker = attach("asker")
    mine = attach("box", seen("claude:front-1"))
    [{conn, _}] = Registry.lookup(Hub.Presence, "box")
    other = attach("box", seen("claude:front-2"))
    id = ask!(asker, "box")
    await_dispatches()

    during_read(conn, mine, %{"args" => %{}}, fn ->
      assert [%{"call_id" => ^id}] = inbox(other)["requests"]
      assert call(id).to_session == "claude:front-2"
    end)

    assert {text, false} = await_result(mine, "mine")
    assert JSON.decode!(text)["requests"] == []
  end

  test "the hook cannot take an unbound request listed by the front before its ack" do
    attach("asker")
    mine = attach("box", seen("claude:front-1"))
    [{conn, _}] = Registry.lookup(Hub.Presence, "box")
    hook = attach("box", seen("claude:front-1"))
    wait(hook, "hook", %{})
    waits("box", 1)

    {:ok, call} =
      Hub.call(%{from: %{name: "asker", kind: "session"}, to: "box", body: "race"},
        dispatch: :none
      )

    during_read(conn, mine, %{"front" => true, "ack" => true}, fn ->
      Hub.dispatch_async(call.id)
      queued_deadline(conn)
    end)

    assert {text, false} = await_result(mine, "mine")
    assert [%{"call_id" => id}] = JSON.decode!(text)["requests"]
    assert id == call.id
    await_dispatches()
    assert {:error, :timeout} = recv(hook, 0)
    send_line(mine, %{"type" => "ack", "ref" => "mine"})
    caught_up(mine)
    assert call(id).to_session == "claude:front-1"
  end

  test "a front read that outlasts the offer leaves the line to the hook" do
    put_hub_env(offer_timeout_ms: 100)
    attach("asker")
    mine = attach("box", seen("claude:front-1"))
    [{conn, _}] = Registry.lookup(Hub.Presence, "box")
    hook = attach("box", seen("claude:front-1"))
    wait(hook, "hook", %{})
    waits("box", 1)

    during_read(conn, mine, %{"front" => true}, fn ->
      say_news()
      deadline = queued_deadline(conn)
      put_hub_env(offer_timeout_ms: 5_000)
      eventually(fn -> System.monotonic_time(:millisecond) > deadline end)
    end)

    assert {text, false} = await_result(hook, "hook")
    assert [%{"text" => "news"}] = JSON.decode!(text)["lines"]
    await_dispatches()
    assert [{^conn, "mine"}] = Registry.lookup(Hub.Presence, {:front, "box"})
    assert {:error, :timeout} = recv(mine, 0)
  end

  test "an immediate reply and a failed read drop only their own front; timeout ends the last" do
    attach("asker")
    mine = attach("box", seen("claude:front-1"))
    [{conn, _}] = Registry.lookup(Hub.Presence, "box")
    wait(mine, "first", %{"front" => true})
    waits("box", 1)
    assert [{^conn, "first"}] = Registry.lookup(Hub.Presence, {:front, "box"})

    # Stored, but not offered to the first wait.
    {:ok, [_]} = Hub.say(%{from: %{name: "asker", kind: "session"}, body: "stored"}, ["box"])
    wait(mine, "found", %{"front" => true})
    assert {text, false} = await_result(mine, "found")
    assert [%{"text" => "stored"}] = JSON.decode!(text)["lines"]
    caught_up(mine)
    assert [{^conn, "first"}] = Registry.lookup(Hub.Presence, {:front, "box"})

    ExUnit.CaptureLog.capture_log(fn ->
      Hub.repo().query!("CREATE TEMP TABLE hub_calls (id INTEGER)")

      try do
        wait(mine, "failed", %{"front" => true})
        assert {_, true} = await_result(mine, "failed")
      after
        Hub.repo().query!("DROP TABLE temp.hub_calls")
      end
    end)

    assert [{^conn, "first"}] = Registry.lookup(Hub.Presence, {:front, "box"})
    send(conn, {:wait_expired, "first"})
    assert {"inbox is empty", false} = await_result(mine, "first")
    assert [] = Registry.lookup(Hub.Presence, {:front, "box"})
  end

  test "closing during the read drops the front without advertising a wait early" do
    mine = attach("box", seen("claude:front-1"))
    [{conn, _}] = Registry.lookup(Hub.Presence, "box")
    monitor = Process.monitor(conn)

    during_read(conn, mine, %{"front" => true}, fn ->
      assert [{^conn, "mine"}] = Registry.lookup(Hub.Presence, {:front, "box"})
      assert Hub.Presence.listening("box") == "none"
      refute Hub.Presence.listened("box", "claude:front-1")
      :gen_tcp.close(mine)
    end)

    assert_receive {:DOWN, ^monitor, :process, ^conn, _}, 2_000
    eventually(fn -> Registry.lookup(Hub.Presence, {:front, "box"}) == [] end)
  end

  describe "a local person's mailbox" do
    setup do
      secret = String.duplicate("x", 43)

      add = %{
        "name" => "reader-one",
        "terminal" => true,
        "harness" => "cli",
        "secret" => secret,
        "dry_run" => false
      }

      assert :ok = Hub.Tools.add_person(add)
      %{terminal: [harness: "cli", terminal: true, secret: secret], add: add}
    end

    test "an ordinary registration cannot create a person or convert an existing name", %{
      add: add
    } do
      for label <- ["person", " Person "] do
        assert {:error, _} = Hub.register(%{name: "pretend", kind: "session", harness: label})
        assert {:rejected, _} = attach("pretend", harness: label)
      end

      assert {:error, _} = Hub.register(%{name: "reader-one", kind: "session", harness: "amp"})
      assert {:error, _} = Hub.Tools.add_person(%{add | "name" => "other", "terminal" => false})
      assert {:ok, _} = Hub.register_session("occupied")
      assert {:error, _} = Hub.Tools.add_person(%{add | "name" => "occupied"})
      assert {:error, _} = Hub.Tools.add_person(%{add | "name" => "occupied", "dry_run" => true})
    end

    test "a person's secret path is reserved regardless of case on either registration order", %{
      add: add
    } do
      assert {:rejected, _} = attach("Reader-One")
      assert {:error, _} = Hub.register_session("READER-one")
      assert {:error, _} = Hub.resolve("Reader-One")

      agent = %{
        "pid" => 4_000_000,
        "started" => "Thu Jan  1 00:00:00 1970",
        "base" => "Reader-One"
      }

      assert {_, %{"name" => "Reader-One-2"}} = attach_welcome(nil, agent: agent)

      assert {:ok, _} = Hub.register_session("Occupied")

      for dry <- [true, false] do
        assert {:error, _} = Hub.Tools.add_person(%{add | "name" => "occupied", "dry_run" => dry})
      end

      assert {:ok, _} = Hub.register_session("occupied")
    end

    test "a rejected registration never leaves a person without a usable secret", %{add: add} do
      Hub.repo().query!("""
      CREATE TEMP TRIGGER refuse_registration BEFORE INSERT ON hub_events
      WHEN NEW.kind='endpoint_registered' BEGIN SELECT RAISE(ABORT, 'refused'); END
      """)

      {:ok, sock} =
        :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
          :binary,
          packet: :line,
          active: false
        ])

      send_line(sock, Map.merge(add, %{"type" => "person_add", "name" => "reader-two"}))
      assert %{"type" => "rejected"} = recv(sock)
      Hub.repo().query!("DROP TRIGGER temp.refuse_registration")
      assert {:error, _} = Hub.resolve("reader-two")
      assert :ok = Hub.Tools.add_person(%{add | "name" => "reader-two"})
    end

    test "a peer cannot distinguish a person from an unknown name" do
      assert {:error, reason} = Hub.resolve("missing")
      hidden = String.replace(reason, "missing", "reader-one")

      assert {:error, ^hidden} =
               Hub.call(%{
                 from: %{name: "sender@away", kind: "peer"},
                 to: "reader-one",
                 body: "local?"
               })
    end

    test "even with the file secret, old clients, agents, listeners and takeovers cannot attach",
         %{terminal: opts} do
      old = Keyword.delete(opts, :terminal)
      assert is_port(attach("ordinary", old))
      original = Hub.repo().get_by!(Hub.Endpoint, name: "reader-one")

      for extra <- [
            [terminal: nil],
            [terminal: nil, register: false],
            [harness: "amp"],
            [push: true],
            [role: "listener"],
            [role: "mcp"],
            [session: "claude:one"],
            [listen: true],
            [holder: true],
            [shared: true],
            [takeover: true],
            [secret: nil]
          ] do
        assert {:rejected, %{"reason" => why}} = attach("reader-one", Keyword.merge(opts, extra))
        assert why =~ "person"
      end

      assert Hub.repo().get_by!(Hub.Endpoint, name: "reader-one") == original
      reader = attach("reader-one", opts)
      assert {_, true} = call_tool(reader, "listen", %{})
      assert {_, true} = call_tool(reader, "inbox", %{"wait_seconds" => 10})
      assert Hub.Presence.listening("reader-one") == "none"
      assert Hub.repo().get_by!(Hub.Endpoint, name: "reader-one").harness == "person"
    end

    test "a question waits without retries or notices; the answer still reaches the caller", %{
      terminal: opts
    } do
      caller = attach("writer")

      ref =
        tool(caller, "ask", %{
          "to" => "reader-one",
          "request" => "Which day?",
          "deadline_s" => 18_000
        })

      assert %{
               "ref" => ^ref,
               "callee" => %{"state" => "person"},
               "warning" => warning,
               "text" => sent
             } = recv(caller)

      [_, raw] = Regex.run(~r/call (\d+)/, sent)
      id = String.to_integer(raw)
      deadline = call(id).deadline_at
      assert warning =~ "reader-one is a person"
      assert warning =~ Calendar.strftime(deadline, "%Y-%m-%d %H:%M UTC")
      assert {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "next week"})
      reader = attach("reader-one", opts)
      Hub.wake("reader-one", nil, :in_order)
      for seconds <- [301, 7201, 15_000], do: Hub.sweep(ago(-seconds))

      assert %Call{status: "pending", next_attempt_at: nil, attempts: 0, undelivered_at: nil} =
               call(id)

      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      status = JSON.decode!(text)
      assert status["callee"]["sentence"] == warning
      assert status["next_move"] =~ "check their mailbox"
      refute Map.has_key?(status, "listening")
      assert [%{"call_id" => ^id}] = inbox(reader)["requests"]
      assert [%{shown: true}] = Hub.notes([id])
      {text, false} = call_tool(caller, "status", %{"call_id" => id})
      assert %{"status" => "delivered", "callee" => %{"state" => "person"}} = JSON.decode!(text)
      assert {_, false} = call_tool(reader, "answer", %{"call_id" => id, "text" => "Tuesday"})
      assert [%{"call_id" => ^id, "answer" => "Tuesday"}] = inbox(caller)["answers"]
    end

    test "only an unscheduled question to a person skips the undelivered notice" do
      caller = attach("writer")
      {:ok, _} = Hub.register_session("ordinary")
      attrs = %{from: %{name: "writer", kind: "session"}, body: "When?"}

      {:ok, [ordinary, manual]} =
        Hub.call_many(attrs, ["ordinary", "reader-one"], dispatch: :none)

      set(ordinary.id, next_attempt_at: nil)
      # A question already pending when the hub upgraded still has a scheduled retry.
      earlier = ask!(caller, "reader-one")
      set(earlier, next_attempt_at: ago(-600))
      Hub.sweep(ago(-301))

      notices = inbox(caller)["undelivered"] || []
      assert Enum.sort(Enum.map(notices, & &1["call_id"])) == [ordinary.id, earlier]
      assert is_nil(call(manual.id).undelivered_at)
    end

    test "manual questions stay open without overdue warnings and protect the name until answered",
         %{terminal: opts} do
      caller = attach("writer")
      reader = attach("reader-one", opts)
      id = ask!(caller, "reader-one")
      set(id, inserted_at: ago(4000))

      for phase <- ["pending", "delivered"] do
        if phase == "delivered" do
          assert [%{"call_id" => ^id}] = inbox(reader)["requests"]
          set(id, delivered_at: ago(2000))
        end

        {text, false} = call_tool(caller, "status", %{})
        assert %{"open_calls" => [%{"call_id" => ^id}], "overdue" => []} = JSON.decode!(text)
        assert {:error, reason} = Hub.unregister("reader-one")
        assert reason =~ "open"
      end

      assert {_, false} = call_tool(reader, "answer", %{"call_id" => id, "text" => "yes"})
      outgoing = ask!(reader, "writer")
      assert {:error, _} = Hub.unregister("reader-one")
      assert {_, false} = call_tool(reader, "cancel", %{"call_id" => outgoing})
      assert {:ok, _} = Hub.unregister("reader-one")
    end

    test "the caller receives expiry and can get a late answer from a person", %{terminal: opts} do
      caller = attach("writer", seen("claude:late-1"))
      id = ask!(caller, "reader-one")
      set(id, deadline_at: ago(60))
      Hub.sweep()
      assert [%{"call_id" => ^id, "status" => "expired"}] = inbox(caller)["answers"]
      reader = attach("reader-one", opts)
      assert {_, false} = call_tool(reader, "answer", %{"call_id" => id, "text" => "later"})
      assert [%{"call_id" => ^id, "answer" => "later"}] = inbox(caller)["answers"]
    end

    test "a line to a person names inbox, not a missing listener", %{terminal: opts} do
      caller = attach("writer")
      ref = tool(caller, "say", %{"to" => "reader-one", "text" => "FYI"})
      assert %{"ref" => ^ref, "warning" => warning} = recv(caller)
      assert warning =~ "person"
      assert warning =~ "inbox"
      reader = attach("reader-one", opts)
      assert [%{"text" => "FYI"}] = inbox(reader)["lines"]

      for option <- ["quiet", "if_idle"] do
        {text, false} =
          call_tool(caller, "say", %{"to" => "reader-one", "text" => "FYI", option => true})

        assert text =~ "only in `inbox`"
        assert [%{"text" => "FYI", "quiet" => true}] = inbox(reader)["lines"]
      end
    end

    test "a mixed ask still reaches the agent; pending questions can expire or be cancelled" do
      caller = attach("writer")
      agent = attach("partner", push: true)

      ref =
        tool(caller, "ask", %{
          "to" => ["reader-one", "partner"],
          "request" => "When?",
          "wait_seconds" => 30
        })

      assert %{"ref" => ^ref, "type" => "accepted", "call_ids" => [person_id, agent_id]} =
               recv(caller)

      assert %{"meta" => %{"call_id" => raw}} = await_event(agent)
      assert raw == to_string(agent_id)
      assert is_nil(call(person_id).next_attempt_at)
      other = attach("another")
      cancel = ask!(other, "reader-one")
      assert {_, true} = call_tool(other, "cancel", %{"call_id" => person_id})
      assert {_, false} = call_tool(other, "cancel", %{"call_id" => cancel})
      set(person_id, deadline_at: ago(1))
      Hub.sweep()
      assert call(person_id).status == "expired"
      assert call(cancel).status == "cancelled"
    end
  end

  describe "a wait beside the session's own listener (front)" do
    setup do
      hook = attach("box", seen("claude:front-1"))
      mine = attach("box", seen("claude:front-1"))
      wait(hook, "hook", %{"ack" => true})
      wait(mine, "mine", %{"ack" => true, "front" => true})
      waits("box", 2)
      %{hook: hook, mine: mine, asker: attach("asker")}
    end

    test "takes what comes alone; the listener gets the next", ctx do
      first = ask!(ctx.asker, "box", "for the agent")
      assert {text, false} = await_result(ctx.mine, "mine")
      assert text =~ "for the agent"
      send_line(ctx.mine, %{"type" => "ack", "ref" => "mine"})
      assert {:error, :timeout} = recv(ctx.hook, 300)
      eventually(fn -> call(first).status == "delivered" end)

      ask!(ctx.asker, "box", "for the hook")
      assert {text, false} = await_result(ctx.hook, "hook")
      assert text =~ "for the hook"
    end

    test "gone without its ack: the listener gets it", ctx do
      ask!(ctx.asker, "box", "for the agent")
      assert {_, false} = await_result(ctx.mine, "mine")
      :gen_tcp.close(ctx.mine)
      assert {text, false} = await_result(ctx.hook, "hook")
      assert text =~ "for the agent"
    end

    test "does not keep a line from another session of the name", ctx do
      other = attach("box", seen("claude:front-2"))
      wait(other, "other", %{"ack" => true})
      waits("box", 3)
      {_, false} = call_tool(ctx.asker, "say", %{"to" => "box", "text" => "to all"})
      assert {text, false} = await_result(ctx.mine, "mine")
      assert text =~ "to all"
      assert {:error, :timeout} = recv(ctx.hook, 300)
    end
  end

  test "the welcome names what this hub takes" do
    {_sock, welcome} = attach_welcome("flags")
    assert %{"front_wait" => true, "say_re" => true, "answer_also" => true} = welcome
  end

  describe "a line about a call (say with re)" do
    test "a name alone needs an explicit recipient" do
      a = attach("alice")
      b = attach("bob")
      id = ask!(a, "bob")
      args = %{"re" => id, "text" => "bob"}
      assert {reply, true} = call_tool(a, "say", args)
      assert reply =~ "say --re #{id} bob bob"
      assert reply =~ "nothing was sent"
      assert {_, false} = call_tool(a, "say", Map.put(args, "to", "bob"))
      assert [%{"re" => ^id, "text" => "bob"}] = inbox(b)["lines"]
    end

    test "either side says it, with the name left out" do
      a = attach("alice")
      b = attach("bob")
      id = ask!(a, "bob")
      inbox(b)

      assert {reply, false} = call_tool(b, "say", %{"re" => id, "text" => "half done"})
      assert reply =~ ~r/line sent: \d+ to alice \(about call #{id}\)/
      assert [%{"re" => ^id, "text" => "half done"}] = inbox(a)["lines"]

      assert {reply, false} = call_tool(a, "say", %{"re" => id, "text" => "no hurry"})
      assert reply =~ "to bob"
      assert [%{"re" => ^id, "text" => "no hurry"}] = inbox(b)["lines"]
      assert call(id).status == "delivered"
    end

    test "refused for a stranger, for another name, and for no such call" do
      a = attach("alice")
      attach("bob")
      c = attach("carol")
      id = ask!(a, "bob")

      assert {text, true} = call_tool(c, "say", %{"re" => id, "text" => "x"})
      assert text =~ "call #{id} is not yours: alice sent it to bob"
      assert {text, true} = call_tool(a, "say", %{"to" => "carol", "re" => id, "text" => "x"})
      assert text =~ "call #{id} is between you and bob"
      assert {"no call 999999", true} == call_tool(a, "say", %{"re" => 999_999, "text" => "x"})
    end

    test "waits for the session with the call, and goes to any once that one is gone" do
      a = attach("alice")
      w = attach("bob", seen("claude:line-1"))
      id = ask!(a, "bob")
      inbox(w)
      assert call(id).to_session == "claude:line-1"
      other = attach("bob", seen("claude:line-2"))

      {reply, false} = call_tool(a, "say", %{"re" => id, "text" => "for the first"})
      [_, line] = Regex.run(~r/line sent: (\d+)/, reply)
      line = String.to_integer(line)
      assert call(line).to_session == "claude:line-1"
      refute Map.has_key?(inbox(other), "lines")

      :gen_tcp.close(w)
      :ets.delete_all_objects(Hub.Numbers)
      set(line, inserted_at: ago(120))
      eventually(fn -> not Hub.seen_again?("claude:line-1") end)

      # After a restart the line is old, but the session may still reconnect. The first
      # tick expires overdue calls without offering another session their lines.
      set(id, deadline_at: ago(1))
      pid = start_supervised!({Hub.Sweeper, interval_ms: 3_600_000, numbers_ms: false, oban: nil})
      send(pid, :sweep)
      :sys.get_state(pid)
      assert call(id).status == "expired"
      assert call(line).to_session == "claude:line-1"
      refute Map.has_key?(inbox(other), "lines")

      Hub.sweep()
      assert call(line).to_session == nil
    end
  end

  describe "answer" do
    test "with also: one text closes several calls of the same caller" do
      a = attach("alice")
      b = attach("bob")
      [one, two, three] = for t <- ~w(1 2 3), do: ask!(a, "bob", t)
      inbox(b)

      assert {reply, false} =
               call_tool(b, "answer", %{"call_id" => one, "text" => "all", "also" => [two, three]})

      assert reply =~ "It also answers #{two}, #{three}"
      assert Enum.map([one, two, three], &call(&1).status) == ~w(answered answered answered)
      assert call(two).answer =~ "Answered together with call #{one}"

      assert [%{"call_id" => ^one, "answer" => text}] = inbox(a)["answers"]
      assert text =~ "[hub: this also answers your calls #{two}, #{three}]"
      assert inbox(a)["answers"] == []
    end

    test "with also: all or none" do
      a = attach("alice")
      b = attach("bob")
      c = attach("carol")
      one = ask!(a, "bob")
      other = ask!(c, "bob")
      closed = ask!(a, "bob")
      {_, false} = call_tool(b, "answer", %{"call_id" => closed, "text" => "done"})

      for {also, why} <- [
            {[other], "call #{other} is from carol, not alice"},
            {[closed], "call #{closed} in `also` is already answered"},
            {[999_999], "no call 999999"}
          ] do
        args = %{"call_id" => one, "text" => "x", "also" => also}
        assert {text, true} = call_tool(b, "answer", args)
        assert text =~ why
        assert text =~ "nothing was answered"
        assert call(one).status == "pending"
      end
    end

    test "with also, at the size limit: the callee's text is cut, never the hub's line" do
      a = attach("alice")
      b = attach("bob")
      [one, two] = for t <- ~w(1 2), do: ask!(a, "bob", t)
      long = String.duplicate("ž", 100_000)
      args = %{"call_id" => one, "text" => long, "also" => [two]}
      assert {_, false} = call_tool(b, "answer", args)

      kept = call(one).answer
      assert byte_size(kept) in 199_990..200_000
      assert String.valid?(kept)
      assert kept =~ "[truncated by the hub: the answer was 200000 bytes]"
      assert String.ends_with?(kept, "[hub: this also answers your calls #{two}]")
    end

    test "to a call that expired while its callee worked on it is handed back late" do
      a = attach("alice", seen("claude:late-1"))
      b = attach("bob")
      id = ask!(a, "bob")
      inbox(b)
      set(id, deadline_at: ago(60))
      Hub.sweep()
      assert call(id).status == "expired"
      inbox(a)

      assert {reply, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "the work"})
      assert reply =~ "handed back as a late answer"
      assert [%{"call_id" => ^id, "answer" => "the work"}] = inbox(a)["answers"]

      assert {text, true} = call_tool(b, "answer", %{"call_id" => id, "text" => "again"})
      assert text =~ "call #{id} is already answered"
      assert text =~ "`hub say --re #{id} TEXT`"
    end

    # the name is all that is known of such an asker, and another session may have it by now
    test "to an expired call of a session with no number is refused" do
      a = attach("alice")
      b = attach("bob")
      id = ask!(a, "bob")
      inbox(b)
      set(id, deadline_at: ago(60))
      Hub.sweep()
      inbox(a)
      handed = call(id).answer_delivered_at
      assert handed

      assert {text, true} = call_tool(b, "answer", %{"call_id" => id, "text" => "the work"})
      assert text =~ "call #{id} is already expired"
      assert %{status: "expired", answer_delivered_at: ^handed} = call(id)
      assert inbox(a)["answers"] == []
    end

    test "to a call that expired long ago is refused" do
      a = attach("alice", seen("claude:late-2"))
      b = attach("bob")
      id = ask!(a, "bob")
      set(id, deadline_at: ago(8 * 86_400))
      Hub.sweep()
      assert {text, true} = call_tool(b, "answer", %{"call_id" => id, "text" => "x"})
      assert text =~ "already expired"
    end

    test "says which notes the callee had not been shown, to both sides" do
      a = attach("alice")
      b = attach("bob")
      id = ask!(a, "bob")
      inbox(b)
      {_, false} = call_tool(a, "note", %{"call_id" => id, "text" => "use main, not dev"})

      assert {reply, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "on dev"})
      assert reply =~ "use main, not dev"
      assert [%{"answer" => text}] = inbox(a)["answers"]
      assert text =~ "1 of your notes on this call had not been shown"
      assert Enum.all?(Hub.notes([id]), & &1.shown)
    end

    test "says nothing of a note its session read with status; another session's look counts not" do
      a = attach("alice")
      b = attach("bob", seen("claude:notes-1"))
      other = attach("bob", seen("claude:notes-2"))
      id = ask!(a, "bob")
      inbox(b)
      assert call(id).to_session == "claude:notes-1"
      {_, false} = call_tool(a, "note", %{"call_id" => id, "text" => "use main, not dev"})

      for reader <- [a, other] do
        assert {text, false} = call_tool(reader, "status", %{"call_id" => id})
        assert text =~ "use main, not dev"
        assert [%{shown: false}] = Hub.notes([id])
      end

      assert {text, false} = call_tool(b, "status", %{"call_id" => id})
      assert [%{"text" => "use main, not dev", "shown" => false}] = JSON.decode!(text)["notes"]
      assert [%{shown: true}] = Hub.notes([id])

      assert {_, false} = call_tool(b, "answer", %{"call_id" => id, "text" => "on main"})
      assert [%{"answer" => "on main"}] = inbox(a)["answers"]
    end
  end

  describe "what a tool's result adds" do
    test "a sending tool names what has waited for a while, and only then" do
      a = attach("alice")
      b = attach("bob")
      id = ask!(a, "bob")
      assert {reply, false} = call_tool(b, "say", %{"to" => "alice", "text" => "hi"})
      refute reply =~ "Waiting for you"

      set(id, inserted_at: ago(60))
      assert {reply, false} = call_tool(b, "say", %{"to" => "alice", "text" => "hi"})
      assert reply =~ "Waiting for you on the hub: requests to answer: #{id} from alice."
      assert reply =~ "Call `inbox` to read it."
      assert {reply, false} = call_tool(b, "whoami", %{})
      refute reply =~ "Waiting for you"
    end

    test "status lists the answers handed over lately, and those that wait" do
      a = attach("alice")
      b = attach("bob")
      one = ask!(a, "bob")
      {_, false} = call_tool(b, "answer", %{"call_id" => one, "text" => "first\nsecond"})
      {text, false} = call_tool(a, "status", %{})
      assert JSON.decode!(text)["answers_waiting"] == [one]

      inbox(a)
      {text, false} = call_tool(a, "status", %{})
      status = JSON.decode!(text)
      refute Map.has_key?(status, "answers_waiting")

      assert [%{"call_id" => ^one, "to" => "bob", "answer" => "first" <> _}] =
               status["answered_lately"]
    end

    test "an ask whose text wants no answer is told of tell" do
      a = attach("alice")
      attach("bob")
      args = %{"to" => "bob", "request" => "Merged. No reply needed."}
      assert {reply, false} = call_tool(a, "ask", args)
      assert reply =~ "send such a message with `tell`"
      assert {reply, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "Merge it?"})
      refute reply =~ "`tell`"
    end

    test "a long request listed again after a while is its beginning" do
      a = attach("alice")
      b = attach("bob")
      id = ask!(a, "bob", String.duplicate("long ", 600))
      assert [first] = inbox(b)["requests"]
      refute Map.has_key?(first, "request_cut")
      eventually(fn -> call(id).status == "delivered" end)
      set(id, delivered_at: ago(700))

      assert %{"requests" => [again], "note" => note} = inbox(b)
      assert %{"request_cut" => true, "request_bytes" => 3000} = again
      assert String.length(again["request"]) == 601
      assert note =~ "`status` with its call_id shows it whole"
    end
  end

  test "the argument names agents mix up are taken; the right one wins" do
    a = attach("alice")
    b = attach("bob")
    assert {sent, false} = call_tool(a, "ask", %{"to" => "bob", "text" => "by text"})
    [_, id] = Regex.run(~r/call (\d+)/, sent)
    id = String.to_integer(id)
    assert call(id).body == "by text"
    inbox(b)

    args = %{"call_id" => id, "answer" => "by answer"}
    assert {_, false} = call_tool(b, "answer", args)
    assert call(id).answer == "by answer"

    assert {sent, false} =
             call_tool(a, "ask", %{"to" => "bob", "request" => "right", "message" => "wrong"})

    [_, id] = Regex.run(~r/call (\d+)/, sent)
    assert call(String.to_integer(id)).body == "right"
  end

  test "a refused ask at the limit of open calls lists them" do
    put_hub_env(max_open_calls: 2)
    a = attach("alice")
    attach("bob")
    [one, two] = for _ <- 1..2, do: ask!(a, "bob")
    assert {text, true} = call_tool(a, "ask", %{"to" => "bob", "request" => "x"})
    assert text =~ "#{one} to bob (0 min), #{two} to bob (0 min)"
    assert {_, false} = call_tool(a, "say", %{"to" => "bob", "text" => "a line still goes"})
  end

  test "a refused batch lists only calls that survive rollback" do
    put_hub_env(max_open_calls: 2)
    a = attach("alice")
    for name <- ~w(bob carol dave), do: attach(name)
    args = %{"to" => ~w(bob carol dave), "request" => "please"}
    assert {text, true} = call_tool(a, "ask", args)
    assert text =~ "to dave: too many open calls from alice"
    refute text =~ "cancel"
    refute text =~ "to bob"

    id = ask!(a, "bob")
    assert {text, true} = call_tool(a, "ask", %{args | "to" => ~w(carol dave)})
    assert text =~ "too many open calls from alice (1)"
    assert text =~ "#{id} to bob"
    refute text =~ "to carol"
  end

  test "a refusal at the open-call or the hop limit is in the ledger once a minute" do
    refused = fn ->
      Hub.repo().all(
        from e in Hub.Event,
          where: e.kind == "call_refused",
          order_by: e.id,
          select: {e.meta["limited"], e.meta["to"], e.meta["reason"]}
      )
    end

    put_hub_env(max_open_calls: 1)
    a = attach("lim-a")
    b = attach("lim-b")
    ask!(a, "lim-b")
    for _ <- 1..2, do: {_, true} = call_tool(a, "ask", %{"to" => "lim-b", "request" => "more"})
    assert refused.() == [{"lim-a", "lim-b", "open_limit"}]

    put_hub_env(max_open_calls: 20, max_hops: 1)
    inbox(b)
    {_, true} = call_tool(b, "ask", %{"to" => "lim-a", "request" => "one hop too many"})
    assert List.last(refused.()) == {"lim-b", "lim-a", "hop_limit"}
  end
end
