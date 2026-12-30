defmodule Hub.EventsWakeTest do
  # `listen` with `events: true`: what an MCP client holds for its event stream, for a session of
  # any harness. The result names what waits; the mail stays in `inbox`. It is the last resort:
  # a session something else listens for is not rung.
  use Hub.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import Hub.Test.Helpers

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()
  @meta %{
    "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }

  @name "work-claude"
  @number "claude:3f0c1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"

  setup_all do
    compile_client!(@script)
    :ok
  end

  setup do
    stop_connections()
    on_exit(&stop_connections/0)

    old = Application.get_env(:hub, :hub)

    Application.put_env(
      :hub,
      :hub,
      Keyword.merge(old, listen_poll_ms: 100, events_settle_ms: 150)
    )

    on_exit(fn -> Application.put_env(:hub, :hub, old) end)

    :ets.delete_all_objects(Hub.Numbers)
    {:ok, _} = Hub.register(%{name: "boss", kind: "session"})
    :ok
  end

  defp session(opts \\ []) do
    attach(@name, Keyword.merge([harness: "claude", session: @number, session_from: "env"], opts))
  end

  defp stream(sock) do
    ref = tool(sock, "listen", %{"events" => true})
    assert eventually(fn -> Hub.Presence.listening_for?(@number) end)
    ref
  end

  defp send_call(body, opts \\ []) do
    from = %{name: "boss", kind: "session"}

    {:ok, c} =
      Hub.call(Map.merge(%{from: from, to: @name, body: body}, Map.new(opts)), dispatch: :inline)

    c
  end

  # the calls named by the next ring of `sock`'s stream
  defp rung(sock) do
    assert %{"woke" => true, "items" => items} = recv(sock)
    Enum.map(items, & &1["call_id"])
  end

  defp to_session(id), do: Hub.repo().get!(Hub.Call, id).to_session

  @doc false
  def count(_event, _measurements, _meta, counter), do: :counters.add(counter, 1, 1)

  defp nothing_yet(sock), do: assert({:error, :timeout} = recv(sock, 400))

  test "a new request rings once, named without its text, and stays in inbox" do
    conv = session()
    ref = stream(conv)
    nothing_yet(conv)
    call = send_call("the secret plan")
    id = call.id

    assert %{"type" => "tool_result", "ref" => ^ref, "is_error" => false, "woke" => true} =
             reply = recv(conv)

    assert [%{"kind" => "request", "call_id" => ^id, "from" => "boss"}] = reply["items"]
    refute Map.has_key?(reply, "more")
    assert reply["text"] =~ "call `inbox` to read it"
    refute inspect(reply) =~ "secret plan"

    # held again: not rung twice for the same mail
    stream(conv)
    nothing_yet(conv)
    {inbox, false} = call_tool(conv, "inbox", %{})
    assert inbox =~ "the secret plan"
  end

  test "a line rings too, and so does the answer to its own call, from the other side" do
    conv = session()
    {:ok, [line]} = Hub.say(%{from: %{name: "boss", kind: "session"}, body: "fyi"}, [@name])
    line_id = line.id
    # it waits already: the result comes at once
    tool(conv, "listen", %{"events" => true})
    assert %{"woke" => true, "items" => [%{"kind" => "line", "call_id" => ^line_id}]} = recv(conv)

    {_, false} = call_tool(conv, "ask", %{"to" => "boss", "request" => "ping"})
    [%{id: asked}] = Enum.filter(Hub.repo().all(Hub.Call), &(&1.from_name == @name))
    stream(conv)
    {_, false} = call_tool(attach("boss"), "answer", %{"call_id" => asked, "text" => "pong"})

    assert %{"items" => [%{"kind" => "answer", "call_id" => ^asked, "from" => "boss"}]} =
             recv(conv)
  end

  test "a quiet line rings nobody" do
    conv = session()
    stream(conv)
    from = %{name: "boss", kind: "session"}
    {:ok, [_]} = Hub.say(%{from: from, body: "later", quiet: true}, [@name])
    nothing_yet(conv)
  end

  test "while a hook's listener waits it takes the mail and the stream stays silent; after it, it rings" do
    conv = session()
    hook = session(role: "listener")
    tool(hook, "inbox", %{"wait_seconds" => 60})
    assert eventually(fn -> Hub.Presence.inbox_waits?(@name, @number) end)
    stream(conv)

    send_call("one")
    assert %{"type" => "tool_result", "text" => text} = recv(hook)
    assert text =~ "one"
    nothing_yet(conv)

    refute Hub.Presence.inbox_waits?(@name, @number)
    id = send_call("two").id
    assert %{"woke" => true, "items" => items} = recv(conv)
    assert Enum.any?(items, &(&1["call_id"] == id))
  end

  test "its own connection's waiting inbox counts as another listener" do
    conv = session()
    stream(conv)
    refute Hub.Presence.inbox_waits?(@name, @number)
    inbox = tool(conv, "inbox", %{"wait_seconds" => 60})
    assert eventually(fn -> Hub.Presence.inbox_waits?(@name, @number) end)
    send_call("one")
    assert %{"ref" => ^inbox} = recv(conv)
    nothing_yet(conv)
  end

  test "a message that follows another is named with its thread; a first one without" do
    conv = session()
    first = send_call("one")
    tool(conv, "listen", %{"events" => true})
    assert %{"items" => [item]} = recv(conv)
    refute Map.has_key?(item, "thread")

    attrs = %{from: %{name: "boss", kind: "session"}, body: "more", re_call_id: first.id}
    {:ok, [line]} = Hub.say(attrs, [])
    tool(conv, "listen", %{"events" => true})
    assert %{"items" => [item]} = recv(conv)
    assert item["call_id"] == line.id and item["thread"] == first.id
  end

  test "a stream follows its session to a new number" do
    process = %{"pid" => 4_000_501, "started" => "Mon Jan  1 00:00:00 2001"}
    conv = session(session_agent: process, session_from: "hook")
    stream(conv)
    new = "claude:9a2b1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"
    attach(@name, harness: "claude", session: new, session_from: "hook", session_agent: process)
    assert eventually(fn -> Hub.Presence.listening_for?(new) end)
    refute Hub.Presence.listening_for?(@number)
    id = send_call("one").id
    assert %{"woke" => true, "items" => [%{"call_id" => ^id}]} = recv(conv)
  end

  test "a session under two names: each stream rings for its own name's mail, once" do
    one = session()
    two = attach("other-claude", harness: "claude", session: @number, session_from: "env")
    stream(one)
    ref = tool(two, "listen", %{"events" => true})
    from = %{name: "boss", kind: "session"}
    {:ok, c} = Hub.call(%{from: from, to: "other-claude", body: "b"}, dispatch: :inline)
    assert rung(two) == [c.id]
    nothing_yet(one)

    a = send_call("a").id
    assert rung(one) == [a]
    # neither rings again for what the other was told of between
    tool(one, "listen", %{"events" => true})
    assert ref != tool(two, "listen", %{"events" => true})
    nothing_yet(one)
    nothing_yet(two)

    # nor after the other name's stream rang while its own connection was gone
    :gen_tcp.close(one)
    assert eventually(fn -> Hub.Presence.names_of(@number) == ["other-claude"] end)
    {:ok, c} = Hub.call(%{from: from, to: "other-claude", body: "c"}, dispatch: :inline)
    assert c.id in rung(two)
    one = session()
    stream(one)
    nothing_yet(one)

    # an `inbox` that waits under one name does not silence the other
    {_, false} = call_tool(one, "inbox", %{})
    tool(one, "inbox", %{"wait_seconds" => 60})
    assert eventually(fn -> Hub.Presence.inbox_waits?(@name, @number) end)
    refute Hub.Presence.inbox_waits?("other-claude", @number)
  end

  test "a ring claims nothing: another session of the name can still take the request" do
    conv = session()
    stream(conv)
    id = send_call("one").id
    assert rung(conv) == [id]
    assert to_session(id) == nil

    other = attach(@name, harness: "claude", session: "claude:other", session_from: "env")
    {inbox, false} = call_tool(other, "inbox", %{})
    assert inbox =~ "one"
    # marked after the reply is written
    assert eventually(fn -> to_session(id) == "claude:other" end)
  end

  test "two sessions of one name: only what is bound to one rings, and that one alone" do
    conv = session()
    other = attach(@name, harness: "claude", session: "claude:other", session_from: "env")
    stream(conv)
    tool(other, "listen", %{"events" => true})
    send_call("for either")
    nothing_yet(conv)
    nothing_yet(other)
    bound = send_call("yours").id
    query = from(c in Hub.Call, where: c.id == ^bound)
    Hub.repo().update_all(query, set: [to_session: @number])
    assert rung(conv) == [bound]
    nothing_yet(other)
  end

  test "mail a hook's listener was given and has not confirmed yet does not ring" do
    conv = session()
    hook = session(role: "listener")
    args = %{"wait_seconds" => 60}
    wait = %{"type" => "tool", "ref" => "h1", "name" => "inbox", "args" => args, "ack" => true}
    send_line(hook, wait)
    assert eventually(fn -> Hub.Presence.inbox_waits?(@name, @number) end)
    stream(conv)
    # the sender's process waits for the listener's word
    sent = Task.async(fn -> send_call("one") end)
    assert %{"ref" => "h1"} = recv(hook)
    # the stream looks meanwhile, with the request still pending
    Process.sleep(100)
    assert [%{status: "pending"}] = Hub.repo().all(Hub.Call)
    send_line(hook, %{"type" => "ack", "ref" => "h1"})
    Task.await(sent)
    nothing_yet(conv)
  end

  test "mail that waited already and was handed over does not ring until it is confirmed or let go" do
    :gen_tcp.close(session())
    assert eventually(fn -> Hub.Presence.reach(@name, nil).numbers == [] end)
    first = send_call("one").id
    hook = session(role: "listener")
    args = %{"wait_seconds" => 60}
    wait = %{"type" => "tool", "ref" => "h1", "name" => "inbox", "args" => args, "ack" => true}
    send_line(hook, wait)
    assert %{"ref" => "h1"} = recv(hook)
    conv = session()
    stream(conv)
    nothing_yet(conv)
    assert [%{status: "pending"}] = Hub.repo().all(Hub.Call)
    # the listener ends without its word: the request is new to the stream
    :gen_tcp.close(hook)
    assert rung(conv) == [first]
  end

  test "a line bound to the session rings where others share its name" do
    conv = session()
    other = session(session: "claude:other")
    stream(conv)
    {:ok, [line]} = Hub.say(%{from: %{name: "boss", kind: "session"}, body: "fyi"}, [@name])
    nothing_yet(conv)
    query = from(c in Hub.Call, where: c.id == ^line.id)
    Hub.repo().update_all(query, set: [to_session: @number])
    assert rung(conv) == [line.id]
    nothing_yet(other)
  end

  test "what rang keeps its mark while another session hides it" do
    conv = session()
    stream(conv)
    first = send_call("one").id
    assert rung(conv) == [first]
    other = session(session: "claude:other")
    assert length(Hub.Presence.reach(@name, nil).numbers) == 2
    bound = send_call("two").id
    query = from(c in Hub.Call, where: c.id == ^bound)
    Hub.repo().update_all(query, set: [to_session: @number])
    stream(conv)
    assert rung(conv) == [bound]
    :gen_tcp.close(other)
    assert eventually(fn -> Hub.Presence.reach(@name, nil).numbers == [@number] end)
    stream(conv)
    nothing_yet(conv)
  end

  test "a ring that crosses its stream's cancel is given back: the next stream rings" do
    conv = session()
    ref = stream(conv)
    id = send_call("one").id
    assert rung(conv) == [id]
    send_line(conv, %{"type" => "unwait", "ref" => ref})
    stream(conv)
    assert rung(conv) == [id]
    # listening again says the event was written: a connection that ends then gives nothing back
    stream(conv)
    :gen_tcp.close(conv)
    assert eventually(fn -> not Hub.Presence.listening_for?(@number) end)
    conv = session()
    stream(conv)
    nothing_yet(conv)
  end

  test "two streams of one session that both cancel give back both rings" do
    one = session()
    ref = stream(one)
    a = send_call("one").id
    assert rung(one) == [a]
    two = session()
    ref2 = stream(two)
    b = send_call("two").id
    assert rung(two) == [b]

    send_line(one, %{"type" => "unwait", "ref" => ref})
    send_line(two, %{"type" => "unwait", "ref" => ref2})
    stream(two)
    # the first may be back before the second is
    ids = rung(two)
    if ids != [a, b], do: stream(two)
    assert ids == [a, b] or Enum.sort(ids ++ rung(two)) == [a, b]
  end

  test "a push connection keeps only the kinds it takes from ringing" do
    push = session(push: true, push_kinds: ["request"])
    conv = session()
    stream(conv)
    request = send_call("one").id
    assert %{"type" => "event"} = recv(push)
    nothing_yet(conv)
    {:ok, [line]} = Hub.say(%{from: %{name: "boss", kind: "session"}, body: "fyi"}, [@name])
    assert rung(conv) == [line.id]
    assert line.id != request
  end

  test "a stream whose number another process took rings for nobody" do
    mine = %{"pid" => 4_000_502, "started" => "Mon Jan  1 00:00:00 2001"}
    conv = session(session_from: "start", session_agent: mine)
    stream(conv)
    taker = %{mine | "pid" => 4_000_503}
    session(session_from: "hook", session_agent: taker)
    assert eventually(fn -> not Hub.Presence.listening_for?(@number) end)
    send_call("one")
    nothing_yet(conv)
  end

  test "over the wake cap the stream is silent and looks only on its timer" do
    :sys.replace_state(Hub.WakeCap, fn state ->
      for {{_, _}, %{timer: t}} <- state, is_reference(t), do: Process.cancel_timer(t)
      %{}
    end)

    # the setup puts the config back
    config = Application.get_env(:hub, :hub)
    capped = Keyword.merge(config, max_wakes_per_hour: 1, wake_window_ms: 60_000)
    Application.put_env(:hub, :hub, capped)

    conv = session()
    stream(conv)
    first = send_call("one").id
    assert rung(conv) == [first]
    stream(conv)
    held = send_call("two").id
    nothing_yet(conv)

    counter = :counters.new(1, [])
    id = "events-wake-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach(id, [:hub, :repo, :query], &__MODULE__.count/4, counter)
    on_exit(fn -> :telemetry.detach(id) end)
    nothing_yet(conv)
    # about four looks at 100 ms, never a loop
    assert :counters.get(counter, 1) < 200
    assert to_session(held) == nil
  end

  test "an ended stream rings no more" do
    conv = session()
    ref = stream(conv)
    send_line(conv, %{"type" => "unwait", "ref" => ref})
    assert eventually(fn -> not Hub.Presence.listening_for?(@number) end)
    send_call("one")
    nothing_yet(conv)
  end

  test "at most 20 items are named, the newest, with how many others wait" do
    ids = for i <- 1..23, do: {:line, send_line_row("line #{i}")}
    {items, more} = Hub.wake_items(ids)
    assert length(items) == 20 and more == 3
    assert List.last(items)["call_id"] == ids |> List.last() |> elem(1)
  end

  test "a connection without a session number is refused, and so is a subagent" do
    plain = attach("plain")
    assert {text, true} = call_tool(plain, "listen", %{"events" => true})
    assert text =~ "events need a session number"

    root = "opencode:ses_root"
    attach("work-opencode", harness: "opencode", session: root, session_from: "plugin")

    child =
      attach("work-opencode",
        harness: "opencode",
        session: "opencode:ses_child",
        session_root: root,
        session_from: "plugin"
      )

    assert {text, true} = call_tool(child, "listen", %{"events" => true})
    assert text =~ "not to its subagents"
  end

  test "through the real client: subscribed, told of a request, and the inbox tool then reads it" do
    port = mcp_client()
    request(port, 1, "events/stream", %{"name" => "hub.mail"})
    assert %{"method" => "notifications/events/active"} = frame(port)
    await_attach(fn -> Hub.Presence.listening_for?(@number) end)

    first = send_call("the secret plan").id
    assert %{"method" => "notifications/events/event", "params" => event} = frame(port)
    assert event["name"] == "hub.mail"

    assert [%{"kind" => "request", "call_id" => ^first, "from" => "boss"}] =
             event["data"]["items"]

    refute inspect(event) =~ "secret plan"

    request(port, 2, "tools/call", %{"name" => "inbox", "arguments" => %{}})
    assert %{"id" => 2, "result" => %{"content" => [%{"text" => text} | _]}} = frame(port)
    assert text =~ "the secret plan"

    # held again by itself: the next one is told of too, and alone
    await_child(fn -> Hub.Presence.listening_for?(@number) end)
    second = send_call("two").id
    assert %{"params" => %{"data" => %{"items" => items}}} = frame(port)
    assert [%{"call_id" => ^second}] = items

    await_child(fn -> Hub.Presence.listening_for?(@number) end)
    params = %{"requestId" => 1}
    message = %{jsonrpc: "2.0", method: "notifications/cancelled", params: params}
    Port.command(port, [JSON.encode!(message), "\n"])
    await_child(fn -> not Hub.Presence.listening_for?(@number) end)
    send_call("three")
    refute_receive {^port, {:data, _}}, 500
  end

  # The client under a Claude Code of its own (perl by that name), apart from this test's
  # processes: a session's number belongs to the agent process above its client.
  defp mcp_client do
    root = Application.fetch_env!(:hub, :test_root)
    home = Path.join(root, "events-wake-#{System.unique_integer([:positive])}")
    File.mkdir!(home)
    claude = Path.join(home, "claude")
    File.ln_s!(System.find_executable("perl"), claude)
    run = Path.join(home, "run.pl")
    File.write!(run, "exit(system(@ARGV) >> 8);\n")
    "claude:" <> id = @number

    argv =
      [claude, run, System.find_executable("elixir"), @client, "mcp", "--as", @name] ++
        ["--socket", Hub.Socket.socket_path(), "--harness", "claude", "--events"]

    env = [
      {"HOME", home},
      {"HUB_HOME", home},
      {"HUB_NAME", nil},
      {"HUB_HEADLESS_TURN", nil},
      {"REX_BLOCK", nil},
      {"CLAUDE_CODE_SESSION_ID", id}
    ]

    {_pid, port} = detached_port(argv, cd: home, env: env, line: 1_000_000)
    port
  end

  defp request(port, id, method, params) do
    params = Map.put(params, "_meta", @meta)
    message = %{jsonrpc: "2.0", id: id, method: method, params: params}
    Port.command(port, [JSON.encode!(message), "\n"])
  end

  defp frame(port) do
    assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()
    JSON.decode!(line)
  end

  defp send_line_row(body) do
    at = DateTime.utc_now()

    Hub.repo().insert!(%Hub.Call{
      from_name: "boss",
      from_kind: "session",
      to_name: @name,
      to_kind: "session",
      body: body,
      status: "said",
      deadline_at: DateTime.add(at, 60)
    }).id
  end
end
