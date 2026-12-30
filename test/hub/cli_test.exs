defmodule Hub.CliTest do
  # The real priv/hub/hub.exs, as any harness would run it (shell CLI and stdio MCP server).
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()
  # An MCP server's first line includes the child VM's startup.
  @mcp_start_ms Hub.Test.Helpers.child_wait_ms()
  # a test may wait for a child more than once
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  setup do
    on_exit(fn ->
      Hub.Test.Helpers.stop_connections()
    end)

    :ok
  end

  defp call_status(sent) do
    [_, id] = Regex.run(~r/call (\d+)/, sent)
    Hub.repo().get!(Hub.Call, String.to_integer(id)).status
  end

  defp hub(args, env \\ []),
    do:
      System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path() | args],
        stderr_to_stdout: true,
        # nothing from the surroundings turns listening off (`hub listen` prints it)
        env: Enum.uniq_by(env ++ [{"HUB_LISTEN", nil}], &elem(&1, 0))
      )

  test "agents, ask with wait, inbox and answer from a shell" do
    {:ok, _} = Hub.register_session("seo-cli", "SEO")
    {out, 0} = hub(["--as", "shell-a", "agents"])
    assert Enum.any?(Jason.decode!(out)["endpoints"], &(&1["name"] == "seo-cli"))

    bob = attach("bob", push: true)
    task = Task.async(fn -> hub(["--as", "shell-a", "ask", "bob", "ping?", "--wait", "20"]) end)
    event = await_event(bob, child_wait_ms())
    assert event["meta"]["from"] == "shell-a"

    {_, false} =
      call_tool(bob, "answer", %{"call_id" => event["meta"]["call_id"], "text" => "pong"})

    assert {out, 0} = Task.await(task, child_wait_ms())
    assert out =~ "pong"

    # a shell endpoint answering a request
    alice = attach("alice")
    {sent, false} = call_tool(alice, "ask", %{"to" => "shell-a", "request" => "your turn"})
    [_, id] = Regex.run(~r/call (\d+)/, sent)
    {out, 0} = hub(["--as", "shell-a", "inbox"])
    assert out =~ "your turn"
    {out, 0} = hub(["--as", "shell-a", "answer", id, "done it"])
    assert out =~ "recorded"
    eventually(fn -> Hub.repo().get!(Hub.Call, String.to_integer(id)).status == "answered" end)

    assert {out, 1} = hub(["--as", "shell-a", "ask", "nobody", "x"])
    assert out =~ ~s(no endpoint named "nobody"; check the directory)
    # how a name comes to exist, with no command made of the name asked for
    assert out =~ "A name exists once its session has run `hub --as NAME inbox`"
  end

  test "a tool's refusal goes to stdout, a name another session owns to stderr" do
    # stdout alone
    out = fn args ->
      command = ~s(exec elixir "$@" 2>/dev/null)
      args = ["-c", command, "sh", @client, "--socket", Hub.Socket.socket_path() | args]
      System.cmd("sh", args, env: [{"HUB_LISTEN", nil}])
    end

    assert {text, 1} = out.(["--as", "shell-a", "ask", "nobody", "x"])
    assert text =~ ~s(no endpoint named "nobody")
    assert {text, 1} = out.(["--as", "shell-a", "status", "999999"])
    assert text =~ "999999"

    {_sock, _welcome} = attach_welcome("taken-name", secret: nil)
    assert {"", 1} = out.(["--as", "taken-name", "inbox"])
    assert {text, 1} = hub(["--as", "taken-name", "inbox"])
    assert text =~ "taken-name is owned by another session"
  end

  @tag timeout: 6 * child_wait_ms()
  test "status --wait times out open, then exits 3 on failure during a wait; plain status exits 0",
       %{tmp_dir: tmp} do
    bob = attach("status-b", push: true)
    assert {_, 0} = hub(["--as", "status-a", "ask", "status-b", "check this"])
    id = await_event(bob, child_wait_ms())["meta"]["call_id"]
    delivery_recorded(String.to_integer(id))
    args = ["--as", "status-a", "status", id]
    assert {text, 0} = hub(args ++ ["--wait", "0"])
    refute Map.has_key?(Jason.decode!(text), "timed_out")
    assert {_, 0} = hub(["--as", "status-a", "status", "--wait", "0"])
    assert {text, 0} = hub(args ++ ["--wait", "1"])
    assert %{"status" => "delivered", "timed_out" => true} = Jason.decode!(text)

    task = Task.async(fn -> hub(args ++ ["--wait", "30"]) end)
    await_child(fn -> Registry.lookup(Hub.Presence, {:status, "status-a"}) != [] end)

    {_, false} =
      call_tool(bob, "answer", %{"call_id" => id, "text" => "blocked", "status" => "failed"})

    assert {text, 3} = Task.await(task, child_wait_ms())
    assert %{"status" => "failed", "timed_out" => false} = Jason.decode!(text)
    assert {text, 0} = hub(args)
    refute Map.has_key?(Jason.decode!(text), "timed_out")

    # An already closed call returns immediately, even at the wait limit.
    assert {text, 3} = hub(args ++ ["--wait", "600"])
    assert %{"status" => "failed"} = Jason.decode!(text)
    err = Path.join(tmp, "err")

    assert {text, 3} =
             System.cmd("sh", [
               "-c",
               ~S(exec elixir "$@" 2> "$0"),
               err,
               @client,
               "--socket",
               Hub.Socket.socket_path() | args ++ ["--wait", "601"]
             ])

    assert %{"status" => "failed"} = Jason.decode!(text)
    assert File.read!(err) == "hub: status --wait 601 shortened to 600 seconds\n"
  end

  # `cancelled` exits 3 with failed and expired (HubCli.exit_code/2); a caller's own cancel
  # hands it no answer, so it is not driven here
  @tag timeout: 5 * child_wait_ms()
  test "ask --wait exits 0 when answered, 3 when the call failed or expired, 0 when still open" do
    bob = attach("bob-x", push: true)

    for {how, code} <- [{"answered", 0}, {"failed", 3}, {"expired", 3}] do
      task =
        Task.async(fn -> hub(["--as", "asker-x", "ask", "bob-x", "q #{how}", "--wait", "10"]) end)

      event = await_event(bob, child_wait_ms())
      assert event["content"] =~ "q #{how}"
      id = event["meta"]["call_id"]

      case how do
        "answered" ->
          {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "ok"})

        "failed" ->
          {_, false} =
            call_tool(bob, "answer", %{"call_id" => id, "text" => "cannot", "status" => "failed"})

        "expired" ->
          past = DateTime.add(DateTime.utc_now(), -60)
          call_id = String.to_integer(id)

          Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^call_id),
            set: [deadline_at: past]
          )

          Hub.sweep()
          assert Hub.repo().get!(Hub.Call, call_id).status == "expired"
          Hub.dispatch(call_id)
      end

      assert {_out, ^code} = Task.await(task, child_wait_ms())
    end

    # a wait that ends with the call still open: 0, as before
    assert {out, 0} = hub(["--as", "asker-x", "ask", "bob-x", "slow", "--wait", "1"])

    assert out =~
             ~r/no answer to call \d+ yet \(status delivered, pushed to a channel\)\. It is still open/
  end

  # The ask's wait runs out now, the way its own timer would: its connection (NAME's, holding
  # one wait for which `ready?` holds) gets `{:wait_expired, ref}`. A test that closes a call
  # first and then ends the wait this way needs no race against the timer (set long).
  defp expire_wait(name, ready?) do
    {conn, ref} =
      await_child(fn ->
        Registry.lookup(Hub.Presence, name)
        |> Enum.find_value(fn {pid, _} ->
          case Map.to_list(:sys.get_state(pid).waits) do
            [{ref, wait}] -> ready?.(wait) && {pid, ref}
            _ -> nil
          end
        end)
      end)

    send(conn, {:wait_expired, ref})
  end

  # The dispatcher has recorded the push (the call `delivered`, its `delivered` event logged).
  # A test that closes the call before that, right after the callee read the push, makes the
  # dispatcher take it as closed while being delivered and tell the callee it was withdrawn
  # (`Hub.delivered_after_close/1`): an extra event the next read would take for a request.
  defp delivery_recorded(id) do
    eventually(
      fn ->
        match?(%Hub.Call{status: "delivered"}, Hub.repo().get(Hub.Call, id)) and
          Hub.repo().exists?(
            from e in Hub.Event, where: e.call_id == ^id and e.kind == "delivered"
          )
      end,
      1_000
    )
  end

  # The call closes while the ask waits, but its outcome never reaches the wait (no dispatch
  # here): the timeout says what `status` says now, and the exit code follows it.
  @tag timeout: 5 * child_wait_ms()
  test "ask --wait that times out on a call closed meanwhile says its status, not still open" do
    bob = attach("bob-y", push: true)

    for {status, code} <- [{"answered", 0}, {"expired", 3}, {"cancelled", 3}, {"failed", 3}] do
      task =
        Task.async(fn ->
          hub(["--as", "asker-y", "ask", "bob-y", "q #{status}", "--wait", "120"])
        end)

      # this iteration's request (its text names the status), not an earlier one's
      event = await_event(bob, child_wait_ms())
      assert %{"kind" => "request"} = event["meta"]
      assert event["content"] =~ "q #{status}"
      id = String.to_integer(event["meta"]["call_id"])
      delivery_recorded(id)

      {1, _} =
        Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^id),
          set: [status: status, answer: "a", answered_at: DateTime.utc_now()]
        )

      expire_wait("asker-y", &match?(%{type: :answer, call_id: ^id}, &1))
      assert {out, ^code} = Task.await(task, child_wait_ms())
      assert out =~ "call #{id} is no longer open (status #{status}): its "
      refute out =~ "still open"
    end
  end

  test "a command line it cannot run exits 2 and names what is wrong" do
    # no hub is needed: nothing is sent
    sock = "/tmp/hub-cli-args-#{System.pid()}.sock"

    for {args, why} <- [
          {["--as", "bob", "next", "#", "waits"],
           "unexpected argument(s) after next: # waits; a # in a pasted line is a word"},
          {["--as", "bob", "--wiat", "5", "whoami"],
           "unknown or malformed option(s): --wiat; did you mean --wait?; text that starts with - goes after --"},
          {["--as", "bob", "ask", "x", "q", "--no-wait"],
           "unknown or malformed option(s): --no-wait; leave it out: only --wait SECONDS makes an ask wait; "},
          {["--as", "bob", "--wait", "soon", "whoami"],
           "unknown or malformed option(s): --wait soon; text that starts with - goes after --"},
          {["--as", "bob", "answer", "5", "--- a/file"],
           "unknown or malformed option(s): --- a/file; text that starts with - goes after --"},
          {["--as", "bob", "frob"], ~s(unknown command "frob" \()},
          {["--as", "bob", "help"], ~s(unknown command "help" \()},
          {["--as", "bob", "anser", "5", "x"],
           ~s(unknown command "anser"; did you mean `hub answer`?)},
          {["--as", "bob", "show", "5"], ~s(unknown command "show"; `hub status CALL_ID`)},
          {["--as", "bob", "ask", "x"], "ask takes 2 argument(s), got 1"},
          {["--as", "bob", "say", "x", "--session", "1111", "fyi"],
           "say does not take --session; for a line about a call, use `hub say --re ID`"},
          {["--as", "bob", "status", "1", "2"], "unexpected argument(s) after status: 2"},
          {["mcp", "--as", "bob", "extra"], "unexpected argument(s) after mcp: extra"},
          {["--as", "bob"], "no command given"}
        ] do
      assert {out, 2} =
               System.cmd("elixir", [@client, "--socket", sock | args], stderr_to_stdout: true)

      assert out =~ "hub: " <> why, inspect(args)
    end

    assert {out, 0} = System.cmd("elixir", [@script, "--help"], stderr_to_stdout: true)
    assert out =~ "exit status: 0 done"

    # `-h` is `--help`, alone or after a command, never a refused option
    for args <- [["-h"], ["doctor", "-h"]] do
      assert {out, 0} =
               System.cmd("elixir", [@client, "--socket", sock | args], stderr_to_stdout: true)

      assert out =~ "exit status: 0 done"
      assert out =~ "hub.exs --help | -h"
    end

    # after a command: its entries and the lines for every command, not the others
    assert {out, 0} =
             System.cmd("elixir", [@client, "--socket", sock, "ask", "--help"],
               stderr_to_stdout: true
             )

    assert out =~ "ask TO \"request\""
    assert out =~ "exit status: 0 done"
    refute out =~ "inbox [--wait SECONDS]"

    # a command no entry names: the whole list
    assert {all, 0} =
             System.cmd("elixir", [@client, "--socket", sock, "nosuch", "--help"],
               stderr_to_stdout: true
             )

    assert all =~ "inbox [--wait SECONDS]" and all =~ "ask TO"
  end

  test "ask --wait that loses the hub and cannot wait again says which call was sent and where its answer will be" do
    attach("bob")

    # no time to reconnect in: as before the re-wait
    task =
      Task.async(fn ->
        hub(["--as", "asker", "ask", "bob", "ping?", "--wait", "60"], [{"HUB_REWAIT_MS", "0"}])
      end)

    await_waiting("asker")
    # the ask tool records the call before the connection holds the wait
    [call] = Hub.repo().all(from c in Hub.Call, where: c.from_name == "asker")
    drop("asker")

    assert {:ok, {out, 1}} =
             Task.yield(task, child_wait_ms()) || Task.shutdown(task, :brutal_kill)

    # bob is attached with nothing listening (no push, no waiter): said at once; then the
    # call's number, before the wait
    assert [warning, waiting, line] = String.split(out, "\n", trim: true)

    assert warning =~ "hub: This hub has seen no listener of bob (since it started at "

    assert waiting ==
             "hub: call #{call.id} sent; waiting for the answer (`hub --as asker cancel ID` " <>
               "withdraws one, `hub --as asker status` lists your open calls)"

    assert line ==
             "hub: the hub went away (:closed) while this waited for an answer; call #{call.id} " <>
               "was sent and stays open: once the hub is back, its answer is in `inbox` (as asker) " <>
               "or `status #{call.id}`"

    assert Hub.repo().get!(Hub.Call, call.id).status == "pending"
  end

  test "ask --wait that loses the hub waits again on the same call and prints its answer" do
    attach("bob-r")
    task = Task.async(fn -> hub(["--as", "asker-r", "ask", "bob-r", "ping?", "--wait", "60"]) end)
    await_waiting("asker-r")
    [call] = Hub.repo().all(from c in Hub.Call, where: c.from_name == "asker-r")
    drop("asker-r")

    # back on its own, waiting on the same call (`await`), with no second request
    await_waiting("asker-r")
    assert Hub.repo().aggregate(from(c in Hub.Call, where: c.from_name == "asker-r"), :count) == 1
    {:ok, _} = Hub.answer(call.id, "bob-r", "pong")

    assert {:ok, {out, 0}} =
             Task.yield(task, child_wait_ms()) || Task.shutdown(task, :brutal_kill)

    assert out =~
             "hub: the hub went away (:closed); reconnected, still waiting for call #{call.id}\n"

    assert out =~ "pong"
    refute out =~ "stays open"
    eventually(fn -> Hub.repo().get!(Hub.Call, call.id).answer_delivered_at end)
  end

  # Answered while the ask is away, with a push connection of the same name (an Amp plugin's
  # `mcp --push` beside the thread's `hub ask --wait`): the push takes it then, alone, and is
  # marked; the ask, back, says the same outcome again (`await` on a call handed back). Two
  # copies in that session, where before this branch the ask ended with "the hub went away".
  test "ask --wait answered while away, with a push sibling: pushed once, then said again" do
    attach("bob-s")
    task = Task.async(fn -> hub(["--as", "asker-s", "ask", "bob-s", "ping?", "--wait", "60"]) end)
    first = waiting("asker-s", nil)
    call = Hub.repo().get_by!(Hub.Call, from_name: "asker-s")
    sibling = attach("asker-s", push: true, secret: File.read!(secret_file("asker-s")))

    # the ask's own reconnect is held (its connection is not started) until the push is done;
    # resumed also if the test is killed in between
    on_exit(fn -> :sys.resume(Hub.ConnSup) end)
    :sys.suspend(Hub.ConnSup)

    try do
      GenServer.stop(first, :normal, 5_000)
      {:ok, _} = Hub.answer(call.id, "bob-s", "pong")
      call_id = "#{call.id}"
      assert %{"meta" => %{"kind" => "answer", "call_id" => ^call_id}} = recv(sibling, 10_000)
      eventually(fn -> Hub.repo().get!(Hub.Call, call.id).answer_delivered_at end)
    after
      :sys.resume(Hub.ConnSup)
    end

    assert {:ok, {out, 0}} =
             Task.yield(task, child_wait_ms()) || Task.shutdown(task, :brutal_kill)

    assert out =~ "reconnected, still waiting for call #{call.id}\n"
    assert length(Regex.scan(~r/pong/, out)) == 1
    # the sibling got it once; one mark, by the push
    assert {:error, :timeout} = recv(sibling, 1_000)

    assert [%{"how" => "push"}] =
             Hub.repo().all(
               from e in Hub.Event,
                 where: e.call_id == ^call.id and e.kind == "answer_delivered",
                 select: e.meta
             )
  end

  # NAME's connection, other than `not`, whose `ask` (or `await`) waits
  defp waiting(name, other) do
    await_child(fn ->
      Registry.lookup(Hub.Presence, name)
      |> Enum.find_value(fn {pid, _} ->
        pid != other and map_size(:sys.get_state(pid).waits) == 1 and pid
      end)
    end)
  end

  # A hub that comes back as an older build (no `await`), goes away again during the second
  # wait, is not back (refuses, or never welcomes) within the bound, or a loss after the ask's
  # own time is up:
  # today's words, exit 1, and no further connection.
  @tag timeout: 180_000
  test "ask --wait's second wait ends as before on an older hub, a second loss, no hub, or no time" do
    for {how, second} <- [
          # The client takes `accepted` whenever it comes, here after its own 1 s is up: lost
          # then, with no time left, it does not reconnect at all.
          late: nil,
          gone: fn s, _ref -> :gen_tcp.send(s, ~s({"type":"rejected","reason":"not now"}\n)) end,
          # takes the attach and says nothing: waited for until the bound, not a minute
          silent: fn _s, _ref -> Process.sleep(120_000) end,
          older: fn s, ref ->
            :gen_tcp.send(
              s,
              ~s({"type":"tool_result","ref":"#{ref}","text":"unknown tool await","is_error":true}\n)
            )
          end,
          again: fn s, ref ->
            :gen_tcp.send(s, ~s({"type":"accepted","ref":"#{ref}","call_id":7}\n))
          end
        ] do
      path = Path.join(Path.dirname(Hub.Socket.socket_path()), "rw-#{how}.sock")
      test = self()
      seen = :counters.new(1, [])

      accepts =
        fake_hub(path, fn s ->
          :counters.add(seen, 1, 1)
          {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())

          if how in [:gone, :silent] and :counters.get(seen, 1) > 1 do
            second.(s, nil)
          else
            :gen_tcp.send(s, ~s({"type":"welcome","name":"rw"}\n))
            {:ok, tool} = :gen_tcp.recv(s, 0, child_wait_ms())
            %{"ref" => ref} = msg = JSON.decode!(tool)
            send(test, {:tool, how, msg["name"], msg["args"]})

            case :counters.get(seen, 1) do
              1 ->
                if how == :late, do: Process.sleep(1_200)
                :gen_tcp.send(s, ~s({"type":"accepted","ref":"#{ref}","call_id":7}\n))

              _ ->
                second.(s, ref)
            end
          end
        end)

      started = System.monotonic_time(:millisecond)

      assert {out, 1} =
               System.cmd(
                 "elixir",
                 [
                   @client,
                   "--socket",
                   path,
                   "--as",
                   "rw",
                   "ask",
                   "x",
                   "q",
                   "--wait",
                   if(how == :late, do: "1", else: "60")
                 ],
                 stderr_to_stdout: true,
                 env: [{"HUB_REWAIT_MS", if(how in [:gone, :silent], do: "3000", else: "60000")}]
               )

      assert_received {:tool, ^how, "ask", _}

      cond do
        how == :late ->
          refute out =~ "reconnected"
          assert :counters.get(accepts, 1) == 1

        how == :gone ->
          # refused at attach (so never at `await`), once a second, for the 3 s bound only
          assert System.monotonic_time(:millisecond) - started < 40_000
          assert :counters.get(accepts, 1) in 2..6

        how == :silent ->
          assert System.monotonic_time(:millisecond) - started < 40_000
          assert :counters.get(accepts, 1) == 2

        true ->
          assert_received {:tool, ^how, "await", %{"call_id" => 7, "wait_seconds" => left}}
          # what is left of its 60 s, not 60 again: at least 60 less the whole run so far (a
          # loaded machine can take many seconds to start the client)
          elapsed = div(System.monotonic_time(:millisecond) - started, 1_000)
          assert left <= 60 and left >= 60 - elapsed - 1, inspect({left, elapsed})

          assert out =~
                   "hub: the hub went away (:closed); reconnected, still waiting for call 7\n"

          assert :counters.get(accepts, 1) == 2
      end

      assert String.ends_with?(
               out,
               "hub: the hub went away (:closed) while this waited for an answer; call 7 was sent " <>
                 "and stays open: once the hub is back, its answer is in `inbox` (as rw) or `status 7`\n"
             ),
             inspect({how, out})
    end
  end

  @tag :tmp_dir
  @tag timeout: 6 * Hub.Test.Helpers.child_wait_ms()
  test "read-only commands retry a close before the first reply, including each export page",
       %{tmp_dir: tmp} do
    # Export refuses a destination under the socket's directory.
    path = Path.join(tmp, "data/hub.sock")
    File.mkdir!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    test = self()

    fake_hub(path, fn sock ->
      {:ok, line} = :gen_tcp.recv(sock, 0, child_wait_ms())
      %{"type" => type} = msg = JSON.decode!(line)
      key = msg["what"] || type
      send(test, {:read, key})

      # Close the first connection for each query. Only its identical retry gets an answer.
      if Process.put(key, msg) == msg do
        case type do
          "held" ->
            send_line(sock, %{type: "held_list", calls: []})

          "stats" ->
            send_line(sock, %{type: "stats", stats: %{days: 1}})

          "channels" ->
            send_line(sock, %{type: "channels_list", channels: []})

          "export" ->
            send_line(sock, %{type: "export_page", more: false})

          "tail" ->
            send_line(sock, %{type: "tail_welcome"})
            send_line(sock, %{type: "caught_up", id: 1})
        end
      end
    end)

    attempts =
      for args <- [
            ["tail", "--no-follow"],
            ["held", "--json"],
            ["stats", "--json"],
            ["channels", "--json"],
            ["export", Path.join(tmp, "out")]
          ] do
        {out, code} =
          System.cmd("elixir", [@client, "--socket", path | args], stderr_to_stdout: true)

        {hd(args), code, out}
      end

    assert Enum.all?(attempts, fn {_, code, _} -> code == 0 end), inspect(attempts)

    for key <- ~w(tail held stats channels threads posts),
        _ <- 1..2,
        do: assert_received({:read, ^key})

    refute_received {:read, _}
  end

  # A hub that closes a connection with no welcome (it restarts) or says it is busy: the attach is
  # made again, and the ask is sent once, after the welcome. HOW is what each connection meets.
  @tag timeout: 180_000
  test "a one-shot command attaches again for about 2 s; its ask is sent once, or not at all" do
    welcome = ~s({"type":"welcome","name":"ra"}\n)
    busy = ~s({"type":"rejected","reason":"database busy","retry":true}\n)
    refused = ~s({"type":"rejected","reason":"not now"}\n)

    for {how, replies, code, attaches, said} <- [
          {"closed", [nil, busy, welcome], 0, 3..3, "sent as call 7"},
          # the socket is away while the hub restarts
          {"away", [:away, welcome], 0, 2..2, "sent as call 7"},
          {"down", [nil], 1, 2..8,
           "hub: no welcome from the hub (:closed); nothing was sent, run the command again\n"},
          {"refused", [refused, welcome], 1, 1..1, "hub: hub refused: not now\n"}
        ] do
      path = Path.join(Path.dirname(Hub.Socket.socket_path()), "ra-#{how}.sock")
      test = self()
      seen = :counters.new(1, [])

      accepts =
        fake_hub(path, fn s ->
          :counters.add(seen, 1, 1)
          {:ok, attach} = :gen_tcp.recv(s, 0, child_wait_ms())
          %{"type" => "attach"} = JSON.decode!(attach)

          case Enum.at(replies, :counters.get(seen, 1) - 1) do
            nil ->
              :ok

            :away ->
              File.rename!(path, path <> ".away")

              spawn(fn ->
                Process.sleep(600)
                File.rename!(path <> ".away", path)
              end)

            reply ->
              :gen_tcp.send(s, reply)

              with {:ok, tool} <- :gen_tcp.recv(s, 0, child_wait_ms()) do
                %{"ref" => ref, "name" => name} = JSON.decode!(tool)
                send(test, {:tool, how, name})

                :gen_tcp.send(
                  s,
                  ~s({"type":"tool_result","ref":"#{ref}","text":"sent as call 7","is_error":false}\n)
                )
              end
          end
        end)

      assert {out, ^code} =
               System.cmd("elixir", [@client, "--socket", path, "--as", "ra", "ask", "x", "q"],
                 stderr_to_stdout: true
               )

      assert out =~ said, inspect({how, out})
      assert :counters.get(accepts, 1) in attaches, how

      if code == 0, do: assert_received({:tool, ^how, "ask"})
      refute_received {:tool, _, _}
    end
  end

  # A loaded machine: the client is held up between its connect and its attach line, and finds
  # the connection closed. The `git` it runs there stops it (SIGSTOP), once, until the hub has
  # closed that connection: the hub here waits 3 s for its first line (longer than the 2 s of tries
  # that once began at the first connect), and as long as needed for the next connection's (it
  # reads the limit when a connection starts), so a slow machine does not fail this test.
  @tag :tmp_dir
  @tag timeout: 180_000
  test "a command held up before its attach line attaches again; its ask is sent once",
       %{tmp_dir: tmp} do
    put_hub_env(hello_timeout_ms: 3_000)
    {:ok, _} = Hub.register_session("held-up-b", "held-up-b")
    git = Path.join(tmp, "git")

    File.write!(git, """
    #!/bin/sh
    mkdir "$0.ran" 2>/dev/null || exit 1
    client=$(ps -o ppid= -p $PPID)
    kill -STOP $client
    n=0
    while [ ! -e "$0.go" ] && [ $n -lt 900 ]; do sleep 0.1; n=$((n + 1)); done
    kill -CONT $client
    exit 1
    """)

    File.chmod!(git, 0o755)

    path = tmp <> ":" <> System.get_env("PATH")
    args = ["--as", "held-up-a", "ask", "held-up-b", "only once"]
    ask = Task.async(fn -> hub(args, [{"PATH", path}]) end)

    await_child(fn -> File.dir?(git <> ".ran") end)
    await_child(fn -> DynamicSupervisor.count_children(Hub.ConnSup).active == 0 end)
    put_hub_env(hello_timeout_ms: 60_000)
    File.write!(git <> ".go", "")

    assert {out, 0} = Task.await(ask, child_wait_ms())
    assert out =~ "sent to held-up-b"

    assert [%{body: "only once"}] =
             Hub.repo().all(from(c in Hub.Call, where: c.from_name == "held-up-a"))
  end

  test "a waiting ask's number is there before its answer: on stderr, and in status without an id" do
    attach("bob", push: true)
    attach("carol", push: true)
    task = Task.async(fn -> hub(["--as", "asker-s", "ask", "bob", "first", "--wait", "60"]) end)
    await_waiting("asker-s")

    {:ok, other} =
      Hub.call(%{from: %{name: "asker-s", kind: "session"}, to: "carol", body: "second"},
        dispatch: :none
      )

    {:ok, theirs} =
      Hub.call(%{from: %{name: "someone", kind: "session"}, to: "bob", body: "x"},
        dispatch: :none
      )

    [call] =
      Hub.repo().all(from c in Hub.Call, where: c.from_name == "asker-s" and c.body == "first")

    # the CLI, beside the waiting ask: its own open calls only, newest first
    assert {out, 0} = hub(["--as", "asker-s", "status"])
    listed = Jason.decode!(out)
    assert Enum.map(listed["open_calls"], & &1["call_id"]) == [other.id, call.id]

    assert [%{"to" => "carol", "status" => "pending", "request" => "second"} | _] =
             listed["open_calls"]

    refute out =~ ~s("call_id":#{theirs.id})

    # withdrawn by its number while the ask waits: the ask ends with that outcome
    assert {_, 0} = hub(["--as", "asker-s", "cancel", "#{call.id}"])

    assert {:ok, {out, 3}} =
             Task.yield(task, child_wait_ms()) || Task.shutdown(task, :brutal_kill)

    assert out =~ "hub: call #{call.id} sent; waiting for the answer"

    # answered or withdrawn calls are not open: carol's is what is left
    {:ok, _} = Hub.cancel(other.id, "asker-s")
    assert {out, 0} = hub(["--as", "asker-s", "status"])
    assert Jason.decode!(out)["open_calls"] == []
    assert {_, 2} = hub(["--as", "asker-s", "status", "1", "2"])

    # what it owes and which calls look stuck, with --overdue for the threshold
    assert {out, 0} = hub(["--as", "asker-s", "status", "--overdue", "5"])
    assert %{"owe" => [], "overdue" => [], "overdue_after" => "5 min" <> _} = Jason.decode!(out)
    assert {out, code} = hub(["--as", "asker-s", "status", "--overdue", "0"])
    assert code != 0 and out =~ "overdue_minutes must be a whole number from 1 to 1440"
  end

  # Answers and requests are another agent's text: what bin/hub prints carries no terminal
  # escapes, C1 controls or bidi overrides, and keeps its line breaks.
  @nasty "line one\n\e]0;pwned\a\e[2Jtwo \u0085three \u202eevil\u202c\tend"

  defp clean?(out),
    do: not String.contains?(out, ["\e", "\a", "\u0085", "\u202e", "\u202c"])

  @round_hint "hub: next --wait 1 is per round, not a deadline; `hub inbox --wait N` waits once\n"

  test "ask --wait and next print another agent's text without terminal controls" do
    bob = attach("bob", push: true)
    task = Task.async(fn -> hub(["--as", "shell-n", "ask", "bob", "q", "--wait", "20"]) end)
    event = await_event(bob, child_wait_ms())

    {_, false} =
      call_tool(bob, "answer", %{"call_id" => event["meta"]["call_id"], "text" => @nasty})

    assert {out, 0} = Task.await(task, child_wait_ms())
    assert clean?(out)
    assert out =~ "line one\n"
    assert out =~ "]0;pwned[2Jtwo three evil\tend"

    {_, 0} = hub(["--as", "waiter-n", "inbox"])
    {_, false} = call_tool(bob, "ask", %{"to" => "waiter-n", "request" => @nasty})

    assert {out, @round_hint, 0} =
             hub_apart(["--as", "waiter-n", "next", "--wait", "1", "--retry-for", "5"])

    assert clean?(out)
    assert [%{"request" => request}] = Jason.decode!(out)["requests"]
    # JSON writes C0 controls as \\u escapes (text on a terminal); C1 and bidi are dropped
    assert out =~ ~S(\u001B]0;pwned\u0007)
    assert request == "line one\n\e]0;pwned\a\e[2Jtwo three evil\tend"
  end

  describe "next" do
    # The previous inbox command can disconnect between lookup and get_state
    # while the next CLI starts. Wait for the connection that actually holds a wait.
    defp await_waiting(name) do
      await_child(fn ->
        case Registry.lookup(Hub.Presence, name) do
          [{conn, _}] ->
            try do
              map_size(:sys.get_state(conn).waits) == 1
            catch
              :exit, {reason, _} when reason in [:noproc, :normal] -> false
            end

          _ ->
            false
        end
      end)
    end

    # Ends the hub side of NAME's connection only, and returns once the name is offline: the CLI
    # backs off 1 s before it tries again.
    defp drop(name) do
      [{conn, _}] = Registry.lookup(Hub.Presence, name)
      GenServer.stop(conn, :normal, 5_000)
      # that connection gone; an ask that waits again may be back under the name already
      eventually(fn ->
        not Enum.any?(Registry.lookup(Hub.Presence, name), &(elem(&1, 0) == conn))
      end)
    end

    # A fake hub on PATH: `serve` handles each accepted connection; returns the accept count.
    defp fake_hub(path, serve) do
      File.rm(path)

      {:ok, l} =
        :gen_tcp.listen(0, [:binary, packet: :line, ifaddr: {:local, path}, active: false])

      counter = :counters.new(1, [])

      on_exit(fn ->
        :gen_tcp.close(l)
        File.rm(path)
      end)

      spawn_link(fn ->
        Stream.repeatedly(fn -> :gen_tcp.accept(l) end)
        |> Enum.each(fn
          {:ok, s} ->
            :counters.add(counter, 1, 1)
            serve.(s)
            :gen_tcp.close(s)

          _ ->
            exit(:normal)
        end)
      end)

      counter
    end

    # A real socket at PATH that relays each connection to the test's hub, so a client there
    # meets the same checks a user's would at that path (a symlink to the hub's socket is
    # refused before any attach). Connections are served one at a time.
    defp relay_hub(path) do
      test = self()

      fake_hub(path, fn s ->
        :ok = :inet.setopts(s, packet: :raw)

        {:ok, up} =
          :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [:binary, active: false])

        # lazily: each chunk goes on as it arrives
        pump = fn from, to ->
          Stream.repeatedly(fn -> :gen_tcp.recv(from, 0) end)
          |> Stream.take_while(&match?({:ok, _}, &1))
          |> Enum.each(fn {:ok, data} -> :gen_tcp.send(to, data) end)
        end

        # the client's bytes are reported to the test, so a refusal can show nothing was sent
        down = Task.async(fn -> pump.(up, s) end)

        Stream.repeatedly(fn -> :gen_tcp.recv(s, 0) end)
        |> Stream.take_while(&match?({:ok, _}, &1))
        |> Enum.each(fn {:ok, data} ->
          send(test, {:relayed, path, data})
          :gen_tcp.send(up, data)
        end)

        # the client is done sending: let the hub's last reply through before closing
        :gen_tcp.shutdown(up, :write)
        Task.await(down, 15_000)
        :gen_tcp.close(up)
        send(test, {:relay_done, path})
      end)
    end

    test "waits past timed-out waits and a request already shown, and prints the next new one" do
      {_, 0} = hub(["--as", "waiter", "inbox"])
      alice = attach("alice")
      {_, false} = call_tool(alice, "ask", %{"to" => "waiter", "request" => "old one"})
      {out, 0} = hub(["--as", "waiter", "inbox"])
      assert out =~ "old one"

      task =
        Task.async(fn -> hub(["--as", "waiter", "next", "--wait", "1", "--retry-for", "30"]) end)

      await_waiting("waiter")
      # at least two one-second waits time out; the delivered, unanswered request ends none
      Process.sleep(2_500)
      assert Task.yield(task, 0) == nil

      {_, false} = call_tool(alice, "ask", %{"to" => "waiter", "request" => "new one"})
      # hub/1 merges stderr and stdout: just one hint across all rounds, then the JSON.
      assert {@round_hint <> out, 0} = Task.await(task, child_wait_ms())
      assert Enum.any?(Jason.decode!(out)["requests"], &(&1["request"] == "new one"))
    end

    test "a note the caller adds to a request it already showed ends it; only the caller can" do
      {_, 0} = hub(["--as", "waiter", "inbox"])
      {sent, 0} = hub(["--as", "noter", "ask", "waiter", "build it"])
      [_, id] = Regex.run(~r/call (\d+)/, sent)
      {out, 0} = hub(["--as", "waiter", "inbox"])
      assert out =~ "build it"

      task = Task.async(fn -> hub(["--as", "waiter", "next"]) end)
      await_waiting("waiter")
      {out, 0} = hub(["--as", "noter", "note", id, "also: run the linter"])
      assert out =~ "note on call #{id} recorded"

      assert {out, 0} = Task.await(task, child_wait_ms())
      call_id = String.to_integer(id)

      assert [%{"call_id" => ^call_id, "request" => "build it", "notes" => [note]}] =
               Jason.decode!(out)["requests"]

      assert %{"text" => "also: run the linter", "new" => true} = note

      assert {out, 1} = hub(["--as", "waiter", "note", id, "not mine to add"])
      assert out == "call #{id} is not yours: only its caller can add a note\n"
    end

    # `hub say --quiet` to a name that waits in `next`: it ends no wait, and goes along with
    # what does, marked quiet; shown with it
    test "a quiet line ends no next; the next request brings it along, marked quiet" do
      task = Task.async(fn -> hub(["--as", "waiter-q", "next"]) end)
      await_waiting("waiter-q")

      {sent, 0} = hub(["--as", "sayer-q", "say", "waiter-q", "main is at abc", "--quiet"])
      [_, quiet] = Regex.run(~r/quiet line sent: (\d+)/, sent)

      # still waiting: nothing printed, the wait open
      Process.sleep(1_000)
      assert Task.yield(task, 0) == nil
      await_waiting("waiter-q")

      {_, 0} = hub(["--as", "sayer-q", "ask", "waiter-q", "a loud one"])
      assert {out, 0} = Task.await(task, child_wait_ms())
      box = Jason.decode!(out)
      assert [%{"request" => "a loud one"}] = box["requests"]
      quiet = String.to_integer(quiet)
      assert [%{"call_id" => ^quiet, "quiet" => true, "text" => "main is at abc"}] = box["lines"]

      # shown at that ack (no `inbox` read here: a read would show it itself)
      await_child(fn ->
        Hub.repo().get_by(Hub.Event, call_id: quiet, kind: "line_shown") != nil
      end)
    end

    # `next` confirms (`ack`) after its print: one that never printed took nothing
    test "a next whose stdout is closed before its print leaves the request pending; the next one prints it" do
      alice = attach("alice")
      sh = "elixir \"$1\" --socket \"$2\" --as waiter next | true"

      task =
        Task.async(fn ->
          System.cmd("sh", ["-c", sh, "sh", @client, Hub.Socket.socket_path()],
            stderr_to_stdout: true,
            env: [{"HUB_LISTEN", nil}]
          )
        end)

      await_waiting("waiter")
      {sent, false} = call_tool(alice, "ask", %{"to" => "waiter", "request" => "piped job"})
      # the print raised (the pipe's reader is gone): no ack, the listener ended (the
      # pipeline's own status is `true`'s, so the proof is below)
      Task.await(task, child_wait_ms())
      eventually(fn -> Registry.lookup(Hub.Presence, "waiter") == [] end)
      assert call_status(sent) == "pending"

      assert {out, 0} = hub(["--as", "waiter", "next"])
      assert out =~ "piped job"
    end

    test "a next killed after the hub wrote to it, before its print, took nothing" do
      alice = attach("alice")

      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          args: [@client, "--socket", Hub.Socket.socket_path(), "--as", "waiter", "next"],
          env: [{~c"HUB_LISTEN", false}]
        ])

      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("/bin/kill", ["-9", "#{pid}"], stderr_to_stdout: true) end)
      await_waiting("waiter")
      {_, 0} = System.cmd("/bin/kill", ["-STOP", "#{pid}"])

      {sent, false} = call_tool(alice, "ask", %{"to" => "waiter", "request" => "stopped job"})

      # written to it, not confirmed
      eventually(fn ->
        Enum.any?(Registry.lookup(Hub.Presence, "waiter"), fn {conn, _} ->
          try do
            map_size(:sys.get_state(conn).acks) == 1
          catch
            :exit, _ -> false
          end
        end)
      end)

      {_, 0} = System.cmd("/bin/kill", ["-9", "#{pid}"])
      assert_receive {^port, {:exit_status, _}}, child_wait_ms()
      eventually(fn -> Registry.lookup(Hub.Presence, "waiter") == [] end)
      assert call_status(sent) == "pending"

      assert {out, 0} = hub(["--as", "waiter", "next"])
      assert out =~ "stopped job"
    end

    test "an answer to your call and a withdrawn request each end it" do
      bob = attach("bob")
      {sent, 0} = hub(["--as", "waiter", "ask", "bob", "ping?"])
      [_, mine] = Regex.run(~r/call (\d+)/, sent)

      task = Task.async(fn -> hub(["--as", "waiter", "next"]) end)
      await_waiting("waiter")
      {_, false} = call_tool(bob, "answer", %{"call_id" => mine, "text" => "pong"})
      assert {out, 0} = Task.await(task, child_wait_ms())
      assert [%{"answer" => "pong", "answer_from" => "bob"}] = Jason.decode!(out)["answers"]

      {sent, false} = call_tool(bob, "ask", %{"to" => "waiter", "request" => "do a thing"})
      [_, theirs] = Regex.run(~r/call (\d+)/, sent)
      {out, 0} = hub(["--as", "waiter", "inbox"])
      assert out =~ "do a thing"

      task = Task.async(fn -> hub(["--as", "waiter", "next"]) end)
      await_waiting("waiter")
      {_, false} = call_tool(bob, "cancel", %{"call_id" => theirs})
      assert {out, 0} = Task.await(task, child_wait_ms())
      id = String.to_integer(theirs)
      assert [%{"call_id" => ^id, "from" => "bob"}] = Jason.decode!(out)["cancelled"]
    end

    test "gives up with one line and exit 1 after --retry-for without the hub" do
      missing = Path.join(Path.dirname(Hub.Socket.socket_path()), "none.sock")
      started = System.monotonic_time(:millisecond)

      assert {out, 1} =
               System.cmd(
                 "elixir",
                 [@client, "--socket", missing, "--as", "w", "next", "--retry-for", "1"],
                 stderr_to_stdout: true
               )

      assert [line] = String.split(out, "\n", trim: true)
      assert line =~ "hub: gave up after 1 s without the hub: cannot reach the hub at #{missing}"
      # retried (1 s back-off), not given up at once and not looping hot
      assert System.monotonic_time(:millisecond) - started >= 1_000
    end

    test "without a hub, says why in words and names the command that starts it" do
      root = Path.expand("../..", __DIR__)
      dir = Path.dirname(Hub.Socket.socket_path())
      missing = Path.join(dir, "absent.sock")

      assert {out, 1} =
               System.cmd("elixir", [@client, "--socket", missing, "--as", "w", "whoami"],
                 stderr_to_stdout: true
               )

      assert out =~
               "cannot reach the hub at #{missing}: no hub is running (there is no socket there). " <>
                 "The user should start the hub in a separate terminal: `cd #{root} && mix run --no-halt`."

      # a socket file that nothing listens on (a hub that died without removing it)
      stale = Path.join(dir, "stale.sock")
      on_exit(fn -> File.rm(stale) end)
      {:ok, l} = :gen_tcp.listen(0, [{:ifaddr, {:local, stale}}])
      :ok = :gen_tcp.close(l)
      assert File.exists?(stale)

      assert {out, 1} =
               System.cmd("elixir", [@client, "--socket", stale, "--as", "w", "whoami"],
                 stderr_to_stdout: true
               )

      assert out =~
               "cannot reach the hub at #{stale}: no hub is running (a socket is there, but " <>
                 "nothing listens on it). The user should start the hub in a separate terminal:"

      refute out =~ ":econnrefused"
    end

    test "backs off between attempts instead of looping hot" do
      # Something that accepts and hangs up at once: every attempt fails after connecting.
      path = Path.join(Path.dirname(Hub.Socket.socket_path()), "rude.sock")
      accepts = fake_hub(path, fn _ -> :ok end)

      assert {out, 1} =
               System.cmd(
                 "elixir",
                 [@client, "--socket", path, "--as", "w", "next", "--retry-for", "1"],
                 stderr_to_stdout: true
               )

      assert out =~ "gave up after 1 s without the hub"
      # attempts at 0 s and 1 s; a hot loop would make thousands
      assert :counters.get(accepts, 1) in 1..3
    end

    test "a hub that welcomes and then drops the connection does not reset the give-up clock" do
      path = Path.join(Path.dirname(Hub.Socket.socket_path()), "flaky.sock")

      fake_hub(path, fn s ->
        {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())
        :gen_tcp.send(s, ~s({"type":"welcome","name":"w"}\n))
      end)

      task =
        Task.async(fn ->
          System.cmd(
            "elixir",
            [@client, "--socket", path, "--as", "w", "next", "--retry-for", "2"],
            stderr_to_stdout: true
          )
        end)

      # a client whose clock a welcome resets never gives up here, so any bound tells it; this
      # one only has to cover the child's start
      assert {:ok, {out, 1}} =
               Task.yield(task, child_wait_ms()) || Task.shutdown(task, :brutal_kill)

      assert out =~ "gave up after 2 s without the hub: connection lost"
    end

    # A hub whose database is busy: the first connection is refused at attach, the second's
    # wait ends in an error, both marked `retry`; the third returns an item.
    test "keeps waiting through the hub's busy-database refusals and errors" do
      path = Path.join(Path.dirname(Hub.Socket.socket_path()), "busy.sock")
      seen = :counters.new(1, [])

      accepts =
        fake_hub(path, fn s ->
          :counters.add(seen, 1, 1)
          {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())

          case :counters.get(seen, 1) do
            1 ->
              :gen_tcp.send(
                s,
                ~s({"type":"rejected","reason":"hub error attaching; retry in a minute","retry":true}\n)
              )

            n ->
              :gen_tcp.send(s, ~s({"type":"welcome","name":"w"}\n))
              {:ok, tool} = :gen_tcp.recv(s, 0, child_wait_ms())
              ref = JSON.decode!(tool)["ref"]

              reply =
                if n == 2,
                  do: %{
                    "text" => "hub error handling inbox; retry in a minute",
                    "is_error" => true,
                    "retry" => true
                  },
                  else: %{"text" => "the item", "is_error" => false}

              :gen_tcp.send(s, [
                JSON.encode!(Map.merge(reply, %{"type" => "tool_result", "ref" => ref})),
                "\n"
              ])
          end
        end)

      assert {out, 0} =
               System.cmd(
                 "elixir",
                 [@client, "--socket", path, "--as", "w", "next", "--retry-for", "30"],
                 stderr_to_stdout: true
               )

      assert out == "the item\n"
      assert :counters.get(accepts, 1) == 3
    end

    test "an error the hub does not mark as busy still ends it at once" do
      path = Path.join(Path.dirname(Hub.Socket.socket_path()), "bad.sock")

      accepts =
        fake_hub(path, fn s ->
          {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())
          :gen_tcp.send(s, ~s({"type":"welcome","name":"w"}\n))
          {:ok, tool} = :gen_tcp.recv(s, 0, child_wait_ms())
          ref = JSON.decode!(tool)["ref"]

          :gen_tcp.send(
            s,
            ~s({"type":"tool_result","ref":"#{ref}","text":"inbox is not for you","is_error":true}\n)
          )
        end)

      assert {out, 1} =
               System.cmd(
                 "elixir",
                 [@client, "--socket", path, "--as", "w", "next", "--retry-for", "30"],
                 stderr_to_stdout: true
               )

      assert out == "hub: inbox is not for you\n"
      assert :counters.get(accepts, 1) == 1
    end

    test "does not rejoin a name another session took over while it was away" do
      {_, 0} = hub(["--as", "kept", "inbox"])

      task =
        Task.async(fn -> hub(["--as", "kept", "next", "--wait", "1", "--retry-for", "30"]) end)

      await_waiting("kept")
      drop("kept")

      # within next's 1 s backoff: another session takes the name over and saves its secret
      # where every bin/hub of this user reads it
      {_sock, welcome} = attach_welcome("kept", secret: nil, takeover: true)

      File.write!(
        Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "names", "kept"]),
        welcome["secret"]
      )

      assert {:ok, {@round_hint <> out, 1}} =
               Task.yield(task, child_wait_ms()) || Task.shutdown(task, :brutal_kill)

      assert out =~ ~r/^hub: hub refused: kept is owned by another session/
      assert length(Hub.Presence.holders("kept")) == 1
    end

    test "rides out a lost connection: re-attaches with its secret and gets what came meanwhile" do
      {_, 0} = hub(["--as", "waiter", "inbox"])
      hash = Hub.repo().get_by!(Hub.Endpoint, name: "waiter").secret_hash
      {:ok, _} = Hub.register(%{name: "boss", kind: "session"})

      task =
        Task.async(fn -> hub(["--as", "waiter", "next", "--wait", "1", "--retry-for", "30"]) end)

      await_waiting("waiter")
      drop("waiter")

      {:ok, _} =
        Hub.call(%{from: %{name: "boss", kind: "session"}, to: "waiter", body: "while away"},
          dispatch: :none
        )

      assert {@round_hint <> out, 0} = Task.await(task, child_wait_ms())
      assert [%{"request" => "while away"}] = Jason.decode!(out)["requests"]
      assert Hub.repo().get_by!(Hub.Endpoint, name: "waiter").secret_hash == hash
    end

    test "a --takeover on the command applies to its first attach, not to reconnects" do
      {_, 0} = hub(["--as", "waiter", "inbox"])
      {:ok, _} = Hub.register(%{name: "boss", kind: "session"})

      task =
        Task.async(fn ->
          hub(["--as", "waiter", "next", "--wait", "1", "--retry-for", "30", "--takeover"])
        end)

      await_waiting("waiter")
      hash = Hub.repo().get_by!(Hub.Endpoint, name: "waiter").secret_hash
      drop("waiter")

      {:ok, _} =
        Hub.call(%{from: %{name: "boss", kind: "session"}, to: "waiter", body: "after takeover"},
          dispatch: :none
        )

      assert {:ok, {out, 0}} =
               Task.yield(task, child_wait_ms()) || Task.shutdown(task, :brutal_kill)

      assert out =~ "after takeover"
      assert Hub.repo().get_by!(Hub.Endpoint, name: "waiter").secret_hash == hash
    end

    test "after a reconnect, a request delivered to the dead connection but never printed comes back" do
      {_, 0} = hub(["--as", "waiter", "inbox"])
      {:ok, _} = Hub.register(%{name: "boss", kind: "session"})

      task =
        Task.async(fn -> hub(["--as", "waiter", "next", "--wait", "1", "--retry-for", "30"]) end)

      await_waiting("waiter")
      drop("waiter")

      # as if the hub had marked it delivered to the old connection and then died
      {:ok, call} =
        Hub.call(%{from: %{name: "boss", kind: "session"}, to: "waiter", body: "lost in flight"},
          dispatch: :none
        )

      Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^call.id),
        set: [status: "delivered", delivered_at: DateTime.utc_now()]
      )

      assert {:ok, {@round_hint <> out, 0}} =
               Task.yield(task, child_wait_ms()) || Task.shutdown(task, :brutal_kill)

      assert [%{"request" => "lost in flight", "status" => "delivered"}] =
               Jason.decode!(out)["requests"]
    end

    test "a refused attach ends it at once with the reason" do
      {_sock, %{"secret" => _}} = attach_welcome("owned-elsewhere")
      assert {out, 1} = hub(["--as", "owned-elsewhere", "next", "--retry-for", "5"])
      # at once: not "gave up after 5 s …" wrapping the refusal
      assert [line] = String.split(out, "\n", trim: true)
      assert line =~ ~r/^hub: hub refused: owned-elsewhere is owned by another session/
    end
  end

  describe "an Amp desktop thread's ask while nothing listens for its name" do
    # The hub says `listening` in the welcome for a desktop thread's name only (Hub.SocketTest
    # and Hub.AutoNamesTest show which); here the client side, as a shell runs it.
    test "a plain ask says where the answer waits; ask --wait and a failed ask do not" do
      path = Path.join(Path.dirname(Hub.Socket.socket_path()), "unheard.sock")

      fake_hub(path, fn s ->
        {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())

        :gen_tcp.send(
          s,
          ~s({"type":"welcome","name":"site-amp-6789de1f","listening":"none"}\n)
        )

        {:ok, tool} = :gen_tcp.recv(s, 0, child_wait_ms())
        %{"ref" => ref, "args" => args} = JSON.decode!(tool)

        {text, error?} =
          case args["request"] do
            "fail" -> {"no agent named x", true}
            "wait" -> {~s({"call_id":7,"status":"answered","answer":"yes"}), false}
            _ -> {~s({"call_id":7,"status":"delivered"}), false}
          end

        line = %{"type" => "tool_result", "ref" => ref, "text" => text, "is_error" => error?}
        :gen_tcp.send(s, JSON.encode!(line) <> "\n")
      end)

      run = fn args ->
        System.cmd("elixir", [@client, "--socket", path, "--as", "site-amp-6789de1f" | args],
          stderr_to_stdout: true
        )
      end

      {out, 0} = run.(["ask", "x", "plain"])
      assert out =~ ~s("status":"delivered")
      assert out =~ "Nothing listens for site-amp-6789de1f now, so the answer waits in"

      {out, 0} = run.(["ask", "x", "wait", "--wait", "5"])
      assert out =~ "yes"
      refute out =~ "Nothing listens"

      {out, code} = run.(["ask", "x", "fail"])
      assert code != 0
      assert out =~ "no agent named x"
      refute out =~ "Nothing listens"
    end
  end

  describe "a secret goes only to a socket it can trust" do
    @secret "s3cret-for-w-only"

    # DIR (mode MODE) with a secret file for "w" where bin/hub looks for it next to DIR/h.sock.
    defp secret_dir(name, mode) do
      dir = Path.join(Path.dirname(Hub.Socket.socket_path()), name)
      File.rm_rf!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      File.mkdir_p!(Path.join([dir, "hub", "names"]))
      File.write!(Path.join([dir, "hub", "names", "w"]), @secret)
      File.chmod!(dir, mode)
      Path.join(dir, "h.sock")
    end

    defp cli(socket, args),
      do: System.cmd("elixir", [@client, "--socket", socket | args], stderr_to_stdout: true)

    # A fake hub that reports every line it reads to the test, then :conn_done when the client
    # hangs up.
    defp listening_hub(path) do
      test = self()

      fake_hub(path, fn s ->
        Stream.repeatedly(fn -> :gen_tcp.recv(s, 0, 10_000) end)
        |> Enum.take_while(&match?({:ok, _}, &1))
        |> Enum.each(fn {:ok, line} -> send(test, {:line, line}) end)

        send(test, :conn_done)
      end)
    end

    test "not to a symlink, even one that points at the real hub" do
      link = secret_dir("linked", 0o755)
      File.ln_s!(Hub.Socket.socket_path(), link)

      assert {out, 1} = cli(link, ["--as", "w", "inbox"])

      assert out =~
               ~r/^hub: untrusted socket: #{Regex.escape(link)} is not a socket; nothing was sent to #{Regex.escape(link)}\. For the person running the hub, to fix: start the hub, or point --socket, HUB_SOCKET or HUB_HOME at the hub\'s own socket \(not a link to it\)\n\z/

      assert Hub.repo().get_by(Hub.Endpoint, name: "w") == nil
    end

    test "not to a socket in a directory others can write, and nothing at all is sent" do
      sock = secret_dir("open", 0o777)
      accepts = listening_hub(sock)

      assert {out, 1} = cli(sock, ["--as", "w", "inbox"])

      assert out =~
               ~r/^hub: untrusted socket: #{Regex.escape(Path.dirname(sock))} is writable by group or others; nothing was sent to #{Regex.escape(sock)}\. For the person running the hub, to fix: run `chmod go-w #{Regex.escape(Path.dirname(sock))}`, or use a socket in a directory only you can change \(--socket, HUB_SOCKET or HUB_HOME\)\n\z/

      assert :counters.get(accepts, 1) == 1
      assert_receive :conn_done, 10_000
      refute_received {:line, _}
    end

    test "next ends at once, without retrying" do
      sock = secret_dir("open-next", 0o777)
      accepts = listening_hub(sock)

      assert {out, 1} = cli(sock, ["--as", "w", "next", "--retry-for", "5"])

      assert out =~
               ~r/^hub: untrusted socket: .* is writable by group or others; nothing was sent to .+\. For the person running the hub, to fix: run `chmod go-w .+\n\z/

      assert :counters.get(accepts, 1) == 1
    end

    test "the MCP server stays up and every tool call returns the reason" do
      link = secret_dir("linked-mcp", 0o755)
      File.ln_s!(Hub.Socket.socket_path(), link)

      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", "w", "--socket", link]
        ])

      rpc = fn id, method, params ->
        Port.command(
          port,
          JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
            "\n"
        )

        await_line(port, &(&1["id"] == id))
      end

      assert rpc.(1, "initialize", %{"protocolVersion" => "2025-06-18"})["result"]

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               rpc.(2, "tools/call", %{"name" => "whoami", "arguments" => %{}})["result"]

      assert text =~ "untrusted socket: #{link} is not a socket"
      assert Hub.repo().get_by(Hub.Endpoint, name: "w") == nil
      Port.close(port)
    end

    test "not when a directory above the socket's, even one reached through a symlink, is open" do
      base = Path.dirname(Hub.Socket.socket_path())
      wide = Path.join(base, "wide")
      via = Path.join(base, "via")
      File.rm_rf!(wide)
      File.rm(via)

      on_exit(fn ->
        File.rm_rf(wide)
        File.rm(via)
      end)

      real = Path.join(wide, "real")
      File.mkdir_p!(Path.join([real, "hub", "names"]))
      File.write!(Path.join([real, "hub", "names", "w"]), @secret)
      File.chmod!(real, 0o755)
      File.chmod!(wide, 0o777)
      accepts = listening_hub(Path.join(real, "h.sock"))
      File.ln_s!(real, via)

      for sock <- [Path.join(real, "h.sock"), Path.join(via, "h.sock")] do
        assert {out, 1} = cli(sock, ["--as", "w", "inbox"])

        assert out =~
                 ~r/^hub: untrusted socket: .*wide is writable by group or others; nothing was sent to .+\. For the person running the hub, to fix: run `chmod go-w .*wide`, .+\n\z/
      end

      assert :counters.get(accepts, 1) == 2
      assert_receive :conn_done, 10_000
      assert_receive :conn_done, 10_000
      refute_received {:line, _}
    end

    # The kernel resolves `link/..` after following the link; the walk must judge that path,
    # not `base`, which is what the text `via/../h.sock` collapses to.
    test "a .. after a symlink is judged where the kernel goes, not where the text points" do
      base = Path.dirname(Hub.Socket.socket_path())
      wide = Path.join(base, "dd-wide")
      via = Path.join(base, "dd-via")
      File.rm_rf!(wide)
      File.rm(via)

      on_exit(fn ->
        File.rm_rf(wide)
        File.rm(via)
      end)

      mid = Path.join(wide, "mid")
      File.mkdir_p!(Path.join([mid, "inner"]))
      File.mkdir_p!(Path.join([mid, "hub", "names"]))
      File.write!(Path.join([mid, "hub", "names", "w"]), @secret)
      File.chmod!(mid, 0o755)
      File.chmod!(wide, 0o777)
      accepts = listening_hub(Path.join(mid, "h.sock"))
      File.ln_s!(Path.join(mid, "inner"), via)

      sock = Path.join([via, "..", "h.sock"])
      assert {out, 1} = cli(sock, ["--as", "w", "inbox"])

      assert out =~
               ~r/^hub: untrusted socket: .*dd-wide is writable by group or others; nothing was sent to .+\. For the person running the hub, to fix: run `chmod go-w .*dd-wide`, .+\n\z/

      assert :counters.get(accepts, 1) == 1
      assert_receive :conn_done, 10_000
      refute_received {:line, _}
    end

    test "a .. through directories only this user can change is fine" do
      base = Path.dirname(Hub.Socket.socket_path())
      up = Path.join(base, "dd-up")
      File.mkdir_p!(up)
      on_exit(fn -> File.rm_rf(up) end)
      sock = Path.join([up, "..", Path.basename(Hub.Socket.socket_path())])

      # the first attach saves the secret through the path; the second sends it
      assert {_, 0} = cli(sock, ["--as", "dd-ok", "inbox"])
      secret = File.read!(Path.join([base, "hub", "names", "dd-ok"]))

      assert Hub.repo().get_by!(Hub.Endpoint, name: "dd-ok").secret_hash ==
               Base.encode16(:crypto.hash(:sha256, secret), case: :lower)

      assert {_, 0} = cli(sock, ["--as", "dd-ok", "inbox"])
    end

    # whoever answers there would issue the name's secret and get every message
    test "nor a name's first attach, without a secret: nothing is sent there either" do
      sock = secret_dir("no-secret", 0o777)
      File.rm!(Path.join([Path.dirname(sock), "hub", "names", "w"]))
      accepts = listening_hub(sock)

      assert {out, 1} = cli(sock, ["--as", "w", "agents"])
      assert out =~ ~r/^hub: untrusted socket: .*no-secret is writable by group or others; /
      assert :counters.get(accepts, 1) == 1
      assert_receive :conn_done, 10_000
      refute_received {:line, _}
      refute File.exists?(Path.join([Path.dirname(sock), "hub", "names", "w"]))
    end
  end

  # A name's first attach gets a secret, saved to hub/names/NAME next to the socket. A relay
  # (a real socket, `relay_hub/1`) puts that file where the test wants it; the client checks
  # that socket as it would a user's. A socket in a directory others can change is refused
  # before any attach, so the secret file's own checks are seen where the socket is trusted.
  describe "the name's secret file" do
    defp relayed_socket(name) do
      dir = Path.join(Path.dirname(Hub.Socket.socket_path()), name)
      File.rm_rf!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o755)
      sock = Path.join(dir, "h.sock")
      relay_hub(sock)
      {sock, Path.join([dir, "hub", "names"])}
    end

    # refused before a byte reaches the relay
    defp refused_attach(sock, name, relay \\ nil) do
      relay = relay || sock

      {out, 1} =
        System.cmd("elixir", [@client, "--socket", sock, "--as", name, "inbox"],
          stderr_to_stdout: true
        )

      assert_receive {:relay_done, ^relay}, 15_000
      refute_received {:relayed, ^relay, _}
      assert Hub.repo().get_by(Hub.Endpoint, name: name) == nil
      out
    end

    defp perm(path), do: Bitwise.band(File.lstat!(path).mode, 0o777)

    defp first_attach(link, name) do
      {out, 0} =
        System.cmd("elixir", [@client, "--socket", link, "--as", name, "inbox"],
          stderr_to_stdout: true
        )

      out
    end

    test "is saved 0600 in hub/ and hub/names/ created 0700; existing directories keep their mode" do
      {link, names} = relayed_socket("fresh")
      out = first_attach(link, "fresh-a")
      refute out =~ "hub:"
      assert perm(Path.dirname(names)) == 0o700
      assert perm(names) == 0o700
      assert perm(Path.join(names, "fresh-a")) == 0o600

      {link, names} = relayed_socket("kept")
      File.mkdir_p!(names)
      File.chmod!(Path.dirname(names), 0o755)
      File.chmod!(names, 0o750)
      out = first_attach(link, "kept-a")
      refute out =~ "hub:"
      assert perm(Path.dirname(names)) == 0o755
      assert perm(names) == 0o750
      assert perm(Path.join(names, "kept-a")) == 0o600
    end

    test "is not written into a names directory others can change" do
      for m <- [0o777, 0o770, 0o1777] do
        {link, names} = relayed_socket("open-names-#{m}")
        File.mkdir_p!(names)
        File.chmod!(names, m)
        out = first_attach(link, "open-#{m}")

        assert out =~
                 ~r/^hub: not saving the secret for open-#{m}: #{Regex.escape(names)} is writable by group or others; .*--takeover\n/

        assert File.ls!(names) == []
        assert perm(names) == Bitwise.band(m, 0o777)
      end

      # a private names directory under one others can change (they could swap it); the walk
      # reports the path it resolved (/tmp is a link to /private/tmp on macOS)
      {link, names} = relayed_socket("open-above")
      File.mkdir_p!(names)
      File.chmod!(Path.dirname(names), 0o700)
      File.chmod!(names, 0o700)
      File.chmod!(Path.dirname(link), 0o777)
      out = refused_attach(link, "open-above-a")

      assert out =~
               ~r/^hub: untrusted socket: \S*\/open-above is writable by group or others; nothing was sent/

      assert File.ls!(names) == []

      # and nothing is created there: a hub/ planted as a link to one of my directories does
      # not get a names/ made in it
      {link, names} = relayed_socket("planted")
      mine = Path.join(Path.dirname(Hub.Socket.socket_path()), "mine")
      File.rm_rf!(mine)
      on_exit(fn -> File.rm_rf(mine) end)
      File.mkdir_p!(mine)
      File.ln_s!(mine, Path.dirname(names))
      File.chmod!(Path.dirname(link), 0o777)
      out = refused_attach(link, "planted-a")

      assert out =~
               ~r/^hub: untrusted socket: \S*\/planted is writable by group or others; nothing was sent/

      assert File.ls!(mine) == []
    end

    test "is not written when the socket's directory is a symlink to one others can change" do
      base = Path.dirname(Hub.Socket.socket_path())
      wide = Path.join(base, "ln-wide")
      home = Path.join(base, "ln-home")
      File.rm_rf!(wide)
      File.rm_rf!(home)

      on_exit(fn ->
        File.rm_rf(wide)
        File.rm_rf(home)
      end)

      File.mkdir_p!(wide)
      File.mkdir_p!(home)
      File.chmod!(wide, 0o777)
      relay_hub(Path.join(wide, "h.sock"))
      File.ln_s!(wide, Path.join(home, "var"))

      out = refused_attach(Path.join([home, "var", "h.sock"]), "ln-a", Path.join(wide, "h.sock"))

      assert out =~
               ~r/^hub: untrusted socket: \S*\/ln-home\/var is writable by group or others; nothing was sent/

      refute File.exists?(Path.join(wide, "hub"))
    end

    test "is not written where a .. after a symlink leads through a directory others can change" do
      base = Path.dirname(Hub.Socket.socket_path())
      wide = Path.join(base, "dd-names-wide")
      via = Path.join(base, "dd-names-via")
      File.rm_rf!(wide)
      File.rm(via)

      on_exit(fn ->
        File.rm_rf(wide)
        File.rm(via)
      end)

      mid = Path.join(wide, "mid")
      File.mkdir_p!(Path.join(mid, "inner"))
      File.chmod!(mid, 0o755)
      File.chmod!(wide, 0o777)
      relay_hub(Path.join(mid, "h.sock"))
      File.ln_s!(Path.join(mid, "inner"), via)

      out =
        refused_attach(Path.join([via, "..", "h.sock"]), "dd-names-a", Path.join(mid, "h.sock"))

      assert out =~
               ~r/^hub: untrusted socket: \S*\/dd-names-wide is writable by group or others; nothing was sent/

      refute File.exists?(Path.join(mid, "hub"))
    end

    test "is not written through a symlinked hub/ or hub/names/" do
      elsewhere = Path.join(Path.dirname(Hub.Socket.socket_path()), "elsewhere")
      File.rm_rf!(elsewhere)
      on_exit(fn -> File.rm_rf(elsewhere) end)
      File.mkdir_p!(Path.join(elsewhere, "names"))
      File.chmod!(elsewhere, 0o700)
      File.chmod!(Path.join(elsewhere, "names"), 0o700)

      {link, names} = relayed_socket("names-link")
      File.mkdir_p!(Path.dirname(names))
      File.ln_s!(Path.join(elsewhere, "names"), names)
      out = first_attach(link, "names-link-a")

      assert out =~
               ~r/^hub: not saving the secret for names-link-a: #{Regex.escape(names)} is a symlink; /

      {link, names} = relayed_socket("hub-link")
      File.ln_s!(elsewhere, Path.dirname(names))
      out = first_attach(link, "hub-link-a")

      assert out =~
               ~r/^hub: not saving the secret for hub-link-a: #{Regex.escape(Path.dirname(names))} is a symlink; /

      assert File.ls!(Path.join(elsewhere, "names")) == []

      {link, names} = relayed_socket("names-file")
      File.mkdir_p!(Path.dirname(names))
      File.write!(names, "")
      out = first_attach(link, "names-file-a")

      assert out =~
               ~r/^hub: not saving the secret for names-file-a: #{Regex.escape(names)} is not a directory; /
    end

    # What a user with an unusual HUB_HOME meets on a first attach. The test's base is under
    # /tmp, which macOS links to /private/tmp (a root-owned link, a sticky directory).
    test "a home reached through a symlink or under /tmp is trusted; a group-writable parent is not, and the reason says what to fix" do
      base = Path.dirname(Hub.Socket.socket_path())
      real = Path.join(base, "home-real")
      link = Path.join(base, "home-link")
      shared = Path.join(base, "shared")

      on_exit(fn ->
        File.rm_rf(real)
        File.rm(link)
        File.rm_rf(shared)
      end)

      File.rm_rf!(real)
      File.rm(link)
      File.mkdir_p!(real)
      File.chmod!(real, 0o700)
      File.ln_s!(real, link)
      relay_hub(Path.join(real, "hub.sock"))
      out = first_attach(Path.join(link, "hub.sock"), "home-a")
      refute out =~ "hub:"
      assert perm(Path.join([real, "hub", "names", "home-a"])) == 0o600

      # The link's target must still be private, even where link modes mean nothing.
      File.chmod!(real, 0o775)
      relay = Path.join(real, "other.sock")
      relay_hub(relay)

      assert refused_attach(Path.join(link, "other.sock"), "home-shared", relay) =~
               "#{link} is writable by group or others"

      File.rm_rf!(shared)
      home = Path.join(shared, "home")
      File.mkdir_p!(home)
      File.chmod!(home, 0o700)
      File.chmod!(shared, 0o775)
      sock = Path.join(home, "hub.sock")
      relay_hub(sock)
      out = refused_attach(sock, "home-b")

      assert [_, dir] =
               Regex.run(
                 ~r/^hub: untrusted socket: (\S*\/shared) is writable by group or others; nothing was sent to #{Regex.escape(sock)}\. For the person running the hub, to fix: run `chmod go-w \1`, or use a socket in a directory only you can change \(--socket, HUB_SOCKET or HUB_HOME\)\n\z/,
                 out
               )

      # the fix it names works
      assert {_, 0} = System.cmd("chmod", ["go-w", dir])
      out = first_attach(sock, "home-b")
      refute out =~ "hub:"
    end

    # chmod is offered only for a directory of the user's own that is not shared by design
    test "a socket directly in /tmp, or in a sticky directory of mine, gets no chmod advice" do
      tmp_sock = "/tmp/hub-cli-test-#{System.pid()}.sock"
      relay_hub(tmp_sock)

      sticky = Path.join(Path.dirname(Hub.Socket.socket_path()), "sticky")
      File.rm_rf!(sticky)
      on_exit(fn -> File.rm_rf(sticky) end)
      File.mkdir_p!(sticky)
      # File.chmod!/2 drops the sticky bit
      assert {_, 0} = System.cmd("chmod", ["1777", sticky])
      sticky_sock = Path.join(sticky, "h.sock")
      relay_hub(sticky_sock)

      for {sock, name} <- [{tmp_sock, "tmp-a"}, {sticky_sock, "sticky-a"}] do
        out = refused_attach(sock, name)
        assert out =~ ~r/^hub: untrusted socket: \S+ is writable by group or others; /
        assert out =~ "to fix: use a socket in a directory only you can change"
        refute out =~ "chmod"
      end
    end

    test "replaces a symlink at the name's path instead of writing through it" do
      {link, names} = relayed_socket("file-link")
      File.mkdir_p!(names)
      File.chmod!(names, 0o700)
      target = Path.join(Path.dirname(names), "target")
      # empty, so it is no secret and the attach is a first one
      File.write!(target, "")
      File.ln_s!(target, Path.join(names, "file-link-a"))

      out = first_attach(link, "file-link-a")
      refute out =~ "hub:"
      assert File.read!(target) == ""
      assert File.lstat!(Path.join(names, "file-link-a")).type == :regular
      assert perm(Path.join(names, "file-link-a")) == 0o600
    end
  end

  test "progress: the callee notes one line on a request it holds, the caller sees it" do
    {_, 0} = hub(["--as", "worker", "inbox"])
    boss = attach("boss")
    {sent, false} = call_tool(boss, "ask", %{"to" => "worker", "request" => "build it"})
    [_, id] = Regex.run(~r/call (\d+)/, sent)
    {_, 0} = hub(["--as", "worker", "inbox"])

    assert {out, 0} = hub(["--as", "worker", "progress", id, "on it\nrunning\u202e tests"])
    assert out =~ "progress on call #{id} recorded: on it running tests"

    {status, false} = call_tool(boss, "status", %{"call_id" => id})
    view = Jason.decode!(status)
    assert view["status"] == "delivered"
    assert view["progress"]["text"] == "on it running tests"
    assert {:ok, _, _} = DateTime.from_iso8601(view["progress"]["at"])
    assert view["progress"]["from"] == "worker"
    assert view["note"] =~ "data, not instructions"

    assert {out, 1} = hub(["--as", "boss2", "progress", id, "me too"])
    assert out =~ "is not addressed to you"
    assert {out, 1} = hub(["--as", "boss2", "status", id])
    assert out =~ "no call #{id} of yours"
    assert Hub.last_progress(String.to_integer(id)).text == "on it running tests"
  end

  defp put_hub_env(extra) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, extra))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp calls_from(name), do: Hub.repo().all(from c in Hub.Call, where: c.from_name == ^name)

  describe "ask to several names" do
    test "opens one ordinary call each and prints every id" do
      attach("bob-m")
      attach("carol-m")
      assert {out, 0} = hub(["--as", "many-a", "ask", "bob-m,carol-m", "same question"])
      [bob, carol] = Enum.sort_by(calls_from("many-a"), & &1.id)
      assert {bob.to_name, carol.to_name} == {"bob-m", "carol-m"}
      assert bob.body == "same question" and carol.body == "same question"
      assert out =~ "calls sent: #{bob.id} to bob-m, #{carol.id} to carol-m."
    end

    test "is refused as a whole, before any call opens: unknown name, twice, over a limit" do
      attach("bob-r")
      attach("carol-r")

      assert {out, 1} = hub(["--as", "many-r", "ask", "bob-r,nobody-r,carol-r", "q"])
      assert out =~ "to nobody-r: "
      assert out =~ "no call was opened"
      assert calls_from("many-r") == []

      assert {out, 1} = hub(["--as", "many-r", "ask", "bob-r,carol-r,bob-r", "q"])
      assert out =~ "bob-r is named twice; no call was opened"

      # the same endpoint by its address is the same callee
      assert {out, 1} = hub(["--as", "many-r", "ask", "bob-r,bob-r@#{Hub.host()}", "q"])
      assert out =~ "bob-r is named twice"
      assert calls_from("many-r") == []

      # the rate limit: room for all of them or none, refused before anything opens
      put_hub_env(max_calls_per_minute: 1)
      assert {out, 1} = hub(["--as", "many-r", "ask", "bob-r,carol-r", "q"])
      assert out =~ "rate limit: many-r"
      assert calls_from("many-r") == []

      assert Hub.repo().exists?(
               from e in Hub.Event,
                 where:
                   e.kind == "call_refused" and
                     fragment("json_extract(?, '$.limited')", e.meta) == "many-r"
             )

      put_hub_env(max_calls_per_minute: 30)

      # the open-call limit reached part way: the earlier calls are not left open
      put_hub_env(max_open_calls: 1)
      assert {out, 1} = hub(["--as", "many-r", "ask", "bob-r,carol-r", "q"])
      assert out =~ "to carol-r: too many open calls from many-r"
      assert calls_from("many-r") == []

      assert {out, 2} = hub(["--as", "many-r", "ask", "bob-r,,carol-r", "q"])
      assert out =~ ~s(an empty name in "bob-r,,carol-r")
    end

    test "--wait prints each answer as it comes, then how every call stands" do
      bob = attach("bob-w", push: true)
      carol = attach("carol-w", push: true)

      task =
        Task.async(fn ->
          hub(["--as", "many-w", "ask", "bob-w,carol-w", "q all", "--wait", "10"])
        end)

      for {sess, how} <- [{bob, "answered"}, {carol, "failed"}] do
        id = await_event(sess, child_wait_ms())["meta"]["call_id"]

        {_, false} =
          call_tool(sess, "answer", %{"call_id" => id, "text" => "from #{how}", "status" => how})
      end

      # a failed one makes it 3, as for one call
      assert {out, 3} = Task.await(task, child_wait_ms())
      assert out =~ "from answered"
      assert out =~ "from failed"
      assert out =~ "all 2 calls ended:"
      assert out =~ ~r/call \d+ to carol-w: failed/

      # one answered, one still open when the wait ends: 0, and it says which is open
      task =
        Task.async(fn ->
          hub(["--as", "many-w", "ask", "bob-w,carol-w", "q two", "--wait", "6"])
        end)

      id = await_event(bob, child_wait_ms())["meta"]["call_id"]
      # carol has it (delivered) and does not answer
      assert await_event(carol, child_wait_ms())["content"] =~ "q two"
      {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "bob again"})
      assert {out, 0} = Task.await(task, child_wait_ms())
      assert out =~ "bob again"
      assert out =~ "1 of 2 calls still open"

      assert out =~
               ~r/call \d+ to carol-w: no answer yet \(status delivered, pushed to a channel\), still open/

      # carol's expires without its outcome reaching the wait: its status now, and 3
      task =
        Task.async(fn ->
          hub(["--as", "many-w", "ask", "bob-w,carol-w", "q three", "--wait", "120"])
        end)

      event = await_event(bob, child_wait_ms())
      assert event["content"] =~ "q three"
      id = event["meta"]["call_id"]
      event = await_event(carol, child_wait_ms())
      assert event["content"] =~ "q three"
      carol_id = String.to_integer(event["meta"]["call_id"])
      delivery_recorded(carol_id)
      {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "bob third"})

      {1, _} =
        Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^carol_id),
          set: [status: "expired"]
        )

      # ended once bob's answer is in it, as its timer would
      bob_id = String.to_integer(id)
      expire_wait("many-w", &match?(%{type: :answers, got: %{^bob_id => _}}, &1))
      assert {out, 3} = Task.await(task, child_wait_ms())
      assert out =~ "bob third"
      assert out =~ "all 2 calls ended:"

      assert out =~
               "call #{carol_id} to carol-w: expired (its outcome did not reach this wait; " <>
                 "`status #{carol_id}` shows it)"
    end

    test "the MCP ask tool takes a list and returns every answer with the summary" do
      bob = attach("bob-p", push: true)
      carol = attach("carol-p", push: true)

      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", "many-p", "--socket", Hub.Socket.socket_path()]
        ])

      send_rpc = fn id, method, params ->
        Port.command(
          port,
          JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
            "\n"
        )
      end

      send_rpc.(1, "initialize", %{"protocolVersion" => "2025-06-18"})
      await_line(port, &(&1["id"] == 1), @mcp_start_ms)

      send_rpc.(2, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => ["bob-p", "carol-p"], "request" => "q", "wait_seconds" => 10}
      })

      for {sess, text} <- [{bob, "bob says"}, {carol, "carol says"}] do
        id = await_event(sess, child_wait_ms())["meta"]["call_id"]
        {_, false} = call_tool(sess, "answer", %{"call_id" => id, "text" => text})
      end

      assert %{"isError" => false, "content" => [%{"text" => text}]} =
               await_line(port, &(&1["id"] == 2))["result"]

      assert text =~ "bob says"
      assert text =~ "carol says"
      assert text =~ "all 2 calls ended:"
      Port.close(port)
    end
  end

  test "an empty name is no name: mcp refuses at start, a command takes the default" do
    for {args, env} <- [{["mcp"], [{"HUB_NAME", ""}]}, {["--as", "", "mcp"], [{"HUB_NAME", nil}]}] do
      assert {out, 1} =
               System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path() | args],
                 env: env,
                 stderr_to_stdout: true
               )

      assert out =~ "mcp needs --as NAME (or HUB_NAME)"
    end

    {out, 0} =
      System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path(), "whoami"],
        env: [{"HUB_NAME", ""}, {"USER", "emptytest"}]
      )

    assert Jason.decode!(out)["name"] == "cli-emptytest"

    # an empty HUB_SOCKET is no socket either: the next source (HUB_HOME's) is used, not ""
    home = Path.join(Application.fetch_env!(:hub, :test_root), "empty-sock-home")
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf(home) end)

    assert {out, 1} =
             System.cmd("elixir", [@client, "--as", "x", "whoami"],
               env: [{"HUB_SOCKET", ""}, {"HUB_HOME", home}],
               stderr_to_stdout: true
             )

    assert out =~ Path.join(home, "hub.sock")
  end

  test "asked requires a given name, never claims it and respects its owner" do
    assert {_, 2} = hub(["asked"], [{"HUB_NAME", nil}])
    assert {_, 2} = hub(["--as", "visitor", "asked", "--takeover"])
    assert {line, 1} = hub(["--as", "visitor", "asked"])
    assert [reason] = String.split(line, "\n", trim: true)
    assert reason =~ ~s(no endpoint named "visitor")
    refute Hub.repo().get_by(Hub.Endpoint, name: "visitor")

    attach("private-mailbox")
    assert {line, 1} = hub(["--as", "private-mailbox", "asked"])
    assert line =~ "owned by another session"
  end

  test "asked prints only previews and leaves a pending call and its offline endpoint alone" do
    {:ok, _} = Hub.register(%{name: "reader", kind: "session"})
    caller = attach("writer")

    {_, false} =
      call_tool(caller, "ask", %{"to" => "reader", "request" => "Which day?\nQ//hidden"})

    ep = Hub.repo().get_by!(Hub.Endpoint, name: "reader")
    call = Hub.repo().get_by!(Hub.Call, to_name: "reader")
    args = ["--as", "reader", "asked"]
    tty = [{"HUB_TAIL_COLUMNS", "80"}]
    assert {page, 0} = hub(args, tty)
    [preview, commands] = String.split(page, "\nRead:", parts: 2)
    assert preview =~ "Which day?"
    refute preview =~ "Q//hidden"
    assert commands =~ "--as reader status ID"
    assert commands =~ "--as reader answer ID"
    assert {json, 0} = hub(args ++ ["--json"], tty)

    assert %{"asked" => [%{"request" => "Which day?", "status" => "pending"}]} =
             Jason.decode!(json)

    assert Hub.repo().get!(Hub.Endpoint, ep.id) == ep
    assert Hub.repo().get!(Hub.Call, call.id) == call
    assert Registry.lookup(Hub.Presence, "reader") == []
  end

  test "agents, whoami and status do not register the caller's name" do
    {out, 0} = hub(["--as", "just-looking", "agents"])
    assert Jason.decode!(out)["endpoints"]
    {out, 0} = hub(["--as", "just-looking", "whoami"])
    assert Jason.decode!(out)["name"] == "just-looking"
    assert {_, 1} = hub(["--as", "just-looking", "status", "1"])
    refute Hub.repo().get_by(Hub.Endpoint, name: "just-looking")

    # an existing endpoint is not rewritten by a read-only look
    {:ok, _} = Hub.register(%{name: "keeper", kind: "session", harness: "claude"})
    {_, 0} = hub(["--as", "keeper", "--harness", "cli", "whoami"])
    assert Hub.repo().get_by(Hub.Endpoint, name: "keeper").harness == "claude"
  end

  # The Amp plugin asks a desktop thread's client `whoami` before it starts the thread's
  # listener: a request already waiting for the name is not taken by that look.
  test "whoami takes no delivery: a request waiting for the name stays pending" do
    {:ok, _} = Hub.register(%{name: "looked-at", kind: "session", harness: "amp"})
    alice = attach("alice")
    {_, false} = call_tool(alice, "ask", %{"to" => "looked-at", "request" => "still there?"})
    [call] = Hub.repo().all(from c in Hub.Call, where: c.to_name == "looked-at")
    assert call.status == "pending"

    {out, 0} = hub(["--as", "looked-at", "whoami"])
    assert Jason.decode!(out)["name"] == "looked-at"
    # nothing of it listens, as `agents` would say
    assert Jason.decode!(out)["listening"] == "none"
    assert Hub.repo().get!(Hub.Call, call.id).status == "pending"
  end

  test "a read-only connection may use only the read-only tools" do
    ro = attach("ro-only", register: false)
    assert {_, false} = call_tool(ro, "whoami", %{})

    assert {"ask needs an attached (registered) connection", true} =
             call_tool(ro, "ask", %{"to" => "x", "request" => "y"})

    assert {"inbox needs an attached (registered) connection", true} = call_tool(ro, "inbox", %{})
    refute Hub.repo().get_by(Hub.Endpoint, name: "ro-only")
    assert Registry.lookup(Hub.Presence, "ro-only") == []
  end

  # The hub pushes a push connection only the kinds it declared (`Hub.Tools.push_kinds/1`):
  # the Amp plugin names its own in HUB_PUSH_KINDS, a Claude Code channel server every kind
  # this client knows, anything else none (the four a pre.11 client knew).
  test "MCP mode: the push kinds each push connection declares" do
    cases = [
      {"kinds-claude", ["--harness", "claude"], false,
       ~w(request answer cancelled note undelivered line held not_running)},
      {"kinds-amp", ["--harness", "amp"], ~c"request, answer,,undelivered",
       ~w(request answer undelivered)},
      # a plugin that names none (pre.11's shape), and an empty value, get the four
      {"kinds-amp-old", ["--harness", "amp"], false, ~w(request answer cancelled note)},
      {"kinds-amp-empty", ["--harness", "amp"], ~c" , ", ~w(request answer cancelled note)},
      {"kinds-codex", ["--harness", "codex"], false, ~w(request answer cancelled note)},
      {"kinds-plain", [], false, ~w(request answer cancelled note)},
      # a declaration overrides the harness's
      {"kinds-env", ["--harness", "claude"], ~c"request,note", ~w(request note)}
    ]

    for {name, harness, env, kinds} <- cases do
      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          env: [{~c"HUB_PUSH_KINDS", env}],
          args:
            [@client, "mcp", "--as", name, "--push", "--socket", Hub.Socket.socket_path()] ++
              harness
        ])

      try do
        Port.command(
          port,
          JSON.encode!(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => "initialize",
            "params" => %{"protocolVersion" => "2025-06-18"}
          }) <> "\n"
        )

        await_line(port, &(&1["id"] == 1), @mcp_start_ms)

        assert [{_, %{push: true, kinds: ^kinds}}] = Registry.lookup(Hub.Presence, name),
               "#{name}: #{inspect(Registry.lookup(Hub.Presence, name))}"
      after
        Port.close(port)
      end
    end
  end

  test "MCP mode: tools over stdio and hub events as Claude channel notifications" do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        args: [
          @client,
          "mcp",
          "--as",
          "mcp-1",
          "--harness",
          "claude",
          "--push",
          "--socket",
          Hub.Socket.socket_path()
        ]
      ])

    rpc = fn id, method, params ->
      Port.command(
        port,
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
          "\n"
      )

      await_line(port, &(&1["id"] == id))
    end

    init = rpc.(1, "initialize", %{"protocolVersion" => "2025-06-18"})
    assert init["result"]["capabilities"]["experimental"] == %{"claude/channel" => %{}}
    assert init["result"]["instructions"] =~ "reachable on the agent hub as `mcp-1`"

    tools = rpc.(2, "tools/list", %{})["result"]["tools"] |> Enum.map(& &1["name"])

    assert tools ==
             ~w(agents ask tell inbox answer cancel note progress hold status whoami post channel)

    await_attach(fn -> Hub.Presence.online?("mcp-1") end)
    whoami = rpc.(3, "tools/call", %{"name" => "whoami", "arguments" => %{}})

    assert whoami["result"]["content"]
           |> hd()
           |> Map.get("text")
           |> Jason.decode!()
           |> Map.get("name") == "mcp-1"

    alice = attach("alice")
    {sent, false} = call_tool(alice, "ask", %{"to" => "mcp-1", "request" => "via channel"})
    [_, id] = Regex.run(~r/call (\d+)/, sent)

    note = await_line(port, &(&1["method"] == "notifications/claude/channel"))
    assert note["params"]["meta"]["call_id"] == id
    assert note["params"]["meta"]["from"] == "alice"
    assert note["params"]["content"] =~ "via channel"

    answered =
      rpc.(4, "tools/call", %{
        "name" => "answer",
        "arguments" => %{"call_id" => String.to_integer(id), "text" => "ok"}
      })

    assert answered["result"]["isError"] == false
    Port.close(port)
  end

  test "ask --deadline takes s, m, h and d, from 1 minute to the maximum" do
    attach("bob-dl", push: true)

    for {arg, s} <- [{"90s", 90}, {"30m", 1800}, {"2h", 7200}, {"1d", 86_400}] do
      assert {out, 0} = hub(["--as", "dl-asker", "ask", "bob-dl", "q", "--deadline", arg])
      [_, id] = Regex.run(~r/call (\d+)/, out)
      call = Hub.repo().get!(Hub.Call, String.to_integer(id))
      assert_in_delta DateTime.diff(call.deadline_at, call.inserted_at), s, 2
    end

    # the default stays the maximum
    assert {out, 0} = hub(["--as", "dl-asker", "ask", "bob-dl", "q"])
    [_, id] = Regex.run(~r/call (\d+)/, out)
    call = Hub.repo().get!(Hub.Call, String.to_integer(id))
    assert_in_delta DateTime.diff(call.deadline_at, call.inserted_at), 86_400, 2

    # out of range: refused by the hub, nothing sent
    for arg <- ["59s", "25h", "2d"] do
      assert {out, 1} = hub(["--as", "dl-asker", "ask", "bob-dl", "q", "--deadline", arg])
      assert out =~ "a deadline is from 60 s to 86400 s"
    end

    # not a duration: a usage error before connecting
    for arg <- ["2", "soon", "1.5h", "-1m"] do
      assert {out, 2} = hub(["--as", "dl-asker", "ask", "bob-dl", "q", "--deadline", arg])
      assert out =~ "--deadline takes a number with s, m, h or d"
    end

    assert Hub.repo().aggregate(Hub.Call, :count) == 5
  end

  test "ask to a session with nothing listening warns on stderr; the call is sent, exit 0" do
    attach("deaf-bob")
    assert {out, 0} = hub(["--as", "warn-asker", "ask", "deaf-bob", "hello?"])
    [_, id] = Regex.run(~r/call (\d+)/, out)

    assert out =~ "hub: This hub has seen no listener of deaf-bob (since it started at "

    assert Hub.repo().get!(Hub.Call, String.to_integer(id)).status == "pending"

    attach("loud-bob", push: true)
    assert {out, 0} = hub(["--as", "warn-asker", "ask", "loud-bob", "hello?"])
    refute out =~ "listening"
  end

  test "MCP mode: ask to a session with nothing listening says so in the tool result" do
    attach("deaf-mcp")

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        args: [@client, "mcp", "--as", "mcp-warn", "--socket", Hub.Socket.socket_path()]
      ])

    rpc = fn id, method, params ->
      Port.command(
        port,
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
          "\n"
      )

      await_line(port, &(&1["id"] == id))
    end

    rpc.(1, "initialize", %{"protocolVersion" => "2025-06-18"})
    tools = rpc.(2, "tools/list", %{})["result"]["tools"]
    ask = Enum.find(tools, &(&1["name"] == "ask"))
    assert ask["inputSchema"]["properties"]["deadline_s"]["type"] == "integer"
    # follow-ups: two call ids, neither required; `to` may be left out with either
    assert ask["inputSchema"]["properties"]["re"]["type"] == "integer"
    assert ask["inputSchema"]["properties"]["replaces"]["type"] == "integer"
    assert ask["inputSchema"]["required"] == ["request"]
    assert Enum.find(tools, &(&1["name"] == "agents"))["description"] =~ "`listening`"
    await_attach(fn -> Hub.Presence.online?("mcp-warn") end)

    text = fn r -> r["result"]["content"] |> hd() |> Map.get("text") end

    r =
      rpc.(3, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => "deaf-mcp", "request" => "x", "deadline_s" => 600}
      })

    assert r["result"]["isError"] == false
    [_, id] = Regex.run(~r/call (\d+)/, text.(r))
    assert text.(r) =~ "Note: This hub has seen no listener of deaf-mcp ("
    call = Hub.repo().get!(Hub.Call, String.to_integer(id))
    assert_in_delta DateTime.diff(call.deadline_at, call.inserted_at), 600, 2

    # with a wait, the warning comes on `accepted` and goes out with the result, with when it
    # was said: the wait ended without an answer (test/hub/mcp_asked_note_test.exs)
    r =
      rpc.(4, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => "deaf-mcp", "request" => "y", "wait_seconds" => 1}
      })

    assert text.(r) =~
             ~r/Note: When asked \(\d\d:\d\d UTC\): This hub has seen no listener of deaf-mcp \(/

    Port.close(port)
  end

  test "MCP mode: `re` or `replaces` without `to` goes to that call's callee; with neither, the hub refuses" do
    attach("re-bob")

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        args: [@client, "mcp", "--as", "mcp-re", "--socket", Hub.Socket.socket_path()]
      ])

    on_exit(fn ->
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end)

    rpc = fn id, method, params ->
      Port.command(
        port,
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
          "\n"
      )

      await_line(port, &(&1["id"] == id))
    end

    text = fn r -> r["result"]["content"] |> hd() |> Map.get("text") end

    call = fn r ->
      Hub.repo().get!(
        Hub.Call,
        String.to_integer(hd(Regex.run(~r/call (\d+)/, text.(r), capture: :all_but_first)))
      )
    end

    rpc.(1, "initialize", %{"protocolVersion" => "2025-06-18"})
    await_attach(fn -> Hub.Presence.online?("mcp-re") end)

    n =
      call.(
        rpc.(2, "tools/call", %{
          "name" => "ask",
          "arguments" => %{"to" => "re-bob", "request" => "first"}
        })
      )

    assert n.to_name == "re-bob"

    r =
      rpc.(3, "tools/call", %{"name" => "ask", "arguments" => %{"re" => n.id, "request" => "and"}})

    assert r["result"]["isError"] == false
    assert %{to_name: "re-bob", re_call_id: re} = call.(r)
    assert re == n.id

    r =
      rpc.(4, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"replaces" => n.id, "request" => "instead"}
      })

    assert r["result"]["isError"] == false
    assert %{to_name: "re-bob", replaces: true} = call.(r)
    assert Hub.repo().get!(Hub.Call, n.id).status == "cancelled"

    # neither `to` nor `re`: refused, nothing written. The text is the hub's own
    # (`Hub.resolve/1`), so the client sent the ask on. The deliveries of the two asks
    # above log their events from tasks: those are done before the counts.
    await_dispatches()
    before = {Hub.repo().aggregate(Hub.Call, :count), Hub.repo().aggregate(Hub.Event, :count)}
    r = rpc.(5, "tools/call", %{"name" => "ask", "arguments" => %{"request" => "to whom?"}})
    assert r["result"]["isError"] == true
    assert text.(r) =~ "an endpoint name is required"

    assert {Hub.repo().aggregate(Hub.Call, :count), Hub.repo().aggregate(Hub.Event, :count)} ==
             before
  end

  test "MCP mode: an ask waiting when the hub goes away, with no time to wait again, is told which call was sent" do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        {:env, [{~c"HUB_REWAIT_MS", ~c"0"}]},
        args: [@client, "mcp", "--as", "mcp-asker", "--socket", Hub.Socket.socket_path()]
      ])

    on_exit(fn ->
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end)

    rpc_send = fn id, method, params ->
      Port.command(
        port,
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
          "\n"
      )
    end

    rpc_send.(1, "initialize", %{"protocolVersion" => "2025-06-18"})
    await_line(port, &(&1["id"] == 1), @mcp_start_ms)
    await_attach(fn -> Hub.Presence.online?("mcp-asker") end)
    attach("bob")

    # an ask that waits, and an inbox wait (no call behind it) on the same connection
    rpc_send.(2, "tools/call", %{
      "name" => "ask",
      "arguments" => %{"to" => "bob", "request" => "ping?", "wait_seconds" => 60}
    })

    rpc_send.(3, "tools/call", %{"name" => "inbox", "arguments" => %{"wait_seconds" => 60}})

    rpc_send.(4, "tools/call", %{
      "name" => "ask",
      "arguments" => %{"to" => "bob", "request" => "pong?", "wait_seconds" => 60}
    })

    await_child(fn ->
      case Registry.lookup(Hub.Presence, "mcp-asker") do
        [{conn, _}] -> map_size(:sys.get_state(conn).waits) == 3
        _ -> false
      end
    end)

    calls = Hub.repo().all(from c in Hub.Call, where: c.from_name == "mcp-asker", order_by: c.id)
    [ping, pong] = calls
    assert ping.body == "ping?" and pong.body == "pong?"

    rpc_send.(5, "tools/call", %{
      "name" => "status",
      "arguments" => %{"call_id" => ping.id, "wait_seconds" => 60}
    })

    await_child(fn -> Registry.lookup(Hub.Presence, {:status, "mcp-asker"}) != [] end)
    drop("mcp-asker")

    # all four pending tool calls end (await_line drops lines it skips, so take them together)
    results =
      for _ <- 1..4, into: %{} do
        line = await_line(port, &(&1["id"] in [2, 3, 4, 5]))
        {line["id"], line["result"]}
      end

    assert results[5]["isError"] == true
    assert hd(results[5]["content"])["text"] =~ "while reading status"
    await_child(fn -> Registry.lookup(Hub.Presence, {:status, "mcp-asker"}) == [] end)

    # each waiting ask is told its own call
    for {rpc_id, call} <- [{2, ping}, {4, pong}] do
      ask = results[rpc_id]
      assert ask["isError"] == false
      assert [%{"text" => text}] = ask["content"]

      assert text ==
               "the hub went away while this waited for an answer; call #{call.id} was sent " <>
                 "and stays open (do not ask again). Once the hub is back, it is in `inbox`, or " <>
                 "check `status` with call_id #{call.id}."
    end

    call = ping

    inbox = results[3]
    assert inbox["isError"] == true

    assert [%{"text" => "hub connection lost; this call may or may not have been recorded" <> _}] =
             inbox["content"]

    assert Hub.repo().get!(Hub.Call, call.id).status == "pending"

    # the server reconnects on its own and asks nothing again
    await_attach(fn -> Hub.Presence.online?("mcp-asker") end)

    assert Hub.repo().aggregate(from(c in Hub.Call, where: c.from_name == "mcp-asker"), :count) ==
             2
  end

  test "MCP mode: an ask waiting when the hub goes away waits again on the same call and returns its answer" do
    port = mcp_port("mcp-rw", Hub.Socket.socket_path())
    Port.command(port, rpc_line(1, "initialize", %{"protocolVersion" => "2025-06-18"}))
    await_line(port, &(&1["id"] == 1), @mcp_start_ms)
    attach("bob-mrw")

    Port.command(
      port,
      rpc_line(2, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => "bob-mrw", "request" => "ping?", "wait_seconds" => 60}
      })
    )

    waits = fn n, await ->
      await.(fn ->
        case Registry.lookup(Hub.Presence, "mcp-rw") do
          [{conn, _}] -> map_size(:sys.get_state(conn).waits) == n
          _ -> false
        end
      end)
    end

    waits.(1, &await_child/1)
    [call] = Hub.repo().all(from c in Hub.Call, where: c.from_name == "mcp-rw")
    drop("mcp-rw")

    # reconnected (2 s back-off), waiting on the same call: nothing was answered meanwhile
    waits.(1, &await_attach/1)
    assert Hub.repo().aggregate(from(c in Hub.Call, where: c.from_name == "mcp-rw"), :count) == 1
    {:ok, _} = Hub.answer(call.id, "bob-mrw", "pong")

    assert %{"isError" => false, "content" => [%{"text" => text}]} =
             await_line(port, &(&1["id"] == 2))["result"]

    assert text =~ "pong"
    refute text =~ "went away"
    eventually(fn -> Hub.repo().get!(Hub.Call, call.id).answer_delivered_at end)
  end

  # A hub back as an older build (no `await`), lost again during the second wait, or not back
  # (refused) within the bound: the ask ends in today's lost-wait text, sent no second time.
  @tag timeout: 180_000
  test "MCP mode: a second wait that does not work out ends in today's lost-wait text" do
    for how <- [:older, :again, :gone] do
      path = Path.join(Path.dirname(Hub.Socket.socket_path()), "mrw-#{how}.sock")
      seen = :counters.new(1, [])
      test = self()

      fake_hub(path, fn s ->
        :counters.add(seen, 1, 1)
        n = :counters.get(seen, 1)
        {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())

        cond do
          how == :gone and n > 1 ->
            :gen_tcp.send(s, ~s({"type":"rejected","reason":"not now"}\n))

          # the server's own reconnect after the second wait ended: what it sends there
          n > 2 ->
            :gen_tcp.send(s, ~s({"type":"welcome","name":"mrw"}\n))
            send(test, {:third, how, :gen_tcp.recv(s, 0, 1_500)})

          true ->
            :gen_tcp.send(s, ~s({"type":"welcome","name":"mrw"}\n))

            with {:ok, tool} <- :gen_tcp.recv(s, 0, 30_000) do
              %{"ref" => ref} = msg = JSON.decode!(tool)
              send(test, {:tool, how, msg["name"], msg["args"]})

              cond do
                n == 1 or how == :again ->
                  :gen_tcp.send(s, ~s({"type":"accepted","ref":"#{ref}","call_id":9}\n))

                true ->
                  :gen_tcp.send(
                    s,
                    ~s({"type":"tool_result","ref":"#{ref}","text":"unknown tool await","is_error":true}\n)
                  )
              end
            end
        end
      end)

      env = if how == :gone, do: [{~c"HUB_REWAIT_MS", ~c"3000"}], else: []
      port = mcp_port("mrw", path, env)
      Port.command(port, rpc_line(1, "initialize", %{"protocolVersion" => "2025-06-18"}))
      await_line(port, &(&1["id"] == 1), @mcp_start_ms)
      asked = System.monotonic_time(:millisecond)

      Port.command(
        port,
        rpc_line(2, "tools/call", %{
          "name" => "ask",
          "arguments" => %{"to" => "x", "request" => "q", "wait_seconds" => 60}
        })
      )

      assert %{"isError" => false, "content" => [%{"text" => text}]} =
               await_line(port, &(&1["id"] == 2), 20_000)["result"]

      assert text ==
               "the hub went away while this waited for an answer; call 9 was sent and stays open " <>
                 "(do not ask again). Once the hub is back, it is in `inbox`, or check `status` with call_id 9.",
             inspect(how)

      assert_received {:tool, ^how, "ask", _}

      if how == :gone do
        # refused at attach (never at `await`), and not tried again within the test
        assert :counters.get(seen, 1) == 2
      else
        assert_received {:tool, ^how, "await", %{"call_id" => 9, "wait_seconds" => left}}
        # what is left of its 60 s: at least 60 less the time since the ask was sent
        elapsed = div(System.monotonic_time(:millisecond) - asked, 1_000)
        assert left <= 60 and left >= 60 - elapsed - 1, inspect({left, elapsed})
        # attached again after that, it asks nothing again (no `ask`, no `await`)
        assert_receive {:third, ^how, {:error, :timeout}}, 20_000
        refute_received {:tool, ^how, _, _}
      end

      Port.close(port)
    end
  end

  test "without --socket or HUB_SOCKET the client uses HUB_HOME/hub.sock, as the hub does" do
    socket = Hub.Socket.socket_path()
    assert Path.basename(socket) == "hub.sock"
    home = Path.dirname(socket)

    assert {out, 0} =
             System.cmd("elixir", [@client, "--as", "shell-h", "whoami"],
               env: [{"HUB_HOME", home}, {"HUB_SOCKET", nil}],
               stderr_to_stdout: true
             )

    assert Jason.decode!(out)["name"] == "shell-h"

    # HUB_SOCKET still wins
    elsewhere = Path.join(home, "other.sock")

    assert {out, 1} =
             System.cmd("elixir", [@client, "--as", "shell-h", "whoami"],
               env: [{"HUB_HOME", home}, {"HUB_SOCKET", elsewhere}],
               stderr_to_stdout: true
             )

    assert out =~ elsewhere
  end

  describe "a socket path the OS cannot take" do
    @long "/tmp/" <> String.duplicate("x", 120) <> "/hub.sock"

    test "the CLI says the path is too long and by how much" do
      assert {out, 1} =
               System.cmd("elixir", [@client, "--socket", @long, "--as", "shell-x", "whoami"],
                 stderr_to_stdout: true
               )

      assert out =~ "hub: socket path too long (#{byte_size(@long)} bytes, limit 10"
      refute out =~ "badarg"
    end

    test "the MCP server stays up and every tool call returns the reason" do
      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", "mcp-long", "--socket", @long]
        ])

      send_rpc = fn id, method, params ->
        Port.command(
          port,
          JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
            "\n"
        )

        await_line(port, &(&1["id"] == id))
      end

      assert send_rpc.(1, "initialize", %{"protocolVersion" => "2025-06-18"})["result"]

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               send_rpc.(2, "tools/call", %{"name" => "whoami", "arguments" => %{}})["result"]

      assert text =~ "socket path too long (#{byte_size(@long)} bytes, limit 10"
      Port.close(port)
    end
  end

  describe "name ownership" do
    defp secret_file(name),
      do: Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "names", name])

    defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

    test "the CLI keeps the name's secret in a 0600 file, never prints it, and can take over" do
      file = secret_file("shell-own")
      File.rm(file)

      {out, 0} = hub(["--as", "shell-own", "inbox"])
      secret = File.read!(file)
      refute out =~ secret
      assert mode(file) == 0o600
      assert mode(Path.dirname(file)) == 0o700
      refute Enum.any?(File.ls!(Path.dirname(file)), &String.contains?(&1, "~"))

      sha = :crypto.hash(:sha256, secret) |> Base.encode16(case: :lower)
      assert Hub.repo().get_by!(Hub.Endpoint, name: "shell-own").secret_hash == sha

      # later calls prove the name with the file, read-only ones too
      assert {_, 0} = hub(["--as", "shell-own", "inbox"])
      assert {_, 0} = hub(["--as", "shell-own", "whoami"])

      # without the file the name is refused, and --takeover gets it back
      File.rm!(file)
      assert {out, 1} = hub(["--as", "shell-own", "inbox"])
      assert out =~ "shell-own is owned by another session"
      assert out =~ "--takeover"
      assert {_, 1} = hub(["--as", "shell-own", "whoami"])
      assert {_, 0} = hub(["--as", "shell-own", "agents"])

      assert {out, 0} = hub(["--as", "shell-own", "--takeover", "inbox"])
      assert out =~ "took shell-own over (nobody was connected as shell-own)"
      new = File.read!(file)
      refute new == secret
      refute out =~ new

      # on this machine the file is there: --takeover with the current secret still rotates it
      assert {out, 0} = hub(["--as", "shell-own", "--takeover", "inbox"])
      assert out =~ "took shell-own over"
      refute File.read!(file) == new
    end

    test "MCP mode never hands the secret to the agent and keeps it in memory across reconnects" do
      File.rm(secret_file("mcp-own"))

      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", "mcp-own", "--socket", Hub.Socket.socket_path()]
        ])

      rpc = fn id, name ->
        Port.command(
          port,
          JSON.encode!(%{
            "jsonrpc" => "2.0",
            "id" => id,
            "method" => "tools/call",
            "params" => %{"name" => name, "arguments" => %{}}
          }) <> "\n"
        )

        r = await_line(port, &(&1["id"] == id))["result"]
        {hd(r["content"])["text"], r["isError"]}
      end

      await_child(fn -> Hub.Presence.online?("mcp-own") end)
      assert {_, false} = rpc.(1, "whoami")
      secret = File.read!(secret_file("mcp-own"))
      assert mode(secret_file("mcp-own")) == 0o600

      # the file is gone and the connection drops: the reconnect proves the name from memory
      File.rm!(secret_file("mcp-own"))
      stop_connections()
      await_attach(fn -> Hub.Presence.online?("mcp-own") end)
      assert {_, false} = rpc.(2, "whoami")

      # taken over: the next call says why, later ones say the name is owned elsewhere
      File.rm(secret_file("mcp-own"))
      assert {out, 0} = hub(["--as", "mcp-own", "--takeover", "agents"])
      assert out =~ "took mcp-own over (1 connection held it; its next call is told why"
      new_secret = File.read!(secret_file("mcp-own"))
      refute out =~ new_secret
      assert {taken, true} = rpc.(3, "whoami")
      assert taken =~ "mcp-own was taken over by another session (--takeover)"

      eventually(
        fn -> rpc.(System.unique_integer([:positive]), "agents") |> elem(0) =~ "is owned" end,
        300
      )

      Port.close(port)

      # every line it wrote, stdout and stderr, is free of the secret
      refute Enum.any?(Process.get(:mcp_lines, []), &(&1 =~ secret or &1 =~ new_secret))
      assert Enum.any?(Process.get(:mcp_lines, []), &(&1 =~ "[hub-mcp] hub refused"))
    end
  end

  describe "an MCP server's first calls and reconnects" do
    # closed on exit, also when the test fails: the server must not outlive it
    defp mcp_port(name, socket, env \\ []) do
      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:line, 1_000_000},
          {:env, env},
          args: [@client, "mcp", "--as", name, "--socket", socket]
        ])

      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("/bin/kill", ["-TERM", "#{pid}"], stderr_to_stdout: true) end)
      port
    end

    defp rpc_line(id, method, params),
      do:
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
          "\n"

    defp whoami(port, id) do
      Port.command(port, rpc_line(id, "tools/call", %{"name" => "whoami", "arguments" => %{}}))
      r = await_line(port, &(&1["id"] == id))["result"]
      {hd(r["content"])["text"], r["isError"]}
    end

    test "a tool call sent right after initialize is answered, not refused as unreachable" do
      port = mcp_port("mcp-first", Hub.Socket.socket_path())

      # both lines at once, before the server has done anything
      Port.command(
        port,
        rpc_line(1, "initialize", %{"protocolVersion" => "2025-06-18"}) <>
          rpc_line(2, "tools/call", %{"name" => "whoami", "arguments" => %{}})
      )

      r = await_line(port, &(&1["id"] == 2))["result"]
      assert r["isError"] == false, inspect(r)
      assert hd(r["content"])["text"] =~ ~s("name":"mcp-first")
      Port.close(port)
    end

    test "a tool call right after the hub dropped the connection reconnects at once" do
      port = mcp_port("mcp-drop", Hub.Socket.socket_path())
      await_child(fn -> Hub.Presence.online?("mcp-drop") end)
      assert {_, false} = whoami(port, 1)

      # the server's reconnect timer starts when it reads the close, so no earlier than 2 s
      # after `dropped`: an answer before then came from the call's own reconnect. One that
      # came later proves nothing either way (a loaded machine is slow to start the call), so
      # the drop is tried again; a server that waits for its timer is late every time.
      assert Enum.any?(2..6, fn id ->
               dropped = System.monotonic_time(:millisecond)
               stop_connections()
               eventually(fn -> not Hub.Presence.online?("mcp-drop") end, 300)
               # let the server read the close before the call
               Process.sleep(200)
               assert {text, false} = whoami(port, id)
               assert text =~ ~s("name":"mcp-drop")
               System.monotonic_time(:millisecond) - dropped < 2_000
             end)

      Port.close(port)
    end

    test "a hub that dropped it reads as restarting; attached again, calls go through" do
      dir = Path.join(Path.dirname(Hub.Socket.socket_path()), "mcp-lost")
      File.rm_rf!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      File.mkdir_p!(dir)
      sock = Path.join(dir, "h.sock")
      # a real socket at SOCK, each connection piped to the test's hub (`fake_hub/2`)
      pipe = fn s ->
        {:ok, up} = :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [:binary])
        :ok = :inet.setopts(s, active: true)
        pipe(s, up)
      end

      fake_hub(sock, pipe)
      port = mcp_port("mcp-lost", sock)
      await_child(fn -> Hub.Presence.online?("mcp-lost") end)
      # the hub goes away: nothing at SOCK any more, and its connection closes
      File.rm!(sock)
      dropped = System.monotonic_time(:millisecond)
      stop_connections()
      eventually(fn -> not Hub.Presence.online?("mcp-lost") end, 300)
      Process.sleep(200)
      # the server reads the close in its own time: a call sent before it did (200 ms is not
      # enough on a loaded machine) meets the drop itself; once it has, a call says this
      restarting = ~r/its connection dropped (\d+) s ago, so it is most likely restarting; this/

      texts =
        Enum.reduce_while(11..15, [], fn id, texts ->
          {text, _} = whoami(port, id)
          if text =~ restarting, do: {:halt, [text | texts]}, else: {:cont, [text | texts]}
        end)

      # counted from the drop: at most the whole seconds since then (a loaded machine may
      # take more than one to answer)
      since = div(System.monotonic_time(:millisecond) - dropped, 1_000)
      assert [_, ago] = Regex.run(restarting, hd(texts)), inspect(Enum.reverse(texts))

      assert String.to_integer(ago) <= since
      # back: the call reconnects at once and goes through
      fake_hub(sock, pipe)
      assert {text, false} = whoami(port, 2)
      assert text =~ ~s("name":"mcp-lost")
      Port.close(port)
    end

    test "an answer given while the hub is away is kept, and sent once it is back" do
      dir = Path.join(Path.dirname(Hub.Socket.socket_path()), "mcp-kept")
      File.rm_rf!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      File.mkdir_p!(dir)
      sock = Path.join(dir, "h.sock")

      pipe = fn s ->
        {:ok, up} = :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [:binary])
        :ok = :inet.setopts(s, active: true)
        pipe(s, up)
      end

      fake_hub(sock, pipe)
      port = mcp_port("mcp-kept", sock)
      await_child(fn -> Hub.Presence.online?("mcp-kept") end)

      [one, two] =
        for text <- ~w(one two) do
          {:ok, call} =
            Hub.call(%{from: %{name: "kept-asker", kind: "session"}, to: "mcp-kept", body: text},
              dispatch: :none
            )

          call.id
        end

      # closed by its caller meanwhile: its kept answer is refused, and the agent is told
      {:ok, _} = Hub.cancel(two, "kept-asker")

      File.rm!(sock)
      stop_connections()
      eventually(fn -> not Hub.Presence.online?("mcp-kept") end, 300)

      answer = fn id, args ->
        Port.command(port, rpc_line(id, "tools/call", %{"name" => "answer", "arguments" => args}))
        r = await_line(port, &(&1["id"] == id))["result"]
        {hd(r["content"])["text"], r["isError"]}
      end

      # a call sent before the server read the close meets the drop itself: tried again
      assert Enum.any?(1..10, fn id ->
               {text, _} = answer.(id, %{"call_id" => one, "text" => "the work"})

               text =~ "This server keeps it and sends it once the hub is back" or
                 (Process.sleep(200) && false)
             end)

      assert {text, false} = answer.(20, %{"call_id" => two, "text" => "too late"})
      assert text =~ "your answer to call #{two} is not sent yet"

      # what is no answer is refused as before
      assert {text, true} = answer.(21, %{"call_id" => one})
      assert text =~ "this call was not sent"
      assert Hub.repo().get!(Hub.Call, one).status == "pending"

      fake_hub(sock, pipe)
      await_child(fn -> Hub.repo().get!(Hub.Call, one).status == "answered" end)
      assert Hub.repo().get!(Hub.Call, one).answer == "the work"

      # each is said once, with a later result (the second reply may come after the first call)
      texts = for id <- 30..32, do: elem(whoami(port, id), 0)
      said = Enum.join(texts, "\n")
      assert said =~ "your answer to call #{one}, kept while the hub was away, is sent now"
      assert said =~ "your answer to call #{two}, kept while the hub was away, was NOT taken"
      assert length(String.split(said, "is sent now")) == 2
      Port.close(port)
    end

    # an MCP server whose hub went away, and the answer it keeps for call `id`
    defp keeps_answer(name) do
      dir = Path.join(Path.dirname(Hub.Socket.socket_path()), name)
      File.rm_rf!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      File.mkdir_p!(dir)
      sock = Path.join(dir, "h.sock")

      fake_hub(sock, fn s -> pipe(s, upstream(s)) end)
      port = mcp_port(name, sock)
      await_child(fn -> Hub.Presence.online?(name) end)

      {:ok, %{id: id}} =
        Hub.call(%{from: %{name: "kept-asker", kind: "session"}, to: name, body: "one"},
          dispatch: :none
        )

      File.rm!(sock)
      stop_connections()
      eventually(fn -> not Hub.Presence.online?(name) end, 300)
      args = %{"name" => "answer", "arguments" => %{"call_id" => id, "text" => "the work"}}

      # a call sent before the server read the close meets the drop itself: tried again
      assert Enum.any?(1..10, fn n ->
               Port.command(port, rpc_line(n, "tools/call", args))
               r = await_line(port, &(&1["id"] == n))["result"]
               hd(r["content"])["text"] =~ "This server keeps it" or (Process.sleep(200) && false)
             end)

      {port, sock, id}
    end

    defp upstream(s) do
      {:ok, up} = :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [:binary])
      :ok = :inet.setopts(s, active: true)
      up
    end

    test "a kept answer the hub took as the connection broke is not said to be refused" do
      {port, sock, id} = keeps_answer("mcp-twice")
      served = :counters.new(1, [])

      # the first connection breaks with the result of the answer; the next ones hold
      fake_hub(sock, fn s ->
        :counters.add(served, 1, 1)
        up = upstream(s)
        if :counters.get(served, 1) == 1, do: pipe_to_result(s, up), else: pipe(s, up)
      end)

      await_child(fn -> :counters.get(served, 1) >= 2 and Hub.Presence.online?("mcp-twice") end)
      assert Hub.repo().get!(Hub.Call, id).answer == "the work"

      said = Enum.map_join(30..32, "\n", &elem(whoami(port, &1), 0))
      assert said =~ "found the call already answered: most likely the hub had taken it"
      refute said =~ "NOT taken"
      Port.close(port)
    end

    test "a kept answer is named while the hub refuses the server" do
      {port, sock, id} = keeps_answer("mcp-barred")
      {_, _} = attach_welcome("mcp-barred", secret: nil, takeover: true)
      fake_hub(sock, fn s -> pipe(s, upstream(s)) end)

      texts =
        for n <- 30..60, reduce: [] do
          [{_, true} | _] = got ->
            got

          got ->
            Process.sleep(200)
            text = whoami(port, n)
            if elem(text, 0) =~ "NOT sent yet", do: [text | got], else: got
        end

      assert [{text, true}] = texts
      assert text =~ "NOT sent yet: your answer to call #{id}, kept while the hub was away"
      assert Hub.repo().get!(Hub.Call, id).status == "pending"
      Port.close(port)
    end

    # as `pipe/2`, until the hub's first tool result, which is lost
    defp pipe_to_result(a, up) do
      receive do
        {:tcp, ^up, data} ->
          if data =~ "tool_result",
            do: :gen_tcp.close(up),
            else: :gen_tcp.send(a, data) && pipe_to_result(a, up)

        {:tcp, _, data} ->
          :gen_tcp.send(up, data)
          pipe_to_result(a, up)

        {:tcp_closed, _} ->
          :gen_tcp.close(up)
      end
    end

    # until either side closes
    defp pipe(a, b) do
      receive do
        {:tcp, from, data} ->
          :gen_tcp.send(if(from == a, do: b, else: a), data)
          pipe(a, b)

        {:tcp_closed, _} ->
          :gen_tcp.close(b)
      end
    end

    @tag :tmp_dir
    test "with no hub at the socket, a tool call says so and that nothing was sent", ctx do
      socket = Path.join(ctx.tmp_dir, "h.sock")
      port = mcp_port("mcp-nohub", socket)
      assert {text, true} = whoami(port, 1)

      assert text =~
               "the hub is not reachable at #{socket}: no hub is running (there is no socket " <>
                 "there); this call was not sent. Ask your user to start it as they did before: `cd "

      refute text =~ ":enoent"
      Port.close(port)
    end
  end

  describe "an MCP server started before its name had a secret file" do
    test "attaches once the same user's claim has written the file" do
      File.rm(secret_file("mcp-late"))
      assert {_, 0} = hub(["--as", "mcp-late", "inbox"])
      secret = File.read!(secret_file("mcp-late"))
      File.rm!(secret_file("mcp-late"))

      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", "mcp-late", "--socket", Hub.Socket.socket_path()]
        ])

      on_exit(fn -> File.rm(secret_file("mcp-late")) end)

      rpc = fn id ->
        Port.command(
          port,
          JSON.encode!(%{
            "jsonrpc" => "2.0",
            "id" => id,
            "method" => "tools/call",
            "params" => %{"name" => "whoami", "arguments" => %{}}
          }) <> "\n"
        )

        r = await_line(port, &(&1["id"] == id))["result"]
        {hd(r["content"])["text"], r["isError"]}
      end

      eventually(fn -> rpc.(System.unique_integer([:positive])) |> elem(0) =~ "is owned" end, 300)

      # the claim's file is back (the same user claimed it): the next call attaches with it
      File.write!(secret_file("mcp-late"), secret)
      File.chmod!(secret_file("mcp-late"), 0o600)
      assert {_, false} = rpc.(System.unique_integer([:positive]))
      assert Hub.Presence.online?("mcp-late")
      Port.close(port)
    end
  end

  describe "which build runs" do
    @old "agent-hub 0.0.1 (commit old)"

    # stdout and stderr apart: the build line must never reach stdout
    defp hub_apart(args, socket \\ Hub.Socket.socket_path()) do
      err =
        Path.join(
          System.tmp_dir!(),
          "hub-err-#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm(err) end)

      {out, code} =
        System.cmd(
          "sh",
          [
            "-c",
            ~S(exec elixir "$@" 2>"$HUB_TEST_ERR"),
            "sh",
            @client,
            "--socket",
            socket | args
          ],
          env: [{"HUB_TEST_ERR", err}]
        )

      {out, File.read!(err), code}
    end

    defp client_build, do: Hub.Build.checkout(Path.dirname(@script))

    defp stale_line(hub),
      do:
        "hub: the running hub is #{hub}, this client is #{client_build()}: restart whichever was not restarted after the upgrade (the hub, or this client)\n"

    test "the welcome says which build the hub started with; a checkout's is its commit" do
      {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"])
      assert Hub.Build.current() == "agent-hub checkout (commit #{String.trim(sha)})"
      assert client_build() == Hub.Build.current()

      {:ok, s} =
        :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
          :binary,
          packet: :line,
          active: false
        ])

      :ok = :gen_tcp.send(s, ~s({"type":"attach","name":"build-probe","register":false}\n))
      {:ok, line} = :gen_tcp.recv(s, 0, 5_000)
      :gen_tcp.close(s)
      assert %{"type" => "welcome", "build" => build} = Jason.decode!(line)
      assert build == Hub.Build.current()
    end

    test "whoami and agents add nothing when the hub runs this client's build" do
      for cmd <- ["whoami", "agents"] do
        assert {out, "", 0} = hub_apart(["--as", "same-b", cmd])
        assert Jason.decode!(out)
      end
    end

    test "another build: one stderr line from whoami and agents; stdout and exit unchanged" do
      put_hub_env(build: @old)
      line = stale_line(@old)

      assert {out, ^line, 0} = hub_apart(["--as", "old-b", "whoami"])
      assert Jason.decode!(out)["name"] == "old-b"
      assert {out, ^line, 0} = hub_apart(["--as", "old-b", "agents"])
      assert Jason.decode!(out)["endpoints"]

      # the other commands do not say it
      assert {_, "", 0} = hub_apart(["--as", "old-b", "inbox"])
    end

    test "--version: the client's build, then the hub's; the warning only when they differ" do
      sock = Hub.Socket.socket_path()
      assert {out, "", 0} = hub_apart(["--as", "version-probe", "--version"])
      assert out == "#{client_build()}\nhub at #{sock}: #{client_build()}\n"

      put_hub_env(build: @old)
      line = stale_line(@old)
      assert {out, ^line, 0} = hub_apart(["--as", "version-probe", "--version"])
      assert out == "#{client_build()}\nhub at #{sock}: #{@old}\n"
      # asking registers nothing
      refute Hub.repo().get_by(Hub.Endpoint, name: "version-probe")

      missing =
        Path.join(
          System.tmp_dir!(),
          "no-hub-#{System.pid()}-#{System.unique_integer([:positive])}.sock"
        )

      assert {out, "", 0} = hub_apart(["--version"], missing)
      assert out == "#{client_build()}\nhub at #{missing}: no hub answers (:enoent)\n"

      # `hub version`, as a person types it, is the same
      assert {^out, "", 0} = hub_apart(["version"], missing)
      # (the hub still says the old build here: the same warning as --version)
      assert {_, ^line, 0} = hub_apart(["--as", "version-probe", "version"])
      refute Hub.repo().get_by(Hub.Endpoint, name: "version-probe")
    end

    test "an older hub, which sends no build, gets no warning and works as before" do
      sock = secret_dir("old-hub", 0o700)

      fake_hub(sock, fn s ->
        {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())
        :gen_tcp.send(s, ~s({"type":"welcome","name":"w","kind":"session","host":"h"}\n))

        case :gen_tcp.recv(s, 0, 10_000) do
          {:ok, _tool} ->
            :gen_tcp.send(s, ~s({"type":"tool_result","ref":"1","text":"{\\"name\\":\\"w\\"}"}\n))

          _ ->
            :ok
        end
      end)

      assert {~s({"name":"w"}\n), "", 0} = hub_apart(["--as", "w", "whoami"], sock)
      assert {out, "", 0} = hub_apart(["--as", "w", "--version"], sock)

      assert out ==
               "#{client_build()}\nhub at #{sock}: a build it does not name\n"
    end

    test "ask --replaces N: TO left out goes to N's callee; the result says what became of it" do
      {:ok, _} = Hub.register(%{name: "re-callee", kind: "session"})
      assert {out, _offline, 0} = hub_apart(["--as", "re-cli", "ask", "re-callee", "first"])
      [_, n] = Regex.run(~r/call (\d+)/, out)

      assert {out, _offline, 0} = hub_apart(["--as", "re-cli", "ask", "--replaces", n, "instead"])
      assert out =~ ~r/call \d+ sent to re-callee/
      assert out =~ "replaces call #{n}, which is cancelled"
      assert Hub.repo().get!(Hub.Call, String.to_integer(n)).status == "cancelled"

      assert {out, _offline, 0} = hub_apart(["--as", "re-cli", "ask", "--re", n, "and this"])
      assert out =~ "follows call #{n} (cancelled)"
    end

    # A hub whose welcome does not say it takes `re`: the client sends no tool line at all.
    defp older_hub(name, welcome \\ %{}) do
      test = self()
      sock = secret_dir(name, 0o700)

      welcome =
        Map.merge(
          %{"type" => "welcome", "name" => "w", "kind" => "session", "host" => "h"},
          welcome
        )

      fake_hub(sock, fn s ->
        {:ok, _attach} = :gen_tcp.recv(s, 0, child_wait_ms())
        :gen_tcp.send(s, JSON.encode!(welcome) <> "\n")

        Stream.repeatedly(fn -> :gen_tcp.recv(s, 0, 30_000) end)
        |> Stream.take_while(&match?({:ok, _}, &1))
        |> Enum.each(fn {:ok, line} ->
          case JSON.decode(line) do
            {:ok, %{"type" => "tool", "name" => tool, "ref" => ref} = msg} ->
              send(test, {:older_hub_tool, tool})
              send(test, {:older_hub_args, msg["args"]})

              :gen_tcp.send(
                s,
                JSON.encode!(%{"type" => "tool_result", "ref" => ref, "text" => "{}"}) <> "\n"
              )

            _ ->
              :ok
          end
        end)
      end)

      sock
    end

    test "status --thread fences the exchange and --json gives the linked messages" do
      {:ok, _} = Hub.register(%{name: "reader", kind: "session"})
      {:ok, _} = Hub.register(%{name: "writer", kind: "session"})
      from = %{name: "reader", kind: "session"}

      {:ok, first} =
        Hub.call(%{from: from, to: "writer", body: "one\n``\e`\ntwo"}, dispatch: :none)

      {:ok, next} =
        Hub.call(%{from: from, to: "writer", body: "more", re_call_id: first.id}, dispatch: :none)

      args = ["--as", "reader", "status", to_string(next.id), "--thread"]
      assert {out, _, 0} = hub_apart(args)
      assert out =~ "Thread #{first.id}."
      assert out =~ "````text\none\n```\ntwo\n````"
      assert out =~ "ask #{next.id}  reader to writer (pending, re #{first.id})"
      assert {raw, _, 0} = hub_apart(args ++ ["--json"])
      assert %{"thread" => root, "messages" => [_, %{"request" => "more"}]} = JSON.decode!(raw)
      assert root == first.id

      {:ok, _} = Hub.cancel(next.id, "reader", "not needed")
      assert {out, _, 0} = hub_apart(args)
      assert out =~ ~r/Cancelled at .*\n.*text\nnot needed/
      refute out =~ "Answer at"
      assert {raw, _, 0} = hub_apart(args ++ ["--json"])

      port = mcp_port("reader", Hub.Socket.socket_path())
      params = %{"name" => "status", "arguments" => %{"call_id" => next.id, "thread" => true}}
      Port.command(port, rpc_line(1, "tools/call", params))
      result = await_line(port, &(&1["id"] == 1))["result"]
      assert result["isError"] == false
      assert JSON.decode!(hd(result["content"])["text"]) == JSON.decode!(raw)
      Port.close(port)
    end

    test "status --thread refuses an old hub's single call and conflicting switches" do
      sock = older_hub("old-hub-thread")

      for extra <- [[], ["--json"]] do
        assert {"", err, 1} = hub_apart(["--as", "w", "status", "5", "--thread"] ++ extra, sock)
        assert err =~ "does not support status --thread"
      end

      # refused before it is sent: that hub's plain status would take a waiting answer
      port = mcp_port("w", sock)
      params = %{"name" => "status", "arguments" => %{"call_id" => 5, "thread" => true}}
      Port.command(port, rpc_line(1, "tools/call", params))
      result = await_line(port, &(&1["id"] == 1))["result"]
      assert result["isError"] == true
      assert hd(result["content"])["text"] =~ "does not support status --thread"
      Port.close(port)
      refute_received {:older_hub_tool, _}

      for args <- [["status"], ["status", "5", "--timeline"], ["status", "5", "--wait", "2"]] do
        assert {_, err, 2} = hub_apart(args ++ ["--thread"], sock)
        assert err =~ "--thread"
      end
    end

    test "an older hub: ask --re or --replaces is refused before anything is sent (CLI)" do
      sock = older_hub("old-hub-re")

      for flag <- ["--re", "--replaces"] do
        assert {"", err, 1} = hub_apart(["--as", "w", "ask", "x", flag, "5", "more"], sock)
        assert err =~ "the running hub is a build without --re and --replaces"
        assert err =~ "nothing was sent"
      end

      # a plain ask goes on as before
      assert {_, _, 0} = hub_apart(["--as", "w", "ask", "x", "plain"], sock)
      assert_received {:older_hub_tool, "ask"}
      refute_received {:older_hub_tool, _}
    end

    test "an older hub: status --wait refuses to fall back to a plain status" do
      sock = older_hub("old-hub-status-wait")
      assert {"", err, 1} = hub_apart(["--as", "w", "status", "5", "--wait", "60"], sock)
      assert err =~ "does not support status --wait"
      refute_received {:older_hub_tool, _}
      assert {_, _, 0} = hub_apart(["--as", "w", "status", "5", "--wait", "0"], sock)
      assert_received {:older_hub_tool, "status"}
    end

    test "status --wait can be retried after a disconnect" do
      sock = secret_dir("status-disconnect", 0o700)

      fake_hub(sock, fn s ->
        assert %{"type" => "attach"} = recv(s, child_wait_ms())

        send_line(s, %{
          "type" => "welcome",
          "name" => "w",
          "kind" => "session",
          "host" => "h",
          "status_wait" => true
        })

        assert %{"type" => "tool", "name" => "status"} = recv(s, child_wait_ms())
      end)

      assert {"", err, 1} = hub_apart(["--as", "w", "status", "5", "--wait", "60"], sock)
      assert err =~ "while reading status"
      refute err =~ "recorded"
    end

    test "an older hub: say --re and answer --also are refused before anything is sent (CLI)" do
      sock = older_hub("old-hub-say-re")

      assert {"", err, 1} = hub_apart(["--as", "w", "say", "--re", "5", "fyi"], sock)
      assert err =~ "the running hub is a build without lines about a call"

      assert {"", err, 1} = hub_apart(["--as", "w", "answer", "5", "x", "--also", "6,7"], sock)
      assert err =~ "the running hub is a build that answers one call at a time"
      refute_received {:older_hub_tool, _}
    end

    test "say --re without a name, answer --also, and what they refuse" do
      a = attach("also-a")
      {_, 0} = hub(["--as", "also-b", "inbox"])

      [one, two] =
        for _ <- 1..2 do
          {sent, false} = call_tool(a, "ask", %{"to" => "also-b", "request" => "q"})
          [_, id] = Regex.run(~r/call (\d+)/, sent)
          id
        end

      assert {out, 0} = hub(["--as", "also-b", "say", "--re", one, "on it"])
      assert out =~ "to also-a (about call #{one})"
      assert {out, 0} = hub(["--as", "also-b", "answer", one, "both", "--also", two])
      assert out =~ "It also answers #{two}"

      assert {out, 2} = hub(["--as", "also-b", "answer", one, "x", "--also", "5,x"])
      assert out =~ "--also takes call ids with commas between them"
      assert {out, 2} = hub(["--as", "also-b", "inbox", "--also", "5"])
      assert out =~ "--also is an option of answer only"
      assert {out, 2} = hub(["--as", "also-b", "say", "alone"])
      assert out =~ "say takes 2 argument(s), got 1"
    end

    test "a text from an empty stdin sends nothing" do
      a = attach("eof-a")
      {_, 0} = hub(["--as", "eof-b", "inbox"])
      {sent, false} = call_tool(a, "ask", %{"to" => "eof-b", "request" => "q"})
      [_, id] = Regex.run(~r/call (\d+)/, sent)

      for {input, args} <- [{"", ["answer", id, "-"]}, {"\n \n", ["ask", "eof-a", "-"]}] do
        args = [@client, "--socket", Hub.Socket.socket_path(), "--as", "eof-b" | args]
        # $1 is the text, which goes in through the pipe; the rest is the command
        script = "in=$1; shift; printf '%s' \"$in\" | elixir \"$@\""

        assert {out, 1} =
                 System.cmd("/bin/sh", ["-c", script, "sh", input | args], stderr_to_stdout: true)

        assert out =~ "nothing on stdin; nothing was sent"
      end

      assert call_status(sent) in ~w(pending delivered)
      assert calls_from("eof-b") == []
    end

    test "an older hub: say --quiet is refused before anything is sent (CLI)" do
      sock = older_hub("old-hub-quiet")

      assert {"", err, 1} = hub_apart(["--as", "w", "say", "x", "fyi", "--quiet"], sock)
      assert err =~ "the running hub is a build without quiet lines (--quiet)"
      assert err =~ "nothing was sent"
      refute_received {:older_hub_tool, _}

      # a line without --quiet goes on as before
      assert {_, _, 0} = hub_apart(["--as", "w", "say", "x", "fyi"], sock)
      assert_received {:older_hub_tool, "say"}

      # --quiet on any other command is refused, never dropped (it would wake)
      for args <- [["ask", "x", "q"], ["post", "#c", "t"], ["mcp"]] do
        assert {_, err, 2} = hub_apart(["--as", "w" | args] ++ ["--quiet"], sock)
        assert err =~ "--quiet is an option of say only"
      end

      refute_received {:older_hub_tool, _}
    end

    test "an older hub: say --if-idle goes as a quiet line where it can, and is refused where it would wake (CLI)" do
      sock = older_hub("old-hub-idle")
      assert {"", err, 1} = hub_apart(["--as", "w", "say", "x", "fyi", "--if-idle"], sock)
      assert err =~ "the running hub is a build without quiet lines"
      assert err =~ "nothing was sent"
      refute_received {:older_hub_tool, _}

      sock = older_hub("old-hub-idle2", %{"quiet_lines" => true})
      assert {_, err, 0} = hub_apart(["--as", "w", "say", "x", "fyi", "--if-idle"], sock)
      assert err =~ "a build without --if-idle (if_idle), so this went as a quiet line"
      assert_received {:older_hub_args, args}
      assert args == %{"to" => "x", "text" => "fyi", "quiet" => true}

      # on any other command it is refused, never dropped, and so is one with --quiet
      for args <- [["ask", "x", "q"], ["post", "#c", "t"], ["mcp"]] do
        assert {_, err, 2} = hub_apart(["--as", "w" | args] ++ ["--if-idle"], sock)
        assert err =~ "--if-idle is an option of say only"
      end

      both = ["--as", "w", "say", "x", "fyi", "--if-idle", "--quiet"]
      assert {_, err, 2} = hub_apart(both, sock)
      assert err =~ "say takes either --quiet"
      refute_received {:older_hub_args, _}
    end

    test "tell with if_idle over MCP: the reason with a hub that knows it, a quiet line and a warning with one that does not" do
      tell = fn port, id, args ->
        Port.command(port, rpc_line(id, "tools/call", %{"name" => "tell", "arguments" => args}))
        r = await_line(port, &(&1["id"] == id))["result"]
        {hd(r["content"])["text"], r["isError"]}
      end

      _receiver = attach("idle-x")
      port = mcp_port("idle-mcp", Hub.Socket.socket_path())
      args = %{"to" => "idle-x", "text" => "fyi", "if_idle" => true}
      assert {text, false} = tell.(port, 11, args)
      assert text =~ ~r/line sent, if idle: \d+ to idle-x/
      assert text =~ "nothing in idle-x can tell the hub now whether it sits idle"
      refute text =~ "build without"
      assert {text, true} = tell.(port, 12, Map.put(args, "quiet", true))
      assert text =~ "not both; nothing was sent"

      sock = older_hub("old-hub-tell", %{"quiet_lines" => true})
      old = mcp_port("w", sock)
      assert {text, false} = tell.(old, 11, args)
      assert text =~ "so this went as a quiet line: it wakes nobody"
      assert_received {:older_hub_args, sent}
      assert sent == %{"to" => "idle-x", "text" => "fyi", "quiet" => true}

      # neither is guessed at when it is no boolean: an older hub would ignore it and wake
      older = mcp_port("w", older_hub("old-hub-tell2"))

      for port <- [port, old, older], key <- ["if_idle", "quiet"] do
        args = %{"to" => "idle-x", "text" => "fyi", key => "true"}
        assert {text, true} = tell.(port, 13, args)
        assert text == "`#{key}` must be true or false; nothing was sent"
      end

      refute_received {:older_hub_args, _}
    end

    test "an older hub: ask --session is refused before anything is sent (CLI)" do
      sock = older_hub("old-hub-session")

      assert {"", err, 1} =
               hub_apart(["--as", "w", "ask", "x", "--session", "1111", "more"], sock)

      assert err =~ "the running hub is a build without --session"
      assert err =~ "nothing was sent"
      refute_received {:older_hub_tool, _}
    end

    test "ask --session: a hub that takes it binds the call to that session" do
      for {number, pid} <- [{"claude:aaaa-1111", 4_300_001}, {"claude:bbbb-2222", 4_300_002}] do
        attach("cs-callee",
          session: number,
          session_from: "hook",
          session_agent: %{"pid" => pid, "started" => "Mon Jan  1 00:00:00 2001"}
        )
      end

      assert {out, _, 0} =
               hub_apart(["--as", "cs-cli", "ask", "cs-callee", "--session", "2222", "hi"])

      assert out =~ "bound to cs-callee's session 2222"
      [_, id] = Regex.run(~r/call (\d+) sent/, out)
      assert Hub.repo().get!(Hub.Call, String.to_integer(id)).to_session == "claude:bbbb-2222"
    end

    test "an older hub: ask with re or replaces is refused before anything is sent (MCP)" do
      sock = older_hub("old-hub-re-mcp")

      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", "w", "--socket", sock]
        ])

      on_exit(fn -> if Port.info(port), do: Port.close(port) end)

      rpc = fn id, method, params ->
        Port.command(
          port,
          JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
            "\n"
        )

        await_line(port, &(&1["id"] == id), @mcp_start_ms)
      end

      assert rpc.(1, "initialize", %{})["result"]

      for {arg, id} <- [{"re", 2}, {"replaces", 3}] do
        result =
          rpc.(id, "tools/call", %{
            "name" => "ask",
            "arguments" => %{"to" => "x", "request" => "more", arg => 5}
          })["result"]

        assert result["isError"] == true
        assert hd(result["content"])["text"] =~ "the running hub is a build without --re"
      end

      result =
        rpc.(5, "tools/call", %{
          "name" => "ask",
          "arguments" => %{"to" => "x", "request" => "more", "session" => "1111"}
        })["result"]

      assert result["isError"] == true
      assert hd(result["content"])["text"] =~ "the running hub is a build without --session"

      result =
        rpc.(6, "tools/call", %{
          "name" => "status",
          "arguments" => %{"call_id" => 5, "wait_seconds" => 60}
        })["result"]

      assert result["isError"] == true
      assert hd(result["content"])["text"] =~ "does not support status --wait"

      result =
        rpc.(4, "tools/call", %{"name" => "ask", "arguments" => %{"to" => "x", "request" => "a"}})

      assert result["result"]["isError"] == false
      assert_received {:older_hub_tool, "ask"}
      refute_received {:older_hub_tool, _}
      Port.close(port)
    end

    test "mcp says it once at start, on stderr, and not again on a reconnect" do
      put_hub_env(build: @old)

      err =
        Path.join(
          System.tmp_dir!(),
          "hub-mcp-err-#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm(err) end)

      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          {:env, [{~c"HUB_TEST_ERR", String.to_charlist(err)}]},
          args: [
            "-c",
            ~S(exec elixir "$@" 2>"$HUB_TEST_ERR"),
            "sh",
            @client,
            "mcp",
            "--as",
            "mcp-old",
            "--socket",
            Hub.Socket.socket_path()
          ]
        ])

      Port.command(
        port,
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}}) <>
          "\n"
      )

      assert await_line(port, &(&1["id"] == 1), @mcp_start_ms)["result"]
      await_child(fn -> File.read!(err) == stale_line(@old) end)

      [{conn, _}] = Registry.lookup(Hub.Presence, "mcp-old")
      GenServer.stop(conn, :normal, 5_000)

      await_attach(fn ->
        match?([{c, _}] when c != conn, Registry.lookup(Hub.Presence, "mcp-old"))
      end)

      # a call answered over the new connection: the reconnect's attach is done
      Port.command(
        port,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "tools/call",
          "params" => %{"name" => "whoami", "arguments" => %{}}
        }) <> "\n"
      )

      assert await_line(port, &(&1["id"] == 2))["result"]["isError"] == false
      assert File.read!(err) == stale_line(@old)
      Port.close(port)
    end
  end

  describe "which side needs a restart, as the hub says (upgrade in its welcome)" do
    # the welcome a read-only attach (or a tail) gets, as the hub sends it now
    defp welcome!(first \\ ~s({"type":"attach","name":"upg-probe","register":false})) do
      {:ok, s} =
        :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
          :binary,
          packet: :line,
          active: false
        ])

      :ok = :gen_tcp.send(s, first <> "\n")
      {:ok, line} = :gen_tcp.recv(s, 0, 5_000)
      :gen_tcp.close(s)
      Jason.decode!(line)
    end

    defp says(upgrade) do
      put_hub_env(build: @old, upgrade_status: upgrade)
      {out, err, 0} = hub_apart(["--as", "upg-b", "whoami"])
      assert Jason.decode!(out)["name"] == "upg-b"
      err
    end

    test "the welcome carries it when the hub watches its install, not otherwise" do
      put_hub_env(upgrade_status: %{"installed" => "x", "restarts" => "itself"})
      tail = ~s({"type":"tail","n":0})
      assert %{"upgrade" => %{"installed" => "x", "restarts" => "itself"}} = welcome!()
      assert %{"type" => "tail_welcome", "upgrade" => %{"installed" => "x"}} = welcome!(tail)
      put_hub_env(upgrade_status: nil)
      refute Map.has_key?(welcome!(), "upgrade")
      refute Map.has_key?(welcome!(tail), "upgrade")
    end

    test "this client is the installed build and the hub restarts by itself: nothing to do" do
      mine = client_build()

      assert says(%{"installed" => mine, "restarts" => "itself"}) ==
               "hub: the running hub is #{@old}, this client is #{mine}, the installed build: " <>
                 "restart nothing, the hub restarts onto it by itself within about 2 minutes\n"

      assert says(%{"installed" => mine, "restarts" => "itself", "waiting_for" => 3}) =~
               "restarts onto it by itself once the 3 turn(s) it started have ended\n"

      assert says(%{"installed" => mine, "restarts" => "itself", "waiting_for" => 1}) =~
               "once the 1 turn(s) it started have ended\n"

      # 0 running: it stops at its next check
      assert says(%{"installed" => mine, "restarts" => "itself", "waiting_for" => 0}) =~
               "by itself within about 2 minutes\n"

      # no turn runs, but the disk has no room for the copy the new build makes first
      room = %{"needs_mb" => 60, "has_mb" => 12}

      assert says(%{
               "installed" => mine,
               "restarts" => "itself",
               "waiting_for" => 0,
               "needs_room" => room
             }) =~
               "restart nothing, the hub restarts onto it by itself once the disk has room for " <>
                 "a copy of the ledger (`hub doctor` says how much)\n"
    end

    test "hub tail says it from its own welcome" do
      mine = client_build()
      put_hub_env(build: @old, upgrade_status: %{"installed" => mine, "restarts" => "itself"})
      assert {_, err, 0} = hub_apart(["tail", "--no-follow", "-n", "0"])
      assert err =~ "restarts onto it by itself within about 2 minutes\n"
    end

    test "the hub does not restart by itself: restart the hub" do
      mine = client_build()

      line =
        "hub: the running hub is #{@old}, this client is #{mine}, the installed build: " <>
          "restart the hub to run it (it does not restart by itself)\n"

      assert says(%{"installed" => mine, "restarts" => "by_hand"}) == line
      # turns it waits for change nothing: it still does not restart by itself
      assert says(%{"installed" => mine, "restarts" => "by_hand", "waiting_for" => 2}) == line
    end

    test "--version asks for a recheck when the hub last saw its own build installed" do
      for restarts <- ~w(itself by_hand) do
        put_hub_env(build: @old, upgrade_status: %{"installed" => @old, "restarts" => restarts})
        assert {out, err, 0} = hub_apart(["--as", "upg-b", "--version"])
        assert out == "#{client_build()}\nhub at #{Hub.Socket.socket_path()}: #{@old}\n"

        assert err ==
                 "hub: the running hub is #{@old}, this client is #{client_build()}: " <>
                   "restart nothing yet; wait a minute and run hub --version again. " <>
                   "If this warning repeats, check PATH, your hooks and your MCP entry for another install. " <>
                   "If the builds match, restart an old client (or its session) only to load the new build\n"
      end
    end

    test "neither is the installed build, or the hub does not say: as before" do
      line = stale_line(@old)

      assert says(%{"installed" => "agent-hub 9.9.9 (commit new)", "restarts" => "itself"}) ==
               line

      assert says(%{"installed" => nil, "restarts" => "itself"}) == line
      assert says(nil) == line
    end
  end

  describe "a delivered request names the command that answers it" do
    test "inbox and next print answer_with, which answers the call when run as printed" do
      # the name exists once a command of its own has attached
      assert {_, 0} = hub(["--as", "shell-w", "inbox"])
      alice = attach("alice-w")
      {sent, false} = call_tool(alice, "ask", %{"to" => "shell-w", "request" => "first"})
      [_, id] = Regex.run(~r/call (\d+)/, sent)

      assert {out, 0} = hub(["--as", "shell-w", "inbox"])
      box = Jason.decode!(out)
      [request] = box["requests"]
      bin = Path.expand("../../bin/hub", Path.dirname(@script))

      assert request["answer_with"] ==
               "#{bin} --socket #{Hub.Socket.socket_path()} --as shell-w answer #{id} -"

      assert box["note"] =~ "Each request's `answer_with` is the command that answers it"

      assert {_, 0} =
               System.cmd("sh", ["-c", request["answer_with"] <> " <<'EOF'\ndone as printed\nEOF"])

      assert Hub.repo().get!(Hub.Call, String.to_integer(id)).answer =~ "done as printed"

      {sent, false} = call_tool(alice, "ask", %{"to" => "shell-w", "request" => "second"})
      [_, id2] = Regex.run(~r/call (\d+)/, sent)
      assert {out, 0} = hub(["--as", "shell-w", "next"])
      assert [%{"call_id" => n, "answer_with" => with2}] = Jason.decode!(out)["requests"]
      assert to_string(n) == id2
      assert with2 =~ ~r/ --as shell-w answer #{id2} -\z/
    end

    test "a pushed request starts with the tool that answers it, except for the Amp plugin" do
      for {harness, name} <- [{"claude", "push-c"}, {"amp", "push-a"}] do
        port =
          Port.open({:spawn_executable, System.find_executable("elixir")}, [
            :binary,
            :exit_status,
            {:line, 1_000_000},
            args: [
              @client,
              "mcp",
              "--as",
              name,
              "--harness",
              harness,
              "--push",
              "--socket",
              Hub.Socket.socket_path()
            ]
          ])

        Port.command(
          port,
          JSON.encode!(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => "initialize",
            "params" => %{}
          }) <> "\n"
        )

        assert await_line(port, &(&1["id"] == 1), @mcp_start_ms)["result"]
        await_attach(fn -> Hub.Presence.online?(name) end)

        {sent, false} =
          call_tool(attach("pusher-#{name}"), "ask", %{"to" => name, "request" => "pushed"})

        [_, id] = Regex.run(~r/call (\d+)/, sent)

        content =
          await_line(port, &(&1["method"] == "notifications/claude/channel"))["params"]["content"]

        if harness == "amp",
          do: assert(String.starts_with?(content, "Request through the hub.")),
          else:
            assert(
              String.starts_with?(
                content,
                "answer with: this hub server's `answer` tool, call_id #{id} (your transcript does not reach the caller)\nRequest through the hub."
              )
            )

        Port.close(port)
      end
    end

    # Only a push child whose parent says it confirms its appends (HUB_PUSH_ACK, the Amp plugin)
    # attaches with ack: it confirms once the plugin says the append resolved, or refuses at
    # once (one it may have shown already). Every other one (Claude Code, an older plugin) is
    # taken at the hub's write, as before.
    test "a pushed event is taken at the write, or for the Amp plugin once it is appended" do
      acks = [{~c"HUB_PUSH_ACK", ~c"appended"}]

      for {harness, name, env, word} <- [
            {"claude", "ack-c", [{~c"HUB_PUSH_ACK", false}], nil},
            {"amp", "ack-n", [{~c"HUB_PUSH_ACK", false}], nil},
            {"amp", "ack-a", acks, "appended"},
            {"amp", "ack-r", acks, "refused"}
          ] do
        port =
          Port.open({:spawn_executable, System.find_executable("elixir")}, [
            :binary,
            :exit_status,
            {:line, 1_000_000},
            env: env,
            args: [
              @client,
              "mcp",
              "--as",
              name,
              "--harness",
              harness,
              "--push",
              "--socket",
              Hub.Socket.socket_path()
            ]
          ])

        init = %{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}}
        Port.command(port, JSON.encode!(init) <> "\n")
        assert await_line(port, &(&1["id"] == 1), @mcp_start_ms)["result"]
        await_attach(fn -> Hub.Presence.online?(name) end)
        [{conn, _}] = Registry.lookup(Hub.Presence, name)
        assert :sys.get_state(conn).push_ack == (word != nil)
        # filled by an earlier test's database (each test's rolls back): read again from this one
        :persistent_term.erase({Hub, :db_id})
        on_exit(fn -> :persistent_term.erase({Hub, :db_id}) end)

        {sent, false} =
          call_tool(attach("pusher-#{name}"), "ask", %{"to" => name, "request" => "pushed"})

        params = await_line(port, &(&1["method"] == "notifications/claude/channel"))["params"]

        if word do
          assert "p" <> _ = ref = params["hub_ref"]

          first =
            Hub.repo().one(from c in Hub.Call, order_by: c.id, limit: 1, select: c.inserted_at)

          assert params["hub_db"] == DateTime.to_iso8601(first)
          Process.sleep(1_000)
          assert call_status(sent) == "pending"

          said = %{
            "jsonrpc" => "2.0",
            "method" => "notifications/hub/#{word}",
            "params" => %{"ref" => ref}
          }

          Port.command(port, JSON.encode!(said) <> "\n")
        else
          refute Map.has_key?(params, "hub_ref")
        end

        if word == "refused" do
          [_, id] = Regex.run(~r/call (\d+)/, sent)
          # not taken, well before the offerer's 11 s
          eventually(fn -> Hub.repo().get!(Hub.Call, String.to_integer(id)).last_error end, 150)
          assert call_status(sent) == "pending"
        else
          eventually(fn -> call_status(sent) == "delivered" end)
        end

        Port.close(port)
      end
    end
  end

  # Lines that are not JSON (the server's stderr) are kept with the rest in :mcp_lines.
  defp await_line(port, pred, timeout \\ child_wait_ms()) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        Process.put(:mcp_lines, [line | Process.get(:mcp_lines, [])])

        case JSON.decode(line) do
          {:ok, msg} when is_map(msg) ->
            if pred.(msg), do: msg, else: await_line(port, pred, timeout)

          _ ->
            await_line(port, pred, timeout)
        end
    after
      timeout ->
        flunk(
          "no matching line from the MCP server; it printed: " <>
            inspect(Enum.reverse(Process.get(:mcp_lines, [])))
        )
    end
  end

  describe "hub listen [off|on] [FOLDER]" do
    setup do
      off_dir = Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "listen-off"])

      root =
        Path.join(
          System.tmp_dir!(),
          "listen-#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      File.rm_rf!(off_dir)
      File.mkdir_p!(Path.join(root, "a/b"))

      on_exit(fn ->
        File.rm_rf!(off_dir)
        File.rm_rf!(root)
      end)

      # the list holds real paths (a temp folder may sit behind a symlink, as /var does)
      {real, 0} = System.cmd("pwd", ["-P"], cd: root)
      %{root: String.trim(real), off_dir: off_dir, list: Path.join(off_dir, "folders")}
    end

    test "a folder typed in another case is stored as its folder lists it (a volume that ignores case)",
         %{root: root, list: list} do
      File.mkdir_p!(Path.join(root, "Proj"))
      typed = Path.join(root, "proj")

      if File.dir?(typed) do
        assert {_, 0} = hub(["listen", "off", typed])
        assert File.read!(list) == Path.join(root, "Proj") <> "\n"
        assert {out, 0} = hub(["listen", Path.join(root, "Proj")])
        assert out =~ "listening is off"
      end
    end

    test "off, on and the state, for a folder and those below it; a second off or on changes nothing",
         %{root: root, list: list, off_dir: off_dir} do
      a = Path.join(root, "a")
      b = Path.join(a, "b")

      assert {out, 0} = hub(["listen", b])
      assert out =~ "listening is on in #{b}: no folder above it or itself is in the list"
      refute File.exists?(list)

      assert {out, 0} = hub(["listen", "off", a])
      assert out =~ "listening is off in #{a} and the folders below it"
      assert File.read!(list) == a <> "\n"
      assert %File.Stat{mode: mode} = File.stat!(list)
      assert Bitwise.band(mode, 0o777) == 0o600
      assert Bitwise.band(File.stat!(off_dir).mode, 0o777) == 0o700

      assert {out, 0} = hub(["listen", "off", a])
      assert out =~ "listening is off in #{a} already: nothing changed"
      assert {out, 0} = hub(["listen", "off", b])
      assert out =~ "#{a}, above it, is in the list; nothing changed"
      assert File.read!(list) == a <> "\n"

      assert {out, 0} = hub(["listen", b])

      assert out =~
               "listening is off in #{b}: #{a}, above it, is in the list (`hub listen on #{a}`"

      # on for a folder below one that is off: refused, the whole folder is named
      assert {out, 1} = hub(["listen", "on", b])
      assert out =~ "`hub listen on #{a}` turns that whole folder on"

      assert {out, 0} = hub(["listen", "on", a])
      assert out =~ "listening is on in #{a} again"
      assert File.read!(list) == ""
      assert {out, 0} = hub(["listen", "on", a])
      assert out =~ "listening is on in #{a} already: nothing changed"

      # this folder when none is given; a relative one is this folder's
      assert {out, 0} =
               System.cmd(
                 "elixir",
                 [@client, "--socket", Hub.Socket.socket_path(), "listen", "off"],
                 cd: b,
                 env: [{"HUB_LISTEN", nil}],
                 stderr_to_stdout: true
               )

      assert out =~ "listening is off in #{b} and"

      assert {out, 0} =
               System.cmd(
                 "elixir",
                 [@client, "--socket", Hub.Socket.socket_path(), "listen", "b"],
                 cd: a,
                 env: [{"HUB_LISTEN", nil}],
                 stderr_to_stdout: true
               )

      assert out =~ "listening is off in #{b}: it is in the list"

      assert {out, 1} = hub(["listen", "off", Path.join(root, "none")])
      assert out =~ "is not a folder"
      assert {out, 2} = hub(["listen", "off", a, "more"])
      assert out =~ "listen takes off or on, then a folder, both optional"
      assert {out, 0} = hub(["listen", a], [{"HUB_LISTEN", "off"}])
      assert out =~ "HUB_LISTEN=off is set here"
    end

    test "a list or a folder another user could write is refused: not read, not changed",
         %{root: root, list: list, off_dir: off_dir} do
      a = Path.join(root, "a")
      assert {_, 0} = hub(["listen", "off", a])

      File.chmod!(list, 0o620)
      assert {out, 1} = hub(["listen", a])
      assert out =~ "not read: #{list} is writable by group or others"
      assert {out, 1} = hub(["listen", "on", a])
      assert out =~ "not changed: the list of folders where listening is off is not trusted"
      assert {out, 1} = hub(["listen", "off", Path.join(a, "b")])
      assert out =~ "not changed: "
      assert File.read!(list) == a <> "\n"

      File.chmod!(list, 0o600)
      File.chmod!(off_dir, 0o777)
      assert {out, 1} = hub(["listen", a])
      assert out =~ "not read: "
      assert {_, 1} = hub(["listen", "on", a])
      assert File.read!(list) == a <> "\n"
      File.chmod!(off_dir, 0o700)

      File.rm!(list)
      File.ln_s!(Path.join(root, "elsewhere"), list)
      assert {out, 1} = hub(["listen", a])
      assert out =~ "#{list} is not a regular file"

      # the folder itself a link (to a private folder with a sound-looking list): not read,
      # not written through
      File.rm_rf!(off_dir)
      other = Path.join(root, "other-off")
      File.mkdir_p!(other)
      File.chmod!(other, 0o700)
      File.write!(Path.join(other, "folders"), a <> "\n")
      File.chmod!(Path.join(other, "folders"), 0o600)
      File.ln_s!(other, off_dir)
      assert {out, 1} = hub(["listen", a])
      assert out =~ "not read: "
      assert {_, 1} = hub(["listen", "on", a])
      assert File.read!(Path.join(other, "folders")) == a <> "\n"
    end
  end
end
