defmodule Hub.QuietLineTest do
  # `say` with `quiet: true`: a line that wakes nobody. It is offered to no connection, now or
  # by the sweep, ends no wait and wakes no Antigravity conversation; it goes along with what
  # reaches its receiver for another reason, and with its next `inbox` read.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Event

  @six ~w(request answer cancelled note undelivered line)
  @five ~w(request answer cancelled note undelivered)

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    :ok
  end

  defp quiet!(sock, to, text \\ "main is at abc123") do
    {reply, false} = call_tool(sock, "say", %{"to" => to, "text" => text, "quiet" => true})
    [_, id] = Regex.run(~r/quiet line sent: (\d+)/, reply)
    {String.to_integer(id), reply}
  end

  defp ask!(sock, to, text \\ "please look at the build") do
    {reply, false} = call_tool(sock, "ask", %{"to" => to, "request" => text})
    [_, id] = Regex.run(~r/call (\d+)/, reply)
    String.to_integer(id)
  end

  defp shown?(id),
    do: Hub.repo().exists?(from e in Event, where: e.call_id == ^id and e.kind == "line_shown")

  defp conn_state(name, key, none) do
    case Registry.lookup(Hub.Presence, name) do
      [{conn, _}] -> Map.get(:sys.get_state(conn), key, none)
      _ -> none
    end
  end

  # the pushed request whose text has `text` (the refused one may come again first); the quiet
  # line that follows it is checked by the caller's state
  defp await_request_ref(sock, text) do
    case await_event(sock) do
      %{"meta" => %{"kind" => "request"}, "content" => c, "ref" => ref} = _ ->
        if c =~ text, do: ref, else: await_request_ref(sock, text)

      _ ->
        await_request_ref(sock, text)
    end
  end

  defp sweep_after(s), do: Hub.sweep(DateTime.add(DateTime.utc_now(), s, :second))

  # Nothing reaches `sock`: once the hub's offers (a task each) have all run, nothing came.
  defp nothing(sock) do
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    assert {:error, :timeout} = recv(sock, 300)
  end

  defp result(sock, ref) do
    case recv(sock) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> r
      {:error, reason} -> flunk("no result for #{ref}: #{inspect(reason)}")
      _ -> result(sock, ref)
    end
  end

  test "the reply says it is quiet and when it arrives, with no warning; status says quiet" do
    _bob = attach("q-bob")
    me = attach("q-me")

    ref = tool(me, "say", %{"to" => "q-bob", "text" => "fyi", "quiet" => true})
    r = result(me, ref)
    assert r["is_error"] == false

    assert r["text"] =~
             ~r/\Aquiet line sent: \d+ to q-bob\. It wakes nobody: it arrives with q-bob's next delivery or inbox read, and is listed for a day\./

    refute Map.has_key?(r, "warning")
    refute r["text"] =~ "listen"

    [_, id] = Regex.run(~r/sent: (\d+)/, r["text"])
    {status, false} = call_tool(me, "status", %{"call_id" => id})
    view = JSON.decode!(status)
    # never offered: listed in its receiver's inbox until then
    assert %{"kind" => "line", "quiet" => true, "listed_until" => _} = view
    refute Map.has_key?(view, "offered_until")
    refute Map.has_key?(view, "shown_at")

    # a loud line keeps its warning and has no mark
    {loud, false} = call_tool(me, "say", %{"to" => "q-bob", "text" => "loud"})
    assert loud =~ ~r/\Aline sent: /
    [_, loud_id] = Regex.run(~r/sent: (\d+)/, loud)
    {status, false} = call_tool(me, "status", %{"call_id" => loud_id})
    refute Map.has_key?(JSON.decode!(status), "quiet")

    # anything but true or false is refused, nothing sent
    assert {"`quiet` must be true or false", true} =
             call_tool(me, "say", %{"to" => "q-bob", "text" => "x", "quiet" => "yes"})
  end

  test "a push connection that names line: not pushed, not by the sweep; the next request brings it" do
    bob = attach("q-push", push: true, push_kinds: @six)
    me = attach("q-me2")

    {id, _} = quiet!(me, "q-push")
    nothing(bob)
    sweep_after(1)
    nothing(bob)
    refute shown?(id)

    call = ask!(me, "q-push")
    assert %{"meta" => %{"kind" => "request", "call_id" => cid}} = await_event(bob)
    assert cid == to_string(call)

    # marked quiet, so a client that knows the mark need not count it as a delivery
    assert %{
             "meta" => %{"kind" => "line", "call_id" => lid, "quiet" => true},
             "content" => content
           } =
             await_event(bob)

    assert lid == to_string(id)
    assert content =~ "main is at abc123"
    # marked once the connection wrote it, right after
    assert eventually(fn -> shown?(id) end)

    # shown once: the next delivery does not bring it again
    ask!(me, "q-push", "another")
    assert %{"meta" => %{"kind" => "request"}} = await_event(bob)
    nothing(bob)
  end

  test "a push connection that confirms (ack): shown at the event's ack; refused, not shown" do
    cx = attach("q-pack", push: true, push_kinds: @six, ack: true)
    me = attach("q-me8")
    {id, _} = quiet!(me, "q-pack")

    # refused (the plugin's word for one it did not take): the request and the line stay unshown
    ask!(me, "q-pack", "first")
    assert %{"meta" => %{"kind" => "request"}, "ref" => ref1} = await_event(cx)
    assert %{"meta" => %{"kind" => "line", "call_id" => lid}} = await_event(cx)
    assert lid == to_string(id)
    eventually(fn -> map_size(conn_state("q-pack", :along, %{})) == 1 end)
    send_line(cx, %{"type" => "ack", "ref" => ref1, "taken" => false})
    eventually(fn -> conn_state("q-pack", :along, %{}) == %{} end)
    refute shown?(id)

    # the next event brings it again; taken at its ack
    ask!(me, "q-pack", "second")
    ref2 = await_request_ref(cx, "second")
    eventually(fn -> map_size(conn_state("q-pack", :along, %{})) == 1 end)
    refute shown?(id)
    send_line(cx, %{"type" => "ack", "ref" => ref2})
    assert eventually(fn -> shown?(id) end)
    assert conn_state("q-pack", :along, %{}) == %{}
  end

  test "a Codex push connection (each event a turn of its own): never pushed, it waits for inbox" do
    cx = attach("q-codex", push: true, push_kinds: @six, harness: "codex", ack: true)
    me = attach("q-me9")

    {id, reply} = quiet!(me, "q-codex")

    assert reply =~
             "It wakes nobody: q-codex is a Codex session, which gets no quiet line along: it " <>
               "sees it at its next `inbox` read, and is listed for a day."

    nothing(cx)
    sweep_after(1)
    nothing(cx)

    # its event says how many wait, for the client to name `inbox`
    ask!(me, "q-codex")

    assert %{"meta" => %{"kind" => "request", "quiet_waiting" => 1}, "ref" => ref} =
             await_event(cx)

    send_line(cx, %{"type" => "ack", "ref" => ref})
    nothing(cx)
    refute shown?(id)

    {text, false} = call_tool(cx, "inbox", %{})
    assert [%{"call_id" => ^id, "quiet" => true}] = JSON.decode!(text)["lines"]
    assert eventually(fn -> shown?(id) end)
  end

  test "a Codex session nothing reaches now (a plain codex, an offline push session): the reply says it is counted" do
    # a plain `codex`: its thread's MCP server, no push, no wait
    attach("q-plain", harness: "codex")
    # a `codex --no-daemon` that is offline at the moment
    attach("q-gone", push: true, push_kinds: @six, harness: "codex") |> :gen_tcp.close()
    eventually(fn -> not Hub.Presence.online?("q-gone") end)
    me = attach("q-me10")

    for name <- ["q-plain", "q-gone"] do
      {_id, reply} = quiet!(me, name)

      assert reply =~
               "It wakes nobody: #{name} is a Codex session nothing reaches now: it is only told " <>
                 "how many lines wait, and sees it at its next `inbox` read, and is listed for a day."
    end

    # a Claude Code session that is offline: the line goes along with its next delivery
    attach("q-claude", harness: "claude") |> :gen_tcp.close()
    eventually(fn -> not Hub.Presence.online?("q-claude") end)
    {_id, reply} = quiet!(me, "q-claude")
    assert reply =~ "it arrives with q-claude's next delivery or inbox read"
  end

  test "a push connection that renders no lines (Codex, an older client): it waits for inbox" do
    cx = attach("q-five", push: true, push_kinds: @five)
    me = attach("q-me3")

    {id, _} = quiet!(me, "q-five")
    ask!(me, "q-five")
    assert %{"meta" => %{"kind" => "request"}} = await_event(cx)
    nothing(cx)
    refute shown?(id)

    {text, false} = call_tool(cx, "inbox", %{})
    assert [%{"call_id" => ^id, "quiet" => true}] = JSON.decode!(text)["lines"]
    assert eventually(fn -> shown?(id) end)
  end

  test "an inbox wait (next, the hook) is not ended by it; a request ends it and brings it" do
    w = attach("q-wait")
    me = attach("q-me4")

    # one said before the wait starts: not new to it
    {before, _} = quiet!(me, "q-wait", "said before")
    ref = tool(w, "inbox", %{"wait_seconds" => 30})
    eventually(fn -> Hub.Presence.listening("q-wait", "line") == "waiting" end)

    {during, _} = quiet!(me, "q-wait", "said during")
    nothing(w)
    refute shown?(before) or shown?(during)

    call = ask!(me, "q-wait")
    %{"text" => text, "is_error" => false} = result(w, ref)
    json = JSON.decode!(text)
    assert [%{"call_id" => ^call}] = json["requests"]
    assert Enum.sort(Enum.map(json["lines"], & &1["call_id"])) == Enum.sort([before, during])
    assert Enum.all?(json["lines"], &(&1["quiet"] == true))
    assert eventually(fn -> shown?(before) and shown?(during) end)
  end

  test "a wait that confirms (ack): shown at its ack, not when the listener ends first" do
    w = attach("q-ack")
    me = attach("q-me7")
    {id, _} = quiet!(me, "q-ack")

    wait = fn ref ->
      send_line(w, %{
        "type" => "tool",
        "ref" => ref,
        "name" => "inbox",
        "args" => %{"wait_seconds" => 30},
        "ack" => true
      })
    end

    wait.("k1")
    eventually(fn -> Hub.Presence.listening("q-ack", "line") == "waiting" end)
    ask!(me, "q-ack", "first")
    assert [%{"call_id" => ^id}] = JSON.decode!(result(w, "k1")["text"])["lines"]
    eventually(fn -> map_size(conn_state("q-ack", :along, %{})) == 1 end)
    refute shown?(id)

    # the listener ended before it showed the result: not shown, so it goes along again
    send_line(w, %{"type" => "unwait", "ref" => "k1"})
    eventually(fn -> conn_state("q-ack", :along, %{}) == %{} end)
    refute shown?(id)

    # the next wait finds the request given back at once and hands over the inbox, the quiet
    # line with it; shown at that wait's ack
    wait.("k2")
    assert [%{"call_id" => ^id}] = JSON.decode!(result(w, "k2")["text"])["lines"]
    refute shown?(id)
    send_line(w, %{"type" => "ack", "ref" => "k2"})
    assert eventually(fn -> shown?(id) end)
    assert conn_state("q-ack", :along, %{}) == %{}
  end

  test "a loud line ends the wait and takes the quiet one along" do
    w = attach("q-wait2")
    me = attach("q-me5")
    {quiet_id, _} = quiet!(me, "q-wait2")
    ref = tool(w, "inbox", %{"wait_seconds" => 30, "new_only" => true})
    eventually(fn -> Hub.Presence.listening("q-wait2", "line") == "waiting" end)

    {loud, false} = call_tool(me, "say", %{"to" => "q-wait2", "text" => "loud one"})
    [_, loud_id] = Regex.run(~r/sent: (\d+)/, loud)

    %{"text" => text} = result(w, ref)
    ids = Enum.map(JSON.decode!(text)["lines"], & &1["call_id"])
    assert Enum.sort(ids) == Enum.sort([String.to_integer(loud_id), quiet_id])
    assert eventually(fn -> shown?(quiet_id) end)
  end

  test "a wait's own timer with only quiet lines: it says they wait, shows none; a hook gets nothing" do
    attach("q-timer") |> :gen_tcp.close()
    me = attach("q-me6")
    {id, _} = quiet!(me, "q-timer")
    ep = Hub.repo().get_by!(Hub.Endpoint, name: "q-timer")

    assert {:reply, text, false} = Hub.Tools.wait_timeout(%{type: :any}, ep)
    assert text =~ "nothing that ends a wait came; a quiet line waits"
    assert text =~ "plain `inbox` lists"

    assert {:reply, "nothing new", false} =
             Hub.Tools.wait_timeout(%{type: :any, new_only: true}, ep)

    refute shown?(id)

    {_, _} = quiet!(me, "q-timer", "and another")
    assert {:reply, two, false} = Hub.Tools.wait_timeout(%{type: :any}, ep)
    assert two =~ "2 quiet lines wait"
  end

  test "an inbox wait (wait_seconds) that ends at its timer with only quiet lines says so" do
    bob = attach("q-wsec")
    me = attach("q-me6b")
    {id, _} = quiet!(me, "q-wsec")

    assert {text, false} = call_tool(bob, "inbox", %{"wait_seconds" => 1}, 5_000)
    assert text =~ "a quiet line waits"
    refute shown?(id)
    # the plain read lists it
    {listed, false} = call_tool(bob, "inbox", %{})
    assert Enum.map(JSON.decode!(listed)["lines"], & &1["call_id"]) == [id]
  end

  test "a plain inbox read lists it, marked quiet, and shows it" do
    bob = attach("q-read")
    me = attach("q-me7")
    {id, _} = quiet!(me, "q-read")

    {text, false} = call_tool(bob, "inbox", %{})

    assert [%{"call_id" => ^id, "quiet" => true, "text" => "main is at abc123"}] =
             JSON.decode!(text)["lines"]

    assert eventually(fn -> shown?(id) end)
    {text, false} = call_tool(bob, "inbox", %{})
    refute Map.has_key?(JSON.decode!(text), "lines")
  end

  test "the welcome says this hub takes quiet lines (a client refuses --quiet without it)" do
    {_sock, welcome} = attach_welcome("q-welcome")
    assert welcome["quiet_lines"] == true
  end

  # What `name`'s connection does while `fun` runs, in order: its writes (`:gen_tcp.send/2`),
  # its word to an offerer (a taken offer's map) and its marking of quiet lines
  # (`Hub.lines_shown/1`).
  defp traced(name, fun) do
    [{conn, _}] = Registry.lookup(Hub.Presence, name)
    :erlang.trace_pattern({:gen_tcp, :send, 2}, true, [])
    :erlang.trace_pattern({Hub, :lines_shown, 1}, true, [])
    :erlang.trace(conn, true, [:call, :send])

    try do
      fun.()
    after
      if Process.alive?(conn), do: :erlang.trace(conn, false, [:call, :send])
      :erlang.trace_pattern({:gen_tcp, :send, 2}, false, [])
      :erlang.trace_pattern({Hub, :lines_shown, 1}, false, [])
    end

    ref = :erlang.trace_delivered(conn)

    receive do
      {:trace_delivered, ^conn, ^ref} -> collect(conn, [])
    end
  end

  defp collect(conn, acc) do
    receive do
      {:trace, ^conn, :call, {:gen_tcp, :send, [_, data]}} ->
        collect(conn, [{:write, IO.iodata_to_binary(data)} | acc])

      {:trace, ^conn, :call, {Hub, :lines_shown, [lines]}} ->
        collect(conn, [{:marked, Enum.map(lines, & &1.id)} | acc])

      {:trace, ^conn, :send, {_tag, %{"how" => how}}, _to} ->
        collect(conn, [{:replied, how} | acc])

      {:trace, ^conn, _, _} ->
        collect(conn, acc)

      {:trace, ^conn, _, _, _} ->
        collect(conn, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a push: the event and its lines in one write; its offerer has its word before they are marked" do
    bob = attach("q-one", push: true, push_kinds: @six)
    me = attach("q-me10")
    {id, _} = quiet!(me, "q-one")

    steps =
      traced("q-one", fn ->
        ask!(me, "q-one")
        assert %{"meta" => %{"kind" => "request"}} = await_event(bob)
        assert %{"meta" => %{"kind" => "line"}} = await_event(bob)
        assert eventually(fn -> shown?(id) end)
      end)

    assert [{:write, data}, {:replied, "push"}, {:marked, [^id]}] = steps
    assert [request, line] = String.split(data, "\n", trim: true)
    assert JSON.decode!(request)["meta"]["kind"] == "request"
    assert JSON.decode!(line)["meta"]["quiet"] == true
  end

  test "a wait: its offerer has its word before the lines that went along are marked" do
    w = attach("q-wone")
    me = attach("q-me11")
    {id, _} = quiet!(me, "q-wone")
    ref = tool(w, "inbox", %{"wait_seconds" => 30})
    eventually(fn -> Hub.Presence.listening("q-wone", "line") == "waiting" end)

    steps =
      traced("q-wone", fn ->
        ask!(me, "q-wone")
        assert %{"is_error" => false} = result(w, ref)
        assert eventually(fn -> shown?(id) end)
      end)

    assert [{:write, _}, {:replied, "waiting"}, {:marked, [^id]}] = steps
  end

  test "a loud line said after a large quiet one is new to the next wait: loud lines come first" do
    w = attach("q-big")
    me = attach("q-me12")
    {quiet_id, _} = quiet!(me, "q-big", String.duplicate("q", 190_000))

    {loud, false} =
      call_tool(me, "say", %{"to" => "q-big", "text" => String.duplicate("l", 30_000)})

    [_, loud_id] = Regex.run(~r/sent: (\d+)/, loud)

    # together over the 200 KB a reply lists: the loud one is listed, so the wait ends at once
    ref = tool(w, "inbox", %{"wait_seconds" => 30})
    json = JSON.decode!(result(w, ref)["text"])
    assert [%{"call_id" => id}] = json["lines"]
    assert id == String.to_integer(loud_id)
    refute shown?(quiet_id)

    # and the quiet one with the next read
    {text, false} = call_tool(w, "inbox", %{})
    assert [%{"call_id" => ^quiet_id, "quiet" => true}] = JSON.decode!(text)["lines"]
  end

  test "a partial ack of a wait's offer marks only the quiet lines it names" do
    w = attach("q-part")
    me = attach("q-me13")
    {q1, _} = quiet!(me, "q-part", "first quiet")
    {q2, _} = quiet!(me, "q-part", "second quiet")

    send_line(w, %{
      "type" => "tool",
      "ref" => "k1",
      "name" => "inbox",
      "args" => %{"wait_seconds" => 30},
      "ack" => true
    })

    eventually(fn -> Hub.Presence.listening("q-part", "line") == "waiting" end)
    call = ask!(me, "q-part")
    lines = JSON.decode!(result(w, "k1")["text"])["lines"]
    assert Enum.sort(Enum.map(lines, & &1["call_id"])) == Enum.sort([q1, q2])
    eventually(fn -> map_size(conn_state("q-part", :along, %{})) == 1 end)

    # the listener printed the request and the first line, and could not keep the second
    send_line(w, %{"type" => "ack", "ref" => "k1", "shown" => [call, q1]})
    eventually(fn -> conn_state("q-part", :along, %{}) == %{} end)
    assert shown?(q1)
    refute shown?(q2)
    assert eventually(fn -> Hub.repo().get!(Hub.Call, call).status == "delivered" end)
  end

  describe "Antigravity" do
    @a "0f3c1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"
    @process %{"pid" => 4_000_501, "started" => "Mon Jan  1 00:00:00 2001"}
    @kinds ~w(request answer cancelled note undelivered line held not_running)

    test "a quiet line wakes no conversation and makes no reminder; a loud one does" do
      :ets.delete_all_objects(Hub.Numbers)
      {:ok, _} = Hub.register(%{name: "boss", kind: "session"})
      number = "antigravity:" <> @a

      conv =
        attach("q-agy",
          harness: "antigravity",
          push_kinds: @kinds,
          session: number,
          session_from: "call",
          session_agent: Map.put(@process, "thread", @a)
        )

      :gen_tcp.close(conv)
      assert eventually(fn -> Hub.Presence.names_of(number) == [] end)

      boss = %{name: "boss", kind: "session"}
      {:ok, [q]} = Hub.say(%{from: boss, body: "quiet", quiet: true}, ["q-agy"])
      assert {false, _} = Hub.mail(number)
      assert %{wake: false} = Hub.agy_wake(number)
      refute shown?(q.id)

      {:ok, _} = Hub.say(%{from: boss, body: "loud"}, ["q-agy"])
      assert {true, _} = Hub.mail(number)
    end
  end
end
