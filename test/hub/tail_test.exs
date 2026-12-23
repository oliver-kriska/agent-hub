defmodule Hub.TailTest do
  # `hub tail` through the real priv/hub/hub.exs: scrollback, follow, filters, reconnect, and
  # that a tail is nobody (no name, no presence, nothing written) and cannot hold the hub up.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query

  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()

  setup do
    on_exit(fn -> Hub.Test.Helpers.stop_connections() end)

    :ok
  end

  # a no-follow tail, run to its end
  defp tail(args, env \\ []) do
    System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path(), "tail" | args],
      env: env,
      stderr_to_stdout: true
    )
  end

  defp json_tail(args) do
    {out, 0} = tail(["--json", "--no-follow" | args])
    out |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  end

  # a following tail: an OS process whose lines arrive as messages
  defp start_tail(args) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 1_000_000},
        args: [@client, "--socket", Hub.Socket.socket_path(), "tail" | args]
      ])

    # Only the OS process this test started, by the pid its port reported; on_exit runs in
    # another process (no port, no dictionary), so the pid is taken now. Registered after
    # setup's, it runs before the connections are stopped.
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(os_pid)], stderr_to_stdout: true) end)
    port
  end

  # Each tail is a child BEAM: its waits are HubHelpers' (child_wait_ms/0 says what was
  # measured). A test may wait for a tail more than once.
  @tail_wait_ms Hub.Test.Helpers.child_wait_ms()
  @moduletag timeout: 5 * @tail_wait_ms

  # The hub has set the tail up (read its scrollback, cursor at the ledger's end) and polls.
  defp await_tail_ready do
    await_child(fn ->
      Enum.any?(tail_conns(), fn pid ->
        match?(%{tail: %{caught_up: true}}, :sys.get_state(pid))
      end)
    end)
  end

  defp tail_conns do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Hub.ConnSup),
        match?(%{mode: :tail}, :sys.get_state(pid)),
        do: pid
  end

  # what the hub's own dispatches write after a call has settled
  defp settle do
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    eventually(fn -> Hub.Timeline.stats().pending == 0 end)
  end

  defp next_line(port, timeout \\ @tail_wait_ms) do
    receive do
      {^port, {:data, {:eol, line}}} -> line
    after
      timeout -> flunk("no line from the tail in #{timeout} ms")
    end
  end

  # lines until one matches
  defp await_line(port, fun, seen \\ []) do
    line = next_line(port)
    if fun.(line), do: {line, Enum.reverse(seen)}, else: await_line(port, fun, [line | seen])
  end

  defp await_json(port, fun) do
    {line, seen} =
      await_line(port, fn l -> match?({:ok, %{}}, JSON.decode(l)) and fun.(JSON.decode!(l)) end)

    {JSON.decode!(line), seen}
  end

  defp ask!(from, to, text) do
    {sent, false} = call_tool(from, "ask", %{"to" => to, "request" => text})
    [_, id] = Regex.run(~r/call (\d+)/, sent)
    String.to_integer(id)
  end

  # the calls of the JSON events among `lines` (of one kind, or any)
  defp call_ids(lines, kind \\ nil) do
    for line <- lines,
        {:ok, %{"call_id" => id} = event} <- [JSON.decode(line)],
        kind in [nil, event["kind"]],
        do: id
  end

  defp events_count, do: Hub.repo().aggregate(Hub.Event, :count)

  test "scrollback: the last -n events, oldest first, one line each; --json carries the id" do
    alice = attach("alice-t")
    _bob = attach("bob-t")
    ids = for i <- 1..4, do: ask!(alice, "bob-t", "question #{i}\nsecond line")

    settle()

    for kind <- ~w(offered acknowledged unconfirmed retry),
        do: Hub.log(List.last(ids), kind, %{kind: "hub", principal: "dispatch"}, nil)

    events = json_tail(["-n", "3"])
    assert length(events) == 3
    assert Enum.map(events, & &1["id"]) == Enum.sort(Enum.map(events, & &1["id"]))
    last = Hub.repo().one(from e in Hub.Event, where: e.kind == "request", select: max(e.id))
    assert List.last(events)["id"] == last
    assert Enum.map(events, & &1["call_id"]) == Enum.take(ids, -3)

    assert Enum.all?(
             events,
             &(&1["kind"] == "request" and not Map.has_key?(&1["meta"], "timeline"))
           )

    {out, 0} = tail(["--no-follow", "-n", "100", "--call", Integer.to_string(List.last(ids))])
    [request | _] = String.split(out, "\n", trim: true)

    assert request =~
             ~r/^(\d{4}-\d\d-\d\d )?\d\d:\d\d:\d\d  ##{List.last(ids)}  alice-t → bob-t  request  question 4 …$/

    {out, 0} = tail(["--no-follow", "--full", "--call", Integer.to_string(List.last(ids))])
    assert out =~ "request  question 4\n    second line\n"

    assert {"", 0} = tail(["--no-follow", "-n", "0"])
  end

  test "follow: a new request, note, progress and answer arrive as they happen" do
    alice = attach("alice-f")
    bob = attach("bob-f")
    port = start_tail(["--json", "-n", "0"])
    await_tail_ready()

    id = ask!(alice, "bob-f", "please look")

    assert {%{"kind" => "request", "from" => "alice-f", "to" => "bob-f", "call_id" => ^id}, _} =
             await_json(port, &(&1["kind"] == "request"))

    {_, false} = call_tool(alice, "note", %{"call_id" => id, "text" => "one more thing"})

    assert {%{"from" => "alice-f", "to" => "bob-f", "text" => "one more thing"}, _} =
             await_json(port, &(&1["kind"] == "note"))

    {_, false} = call_tool(bob, "progress", %{"call_id" => id, "text" => "halfway"})

    assert {%{"from" => "bob-f", "to" => "alice-f", "text" => "halfway"}, _} =
             await_json(port, &(&1["kind"] == "progress"))

    {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "done"})

    assert {%{"from" => "bob-f", "to" => "alice-f", "text" => "done"}, _} =
             await_json(port, &(&1["kind"] == "answered"))
  end

  test "filters: --name, --call, --after" do
    alice = attach("alice-x")
    _bob = attach("bob-x")
    _carol = attach("carol-x")
    to_bob = ask!(alice, "bob-x", "for bob")
    to_carol = ask!(alice, "carol-x", "for carol")

    bob_events = json_tail(["-n", "100", "--name", "bob-x"])
    assert bob_events != []
    assert Enum.all?(bob_events, &(&1["call_id"] == to_bob))

    carol_events = json_tail(["-n", "100", "--call", Integer.to_string(to_carol)])
    assert Enum.map(carol_events, & &1["kind"]) |> Enum.member?("request")
    assert Enum.all?(carol_events, &(&1["call_id"] == to_carol))

    [first | _] = json_tail(["-n", "100", "--call", Integer.to_string(to_bob)])
    later = json_tail(["--after", Integer.to_string(first["id"])])
    assert Enum.all?(later, &(&1["id"] > first["id"]))
    assert Enum.any?(later, &(&1["call_id"] == to_carol))

    assert {out, 2} = tail(["--call", "x"])
    assert out =~ "--call"
  end

  test "a hub restart or a dropped connection: it reconnects and goes on from its cursor, no gap, no repeat" do
    alice = attach("alice-r")
    _bob = attach("bob-r")
    first = ask!(alice, "bob-r", "before")
    port = start_tail(["--json", "--name", "bob-r", "-n", "100"])
    {%{"call_id" => ^first}, _} = await_json(port, &(&1["kind"] == "request"))
    await_tail_ready()

    # the listener goes away and the tail's connection with it; calls go on meanwhile
    :ok = Supervisor.terminate_child(Hub.Supervisor, Hub.Socket)

    for pid <- tail_conns(), do: GenServer.stop(pid, :normal)

    # alice's own connection outlives the listener
    during = ask!(alice, "bob-r", "while away")

    {:ok, _} = Supervisor.restart_child(Hub.Supervisor, Hub.Socket)

    {back, _} = await_line(port, &(&1 =~ "hub: the hub"))
    assert back =~ "continuing after event"
    {%{"call_id" => got}, seen} = await_json(port, &(&1["kind"] == "request"))
    assert got == during
    refute first in call_ids(seen)

    after_back = ask!(attach("alice-r2"), "bob-r", "after")
    {%{"call_id" => ^after_back}, seen} = await_json(port, &(&1["kind"] == "request"))
    refute during in call_ids(seen, "request")
  end

  test "a tail is nobody: not in agents, marks nothing delivered, writes no event, cannot answer" do
    alice = attach("alice-n")
    _bob = attach("bob-n")
    id = ask!(alice, "bob-n", "anyone?")
    # whatever the dispatch of the ask writes is written before the count
    settle()
    before = events_count()

    names = fn ->
      {text, false} = call_tool(alice, "agents", %{})
      text |> JSON.decode!() |> Map.fetch!("endpoints") |> Enum.map(& &1["name"]) |> Enum.sort()
    end

    agents_before = names.()
    call = Hub.repo().get!(Hub.Call, id)

    port = start_tail(["--json", "-n", "5"])
    _ = next_line(port)

    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(sock, %{"type" => "tail", "n" => 0})
    {:ok, line} = :gen_tcp.recv(sock, 0, 5_000)
    assert %{"type" => "tail_welcome"} = JSON.decode!(line)

    {:ok, line} = :gen_tcp.recv(sock, 0, 5_000)
    assert %{"type" => "caught_up"} = JSON.decode!(line)

    # a tool on a tail connection is ignored: it has no name to act as
    send_line(sock, %{
      "type" => "tool",
      "ref" => "1",
      "name" => "answer",
      "args" => %{"call_id" => id, "text" => "x"}
    })

    assert {:error, :timeout} = :gen_tcp.recv(sock, 0, 1_000)

    assert names.() == agents_before

    assert Registry.select(Hub.Presence, [{{:"$1", :_, :_}, [], [:"$1"]}]) |> Enum.sort() == [
             "alice-n",
             "bob-n"
           ]

    assert Hub.repo().get!(Hub.Call, id) == call
    assert events_count() == before
    :gen_tcp.close(sock)
  end

  test "escape sequences, controls and bidi overrides from agents never reach the terminal" do
    alice = attach("alice-e")
    _bob = attach("bob-e")
    nasty = "ok \e[2J\e[31mred\e[0m \e]0;pwned\a title\rover \u202Eevil\u0007 \u009B31m end"
    id = ask!(alice, "bob-e", nasty)

    {out, 0} = tail(["--no-follow", "--full", "--call", Integer.to_string(id)])
    refute out =~ "\e"
    refute out =~ "\u202E"
    refute out =~ "\u009B"
    refute out =~ "\a"
    refute out =~ "\r"
    assert out =~ "ok red ␛0;pwned title\n    over evil  end"

    {out, 0} = tail(["--no-follow", "--json", "--call", Integer.to_string(id)])
    refute out =~ "\e"
    refute out =~ "\u202E"
    refute out =~ "\u009B"

    request =
      out
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.find(&(&1["kind"] == "request"))

    assert request["text"] == nasty
    assert out =~ ~r/\\u001b\[2J/i
    assert out =~ ~S(\u202e)
  end

  test "colour only on a terminal; lines cut to its width" do
    alice = attach("alice-c")
    _bob = attach("bob-c")
    id = ask!(alice, "bob-c", String.duplicate("long words ", 30))
    args = ["--no-follow", "--call", Integer.to_string(id)]

    {out, 0} = tail(args, [{"HUB_TAIL_COLUMNS", nil}, {"NO_COLOR", nil}])
    refute out =~ "\e["
    assert out =~ String.duplicate("long words ", 29)

    {out, 0} = tail(args, [{"HUB_TAIL_COLUMNS", "80"}, {"NO_COLOR", nil}])

    [line | _] = String.split(out, "\n", trim: true)
    assert line =~ "\e[33mrequest\e[0m"
    assert String.ends_with?(line, "…")
    assert String.length(String.replace(line, ~r/\e\[[0-9;]*m/, "")) == 80

    {out, 0} = tail(args, [{"HUB_TAIL_COLUMNS", "80"}, {"NO_COLOR", "1"}])
    refute out =~ "\e["
  end

  test "stdout closed early (a pipe into head): it ends quietly" do
    alice = attach("alice-p")
    _bob = attach("bob-p")
    for i <- 1..5, do: ask!(alice, "bob-p", "line #{i}")

    {out, 0} =
      System.cmd("sh", [
        "-c",
        ~s(elixir "$0" --socket "$1" tail --no-follow 2>&1 | head -1),
        @client,
        Hub.Socket.socket_path()
      ])

    assert [_one] = String.split(out, "\n", trim: true)
    refute out =~ "rror"
  end

  test "a backlog over a page comes in order, once, with one caught_up; bad arguments are refused" do
    start = Hub.Tail.last_id()
    # more than the open-call limit allows: written straight to the ledger
    who = %{kind: "session", principal: "alice-b", via: nil}
    for i <- 1..(Hub.Tail.page_size() + 30), do: Hub.log(nil, "request", who, "q #{i}")

    events = json_tail(["--after", Integer.to_string(start)])
    ids = Enum.map(events, & &1["id"])
    assert ids == Enum.sort(Enum.uniq(ids))
    assert length(ids) == Hub.Tail.last_id() - start
    assert Enum.count(events, &(&1["kind"] == "request")) == Hub.Tail.page_size() + 30

    assert {out, 1} = tail(["--no-follow", "-n", "-1"])
    assert out =~ "hub refused: tail: n must be"
    assert {out, 1} = tail(["--no-follow", "--after", "-5"])
    assert out =~ "hub refused: tail: after must be"

    {out, 0} = tail(["--no-follow", "--after", "999999999"])
    assert out =~ "past the hub's last"
  end

  test "a tail that stops reading does not hold the hub up; it is closed" do
    alice = attach("alice-s")
    bob = attach("bob-s", push: true)

    {:ok, stuck} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false,
        buffer: 1024,
        recbuf: 1024
      ])

    send_line(stuck, %{"type" => "tail", "n" => 0})

    await_tail_ready()
    [tail_pid] = tail_conns()

    ref = Process.monitor(tail_pid)

    big = String.duplicate("x", 50_000)

    for i <- 1..20 do
      started = System.monotonic_time(:millisecond)
      id = ask!(alice, "bob-s", "#{i} #{big}")
      event = await_event(bob, 5_000)
      assert event["meta"]["call_id"] == Integer.to_string(id)
      # a hub held up by the stuck tail would take the socket's send timeout on a write
      assert System.monotonic_time(:millisecond) - started < Hub.Conn.send_timeout_ms()
    end

    assert_receive {:DOWN, ^ref, :process, _, :normal}, Hub.Conn.send_timeout_ms() + 5_000
    :gen_tcp.close(stuck)
  end
end
