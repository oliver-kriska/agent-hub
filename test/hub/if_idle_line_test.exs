defmodule Hub.IfIdleLineTest do
  # `say` with `if_idle: true`: a quiet line that may wake its receiver when it sits idle. Its
  # receiver's listener is asked to look, and only what it then says of its session brings the
  # line at once; whatever else happens it stays a quiet line, and its sender is told why. Here
  # the listener is this test; the real one (`hub wait-hook`) is tested in `wait_hook_test.exs`.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Event

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [HubIdle, Next]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @w "claude:w"
  @look Hub.Tools.look_text()

  setup_all do
    compile_client!(@script)
    :ok
  end

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    :sys.replace_state(Hub.WakeCap, fn _ -> %{} end)
    config(max_wakes_per_hour: 5, wake_cap_timeout_ms: 60_000)
    :ok
  end

  defp config(values) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, values))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  # a session's connection as its hook listener makes it, with its session's number
  defp listener(name \\ "w", session \\ @w),
    do: attach(name, session: session, session_from: "hook")

  # the listener's next wait, saying `said` of its session (nil: as an older client, nothing)
  defp wait(sock, said, seconds \\ 60, more \\ %{}) do
    ref = "w#{System.unique_integer([:positive])}"

    args =
      %{
        "wait_seconds" => seconds,
        "new_only" => true,
        "since" => DateTime.to_iso8601(DateTime.utc_now()),
        "if_idle" => said
      }
      |> Map.merge(more)
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    send_line(sock, %{
      "type" => "tool",
      "ref" => ref,
      "name" => "inbox",
      "args" => args,
      "ack" => true
    })

    ref
  end

  defp ack(sock, ref, shown \\ nil),
    do:
      send_line(
        sock,
        Map.reject(%{"type" => "ack", "ref" => ref, "shown" => shown}, fn {_, v} -> is_nil(v) end)
      )

  defp ended(sock, ref) do
    {text, false} = await_result(sock, ref)
    text
  end

  # sends the line; its reply comes only once the listener has looked (or `idle_told_ms` passed)
  defp say(sock, to, more \\ %{}),
    do:
      tool(sock, "say", Map.merge(%{"to" => to, "text" => "MAIN-MOVED", "if_idle" => true}, more))

  defp said(sock, ref) do
    {reply, false} = await_result(sock, ref)
    [_, id] = Regex.run(~r/line sent, if idle: (\d+)/, reply)
    {String.to_integer(id), reply}
  end

  defp status(sock, id) do
    {text, false} = call_tool(sock, "status", %{"call_id" => id})
    JSON.decode!(text)
  end

  defp shown?(id),
    do: Hub.repo().exists?(from e in Event, where: e.call_id == ^id and e.kind == "line_shown")

  defp waiting?(name) do
    Registry.lookup(Hub.Presence, name)
    |> Enum.any?(fn {conn, _} -> map_size(:sys.get_state(conn).waits) == 1 end)
  end

  defp wakes(key \\ {:session, @w}) do
    case :sys.get_state(Hub.WakeCap)[key] do
      nil -> 0
      %{wakes: wakes} -> length(wakes)
    end
  end

  describe "an idle session" do
    test "its listener is asked to look, gets the line with the quiet ones, one wake counted; the sender is told it was shown" do
      w = listener()
      me = attach("me")
      {_, false} = call_tool(me, "say", %{"to" => "w", "text" => "OLDER-QUIET", "quiet" => true})
      ref = wait(w, "ask")
      eventually(fn -> waiting?("w") end)

      sent = say(me, "w")
      # the wait ends with the hub's fixed text: neither the line's nor its sender's
      assert ended(w, ref) == @look
      refute shown?(hd(ids()))

      ref = wait(w, "idle")
      box = JSON.decode!(ended(w, ref))
      assert box["if_idle"] == true

      assert [
               %{"text" => "MAIN-MOVED", "quiet" => true, "if_idle" => true, "call_id" => id},
               %{"text" => "OLDER-QUIET", "quiet" => true} = older
             ] = box["lines"]

      refute Map.has_key?(older, "if_idle")
      # not shown before the listener says so
      refute shown?(id)
      assert wakes() == 1
      ack(w, ref)

      assert {^id, reply} = said(me, sent)
      assert reply =~ "to w. w was shown it. It owes no answer"
      assert %{"shown_at" => at, "if_idle" => true, "quiet" => true} = view = status(me, id)
      assert is_binary(at)
      refute Map.has_key?(view, "waits")

      # shown once
      ref = wait(w, "ask", 1)
      assert ended(w, ref) == "nothing new"
    end

    test "one that waits already is asked for at the next wait" do
      w = listener()
      me = attach("me")
      {id, reply} = said(me, say(me, "w"))
      assert reply =~ "nothing in w can tell the hub now whether it sits idle"
      assert ended(w, wait(w, "ask")) == @look
      ref = wait(w, "idle")
      assert ended(w, ref) =~ "MAIN-MOVED"
      ack(w, ref)
      eventually(fn -> shown?(id) end)
    end

    test "not confirmed: neither shown nor a wake spent, whether the listener declines or ends" do
      w = listener()
      me = attach("me")
      {id, _} = said(me, say(me, "w"))

      ref = wait(w, "idle")
      assert ended(w, ref) =~ "MAIN-MOVED"
      assert wakes() == 1
      # its session changed as it was to print
      ack(w, ref, [])
      caught_up(w)
      eventually(fn -> wakes() == 0 end)
      refute shown?(id)

      ref = wait(w, "idle")
      assert ended(w, ref) =~ "MAIN-MOVED"
      :gen_tcp.close(w)
      eventually(fn -> Registry.lookup(Hub.Presence, "w") == [] end)
      eventually(fn -> wakes() == 0 end)
      refute shown?(id)

      w = listener()
      ref = wait(w, "idle")
      assert ended(w, ref) =~ "MAIN-MOVED"
      ack(w, ref)
      eventually(fn -> shown?(id) end)
      assert wakes() == 1
    end

    test "confirmed in part: those shown are marked, the others stay, the wake is spent" do
      w = listener()
      me = attach("me")
      {a, _} = said(me, say(me, "w"))
      {b, _} = said(me, say(me, "w"))

      ref = wait(w, "idle")
      assert [%{"call_id" => ^a}, %{"call_id" => ^b}] = JSON.decode!(ended(w, ref))["lines"]
      ack(w, ref, [a])
      eventually(fn -> shown?(a) end)
      refute shown?(b)
      assert wakes() == 1

      ref = wait(w, "idle")
      assert [%{"call_id" => ^b}] = JSON.decode!(ended(w, ref))["lines"]
      assert wakes() == 2
    end

    test "over the wake cap it waits, its sender told; a wake freed, it comes" do
      config(max_wakes_per_hour: 1, wake_cap_timeout_ms: 60_000)
      w = listener()
      me = attach("me")
      {:ok, token, nil} = Hub.WakeCap.take({:session, @w}, "w")
      ref = wait(w, "ask")
      eventually(fn -> waiting?("w") end)

      sent = say(me, "w")
      assert ended(w, ref) == @look
      ref = wait(w, "idle", 1)
      {id, reply} = said(me, sent)
      assert reply =~ "the wake cap of w is full: it is given it once a wake is free"
      assert status(me, id)["waits"] =~ "the wake cap of w is full"
      assert ended(w, ref) == "nothing new"
      refute shown?(id)

      Hub.WakeCap.give_back({:session, @w}, token)
      ref = wait(w, "idle")
      assert ended(w, ref) =~ "MAIN-MOVED"
    end

    test "a wait that the cap holds back for a loud line is not ended: both come once a wake is free" do
      config(max_wakes_per_hour: 1, wake_cap_timeout_ms: 60_000)
      w = listener()
      me = attach("me")
      {:ok, token, nil} = Hub.WakeCap.take({:session, @w}, "w")
      ref = wait(w, "ask")
      eventually(fn -> waiting?("w") end)
      {_, false} = call_tool(me, "say", %{"to" => "w", "text" => "LOUD"})

      eventually(fn ->
        [{conn, _}] = Registry.lookup(Hub.Presence, "w")
        match?(%{^ref => %{cap_timer: _}}, :sys.get_state(conn).waits)
      end)

      {id, reply} = said(me, say(me, "w"))
      assert reply =~ "the wake cap of w is full"
      assert waiting?("w")
      refute shown?(id)

      # the hub looks again when the window has moved; a test does not wait for that
      Hub.WakeCap.give_back({:session, @w}, token)
      :gen_tcp.close(w)
      eventually(fn -> Registry.lookup(Hub.Presence, "w") == [] end)
      w = listener()
      ref = wait(w, "ask")
      box = JSON.decode!(ended(w, ref))
      assert ["LOUD", "MAIN-MOVED"] = Enum.map(box["lines"], & &1["text"])
      ack(w, ref)
      eventually(fn -> shown?(id) end)
      assert wakes() == 1
    end

    test "two sessions of one name, a line for neither in particular: one gets it" do
      a = listener("two", "claude:a")
      b = listener("two", "claude:b")
      me = attach("me")
      {id, _} = said(me, say(me, "two"))

      ref = wait(a, "idle")
      assert ended(a, ref) =~ "MAIN-MOVED"
      # not confirmed yet: the other is not given it too
      other = wait(b, "idle", 1)
      assert ended(b, other) == "nothing new"
      assert wakes({:session, "claude:b"}) == 0

      ack(a, ref, [])
      caught_up(a)
      ref = wait(b, "idle")
      assert ended(b, ref) =~ "MAIN-MOVED"
      ack(b, ref)
      eventually(fn -> shown?(id) end)
    end
  end

  describe "while a listener is being given it, not confirmed yet" do
    test "the same session's inbox and what is pushed to it leave it out; let go, it is there again" do
      w = listener()

      mcp =
        attach("w",
          session: @w,
          session_from: "hook",
          push: true,
          push_kinds: ~w(request line)
        )

      me = attach("me")
      {id, _} = said(me, say(me, "w"))
      ref = wait(w, "turn")
      assert ended(w, ref) =~ "MAIN-MOVED"

      {box, false} = call_tool(mcp, "inbox", %{})
      refute box =~ "MAIN-MOVED"
      {_, false} = call_tool(me, "say", %{"to" => "w", "text" => "LOUD"})
      assert %{"content" => pushed} = await_event(mcp)
      assert pushed =~ "LOUD"
      # (a quiet line that goes along is written with it)
      caught_up(mcp)
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      refute shown?(id)

      ack(w, ref, [])
      caught_up(w)
      {box, false} = call_tool(mcp, "inbox", %{})
      assert box =~ "MAIN-MOVED"
      eventually(fn -> shown?(id) end)
    end

    test "a due reminder to another session of the name leaves it out; let go, the next takes it along" do
      config(idle_reminders: true, idle_reminder_gap_ms: 0, max_wakes_per_hour: 5)
      a = listener("w", "claude:a")
      w = listener()
      me = attach("me")
      {id, _} = said(me, say(me, "w"))
      ref = wait(a, "turn")
      assert ended(a, ref) =~ "MAIN-MOVED"

      open = left_open()
      mine = wait(w, "ask", 1, %{"idle_s" => 900})
      box = JSON.decode!(ended(w, mine))
      assert [%{"call_id" => ^open}] = box["reminder"]["calls"]
      assert box["lines"] in [nil, []]
      ack(w, mine)

      ack(a, ref, [])
      caught_up(a)
      _another = left_open()
      mine = wait(w, "ask", 1, %{"idle_s" => 900})
      box = JSON.decode!(ended(w, mine))
      assert box["reminder"]
      assert [%{"text" => "MAIN-MOVED", "quiet" => true}] = box["lines"]
      ack(w, mine)
      eventually(fn -> shown?(id) end)
    end

    # a request that session @w took 20 minutes ago and left open
    defp left_open do
      ago = DateTime.add(DateTime.utc_now(), -1_200, :second)

      Hub.repo().insert!(%Hub.Call{
        from_name: "me",
        from_kind: "session",
        to_name: "w",
        to_kind: "session",
        to_session: @w,
        body: "q",
        status: "delivered",
        deadline_at: DateTime.add(DateTime.utc_now(), 86_400, :second),
        inserted_at: ago,
        delivered_at: ago
      }).id
    end
  end

  describe "a session in a turn" do
    test "\"busy\" brings nothing and says so; a hook inside the turn brings it, no wake counted" do
      w = listener()
      me = attach("me")
      ref = wait(w, "ask")
      eventually(fn -> waiting?("w") end)
      sent = say(me, "w")
      assert ended(w, ref) == @look
      busy = wait(w, "busy", 1)
      {id, reply} = said(me, sent)

      assert reply =~
               "It waits as a quiet line, waking nobody now (w is busy (in a turn, or a subagent of it still works): it is shown it after a tool call of its turn, or once it sits idle)"

      assert reply =~ "it arrives with w's next delivery or inbox read"
      assert status(me, id)["waits"] =~ "w is busy (in a turn, or a subagent"
      assert ended(w, busy) == "nothing new"

      ref = wait(w, "turn")
      assert ended(w, ref) =~ "MAIN-MOVED"
      assert wakes() == 0
      ack(w, ref)
      eventually(fn -> shown?(id) end)
    end

    test "a loud line takes it along, as any quiet line" do
      w = listener()
      me = attach("me")
      {id, _} = said(me, say(me, "w"))
      ref = wait(w, "busy")
      eventually(fn -> waiting?("w") end)
      {_, false} = call_tool(me, "say", %{"to" => "w", "text" => "LOUD"})
      box = JSON.decode!(ended(w, ref))
      assert ["LOUD", "MAIN-MOVED"] = Enum.map(box["lines"], & &1["text"])
      refute box["if_idle"]
      ack(w, ref)
      eventually(fn -> shown?(id) end)
    end
  end

  describe "in doubt it stays a quiet line, and the sender is told why" do
    for {word, why} <- [
          {"question", "w has a question open to its user"},
          {"shell", "w runs a shell command"},
          {"unknown", "the listener of w cannot tell whether it sits idle"}
        ] do
      test "the listener says #{inspect(word)}" do
        w = listener()
        me = attach("me")
        ref = wait(w, "ask")
        eventually(fn -> waiting?("w") end)
        sent = say(me, "w")
        assert ended(w, ref) == @look
        ref = wait(w, unquote(word), 1)
        {id, reply} = said(me, sent)
        assert reply =~ unquote(why)
        assert status(me, id)["waits"] =~ unquote(why)
        assert ended(w, ref) == "nothing new"
        refute shown?(id)
        assert wakes() == 0
      end
    end

    test "a listener whose text may be withheld is not asked, nor one of an older client" do
      w = listener()
      me = attach("me")
      ref = wait(w, "withheld", 1)
      eventually(fn -> waiting?("w") end)
      {id, reply} = said(me, say(me, "w"))
      assert reply =~ "Claude Code may withhold what the listener of w prints now"
      assert ended(w, ref) == "nothing new"

      # it says nothing of its session: a wait as before this
      ref = wait(w, nil, 1)
      eventually(fn -> waiting?("w") end)
      {_, reply} = said(me, say(me, "w"))
      assert reply =~ "nothing in w can tell the hub now whether it sits idle"
      assert ended(w, ref) == "nothing new"
      # nor does a word the hub does not know do anything
      assert ended(w, wait(w, "asleep", 1)) == "nothing new"
      refute shown?(id)
      assert wakes() == 0
    end

    test "a listener that does not come back after the look: the sender waits for it no longer than that" do
      config(idle_told_ms: 100)
      w = listener()
      me = attach("me")
      # what it said at a tool call of an earlier turn is no word on this line
      assert ended(w, wait(w, "turn", 1)) == "nothing new"
      ref = wait(w, "ask")
      eventually(fn -> waiting?("w") end)
      sent = say(me, "w")
      assert ended(w, ref) == @look
      {id, reply} = said(me, sent)
      assert reply =~ "the listener of w has not said yet whether it sits idle"
      :gen_tcp.close(w)
      eventually(fn -> Registry.lookup(Hub.Presence, "w") == [] end)
      assert status(me, id)["waits"] == "w is not connected"
    end

    test "a connection that takes lines as events is pushed none, nor by the sweep" do
      w = attach("pusher", push: true, push_kinds: ~w(request line))
      me = attach("me")
      {id, reply} = said(me, say(me, "pusher"))
      assert reply =~ "nothing in pusher can tell the hub now"
      Hub.sweep(DateTime.add(DateTime.utc_now(), 60, :second))
      eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
      assert {:error, :timeout} = recv(w, 300)
      refute shown?(id)
    end
  end

  test "its reply names what waits for the sender, as every sending tool's does" do
    _w = attach("w")
    me = attach("me")
    {_, false} = call_tool(me, "whoami", %{})
    {sent, false} = call_tool(attach("asker"), "ask", %{"to" => "me", "request" => "q"})
    [_, id] = Regex.run(~r/call (\d+)/, sent)

    Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -60, :second)]
    )

    {_, reply} = said(me, say(me, "w"))
    assert reply =~ "Waiting for you on the hub: requests to answer: #{id} from asker."
  end

  test "a read that fails while the reply waits: the line is said to be sent, never to have failed" do
    w = listener()
    me = attach("me")
    ref = wait(w, "ask")
    eventually(fn -> waiting?("w") end)
    sent = say(me, "w")
    # from here on the reply waits for the listener's word, and reads whether the line was shown
    assert ended(w, ref) == @look

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Hub.repo().query!("ALTER TABLE hub_events RENAME TO hub_events_away")

        try do
          {id, reply} = said(me, sent)
          assert reply =~ "to w. What became of it could not be read; do not send it again"
          assert reply =~ "`status ID` shows it"
          send(self(), {:said, id})
        after
          Hub.repo().query!("ALTER TABLE hub_events_away RENAME TO hub_events")
        end
      end)

    assert log =~ "reading what became of line"
    assert_received {:said, id}
    ref = wait(w, "idle")
    assert [%{"call_id" => ^id}] = JSON.decode!(ended(w, ref))["lines"]
  end

  test "several receivers: each is told of" do
    w = listener()
    _other = attach("other")
    me = attach("me")
    ref = wait(w, "ask")
    eventually(fn -> waiting?("w") end)
    sent = tool(me, "say", %{"to" => ["w", "other"], "text" => "MAIN-MOVED", "if_idle" => true})
    assert ended(w, ref) == @look
    ref = wait(w, "idle")
    assert ended(w, ref) =~ "MAIN-MOVED"
    ack(w, ref)
    {reply, false} = await_result(me, sent)

    assert reply =~
             "w was shown it; it waits as a quiet line, waking nobody now (nothing in other"
  end

  test "stored as a quiet line, so a hub or listener that does not know the mark stays quiet" do
    _w = attach("w")
    me = attach("me")
    {id, _} = said(me, say(me, "w", %{"quiet" => true}))
    {other, _} = said(me, say(me, "w"))

    for id <- [id, other] do
      assert %{"quiet" => true, "if_idle" => true} =
               Hub.repo().one!(
                 from e in Event, where: e.call_id == ^id and e.kind == "line", select: e.meta
               )
    end

    assert {"`if_idle` must be true or false", true} =
             call_tool(me, "say", %{"to" => "w", "text" => "x", "if_idle" => "yes"})

    {plain, false} = call_tool(me, "say", %{"to" => "w", "text" => "x", "if_idle" => false})
    assert plain =~ ~r/\Aline sent: /
  end

  test "the welcome says that the hub knows it; client and hub have the same look text" do
    {_, welcome} = attach_welcome("w")
    assert welcome["if_idle_lines"] == true
    assert Next.look_text() == @look
  end

  @tag :tmp_dir
  test "what a session does now, from Claude Code's own file", ctx do
    old = System.get_env("CLAUDE_CONFIG_DIR")
    System.put_env("CLAUDE_CONFIG_DIR", ctx.tmp_dir)

    on_exit(fn ->
      if old,
        do: System.put_env("CLAUDE_CONFIG_DIR", old),
        else: System.delete_env("CLAUDE_CONFIG_DIR")
    end)

    File.mkdir_p!(Path.join(ctx.tmp_dir, "sessions"))
    put = &File.write!(Path.join([ctx.tmp_dir, "sessions", "42.json"]), &1)
    session = %{pid: 42, started: "Sat Dec 26 20:00:00 2026"}
    start = DateTime.to_unix(~U[2026-12-26 20:00:00Z], :millisecond)
    at = start + 3_600_000
    now = at + 700_000
    idle = %{"sessionId" => "s-1", "status" => "idle", "statusUpdatedAt" => at}
    state = fn turn_at -> HubIdle.state(session, "s-1", turn_at, now) end

    assert state.(nil) == :unknown
    put.(JSON.encode!(idle))
    assert state.(nil) == :idle
    # after `/clear`, or another process
    assert HubIdle.state(session, "s-2", nil, now) == :unknown
    assert HubIdle.state(%{session | pid: 43}, "s-1", nil, now) == :unknown
    assert HubIdle.state(nil, "s-1", nil, now) == :unknown

    # idle since the turn this listener knows of; idle since long before it: not kept up
    assert state.(at - 5_000) == :idle
    assert state.(at + 5_000) == :idle
    assert state.(at + 60_000) == :unknown

    for {more, is} <- [
          {%{"status" => "busy"}, :turn},
          {%{"status" => "shell"}, :shell},
          {%{"waitingFor" => "permission prompt"}, :question},
          {%{"status" => "busy", "waitingFor" => "permission prompt"}, :question},
          {%{"status" => "sleeping"}, :unknown},
          {%{"statusUpdatedAt" => "now"}, :unknown},
          {%{"statusUpdatedAt" => now + 1_000}, :unknown},
          {%{"statusUpdatedAt" => start - 60_000}, :unknown}
        ] do
      put.(JSON.encode!(Map.merge(idle, more)))
      assert {more, state.(nil)} == {more, is}
    end

    for text <- ["", "not json", "[]", "{}", String.duplicate(" ", 70_000) <> JSON.encode!(idle)] do
      put.(text)
      assert state.(nil) == :unknown
    end
  end

  defp ids, do: Hub.repo().all(from c in Hub.Call, order_by: [desc: c.id], select: c.id)
end
